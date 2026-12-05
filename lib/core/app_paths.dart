import 'dart:io';

/// 应用私有数据目录 (~/.nim_server)，配置 / 日志 / 模型缓存都放在这里。
/// 这些内容不应提交到开源仓库。
class AppPaths {
  AppPaths._();

  static final String homeDir = _resolveHome();

  /// 数据根目录
  static final String dataDir = '$homeDir/.nim_server';

  /// 配置文件
  static final String configFile = '$dataDir/config.json';

  /// 日志目录
  static final String logDir = '$dataDir/logs';
  static final String logFile = '$logDir/nim_server.log';

  /// 模型缓存
  static final String modelsCacheFile = '$dataDir/models_cache.json';

  /// Key 私有目录默认位置(后续从私有仓库拉取,见 README)
  static final String defaultKeysDir = '$dataDir/keys';

  static String _resolveHome() {
    final home =
        Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        Directory.current.path;
    return home;
  }

  static Future<void> ensureDataDirs() async {
    for (final dir in [dataDir, logDir]) {
      try {
        await Directory(dir).create(recursive: true);
      } catch (_) {
        // 只读文件系统等场景下忽略,功能降级为内存日志
      }
    }
  }

  /// 按平台打开目录,供界面"打开目录"按钮使用。
  static Future<bool> openDir(String path) async {
    if (!await Directory(path).exists()) return false;
    try {
      if (Platform.isMacOS) {
        await Process.start('open', [path], mode: ProcessStartMode.detached);
      } else if (Platform.isWindows) {
        await Process.start('explorer', [
          path,
        ], mode: ProcessStartMode.detached);
      } else {
        await Process.start('xdg-open', [
          path,
        ], mode: ProcessStartMode.detached);
      }
      return true;
    } catch (_) {
      return false;
    }
  }
}
