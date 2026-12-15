import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/app_paths.dart';
import '../../core/log_store.dart';
import '../../services/app_controller.dart';
import '../theme.dart';
import '../widgets.dart';

/// 匹配行底色(非当前)/ 当前匹配行底色 / 命中文字底色
const _matchRowColor = Color(0x14F5A524);
const _currentRowColor = Color(0x2E58A6FF);
const _hitTextColor = Color(0x66F5A524);

/// 把 [text] 里命中 [query] 的片段拆成高亮 TextSpan(大小写不敏感)。
List<TextSpan> _highlightSpans(String text, String query, TextStyle style) {
  if (query.isEmpty) return [TextSpan(text: text, style: style)];
  final lower = text.toLowerCase();
  final q = query.toLowerCase();
  final spans = <TextSpan>[];
  var start = 0;
  while (true) {
    final idx = lower.indexOf(q, start);
    if (idx < 0) break;
    if (idx > start) {
      spans.add(TextSpan(text: text.substring(start, idx), style: style));
    }
    spans.add(
      TextSpan(
        text: text.substring(idx, idx + q.length),
        style: style.copyWith(
          backgroundColor: _hitTextColor,
          color: AppTheme.textPrimary,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
    start = idx + q.length;
  }
  if (start < text.length) {
    spans.add(TextSpan(text: text.substring(start), style: style));
  }
  if (spans.isEmpty) spans.add(TextSpan(text: text, style: style));
  return spans;
}

class LogsPage extends StatefulWidget {
  const LogsPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends State<LogsPage> {
  final _scroll = ScrollController();
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();
  late final StreamSubscription<LogEntry> _sub;

  /// 当前搜索词(已 trim),空串表示未搜索
  String _query = '';

  /// 命中行的下标(升序)
  List<int> _matches = const [];
  Set<int> _matchSet = const {};

  /// 当前定位到 [_matches] 里的第几个
  int _cursor = 0;

  /// 只挂在"当前匹配行"上,用于精确滚动到该行
  final _currentKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    // 新日志到达立即重建列表 + 滚动到底部,不再等界面定时器
    _sub = widget.controller.log.stream.listen((_) {
      if (!mounted) return;
      setState(() {
        // 搜索期间新行可能命中,同步刷新匹配集合(不改变当前定位)
        if (_query.isNotEmpty) _recomputeMatches();
      });
      // 搜索/查看匹配时不要被新日志拽回底部
      if (_query.isEmpty) _jumpToEnd();
    });
  }

  void _jumpToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  void _recomputeMatches({bool selectLatest = false}) {
    final entries = widget.controller.log.entries;
    final q = _query.toLowerCase();
    if (q.isEmpty) {
      _matches = const [];
      _matchSet = const {};
      _cursor = 0;
      return;
    }
    final matches = <int>[];
    for (var i = 0; i < entries.length; i++) {
      final e = entries[i];
      if ('${e.levelText} ${e.message}'.toLowerCase().contains(q)) {
        matches.add(i);
      }
    }
    _matches = matches;
    _matchSet = matches.toSet();
    if (matches.isEmpty) {
      _cursor = 0;
    } else if (selectLatest) {
      // 输入搜索词时默认定位到最新一条命中
      _cursor = matches.length - 1;
    } else if (_cursor >= matches.length) {
      _cursor = matches.length - 1;
    }
  }

  void _onQueryChanged(String raw) {
    final q = raw.trim();
    setState(() {
      _query = q;
      _recomputeMatches(selectLatest: true);
    });
    if (_query.isEmpty) {
      _jumpToEnd();
    } else {
      _jumpToCurrentMatch();
    }
  }

  void _moveMatch(int delta) {
    if (_matches.isEmpty) return;
    setState(() {
      _cursor = (_cursor + delta + _matches.length) % _matches.length;
    });
    _jumpToCurrentMatch();
  }

  /// 滚动到当前命中行:该行已构建就直接 ensureVisible;
  /// 未构建(不在可视区)先按平均行高估算跳过去,下一帧再校正。
  void _jumpToCurrentMatch([int tries = 0]) {
    if (_matches.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final ctx = _currentKey.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          alignment: 0.35,
          duration: const Duration(milliseconds: 140),
          curve: Curves.easeOut,
        );
        return;
      }
      if (tries >= 6) return;
      final entries = widget.controller.log.entries;
      final pos = _scroll.position;
      if (entries.isEmpty) return;
      final avg =
          (pos.maxScrollExtent + pos.viewportDimension) / entries.length;
      final idx = _matches[_cursor];
      final target = (idx * avg - pos.viewportDimension / 2).clamp(
        0.0,
        pos.maxScrollExtent,
      );
      if ((_scroll.offset - target).abs() < 1) return;
      _scroll.jumpTo(target);
      _jumpToCurrentMatch(tries + 1);
    });
  }

  @override
  void dispose() {
    _sub.cancel();
    _scroll.dispose();
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  Widget _searchField() {
    return SizedBox(
      width: 240,
      height: 36,
      child: TextField(
        controller: _searchCtrl,
        focusNode: _searchFocus,
        onChanged: _onQueryChanged,
        onSubmitted: (_) => _moveMatch(1),
        textInputAction: TextInputAction.search,
        style: const TextStyle(fontSize: 12.5),
        decoration: InputDecoration(
          isDense: true,
          hintText: '搜索日志(匹配行高亮)',
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 8,
            vertical: 8,
          ),
          prefixIcon: const Icon(
            Icons.search,
            size: 16,
            color: AppTheme.textMuted,
          ),
          prefixIconConstraints: const BoxConstraints(
            minWidth: 32,
            minHeight: 32,
          ),
          suffixIcon: _query.isEmpty
              ? null
              : InkWell(
                  onTap: () {
                    _searchCtrl.clear();
                    _onQueryChanged('');
                  },
                  child: const Icon(
                    Icons.close,
                    size: 15,
                    color: AppTheme.textMuted,
                  ),
                ),
          suffixIconConstraints: const BoxConstraints(
            minWidth: 30,
            minHeight: 30,
          ),
        ),
      ),
    );
  }

  Widget _navButton(IconData icon, String tip, VoidCallback? onPressed) {
    return IconButton(
      tooltip: tip,
      onPressed: onPressed,
      icon: Icon(icon, size: 18),
      padding: EdgeInsets.zero,
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
      style: IconButton.styleFrom(
        foregroundColor: AppTheme.textSecondary,
        minimumSize: const Size(28, 28),
      ),
    );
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
              Flexible(child: _searchField()),
              if (_query.isNotEmpty) ...[
                const SizedBox(width: AppTheme.s8),
                Text(
                  _matches.isEmpty
                      ? '无匹配'
                      : '${_cursor + 1}/${_matches.length}',
                  style: TextStyle(
                    fontFamily: AppTheme.mono,
                    fontSize: 11.5,
                    color: _matches.isEmpty
                        ? AppTheme.danger
                        : AppTheme.textSecondary,
                  ),
                ),
                _navButton(
                  Icons.keyboard_arrow_up,
                  '上一处匹配',
                  _matches.isEmpty ? null : () => _moveMatch(-1),
                ),
                _navButton(
                  Icons.keyboard_arrow_down,
                  '下一处匹配',
                  _matches.isEmpty ? null : () => _moveMatch(1),
                ),
              ],
              const SizedBox(width: 6),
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
                  setState(() {
                    _recomputeMatches();
                  });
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
                    final isCurrent =
                        _matches.isNotEmpty &&
                        _cursor < _matches.length &&
                        _matches[_cursor] == i;
                    final isMatch = _matchSet.contains(i);
                    final textColor = color == AppTheme.textSecondary
                        ? AppTheme.textPrimary
                        : color;
                    final msgStyle = TextStyle(
                      fontFamily: AppTheme.mono,
                      fontSize: 11.5,
                      height: 1.4,
                      color: textColor,
                    );
                    final levelStyle = TextStyle(
                      fontFamily: AppTheme.mono,
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: color,
                    );
                    return Container(
                      key: isCurrent ? _currentKey : null,
                      margin: const EdgeInsets.symmetric(vertical: 1),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 1,
                      ),
                      decoration: isMatch
                          ? BoxDecoration(
                              color: isCurrent
                                  ? _currentRowColor
                                  : _matchRowColor,
                              borderRadius: BorderRadius.circular(6),
                            )
                          : null,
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
                            child: SelectableText.rich(
                              TextSpan(
                                children: _highlightSpans(
                                  label,
                                  _query,
                                  levelStyle,
                                ),
                              ),
                            ),
                          ),
                          Expanded(
                            child: SelectableText.rich(
                              TextSpan(
                                children: _highlightSpans(
                                  e.message,
                                  _query,
                                  msgStyle,
                                ),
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
