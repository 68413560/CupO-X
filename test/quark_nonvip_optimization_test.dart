import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cupo_x/core/cloud/local_stream_proxy.dart';
import 'package:cupo_x/core/cloud/quark_drive.dart';
import 'package:cupo_x/core/cloud/uc_drive.dart';
import 'package:cupo_x/core/models/playback_models.dart';
import 'package:cupo_x/core/models/site_config.dart';
import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/player/stream_throttle_guard.dart';
import 'package:cupo_x/core/sources/catvod_js_engine.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/core/utils/http_client.dart' as cupo_http;
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockAdapter implements HttpClientAdapter {
  _MockAdapter(this.handler);

  final Future<ResponseBody> Function(RequestOptions options) handler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      handler(options);

  @override
  void close({bool force = false}) {}
}

class _DirectLoopbackHttpOverrides extends HttpOverrides {}

class _StubCatVodDirectPanEngine extends CatVodJsEngine {
  _StubCatVodDirectPanEngine(this.result);

  final CatVodPlayResult result;

  @override
  Future<CatVodPlayResult> resolvePlay(
    SiteConfig site, {
    required String flag,
    required String id,
    List<String> flags = const [],
  }) async =>
      result;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('v1.0.27 Quark/UC VIP expiry verification & cache key stability', () {
    final fixedNow = DateTime.utc(2026, 12, 16, 12, 0, 0);
    final pastSec =
        fixedNow.subtract(const Duration(days: 3)).millisecondsSinceEpoch ~/
            1000;
    final pastMs =
        fixedNow.subtract(const Duration(hours: 2)).millisecondsSinceEpoch;
    final futureSec =
        fixedNow.add(const Duration(days: 30)).millisecondsSinceEpoch ~/ 1000;
    final futureMs =
        fixedNow.add(const Duration(days: 30)).millisecondsSinceEpoch;

    test('expired VIP/SVIP/EXP_SVIP/UNPAID accounts evaluate to isVip = false', () {
      expect(
        QuarkDriveEngine.isVipMemberData(
          {'member_type': 'NORMAL'},
          now: fixedNow,
        ),
        isFalse,
      );
      expect(
        QuarkDriveEngine.isVipMemberData(
          {'member_type': 'VIP', 'vip_expired_at': pastSec},
          now: fixedNow,
        ),
        isFalse,
      );
      expect(
        QuarkDriveEngine.isVipMemberData(
          {'member_type': 'SUPER_VIP', 'member_expired_at': pastMs},
          now: fixedNow,
        ),
        isFalse,
      );
      expect(
        QuarkDriveEngine.isVipMemberData(
          {'member_type': 'SVIP', 'svip_exp_at': pastSec},
          now: fixedNow,
        ),
        isFalse,
      );
      expect(
        QuarkDriveEngine.isVipMemberData(
          {
            'member_type': 'SUPER_VIP',
            'member_status': {'NORMAL': 'UNPAID', 'SUPER_VIP': 'UNPAID'},
          },
          now: fixedNow,
        ),
        isFalse,
      );
      expect(
        QuarkDriveEngine.isVipMemberData(
          {'member_type': 'EXP_SVIP'},
          now: fixedNow,
        ),
        isFalse,
      );
      expect(
        QuarkDriveEngine.isVipMemberData(
          {'member_type': 'EXP_SVIP', 'super_vip_exp_at': pastMs},
          now: fixedNow,
        ),
        isFalse,
      );

      // Active VIP / SVIP with future seconds or ms timestamps remain true.
      expect(
        QuarkDriveEngine.isVipMemberData(
          {
            'member_type': 'SUPER_VIP',
            'super_vip_exp_at': futureMs,
            'member_status': {'SUPER_VIP': 'PAID'},
          },
          now: fixedNow,
        ),
        isTrue,
      );
      expect(
        QuarkDriveEngine.isVipMemberData(
          {'member_type': 'VIP', 'vip_expired_at': futureSec},
          now: fixedNow,
        ),
        isTrue,
      );
      expect(
        QuarkDriveEngine.isVipMemberData(
          {'member_type': 'EXP_SVIP', 'member_exp_at': futureSec},
          now: fixedNow,
        ),
        isTrue,
      );
    });

    test('UC parseVerifyResponse also rejects expired VIP timestamps', () {
      final parsed = UcDriveEngine.parseVerifyResponse(
        infoJson: {
          'success': true,
          'data': {'nickname': 'ExpiredUcUser'},
        },
        memberJson: {
          'status': 200,
          'code': 0,
          'data': {
            'member_type': 'SUPER_VIP',
            'member_expired_at': 1700000000000, // 2023 -> expired
            'total_capacity': 1024 * 1024,
            'use_capacity': 1024,
          },
        },
      );
      expect(parsed, isNotNull);
      expect(parsed!.isVip, isFalse);
      expect(parsed.vipResolved, isTrue);
    });

    test('vipCacheKeyFor ignores rotating __puus session tokens', () {
      final k1 = QuarkDriveEngine.vipCacheKeyFor(
        '__pus=stable_user_abc; __puus=token_v1; other=1',
      );
      final k2 = QuarkDriveEngine.vipCacheKeyFor(
        '__pus=stable_user_abc; __puus=token_v2; other=1',
      );
      expect(k1, k2);
    });
  });

