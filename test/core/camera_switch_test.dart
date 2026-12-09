// Copyright 2026 LiveKit, Inc.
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

@TestOn('vm')
library;

import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:logging/logging.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/support/sdk_logger.dart' show telemetryLogBodyKey;
import '../mock/e2e_container.dart';
import '../mock/media_stream_mock.dart';
import '../mock/peerconnection_mock.dart';

/// A camera track whose restart fails with [error], or succeeds when it is null.
class _SwitchingTrack extends LocalVideoTrack {
  _SwitchingTrack(this.error)
    : super(
        TrackSource.camera,
        FakeMediaStream('stream'),
        FakeMediaStreamTrack(id: 'video', kind: 'video'),
        const CameraCaptureOptions(),
      );

  final Object? error;
  int restarts = 0;

  @override
  Future<void> restartTrack([LocalTrackOptions? options]) async {
    restarts++;
    if (error != null) throw error!;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<LogRecord> records;

  setUp(() {
    hierarchicalLoggingEnabled = true;
    final level = logger.level;
    logger.level = Level.ALL;
    addTearDown(() => logger.level = level);
    records = [];
    final listening = logger.onRecord.listen(records.add);
    addTearDown(listening.cancel);
  });

  /// Connects a Room whose default camera options are [options] and publishes [track] as its camera.
  Future<Room> roomWithCamera(CameraCaptureOptions options, LocalVideoTrack track) async {
    final container = E2EContainer(roomOptions: RoomOptions(defaultCameraCaptureOptions: options));
    addTearDown(container.dispose);
    await container.connectRoom();
    final participant = container.room.localParticipant!;
    final publication = LocalTrackPublication<LocalVideoTrack>(
      participant: participant,
      info: lk_models.TrackInfo(sid: 'TR_camera', type: lk_models.TrackType.VIDEO),
      track: track,
    );
    participant.addTrackPublication(publication);
    addTearDown(() => participant.trackPublications.remove('TR_camera'));
    return container.room;
  }

  const next = MediaDevice('next', 'Next camera', 'videoinput', null);
  const old = MediaDevice('old', 'Old', 'videoinput', null);
  const a = MediaDevice('a', 'A', 'videoinput', null);
  const b = MediaDevice('b', 'B', 'videoinput', null);
  const limit = Duration(seconds: 2);

  /// Answers the platform calls of a switch: device enumeration and a new camera stream per call.
  void mockWebrtc() {
    var streams = 0;
    const webrtc = MethodChannel('FlutterWebRTC.Method');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(webrtc, (call) async {
      if (call.method == 'getSources') return {'sources': <Object>[]};
      if (call.method != 'getUserMedia') return null;
      streams++;
      return {
        'streamId': 'stream-$streams',
        'audioTracks': <Object>[],
        'videoTracks': [
          {'id': 'camera-$streams', 'label': 'video', 'kind': 'video', 'enabled': true},
        ],
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(webrtc, null));
  }

  for (final original in [null, 'old']) {
    test('a failed switch from device $original rolls the options back and warns', () async {
      final saved = CameraCaptureOptions(deviceId: original, maxFrameRate: 15, cameraPosition: CameraPosition.back);
      final track = _SwitchingTrack(StateError('private camera text'));
      final room = await roomWithCamera(saved, track);
      records.clear();

      await room.setVideoInputDevice(next); // returns normally, as before

      expect(track.restarts, 1);
      final options = room.roomOptions.defaultCameraCaptureOptions;
      // The rollback is a copyWith, which cannot clear a device: from none, the options keep next.
      expect(options.deviceId, original ?? 'next');
      expect(options.maxFrameRate, 15);
      expect(options.cameraPosition, CameraPosition.back);
      final warnings = records.where((r) => r.level >= Level.WARNING).toList();
      expect(warnings, hasLength(1));
      expect(warnings.single.level, Level.WARNING);
      expect(warnings.single.message, 'Failed to switch camera to next: Bad state: private camera text');
      expect(warnings.single.zone?[telemetryLogBodyKey], 'Failed to switch camera (StateError)');
    });
  }

  test('a failed switch whose error cannot be formatted still rolls back and returns', () async {
    final track = _SwitchingTrack(_Unprintable());
    final room = await roomWithCamera(const CameraCaptureOptions(deviceId: 'old'), track);

    await room.setVideoInputDevice(next);

    expect(track.restarts, 1);
    expect(room.roomOptions.defaultCameraCaptureOptions.deviceId, 'old');
  });

  test('a switch that succeeds keeps the new device and logs no warning', () async {
    mockWebrtc();
    final track = _SwitchingTrack(null);
    final room = await roomWithCamera(const CameraCaptureOptions(deviceId: 'old', maxFrameRate: 15), track);
    records.clear();

    await room.setVideoInputDevice(next);

    expect(track.restarts, 1);
    expect(Hardware.instance.selectedVideoInput?.deviceId, 'next');
    expect(room.roomOptions.defaultCameraCaptureOptions.deviceId, 'next');
    expect(room.roomOptions.defaultCameraCaptureOptions.maxFrameRate, 15);
    expect(records.where((r) => r.level >= Level.WARNING), isEmpty);
  });

  for (final nestedDevice in [b, old]) {
    test('a track processor that awaits a switch to ${nestedDevice.deviceId} during the restart completes', () async {
      mockWebrtc();
      Hardware.instance.selectedVideoInput = old;
      final processor = _SwitchingProcessor(nestedDevice);
      final track = await LocalVideoTrack.createCameraTrack(
        CameraCaptureOptions(deviceId: 'old', processor: processor),
      );
      track.transceiver = MockRtpTransceiver(MockRtpSender(track.mediaStreamTrack));
      addTearDown(track.dispose);
      final room = await roomWithCamera(const CameraCaptureOptions(deviceId: 'old'), track);
      processor.room = room;
      records.clear();

      await room.setVideoInputDevice(a).timeout(limit);

      expect(processor.restarts, 2);
      expect(records.where((r) => r.level >= Level.WARNING), isEmpty);
    });
  }
}

/// An error whose text cannot be formatted.
class _Unprintable {
  @override
  String toString() => throw StateError('unprintable');
}

/// A processor whose first restart selects [device] on [room] and waits for that switch.
class _SwitchingProcessor implements TrackProcessor<VideoProcessorOptions> {
  _SwitchingProcessor(this.device);
  final MediaDevice device;
  late Room room;
  int restarts = 0;

  @override
  Future<void> restart(VideoProcessorOptions options) async {
    if (++restarts == 1) await room.setVideoInputDevice(device);
  }

  @override
  String get name => 'switching';
  @override
  rtc.MediaStreamTrack? get processedTrack => null;
  @override
  Future<void> init(VideoProcessorOptions options) async {}
  @override
  Future<void> destroy() async {}
  @override
  Future<void> onPublish(Room room) async {}
  @override
  Future<void> onUnpublish() async {}
}
