import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nim_server/core/sse_monitor.dart';

String _chunk({
  String id = 'chatcmpl-1',
  String model = 'm',
  int created = 1700000000,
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
    'created': created,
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

void main() {
  group('尾部周期复读检测', () {
    test('同一小块重复铺满窗口即判循环', () {
      const phrase = '这是一个用于测试循环检测的句子。'; // 16 字
      expect(hasTripleRepeatWindow(phrase * 20), true);
    });

    test('周期太短(小于 16 字)不判循环,避免误杀', () {
      expect(hasTripleRepeatWindow('abc' * 200), false);
    });

    test('长度 96~239 的整体周期也判循环', () {
      const phrase = '短窗口周期检测用的句子。'; // 12 字
      expect(hasTripleRepeatWindow(phrase * 10), false); // 周期 12 < 16
      const long = '短窗口里同样需要三个完整周期的长句。'; // 19 字
      expect(hasTripleRepeatWindow(long * 6), true);
    });

    test('正常长文本不误判', () {
      final text = StringBuffer();
      for (var i = 0; i < 40; i++) {
        text.write('第 $i 段:任务进度汇报与工具结果分析,$i 号文件已处理完成。');
      }
      expect(hasTripleRepeatWindow(text.toString()), false);
    });
  });

  group('OpenAI 流监视器', () {
    test('正文复读触发 LoopBreak 并保留片段摘录', () {
      final monitor = OpenAiStreamMonitor();
      const phrase = '这是一个用于测试循环检测的句子。';
      expect(() {
        for (var i = 0; i < 20; i++) {
          monitor.feed(_chunk(content: phrase));
        }
      }, throwsA(isA<LoopBreak>()));
      expect(monitor.loopExcerpt.length, lessThanOrEqualTo(300));
      expect(monitor.textLength, greaterThanOrEqualTo(240));
    });

    test('同一工具同一参数连调 3 次触发 LoopBreak', () {
      final monitor = OpenAiStreamMonitor();
      expect(() {
        for (var i = 0; i < 3; i++) {
          monitor.feed(
            _chunk(toolCalls: [_toolCall(i, 'read_file', '{"path":"a.txt"}')]),
          );
        }
        monitor.feed(_chunk(finishReason: 'tool_calls'));
      }, throwsA(isA<LoopBreak>()));
    });

    test('同名工具不同参数连调 5 次触发 LoopBreak,4 次不触发', () {
      final ok = OpenAiStreamMonitor();
      for (var i = 0; i < 4; i++) {
        ok.feed(_chunk(toolCalls: [_toolCall(i, 'search', '{"page":$i}')]));
      }
      ok.feed(_chunk(finishReason: 'tool_calls'));
      expect(ok.toolCallCount, 4);

      final loop = OpenAiStreamMonitor();
      expect(() {
        for (var i = 0; i < 5; i++) {
          loop.feed(_chunk(toolCalls: [_toolCall(i, 'search', '{"page":$i}')]));
        }
        loop.feed(_chunk(finishReason: 'tool_calls'));
      }, throwsA(isA<LoopBreak>()));
    });

    test('无工具调用的正常 stop 收尾可被扣住', () {
      final monitor = OpenAiStreamMonitor(holdFinish: true);
      expect(monitor.feed(_chunk(content: '好的,本轮完成。')), false);
      expect(monitor.feed(_chunk(finishReason: 'stop')), true);
      expect(monitor.holdableFinish, true);
      expect(monitor.finishReason, 'stop');
      expect(monitor.hasOutput, true);
      expect(monitor.auditText, contains('本轮完成'));
    });

    test('带工具调用的收尾不扣住;非 stop 收尾不扣住', () {
      final withTool = OpenAiStreamMonitor(holdFinish: true);
      expect(
        withTool.feed(
          _chunk(
            toolCalls: [_toolCall(0, 'run', '{}')],
            finishReason: 'tool_calls',
          ),
        ),
        false,
      );
      expect(withTool.holdableFinish, false);

      final length = OpenAiStreamMonitor(holdFinish: true);
      expect(length.feed(_chunk(finishReason: 'length')), true); // 截断也可扣留
      final noHold = OpenAiStreamMonitor();
      expect(noHold.feed(_chunk(finishReason: 'stop')), false);
      expect(noHold.holdableFinish, false);
    });

    test('记录响应 id/model/created 与 [DONE]', () {
      final monitor = OpenAiStreamMonitor();
      monitor.feed(
        _chunk(id: 'chatcmpl-9', model: 'moonshotai/kimi', content: 'hi'),
      );
      monitor.feed('data: [DONE]\n\n');
      expect(monitor.responseId, 'chatcmpl-9');
      expect(monitor.responseModel, 'moonshotai/kimi');
      expect(monitor.created, 1700000000);
      expect(monitor.sawDone, true);
    });
  });
}
