// Copyright 2024 LiveKit, Inc.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/utils.dart';
import 'mock/mediastream_mock.dart';

void main() {
  group('hasSameElements', () {
    test('separate lists with equal elements match', () {
      expect([1, 2].hasSameElements([1, 2]), isTrue);
    });

    test('order and repeats do not matter', () {
      expect([1, 2].hasSameElements([2, 1]), isTrue);
      expect([1, 1, 2].hasSameElements([2, 1]), isTrue);
    });

    test('a different, missing or extra element is a difference', () {
      expect([1].hasSameElements([2]), isFalse);
      expect([1, 2].hasSameElements([1]), isFalse);
      expect([1].hasSameElements([1, 2]), isFalse);
    });

    test('empty iterables match each other only', () {
      expect(<int>[].hasSameElements([]), isTrue);
      expect(<int>[].hasSameElements([1]), isFalse);
    });

    test('elements are compared with their own ==', () {
      // Not const: identical const instances would match without ==.
      final a = VideoDimensions(640, 360);
      final b = VideoDimensions(640, 360);
      expect([a].hasSameElements([b]), isTrue);
    });
  });

  group('retry', () {
    // test if List of errors are thrown
    test(
      'throw all and throw error list',
      () => expect(
        Utils.retry<void>(
          (triesLeft, _) => throw 'error-${triesLeft}',
          tries: 3,
          delay: Duration.zero,
        ),
        throwsA([
          'error-2',
          'error-1',
          'error-0',
        ]),
      ),
    );
    test(
      'throw once and return result',
      () => expectLater(
        Utils.retry<String>(
          (triesLeft, _) async {
            expect(
              triesLeft,
              isNot(0),
              reason: 'should be never 0 because returning on 1',
            );
            if (triesLeft == 1) return 'result-${triesLeft}';
            throw 'error${triesLeft}';
          },
          tries: 3,
          delay: Duration.zero,
        ),
        completion('result-1'),
      ),
    );
  });

  group('simulcast encodings', () {
    test('same-resolution lower layer is clamped to top encoding', () {
      final presets = Utils.computeSimulcastPresets(
        dimensions: const VideoDimensions(1280, 720),
        original: const VideoParameters(
          dimensions: VideoDimensions(1280, 720),
          encoding: VideoEncoding(maxBitrate: 1500000, maxFramerate: 24),
        ),
        requestedPresets: const [
          VideoParametersPresets.h720_169,
          VideoParametersPresets.h360_169,
        ],
        isScreenShare: false,
      );

      expect(presets, hasLength(3));

      expect(presets[0], VideoParametersPresets.h360_169);

      expect(presets[1].dimensions, VideoDimensionsPresets.h720_169);
      expect(presets[1].encoding?.maxFramerate, 24);
      expect(presets[1].encoding?.maxBitrate, 1500000);

      expect(presets[2].dimensions, const VideoDimensions(1280, 720));
      expect(presets[2].encoding?.maxFramerate, 24);
      expect(presets[2].encoding?.maxBitrate, 1500000);
    });

    test('lower-resolution layer clamps framerate but preserves preset bitrate', () {
      final presets = Utils.computeSimulcastPresets(
        dimensions: const VideoDimensions(1280, 720),
        original: const VideoParameters(
          dimensions: VideoDimensions(1280, 720),
          encoding: VideoEncoding(maxBitrate: 500000, maxFramerate: 15),
        ),
        requestedPresets: const [],
        isScreenShare: false,
      );

      expect(presets, hasLength(3));
      expect(presets[1].dimensions, VideoDimensionsPresets.h360_169);
      expect(presets[1].encoding?.maxFramerate, 15);
      expect(presets[1].encoding?.maxBitrate, 450000);
    });

    test('same-resolution full clamp', () {
      final presets = Utils.computeSimulcastPresets(
        dimensions: const VideoDimensions(854, 480),
        original: const VideoParameters(
          dimensions: VideoDimensions(854, 480),
          encoding: VideoEncoding(maxBitrate: 600000, maxFramerate: 15),
        ),
        requestedPresets: const [
          VideoParameters(
            dimensions: VideoDimensions(854, 480),
            encoding: VideoEncoding(maxBitrate: 2000000, maxFramerate: 30),
          ),
        ],
        isScreenShare: false,
      );

      expect(presets, hasLength(2));
      expect(presets[0].encoding?.maxFramerate, 15);
      expect(presets[0].encoding?.maxBitrate, 600000);
      expect(presets[1].dimensions, const VideoDimensions(854, 480));
      expect(presets[1].encoding?.maxFramerate, 15);
      expect(presets[1].encoding?.maxBitrate, 600000);
    });

    test('ladder length follows the larger output dimension', () {
      const cases = [
        (VideoDimensions(320, 240), 1),
        (VideoDimensions(640, 480), 2),
        (VideoDimensions(1280, 720), 3),
      ];

      for (final (dimensions, expectedCount) in cases) {
        final presets = Utils.computeSimulcastPresets(
          dimensions: dimensions,
          original: VideoParameters(
            dimensions: dimensions,
            encoding: const VideoEncoding(maxBitrate: 1000000, maxFramerate: 30),
          ),
          requestedPresets: const [],
          isScreenShare: false,
        );

        expect(presets, hasLength(expectedCount), reason: 'dimensions=$dimensions');
      }
    });

    test("presets that don't overshoot are passed through unchanged", () {
      const original = VideoParameters(
        dimensions: VideoDimensions(1920, 1080),
        encoding: VideoEncoding(maxBitrate: 5000000, maxFramerate: 30),
      );

      final presets = Utils.computeSimulcastPresets(
        dimensions: const VideoDimensions(1920, 1080),
        original: original,
        requestedPresets: const [
          VideoParametersPresets.h360_169,
          VideoParametersPresets.h720_169,
        ],
        isScreenShare: false,
      );

      expect(presets, hasLength(3));
      expect(presets[0], VideoParametersPresets.h360_169);
      expect(presets[1], VideoParametersPresets.h720_169);
      expect(presets[2], original);
    });

    test('clamped layer carries forward per-layer priorities', () {
      const prioritized = VideoParameters(
        dimensions: VideoDimensions(1280, 720),
        encoding: VideoEncoding(
          maxBitrate: 1700000,
          maxFramerate: 30,
          bitratePriority: Priority.high,
          networkPriority: Priority.high,
        ),
      );

      final presets = Utils.computeSimulcastPresets(
        dimensions: const VideoDimensions(1280, 720),
        original: const VideoParameters(
          dimensions: VideoDimensions(1280, 720),
          encoding: VideoEncoding(maxBitrate: 1500000, maxFramerate: 24),
        ),
        requestedPresets: const [
          VideoParametersPresets.h360_169,
          prioritized,
        ],
        isScreenShare: false,
      );

      expect(presets, hasLength(3));
      expect(presets[1].encoding?.maxFramerate, 24);
      expect(presets[1].encoding?.maxBitrate, 1500000);
      expect(presets[1].encoding?.bitratePriority, Priority.high);
      expect(presets[1].encoding?.networkPriority, Priority.high);
    });

    test('computed encodings use clamped presets', () {
      final encodings = Utils.computeVideoEncodings(
        isScreenShare: false,
        dimensions: const VideoDimensions(1280, 720),
        options: const VideoPublishOptions(
          videoEncoding: VideoEncoding(maxBitrate: 1500000, maxFramerate: 24),
          videoSimulcastLayers: [
            VideoParametersPresets.h720_169,
            VideoParametersPresets.h360_169,
          ],
        ),
      );

      expect(encodings, hasLength(3));
      expect(encodings![1].rid, 'h');
      expect(encodings[1].maxFramerate, 24);
      expect(encodings[1].maxBitrate, 1500000);
      expect(encodings[1].scaleResolutionDownBy, 1);
    });
  });

  group('screen share simulcast encodings', () {
    test('screen share preset bitrates match common SDK presets', () {
      expect(VideoParametersPresets.screenShareH720FPS5.encoding?.maxBitrate, 800000);
      expect(VideoParametersPresets.screenShareH1080FPS30.encoding?.maxBitrate, 5000000);
    });

    test('default lower layer follows top layer fps and priorities', () {
      final encodings = Utils.computeVideoEncodings(
        isScreenShare: true,
        dimensions: const VideoDimensions(1920, 1080),
        options: const VideoPublishOptions(
          screenShareEncoding: VideoEncoding(
            maxBitrate: 2500000,
            maxFramerate: 15,
            bitratePriority: Priority.high,
            networkPriority: Priority.high,
          ),
        ),
      );

      expect(encodings, hasLength(2));

      final lowLayer = encodings![0];
      expect(lowLayer.rid, 'q');
      expect(lowLayer.scaleResolutionDownBy, 2);
      expect(lowLayer.maxFramerate, 15);
      expect(lowLayer.maxBitrate, 625000);
      expect(lowLayer.priority, rtc.RTCPriorityType.high);
      expect(lowLayer.networkPriority, rtc.RTCPriorityType.high);
    });

    test('default lower layer follows selected screen share preset', () {
      final encodings = Utils.computeVideoEncodings(
        isScreenShare: true,
        dimensions: const VideoDimensions(1920, 1080),
      );

      expect(encodings, hasLength(2));

      final lowLayer = encodings![0];
      expect(lowLayer.rid, 'q');
      expect(lowLayer.scaleResolutionDownBy, 2);
      expect(lowLayer.maxFramerate, 15);
      expect(lowLayer.maxBitrate, 625000);

      final topLayer = encodings[1];
      expect(topLayer.rid, 'h');
      expect(topLayer.scaleResolutionDownBy, 1);
      expect(topLayer.maxFramerate, 15);
      expect(topLayer.maxBitrate, 2500000);
    });
  });

  group('backup codec encodings', () {
    List<rtc.RTCRtpEncoding>? backupEncodings(LocalVideoTrack track, BackupVideoCodec backup) =>
        Utils.computeTrackBackupEncodings(track, backup, dimensions: Utils.capturedDimensions(track));

    LocalVideoTrack cameraTrack() => LocalVideoTrack(
      TrackSource.camera,
      FakeMediaStream('camera-stream'),
      FakeMediaStreamTrack(id: 'camera-1', kind: 'video'),
      const CameraCaptureOptions(params: VideoParametersPresets.h720_169),
    );

    LocalVideoTrack screenShareTrack({
      VideoParameters params = VideoParametersPresets.screenShareH1080FPS15,
      double? maxFrameRate,
      Map<String, dynamic> settings = const {},
    }) => LocalVideoTrack(
      TrackSource.screenShareVideo,
      FakeMediaStream('screen-stream'),
      FakeMediaStreamTrack(id: 'screen-1', kind: 'video', settings: settings),
      ScreenShareCaptureOptions(params: params, maxFrameRate: maxFrameRate),
    );

    void expectSingle(List<rtc.RTCRtpEncoding>? encodings, VideoEncoding expected) {
      expect(encodings, hasLength(1));
      expect(encodings!.single.maxBitrate, expected.maxBitrate);
      expect(encodings.single.maxFramerate, expected.maxFramerate);
    }

    test('caps a single stream by its dimensions when no encoding is set', () {
      final encodings = backupEncodings(cameraTrack(), const BackupVideoCodec(simulcast: false));

      expectSingle(encodings, VideoParametersPresets.h720_169.encoding!);
      final layers = Utils.computeVideoLayers(VideoDimensionsPresets.h720_169, encodings, false);
      expect(layers.single.bitrate, VideoParametersPresets.h720_169.encoding!.maxBitrate);
    });

    test('caps a single-stream screen share with the screen share presets', () {
      expectSingle(
        backupEncodings(screenShareTrack(), const BackupVideoCodec(simulcast: false)),
        VideoParametersPresets.screenShareH1080FPS15.encoding!,
      );
    });

    test('does not cap a screen share below its capture frame rate', () {
      const backup = BackupVideoCodec(simulcast: false);
      const fps5 = VideoParametersPresets.screenShareH720FPS5;
      const fps15 = VideoParametersPresets.screenShareH720FPS15;

      expectSingle(backupEncodings(screenShareTrack(params: fps5), backup), fps5.encoding!);
      expectSingle(backupEncodings(screenShareTrack(params: fps15), backup), fps15.encoding!);
      // maxFrameRate overrides the frame rate of the capture preset
      expectSingle(backupEncodings(screenShareTrack(params: fps5, maxFrameRate: 15), backup), fps15.encoding!);
      // without any configured frame rate the capture asks for 30 fps
      const noRate = VideoParameters(dimensions: VideoDimensionsPresets.h720_169);
      expectSingle(
        backupEncodings(screenShareTrack(params: noRate), backup),
        VideoParametersPresets.screenShareH1080FPS30.encoding!,
      );
    });

    test('uses the captured dimensions where the platform reports them', () {
      final track = screenShareTrack(settings: {'width': 2560, 'height': 1440});
      final dimensions = Utils.capturedDimensions(track, readSettings: true);

      expect(dimensions, const VideoDimensions(2560, 1440));
      expect(Utils.capturedDimensions(track, readSettings: false), VideoDimensionsPresets.h1080_169);
      expect(Utils.capturedDimensions(screenShareTrack(), readSettings: true), VideoDimensionsPresets.h1080_169);
      expectSingle(
        Utils.computeTrackBackupEncodings(track, const BackupVideoCodec(simulcast: false), dimensions: dimensions),
        VideoParametersPresets.screenShareH1080FPS30.encoding!,
      );
    });

    test('keeps an explicit encoding', () {
      const encoding = VideoEncoding(maxBitrate: 432 * 1000, maxFramerate: 12);
      const backup = BackupVideoCodec(simulcast: false, encoding: encoding);

      expectSingle(backupEncodings(cameraTrack(), backup), encoding);
      expectSingle(backupEncodings(screenShareTrack(), backup), encoding);
    });

    test('keeps the simulcast layers of a simulcast backup', () {
      final encodings = backupEncodings(cameraTrack(), const BackupVideoCodec())!;

      expect(encodings.map((e) => e.rid), ['q', 'h', 'f']);
      expect(encodings.last.maxBitrate, VideoParametersPresets.h720_169.encoding!.maxBitrate);
    });
  });

  group('redactingAccessToken', () {
    // On web the token rides in the query string, because browsers cannot set headers on a
    // WebSocket. Logging the URL verbatim would write a usable credential to the app's logs.
    test('masks the token but keeps the other parameters', () {
      final uri = Uri.parse(
        'wss://example.livekit.cloud/rtc'
        '?access_token=secret-jwt&auto_subscribe=1&sdk=flutter',
      );

      final redacted = uri.redactingAccessToken;

      expect(redacted.queryParameters['access_token'], '<redacted>');
      expect(redacted.toString(), isNot(contains('secret-jwt')));
      // The rest of the URL is untouched, so the log line stays useful.
      expect(redacted.queryParameters['auto_subscribe'], '1');
      expect(redacted.queryParameters['sdk'], 'flutter');
      expect(redacted.scheme, 'wss');
      expect(redacted.host, 'example.livekit.cloud');
      expect(redacted.path, '/rtc');
    });

    test('leaves a url without the parameter unchanged', () {
      // Native builds authenticate with a Bearer header, so there is nothing to mask.
      final uri = Uri.parse('wss://example.livekit.cloud/rtc?auto_subscribe=1');

      expect(uri.redactingAccessToken, uri);
    });

    test('masks an empty token value', () {
      final uri = Uri.parse('wss://example.livekit.cloud/rtc?access_token=');

      expect(uri.redactingAccessToken.queryParameters['access_token'], '<redacted>');
    });
  });

  group('redactingAccessTokenIn', () {
    test('masks every copy of the token in the text', () {
      final uri = Uri.parse('https://example.com/rtc/validate?access_token=secret-jwt&auto_subscribe=1');

      expect(
        uri.redactingAccessTokenIn('could not reach $uri, retried $uri'),
        'could not reach https://example.com/rtc/validate?access_token=<redacted>&auto_subscribe=1, '
        'retried https://example.com/rtc/validate?access_token=<redacted>&auto_subscribe=1',
      );
    });

    test('masks the whole encoded token when the plain token is its start', () {
      // 'secret%' is encoded as 'secret%25' in the URL.
      final uri = Uri.https('example.com', '/rtc/validate', {'access_token': 'secret%'});

      expect(uri.redactingAccessTokenIn('$uri'), 'https://example.com/rtc/validate?access_token=<redacted>');
    });

    test('masks a token whose space is encoded as %20', () {
      final uri = Uri.parse('https://example.com/rtc/validate?access_token=a%20b');

      expect(uri.redactingAccessTokenIn('$uri'), 'https://example.com/rtc/validate?access_token=<redacted>');
    });

    test('leaves the text as it is when the URL has no token', () {
      final uri = Uri.parse('https://example.com/rtc/validate?auto_subscribe=1');

      expect(uri.redactingAccessTokenIn('could not reach $uri'), 'could not reach $uri');
    });
  });
}
