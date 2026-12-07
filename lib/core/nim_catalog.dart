import 'dart:convert';
import 'dart:io';

import 'app_paths.dart';
import 'key_pool.dart';

/// build.nvidia.com 目录中的一个端点(免费标记来自 nimType 标签)。
class CatalogEntry {
  CatalogEntry({
    required this.name,
    this.publisher,
    this.nimType = const [],
    this.playground = const [],
  });

  final String name;
  final String? publisher;
  final List<String> nimType;
  final List<String> playground;

  bool get isFreeEndpoint =>
      nimType.any((t) => t.toLowerCase().contains('free'));

  Map<String, dynamic> toJson() => {
    'name': name,
    'publisher': publisher,
    'nimType': nimType,
    'playground': playground,
  };
}

/// 可调用的模型(来自上游 /v1/models),附带免费标记。
class NimModel {
  NimModel({
    required this.id,
    required this.publisher,
    required this.isFree,
    this.contextWindow,
    this.raw = const {},
  });

  final String id;
  final String publisher;
  final bool isFree;
  final int? contextWindow;
  final Map<String, dynamic> raw;

  factory NimModel.fromUpstream(
    Map<String, dynamic> json,
    bool free,
    String publisher,
  ) {
    return NimModel(
      id: json['id'] as String,
      publisher: publisher,
      isFree: free,
      contextWindow: json['context_window'] as int?,
      raw: json,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'publisher': publisher,
    'isFree': isFree,
    'nim_free': isFree,
    'context_window': contextWindow,
    ...Map.fromEntries(
      raw.entries.where((e) => !const {'isFree', 'nim_free'}.contains(e.key)),
    ),
  };
}

class ModelRefreshResult {
  ModelRefreshResult({
    required this.models,
    required this.catalogTotal,
    required this.freeCount,
    required this.refreshedAt,
    this.error,
  });

  final List<NimModel> models;
  final int catalogTotal;
  final int freeCount;
  final DateTime refreshedAt;
  final String? error;
}

/// 免费模型清单获取:
///  1. 上游 https://integrate.api.nvidia.com/v1/models -> 当前可调用模型
///  2. build.nvidia.com 目录页的 SSR 数据(URL 带 filters=nimType:
///     nim_type_preview,即页面自带的免费筛选,返回的就是免费端点;
///     解析出的 nimType 仍作二次校验)。
///  /v1/models 本身没有免费/价格参数,目录页的免费筛选是权威来源。
class ModelCatalogService {
  ModelCatalogService(this.pool);

  final KeyPool pool;
  ModelRefreshResult? _cache;

  /// 进行中的刷新:并发 refresh 共享同一次网络请求的结果,
  /// 不再用轮询等待(旧实现每 200ms 空转一次)。
  Future<ModelRefreshResult>? _pending;

  ModelRefreshResult? get cache => _cache;

  Future<ModelRefreshResult?> loadCacheFromDisk() async {
    try {
      final file = File(AppPaths.modelsCacheFile);
      if (!await file.exists()) return null;
      final json =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      _cache = ModelRefreshResult(
        models: (json['models'] as List)
            .map(
              (m) => NimModel(
                id: m['id'] as String,
                publisher: m['publisher'] as String? ?? '',
                isFree: m['isFree'] as bool? ?? false,
                contextWindow: m['context_window'] as int?,
                raw: (m['raw'] as Map?)?.cast<String, dynamic>() ?? const {},
              ),
            )
            .toList(),
        catalogTotal: json['catalogTotal'] as int? ?? 0,
        freeCount: json['freeCount'] as int? ?? 0,
        refreshedAt:
            DateTime.tryParse(json['refreshedAt'] as String? ?? '') ??
            DateTime.now(),
      );
      return _cache;
    } catch (_) {
      return null;
    }
  }

  Future<void> _saveCacheToDisk(ModelRefreshResult r) async {
    try {
      await AppPaths.ensureDataDirs();
      await File(AppPaths.modelsCacheFile).writeAsString(
        const JsonEncoder.withIndent('  ').convert({
          'refreshedAt': r.refreshedAt.toIso8601String(),
          'catalogTotal': r.catalogTotal,
          'freeCount': r.freeCount,
          'models': r.models
              .map(
                (m) => {
                  'id': m.id,
                  'publisher': m.publisher,
                  'isFree': m.isFree,
                  'context_window': m.contextWindow,
                  'raw': m.raw,
                },
              )
              .toList(),
        }),
      );
    } catch (_) {
      // 忽略缓存写失败
    }
  }

