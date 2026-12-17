import 'package:flutter/material.dart';

import '../../services/app_controller.dart';
import '../../ui/widgets.dart';
import '../theme.dart';

class ServicePage extends StatefulWidget {
  const ServicePage({super.key, required this.controller});

  final AppController controller;

  @override
  State<ServicePage> createState() => _ServicePageState();
}

class _ServicePageState extends State<ServicePage> {
  late final TextEditingController _host;
  late final TextEditingController _port;
  late final TextEditingController _apiKey;
  late final TextEditingController _maxAttempts;
  late final TextEditingController _retryInterval;
  bool _revealKey = false;

  @override
  void initState() {
    super.initState();
    final c = widget.controller.config;
    _host = TextEditingController(text: c.host);
    _port = TextEditingController(text: '${c.port}');
    _apiKey = TextEditingController(text: c.apiKey);
    _maxAttempts = TextEditingController(text: '${c.maxAttempts}');
    _retryInterval = TextEditingController(text: '${c.retryIntervalSeconds}');
  }

  @override
  void dispose() {
    _host.dispose();
    _port.dispose();
    _apiKey.dispose();
    _maxAttempts.dispose();
    _retryInterval.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final stats = c.server?.stats();
    final req = (stats?['requests'] as Map?)?.cast<String, dynamic>() ?? {};
    final keys = (stats?['keys'] as Map?)?.cast<String, dynamic>() ?? {};
    final conc = (stats?['concurrency'] as Map?)?.cast<String, dynamic>() ?? {};

    return ListView(
      padding: const EdgeInsets.all(AppTheme.s20),
      children: [
        Wrap(
          spacing: AppTheme.s12,
          runSpacing: AppTheme.s12,
          children: [
            StatTile(
              label: '总请求',
              value: '${req['total'] ?? 0}',
              icon: Icons.swap_vert,
            ),
            StatTile(
              label: '成功',
              value: '${req['success'] ?? 0}',
              color: AppTheme.accent,
              icon: Icons.check_circle_outline,
            ),
            StatTile(
              label: '失败',
              value: '${req['failed'] ?? 0}',
              color: AppTheme.danger,
              icon: Icons.error_outline,
            ),
            StatTile(
              label: '触发过重试',
              value: '${req['retried'] ?? 0}',
              color: AppTheme.warn,
              icon: Icons.autorenew,
            ),
            StatTile(
              label: '当前并发',
              value: '${conc['active'] ?? 0} / ${conc['max'] ?? 0}',
              icon: Icons.hub_outlined,
            ),
            StatTile(
              label: '流式请求',
              value: '${req['stream'] ?? 0}',
              icon: Icons.stream,
            ),
            StatTile(
              label: '运行时长',
              value: _fmtDuration(stats?['uptimeSeconds'] as int? ?? 0),
              icon: Icons.timer_outlined,
            ),
            StatTile(
              label: 'Key 池(可用/总数)',
              value: '${keys['available'] ?? 0} / ${keys['total'] ?? 0}',
              icon: Icons.vpn_key_outlined,
            ),
            StatTile(
              label: '429 累计',
              value: '${keys['total429'] ?? 0}',
              color: AppTheme.warn,
              icon: Icons.speed,
            ),
          ],
        ),
        const SizedBox(height: AppTheme.s16),
        SectionCard(
          title: '客户端接入',
          subtitle: '固定地址 + 固定 Key,任何 OpenAI 兼容软件直接填',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Base URL',
                style: TextStyle(fontSize: 12, color: AppTheme.textSecondary),
              ),
              MonoValue(c.address, fontSize: 13),
              const SizedBox(height: AppTheme.s8),
              const Text(
                'API Key',
                style: TextStyle(fontSize: 12, color: AppTheme.textSecondary),
              ),
              MonoValue(c.config.apiKey, fontSize: 13),
              const SizedBox(height: AppTheme.s4),
              Text(
                '当前 Switch 指向: ${c.config.switchTarget}',
                style: const TextStyle(
                  fontFamily: AppTheme.mono,
                  fontSize: 11.5,
                  color: AppTheme.textSecondary,
                ),
              ),
              const SizedBox(height: AppTheme.s12),
              const Text(
                'curl 示例',
                style: TextStyle(fontSize: 12, color: AppTheme.textSecondary),
              ),
              const SizedBox(height: 6),
              CodeBlock(
                'curl ${c.address}/chat/completions \\\n'
                '  -H "Authorization: Bearer ${c.config.apiKey}" \\\n'
                '  -H "Content-Type: application/json" \\\n'
                '  -d \'{"model":"${c.config.switchAlias}","messages":[{"role":"user","content":"hi"}]}\'',
              ),
            ],
          ),
        ),
        const SizedBox(height: AppTheme.s16),
        SectionCard(
          title: '服务设置',
          subtitle: '端口/地址修改后需重启服务生效',
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _host,
                      decoration: const InputDecoration(labelText: '监听地址'),
                    ),
                  ),
                  const SizedBox(width: AppTheme.s12),
                  Expanded(
                    child: TextField(
                      controller: _port,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(labelText: '端口'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppTheme.s12),
              TextField(
                controller: _apiKey,
                obscureText: !_revealKey,
                decoration: InputDecoration(
                  labelText: '客户端固定 API Key',
                  suffixIcon: IconButton(
                    icon: Icon(
                      _revealKey
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined,
                    ),
                    color: AppTheme.textSecondary,
                    onPressed: () => setState(() => _revealKey = !_revealKey),
                  ),
                ),
              ),
              const SizedBox(height: AppTheme.s4),
              Container(
                decoration: BoxDecoration(
                  color: AppTheme.surfaceAlt,
                  borderRadius: BorderRadius.circular(AppTheme.r10),
                  border: Border.all(color: AppTheme.border),
                ),
                child: SwitchListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 12),
                  title: const Text(
                    '每 60 秒自动拉取免费模型清单',
                    style: TextStyle(fontSize: 13),
                  ),
                  subtitle: Text(
                    '关闭后仅保留手动刷新',
                    style: TextStyle(
                      fontSize: 11,
                      color: AppTheme.textSecondary,
                    ),
                  ),
                  value: c.config.autoRefreshModels,
                  onChanged: (v) =>
                      setState(() => c.config.autoRefreshModels = v),
                ),
              ),
              const Divider(height: AppTheme.s20),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _maxAttempts,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(labelText: '重试次数'),
                    ),
                  ),
                  const SizedBox(width: AppTheme.s12),
                  Expanded(
                    child: TextField(
                      controller: _retryInterval,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: '重试间隔(秒,0 = 立即)',
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppTheme.s4),
              Container(
                decoration: BoxDecoration(
                  color: AppTheme.surfaceAlt,
                  borderRadius: BorderRadius.circular(AppTheme.r10),
                  border: Border.all(color: AppTheme.border),
                ),
                child: SwitchListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 12),
                  title: const Text(
                    '重试时切换 Key',
                    style: TextStyle(fontSize: 13),
                  ),
                  subtitle: Text(
                    '关闭后仅 429 限流仍会切换 Key,其余错误用同一 Key 重试',
                    style: TextStyle(
                      fontSize: 11,
                      color: AppTheme.textSecondary,
                    ),
                  ),
                  value: c.config.switchKeyOnRetry,
                  onChanged: (v) =>
                      setState(() => c.config.switchKeyOnRetry = v),
                ),
              ),
              const SizedBox(height: AppTheme.s4),
              Container(
                decoration: BoxDecoration(
                  color: AppTheme.surfaceAlt,
                  borderRadius: BorderRadius.circular(AppTheme.r10),
                  border: Border.all(color: AppTheme.border),
                ),
                child: SwitchListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 12),
                  title: const Text('自动续流', style: TextStyle(fontSize: 13)),
                  subtitle: Text(
                    '模型收尾(无工具调用)时不再问用户,改由 AI 连审 3 轮;'
                    '判未完成自动续跑(最多 2 轮)',
                    style: TextStyle(
                      fontSize: 11,
                      color: AppTheme.textSecondary,
                    ),
                  ),
                  value: c.config.autoContinueStream,
                  onChanged: (v) =>
                      setState(() => c.config.autoContinueStream = v),
                ),
              ),
              const SizedBox(height: AppTheme.s4),
              Container(
                decoration: BoxDecoration(
                  color: AppTheme.surfaceAlt,
                  borderRadius: BorderRadius.circular(AppTheme.r10),
                  border: Border.all(color: AppTheme.border),
                ),
                child: SwitchListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 12),
                  title: const Text(
                    '内容安全拦截时转储请求体',
                    style: TextStyle(fontSize: 13),
                  ),
                  subtitle: Text(
                    '仅排查 input rejected by content safety 时临时打开:'
                    '被拦请求的完整系统提示/工具/历史写到日志目录 blocked_body_*.json'
                    '(含对话数据、不含 Key);定位后请关闭并删除文件',
                    style: TextStyle(
                      fontSize: 11,
                      color: AppTheme.textSecondary,
                    ),
                  ),
                  value: c.config.dumpBlockedBody,
                  onChanged: (v) =>
                      setState(() => c.config.dumpBlockedBody = v),
                ),
              ),
              const SizedBox(height: AppTheme.s4),
              Text(
                '除 200 外一律重试;流式请求从进入代理到交互完成全程发送 SSE '
                '等待帧(排队期间也不间断),上游假死/断流时只重开上游连接、'
                '客户端对话不断(可能重复已输出片段);模型复读/同工具连调会'
                '掐断上游并带纠偏提示重开一次;客户端声明提问工具时,收尾会'
                '改问「任务是否已完成」,用户选已完成则下一轮直接终结。',
                style: TextStyle(fontSize: 11, color: AppTheme.textSecondary),
              ),
              const SizedBox(height: AppTheme.s12),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton.icon(
                  icon: const Icon(Icons.save_outlined, size: 18),
                  label: const Text('保存设置'),
                  onPressed: () async {
                    final wasRunning = c.serviceRunning;
                    final newPort = int.tryParse(_port.text.trim());
                    c.config.host = _host.text.trim();
                    if (newPort != null) c.config.port = newPort;
                    c.config.apiKey = _apiKey.text.trim();
                    final newAttempts = int.tryParse(_maxAttempts.text.trim());
                    if (newAttempts != null) {
                      c.config.maxAttempts = newAttempts.clamp(1, 50);
                    }
                    final newInterval = int.tryParse(
                      _retryInterval.text.trim(),
                    );
                    if (newInterval != null) {
                      c.config.retryIntervalSeconds = newInterval.clamp(0, 300);
                    }
                    c.applyConfigToServer();
                    await c.saveConfig();
                    c.scheduleRefreshTimer();
                    if (wasRunning) {
                      await c.restartService();
                    }
                    setState(() {});
                  },
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  static String _fmtDuration(int seconds) {
    final d = Duration(seconds: seconds);
    final h = d.inHours;
    final m = d.inMinutes.remainder(60);
    final s = d.inSeconds.remainder(60);
    if (h > 0) return '${h}h ${m}m';
    if (m > 0) return '${m}m ${s}s';
    return '${s}s';
  }
}
