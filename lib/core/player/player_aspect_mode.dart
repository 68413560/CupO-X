import 'package:material_ui/material_ui.dart';
import 'package:media_kit_video/media_kit_video.dart';

/// Canonical player aspect ratio & scaling preset shared across libmpv
/// (`media_kit`), Apple native EDR (`AVPlayerLayer`), Flutter `Video`, and
/// `SettingsPage`.
class PlayerAspectSpec {
  const PlayerAspectSpec({
    required this.id,
    required this.label,
    required this.shortLabel,
    required this.fit,
    required this.aspectRatio,
    required this.mpvAspectOverride,
    required this.mpvKeepAspect,
    required this.mpvPanscan,
    required this.appleVideoGravity,
  });

  final String id;
  final String label;
  final String shortLabel;
  final BoxFit fit;
  final double? aspectRatio;
  final String mpvAspectOverride;
  final String mpvKeepAspect;
  final String mpvPanscan;
  final String appleVideoGravity;

  static const PlayerAspectSpec fitOriginal = PlayerAspectSpec(
    id: 'fit',
    label: '自适应 (原始比例)',
    shortLabel: '自适应',
    fit: BoxFit.contain,
    aspectRatio: null,
    mpvAspectOverride: '-1',
    mpvKeepAspect: 'yes',
    mpvPanscan: '0',
    appleVideoGravity: 'fit',
  );

  static const PlayerAspectSpec coverFullscreen = PlayerAspectSpec(
    id: 'cover',
    label: '铺满全屏',
    shortLabel: '铺满',
    fit: BoxFit.cover,
    aspectRatio: null,
    mpvAspectOverride: '-1',
    mpvKeepAspect: 'yes',
    mpvPanscan: '0',
    appleVideoGravity: 'cover',
  );

  static const PlayerAspectSpec stretchFullscreen = PlayerAspectSpec(
    id: 'fill',
    label: '拉伸全屏',
    shortLabel: '拉伸',
    fit: BoxFit.fill,
    aspectRatio: null,
    mpvAspectOverride: '-1',
    mpvKeepAspect: 'no',
    mpvPanscan: '0',
    appleVideoGravity: 'fill',
  );

  static const PlayerAspectSpec ratio16x9 = PlayerAspectSpec(
    id: '16:9',
    label: '16:9',
    shortLabel: '16:9',
    fit: BoxFit.contain,
    aspectRatio: 16 / 9,
    mpvAspectOverride: '16:9',
    mpvKeepAspect: 'yes',
    mpvPanscan: '0',
    appleVideoGravity: 'fill',
  );

  static const PlayerAspectSpec ratio4x3 = PlayerAspectSpec(
    id: '4:3',
    label: '4:3',
    shortLabel: '4:3',
    fit: BoxFit.contain,
    aspectRatio: 4 / 3,
    mpvAspectOverride: '4:3',
    mpvKeepAspect: 'yes',
    mpvPanscan: '0',
    appleVideoGravity: 'fill',
  );

  static const List<PlayerAspectSpec> cycleOrder = [
    fitOriginal,
    coverFullscreen,
    stretchFullscreen,
    ratio16x9,
    ratio4x3,
  ];

  static PlayerAspectSpec fromId(String id) {
    final normalized = id.trim();
    for (final spec in cycleOrder) {
      if (spec.id == normalized) return spec;
    }
    return fitOriginal;
  }

  static PlayerAspectSpec nextOf(String currentId) {
    final idx = cycleOrder.indexWhere((s) => s.id == currentId.trim());
    if (idx < 0) return cycleOrder.first;
    return cycleOrder[(idx + 1) % cycleOrder.length];
  }

  /// Constructs a fresh [VideoViewParameters] directly without calling
  /// `VideoViewParameters.copyWith(...)`.
  ///
  /// Root cause workaround: `media_kit_video`'s `VideoViewParameters.copyWith`
  /// implements `aspectRatio: aspectRatio ?? this.aspectRatio`, so passing
  /// `aspectRatio: null` when cycling back to `fit` (`自适应`) fails to clear
  /// a previous `16:9` / `4:3` override. Rebuilding [VideoViewParameters]
  /// explicitly resets `aspectRatio` to `null` and `fit` to [spec.fit].
  static VideoViewParameters buildVideoViewParameters(
    VideoViewParameters current,
    PlayerAspectSpec spec,
  ) {
    return VideoViewParameters(
      width: current.width,
      height: current.height,
      fit: spec.fit,
      fill: current.fill,
      alignment: current.alignment,
      aspectRatio: spec.aspectRatio,
      filterQuality: current.filterQuality,
      controls: current.controls,
      subtitleViewConfiguration: current.subtitleViewConfiguration,
      focusNode: current.focusNode,
    );
  }

  /// Applies [spec]'s underlying libmpv properties cleanly, resetting
  /// `video-aspect-override`, `keepaspect`, and `panscan` when returning to
  /// original aspect ratio.
  static Future<void> applyToMpv(
    Future<void> Function(String key, String value) setProperty,
    PlayerAspectSpec spec,
  ) async {
    final props = <String, String>{
      'video-aspect-override': spec.mpvAspectOverride,
      'keepaspect': spec.mpvKeepAspect,
      'panscan': spec.mpvPanscan,
    };
    for (final entry in props.entries) {
      try {
        await setProperty(entry.key, entry.value);
      } catch (_) {
        // Ignore unsupported mpv properties in headless/platform environments.
      }
    }
  }
}
