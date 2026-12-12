import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show compute;

import '../models/live_models.dart';
import '../utils/gbk_decoder.dart';
import '../utils/http_client.dart';

/// Top-level isolate entry for background parsing of large M3U / TXT playlists
/// (pure static call: zero `LiveEngine` / `Dio` allocation in worker isolate).
List<LiveGroup> _parseLivePlaylistIsolate(String rawContent) {
  return LiveEngine.parseStatic(rawContent);
}

({List<LiveGroup> groups, int channelCount, bool isM3u})
    _parseValidatedLiveIsolate(String rawContent) {
  return LiveEngine.parseValidatedStatic(rawContent);
}

/// Live TV playlist engine supporting both `#EXTM3U` and TVBox `#genre#` `.txt`
/// formats, UTF-8 + GBK/GB2312 auto-decoding, per-line independent HTTP headers
/// (including `#EXTVLCOPT`, `#EXTHTTP`, and inline `|User-Agent=...&Referer=...`
/// pipe headers with spaces), and background Isolate parsing for large playlists.
class LiveEngine {
  LiveEngine({HttpClient? httpClient}) : _http = httpClient ?? HttpClient();

  /// Threshold above which playlist parsing is offloaded to a background Isolate
  /// so multi-thousand-channel M3U files never stutter low-end Android TV UI.
  static const int backgroundParseThresholdChars = 200 * 1024;

  static final RegExp _extinfAttrRegex = RegExp(r'([\w-]+)="([^"]*)"');
  static final RegExp _genreMarkerRegex =
      RegExp(r',\s*#genre#\s*$', caseSensitive: false);

  static const Set<String> _validStreamSchemes = {
    'http',
    'https',
    'rtmp',
    'rtmps',
    'rtsp',
    'rtsps',
    'udp',
    'rtp',
    'mms',
    'mmsh',
    'igmp',
    'hls',
    'file',
  };

  final HttpClient _http;

