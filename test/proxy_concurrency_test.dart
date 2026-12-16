// 并发集成测试:本地假上游 + 真实 ProxyServer,验证并发语义。
//   - 并发下每个请求的 attempts 独立(旧的共享实例字段会串号,导致
//     retriedRequests 少计——这里 429+重试 场景全 200 且全部计入重试);
//   - Key 在途调度把请求摊到多个 Key;
//   - 全局闸门限制同时在上游的请求数,池满时快速回 429;
//   - 上游流假死/断流时只重开上游连接,客户端流不断且能续传;
//   - 重试策略:非 200 全部重试到耗尽 / 关闭换 Key 时同 Key 重试 /
//     429 始终强制换 Key / 重试间隔期间流式心跳保活。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nim_server/core/key_pool.dart';
import 'package:nim_server/core/log_store.dart';
import 'package:nim_server/core/nim_upstream.dart';
import 'package:nim_server/core/proxy_server.dart';

/// 可编排行为的假上游:记录每个 Key 的尝试次数、Keys 分布、
/// 同时在途数与峰值。force429Attempts>0 时,全局前 N 次尝试一律回 429
/// (按全局序而非按 Key,保证并发下每个请求都必然重试一次,断言才确定);
/// alwaysStatus 非空时所有尝试一律回该错误状态。
class FakeUpstream {
  FakeUpstream({
    this.delay = Duration.zero,
    this.force429Attempts = 0,
    this.alwaysStatus,
  });

  final Duration delay;
  final int force429Attempts;
  final int? alwaysStatus;

  late final HttpServer server;
  final Map<String, int> keyAttempts = <String, int>{};
  int inFlight = 0;
  int maxInFlight = 0;
  int totalRequests = 0;
  int _attemptNo = 0;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen(_handle);
  }

  Future<void> _handle(HttpRequest req) async {
    await req.drain<void>();
    totalRequests++;
    inFlight++;
    if (inFlight > maxInFlight) maxInFlight = inFlight;
    final auth = req.headers.value('authorization') ?? '(none)';
    final seen = (keyAttempts[auth] ?? 0) + 1;
    keyAttempts[auth] = seen;
    _attemptNo++;
    final no = _attemptNo;
    final res = req.response;
    try {
      await Future<void>.delayed(delay);
      final status =
          alwaysStatus ??
          (force429Attempts > 0 && no <= force429Attempts ? 429 : null);
      if (status != null) {
        res.statusCode = status;
        res.headers.contentType = ContentType.json;
        res.write(
          status == 429
              ? '{"error":"rate limited"}'
              : '{"error":{"message":"upstream unavailable"}}',
        );
        await res.close();
        return;
      }
      res.statusCode = 200;
      res.headers.contentType = ContentType.json;
      res.write(jsonEncode({'key': auth, 'attempt': seen}));
      await res.close();
    } finally {
      inFlight--;
    }
  }

  Future<void> stop() async {
    await server.close(force: true);
  }
}

/// SSE 假上游:每次请求立即发第一块,然后挂起超过空闲阈值
/// (不关连接),用于验证反复假死时重试耗尽后的 in-band 收尾。
class SlowStreamUpstream {
  SlowStreamUpstream({required this.idleGap});

  final Duration idleGap;
  late final HttpServer server;
  int totalRequests = 0;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen(_handle);
  }

  Future<void> _handle(HttpRequest req) async {
    await req.drain<void>();
    totalRequests++;
    final res = req.response;
    res.statusCode = 200;
    res.headers.contentType = ContentType('text', 'event-stream');
    res.bufferOutput = false; // 立即发出,不被 dart:io 的输出缓冲攒住
    res.write('data: {"i":1}\n\n');
    await res.flush();
    await Future<void>.delayed(idleGap);
    try {
      res.write('data: {"i":2}\n\n');
      await res.close();
    } catch (_) {
      // 代理可能已取消该上游流,写失败属预期
    }
  }

  Future<void> stop() async {
    await server.close(force: true);
  }
}

/// 第一段上游流发一块后假死,第二段(重开)正常发完:
/// 验证客户端连接不断、重开后的内容继续追加。
class FlakyStreamUpstream {
  FlakyStreamUpstream({this.silence = const Duration(seconds: 3)});

  final Duration silence;
  late final HttpServer server;
  int totalRequests = 0;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen(_handle);
  }

  Future<void> _handle(HttpRequest req) async {
    await req.drain<void>();
    totalRequests++;
    final round = totalRequests;
    final res = req.response;
    res.statusCode = 200;
    res.headers.contentType = ContentType('text', 'event-stream');
    res.bufferOutput = false;
    if (round == 1) {
      res.write('data: {"part":1}\n\n');
      await res.flush();
      // 假死:连接保持但不发任何字节,等待代理主动丢弃
      await Future<void>.delayed(silence);
      try {
        await res.close();
      } catch (_) {
        // 代理已取消该流
      }
      return;
    }
    res.write('data: {"part":2}\n\n');
    res.write('data: [DONE]\n\n');
    await res.close();
  }

  Future<void> stop() async {
    await server.close(force: true);
  }
}

