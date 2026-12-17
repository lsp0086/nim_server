import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'app_paths.dart';
import 'key_pool.dart';
import 'client_link.dart';
import 'log_store.dart';
import 'nim_catalog.dart';
import 'nim_upstream.dart';
import 'sse_monitor.dart';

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

/// 单个客户端请求的会话。客户端断开(心跳/回写失败、res.done 报错)与
/// 服务停止都会触发取消,让上游重试等待/在途流立即停下。
class _ClientSession {
  _ClientSession(this.label);

  final String label;
  final RequestCancellation cancel = RequestCancellation();
  final Completer<void> done = Completer<void>();

  bool get isCancelled => cancel.isCancelled;
  Future<void> get whenCancelled => cancel.whenCancelled;
  String get reason => cancel.reason ?? '请求已取消';

  void abort(String reason) => cancel.cancel(reason);

  void finish() {
    if (!done.isCompleted) done.complete();
  }
}

/// 请求体里与流语义相关的信息(解析失败时为 null)。
class _RequestMeta {
  _RequestMeta({
    required this.json,
    required this.model,
    required this.toolCount,
    required this.askTool,
  });

  final Map<String, dynamic>? json;
  final String model;
  final int toolCount;

  /// 客户端声明的「提问」工具名(如 Trae 的 AskUserQuestion),流中断时
  /// 可以伪造一次工具调用,把「任务是否已完成」问给用户。
  final String? askTool;
}

/// 一段上游流的转发状态:监视器 + 被扣住的收尾事件 + 其后的残余事件。
class _StreamSegment {
  _StreamSegment(this.monitor);

  final OpenAiStreamMonitor monitor;
  String? heldEvent;
  final List<String> after = <String>[];