  Future<List<LiveGroup>> fetchFromUrl(String url) async {
    final trimmed = url.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('直播源地址不能为空');
    }
    if (trimmed.startsWith('file://')) {
      final file = File(Uri.parse(trimmed).toFilePath());
      if (!file.existsSync()) {
        throw FileSystemException('本地直播源文件不存在', file.path);
      }
      final bytes = await file.readAsBytes();
      final text = CupoTextDecoder.decodeBytes(bytes);
      return parseAsync(text);
    }
    if (!trimmed.contains('://')) {
      final file = File(trimmed);
      if (file.existsSync()) {
        final bytes = await file.readAsBytes();
        final text = CupoTextDecoder.decodeBytes(bytes);
        return parseAsync(text);
      }
    }
    final text = await _http.getTextSmartEncoding(trimmed);
    return parseAsync(text);
  }

  /// Parses [rawContent] off the UI thread when larger than
  /// [backgroundParseThresholdChars] (~200 KB).
  Future<List<LiveGroup>> parseAsync(String rawContent) async {
    if (rawContent.length > backgroundParseThresholdChars) {
      return compute(_parseLivePlaylistIsolate, rawContent);
    }
    return parse(rawContent);
  }

  /// Parses and validates [rawContent] off the UI thread when larger than
  /// [backgroundParseThresholdChars] (~200 KB).
  Future<({List<LiveGroup> groups, int channelCount, bool isM3u})>
      parseValidatedAsync(String rawContent) async {
    if (rawContent.length > backgroundParseThresholdChars) {
      return compute(_parseValidatedLiveIsolate, rawContent);
    }
    return parseValidated(rawContent);
  }

  /// Returns `true` when [rawContent] uses `#EXTM3U` / `#EXTINF:` format.
  static bool isM3uContent(String rawContent) {
    var text = rawContent;
    if (text.startsWith('\uFEFF')) {
      text = text.substring(1);
    }
    final trimmed = text.trim();
    return trimmed.startsWith('#EXTM3U') || trimmed.contains('#EXTINF:');
  }

  /// Validates that [rawUrl] is a plausible playable stream URI (preventing
  /// arbitrary comma-separated prose from passing as TVBox TXT channels).
  static bool isValidStreamUrl(String rawUrl) {
    final s = rawUrl.trim();
    if (s.isEmpty || s.contains(RegExp(r'\s'))) return false;
    final uri = Uri.tryParse(s);
    if (uri == null || !uri.hasScheme) return false;
    final scheme = uri.scheme.toLowerCase();
    if (!_validStreamSchemes.contains(scheme)) return false;
    if (scheme == 'file') {
      return uri.path.trim().isNotEmpty;
    }
    return uri.host.trim().isNotEmpty || uri.authority.trim().isNotEmpty;
  }

  /// Filters [groups] down to channels that contain at least one valid stream
  /// URI, preserving per-line independent headers and channel metadata.
  static List<LiveGroup> filterValidGroups(List<LiveGroup> groups) {
    final validGroups = <LiveGroup>[];
    for (final group in groups) {
      final validChannels = <LiveChannel>[];
      for (final ch in group.channels) {
        final validLines = <LiveStreamLine>[];
        for (final line in ch.resolvedLines) {
          if (isValidStreamUrl(line.url)) {
            validLines.add(line);
          }
        }
        if (validLines.isNotEmpty) {
          final firstHeaders = validLines
              .firstWhere(
                (l) => l.headers.isNotEmpty,
                orElse: () => validLines.first,
              )
              .headers;
          validChannels.add(
            ch.copyWith(
              urls: List<String>.unmodifiable(
                validLines.map((l) => l.url).toList(),
              ),
              lines: List<LiveStreamLine>.unmodifiable(validLines),
              headers: Map<String, String>.unmodifiable(firstHeaders),
            ),
          );
        }
      }
      if (validChannels.isNotEmpty) {
        validGroups.add(group.copyWith(channels: validChannels));
      }
    }
    return validGroups;
  }

  /// Parses [rawContent] and filters strictly to valid playable channels
  /// without instantiating an HTTP client (safe for `compute()` isolates).
  static ({List<LiveGroup> groups, int channelCount, bool isM3u})
      parseValidatedStatic(String rawContent) {
    final m3u = isM3uContent(rawContent);
    final groups = filterValidGroups(parseStatic(rawContent));
    final channelCount =
        groups.fold<int>(0, (sum, g) => sum + g.channels.length);
    return (groups: groups, channelCount: channelCount, isM3u: m3u);
  }

  /// Parses [rawContent] and filters strictly to valid playable channels.
  ({List<LiveGroup> groups, int channelCount, bool isM3u}) parseValidated(
    String rawContent,
  ) =>
      parseValidatedStatic(rawContent);

  /// Pure static playlist parser (auto-detects `#EXTM3U` vs `#genre#` `.txt`)
  /// with zero `Dio`/`HttpClient` allocation.
  static List<LiveGroup> parseStatic(String rawContent) {
    var text = rawContent;
    if (text.startsWith('\uFEFF')) {
      text = text.substring(1);
    }
    final trimmed = text.trim();
    if (trimmed.isEmpty) return const [];

    if (trimmed.startsWith('#EXTM3U') || trimmed.contains('#EXTINF:')) {
      return parseM3uStatic(trimmed);
    }
    return parseGenreTxtStatic(trimmed);
  }

  /// Auto-detects `#EXTM3U` vs `#genre#` `.txt` format and parses into grouped
  /// channels with aggregated backup stream URLs and per-line headers.
  List<LiveGroup> parse(String rawContent) => parseStatic(rawContent);

  /// Splits `#EXTINF:` body into `(metaPart, displayName)` at the first comma
  /// OUTSIDE double-quoted attribute values so channel names containing commas
  /// (e.g. `CCTV-1 综合,高清`) are preserved intact.
  static ({String metaPart, String displayName}) _splitExtinfMetaAndName(
    String body,
  ) {
    var inQuotes = false;
    for (var i = 0; i < body.length; i++) {
      final ch = body[i];
      if (ch == '"') {
        inQuotes = !inQuotes;
      } else if (ch == ',' && !inQuotes) {
        return (
          metaPart: body.substring(0, i),
          displayName: body.substring(i + 1).trim(),
        );
      }
    }
    return (metaPart: body, displayName: '');
  }

  List<LiveGroup> parseM3u(String content) => parseM3uStatic(content);

  static List<LiveGroup> parseM3uStatic(String content) {
    final groups = <String, _GroupBuilder>{};
    final lines = const LineSplitter().convert(content);

    String? pendingName;
    String pendingGroup = '默认分组';
    String pendingLogo = '';
    String pendingEpgId = '';
    var pendingHeaders = <String, String>{};

    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;

      if (line.startsWith('#EXTM3U')) continue;

      if (line.startsWith('#EXTINF:')) {
        final split = _splitExtinfMetaAndName(line.substring(8));
        final metaPart = split.metaPart;
        final displayName = split.displayName;

        final attrs = <String, String>{};
        for (final m in _extinfAttrRegex.allMatches(metaPart)) {
          attrs[(m.group(1) ?? '').toLowerCase()] = (m.group(2) ?? '').trim();
        }

        pendingName = displayName.isNotEmpty
            ? displayName
            : (attrs['tvg-name'] ?? '未知频道');
        pendingGroup = (attrs['group-title'] ?? '').isNotEmpty
            ? attrs['group-title']!
            : '默认分组';
        pendingLogo = attrs['tvg-logo'] ?? '';
        pendingEpgId = attrs['tvg-id'] ?? '';
        pendingHeaders = <String, String>{};
        continue;
      }

      if (line.startsWith('#EXTVLCOPT:')) {
        final opt = line.substring('#EXTVLCOPT:'.length).trim();
        final eq = opt.indexOf('=');
        if (eq > 0) {
          final k = opt.substring(0, eq).trim().toLowerCase();
          final v = opt.substring(eq + 1).trim();
          if (k == 'http-user-agent') {
            pendingHeaders['User-Agent'] = v;
          } else if (k == 'http-referrer' || k == 'http-referer') {
            pendingHeaders['Referer'] = v;
          }
        }
        continue;
      }

      if (line.startsWith('#EXTHTTP:')) {
        try {
          final parsed = jsonDecode(line.substring('#EXTHTTP:'.length).trim());
          if (parsed is Map) {
            parsed.forEach((k, v) {
              pendingHeaders[k.toString()] = (v ?? '').toString();
            });
          }
        } catch (_) {
          // Ignore malformed EXTHTTP.
        }
        continue;
      }

      if (line.startsWith('#')) continue;

      // Stream URL line (supports optional inline `|User-Agent=...&Referer=...`).
      final extracted = _extractStreamUrlAndHeaders(line);
      if (extracted.url.isEmpty) continue;
      final mergedHeaders = <String, String>{
        ...pendingHeaders,
        ...extracted.headers,
      };
      final channelName = (pendingName ?? '').trim().isNotEmpty
          ? pendingName!.trim()
          : extracted.url;

      final groupBuilder = groups.putIfAbsent(
        pendingGroup,
        () => _GroupBuilder(pendingGroup),
      );
      groupBuilder.addChannel(
        name: channelName,
        url: extracted.url,
        logoUrl: pendingLogo,
        epgId: pendingEpgId,
        headers: mergedHeaders,
      );

      pendingName = null;
      pendingLogo = '';
      pendingEpgId = '';
      pendingHeaders = <String, String>{};
    }

    return groups.values.map((b) => b.build()).toList();
  }

  List<LiveGroup> parseGenreTxt(String content) => parseGenreTxtStatic(content);

  static List<LiveGroup> parseGenreTxtStatic(String content) {
    final groups = <String, _GroupBuilder>{};
    final lines = const LineSplitter().convert(content);
    var currentGroup = '默认分组';

    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.isEmpty || line.startsWith('#') || line.startsWith('//')) {
        continue;
      }

      if (_genreMarkerRegex.hasMatch(line)) {
        final name = line.replaceFirst(_genreMarkerRegex, '').trim();
        if (name.isNotEmpty) {
          currentGroup = name;
          groups.putIfAbsent(currentGroup, () => _GroupBuilder(currentGroup));
        }
        continue;
      }

      final commaIdx = line.indexOf(',');
      if (commaIdx <= 0) continue;

      final channelName = line.substring(0, commaIdx).trim();
      final urlPart = line.substring(commaIdx + 1).trim();
      if (channelName.isEmpty || urlPart.isEmpty) continue;

      final groupBuilder = groups.putIfAbsent(
        currentGroup,
        () => _GroupBuilder(currentGroup),
      );

      // TVBox txt supports multiple backup URLs separated by `#` on the same line,
      // and optional inline Kodi/TVBox pipe headers `url|User-Agent=...&Referer=...`.
      for (final candidate in urlPart.split('#')) {
        final extracted = _extractStreamUrlAndHeaders(candidate);
        if (extracted.url.isNotEmpty) {
          groupBuilder.addChannel(
            name: channelName,
            url: extracted.url,
            headers: extracted.headers,
          );
        }
      }
    }

    return groups.values
        .map((b) => b.build())
        .where((g) => g.channels.isNotEmpty)
        .toList();
  }

  /// Splits optional Kodi/TVBox inline pipe headers (`url|User-Agent=Mozilla/5.0 ...&Referer=...`)
  /// and strips optional TVBox `$label` suffix cleanly.
  static ({String url, Map<String, String> headers})
      _extractStreamUrlAndHeaders(String raw) {
    var s = raw.trim();
    if (s.isEmpty) return (url: '', headers: const {});

    final headers = <String, String>{};
    final pipeIdx = s.indexOf('|');
    if (pipeIdx > 0) {
      final headerSpec = s.substring(pipeIdx + 1).trim();
      s = s.substring(0, pipeIdx).trim();
      if (headerSpec.isNotEmpty) {
        // Strip trailing TVBox `$label` if appended after pipe headers.
        final dollarAfterPipe = headerSpec.indexOf(r'$');
        final cleanSpec = dollarAfterPipe > 0
            ? headerSpec.substring(0, dollarAfterPipe).trim()
            : headerSpec;
        for (final part in cleanSpec.split('&')) {
          final eq = part.indexOf('=');
          if (eq <= 0) continue;
          final rawKey = part.substring(0, eq).trim();
          var rawVal = part.substring(eq + 1).trim();
          if (rawKey.isEmpty || rawVal.isEmpty) continue;
          try {
            if (rawVal.contains('%')) {
              rawVal = Uri.decodeComponent(rawVal);
            }
          } catch (_) {
            // Keep raw value if not valid percent-encoding.
          }
          final canonicalKey = _canonicalHeaderKey(rawKey);
          headers[canonicalKey] = rawVal;
        }
      }
    }

    // Strip optional TVBox `$label` display suffix on stream URLs.
    final dollarIdx = s.indexOf(r'$');
    if (dollarIdx > 0) {
      s = s.substring(0, dollarIdx).trim();
    }
    return (url: s, headers: headers);
  }

  static String _canonicalHeaderKey(String rawKey) {
    switch (rawKey.trim().toLowerCase()) {
      case 'user-agent':
      case 'http-user-agent':
      case 'ua':
        return 'User-Agent';
      case 'referer':
      case 'referrer':
      case 'http-referrer':
      case 'http-referer':
        return 'Referer';
      case 'origin':
        return 'Origin';
      case 'cookie':
        return 'Cookie';
      default:
        return rawKey.trim();
    }
  }
}

