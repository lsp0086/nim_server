import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'key_pool.dart';

/// 取消信号:客户端断开(如心跳写失败)或服务停止时触发,
/// 让 [NimUpstream.send] 立即中断重试等待与在途上游请求,
/// 不再继续消耗 Key 和上游配额。
///
/// 触发方式:
///  - [onCancel] 注册的回调(在途 HttpClientRequest 的 abort)同步执行;
///  - [wait] 可被取消提前打断(用于重试间隔);
///  - 发送循环在每次尝试前检查 [isCancelled]。
class RequestCancellation {
  bool _cancelled = false;
  String? _reason;
  final Completer<void> _done = Completer<void>();
  final List<void Function()> _listeners = <void Function()>[];

  bool get isCancelled => _cancelled;

  /// 取消原因(日志用),未取消时为 null。
  String? get reason => _reason;

  Future<void> get whenCancelled => _done.future;

  /// 注册取消回调;若已经取消,立即执行一次。
  void onCancel(void Function() fn) {
    if (_cancelled) {
      fn();
      return;
    }
    _listeners.add(fn);
  }

  void removeOnCancel(void Function() fn) => _listeners.remove(fn);

  /// 触发取消(幂等)。回调异常不影响其他监听者。
  void cancel([String? reason]) {
    if (_cancelled) return;
    _cancelled = true;
    _reason = reason;
    final listeners = List<void Function()>.of(_listeners);
    _listeners.clear();
    for (final fn in listeners) {
      try {
        fn();
      } catch (_) {
        // 单个回调失败(如连接已关闭)不影响取消流程
      }
    }
    _done.complete();
  }

  /// 可被取消提前打断的等待。
  Future<void> wait(Duration d) {
    if (_cancelled || d <= Duration.zero) return Future<void>.value();
    return Future.any<void>([Future<void>.delayed(d), _done.future]);
  }
}

/// 一次上游调用的结果。stream 非空时表示 2xx 响应已拿到响应头、
/// body 尚未消费(调用方逐块透传给客户端,SSE 与非 SSE 同路)。
/// attempts 是本次 send 实际发生的上游尝试次数——每个请求独有,
/// 并发下不会互相覆盖(旧实现用共享实例字段,日志/统计会串号)。
class UpstreamResult {
  UpstreamResult.ok(
    this.attempts,
    HttpClientResponse res,
    this.key, {
    this.request,
    this.detachCancel,
  }) : response = res,
       status = res.statusCode,
       headers = res.headers,
       stream = res,
       bodyBytes = null;

  UpstreamResult.error(
    this.attempts,
    this.status,
    this.bodyBytes,
    this.key, {
    this.headers,
    this.response,
    this.stream,
    this.request,
    this.detachCancel,
  });

  final int attempts;
  final int status;
  final HttpClientResponse? response;
  final Stream<List<int>>? stream;
  final List<int>? bodyBytes;
  final HttpHeaders? headers;
  final KeyInfo key;

  /// 产生该结果的在途上游请求(ok 时非空,响应体消费期间仍可被取消中断)。
  final HttpClientRequest? request;

  /// 解除取消监听(响应流消费完成后调用,避免监听器残留)。
  final void Function()? detachCancel;
}

typedef AttemptLogger =
    void Function(int attempt, int maxAttempts, String message);

/// NVIDIA 上游客户端:从 Key 池轮换取 Key,除 200 外的响应/网络异常都会
/// 重试(默认换 Key,可用 switchKeyOnRetry 关闭;429 限流始终强制换 Key)。
/// 并发说明:多请求同时 send 时,每次尝试各自 acquire/release 一个 Key
/// (在途计数见 KeyPool.inFlight),attempts 随结果返回,不共享可变状态。
class NimUpstream {
  NimUpstream({
    required this.pool,
    this.maxAttempts = 10,
    this.retryInterval = const Duration(seconds: 1),
    this.switchKeyOnRetry = true,
    this.maxInFlightPerKey = 1,
    this.connectTimeout = const Duration(seconds: 15),
    this.readTimeout = const Duration(seconds: 180),
    this.onAttempt,
    this.upstreamOrigin = upstreamOriginDefault,
  });

  final KeyPool pool;
  int maxAttempts;

  /// 每次尝试之间的等待间隔。等待期间流式请求的 SSE 心跳照常发送,
  /// 客户端看到的对话一直"活着",不会因为换 Key 重试而断开。
  Duration retryInterval;

