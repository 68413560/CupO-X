/// Pure classifier and playback-advance self-heal tracker for `media_kit`
/// (`libmpv`) `stream.error` logs.
///
/// `media_kit` forwards every `MPV_LOG_LEVEL_ERROR` message from `libmpv` /
/// FFmpeg directly into `Player.stream.error`. During `hwdec=auto-safe`
/// probing on Windows/macOS/Linux/Android/iOS (e.g. 10-bit HEVC, AV1, or
/// Dolby Vision 4K streams), `libmpv` routinely logs non-fatal hardware
/// decoder initialization errors such as `Failed to allocate AVHWDeviceContext.`
/// before transparently falling back to another hardware backend or software
/// decoding and playing the video normally.
class MpvErrorClassifier {
  const MpvErrorClassifier._();

  /// Minimum real forward playback advancement required before an active
  /// `stream.error` overlay auto-clears.
  static const Duration defaultSelfHealAdvanceThreshold = Duration(
    milliseconds: 600,
  );

  static final RegExp _streamUrlPattern = RegExp(
    r'\b(?:https?|rtsp|rtmp|hls|file)://',
  );

  static final RegExp _mediaFileOpenPattern = RegExp(
    r'\b(?:failed|could not|unable|cannot|can'
    "'"
    r't)\s+to\s+open\b.*\.(?:mp4|mkv|m3u8|ts|mov|webm|flv|avi|mpd|wmv|m4v)\b',
  );

  static final RegExp _hwBackendPattern = RegExp(
    r'\b(?:nvdec|cuvid|libcuda|cuda|d3d11va|d3d11|dxva2|dxva|vaapi|va-api|libva|vdpau|videotoolbox|mediacodec|vulkan)\b',
  );

  static final RegExp _hwdecGenericPattern = RegExp(
    r'\b(?:hwdec|hardware\s+decod(?:ing|er))\b',
  );

  /// Fatal playback, network, container, and I/O errors that MUST NEVER be
  /// suppressed, even if a filename or path happens to contain a GPU token.
  static const List<String> _fatalErrorGuards = [
    'failed to recognize file format',
    'invalid data found when processing input',
    'no video or audio streams',
    'http error',
    'server returned 4',
    'server returned 5',
    'connection refused',
    'connection timed out',
    'connection reset',
    'network is unreachable',
    'could not resolve host',
    'temporary failure in name resolution',
    'name or service not known',
    'file not found',
    'no such file or directory',
    'loading failed',
    'error loading',
    'end of file',
    'protocol not found',
    'permission denied',
    '403 forbidden',
    '404 not found',
    'cannot open file',
    "can't open file",
    'could not open file',
    'failed to open file',
    'unable to open file',
  ];

  /// Exact high-confidence non-fatal FFmpeg / libmpv hardware decoder probing
  /// and fallback messages across all desktop and mobile platforms.
  static const List<String> _exactNonFatalHwdecPhrases = [
    'avhwdevicecontext',
    'avhwframescontext',
    'cannot load libcuda',
    'cannot load nvcuda',
    'cannot load cuvid',
    'cuda_check_error',
    'failed to initialize a hardware decoder',
    'could not create a hardware device',
    'failed to create a hardware device',
    'failed to create hardware device',
    'cannot create a hardware device',
    'cannot create hardware device',
    'unable to create a hardware device',
    'unable to create hardware device',
    'falling back to software decoding',
    'falling back to software',
    'device creation failed',
    'no device available for decoder',
    'failed setup for format d3d11',
    'failed setup for format dxva2',
    'failed setup for format cuda',
    'failed setup for format vaapi',
    'failed setup for format vdpau',
    'failed setup for format videotoolbox',
    'failed setup for format vulkan',
    'failed setup for format mediacodec',
  ];

  static const List<String> _hwBackendFailureIndicators = [
    'failed to',
    'failed',
    'cannot',
    "can't",
    'unable to',
    'could not',
    "couldn't",
    'falling back',
    'fallback',
    'unsupported',
    'not supported',
    'error creating',
    'error initializing',
    'device creation',
    'not available',
    'unavailable',
    'disabled',
    'allocate',
    'allocation',
    'no usable',
    'not found',
  ];

  static const List<String> _hwdecStatusIndicators = [
    'failed',
    'fallback',
    'falling back',
    'disabled',
    'not available',
    'unavailable',
    'unsupported',
    'not supported',
    'using',
    'cannot',
    'could not',
    'unable to',
    'error',
  ];

