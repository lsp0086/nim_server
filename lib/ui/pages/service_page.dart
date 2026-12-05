import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/app_controller.dart';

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
  bool _revealKey = false;

  @override
  void initState() {
    super.initState();
    final c = widget.controller.config;
    _host = TextEditingController(text: c.host);
    _port = TextEditingController(text: '${c.port}');
    _apiKey = TextEditingController(text: c.apiKey);
  }

  @override
  void dispose() {
    _host.dispose();
    _port.dispose();
    _apiKey.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final s = c.server;
    final stats = s?.stats();
    final req = (stats?['requests'] as Map?)?.cast<String, dynamic>() ?? {};
    final keys = (stats?['keys'] as Map?)?.cast<String, dynamic>() ?? {};

    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            _StatCard(label: '总请求', value: '${req['total'] ?? 0}'),
            _StatCard(
              label: '成功',
              value: '${req['success'] ?? 0}',
              color: const Color(0xFF76B900),
            ),
            _StatCard(
              label: '失败',
              value: '${req['failed'] ?? 0}',
              color: const Color(0xFFE5484D),
            ),
            _StatCard(
              label: '触发过重试的请求',
              value: '${req['retried'] ?? 0}',
              color: const Color(0xFFF5A524),
            ),
            _StatCard(label: '流式请求', value: '${req['stream'] ?? 0}'),
            _StatCard(
              label: '运行时长',
              value: _fmtDuration(stats?['uptimeSeconds'] as int? ?? 0),
            ),
            _StatCard(
              label: 'Key 池(可用/总数)',
              value: '${keys['available'] ?? 0} / ${keys['total'] ?? 0}',
            ),
            _StatCard(
              label: '429 累计',
              value: '${(keys['total429'] ?? 0)}',
              color: const Color(0xFFF5A524),
            ),
          ],
        ),
        const SizedBox(height: 16),
        _Card(
          title: '客户端接入(固定地址 + 固定 Key)',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '在任何 OpenAI 兼容软件里按下面填写:',
                style: TextStyle(color: Color(0xFF8A93A3), fontSize: 12),
              ),
              const SizedBox(height: 8),
              _KVRow('Base URL', c.address),
              _KVRow('API Key', c.config.apiKey),
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: const Color(0xFF0D1117),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: SelectableText(
                  'curl ${c.address}/chat/completions \\\n'
                  '  -H "Authorization: Bearer ${c.config.apiKey}" \\\n'
                  '  -H "Content-Type: application/json" \\\n'
                  '  -d \'{"model":"moonshotai/kimi-k3.1-pro","messages":[{"role":"user","content":"hi"}]}\'',
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        _Card(
          title: '服务设置',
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
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextField(
                      controller: _port,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(labelText: '端口'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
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
                    onPressed: () => setState(() => _revealKey = !_revealKey),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('每 60 秒自动拉取免费模型清单'),
                value: c.config.autoRefreshModels,
                onChanged: (v) {
                  setState(() => c.config.autoRefreshModels = v);
                },
              ),
              const Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '修改端口/地址需重启服务生效',
                  style: TextStyle(color: Color(0xFF8A93A3), fontSize: 12),
                ),
              ),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton.icon(
                  icon: const Icon(Icons.save_outlined),
                  label: const Text('保存设置'),
                  onPressed: () async {
                    final wasRunning = c.serviceRunning;
                    final newPort = int.tryParse(_port.text.trim());
                    c.config.host = _host.text.trim();
                    if (newPort != null) c.config.port = newPort;
                    c.config.apiKey = _apiKey.text.trim();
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

class _StatCard extends StatelessWidget {
  const _StatCard({required this.label, required this.value, this.color});

  final String label;
  final String value;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 170,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF191D24),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFF2A2F38)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(color: Color(0xFF8A93A3), fontSize: 12),
          ),
          const SizedBox(height: 6),
          Text(
            value,
            style: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w700,
              color: color ?? Colors.white,
            ),
          ),
        ],
      ),
    );
  }
}

class _Card extends StatelessWidget {
  const _Card({required this.title, required this.child});

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFF191D24),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFF2A2F38)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 12),
          child,
        ],
      ),
    );
  }
}

class _KVRow extends StatelessWidget {
  const _KVRow(this.k, this.v);

  final String k;
  final String v;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          SizedBox(
            width: 90,
            child: Text(
              k,
              style: const TextStyle(color: Color(0xFF8A93A3), fontSize: 13),
            ),
          ),
          Expanded(
            child: SelectableText(
              v,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.copy, size: 16),
            tooltip: '复制',
            onPressed: () => Clipboard.setData(ClipboardData(text: v)),
          ),
        ],
      ),
    );
  }
}
