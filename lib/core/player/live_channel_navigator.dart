import 'dart:async';

import 'package:flutter/services.dart';

import '../models/live_models.dart';

/// Deterministic TV remote action mapped for fullscreen Live TV playback.
enum LiveRemoteAction {
  zapPrev,
  zapNext,
  openDrawer,
  toggleOsd,
  playPause,
  back,
  ignored,
}

class LiveChannelPosition {
  const LiveChannelPosition({
    required this.groupIndex,
    required this.channelIndex,
    required this.flatIndex,
    required this.totalCount,
    required this.group,
    required this.channel,
  });

  final int groupIndex;
  final int channelIndex;
  final int flatIndex;
  final int totalCount;
  final LiveGroup group;
  final LiveChannel channel;

  /// Concise OSD banner shown when zapping channels via TV remote.
  String get hudLabel {
    final numStr = (flatIndex + 1).toString().padLeft(2, '0');
    return '$numStr · ${channel.name}';
  }
}

/// Pure helper coordinating Live TV channel lookup, wrap-around zapping, and
/// TV remote key routing (ensuring zero conflict when the channel drawer or an
/// OSD control has focus).
abstract final class LiveChannelNavigator {
  static List<LiveChannelPosition> flatten(List<LiveGroup> groups) {
    final flat = <({int gIdx, int cIdx, LiveGroup group, LiveChannel channel})>[];
    for (var g = 0; g < groups.length; g++) {
      final group = groups[g];
      for (var c = 0; c < group.channels.length; c++) {
        flat.add((
          gIdx: g,
          cIdx: c,
          group: group,
          channel: group.channels[c],
        ));
      }
    }
    final total = flat.length;
    return [
      for (var i = 0; i < total; i++)
        LiveChannelPosition(
          groupIndex: flat[i].gIdx,
          channelIndex: flat[i].cIdx,
          flatIndex: i,
          totalCount: total,
          group: flat[i].group,
          channel: flat[i].channel,
        ),
    ];
  }

  /// Resolves the initial channel to auto-play: prefers exact
  /// `(groupName, channelName)` match, then `channelName` match across groups,
  /// and finally falls back to the first available channel.
  static LiveChannelPosition? resolveInitialChannel(
    List<LiveGroup> groups, {
    String preferredGroupName = '',
    String preferredChannelName = '',
  }) {
    final all = flatten(groups);
    if (all.isEmpty) return null;

    final chTarget = preferredChannelName.trim();
    final grpTarget = preferredGroupName.trim();
    if (chTarget.isNotEmpty) {
      if (grpTarget.isNotEmpty) {
        for (final pos in all) {
          if (pos.group.name.trim() == grpTarget &&
              pos.channel.name.trim() == chTarget) {
            return pos;
          }
        }
      }
      for (final pos in all) {
        if (pos.channel.name.trim() == chTarget) {
          return pos;
        }
      }
    }
    return all.first;
  }

  /// Steps by [delta] (`-1` for previous channel, `+1` for next channel) with
  /// wrap-around across all groups.
  static LiveChannelPosition? step(
    List<LiveGroup> groups, {
    required int groupIndex,
    required int channelIndex,
    required int delta,
  }) {
    final all = flatten(groups);
    if (all.isEmpty) return null;

    var curFlat = all.indexWhere(
      (p) => p.groupIndex == groupIndex && p.channelIndex == channelIndex,
    );
    if (curFlat < 0) curFlat = 0;
    final nextFlat = (curFlat + delta) % all.length;
    final safeFlat = nextFlat < 0 ? nextFlat + all.length : nextFlat;
    return all[safeFlat];
  }

  /// Routes a hardware/TV remote key event during Live TV playback.
  static LiveRemoteAction routeLiveKey(
    LogicalKeyboardKey key, {
    required bool drawerOpen,
    required bool focusedOnOsdChild,
  }) {
    if (drawerOpen) return LiveRemoteAction.ignored;

    if (focusedOnOsdChild &&
        (key == LogicalKeyboardKey.arrowLeft ||
            key == LogicalKeyboardKey.arrowRight ||
            key == LogicalKeyboardKey.arrowUp ||
            key == LogicalKeyboardKey.arrowDown ||
            key == LogicalKeyboardKey.select ||
            key == LogicalKeyboardKey.enter)) {
      return LiveRemoteAction.ignored;
    }

    if (key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.channelUp) {
      return LiveRemoteAction.zapPrev;
    }
    if (key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.channelDown) {
      return LiveRemoteAction.zapNext;
    }
    if (key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.arrowLeft) {
      return LiveRemoteAction.openDrawer;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      return LiveRemoteAction.toggleOsd;
    }
    if (key == LogicalKeyboardKey.space ||
        key == LogicalKeyboardKey.mediaPlayPause) {
      return LiveRemoteAction.playPause;
    }
    if (key == LogicalKeyboardKey.escape ||
        key == LogicalKeyboardKey.browserBack) {
      return LiveRemoteAction.back;
    }
    return LiveRemoteAction.ignored;
  }
}

/// 180ms debouncer for rapid TV remote `ArrowUp/Down` & `ChannelUp/Down`
/// channel zapping so the OSD updates immediately on every press while stream
/// `open()` and last-channel persistence only execute once pressing settles.
class LiveZapDebouncer {
  LiveZapDebouncer({
    this.delay = const Duration(milliseconds: 180),
  });

  final Duration delay;
  Timer? _timer;

  bool get isPending => _timer?.isActive ?? false;

  void schedule(void Function() action) {
    _timer?.cancel();
    _timer = Timer(delay, action);
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
  }
}
