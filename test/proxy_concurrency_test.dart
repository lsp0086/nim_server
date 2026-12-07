// 并发集成测试:本地假上游 + 真实 ProxyServer,验证并发语义。
//   - 并发下每个请求的 attempts 独立(旧的共享实例字段会串号,导致
//     retriedRequests 少计——这里 429+重试 场景全 200 且全部计入重试);
//   - Key 在途调度把请求摊到多个 Key;
//   - 全局闸门限制同时在上游的请求数,池满时快速回 429;
//   - 上游流空闲看门狗会中断挂死的转发;
//   - 重试策略:非 200 全部重试到耗尽 / 关闭换 Key 时同 Key 重试 /
//     429 始终强制换 Key / 重试间隔期间流式心跳保活。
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

/// SSE 假上游:立即发第一块,隔 idleGap 才发第二块(用于空闲看门狗测试)。
class SlowStreamUpstream {
  SlowStreamUpstream({required this.idleGap});

  final Duration idleGap;
  late final HttpServer server;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen(_handle);
  }

  Future<void> _handle(HttpRequest req) async {
    await req.drain<void>();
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
      // 代理可能已中断转发,写失败属预期
    }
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

    test('上游流空闲挂死:看门狗中断转发,不再占住连接', () async {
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
        streamIdleTimeout: const Duration(milliseconds: 250),
      );
      addTearDown(server.stop);

      final chunks = <String>[];
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final req = await client.post(
        '127.0.0.1',
        server.boundPort,
        '/v1/chat/completions',
      );
      req.headers.contentType = ContentType.json;
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer sk-test-key');
      req.write('{"model":"m","stream":true}');
      final res = await req.close();
      expect(res.statusCode, 200);
      await for (final chunk in res.transform(utf8.decoder)) {
        chunks.add(chunk);
      }
      final received = chunks.join();
      expect(received, contains('"i":1')); // 第一块已透传
      expect(received, isNot(contains('"i":2'))); // 挂死后的第二块没有
      // 服务端记录了中断原因
      expect(
        log.entries.map((e) => e.message).any((m) => m.contains('空闲超时')),
        true,
      );
      // 服务本身仍然可用
      final health = await _get(port: server.boundPort, path: '/health');
      expect(health.status, 200);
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
