import 'dart:async';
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
class LogStore {
  LogStore({this.maxEntries = 1000});

  final int maxEntries;
  final List<LogEntry> entries = [];
  final _controller = StreamController<LogEntry>.broadcast();
  bool _fileReady = false;

  Stream<LogEntry> get stream => _controller.stream;

  void add(String message, {LogLevel level = LogLevel.info}) {
    final entry = LogEntry(DateTime.now(), level, message);
    entries.add(entry);
    if (entries.length > maxEntries) {
      entries.removeRange(0, entries.length - maxEntries);
    }
    _controller.add(entry);
    _appendFile(entry);
  }

  void info(String m) => add(m, level: LogLevel.info);
  void warn(String m) => add(m, level: LogLevel.warn);
  void error(String m) => add(m, level: LogLevel.error);
  void success(String m) => add(m, level: LogLevel.success);

  void clear() => entries.clear();

  Future<void> _appendFile(LogEntry e) async {
    if (!_fileReady) {
      _fileReady = true;
      await AppPaths.ensureDataDirs();
    }
    try {
      final file = File(AppPaths.logFile);
      await file.writeAsString(
        '${e.time.toIso8601String()} [${e.levelText}] ${e.message}\n',
        mode: FileMode.append,
      );
    } catch (_) {
      // 文件不可写时静默降级
    }
  }

  Future<void> dispose() async => _controller.close();
}
