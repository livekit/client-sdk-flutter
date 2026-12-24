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

// The FEC tests need flutter_webrtc's native sender, which it does not export.
// ignore_for_file: implementation_imports

@Timeout(Duration(seconds: 10))
library;

import 'dart:async';

import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:flutter_webrtc/src/native/rtc_dtmf_sender_impl.dart';
import 'package:flutter_webrtc/src/native/rtc_rtp_sender_impl.dart';
import 'package:mockito/mockito.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/support/native.dart';
import 'package:livekit_client/src/support/webrtc_initialize_options.dart';
import 'package:livekit_client/src/types/fec_protection.dart';
import '../mock/e2e_container.dart';
import '../mock/mediastream_mock.dart';
import '../mock/peerconnection_mock.dart';

const _peerConnectionId = 'pc-fec';
const _flexFec = 'video/flexfec-03';

/// The video receive codecs, in the order WebRTC reports them.
const _videoCodecs = [
  {'mimeType': 'video/VP8', 'clockRate': 90000},
  {'mimeType': 'video/rtx', 'clockRate': 90000},
  {'mimeType': 'video/VP9', 'clockRate': 90000, 'sdpFmtpLine': 'profile-id=0'},
  {'mimeType': 'video/H264', 'clockRate': 90000, 'sdpFmtpLine': 'profile-level-id=42e01f'},
  {'mimeType': 'video/red', 'clockRate': 90000},
  {'mimeType': 'video/ulpfec', 'clockRate': 90000},
  {'mimeType': 'video/flexfec-03', 'clockRate': 90000, 'sdpFmtpLine': 'repair-window=10000000'},
];

/// A transceiver whose sender is a native one, so FEC protection reaches the platform channel, and which records
/// the codec preferences set on it.
class _RecordingTransceiver extends Mock implements rtc.RTCRtpTransceiver {
  _RecordingTransceiver(this.sender, this.kind);

  @override
  final RTCRtpSenderNative sender;

  final rtc.RTCRtpMediaType? kind;

  /// Lowercase MIME types of the last codec preferences set, null if none were set.
  List<String>? codecPreferences;

  @override
  Future<void> setCodecPreferences(List<rtc.RTCRtpCodecCapability> codecs) async {
    codecPreferences = codecs.map((c) => c.mimeType.toLowerCase()).toList();
  }
}

class _FecPeerConnection extends MockPeerConnection {
  static final created = <_RecordingTransceiver>[];

  static Future<rtc.RTCPeerConnection> create(
    Map<String, dynamic> configuration, [
    Map<String, dynamic>? constraints,
  ]) async => _FecPeerConnection();

  @override
  Future<rtc.RTCRtpTransceiver> addTransceiver({
    rtc.MediaStreamTrack? track,
    rtc.RTCRtpMediaType? kind,
    rtc.RTCRtpTransceiverInit? init,
  }) async {
    final senderId = 'sender-${created.length}';
    final transceiver = _RecordingTransceiver(
      RTCRtpSenderNative(
        senderId,
        track,
        RTCDTMFSenderNative(_peerConnectionId, senderId),
        rtc.RTCRtpParameters(encodings: init?.sendEncodings),
        false,
        _peerConnectionId,
      ),
      kind,
    );
    created.add(transceiver);
    return transceiver;
  }
}

