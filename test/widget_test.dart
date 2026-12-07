// 核心逻辑单元测试(纯 Dart,不依赖界面与网络)。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nim_server/core/config_store.dart';
import 'package:nim_server/core/key_pool.dart';
import 'package:nim_server/core/nim_catalog.dart';
import 'package:nim_server/core/proxy_server.dart';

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

    test('flight chunk 手工扫描:转义还原 / 截断片段跳过 / 畸形输入不抛', () {
      // 有效 chunk(含 \u00e9 与 \" 转义)+ 一个没有 ]) 结尾的截断片段 +
      // 最后一个有效 chunk
      const mixed = '''
prefix garbage
self.__next_f.push([1,"{\\"resourceType\\":\\"ENDPOINT\\",\\"name\\":\\"esc\\u00e9-model\\",\\"labels\\":[{\\"key\\":\\"nimType\\",\\"values\\":[\\"Free Endpoint\\"]}]}"])
noise self.__next_f.push([1,"truncated fragment without closing
self.__next_f.push([1,"{\\"resourceType\\":\\"ENDPOINT\\",\\"name\\":\\"after-truncation\\",\\"labels\\":[]}"])
''';
      final entries = ModelCatalogService.parseCatalogHtml(mixed);
      expect(entries.map((e) => e.name), ['escé-model', 'after-truncation']);
      final free = entries.firstWhere((e) => e.name == 'esc\u00e9-model');
      expect(free.isFreeEndpoint, true);
    });

    test('超长未闭合片段不抛 StackOverflow(旧的正则提取会炸)', () {
      // 200 万个字符的未闭合片段 + 其后一个正常 chunk。
      // 旧实现的正则 `(?:[^"\\]|\\.)*` 在畸形输入上会耗尽回溯栈。
      final html = [
        'x' * 100_000,
        'self.__next_f.push([1,"',
        'a' * 2_000_000,
        'self.__next_f.push([1,"{\\"resourceType\\":\\"ENDPOINT\\",\\"name\\":\\"survivor\\",\\"labels\\":[]}"])',
      ].join();
      final sw = Stopwatch()..start();
      final entries = ModelCatalogService.parseCatalogHtml(html);
      expect(entries.map((e) => e.name), ['survivor']);
      expect(sw.elapsedMilliseconds, lessThan(2000));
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

    test('并发:acquire 优先空闲 Key,全忙时放宽并记 inFlight', () async {
      final dir = await Directory.systemTemp.createTemp('nim_keys_conc');
      try {
        await File('${dir.path}/a.txt').writeAsString(
          'nvapi-aaaa11112222333344\nnvapi-bbbb55556666777788\n',
        );
        final pool = KeyPool();
        await pool.loadFromDir(dir.path);

        final k1 = pool.acquire(maxInFlightPerKey: 1)!;
        final k2 = pool.acquire(maxInFlightPerKey: 1)!;
        expect(k1.key, isNot(k2.key));
        expect(k1.inFlight, 1);
        expect(k2.inFlight, 1);
        expect(pool.stats()['inFlight'], 2);

        // 两个 Key 都在途:第 3 个请求放宽到"在途最少"(不会拒绝服务)
        final k3 = pool.acquire(maxInFlightPerKey: 1)!;
        expect(k3.key, k1.key); // 都在途,取轮询序里先到的那个
        expect(k3.inFlight, 2);

        // k3 就是重复在途的那个 Key;两次 release 后在途归零,重新变成空闲优先进
        pool.release(k1);
        pool.release(k3);
        expect(k3.inFlight, 0);
        final k4 = pool.acquire(maxInFlightPerKey: 1)!;
        expect(k4.key, k1.key);
        expect(k4.inFlight, 1);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('并发:全部冷却时放行最快恢复的 Key', () async {
      final dir = await Directory.systemTemp.createTemp('nim_keys_cool');
      try {
        await File('${dir.path}/a.txt').writeAsString(
          'nvapi-aaaa11112222333344\nnvapi-bbbb55556666777788\n',
        );
        final pool = KeyPool();
        await pool.loadFromDir(dir.path);
        pool.markRateLimited(pool.keys[0]); // 60s
        pool.markAuthError(pool.keys[1]); // 10 分钟
        expect(pool.blockedCount, 2);

        // 仍返回一个 Key(最快恢复的是 60s 那个),由上游决定最终成败
        final k = pool.acquire()!;
        expect(k.key, pool.keys[0].key);
        expect(k.inFlight, 1);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('并发:重载是原子替换,不会出现空池中间态', () async {
      final dirA = await Directory.systemTemp.createTemp('nim_keys_ra');
      final dirB = await Directory.systemTemp.createTemp('nim_keys_rb');
      try {
        await File('${dirA.path}/a.txt').writeAsString(
          'nvapi-aaaa11112222333344\nnvapi-bbbb55556666777788\n',
        );
        await File('${dirB.path}/b.txt').writeAsString(
          'nvapi-cccc9999000011112222\n',
        );
        final pool = KeyPool();
        expect(await pool.loadFromDir(dirA.path), 2);

        // 重载中持有旧 Key 引用:旧对象仍可用(markOk 不抛异常),
        // 新 acquire 走新列表
        final old = pool.acquire()!;
        expect(await pool.loadFromDir(dirB.path), 1);
        expect(pool.keys.single.key, 'nvapi-cccc9999000011112222');
        pool.markOk(old);
        final fresh = pool.acquire()!;
        expect(fresh.key, isNot(old.key));
        expect(fresh.inFlight, 1);

        // 重载到空目录:一次性替换为空,不留半张表
        expect(await pool.loadFromDir('/nonexistent/keys'), 0);
        expect(pool.keys, isEmpty);
        expect(pool.acquire(), isNull);
      } finally {
        await dirA.delete(recursive: true);
        await dirB.delete(recursive: true);
      }
    });
  });

  group('RequestGate(全局并发闸门)', () {
    test('超限排队、释放后 FIFO 放行、超时明确拒绝', () async {
      final gate = RequestGate(2);
      expect(await gate.acquire(), true);
      expect(await gate.acquire(), true);
      expect(gate.active, 2);
      expect(gate.waiting, 0);

      final third = gate.acquire();
      final fourth = gate.acquire();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(gate.waiting, 2);

      gate.release(); // 放行 third
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(await third, true);
      expect(gate.active, 2);
      expect(gate.waiting, 1);

      // 超时:不占用名额,直接返回 false(调用方回 429)
      final t0 = DateTime.now();
      expect(await gate.acquire(wait: const Duration(milliseconds: 60)), false);
      expect(DateTime.now().difference(t0).inMilliseconds, greaterThanOrEqualTo(50));
      expect(gate.active, 2);

      gate.release(); // 放行 fourth
      expect(await fourth, true);
      gate.release();
      gate.release();
      expect(gate.active, 0);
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
      expect(c.maxConcurrentRequests, 64);
      expect(c.maxInFlightPerKey, 1);
      expect(c.streamIdleTimeoutSeconds, 120);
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
