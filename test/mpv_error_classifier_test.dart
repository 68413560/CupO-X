import 'package:cupo_x/core/player/mpv_error_classifier.dart';
import 'package:cupo_x/core/update/update_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('MpvErrorClassifier.isNonFatalHardwareDecodeNoise', () {
    test('detects Windows 4K/HDR AVHWDeviceContext & related FFmpeg probes', () {
      const samples = [
        'Failed to allocate AVHWDeviceContext.',
        '[ffmpeg] Failed to allocate AVHWDeviceContext.',
        'failed to allocate avhwdevicecontext',
        'Error creating AVHWDeviceContext for d3d11va',
        'Failed to initialize AVHWFramesContext.',
        '[ffmpeg/video] hevc: Device creation failed: -12.',
        '[ffmpeg/video] hevc: No device available for decoder: device type d3d11va needed for codec hevc.',
        'Failed setup for format d3d11: hwaccel initialisation returned error.',
        'Failed setup for format dxva2_vld: hwaccel initialisation returned error.',
      ];

      for (final msg in samples) {
        expect(
          MpvErrorClassifier.isNonFatalHardwareDecodeNoise(msg),
          isTrue,
          reason: 'Expected non-fatal hwdec noise for: $msg',
        );
      }
    });

    test('detects cross-platform hardware decoder probing/fallback logs', () {
      const samples = [
        // NVIDIA / CUDA / NVDEC
        'Cannot load libcuda.so.1',
        'Cannot load nvcuda.dll',
        'CUDA_ERROR_NOT_SUPPORTED: cuda_check_error failed',
        'nvdec: Failed to initialize decoder for 10-bit HEVC',
        'cuda: unable to create hardware device',
        // Windows D3D11VA / DXVA2
        'd3d11va: Failed to create video decoder device',
        'dxva2: unsupported profile for av1',
        // Linux VAAPI / VDPAU / Vulkan
        'vaapi: error creating context, falling back to software',
        'vdpau: device creation failed',
        'vulkan: failed to create instance',
        // Apple VideoToolbox
        'videotoolbox: could not initialize hardware decoder session',
        // Android MediaCodec
        'mediacodec: cannot configure codec, falling back',
        // Generic mpv hwdec / hardware decoding fallback messages
        'Failed to initialize a hardware decoder.',
        'Could not create a hardware device.',
        'Falling back to software decoding.',
        'hwdec: fallback to software decoding',
        'Hardware decoding disabled: not available',
        'Using hardware decoding (d3d11va) failed',
      ];

      for (final msg in samples) {
        expect(
          MpvErrorClassifier.isNonFatalHardwareDecodeNoise(msg),
          isTrue,
          reason: 'Expected non-fatal hwdec noise for: $msg',
        );
      }
    });

    test('never swallows real fatal playback, network, or container errors', () {
      const fatalSamples = [
        '',
        '   ',
        'Failed to open https://cdn.example.com/movie_4k.mkv.',
        'Failed to open https://cdn.example.com/d3d11va_vulkan_hdr.mkv',
        'Could not open file /tmp/nvdec_sample.mp4',
        'HTTP error 403 Forbidden',
        'HTTP error 404 Not Found',
        'HTTP error 502 Bad Gateway',
        'Server returned 503 Service Unavailable',
        'Invalid data found when processing input',
        'Connection refused',
        'Connection timed out',
        'No video or audio streams selected.',
        'File not found.',
        'No such file or directory',
        'End of file',
        'Failed to recognize file format.',
        'Error loading file',
        'Loading failed',
        'Unknown fatal demuxer failure',
      ];

      for (final msg in fatalSamples) {
        expect(
          MpvErrorClassifier.isNonFatalHardwareDecodeNoise(msg),
          isFalse,
          reason: 'Must keep fatal error intact for: $msg',
        );
      }
    });
  });

  group('MpvStreamErrorSelfHealState & shouldAutoClearStreamError', () {
    test('auto-clears stream.error overlay once playing position advances >= 600ms', () {
      final tracker = MpvStreamErrorSelfHealState();
      const errMsg = '播放异常：Some unknown transient libmpv error';

      tracker.recordStreamError(const Duration(milliseconds: 1200));
      expect(tracker.isFromMpvStream, isTrue);

      // Still paused -> must not clear even if position moves.
      expect(
        tracker.onPlaybackPosition(
          errorMessage: errMsg,
          isPlaying: false,
          position: const Duration(milliseconds: 2500),
        ),
        isFalse,
      );

      // Playing but advance < 600ms -> keep error visible.
      expect(
        tracker.onPlaybackPosition(
          errorMessage: errMsg,
          isPlaying: true,
          position: const Duration(milliseconds: 1799),
        ),
        isFalse,
      );
      expect(tracker.isFromMpvStream, isTrue);

      // Playing and advance == 600ms -> auto-clear and reset tracker.
      expect(
        tracker.onPlaybackPosition(
          errorMessage: errMsg,
          isPlaying: true,
          position: const Duration(milliseconds: 1800),
        ),
        isTrue,
      );
      expect(tracker.isFromMpvStream, isFalse);
      expect(tracker.anchorPosition, isNull);
    });

    test('never auto-clears explicit resolve/load/auth errors', () {
      final tracker = MpvStreamErrorSelfHealState();
      tracker.clear();

      expect(
        tracker.onPlaybackPosition(
          errorMessage: '夸克网盘 Cookie 已失效，请重新扫码绑定',
          isPlaying: true,
          position: const Duration(seconds: 10),
        ),
        isFalse,
      );

      expect(
        MpvErrorClassifier.shouldAutoClearStreamError(
          errorMessage: '视频源解析失败',
          isFromMpvStream: false,
          isPlaying: true,
          errorAnchorPosition: Duration.zero,
          currentPosition: const Duration(seconds: 5),
        ),
        isFalse,
      );
    });

    test('re-anchors after backward seek/reset and never clears stalled playback', () {
      final tracker = MpvStreamErrorSelfHealState();
      const errMsg = '播放异常：Transient decoder glitch';

      tracker.recordStreamError(const Duration(seconds: 5));

      // Stalled at 0ms repeatedly after reset: first tick re-anchors to 0ms,
      // repeated 0ms ticks must NOT clear.
      expect(
        tracker.onPlaybackPosition(
          errorMessage: errMsg,
          isPlaying: true,
          position: Duration.zero,
        ),
        isFalse,
      );
      expect(tracker.anchorPosition, Duration.zero);

      expect(
        tracker.onPlaybackPosition(
          errorMessage: errMsg,
          isPlaying: true,
          position: Duration.zero,
        ),
        isFalse,
      );

      // Once playback genuinely advances >= 600ms from the new anchor, heal.
      expect(
        tracker.onPlaybackPosition(
          errorMessage: errMsg,
          isPlaying: true,
          position: const Duration(milliseconds: 650),
        ),
        isTrue,
      );
    });
  });

  test('app version metadata matches 1.0.24+25 release bump', () {
    expect(kAppVersion, '1.0.24');
    expect(kAppBuildNumber, 25);
  });
}