LocalVideoTrack _videoTrack() => LocalVideoTrack(
  TrackSource.camera,
  FakeMediaStream('video-stream'),
  FakeMediaStreamTrack(id: 'video-1', kind: 'video'),
  const CameraCaptureOptions(),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const webrtcChannel = MethodChannel('FlutterWebRTC.Method');

  group('FecProtection.toRTCType', () {
    test('maps every preset to the sender policy', () {
      expect(
        FecProtection.disabled.toRTCType(),
        const rtc.RTCRtpFecProtection(mode: rtc.RTCFecProtectionMode.disabled),
      );
      expect(
        FecProtection.adaptive.toRTCType(),
        const rtc.RTCRtpFecProtection(mode: rtc.RTCFecProtectionMode.adaptive),
      );
      expect(
        const FecProtection.fixed(FecProtectionLevel.low).toRTCType(),
        const rtc.RTCRtpFecProtection(mode: rtc.RTCFecProtectionMode.fixed, protectionFactor: 0.15),
      );
      expect(
        const FecProtection.fixed(FecProtectionLevel.medium).toRTCType(),
        const rtc.RTCRtpFecProtection(mode: rtc.RTCFecProtectionMode.fixed, protectionFactor: 0.25),
      );
      expect(
        const FecProtection.fixed(FecProtectionLevel.high).toRTCType(),
        const rtc.RTCRtpFecProtection(mode: rtc.RTCFecProtectionMode.fixed, protectionFactor: 0.35),
      );
      expect(
        const FecProtection.minimum(FecProtectionLevel.medium).toRTCType(),
        const rtc.RTCRtpFecProtection(mode: rtc.RTCFecProtectionMode.minimum, protectionFactor: 0.25),
      );
    });
  });

  group('VideoPublishOptions.fecProtection', () {
    test('defaults to adaptive', () {
      expect(const VideoPublishOptions().fecProtection, FecProtection.adaptive);
    });

    test('is kept and replaced by copyWith', () {
      const options = VideoPublishOptions(fecProtection: FecProtection.adaptive);
      expect(options.copyWith(simulcast: false).fecProtection, FecProtection.adaptive);
      expect(
        options.copyWith(fecProtection: const FecProtection.fixed(FecProtectionLevel.low)).fecProtection,
        const FecProtection.fixed(FecProtectionLevel.low),
      );
      expect(options.toString(), contains('fecProtection: FecProtection(mode: adaptive'));
    });
  });

  group('enableFlexFec', () {
    test('is passed to WebRTC only when enabled', () {
      Map<String, dynamic> options({required bool enableFlexFec}) => liveKitWebRTCInitializeOptions(
        bypassVoiceProcessing: false,
        initialAudioSessionOptions: null,
        includeAndroidAudioConfiguration: false,
        enableFlexFec: enableFlexFec,
      );
      expect(options(enableFlexFec: true), {'enableFlexFec': true});
      expect(options(enableFlexFec: false), isEmpty);
    });

    test('is enabled by LiveKitClient.initialize by default', () async {
      final initializeOptions = <Map<dynamic, dynamic>>[];
      messenger.setMockMethodCallHandler(webrtcChannel, (call) async {
        if (call.method == 'initialize') {
          initializeOptions.add((call.arguments as Map)['options'] as Map);
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(webrtcChannel, null));

      // WebRTC initializes once per process, so reset that between the calls.
      rtc.WebRTC.initialized = false;
      await LiveKitClient.initialize();
      rtc.WebRTC.initialized = false;
      await LiveKitClient.initialize(enableFlexFec: false);
      rtc.WebRTC.initialized = false;

      expect(initializeOptions, hasLength(2), reason: 'the tests run on a desktop platform');
      expect(initializeOptions.first['enableFlexFec'], isTrue);
      expect(initializeOptions.last.containsKey('enableFlexFec'), isFalse);
    });
  });

  group('publishing', () {
    late E2EContainer container;

    /// The arguments of every rtpSenderSetFecProtection call, in order.
    late List<Map<dynamic, dynamic>> fecCalls;

    /// Makes rtpSenderSetFecProtection fail the way a platform error does.
    late bool failFecCalls;

    /// Makes reading the codec capabilities fail, so no backup codec sender can be created.
    late bool failCapabilities;

    Future<void> connect([RoomOptions roomOptions = const RoomOptions()]) async {
      container = E2EContainer(roomOptions: roomOptions, peerConnectionCreate: _FecPeerConnection.create);
      // Answer every AddTrackRequest the way the server does.
      final forward = container.wsConnector.onSend;
      container.wsConnector.onSend = (data) {
        forward?.call(data);
        final lk_rtc.SignalRequest request;
        try {
          request = lk_rtc.SignalRequest.fromBuffer(data);
        } catch (_) {
          return;
        }
        if (!request.hasAddTrack()) return;
        final addTrack = request.addTrack;
        // Answer after the request has been registered, as a server does.
        scheduleMicrotask(() {
          container.wsConnector.onData(
            lk_rtc.SignalResponse(
              trackPublished: lk_rtc.TrackPublishedResponse(
                cid: addTrack.cid,
                track: lk_models.TrackInfo(
                  sid: addTrack.sid.isNotEmpty ? addTrack.sid : 'TR_${addTrack.cid}',
                  type: addTrack.type,
                  source: addTrack.source,
                ),
              ),
            ).writeToBuffer(),
          );
        });
      };
      await container.connectRoom();
    }

    setUp(() async {
      _FecPeerConnection.created.clear();
      fecCalls = [];
      failFecCalls = false;
      failCapabilities = false;
      messenger.setMockMethodCallHandler(webrtcChannel, (call) async {
        switch (call.method) {
          case 'getRtpReceiverCapabilities':
            if (failCapabilities) {
              throw PlatformException(code: 'getRtpReceiverCapabilitiesFailed');
            }
            return <String, dynamic>{
              'codecs': (call.arguments as Map)['kind'] == 'video'
                  ? _videoCodecs
                  : [
                      {'mimeType': 'audio/opus', 'clockRate': 48000, 'channels': 2},
                    ],
              'headerExtensions': <dynamic>[],
              'fecMechanisms': <dynamic>[],
            };
          case 'rtpSenderSetParameters':
            return <String, dynamic>{'result': true};
          case 'rtpSenderSetFecProtection':
            fecCalls.add(call.arguments as Map<dynamic, dynamic>);
            if (failFecCalls) {
              throw PlatformException(code: 'rtpSenderSetFecProtectionFailed', message: 'setParameters failed');
            }
            return null;
          case 'getUserMedia':
            return <String, dynamic>{
              'streamId': 'audio-stream',
              'audioTracks': [
                <String, dynamic>{'id': 'mic-1', 'label': 'mic', 'kind': 'audio', 'enabled': true},
              ],
              'videoTracks': <dynamic>[],
            };
        }
        return null;
      });
      messenger.setMockMethodCallHandler(Native.channel, (call) async => true);
      await connect();
    });

    tearDown(() async {
      await container.dispose();
      messenger.setMockMethodCallHandler(webrtcChannel, null);
      messenger.setMockMethodCallHandler(Native.channel, null);
    });

    /// Connects a new room with [roomOptions], replacing the one [setUp] connected.
    Future<void> reconnectWith(RoomOptions roomOptions) async {
      await container.dispose();
      resetMockDataChannels();
      _FecPeerConnection.created.clear();
      await connect(roomOptions);
    }

    LocalParticipant participant() => container.room.localParticipant!;

    _RecordingTransceiver transceiverOf(rtc.RTCRtpSender? sender) =>
        _FecPeerConnection.created.singleWhere((t) => t.sender == sender);

    /// The protection set last on the sender with [senderId], as sent over the platform channel.
    Map<dynamic, dynamic>? protectionOf(String senderId) =>
        fecCalls.lastWhere((c) => c['rtpSenderId'] == senderId, orElse: () => {})['fecProtection'] as Map?;

    test('applies the protection to a single-stream sender, which keeps offering FlexFEC', () async {
      final pub = await participant().publishVideoTrack(
        _videoTrack(),
        publishOptions: const VideoPublishOptions(
          simulcast: false,
          fecProtection: FecProtection.fixed(FecProtectionLevel.high),
          backupVideoCodec: BackupVideoCodec(enabled: false),
        ),
      );
      final sender = pub.track!.sender!;

      expect(protectionOf(sender.senderId), {'mode': 'fixed', 'protectionFactor': 0.35});
      expect(transceiverOf(sender).codecPreferences, contains(_flexFec));
    });

    test('applies adaptive protection by default', () async {
      final pub = await participant().publishVideoTrack(
        _videoTrack(),
        publishOptions: const VideoPublishOptions(simulcast: false),
      );

      expect(protectionOf(pub.track!.sender!.senderId), {'mode': 'adaptive', 'protectionFactor': 0.0});
      expect(transceiverOf(pub.track!.sender).codecPreferences, contains(_flexFec));
      expect(pub.fecProtection, FecProtection.adaptive);
    });

    test('keeps FlexFEC for a simulcast sender', () async {
      final pub = await participant().publishVideoTrack(
        _videoTrack(),
        publishOptions: const VideoPublishOptions(fecProtection: FecProtection.adaptive),
      );
      final sender = pub.track!.sender!;
      expect(sender.parameters.encodings!.length, greaterThan(1), reason: 'the track should be simulcast');

      expect(transceiverOf(sender).codecPreferences, contains(_flexFec));
    });

    test('keeps FlexFEC for SVC, which sends a single encoding', () async {
      final pub = await participant().publishVideoTrack(
        _videoTrack(),
        publishOptions: const VideoPublishOptions(
          videoCodec: 'vp9',
          fecProtection: FecProtection.minimum(FecProtectionLevel.low),
          backupVideoCodec: BackupVideoCodec(enabled: false),
        ),
      );
      final sender = pub.track!.sender!;
      expect(sender.parameters.encodings, hasLength(1));

      expect(transceiverOf(sender).codecPreferences, contains(_flexFec));
      expect(protectionOf(sender.senderId), {'mode': 'minimum', 'protectionFactor': 0.15});
    });

    test('sends a default backup codec of a single-stream track as a single stream with FlexFEC', () async {
      // The default backup has simulcast on. It follows the primary track, so
      // with simulcast off it is one encoding and keeps flexfec-03.
      final pub = await participant().publishVideoTrack(
        _videoTrack(),
        publishOptions: const VideoPublishOptions(
          videoCodec: 'vp9',
          simulcast: false,
          fecProtection: FecProtection.fixed(FecProtectionLevel.medium),
        ),
      );

      await participant().publishAdditionalCodecForPublication(pub, 'vp8');
      final backupSender = pub.track!.simulcastCodecs['vp8']!.sender!;

      expect(backupSender.parameters.encodings!.length, 1, reason: 'the backup should be a single stream');
      final expected = VideoParametersPresets.h720_169.encoding!;
      expect(backupSender.parameters.encodings!.single.maxBitrate, expected.maxBitrate);
      expect(backupSender.parameters.encodings!.single.maxFramerate, expected.maxFramerate);
      expect(protectionOf(backupSender.senderId), {'mode': 'fixed', 'protectionFactor': 0.25});
      expect(transceiverOf(backupSender).codecPreferences, contains(_flexFec));
    });

    test('applies the protection to a backup codec sender', () async {
      final pub = await participant().publishVideoTrack(
        _videoTrack(),
        publishOptions: const VideoPublishOptions(
          videoCodec: 'h264',
          simulcast: false,
          fecProtection: FecProtection.fixed(FecProtectionLevel.medium),
          backupVideoCodec: BackupVideoCodec(codec: 'vp8', simulcast: false),
        ),
      );

      await participant().publishAdditionalCodecForPublication(pub, 'vp8');
      final backupSender = pub.track!.simulcastCodecs['vp8']!.sender!;

      expect(protectionOf(backupSender.senderId), {'mode': 'fixed', 'protectionFactor': 0.25});
      expect(transceiverOf(backupSender).codecPreferences, contains(_flexFec));
    });

    test('publishes a backup codec again after its sender could not be created', () async {
      final pub = await participant().publishVideoTrack(
        _videoTrack(),
        publishOptions: const VideoPublishOptions(videoCodec: 'vp9'),
      );
      final track = pub.track!;
      final vp8Requested = [
        lk_rtc.SubscribedCodec(
          codec: 'vp8',
          qualities: [lk_rtc.SubscribedQuality(quality: lk_models.VideoQuality.HIGH, enabled: true)],
        ),
      ];

      failCapabilities = true;
      await expectLater(participant().publishAdditionalCodecForPublication(pub, 'vp8'), throwsA(anything));
      expect(await track.setPublishingCodecs(vp8Requested, track), ['vp8'], reason: 'the codec is still missing');

      failCapabilities = false;
      await participant().publishAdditionalCodecForPublication(pub, 'vp8');
      expect(track.simulcastCodecs['vp8']!.sender, isNotNull);
      expect(await track.setPublishingCodecs(vp8Requested, track), isEmpty);
    });

    test('keeps FlexFEC for a simulcast backup codec sender', () async {
      // A simulcast backup keeps flexfec-03 too: the stripping only applies to
      // rooms without enableFlexFec.
      final pub = await participant().publishVideoTrack(
        _videoTrack(),
        publishOptions: const VideoPublishOptions(
          videoCodec: 'vp9',
          simulcast: true,
          fecProtection: FecProtection.fixed(FecProtectionLevel.medium),
          backupVideoCodec: BackupVideoCodec(codec: 'vp8', simulcast: true),
        ),
      );

      await participant().publishAdditionalCodecForPublication(pub, 'vp8');
      final backupSender = pub.track!.simulcastCodecs['vp8']!.sender!;

      expect(backupSender.parameters.encodings!.length, greaterThan(1), reason: 'the backup should be simulcast');
      expect(transceiverOf(backupSender).codecPreferences, contains(_flexFec));
      expect(transceiverOf(pub.track!.sender).codecPreferences, contains(_flexFec));
    });

    test('applies the protection again when the track is republished', () async {
      final pub = await participant().publishVideoTrack(
        _videoTrack(),
        publishOptions: const VideoPublishOptions(
          simulcast: false,
          fecProtection: FecProtection.adaptive,
          backupVideoCodec: BackupVideoCodec(enabled: false),
        ),
      );
      final track = pub.track!;
      final firstSender = track.sender!;

      await participant().rePublishAllTracks();

      final secondSender = track.sender!;
      expect(secondSender.senderId, isNot(firstSender.senderId));
      expect(protectionOf(secondSender.senderId), {'mode': 'adaptive', 'protectionFactor': 0.0});
    });

    test('leaves audio senders alone', () async {
      final pub = await participant().publishAudioTrack(await LocalAudioTrack.create());

      expect(pub.track!.sender, isNotNull);
      expect(fecCalls, isEmpty);
      expect(transceiverOf(pub.track!.sender).codecPreferences, isNull);
    });

    test('publishes when the platform fails to set the protection', () async {
      failFecCalls = true;

      final pub = await participant().publishVideoTrack(
        _videoTrack(),
        publishOptions: const VideoPublishOptions(
          simulcast: false,
          fecProtection: FecProtection.adaptive,
          backupVideoCodec: BackupVideoCodec(enabled: false),
        ),
      );

      expect(pub.track!.sender, isNotNull);
      expect(fecCalls, hasLength(1));
    });

    group('LocalTrackPublication.setFecProtection', () {
      Future<LocalTrackPublication<LocalVideoTrack>> publishSingleStream() => participant().publishVideoTrack(
        _videoTrack(),
        publishOptions: const VideoPublishOptions(
          videoCodec: 'h264',
          simulcast: false,
          backupVideoCodec: BackupVideoCodec(codec: 'vp8', simulcast: false),
        ),
      );

      test('switches the protection of every sender without a new transceiver', () async {
        final pub = await publishSingleStream();
        await participant().publishAdditionalCodecForPublication(pub, 'vp8');
        final sender = pub.track!.sender!;
        final backupSender = pub.track!.simulcastCodecs['vp8']!.sender!;
        final transceivers = _FecPeerConnection.created.length;

        await pub.setFecProtection(const FecProtection.fixed(FecProtectionLevel.high));
        expect(protectionOf(sender.senderId), {'mode': 'fixed', 'protectionFactor': 0.35});
        expect(protectionOf(backupSender.senderId), {'mode': 'fixed', 'protectionFactor': 0.35});
        expect(pub.fecProtection, const FecProtection.fixed(FecProtectionLevel.high));

        await pub.setFecProtection(const FecProtection.minimum(FecProtectionLevel.low));
        expect(protectionOf(sender.senderId), {'mode': 'minimum', 'protectionFactor': 0.15});

        await pub.setFecProtection(FecProtection.disabled);
        expect(protectionOf(sender.senderId), {'mode': 'disabled', 'protectionFactor': 0.0});
        expect(protectionOf(backupSender.senderId), {'mode': 'disabled', 'protectionFactor': 0.0});

        await pub.setFecProtection(FecProtection.adaptive);
        expect(protectionOf(sender.senderId), {'mode': 'adaptive', 'protectionFactor': 0.0});

        expect(_FecPeerConnection.created, hasLength(transceivers), reason: 'switching must not renegotiate');
      });

      test('keeps the switched protection when the track is republished', () async {
        final pub = await publishSingleStream();
        final track = pub.track!;
        await pub.setFecProtection(const FecProtection.fixed(FecProtectionLevel.medium));
        expect(track.lastPublishOptions?.fecProtection, const FecProtection.fixed(FecProtectionLevel.medium));
        expect(track.lastPublishOptions?.videoCodec, 'h264', reason: 'the other publish options are kept');

        final firstSender = track.sender!;
        await participant().rePublishAllTracks();

        final secondSender = track.sender!;
        expect(secondSender.senderId, isNot(firstSender.senderId));
        expect(protectionOf(secondSender.senderId), {'mode': 'fixed', 'protectionFactor': 0.25});
      });

      test('throws for audio tracks', () async {
        final pub = await participant().publishAudioTrack(await LocalAudioTrack.create());

        await expectLater(pub.setFecProtection(FecProtection.adaptive), throwsUnsupportedError);
        expect(pub.fecProtection, FecProtection.disabled);
        expect(fecCalls, isEmpty);
      });
    });

    group('with FlexFEC disabled in the room options', () {
      setUp(() async {
        await reconnectWith(const RoomOptions(enableFlexFec: false));
      });

      test('does not offer FlexFEC and sends no repair packets', () async {
        final pub = await participant().publishVideoTrack(
          _videoTrack(),
          publishOptions: const VideoPublishOptions(
            simulcast: false,
            fecProtection: FecProtection.fixed(FecProtectionLevel.high),
            backupVideoCodec: BackupVideoCodec(enabled: false),
          ),
        );
        final sender = pub.track!.sender!;

        expect(transceiverOf(sender).codecPreferences, isNot(contains(_flexFec)));
        expect(transceiverOf(sender).codecPreferences, contains('video/vp8'));
        expect(protectionOf(sender.senderId), {'mode': 'disabled', 'protectionFactor': 0.0});
        expect(pub.fecProtection, FecProtection.disabled);
      });

      test('does not offer FlexFEC for a backup codec', () async {
        final pub = await participant().publishVideoTrack(
          _videoTrack(),
          publishOptions: const VideoPublishOptions(
            videoCodec: 'h264',
            simulcast: false,
            backupVideoCodec: BackupVideoCodec(codec: 'vp8', simulcast: false),
          ),
        );
        await participant().publishAdditionalCodecForPublication(pub, 'vp8');
        final backupSender = pub.track!.simulcastCodecs['vp8']!.sender!;

        expect(transceiverOf(backupSender).codecPreferences, isNot(contains(_flexFec)));
        expect(protectionOf(backupSender.senderId), {'mode': 'disabled', 'protectionFactor': 0.0});
      });

      test('ignores setFecProtection', () async {
        final pub = await participant().publishVideoTrack(
          _videoTrack(),
          publishOptions: const VideoPublishOptions(
            simulcast: false,
            backupVideoCodec: BackupVideoCodec(enabled: false),
          ),
        );
        final calls = fecCalls.length;

        await pub.setFecProtection(const FecProtection.fixed(FecProtectionLevel.high));

        expect(fecCalls, hasLength(calls));
        expect(pub.fecProtection, FecProtection.disabled);
      });
    });
  });
}
