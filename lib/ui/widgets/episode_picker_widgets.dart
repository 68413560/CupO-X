import 'package:material_ui/material_ui.dart';

import '../../core/models/vod_item.dart';
import '../theme/cupo_theme.dart';
import 'tv_focusable.dart';

/// Shared episode full-title utilities for both [PlayerPage] episode drawer and
/// [DetailPage] episode selector grid across all 5 platforms
/// (macOS / Windows / iOS / Android Phone & Tablet / Android TV).
abstract final class EpisodePickerHelper {
  /// Character-count threshold beyond which episode grids switch to wider
  /// 2–3 column adaptive tiles with `maxLines: 2` so long variety-show / cloud
  /// filenames (e.g. `2026.10.29_第3期（下）加更版_4K`) stay readable at a glance.
  static const int longTitleCharThreshold = 10;

  /// Returns the fullest human-readable episode title available.
  static String fullTitle(PlayEpisode ep) {
    final pan = ep.panFileName.trim();
    final name = ep.name.trim();
    if (pan.isNotEmpty) return pan;
    return name;
  }

  /// Returns the primary display label inside an episode tile when no custom
  /// purifier is applied.
  static String tileLabel(PlayEpisode ep) {
    final name = ep.name.trim();
    if (name.isNotEmpty) return name;
    return ep.panFileName.trim();
  }

  /// Returns `true` if any episode label in [labels] exceeds
  /// [longTitleCharThreshold] characters.
  static bool hasLongTitles(Iterable<String> labels) {
    return labels.any((l) => l.trim().length > longTitleCharThreshold);
  }

  /// Computes a responsive grid delegate for episode pickers:
  /// - When [hasLongTitles] is `true`:
  ///   * Narrow portrait phones (`360×640`, `390×844`) & landscape phones
  ///     (`812×375`) use **2 wide columns** with generous 2-line tile height.
  ///   * Tablets, desktops, and TVs (`960×540`, `1280×720`, `1280×800`) use
  ///     **3 wide columns** with 2-line tile height.
  /// - When [hasLongTitles] is `false`:
  ///   * Keeps compact multi-column tiles so short names (`第01集`) never waste space.
  static SliverGridDelegate buildGridDelegate({
    required BuildContext context,
    required bool hasLongTitles,
    double shortMaxCrossAxisExtent = 150,
  }) {
    if (!hasLongTitles) {
      return SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: shortMaxCrossAxisExtent,
        mainAxisSpacing: 10,
        crossAxisSpacing: 10,
        mainAxisExtent: 46,
      );
    }
    final screen = MediaQuery.sizeOf(context);
    final isPhoneViewport = screen.width < 600 || screen.height < 450;
    final crossAxisCount = isPhoneViewport ? 2 : 3;
    return SliverGridDelegateWithFixedCrossAxisCount(
      crossAxisCount: crossAxisCount,
      mainAxisSpacing: 10,
      crossAxisSpacing: 10,
      mainAxisExtent: 60,
    );
  }
}

/// High-contrast dark frosted-glass tooltip showing the complete episode title
/// on desktop mouse hover (`180ms`) or touch long-press (programmatically
/// triggered without firing `onTap` episode switch).
class EpisodeFullTitleTooltip extends StatelessWidget {
  const EpisodeFullTitleTooltip({
    super.key,
    required this.message,
    required this.child,
    this.tooltipKey,
  });

  final String message;
  final Widget child;
  final GlobalKey<TooltipState>? tooltipKey;

  @override
  Widget build(BuildContext context) {
    final trimmed = message.trim();
    if (trimmed.isEmpty) return child;
    return Tooltip(
      key: tooltipKey,
      message: trimmed,
      triggerMode: TooltipTriggerMode.longPress,
      waitDuration: const Duration(milliseconds: 180),
      showDuration: const Duration(seconds: 4),
      preferBelow: false,
      verticalOffset: 14,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      margin: const EdgeInsets.symmetric(horizontal: 20),
      decoration: BoxDecoration(
        color: const Color(0xEB141822),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: Colors.white.withValues(alpha: 0.22),
          width: 1,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.48),
            blurRadius: 16,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      textStyle: const TextStyle(
        color: Colors.white,
        fontSize: 12.5,
        height: 1.35,
        fontWeight: FontWeight.w500,
      ),
      child: child,
    );
  }
}