  /// Returns `true` when [rawError] is a known non-fatal hardware-decoding
  /// probe/fallback log from `libmpv` / FFmpeg.
  ///
  /// Returns `false` for empty strings and all real fatal playback/network/
  /// format/container errors.
  static bool isNonFatalHardwareDecodeNoise(String rawError) {
    final text = rawError.trim().toLowerCase();
    if (text.isEmpty) return false;

    // Never swallow real stream/file/network/demux failures.
    if (_streamUrlPattern.hasMatch(text) ||
        _mediaFileOpenPattern.hasMatch(text)) {
      return false;
    }
    for (final guard in _fatalErrorGuards) {
      if (text.contains(guard)) return false;
    }

    // Direct matches for well-known FFmpeg/mpv hwdec probing & fallback logs.
    for (final phrase in _exactNonFatalHwdecPhrases) {
      if (text.contains(phrase)) return true;
    }

    // Platform-specific hardware decoder backend + failure/fallback context.
    if (_hwBackendPattern.hasMatch(text)) {
      for (final indicator in _hwBackendFailureIndicators) {
        if (text.contains(indicator)) return true;
      }
    }

    // Generic `hwdec` / `hardware decoding` status & fallback messages.
    if (_hwdecGenericPattern.hasMatch(text)) {
      for (final indicator in _hwdecStatusIndicators) {
        if (text.contains(indicator)) return true;
      }
    }

    return false;
  }

  /// Pure decision rule for playback-advance self-healing of an active
  /// `_player.stream.error` banner.
  ///
  /// Explicit load/resolve/auth errors (`isFromMpvStream == false`) are NEVER
  /// auto-cleared by playback progress.
  static bool shouldAutoClearStreamError({
    required String errorMessage,
    required bool isFromMpvStream,
    required bool isPlaying,
    required Duration? errorAnchorPosition,
    required Duration currentPosition,
    Duration advanceThreshold = defaultSelfHealAdvanceThreshold,
  }) {
    if (errorMessage.trim().isEmpty) return false;
    if (!isFromMpvStream || !isPlaying || errorAnchorPosition == null) {
      return false;
    }
    return (currentPosition - errorAnchorPosition) >= advanceThreshold;
  }
}

/// Tracks whether the currently displayed player error came from
/// `_player.stream.error` and auto-heals it once real playback advances.
class MpvStreamErrorSelfHealState {
  bool _isFromMpvStream = false;
  Duration? _anchorPosition;

  bool get isFromMpvStream => _isFromMpvStream;
  Duration? get anchorPosition => _anchorPosition;

  /// Marks the active error as originating from `_player.stream.error` at
  /// [currentPosition].
  void recordStreamError(Duration currentPosition) {
    _isFromMpvStream = true;
    _anchorPosition = currentPosition;
  }

  /// Clears stream-error tracking (call whenever `_errorMessage` is cleared or
  /// replaced by an explicit resolve/load/auth failure).
  void clear() {
    _isFromMpvStream = false;
    _anchorPosition = null;
  }

  /// Evaluates a new playback [position] tick.
  ///
  /// Returns `true` when the active `stream.error` banner should be cleared
  /// because real playback has progressed by at least [advanceThreshold].
  bool onPlaybackPosition({
    required String errorMessage,
    required bool isPlaying,
    required Duration position,
    Duration advanceThreshold =
        MpvErrorClassifier.defaultSelfHealAdvanceThreshold,
  }) {
    if (errorMessage.trim().isEmpty ||
        !_isFromMpvStream ||
        _anchorPosition == null) {
      return false;
    }
    if (!isPlaying) return false;

    // If playback restarted at an earlier timestamp or user sought backwards,
    // re-anchor so subsequent real forward playback can still self-heal.
    if (position < _anchorPosition!) {
      _anchorPosition = position;
      return false;
    }

    if (MpvErrorClassifier.shouldAutoClearStreamError(
      errorMessage: errorMessage,
      isFromMpvStream: _isFromMpvStream,
      isPlaying: isPlaying,
      errorAnchorPosition: _anchorPosition,
      currentPosition: position,
      advanceThreshold: advanceThreshold,
    )) {
      clear();
      return true;
    }
    return false;
  }
}
