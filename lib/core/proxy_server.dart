import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'key_pool.dart';
import 'log_store.dart';
import 'nim_catalog.dart';
import 'nim_upstream.dart';

/// 本地代理服务:对外固定地址 + 固定 API Key,对内轮换 NVIDIA Key 重试。
class ProxyServer {
  ProxyServer({
    required this.host,
    required this.port,
    required this.apiKey,
    required this.pool,
    required this.upstream,
    required this.log,
    this.modelsProvider,
    Map<String, String>? virtualModels,
  }) : virtualModels = virtualModels ?? <String, String>{};

  String host;
  int port;
  String apiKey;
  final KeyPool pool;
  final NimUpstream upstream;
  final LogStore log;

  /// /v1/models 由外部提供(带免费标记的合并结果)。
  Future<ModelRefreshResult?> Function()? modelsProvider;

  /// 虚拟模型表(别名 → 真实模型),引用传入,界面改动即时生效。
  final Map<String, String> virtualModels;

  HttpServer? _server;
  bool get isRunning => _server != null;

  final Stopwatch uptime = Stopwatch();

  // 统计
  int totalRequests = 0;
  int successRequests = 0;
  int failedRequests = 0;
  int retriedRequests = 0; // 发生过换 Key 重试的请求数
  int streamRequests = 0;

  Future<void> start() async {
    if (_server != null) return;
    _server = await HttpServer.bind(host, port, shared: false);
    uptime.start();
    log.success('代理服务已启动: http://$host:$port/v1  (固定 Key 已启用)');
    _server!.listen(_handle, onError: (e) => log.error('服务错误: $e'));
  }

  Future<void> stop() async {
    final s = _server;
    if (s == null) return;
    _server = null;
    uptime.stop();
    await s.close(force: true);
    log.info('代理服务已停止');
  }

  String get address => 'http://$host:$port/v1';

  Future<void> _handle(HttpRequest req) async {
    totalRequests++;
    final res = req.response;
    _cors(req, res);
    final path = req.uri.path;

    try {
      if (req.method == 'OPTIONS') {
        res.statusCode = 204;
        await res.close();
        return;
      }

      if (path == '/health') {
        await _json(res, 200, {'status': 'ok', 'running': isRunning});
        return;
      }

      if (path == '/' || path == '/info') {
        await _json(res, 200, {
          'name': 'nim_server',
          'baseUrl': address,
          'endpoints': [
            'POST /v1/chat/completions',
            'POST /v1/completions',
            'POST /v1/embeddings',
            'GET /v1/models',
            'GET /local/stats',
            'GET /local/free-models',
          ],
          'keysTotal': pool.keys.length,
        });
        return;
      }

      if (!_authorized(req)) {
        await _json(res, 401, {
          'error': {'message': 'invalid api key', 'type': 'auth_error'},
        });
        return;
      }

      if (path == '/local/stats') {
        await _json(res, 200, stats());
        return;
      }

      if (path == '/local/virtual-models') {
        await _json(res, 200, {'virtualModels': virtualModels});
        return;
      }

      if (path == '/local/free-models') {
        final models = await modelsProvider?.call();
        await _json(res, 200, {
          'freeModels': models?.models
              .where((m) => m.isFree)
              .map((m) => m.id)
              .toList(),
          'refreshedAt': models?.refreshedAt.toIso8601String(),
        });
        return;
      }

      if (path == '/v1/models' && req.method == 'GET') {
        final models = await modelsProvider?.call();
        await _json(res, 200, {
          'object': 'list',
          'data': models?.models.map((m) => m.toJson()).toList() ?? const [],
        });
        return;
      }

      if (path.startsWith('/v1/') || path == '/v1') {
        await _proxy(req, res, path);
        return;
      }

      await _json(res, 404, {
        'error': {'message': 'not found: $path', 'type': 'not_found'},
      });
    } catch (e, st) {
      log.error('处理请求异常 $path: $e\n$st');
      failedRequests++;
      try {
        await _json(res, 500, {
          'error': {'message': '$e', 'type': 'proxy_error'},
        });
      } catch (_) {}
    }
  }

  bool _authorized(HttpRequest req) {
    final auth = req.headers.value(HttpHeaders.authorizationHeader);
    if (auth == null) return false;
    const prefix = 'Bearer ';
    if (!auth.startsWith(prefix)) return false;
    return auth.substring(prefix.length).trim() == apiKey;
  }

