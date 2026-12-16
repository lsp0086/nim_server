import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:nim_server/core/log_store.dart';

void main() {
  group('LogStore 文件写入', () {
    test('并发 add 200 条:文件行数与顺序严格一致(串行写队列)', () async {
      final dir = await Directory.systemTemp.createTemp('nimlog');
      addTearDown(() => dir.delete(recursive: true));
      final path = '${dir.path}/nim_server.log';

      final log = LogStore(filePath: path);
      // 高频并发调用(消息长度略有差异,便于核对顺序);旧实现每次
      // open/append/close 的并发追加在同一文件上会交错甚至丢行。
      for (var i = 0; i < 200; i++) {
        log.info('line-$i-${'x' * (i % 9)}');
      }
      await log.dispose(); // 等待写队列清空并关闭句柄

      final content = await File(path).readAsString();
      final lines = content.split('\n')..removeLast(); // 末尾换行产生的空串
      expect(lines.length, 200, reason: '并发写入丢失了行');
      for (var i = 0; i < 200; i++) {
        expect(
          lines[i],
          contains('line-$i-'),
          reason: '第 $i 行顺序错乱: ${lines[i]}',
        );
        expect(lines[i], contains('[INFO]'));
      }
    });

    test('消息包含多行内容:整体按顺序落盘不丢', () async {
      final dir = await Directory.systemTemp.createTemp('nimlog');
      addTearDown(() => dir.delete(recursive: true));
      final path = '${dir.path}/nim_server.log';

      final log = LogStore(filePath: path);
      log.error('多行消息第一行\n第二行');
      log.warn('错误体: {"error":{"message":"upstream unavailable"}}');
      await log.dispose();

      final content = await File(path).readAsString();
      expect(content, contains('多行消息第一行\n第二行'));
      expect(content, contains('upstream unavailable'));
      expect(content.indexOf('多行消息'), lessThan(content.indexOf('upstream')));
    });
  });
}
