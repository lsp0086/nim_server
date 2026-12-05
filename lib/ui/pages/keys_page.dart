import 'package:flutter/material.dart';

import '../../core/app_paths.dart';
import '../../services/app_controller.dart';

class KeysPage extends StatefulWidget {
  const KeysPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<KeysPage> createState() => _KeysPageState();
}

class _KeysPageState extends State<KeysPage> {
  late final TextEditingController _dir;

  @override
  void initState() {
    super.initState();
    _dir = TextEditingController(text: widget.controller.config.keysDir);
  }

  @override
  void dispose() {
    _dir.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _dir,
                  decoration: const InputDecoration(
                    labelText: 'Key 私有目录(每行一个 nvapi-xxx,支持 *.txt)',
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              FilledButton.icon(
                icon: const Icon(Icons.folder_open_outlined),
                label: const Text('保存并重载'),
                onPressed: () async {
                  c.config.keysDir = _dir.text.trim();
                  await c.saveConfig();
                  await c.loadKeys();
                },
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                icon: const Icon(Icons.create_new_folder_outlined),
                label: const Text('打开目录'),
                onPressed: () => AppPaths.openDir(c.config.keysDir),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                icon: const Icon(Icons.refresh),
                label: const Text('重新加载'),
                onPressed: c.loadKeys,
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              _chip('总数 ${c.pool.keys.length}', const Color(0xFF8A93A3)),
              const SizedBox(width: 8),
              _chip(
                '可用 ${c.pool.keys.length - c.pool.blockedCount}',
                const Color(0xFF76B900),
              ),
              const SizedBox(width: 8),
              _chip('冷却中 ${c.pool.blockedCount}', const Color(0xFFF5A524)),
              const SizedBox(width: 8),
              _chip(
                '429 累计 ${c.pool.stats()['total429']}',
                const Color(0xFFE5484D),
              ),
              const Spacer(),
              if (c.pool.loadedAt != null)
                Text(
                  '加载于 ${_fmtTime(c.pool.loadedAt!)} · ${c.pool.loadedFiles.length} 个文件',
                  style: const TextStyle(
                    color: Color(0xFF8A93A3),
                    fontSize: 12,
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        const Divider(height: 1),
        Expanded(
          child: c.pool.keys.isEmpty
              ? const Center(
                  child: Text(
                    'Key 池为空\n请把私有 key 文件放入上方目录后点击"重新加载"',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Color(0xFF8A93A3)),
                  ),
                )
              : ListView.separated(
                  itemCount: c.pool.keys.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (context, i) {
                    final k = c.pool.keys[i];
                    final blocked = k.isBlocked;
                    return ListTile(
                      dense: true,
                      leading: SizedBox(
                        width: 42,
                        child: Text(
                          '#${i + 1}',
                          style: const TextStyle(
                            color: Color(0xFF8A93A3),
                            fontFamily: 'monospace',
                          ),
                        ),
                      ),
                      title: Text(
                        k.masked,
                        style: const TextStyle(fontFamily: 'monospace'),
                      ),
                      subtitle: Text(
                        'ok:${k.ok} 429:${k.rateLimited} auth:${k.authError} err:${k.otherError}',
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12,
                          color: Color(0xFF8A93A3),
                        ),
                      ),
                      trailing: blocked
                          ? Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(
                                  0xFFF5A524,
                                ).withValues(alpha: 0.15),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Text(
                                '冷却 ${k.cooldownSeconds}s',
                                style: const TextStyle(
                                  color: Color(0xFFF5A524),
                                  fontSize: 12,
                                ),
                              ),
                            )
                          : const Icon(
                              Icons.check_circle_outline,
                              color: Color(0xFF76B900),
                              size: 18,
                            ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  static Widget _chip(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: color,
          fontSize: 12,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  static String _fmtTime(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}';
}