  /// 重试时是否切换 Key(默认切换)。关闭后仅 429 限流仍会强制换 Key
  /// (限流的 Key 再试也只会再被限流),其余错误用同一 Key 重试。
  bool switchKeyOnRetry;

  /// 同一个 Key 最多同时服务的上游请求数(并发下把负载摊到更多 Key)。
  /// Key 数少于并发数时自动放宽到"最少在途",不会拒绝服务。
  int maxInFlightPerKey = 1;

  final Duration connectTimeout;
  final Duration readTimeout;
  final AttemptLogger? onAttempt;

  /// 上游源地址(实例字段便于测试指向本地假上游)。
  final String upstreamOrigin;
  static const upstreamOriginDefault = 'https://integrate.api.nvidia.com';

  HttpClient _client = _createClient();

  static HttpClient _createClient() => HttpClient()
    // 空闲连接主动断开,避免复用到上游已关闭的 keep-alive 连接
    //(复用半死连接会让相邻两次并发请求各浪费一次重试)。
    ..idleTimeout = const Duration(seconds: 60);

  /// 发送请求。2xx(含非 SSE)一律返回可流式透传的结果;除 200 外的任何
  /// 状态(429/401/403/5xx/其他 4xx)与网络异常都会按 [maxAttempts] 重试,
  /// 期间每次间隔 [retryInterval](流式请求由代理侧心跳保活),
  /// 直到拿到 2xx 或尝试耗尽——失败不再"直接返回",而是重试到底。
  ///
  /// [cancel] 非空时,取消会立即中断重试等待与在途上游请求
  ///(返回 status=499 的结果),用于客户端断开 / 服务停止。
  Future<UpstreamResult> send({
    required String method,
    required String path,
    required Map<String, String> headers,
    List<int>? body,
    bool stream = false,
    int? attemptLimit,
    RequestCancellation? cancel,
  }) async {
    // 本次调用允许的最大尝试次数。代理侧中途重开上游流时会把"剩余预算"
    // 传进来,保证一个客户端请求的总尝试次数仍受"重试次数"配置约束。
    final limit = (attemptLimit ?? maxAttempts).clamp(1, maxAttempts);
    String lastError = 'no attempts';
    int lastStatus = 503;
    List<int>? lastErrorBody;
    var attempts = 0;
    var identicalStreak = 0; // 校验类 4xx 连续相同错误(状态码+错误体)次数

    KeyInfo? heldKey; // 当前持有的 Key(不换 Key 时跨尝试复用)
    KeyInfo? lastUsedKey; // 本次 send 最后实际使用的 Key,结果日志用(耗尽返回时不再丢成 dummy)
    var holding = false;

    // 归还持有的 Key(换 Key 或整个请求结束时);重复调用安全。
    void dropHeld() {
      if (holding) {
        pool.release(heldKey!);
        holding = false;
      }
    }

    for (var attempt = 1; attempt <= limit; attempt++) {
      // 已取消(客户端断开/服务停止):不再发起新的上游尝试
      if (cancel?.isCancelled ?? false) break;
      attempts = attempt;
      final key = holding
          ? heldKey!
          : pool.acquire(maxInFlightPerKey: maxInFlightPerKey);
      if (key == null) {
        return UpstreamResult.error(
          attempts,
          503,
          utf8Of({'error': 'key pool empty'}),
          _dummyKey(),
        );
      }
      heldKey = key;
      lastUsedKey = key;
      holding = true;

      HttpClientRequest? request;
      // 取消时立刻 abort 在途请求(响应流也会随之中断)
      void abortRequest() {
        try {
          request?.abort();
        } catch (_) {
          // 请求已结束/已关闭,忽略
        }
      }

      var keepAbortListener = false;
      try {
        final uri = Uri.parse('$upstreamOrigin$path');
        request = await _client.openUrl(method, uri).timeout(connectTimeout);
        if (cancel?.isCancelled ?? false) break; // 连接建立期间被取消
        cancel?.onCancel(abortRequest);
        _applyHeaders(request, headers, key.key);
        if (body != null && body.isNotEmpty) request.add(body);
        final res = await request.close().timeout(readTimeout);

        // 2xx:一律流式透传(非 SSE 也边收边转发,省内存、降首字节延迟)
        if (res.statusCode >= 200 && res.statusCode < 300) {
          pool.markOk(key);
          dropHeld();
          keepAbortListener = true; // 响应体消费期间仍需可取消
          return UpstreamResult.ok(
            attempts,
            res,
            key,
            request: request,
            detachCancel: cancel == null
                ? null
                : () => cancel.removeOnCancel(abortRequest),
          );
        }

        // 非 2xx:读掉错误体后按策略决定换不换 Key,间隔 retryInterval 再试
        final prevStatus = lastStatus;
        final prevBody = lastErrorBody;
        lastErrorBody = await _drain(res);
        lastStatus = res.statusCode;
        if (res.statusCode == 429) {
          // 限流 Key 必须轮换(429 无视 switchKeyOnRetry 设置)
          pool.markRateLimited(key, retryAfter: _retryAfter(res));
          lastError = '429 限流,换 Key 重试';
          dropHeld();
        } else if (res.statusCode == 401 || res.statusCode == 403) {
          pool.markAuthError(key);
          lastError = '${res.statusCode} Key 鉴权失败,$_switchMsg';
          if (switchKeyOnRetry) dropHeld();
        } else if (res.statusCode >= 500) {
          pool.markError(key);
          lastError = '上游 ${res.statusCode},$_switchMsg';
          if (switchKeyOnRetry) dropHeld();
        } else {
          // 校验类 4xx(400/404/422 等):确定性错误,与 Key 无关——
          // 换 Key 毫无意义(实测 422 风暴:轮遍 300 个 Key 仍是同一答案),
          // 只同 Key 重试(无视 switchKeyOnRetry 设置);连续相同错误达
          // 上限后提前终止,避免对空气空转几分钟。
          pool.markOk(key);
          lastError = '上游 ${res.statusCode},同 Key 重试';
        }
        // 内容安全拦截是确定性错误:同一份输入换 Key / 重试都不会改变结果
        // (实测同一上下文在 qwen/inkling/minimax 多个模型、300 个 Key 上
        // 都被同一筛查拒绝)。立即终止,不再按 retryInterval 空转 3 次让
        // 用户干等 ~17-22s;错误体原样返回,由上层透传给客户端。
        if (isContentSafetyRejection(lastStatus, lastErrorBody)) {
          onAttempt?.call(
            attempt,
            limit,
            '内容安全拦截(input rejected by content safety),确定性错误,不再重试 (${key.masked})',
          );
          break;
        }
        onAttempt?.call(attempt, limit, '$lastError (${key.masked})');
        // 校验类 4xx 连续出现相同错误(同状态码 + 同错误体)达上限:
        // 确定性失败,提前终止(401/403/429/5xx 不适用——那些换 Key/等待
        // 后结果确实可能改变)。
        if (lastStatus >= 400 &&
            lastStatus < 500 &&
            lastStatus == prevStatus &&
            _bytesEqual(lastErrorBody, prevBody)) {
          identicalStreak++;
          if (identicalStreak >= _identicalErrorLimit) {
            onAttempt?.call(
              attempt,
              limit,
              '连续 $identicalStreak 次相同校验错误,提前终止重试',
            );
            break;
          }
        } else {
          identicalStreak = 1;
        }
      } on TimeoutException catch (_) {
        if (cancel?.isCancelled ?? false) break; // 取消导致的 abort 不算 Key 的错
        pool.markError(key);
        lastStatus = 504;
        lastError = '上游超时,$_switchMsg';
        if (switchKeyOnRetry) dropHeld();
        onAttempt?.call(attempt, limit, '$lastError (${key.masked})');
      } on SocketException catch (_) {
        if (cancel?.isCancelled ?? false) break;
        pool.markError(key);
        lastStatus = 502;
        lastError = '网络错误,$_switchMsg';
        if (switchKeyOnRetry) dropHeld();
        onAttempt?.call(attempt, limit, '$lastError (${key.masked})');
      } on HandshakeException catch (_) {
        if (cancel?.isCancelled ?? false) break;
        pool.markError(key);
        lastStatus = 502;
        lastError = 'TLS 握手失败,$_switchMsg';
        if (switchKeyOnRetry) dropHeld();
        onAttempt?.call(attempt, limit, '$lastError (${key.masked})');
      } catch (e) {
        if (cancel?.isCancelled ?? false) break;
        pool.markError(key);
        lastStatus = 500;
        lastError = '异常:$e';
        if (switchKeyOnRetry) dropHeld();
        onAttempt?.call(attempt, limit, '$lastError (${key.masked})');
      } finally {
        if (!keepAbortListener) cancel?.removeOnCancel(abortRequest);
      }

      // 重试间隔:等待期间流式请求的 SSE 心跳照常发送,保活对话。
      // 取消(客户端断开/服务停止)可提前结束等待,不再继续重试。
      if (attempt < limit && retryInterval > Duration.zero) {
        await (cancel?.wait(retryInterval) ??
            Future<void>.delayed(retryInterval));
      }
    }
    dropHeld();
    if (cancel?.isCancelled ?? false) {
      return UpstreamResult.error(
        attempts,
        499,
        utf8Of({
          'error': {
            'message': 'request cancelled: ${cancel!.reason ?? 'client gone'}',
            'type': 'cancelled',
          },
        }),
        lastUsedKey ?? _dummyKey(),
      );
    }
    return UpstreamResult.error(
      attempts,
      lastStatus,
      lastErrorBody ??
          utf8Of({
            'error': {
              'message': 'upstream failed after $limit attempts: $lastError',
              'type': 'upstream_error',
            },
          }),
      lastUsedKey ?? _dummyKey(),
    );
  }

