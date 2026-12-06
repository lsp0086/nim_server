import 'package:flutter/material.dart';

import '../../services/app_controller.dart';
import '../theme.dart';
import '../widgets.dart';

/// 虚拟模型 / Switch 卡片:
/// 客户端固定填一个别名(如 nim-switch),在程序里切换真实模型。
class VirtualModelsCard extends StatefulWidget {
  const VirtualModelsCard({super.key, required this.controller});

  final AppController controller;

  @override
  State<VirtualModelsCard> createState() => _VirtualModelsCardState();
}

class _VirtualModelsCardState extends State<VirtualModelsCard> {
  late final TextEditingController _aliasCtrl;
  late final TextEditingController _switchAliasCtrl;
  String _newAlias = '';
  String _newTarget = '';

  @override
  void initState() {
    super.initState();
    _aliasCtrl = TextEditingController();
    _switchAliasCtrl = TextEditingController(
      text: widget.controller.config.switchAlias,
    );
  }

  @override
  void dispose() {
    _aliasCtrl.dispose();
    _switchAliasCtrl.dispose();
    super.dispose();
  }

  List<String> _modelOptions(AppController c) {
    final ids = c.models.map((m) => m.id).toList();
    ids.sort((a, b) {
      final fa = c.models.firstWhere((m) => m.id == a).isFree ? 0 : 1;
      final fb = c.models.firstWhere((m) => m.id == b).isFree ? 0 : 1;
      return fa == fb ? a.compareTo(b) : fa - fb;
    });
    return ids;
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final cfg = c.config;
    final options = _modelOptions(c);
    if (_newTarget.isEmpty ||
        (!options.contains(_newTarget) &&
            !cfg.virtualModels.containsValue(_newTarget))) {
      _newTarget = options.isNotEmpty
          ? options.first
          : (cfg.virtualModels.values.isNotEmpty
                ? cfg.virtualModels.values.first
                : '');
    }
    final switchTarget = cfg.switchTarget;
    if (!options.contains(switchTarget) && switchTarget.isNotEmpty) {
      options.add(switchTarget);
    }
    for (final t in cfg.switchOptions) {
      if (!options.contains(t)) options.add(t);
    }
    for (final t in cfg.virtualModels.values) {
      if (!options.contains(t)) options.add(t);
    }

    return SectionCard(
      title: 'Switch 模型',
      subtitle: '一个别名切换不同模型',
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text(
            '当前指向',
            style: TextStyle(fontSize: 11, color: AppTheme.textSecondary),
          ),
          const SizedBox(width: 6),
          Pill(
            switchTarget.isEmpty ? '未配置' : switchTarget,
            color: AppTheme.accent,
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // ---- Switch 控制行 ----
          Row(
            children: [
              SizedBox(
                width: 170,
                child: TextField(
                  controller: _switchAliasCtrl,
                  style: const TextStyle(
                    fontFamily: AppTheme.mono,
                    fontSize: 12,
                  ),
                  decoration: const InputDecoration(
                    labelText: '别名(客户端填这个)',
                    isDense: true,
                  ),
                  onSubmitted: c.renameSwitchAlias,
                ),
              ),
              const SizedBox(width: AppTheme.s8),
              const Text(
                'A',
                style: TextStyle(fontSize: 11, color: AppTheme.textSecondary),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: _targetDropdown(
                  value: cfg.switchOptions.isNotEmpty
                      ? cfg.switchOptions[0]
                      : switchTarget,
                  options: options,
                  onChanged: (v) => c.setSwitchOption(0, v ?? ''),
                ),
              ),
              const SizedBox(width: AppTheme.s8),
              const Text(
                'B',
                style: TextStyle(fontSize: 11, color: AppTheme.textSecondary),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: _targetDropdown(
                  value: cfg.switchOptions.length > 1
                      ? cfg.switchOptions[1]
                      : '',
                  options: options,
                  onChanged: (v) => c.setSwitchOption(1, v ?? ''),
                ),
              ),
              const SizedBox(width: AppTheme.s12),
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    '切换',
                    style: TextStyle(fontSize: 10, color: AppTheme.textMuted),
                  ),
                  Switch(
                    value: cfg.switchActiveIndex == 1,
                    onChanged: (_) => c.flipSwitch(),
                  ),
                ],
              ),
              Pill(
                cfg.switchActiveIndex == 1 ? 'B' : 'A',
                color: AppTheme.accent,
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '客户端示例:{"model": "${cfg.switchAlias}", ...} → 转发到 ${switchTarget.isEmpty ? "未配置" : switchTarget}',
            style: const TextStyle(
              fontFamily: AppTheme.mono,
              fontSize: 11,
              color: AppTheme.textMuted,
            ),
          ),
          const Divider(height: 24, color: AppTheme.border),
          // ---- 全部别名 ----
          Row(
            children: [
              const Text(
                '全部别名',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
              ),
              const Spacer(),
              Text(
                '${cfg.virtualModels.length} 条',
                style: const TextStyle(fontSize: 11, color: AppTheme.textMuted),
              ),
            ],
          ),
          const SizedBox(height: AppTheme.s8),
          ...cfg.virtualModels.entries.map(
            (e) => Container(
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: AppTheme.surfaceAlt,
                borderRadius: BorderRadius.circular(AppTheme.r10),
                border: Border.all(color: AppTheme.border),
              ),
              child: Row(
                children: [
                  SizedBox(
                    width: 170,
                    child: Text(
                      e.key,
                      style: const TextStyle(
                        fontFamily: AppTheme.mono,
                        fontSize: 12,
                        color: AppTheme.textPrimary,
                      ),
                    ),
                  ),
                  const Icon(
                    Icons.arrow_forward,
                    size: 13,
                    color: AppTheme.textMuted,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: _targetDropdown(
                      value: e.value,
                      options: options,
                      onChanged: (v) => c.setVirtualModel(e.key, v ?? e.value),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.delete_outline, size: 16),
                    color: AppTheme.textSecondary,
                    splashRadius: 18,
                    tooltip: '删除别名',
                    onPressed: () => c.removeVirtualModel(e.key),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: AppTheme.s8),
          // ---- 新增别名 ----
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _aliasCtrl,
                  style: const TextStyle(fontSize: 12),
                  decoration: const InputDecoration(
                    labelText: '新别名',
                    isDense: true,
                  ),
                  onChanged: (v) => setState(() => _newAlias = v.trim()),
                ),
              ),
              const SizedBox(width: AppTheme.s8),
              const Icon(
                Icons.arrow_forward,
                size: 13,
                color: AppTheme.textMuted,
              ),
              const SizedBox(width: AppTheme.s8),
              Expanded(
                child: _targetDropdown(
                  value: _newTarget,
                  options: options,
                  label: '目标模型',
                  onChanged: (v) => setState(() => _newTarget = v ?? ''),
                ),
              ),
              const SizedBox(width: AppTheme.s8),
              FilledButton.icon(
                icon: const Icon(Icons.add, size: 16),
                label: const Text('添加'),
                onPressed: () {
                  if (_newAlias.isEmpty || _newTarget.isEmpty) return;
                  c.setVirtualModel(_newAlias, _newTarget);
                  _aliasCtrl.clear();
                  setState(() => _newAlias = '');
                },
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _targetDropdown({
    required String value,
    required List<String> options,
    required ValueChanged<String?> onChanged,
    String label = '',
  }) {
    final safeValue = options.contains(value) ? value : null;
    return DropdownButtonFormField<String>(
      initialValue: safeValue,
      isExpanded: true,
      style: const TextStyle(
        fontFamily: AppTheme.mono,
        fontSize: 12,
        color: AppTheme.textPrimary,
      ),
      decoration: InputDecoration(
        labelText: label.isEmpty ? null : label,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      ),
      items: [
        for (final o in options)
          DropdownMenuItem(
            value: o,
            child: Text(
              o,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontFamily: AppTheme.mono, fontSize: 12),
            ),
          ),
      ],
      onChanged: onChanged,
    );
  }
}
