import 'package:flutter/material.dart';

import '../../services/app_controller.dart';
import '../theme.dart';
import '../widgets.dart';
import 'virtual_models_card.dart';

class ModelsPage extends StatefulWidget {
  const ModelsPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<ModelsPage> createState() => _ModelsPageState();
}

class _ModelsPageState extends State<ModelsPage> {
  String _query = '';
  bool _freeOnly = false;

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final all = c.models;
    final list = all.where((m) {
      if (_freeOnly && !m.isFree) return false;
      if (_query.isEmpty) return true;
      return m.id.toLowerCase().contains(_query.toLowerCase());
    }).toList();
    final freeCount = all.where((m) => m.isFree).length;

    return ListView(
      padding: const EdgeInsets.all(AppTheme.s20),
      children: [
        VirtualModelsCard(controller: c),
        const SizedBox(height: AppTheme.s16),
        // ---- 工具栏(注意:Spacer 只能放在 Row/Flex 里,不能放 Wrap) ----
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: Wrap(
                spacing: AppTheme.s12,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(
                          text: '$freeCount',
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            color: AppTheme.accent,
                          ),
                        ),
                        TextSpan(
                          text: ' 免费 / 共 ${all.length}',
                          style: const TextStyle(
                            fontSize: 13,
                            color: AppTheme.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (c.modelResult != null)
                    Text(
                      '目录端点 ${c.modelResult!.catalogTotal} 个 · 刷新于 ${_fmtTime(c.modelsRefreshedAt)}',
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: AppTheme.textMuted,
                      ),
                    ),
                  if (c.modelsError != null)
                    Text(
                      '⚠ ${c.modelsError}',
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: AppTheme.warn,
                      ),
                    ),
                  if (c.modelsLoading)
                    const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: AppTheme.accent,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: AppTheme.s12),
            SizedBox(
              width: 220,
              child: TextField(
                style: const TextStyle(fontSize: 12),
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.search, size: 16),
                  hintText: '搜索模型',
                  isDense: true,
                ),
                onChanged: (v) => setState(() => _query = v),
              ),
            ),
            const SizedBox(width: AppTheme.s8),
            FilterChip(
              label: const Text('只看免费'),
              selected: _freeOnly,
              onSelected: (v) => setState(() => _freeOnly = v),
            ),
            const SizedBox(width: AppTheme.s8),
            FilledButton.icon(
              icon: const Icon(Icons.refresh, size: 16),
              label: const Text('立即刷新'),
              onPressed: () => c.refreshModels(force: true),
            ),
          ],
        ),
        const Divider(height: 28, color: AppTheme.border),
        if (list.isEmpty)
          const EmptyState('没有匹配的模型', icon: Icons.search_off_outlined)
        else
          for (final m in list)
            Container(
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: AppTheme.surface,
                borderRadius: BorderRadius.circular(AppTheme.r10),
                border: Border.all(color: AppTheme.border),
              ),
              child: Row(
                children: [
                  Icon(
                    m.isFree
                        ? Icons.verified_outlined
                        : Icons.payments_outlined,
                    size: 16,
                    color: m.isFree ? AppTheme.accent : AppTheme.textSecondary,
                  ),
                  const SizedBox(width: AppTheme.s12),
                  Expanded(
                    child: Text(
                      m.id,
                      style: const TextStyle(
                        fontFamily: AppTheme.mono,
                        fontSize: 12.5,
                        color: AppTheme.textPrimary,
                      ),
                    ),
                  ),
                  if (m.contextWindow != null)
                    Padding(
                      padding: const EdgeInsets.only(right: AppTheme.s12),
                      child: Text(
                        'ctx ${m.contextWindow}',
                        style: const TextStyle(
                          fontFamily: AppTheme.mono,
                          fontSize: 11,
                          color: AppTheme.textMuted,
                        ),
                      ),
                    ),
                  Text(
                    m.publisher,
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: AppTheme.textSecondary,
                    ),
                  ),
                  const SizedBox(width: AppTheme.s12),
                  Pill(
                    m.isFree ? 'FREE' : '付费/未知',
                    color: m.isFree ? AppTheme.accent : AppTheme.textMuted,
                  ),
                ],
              ),
            ),
      ],
    );
  }

  static String _fmtTime(DateTime? t) {
    if (t == null) return '-';
    return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}';
  }
}
