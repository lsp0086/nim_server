import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/app_controller.dart';
import 'pages/keys_page.dart';
import 'pages/logs_page.dart';
import 'pages/models_page.dart';
import 'pages/service_page.dart';
import 'theme.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.controller});

  final AppController controller;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int _tab = 0;

  static const _tabs = [
    ('服务', Icons.dns_outlined),
    ('密钥', Icons.vpn_key_outlined),
    ('模型', Icons.view_list_outlined),
    ('日志', Icons.article_outlined),
  ];

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    return Scaffold(
      body: Column(
        children: [
          // 顶栏必须自己听 controller:否则启动后 notifyListeners 只重建下方页面,
          // 状态芯片 / 启停按钮会一直停留在"已停止"
          AnimatedBuilder(
            animation: c,
            builder: (context, _) => _TopBar(controller: c),
          ),
          const Divider(height: 1, color: AppTheme.border),
          _NavBar(
            tabs: _tabs,
            current: _tab,
            onChanged: (i) => setState(() => _tab = i),
          ),
          const Divider(height: 1, color: AppTheme.border),
          Expanded(
            child: AnimatedBuilder(
              animation: c,
              builder: (context, _) => IndexedStack(
                index: _tab,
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
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final running = controller.serviceRunning;
    return Container(
      height: 62,
      padding: const EdgeInsets.symmetric(horizontal: 20),
      color: const Color(0xFF12151B),
      child: Row(
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              gradient: const LinearGradient(
                colors: [Color(0xFF8ED213), Color(0xFF5FA300)],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              borderRadius: BorderRadius.circular(9),
            ),
            alignment: Alignment.center,
            child: const Text(
              'N',
              style: TextStyle(
                color: Colors.black,
                fontWeight: FontWeight.w800,
                fontSize: 17,
              ),
            ),
          ),
          const SizedBox(width: AppTheme.s12),
          const Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'nim_server',
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                ),
                Text(
                  'NIM 本地代理 · Key 池自动轮换重试',
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                  style: TextStyle(fontSize: 11, color: AppTheme.textSecondary),
                ),
              ],
            ),
          ),
          const SizedBox(width: AppTheme.s12),
          _StatusChip(running: running),
          const Spacer(),
          Flexible(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: AppTheme.surface,
                borderRadius: BorderRadius.circular(AppTheme.r10),
                border: Border.all(color: AppTheme.border),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.link, size: 14, color: AppTheme.accent),
                  const SizedBox(width: AppTheme.s8),
                  Expanded(
                    child: Text(
                      controller.address,
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                      style: const TextStyle(
                        fontFamily: AppTheme.mono,
                        fontSize: 12,
                        color: AppTheme.accent,
                      ),
                    ),
                  ),
                  const SizedBox(width: AppTheme.s4),
                  IconButton(
                    icon: const Icon(Icons.copy, size: 14),
                    color: AppTheme.textSecondary,
                    splashRadius: 16,
                    tooltip: '复制地址',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => Clipboard.setData(
                      ClipboardData(text: controller.address),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: AppTheme.s12),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: running ? AppTheme.danger : AppTheme.accent,
              foregroundColor: running ? Colors.white : Colors.black,
            ),
            icon: Icon(running ? Icons.stop : Icons.play_arrow, size: 18),
            label: Text(running ? '停止服务' : '启动服务'),
            onPressed: () async {
              if (running) {
                controller.log.info('点击[停止服务]');
                await controller.stopService();
              } else {
                controller.log.info(
                  '点击[启动服务] → ${controller.address} (端口 ${controller.config.port})',
                );
                await controller.startService();
              }
            },
          ),
        ],
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.running});

  final bool running;

  @override
  Widget build(BuildContext context) {
    final color = running ? AppTheme.accent : AppTheme.textSecondary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.4)),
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

class _NavBar extends StatelessWidget {
  const _NavBar({
    required this.tabs,
    required this.current,
    required this.onChanged,
  });

  final List<(String, IconData)> tabs;
  final int current;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 48,
      color: const Color(0xFF101318),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        children: [
          for (var i = 0; i < tabs.length; i++) ...[
            _NavItem(
              label: tabs[i].$1,
              icon: tabs[i].$2,
              selected: i == current,
              onTap: () => onChanged(i),
            ),
            if (i != tabs.length - 1) const SizedBox(width: 4),
          ],
          const Spacer(),
          Text(
            'v1.0.0',
            style: TextStyle(fontSize: 11, color: AppTheme.textMuted),
          ),
        ],
      ),
    );
  }
}

class _NavItem extends StatelessWidget {
  const _NavItem({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final color = selected ? AppTheme.accent : AppTheme.textSecondary;
    return Material(
      color: selected ? AppTheme.accentSoft : Colors.transparent,
      borderRadius: BorderRadius.circular(AppTheme.r10),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppTheme.r10),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: color),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  color: color,
                  fontSize: 13,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
