import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';

import '../cloud/pan_resolver.dart';
import '../models/playback_models.dart';
import '../models/site_config.dart';
import '../models/vod_item.dart';
import '../utils/doh_resolver.dart';
import '../utils/gbk_decoder.dart';
import '../utils/http_client.dart' as cupo_http;
import '../utils/poster_url_sanitizer.dart';
import '../utils/title_cleaner.dart';
import 'catvod_dart_fallback.dart';
import 'catvod_js_prelude.dart';
import 'cms_source_engine.dart';

/// Runtime selection mode for [CatVodJsEngine].
enum CatVodJsRuntimeMode {
  /// Automatically picks the best runtime:
  /// 1. Native MethodChannel (`com.cupo.x/js_runtime` -> iOS/macOS JSC, Android WebView)
  /// 2. Desktop host JS engine (`node` / macOS `osascript` / Windows `cscript`)
  /// 3. Pure-Dart lightweight CatVod JS interpreter fallback
  auto,

  /// Force desktop host JS engine (`node` / `osascript` / `cscript`) with Dart fallback.
  hostProcess,

  /// Force the zero-dependency pure-Dart CatVod JS interpreter fallback.
  dartFallback,
}

/// Parsed return payload from a CatVod spider's `play(flag, id, flags)` call.
class CatVodPlayResult {
  const CatVodPlayResult({
    required this.url,
    this.headers = const {},
    this.variants = const [],
    this.subtitles = const [],
    this.parse = 0,
    this.jx = 0,
  });

  final String url;
  final Map<String, String> headers;
  final List<StreamVariant> variants;
  final List<SubtitleTrack> subtitles;
  final int parse;
  final int jx;

  bool get isPanShareUrl => PanResolver.isPanUrl(url);
}

/// Cross-platform native CatVodOpen / TVBox `.js` Spider engine supporting all
/// 5 platforms (iOS, macOS, Android/TV, Windows, Linux/tests) with zero heavy
/// C++ FFI dependencies.
class CatVodJsEngine {
  CatVodJsEngine({
    cupo_http.HttpClient? httpClient,
    this.runtimeMode = CatVodJsRuntimeMode.auto,
    MethodChannel? channel,
    this.nodeRpcTimeout = const Duration(seconds: 30),
  })  : _http = httpClient ?? cupo_http.HttpClient(),
        _channel = channel ?? const MethodChannel(kChannelName);

  static const String kChannelName = 'com.cupo.x/js_runtime';
  static const int maxImportDepth = 8;
  static const int maxInlinedModules = 32;

  final cupo_http.HttpClient _http;
  final CatVodJsRuntimeMode runtimeMode;
  final MethodChannel _channel;
  final Duration nodeRpcTimeout;

  final Map<String, String> _moduleSourceCache = {};
  final Map<String, String> _localStore = {};
  final Map<String, List<BrowseFilterGroup>> _categoryFiltersCache = {};
  final Map<String, _SpiderSession> _sessions = {};
  final Map<String, Future<_SpiderSession>> _pendingInits = {};

  _JsRuntimeDriver? _driver;
  Future<_JsRuntimeDriver>? _driverFuture;
  bool _channelHandlerBound = false;

  /// Exposed for diagnostics/tests: active backend name (`native_channel`,
  /// `node_worker`, `osascript`, `cscript`, or `dart_fallback`).
  String get activeBackendName => _driver?.backendName ?? 'uninitialized';

  /// Exposed for tests: number of currently pending Node worker RPC calls.
  @visibleForTesting
  int get pendingNodeRpcCount =>
      _driver is _NodeWorkerDriver ? (_driver as _NodeWorkerDriver).pendingCount : 0;

  /// Exposes shared `local.get`/`local.set` KV store (also useful in tests).
  Map<String, String> get localStore => _localStore;

  /// Returns cached category filter groups emitted by the spider's `home()`.
  List<BrowseFilterGroup> getCategoryFilters(String siteKey, String typeId) {
    return _categoryFiltersCache['$siteKey::$typeId'] ?? const [];
  }

  /// Clears cached JS modules & spider sessions (e.g. after subscription update).
  Future<void> clearCache() async {
    _moduleSourceCache.clear();
    _categoryFiltersCache.clear();
    final oldSessions = _sessions.values.toList();
    _sessions.clear();
    final drv = _driver;
    if (drv != null) {
      for (final s in oldSessions) {
        try {
          await drv.disposeContext(s.contextId);
        } catch (_) {}
      }
    }
  }

  Future<void> dispose() async {
    await clearCache();
    final drv = _driver;
    _driver = null;
    _driverFuture = null;
    if (drv != null) {
      await drv.dispose();
    }
  }

  // ---------------------------------------------------------------------------
  // 7 Standard CatVodOpen / TVBox JS Spider Lifecycle Methods
  // ---------------------------------------------------------------------------

  /// Ensures the spider script + relative ESM imports are bundled, evaluated,
  /// and `init(ext)` has completed for [site].
  Future<void> ensureInitialized(SiteConfig site) async {
    await _getOrInitSession(site);
  }

  /// Calls `home(true)` and automatically falls back to `homeVod()` when
  /// `home()` returns categories without an inline video list.
  Future<HomePageData> fetchHome(SiteConfig site) async {
    final session = await _getOrInitSession(site);
    final rawHome = await _callSpider(session, 'home', const [true]);
    final homeMap = _decodeSpiderMap(rawHome);

    final categories = <VodCategory>[];
    final filtersMap = homeMap['filters'] is Map
        ? Map<String, dynamic>.from(homeMap['filters'] as Map)
        : const <String, dynamic>{};

    final rawClasses = homeMap['class'];
    if (rawClasses is List) {
      for (final c in rawClasses) {
        if (c is! Map) continue;
        final id = (c['type_id'] ?? '').toString().trim();
        final name = (c['type_name'] ?? '').toString().trim();
        if (id.isEmpty || name.isEmpty) continue;

        final parsedGroups = _parseCatVodFilterGroups(filtersMap[id]);
        if (parsedGroups.isNotEmpty) {
          _categoryFiltersCache['${site.key}::$id'] = parsedGroups;
        }
        categories.add(
          VodCategory(
            typeId: id,
            typeName: name,
            filters: _toVodCategoryFiltersMap(parsedGroups),
          ),
        );
      }
    }

    var items = _parseVodList(homeMap['list'], site);
    if (items.isEmpty) {
      try {
        final rawHomeVod = await _callSpider(session, 'homeVod', const []);
        final homeVodMap = _decodeSpiderMap(rawHomeVod);
        items = _parseVodList(homeVodMap['list'], site);
      } catch (_) {
        // Some spiders omit homeVod(); keep categories intact.
      }
    }

    return HomePageData(categories: categories, items: items);
  }

  /// Explicitly calls `homeVod()`.
  Future<List<VodItem>> fetchHomeVod(SiteConfig site) async {
    final session = await _getOrInitSession(site);
    final raw = await _callSpider(session, 'homeVod', const []);
    final map = _decodeSpiderMap(raw);
    return _parseVodList(map['list'], site);
  }

