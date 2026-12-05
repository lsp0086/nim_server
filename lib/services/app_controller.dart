import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/config_store.dart';
import '../core/key_pool.dart';
import '../core/log_store.dart';
import '../core/nim_catalog.dart';
import '../core/nim_upstream.dart';
import '../core/proxy_server.dart';

/// 应用中枢:加载配置 / Key 池,启停代理服务,定时拉取模型清单。
class AppController extends ChangeNotifier {
  AppController() {
    log = LogStore();
    pool = KeyPool();
  }

  late final LogStore log;
  late final KeyPool pool;
  late AppConfig config;
  late NimUpstream upstream;
  late ModelCatalogService catalogService;
  ProxyServer? server;

  Timer? _refreshTimer;
  Timer? _uiTimer;

  List<NimModel> models = const [];
  ModelRefreshResult? modelResult;
  bool modelsLoading = false;
  String? modelsError;
  DateTime? modelsRefreshedAt;

  bool get serviceRunning => server?.isRunning ?? false;
  String get address =>
      server?.address ?? 'http://${config.host}:${config.port}/v1';
  int get keysCount => pool.keys.length;

  /// 模型缓存是否还在有效期内(默认 60 秒)。
  bool get _modelsFresh {
    final t = modelsRefreshedAt;
    if (t == null) return false;
    return DateTime.now().difference(t).inSeconds <
        config.refreshIntervalSeconds;
  }

  Future<void> init() async {
    config = await AppConfig.load();
    upstream = NimUpstream(
      pool: pool,
      maxAttempts: config.maxAttempts,
      onAttempt: (attempt, max, msg) => log.info('重试 $attempt/$max: $msg'),
    );
    catalogService = ModelCatalogService(pool);
    final cached = await catalogService.loadCacheFromDisk();
    if (cached != null) {
      modelResult = cached;
      models = cached.models;
      modelsRefreshedAt = cached.refreshedAt;
    }
    server = ProxyServer(
      host: config.host,
      port: config.port,
      apiKey: config.apiKey,
      pool: pool,
      upstream: upstream,
      log: log,
      modelsProvider: _modelsForServer,
    );
    log.info('nim_server 初始化完成,Key 目录: ${config.keysDir}');
    await loadKeys();
    await refreshModels(force: true);

    // 界面秒级刷新(Key 冷却倒计时等)
    _uiTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => notifyListeners(),
    );
    _scheduleRefreshTimer();
  }

  Future<void> loadKeys() async {
    final n = await pool.loadFromDir(config.keysDir);
    if (n == 0) {
      log.warn('Key 目录为空或不存在: ${config.keysDir} — 请将私有 key 文件放入该目录后点击"重新加载"');
    } else {
      log.success('已加载 $n 个 Key(来源 ${pool.loadedFiles.length} 个文件)');
    }
    notifyListeners();
  }

  Future<void> startService() async {
    if (serviceRunning) return;
    if (pool.keys.isEmpty) {
      log.error('无法启动:Key 池为空,请先配置 Key 私有目录');
      return;
    }
    try {
      config.apiKey = server!.apiKey = config.apiKey;
      await server!.start();
      log.info('客户端接入地址: ${server!.address}  固定 Key: ${config.apiKey}');
      _scheduleRefreshTimer();
      notifyListeners();
    } catch (e) {
      log.error('启动失败(端口 ${config.port} 可能被占用): $e');
      notifyListeners();
    }
  }

  Future<void> stopService() async {
    await server?.stop();
    notifyListeners();
  }

  /// 端口/地址等变更后重启服务(未运行则仅重建对象)。
  Future<void> restartService() async {
    final wasRunning = serviceRunning;
    if (wasRunning) await server!.stop();
    if (pool.keys.isEmpty) {
      log.error('重启失败:Key 池为空');
      return;
    }
    try {
      await server!.start();
      scheduleRefreshTimer();
    } catch (e) {
      log.error('重启失败(端口 ${config.port} 可能被占用): $e');
    }
    notifyListeners();
  }

  void scheduleRefreshTimer() => _scheduleRefreshTimer();

  Future<void> saveConfig() async {
    await config.save();
    log.info('配置已保存');
  }

  /// 领域配置变更后重建服务对象(端口/Host 变更需重启生效)。
  void applyConfigToServer() {
    server!
      ..host = config.host
      ..port = config.port
      ..apiKey = config.apiKey;
    upstream.maxAttempts = config.maxAttempts;
  }

  void _scheduleRefreshTimer() {
    _refreshTimer?.cancel();
    if (!config.autoRefreshModels) return;
    _refreshTimer = Timer.periodic(
      Duration(seconds: config.refreshIntervalSeconds),
      (_) => refreshModels(force: false),
    );
  }

  /// 拉取免费模型清单:定时(默认 60s)与手动按钮共用。
  Future<void> refreshModels({bool force = true}) async {
    if (modelsLoading) return;
    if (!force && _modelsFresh) return;
    modelsLoading = true;
    notifyListeners();
    try {
      final r = await catalogService.refresh();
      modelResult = r;
      models = r.models;
      modelsRefreshedAt = r.refreshedAt;
      modelsError = r.error;
      if (force) {
        if (r.error != null) {
          log.warn('模型刷新完成(部分失败): ${r.error}');
        } else {
          log.success(
            '模型清单已刷新: 共 ${r.models.length} 个可调用,其中免费 ${r.freeCount} 个',
          );
        }
      }
    } catch (e) {
      modelsError = '$e';
      log.error('模型刷新失败: $e');
    } finally {
      modelsLoading = false;
      notifyListeners();
    }
  }

  /// 供代理服务 /v1/models 使用:缓存有效期内直接返回,过期才后台刷新。
  Future<ModelRefreshResult?> _modelsForServer() async {
    if (_modelsFresh) return modelResult;
    if (modelResult != null && modelsLoading) return modelResult;
    await refreshModels(force: false);
    return modelResult;
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    _uiTimer?.cancel();
    server?.stop();
    super.dispose();
  }
}