  /// 拉取 build.nvidia.com 目录页(SSR flight 数据)并解析出端点标签。
  /// filters=nimType:nim_type_preview 是页面自带的"免费"筛选:服务端
  /// 只返回免费端点(与逐条解析 nimType 自筛的结果完全一致),页面也小一半。
  static Future<List<CatalogEntry>> fetchCatalog({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..idleTimeout = const Duration(seconds: 10);
    try {
      final req = await client
          .getUrl(
            Uri.parse(
              'https://build.nvidia.com/models?q=&pageSize=200'
              '&filters=nimType%3Anim_type_preview',
            ),
          )
          .timeout(timeout);
      req.headers.set(HttpHeaders.userAgentHeader, 'nim_server/1.0');
      final res = await req.close().timeout(timeout);
      final html = await res.transform(utf8.decoder).join();
      return parseCatalogHtml(html);
    } finally {
      client.close(force: true);
    }
  }

  /// 解析 Next.js SSR flight 数据中的 ENDPOINT 资源与 nimType 标签。
  static List<CatalogEntry> parseCatalogHtml(String html) {
    // flight chunk 用手工扫描提取,不用正则 `(?:[^"\\]|\\.)*`:
    // 该"星的交替"结构在超长/畸形片段上会耗尽 irregexp 回溯栈,抛
    // StackOverflowError(2026-12 实测 build.nvidia.com 页面偶发触发,
    // 整个目录解析失败 → 免费标记全丢)。扫描严格 O(n),无此风险。
    final data = _decodeFlightChunks(html);

    final entries = <CatalogEntry>[];
    final seen = <String>{};
    final markerRe = RegExp(r'"resourceType":"ENDPOINT"');
    final starts = markerRe.allMatches(data).map((m) => m.start).toList();
    for (var i = 0; i < starts.length; i++) {
      final s = starts[i];
      final e = (i + 1 < starts.length) ? starts[i + 1] : s + 12000;
      final seg = data.substring(s, e > data.length ? data.length : e);

      final name = RegExp(r'"name":"([^"]+)"').firstMatch(seg)?.group(1);
      if (name == null || name.isEmpty) continue;
      if (!seen.add(name)) continue;

      final pub = RegExp(
        r'"key":"publisher","values":\["?([^"\]]*)"?\]',
      ).firstMatch(seg)?.group(1);
      final nimType = _labelValues(seg, 'nimType');
      final playground = _labelValues(seg, 'playgroundType');

      entries.add(
        CatalogEntry(
          name: name,
          publisher: pub,
          nimType: nimType,
          playground: playground,
        ),
      );
    }
    return entries;
  }

  /// 提取并解码所有 self.__next_f.push([1,"<json字符串>"]) 的内容。
  /// 只认"闭合引号 + ])"结尾的完整片段;截断/畸形输入跳过并继续找下一个,
  /// 语义与原正则一致,但不依赖正则回溯(见 parseCatalogHtml 注释)。
  static String _decodeFlightChunks(String html) {
    const marker = 'self.__next_f.push([1,"';
    final sb = StringBuffer();
    var from = 0;
    while (true) {
      final s = html.indexOf(marker, from);
      if (s < 0) break;
      final contentStart = s + marker.length;
      var i = contentStart;
      var escaped = false;
      while (i < html.length) {
        final c = html[i];
        if (escaped) {
          escaped = false;
        } else if (c == '\\') {
          escaped = true;
        } else if (c == '"') {
          break; // 第一个未转义引号 = JSON 字符串结尾
        }
        i++;
      }
      if (i + 2 < html.length && html[i + 1] == ']' && html[i + 2] == ')') {
        final raw = html.substring(contentStart, i);
        try {
          sb.write(jsonDecode('"$raw"'));
        } catch (_) {
          sb.write(raw); // 无法解码时保留原文(与原实现一致)
        }
        from = i + 3;
      } else {
        // 引号后不是 ]):放弃这个起点。注意从 s+1 而不是 i+1 重启搜索:
        // 失败的扫描可能越过了后面的 marker(与旧正则逐个推进的效果一致),
        // 从 i+1 会漏掉它们。
        from = s + 1;
      }
    }
    return sb.toString();
  }

  static List<String> _labelValues(String seg, String key) {
    final m = RegExp('"key":"$key","values":\\[([^\\]]*)\\]').firstMatch(seg);
    if (m == null) return [];
    return m
        .group(1)!
        .split(',')
        .map((v) => v.trim().replaceAll('"', ''))
        .where((v) => v.isNotEmpty)
        .toList();
  }

  /// 拉取上游模型清单并按目录标签标注免费属性。
  /// 上游 429 时自动换 Key(由调用方 KeyPool 处理),失败返回错误信息。
  /// 并发安全:多个调用方(定时器 + 手动按钮 + /v1/models)同时触发时,
  /// 只有第一个真正发起请求,其余共享同一次结果。
  Future<ModelRefreshResult> refresh({int maxAttempts = 5}) {
    final pending = _pending;
    if (pending != null) return pending;
    final f = _refreshOnce(maxAttempts);
    _pending = f;
    // 无论成功失败都解除,让后续刷新可以重新发起
    f.whenComplete(() {
      if (identical(_pending, f)) _pending = null;
    });
    return f;
  }

  Future<ModelRefreshResult> _refreshOnce(int maxAttempts) async {
    // 1. 上游模型清单
    Map<String, dynamic>? upstream;
    String? lastErr;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      final key = pool.acquire();
      if (key == null) {
        lastErr = 'Key 池为空,请先在私有目录放置 key 文件';
        break;
      }
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 15)
        ..idleTimeout = const Duration(seconds: 20);
      try {
        final req = await client
            .getUrl(Uri.parse('https://integrate.api.nvidia.com/v1/models'))
            .timeout(const Duration(seconds: 20));
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${key.key}');
        final res = await req.close().timeout(const Duration(seconds: 20));
        final body = await res.transform(utf8.decoder).join();
        if (res.statusCode == 429) {
          pool.markRateLimited(key, retryAfter: _retryAfter(res));
          lastErr = '429 限流,已轮换 Key';
          continue;
        }
        if (res.statusCode == 401 || res.statusCode == 403) {
          pool.markAuthError(key);
          lastErr = 'Key 鉴权失败,已轮换';
          continue;
        }
        if (res.statusCode >= 500) {
          pool.markError(key);
          lastErr = '上游 ${res.statusCode}';
          continue;
        }
        pool.markOk(key);
        upstream = jsonDecode(body) as Map<String, dynamic>;
        break;
      } catch (e) {
        pool.markError(key);
        lastErr = '$e';
      } finally {
        // 每次都关:旧的实现只在成功路径关闭,异常/重试路径会泄漏连接
        client.close(force: true);
        pool.release(key);
      }
    }
    if (upstream == null) {
      return _cache ?? await _emptyResult(lastErr ?? '上游模型拉取失败');
    }

