// 全页面渲染冒烟测试:覆盖布局异常类回归(如 Wrap 内放 Spacer 导致
// 后续子组件与整个页面无法渲染的问题,曾导致模型页"全灰")。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nim_server/core/config_store.dart';
import 'package:nim_server/core/nim_catalog.dart';
import 'package:nim_server/services/app_controller.dart';
import 'package:nim_server/ui/app.dart';
import 'package:nim_server/ui/pages/logs_page.dart';

AppController _fakeController() {
  final c = AppController();
  c.config = AppConfig();
  c.models = [
    NimModel(
      id: 'nvidia/nemotron-3.5-bolt-e4b',
      publisher: 'nvidia',
      isFree: true,
    ),
    NimModel(id: 'google/gemma-3-4b-it', publisher: 'google', isFree: false),
  ];
  c.modelResult = ModelRefreshResult(
    models: c.models,
    catalogTotal: 10,
    freeCount: 1,
    refreshedAt: DateTime.now(),
  );
  return c;
}

void main() {
  testWidgets('四个页签全部可渲染且内容可见', (tester) async {
    // 视口给大一点,避免 ListView 懒加载把控件挡在视口外
    tester.view.physicalSize = const Size(1600, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final c = _fakeController();
    await tester.pumpWidget(NimServerApp(controller: c));
    await tester.pump();

    // 顶栏
    expect(find.text('nim_server'), findsOneWidget);
    expect(find.text('启动服务'), findsOneWidget);

    // 服务页:统计磁贴 + proxy 卡片
    expect(find.text('总请求'), findsOneWidget);
    expect(find.text('客户端接入'), findsOneWidget);

    // 切到密钥页
    await tester.tap(find.text('密钥'));
    await tester.pump();
    expect(find.text('Key 私有目录(每行一个 nvapi-xxx,支持 *.txt)'), findsOneWidget);
    expect(find.text('保存并重载'), findsOneWidget);

    // 切到模型页(回归点)
    await tester.tap(find.text('模型'));
    await tester.pump();
    // 工具栏控件必须渲染出来
    expect(find.text('立即刷新'), findsOneWidget);
    expect(find.text('只看免费'), findsOneWidget);
    // Switch 卡片
    expect(find.text('Switch 模型'), findsOneWidget);
    // 模型 id 会同时出现在下拉候选、别名行和列表行,只要至少出现即可
    expect(find.text('nvidia/nemotron-3.5-bolt-e4b'), findsWidgets);
    expect(find.text('google/gemma-3-4b-it'), findsOneWidget);
    expect(find.text('FREE'), findsOneWidget);
    expect(find.text('付费/未知'), findsOneWidget);

    // 切到日志页
    await tester.tap(find.text('日志'));
    await tester.pump();
    expect(find.text('运行日志'), findsOneWidget);
  });

  testWidgets('日志搜索:命中计数 + 上下跳转 + 无匹配提示', (tester) async {
    tester.view.physicalSize = const Size(1600, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final c = _fakeController();
    c.log.info('启动代理');
    c.log.error('上游 503 kimi-k3.1-pro');
    c.log.info('普通日志');
    c.log.warn('换 Key 重试 kimi-k3.1-pro');

    await tester.pumpWidget(NimServerApp(controller: c));
    await tester.pump();
    await tester.tap(find.text('日志'));
    await tester.pump();

    final searchField = find.descendant(
      of: find.byType(LogsPage),
      matching: find.byType(TextField),
    );
    await tester.enterText(searchField, 'kimi');
    await tester.pumpAndSettle();
    // 默认定位到最新一条命中
    expect(find.text('2/2'), findsOneWidget);

    await tester.tap(find.byTooltip('上一处匹配'));
    await tester.pumpAndSettle();
    expect(find.text('1/2'), findsOneWidget);

    await tester.enterText(searchField, '不存在的词');
    await tester.pumpAndSettle();
    expect(find.text('无匹配'), findsOneWidget);

    // 清空搜索词后恢复全部日志
    await tester.enterText(searchField, '');
    await tester.pumpAndSettle();
    expect(find.text('无匹配'), findsNothing);
  });
}