class _GroupBuilder {
  _GroupBuilder(this.name);

  final String name;
  final Map<String, _ChannelBuilder> _channels = {};

  void addChannel({
    required String name,
    required String url,
    String logoUrl = '',
    String epgId = '',
    Map<String, String> headers = const {},
  }) {
    final builder = _channels.putIfAbsent(
      name,
      () => _ChannelBuilder(name: name, groupName: this.name),
    );
    builder.addLine(url, headers: headers);
    if (builder.logoUrl.isEmpty && logoUrl.isNotEmpty) {
      builder.logoUrl = logoUrl;
    }
    if (builder.epgId.isEmpty && epgId.isNotEmpty) {
      builder.epgId = epgId;
    }
  }

  LiveGroup build() {
    return LiveGroup(
      name: name,
      channels: _channels.values.map((c) => c.build()).toList(),
    );
  }
}

class _ChannelBuilder {
  _ChannelBuilder({required this.name, required this.groupName});

  final String name;
  final String groupName;
  final List<LiveStreamLine> _lines = [];
  String logoUrl = '';
  String epgId = '';

  void addLine(String url, {Map<String, String> headers = const {}}) {
    if (url.isEmpty) return;
    final cleanHeaders = Map<String, String>.unmodifiable(
      Map<String, String>.from(headers),
    );
    final existingIdx = _lines.indexWhere((l) => l.url == url);
    if (existingIdx >= 0) {
      // If the same URL appeared earlier without headers, enrich it.
      if (_lines[existingIdx].headers.isEmpty && cleanHeaders.isNotEmpty) {
        _lines[existingIdx] = LiveStreamLine(url: url, headers: cleanHeaders);
      }
      return;
    }
    _lines.add(LiveStreamLine(url: url, headers: cleanHeaders));
  }

  LiveChannel build() {
    final firstHeaders = _lines
        .firstWhere(
          (l) => l.headers.isNotEmpty,
          orElse: () => const LiveStreamLine(url: ''),
        )
        .headers;
    return LiveChannel(
      name: name,
      urls: List<String>.unmodifiable(_lines.map((l) => l.url).toList()),
      lines: List<LiveStreamLine>.unmodifiable(_lines),
      logoUrl: logoUrl,
      groupName: groupName,
      epgId: epgId,
      headers: Map<String, String>.unmodifiable(firstHeaders),
    );
  }
}
