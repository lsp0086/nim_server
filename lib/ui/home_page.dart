import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/app_controller.dart';
import 'pages/keys_page.dart';
import 'pages/logs_page.dart';
import 'pages/models_page.dart';
import 'pages/service_page.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.controller});

  final AppController controller;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    return DefaultTabController(
      length: 4,
      child: Scaffold(
        body: Column(
          children: [
            _Header(controller: c),
            const Divider(height: 1),
            Material(
              color: const Color(0xFF14171C),
              child: TabBar(
                isScrollable: false,
                labelColor: const Color(0xFF76B900),
                unselectedLabelColor: const Color(0xFF8A93A3),
                indicatorColor: const Color(0xFF76B900),
                tabs: const [
                  Tab(text: '服务', icon: Icon(Icons.dns_outlined)),
                  Tab(text: '密钥', icon: Icon(Icons.vpn_key_outlined)),
                  Tab(text: '模型', icon: Icon(Icons.view_list_outlined)),
                  Tab(text: '日志', icon: Icon(Icons.article_outlined)),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: AnimatedBuilder(
                animation: c,
                builder: (context, _) => TabBarView(
                  children: [
                    ServicePage(controller: c),
                    KeysPage(controller: c),
                    ModelsPage(controller: c),
                    LogsPage(controller: c),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final running = controller.serviceRunning;
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
          color: const Color(0xFF171B21),
          child: Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: const Color(0xFF76B900),
                  borderRadius: BorderRadius.circular(8),
                ),
                alignment: Alignment.center,
                child: const Text(
                  'N',
                  style: TextStyle(
                    color: Colors.black,
                    fontWeight: FontWeight.w800,
                    fontSize: 18,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              const Text(
                'nim_server',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
              const SizedBox(width: 6),
              const Text(
                'NIM 本地代理 · Key 池自动轮换',
                style: TextStyle(color: Color(0xFF8A93A3), fontSize: 12),
              ),
              const SizedBox(width: 24),
              _StatusChip(running: running),
              const Spacer(),
              SelectableText(
                controller.address,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 13,
                  color: Color(0xFF76B900),
                ),
              ),
              const SizedBox(width: 8),
              IconButton(
                tooltip: '复制地址',
                icon: const Icon(Icons.copy, size: 18),
                onPressed: () =>
                    Clipboard.setData(ClipboardData(text: controller.address)),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: running
                      ? const Color(0xFFB3261E)
                      : const Color(0xFF76B900),
                  foregroundColor: running ? Colors.white : Colors.black,
                ),
                icon: Icon(running ? Icons.stop : Icons.play_arrow),
                label: Text(running ? '停止服务' : '启动服务'),
                onPressed: () async {
                  if (running) {
                    await controller.stopService();
                  } else {
                    await controller.startService();
                  }
                },
              ),
            ],
          ),
        );
      },
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.running});

  final bool running;

  @override
  Widget build(BuildContext context) {
    final color = running ? const Color(0xFF76B900) : const Color(0xFF6B7280);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 6),
          Text(
            running ? '运行中' : '已停止',
            style: TextStyle(
              color: color,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}
