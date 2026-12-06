// 核心逻辑单元测试(纯 Dart,不依赖界面与网络)。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nim_server/core/config_store.dart';
import 'package:nim_server/core/key_pool.dart';
import 'package:nim_server/core/nim_catalog.dart';

/// 构造一小段 build.nvidia.com 的 SSR flight 数据作为夹具。
const catalogFixture = '''
self.__next_f.push([1,"{\\"resourceType\\":\\"ENDPOINT\\",\\"resourceId\\":\\"org/test\\",\\"msgTimestamp\\":1,\\"createdBy\\":\\"x\\",\\"orgName\\":\\"org\\",\\"name\\":\\"test-model\\",\\"displayName\\":\\"Test\\",\\"labels\\":[{\\"key\\":\\"publisher\\",\\"values\\":[\\"nvidia\\"]},{\\"key\\":\\"nimType\\",\\"values\\":[\\"Free Endpoint\\"]},{\\"key\\":\\"playgroundType\\",\\"values\\":[\\"chat\\"]}]}"])
self.__next_f.push([1,"{\\"resourceType\\":\\"ENDPOINT\\",\\"resourceId\\":\\"org/paid\\",\\"msgTimestamp\\":2,\\"createdBy\\":\\"x\\",\\"orgName\\":\\"org\\",\\"name\\":\\"paid-model\\",\\"labels\\":[{\\"key\\":\\"publisher\\",\\"values\\":[\\"x-inc\\"]},{\\"key\\":\\"nimType\\",\\"values\\":[\\"Deployable\\"]}]}"])
''';

void main() {
  group('目录解析(build.nvidia.com nimType 标签)', () {
    test('解析出端点并按 Free Endpoint 标记免费', () {
      final entries = ModelCatalogService.parseCatalogHtml(catalogFixture);
      expect(entries.length, 2);

      final free = entries.firstWhere((e) => e.name == 'test-model');
      expect(free.isFreeEndpoint, true);
      expect(free.publisher, 'nvidia');
      expect(free.playground, contains('chat'));

      final paid = entries.firstWhere((e) => e.name == 'paid-model');
      expect(paid.isFreeEndpoint, false);
    });
  });

  group('KeyPool', () {
    test('从目录加载 key 并轮换 / 冷却', () async {
      final dir = await Directory.systemTemp.createTemp('nim_keys_test');
      try {
        await File('${dir.path}/a.txt').writeAsString(
          '# 注释\nnvapi-aaaa11112222333344\nnvapi-bbbb55556666777788\n\nnvapi-aaaa11112222333344\n',
        ); // 重复行应被跳过
        await File('${dir.path}/b.txt').writeAsString('nvapi-cccc9999000011112222');

        final pool = KeyPool();
        final n = await pool.loadFromDir(dir.path);
        expect(n, 3);
        expect(pool.loadedFiles.length, 2);

        final k1 = pool.acquire()!;
        final k2 = pool.acquire()!;
        expect(k1.key, isNot(k2.key));

        pool.markRateLimited(k1);
        expect(k1.isBlocked, true);
        expect(pool.blockedCount, 1);
        expect(k1.cooldownSeconds, greaterThan(0));

        pool.markOk(k1);
        expect(k1.isBlocked, false);
        expect(pool.stats()['total'], 3);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('目录不存在时返回 0', () async {
      final pool = KeyPool();
      expect(await pool.loadFromDir('/nonexistent/keys'), 0);
    });
  });

  group('AppConfig', () {
    test('默认值包含固定地址与固定 Key', () async {
      final c = AppConfig();
      expect(c.host, '127.0.0.1');
      expect(c.port, 8000);
      expect(c.apiKey.startsWith('sk-'), true);
      expect(c.maxAttempts, 10);
      expect(c.refreshIntervalSeconds, 60);
    });

    test('虚拟模型 / Switch 默认与翻转', () {
      final c = AppConfig();
      expect(c.switchAlias, 'nim-switch');
      expect(c.virtualModels['nim-switch'], c.switchOptions.first);
      final a = c.switchTarget;
      c.flipSwitch();
      final b = c.switchTarget;
      expect(a, isNot(b));
      expect(c.switchActiveIndex, 1);
      expect(c.virtualModels['nim-switch'], b);
      c.flipSwitch();
      expect(c.switchTarget, a);
    });

    test('自定义虚拟模型表', () {
      final c = AppConfig(
        virtualModelsInit: {'my-fast': 'nvidia/nemotron-3.5-bolt-e4b'},
      );
      // Switch 别名会自动补上,共 2 条
      expect(c.virtualModels.length, 2);
      expect(c.virtualModels['my-fast'], 'nvidia/nemotron-3.5-bolt-e4b');
      expect(c.switchTarget, isNotEmpty);
    });
  });
}