  Future<void> _proxy(HttpRequest req, HttpResponse res, String path) async {
    final rawBytes = await _readBody(req);
    final rewrite = _applyVirtualModel(rawBytes);
    final bytes = rewrite.bytes;
    final headers = <String, String>{};
    req.headers.forEach((k, v) {
      if (k.toLowerCase() == 'authorization') return;
      headers[k] = v.join(',');
    });

    final isStream = _isStreamRequest(bytes, req);

    final sw = Stopwatch()..start();
    var attempts = 0;

    final result = await upstream.send(
      method: req.method,
      path: path + (req.uri.query.isNotEmpty ? '?${req.uri.query}' : ''),
      headers: headers,
      body: bytes,
      stream: isStream,
    );
    attempts = upstream.attemptsUsed;
    sw.stop();

    if (attempts > 1) retriedRequests++;

    if (result.status >= 200 && result.status < 300) {
      successRequests++;
    } else {
      failedRequests++;
    }
    if (isStream) streamRequests++;

    final desc =
        '${req.method} $path -> ${result.status} (key=${result.key.masked}, attempts=$attempts, ${sw.elapsedMilliseconds}ms${isStream ? ', stream' : ''}${rewrite.alias == null ? '' : ', 虚拟模型 ${rewrite.alias} → ${virtualModels[rewrite.alias]}'})';
    if (result.status >= 200 && result.status < 300) {
      log.info(desc);
    } else if (result.status == 429) {
      log.warn(desc);
    } else {
      log.error(desc);
    }

    res.statusCode = result.status;
    result.headers?.forEach((k, v) {
      final lk = k.toLowerCase();
      if (lk == 'content-length' ||
          lk == 'transfer-encoding' ||
          lk == 'connection') {
        return;
      }
      res.headers.set(k, v);
    });

    if (isStream && result.stream != null) {
      try {
        await for (final chunk in result.stream!) {
          res.add(chunk);
          await res.flush();
        }
      } catch (e) {
        log.error('流式转发中断 $path: $e');
      }
      await res.close();
    } else {
      if (result.bodyBytes != null) {
        res.add(result.bodyBytes!);
      }
      await res.close();
    }
  }

  /// 请求体里的 model 命中虚拟模型别名时,改写成真实模型 id。
  /// 返回 (改写后的 body, 命中的别名;未命中别名为 null)。
  ({List<int> bytes, String? alias}) _applyVirtualModel(List<int> body) {
    if (body.isEmpty || virtualModels.isEmpty) {
      return (bytes: body, alias: null);
    }
    try {
      final text = utf8.decode(body);
      if (!text.contains('"model"')) return (bytes: body, alias: null);
      final json = jsonDecode(text);
      if (json is! Map) return (bytes: body, alias: null);
      final model = json['model'];
      if (model is! String) return (bytes: body, alias: null);
      final target = virtualModels[model];
      if (target == null || target.isEmpty || target == model) {
        return (bytes: body, alias: null);
      }
      json['model'] = target;
      return (bytes: utf8.encode(jsonEncode(json)), alias: model);
    } catch (_) {
      return (bytes: body, alias: null);
    }
  }

  bool _isStreamRequest(List<int> bytes, HttpRequest req) {
    final accept = req.headers.value(HttpHeaders.acceptHeader) ?? '';
    if (accept.contains('text/event-stream')) return true;
    if (bytes.isEmpty) return false;
    final s = String.fromCharCodes(bytes.take(4096));
    return RegExp(r'"stream"\s*:\s*true').hasMatch(s);
  }

  Future<List<int>> _readBody(HttpRequest req) async {
    if (req.contentLength < 0) {
      // chunked body:流式读取后缓存
      final builder = BytesBuilder(copy: false);
      await for (final chunk in req) {
        builder.add(chunk);
      }
      return builder.takeBytes();
    }
    return await req.fold<List<int>>(
      <int>[],
      (list, chunk) => list..addAll(chunk),
    );
  }

  Map<String, dynamic> stats() => {
    'running': isRunning,
    'address': address,
    'uptimeSeconds': uptime.elapsed.inSeconds,
    'requests': {
      'total': totalRequests,
      'success': successRequests,
      'failed': failedRequests,
      'retried': retriedRequests,
      'stream': streamRequests,
    },
    'keys': pool.stats(),
  };

  void _cors(HttpRequest req, HttpResponse res) {
    res.headers.set('Access-Control-Allow-Origin', '*');
    res.headers.set(
      'Access-Control-Allow-Methods',
      'GET, POST, PUT, DELETE, OPTIONS',
    );
    res.headers.set(
      'Access-Control-Allow-Headers',
      'Authorization, Content-Type, Accept',
    );
    res.headers.set('Access-Control-Expose-Headers', 'nvcf-reqid, nvcf-status');
  }

  Future<void> _json(HttpResponse res, int status, Object body) async {
    res.statusCode = status;
    res.headers.contentType = ContentType.json;
    res.write(jsonEncodeSafe(body));
    await res.close();
  }

  static String jsonEncodeSafe(Object body) {
    try {
      return const JsonEncoder.withIndent('  ').convert(body);
    } catch (_) {
      return '{"error":"encode failed"}';
    }
  }
}