/// 先静默 silence 再吐 SSE 的假上游;alwaysStatus 非空时
/// 所有尝试一律回该错误状态(测重试耗尽后的 in-band SSE 错误)。
class QuietStreamUpstream {
  QuietStreamUpstream({required this.silence, this.alwaysStatus});

  final Duration silence;
  final int? alwaysStatus;

  late final HttpServer server;
  int totalRequests = 0;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen(_handle);
  }

  Future<void> _handle(HttpRequest req) async {
    await req.drain<void>();
    totalRequests++;
    final res = req.response;
    if (alwaysStatus != null) {
      res.statusCode = alwaysStatus!;
      res.headers.contentType = ContentType.json;
      res.write('{"error":{"message":"upstream overloaded"}}');
      await res.close();
      return;
    }
    await Future<void>.delayed(silence); // 首字节迟迟不来
    res.statusCode = 200;
    res.headers.contentType = ContentType('text', 'event-stream');
    res.bufferOutput = false;
    res.write('data: {"i":1}\n\n');
    await res.flush();
    await res.close();
  }

  Future<void> stop() async {
    await server.close(force: true);
  }
}

/// 首次尝试回 503,之后每次尝试回 200 + 超大 SSE 正文。
/// 客户端完全不读响应时,代理向客户端的转发写会被 TCP 流控挂住
/// (客户端接收窗口打满,写事件永不到达),以此确定性地模拟「客户端
/// 已断开」。不用 destroy 触发 RST:RST/EOF 由 dart:io 的 HTTP 层静默
/// 处理(连接被无声销毁,后续写瞬间"成功"且数据被丢弃),心跳探测有
/// 一成左右概率完全失效,不适合做断言依据;流控挂起则是确定性行为。
class FloodStreamUpstream {
  FloodStreamUpstream({this.floodBytes = 4 * 1024 * 1024});

  final int floodBytes;
  late final HttpServer server;
  int totalRequests = 0;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen(_handle);
  }

  Future<void> _handle(HttpRequest req) async {
    await req.drain<void>();
    final round = totalRequests++;
    final res = req.response;
    if (round == 0) {
      res.statusCode = 503;
      res.headers.contentType = ContentType.json;
      res.write('{"error":{"message":"upstream unavailable"}}');
      await res.close();
      return;
    }
    res.statusCode = 200;
    res.headers.contentType = ContentType('text', 'event-stream');
    res.bufferOutput = false;
    final pad = 'x' * 1024;
    var sent = 0;
    try {
      while (sent < floodBytes) {
        final line = 'data: {"n":$sent,"pad":"$pad"}\n\n';
        res.write(line);
        sent += line.length;
        await res.flush(); // 客户端窗口打满后这里会一直阻塞,属预期
      }
      await res.close();
    } catch (_) {
      // 代理取消该上游流时写失败属预期
    }
  }

  Future<void> stop() => server.close(force: true);
}

/// 发一块 SSE 后无限挂起(周期性空写保持连接),用于验证停止服务时
/// 处理协程不依赖上游/心跳超时就能立即退出。
class HangingStreamUpstream {
  late final HttpServer server;
  int totalRequests = 0;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen(_handle);
  }

  Future<void> _handle(HttpRequest req) async {
    await req.drain<void>();
    totalRequests++;
    final res = req.response;
    res.statusCode = 200;
    res.headers.contentType = ContentType('text', 'event-stream');
    res.bufferOutput = false;
    try {
      res.write('data: {"part":1}\n\n');
      await res.flush();
      while (true) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        res.write(': up\n\n');
        await res.flush();
      }
    } catch (_) {
      // 代理终止该连接时写失败,属预期
    }
  }

  Future<void> stop() async {
    await server.close(force: true);
  }
}

Future<String> _keysDir(int count) async {
  final dir = await Directory.systemTemp.createTemp('nim_conc_keys');
  final sb = StringBuffer();
  for (var i = 0; i < count; i++) {
    // nvapi- 前缀 + 满足 KeyPool 过滤规则(≥20位、含数字与连字符)
    final suffix = (i + 1000).toString().padLeft(4, '0');
    sb.writeln('nvapi-${suffix}11112222333344$suffix');
  }
  await File('${dir.path}/keys.txt').writeAsString(sb.toString());
  return dir.path;
}

Future<({int status, String body})> _post({
  required int port,
  required String body,
  String accept = 'application/json',
}) async {
  final client = HttpClient();
  try {
    final req = await client.post('127.0.0.1', port, '/v1/chat/completions');
    req.headers.contentType = ContentType.json;
    req.headers.set(HttpHeaders.acceptHeader, accept);
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer sk-test-key');
    req.write(body);
    final res = await req.close();
    final text = await res.transform(utf8.decoder).join();
    return (status: res.statusCode, body: text);
  } finally {
    client.close(force: true);
  }
}

