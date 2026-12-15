import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;

import '../utils/http_client.dart' as cupo_http;

/// Thrown when a CatVodNode / CatPawOpen Node.js server aggregate bundle
/// (`index.js` / `index.js.md5` requiring Node core modules like `fs`/`net`/`http`)
/// cannot be started because no host `node` runtime is available on this platform.
class CatPawNodeRuntimeUnavailableException implements Exception {
  const CatPawNodeRuntimeUnavailableException([
    this.message =
        '该源为 CatVodNode / CatPawOpen Node.js 聚合服务包（index.js），当前设备缺少原生 Node.js 运行时；请在桌面端直接导入，或在服务器/NAS 部署该服务后导入其 HTTP /config 地址。',
  ]);

  final String message;

  @override
  String toString() => message;
}

/// Manages persistent local CatVodNode / CatPawOpen `index.js` aggregate bundle
/// server processes (e.g. community `index.js.md5` + `index.js` + `index.config.js`
/// Fastify bundles), binding each bundle cleanly to an ephemeral loopback port
/// via injected `globalThis.catServerFactory` so multiple bundles never collide
/// on hardcoded ports (`8888` / `9988` / `9977`).
class CatPawBundleHost {
  CatPawBundleHost({
    cupo_http.HttpClient? httpClient,
    this.cacheRoot,
    this.startupTimeout = const Duration(seconds: 22),
  }) : _http = httpClient ?? cupo_http.HttpClient();

  /// Shared singleton used by default by [SubscriptionLoader] and
  /// [CatVodJsEngine] so importing a bundle and immediately browsing its sites
  /// reuses the exact same warm bundle server with zero double-booting.
  static final CatPawBundleHost shared = CatPawBundleHost();

  static const String kSiteApiFragmentPrefix = 'catpaw_api=';

  final cupo_http.HttpClient _http;
  final Directory? cacheRoot;
  final Duration startupTimeout;

  final Map<String, _RunningCatPawBundle> _running = {};
  final Map<String, Future<_RunningCatPawBundle>> _starting = {};

  // ---------------------------------------------------------------------------
  // Static URL & Format Detection Helpers
  // ---------------------------------------------------------------------------

  /// Returns `true` when [rawUrl] points to a `.js.md5` / `.mjs.md5` manifest
  /// (standard CatVodNode / CatPawOpen community distribution convention).
  static bool isJsMd5Url(String rawUrl) {
    final clean = rawUrl.trim().split('#').first.split('?').first.toLowerCase();
    return clean.endsWith('.js.md5') || clean.endsWith('.mjs.md5');
  }