  group('v1.0.27 Quark dual-channel ordering, 21002 retry & play/project fallback', () {
    Dio buildMockQuarkDio({
      required Map<String, dynamic>? memberData,
      required List<Map<String, dynamic>> playResponses,
      Map<String, dynamic>? projectResponse,
      int memberStatus = 200,
    }) {
      var playCallIdx = 0;
      return Dio()
        ..httpClientAdapter = _MockAdapter((options) async {
          final u = options.uri.toString();
          if (u.contains('pan.quark.cn/account/info')) {
            return ResponseBody.fromString(
              jsonEncode({
                'success': true,
                'data': {'nickname': 'TestQuark'},
              }),
              200,
            );
          }
          if (u.contains('/1/clouddrive/member')) {
            if (memberStatus != 200 || memberData == null) {
              return ResponseBody.fromString('{"status":500}', memberStatus);
            }
            return ResponseBody.fromString(
              jsonEncode({'status': 200, 'code': 0, 'data': memberData}),
              200,
            );
          }
          if (u.contains('/1/clouddrive/file/sort')) {
            if (u.contains('pdir_fid=0')) {
              return ResponseBody.fromString(
                jsonEncode({
                  'status': 200,
                  'code': 0,
                  'data': {
                    'list': [
                      {
                        'fid': 'dir_temp',
                        'file_name': QuarkDriveEngine.tempFolderName,
                        'dir': true,
                      },
                    ],
                  },
                }),
                200,
              );
            }
            return ResponseBody.fromString(
              jsonEncode({
                'status': 200,
                'code': 0,
                'data': {
                  'list': [
                    {
                      'fid': 'saved_fid_01',
                      'pdir_fid': 'dir_temp',
                      'file_name': 'Movie.4K.mkv',
                      'dir': false,
                    },
                  ],
                },
              }),
              200,
            );
          }
          if (u.contains('/1/clouddrive/file/download')) {
            return ResponseBody.fromString(
              jsonEncode({
                'status': 200,
                'code': 0,
                'data': [
                  {
                    'download_url':
                        'https://dl-pc-zb.pds.quark.cn/file/original_4k.mkv',
                  },
                ],
              }),
              200,
            );
          }
          if (u.contains('/1/clouddrive/file/v2/play/project')) {
            return ResponseBody.fromString(
              jsonEncode(projectResponse ?? {'status': 200, 'code': 0, 'data': {'video_list': []}}),
              200,
            );
          }
          if (u.contains('/1/clouddrive/file/v2/play')) {
            final idx = playCallIdx < playResponses.length
                ? playCallIdx
                : playResponses.length - 1;
            playCallIdx++;
            return ResponseBody.fromString(
              jsonEncode(playResponses[idx]),
              200,
            );
          }
          return ResponseBody.fromString('{"status":200,"code":0}', 200);
        });
    }

    test(
      'non-VIP defaults to highest v2/play transcoded stream (index 0) and places throttled original at tail',
      () async {
        final dio = buildMockQuarkDio(
          memberData: {'member_type': 'NORMAL', 'total_capacity': 1024},
          playResponses: [
            {
              'status': 200,
              'code': 0,
              'data': {
                'video_list': [
                  {
                    'resolution': 'high',
                    'video_info': {
                      'url': 'https://cdn.quark.cn/v2/high/index.m3u8',
                    },
                  },
                  {
                    'resolution': 'normal',
                    'video_info': {
                      'url': 'https://cdn.quark.cn/v2/normal/index.m3u8',
                    },
                  },
                ],
              },
            },
          ],
        );
        final engine = QuarkDriveEngine(
          httpClient: cupo_http.HttpClient(dio: dio),
          transcodeRetryDelay: Duration.zero,
        );
        final stream = await engine.resolveDirectStream(
          pwdId: 'pwd01',
          passcode: '',
          fid: 'f01',
          shareFidToken: 'tok01',
          fileName: 'Movie.4K.mkv',
          cookie: '__pus=free_user_1',
          stoken: 'st01',
        );

        expect(stream.isVip, isFalse);
        expect(stream.url, 'https://cdn.quark.cn/v2/high/index.m3u8');
        expect(stream.qualityLabel, contains('高清'));
        expect(stream.qualityLabel, contains('免限速'));
        expect(stream.variants.first.isTranscoded, isTrue);
        expect(stream.variants.last.isOriginalDownload, isTrue);
        expect(stream.variants.last.label, contains('原画'));
        expect(stream.variants.last.label, contains('非会员限速'));
        expect(
          stream.variants.last.url,
          'https://dl-pc-zb.pds.quark.cn/file/original_4k.mkv',
        );
      },
    );

    test(
      'true VIP and unconfirmed (null) accounts keep lossless 4K original at index 0',
      () async {
        final futureMs = DateTime.now()
            .add(const Duration(days: 90))
            .millisecondsSinceEpoch;
        final vipDio = buildMockQuarkDio(
          memberData: {
            'member_type': 'SUPER_VIP',
            'super_vip_exp_at': futureMs,
            'member_status': {'SUPER_VIP': 'PAID'},
          },
          playResponses: [
            {
              'status': 200,
              'code': 0,
              'data': {
                'video_list': [
                  {
                    'resolution': '4k',
                    'video_info': {
                      'url': 'https://cdn.quark.cn/v2/4k/index.m3u8',
                    },
                  },
                ],
              },
            },
          ],
        );
        final vipEngine = QuarkDriveEngine(
          httpClient: cupo_http.HttpClient(dio: vipDio),
          transcodeRetryDelay: Duration.zero,
        );
        final vipStream = await vipEngine.resolveDirectStream(
          pwdId: 'pwd02',
          passcode: '',
          fid: 'f02',
          shareFidToken: 'tok02',
          fileName: 'Movie.4K.mkv',
          cookie: '__pus=vip_user_1',
          stoken: 'st02',
        );
        expect(vipStream.isVip, isTrue);
        expect(
          vipStream.url,
          'https://dl-pc-zb.pds.quark.cn/file/original_4k.mkv',
        );
        expect(vipStream.variants.first.isOriginalDownload, isTrue);
        expect(vipStream.variants[1].isTranscoded, isTrue);

        // Unconfirmed VIP (`member` API transient 500 -> isVip == null) must NOT demote VIP!
        final unknownDio = buildMockQuarkDio(
          memberData: null,
          memberStatus: 500,
          playResponses: [
            {
              'status': 200,
              'code': 0,
              'data': {
                'video_list': [
                  {
                    'resolution': 'super',
                    'video_info': {
                      'url': 'https://cdn.quark.cn/v2/super/index.m3u8',
                    },
                  },
                ],
              },
            },
          ],
        );
        final unknownEngine = QuarkDriveEngine(
          httpClient: cupo_http.HttpClient(dio: unknownDio),
          transcodeRetryDelay: Duration.zero,
        );
        final unknownStream = await unknownEngine.resolveDirectStream(
          pwdId: 'pwd03',
          passcode: '',
          fid: 'f03',
          shareFidToken: 'tok03',
          fileName: 'Movie.4K.mkv',
          cookie: '__pus=unknown_user_1',
          stoken: 'st03',
        );
        expect(unknownStream.isVip, isNull);
        expect(
          unknownStream.url,
          'https://dl-pc-zb.pds.quark.cn/file/original_4k.mkv',
        );
        expect(unknownStream.variants.first.isOriginalDownload, isTrue);
      },
    );

    test(
      'retries v2/play on code 21002 transcoding init and falls back to file/v2/play/project',
      () async {
        // Case A: 21002 on attempt 1 -> succeeds on attempt 2.
        final retryDio = buildMockQuarkDio(
          memberData: {'member_type': 'NORMAL'},
          playResponses: [
            {'status': 200, 'code': 21002, 'message': 'video is transcoding'},
            {
              'status': 200,
              'code': 0,
              'data': {
                'video_list': [
                  {
                    'resolution': 'super',
                    'video_info': {
                      'url': 'https://cdn.quark.cn/v2/super_after_retry.m3u8',
                    },
                  },
                ],
              },
            },
          ],
        );
        final retryEngine = QuarkDriveEngine(
          httpClient: cupo_http.HttpClient(dio: retryDio),
          transcodeRetryDelay: Duration.zero,
        );
        final retryStream = await retryEngine.resolveDirectStream(
          pwdId: 'pwd04',
          passcode: '',
          fid: 'f04',
          shareFidToken: 'tok04',
          fileName: 'Movie.4K.mkv',
          cookie: '__pus=free_retry_1',
          stoken: 'st04',
        );
        expect(retryStream.url, 'https://cdn.quark.cn/v2/super_after_retry.m3u8');
        expect(retryStream.variants.first.isTranscoded, isTrue);

        // Case B: v2/play returns empty -> falls back to file/v2/play/project.
        final projectDio = buildMockQuarkDio(
          memberData: {'member_type': 'NORMAL'},
          playResponses: [
            {'status': 200, 'code': 0, 'data': {'video_list': []}},
          ],
          projectResponse: {
            'status': 200,
            'code': 0,
            'data': {
              'video_list': [
                {
                  'resolution': 'high',
                  'video_info': {
                    'url': 'https://cdn.quark.cn/v2/project_high.m3u8',
                  },
                },
              ],
            },
          },
        );
        final projectEngine = QuarkDriveEngine(
          httpClient: cupo_http.HttpClient(dio: projectDio),
          transcodeRetryDelay: Duration.zero,
        );
        final projectStream = await projectEngine.resolveDirectStream(
          pwdId: 'pwd05',
          passcode: '',
          fid: 'f05',
          shareFidToken: 'tok05',
          fileName: 'Movie.4K.mkv',
          cookie: '__pus=free_project_1',
          stoken: 'st05',
        );
        expect(projectStream.url, 'https://cdn.quark.cn/v2/project_high.m3u8');
        expect(projectStream.variants.first.isTranscoded, isTrue);
      },
    );
  });

