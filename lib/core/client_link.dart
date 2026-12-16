import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// 手写 HTTP/1.1 响应的状态原因短语(不在表内的按 RFC 7230 省略)。
const Map<int, String> _reasonPhrases = {
  200: 'OK',
  201: 'Created',
  202: 'Accepted',
  204: 'No Content',
  400: 'Bad Request',
  401: 'Unauthorized',
  403: 'Forbidden',
  404: 'Not Found',
  405: 'Method Not Allowed',
  408: 'Request Timeout',
  413: 'Payload Too Large',
  422: 'Unprocessable Entity',
  429: 'Too Many Requests',
  499: 'Client Closed Request',
  500: 'Internal Server Error',
  502: 'Bad Gateway',
  503: 'Service Unavailable',
  504: 'Gateway Timeout',
};

/// JSON 编码兜底:与 /health 等本地端点一致的缩进风格。
String jsonEncodeSafe(Object body) {
  try {
    return const JsonEncoder.withIndent('  ').convert(body);
  } catch (_) {
    return '{"error":"encode failed"}';
  }
}

/// 接管客户端连接的原始 socket(HttpResponse.detachSocket)。
///
/// 为什么不直接用 HttpResponse 写响应:dart:io 的 HTTP 层对「客户端断开」
/// 是静默的——对端 FIN/RST 只会在连接内部 destroy,响应侧的 res.done 不
/// 完成、后续写全部瞬间假成功(数据被悄悄丢弃)。代理既收不到断开信号,
/// 心跳/回写也探测不到,于是客户端早就走了、上游重试还在空转(实测:
/// IDE 断开后 422 重试风暴照跑 50 次约 8 分钟)。
///
/// detachSocket 之后原始 socket 归本类所有:
///  - 读侧:对端 FIN → onDone、RST → onError,**可靠感知客户端离开**,
///    通过 onGone 通知上层取消会话、停止上游重试;
///  - 写侧:socket.add/flush 直达内核,写失败/挂起是真实可测的;
///  - HTTP 响应由本类手写(状态行/头/分帧),状态码语义与 HttpResponse
///    完全一致;SSE 用 chunked 帧(HTTP/1.0 退化为连接关闭分帧)。
class ClientLink {
  /// 单次写 + flush 的最长时间:客户端停止接收(流控挂住写)时以此兜底
  /// 判定断开,避免会话挂在半死连接上白占上游并发。
  static const Duration defaultFlushTimeout = Duration(seconds: 5);

  ClientLink._(
    this._socket, {
    required this.flushTimeout,
    required Map<String, String> baseHeaders,
    required bool chunked,
    void Function()? onGone,
  }) : _baseHeaders = baseHeaders,
       _chunkedEnabled = chunked,
       _onGone = onGone {
    // 读侧断开监听:对端关闭(FIN)/重置(RST)都会从这里浮出。
    // 剩余请求字节(正常为空)不消费,只关心连接存活状态。
    _socket.listen(
      (_) {},
      onError: (Object e) => _markGone('socket error: $e'),
      onDone: () => _markGone('对端关闭连接'),
      cancelOnError: true,
    );
  }

  /// 在写出任何响应字节之前调用。失败返回 null(理论上仅在响应头已
  /// 写出等非法时序下发生),调用方应自行回退/终止。
  static Future<ClientLink?> attach(
    HttpResponse res, {
    required Duration flushTimeout,
    required bool chunked,
    void Function()? onGone,
  }) async {
    // detach 前把已设置的头拷出来,手写响应头时原样带上。注意只挑应用层
    // 主动设置的头(CORS 等):dart:io 会在 res.headers 里预置默认值
    //(transfer-encoding: chunked、默认 content-type、安全头),照搬会把
    // 定长响应污染成 chunked、产生重复头。
    final base = <String, String>{};
    res.headers.forEach((k, v) {
      if (!k.toLowerCase().startsWith('access-control-')) return;
      base[k] = v.join(', ');
    });
    final Socket socket;
    try {
      socket = await res.detachSocket(writeHeaders: false);
    } catch (_) {
      return null;
    }
    return ClientLink._(
      socket,
      flushTimeout: flushTimeout,
      baseHeaders: base,
      chunked: chunked,
      onGone: onGone,
    );
  }

  final Socket _socket;
  final Duration flushTimeout;
  final Map<String, String> _baseHeaders;
  final bool _chunkedEnabled;
  final void Function()? _onGone;

  Future<void> _chain = Future<void>.value();

  /// 已确认连接不可用(对端断开 / 写失败 / flush 超时)。
  bool clientGone = false;
  String? writeError;
  bool _headWritten = false;
  bool _chunked = false;
  bool _finished = false;

  /// 响应是否已收尾(优雅关闭或强制断开)。
  bool get finished => _finished;

