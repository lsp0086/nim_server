// 无界面模式:直接启动代理服务(适合服务器 / Docker / CI 场景)。
// 界面模式请运行 Flutter 应用。
//
// 用法:
//   dart run bin/serve.dart [--keys-dir 目录] [--port 8000] [--host 127.0.0.1] [--api-key sk-xxx]
import 'dart:async';
import 'dart:io';

import 'package:nim_server/core/app_paths.dart';
import 'package:nim_server/core/config_store.dart';
import 'package:nim_server/core/key_pool.dart';
import 'package:nim_server/core/log_store.dart';
import 'package:nim_server/core/nim_catalog.dart';
import 'package:nim_server/core/nim_upstream.dart';
import 'package:nim_server/core/proxy_server.dart';

Future<void> main(List<String> args) async {
  String? keysDir;
  int? port;
  String? host;
  String? apiKey;

  for (var i = 0; i < args.length; i++) {
    switch (args[i]) {
      case '--keys-dir':
        keysDir = args[++i];
      case '--port':
        port = int.tryParse(args[++i]);
      case '--host':
        host = args[++i];
      case '--api-key':
        apiKey = args[++i];
    }
  }

  await AppPaths.ensureDataDirs();
  final config = await AppConfig.load();
  final keys = keysDir ?? AppPaths.resolveKeysDir(config.keysDir);
  final listenHost = host ?? config.host;
  final listenPort = port ?? config.port;
  final clientKey = apiKey ?? config.apiKey;

  final log = LogStore(); // add() 内部已同步打印,无需再监听打印(会重复输出)

  final pool = KeyPool();
  final count = await pool.loadFromDir(keys);
  if (count == 0) {
    log.error('Key 目录为空: $keys — 请放入私有 key 文件(每行一个 nvapi-xxx)后重试。');
    exitCode = 2;
    return;
  }
  log.success('已加载 $count 个 Key(来源 ${pool.loadedFiles.length} 个文件)');

  final upstream = NimUpstream(
    pool: pool,
    maxAttempts: config.maxAttempts,
    retryInterval: Duration(seconds: config.retryIntervalSeconds),
    switchKeyOnRetry: config.switchKeyOnRetry,
    maxInFlightPerKey: config.maxInFlightPerKey,
    onAttempt: (attempt, max, msg) => log.info('重试 $attempt/$max: $msg'),
  );

  ModelRefreshResult? modelResult;
  final catalog = ModelCatalogService(pool);
  final cached = await catalog.loadCacheFromDisk();
  if (cached != null) modelResult = cached;

  void logModels(String prefix) {
    final r = modelResult!;
    final err = r.error == null ? '' : ' (警告: ${r.error})';
    log.success('$prefix: 免费 ${r.freeCount} / 共 ${r.models.length}$err');
  }

  Future<ModelRefreshResult?> modelsProvider() async {
    if (modelResult == null) {
      modelResult = await catalog.refresh();
      logModels('模型清单');
    }
    return modelResult;
  }

  // 每 60 秒自动刷新免费模型清单
  Timer.periodic(Duration(seconds: config.refreshIntervalSeconds), (_) async {
    modelResult = await catalog.refresh();
    logModels('模型清单已刷新');
  });

  final server = ProxyServer(
    host: listenHost,
    port: listenPort,
    apiKey: clientKey,
    pool: pool,
    upstream: upstream,
    log: log,
    modelsProvider: modelsProvider,
    maxConcurrentRequests: config.maxConcurrentRequests,
    streamIdleTimeout: Duration(seconds: config.streamIdleTimeoutSeconds),
    autoContinueStream: config.autoContinueStream,
    virtualModels: config.virtualModels,
  );

  await server.start();
  log.info('客户端 Base URL : http://$listenHost:$listenPort/v1');
  log.info('客户端固定 Key  : $clientKey');
  await modelsProvider();

  // Ctrl+C 退出
  ProcessSignal.sigint.watch().listen((_) async {
    await server.stop();
    exit(0);
  });

  // 保持运行(Ctrl+C 触发上面的 sigint 监听退出)
  await Future<void>.delayed(const Duration(days: 36500));
}
