import 'dart:convert';
import 'dart:io';

/// 单个 Key 的状态与统计。
class KeyInfo {
  KeyInfo(this.key, this.sourceFile);

  final String key;
  final String sourceFile;

  int ok = 0;
  int rateLimited = 0; // 429
  int authError = 0; // 401/403
  int otherError = 0; // 5xx / 网络错误
  DateTime? blockedUntil;

  bool get isBlocked {
    final t = blockedUntil;
    return t != null && t.isAfter(DateTime.now());
  }

  int get cooldownSeconds {
    if (!isBlocked) return 0;
    return blockedUntil!.difference(DateTime.now()).inSeconds + 1;
  }

  /// 日志/界面展示用的脱敏:仅保留方案前缀与末 4 位。
  String get masked {
    if (key.length <= 12) return '***';
    return '${key.substring(0, 6)}...${key.substring(key.length - 4)}';
  }

  Map<String, dynamic> toJson() => {
    'key': key,
    'ok': ok,
    'rateLimited': rateLimited,
    'authError': authError,
    'otherError': otherError,
    'blockedUntil': blockedUntil?.toIso8601String(),
  };
}

/// Key 池:从私有目录加载所有 *.txt,按行读取 nvapi-xxx。
/// 429 -> 冷却 60s 并立刻轮换;401/403 -> 冷却 10 分钟;其余错误只计数。
class KeyPool {
  KeyPool({this.rateLimitCooldown = const Duration(seconds: 60)});

  final Duration rateLimitCooldown;

  final List<KeyInfo> keys = [];
  List<String> loadedFiles = [];
  String keysDir = '';
  DateTime? loadedAt;
  int skippedLines = 0;

  int _cursor = 0;
  int _acquireCount = 0;

  /// 从目录递归加载 key 文件(*.txt),返回加载数量。
  Future<int> loadFromDir(String dir) async {
    keysDir = dir;
    keys.clear();
    loadedFiles = [];
    skippedLines = 0;
    _cursor = 0;

    final directory = Directory(dir);
    if (!await directory.exists()) {
      return 0;
    }

    final entities = await directory.list(recursive: true).toList();
    final files =
        entities
            .whereType<File>()
            .where((f) => f.path.toLowerCase().endsWith('.txt'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));

    final seen = <String>{};
    for (final file in files) {
      var contributed = 0;
      try {
        final lines = const LineSplitter().convert(await file.readAsString());
        for (final line in lines) {
          final k = line.trim();
          if (k.isEmpty || k.startsWith('#')) continue;
          if (!_isPlausibleKey(k)) {
            skippedLines++; // 构建产物 / 说明文字等非 key 行
            continue;
          }
          if (!seen.add(k)) {
            skippedLines++;
            continue;
          }
          keys.add(KeyInfo(k, file.path));
          contributed++;
        }
        if (contributed > 0) loadedFiles.add(file.path);
      } catch (_) {
        skippedLines++;
      }
    }
    loadedAt = DateTime.now();
    return keys.length;
  }

  /// 轮换取一个未冷却的 Key;全部冷却时返回冷却剩余最少的(仍放行,由上游决定)。
  KeyInfo? acquire() {
    if (keys.isEmpty) return null;
    final n = keys.length;
    for (var i = 0; i < n; i++) {
      final idx = (_cursor + i) % n;
      final k = keys[idx];
      if (!k.isBlocked) {
        _cursor = (idx + 1) % n;
        _acquireCount++;
        return k;
      }
    }
    // 全部冷却:取最快恢复的那个
    keys.sort(
      (a, b) => (a.blockedUntil ?? DateTime(2000)).compareTo(
        b.blockedUntil ?? DateTime(2000),
      ),
    );
    _acquireCount++;
    return keys.first;
  }

  void markOk(KeyInfo k) {
    k.ok++;
    k.blockedUntil = null;
  }

  void markRateLimited(KeyInfo k, {Duration? retryAfter}) {
    k.rateLimited++;
    final cd = retryAfter ?? rateLimitCooldown;
    if (cd > const Duration(seconds: 120)) {
      k.blockedUntil = DateTime.now().add(const Duration(seconds: 120));
    } else {
      k.blockedUntil = DateTime.now().add(cd);
    }
  }

  void markAuthError(KeyInfo k) {
    k.authError++;
    // Key 可能失效,冷却 10 分钟再说
    k.blockedUntil = DateTime.now().add(const Duration(minutes: 10));
  }

  void markError(KeyInfo k) {
    k.otherError++;
  }

  int get blockedCount => keys.where((k) => k.isBlocked).length;

  /// 过滤明显不是 key 的行:要求至少 20 位、只含 [A-Za-z0-9_-]、
  /// 且同时包含数字与连字符(NVIDIA key 形如 nvapi-XXX,含构建产物中的
  /// 散列/标识符/CMake 片段则会被排除)。
  static bool _isPlausibleKey(String k) {
    if (!RegExp(r'^[A-Za-z0-9_-]{20,}$').hasMatch(k)) return false;
    if (!k.contains('-')) return false;
    if (!k.contains(RegExp(r'[0-9]'))) return false;
    return true;
  }

  Map<String, dynamic> stats() => {
    'keysDir': keysDir,
    'total': keys.length,
    'blocked': blockedCount,
    'available': keys.length - blockedCount,
    'files': loadedFiles,
    'loadedAt': loadedAt?.toIso8601String(),
    'skippedLines': skippedLines,
    'acquireCount': _acquireCount,
    'totalOk': keys.fold(0, (s, k) => s + k.ok),
    'total429': keys.fold(0, (s, k) => s + k.rateLimited),
    'totalAuth': keys.fold(0, (s, k) => s + k.authError),
    'totalErr': keys.fold(0, (s, k) => s + k.otherError),
  };
}
