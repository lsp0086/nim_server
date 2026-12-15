import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 串行化同一个 SSE 响应的 write + flush。
///
/// dart:io 的 HttpResponse.flush() 内部用 _isBound 防重入:并发调用会同步抛
/// StateError("StreamSink is bound to a stream")。保活定时器和事件写出都往
/// 同一个响应上写,不串行化就会互相打断——写事件时把这类错误当成客户端
/// 断开(clientGone),提前掐断流,客户端侧表现为「断流」。
class SerializedSseWriter {
  SerializedSseWriter(this._res, {this.flushTimeout = defaultFlushTimeout});

  final HttpResponse _res;
  Future<void> _chain = Future<void>.value();

  /// 已确认连接不可用(写失败 / 心跳超时)。
  bool clientGone = false;
  String? writeError;

  /// 单次 write + flush 的最长时间。客户端静默断开(进程被杀 / 窗口关闭)时,
  /// 底层 flush 可能永远不完成;没有超时兜底的话,保活会一直挂在半死连接上,
  /// 白占上游并发。
  final Duration flushTimeout;

  static const Duration defaultFlushTimeout = Duration(seconds: 5);

  /// 写入一段 SSE 文本;返回 false 表示连接已不可用。
  Future<bool> write(String text) {
    final task = _chain.then((_) async {
      if (clientGone) return false;
      try {
        // 直接写 UTF-8 字节:HttpResponse 的默认编码是 latin1,且 flush 后
        // encoding 不可变,中文事件用 write(String) 会抛「Contains invalid
        // characters」。
        _res.add(utf8.encode(text));
        await _res.flush().timeout(flushTimeout);
        return true;
      } catch (e) {
        clientGone = true;
        writeError ??= '$e';
        return false;
      }
    });
    _chain = task.then<void>((_) {});
    return task;
  }

  /// 写入一段原始字节(非 SSE 响应的透传路径);与 [write] 共用同一队列。
  Future<bool> writeBytes(List<int> bytes) {
    final task = _chain.then((_) async {
      if (clientGone) return false;
      try {
        _res.add(bytes);
        await _res.flush().timeout(flushTimeout);
        return true;
      } catch (e) {
        clientGone = true;
        writeError ??= '$e';
        return false;
      }
    });
    _chain = task.then<void>((_) {});
    return task;
  }
}

/// 客户端已断开(心跳写失败 / 上游读取期间发现):中止当前上游读取,
/// 尽快释放并发与 Key。
class ClientGoneAbort implements Exception {
  const ClientGoneAbort();
}

/// 模型输出循环中断信号:监视器检测到尾部周期重复 / 同工具连调时抛出,
/// 调用方捕获后掐断上游、带纠偏提示重开。
class LoopBreak implements Exception {
  LoopBreak(this.detail);

  final String detail;

  @override
  String toString() => 'LoopBreak($detail)';
}

/// 文本尾部周期重复检测:对最近窗口做 KMP 最小周期判定。
/// 窗口整体由同一小块重复 3 次以上铺满即判循环,避免逐 period 扫描的高开销。
bool hasTripleRepeatWindow(String tail) {
  const windows = [240, 600, 1200];
  for (final w in windows) {
    if (tail.length < w) continue;
    final seg = tail.substring(tail.length - w);
    final p = _minPeriod(seg);
    if (p >= 16 && w >= p * 3 && _isPeriodic(seg, p)) return true;
  }
  // 短文本:整体够 3 个周期也算(至少 96 字,避免误杀短回复)。
  if (tail.length >= 96 && tail.length < 240) {
    final p = _minPeriod(tail);
    if (p >= 16 && tail.length >= p * 3 && _isPeriodic(tail, p)) return true;
  }
  return false;
}

int _minPeriod(String s) {
  final n = s.length;
  final pi = List<int>.filled(n, 0);
  for (var i = 1; i < n; i++) {
    var j = pi[i - 1];
    while (j > 0 && s.codeUnitAt(i) != s.codeUnitAt(j)) {
      j = pi[j - 1];
    }
    if (s.codeUnitAt(i) == s.codeUnitAt(j)) j++;
    pi[i] = j;
  }
  final p = n - pi[n - 1];
  return p <= 0 ? n : p;
}

