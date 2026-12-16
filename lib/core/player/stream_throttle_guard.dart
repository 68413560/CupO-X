import 'dart:collection';

import '../cloud/local_stream_proxy.dart';
import '../models/playback_models.dart';

/// Pure sliding-window state machine that detects sustained account-level
/// bandwidth throttling (including `speed == 0` full stalls and intermittent
/// buffer -> play 1s -> buffer loops) on cloud-drive original streams, and
/// selects the best rate-limit-free transcoded fallback variant.
class AccountThrottleAutoSwitchGuard {
  AccountThrottleAutoSwitchGuard({
    this.windowDuration = const Duration(seconds: 12),
    this.triggerCumulativeDuration = const Duration(seconds: 6),
    this.tickDuration = const Duration(milliseconds: 500),
    this.bufferingSlowThresholdBps = 750 * 1024.0,
    this.activeSlowThresholdBps = 650 * 1024.0,
    this.healthyResetThresholdBps = 1200 * 1024.0,
    this.healthyResetConsecutiveTicks = 3,
  });

  final Duration windowDuration;
  final Duration triggerCumulativeDuration;
  final Duration tickDuration;
  final double bufferingSlowThresholdBps;
  final double activeSlowThresholdBps;
  final double healthyResetThresholdBps;
  final int healthyResetConsecutiveTicks;

  final ListQueue<_ThrottleTickSample> _samples =
      ListQueue<_ThrottleTickSample>();
  int _throttledDurationMs = 0;
  int _consecutiveHealthyTicks = 0;
  int _syntheticClockMs = 0;

  int get accumulatedThrottledMs => _throttledDurationMs;

  void reset() {
    _samples.clear();
    _throttledDurationMs = 0;
    _consecutiveHealthyTicks = 0;
  }

  /// Records one telemetry poll tick and returns `true` once cumulative
  /// throttled/stalled duration inside [windowDuration] reaches
  /// [triggerCumulativeDuration].
  ///
  /// Key guarantees vs naive consecutive counters:
  /// - Total stalls (`isBuffering == true && speedBps == 0`) count toward
  ///   throttling instead of resetting the counter.
  /// - Brief playback blips (buffer 3s -> play 1s -> buffer 3s) do NOT wipe
  ///   out accumulated throttle time; samples naturally expire after
  ///   [windowDuration], or reset after sustained fast delivery (>= 1.2 MB/s).
  bool recordSample({
    required bool isBuffering,
    required double speedBps,
    required int activeWorkers,
    int? timestampMs,
    int? tickDurationMs,
  }) {
    final stepMs = tickDurationMs ?? tickDuration.inMilliseconds;
    final nowMs = timestampMs ?? (_syntheticClockMs += stepMs);

    final isZeroSpeedStall = isBuffering && speedBps <= 0;
    final isSlowBuffering = isBuffering && speedBps < bufferingSlowThresholdBps;
    final isActiveThrottled =
        activeWorkers > 0 && speedBps > 0 && speedBps < activeSlowThresholdBps;
    final isThrottledTick =
        isZeroSpeedStall || isSlowBuffering || isActiveThrottled;

    if (!isBuffering && speedBps >= healthyResetThresholdBps) {
      _consecutiveHealthyTicks++;
      if (_consecutiveHealthyTicks >= healthyResetConsecutiveTicks) {
        reset();
        return false;
      }
    } else {
      _consecutiveHealthyTicks = 0;
    }

    _samples.addLast(
      _ThrottleTickSample(
        timestampMs: nowMs,
        durationMs: stepMs,
        throttled: isThrottledTick,
      ),
    );
    if (isThrottledTick) {
      _throttledDurationMs += stepMs;
    }

    final cutoffMs = nowMs - windowDuration.inMilliseconds;
    while (_samples.isNotEmpty && _samples.first.timestampMs <= cutoffMs) {
      final evicted = _samples.removeFirst();
      if (evicted.throttled) {
        _throttledDurationMs -= evicted.durationMs;
      }
    }
    if (_throttledDurationMs < 0) _throttledDurationMs = 0;

    return _throttledDurationMs >= triggerCumulativeDuration.inMilliseconds;
  }

  /// Returns `true` when [variant] represents a cloud-transcoded / HLS
  /// rate-limit-free stream rather than a rate-limited original file download.
  static bool isTranscodedVariant(StreamVariant variant) {
    if (variant.isTranscoded) return true;
    if (variant.isOriginalDownload) return false;
    if (LocalStreamProxy.isPlaylistUrl(variant.url)) return true;
    final label = variant.label;
    return label.contains('4K 流畅') ||
        label.contains('免限速') ||
        label.contains('流畅') ||
        label.contains('2K') ||
        label.contains('超清') ||
        label.contains('高清') ||
        label.contains('标清') ||
        label.contains('1080') ||
        label.contains('720');
  }

  /// Selects the highest-priority available rate-limit-free transcoded variant
  /// index other than [currentIndex], or `null` if none exists.
  static int? findTranscodedFallbackIndex(
    List<StreamVariant> variants, {
    required int currentIndex,
  }) {
    // 1. Prefer explicitly tagged `isTranscoded` variants in priority order.
    for (var i = 0; i < variants.length; i++) {
      if (i == currentIndex) continue;
      if (variants[i].isTranscoded) return i;
    }
    // 2. Fallback to heuristic detection for legacy / CatVod variants.
    for (var i = currentIndex + 1; i < variants.length; i++) {
      if (isTranscodedVariant(variants[i])) return i;
    }
    return null;
  }

  /// Returns `true` when an mpv/upstream error string indicates HTTP 429/403
  /// rate-limiting or risk-control rejection rather than a container format bug.
  static bool isRateLimitError(String error) {
    final lower = error.toLowerCase();
    return lower.contains('http error 429') ||
        lower.contains('http error 403') ||
        lower.contains('429 too many requests') ||
        lower.contains('403 forbidden') ||
        RegExp(r'\b(429|403)\b').hasMatch(lower);
  }
}

class _ThrottleTickSample {
  const _ThrottleTickSample({
    required this.timestampMs,
    required this.durationMs,
    required this.throttled,
  });

  final int timestampMs;
  final int durationMs;
  final bool throttled;
}