  /// Calls `category(tid, pg, filter, extend)`.
  Future<List<VodItem>> fetchCategory(
    SiteConfig site,
    String typeId, {
    int page = 1,
    BrowseFilterSelection? filters,
  }) async {
    final session = await _getOrInitSession(site);
    final extend = <String, String>{
      if (filters?.sortBy.isNotEmpty == true) 'by': filters!.sortBy,
      if (filters?.genreClass.isNotEmpty == true) 'class': filters!.genreClass,
      if (filters?.area.isNotEmpty == true) 'area': filters!.area,
      if (filters?.year.isNotEmpty == true) 'year': filters!.year,
    };
    final raw = await _callSpider(
      session,
      'category',
      [typeId, '$page', extend.isNotEmpty, extend],
    );
    final map = _decodeSpiderMap(raw);
    return _parseVodList(map['list'], site);
  }

  /// Calls `detail(id)` and parses `vod_play_from` / `vod_play_url` (including
  /// automatic Quark / UC / Baidu / `push://` pan share detection).
  Future<VodItem?> fetchDetail(SiteConfig site, String vodId) async {
    if (vodId.trim().isEmpty) return null;
    final session = await _getOrInitSession(site);
    final raw = await _callSpider(session, 'detail', [vodId]);
    final map = _decodeSpiderMap(raw);
    final items = _parseVodList(map['list'], site);
    if (items.isNotEmpty) return items.first;
    // Some spiders return a single vod map directly instead of `{list:[...]}`.
    if (map['vod_id'] != null || map['vod_name'] != null) {
      return _parseVodItem(map, site);
    }
    return null;
  }