bool _isPeriodic(String s, int p) {
  for (var i = p; i < s.length; i++) {
    if (s.codeUnitAt(i) != s.codeUnitAt(i - p)) return false;
  }
  return true;
}

class _ToolCallAcc {
  String name = '';
  final StringBuffer args = StringBuffer();
}

/// OpenAI Chat Completions SSE 流监视器:解析上游 `data:` 事件,累计正文与
/// 工具调用,检测复读 / 同工具连调,并记录响应元信息(id/model/created)
/// 与 finish 状态。ProxyServer 用它在原样透传的同时获得「读懂流」的能力。
class OpenAiStreamMonitor {
  OpenAiStreamMonitor({this.holdFinish = false});

  /// 是否扣住「无工具调用的正常收尾」事件(假审批 / 自动续流用)。
  final bool holdFinish;

  final StringBuffer _fullText = StringBuffer();
  int _fullTextLen = 0;
  int _textLength = 0;
  String _loopTail = '';

  final Map<int, _ToolCallAcc> _toolCalls = <int, _ToolCallAcc>{};
  final Set<int> _finalized = <int>{};
  int _maxToolIndex = -1;
  int _toolCallCount = 0;
  String _currentCallId = '';

  String? _lastToolSig;
  String? _lastToolName;
  int _sameToolSigStreak = 0;
  int _sameToolNameStreak = 0;

  /// 上游给的 finish_reason(已出现的最后一个)。
  String? finishReason;
  bool finishSeen = false;
  bool hasOutput = false;
  bool sawDone = false;

  /// 响应元信息(合成 SSE 事件时沿用上游的 id/model/created)。
  String? responseId;
  String? responseModel;
  int? created;

  int get textLength => _textLength;
  int get toolCallCount => _toolCallCount;

  /// 自动续流审计用:本回合正文(最多前 6000 字,审计只看结论不需要全文)。
  String get auditText => _fullText.toString();

  /// 循环重开时带给上游的重复片段(尾部最多 300 字)。
  String get loopExcerpt => _loopTail.length > 300
      ? _loopTail.substring(_loopTail.length - 300)
      : _loopTail;

  /// 只叙述、零工具调用、非异常结束(正常 stop / 截断 length):
  /// 该 finish 事件可以被扣住,稍后改写为假审批或走自动续流审计。
  bool get holdableFinish =>
      holdFinish &&
      finishSeen &&
      _toolCallCount == 0 &&
      (finishReason == 'stop' ||
          finishReason == 'length' ||
          finishReason == 'pause_turn');

  /// 处理一条已拼接好的 SSE 事件(以空行结尾)。
  /// 返回 true 表示该事件是需要扣住的收尾事件(调用方暂不写出);
  /// 检测到循环时抛 [LoopBreak]。
  bool feed(String event) {
    var hold = false;
    for (final rawLine in const LineSplitter().convert(event)) {
      final line = rawLine.trimRight();
      if (!line.startsWith('data:')) continue;
      final payload = line.substring(5).trim();
      if (payload.isEmpty) continue;
      if (payload == '[DONE]') {
        sawDone = true;
        continue;
      }
      Map<String, dynamic> json;
      try {
        final decoded = jsonDecode(payload);
        if (decoded is! Map<String, dynamic>) continue;
        json = decoded;
      } catch (_) {
        continue;
      }
      responseId ??= json['id']?.toString();
      final m = json['model'];
      if (m is String && m.isNotEmpty) responseModel ??= m;
      final c = json['created'];
      if (c is int) created ??= c;

      final choices = json['choices'];
      if (choices is! List) continue;
      for (final ch in choices) {
        if (ch is! Map) continue;
        var contentInEvent = false;
        final delta = ch['delta'];
        if (delta is Map) {
          final content = delta['content'];
          if (content is String && content.isNotEmpty) {
            contentInEvent = true;
            hasOutput = true;
            _onText(content); // 可能抛 LoopBreak
          }
          final toolCalls = delta['tool_calls'];
          if (toolCalls is List) {
            for (final tc in toolCalls) {
              if (tc is! Map) continue;
              contentInEvent = true;
              hasOutput = true;
              _onToolCall(tc); // 可能抛 LoopBreak
            }
          }
        }
        final fr = ch['finish_reason'];
        if (fr is String && fr.isNotEmpty) {
          _finalizeAllToolCalls();
          finishSeen = true;
          finishReason = fr;
          // 收尾事件本身不带正文/工具增量时才可扣住,避免连带丢内容。
          if (!contentInEvent &&
              holdFinish &&
              _toolCallCount == 0 &&
              (fr == 'stop' || fr == 'length' || fr == 'pause_turn')) {
            hold = true;
          }
        }
      }
    }
    return hold;
  }

