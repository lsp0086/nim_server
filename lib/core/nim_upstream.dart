import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'key_pool.dart';

/// 一次上游调用的结果。stream 非空时表示 2xx 响应已拿到响应头、
/// body 尚未消费(调用方逐块透传给客户端,SSE 与非 SSE 同路)。
/// attempts 是本次 send 实际发生的上游尝试次数——每个请求独有,
/// 并发下不会互相覆盖(旧实现用共享实例字段,日志/统计会串号)。
class UpstreamResult {
  UpstreamResult.ok(this.attempts, HttpClientResponse res, this.key)
    : response = res,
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
  });

  final int attempts;
  final int status;
  final HttpClientResponse? response;
  final Stream<List<int>>? stream;
  final List<int>? bodyBytes;
  final HttpHeaders? headers;
  final KeyInfo key;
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

  final _client = HttpClient()
    // 空闲连接主动断开,避免复用到上游已关闭的 keep-alive 连接
    //(复用半死连接会让相邻两次并发请求各浪费一次重试)。
    ..idleTimeout = const Duration(seconds: 60);

  /// 发送请求。2xx(含非 SSE)一律返回可流式透传的结果;除 200 外的任何
  /// 状态(429/401/403/5xx/其他 4xx)与网络异常都会按 [maxAttempts] 重试,
  /// 期间每次间隔 [retryInterval](流式请求由代理侧心跳保活),
  /// 直到拿到 2xx 或尝试耗尽——失败不再"直接返回",而是重试到底。
  Future<UpstreamResult> send({
    required String method,
    required String path,
    required Map<String, String> headers,
    List<int>? body,
    bool stream = false,
  }) async {
    String lastError = 'no attempts';
    int lastStatus = 503;
    List<int>? lastErrorBody;
    var attempts = 0;

    KeyInfo? heldKey; // 当前持有的 Key(不换 Key 时跨尝试复用)
    var holding = false;

    // 归还持有的 Key(换 Key 或整个请求结束时);重复调用安全。
    void dropHeld() {
      if (holding) {
        pool.release(heldKey!);
        holding = false;
      }
    }

    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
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
      holding = true;
      try {
        final uri = Uri.parse('$upstreamOrigin$path');
        final req = await _client.openUrl(method, uri).timeout(connectTimeout);
        _applyHeaders(req, headers, key.key);
        if (body != null && body.isNotEmpty) req.add(body);
        final res = await req.close().timeout(readTimeout);

        // 2xx:一律流式透传(非 SSE 也边收边转发,省内存、降首字节延迟)
        if (res.statusCode >= 200 && res.statusCode < 300) {
          pool.markOk(key);
          dropHeld();
          return UpstreamResult.ok(attempts, res, key);
        }

        // 非 2xx:读掉错误体后按策略决定换不换 Key,间隔 retryInterval 再试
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
          // 其余非 2xx(如 400/404):同样重试,Key 本身无过错仅计数
          pool.markOk(key);
          lastError = '上游 ${res.statusCode},$_switchMsg';
          if (switchKeyOnRetry) dropHeld();
        }
        onAttempt?.call(attempt, maxAttempts, '$lastError (${key.masked})');
      } on TimeoutException catch (_) {
        pool.markError(key);
        lastStatus = 504;
        lastError = '上游超时,$_switchMsg';
        if (switchKeyOnRetry) dropHeld();
        onAttempt?.call(attempt, maxAttempts, '$lastError (${key.masked})');
      } on SocketException catch (_) {
        pool.markError(key);
        lastStatus = 502;
        lastError = '网络错误,$_switchMsg';
        if (switchKeyOnRetry) dropHeld();
        onAttempt?.call(attempt, maxAttempts, '$lastError (${key.masked})');
      } on HandshakeException catch (_) {
        pool.markError(key);
        lastStatus = 502;
        lastError = 'TLS 握手失败,$_switchMsg';
        if (switchKeyOnRetry) dropHeld();
        onAttempt?.call(attempt, maxAttempts, '$lastError (${key.masked})');
      } catch (e) {
        pool.markError(key);
        lastStatus = 500;
        lastError = '异常:$e';
        if (switchKeyOnRetry) dropHeld();
        onAttempt?.call(attempt, maxAttempts, '$lastError (${key.masked})');
      }

      // 重试间隔:等待期间流式请求的 SSE 心跳照常发送,保活对话
      if (attempt < maxAttempts && retryInterval > Duration.zero) {
        await Future<void>.delayed(retryInterval);
      }
    }
    dropHeld();
    return UpstreamResult.error(
      attempts,
      lastStatus,
      lastErrorBody ??
          utf8Of({
            'error': {
              'message':
                  'upstream failed after $maxAttempts attempts: $lastError',
              'type': 'upstream_error',
            },
          }),
      _dummyKey(),
    );
  }

  /// 重试日志里的换 Key 描述(429 除外,按当前设置)。
  String get _switchMsg => switchKeyOnRetry ? '换 Key 重试' : '同 Key 重试';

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
}