  group('v1.0.27 LocalStreamProxy Quark non-VIP 6-8 cap & global-bucket hedge suppression', () {
    test(
      'caps Quark/UC non-VIP single-host original streams to 6-8 workers instead of 24/16',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final proxy = LocalStreamProxy();
          addTearDown(proxy.dispose);

          final uri = await proxy.registerStream(
            upstreamUrl: 'https://dl-pc-zb.pds.quark.cn/file/nonvip_4k.mkv',
            headers: const {'Cookie': '__puus=free_tok'},
            isVip: false,
          );
          final token = LocalStreamProxy.tokenFromUrl(uri.toString());
          final stats = proxy.getStats(token);
          expect(stats.isNonVipBoost, isTrue);
          expect(stats.maxConcurrency, inInclusiveRange(6, 8));
        }, _DirectLoopbackHttpOverrides());
      },
    );

    test(
      'suppresses HoL duplicate hedging under UID global-bucket throttling (< 750 KB/s) while keeping 100% fidelity',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          // 1.5 MB payload served through a shared account-level ~320 KB/s
          // token bucket across 6 concurrent connections (~53 KB/s per worker).
          // With hedgeDelay=250ms & hedgeMinBytesPerSecond=120 KB/s, naive
          // per-worker hedging would fire on every head chunk; global-bucket
          // suppression must keep hedgeCount == 0!
          const totalSize = 1536 * 1024;
          final payload = Uint8List(totalSize);
          for (var i = 0; i < totalSize; i += 193) {
            payload[i] = (i * 13 + 7) & 0xFF;
          }

          var globalBucketLock = Future<void>.value();
          Future<void> paceGlobalBucket(int bytes) {
            // ~320 KB/s global cap -> 4 KB takes ~12 ms across ALL workers,
            // so every worker receives its first bytes in < 80 ms while
            // per-worker speed stays ~53 KB/s (< 120 KB/s hedge threshold).
            final delayMs = (bytes * 1000 / (320 * 1024)).round();
            final next = globalBucketLock.then(
              (_) => Future<void>.delayed(Duration(milliseconds: delayMs)),
            );
            globalBucketLock = next;
            return next;
          }

          final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => upstream.close(force: true));

          upstream.listen((req) async {
            final res = req.response;
            res.bufferOutput = false;
            final rangeHeader = req.headers.value(HttpHeaders.rangeHeader) ?? '';
            final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(rangeHeader);
            final start = m != null ? int.parse(m.group(1)!) : 0;
            final end = (m != null && (m.group(2) ?? '').isNotEmpty)
                ? int.parse(m.group(2)!).clamp(start, totalSize - 1)
                : totalSize - 1;
            final len = end - start + 1;

            res.statusCode = HttpStatus.partialContent;
            res.headers.set(HttpHeaders.contentTypeHeader, 'video/x-matroska');
            res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
            res.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/$totalSize',
            );
            res.headers.set(HttpHeaders.contentLengthHeader, '$len');

            if (len <= 4096) {
              res.add(Uint8List.sublistView(payload, start, end + 1));
              await res.close();
              return;
            }

            const step = 4 * 1024;
            var pos = start;
            try {
              while (pos <= end) {
                final nextEnd = (pos + step - 1) > end ? end : (pos + step - 1);
                final pieceLen = nextEnd - pos + 1;
                await paceGlobalBucket(pieceLen);
                res.add(Uint8List.sublistView(payload, pos, nextEnd + 1));
                pos = nextEnd + 1;
              }
              await res.close();
            } catch (_) {}
          });

          final proxy = LocalStreamProxy(
            nonVipConcurrency: 6,
            firstChunkSize: 256 * 1024,
            chunkSize: 256 * 1024,
            hedgeDelay: const Duration(milliseconds: 300),
            hedgeMinBytesPerSecond: 120 * 1024.0,
            probeReadBytes: 4096,
          );
          addTearDown(proxy.dispose);

          final proxyUri = await proxy.registerStream(
            upstreamUrl: 'http://127.0.0.1:${upstream.port}/uid_bucket.mkv',
            headers: const {'Cookie': '__puus=uid_throttled'},
            isVip: false,
          );
          final token = LocalStreamProxy.tokenFromUrl(proxyUri.toString());

          final client = HttpClient()..autoUncompress = false;
          addTearDown(() => client.close(force: true));

          final req = await client.getUrl(proxyUri);
          req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
          final res = await req.close();
          expect(res.statusCode, HttpStatus.partialContent);

          final builder = BytesBuilder(copy: false);
          await for (final c in res) {
            builder.add(c);
          }
          expect(builder.takeBytes(), orderedEquals(payload));

          final stats = proxy.getStats(token);
          expect(
            stats.hedgeCount,
            0,
            reason: 'Global UID bucket throttle must suppress duplicate HoL hedging',
          );
        }, _DirectLoopbackHttpOverrides());
      },
    );
  });

  group('v1.0.27 AccountThrottleAutoSwitchGuard sliding window & CatVod proxy takeover', () {
    test(
      'triggers after >= 6s cumulative throttling inside 12s window including speed == 0 stalls and intermittent 1s play blips',
      () {
        final guard = AccountThrottleAutoSwitchGuard();
        var t = 0;
        bool step({
          required bool isBuffering,
          required double speedBps,
          int activeWorkers = 6,
        }) {
          t += 500;
          return guard.recordSample(
            isBuffering: isBuffering,
            speedBps: speedBps,
            activeWorkers: activeWorkers,
            timestampMs: t,
          );
        }

        // 3s buffering at 400 KB/s (6 ticks = 3000ms)
        for (var i = 0; i < 6; i++) {
          expect(step(isBuffering: true, speedBps: 400 * 1024), isFalse);
        }
        // Brief 1s playback blip at 700 KB/s (2 ticks not throttled -> must NOT reset!)
        expect(step(isBuffering: false, speedBps: 700 * 1024), isFalse);
        expect(step(isBuffering: false, speedBps: 700 * 1024), isFalse);
        // 3s total stall at speed == 0 KB/s while buffering (6 ticks = +3000ms -> 6000ms total -> TRIGGER!)
        for (var i = 0; i < 5; i++) {
          expect(step(isBuffering: true, speedBps: 0), isFalse);
        }
        expect(step(isBuffering: true, speedBps: 0), isTrue);

        // Sustained healthy playback (>= 1.2 MB/s for 3 ticks) clears window.
        guard.reset();
        expect(step(isBuffering: true, speedBps: 300 * 1024), isFalse);
        expect(guard.accumulatedThrottledMs, 500);
        for (var i = 0; i < 3; i++) {
          expect(step(isBuffering: false, speedBps: 2.0 * 1024 * 1024), isFalse);
        }
        expect(guard.accumulatedThrottledMs, 0);
      },
    );

    test(
      'findTranscodedFallbackIndex covers all resolutions (including fMP4 高清/标清) and classifies 429/403 rate limits',
      () {
        final variants = <StreamVariant>[
          const StreamVariant(
            label: '4K 原画',
            url: 'https://dl-pc-zb.pds.quark.cn/orig.mkv',
            useLocalProxy: true,
            isOriginalDownload: true,
          ),
          const StreamVariant(
            label: '高清',
            url: 'https://cdn.quark.cn/v2/fmp4_high.mp4',
            useLocalProxy: true,
            isTranscoded: true,
          ),
          const StreamVariant(
            label: '标清',
            url: 'https://cdn.quark.cn/v2/fmp4_normal.mp4',
            useLocalProxy: true,
            isTranscoded: true,
          ),
        ];

        expect(
          AccountThrottleAutoSwitchGuard.findTranscodedFallbackIndex(
            variants,
            currentIndex: 0,
          ),
          1,
        );
        expect(
          AccountThrottleAutoSwitchGuard.isRateLimitError(
            'tcp: HTTP error 429 Too Many Requests',
          ),
          isTrue,
        );
        expect(
          AccountThrottleAutoSwitchGuard.isRateLimitError('HTTP error 403 Forbidden'),
          isTrue,
        );
        expect(
          AccountThrottleAutoSwitchGuard.isRateLimitError(
            'Failed to recognize file format',
          ),
          isFalse,
        );
      },
    );

    test(
      'CatVod spider returning direct Quark/UC/Baidu cloud CDN URLs automatically enables useLocalProxy = true',
      () async {
        expect(
          SourceManager.isCloudDriveDirectStreamUrl(
            'https://dl-pc-zb.pds.quark.cn/file/movie.mkv',
          ),
          isTrue,
        );
        expect(
          SourceManager.isCloudDriveDirectStreamUrl(
            'https://drive.uc.cn/1/clouddrive/file/abc.mp4',
          ),
          isTrue,
        );
        expect(
          SourceManager.isCloudDriveDirectStreamUrl(
            'https://d.pcs.baidu.com/file/xyz.mkv',
          ),
          isTrue,
        );
        expect(
          SourceManager.isCloudDriveDirectStreamUrl(
            'https://video.example.com/hls/index.m3u8',
          ),
          isFalse,
        );

        SharedPreferences.setMockInitialValues({});
        final tempDir = Directory.systemTemp.createTempSync('cupox_catvod_pan_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final storage = StorageService(supportDirectory: tempDir);
        await storage.init();

        const catSite = SiteConfig(
          key: 'cat_quark_direct',
          name: '猫源夸克直出',
          apiUrl: 'https://example.com/spider.js',
          type: SiteType.catvodJs,
        );
        final stubCat = _StubCatVodDirectPanEngine(
          const CatVodPlayResult(
            url: 'https://dl-pc-zb.pds.quark.cn/direct/ep01.mkv',
            headers: {'Cookie': '__puus=cat_tok'},
            variants: [
              StreamVariant(
                label: '原画',
                url: 'https://dl-pc-zb.pds.quark.cn/direct/ep01.mkv',
              ),
              StreamVariant(
                label: '普通源',
                url: 'https://cdn.example.com/normal.m3u8',
              ),
            ],
          ),
        );
        final manager = SourceManager(
          storage: storage,
          catvodJsEngine: stubCat,
        );
        await manager.init();
        await manager.addCustomSite(catSite);

        final resolved = await manager.resolveEpisodeStream(
          const PlayEpisode(
            name: '第01集',
            url: 'vod_id_01',
            siteKey: 'cat_quark_direct',
            playFlag: '夸克',
          ),
        );
        expect(resolved.useLocalProxy, isTrue);
        expect(resolved.variants[0].useLocalProxy, isTrue);
        expect(resolved.variants[1].useLocalProxy, isFalse);
      },
    );
  });
}
