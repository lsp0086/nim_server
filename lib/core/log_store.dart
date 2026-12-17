import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:io';

import 'app_paths.dart';

enum LogLevel { info, warn, error, success }

class LogEntry {
  LogEntry(this.time, this.level, this.message);

  final DateTime time;
  final LogLevel level;
  final String message;

  String get timeText =>
      '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}:${time.second.toString().padLeft(2, '0')}';

  String get levelText => switch (level) {
    LogLevel.info => 'INFO',
    LogLevel.warn => 'WARN',
    LogLevel.error => 'ERROR',
    LogLevel.success => 'OK',
  };
}

/// 内存日志 + 追加写文件(best effort),上限 1000 条。
///
/// 文件写入说明:请求高峰期 add() 的调用频率很高,若每次都 fire-and-forget
/// 地 open/append/close,多个写入 future 会在同一文件上交错(实测出现过
/// 字节级交错、整行丢失)。因此这里用单一长驻 IOSink + 串行写队列:同一
/// 进程内严格按 add 顺序落盘。跨进程(如 CLI serve 与 GUI 同时运行)仍可能
/// 交错,但两个进程本就各自有独立的写句柄与编码路径,不在此处解决。
class LogStore {
  LogStore({
    this.maxEntries = 1000,
    this.maxFileBytes = 1024 * 1024,
    String? filePath,
  }) : _filePath = filePath;

  final int maxEntries;

  /// 日志文件大小上限(字节)。单次运行落盘超过后停止写文件(内存/控制台不受
  /// 影响),防止重试风暴把文件无限撑大;重启服务时 resetForRestart 清空并重新计数。
  final int maxFileBytes;

  /// 覆盖日志文件路径(测试隔离用);null 时用 AppPaths.logFile。
  final String? _filePath;
  final List<LogEntry> entries = [];
  final _controller = StreamController<LogEntry>.broadcast();
  bool _fileReady = false;
  bool _fileBroken = false;
  bool _fileCapped = false;
  int _fileBytes = 0;
  IOSink? _sink;
  Future<void> _fileChain = Future<void>.value();

  Stream<LogEntry> get stream => _controller.stream;

  void add(String message, {LogLevel level = LogLevel.info}) {
    final entry = LogEntry(DateTime.now(), level, message);
    entries.add(entry);
    if (entries.length > maxEntries) {
      entries.removeRange(0, entries.length - maxEntries);
    }
    _controller.add(entry);
    // 微任务异步打印:stdout 是慢管道(IDE 控制台/| tee)时,同步 print 会阻塞
    // 请求线程、拖慢 SSE 首字节,推后再输出
    scheduleMicrotask(() {
      // ignore: avoid_print
      print('${entry.timeText} [${entry.levelText}] ${entry.message}');
    });
    _appendFile(entry);
  }

  void info(String m) => add(m, level: LogLevel.info);
  void warn(String m) => add(m, level: LogLevel.warn);
  void error(String m) => add(m, level: LogLevel.error);
  void success(String m) => add(m, level: LogLevel.success);

  void clear() => entries.clear();

  Future<void> _appendFile(LogEntry e) {
    final target = _filePath ?? AppPaths.logFile;
    final task = _fileChain.then((_) async {
      if (_fileBroken) return;
      try {
        if (!_fileReady) {
          _fileReady = true;
          if (_filePath == null) await AppPaths.ensureDataDirs();
          _sink = File(target).openWrite(mode: FileMode.append, encoding: utf8);
        }
        if (_fileCapped) return; // 达上限:本次运行不再落盘,内存/控制台照常
        final line =
            '${e.time.toIso8601String()} [${e.levelText}] ${e.message}\n';
        _sink!.write(line);
        await _sink!.flush();
        _fileBytes += utf8.encode(line).length;
        if (!_fileCapped && _fileBytes >= maxFileBytes) {
          _fileCapped = true;
          // ignore: avoid_print
          print('日志文件达到上限 $maxFileBytes 字节,本次运行停止写文件;'
              '重启服务会清空重建。');
        }
      } catch (err) {
        // 文件不可写/句柄失效:关掉旧句柄,只提示一次,后续降级为内存 + 控制台
        _fileBroken = true;
        try {
          await _sink?.close();
        } catch (_) {}
        _sink = null;
        // ignore: avoid_print
        print('日志文件写入失败($target): $err — 已降级为仅控制台输出');
      }
    });
    _fileChain = task;
    return task;
  }

  /// 重启服务时清空日志:串行等待在途写入,关闭句柄并把文件截断为 0,
  /// 重置上限/降级状态,使后续日志重新追加到空文件。内存 entries 与 UI 不清。
  Future<void> resetForRestart() {
    final task = _fileChain.then((_) async {
      try {
        await _sink?.flush();
      } catch (_) {}
      try {
        await _sink?.close();
      } catch (_) {}
      _sink = null;
      _fileReady = false;
      _fileCapped = false;
      _fileBytes = 0;
      final target = _filePath ?? AppPaths.logFile;
      try {
        if (_filePath == null) await AppPaths.ensureDataDirs();
        final f = File(target);
        if (await f.exists()) {
          await f.writeAsBytes(
            const <int>[],
            mode: FileMode.write,
            flush: true,
          );
        }
        _fileBroken = false;
      } catch (e) {
        // 截断失败(只读/测试沙箱等):保持降级标记,不影响内存与控制台日志
        _fileBroken = true;
        // ignore: avoid_print
        print('日志重启清空失败($target): $e');
      }
    });
    _fileChain = task.catchError((_) {});
    return task;
  }

  /// 等待文件写队列清空并关闭句柄(测试/退出时用)。
  Future<void> dispose() async {
    await _fileChain;
    try {
      await _sink?.close();
    } catch (_) {}
    _sink = null;
    await _controller.close();
  }
}