  /// 写状态行 + 响应头。SSE 传 chunked:true(自动分块帧);定长响应传
  /// contentLength。头会立即 flush(与「流式提前提交」语义一致)。
  /// 返回 false 表示连接已不可用。
  Future<bool> writeHead(
    int status,
    Map<String, String> headers, {
    bool chunked = false,
    int? contentLength,
  }) {
    return _enqueue(() async {
      if (clientGone) return false;
      if (_headWritten) return true;
      _chunked = chunked && _chunkedEnabled;
      _headWritten = true;
      final reason = _reasonPhrases[status];
      final b = BytesBuilder(copy: false)
        ..add(
          utf8.encode(
            'HTTP/1.1 $status${reason == null ? '' : ' $reason'}\r\n',
          ),
        );
      _baseHeaders.forEach((k, v) => b.add(utf8.encode('$k: $v\r\n')));
      headers.forEach((k, v) => b.add(utf8.encode('$k: $v\r\n')));
      if (_chunked) b.add(utf8.encode('transfer-encoding: chunked\r\n'));
      if (contentLength != null) {
        b.add(utf8.encode('content-length: $contentLength\r\n'));
      }
      b.add(utf8.encode('connection: close\r\n\r\n'));
      return _addAndFlush(b.takeBytes(), 'writeHead');
    });
  }

  /// 写一段文本(SSE 事件 / 心跳);返回 false 表示连接已不可用。
  Future<bool> write(String text) => writeBytes(utf8.encode(text));

  /// 写一段原始字节;SSE(chunked)模式自动加分块帧,空数据直接成功。
  Future<bool> writeBytes(List<int> bytes) {
    return _enqueue(() => _bytesNow(bytes));
  }

  /// 手写一个 JSON 响应(状态码 + content-length + body),行为与原
  /// HttpResponse 版 _json 一致(缩进 JSON + UTF-8 字节)。
  Future<bool> writeJson(int status, Object body) {
    final bytes = utf8.encode(jsonEncodeSafe(body));
    return _enqueue(() async {
      if (clientGone) return false;
      if (!await _headNow(status, {
        'content-type': 'application/json; charset=utf-8',
      }, contentLength: bytes.length)) {
        return false;
      }
      return _bytesNow(bytes);
    });
  }

  /// 收尾:chunked 模式补终止块,随后优雅关闭连接。幂等。
  Future<void> finish() {
    _finished = true; // 立刻标记,避免竞态下把对端关闭误报成断开
    return _enqueue(() async {
      try {
        if (_headWritten && _chunked && !clientGone) {
          await _addAndFlush(utf8.encode('0\r\n\r\n'), 'finish');
        }
        await _socket.flush().timeout(flushTimeout, onTimeout: () {});
        await _socket.close().timeout(flushTimeout, onTimeout: () {});
      } catch (_) {
        // 连接已不可用:无需再抛
      }
    });
  }

  /// 不回任何响应,直接断开(客户端已消失 / 放弃排队 / 异常兜底)。幂等。
  void abort() {
    _finished = true;
    try {
      _socket.destroy();
    } catch (_) {}
  }

  Future<bool> _bytesNow(List<int> bytes) async {
    if (clientGone) return false;
    if (!_headWritten) return false;
    if (bytes.isEmpty) return true;
    if (_chunked) {
      final b = BytesBuilder(copy: false)
        ..add(utf8.encode('${bytes.length.toRadixString(16)}\r\n'))
        ..add(bytes)
        ..add(utf8.encode('\r\n'));
      return _addAndFlush(b.takeBytes(), 'write');
    }
    return _addAndFlush(Uint8List.fromList(bytes), 'write');
  }

  Future<bool> _headNow(
    int status,
    Map<String, String> headers, {
    int? contentLength,
  }) async {
    if (clientGone) return false;
    if (_headWritten) return true;
    _chunked = false;
    _headWritten = true;
    final reason = _reasonPhrases[status];
    final b = BytesBuilder(copy: false)
      ..add(
        utf8.encode('HTTP/1.1 $status${reason == null ? '' : ' $reason'}\r\n'),
      );
    _baseHeaders.forEach((k, v) => b.add(utf8.encode('$k: $v\r\n')));
    headers.forEach((k, v) => b.add(utf8.encode('$k: $v\r\n')));
    if (contentLength != null) {
      b.add(utf8.encode('content-length: $contentLength\r\n'));
    }
    b.add(utf8.encode('connection: close\r\n\r\n'));
    return _addAndFlush(b.takeBytes(), 'writeHead');
  }

  Future<bool> _addAndFlush(List<int> bytes, String op) async {
    try {
      _socket.add(bytes);
      await _socket.flush().timeout(flushTimeout);
      return true;
    } catch (e) {
      _markGone('$op 写失败: $e');
      return false;
    }
  }

  void _markGone(String reason) {
    if (clientGone || _finished) return;
    clientGone = true;
    writeError ??= reason;
    _onGone?.call();
  }

  Future<T> _enqueue<T>(Future<T> Function() task) {
    final f = _chain.then((_) => task());
    _chain = f.then<void>((_) {}, onError: (_) {});
    return f;
  }
}
