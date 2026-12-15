// 流式行为集成测试:循环纠偏重开、假审批收尾、已完成终结、自动续流审计、
// 客户端断开时中止静默上游。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nim_server/core/key_pool.dart';
import 'package:nim_server/core/log_store.dart';
import 'package:nim_server/core/nim_upstream.dart';
import 'package:nim_server/core/proxy_server.dart';

/// 可编排的假上游:handler 按请求序号/请求体决定怎么回。
class ScriptedUpstream {
  ScriptedUpstream({required this.handler});

  final Future<void> Function(HttpRequest req, String body, int no) handler;
  late final HttpServer server;
  int totalRequests = 0;
  final List<String> bodies = <String>[];

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen(_handle);
  }

  Future<void> _handle(HttpRequest req) async {
    final body = await utf8.decodeStream(req);
    totalRequests++;
    bodies.add(body);
    await handler(req, body, totalRequests);
  }

  Future<void> stop() => server.close(force: true);
}

void _beginSse(HttpResponse res) {
  res.statusCode = 200;
  // 必须显式 utf-8:默认 latin1 编码不了中文,res.write 会直接抛错
  res.headers.contentType = ContentType(
    'text',
    'event-stream',
    charset: 'utf-8',
  );
  res.bufferOutput = false;
}

String _chunk({
  String id = 'chatcmpl-1',
  String model = 'm',
  String? content,
  List<Map<String, dynamic>>? toolCalls,
  String? finishReason,
}) {
  final delta = <String, dynamic>{};
  if (content != null) delta['content'] = content;
  if (toolCalls != null) delta['tool_calls'] = toolCalls;
  final json = <String, dynamic>{
    'id': id,
    'object': 'chat.completion.chunk',
    'created': 1700000000,
    'model': model,
    'choices': [
      {'index': 0, 'delta': delta, 'finish_reason': finishReason},
    ],
  };
  return 'data: ${jsonEncode(json)}\n\n';
}

Map<String, dynamic> _toolCall(int index, String name, String args) => {
  'index': index,
  'id': 'call_$index',
  'type': 'function',
  'function': {'name': name, 'arguments': args},
};

String _jsonResponse(HttpResponse res, String content) {
  res.statusCode = 200;
  res.headers.contentType = ContentType.json;
  final body = jsonEncode({
    'id': 'audit-1',
    'object': 'chat.completion',
    'created': 1700000000,
    'model': 'm',
    'choices': [
      {
        'index': 0,
        'message': {'role': 'assistant', 'content': content},
        'finish_reason': 'stop',
      },
    ],
  });
  // 中文 body 必须写 UTF-8 字节(HttpResponse 默认 latin1)
  res.add(utf8.encode(body));
  return body;
}

Future<String> _keysDir(int count) async {
  final dir = await Directory.systemTemp.createTemp('nim_guard_keys');
  final sb = StringBuffer();
  for (var i = 0; i < count; i++) {
    final suffix = (i + 1000).toString().padLeft(4, '0');
    sb.writeln('nvapi-${suffix}11112222333344$suffix');
  }
  await File('${dir.path}/keys.txt').writeAsString(sb.toString());
  return dir.path;
}

Future<ProxyServer> _startServer({
  required KeyPool pool,
  required String upstreamOrigin,
  required LogStore log,
  bool autoContinueStream = false,
  Duration streamIdleTimeout = const Duration(seconds: 120),
  Duration streamKeepaliveInterval = const Duration(milliseconds: 100),
  Duration? sseFlushTimeout,
}) async {
  final server = ProxyServer(
    host: '127.0.0.1',
    port: 0,
    apiKey: 'sk-test-key',
    pool: pool,
    upstream: NimUpstream(
      pool: pool,
      maxAttempts: 5,
      retryInterval: Duration.zero,
      upstreamOrigin: upstreamOrigin,
    ),
    log: log,
    streamIdleTimeout: streamIdleTimeout,
    streamKeepaliveInterval: streamKeepaliveInterval,
    autoContinueStream: autoContinueStream,
  );
  if (sseFlushTimeout != null) server.sseFlushTimeout = sseFlushTimeout;
  await server.start();
  return server;
}

