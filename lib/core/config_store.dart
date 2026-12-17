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
    this.retryIntervalSeconds = 1,
    this.switchKeyOnRetry = true,
    this.maxConcurrentRequests = 64,
    this.maxInFlightPerKey = 1,
    this.streamIdleTimeoutSeconds = 120,
    this.autoContinueStream = false,
    this.dumpBlockedBody = false,
    Map<String, String>? virtualModelsInit,
    this.switchAlias = 'nim-switch',
    List<String>? switchOptionsInit,
    int switchActiveIndex = 0,
    int switchActiveIndexInit = 0,
  }) : virtualModels = virtualModelsInit ?? <String, String>{} {
    final activeInit = switchActiveIndexInit != 0
        ? switchActiveIndexInit
        : switchActiveIndex;
    // 切换候选按别名登记;默认只给 Switch 别名一份 A/B 候选
    switchOptionsByAlias[switchAlias] = switchOptionsInit ??
        ['nvidia/nemotron-3.5-bolt-e4b', 'moonshotai/kimi-k3.1-pro'];
    switchActiveByAlias[switchAlias] = activeInit;
    // 保证 Switch 别名始终有指向(自定义表未包含该别名时补默认目标)
    virtualModels[switchAlias] ??=
        switchOptionsByAlias[switchAlias]![switchActiveByAlias[switchAlias]!];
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

  /// 每个请求最多尝试的次数(除 200 外的任何响应/异常都会重试)。
  int maxAttempts;

  /// 两次尝试之间的等待秒数(0 = 立即重试)。等待期间流式请求的
  /// SSE 心跳照常发送,保活对话。
  int retryIntervalSeconds;

  /// 重试时是否切换 Key(默认切换)。关闭后仅 429 限流仍强制换 Key,
  /// 其余错误(401/403/5xx/其他)用同一 Key 重试。
  bool switchKeyOnRetry;

  /// 并发上限:同时向上游转发的最大请求数(超限排队,等 overloadWaitSeconds
  /// 后回 429,避免连接/句柄无限增长)。
  int maxConcurrentRequests;

  /// 同一个 Key 最多同时服务的请求数(把并发负载摊到更多 Key 上)。
  /// Key 数少于并发数时自动放宽,不会拒绝服务。
  int maxInFlightPerKey;

  /// 上游流(SSE/分批响应)空闲超时秒数:超过该时长没有新数据即中断转发,
  /// 防止上游挂死占住连接。
  int streamIdleTimeoutSeconds;

  /// 自动续流:流式收尾不再弹用户确认(假审批),改由 AI �连审 3 轮;
  /// 任一轮判未完成直接续跑拼接,三轮全过才收尾。
  bool autoContinueStream;

  /// 内容安全拦截时是否把完整请求体转储到日志目录(诊断用,含对话/系统提示/
  /// 工具定义,默认关闭;仅排查"被内容安全拦截"时临时打开,排查完关闭)。
  bool dumpBlockedBody;

  /// 虚拟模型表:别名 → 真实模型 id。
  /// 请求体里的 model 命中别名时,代理会改写成真实模型再转发,
  /// 客户端软件只需固定填别名,在程序里即可切换真实模型。
  Map<String, String> virtualModels;

  /// Switch 模型:一个别名在两个目标之间切换(界面开关即翻转)。
  String switchAlias;

  /// 切换候选:别名 → 候选真实模型列表(任意虚拟模型别名都可登记;
  /// 列表 ≥2 个即视为「可切换」,界面点「切换」即在候选间翻转)。
  Map<String, List<String>> switchOptionsByAlias = <String, List<String>>{};

  /// 各可切换别名当前停靠的候选下标。
  Map<String, int> switchActiveByAlias = <String, int>{};

  /// 兼容旧字段:读写 switchAlias 专属的候选列表 / 当前下标。
  List<String> get switchOptions =>
      switchOptionsByAlias[switchAlias] ?? const <String>[];
  set switchOptions(List<String> v) =>
      switchOptionsByAlias[switchAlias] = List<String>.from(v);

  int get switchActiveIndex => switchActiveByAlias[switchAlias] ?? 0;
  set switchActiveIndex(int v) => switchActiveByAlias[switchAlias] = v;

  /// 某别名的切换候选列表(未登记返回空)。
  List<String> optionsOf(String alias) =>
      switchOptionsByAlias[alias] ?? const <String>[];

  /// 某别名当前停靠的候选下标。
  int activeIndexOf(String alias) => switchActiveByAlias[alias] ?? 0;

  /// 别名是否有 ≥2 个候选(可切换)。
  bool isSwitchable(String alias) => optionsOf(alias).length >= 2;

  /// Switch 当前指向的别名(永远等于 switchAlias)。
  String get switchTarget => virtualModels[switchAlias] ?? '';

  set switchTarget(String model) => virtualModels[switchAlias] = model;

  /// 翻转指定别名(默认 switchAlias)在当前候选间的停靠位置。
  void flipSwitch([String? alias]) {
    final a = alias ?? switchAlias;
    final options = switchOptionsByAlias[a];
    if (options == null || options.length < 2) return;
    final idx = (switchActiveByAlias[a]! + 1) % options.length;
    switchActiveByAlias[a] = idx;
    virtualModels[a] = options[idx];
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
        config.maxAttempts = (json['maxAttempts'] as int? ?? config.maxAttempts)
            .clamp(1, 50);
        config.retryIntervalSeconds =
            (json['retryIntervalSeconds'] as int? ??
                    config.retryIntervalSeconds)
                .clamp(0, 300);
        config.switchKeyOnRetry =
            json['switchKeyOnRetry'] as bool? ?? config.switchKeyOnRetry;
        config.maxConcurrentRequests =
            (json['maxConcurrentRequests'] as int? ??
                    config.maxConcurrentRequests)
                .clamp(1, 2000);
        config.maxInFlightPerKey =
            (json['maxInFlightPerKey'] as int? ?? config.maxInFlightPerKey)
                .clamp(1, 64);
        config.streamIdleTimeoutSeconds =
            (json['streamIdleTimeoutSeconds'] as int? ??
                    config.streamIdleTimeoutSeconds)
                .clamp(10, 3600);
        config.autoContinueStream =
            json['autoContinueStream'] as bool? ?? config.autoContinueStream;
        config.dumpBlockedBody =
            json['dumpBlockedBody'] as bool? ?? config.dumpBlockedBody;
        final vm = json['virtualModels'];
        if (vm is Map) {
          config.virtualModels = vm.map(
            (k, v) => MapEntry(k.toString(), v.toString()),
          );
        }
        config.switchAlias =
            json['switchAlias'] as String? ?? config.switchAlias;
        // 切换候选:先清掉构造函数里的默认登记(避免自定义 switchAlias
        // 残留默认别名的幽灵条目),再从文件重建
        config.switchOptionsByAlias = {};
        config.switchActiveByAlias = {};
        // 新格式按别名映射;旧格式(switchOptions/switchActiveIndex
        // 仅描述 switchAlias)整体迁移进来
        final soByAlias = json['switchOptionsByAlias'];
        if (soByAlias is Map) {
          config.switchOptionsByAlias = soByAlias.map((k, v) => MapEntry(
                k.toString(),
                (v as List).map((e) => e.toString()).toList(),
              ));
        }
        final saByAlias = json['switchActiveByAlias'];
        if (saByAlias is Map) {
          config.switchActiveByAlias = saByAlias.map(
            (k, v) => MapEntry(k.toString(), v is int ? v : 0),
          );
        }
        final so = json['switchOptions'];
        if (so is List && so.isNotEmpty) {
          config.switchOptionsByAlias[config.switchAlias] =
              so.map((e) => e.toString()).toList();
        }
        final saIdx = json['switchActiveIndex'];
        if (saIdx is int) {
          config.switchActiveByAlias[config.switchAlias] = saIdx;
        }
        // 文件里完全没有切换候选时,给 Switch 别名一份默认 A/B
        if (!config.switchOptionsByAlias.containsKey(config.switchAlias)) {
          config.switchOptionsByAlias[config.switchAlias] = [
            'nvidia/nemotron-3.5-bolt-e4b',
            'moonshotai/kimi-k3.1-pro',
          ];
        }
        config.switchActiveByAlias.putIfAbsent(config.switchAlias, () => 0);
        // 以各别名当前停靠位置自愈虚拟模型表
        for (final e in config.switchOptionsByAlias.entries) {
          final options = e.value;
          if (options.isEmpty) continue;
          final idx = (config.switchActiveByAlias[e.key] ?? 0).clamp(
            0,
            options.length - 1,
          );
          config.switchActiveByAlias[e.key] = idx;
          config.virtualModels[e.key] = options[idx];
        }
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
        'retryIntervalSeconds': retryIntervalSeconds,
        'switchKeyOnRetry': switchKeyOnRetry,
        'maxConcurrentRequests': maxConcurrentRequests,
        'maxInFlightPerKey': maxInFlightPerKey,
        'streamIdleTimeoutSeconds': streamIdleTimeoutSeconds,
        'autoContinueStream': autoContinueStream,
        'dumpBlockedBody': dumpBlockedBody,
        'virtualModels': virtualModels,
        'switchAlias': switchAlias,
        'switchOptions': switchOptions,
        'switchActiveIndex': switchActiveIndex,
        'switchOptionsByAlias': switchOptionsByAlias,
        'switchActiveByAlias': switchActiveByAlias,
      }),
    );
  }
}