Future<ProxyServer> _startServer({
  required KeyPool pool,
  required String upstreamOrigin,
  required LogStore log,
  int maxConcurrentRequests = 64,
  Duration streamIdleTimeout = const Duration(seconds: 120),
  Duration streamKeepaliveInterval = const Duration(seconds: 15),
  int maxInFlightPerKey = 1,
  int maxAttempts = 5,
  Duration retryInterval = Duration.zero,
  bool switchKeyOnRetry = true,
  int overloadWaitSeconds = 20,
  Duration? sseFlushTimeout,
}) async {
  final server = ProxyServer(
    host: '127.0.0.1',
    port: 0,
    apiKey: 'sk-test-key',
    pool: pool,
    upstream: NimUpstream(
      pool: pool,
      maxAttempts: maxAttempts,
      retryInterval: retryInterval,
      switchKeyOnRetry: switchKeyOnRetry,
      maxInFlightPerKey: maxInFlightPerKey,
      upstreamOrigin: upstreamOrigin,
    ),
    log: log,
    maxConcurrentRequests: maxConcurrentRequests,
    streamIdleTimeout: streamIdleTimeout,
    streamKeepaliveInterval: streamKeepaliveInterval,
  )..overloadWaitSeconds = overloadWaitSeconds;
  if (sseFlushTimeout != null) server.sseFlushTimeout = sseFlushTimeout;
  await server.start();
  return server;
}

Map<String, dynamic> _stats(ProxyServer s) => s.stats();