  void _onText(String text) {
    _textLength += text.length;
    _fullTextLen += text.length;
    if (_fullTextLen <= 6000) _fullText.write(text);
    _loopTail += text;
    if (_loopTail.length > 1500) {
      _loopTail = _loopTail.substring(_loopTail.length - 1500);
    }
    // 同一段话来回说、越说越长:尾部窗口被同一小块铺满 3 次即判循环。
    // 阈值:周期 ≥16 字(避免短句/标点误杀),窗口至少够 3 个周期。
    if (_textLength >= 240 && hasTripleRepeatWindow(_loopTail)) {
      throw LoopBreak('text-repeat len=$_textLength');
    }
  }

  void _onToolCall(Map tc) {
    final idxRaw = tc['index'];
    int idx;
    if (idxRaw is num) {
      idx = idxRaw.toInt();
    } else {
      // 少数上游不带 index:按 id 变化推断是否是新的一次调用。
      final id = tc['id']?.toString() ?? '';
      if (id.isNotEmpty && _currentCallId.isNotEmpty && id != _currentCallId) {
        _maxToolIndex++;
      }
      idx = _maxToolIndex < 0 ? 0 : _maxToolIndex;
      if (id.isNotEmpty) _currentCallId = id;
    }
    if (idx > _maxToolIndex) {
      _finalizeToolCallsBelow(idx);
      _maxToolIndex = idx;
    }
    final call = _toolCalls.putIfAbsent(idx, () {
      _toolCallCount++;
      return _ToolCallAcc();
    });
    final fn = tc['function'];
    if (fn is Map) {
      final name = fn['name'];
      if (name is String && name.isNotEmpty) call.name = name;
      final args = fn['arguments'];
      if (args is String) {
        call.args.write(args);
      } else if (args is Map) {
        call.args.write(jsonEncode(args));
      }
    }
  }

  void _finalizeToolCallsBelow(int idx) {
    for (final entry in _toolCalls.entries) {
      if (entry.key < idx) _finalizeCall(entry.key, entry.value);
    }
  }

  void _finalizeAllToolCalls() {
    for (final entry in _toolCalls.entries) {
      _finalizeCall(entry.key, entry.value);
    }
  }

  void _finalizeCall(int index, _ToolCallAcc call) {
    if (!_finalized.add(index)) return;
    final name = call.name;
    final args = call.args.toString();
    if (name.isEmpty && args.isEmpty) return;
    // 同一个工具带同一参数连调 3 次:也是循环的典型症状。
    final sig = '$name::$args';
    _sameToolSigStreak = (sig == _lastToolSig) ? _sameToolSigStreak + 1 : 1;
    _lastToolSig = sig;
    _sameToolNameStreak = (name.isNotEmpty && name == _lastToolName)
        ? _sameToolNameStreak + 1
        : 1;
    _lastToolName = name;
    if (_sameToolSigStreak >= 3) {
      throw LoopBreak('same-tool-sig name=$name x$_sameToolSigStreak');
    }
    // 同名连调放宽到 5 次:不同参数的连调可能是合法的分页/重试。
    if (_sameToolNameStreak >= 5) {
      throw LoopBreak('same-tool-name name=$name x$_sameToolNameStreak');
    }
  }
}