    // 2. 官网目录(免费标记)
    List<CatalogEntry> catalog = const [];
    String? catalogErr;
    try {
      catalog = await fetchCatalog();
    } catch (e) {
      catalogErr = '$e';
    }

    // 3. 合并:名字按 alnum 归一化匹配(nemotron-3_5-embed-8b vs nemotron-3.5-embed-8b)
    final freeIndex = <String, CatalogEntry>{};
    for (final c in catalog) {
      if (c.isFreeEndpoint) {
        freeIndex.putIfAbsent(_alnum(c.name), () => c);
      }
    }
    final models = <NimModel>[];
    for (final m in upstream['data'] as List) {
      final j = (m as Map).cast<String, dynamic>();
      final id = j['id'] as String;
      final short = id.contains('/') ? id.split('/').last : id;
      final entry = freeIndex[_alnum(short)];
      models.add(
        NimModel.fromUpstream(
          j,
          entry != null,
          (j['owned_by'] as String?) ?? entry?.publisher ?? '',
        ),
      );
    }
    final result = ModelRefreshResult(
      models: models,
      catalogTotal: catalog.length,
      freeCount: models.where((m) => m.isFree).length,
      refreshedAt: DateTime.now(),
      error: catalogErr == null ? null : '目录解析失败:$catalogErr',
    );
    _cache = result;
    await _saveCacheToDisk(result);
    return result;
  }

  Future<ModelRefreshResult> _emptyResult(String error) async {
    final c = await loadCacheFromDisk();
    if (c != null) {
      return ModelRefreshResult(
        models: c.models,
        catalogTotal: c.catalogTotal,
        freeCount: c.freeCount,
        refreshedAt: c.refreshedAt,
        error: error,
      );
    }
    return ModelRefreshResult(
      models: const [],
      catalogTotal: 0,
      freeCount: 0,
      refreshedAt: DateTime.now(),
      error: error,
    );
  }

  static Duration _retryAfter(HttpClientResponse res) {
    final v = res.headers.value('retry-after');
    if (v == null) return const Duration(seconds: 60);
    final s = int.tryParse(v.trim());
    if (s == null) return const Duration(seconds: 60);
    return Duration(seconds: s.clamp(5, 120));
  }

  static String _alnum(String s) =>
      s.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
}
