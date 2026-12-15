// 关闭窗口拦截回归:服务运行中点击窗口关闭时,原生侧经 MethodChannel
// 发来 closeRequested,应弹确认框;取消保持窗口,确认后停止服务并放行关闭。
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nim_server/core/config_store.dart';
import 'package:nim_server/services/app_controller.dart';
import 'package:nim_server/ui/app.dart';

const _channel = MethodChannel('nim_server/window');

AppController _fakeController() {
  final c = AppController();
  c.config = AppConfig();
  return c;
}

/// 不能 await:MethodChannel 的异步 handler 要等弹窗关闭才回复,
/// 等待回包会和后续的对话框交互互相卡死。
void _sendCloseRequested(WidgetTester tester) {
  tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    _channel.name,
    const StandardMethodCodec().encodeMethodCall(
      const MethodCall('closeRequested'),
    ),
    (_) {},
  );
}

void main() {
  testWidgets('服务运行中关闭窗口:弹窗拦截,取消/确认两条分支', (tester) async {
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (
      call,
    ) async {
      calls.add(call);
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        _channel,
        null,
      ),
    );

    await tester.pumpWidget(NimServerApp(controller: _fakeController()));
    await tester.pump();
    // 初始状态同步给原生(未运行)
    expect(calls.where((c) => c.method == 'setServiceRunning'), isNotEmpty);

    // 取消:窗口保持打开,不放行关闭
    _sendCloseRequested(tester);
    await tester.pumpAndSettle();
    expect(find.text('服务正在运行'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('服务正在运行'), findsNothing);
    expect(calls.where((c) => c.method == 'closeWindow'), isEmpty);

    // 确认:停止服务后通知原生关闭窗口
    _sendCloseRequested(tester);
    await tester.pumpAndSettle();
    await tester.tap(find.text('停止服务并退出'));
    await tester.pumpAndSettle();
    expect(calls.where((c) => c.method == 'closeWindow'), hasLength(1));
  });
}
