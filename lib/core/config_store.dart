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
    Map<String, String>? virtualModelsInit,
    this.switchAlias = 'nim-switch',
    List<String>? switchOptionsInit,
    this.switchActiveIndex = 0,
  }) : virtualModels = virtualModelsInit ?? <String, String>{},
       switchOptions =
           switchOptionsInit ??
           ['nvidia/nemotron-3.5-bolt-e4b', 'moonshotai/kimi-k3.1-pro'] {
    // 保证 Switch 别名始终有指向(自定义表未包含该别名时补默认目标)
    virtualModels[switchAlias] ??= switchOptions[switchActiveIndex];
  }

  String host;
  int port;

  /// 对客户端暴露的固定 API Key(客户端软件里统一填它)。
  String apiKey;

  /// Key 私有目录。留空 = 自动探测(同级的 nim_server_private 目录,
  /// 回落到 ~/.nim_server/keys);显式配置优先。
  String keysDir;
  bool autoRefreshModels;
  int refreshIntervalSeconds;

  /// 每个请求最多尝试的次数(命中 429/5xx/超时即轮换 Key 重试)。
  int maxAttempts;

  /// 虚拟模型表:别名 → 真实模型 id。
  /// 请求体里的 model 命中别名时,代理会改写成真实模型再转发,
  /// 客户端软件只需固定填别名,在程序里即可切换真实模型。
  Map<String, String> virtualModels;

  /// Switch 模型:一个别名在两个目标之间切换(界面开关即翻转)。
  String switchAlias;
  List<String> switchOptions;
  int switchActiveIndex;

  /// Switch 当前指向的别名(永远等于 switchAlias)。
  String get switchTarget => virtualModels[switchAlias] ?? '';

  set switchTarget(String model) => virtualModels[switchAlias] = model;

  /// 翻转 Switch 指向(0 ↔ 1),同步虚拟模型表。
  void flipSwitch() {
    if (switchOptions.length < 2) return;
    switchActiveIndex = (switchActiveIndex + 1) % switchOptions.length;
    virtualModels[switchAlias] = switchOptions[switchActiveIndex];
  }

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
        final vm = json['virtualModels'];
        if (vm is Map) {
          config.virtualModels = vm.map(
            (k, v) => MapEntry(k.toString(), v.toString()),
          );
        }
        config.switchAlias =
            json['switchAlias'] as String? ?? config.switchAlias;
        final so = json['switchOptions'];
        if (so is List && so.length >= 2) {
          config.switchOptions = so.map((e) => e.toString()).toList();
        }
        config.switchActiveIndex =
            (json['switchActiveIndex'] as int? ?? config.switchActiveIndex)
                .clamp(0, config.switchOptions.length - 1);
        // 以当前开关位置为准自愈虚拟模型表
        config.virtualModels[config.switchAlias] =
            config.switchOptions[config.switchActiveIndex];
      }
    } catch (_) {
      // 配置损坏时使用默认值
    }
    // keysDir 留空表示"自动探测"(见 AppPaths.resolveKeysDir)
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
        'virtualModels': virtualModels,
        'switchAlias': switchAlias,
        'switchOptions': switchOptions,
        'switchActiveIndex': switchActiveIndex,
      }),
    );
  }
}