  /// Calls `search(wd, quick, pg)`.
  Future<List<VodItem>> search(
    SiteConfig site,
    String keyword, {
    bool quick = false,
    int page = 1,
  }) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    final session = await _getOrInitSession(site);
    final raw = await _callSpider(session, 'search', [kw, quick, '$page']);
    final map = _decodeSpiderMap(raw);
    return _parseVodList(map['list'], site);
  }

  /// Calls `play(flag, id, flags)` and returns normalized URL, headers,
  /// optional multi-quality variants, subtitles, and pan-link detection.
  Future<CatVodPlayResult> resolvePlay(
    SiteConfig site, {
    required String flag,
    required String id,
    List<String> flags = const [],
  }) async {
    final session = await _getOrInitSession(site);
    final raw = await _callSpider(session, 'play', [flag, id, flags]);
    final map = _decodeSpiderMap(raw);

    final headers = _extractHeadersMap(map['header'] ?? map['headers']);
    final parseFlag = _asInt(map['parse']);
    final jxFlag = _asInt(map['jx']);

    final rawUrl = map['url'];
    var primaryUrl = '';
    final variants = <StreamVariant>[];

    if (rawUrl is List) {
      // CatVodOpen multi-quality array: ["4K", "https://...", "1080P", "https://..."]
      for (var i = 0; i + 1 < rawUrl.length; i += 2) {
        final label = rawUrl[i].toString().trim();
        final candidate = CmsSourceEngine.unwrapPushUrl(rawUrl[i + 1].toString());
        if (candidate.isEmpty) continue;
        if (primaryUrl.isEmpty) primaryUrl = candidate;
        variants.add(
          StreamVariant(
            label: label.isNotEmpty ? label : '线路${variants.length + 1}',
            url: candidate,
            headers: headers,
          ),
        );
      }
      if (primaryUrl.isEmpty && rawUrl.isNotEmpty) {
        primaryUrl = CmsSourceEngine.unwrapPushUrl(rawUrl.first.toString());
      }
    } else if (rawUrl != null) {
      primaryUrl = CmsSourceEngine.unwrapPushUrl(rawUrl.toString());
    }

    final subtitles = <SubtitleTrack>[];
    final rawSubs = map['subs'] ?? map['subt'];
    if (rawSubs is List) {
      for (final s in rawSubs) {
        if (s is Map) {
          final subUrl = (s['url'] ?? '').toString().trim();
          if (subUrl.isEmpty) continue;
          subtitles.add(
            SubtitleTrack(
              title: (s['name'] ?? s['title'] ?? '外挂字幕').toString().trim(),
              url: subUrl,
              language: (s['lang'] ?? s['language'] ?? '').toString().trim(),
            ),
          );
        }
      }
    } else if (rawSubs is String && rawSubs.trim().isNotEmpty) {
      subtitles.add(SubtitleTrack(title: '外挂字幕', url: rawSubs.trim()));
    }

    return CatVodPlayResult(
      url: primaryUrl,
      headers: headers,
      variants: variants,
      subtitles: subtitles,
      parse: parseFlag,
      jx: jxFlag,
    );
  }

  // ---------------------------------------------------------------------------
  // ESM Bundler & Recursive Relative Import Pre-fetching
  // ---------------------------------------------------------------------------

  /// Fetches [entryUrl], recursively resolves & inlines all relative/HTTP
  /// `import ... from '...'` modules (with in-memory caching, cycle guard,
  /// [maxDepth] depth cap, and [maxModules] total inlined module cap), and
  /// transforms ES Module syntax into a sandbox-ready bundle.
  Future<({String bundleCode, bool isCatVodEvalReturn, int inlinedModuleCount})>
      bundleSpiderScript(
    String entryUrl, {
    int maxDepth = maxImportDepth,
    int maxModules = maxInlinedModules,
  }) async {
    final entrySource = await _fetchModuleSource(entryUrl);
    final isCatVodEvalReturn = entrySource.contains('__jsEvalReturn');

    final orderedModules = <({String id, String body})>[];
    final visited = <String>{};
    var reservedModules = 0;

    Future<String> processModule(
      String modUrl, {
      required bool isEntry,
      required int depth,
    }) async {
      if (!isEntry) {
        if (depth > maxDepth ||
            reservedModules >= maxModules ||
            visited.contains(modUrl)) {
          return modUrl;
        }
        reservedModules++;
      }
      visited.add(modUrl);

      final raw = isEntry ? entrySource : await _fetchModuleSource(modUrl);
      final transformed = await _transformEsmSource(
        raw,
        currentUrl: modUrl,
        onDependency: (depUrl) async {
          if (depth + 1 > maxDepth || reservedModules >= maxModules) {
            return;
          }
          await processModule(depUrl, isEntry: false, depth: depth + 1);
        },
      );

      if (!isEntry) {
        orderedModules.add((id: modUrl, body: transformed));
      }
      return transformed;
    }

    final entryBody = await processModule(entryUrl, isEntry: true, depth: 0);
    final sb = StringBuffer();

    for (final mod in orderedModules) {
      sb.writeln(
        'globalThis.__cupoModules[${jsonEncode(mod.id)}] = (function() {',
      );
      sb.writeln('  const __exports = {};');
      sb.writeln(mod.body);
      sb.writeln('  return __exports;');
      sb.writeln('})();');
    }

    sb.writeln('globalThis.__cupoEntryExports = (function() {');
    sb.writeln('  const __exports = {};');
    sb.writeln(entryBody);
    sb.writeln('  return __exports;');
    sb.writeln('})();');

    // Resolve spider instance across all CatVodOpen / TVBox export conventions.
    sb.writeln('''
(function() {
  const __mod = globalThis.__cupoEntryExports || {};
  let __sp = globalThis.__JS_SPIDER__;
  if (typeof __sp === 'function') __sp = __sp();
  if (!__sp && typeof __mod.__JS_SPIDER__ === 'function') {
    __sp = __mod.__JS_SPIDER__();
  } else if (!__sp && __mod.__JS_SPIDER__ && typeof __mod.__JS_SPIDER__ === 'object') {
    __sp = __mod.__JS_SPIDER__;
  } else if (!__sp && typeof __mod.__jsEvalReturn === 'function') {
    __sp = __mod.__jsEvalReturn();
  } else if (!__sp && __mod.default) {
    __sp = typeof __mod.default === 'function' ? __mod.default() : __mod.default;
  }
  globalThis.__JS_SPIDER__ = __sp;
})();
''');

    return (
      bundleCode: sb.toString(),
      isCatVodEvalReturn: isCatVodEvalReturn,
      inlinedModuleCount: orderedModules.length,
    );
  }

  Future<String> _fetchModuleSource(String url) async {
    final cached = _moduleSourceCache[url];
    if (cached != null) return cached;

    final uri = Uri.tryParse(url);
    final isLoopback = uri != null &&
        (uri.host == '127.0.0.1' ||
            uri.host == 'localhost' ||
            uri.host == '::1');
    final text = isLoopback
        ? await _http.getText(url)
        : await _http.getTextWithVpnOrDirectFallback(url);
    _moduleSourceCache[url] = text;
    return text;
  }

  static final RegExp _importStmtRegex = RegExp(
    r'''^[ \t]*import\s+(?:(?<clause>[\s\S]*?)\s+from\s+)?['"](?<spec>[^'"]+)['"]\s*;?''',
    multiLine: true,
  );

  Future<String> _transformEsmSource(
    String source, {
    required String currentUrl,
    required Future<void> Function(String depUrl) onDependency,
  }) async {
    var code = source;
    if (code.startsWith('\uFEFF')) {
      code = code.substring(1);
    }

    // 1. Resolve & rewrite `import` declarations
    final matches = _importStmtRegex.allMatches(code).toList();
    if (matches.isNotEmpty) {
      final sb = StringBuffer();
      var lastEnd = 0;
      for (final m in matches) {
        sb.write(code.substring(lastEnd, m.start));
        final clause = (m.namedGroup('clause') ?? '').trim();
        final rawSpec = (m.namedGroup('spec') ?? '').trim();
        final modKey = await _resolveImportSpecifier(
          rawSpec,
          currentUrl: currentUrl,
          onDependency: onDependency,
        );
        sb.write(_rewriteImportClause(clause, modKey));
        lastEnd = m.end;
      }
      sb.write(code.substring(lastEnd));
      code = sb.toString();
    }

    // 2. Rewrite `export` declarations
    final extraExports = <String>[];

    // `export default ...`
    code = code.replaceAllMapped(
      RegExp(r'^[ \t]*export\s+default\s+', multiLine: true),
      (_) => '__exports.default = ',
    );

    // `export async function foo(` / `export function foo(`
    code = code.replaceAllMapped(
      RegExp(
        r'^[ \t]*export\s+(async\s+)?function\s+([A-Za-z_$][A-Za-z0-9_$]*)\s*\(',
        multiLine: true,
      ),
      (m) {
        final asyncKw = m.group(1) ?? '';
        final fnName = m.group(2)!;
        extraExports.add('__exports.$fnName = $fnName;');
        return '${asyncKw}function $fnName(';
      },
    );

    // `export const/let/var foo =`
    code = code.replaceAllMapped(
      RegExp(
        r'^[ \t]*export\s+(const|let|var)\s+([A-Za-z_$][A-Za-z0-9_$]*)',
        multiLine: true,
      ),
      (m) {
        final declKw = m.group(1)!;
        final varName = m.group(2)!;
        extraExports.add('__exports.$varName = $varName;');
        return '$declKw $varName';
      },
    );

    // `export { a, b as c };`
    code = code.replaceAllMapped(
      RegExp(r'^[ \t]*export\s*\{([^}]*)\}\s*;?', multiLine: true),
      (m) {
        final body = m.group(1) ?? '';
        final assigns = <String>[];
        for (final part in body.split(',')) {
          final p = part.trim();
          if (p.isEmpty) continue;
          final asMatch = RegExp(
            r'^([A-Za-z_$][A-Za-z0-9_$]*)\s+as\s+([A-Za-z_$][A-Za-z0-9_$]*)$',
          ).firstMatch(p);
          if (asMatch != null) {
            assigns.add('__exports.${asMatch.group(2)} = ${asMatch.group(1)};');
          } else {
            assigns.add('__exports.$p = $p;');
          }
        }
        return assigns.join(' ');
      },
    );

    if (extraExports.isNotEmpty) {
      code = '$code\n${extraExports.join('\n')}\n';
    }
    return code;
  }

  Future<String> _resolveImportSpecifier(
    String specifier, {
    required String currentUrl,
    required Future<void> Function(String depUrl) onDependency,
  }) async {
    final lower = specifier.toLowerCase();
    if (lower.contains('crypto-js') || lower == 'crypto') {
      return 'crypto-js';
    }
    if (lower.contains('cheerio')) {
      return 'cheerio';
    }
    if (lower.endsWith('/cat.js') || lower == 'cat' || lower == 'cat.js') {
      return 'cat';
    }

    final resolved = Uri.parse(currentUrl).resolve(specifier).toString();
    if (resolved.startsWith('http://') || resolved.startsWith('https://')) {
      await onDependency(resolved);
      return resolved;
    }
    return specifier;
  }

  String _rewriteImportClause(String clause, String modKey) {
    final reqCall = '__cupoRequire(${jsonEncode(modKey)})';
    if (clause.isEmpty) {
      return '$reqCall;';
    }
    // `import * as ns from '...'`
    final starMatch = RegExp(r'^\*\s+as\s+([A-Za-z_$][A-Za-z0-9_$]*)$')
        .firstMatch(clause);
    if (starMatch != null) {
      return 'const ${starMatch.group(1)} = $reqCall;';
    }
    // `import def, { a, b as c } from '...'`
    final mixedMatch =
        RegExp(r'^([A-Za-z_$][A-Za-z0-9_$]*)\s*,\s*\{([^}]*)\}$')
            .firstMatch(clause);
    if (mixedMatch != null) {
      final defName = mixedMatch.group(1)!;
      final named = _formatDestructure(mixedMatch.group(2)!);
      final tmp = '__m_${modKey.hashCode.abs()}';
      return 'const $tmp = $reqCall; const $defName = $tmp.default || $tmp; const {$named} = $tmp;';
    }
    // `import { a, b as c } from '...'`
    final namedMatch = RegExp(r'^\{([^}]*)\}$').firstMatch(clause);
    if (namedMatch != null) {
      final named = _formatDestructure(namedMatch.group(1)!);
      return 'const {$named} = $reqCall;';
    }
    // `import def from '...'`
    return 'const $clause = ($reqCall).default || $reqCall;';
  }

  String _formatDestructure(String insideBraces) {
    return insideBraces
        .split(',')
        .map((part) {
          final p = part.trim();
          if (p.isEmpty) return '';
          final asMatch = RegExp(
            r'^([A-Za-z_$][A-Za-z0-9_$]*)\s+as\s+([A-Za-z_$][A-Za-z0-9_$]*)$',
          ).firstMatch(p);
          if (asMatch != null) {
            return '${asMatch.group(1)}: ${asMatch.group(2)}';
          }
          return p;
        })
        .where((s) => s.isNotEmpty)
        .join(', ');
  }

  // ---------------------------------------------------------------------------
  // Session Lifecycle & Runtime Dispatch
  // ---------------------------------------------------------------------------

  static String _sessionCacheKey(SiteConfig site) =>
      '${site.key}|${site.apiUrl}|${site.ext}';

  static bool _isNoContextError(Object error) {
    if (error is PlatformException && error.code == 'NO_CONTEXT') return true;
    final msg = error.toString();
    return msg.contains('NO_CONTEXT') || msg.contains('Context not found');
  }

  Future<_SpiderSession> _getOrInitSession(SiteConfig site) async {
    final cacheKey = _sessionCacheKey(site);
    final existing = _sessions[cacheKey];
    if (existing != null) return existing;

    final pending = _pendingInits[cacheKey];
    if (pending != null) return pending;

    final future = _createAndInitSession(site, cacheKey);
    _pendingInits[cacheKey] = future;
    try {
      final session = await future;
      _sessions[cacheKey] = session;
      return session;
    } finally {
      _pendingInits.remove(cacheKey);
    }
  }

  Future<_SpiderSession> _createAndInitSession(
    SiteConfig site,
    String cacheKey, {
    bool allowRetry = true,
  }) async {
    final driver = await _getDriver();
    final bundled = await bundleSpiderScript(site.apiUrl);
    final contextId =
        'ctx_${site.key}_${DateTime.now().microsecondsSinceEpoch}';

    try {
      await driver.createContext(
        contextId: contextId,
        prelude: kCatVodJsPrelude,
        initialLocal: Map<String, String>.from(_localStore),
      );
      await driver.evalModule(contextId: contextId, code: bundled.bundleCode);

      final session = _SpiderSession(
        contextId: contextId,
        site: site,
        isCatVodEvalReturn: bundled.isCatVodEvalReturn,
      );

      final initArg = _buildInitArg(site, bundled.isCatVodEvalReturn);
      await _callSpider(session, 'init', [initArg], allowRebuild: false);
      return session;
    } catch (e) {
      if (allowRetry && _isNoContextError(e)) {
        return _createAndInitSession(site, cacheKey, allowRetry: false);
      }
      rethrow;
    }
  }

  dynamic _buildInitArg(SiteConfig site, bool isCatVodEvalReturn) {
    dynamic parsedExt = site.ext;
    final trimmedExt = site.ext.trim();
    if (trimmedExt.startsWith('{') && trimmedExt.endsWith('}')) {
      try {
        parsedExt = jsonDecode(trimmedExt);
      } catch (_) {}
    }
    if (isCatVodEvalReturn) {
      return {
        'stype': 3,
        'skey': site.key,
        'ext': parsedExt,
      };
    }
    return parsedExt;
  }

  Future<dynamic> _callSpider(
    _SpiderSession session,
    String method,
    List<dynamic> args, {
    bool allowRebuild = true,
  }) async {
    final driver = await _getDriver();
    try {
      return await driver.callSpiderMethod(
        contextId: session.contextId,
        method: method,
        args: args,
        localStore: _localStore,
      );
    } catch (e) {
      if (allowRebuild && method != 'init' && _isNoContextError(e)) {
        final cacheKey = _sessionCacheKey(session.site);
        if (_sessions[cacheKey]?.contextId == session.contextId) {
          _sessions.remove(cacheKey);
        }
        final rebuilt = await _getOrInitSession(session.site);
        return _callSpider(rebuilt, method, args, allowRebuild: false);
      }
      rethrow;
    }
  }

  Future<_JsRuntimeDriver> _getDriver() {
    if (_driver != null) return Future.value(_driver!);
    return _driverFuture ??= _initDriver();
  }

  Future<_JsRuntimeDriver> _initDriver() async {
    if (runtimeMode == CatVodJsRuntimeMode.dartFallback) {
      _driver = _DartFallbackDriver(onHostReq: _executeHostReq);
      return _driver!;
    }

    if (runtimeMode == CatVodJsRuntimeMode.auto) {
      // 1. Try native MethodChannel (iOS/macOS JavaScriptCore, Android WebView)
      if (!_channelHandlerBound) {
        _channelHandlerBound = true;
        _channel.setMethodCallHandler(_handleNativeCallback);
      }
      try {
        final ok = await _channel.invokeMethod<bool>('isAvailable');
        if (ok == true) {
          _driver = _MethodChannelDriver(channel: _channel);
          return _driver!;
        }
      } on MissingPluginException {
        // Expected in `flutter test` and Windows/Linux desktop.
      } on PlatformException {
        // Fall through to desktop host JS executor.
      } catch (_) {
        // Fall through safely.
      }
    }

    // 2. Try desktop host JS process (`node` persistent worker, then `osascript`/`cscript`)
    final nodeBin = await _findExecutable(['node', 'node.exe']);
    if (nodeBin != null) {
      try {
        final worker = _NodeWorkerDriver(
          nodeExecutable: nodeBin,
          onHostReq: _executeHostReq,
          rpcTimeout: nodeRpcTimeout,
        );
        await worker.start();
        _driver = worker;
        return _driver!;
      } catch (_) {
        // Fall through if node fails to spawn in sandboxed environments.
      }
    }

    if (Platform.isMacOS) {
      final osa = File('/usr/bin/osascript');
      if (osa.existsSync()) {
        try {
          final jxa = _OsascriptDriver(onHostReq: _executeHostReq);
          await jxa.start();
          _driver = jxa;
          return _driver!;
        } catch (_) {}
      }
    }

    // 3. Guaranteed zero-dependency Pure-Dart CatVod JS interpreter fallback
    _driver = _DartFallbackDriver(onHostReq: _executeHostReq);
    return _driver!;
  }

  Future<dynamic> _handleNativeCallback(MethodCall call) async {
    if (call.method == 'hostReq') {
      final args = call.arguments is Map
          ? Map<String, dynamic>.from(call.arguments as Map)
          : const <String, dynamic>{};
      final url = (args['url'] ?? '').toString();
      final optsRaw = (args['optionsJson'] ?? '{}').toString();
      Map<String, dynamic> opts = const {};
      try {
        final dec = jsonDecode(optsRaw);
        if (dec is Map) opts = Map<String, dynamic>.from(dec);
      } catch (_) {}
      final res = await _executeHostReq(url, opts);
      return jsonEncode(res);
    }
    return null;
  }

  static Future<String?> _findExecutable(List<String> names) async {
    final candidates = <String>[
      ...names,
      if (Platform.isMacOS) ...[
        '/opt/homebrew/bin/node',
        '/usr/local/bin/node',
      ],
    ];
    for (final bin in candidates) {
      try {
        if (bin.contains('/') || bin.contains('\\')) {
          if (File(bin).existsSync()) return bin;
          continue;
        }
        final res = await Process.run(
          Platform.isWindows ? 'where' : 'which',
          [bin],
        );
        if (res.exitCode == 0) {
          final path = res.stdout.toString().split(RegExp(r'\r?\n')).first.trim();
          if (path.isNotEmpty) return path;
        }
      } catch (_) {}
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // Host `req(url, options)` backed by Dart Dio + DohResolver
  // ---------------------------------------------------------------------------

  Future<Map<String, dynamic>> _executeHostReq(
    String rawUrl,
    Map<String, dynamic> options,
  ) async {
    final url = rawUrl.trim();
    if (url.isEmpty) {
      return const {'code': 0, 'content': '', 'headers': <String, dynamic>{}};
    }

    var method = (options['method'] ?? 'GET').toString().trim().toUpperCase();
    if (method == 'HEADER') method = 'HEAD';
    final rawHeaders = options['headers'] ?? options['header'];
    final headers = _extractHeadersMap(rawHeaders);
    final postType =
        (options['postType'] ?? '').toString().trim().toLowerCase();
    final rawData = options.containsKey('data') ? options['data'] : options['body'];
    final redirectVal = options['redirect'];
    final followRedirects = !(redirectVal == false ||
        redirectVal == 0 ||
        redirectVal?.toString() == '0' ||
        redirectVal?.toString().toLowerCase() == 'false');
    final bufferMode = _asInt(options['buffer']);
    final rawTimeout = _asInt(options['timeout']);
    final timeout = rawTimeout > 0
        ? Duration(milliseconds: rawTimeout > 1000 ? rawTimeout : rawTimeout * 1000)
        : const Duration(seconds: 15);

    dynamic requestBody;
    String? contentType;
    if (method != 'GET' && method != 'HEAD' && rawData != null) {
      if (postType == 'form') {
        contentType = Headers.formUrlEncodedContentType;
        if (rawData is Map) {
          requestBody = rawData.map((k, v) => MapEntry(k.toString(), v?.toString() ?? ''));
        } else {
          requestBody = rawData.toString();
        }
      } else if (postType == 'json') {
        contentType = Headers.jsonContentType;
        requestBody = rawData is String ? rawData : jsonEncode(rawData);
      } else if (postType == 'form-data' && rawData is Map) {
        requestBody = FormData.fromMap(
          rawData.map((k, v) => MapEntry(k.toString(), v)),
        );
      } else if (rawData is Map || rawData is List) {
        contentType = Headers.jsonContentType;
        requestBody = jsonEncode(rawData);
      } else {
        requestBody = rawData.toString();
      }
    }

    try {
      final response = await _http.dio.request<List<int>>(
        url,
        data: requestBody,
        options: Options(
          method: method,
          headers: headers.isEmpty ? null : headers,
          contentType: contentType,
          responseType: ResponseType.bytes,
          followRedirects: followRedirects,
          receiveTimeout: timeout,
          sendTimeout: timeout,
          validateStatus: (status) => status != null && status >= 100 && status < 600,
        ),
      );

      final statusCode = response.statusCode ?? 200;
      final bytes = response.data ?? const <int>[];
      final resHeaders = <String, dynamic>{};
      response.headers.forEach((name, values) {
        final key = name.toLowerCase();
        if (values.length == 1) {
          resHeaders[key] = values.first;
        } else if (values.length > 1) {
          resHeaders[key] = values;
        }
      });

      final dynamic content;
      if (bufferMode == 1) {
        content = bytes.map((b) => b & 0xff).toList();
      } else if (bufferMode == 2) {
        content = base64Encode(bytes);
      } else {
        content = CupoTextDecoder.decodeBytes(bytes);
      }

      if (method == 'GET' &&
          bufferMode == 0 &&
          followRedirects &&
          content is String &&
          DohResolver.isBlockedResponse(statusCode: statusCode, body: content)) {
        try {
          final bypassed = await _http.getTextWithDohBypass(
            url,
            headers: headers.isEmpty ? null : headers,
            receiveTimeout: timeout,
            forceBypass: true,
          );
          if (bypassed.isNotEmpty) {
            return {
              'code': 200,
              'content': bypassed,
              'headers': resHeaders,
            };
          }
        } catch (_) {}
      }

      return {
        'code': statusCode,
        'content': content,
        'headers': resHeaders,
      };
    } catch (_) {
      // Automatic DoH domestic direct bypass failover on GET failures.
      if (method == 'GET' && bufferMode == 0 && followRedirects) {
        try {
          final bypassed = await _http.getTextWithDohBypass(
            url,
            headers: headers.isEmpty ? null : headers,
            receiveTimeout: timeout,
            forceBypass: true,
          );
          return {
            'code': 200,
            'content': bypassed,
            'headers': <String, dynamic>{},
          };
        } catch (_) {}
      }
      return const {'code': 0, 'content': '', 'headers': <String, dynamic>{}};
    }
  }

  // ---------------------------------------------------------------------------
  // Payload Normalizers
  // ---------------------------------------------------------------------------

  static Map<String, dynamic> _decodeSpiderMap(dynamic raw) {
    if (raw == null) return const {};
    if (raw is Map) return Map<String, dynamic>.from(raw);
    if (raw is String) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return const {};
      try {
        final decoded = cupo_http.HttpClient.decodeLenientJson(trimmed);
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } catch (_) {}
    }
    return const {};
  }

  static List<VodItem> _parseVodList(dynamic rawList, SiteConfig site) {
    if (rawList is! List) return const [];
    final out = <VodItem>[];
    for (final entry in rawList) {
      if (entry is! Map) continue;
      final item = _parseVodItem(Map<String, dynamic>.from(entry), site);
      if (item != null) out.add(item);
    }
    return out;
  }

  static VodItem? _parseVodItem(Map<String, dynamic> map, SiteConfig site) {
    final id = (map['vod_id'] ?? '').toString().trim();
    final title = (map['vod_name'] ?? '').toString().trim();
    if (id.isEmpty || title.isEmpty) return null;

    final poster = PosterUrlSanitizer.sanitize(
      (map['vod_pic'] ?? '').toString(),
      baseUrl: site.apiUrl,
    );
    final rawRemarks = (map['vod_remarks'] ?? '').toString();
    final year = (map['vod_year'] ?? '').toString().trim();
    final area = (map['vod_area'] ?? '').toString().trim();
    final typeName = (map['type_name'] ?? '').toString().trim();
    final actor = (map['vod_actor'] ?? '').toString().trim();
    final director = (map['vod_director'] ?? '').toString().trim();
    final content = (map['vod_content'] ?? '')
        .toString()
        .replaceAll(RegExp(r'<[^>]*>'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final rawScore =
        (map['vod_douban_score'] ?? map['vod_score'] ?? '').toString();
    final scoreVal = TitleCleaner.extractScore(rawScore);

    final playFrom = (map['vod_play_from'] ?? '').toString();
    final playUrl = (map['vod_play_url'] ?? '').toString();
    final playSources = CmsSourceEngine.parsePlaySources(
      playFrom,
      playUrl,
      siteKey: site.key,
    );

    return VodItem(
      id: id,
      siteKey: site.key,
      siteName: site.name,
      title: title,
      posterUrl: poster,
      remarks: TitleCleaner.cleanRemarks(rawRemarks),
      year: year,
      area: area,
      typeName: typeName,
      score: scoreVal != null ? scoreVal.toStringAsFixed(1) : '',
      actor: actor,
      director: director,
      content: content,
      playSources: playSources,
    );
  }

  static List<BrowseFilterGroup> _parseCatVodFilterGroups(dynamic raw) {
    if (raw is! List) return const [];
    final groups = <BrowseFilterGroup>[];
    for (final entry in raw) {
      if (entry is! Map) continue;
      final key = (entry['key'] ?? '').toString().trim();
      final label = (entry['name'] ?? key).toString().trim();
      final rawValues = entry['value'];
      if (key.isEmpty || rawValues is! List) continue;

      final options = <BrowseFilterOption>[];
      for (final v in rawValues) {
        if (v is! Map) continue;
        final optLabel = (v['n'] ?? v['name'] ?? '').toString().trim();
        final optVal = (v['v'] ?? v['value'] ?? '').toString().trim();
        if (optLabel.isNotEmpty) {
          options.add(BrowseFilterOption(label: optLabel, value: optVal));
        }
      }
      if (options.isNotEmpty) {
        groups.add(
          BrowseFilterGroup(key: key, label: label, options: options),
        );
      }
    }
    return groups;
  }

  static Map<String, List<Map<String, String>>> _toVodCategoryFiltersMap(
    List<BrowseFilterGroup> groups,
  ) {
    if (groups.isEmpty) return const {};
    return {
      for (final g in groups)
        g.key: [
          for (final o in g.options) {'n': o.label, 'v': o.value},
        ],
    };
  }

  static Map<String, String> _extractHeadersMap(dynamic raw) {
    if (raw == null) return const {};
    dynamic source = raw;
    if (source is String) {
      final trimmed = source.trim();
      if (trimmed.isEmpty) return const {};
      try {
        source = jsonDecode(trimmed);
      } catch (_) {
        return const {};
      }
    }
    if (source is! Map) return const {};
    final out = <String, String>{};
    source.forEach((k, v) {
      final key = k.toString().trim();
      if (key.isNotEmpty && v != null) {
        out[key] = v.toString();
      }
    });
    return out;
  }

  static int _asInt(dynamic v) {
    if (v is num) return v.toInt();
    return int.tryParse(v?.toString() ?? '') ?? 0;
  }
}

class _SpiderSession {
  const _SpiderSession({
    required this.contextId,
    required this.site,
    required this.isCatVodEvalReturn,
  });

  final String contextId;
  final SiteConfig site;
  final bool isCatVodEvalReturn;
}

// =============================================================================
// Runtime Driver Abstraction (Native Channel / Node / Osascript / Pure Dart)
// =============================================================================

abstract class _JsRuntimeDriver {
  String get backendName;

  Future<void> createContext({
    required String contextId,
    required String prelude,
    required Map<String, String> initialLocal,
  });

  Future<void> evalModule({
    required String contextId,
    required String code,
  });

  Future<dynamic> callSpiderMethod({
    required String contextId,
    required String method,
    required List<dynamic> args,
    required Map<String, String> localStore,
  });

  Future<void> disposeContext(String contextId);

  Future<void> dispose();
}

/// Tier 1: Native MethodChannel (`com.cupo.x/js_runtime`) ->
/// Apple `JavaScriptCore` on iOS/macOS, offscreen `WebView` on Android.
class _MethodChannelDriver implements _JsRuntimeDriver {
  _MethodChannelDriver({required this.channel});

  final MethodChannel channel;

  @override
  String get backendName => 'native_channel';

  @override
  Future<void> createContext({
    required String contextId,
    required String prelude,
    required Map<String, String> initialLocal,
  }) async {
    await channel.invokeMethod<bool>('createContext', {
      'contextId': contextId,
      'prelude': prelude,
      'initialLocalJson': jsonEncode(initialLocal),
    });
  }

  @override
  Future<void> evalModule({
    required String contextId,
    required String code,
  }) async {
    final res = await channel.invokeMethod<String>('evalAsync', {
      'contextId': contextId,
      'script': code,
      'timeoutMs': 15000,
    });
    _unwrapEnvelope(res, null);
  }

  @override
  Future<dynamic> callSpiderMethod({
    required String contextId,
    required String method,
    required List<dynamic> args,
    required Map<String, String> localStore,
  }) async {
    final script = '''
return (async function() {
  const sp = globalThis.__JS_SPIDER__;
  if (!sp || typeof sp[${jsonEncode(method)}] !== 'function') return null;
  return await sp[${jsonEncode(method)}].apply(sp, ${jsonEncode(args)});
})();
''';
    final res = await channel.invokeMethod<String>('evalAsync', {
      'contextId': contextId,
      'script': script,
      'timeoutMs': 25000,
    });
    return _unwrapEnvelope(res, localStore);
  }

  @override
  Future<void> disposeContext(String contextId) async {
    await channel.invokeMethod<void>('disposeContext', {
      'contextId': contextId,
    });
  }

  @override
  Future<void> dispose() async {}

  static dynamic _unwrapEnvelope(
    String? rawJson,
    Map<String, String>? localStore,
  ) {
    if (rawJson == null || rawJson.isEmpty) return null;
    final decoded = jsonDecode(rawJson);
    if (decoded is! Map) return decoded;
    if (localStore != null && decoded['localDirty'] is Map) {
      (decoded['localDirty'] as Map).forEach((k, v) {
        if (v == null) {
          localStore.remove(k.toString());
        } else {
          localStore[k.toString()] = v.toString();
        }
      });
    }
    if (decoded['ok'] == false) {
      throw StateError('CatVod JS error: ${decoded['error'] ?? 'unknown'}');
    }
    return decoded['value'];
  }
}

/// Tier 2A: Persistent zero-dependency Node.js worker process communicating via
/// NDJSON over stdin/stdout + ephemeral loopback HTTP bridge for `req()`.
class _NodeWorkerDriver implements _JsRuntimeDriver {
  _NodeWorkerDriver({
    required this.nodeExecutable,
    required this.onHostReq,
    this.rpcTimeout = const Duration(seconds: 30),
  });

  final String nodeExecutable;
  final CatVodHostReqFn onHostReq;
  final Duration rpcTimeout;

  HttpServer? _bridgeServer;
  Process? _process;
  String _bridgeToken = '';
  int _seq = 1;
  final Map<int, Completer<Map<String, dynamic>>> _pending = {};

  int get pendingCount => _pending.length;

  @override
  String get backendName => 'node_worker';

  Future<void> start() async {
    final rnd = Random.secure();
    _bridgeToken = List.generate(16, (_) => rnd.nextInt(256).toRadixString(16).padLeft(2, '0')).join();

    _bridgeServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _bridgeServer!.listen(_handleBridgeHttp);

    final workerScript = _buildNodeWorkerScript(_bridgeServer!.port, _bridgeToken);
    _process = await Process.start(
      nodeExecutable,
      ['-e', workerScript],
      runInShell: false,
    );

    _process!.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
      (line) {
        if (!line.startsWith('__CUPO_RPC__')) return;
        final payload = line.substring('__CUPO_RPC__'.length);
        try {
          final msg = jsonDecode(payload) as Map<String, dynamic>;
          final id = msg['id'];
          if (id is int) {
            final c = _pending.remove(id);
            if (c != null && !c.isCompleted) c.complete(msg);
          }
        } catch (_) {}
      },
      onDone: () {
        for (final c in _pending.values) {
          if (!c.isCompleted) {
            c.completeError(StateError('Node JS worker exited unexpectedly'));
          }
        }
        _pending.clear();
      },
    );
    // Drain stderr silently so OS pipe buffer never fills up.
    _process!.stderr.drain<void>();
  }

  Future<void> _handleBridgeHttp(HttpRequest request) async {
    try {
      if (request.method == 'POST' &&
          request.uri.path == '/__cupo_req' &&
          request.headers.value('x-cupo-bridge-token') == _bridgeToken) {
        final rawBody = await utf8.decoder.bind(request).join();
        final body = jsonDecode(rawBody) as Map<String, dynamic>;
        final url = (body['url'] ?? '').toString();
        final opts = body['options'] is Map
            ? Map<String, dynamic>.from(body['options'] as Map)
            : const <String, dynamic>{};
        final result = await onHostReq(url, opts);
        request.response.statusCode = HttpStatus.ok;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(result));
        await request.response.close();
        return;
      }
      request.response.statusCode = HttpStatus.forbidden;
      await request.response.close();
    } catch (_) {
      try {
        request.response.statusCode = HttpStatus.internalServerError;
        request.response.write('{"code":0,"content":"","headers":{}}');
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<Map<String, dynamic>> _rpc(Map<String, dynamic> req) async {
    final proc = _process;
    if (proc == null) throw StateError('Node JS worker is not running');
    final id = _seq++;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    req['id'] = id;
    try {
      proc.stdin.writeln(jsonEncode(req));
      return await completer.future.timeout(rpcTimeout);
    } finally {
      _pending.remove(id);
    }
  }

  @override
  Future<void> createContext({
    required String contextId,
    required String prelude,
    required Map<String, String> initialLocal,
  }) async {
    final res = await _rpc({
      'cmd': 'create',
      'contextId': contextId,
      'prelude': prelude,
      'initialLocal': initialLocal,
    });
    if (res['ok'] != true) {
      throw StateError('Node createContext failed: ${res['error']}');
    }
  }

  @override
  Future<void> evalModule({
    required String contextId,
    required String code,
  }) async {
    final res = await _rpc({
      'cmd': 'eval',
      'contextId': contextId,
      'code': code,
    });
    if (res['ok'] != true) {
      throw StateError('Node evalModule failed: ${res['error']}');
    }
  }

  @override
  Future<dynamic> callSpiderMethod({
    required String contextId,
    required String method,
    required List<dynamic> args,
    required Map<String, String> localStore,
  }) async {
    final res = await _rpc({
      'cmd': 'call',
      'contextId': contextId,
      'method': method,
      'args': args,
    });
    if (res['localDirty'] is Map) {
      (res['localDirty'] as Map).forEach((k, v) {
        if (v == null) {
          localStore.remove(k.toString());
        } else {
          localStore[k.toString()] = v.toString();
        }
      });
    }
    if (res['ok'] != true) {
      throw StateError('CatVod JS ($method) failed: ${res['error']}');
    }
    return res['value'];
  }

  @override
  Future<void> disposeContext(String contextId) async {
    if (_process == null) return;
    try {
      await _rpc({'cmd': 'dispose', 'contextId': contextId});
    } catch (_) {}
  }

  @override
  Future<void> dispose() async {
    final proc = _process;
    _process = null;
    if (proc != null) {
      try {
        proc.stdin.close();
        proc.kill();
      } catch (_) {}
    }
    final srv = _bridgeServer;
    _bridgeServer = null;
    if (srv != null) {
      try {
        await srv.close(force: true);
      } catch (_) {}
    }
  }

  static String _buildNodeWorkerScript(int bridgePort, String token) {
    return '''
const vm = require('vm');
const http = require('http');
const readline = require('readline');

const contexts = new Map();

function hostReqHttp(url, optionsJson) {
  return new Promise((resolve) => {
    let options = {};
    try { options = JSON.parse(optionsJson || '{}'); } catch (_) {}
    const payload = Buffer.from(JSON.stringify({ url, options }), 'utf8');
    const r = http.request({
      hostname: '127.0.0.1',
      port: $bridgePort,
      path: '/__cupo_req',
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'Content-Length': payload.length,
        'X-Cupo-Bridge-Token': ${jsonEncode(token)}
      }
    }, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    });
    r.on('error', () => resolve('{"code":0,"content":"","headers":{}}'));
    r.write(payload);
    r.end();
  });
}

function send(obj) {
  process.stdout.write('__CUPO_RPC__' + JSON.stringify(obj) + '\\n');
}

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on('close', () => process.exit(0));
process.stdin.on('end', () => process.exit(0));
rl.on('line', async (line) => {
  if (!line.trim()) return;
  let msg;
  try { msg = JSON.parse(line); } catch (_) { return; }
  const id = msg.id;
  try {
    if (msg.cmd === 'create') {
      const sandbox = {
        console: { log() {}, warn() {}, error() {} },
        setTimeout, clearTimeout,
        URL, URLSearchParams,
        __cupoLocal: Object.assign({}, msg.initialLocal || {})
      };
      sandbox.globalThis = sandbox;
      sandbox.window = sandbox;
      sandbox.self = sandbox;
      const ctx = vm.createContext(sandbox);
      sandbox.__cupoNativeReq = (reqId, url, optsJson) => {
        hostReqHttp(url, optsJson).then((respJson) => {
          if (typeof sandbox.__cupoResolveReq === 'function') {
            sandbox.__cupoResolveReq(reqId, respJson);
          }
        });
      };
      vm.runInContext(msg.prelude, ctx, { timeout: 12000 });
      contexts.set(msg.contextId, { ctx, sandbox });
      send({ id, ok: true });
    } else if (msg.cmd === 'eval') {
      const entry = contexts.get(msg.contextId);
      if (!entry) throw new Error('Context not found');
      vm.runInContext(msg.code, entry.ctx, { timeout: 12000 });
      send({ id, ok: true });
    } else if (msg.cmd === 'call') {
      const entry = contexts.get(msg.contextId);
      if (!entry) throw new Error('Context not found');
      const sp = entry.sandbox.__JS_SPIDER__;
      if (!sp || typeof sp[msg.method] !== 'function') {
        send({ id, ok: true, value: null, localDirty: {} });
        return;
      }
      const trackId = typeof entry.sandbox.__cupoBeginLocalTrack === 'function'
        ? entry.sandbox.__cupoBeginLocalTrack()
        : null;
      try {
        const val = await sp[msg.method].apply(sp, msg.args || []);
        const dirty = trackId != null && typeof entry.sandbox.__cupoEndLocalTrack === 'function'
          ? entry.sandbox.__cupoEndLocalTrack(trackId)
          : Object.assign({}, entry.sandbox.__cupoLocalDirty || {});
        send({ id, ok: true, value: val === undefined ? null : val, localDirty: dirty });
      } catch (callErr) {
        if (trackId != null && typeof entry.sandbox.__cupoEndLocalTrack === 'function') {
          entry.sandbox.__cupoEndLocalTrack(trackId);
        }
        throw callErr;
      }
    } else if (msg.cmd === 'dispose') {
      contexts.delete(msg.contextId);
      send({ id, ok: true });
    }
  } catch (err) {
    send({ id, ok: false, error: err && err.stack ? String(err.stack) : String(err) });
  }
});
''';
  }
}

/// Tier 2B: macOS system JXA (`/usr/bin/osascript -l JavaScript`) fallback
/// when neither Flutter MethodChannel nor `node` is installed.
class _OsascriptDriver implements _JsRuntimeDriver {
  _OsascriptDriver({required this.onHostReq});

  final CatVodHostReqFn onHostReq;
  final Map<String, ({String prelude, String code, List<List<dynamic>> initCalls})>
      _contexts = {};
  HttpServer? _bridgeServer;
  String _bridgeToken = '';

  @override
  String get backendName => 'osascript';

  Future<void> start() async {
    final rnd = Random.secure();
    _bridgeToken = List.generate(12, (_) => rnd.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    _bridgeServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _bridgeServer!.listen((request) async {
      try {
        if (request.method == 'POST' &&
            request.uri.path == '/__cupo_req' &&
            request.headers.value('x-cupo-bridge-token') == _bridgeToken) {
          final body = jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, dynamic>;
          final result = await onHostReq(
            (body['url'] ?? '').toString(),
            body['options'] is Map
                ? Map<String, dynamic>.from(body['options'] as Map)
                : const {},
          );
          request.response.statusCode = HttpStatus.ok;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode(result));
          await request.response.close();
          return;
        }
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
      } catch (_) {
        try {
          request.response.statusCode = HttpStatus.internalServerError;
          await request.response.close();
        } catch (_) {}
      }
    });
  }

  @override
  Future<void> createContext({
    required String contextId,
    required String prelude,
    required Map<String, String> initialLocal,
  }) async {
    _contexts[contextId] = (prelude: prelude, code: '', initCalls: []);
  }

  @override
  Future<void> evalModule({
    required String contextId,
    required String code,
  }) async {
    final cur = _contexts[contextId];
    if (cur != null) {
      _contexts[contextId] = (
        prelude: cur.prelude,
        code: '${cur.code}\n$code',
        initCalls: cur.initCalls,
      );
    }
  }

  @override
  Future<dynamic> callSpiderMethod({
    required String contextId,
    required String method,
    required List<dynamic> args,
    required Map<String, String> localStore,
  }) async {
    final ctx = _contexts[contextId];
    if (ctx == null) throw StateError('JXA context missing');
    if (method == 'init') {
      ctx.initCalls.add(args);
    }

    final port = _bridgeServer!.port;
    final script = '''
ObjC.import('Foundation');
const globalThis = this;
globalThis.__cupoLocal = ${jsonEncode(localStore)};
globalThis.__cupoNativeReq = function(reqId, url, optsJson) {
  let options = {};
  try { options = JSON.parse(optsJson || '{}'); } catch (_) {}
  const bodyStr = JSON.stringify({ url, options });
  const nsUrl = \$.NSURL.URLWithString('http://127.0.0.1:$port/__cupo_req');
  const req = \$.NSMutableURLRequest.requestWithURL(nsUrl);
  req.HTTPMethod = 'POST';
  req.setValueForHTTPHeaderField('application/json', 'Content-Type');
  req.setValueForHTTPHeaderField(${jsonEncode(_bridgeToken)}, 'X-Cupo-Bridge-Token');
  req.HTTPBody = \$(bodyStr).dataUsingEncoding(\$.NSUTF8StringEncoding);
  const data = \$.NSURLConnection.sendSynchronousRequestReturningResponseError(req, null, null);
  const respText = data ? ObjC.unwrap(\$.NSString.alloc.initWithDataEncoding(data, \$.NSUTF8StringEncoding)) : '{"code":0,"content":"","headers":{}}';
  globalThis.__cupoResolveReq(reqId, respText);
};
${ctx.prelude}
${ctx.code}
let __done = false;
let __out = null;
(async function() {
  const __tid = typeof globalThis.__cupoBeginLocalTrack === 'function'
    ? globalThis.__cupoBeginLocalTrack()
    : null;
  try {
    const sp = globalThis.__JS_SPIDER__;
    for (const initArgs of ${jsonEncode(method == 'init' ? const [] : ctx.initCalls)}) {
      if (sp && typeof sp.init === 'function') await sp.init.apply(sp, initArgs);
    }
    const val = (sp && typeof sp[${jsonEncode(method)}] === 'function')
      ? await sp[${jsonEncode(method)}].apply(sp, ${jsonEncode(args)})
      : null;
    const __dirty = __tid != null && typeof globalThis.__cupoEndLocalTrack === 'function'
      ? globalThis.__cupoEndLocalTrack(__tid)
      : (globalThis.__cupoLocalDirty || {});
    __out = JSON.stringify({ ok: true, value: val === undefined ? null : val, localDirty: __dirty });
  } catch (e) {
    const __dirty = __tid != null && typeof globalThis.__cupoEndLocalTrack === 'function'
      ? globalThis.__cupoEndLocalTrack(__tid)
      : (globalThis.__cupoLocalDirty || {});
    __out = JSON.stringify({ ok: false, error: e && e.stack ? String(e.stack) : String(e), localDirty: __dirty });
  } finally {
    __done = true;
  }
})();
const __deadline = Date.now() + 20000;
while (!__done && Date.now() < __deadline) {
  \$.NSRunLoop.currentRunLoop.runUntilDate(\$.NSDate.dateWithTimeIntervalSinceNow(0.02));
}
__out || '{"ok":false,"error":"JXA async execution timed out","localDirty":{}}';
''';

    final proc = await Process.start(
      '/usr/bin/osascript',
      ['-l', 'JavaScript', '-e', script],
      runInShell: false,
    );
    final stdoutFuture =
        const Utf8Decoder(allowMalformed: true).bind(proc.stdout).join();
    final stderrFuture =
        const Utf8Decoder(allowMalformed: true).bind(proc.stderr).join();
    final int exitCode;
    try {
      exitCode = await proc.exitCode.timeout(const Duration(seconds: 25));
    } on TimeoutException {
      proc.kill(ProcessSignal.sigkill);
      throw TimeoutException('osascript execution timed out');
    }
    final stdoutText = await stdoutFuture;
    final stderrText = await stderrFuture;
    if (exitCode != 0) {
      throw StateError('osascript error: $stderrText');
    }
    return _MethodChannelDriver._unwrapEnvelope(
      stdoutText.trim(),
      localStore,
    );
  }

  @override
  Future<void> disposeContext(String contextId) async {
    _contexts.remove(contextId);
  }

  @override
  Future<void> dispose() async {
    _contexts.clear();
    await _bridgeServer?.close(force: true);
    _bridgeServer = null;
  }
}

/// Tier 3: Zero-dependency Pure-Dart CatVod JS interpreter fallback.
class _DartFallbackDriver implements _JsRuntimeDriver {
  _DartFallbackDriver({required this.onHostReq});

  final CatVodHostReqFn onHostReq;
  final Map<String, CatVodDartJsFallback> _contexts = {};

  @override
  String get backendName => 'dart_fallback';

  @override
  Future<void> createContext({
    required String contextId,
    required String prelude,
    required Map<String, String> initialLocal,
  }) async {
    _contexts[contextId] = CatVodDartJsFallback(
      onHostReq: onHostReq,
      localStore: Map<String, String>.from(initialLocal),
    );
  }

  @override
  Future<void> evalModule({
    required String contextId,
    required String code,
  }) async {
    final vm = _contexts[contextId];
    if (vm == null) throw StateError('Dart fallback context not found');
    await vm.evalScript(code);
  }

  @override
  Future<dynamic> callSpiderMethod({
    required String contextId,
    required String method,
    required List<dynamic> args,
    required Map<String, String> localStore,
  }) async {
    final vm = _contexts[contextId];
    if (vm == null) throw StateError('Dart fallback context not found');
    // Sync incoming local store
    vm.localStore.addAll(localStore);
    final result = await vm.callSpiderMethod(method, args);
    // Sync mutations back
    localStore
      ..clear()
      ..addAll(vm.localStore);
    return result;
  }

  @override
  Future<void> disposeContext(String contextId) async {
    _contexts.remove(contextId);
  }

  @override
  Future<void> dispose() async {
    _contexts.clear();
  }
}