/// Wrapper combining [EpisodeFullTitleTooltip] and [CupoFocusableBox] so that:
/// - Desktop hover updates preview + opens dark frosted tooltip (`180ms`);
/// - TV D-Pad focus updates preview + renders crisp high-contrast focus frame;
/// - Touch long-press programmatically opens the tooltip AND updates the top
///   preview bar WITHOUT triggering [onTap] episode playback.
class EpisodeInteractiveTile extends StatefulWidget {
  const EpisodeInteractiveTile({
    super.key,
    required this.fullTitle,
    required this.onTap,
    required this.builder,
    this.onHoverChange,
    this.onFocusChange,
    this.onLongPressPreview,
    this.autofocus = false,
  });

  final String fullTitle;
  final VoidCallback onTap;
  final Widget Function(BuildContext context, bool focused, bool hovered)
      builder;
  final ValueChanged<bool>? onHoverChange;
  final ValueChanged<bool>? onFocusChange;
  final VoidCallback? onLongPressPreview;
  final bool autofocus;

  @override
  State<EpisodeInteractiveTile> createState() => _EpisodeInteractiveTileState();
}

class _EpisodeInteractiveTileState extends State<EpisodeInteractiveTile> {
  final GlobalKey<TooltipState> _tooltipKey = GlobalKey<TooltipState>();

  void _handleLongPress() {
    widget.onLongPressPreview?.call();
    _tooltipKey.currentState?.ensureTooltipVisible();
  }

  @override
  Widget build(BuildContext context) {
    return EpisodeFullTitleTooltip(
      tooltipKey: _tooltipKey,
      message: widget.fullTitle,
      child: CupoFocusableBox(
        autofocus: widget.autofocus,
        onTap: widget.onTap,
        onLongPress: _handleLongPress,
        onHoverChange: widget.onHoverChange,
        onFocusChange: widget.onFocusChange,
        builder: widget.builder,
      ),
    );
  }
}

/// Sleek live full-title preview strip rendered above episode grids so desktop
/// hover, TV D-Pad focus, touch long-press, and the currently playing episode
/// all display their complete title cleanly (capped at 2 lines so compact
/// viewports like `960×540` TV or `812×375` landscape phone never overflow).
class EpisodeFullTitlePreviewBar extends StatelessWidget {
  const EpisodeFullTitlePreviewBar({
    super.key,
    required this.title,
  });

  final String title;

