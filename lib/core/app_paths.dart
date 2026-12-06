import 'dart:io';

/// 应用私有数据目录 (~/.nim_server)，配置 / 日志 / 模型缓存都放在这里。
/// 这些内容不应提交到开源仓库。
class AppPaths {
  AppPaths._();

  static final String homeDir =
      Platform.environment['NIM_SERVER_HOME'] ?? _resolveHome();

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

  /// 自动探测 Key 私有目录(与 nim_server 同级的 nim_server_private)。
  /// 覆盖三种场景:开发运行(cwd=项目根)、macOS .app 打包(与 .app 同级)、
  /// 以及项目目录内的 nim_server_private 子目录。
  static List<String> keyDirCandidates() {
    final candidates = <String>[];
    void add(String p) {
      if (p.isNotEmpty && !candidates.contains(p)) candidates.add(p);
    }

    // 1. 以当前工作目录(flutter run 时即项目根)
    final cwd = Directory.current.path;
    add('$cwd/../nim_server_private');
    add('$cwd/nim_server_private');

    // 2. 从可执行文件向上逐级找:覆盖 Finder/终端直接启动 .app
    //    (cwd 不可控)以及 build/ 目录里未重签名的调试产物
    try {
      var dir = File(Platform.resolvedExecutable).parent;
      for (var i = 0; i < 10; i++) {
        add('${dir.path}/nim_server_private');
        add('${dir.parent.path}/nim_server_private');
        if (dir.parent.path == dir.path) break; // 已到文件系统根
        dir = dir.parent;
      }
    } catch (_) {
      // 平台异常时忽略
    }

    // 3. 最后回落到用户数据目录
    add(defaultKeysDir);
    return candidates;
  }

  static String? findPrivateKeysDir() {
    for (final c in keyDirCandidates()) {
      final d = Directory(c);
      if (d.existsSync()) return d.absolute.path;
    }
    return null;
  }

  /// 解析最终使用的 Key 目录:显式配置优先,否则自动探测,最后回落到默认目录。
  static String resolveKeysDir(String? configured) {
    if (configured != null && configured.isNotEmpty) return configured;
    return findPrivateKeysDir() ?? defaultKeysDir;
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
