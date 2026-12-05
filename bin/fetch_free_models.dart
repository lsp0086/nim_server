// 手动拉取 NIM 免费模型清单(与界面"立即刷新"、60 秒定时任务同一套逻辑)。
//
// 用法:
//   dart run bin/fetch_free_models.dart            # 打印免费模型列表
//   dart run bin/fetch_free_models.dart --json     # 输出 JSON
//   dart run bin/fetch_free_models.dart --all     # 同时列出付费/未知模型
import 'dart:convert';
import 'dart:io';

import 'package:nim_server/core/app_paths.dart';
import 'package:nim_server/core/config_store.dart';
import 'package:nim_server/core/key_pool.dart';
import 'package:nim_server/core/nim_catalog.dart';

Future<void> main(List<String> args) async {
  final asJson = args.contains('--json');
  final showAll = args.contains('--all');
  String? keysDir;
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--keys-dir' && i + 1 < args.length) {
      keysDir = args[++i];
    }
  }

  final config = await AppConfig.load();
  final pool = KeyPool();
  final count = await pool.loadFromDir(keysDir ?? config.keysDir);
  if (count == 0) {
    stderr.writeln('Key 目录为空: ${config.keysDir}');
    stderr.writeln('请先将私有 key 文件(每行一个 nvapi-xxx)放入该目录,然后重试。');
    exitCode = 2;
    return;
  }

  final service = ModelCatalogService(pool);
  final result = await service.refresh();
  final outPath = '${AppPaths.dataDir}/nim_free_models.json';
  await File(outPath).writeAsString(
    const JsonEncoder.withIndent('  ').convert({
      'refreshedAt': result.refreshedAt.toIso8601String(),
      'freeModels': result.models
          .where((m) => m.isFree)
          .map((m) => m.id)
          .toList(),
      'allModels': result.models
          .map((m) => {'id': m.id, 'publisher': m.publisher, 'free': m.isFree})
          .toList(),
    }),
  );

  if (asJson) {
    stdout.writeln(
      const JsonEncoder.withIndent('  ').convert({
        'refreshedAt': result.refreshedAt.toIso8601String(),
        'free': result.models.where((m) => m.isFree).map((m) => m.id).toList(),
        'total': result.models.length,
      }),
    );
    return;
  }

  stdout.writeln(
    '可调用模型: ${result.models.length} · 免费: ${result.freeCount}'
    ' · 目录端点: ${result.catalogTotal}',
  );
  if (result.error != null) stdout.writeln('警告: ${result.error}');
  stdout.writeln('已写入: $outPath\n');
  final free = result.models.where((m) => m.isFree).toList();
  final paid = result.models.where((m) => !m.isFree).toList();
  stdout.writeln('== 免费(Free Endpoint) ==');
  for (final m in free) {
    stdout.writeln('  ${m.id}  (${m.publisher})');
  }
  if (showAll) {
    stdout.writeln('\n== 付费/未标注 ==');
    for (final m in paid) {
      stdout.writeln('  ${m.id}  (${m.publisher})');
    }
  } else if (paid.isNotEmpty) {
    stdout.writeln('\n另有 ${paid.length} 个非免费模型(加 --all 查看)');
  }
}