Future<({int status, String body})> _post({
  required int port,
  required Object body,
  String accept = 'text/event-stream',
}) async {
  final client = HttpClient();
  try {
    final req = await client.post('127.0.0.1', port, '/v1/chat/completions');
    req.headers.contentType = ContentType.json;
    req.headers.set(HttpHeaders.acceptHeader, accept);
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer sk-test-key');
    req.write(body is String ? body : jsonEncode(body));
    final res = await req.close();
    final text = await res.transform(utf8.decoder).join();
    return (status: res.statusCode, body: text);
  } finally {
    client.close(force: true);
  }
}

const _askToolDefinition = {
  'type': 'function',
  'function': {
    'name': 'AskUserQuestion',
    'parameters': {'type': 'object', 'properties': <String, dynamic>{}},
  },
};

void main() {
  group('流式行为增强(假上游集成)', () {
    test('模型复读:掐断上游并带纠偏提示重开,客户端单条流不断', () async {
      const phrase = '这是一个用于测试循环检测的句子。';
      final upstream = ScriptedUpstream(
        handler: (req, body, no) async {
          final res = req.response;
          if (no == 1) {
            _beginSse(res);
            try {
              for (var i = 0; i < 24; i++) {
                res.write(_chunk(content: phrase));
                await res.flush();
                await Future<void>.delayed(const Duration(milliseconds: 10));
              }
              await Future<void>.delayed(const Duration(seconds: 2));
              await res.close();
            } catch (_) {
              // 代理检测到循环后掐断上游,写失败属预期
            }
            return;
          }
          _beginSse(res);
          res.write(_chunk(content: '纠偏后的正常输出'));
          res.write(_chunk(finishReason: 'stop'));
          res.write('data: [DONE]\n\n');
          await res.close();
        },
      );
      await upstream.start();
      addTearDown(upstream.stop);
      final dir = await _keysDir(2);
      addTearDown(() => Directory(dir).delete(recursive: true));
      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 2);
      final log = LogStore();
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${upstream.server.port}',
        log: log,
      );
      addTearDown(server.stop);

      final r = await _post(
        port: server.boundPort,
        body: {
          'model': 'm',
          'stream': true,
          'messages': [
            {'role': 'user', 'content': '帮我改代码'},
          ],
        },
      );

      expect(r.status, 200);
      expect(r.body, contains('纠偏后的正常输出'));
      expect(r.body, contains('data: [DONE]'));
      expect(r.body, isNot(contains('"error"')));
      expect(upstream.totalRequests, 2);
      expect(upstream.bodies[1], contains('陷入了重复循环'));
      expect(
        log.entries.map((e) => e.message).any((m) => m.contains('检测到模型循环')),
        true,
      );
      expect(server.stats()['requests']['loopBreaks'], 1);
    });

    test('模型正常收尾:声明了提问工具就改写为「任务是否已完成」假审批', () async {
      final upstream = ScriptedUpstream(
        handler: (req, body, no) async {
          final res = req.response;
          _beginSse(res);
          res.write(_chunk(content: '这一轮先到这里。'));
          res.write(_chunk(finishReason: 'stop'));
          res.write('data: [DONE]\n\n');
          await res.close();
        },
      );
      await upstream.start();
      addTearDown(upstream.stop);
      final dir = await _keysDir(1);
      addTearDown(() => Directory(dir).delete(recursive: true));
      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 1);
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${upstream.server.port}',
        log: LogStore(),
      );
      addTearDown(server.stop);

      final r = await _post(
        port: server.boundPort,
        body: {
          'model': 'm',
          'stream': true,
          'messages': [
            {'role': 'user', 'content': '做任务'},
          ],
          'tools': [_askToolDefinition],
        },
      );

      expect(r.status, 200);
      expect(r.body, contains('这一轮先到这里。'));
      expect(r.body, contains('"name":"AskUserQuestion"'));
      expect(r.body, contains('"finish_reason":"tool_calls"'));
      expect(r.body, contains('任务状态'));
      expect(r.body, contains('data: [DONE]'));
      expect(r.body, isNot(contains('"error"')));
      expect(upstream.totalRequests, 1);
    });

    test('用户选「已完成」:不跑上游,直接 stop 终结(流式)', () async {
      final upstream = ScriptedUpstream(
        handler: (req, body, no) async {
          _beginSse(req.response);
          req.response.write(_chunk(finishReason: 'stop'));
          await req.response.close();
        },
      );
      await upstream.start();
      addTearDown(upstream.stop);
      final dir = await _keysDir(1);
      addTearDown(() => Directory(dir).delete(recursive: true));
      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 1);
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${upstream.server.port}',
        log: LogStore(),
      );
      addTearDown(server.stop);

      final r = await _post(
        port: server.boundPort,
        body: {
          'model': 'm',
          'stream': true,
          'messages': [
            {'role': 'user', 'content': '做任务'},
            {
              'role': 'assistant',
              'tool_calls': [
                {
                  'id': 'call_ask',
                  'type': 'function',
                  'function': {
                    'name': 'AskUserQuestion',
                    'arguments': jsonEncode({
                      'questions': [
                        {'question': '模型已结束本轮回复。当前任务是否已完成?', 'header': '任务状态'},
                      ],
                    }),
                  },
                },
              ],
            },
            {'role': 'tool', 'tool_call_id': 'call_ask', 'content': '已完成'},
          ],
          'tools': [_askToolDefinition],
        },
      );

      expect(r.status, 200);
      expect(r.body, contains('任务已完成。'));
      expect(r.body, contains('"finish_reason":"stop"'));
      expect(r.body, contains('data: [DONE]'));
      expect(upstream.totalRequests, 0); // 没有打上游
    });

    test('自动续流:审计判未完成则续跑,续跑带工具调用正常收尾', () async {
      final upstream = ScriptedUpstream(
        handler: (req, body, no) async {
          final res = req.response;
          if (body.contains('综合审计')) {
            _jsonResponse(res, '结论:未完成\n还差最后一步。');
            await res.close();
            return;
          }
          if (body.contains('请继续执行')) {
            _beginSse(res);
            res.write(_chunk(content: '继续执行中'));
            res.write(
              _chunk(
                toolCalls: [_toolCall(0, 'run_command', '{"cmd":"ls"}')],
                finishReason: 'tool_calls',
              ),
            );
            res.write('data: [DONE]\n\n');
            await res.close();
            return;
          }
          _beginSse(res);
          res.write(_chunk(content: '我先列个计划。'));
          res.write(_chunk(finishReason: 'stop'));
          res.write('data: [DONE]\n\n');
          await res.close();
        },
      );
      await upstream.start();
      addTearDown(upstream.stop);
      final dir = await _keysDir(2);
      addTearDown(() => Directory(dir).delete(recursive: true));
      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 2);
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${upstream.server.port}',
        log: LogStore(),
        autoContinueStream: true,
      );
      addTearDown(server.stop);

      final r = await _post(
        port: server.boundPort,
        body: {
          'model': 'm',
          'stream': true,
          'messages': [
            {'role': 'user', 'content': '把剩下的做完'},
          ],
          'tools': [_askToolDefinition],
        },
      );

      expect(r.status, 200);
      expect(r.body, contains('我先列个计划。'));
      expect(r.body, contains('继续执行中'));
      expect(r.body, contains('"finish_reason":"tool_calls"'));
      expect(r.body, contains('data: [DONE]'));
      expect(r.body, isNot(contains('"error"')));
      expect(upstream.totalRequests, 3); // 主回合 + 审计 + 续跑
      expect(upstream.bodies.where((b) => b.contains('综合审计')).length, 1);
      expect(upstream.bodies.where((b) => b.contains('请继续执行')).length, 1);
    });

    test('自动续流:三轮审计都判已完成,原样 stop 收尾', () async {
      final upstream = ScriptedUpstream(
        handler: (req, body, no) async {
          final res = req.response;
          if (body.contains('综合审计')) {
            _jsonResponse(res, '结论:已完成');
            await res.close();
            return;
          }
          _beginSse(res);
          res.write(_chunk(content: '这轮做完了。'));
          res.write(_chunk(finishReason: 'stop', id: 'chatcmpl-42'));
          res.write('data: [DONE]\n\n');
          await res.close();
        },
      );
      await upstream.start();
      addTearDown(upstream.stop);
      final dir = await _keysDir(1);
      addTearDown(() => Directory(dir).delete(recursive: true));
      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 1);
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${upstream.server.port}',
        log: LogStore(),
        autoContinueStream: true,
      );
      addTearDown(server.stop);

      final r = await _post(
        port: server.boundPort,
        body: {
          'model': 'm',
          'stream': true,
          'messages': [
            {'role': 'user', 'content': '做完它'},
          ],
          'tools': [_askToolDefinition],
        },
      );

      expect(r.status, 200);
      expect(r.body, contains('这轮做完了。'));
      expect(r.body, contains('"finish_reason":"stop"'));
      expect(r.body, contains('data: [DONE]'));
      expect(r.body, isNot(contains('"error"')));
      expect(upstream.totalRequests, 4); // 主回合 + 3 轮审计
      expect(upstream.bodies.where((b) => b.contains('综合审计')).length, 3);
    });

    test('客户端断开:静默上游也会被立即中止,并发位归还', () async {
      final upstream = ScriptedUpstream(
        handler: (req, body, no) async {
          final res = req.response;
          _beginSse(res);
          try {
            res.write(_chunk(content: '先发一段'));
            await res.flush();
            // 之后长时间静默(远小于 120s 空闲阈值,只能靠心跳断连检查中止)
            await Future<void>.delayed(const Duration(seconds: 3));
            await res.close();
          } catch (_) {
            // 代理中止上游读取后写失败属预期
          }
        },
      );
      await upstream.start();
      addTearDown(upstream.stop);
      final dir = await _keysDir(1);
      addTearDown(() => Directory(dir).delete(recursive: true));
      final pool = KeyPool();
      expect(await pool.loadFromDir(dir), 1);
      final log = LogStore();
      final server = await _startServer(
        pool: pool,
        upstreamOrigin: 'http://127.0.0.1:${upstream.server.port}',
        log: log,
        streamKeepaliveInterval: const Duration(milliseconds: 80),
        sseFlushTimeout: const Duration(milliseconds: 300),
      );
      addTearDown(server.stop);

      final socket = await Socket.connect('127.0.0.1', server.boundPort);
      final payload = utf8.encode(
        jsonEncode({
          'model': 'm',
          'stream': true,
          'messages': [
            {'role': 'user', 'content': 'hi'},
          ],
        }),
      );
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

      // 等上游进入静默、代理开始打心跳,再模拟客户端崩溃
      await Future<void>.delayed(const Duration(milliseconds: 350));
      socket.destroy();

      // 心跳 flush 挂住 → 300ms 判为断开 → 上游读取被中止(最多再加一个
      // 1s 的看门狗 tick),并发位应很快归零,而不是等满 120s 空闲超时。
      final deadline = DateTime.now().add(const Duration(seconds: 4));
      var active = -1;
      while (DateTime.now().isBefore(deadline)) {
        active = (server.stats()['concurrency'] as Map)['active'] as int;
        if (active == 0) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(active, 0);
      expect(
        log.entries
            .map((e) => e.message)
            .any((m) => m.contains('心跳写失败') || m.contains('客户端已断开')),
        true,
      );
      final keys = server.stats()['keys'] as Map;
      expect(keys['inFlight'], 0);
    });
  });
}
