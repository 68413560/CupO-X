import 'dart:convert';
import 'dart:io';

import '../models/live_models.dart';
import '../utils/http_client.dart';

/// Live TV playlist engine supporting both `#EXTM3U` and TVBox `#genre#` `.txt`
/// formats, automatically grouping channels and merging duplicate channel names
/// into multi-line failover `urls`.
class LiveEngine {
  LiveEngine({HttpClient? httpClient}) : _http = httpClient ?? HttpClient();

  static final RegExp _extinfAttrRegex = RegExp(r'([\w-]+)="([^"]*)"');
  static final RegExp _genreMarkerRegex = RegExp(r',\s*#genre#\s*$', caseSensitive: false);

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
      final text = await file.readAsString();
      return parse(text);
    }
    if (!trimmed.contains('://')) {
      final file = File(trimmed);
      if (file.existsSync()) {
        final text = await file.readAsString();
        return parse(text);
      }
    }
    final text = await _http.getText(trimmed);
    return parse(text);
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
  /// URI, dropping invalid lines while preserving channel order and metadata.
  static List<LiveGroup> filterValidGroups(List<LiveGroup> groups) {
    final validGroups = <LiveGroup>[];
    for (final group in groups) {
      final validChannels = <LiveChannel>[];
      for (final ch in group.channels) {
        final validUrls = ch.urls.where(isValidStreamUrl).toList();
        if (validUrls.isNotEmpty) {
          validChannels.add(ch.copyWith(urls: validUrls));
        }
      }
      if (validChannels.isNotEmpty) {
        validGroups.add(group.copyWith(channels: validChannels));
      }
    }
    return validGroups;
  }

  /// Parses [rawContent] and filters strictly to valid playable channels.
  ({List<LiveGroup> groups, int channelCount, bool isM3u}) parseValidated(
    String rawContent,
  ) {
    final m3u = isM3uContent(rawContent);
    final groups = filterValidGroups(parse(rawContent));
    final channelCount = groups.fold<int>(0, (sum, g) => sum + g.channels.length);
    return (groups: groups, channelCount: channelCount, isM3u: m3u);
  }

  /// Auto-detects `#EXTM3U` vs `#genre#` `.txt` format and parses into grouped
  /// channels with aggregated backup stream URLs.
  List<LiveGroup> parse(String rawContent) {
    var text = rawContent;
    if (text.startsWith('\uFEFF')) {
      text = text.substring(1);
    }
    final trimmed = text.trim();
    if (trimmed.isEmpty) return const [];

    if (trimmed.startsWith('#EXTM3U') || trimmed.contains('#EXTINF:')) {
      return parseM3u(trimmed);
    }
    return parseGenreTxt(trimmed);
  }

  List<LiveGroup> parseM3u(String content) {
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
        final commaIdx = line.lastIndexOf(',');
        final metaPart = commaIdx >= 0 ? line.substring(8, commaIdx) : line.substring(8);
        final displayName = commaIdx >= 0 ? line.substring(commaIdx + 1).trim() : '';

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
          } else if (k == 'http-referrer') {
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

      // Stream URL line.
      final streamUrl = _cleanStreamUrl(line);
      if (streamUrl.isEmpty) continue;
      final channelName = (pendingName ?? '').trim().isNotEmpty
          ? pendingName!.trim()
          : streamUrl;

      final groupBuilder = groups.putIfAbsent(
        pendingGroup,
        () => _GroupBuilder(pendingGroup),
      );
      groupBuilder.addChannel(
        name: channelName,
        url: streamUrl,
        logoUrl: pendingLogo,
        epgId: pendingEpgId,
        headers: Map<String, String>.from(pendingHeaders),
      );

      pendingName = null;
      pendingLogo = '';
      pendingEpgId = '';
      pendingHeaders = <String, String>{};
    }

    return groups.values.map((b) => b.build()).toList();
  }

  List<LiveGroup> parseGenreTxt(String content) {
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

      // TVBox txt supports multiple backup URLs separated by `#` on the same line.
      for (final candidate in urlPart.split('#')) {
        final cleaned = _cleanStreamUrl(candidate);
        if (cleaned.isNotEmpty) {
          groupBuilder.addChannel(name: channelName, url: cleaned);
        }
      }
    }

    return groups.values
        .map((b) => b.build())
        .where((g) => g.channels.isNotEmpty)
        .toList();
  }

  static String _cleanStreamUrl(String raw) {
    var s = raw.trim();
    if (s.isEmpty) return '';
    // Strip optional TVBox `$label` display suffix on stream URLs.
    final dollarIdx = s.indexOf(r'$');
    if (dollarIdx > 0) {
      s = s.substring(0, dollarIdx).trim();
    }
    return s;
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
    builder.addUrl(url);
    if (builder.logoUrl.isEmpty && logoUrl.isNotEmpty) {
      builder.logoUrl = logoUrl;
    }
    if (builder.epgId.isEmpty && epgId.isNotEmpty) {
      builder.epgId = epgId;
    }
    if (builder.headers.isEmpty && headers.isNotEmpty) {
      builder.headers.addAll(headers);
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
  final List<String> urls = [];
  String logoUrl = '';
  String epgId = '';
  final Map<String, String> headers = {};

  void addUrl(String url) {
    if (url.isNotEmpty && !urls.contains(url)) {
      urls.add(url);
    }
  }

  LiveChannel build() {
    return LiveChannel(
      name: name,
      urls: List<String>.unmodifiable(urls),
      logoUrl: logoUrl,
      groupName: groupName,
      epgId: epgId,
      headers: Map<String, String>.unmodifiable(headers),
    );
  }
}
