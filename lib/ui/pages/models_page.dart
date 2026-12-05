import 'package:flutter/material.dart';

import '../../services/app_controller.dart';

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
    final list = c.models.where((m) {
      if (_freeOnly && !m.isFree) return false;
      if (_query.isEmpty) return true;
      return m.id.toLowerCase().contains(_query.toLowerCase());
    }).toList();

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Wrap(
            spacing: 12,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                '免费 ${c.models.where((m) => m.isFree).length} / 共 ${c.models.length}',
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (c.modelResult != null)
                Text(
                  '目录端点 ${c.modelResult!.catalogTotal} 个 · 刷新于 ${_fmtTime(c.modelsRefreshedAt)}',
                  style: const TextStyle(
                    color: Color(0xFF8A93A3),
                    fontSize: 12,
                  ),
                ),
              if (c.modelsError != null)
                Text(
                  '⚠ ${c.modelsError}',
                  style: const TextStyle(
                    color: Color(0xFFF5A524),
                    fontSize: 12,
                  ),
                ),
              const Spacer(),
              SizedBox(
                width: 220,
                child: TextField(
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.search, size: 18),
                    hintText: '搜索模型',
                    isDense: true,
                  ),
                  onChanged: (v) => setState(() => _query = v),
                ),
              ),
              FilterChip(
                label: const Text('只看免费'),
                selected: _freeOnly,
                onSelected: (v) => setState(() => _freeOnly = v),
              ),
              c.modelsLoading
                  ? const SizedBox(
                      width: 22,
                      height: 22,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : FilledButton.icon(
                      icon: const Icon(Icons.refresh),
                      label: const Text('立即刷新'),
                      onPressed: () => c.refreshModels(force: true),
                    ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: list.isEmpty
              ? const Center(
                  child: Text(
                    '暂无模型,点击"立即刷新"',
                    style: TextStyle(color: Color(0xFF8A93A3)),
                  ),
                )
              : ListView.separated(
                  itemCount: list.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (context, i) {
                    final m = list[i];
                    return ListTile(
                      dense: true,
                      leading: Icon(
                        m.isFree
                            ? Icons.verified_outlined
                            : Icons.payments_outlined,
                        color: m.isFree
                            ? const Color(0xFF76B900)
                            : const Color(0xFF8A93A3),
                      ),
                      title: Text(
                        m.id,
                        style: const TextStyle(fontFamily: 'monospace'),
                      ),
                      subtitle: Text(
                        'publisher: ${m.publisher}${m.contextWindow != null ? ' · ctx ${m.contextWindow}' : ''}',
                      ),
                      trailing: _badge(
                        m.isFree ? 'FREE' : '付费/未知',
                        m.isFree
                            ? const Color(0xFF76B900)
                            : const Color(0xFF8A93A3),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  static Widget _badge(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: color,
          fontSize: 12,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }

  static String _fmtTime(DateTime? t) {
    if (t == null) return '-';
    return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}';
  }
}
