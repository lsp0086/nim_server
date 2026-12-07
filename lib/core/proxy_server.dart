import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'key_pool.dart';
import 'log_store.dart';
import 'nim_catalog.dart';
import 'nim_upstream.dart';

/// 极简并发闸门:Dart 单隔离无信号量原语,用计数器 + FIFO 等待队列实现。
/// 限制同时向上游发起的请求数,超限时排队等待;等待超过 wait 仍未准入的
/// 请求会被调用方快速拒绝(429),避免连接/FD 无限增长拖垮整个服务。
class RequestGate {
  RequestGate(this.limit);

  int limit;
  int _active = 0;
  final List<Completer<bool>> _waiting = [];

  int get active => _active;
  int get waiting => _waiting.length;

  /// 立即准入或排队;返回 false 表示等待超时,调用方应拒绝该请求。
  Future<bool> acquire({Duration wait = const Duration(seconds: 15)}) {
    if (_active < limit) {
      _active++;
      return Future.value(true);
    }
    final c = Completer<bool>();
    _waiting.add(c);
    Timer(wait, () {
      if (!c.isCompleted) {
        _waiting.remove(c);
        c.complete(false);
      }
    });
    return c.future;
  }

  void release() {
    if (_active > 0) _active--;
    // FIFO:每次释放放行一个等待者(若已完成(已超时被跳过)则继续找下一个)
    while (_active < limit && _waiting.isNotEmpty) {
      final c = _waiting.removeAt(0);
      if (!c.isCompleted) {
        _active++;
        c.complete(true);
        return;
      }
    }
  }
}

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
    int maxConcurrentRequests = 64,
    this.streamIdleTimeout = const Duration(seconds: 120),
    this.streamKeepaliveInterval = const Duration(seconds: 15),
    Map<String, String>? virtualModels,
  }) : _gate = RequestGate(maxConcurrentRequests.clamp(1, 2000)),
       _maxConcurrentRequests = maxConcurrentRequests.clamp(1, 2000),
       virtualModels = virtualModels ?? <String, String>{};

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

  final RequestGate _gate;
  int _overloadRejected = 0;

  int _maxConcurrentRequests = 64;

  /// 同时向上游转发的最大请求数(界面改动即时生效,闸门同步收紧/放宽)。
  int get maxConcurrentRequests => _maxConcurrentRequests;

  set maxConcurrentRequests(int v) {
    _maxConcurrentRequests = v.clamp(1, 2000);
    _gate.limit = _maxConcurrentRequests;
  }

  /// 上游流(SSE/分批响应)空闲超过该时长没有新数据即中断转发,
  /// 防止上游挂死在半途占住连接。默认 120s。
  Duration streamIdleTimeout = const Duration(seconds: 120);

  /// 流式响应的"虚假心跳"间隔:超过该时长没有向客户端写出任何字节时,
  /// 主动插入一条 SSE 注释(`: keepalive`,所有 SSE 解析器都忽略)。
  /// 上游还在换 Key 重试 / 模型排队 / 长思考首字节迟迟不来时,客户端
  /// 也能持续收到字节,读超时被反复重置,IDE 才会继续等而不是断开。
  /// 仅对 stream 请求生效(非流式注入字节会破坏 JSON body)。设为
  /// Duration.zero 关闭。
  Duration streamKeepaliveInterval = const Duration(seconds: 15);

  /// 并发已满时单个请求的排队等待秒数,超过则明确回 429(快速失败)。
  int overloadWaitSeconds = 20;

  HttpServer? _server;
  bool get isRunning => _server != null;

  /// 实际监听端口(传入 0 时由系统分配)。
  int get boundPort => _server?.port ?? port;

  final Stopwatch uptime = Stopwatch();

  // 统计
  int totalRequests = 0;
  int successRequests = 0;
  int failedRequests = 0;
  int retriedRequests = 0; // 发生过换 Key 重试的请求数
  int streamRequests = 0;
  int keepaliveSent = 0; // 发出的虚假心跳条数(SSE 注释)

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
    // 并发闸门:限制同时在上途的请求数。本地接口(/health 等)不走这里,
    // 池满时等待 overloadWait 后明确回 429,而不是无限堆积连接。
    final admitted = await _gate.acquire(
      wait: Duration(seconds: overloadWaitSeconds),
    );
    if (!admitted) {
      failedRequests++;
      _overloadRejected++;
      log.warn(
        '并发已满(在途 ${_gate.active}/$maxConcurrentRequests,'
        '排队 ${_gate.waiting}),拒绝: ${req.method} $path',
      );
      await _json(res, 429, {
        'error': {
          'message': 'server busy: too many concurrent upstream requests',
          'type': 'rate_limit_error',
        },
      });
      return;
    }
    try {
      await _proxyInner(req, res, path);
    } finally {
      _gate.release();
    }
  }

  Future<void> _proxyInner(HttpRequest req, HttpResponse res, String path) async {
    final totalSw = Stopwatch()..start(); // 全流程:上传 → 上游 → 转发回客户端
    final uploadSw = Stopwatch()..start(); // 读客户端请求体(上传)耗时
    final rawBytes = await _readBody(req);
    uploadSw.stop();
    final rewrite = _applyVirtualModel(rawBytes);
    final bytes = rewrite.bytes;
    final headers = <String, String>{};
    req.headers.forEach((k, v) {
      if (k.toLowerCase() == 'authorization') return;
      headers[k] = v.join(',');
    });

    final isStream = _isStreamRequest(bytes, req);

    // 流式请求:先把 SSE 响应头刷给客户端,再去等上游。否则上游换 Key
    // 重试 / 排队 / 模型长思考的首字节迟迟不来时,客户端一个字节都收
    // 不到,IDE 会直接判定连接超时而放弃等待。
    Timer? keepalive;
    if (isStream) {
      res.statusCode = 200;
      res.headers.contentType = ContentType('text', 'event-stream', charset: 'utf8');
      res.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      res.headers.set('X-Accel-Buffering', 'no'); // 防反向代理把整段攒起来
      // 关闭响应输出缓冲:否则 dart:io 会把小 chunk 攒到 ~8KB 边界
      //(或直到 close)才发给客户端,SSE 事件会成"突发"而不是逐条到达。
      // 注意:必须在写出响应头之前设置。
      res.bufferOutput = false;
      await res.flush();
      keepalive = _startKeepalive(res);
    }

    final sw = Stopwatch()..start();

    final result = await upstream.send(
      method: req.method,
      path: path + (req.uri.query.isNotEmpty ? '?${req.uri.query}' : ''),
      headers: headers,
      body: bytes,
      stream: isStream,
    );
    // attempts 随本次结果返回,多请求并发时各自独立、不会串号
    final attempts = result.attempts;
    sw.stop();

    // 上游返回之后才开始的回程计时:流式请求把它和上游响应分开量,
    // 否则整段模型生成时长会被算进"转发",日志看起来像转发在拖时间。
    final downSw = Stopwatch()..start();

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

    try {
      if (isStream) {
        // 响应头已在等上游前提交,状态码不能再改:
        // 2xx 逐块透传(SSE 与非 SSE 同路);非 2xx 用 SSE 错误事件 +
        // [DONE] 收尾——客户端拿到的是格式合法的虚假返回,而不是一个
        // 没有下文的挂死连接。
        if (result.stream != null) {
          // 空闲看门狗:超过 streamIdleTimeout 没有新数据就中断,
          // 避免上游挂死占住连接。
          final body = result.stream!.timeout(
            streamIdleTimeout,
            onTimeout: (sink) => sink.addError(
              TimeoutException('上游流空闲超过 ${streamIdleTimeout.inSeconds}s'),
            ),
          );
          await for (final chunk in body) {
            res.add(chunk);
            await res.flush();
          }
        } else {
          res.write(_streamErrorEvent(result.status, result.bodyBytes));
          res.write('data: [DONE]\n\n');
          await res.flush();
        }
      } else {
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
        if (result.bodyBytes != null) {
          res.add(result.bodyBytes!);
        }
      }
      await res.close();
    } on TimeoutException catch (e) {
      log.error('上游流中断(空闲超时) $path: $e');
      await _closeQuietly(res);
    } catch (e) {
      log.error('流式转发中断 $path: $e');
      await _closeQuietly(res);
    }
    keepalive?.cancel();
    totalSw.stop();
    downSw.stop();
    log.info(
      '$path 完成: 总计 ${totalSw.elapsedMilliseconds}ms '
      '(上传 ${uploadSw.elapsedMilliseconds}ms, '
      '${isStream ? '上游首字节' : '上游响应'} ${sw.elapsedMilliseconds}ms, '
      '${isStream ? '生成+回写' : '回写'} ${downSw.elapsedMilliseconds}ms)',
    );
  }

  /// 流式响应的虚假心跳:定期向客户端写一条 SSE 注释行。注释以冒号开头,
  /// 所有 SSE 解析器都应忽略——作用只是让对端持续收到字节、读超时不断
  /// 重置(首字节迟迟不来 / 生成中途长停顿时 IDE 才不会断开)。
  Timer? _startKeepalive(HttpResponse res) {
    final interval = streamKeepaliveInterval;
    if (interval <= Duration.zero) return null;
    return Timer.periodic(interval, (t) {
      try {
        keepaliveSent++;
        res.write(_sseKeepalive);
        res.flush();
      } catch (_) {
        // 写失败说明响应已不可用:顺手停掉,避免空转
        t.cancel();
      }
    });
  }

  static const _sseKeepalive = ': keepalive\n\n';

  /// 响应头已提前提交(流式)时无法再用状态码表达失败:把真实失败原因
  /// 包成一条 SSE 错误事件(客户端收到格式合法的结束),调用方再补
  /// [DONE]。upstream 错误体截断嵌入 detail,jsonEncode 保证单行。
  static String _streamErrorEvent(int status, List<int>? upstreamBody) {
    var detail = '';
    if (upstreamBody != null && upstreamBody.isNotEmpty) {
      try {
        detail = utf8.decode(upstreamBody);
      } catch (_) {
        detail = '';
      }
      if (detail.length > 400) detail = '${detail.substring(0, 400)}...';
    }
    final map = <String, dynamic>{
      'error': {
        'message': 'upstream error $status',
        'type': 'upstream_error',
        'code': status,
        if (detail.isNotEmpty) 'detail': detail,
      },
    };
    return 'data: ${jsonEncode(map)}\n\n';
  }

  static Future<void> _closeQuietly(HttpResponse res) async {
    try {
      await res.close();
    } catch (_) {
      // 对端已断开等情况:关闭失败无需再抛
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
    // BytesBuilder 顺序追加,避免 list..addAll(chunk) 反复整体拷贝(大 body 时 O(n²))
    final builder = BytesBuilder(copy: false);
    await for (final chunk in req) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  Map<String, dynamic> stats() => {
    'running': isRunning,
    'address': address,
    'uptimeSeconds': uptime.elapsed.inSeconds,
    'concurrency': {
      'active': _gate.active,
      'max': maxConcurrentRequests,
      'waiting': _gate.waiting,
      'overloadRejected': _overloadRejected,
    },
    'requests': {
      'total': totalRequests,
      'success': successRequests,
      'failed': failedRequests,
      'retried': retriedRequests,
      'stream': streamRequests,
      'keepalive': keepaliveSent,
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
