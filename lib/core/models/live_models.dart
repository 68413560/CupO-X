/// A single live stream line belonging to a [LiveChannel], preserving its own
/// independent HTTP request headers (`User-Agent`, `Referer`, `#EXTHTTP`, etc.)
/// so multi-line failover never cross-contaminates headers between backup URLs.
class LiveStreamLine {
  const LiveStreamLine({
    required this.url,
    this.headers = const {},
  });

  final String url;
  final Map<String, String> headers;

  LiveStreamLine copyWith({
    String? url,
    Map<String, String>? headers,
  }) {
    return LiveStreamLine(
      url: url ?? this.url,
      headers: headers ?? this.headers,
    );
  }

  Map<String, dynamic> toJson() => {
        'url': url,
        if (headers.isNotEmpty) 'headers': headers,
      };

  factory LiveStreamLine.fromJson(Map<String, dynamic> json) {
    final headers = <String, String>{};
    if (json['headers'] is Map) {
      (json['headers'] as Map).forEach((k, v) {
        headers[k.toString()] = (v ?? '').toString();
      });
    }
    return LiveStreamLine(
      url: (json['url'] ?? '').toString().trim(),
      headers: Map<String, String>.unmodifiable(headers),
    );
  }
}

class LiveChannel {
  const LiveChannel({
    required this.name,
    required this.urls,
    this.lines = const [],
    this.logoUrl = '',
    this.groupName = '',
    this.epgId = '',
    this.headers = const {},
  });

  final String name;
  final List<String> urls;

  /// Optional per-line stream entries with independent headers. When empty
  /// (e.g. legacy constructions passing only [urls] & [headers]),
  /// [resolvedLines] synthesizes entries automatically.
  final List<LiveStreamLine> lines;
  final String logoUrl;
  final String groupName;
  final String epgId;
  final Map<String, String> headers;

  /// Canonical per-line entries (always aligned with [urls]).
  List<LiveStreamLine> get resolvedLines {
    if (lines.isNotEmpty) return lines;
    return [
      for (final u in urls) LiveStreamLine(url: u, headers: headers),
    ];
  }

  /// Returns the exact HTTP headers for backup line [index], preferring
  /// per-line headers over channel-level fallback headers.
  Map<String, String> headersForLine(int index) {
    if (lines.isNotEmpty && index >= 0 && index < lines.length) {
      return lines[index].headers;
    }
    return headers;
  }

  LiveChannel copyWith({
    String? name,
    List<String>? urls,
    List<LiveStreamLine>? lines,
    String? logoUrl,
    String? groupName,
    String? epgId,
    Map<String, String>? headers,
  }) {
    return LiveChannel(
      name: name ?? this.name,
      urls: urls ?? this.urls,
      lines: lines ?? this.lines,
      logoUrl: logoUrl ?? this.logoUrl,
      groupName: groupName ?? this.groupName,
      epgId: epgId ?? this.epgId,
      headers: headers ?? this.headers,
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'urls': urls,
        if (lines.isNotEmpty) 'lines': lines.map((l) => l.toJson()).toList(),
        'logoUrl': logoUrl,
        'groupName': groupName,
        'epgId': epgId,
        'headers': headers,
      };

  factory LiveChannel.fromJson(Map<String, dynamic> json) {
    final urls = <String>[];
    if (json['urls'] is List) {
      for (final u in json['urls'] as List) {
        final s = u.toString().trim();
        if (s.isNotEmpty) urls.add(s);
      }
    }
    final lines = <LiveStreamLine>[];
    if (json['lines'] is List) {
      for (final item in json['lines'] as List) {
        if (item is Map) {
          final parsed = LiveStreamLine.fromJson(
            Map<String, dynamic>.from(item),
          );
          if (parsed.url.isNotEmpty) {
            lines.add(parsed);
          }
        }
      }
    }
    final headers = <String, String>{};
    if (json['headers'] is Map) {
      (json['headers'] as Map).forEach((k, v) {
        headers[k.toString()] = (v ?? '').toString();
      });
    }
    return LiveChannel(
      name: (json['name'] ?? '').toString(),
      urls: urls.isNotEmpty ? urls : lines.map((l) => l.url).toList(),
      lines: lines,
      logoUrl: (json['logoUrl'] ?? '').toString(),
      groupName: (json['groupName'] ?? '').toString(),
      epgId: (json['epgId'] ?? '').toString(),
      headers: headers,
    );
  }
}

class LiveGroup {
  const LiveGroup({
    required this.name,
    this.channels = const [],
  });

  final String name;
  final List<LiveChannel> channels;

  LiveGroup copyWith({
    String? name,
    List<LiveChannel>? channels,
  }) {
    return LiveGroup(
      name: name ?? this.name,
      channels: channels ?? this.channels,
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'channels': channels.map((c) => c.toJson()).toList(),
      };

  factory LiveGroup.fromJson(Map<String, dynamic> json) {
    final channels = <LiveChannel>[];
    if (json['channels'] is List) {
      for (final item in json['channels'] as List) {
        if (item is Map) {
          channels.add(LiveChannel.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return LiveGroup(
      name: (json['name'] ?? '').toString(),
      channels: channels,
    );
  }
}
