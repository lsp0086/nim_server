import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/app_paths.dart';
import '../../core/log_store.dart';
import '../../services/app_controller.dart';
import '../theme.dart';
import '../widgets.dart';

class LogsPage extends StatefulWidget {
  const LogsPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends State<LogsPage> {
  final _scroll = ScrollController();
  late final StreamSubscription<LogEntry> _sub;

  @override
  void initState() {
    super.initState();
    // 新日志到达立即重建列表 + 滚动到底部,不再等界面定时器
    _sub = widget.controller.log.stream.listen((_) {
      if (!mounted) return;
      setState(() {});
      _jumpToEnd();
    });
  }

  void _jumpToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  @override
  void dispose() {
    _sub.cancel();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final log = widget.controller.log;
    return Column(
      children: [
        // ---- 顶栏 ----
        Container(
          padding: const EdgeInsets.symmetric(
            horizontal: AppTheme.s16,
            vertical: AppTheme.s12,
          ),
          child: Row(
            children: [
              const Text(
                '运行日志',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
              ),
              const SizedBox(width: AppTheme.s8),
              Pill('${log.entries.length} 条'),
              const Spacer(),
              OutlinedButton.icon(
                icon: const Icon(Icons.folder_open_outlined, size: 16),
                label: const Text('日志目录'),
                onPressed: () => AppPaths.openDir(AppPaths.logDir),
              ),
              const SizedBox(width: 6),
              OutlinedButton.icon(
                icon: const Icon(Icons.delete_outline, size: 16),
                label: const Text('清空'),
                onPressed: () {
                  log.clear();
                  setState(() {});
                },
              ),
            ],
          ),
        ),
        const Divider(height: 1, color: AppTheme.border),
        // ---- 列表 ----
        Expanded(
          child: log.entries.isEmpty
              ? const EmptyState('暂无日志', icon: Icons.article_outlined)
              : ListView.builder(
                  controller: _scroll,
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppTheme.s16,
                    vertical: AppTheme.s8,
                  ),
                  itemCount: log.entries.length,
                  itemBuilder: (context, i) {
                    final e = log.entries[i];
                    final (color, label) = switch (e.level) {
                      LogLevel.info => (AppTheme.textSecondary, 'INFO'),
                      LogLevel.success => (AppTheme.accent, 'OK'),
                      LogLevel.warn => (AppTheme.warn, 'WARN'),
                      LogLevel.error => (AppTheme.danger, 'ERROR'),
                    };
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            e.timeText,
                            style: const TextStyle(
                              fontFamily: AppTheme.mono,
                              fontSize: 11,
                              color: AppTheme.textMuted,
                            ),
                          ),
                          const SizedBox(width: AppTheme.s12),
                          SizedBox(
                            width: 44,
                            child: Text(
                              label,
                              style: TextStyle(
                                fontFamily: AppTheme.mono,
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: color,
                              ),
                            ),
                          ),
                          Expanded(
                            child: SelectableText(
                              e.message,
                              style: TextStyle(
                                fontFamily: AppTheme.mono,
                                fontSize: 11.5,
                                height: 1.4,
                                color: color == AppTheme.textSecondary
                                    ? AppTheme.textPrimary
                                    : color,
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}