  /// Strips the trailing `.md5` from a `*.js.md5` URL while preserving scheme,
  /// Basic Auth `userInfo`, host, port, and query parameters.
  static String stripMd5Suffix(String md5Url) {
    final trimmed = md5Url.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null) {
      return trimmed.replaceFirst(RegExp(r'\.md5$', caseSensitive: false), '');
    }
    final newPath =
        uri.path.replaceFirst(RegExp(r'\.md5$', caseSensitive: false), '');
    return uri.replace(path: newPath).toString();
  }

  /// Derives the sibling `index.config.js` URL in the same directory as [jsUrl],
  /// preserving Basic Auth `userInfo` when present.
  static String siblingConfigJsUrl(String jsUrl) {
    final uri = Uri.tryParse(jsUrl.trim());
    if (uri == null) return '';
    final segs = List<String>.from(uri.pathSegments);
    if (segs.isEmpty) {
      segs.add('index.config.js');
    } else {
      segs[segs.length - 1] = 'index.config.js';
    }
    return uri
        .replace(pathSegments: segs, query: null, fragment: null)
        .toString();
  }

  /// Returns `true` when [rawUrl] uses a conventional aggregate bundle entry
  /// filename (`index.js`, `index.mjs`, `bundle.js`, `server.js`).
  static bool isLikelyBundleEntryFilename(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.pathSegments.isEmpty) return false;
    final last = uri.pathSegments.last.toLowerCase();
    return last == 'index.js' ||
        last == 'index.mjs' ||
        last == 'bundle.js' ||
        last == 'server.js';
  }

  /// Encodes a spider route inside a CatPawNode bundle into a portable
  /// `SiteConfig.apiUrl` (`<bundleJsUrl>#catpaw_api=<spiderPath>`).
  static String buildBundleSiteUrl(String bundleUrl, String spiderPath) {
    final base = bundleUrl.trim().split('#').first;
    final normalizedPath =
        spiderPath.startsWith('/') ? spiderPath.trim() : '/${spiderPath.trim()}';
    return '$base#$kSiteApiFragmentPrefix$normalizedPath';
  }

  /// Returns `true` when [apiUrl] addresses a spider hosted inside a CatPawNode
  /// aggregate bundle (`...#catpaw_api=/spider/...`).
  static bool isCatPawBundleSiteUrl(String apiUrl) =>
      apiUrl.contains('#$kSiteApiFragmentPrefix');

  /// Parses `<bundleJsUrl>#catpaw_api=<spiderPath>` into its components.
  static ({String bundleUrl, String spiderPath})? parseBundleSiteUrl(
    String apiUrl,
  ) {
    final marker = '#$kSiteApiFragmentPrefix';
    final idx = apiUrl.indexOf(marker);
    if (idx < 0) return null;
    final bundleUrl = apiUrl.substring(0, idx).trim();
    final spiderPath = apiUrl.substring(idx + marker.length).trim();
    if (bundleUrl.isEmpty || spiderPath.isEmpty) return null;
    return (
      bundleUrl: bundleUrl,
      spiderPath: spiderPath.startsWith('/') ? spiderPath : '/$spiderPath',
    );
  }

  /// Heuristic detecting whether [source] is a CatVodNode / CatPawOpen
  /// multi-site CJS server bundle (`module.exports = { start, stop }` / Fastify)
  /// rather than a single CatVodOpen spider script.
  static bool looksLikeCatPawNodeBundle(String source) {
    if (source.isEmpty) return false;
    if (source.contains('catServerFactory')) return true;
    final hasStartExport = source.contains('0&&(module.exports={start') ||
        source.contains('exports.start') ||
        source.contains("module['exports']") ||
        (source.contains('module.exports') &&
            (source.contains('start:') ||
                source.contains('start,') ||
                source.contains('function start')));
    if (!hasStartExport) return false;
    if (source.contains('/spider/') ||
        source.contains('/config') ||
        source.contains('fastify') ||
        source.contains('createServer') ||
        source.length > 200000) {
      return true;
    }
    return false;
  }

  // ---------------------------------------------------------------------------
  // Bundle Lifecycle & Loopback HTTP RPC
  // ---------------------------------------------------------------------------

  /// Boots (or reuses) the CatPawNode bundle at [bundleUrl] and fetches its
  /// live `/config` JSON payload (containing `video.sites` and optional `lives`).
  Future<String> fetchConfigJson(
    String bundleUrl, {
    String? expectedMd5,
    String? prefetchedJsSource,
  }) async {
    final running = await _ensureBundleRunning(
      bundleUrl,
      expectedMd5: expectedMd5,
      prefetchedJsSource: prefetchedJsSource,
    );
    if (running.cachedConfigJson != null &&
        running.cachedConfigJson!.isNotEmpty) {
      return running.cachedConfigJson!;
    }
    final res = await _loopbackRequest(
      port: running.port,
      method: 'GET',
      path: '/config',
      timeout: const Duration(seconds: 15),
    );
    if (res.statusCode < 200 || res.statusCode >= 300 || res.body.isEmpty) {
      throw StateError(
        'CatPawNode /config failed (HTTP ${res.statusCode}): ${res.body.length > 160 ? res.body.substring(0, 160) : res.body}',
      );
    }
    running.cachedConfigJson = res.body;
    return res.body;
  }

  /// Invokes a CatPawNode spider endpoint (`POST <spiderPath>/<action>`) on the
  /// running loopback server for [bundleUrl].
  Future<dynamic> callSpider({
    required String bundleUrl,
    required String spiderPath,
    required String action,
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 25),
  }) async {
    final running = await _ensureBundleRunning(bundleUrl);
    final cleanPrefix = spiderPath.endsWith('/')
        ? spiderPath.substring(0, spiderPath.length - 1)
        : spiderPath;
    final cleanAction = action.startsWith('/') ? action.substring(1) : action;
    final fullPath = '$cleanPrefix/$cleanAction';

    final res = await _loopbackRequest(
      port: running.port,
      method: 'POST',
      path: fullPath,
      jsonBody: body ?? const <String, dynamic>{},
      timeout: timeout,
    );
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw StateError(
        'CatPawNode $fullPath failed (HTTP ${res.statusCode}): ${res.body.length > 200 ? res.body.substring(0, 200) : res.body}',
      );
    }
    final trimmed = res.body.trim();
    if (trimmed.isEmpty) return const <String, dynamic>{};
    try {
      return jsonDecode(trimmed);
    } catch (_) {
      return trimmed;
    }
  }

  /// Resolves relative `/proxy/...` or `js2p://_WEB_/...` playback URLs
  /// returned by a CatPawNode bundle to the active loopback server origin.
  String resolveLocalPlayUrl(String bundleUrl, String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return '';
    final key = _bundleCacheKey(bundleUrl);
    final running = _running[key];
    if (running == null) return trimmed;
    final origin = 'http://127.0.0.1:${running.port}';
    if (trimmed.startsWith('js2p://_WEB_/')) {
      return '$origin/${trimmed.substring('js2p://_WEB_/'.length)}';
    }
    if (trimmed.startsWith('/')) {
      return '$origin$trimmed';
    }
    return trimmed;
  }

  /// Ensures the CatPawNode bundle at [bundleUrl] is cached locally and its
  /// persistent Node.js server process is listening on a loopback port.
  Future<_RunningCatPawBundle> _ensureBundleRunning(
    String bundleUrl, {
    String? expectedMd5,
    String? prefetchedJsSource,
  }) async {
    final key = _bundleCacheKey(bundleUrl);
    final existing = _running[key];
    if (existing != null &&
        existing.isAlive &&
        (expectedMd5 == null ||
            expectedMd5.isEmpty ||
            existing.md5 == expectedMd5)) {
      return existing;
    }
    if (existing != null) {
      _running.remove(key);
      await existing.stop();
    }

    final inflight = _starting[key];
    if (inflight != null) return inflight;

    final future = _bootBundle(
      bundleUrl,
      cacheKey: key,
      expectedMd5: expectedMd5,
      prefetchedJsSource: prefetchedJsSource,
    );
    _starting[key] = future;
    try {
      final started = await future;
      _running[key] = started;
      return started;
    } finally {
      _starting.remove(key);
    }
  }

  Future<void> disposeBundle(String bundleUrl) async {
    final key = _bundleCacheKey(bundleUrl);
    final running = _running.remove(key);
    if (running != null) {
      await running.stop();
    }
  }

  Future<void> dispose() async {
    final all = _running.values.toList();
    _running.clear();
    for (final b in all) {
      await b.stop();
    }
  }

  // ---------------------------------------------------------------------------
  // Internal Download, Cache & Node Runner Implementation
  // ---------------------------------------------------------------------------

  static String _bundleCacheKey(String bundleUrl) {
    final clean = cupo_http.HttpClient.stripUserInfoForDisplay(
      bundleUrl.trim().split('#').first,
    );
    var hash = 0x811c9dc5;
    for (final b in utf8.encode(clean)) {
      hash ^= b;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return 'bundle_${hash.toRadixString(16).padLeft(8, '0')}_${clean.length}';
  }

  Future<Directory> _ensureCacheDir(String cacheKey) async {
    final base = cacheRoot ??
        Directory(
          '${Directory.systemTemp.path}${Platform.pathSeparator}cupox_catpaw_cache',
        );
    final dir = Directory('${base.path}${Platform.pathSeparator}$cacheKey');
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<({File jsFile, File? configFile, Directory workDir, String md5})>
      _prepareBundleFiles(
    String bundleUrl, {
    required String cacheKey,
    String? expectedMd5,
    String? prefetchedJsSource,
  }) async {
    final dir = await _ensureCacheDir(cacheKey);
    final jsFile = File('${dir.path}${Platform.pathSeparator}index.js');
    final cfgFile = File('${dir.path}${Platform.pathSeparator}index.config.js');
    final md5File = File('${dir.path}${Platform.pathSeparator}bundle.md5');
    final workDir = Directory('${dir.path}${Platform.pathSeparator}work');
    if (!workDir.existsSync()) {
      await workDir.create(recursive: true);
    }

    final cleanExpectedMd5 = (expectedMd5 ?? '').trim();
    final cachedMd5 = md5File.existsSync() ? md5File.readAsStringSync().trim() : '';

    final canReuseCache = prefetchedJsSource == null &&
        jsFile.existsSync() &&
        jsFile.lengthSync() > 0 &&
        (cleanExpectedMd5.isEmpty || cleanExpectedMd5 == cachedMd5);

    if (!canReuseCache) {
      final jsText = prefetchedJsSource ??
          await _downloadLargeText(
            bundleUrl,
            timeout: const Duration(seconds: 60),
          );
      if (jsText.trim().isEmpty) {
        throw StateError('下载的聚合包 index.js 内容为空');
      }
      await jsFile.writeAsString(jsText);

      // Best-effort fetch of sibling `index.config.js` (optional in some bundles).
      final cfgUrl = siblingConfigJsUrl(bundleUrl);
      if (cfgUrl.isNotEmpty) {
        try {
          final cfgText = await _http.getText(
            cfgUrl,
            receiveTimeout: const Duration(seconds: 10),
          );
          if (cfgText.trim().isNotEmpty &&
              !cfgText.trimLeft().toLowerCase().startsWith('<!doctype html') &&
              !cfgText.trimLeft().toLowerCase().startsWith('<html')) {
            await cfgFile.writeAsString(cfgText);
          }
        } catch (_) {
          // Optional sibling config; ignore 404/network errors cleanly.
        }
      }

      if (cleanExpectedMd5.isNotEmpty) {
        await md5File.writeAsString(cleanExpectedMd5);
      }
    }

    return (
      jsFile: jsFile,
      configFile: cfgFile.existsSync() && cfgFile.lengthSync() > 0 ? cfgFile : null,
      workDir: workDir,
      md5: cleanExpectedMd5.isNotEmpty ? cleanExpectedMd5 : cachedMd5,
    );
  }

  Future<String> _downloadLargeText(
    String url, {
    required Duration timeout,
  }) async {
    try {
      final text = await _http.getText(url, receiveTimeout: timeout);
      if (text.trim().isNotEmpty) return text;
    } catch (e) {
      final msg = e.toString();
      if (msg.contains('401') || msg.contains('403')) rethrow;
      // Retry via DoH direct bypass for domestic hosts behind Clash TUN.
      return _http.getTextWithDohBypass(
        url,
        receiveTimeout: timeout,
        forceBypass: true,
      );
    }
    return '';
  }

  Future<_RunningCatPawBundle> _bootBundle(
    String bundleUrl, {
    required String cacheKey,
    String? expectedMd5,
    String? prefetchedJsSource,
  }) async {
    final nodeBin = await _findNodeExecutable();
    if (nodeBin == null) {
      throw const CatPawNodeRuntimeUnavailableException();
    }

    final prepared = await _prepareBundleFiles(
      bundleUrl,
      cacheKey: cacheKey,
      expectedMd5: expectedMd5,
      prefetchedJsSource: prefetchedJsSource,
    );

    final runnerFile = File(
      '${prepared.jsFile.parent.path}${Platform.pathSeparator}cupo_catpaw_runner.js',
    );
    await runnerFile.writeAsString(_kCatPawNodeRunnerScript);

    final proc = await Process.start(
      nodeBin,
      [
        runnerFile.path,
        prepared.jsFile.path,
        prepared.configFile?.path ?? '',
        prepared.workDir.path,
      ],
      workingDirectory: prepared.workDir.path,
      runInShell: false,
    );

    final readyCompleter = Completer<({int port, String? configJson})>();
    final stderrTail = <String>[];
    var alive = true;

    proc.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(
      (line) {
        const prefix = '__CUPO_CATPAW_READY__';
        const errPrefix = '__CUPO_CATPAW_ERROR__';
        if (line.startsWith(prefix)) {
          try {
            final payload =
                jsonDecode(line.substring(prefix.length)) as Map<String, dynamic>;
            final port = (payload['port'] as num?)?.toInt() ?? 0;
            final cfg = payload['configJson'] as String?;
            if (port > 0 && !readyCompleter.isCompleted) {
              readyCompleter.complete((port: port, configJson: cfg));
            }
          } catch (e) {
            if (!readyCompleter.isCompleted) {
              readyCompleter.completeError(
                StateError('CatPawNode handshake decode error: $e'),
              );
            }
          }
        } else if (line.startsWith(errPrefix)) {
          final errMsg = line.substring(errPrefix.length).trim();
          if (!readyCompleter.isCompleted) {
            readyCompleter.completeError(
              StateError('CatPawNode 启动失败: $errMsg'),
            );
          }
        }
      },
      onDone: () {
        alive = false;
        if (!readyCompleter.isCompleted) {
          readyCompleter.completeError(
            StateError(
              'CatPawNode 进程提前退出: ${stderrTail.join(' | ')}',
            ),
          );
        }
      },
    );

    proc.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) {
      if (line.trim().isEmpty) return;
      stderrTail.add(line.trim());
      if (stderrTail.length > 8) stderrTail.removeAt(0);
    });

    try {
      final ready = await readyCompleter.future.timeout(startupTimeout);
      final handle = _RunningCatPawBundle(
        bundleUrl: bundleUrl,
        port: ready.port,
        md5: prepared.md5,
        process: proc,
        isAliveGetter: () => alive,
        cachedConfigJson: ready.configJson,
      );
      unawaited(
        proc.exitCode.then((_) {
          alive = false;
          if (_running[cacheKey] == handle) {
            _running.remove(cacheKey);
          }
        }),
      );
      return handle;
    } catch (e) {
      debugPrint(
        '[CatPawBundleHost] boot failed for ${cupo_http.HttpClient.stripUserInfoForDisplay(bundleUrl)}: $e',
      );
      try {
        proc.kill();
      } catch (_) {}
      rethrow;
    }
  }

  static Future<({int statusCode, String body})> _loopbackRequest({
    required int port,
    required String method,
    required String path,
    Map<String, dynamic>? jsonBody,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final client = HttpClient();
    client.findProxy = (_) => 'DIRECT';
    client.connectionTimeout = const Duration(seconds: 6);
    try {
      final uri = Uri(scheme: 'http', host: '127.0.0.1', port: port, path: path);
      final req = await client.openUrl(method, uri).timeout(timeout);
      if (jsonBody != null) {
        final bytes = utf8.encode(jsonEncode(jsonBody));
        req.headers.contentType = ContentType.json;
        req.headers.contentLength = bytes.length;
        req.add(bytes);
      }
      final resp = await req.close().timeout(timeout);
      final body = await const Utf8Decoder(allowMalformed: true)
          .bind(resp)
          .join()
          .timeout(timeout);
      return (statusCode: resp.statusCode, body: body);
    } finally {
      client.close(force: true);
    }
  }

  static Future<String?> _findNodeExecutable() async {
    final candidates = <String>[
      'node',
      if (Platform.isWindows) 'node.exe',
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
          final found =
              res.stdout.toString().split(RegExp(r'\r?\n')).first.trim();
          if (found.isNotEmpty) return found;
        }
      } catch (_) {}
    }
    return null;
  }

  /// Persistent Node.js host script for CatVodNode / CatPawOpen `index.js`
  /// Fastify bundles. Injects `globalThis.catServerFactory` bound to `127.0.0.1:0`
  /// (zero port collisions), probes `/config` until ready, and exits cleanly on
  /// parent stdin EOF.
  static const String _kCatPawNodeRunnerScript = r'''
'use strict';
const fs = require('fs');
const http = require('http');

const jsPath = process.argv[2];
const cfgPath = process.argv[3] || '';
const workDir = process.argv[4] || process.cwd();

const capturedServers = [];

function bindEphemeralServer(srv) {
  if (!srv || srv.__cupoWrapped) return srv;
  srv.__cupoWrapped = true;
  const origListen = srv.listen.bind(srv);
  srv.listen = function (...args) {
    const cb = [...args].reverse().find((a) => typeof a === 'function');
    return origListen({ port: 0, host: '127.0.0.1' }, cb);
  };
  capturedServers.push(srv);
  return srv;
}

// Intercept only classic CatPaw hardcoded ports (8888/9988/9977) on direct
// http.Server.listen calls (for mini-engines that bypass catServerFactory),
// leaving auxiliary ports (e.g. danmu_api 9321) untouched.
const CATPAW_DEFAULT_PORTS = new Set([8888, 9988, 9977]);
const origProtoListen = http.Server.prototype.listen;
http.Server.prototype.listen = function (...args) {
  if (!this.__cupoWrapped) {
    let requestedPort = null;
    if (typeof args[0] === 'number') requestedPort = args[0];
    else if (args[0] && typeof args[0] === 'object' && typeof args[0].port === 'number') {
      requestedPort = args[0].port;
    }
    if (requestedPort !== null && CATPAW_DEFAULT_PORTS.has(requestedPort)) {
      const cb = [...args].reverse().find((a) => typeof a === 'function');
      if (!capturedServers.includes(this)) capturedServers.push(this);
      return origProtoListen.call(this, { port: 0, host: '127.0.0.1' }, cb);
    }
  }
  return origProtoListen.apply(this, args);
};

globalThis.catDartServerPort = () => 0;
globalThis.messageToDart = async () => null;
globalThis.catServerFactory = (handler) => bindEphemeralServer(http.createServer(handler));

function probeConfig(port) {
  return new Promise((resolve) => {
    const req = http.request(
      { hostname: '127.0.0.1', port, path: '/config', method: 'GET', timeout: 3000 },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          const body = Buffer.concat(chunks).toString('utf8');
          resolve({ status: res.statusCode || 0, body });
        });
      }
    );
    req.on('error', () => resolve({ status: 0, body: '' }));
    req.on('timeout', () => { req.destroy(); resolve({ status: 0, body: '' }); });
    req.end();
  });
}

async function waitForReady(timeoutMs) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    for (const srv of capturedServers) {
      let addr = null;
      try { addr = srv.address && srv.address(); } catch (_) {}
      if (addr && typeof addr === 'object' && addr.port) {
        const r = await probeConfig(addr.port);
        if (r.status === 200 && r.body && (r.body.includes('"sites"') || r.body.includes('"video"'))) {
          return { port: addr.port, configJson: r.body };
        }
      }
    }
    await new Promise((r) => setTimeout(r, 100));
  }
  return null;
}

function shutdown() {
  for (const s of capturedServers) {
    try { s.close(); } catch (_) {}
  }
  process.exit(0);
}

process.stdin.resume();
process.stdin.on('end', shutdown);
process.stdin.on('close', shutdown);
process.on('SIGTERM', shutdown);
process.on('SIGINT', shutdown);

async function main() {
  fs.mkdirSync(workDir, { recursive: true });
  process.chdir(workDir);

  let cfg = {};
  if (cfgPath && fs.existsSync(cfgPath)) {
    try {
      const loadedCfg = require(cfgPath);
      cfg = loadedCfg && loadedCfg.default ? loadedCfg.default : loadedCfg;
    } catch (_) {}
  }

  const mod = require(jsPath);
  const startFn = (mod && typeof mod.start === 'function')
    ? mod.start
    : (mod && mod.default && typeof mod.default.start === 'function' ? mod.default.start : null);

  if (!startFn) {
    process.stdout.write('__CUPO_CATPAW_ERROR__bundle does not export start()\n');
    process.exit(1);
    return;
  }

  const bootCfg = Object.assign({}, cfg || {}, { root: workDir, cacheRoot: workDir, port: 0 });
  Promise.resolve(startFn(bootCfg)).catch((err) => {
    const msg = err && err.message ? err.message : String(err);
    process.stderr.write('[CatPaw start warning] ' + msg + '\n');
  });

  const ready = await waitForReady(18000);
  if (!ready) {
    process.stdout.write('__CUPO_CATPAW_ERROR__timed out waiting for /config endpoint\n');
    process.exit(1);
    return;
  }

  process.stdout.write('__CUPO_CATPAW_READY__' + JSON.stringify(ready) + '\n');
}

main().catch((err) => {
  const msg = err && err.stack ? String(err.stack) : String(err);
  process.stdout.write('__CUPO_CATPAW_ERROR__' + msg.replace(/\r?\n/g, ' | ') + '\n');
  process.exit(1);
});
''';
}

class _RunningCatPawBundle {
  _RunningCatPawBundle({
    required this.bundleUrl,
    required this.port,
    required this.md5,
    required this.process,
    required this.isAliveGetter,
    this.cachedConfigJson,
  });

  final String bundleUrl;
  final int port;
  final String md5;
  final Process process;
  final bool Function() isAliveGetter;
  String? cachedConfigJson;

  bool get isAlive => isAliveGetter();

  Future<void> stop() async {
    try {
      process.stdin.close();
    } catch (_) {}
    try {
      process.kill();
    } catch (_) {}
  }
}