  @override
  Widget build(BuildContext context) {
    final trimmed = title.trim();
    if (trimmed.isEmpty) return const SizedBox.shrink();
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: const Color(0xCC181C26),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: Colors.white.withValues(alpha: 0.12),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.only(top: 1.5),
            child: Icon(
              Icons.subtitles_outlined,
              size: 15,
              color: CupoColors.red,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '当前预览：$trimmed',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              softWrap: true,
              style: const TextStyle(
                color: CupoColors.textPrimary,
                fontSize: 12.5,
                height: 1.3,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Interactive episode picker sheet used inside [PlayerPage].
/// Covers all 5 platforms with:
/// 1. Dark frosted-glass hover (`180ms`) & touch long-press [EpisodeFullTitleTooltip]
/// 2. Live top [EpisodeFullTitlePreviewBar] tracking hover, TV D-Pad focus,
///    touch long-press, and active playing episode (max 2 lines)
/// 3. Responsive 2–3 column wide adaptive grid + `maxLines: 2` for long titles
/// 4. Strict iOS/mobile `SafeArea` & compact-viewport zero-overflow layout
class PlayerEpisodeSheet extends StatefulWidget {
  const PlayerEpisodeSheet({
    super.key,
    required this.source,
    required this.currentEpisodeIndex,
    required this.onSelectEpisode,
    this.scrollController,
  });

  final PlaySource source;
  final int currentEpisodeIndex;
  final ValueChanged<int> onSelectEpisode;
  final ScrollController? scrollController;

  @override
  State<PlayerEpisodeSheet> createState() => _PlayerEpisodeSheetState();
}

class _PlayerEpisodeSheetState extends State<PlayerEpisodeSheet> {
  late final ValueNotifier<int> _previewIndexNotifier;
  int? _hoveredIndex;
  int? _focusedIndex;
  int? _longPressedIndex;

  int get _safeCurrentIndex {
    final len = widget.source.episodes.length;
    if (len == 0) return 0;
    return widget.currentEpisodeIndex.clamp(0, len - 1);
  }

  @override
  void initState() {
    super.initState();
    _previewIndexNotifier = ValueNotifier<int>(_safeCurrentIndex);
  }

  @override
  void didUpdateWidget(covariant PlayerEpisodeSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source ||
        oldWidget.currentEpisodeIndex != widget.currentEpisodeIndex) {
      _hoveredIndex = null;
      _focusedIndex = null;
      _longPressedIndex = null;
      _syncPreviewIndex();
    }
  }

  @override
  void dispose() {
    _previewIndexNotifier.dispose();
    super.dispose();
  }

  void _syncPreviewIndex() {
    final len = widget.source.episodes.length;
    if (len == 0) return;
    final target = (_hoveredIndex ??
            _longPressedIndex ??
            _focusedIndex ??
            _safeCurrentIndex)
        .clamp(0, len - 1);
    if (_previewIndexNotifier.value != target) {
      _previewIndexNotifier.value = target;
    }
  }

  @override
  Widget build(BuildContext context) {
    final episodes = widget.source.episodes;
    final labels = [for (final ep in episodes) EpisodePickerHelper.tileLabel(ep)];
    final hasLongTitles = EpisodePickerHelper.hasLongTitles(labels);
    final isCompactHeight = MediaQuery.sizeOf(context).height < 450;

    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          16,
          isCompactHeight ? 10 : 14,
          16,
          isCompactHeight ? 10 : 16,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '选集 · ${widget.source.name}（共 ${episodes.length} 集）',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: CupoColors.textPrimary,
                fontSize: 15.5,
                fontWeight: FontWeight.w700,
              ),
            ),
            if (episodes.isNotEmpty) ...[
              SizedBox(height: isCompactHeight ? 6 : 10),
              ValueListenableBuilder<int>(
                valueListenable: _previewIndexNotifier,
                builder: (_, previewIdx, _) {
                  final safeIdx = previewIdx.clamp(0, episodes.length - 1);
                  return EpisodeFullTitlePreviewBar(
                    key: const ValueKey('player_episode_preview_bar'),
                    title: EpisodePickerHelper.fullTitle(episodes[safeIdx]),
                  );
                },
              ),
            ],
            SizedBox(height: isCompactHeight ? 8 : 12),
            Expanded(
              child: GridView.builder(
                controller: widget.scrollController,
                gridDelegate: EpisodePickerHelper.buildGridDelegate(
                  context: context,
                  hasLongTitles: hasLongTitles,
                  shortMaxCrossAxisExtent: 150,
                ),
                itemCount: episodes.length,
                itemBuilder: (_, idx) {
                  final ep = episodes[idx];
                  final selected = idx == widget.currentEpisodeIndex;
                  final fullTitle = EpisodePickerHelper.fullTitle(ep);
                  final displayLabel = labels[idx];

                  return EpisodeInteractiveTile(
                    key: ValueKey('player_episode_tile_$idx'),
                    fullTitle: fullTitle,
                    autofocus: selected,
                    onHoverChange: (hovered) {
                      if (hovered) {
                        _hoveredIndex = idx;
                        _longPressedIndex = null;
                      } else if (_hoveredIndex == idx) {
                        _hoveredIndex = null;
                      }
                      _syncPreviewIndex();
                    },
                    onFocusChange: (focused) {
                      if (focused) {
                        _focusedIndex = idx;
                        _longPressedIndex = null;
                      } else if (_focusedIndex == idx) {
                        _focusedIndex = null;
                      }
                      _syncPreviewIndex();
                    },
                    onLongPressPreview: () {
                      _longPressedIndex = idx;
                      _syncPreviewIndex();
                    },
                    onTap: () => widget.onSelectEpisode(idx),
                    builder: (_, focused, hovered) => AnimatedContainer(
                      duration: const Duration(milliseconds: 140),
                      alignment: hasLongTitles
                          ? Alignment.centerLeft
                          : Alignment.center,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 11,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: selected
                            ? CupoColors.red
                            : (focused || hovered
                                ? CupoColors.surfaceElevated
                                : const Color(0xFF1A1E29)),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: focused
                              ? Colors.white
                              : (selected
                                  ? CupoColors.red
                                  : (hovered
                                      ? Colors.white.withValues(alpha: 0.35)
                                      : CupoColors.hairline)),
                          width: focused ? 2.0 : 1.0,
                        ),
                        boxShadow: focused
                            ? [
                                BoxShadow(
                                  color: Colors.white.withValues(alpha: 0.18),
                                  blurRadius: 10,
                                ),
                              ]
                            : const [],
                      ),
                      child: Text(
                        displayLabel,
                        maxLines: hasLongTitles ? 2 : 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign:
                            hasLongTitles ? TextAlign.left : TextAlign.center,
                        style: TextStyle(
                          color: selected || focused
                              ? Colors.white
                              : CupoColors.textPrimary,
                          fontSize: 12.5,
                          height: 1.25,
                          fontWeight: selected || focused
                              ? FontWeight.w700
                              : FontWeight.w500,
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
