import 'package:flutter/material.dart';

import '../../core/app_paths.dart';
import '../../core/key_pool.dart';
import '../../services/app_controller.dart';
import '../theme.dart';
import '../widgets.dart';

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
    final total = c.pool.keys.length;
    final available = total - c.pool.blockedCount;
    final st = c.pool.stats();

    return Column(
      children: [
        // ---- 目录配置条 ----
        Container(
          padding: const EdgeInsets.all(AppTheme.s16),
          decoration: const BoxDecoration(
            color: AppTheme.surface,
            border: Border(bottom: BorderSide.none),
          ),
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _dir,
                      style: const TextStyle(
                        fontFamily: AppTheme.mono,
                        fontSize: 12,
                      ),
                      decoration: const InputDecoration(
                        labelText: 'Key 私有目录(每行一个 nvapi-xxx,支持 *.txt)',
                        isDense: true,
                        prefixIcon: Icon(Icons.folder_outlined, size: 16),
                      ),
                    ),
                  ),
                  const SizedBox(width: AppTheme.s8),
                  FilledButton.icon(
                    icon: const Icon(Icons.download_outlined, size: 16),
                    label: const Text('保存并重载'),
                    onPressed: () async {
                      c.config.keysDir = _dir.text.trim();
                      await c.saveConfig();
                      await c.loadKeys();
                    },
                  ),
                  const SizedBox(width: 6),
                  OutlinedButton.icon(
                    icon: const Icon(
                      Icons.create_new_folder_outlined,
                      size: 16,
                    ),
                    label: const Text('打开'),
                    onPressed: () => AppPaths.openDir(c.pool.keysDir),
                  ),
                  const SizedBox(width: 6),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.refresh, size: 16),
                    label: const Text('重载'),
                    onPressed: c.loadKeys,
                  ),
                ],
              ),
              const SizedBox(height: AppTheme.s12),
              Row(
                children: [
                  Pill('总数 $total'),
                  const SizedBox(width: 6),
                  Pill('可用 $available', color: AppTheme.accent),
                  const SizedBox(width: 6),
                  Pill('冷却中 ${c.pool.blockedCount}', color: AppTheme.warn),
                  const SizedBox(width: 6),
                  Pill('429 累计 ${st['total429']}', color: AppTheme.danger),
                  const Spacer(),
                  if (c.pool.loadedAt != null)
                    Text(
                      '${_fmtTime(c.pool.loadedAt!)} 加载 · ${c.pool.loadedFiles.length} 个文件',
                      style: const TextStyle(
                        fontSize: 11,
                        color: AppTheme.textMuted,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '实际目录: ${c.pool.keysDir}',
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                  style: const TextStyle(
                    fontFamily: AppTheme.mono,
                    fontSize: 11,
                    color: AppTheme.textMuted,
                  ),
                ),
              ),
                ],
              ),
          ),
        const Divider(height: 1, color: AppTheme.border),
        // ---- Key 列表 ----
        Expanded(
          child: total == 0
              ? EmptyState(
                  'Key 池为空\n把私有 key 文件放入上方目录后点"重载";\n或将私有仓库放到任一位置:',
                  icon: Icons.vpn_key_outlined,
                )
              : ListView.builder(
                  padding: const EdgeInsets.all(AppTheme.s16),
                  itemCount: total + 1,
                  itemBuilder: (context, i) {
                    if (i == 0) {
                      return Padding(
                        padding: const EdgeInsets.only(bottom: AppTheme.s12),
                        child: Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final p in AppPaths.keyDirCandidates())
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 4,
                                ),
                                decoration: BoxDecoration(
                                  color: AppTheme.surfaceAlt,
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(color: AppTheme.border),
                                ),
                                child: Text(
                                  p,
                                  style: const TextStyle(
                                    fontFamily: AppTheme.mono,
                                    fontSize: 10.5,
                                    color: AppTheme.textMuted,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      );
                    }
                    final k = c.pool.keys[i - 1];
                    return _KeyRow(index: i, keyInfo: k);
                  },
                ),
        ),
      ],
    );
  }

  static String _fmtTime(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}';
}

class _KeyRow extends StatelessWidget {
  const _KeyRow({required this.index, required this.keyInfo});

  final int index;
  final KeyInfo keyInfo;

  @override
  Widget build(BuildContext context) {
    final blocked = keyInfo.isBlocked;
    final statusColor = blocked ? AppTheme.warn : AppTheme.accent;
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: index.isEven ? AppTheme.surface : AppTheme.surfaceAlt,
        borderRadius: BorderRadius.circular(AppTheme.r10),
        border: Border.all(color: AppTheme.border),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 36,
            child: Text(
              '#$index',
              style: const TextStyle(
                fontFamily: AppTheme.mono,
                fontSize: 11,
                color: AppTheme.textMuted,
              ),
            ),
          ),
          Expanded(
            flex: 3,
            child: Text(
              keyInfo.masked,
              style: const TextStyle(
                fontFamily: AppTheme.mono,
                fontSize: 12,
                color: AppTheme.textPrimary,
              ),
            ),
          ),
          Expanded(
            flex: 3,
            child: Wrap(
              spacing: 12,
              children: [
                Text('ok ${keyInfo.ok}', style: _statStyle(AppTheme.accent)),
                Text(
                  '429 ${keyInfo.rateLimited}',
                  style: _statStyle(AppTheme.warn),
                ),
                Text(
                  'auth ${keyInfo.authError}',
                  style: _statStyle(AppTheme.danger),
                ),
                Text(
                  'err ${keyInfo.otherError}',
                  style: _statStyle(AppTheme.textSecondary),
                ),
              ],
            ),
          ),
          blocked
              ? Pill('冷却 ${keyInfo.cooldownSeconds}s', color: AppTheme.warn)
              : const Pill('可用', color: AppTheme.accent),
          const SizedBox(width: 8),
          Icon(
            blocked ? Icons.timer_outlined : Icons.check_circle_outline,
            size: 14,
            color: statusColor,
          ),
        ],
      ),
    );
  }

  static TextStyle _statStyle(Color c) =>
      TextStyle(fontFamily: AppTheme.mono, fontSize: 11, color: c);
}
