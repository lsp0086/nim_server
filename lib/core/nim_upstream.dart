import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'key_pool.dart';

/// 一次上游调用的结果。stream 非空时表示 SSE 流式响应(已判定状态码,尚未消费 body)。
class UpstreamResult {
  UpstreamResult.ok(HttpClientResponse res, this.key)
    : response = res,
      status = res.statusCode,
      headers = res.headers,
      stream = res,
      bodyBytes = null;

  UpstreamResult.error(this.status, this.bodyBytes, this.key)
    : headers = null,
      response = null,
      stream = null;

  final int status;
  final HttpClientResponse? response;
  final Stream<List<int>>? stream;
  final List<int>? bodyBytes;
  final HttpHeaders? headers;
  final KeyInfo key;
}

typedef AttemptLogger =
    void Function(int attempt, int maxAttempts, String message);

/// NVIDIA 上游客户端:从 Key 池轮换取 Key,429/401/5xx/超时自动换 Key 重试。
class NimUpstream {
  NimUpstream({
    required this.pool,
    this.maxAttempts = 10,
    this.connectTimeout = const Duration(seconds: 15),
    this.readTimeout = const Duration(seconds: 180),
    this.onAttempt,
  });

  final KeyPool pool;
  int maxAttempts;
  final Duration connectTimeout;
  final Duration readTimeout;
  final AttemptLogger? onAttempt;

  static const upstreamOrigin = 'https://integrate.api.nvidia.com';

  final _client = HttpClient();

  /// 最近一次 send 实际使用的上游尝试次数(供日志/统计)。
  int attemptsUsed = 1;

  /// 发送请求。stream=true 时用于 SSE 透传:命中非 2xx/429 会继续重试,
  /// 直到拿到 200 再交给调用方逐块转发。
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
    attemptsUsed = 1;

    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      attemptsUsed = attempt;
      final key = pool.acquire();
      if (key == null) {
        return UpstreamResult.error(
          503,
          utf8Of({'error': 'key pool empty'}),
          _dummyKey(),
        );
      }
      try {
        final uri = Uri.parse('$upstreamOrigin$path');
        final req = await _client.openUrl(method, uri).timeout(connectTimeout);
        _applyHeaders(req, headers, key.key);
        if (body != null && body.isNotEmpty) req.add(body);
        final res = await req.close().timeout(readTimeout);

        if (res.statusCode == 429) {
          pool.markRateLimited(key, retryAfter: _retryAfter(res));
          lastStatus = 429;
          lastError = '429 限流,换 Key 重试';
          lastErrorBody = await _drain(res);
          onAttempt?.call(attempt, maxAttempts, '$lastError (${key.masked})');
          continue;
        }
        if (res.statusCode == 401 || res.statusCode == 403) {
          pool.markAuthError(key);
          lastStatus = res.statusCode;
          lastError = '${res.statusCode} Key 鉴权失败,换 Key 重试';
          lastErrorBody = await _drain(res);
          onAttempt?.call(attempt, maxAttempts, '$lastError (${key.masked})');
          continue;
        }
        if (res.statusCode >= 500) {
          pool.markError(key);
          lastStatus = res.statusCode;
          lastError = '上游 ${res.statusCode},换 Key 重试';
          lastErrorBody = await _drain(res);
          onAttempt?.call(attempt, maxAttempts, '$lastError (${key.masked})');
          continue;
        }

        // 2xx 或 4xx(请求本身有问题,重试无意义,直接回给客户端)
        if (stream) {
          if (res.statusCode == 200) {
            pool.markOk(key);
            return UpstreamResult.ok(res, key);
          }
          final bytes = await _drain(res);
          pool.markOk(key);
          return UpstreamResult.error(res.statusCode, bytes, key);
        }
        final bytes = await _drain(res);
        pool.markOk(key);
        return UpstreamResult.error(res.statusCode, bytes, key);
      } on TimeoutException catch (_) {
        pool.markError(key);
        lastStatus = 504;
        lastError = '上游超时,换 Key 重试';
        onAttempt?.call(attempt, maxAttempts, '$lastError (${key.masked})');
      } on SocketException catch (_) {
        pool.markError(key);
        lastStatus = 502;
        lastError = '网络错误,换 Key 重试';
        onAttempt?.call(attempt, maxAttempts, '$lastError (${key.masked})');
      } on HandshakeException catch (_) {
        pool.markError(key);
        lastStatus = 502;
        lastError = 'TLS 握手失败,换 Key 重试';
        onAttempt?.call(attempt, maxAttempts, '$lastError (${key.masked})');
      } catch (e) {
        pool.markError(key);
        lastStatus = 500;
        lastError = '异常:$e';
        onAttempt?.call(attempt, maxAttempts, '$lastError (${key.masked})');
      }
    }
    return UpstreamResult.error(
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