  /// 重试日志里的换 Key 描述(429 除外,按当前设置)。
  String get _switchMsg => switchKeyOnRetry ? '换 Key 重试' : '同 Key 重试';

  /// 校验类 4xx 连续相同错误(同状态码 + 同错误体)的提前终止阈值。
  static const int _identicalErrorLimit = 3;

  /// 上游内容安全拦截的错误体特征(小写匹配)。NVIDIA NIM 网关对输入做
  /// 安全筛查,命中时返回 422/400 与 "input rejected by content safety
  /// screening";OpenAI 风格的 content_filter / content_policy 一并覆盖。
  static const List<String> _contentSafetyMarkers = <String>[
    'content safety',
    'safety screening',
    'input rejected by content',
    'content_filter',
    'content filter',
    'content policy',
    'content_policy',
    'content management policy',
  ];

  /// 是否为内容安全拦截:4xx 且错误体命中筛查特征。这类拒绝由请求内容
  /// (系统提示 / tools 定义 / 对话历史 / 工具输出)触发,与 Key、限流、
  /// 网络无关,重试或换 Key 都是同一答案,应快速失败而非空转重试。
  static bool isContentSafetyRejection(int status, List<int>? body) {
    if (status < 400 || status >= 500 || body == null || body.isEmpty) {
      return false;
    }
    String s;
    try {
      s = utf8.decode(body, allowMalformed: true).toLowerCase();
    } catch (_) {
      return false;
    }
    return _contentSafetyMarkers.any((m) => s.contains(m));
  }