void main() {
  group('并发语义(假上游集成)', () {
    test('16 并发:attempts 各自独立(全重试且全部计入),Key 分散到多个', () async {
      final fake = FakeUpstream(
        delay: const Duration(milliseconds: 80),
        force429Attempts: 16, // 第一波 16 个尝试全部 429,之后放行
      );
      await fake.start();
      final dir = await _keysDir(8);
      addTearDown(() => Directory(dir).delete(recursive: true));
      addTearDown(fake.stop);

      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 8);
      final log = LogStore();
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${fake.server.port}',
        log: log,
      );
      addTearDown(server.stop);

      // 16 个请求同时发出:每个都会 429 一次再换 Key 成功
      final results = await Future.wait(
        List.generate(
          16,
          (_) => _post(
            port: server.boundPort,
            body: '{"model":"m","messages":[]}',
          ),
        ),
      );

      for (final r in results) {
        expect(r.status, 200, reason: r.body);
      }
      // 每个 Key 第一次尝试必 429,第二次才 200:总尝试 = 16 × 2
      expect(fake.totalRequests, 32);
      // Key 分散:8 个 Key 全部被用到
      expect(fake.keyAttempts.length, 8);
      // attempts 未串号:16 个请求全部识别为"发生过重试"
      final req = _stats(server)['requests'] as Map;
      expect(req['total'], 16);
      expect(req['success'], 16);
      expect(req['retried'], 16);
      // Key 在途全部归位
      final keys = _stats(server)['keys'] as Map;
      expect(keys['inFlight'], 0);
      expect(keys['totalOk'], 16);
    });

    test('全局闸门:同时在上游的请求数不超过 maxConcurrentRequests', () async {
      final fake = FakeUpstream(delay: const Duration(milliseconds: 120));
      await fake.start();
      final dir = await _keysDir(8);
      addTearDown(() => Directory(dir).delete(recursive: true));
      addTearDown(fake.stop);

      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 8);
      final log = LogStore();
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${fake.server.port}',
        log: log,
        maxConcurrentRequests: 3,
      );
      addTearDown(server.stop);

      final results = await Future.wait(
        List.generate(
          12,
          (_) => _post(port: server.boundPort, body: '{"model":"m"}'),
        ),
      );
      for (final r in results) {
        expect(r.status, 200, reason: r.body);
      }
      expect(fake.maxInFlight, 3); // 闸门把在途压在上限
      expect(fake.totalRequests, 12);
      final conc = _stats(server)['concurrency'] as Map;
      expect(conc['active'], 0);
      expect(conc['max'], 3);
      expect(conc['overloadRejected'], 0);
    });

    test('并发打满:排队等待超时后明确回 429,不拖垮服务', () async {
      final fake = FakeUpstream(delay: const Duration(milliseconds: 300));
      await fake.start();
      final dir = await _keysDir(8);
      addTearDown(() => Directory(dir).delete(recursive: true));
      addTearDown(fake.stop);

      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 8);
      final log = LogStore();
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${fake.server.port}',
        log: log,
        maxConcurrentRequests: 1,
        overloadWaitSeconds: 1,
      );
      addTearDown(server.stop);

      final results = await Future.wait(
        List.generate(
          20,
          (_) => _post(port: server.boundPort, body: '{"model":"m"}'),
        ),
      );
      final ok = results.where((r) => r.status == 200).length;
      final busy = results.where((r) => r.status == 429).length;
      expect(ok, greaterThan(0));
      expect(busy, greaterThan(0)); // 等不起的被快速拒绝
      expect(ok + busy, 20);
      expect(fake.maxInFlight, 1); // 上限始终只放行 1 个
      // 本地接口不受闸门影响
      final health = await _get(port: server.boundPort, path: '/health');
      expect(health.status, 200);
      expect(jsonDecode(health.body)['status'], 'ok');
    });

    test('排队等闸门期间也持续发等待帧:流式请求不出现静默空窗', () async {
      final fake = FakeUpstream(delay: const Duration(milliseconds: 600));
      await fake.start();
      addTearDown(fake.stop);
      final dir = await _keysDir(4);
      addTearDown(() => Directory(dir).delete(recursive: true));

      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 4);
      final log = LogStore();
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${fake.server.port}',
        log: log,
        maxConcurrentRequests: 1,
        overloadWaitSeconds: 5,
        streamKeepaliveInterval: const Duration(milliseconds: 100),
      );
      addTearDown(server.stop);

      // 第一个请求占住唯一的并发名额
      final first = _post(port: server.boundPort, body: '{"model":"m"}');
      await Future<void>.delayed(const Duration(milliseconds: 150));

      // 第二个流式请求只能排队等闸门:响应头应立即提交,等待帧立刻开始到达
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final req = await client.post(
        '127.0.0.1',
        server.boundPort,
        '/v1/chat/completions',
      );
      req.headers.contentType = ContentType.json;
      req.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer sk-test-key');
      req.write('{"model":"m","stream":true}');

      final started = Stopwatch()..start();
      final res = await req.close();
      final chunks = <String>[];
      Duration? firstByteAt;
      await for (final c in res.transform(utf8.decoder)) {
        firstByteAt ??= started.elapsed;
        chunks.add(c);
      }
      final received = chunks.join();

      expect(res.statusCode, 200);
      // 排队期(第一个请求还要 ~450ms)内就收到了等待帧
      expect(firstByteAt!, lessThan(const Duration(milliseconds: 400)));
      expect(received, contains(': keepalive'));
      // 等待帧先于真实数据
      expect(
        received.indexOf(': keepalive'),
        lessThan(received.indexOf('"attempt"')),
      );
      expect((await first).status, 200);
    });

    test('上游流假死:只丢弃上游连接并重开,客户端连接不断且续传', () async {
      final flaky = FlakyStreamUpstream();
      await flaky.start();
      addTearDown(flaky.stop);

      final dir = await _keysDir(3);
      addTearDown(() => Directory(dir).delete(recursive: true));

      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 3);
      final log = LogStore();
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${flaky.server.port}',
        log: log,
        streamIdleTimeout: const Duration(milliseconds: 250),
      );
      addTearDown(server.stop);

      final r = await _post(
        port: server.boundPort,
        body: '{"model":"m","stream":true}',
        accept: 'text/event-stream',
      );

      // 客户端始终是一条 200 流:假死前的第一段 + 重开后的第二段都在
      expect(r.status, 200);
      expect(r.body, contains('"part":1'));
      expect(r.body, contains('"part":2'));
      expect(r.body, contains('data: [DONE]'));
      expect(r.body, isNot(contains('"error"'))); // 没有报错收尾
      expect(flaky.totalRequests, 2); // 只重开了一次上游
      expect(
        log.entries.map((e) => e.message).any((m) => m.contains('视为假死')),
        true,
      );
      // 服务本身仍然可用
      final health = await _get(port: server.boundPort, path: '/health');
      expect(health.status, 200);
    });

    test('上游流反复假死:重试次数耗尽后 SSE 错误事件 + [DONE] 收尾', () async {
      final slow = SlowStreamUpstream(
        idleGap: const Duration(milliseconds: 900),
      );
      await slow.start();
      addTearDown(slow.stop);

      final dir = await _keysDir(2);
      addTearDown(() => Directory(dir).delete(recursive: true));

      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 2);
      final log = LogStore();
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${slow.server.port}',
        log: log,
        streamIdleTimeout: const Duration(milliseconds: 200),
        maxAttempts: 3,
      );
      addTearDown(server.stop);

      final r = await _post(
        port: server.boundPort,
        body: '{"model":"m","stream":true}',
        accept: 'text/event-stream',
      );

      // 每段都先透传 i:1 再假死;3 次尝试用尽后才报错收尾
      expect(r.status, 200);
      expect(r.body, contains('"i":1'));
      expect(r.body, isNot(contains('"i":2')));
      expect(r.body, contains('data: {"error"'));
      expect(r.body, contains('data: [DONE]'));
      expect(slow.totalRequests, 3); // 重试次数配置生效
      final messages = log.entries.map((e) => e.message).toList();
      expect(messages.any((m) => m.contains('视为假死')), true);
      expect(messages.any((m) => m.contains('重试次数已耗尽')), true);
      // 统计如实记为失败 + 发生过重试
      final reqStats = _stats(server)['requests'] as Map;
      expect(reqStats['failed'], 1);
      expect(reqStats['retried'], 1);
    });

    test('流式响应:上游首字节迟迟不来时,虚假心跳先到、真实数据照常透传', () async {
      final silence = const Duration(milliseconds: 900);
      final fake = QuietStreamUpstream(silence: silence);
      await fake.start();
      addTearDown(fake.stop);
      final dir = await _keysDir(2);
      addTearDown(() => Directory(dir).delete(recursive: true));

      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 2);
      final log = LogStore();
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${fake.server.port}',
        log: log,
        streamKeepaliveInterval: const Duration(milliseconds: 150),
      );
      addTearDown(server.stop);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final req = await client.post(
        '127.0.0.1',
        server.boundPort,
        '/v1/chat/completions',
      );
      req.headers.contentType = ContentType.json;
      req.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer sk-test-key');
      req.write('{"model":"m","stream":true}');
      final res = await req.close(); // 响应头应立刻可读,没等上游 900ms

      // 上游还没出首字节,代理已提交 SSE 响应头
      expect(res.statusCode, 200);
      expect(res.headers.contentType!.mimeType, 'text/event-stream');

      final firstByte = Stopwatch()..start();
      final chunks = <String>[];
      Duration? firstChunkAt;
      await for (final c in res.transform(utf8.decoder)) {
        firstChunkAt ??= firstByte.elapsed;
        chunks.add(c);
      }
      final received = chunks.join();
      // 虚假心跳:SSE 注释行,真实数据之前就送达
      expect(received, contains(': keepalive'));
      expect(
        received.indexOf(': keepalive'),
        lessThan(received.indexOf('"i":1')),
      );
      expect(
        ': keepalive\n\n'.allMatches(received).length,
        greaterThanOrEqualTo(2),
      );
      // 第一块(心跳)远早于上游首字节,没有干等
      expect(firstChunkAt!, lessThan(silence));
      // 真实数据照样透传
      expect(received, contains('"i":1'));
      // 心跳计数进了统计
      final reqStats = _stats(server)['requests'] as Map;
      expect(reqStats['keepalive'] as int, greaterThanOrEqualTo(2));
      expect(reqStats['stream'], 1);
    });

    test('流式响应:上游重试耗尽,回格式合法的 SSE 错误事件 + [DONE]', () async {
      final fake = QuietStreamUpstream(
        silence: Duration.zero,
        alwaysStatus: 503,
      );
      await fake.start();
      addTearDown(fake.stop);
      final dir = await _keysDir(2);
      addTearDown(() => Directory(dir).delete(recursive: true));

      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 2);
      final log = LogStore();
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${fake.server.port}',
        log: log,
        maxAttempts: 3,
      );
      addTearDown(server.stop);

      final r = await _post(
        port: server.boundPort,
        body: '{"model":"m","stream":true}',
        accept: 'text/event-stream',
      );

      // 响应头已提前提交,状态码不能再改成 503——改为 in-band 错误
      expect(r.status, 200);
      expect(r.body, contains('data: {"error"'));
      expect(r.body, contains('data: [DONE]'));
      expect(r.body, contains('upstream overloaded')); // 上游错误体进了 detail
      expect(fake.totalRequests, 3); // 确实重试到耗尽
      // 统计仍如实记录为失败/重试
      final reqStats = _stats(server)['requests'] as Map;
      expect(reqStats['total'], 1);
      expect(reqStats['failed'], 1);
      expect(reqStats['retried'], 1);
    });

    test('除 200 外全部重试:上游持续 400 也重试到耗尽,不再直接返回', () async {
      final fake = FakeUpstream(alwaysStatus: 400);
      await fake.start();
      addTearDown(fake.stop);
      final dir = await _keysDir(2);
      addTearDown(() => Directory(dir).delete(recursive: true));

      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 2);
      final log = LogStore();
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${fake.server.port}',
        log: log,
        maxAttempts: 3,
      );
      addTearDown(server.stop);

      final r = await _post(
        port: server.boundPort,
        body: '{"model":"m","messages":[]}',
      );

      // 3 次尝试全部打完才把最后的 400 回给客户端
      expect(fake.totalRequests, 3);
      expect(r.status, 400);
      expect(r.body, contains('upstream unavailable'));
      final reqStats = _stats(server)['requests'] as Map;
      expect(reqStats['total'], 1);
      expect(reqStats['failed'], 1);
      expect(reqStats['retried'], 1);
    });

    test('关闭换 Key:非 429 错误用同一 Key 重试到耗尽', () async {
      final fake = FakeUpstream(alwaysStatus: 503);
      await fake.start();
      addTearDown(fake.stop);
      final dir = await _keysDir(3);
      addTearDown(() => Directory(dir).delete(recursive: true));

      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 3);
      final log = LogStore();
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${fake.server.port}',
        log: log,
        maxAttempts: 3,
        switchKeyOnRetry: false,
      );
      addTearDown(server.stop);

      final r = await _post(
        port: server.boundPort,
        body: '{"model":"m","messages":[]}',
      );

      expect(r.status, 503);
      expect(fake.totalRequests, 3);
      // 只用了一个 Key,且它承担了全部 3 次尝试
      expect(fake.keyAttempts.length, 1);
      expect(fake.keyAttempts.values.single, 3);
      // 在途计数最终归位
      final keys = _stats(server)['keys'] as Map;
      expect(keys['inFlight'], 0);
    });

    test('429 始终强制换 Key(即使关闭了换 Key 设置)', () async {
      final fake = FakeUpstream(force429Attempts: 999); // 全部 429
      await fake.start();
      addTearDown(fake.stop);
      final dir = await _keysDir(2);
      addTearDown(() => Directory(dir).delete(recursive: true));

      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 2);
      final log = LogStore();
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${fake.server.port}',
        log: log,
        maxAttempts: 3,
        switchKeyOnRetry: false,
      );
      addTearDown(server.stop);

      final r = await _post(
        port: server.boundPort,
        body: '{"model":"m","messages":[]}',
      );

      expect(r.status, 429);
      expect(fake.totalRequests, 3);
      // 限流 Key 被换掉:3 次尝试分布在 2 个 Key 上
      expect(fake.keyAttempts.length, 2);
    });

    test('重试间隔 + 流式保活:等待期间心跳持续到达,对话不断线', () async {
      final fake = FakeUpstream(alwaysStatus: 503);
      await fake.start();
      addTearDown(fake.stop);
      final dir = await _keysDir(2);
      addTearDown(() => Directory(dir).delete(recursive: true));

      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 2);
      final log = LogStore();
      // 每次重试等 300ms,期间 100ms 一条心跳:两次尝试之间应有 ≥2 条
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${fake.server.port}',
        log: log,
        maxAttempts: 2,
        retryInterval: const Duration(milliseconds: 300),
        streamKeepaliveInterval: const Duration(milliseconds: 100),
      );
      addTearDown(server.stop);

      final sw = Stopwatch()..start();
      final r = await _post(
        port: server.boundPort,
        body: '{"model":"m","stream":true}',
        accept: 'text/event-stream',
      );
      sw.stop();

      // 确实等满了重试间隔才结束
      expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(300));
      expect(fake.totalRequests, 2);
      // 重试等待期间客户端持续收到心跳,且心跳早于最终的 SSE 错误事件
      expect(r.body, contains(': keepalive'));
      expect(
        r.body.indexOf(': keepalive'),
        lessThan(r.body.indexOf('data: {"error"')),
      );
      expect(
        ': keepalive\n\n'.allMatches(r.body).length,
        greaterThanOrEqualTo(2),
      );
      // 仍以格式合法的方式收尾
      expect(r.body, contains('data: [DONE]'));
      final reqStats = _stats(server)['requests'] as Map;
      expect(reqStats['keepalive'] as int, greaterThanOrEqualTo(2));
    });

    test('停止后重启:上游客户端自动换新,服务可继续使用', () async {
      final fake = FakeUpstream();
      await fake.start();
      addTearDown(fake.stop);
      final dir = await _keysDir(2);
      addTearDown(() => Directory(dir).delete(recursive: true));

      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 2);
      final log = LogStore();
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${fake.server.port}',
        log: log,
      );
      addTearDown(server.stop);

      final first = await _post(port: server.boundPort, body: '{"model":"m"}');
      expect(first.status, 200);

      await server.stop();
      expect(server.isRunning, false);

      // 停止时上游 HttpClient 已被强制关闭并自动换新,重启后可正常代理
      await server.start();
      expect(server.isRunning, true);
      final second = await _post(port: server.boundPort, body: '{"model":"m"}');
      expect(second.status, 200);
      expect(fake.totalRequests, 2);
    });

    test('停止服务:结束所有在途连接(客户端流 + 上游连接),快速退出', () async {
      final hang = HangingStreamUpstream();
      await hang.start();
      addTearDown(hang.stop);
      final dir = await _keysDir(2);
      addTearDown(() => Directory(dir).delete(recursive: true));

      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 2);
      final log = LogStore();
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${hang.server.port}',
        log: log,
        streamKeepaliveInterval: const Duration(milliseconds: 100),
      );

      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final req = await client.post(
        '127.0.0.1',
        server.boundPort,
        '/v1/chat/completions',
      );
      req.headers.contentType = ContentType.json;
      req.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer sk-test-key');
      req.write('{"model":"m","stream":true}');
      final res = await req.close();
      expect(res.statusCode, 200);

      final received = StringBuffer();
      final streamClosed = Completer<void>();
      final sub = res
          .transform(utf8.decoder)
          .listen(
            received.write,
            onError: (_) {
              if (!streamClosed.isCompleted) streamClosed.complete();
            },
            onDone: () {
              if (!streamClosed.isCompleted) streamClosed.complete();
            },
          );
      addTearDown(() => sub.cancel());

      // 等到第一段真实数据,确认上游连接已在传输中
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (!received.toString().contains('"part":1') &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(received.toString(), contains('"part":1'));
      expect(hang.totalRequests, 1);

      await server.stop();
      expect(server.isRunning, false);
      // 客户端连接被结束
      await streamClosed.future.timeout(
        const Duration(seconds: 2),
        onTimeout: () => throw TimeoutException('客户端连接未结束'),
      );
      // 处理协程立即收尾(闸门活动数归零),而不是等上游假死超时才退出
      final exitDeadline = DateTime.now().add(const Duration(seconds: 2));
      while (DateTime.now().isBefore(exitDeadline)) {
        final conc = _stats(server)['concurrency'] as Map;
        if (conc['active'] == 0) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect((_stats(server)['concurrency'] as Map)['active'], 0);
      // 上游连接被强制终止后不再重开新流
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(hang.totalRequests, 1);
      // Key 全部归还,没有卡在重试里
      final keys = _stats(server)['keys'] as Map;
      expect(keys['inFlight'], 0);
    });

    test('上游 send 支持取消:重试等待中取消立即返回,不再打上游', () async {
      final fake = FakeUpstream(alwaysStatus: 503);
      await fake.start();
      addTearDown(fake.stop);
      final dir = await _keysDir(2);
      addTearDown(() => Directory(dir).delete(recursive: true));

      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 2);
      final upstream = NimUpstream(
        pool: pool,
        maxAttempts: 10,
        retryInterval: const Duration(milliseconds: 500),
        upstreamOrigin: 'http://127.0.0.1:${fake.server.port}',
      );
      addTearDown(upstream.close);

      final cancel = RequestCancellation();
      final future = upstream.send(
        method: 'POST',
        path: '/v1/chat/completions',
        headers: const {'content-type': 'application/json'},
        body: utf8.encode('{"model":"m"}'),
        stream: true,
        cancel: cancel,
      );
      // 等第一次尝试完成、进入 500ms 重试间隔后再取消
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (fake.totalRequests == 0 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(fake.totalRequests, 1);
      final cancelSw = Stopwatch()..start();
      cancel.cancel('test cancel');
      final result = await future.timeout(const Duration(seconds: 2));
      cancelSw.stop();

      expect(result.status, 499);
      expect(result.attempts, 1); // 只发生了一次尝试
      expect(fake.totalRequests, 1); // 取消后没有再打上游
      // 取消立即打断重试间隔(不到 500ms 就返回)
      expect(cancelSw.elapsed, lessThan(const Duration(milliseconds: 400)));
    });

    test('客户端停止接收后不再重试:写挂起被超时判定断开,Key 全部归还', () async {
      final fake = FloodStreamUpstream();
      await fake.start();
      addTearDown(fake.stop);
      final dir = await _keysDir(4);
      addTearDown(() => Directory(dir).delete(recursive: true));

      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 4);
      final log = LogStore();
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${fake.server.port}',
        log: log,
        maxAttempts: 10,
        retryInterval: const Duration(milliseconds: 500),
        streamKeepaliveInterval: const Duration(milliseconds: 80),
        // 写挂起(客户端窗口打满)在 sseFlushTimeout 后判为断开;若断连
        // 检查失效,重试会一路打满 maxAttempts(10 × 500ms)。
        sseFlushTimeout: const Duration(milliseconds: 300),
      );
      addTearDown(server.stop);

      // 用裸 socket 发请求且完全不读响应、也不关闭连接:模拟 IDE 假死/
      // 进程挂起后不再接收数据。接收窗口很快打满,代理的转发/心跳写被
      // TCP 流控挂住,挂住的 flush 在 sseFlushTimeout 后判定客户端断开。
      // 注意不能用 destroy+RST 触发:dart:io 的 HTTP 层会把对端断开
      // 静默处理成"销毁连接 + 后续写瞬间成功但数据被丢弃",心跳探测
      // 有约一成概率完全失效(实测),不适合作为断言依据;而"不读响应
      // 导致窗口打满 → 写永远挂起"是 TCP 层的确定性行为。
      final socket = await Socket.connect('127.0.0.1', server.boundPort);
      addTearDown(socket.destroy);
      final payload = utf8.encode('{"model":"m","stream":true}');
      socket.write(
        'POST /v1/chat/completions HTTP/1.1\r\n'
        'Host: 127.0.0.1:${server.boundPort}\r\n'
        'Authorization: Bearer sk-test-key\r\n'
        'Content-Type: application/json\r\n'
        'Accept: text/event-stream\r\n'
        'Content-Length: ${payload.length}\r\n'
        '\r\n',
      );
      socket.add(payload);
      await socket.flush();

      // 轮询等待断开被确认(上限放宽到 5s),比固定 sleep 更能容忍
      // 偶发的事件循环调度抖动;确认后立刻断言,不再等满固定时长。
      final detectDeadline = DateTime.now().add(const Duration(seconds: 5));
      var detected = false;
      while (DateTime.now().isBefore(detectDeadline)) {
        final messages = log.entries.map((e) => e.message);
        if (messages.any(
          (m) =>
              m.contains('心跳写失败') ||
              m.contains('客户端连接已断开') ||
              m.contains('停止上游重试'),
        )) {
          detected = true;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(detected, true, reason: '5s 内未检测到客户端断开(日志无断连记录)');

      // 断开确认后不应再消耗重试预算:上游尝试远少于 maxAttempts
      expect(fake.totalRequests, lessThan(10));

      // Key 在断开确认后很快归还(留 2s 收尾余量)
      final exitDeadline = DateTime.now().add(const Duration(seconds: 2));
      while (DateTime.now().isBefore(exitDeadline)) {
        final keys = _stats(server)['keys'] as Map;
        if (keys['inFlight'] == 0) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect((_stats(server)['keys'] as Map)['inFlight'], 0);

      // 服务本身仍然可用
      final health = await _get(port: server.boundPort, path: '/health');
      expect(health.status, 200);
    });

    test('客户端断开(FIN)后立即停止非流式重试:不空转到耗尽,Key 全部归还', () async {
      final fake = FakeUpstream(
        alwaysStatus: 503,
        delay: const Duration(milliseconds: 100),
      );
      await fake.start();
      addTearDown(fake.stop);
      final dir = await _keysDir(4);
      addTearDown(() => Directory(dir).delete(recursive: true));

      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 4);
      final log = LogStore();
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${fake.server.port}',
        log: log,
        maxAttempts: 10,
        retryInterval: const Duration(milliseconds: 500),
      );
      addTearDown(server.stop);

      // 裸 socket 发非流式请求(无 stream 标记):上游持续 503 时旧实现会
      // 一路重试 10 次(约 6 秒)。现在代理读侧感知对端关闭(FIN/RST),
      // 客户端 destroy 后应立即中止重试——这正是 IDE 断开后重试风暴的场景。
      final socket = await Socket.connect('127.0.0.1', server.boundPort);
      addTearDown(socket.destroy);
      final payload = utf8.encode('{"model":"m"}');
      socket.write(
        'POST /v1/chat/completions HTTP/1.1\r\n'
        'Host: 127.0.0.1:${server.boundPort}\r\n'
        'Authorization: Bearer sk-test-key\r\n'
        'Content-Type: application/json\r\n'
        'Content-Length: ${payload.length}\r\n'
        '\r\n',
      );
      socket.add(payload);
      await socket.flush();

      // 等第一次上游尝试已经发出(请求体已被读走并转发),再断开连接
      final firstDeadline = DateTime.now().add(const Duration(seconds: 2));
      while (fake.totalRequests == 0 &&
          DateTime.now().isBefore(firstDeadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(fake.totalRequests, 1);
      socket.destroy();

      // 断开确认(日志留痕);若断连检测失效,重试会继续打上游
      final detectDeadline = DateTime.now().add(const Duration(seconds: 3));
      var detected = false;
      while (DateTime.now().isBefore(detectDeadline)) {
        final messages = log.entries.map((e) => e.message);
        if (messages.any((m) => m.contains('客户端连接已断开'))) {
          detected = true;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(detected, true, reason: '3s 内未检测到客户端断开(日志无断连记录)');

      // 断开后最多再补一次在途尝试(远小于 maxAttempts=10)
      expect(fake.totalRequests, lessThanOrEqualTo(2), reason: '断开后仍在消耗重试预算');

      // Key 全部归还、闸门清空、断开计数入账
      final exitDeadline = DateTime.now().add(const Duration(seconds: 2));
      while (DateTime.now().isBefore(exitDeadline)) {
        final keys = _stats(server)['keys'] as Map;
        final conc = _stats(server)['concurrency'] as Map;
        if (keys['inFlight'] == 0 && conc['active'] == 0) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect((_stats(server)['keys'] as Map)['inFlight'], 0);
      expect((_stats(server)['concurrency'] as Map)['active'], 0);
      final req = _stats(server)['requests'] as Map;
      expect(req['disconnects'], greaterThanOrEqualTo(1));

      // 服务本身仍然可用
      final health = await _get(port: server.boundPort, path: '/health');
      expect(health.status, 200);
    });

    test('422 连续相同错误提前终止:不换 Key、不空转到耗尽,错误体入日志', () async {
      final fake = FakeUpstream(
        alwaysStatus: 422,
        delay: const Duration(milliseconds: 30),
      );
      await fake.start();
      addTearDown(fake.stop);
      final dir = await _keysDir(2);
      addTearDown(() => Directory(dir).delete(recursive: true));

      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 2);
      final log = LogStore();
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${fake.server.port}',
        log: log,
        maxAttempts: 10,
        retryInterval: const Duration(milliseconds: 100),
        switchKeyOnRetry: true, // 校验类错误无视此设置,不换 Key
      );
      addTearDown(server.stop);

      final r = await _post(
        port: server.boundPort,
        body: '{"model":"m","messages":[]}',
      );

      // 连续 3 次相同校验错误即提前终止(而不是 10 次全轮一遍)
      expect(r.status, 422, reason: r.body);
      expect(fake.totalRequests, 3);
      // 只用了一个 Key:校验错误与 Key 无关,换 Key 毫无意义
      expect(fake.keyAttempts.length, 1);
      // 错误体摘要已写进日志(修掉「日志只有状态码、原始报错无处可查」)
      final messages = log.entries.map((e) => e.message).join('\n');
      expect(messages, contains('上游错误体'));
      expect(messages, contains('upstream unavailable'));
      // Key 归还、闸门清空
      final keys = _stats(server)['keys'] as Map;
      expect(keys['inFlight'], 0);
      final conc = _stats(server)['concurrency'] as Map;
      expect(conc['active'], 0);
    });
  });
}

Future<({int status, String body})> _get({
  required int port,
  required String path,
}) async {
  final client = HttpClient();
  try {
    final req = await client.get('127.0.0.1', port, path);
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer sk-test-key');
    final res = await req.close();
    final text = await res.transform(utf8.decoder).join();
    return (status: res.statusCode, body: text);
  } finally {
    client.close(force: true);
  }
}
