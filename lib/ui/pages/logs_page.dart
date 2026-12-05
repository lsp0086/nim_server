import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/app_paths.dart';
import '../../core/log_store.dart';
import '../../services/app_controller.dart';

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
    _sub = widget.controller.log.stream.listen((_) => _jumpToEnd());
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
        Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              Text(
                '共 ${log.entries.length} 条',
                style: const TextStyle(color: Color(0xFF8A93A3), fontSize: 12),
              ),
              const Spacer(),
              OutlinedButton.icon(
                icon: const Icon(Icons.folder_open_outlined, size: 18),
                label: const Text('打开日志目录'),
                onPressed: () => AppPaths.openDir(AppPaths.logDir),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                icon: const Icon(Icons.delete_outline, size: 18),
                label: const Text('清空'),
                onPressed: () {
                  log.clear();
                  setState(() {});
                },
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: log.entries.isEmpty
              ? const Center(
                  child: Text(
                    '暂无日志',
                    style: TextStyle(color: Color(0xFF8A93A3)),
                  ),
                )
              : ListView.builder(
                  controller: _scroll,
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  itemCount: log.entries.length,
                  itemBuilder: (context, i) {
                    final e = log.entries[i];
                    final color = switch (e.level) {
                      LogLevel.info => const Color(0xFFC9D1D9),
                      LogLevel.success => const Color(0xFF76B900),
                      LogLevel.warn => const Color(0xFFF5A524),
                      LogLevel.error => const Color(0xFFE5484D),
                    };
                    return Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 2,
                      ),
                      child: SelectableText(
                        '${e.timeText} [${e.levelText}] ${e.message}',
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12,
                          color: color,
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}
