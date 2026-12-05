import 'dart:convert';
import 'dart:io';

import 'app_paths.dart';

/// 应用配置,持久化在 ~/.nim_server/config.json(不属于开源内容)。
class AppConfig {
  AppConfig({
    this.host = '127.0.0.1',
    this.port = 8000,
    this.apiKey = 'sk-nim300-7f3a9c2e1b4d6f80',
    this.keysDir = '',
    this.autoRefreshModels = true,
    this.refreshIntervalSeconds = 60,
    this.maxAttempts = 10,
  });

  String host;
  int port;

  /// 对客户端暴露的固定 API Key(客户端软件里统一填它)。
  String apiKey;

  /// Key 私有目录(后续从私有仓库拉取)。

  String keysDir;
  bool autoRefreshModels;
  int refreshIntervalSeconds;

  /// 每个请求最多尝试的次数(命中 429/5xx/超时即轮换 Key 重试)。
  int maxAttempts;

  static Future<AppConfig> load() async {
    final config = AppConfig();
    try {
      final file = File(AppPaths.configFile);
      if (await file.exists()) {
        final json =
            jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        config.host = json['host'] as String? ?? config.host;
        config.port = json['port'] as int? ?? config.port;
        config.apiKey = json['apiKey'] as String? ?? config.apiKey;
        config.keysDir = json['keysDir'] as String? ?? config.keysDir;
        config.autoRefreshModels =
            json['autoRefreshModels'] as bool? ?? config.autoRefreshModels;
        config.refreshIntervalSeconds =
            json['refreshIntervalSeconds'] as int? ??
            config.refreshIntervalSeconds;
        config.maxAttempts = json['maxAttempts'] as int? ?? config.maxAttempts;
      }
    } catch (_) {
      // 配置损坏时使用默认值
    }
    if (config.keysDir.isEmpty) {
      config.keysDir = AppPaths.defaultKeysDir;
    }
    return config;
  }

  Future<void> save() async {
    await AppPaths.ensureDataDirs();
    final file = File(AppPaths.configFile);
    await file.writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'host': host,
        'port': port,
        'apiKey': apiKey,
        'keysDir': keysDir,
        'autoRefreshModels': autoRefreshModels,
        'refreshIntervalSeconds': refreshIntervalSeconds,
        'maxAttempts': maxAttempts,
      }),
    );
  }
}