  bool get held => heldEvent != null;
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
    this.streamKeepaliveInterval = const Duration(seconds: 2),
    this.autoContinueStream = false,
    this.dumpBlockedBody = false,
    Map<String, String>? virtualModels,
    Map<String, List<String>>? switchOptionsByAlias,
    Map<String, int>? switchActiveByAlias,
    this.onModelSwitched,
  }) : _gate = RequestGate(maxConcurrentRequests.clamp(1, 2000)),
       _maxConcurrentRequests = maxConcurrentRequests.clamp(1, 2000),
       virtualModels = virtualModels ?? <String, String>{},
       switchOptionsByAlias = switchOptionsByAlias ?? <String, List<String>>{},
       switchActiveByAlias = switchActiveByAlias ?? <String, int>{};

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

  /// 切换候选表(别名 → 候选真实模型列表),引用传入。
  final Map<String, List<String>> switchOptionsByAlias;

  /// 各可切换别名当前停靠下标,引用传入。
  final Map<String, int> switchActiveByAlias;

  /// 模型切换回调(供界面刷新 / 持久化)。
  void Function(String alias, String from, String to)? onModelSwitched;

  /// 自动续流:流式收尾不再弹用户确认(假审批),改由 AI 连审 3 轮;
  /// 任一轮判未完成就自动续跑拼接(最多 2 轮),三轮全过才收尾。
  bool autoContinueStream;

  /// 内容安全拦截转储开关(配置/界面同步,默认关)。关闭时 _dumpBlockedBody
  /// 直接返回、不写请求体文件;转储含完整对话与系统提示,属敏感诊断数据。
  bool dumpBlockedBody;

  final RequestGate _gate;
  int _overloadRejected = 0;

  int _maxConcurrentRequests = 64;

  /// 同时向上游转发的最大请求数(界面改动即时生效,闸门同步收紧/放宽)。
  int get maxConcurrentRequests => _maxConcurrentRequests;

  set maxConcurrentRequests(int v) {
    _maxConcurrentRequests = v.clamp(1, 2000);
    _gate.limit = _maxConcurrentRequests;
  }

  /// 上游流(SSE/分批响应)空闲超过该时长没有新数据即视为"假死":
  /// 只丢弃该上游连接并原样重开新流(新内容继续追加),客户端连接
  /// 始终不断、由心跳保活。默认 120s;设为 Duration.zero 关闭判定。
  Duration streamIdleTimeout = const Duration(seconds: 120);

  /// 流式响应的"虚假心跳"间隔:超过该时长没有向客户端写出任何字节时,
  /// 主动插入一条 SSE 注释(`: keepalive`,所有 SSE 解析器都忽略)。
  /// 上游还在换 Key 重试 / 模型排队 / 长思考首字节迟迟不来时,客户端
  /// 也能持续收到字节,读超时被反复重置,IDE 才会继续等而不是断开。
  /// 仅对 stream 请求生效(非流式注入字节会破坏 JSON body)。设为
  /// Duration.zero 关闭。2s 一次:部分客户端(如 Trae 自定义模型)按
  /// 「最近一次收到数据」计读空闲超时,间隔太大仍会被判断流。
  Duration streamKeepaliveInterval = const Duration(seconds: 2);

  /// 并发已满时单个请求的排队等待秒数,超过则明确回 429(快速失败)。
  int overloadWaitSeconds = 20;

  /// 单次 SSE 写 + flush 的最长时间:客户端静默断开时底层 flush 可能永远
  /// 不完成,超时即判定客户端已断开,停止上游重试并释放并发。
  Duration sseFlushTimeout = ClientLink.defaultFlushTimeout;

  HttpServer? _server;
  bool get isRunning => _server != null;

  /// 正在停止:此窗口内新进入的代理请求直接取消,不再发起上游调用。
  bool _stopping = false;

  /// 在途客户端请求会话(用于停止服务时统一取消/等待退出)。
  final Set<_ClientSession> _sessions = <_ClientSession>{};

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
  int loopBreaks = 0; // 检测到模型循环并掐断上游的次数
  int clientDisconnects = 0; // 读侧感知到客户端断开并中止重试的次数

  Future<void> start() async {
    if (_server != null) return;
    _stopping = false;
    _server = await HttpServer.bind(host, port, shared: false);
    uptime.start();
    log.success('代理服务已启动: http://$host:$port/v1  (固定 Key 已启用)');
    _server!.listen(_handle, onError: (e) => log.error('服务错误: $e'));
  }

  Future<void> stop() async {
    final s = _server;
    if (s == null) return;
    _server = null;
    _stopping = true;
    uptime.stop();

    // 1. 取消所有在途会话:中断重试等待与在途上游流,让处理协程尽快退出,
    //    而不是继续对着已停止的服务空转/重试。
    final sessions = _sessions.toList(growable: false);
    for (final session in sessions) {
      session.abort('服务停止');
    }
    // 2. 强制断开所有上游连接(含仍在建立中的),避免残留连接拖住进程;
    //    上游客户端会自动换新,服务重启后可继续使用。
    upstream.abortAll();
    // 3. 强制关闭监听套接字与所有客户端连接。
    await s.close(force: true);
    // 4. 等请求协程收尾(取消后应立即退出;3 秒兜底,个别卡死也不拖住停止)。
    if (sessions.isNotEmpty) {
      await Future.any<void>([
        Future.wait<void>(sessions.map((x) => x.done.future)),
        Future<void>.delayed(const Duration(seconds: 3)),
      ]);
    }
    log.info('代理服务已停止(已终止 ${sessions.length} 个在途连接)');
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
    final session = _ClientSession('${req.method} $path');
    _sessions.add(session);
    // 停止过程中刚被接受的请求:直接取消,不再发起上游调用
    if (_stopping) session.abort('服务停止');

    final totalSw = Stopwatch()..start(); // 全流程:上传 → 上游 → 转发回客户端
    final uploadSw = Stopwatch()..start(); // 读客户端请求体(上传)耗时
    Timer? keepalive;
    ClientLink? link;
    var gateAcquired = false;
    try {
      final rawBytes = await _readBody(req);
      uploadSw.stop();

      // 接管客户端连接(client_link.dart):读侧监听对端 FIN/RST,可靠感知
      // 断开;写侧手写 HTTP 响应,写失败/挂起真实可测。dart:io 的 HTTP 层
      // 对断开是静默的(res.done 不完成、写瞬间假成功),不接管就无法在
      // 客户端离开后停止上游重试(实测:IDE 断开后 422 重试风暴照跑 50 次)。
      link = await ClientLink.attach(
        res,
        flushTimeout: sseFlushTimeout,
        chunked: req.protocolVersion != 'HTTP/1.0',
        onGone: () {
          if (session.isCancelled || session.done.isCompleted) return;
          clientDisconnects++;
          // 读侧感知(FIN/RST)或写侧失败统一走这里:留下断连痕迹,
          // 上层(发送循环/心跳)看到会话取消后立即停止重试与在途流。
          log.warn('${session.label} 客户端连接已断开,停止上游重试/在途流');
          session.abort('客户端连接已断开');
        },
      );
      if (link == null) {
        log.error('客户端连接接管失败,放弃 ${req.method} $path');
        session.abort('连接接管失败');
        return;
      }

      final rewrite = _applyVirtualModel(rawBytes);
      final headers = <String, String>{};
      req.headers.forEach((k, v) {
        if (k.toLowerCase() == 'authorization') return;
        headers[k] = v.join(',');
      });
      final isStream = _isStreamRequest(rewrite.bytes, req);

      // 流式请求:从收到请求这一刻起就提交 SSE 响应头并持续发等待帧(心跳)。
      // 排队等并发闸门 / 等上游首字节 / 换 Key 重试 / 中途重开期间,客户端
      // 始终有字节可收,不会因为长时间静默而判定超时。
      if (isStream) {
        // 头提交失败只说明客户端已断开:继续往下走,由读侧断开监听与
        // 心跳/回写失败确认后收尾(与旧实现行为一致)。
        await link.writeHead(200, {
          'content-type': 'text/event-stream; charset=utf-8',
          'cache-control': 'no-cache',
          'x-accel-buffering': 'no', // 防反向代理把整段攒起来
        }, chunked: true);
        keepalive = _startKeepalive(link.write, session);
      }

      // 并发闸门:限制同时在上途的请求数。本地接口(/health 等)不走这里,
      // 池满时等待 overloadWait 后明确回 429,而不是无限堆积连接。
      // 等待期间若客户端断开/服务停止,立即放弃;迟到的许可马上归还。
      var gateConsumed = false;
      final acquireFuture = _gate
          .acquire(wait: Duration(seconds: overloadWaitSeconds))
          .then<bool>((ok) {
            if (!gateConsumed) {
              gateConsumed = true;
              return ok;
            }
            if (ok) _gate.release();
            return false;
          });
      final admitted = await Future.any<bool>([
        acquireFuture,
        session.whenCancelled.then<bool>((_) {
          gateConsumed = true;
          return false;
        }),
      ]);
      if (!admitted) {
        if (session.isCancelled) {
          // 服务停止/客户端断开:对端可能已不在,不再写任何响应
          log.info('${session.label} ${session.reason},放弃排队请求');
          link.abort();
          return;
        }
        failedRequests++;
        _overloadRejected++;
        keepalive?.cancel();
        log.warn(
          '并发已满(在途 ${_gate.active}/$maxConcurrentRequests,'
          '排队 ${_gate.waiting}),拒绝: ${req.method} $path',
        );
        if (isStream) {
          // 响应头已提交,状态码改不了:用 in-band SSE 错误事件收尾
          await link.write(
            _streamErrorEvent(
              429,
              utf8.encode(
                jsonEncode({
                  'error': 'server busy: too many concurrent upstream requests',
                }),
              ),
            ),
          );
          await link.write('data: [DONE]\n\n');
          await link.finish();
        } else {
          await link.writeJson(429, {
            'error': {
              'message': 'server busy: too many concurrent upstream requests',
              'type': 'rate_limit_error',
            },
          });
        }
        return;
      }
      gateAcquired = true;

      await _proxyInner(
        req,
        link,
        path,
        rewrite: rewrite,
        headers: headers,
        isStream: isStream,
        totalSw: totalSw,
        uploadSw: uploadSw,
        session: session,
      );
    } finally {
      keepalive?.cancel();
      if (gateAcquired) _gate.release();
      // 响应未收尾(断开/异常兜底):强制断开,不留半死连接。
      // 正常路径 finish() 已优雅关闭,这里不会命中。
      if (link != null && !link.finished) link.abort();
      _sessions.remove(session);
      session.finish();
    }
  }

  Future<void> _proxyInner(
    HttpRequest req,
    ClientLink link,
    String path, {
    required ({List<int> bytes, String? alias}) rewrite,
    required Map<String, String> headers,
    required bool isStream,
    required Stopwatch totalSw,
    required Stopwatch uploadSw,
    required _ClientSession session,
  }) async {
    if (isStream) {
      await _proxyStream(
        req,
        path,
        rewrite: rewrite,
        headers: headers,
        totalSw: totalSw,
        uploadSw: uploadSw,
        session: session,
        writer: link,
      );
    } else {
      await _proxyNonStream(
        req,
        path,
        rewrite: rewrite,
        headers: headers,
        totalSw: totalSw,
        uploadSw: uploadSw,
        session: session,
        link: link,
      );
    }
  }

  /// 流式分支:客户端连接一旦建立就不再因上游问题断开。
  ///  - 上游假死(空闲超过 streamIdleTimeout)/断流:丢弃该上游连接并重开;
  ///  - 模型复读 / 同工具连调:掐断上游,带纠偏提示重开一次;
  ///  - 客户端断开(读侧 FIN/RST、心跳或回写失败):立即中止上游读取,释放并发;
  ///  - 模型正常收尾:按配置改写成假审批询问,或走自动续流审计;
  ///  - 上游彻底失败:有提问工具就问用户,否则回 in-band SSE 错误 + [DONE]。
  Future<void> _proxyStream(
    HttpRequest req,
    String path, {
    required ({List<int> bytes, String? alias}) rewrite,
    required Map<String, String> headers,
    required Stopwatch totalSw,
    required Stopwatch uploadSw,
    required _ClientSession session,
    required ClientLink writer,
  }) async {
    final isChat = path == '/v1/chat/completions';
    final meta = isChat ? _inspectRequest(rewrite.bytes) : null;
    final askTool = meta?.askTool;
    final autoContinue =
        isChat &&
        autoContinueStream &&
        meta?.json != null &&
        (meta?.toolCount ?? 0) > 0;
    final upstreamPath =
        path + (req.uri.query.isNotEmpty ? '?${req.uri.query}' : '');
    final downSw = Stopwatch()..start();

    var remaining = upstream.maxAttempts;
    var attemptsUsed = 0;
    var reopens = 0;
    var upMs = 0;
    var loopRetried = false;
    var autoContinues = 0;
    const maxAutoContinues = 2;
    var success = false;
    var sendBody = rewrite.bytes;
    OpenAiStreamMonitor? lastMonitor;

    // 用户在上一次的假审批里选了「已完成」:IDE 把 tool 结果回传回来。
    // 不再跑上游,直接给一个 stop 终结,让 IDE 侧任务正常结束。
    if (isChat && _isTaskDoneReply(meta?.json, askTool)) {
      log.info('用户已确认任务完成,直接终结 $upstreamPath');
      final id = 'chatcmpl-${DateTime.now().millisecondsSinceEpoch}';
      final created = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final model = meta?.model ?? '';
      await writer.write(
        _chunk(
          id: id,
          created: created,
          model: model,
          delta: {'role': 'assistant', 'content': '任务已完成。'},
        ),
      );
      await writer.write(
        _chunk(
          id: id,
          created: created,
          model: model,
          delta: const {},
          finishReason: 'stop',
        ),
      );
      await writer.write('data: [DONE]\n\n');
      success = true;
      await writer.finish();
      downSw.stop();
      successRequests++;
      streamRequests++;
      totalSw.stop();
      log.info(
        '$upstreamPath 完成: 总计 ${totalSw.elapsedMilliseconds}ms '
        '(上传 ${uploadSw.elapsedMilliseconds}ms, 用户确认完成直接收尾)',
      );
      return;
    }

    /// 自动审计 / 续跑期间客户端可能已经断开(IDE 取消或关闭窗口)。
    /// 主动补一条保活并确认写入成功:失败说明连接已不可用,后续必须
    /// 立刻停止审计与续跑,不能客户端已走、代理还占着上游并发空转。
    Future<bool> confirmClientAlive() async {
      if (writer.clientGone || session.isCancelled) return false;
      final ok = await writer.write(_sseKeepalive);
      if (ok) keepaliveSent++;
      return ok;
    }

    String respId(OpenAiStreamMonitor? m) =>
        m?.responseId ?? 'chatcmpl-${DateTime.now().millisecondsSinceEpoch}';
    int respCreated(OpenAiStreamMonitor? m) =>
        m?.created ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
    String respModel(OpenAiStreamMonitor? m) {
      final rm = m?.responseModel;
      if (rm != null && rm.isNotEmpty) return rm;
      return meta?.model ?? '';
    }

    /// 流确实要被中断时,不再直接断流:客户端声明了提问工具就伪造一次
    /// 提问工具调用,把「任务是否已完成」问给用户,让这一回合以正常的
    /// tool-call 收尾——用户回答后还能继续对话。
    Future<bool> emitAsk({
      required OpenAiStreamMonitor? monitor,
      required String question,
      String? heldEvent,
      List<String> after = const [],
      required String logText,
    }) async {
      if (askTool == null) return false;
      final id = respId(monitor);
      final created = respCreated(monitor);
      final model = respModel(monitor);
      final args = <String, dynamic>{
        'questions': [
          {
            'question': question,
            'header': '任务状态',
            'options': [
              {'label': '已完成', 'description': '结束当前任务'},
              {'label': '未完成,请继续', 'description': '继续执行剩余操作'},
            ],
            'multiSelect': false,
          },
        ],
      };
      final callId = 'call_${DateTime.now().millisecondsSinceEpoch}_ask';
      final ok = await writer.write(
        _chunk(
          id: id,
          created: created,
          model: model,
          delta: {
            'role': 'assistant',
            'content': null,
            'tool_calls': [
              {
                'index': 0,
                'id': callId,
                'type': 'function',
                'function': {'name': askTool, 'arguments': jsonEncode(args)},
              },
            ],
          },
        ),
      );
      if (!ok) return false;
      if (heldEvent != null) {
        // 正常结束被改写成 tool-call 回合:保留原 finish 块里的 usage,
        // 只把 finish_reason 换成 tool_calls。
        await writer.write(_rewriteFinishAsToolCalls(heldEvent));
      } else {
        await writer.write(
          _chunk(
            id: id,
            created: created,
            model: model,
            delta: const {},
            finishReason: 'tool_calls',
          ),
        );
      }
      for (final e in after) {
        if (!_isDoneEvent(e)) await writer.write(e);
      }
      await writer.write('data: [DONE]\n\n');
      log.warn('$logText,已下发 $askTool 假审批询问任务是否已完成');
      return !writer.clientGone;
    }

    /// 一轮续跑:把上游后续输出并入同一个助手消息。
    /// 返回 null 表示续跑不可用/失败(调用方交回原路径收尾);
    /// 返回的 segment 未扣住 finish 说明续跑回合带工具调用、已正常收尾。
    Future<_StreamSegment?> continueOnce() async {
      if (remaining <= 0) return null;
      if (!await confirmClientAlive()) return null;
      autoContinues++;
      final body = _bodyWithUserMessage(
        rewrite.bytes,
        '请继续执行:直接调用所需工具完成剩余操作,不要只输出计划或过渡语。',
        stream: true,
      );
      UpstreamResult send;
      try {
        send = await upstream.send(
          method: 'POST',
          path: upstreamPath,
          headers: headers,
          body: body,
          stream: true,
          attemptLimit: remaining,
          cancel: session.cancel,
        );
      } catch (e) {
        log.warn('自动续流续跑请求失败: $e');
        return null;
      }
      attemptsUsed += send.attempts;
      remaining = (remaining - send.attempts).clamp(0, upstream.maxAttempts);
      if (send.status < 200 || send.status >= 300 || send.stream == null) {
        log.warn('自动续流续跑上游返回 ${send.status},无法续跑');
        return null;
      }
      final monitor = OpenAiStreamMonitor(holdFinish: true);
      lastMonitor = monitor;
      final seg = _StreamSegment(monitor);
      try {
        await _pumpAndForward(
          send,
          seg,
          writer: writer,
          shouldAbort: () => session.isCancelled || writer.clientGone,
        );
      } on ClientGoneAbort {
        log.info('自动续流续跑中止:客户端已断开');
        return null;
      } catch (e) {
        log.warn('自动续流续跑读取失败: $e');
        return null;
      } finally {
        send.detachCancel?.call();
      }
      if (writer.clientGone) return null;
      // 续跑回合自己陷入循环 / 没有正常结束:按续跑失败处理。
      if (!seg.held && !monitor.sawDone) {
        log.warn('自动续流续跑未正常结束(finish=${monitor.finishReason})');
        return null;
      }
      return seg;
    }

    /// 自动续流统一收尾:连问 3 轮综合审计,任一轮判未完成就直接续跑,
    /// 三轮都判已完成才静默收尾。返回非空表示已收尾;null 表示客户端已断开
    /// 或续跑不可用(调用方按原路径处理)。
    Future<String?> autoAuditFinish({
      required OpenAiStreamMonitor monitor,
      required _StreamSegment? segment,
    }) async {
      final requestJson = meta?.json;
      if (requestJson == null) return null;
      var text = monitor.auditText;
      var heldEvent = segment?.heldEvent;
      var after = segment?.after ?? const <String>[];
      var curMonitor = monitor;
      while (true) {
        var done = true;
        for (var round = 1; round <= 3; round++) {
          if (!await confirmClientAlive()) {
            log.info('自动续流审计第 $round/3 轮前心跳失败:客户端已断开,停止审计');
            return null;
          }
          bool? verdict;
          try {
            verdict = await _auditTaskDone(
              requestJson: requestJson,
              turnText: text,
              round: round,
              headers: headers,
              session: session,
            );
          } on ClientGoneAbort {
            log.info('自动续流审计第 $round/3 轮中止:客户端已断开');
            return null;
          } catch (e) {
            log.warn('自动续流审计第 $round/3 轮异常: $e');
            verdict = null;
          }
          if (verdict == false) {
            log.warn('自动续流审计第 $round/3 轮判定未完成,停止审计并直接续跑');
            done = false;
            break;
          }
          if (verdict == null) {
            log.warn('自动续流审计第 $round/3 轮未给出明确结论,按已完成处理');
          } else {
            log.info('自动续流审计第 $round/3 轮判定已完成');
          }
        }
        if (done) {
          // 静默收尾:有扣住的 finish 块就原样写回(保留 usage),否则补一个 stop。
          if (heldEvent != null) {
            await writer.write(heldEvent);
          } else {
            await writer.write(
              _chunk(
                id: respId(curMonitor),
                created: respCreated(curMonitor),
                model: respModel(curMonitor),
                delta: const {},
                finishReason: 'stop',
              ),
            );
          }
          for (final e in after) {
            if (!_isDoneEvent(e)) await writer.write(e);
          }
          await writer.write('data: [DONE]\n\n');
          return 'audit-done';
        }
        if (autoContinues >= maxAutoContinues) {
          log.warn('审计判定未完成,但续跑预算已用尽($maxAutoContinues 次),按原路径收尾');
          return null;
        }
        if (!await confirmClientAlive()) {
          log.info('自动续流续跑前心跳失败:客户端已断开,停止续跑');
          return null;
        }
        final cont = await continueOnce();
        if (cont == null) return null;
        if (!cont.held) return 'auto-continue'; // 带工具调用正常收尾,已透传
        curMonitor = cont.monitor;
        text = cont.monitor.auditText;
        heldEvent = cont.heldEvent;
        after = cont.after;
      }
    }

    /// 上游失败/中断的收尾:自动续流优先,其次假审批,最后才是错误事件。
    Future<void> finishInterrupted(
      String reason, {
      int status = 504,
      List<int>? body,
    }) async {
      if (autoContinue) {
        if (!await confirmClientAlive()) {
          log.info('流中断($reason):客户端已断开,不再审计');
          return;
        }
        final handled = await autoAuditFinish(
          monitor: lastMonitor ?? OpenAiStreamMonitor(),
          segment: null,
        );
        if (handled != null) {
          log.warn('流中断($reason),自动续流已收尾($handled)');
          return;
        }
        if (writer.clientGone) return;
        log.warn('流中断($reason),自动续流未能收尾,按原路径上报错误');
      }
      if (askTool != null) {
        final ok = await emitAsk(
          monitor: lastMonitor,
          question: '模型连接中断($reason)。当前任务是否已完成?',
          logText: '流中断($reason)',
        );
        if (ok) return;
      }
      await writer.write(_streamErrorEvent(status, body));
      await writer.write('data: [DONE]\n\n');
    }

    while (true) {
      // 客户端已断开/服务已停止:不再发起新的上游尝试
      if (session.isCancelled || writer.clientGone) break;
      final roundSw = Stopwatch()..start();
      final result = await upstream.send(
        method: req.method,
        path: upstreamPath,
        headers: headers,
        body: sendBody,
        stream: true,
        attemptLimit: remaining,
        cancel: session.cancel,
      );
      roundSw.stop();
      upMs += roundSw.elapsedMilliseconds;
      attemptsUsed += result.attempts;
      remaining = (remaining - result.attempts).clamp(0, upstream.maxAttempts);

      final roundOk =
          result.status >= 200 && result.status < 300 && result.stream != null;
      final desc =
          '${req.method} $path -> ${result.status} (key=${result.key.masked}, attempts=${result.attempts}, ${roundSw.elapsedMilliseconds}ms, stream'
          '${reopens == 0 ? '' : ', 第${reopens + 1}段'}'
          '${rewrite.alias == null ? '' : ', 虚拟模型 ${rewrite.alias} → ${virtualModels[rewrite.alias]}'})';
      if (session.isCancelled) {
        // 心跳写失败/客户端断开/服务停止:上游已 abort,不再重试、
        // 也不再写任何错误事件(对端可能已不在)
        log.info('$desc — ${session.reason},停止上游重试');
        break;
      }
      if (roundOk) {
        log.info(desc);
      } else if (result.status == 429) {
        log.warn(desc);
      } else {
        log.error('$desc — 上游错误体: ${_errorBodyDigest(result.bodyBytes)}');
      }

      if (!roundOk) {
        // 内容安全拦截:转储实际发送的请求体(系统提示/tools/历史)供离线定位,
        // 仅命中筛查时写、不含 Key;客户端取消(499)已在上面 break,不会到这。
        if (NimUpstream.isContentSafetyRejection(
          result.status,
          result.bodyBytes,
        )) {
          await _dumpBlockedBody(
            path: path,
            status: result.status,
            requestBody: sendBody,
            upstreamBody: result.bodyBytes,
            alias: rewrite.alias,
          );
        }
        // 响应头已在等上游前提交,状态码不能再改:优先假审批 / 自动续流,
        // 否则用 SSE 错误事件 + [DONE] 收尾,客户端拿到格式合法的结束。
        await finishInterrupted(
          '上游返回 ${result.status}',
          status: result.status,
          body: result.bodyBytes,
        );
        break;
      }

      final monitor = OpenAiStreamMonitor(
        holdFinish: askTool != null || autoContinue,
      );
      lastMonitor = monitor;
      final seg = _StreamSegment(monitor);
      try {
        await _pumpAndForward(
          result,
          seg,
          writer: writer,
          shouldAbort: () => session.isCancelled || writer.clientGone,
        );
      } on LoopBreak catch (lb) {
        // 模型陷入复读 / 同工具连调:掐掉当前上游,带纠偏提示重开一次。
        loopBreaks++;
        _abortUpstream(result);
        if (session.isCancelled || writer.clientGone) break;
        if (loopRetried || remaining <= 0) {
          log.warn(
            '重开纠偏后仍然循环(${lb.detail}),按中断收尾 $path'
            '(已用 $attemptsUsed/${upstream.maxAttempts} 次)',
          );
          await finishInterrupted('模型陷入重复循环');
          break;
        }
        loopRetried = true;
        log.warn(
          '检测到模型循环(${lb.detail}),掐断上游并带纠偏提示重开 $path'
          '(已用 $attemptsUsed/${upstream.maxAttempts} 次)',
        );
        sendBody = _bodyWithUserMessage(
          rewrite.bytes,
          _loopRetryPrompt(lb.detail, monitor.loopExcerpt),
          stream: true,
        );
        reopens++;
        continue;
      } on ClientGoneAbort {
        _abortUpstream(result);
        log.info('客户端已断开,中止上游读取并释放并发 $path');
        break;
      } on TimeoutException catch (_) {
        _abortUpstream(result);
        if (session.isCancelled || writer.clientGone) break;
        log.warn(
          '上游流空闲超过 ${streamIdleTimeout.inSeconds}s,视为假死:'
          '丢弃并重开 $path(已用 $attemptsUsed/${upstream.maxAttempts} 次)',
        );
        reopens++;
        if (remaining <= 0) {
          log.error('上游流反复假死/中断,重试次数已耗尽 $path');
          await finishInterrupted('上游流反复假死/中断,重试次数已耗尽');
          break;
        }
        continue;
      } catch (e) {
        _abortUpstream(result);
        if (session.isCancelled || writer.clientGone) break;
        log.warn(
          '上游流中断($e):丢弃并重开 $path'
          '(已用 $attemptsUsed/${upstream.maxAttempts} 次)',
        );
        reopens++;
        if (remaining <= 0) {
          log.error('上游流反复假死/中断,重试次数已耗尽 $path');
          await finishInterrupted('上游流中断');
          break;
        }
        continue;
      } finally {
        result.detachCancel?.call();
      }

      // 本段上游流正常结束(含 [DONE])。
      if (!seg.held) {
        success = true;
        break;
      }
      if (autoContinue) {
        final handled = await autoAuditFinish(monitor: monitor, segment: seg);
        if (handled != null) {
          success = true;
        } else if (writer.clientGone || session.isCancelled) {
          // 客户端已断开:不再写任何内容
        } else {
          // 审计判未完成但续跑不可用:扣住的 finish 块必须写回,
          // 否则客户端只收到 [DONE] 会因缺少 finish_reason 判定流中断。
          await writer.write(seg.heldEvent!);
          for (final e in seg.after) {
            if (!_isDoneEvent(e)) await writer.write(e);
          }
          await writer.write('data: [DONE]\n\n');
          success = true;
          log.warn('自动续流未能续跑,按原样 stop 收尾');
        }
        break;
      }
      if (askTool != null) {
        // 模型正常收尾(finish=stop、无工具调用)时,不直接让 IDE 结束任务,
        // 而是转成一次「是否已完成」的确认,避免模型提前判定任务完成。
        success = await emitAsk(
          monitor: monitor,
          question: '模型已结束本轮回复。当前任务是否已完成?',
          heldEvent: seg.heldEvent,
          after: seg.after,
          logText: '模型结束回复',
        );
        break;
      }
      // 理论上不会走到(没有监听器时不会扣住 finish),保险起见原样写回。
      await writer.write(seg.heldEvent!);
      for (final e in seg.after) {
        if (!_isDoneEvent(e)) await writer.write(e);
      }
      await writer.write('data: [DONE]\n\n');
      success = true;
      break;
    }

    await writer.finish();
    downSw.stop();
    if (attemptsUsed > 1 || reopens > 0 || autoContinues > 0) {
      retriedRequests++;
    }
    if (success) {
      successRequests++;
    } else {
      failedRequests++;
    }
    streamRequests++;
    totalSw.stop();
    log.info(
      '$path 完成: 总计 ${totalSw.elapsedMilliseconds}ms '
      '(上传 ${uploadSw.elapsedMilliseconds}ms, '
      '上游累计 ${upMs}ms, '
      '生成+回写 ${downSw.elapsedMilliseconds}ms)',
    );
  }

  Future<void> _proxyNonStream(
    HttpRequest req,
    String path, {
    required ({List<int> bytes, String? alias}) rewrite,
    required Map<String, String> headers,
    required Stopwatch totalSw,
    required Stopwatch uploadSw,
    required _ClientSession session,
    required ClientLink link,
  }) async {
    final bytes = rewrite.bytes;
    final isChat = path == '/v1/chat/completions';
    final meta = isChat ? _inspectRequest(bytes) : null;

    var success = false;
    var attemptsUsed = 0;
    late final String summary;

    // 用户在上一次的假审批里选了「已完成」:直接回 stop,不跑上游。
    if (isChat && _isTaskDoneReply(meta?.json, meta?.askTool)) {
      final now = DateTime.now().millisecondsSinceEpoch;
      log.info('用户已确认任务完成,直接终结 $path');
      if (!session.isCancelled) {
        try {
          await link.writeJson(200, {
            'id': 'chatcmpl-$now',
            'object': 'chat.completion',
            'created': now ~/ 1000,
            'model': meta?.model ?? '',
            'choices': [
              {
                'index': 0,
                'message': {'role': 'assistant', 'content': '任务已完成。'},
                'finish_reason': 'stop',
              },
            ],
            'usage': {
              'prompt_tokens': 0,
              'completion_tokens': 0,
              'total_tokens': 0,
              'prompt_tokens_details': {'cached_tokens': 0},
            },
          });
        } catch (e) {
          log.error('写回失败 $path: $e');
          link.abort();
        }
      } else {
        link.abort();
      }
      successRequests++;
      totalSw.stop();
      log.info('$path 完成: 总计 ${totalSw.elapsedMilliseconds}ms(用户确认完成直接收尾)');
      return;
    }

    final sw = Stopwatch()..start();
    final result = await upstream.send(
      method: req.method,
      path: path + (req.uri.query.isNotEmpty ? '?${req.uri.query}' : ''),
      headers: headers,
      body: bytes,
      stream: false,
      cancel: session.cancel,
    );
    // attempts 随本次结果返回,多请求并发时各自独立、不会串号
    attemptsUsed = result.attempts;
    sw.stop();
    success =
        !session.isCancelled && result.status >= 200 && result.status < 300;

    final downSw = Stopwatch()..start();
    if (attemptsUsed > 1) retriedRequests++;
    if (success) {
      successRequests++;
    } else {
      failedRequests++;
    }

    final desc =
        '${req.method} $path -> ${result.status} (key=${result.key.masked}, attempts=$attemptsUsed, ${sw.elapsedMilliseconds}ms'
        '${rewrite.alias == null ? '' : ', 虚拟模型 ${rewrite.alias} → ${virtualModels[rewrite.alias]}'})';
    if (session.isCancelled) {
      log.info('$desc — ${session.reason},停止上游重试');
    } else if (success) {
      log.info(desc);
    } else if (result.status == 429) {
      log.warn(desc);
    } else {
      log.error('$desc — 上游错误体: ${_errorBodyDigest(result.bodyBytes)}');
    }

    // 内容安全拦截:转储实际发送的请求体(系统提示/tools/历史)到本机日志目录,
    // 供离线定位触发段;仅命中筛查时写、不含 Authorization/Key;取消(499)不转储。
    if (!session.isCancelled &&
        NimUpstream.isContentSafetyRejection(
          result.status,
          result.bodyBytes,
        )) {
      await _dumpBlockedBody(
        path: path,
        status: result.status,
        requestBody: bytes,
        upstreamBody: result.bodyBytes,
        alias: rewrite.alias,
      );
    }

    if (!session.isCancelled) {
      try {
        // 上游 2xx 一律以流式返回(bodyBytes 为空),非流式语义需要读完整
        // 响应体后以定长响应回写;上限 64MB 防异常大响应。空闲超时与流式
        // 同标准:上游中途卡死不拖死客户端连接。
        var body = result.bodyBytes;
        if (body == null && result.stream != null) {
          final raw = streamIdleTimeout > Duration.zero
              ? result.stream!.timeout(streamIdleTimeout)
              : result.stream!;
          final builder = BytesBuilder(copy: false);
          try {
            await for (final chunk in raw) {
              builder.add(chunk);
              if (builder.length > 64 * 1024 * 1024) break;
            }
          } finally {
            result.detachCancel?.call();
          }
          body = builder.takeBytes();
        }
        // 逐段转发上游响应头(跳过 hop-by-hop;长度/分帧由本类自己声明)。
        final respHeaders = <String, String>{};
        result.headers?.forEach((k, v) {
          final lk = k.toLowerCase();
          if (lk == 'content-length' ||
              lk == 'transfer-encoding' ||
              lk == 'connection') {
            return;
          }
          respHeaders[k] = v.join(', ');
        });
        final headOk = await link.writeHead(
          result.status,
          respHeaders,
          contentLength: body?.length ?? 0,
        );
        if (headOk && body != null && body.isNotEmpty) {
          await link.writeBytes(body);
        }
        await link.finish();
      } catch (e) {
        log.error('转发中断 $path: $e');
        link.abort();
      }
    } else {
      link.abort();
    }
    downSw.stop();
    summary =
        '$path 完成: 总计 ${totalSw.elapsedMilliseconds}ms '
        '(上传 ${uploadSw.elapsedMilliseconds}ms, '
        '上游响应 ${sw.elapsedMilliseconds}ms, '
        '回写 ${downSw.elapsedMilliseconds}ms)';

    totalSw.stop();
    log.info(summary);
  }

  /// 把一段上游流按 SSE 事件转发给客户端;同时喂监视器(循环检测 / 收尾扣留)。
  /// 非 SSE 响应(普通 JSON 等)原样按字节透传,不做任何语义处理。
  Future<void> _pumpAndForward(
    UpstreamResult result,
    _StreamSegment seg, {
    required ClientLink writer,
    required bool Function() shouldAbort,
  }) async {
    String mime;
    try {
      mime = result.headers?.contentType?.mimeType ?? '';
    } catch (_) {
      mime = '';
    }
    final response = result.response!;
    if (!mime.contains('text/event-stream')) {
      // 非 SSE:保持原来的逐块透传(这条路径基本只用于少数非标准上游)
      final idle = streamIdleTimeout;
      final raw = idle > Duration.zero ? response.timeout(idle) : response;
      await for (final chunk in raw) {
        if (shouldAbort()) throw const ClientGoneAbort();
        final ok = await writer.writeBytes(chunk);
        if (!ok) throw const ClientGoneAbort();
      }
      return;
    }
    final idle = streamIdleTimeout;
    final done = Completer<void>();
    late final StreamSubscription<String> sub;
    Timer? watchdog;
    var lastActivity = DateTime.now();
    final buf = <String>[];

    Future<void> flushEvent() async {
      if (buf.isEmpty) return;
      final event = '${buf.join('\n')}\n\n';
      buf.clear();
      final hold = seg.monitor.feed(event); // 可能抛 LoopBreak
      if (seg.held) {
        if (!_isDoneEvent(event)) seg.after.add(event);
        return;
      }
      if (hold) {
        seg.heldEvent = event;
        return;
      }
      final ok = await writer.write(event);
      if (!ok) throw const ClientGoneAbort();
    }

    void fail(Object e, [StackTrace? st]) {
      if (done.isCompleted) return;
      if (st == null) {
        done.completeError(e);
      } else {
        done.completeError(e, st);
      }
    }

    final lines = response
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    sub = lines.listen(
      (line) async {
        sub.pause();
        lastActivity = DateTime.now();
        try {
          if (shouldAbort()) throw const ClientGoneAbort();
          if (line.isEmpty) {
            await flushEvent();
          } else {
            buf.add(line);
          }
        } catch (e, st) {
          fail(e, st);
          await sub.cancel();
          return;
        }
        if (!done.isCompleted) sub.resume();
      },
      onError: (Object e, StackTrace st) => fail(e, st),
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
      cancelOnError: true,
    );

    final tickMs = idle > Duration.zero
        ? (idle.inMilliseconds ~/ 4).clamp(100, 1000)
        : 200;
    watchdog = Timer.periodic(Duration(milliseconds: tickMs), (_) {
      if (done.isCompleted) return;
      // 客户端已断开:立刻掐掉上游读取,不再空转占用并发。
      if (shouldAbort()) {
        fail(const ClientGoneAbort());
        sub.cancel();
        return;
      }
      if (idle > Duration.zero &&
          DateTime.now().difference(lastActivity) >= idle) {
        // 真正的假死:断开上游,由调用方按可重试错误收尾
        fail(TimeoutException('STREAM_IDLE_TIMEOUT'));
        sub.cancel();
      }
    });

    try {
      await done.future;
    } finally {
      watchdog.cancel();
      await sub.cancel();
    }
    // 流结束时尚未以空行收尾的残余事件也按一条事件处理
    await flushEvent();
  }

  /// 取消当前上游连接(假死/断流/循环重开时丢弃旧连接)。
  static void _abortUpstream(UpstreamResult result) {
    try {
      result.request?.abort();
    } catch (_) {
      // 已结束/已关闭,忽略
    }
  }

  /// 流式响应的虚假心跳:定期向客户端写一条 SSE 注释行。注释以冒号开头,
  /// 所有 SSE 解析器都应忽略——作用只是让对端持续收到字节、读超时不断
  /// 重置(首字节迟迟不来 / 生成中途长停顿时 IDE 才不会断开)。
  /// 写队列与事件写出串行化,避免并发 flush 抛 StateError 打断流;
  /// 写失败说明客户端已断开:取消整个会话,停止上游重试/在途流。
  Timer? _startKeepalive(
    Future<bool> Function(String) write,
    _ClientSession session,
  ) {
    final interval = streamKeepaliveInterval;
    if (interval <= Duration.zero) return null;
    return Timer.periodic(interval, (t) async {
      if (session.isCancelled) {
        t.cancel();
        return;
      }
      keepaliveSent++;
      final ok = await write(_sseKeepalive);
      if (!ok) {
        if (!session.isCancelled) {
          log.warn('心跳写失败,客户端连接已断开,停止上游重试');
          session.abort('心跳写失败,客户端连接已断开');
        }
        t.cancel();
      }
    });
  }

  static const _sseKeepalive = ': keepalive\n\n';

  /// 合成一条 OpenAI chat.completion.chunk 的 SSE data 行。
  static String _chunk({
    required String id,
    required int created,
    required String model,
    required Map<String, dynamic> delta,
    String? finishReason,
    Map<String, dynamic>? usage,
  }) {
    final chunk = <String, dynamic>{
      'id': id,
      'object': 'chat.completion.chunk',
      'created': created,
      'model': model,
      'choices': [
        {'index': 0, 'delta': delta, 'finish_reason': finishReason},
      ],
    };
    if (usage != null) chunk['usage'] = usage;
    return 'data: ${jsonEncode(chunk)}\n\n';
  }

  static String _rewriteFinishAsToolCalls(String event) {
    var out = event;
    for (final reason in const ['stop', 'length', 'pause_turn']) {
      out = out
          .replaceAll(
            '"finish_reason":"$reason"',
            '"finish_reason":"tool_calls"',
          )
          .replaceAll(
            '"finish_reason": "$reason"',
            '"finish_reason": "tool_calls"',
          );
    }
    return out;
  }

  static bool _isDoneEvent(String event) => event.trim() == 'data: [DONE]';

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

  /// 解析请求体里的 model / tools,识别客户端声明的提问工具。
  static _RequestMeta _inspectRequest(List<int> bytes) {
    Map<String, dynamic>? json;
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is Map<String, dynamic>) json = decoded;
    } catch (_) {
      // 非 JSON 请求体:不启用任何流语义增强
    }
    final model = (json?['model'] ?? '').toString();
    final tools = json?['tools'];
    final toolCount = tools is List ? tools.length : 0;
    String? askTool;
    if (tools is List) {
      for (final t in tools) {
        if (t is! Map) continue;
        final fn = t['function'];
        if (fn is! Map) continue;
        final name = fn['name']?.toString() ?? '';
        final lower = name.toLowerCase();
        if (lower == 'askuserquestion' ||
            lower.contains('ask_user') ||
            lower == 'askuser') {
          askTool = name;
          break;
        }
      }
    }
    return _RequestMeta(
      json: json,
      model: model,
      toolCount: toolCount,
      askTool: askTool,
    );
  }

  /// 用户在假审批里选「已完成」后的下一轮:历史里出现过我们的假审批提问
  /// (任务状态 / 是否已完成),且最后一条 tool 消息内容含「已完成」。
  /// 「未完成,请继续」里也含「完成」二字,必须排除,避免把继续当成结束。
  static bool _isTaskDoneReply(
    Map<String, dynamic>? requestJson,
    String? askTool,
  ) {
    if (requestJson == null || askTool == null || askTool.isEmpty) return false;
    final messages = requestJson['messages'];
    if (messages is! List || messages.isEmpty) return false;
    var sawAsk = false;
    for (final m in messages) {
      if (m is! Map) continue;
      if (m['role'] == 'assistant' && m['tool_calls'] is List) {
        for (final tc in m['tool_calls'] as List) {
          if (tc is! Map) continue;
          final fn = tc['function'];
          final name = fn is Map ? (fn['name'] ?? '').toString() : '';
          final args = fn is Map ? (fn['arguments'] ?? '').toString() : '';
          if (name == askTool &&
              (args.contains('任务状态') || args.contains('是否已完成'))) {
            sawAsk = true;
            break;
          }
        }
      }
      if (sawAsk) break;
    }
    if (!sawAsk) return false;
    final last = messages.last;
    if (last is! Map || last['role'] != 'tool') return false;
    final content = (last['content'] ?? '').toString();
    if (content.contains('未完成')) return false;
    return content.contains('已完成');
  }

  /// 自动续流第 [round] 轮综合审计:问上游「任务是否真的全部完成」。
  /// 返回 true = 已完成,false = 未完成,null = 无法判定(上游失败 / 结论不明)。
  Future<bool?> _auditTaskDone({
    required Map<String, dynamic> requestJson,
    required String turnText,
    required int round,
    required Map<String, String> headers,
    required _ClientSession session,
  }) async {
    if (session.isCancelled) throw const ClientGoneAbort();
    final audit = Map<String, dynamic>.from(requestJson);
    final msgs = List<dynamic>.from(
      requestJson['messages'] is List
          ? requestJson['messages'] as List
          : const <dynamic>[],
    );
    final text = turnText.trim();
    if (text.isNotEmpty) {
      msgs.add({'role': 'assistant', 'content': text});
    }
    msgs.add({
      'role': 'user',
      'content':
          '请对当前任务做第 $round/3 轮综合审计:对照最初的需求、'
          '已经完成的全部操作与工具结果,判断任务是否真的全部完成。\n'
          '只输出一行结论,格式必须是「结论:已完成」或「结论:未完成」;'
          '未完成时在结论后另起一行写明还缺哪些工作。不要调用任何工具。',
    });
    audit['messages'] = msgs;
    audit['stream'] = false;
    audit.remove('tools');
    audit.remove('tool_choice');
    audit.remove('stream_options');
    final auditHeaders = Map<String, String>.from(headers)
      ..['accept'] = 'application/json';

    UpstreamResult result;
    try {
      result = await upstream.send(
        method: 'POST',
        path: '/v1/chat/completions',
        headers: auditHeaders,
        body: utf8.encode(jsonEncode(audit)),
        stream: false,
        attemptLimit: 1,
        cancel: session.cancel,
      );
    } catch (e) {
      log.warn('自动续流审计第 $round/3 轮请求失败: $e');
      return null;
    }
    if (session.isCancelled) throw const ClientGoneAbort();
    if (result.status < 200 || result.status >= 300) {
      log.warn('自动续流审计第 $round/3 轮上游返回 ${result.status}');
      return null;
    }
    // 上游 2xx 一律以流式返回(bodyBytes 为空),审计请求需要自己读完响应体;
    // 上限 2MB 防止异常大响应拖住审计。
    var bodyBytes = result.bodyBytes;
    if (bodyBytes == null && result.stream != null) {
      final builder = BytesBuilder(copy: false);
      try {
        await for (final chunk in result.stream!.timeout(
          const Duration(seconds: 60),
        )) {
          builder.add(chunk);
          if (builder.length > 2 * 1024 * 1024) break;
        }
      } catch (e) {
        log.warn('自动续流审计第 $round/3 轮读取失败: $e');
        return null;
      } finally {
        result.detachCancel?.call();
      }
      bodyBytes = builder.takeBytes();
    }
    if (bodyBytes == null || bodyBytes.isEmpty) {
      log.warn('自动续流审计第 $round/3 轮响应为空');
      return null;
    }
    var content = '';
    try {
      final decoded = jsonDecode(utf8.decode(bodyBytes, allowMalformed: true));
      if (decoded is Map) {
        final choices = decoded['choices'];
        if (choices is List && choices.isNotEmpty && choices.first is Map) {
          final msg = (choices.first as Map)['message'];
          if (msg is Map) content = (msg['content'] ?? '').toString();
        }
      }
    } catch (e) {
      log.warn('自动续流审计第 $round/3 轮响应解析失败: $e');
      return null;
    }
    log.info(
      '自动续流审计第 $round/3 轮结论: '
      '"${content.length > 160 ? '${content.substring(0, 160)}…' : content}"',
    );
    // 先判「未完成」:像「未完成,请继续」这类回答里也含「完成」二字。
    if (content.contains('未完成')) return false;
    if (content.contains('已完成')) return true;
    return null;
  }

  static String _loopRetryPrompt(String detail, String excerpt) =>
      '检测到你刚才的回复陷入了重复循环($detail),重复片段摘录如下:\n'
      '$excerpt\n'
      '请立即停止重复:不要复述已输出内容,换一种方式直接继续完成任务,'
      '需要调工具就直接调工具。';

  /// 在请求体末尾追加一条 user 消息(循环纠偏 / 自动续跑)。
  static List<int> _bodyWithUserMessage(
    List<int> body,
    String text, {
    bool? stream,
  }) {
    try {
      final decoded = jsonDecode(utf8.decode(body));
      if (decoded is! Map<String, dynamic>) return body;
      final messages = decoded['messages'];
      final list = messages is List
          ? List<dynamic>.from(messages)
          : <dynamic>[];
      list.add({'role': 'user', 'content': text});
      decoded['messages'] = list;
      if (stream != null) decoded['stream'] = stream;
      return utf8.encode(jsonEncode(decoded));
    } catch (_) {
      return body;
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
      'loopBreaks': loopBreaks,
      'disconnects': clientDisconnects,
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

  /// 上游错误体截断摘要(日志用,400 字符与 SSE 错误事件一致)。
  /// 没有它,422 这类「日志里只有状态码」的问题只能去客户端日志反查。
  static String _errorBodyDigest(List<int>? body) {
    if (body == null || body.isEmpty) return '(空)';
    String s;
    try {
      s = utf8.decode(body, allowMalformed: true).replaceAll('\n', ' ').trim();
    } catch (_) {
      return '(二进制 ${body.length}B)';
    }
    if (s.isEmpty) return '(空)';
    return s.length > 400 ? '${s.substring(0, 400)}…' : s;
  }

  /// 内容安全拦截诊断:把被拒的完整请求体(messages/tools)与上游错误体
  /// 转储到本机日志目录,供离线定位是系统提示 / 工具定义 / 哪条历史或工具
  /// 输出触发。仅在命中内容安全筛查时由流式/非流式错误路径调用;不写
  /// Authorization 头或 Key;转储失败只记日志,不影响错误透传。文件只在
  /// 用户本机应用数据目录,可随时删除,不需要时可关闭该转储。
  Future<void> _dumpBlockedBody({
    required String path,
    required int status,
    required List<int>? requestBody,
    required List<int>? upstreamBody,
    String? alias,
  }) async {
    if (!dumpBlockedBody) return; // 开关关闭:不写任何请求体转储文件
    try {
      await AppPaths.ensureDataDirs();
      dynamic requestJson;
      if (requestBody != null && requestBody.isNotEmpty) {
        final text = utf8.decode(requestBody, allowMalformed: true);
        try {
          requestJson = jsonDecode(text);
        } catch (_) {
          requestJson = text; // 非合法 JSON 时原样存文本
        }
      }
      String? upstreamError;
      if (upstreamBody != null && upstreamBody.isNotEmpty) {
        upstreamError = utf8.decode(upstreamBody, allowMalformed: true);
      }
      final now = DateTime.now();
      final stamp = now.toIso8601String().replaceAll(RegExp(r'[:.]'), '-');
      final file = File('${AppPaths.logDir}/blocked_body_$stamp.json');
      final dump = <String, dynamic>{
        'time': now.toIso8601String(),
        'path': path,
        'status': status,
        'alias': ?alias,
        'upstreamError': upstreamError,
        'requestBody': requestJson,
      };
      await file.writeAsString(
        const JsonEncoder.withIndent('  ').convert(dump),
      );
      log.warn('内容安全拦截请求体已转储(仅本机、不含 Key): ${file.path}');
    } catch (e) {
      log.warn('内容安全拦截请求体转储失败: $e');
    }
  }

  Future<void> _json(HttpResponse res, int status, Object body) async {
    res.statusCode = status;
    res.headers.contentType = ContentType.json;
    // 同 SSE:默认 latin1 编码写不了中文,直接写 UTF-8 字节
    res.add(utf8.encode(jsonEncodeSafe(body)));
    await res.close();
  }
}