  static bool _bytesEqual(List<int>? a, List<int>? b) {
    if (a == null || b == null) return false;
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void _applyHeaders(
    HttpClientRequest req,
    Map<String, String> headers,
    String key,
  ) {
    headers.forEach((k, v) {
      final lk = k.toLowerCase();
      if (lk == 'authorization' ||
          lk == 'host' ||
          lk == 'content-length' ||
          lk == 'connection' ||
          lk == 'transfer-encoding') {
        return;
      }
      try {
        req.headers.set(k, v);
      } catch (_) {
        // 非法 header 忽略
      }
    });
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $key');
  }

  static Future<List<int>> _drain(HttpClientResponse res) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in res) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  static Duration _retryAfter(HttpClientResponse res) {
    final v = res.headers.value('retry-after');
    if (v == null) return const Duration(seconds: 60);
    final s = int.tryParse(v.trim());
    if (s == null) return const Duration(seconds: 60);
    return Duration(seconds: s.clamp(5, 120));
  }

  static List<int> utf8Of(Map<String, dynamic> json) =>
      utf8.encode(jsonEncode(json));

  // 池为空时的占位,避免 KeyInfo 可空判断散落各处
  static KeyInfo _dummyKey() => KeyInfo('(pool-empty)', '');

  void close() => _client.close(force: true);

  /// 强制终止所有在途上游连接(含仍在建立中的连接),随后换一个新的
  /// HttpClient——服务停止时调用,保证没有残留连接拖住进程;服务
  /// 再次启动时上游客户端照常可用。
  void abortAll() {
    try {
      _client.close(force: true);
    } catch (_) {
      // 已关闭等异常忽略
    }
    _client = _createClient();
  }
}
