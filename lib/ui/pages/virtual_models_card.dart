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
              const SizedBox(width: 4),
              IconButton(
                icon: const Icon(Icons.tune, size: 16),
                color: AppTheme.textSecondary,
                splashRadius: 18,
                tooltip: '管理候选模型(可超过 2 个)',
                onPressed: () => showDialog(
                  context: context,
                  builder: (_) => _SwitchTargetsDialog(
                    controller: c,
                    alias: cfg.switchAlias,
                    models: _modelOptions(c),
                  ),
                ),
              ),
            ],
          ),
          if (c.config.isSwitchable(cfg.switchAlias))
            Padding(
              padding: const EdgeInsets.only(top: 6, bottom: 6),
              child: Wrap(
                spacing: AppTheme.s8,
                runSpacing: AppTheme.s4,
                children: [
                  for (var i = 0;
                      i < c.config.optionsOf(cfg.switchAlias).length;
                      i++)
                    ChoiceChip(
                      label: Text(
                        '${String.fromCharCode(65 + i)}: ${c.config.optionsOf(cfg.switchAlias)[i]}',
                        style: const TextStyle(fontSize: 11),
                      ),
                      selected: c.config.activeIndexOf(cfg.switchAlias) == i,
                      onSelected: (_) => c.setSwitchOptions(
                        cfg.switchAlias,
                        c.config.optionsOf(cfg.switchAlias),
                        i,
                      ),
                    ),
                ],
              ),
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
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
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
                    icon: const Icon(Icons.tune, size: 16),
                    color: AppTheme.textSecondary,
                    splashRadius: 18,
                    tooltip: '管理候选模型(可超过 2 个)',
                    onPressed: () => showDialog(
                      context: context,
                      builder: (_) => _SwitchTargetsDialog(
                        controller: c,
                        alias: e.key,
                        models: options,
                      ),
                    ),
                  ),
                  if (e.key != c.config.switchAlias)
                    IconButton(
                      icon: const Icon(Icons.delete_outline, size: 16),
                      color: AppTheme.textSecondary,
                      splashRadius: 18,
                      tooltip: '删除别名',
                      onPressed: () => c.removeVirtualModel(e.key),
                    ),
                ],
              ),
              if (c.config.isSwitchable(e.key))
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Row(
                    children: [
                      Expanded(
                        child: Wrap(
                          spacing: AppTheme.s8,
                          runSpacing: AppTheme.s4,
                          children: [
                            for (var i = 0;
                                i < c.config.optionsOf(e.key).length;
                                i++)
                              ChoiceChip(
                                label: Text(
                                  '${String.fromCharCode(65 + i)}: ${c.config.optionsOf(e.key)[i]}',
                                  style: const TextStyle(fontSize: 11),
                                ),
                                selected: c.config.activeIndexOf(e.key) == i,
                                onSelected: (_) => c.setSwitchOptions(
                                  e.key,
                                  c.config.optionsOf(e.key),
                                  i,
                                ),
                              ),
                          ],
                        ),
                      ),
                      if (c.config.isSwitchable(e.key))
                        IconButton(
                          icon: const Icon(Icons.swap_horiz, size: 16),
                          color: AppTheme.accent,
                          splashRadius: 18,
                          tooltip: '切换到下一个候选',
                          onPressed: () => c.flipSwitch(e.key),
                        ),
                    ],
                  ),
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

/// 单个别名的切换候选管理:增删候选、切换、取消切换属性。
class _SwitchTargetsDialog extends StatefulWidget {
  const _SwitchTargetsDialog({
    required this.controller,
    required this.alias,
    required this.models,
  });

  final AppController controller;
  final String alias;
  final List<String> models;

  @override
  State<_SwitchTargetsDialog> createState() => _SwitchTargetsDialogState();
}

class _SwitchTargetsDialogState extends State<_SwitchTargetsDialog> {
  String? _pending;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final c = widget.controller;
        final alias = widget.alias;
        final options = c.config.optionsOf(alias);
        final parked = c.config.activeIndexOf(alias);
        final modelOptions = widget.models;
        return Dialog(
          backgroundColor: AppTheme.surface,
          insetPadding: const EdgeInsets.all(AppTheme.s20),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppTheme.r14),
            side: const BorderSide(color: AppTheme.border),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460, maxHeight: 520),
            child: Padding(
              padding: const EdgeInsets.all(AppTheme.s16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          alias,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontFamily: AppTheme.mono,
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      Text(
                        '${options.length} 个候选',
                        style: const TextStyle(
                          fontSize: 12,
                          color: AppTheme.textMuted,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppTheme.s4),
                  Text(
                    '当前指向:${c.config.virtualModels[alias] ?? '(未设置)'}',
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontFamily: AppTheme.mono,
                      fontSize: 12,
                      color: AppTheme.accent,
                    ),
                  ),
                  const SizedBox(height: AppTheme.s12),
                  if (options.isEmpty)
                    const Text(
                      '还没有候选目标。先在下面添加第 1 个,再加 1 个即可切换。',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppTheme.textSecondary,
                      ),
                    )
                  else
                    Flexible(
                      child: ListView.builder(
                        itemCount: options.length,
                        itemBuilder: (_, i) => ListTile(
                          dense: true,
                          selected: i == parked,
                          selectedTileColor: AppTheme.accentSoft,
                          leading: Icon(
                            i == parked
                                ? Icons.check_circle
                                : Icons.circle_outlined,
                            size: 16,
                            color: i == parked
                                ? AppTheme.accent
                                : AppTheme.textMuted,
                          ),
                          title: Text(
                            '${String.fromCharCode(65 + i)}: ${options[i]}',
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontFamily: AppTheme.mono,
                              fontSize: 12,
                            ),
                          ),
                          trailing: options.length > 1
                              ? IconButton(
                                  icon: const Icon(Icons.close, size: 14),
                                  color: AppTheme.textSecondary,
                                  splashRadius: 14,
                                  tooltip: '删除该候选',
                                  onPressed: () => c.removeSwitchTarget(
                                    alias,
                                    options[i],
                                  ),
                                )
                              : null,
                          onTap: () => c.setSwitchOptions(alias, options, i),
                        ),
                      ),
                    ),
                  const SizedBox(height: AppTheme.s12),
                  Row(
                    children: [
                      Expanded(
                        child: _targetDropdown(
                          value: _pending,
                          options: modelOptions,
                          label: '新增候选',
                          onChanged: (v) => setState(() => _pending = v),
                        ),
                      ),
                      const SizedBox(width: AppTheme.s8),
                      FilledButton(
                        onPressed: _pending == null || _pending!.isEmpty
                            ? null
                            : () {
                                c.addSwitchTarget(alias, _pending!);
                                setState(() => _pending = null);
                              },
                        child: const Text('添加'),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppTheme.s16),
                  Row(
                    children: [
                      FilledButton.icon(
                        onPressed: c.config.isSwitchable(alias)
                            ? () => c.flipSwitch(alias)
                            : null,
                        icon: const Icon(Icons.swap_horiz, size: 16),
                        label: const Text('切换'),
                      ),
                      const SizedBox(width: AppTheme.s8),
                      if (options.isNotEmpty)
                        OutlinedButton(
                          onPressed: () {
                            c.clearSwitchAlias(alias);
                            Navigator.pop(context);
                          },
                          child: const Text('取消切换'),
                        ),
                      const Spacer(),
                      TextButton(
                        onPressed: () => Navigator.pop(context),
                        child: const Text('完成'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _targetDropdown({
    required String? value,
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

