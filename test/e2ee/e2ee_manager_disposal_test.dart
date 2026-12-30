// Copyright 2026 itswork-app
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

// ignore_for_file: invalid_use_of_internal_member, implementation_imports

import 'dart:async';

import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:flutter_webrtc/src/native/rtc_rtp_sender_impl.dart' show RTCRtpSenderNative;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/core/engine.dart';
import 'package:livekit_client/src/core/signal_client.dart';
import 'package:livekit_client/src/e2ee/e2ee_manager.dart' show E2EEManagerLifecycle;
import 'package:livekit_client/src/support/region_url_provider.dart';
import 'package:livekit_client/src/support/websocket.dart';

/// Deterministic mock for `flutter_webrtc`'s `FlutterWebRTC.Method` channel
/// tracking exact 1:1 native allocations and disposals of KeyProvider,
/// DataPacketCryptor, and FrameCryptor without modifying the SDK or using reflection.
class _WebRtcCryptorChannelRecorder {
  static const MethodChannel _channel = MethodChannel('FlutterWebRTC.Method');

  int _seq = 0;
  final Set<String> activeKeyProviders = <String>{};
  final Set<String> activeDataCryptors = <String>{};
  final Set<String> activeFrameCryptors = <String>{};
  final List<String> createdDataCryptors = <String>[];
  final List<String> disposedDataCryptors = <String>[];
  final List<String> createdFrameCryptors = <String>[];
  final List<String> disposedFrameCryptors = <String>[];
  final List<String> createdKeyProviders = <String>[];
  final List<String> disposedKeyProviders = <String>[];
  final Map<String, int> dataCryptorDisposeCallsById = <String, int>{};
  final Map<String, int> frameCryptorDisposeCallsById = <String, int>{};
  final Map<String, int> keyProviderDisposeCallsById = <String, int>{};
  final List<String> registeredFrameEventChannels = <String>[];

  Completer<void>? createDataCryptorGate;
  Object? createDataCryptorError;
  Completer<void>? createFrameCryptorGate;
  Object? createFrameCryptorError;
  Object? disposeDataCryptorError;

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, _handle);
  }

  void uninstall() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
    for (final ch in registeredFrameEventChannels) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        MethodChannel(ch),
        null,
      );
    }
    registeredFrameEventChannels.clear();
  }

  Future<void> emitFrameCryptorStateEvent(
    String frameCryptorId,
    String participantId,
    String state,
  ) async {
    final channelName = 'FlutterWebRTC/frameCryptorEvent$frameCryptorId';
    const codec = StandardMethodCodec();
    final envelope = codec.encodeSuccessEnvelope(<String, dynamic>{
      'event': 'frameCryptionStateChanged',
      'participantId': participantId,
      'state': state,
    });
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
      channelName,
      envelope,
      (_) {},
    );
  }

  Future<dynamic> _handle(MethodCall call) async {
    final args = Map<String, dynamic>.from(
      (call.arguments as Map?) ?? const <String, dynamic>{},
    );
    switch (call.method) {
      case 'frameCryptorFactoryCreateKeyProvider':
        final id = 'kp_${++_seq}';
        activeKeyProviders.add(id);
        createdKeyProviders.add(id);
        return <String, dynamic>{'keyProviderId': id};
      case 'keyProviderSetSharedKey':
      case 'keyProviderSetKey':
      case 'keyProviderSetSifTrailer':
        return <String, dynamic>{'result': true};
      case 'keyProviderDispose':
        final id = args['keyProviderId'] as String;
        keyProviderDisposeCallsById[id] = (keyProviderDisposeCallsById[id] ?? 0) + 1;
        activeKeyProviders.remove(id);
        disposedKeyProviders.add(id);
        return <String, dynamic>{'result': 'success'};
      case 'createDataPacketCryptor':
        if (createDataCryptorGate != null) {
          await createDataCryptorGate!.future;
        }
        if (createDataCryptorError != null) {
          throw PlatformException(
            code: 'createDataPacketCryptorFailed',
            message: createDataCryptorError.toString(),
          );
        }
        final id = 'dpc_${++_seq}';
        activeDataCryptors.add(id);
        createdDataCryptors.add(id);
        return <String, dynamic>{'dataCryptorId': id};
      case 'dataPacketCryptorEncrypt':
        final id = args['dataCryptorId'] as String;
        if (!activeDataCryptors.contains(id)) {
          throw PlatformException(
            code: 'dataPacketCryptorEncryptFailed',
            message: 'dataPacketCryptor not found',
          );
        }
        return <String, dynamic>{
          'data': Uint8List.fromList(<int>[1, 2, 3, 4]),
          'keyIndex': args['keyIndex'] as int? ?? 0,
          'iv': Uint8List(12),
        };
      case 'dataPacketCryptorDecrypt':
        final id = args['dataCryptorId'] as String;
        if (!activeDataCryptors.contains(id)) {
          throw PlatformException(
            code: 'dataPacketCryptorDecryptFailed',
            message: 'dataPacketCryptor not found',
          );
        }
        return <String, dynamic>{
          'data': Uint8List.fromList(<int>[9, 8, 7]),
        };
      case 'dataPacketCryptorDispose':
        final id = args['dataCryptorId'] as String;
        dataCryptorDisposeCallsById[id] = (dataCryptorDisposeCallsById[id] ?? 0) + 1;
        if (disposeDataCryptorError != null) {
          throw PlatformException(
            code: 'dataPacketCryptorDisposeFailed',
            message: disposeDataCryptorError.toString(),
          );
        }
        activeDataCryptors.remove(id);
        disposedDataCryptors.add(id);
        return null;
      case 'frameCryptorFactoryCreateFrameCryptor':
        if (createFrameCryptorGate != null) {
          await createFrameCryptorGate!.future;
        }
        if (createFrameCryptorError != null) {
          throw PlatformException(
            code: 'frameCryptorFactoryCreateFrameCryptorFailed',
            message: createFrameCryptorError.toString(),
          );
        }
        final id = 'fc_${++_seq}';
        activeFrameCryptors.add(id);
        createdFrameCryptors.add(id);
        final eventCh = 'FlutterWebRTC/frameCryptorEvent$id';
        registeredFrameEventChannels.add(eventCh);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          MethodChannel(eventCh),
          (MethodCall c) async => null,
        );
        return <String, dynamic>{'frameCryptorId': id};
      case 'frameCryptorSetEnabled':
        return <String, dynamic>{'result': args['enabled'] == true};
      case 'frameCryptorSetKeyIndex':
        return <String, dynamic>{'result': true};
      case 'frameCryptorGetKeyIndex':
        return <String, dynamic>{'keyIndex': 0};
      case 'frameCryptorDispose':
        final id = args['frameCryptorId'] as String;
        frameCryptorDisposeCallsById[id] = (frameCryptorDisposeCallsById[id] ?? 0) + 1;
        activeFrameCryptors.remove(id);
        disposedFrameCryptors.add(id);
        return <String, dynamic>{'result': 'success'};
      default:
        return null;
    }
  }
}

class _StubLiveKitEngine extends Engine {
  _StubLiveKitEngine({
    super.roomOptions = const RoomOptions(),
    this.connectAction,
  }) : super(
         connectOptions: const ConnectOptions(),
         signalClient: SignalClient(
           (
             Uri uri, {
             WebSocketEventHandlers? options,
             Map<String, String>? headers,
             NetworkOptions? networkOptions,
           }) async {
             throw ConnectException(
               'Stub WS should not connect',
               reason: ConnectionErrorReason.InternalError,
             );
           },
         ),
       );

  Future<void> Function()? connectAction;
  int connectCalls = 0;
  int disconnectCalls = 0;
  bool _connectedState = false;

  @override
  ConnectionState get connectionState => _connectedState ? ConnectionState.connected : ConnectionState.disconnected;

  @override
  Future<void> connect(
    String url,
    String token, {
    ConnectOptions? connectOptions,
    RoomOptions? roomOptions,
    FastConnectOptions? fastConnectOptions,
    RegionUrlProvider? regionUrlProvider,
  }) async {
    connectCalls++;
    if (connectAction != null) {
      await connectAction!();
    }
    _connectedState = true;
  }

  @override
  Future<void> disconnect({
    DisconnectReason reason = DisconnectReason.clientInitiated,
  }) async {
    disconnectCalls++;
    _connectedState = false;
    markClosed();
  }

  @override
  Future<void> cleanUp() async {
    _connectedState = false;
  }
}

class _FakeRtpSender implements RTCRtpSenderNative {
  @override
  String get senderId => 'sender_1';

  @override
  String get peerConnectionId => 'pc_1';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeLocalVideoTrack implements LocalVideoTrack {
  _FakeLocalVideoTrack(this._sender);
  final rtc.RTCRtpSender _sender;

  @override
  rtc.RTCRtpSender? get sender => _sender;

  @override
  String? get codec => 'vp8';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeLocalTrackPublication implements LocalTrackPublication<LocalVideoTrack> {
  _FakeLocalTrackPublication(this._track);
  final LocalVideoTrack _track;

  @override
  EncryptionType get encryptionType => EncryptionType.kGcm;

  @override
  LocalVideoTrack? get track => _track;

  @override
  String get sid => 'TR_VID_1';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeLocalParticipant implements LocalParticipant {
  _FakeLocalParticipant(this.room);

  @override
  final Room room;

  @override
  final EventsEmitter<ParticipantEvent> events = EventsEmitter<ParticipantEvent>();

  @override
  String get identity => 'peer_a';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _WebRtcCryptorChannelRecorder recorder;

  setUp(() {
    recorder = _WebRtcCryptorChannelRecorder()..install();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('livekit_client'),
      (MethodCall call) async => true,
    );
  });

  tearDown(() {
    recorder.uninstall();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('livekit_client'),
      null,
    );
  });

  Future<BaseKeyProvider> createTestKeyProvider() async {
    final kp = await BaseKeyProvider.create(sharedKey: true);
    await kp.setSharedKey('synthetic-test-only-key');
    return kp;
  }

  group('E2EEManager and Room lifecycle', () {
    Room makeRoom(
      BaseKeyProvider kp, {
      Future<void> Function()? connectAction,
    }) {
      final opts = RoomOptions(encryption: E2EEOptions(keyProvider: kp));
      return Room(
        roomOptions: opts,
        engine: _StubLiveKitEngine(
          roomOptions: opts,
          connectAction: connectAction,
        ),
      );
    }

    test(
      'normal join -> disconnect -> dispose releases DataPacketCryptor 1:1 and preserves KeyProvider ownership',
      () async {
        final kp = await createTestKeyProvider();
        final room = makeRoom(kp);

        await room.connect('wss://127.0.0.1:7880', 'synthetic.jwt.token');
        expect(recorder.createdDataCryptors.length, 1);
        expect(recorder.activeDataCryptors.length, 1);
        expect(room.e2eeManager, isNotNull);
        expect(room.e2eeManager!.isDisposed, isFalse);
        expect(room.e2eeManager!.isDataChannelEncryptionEnabled, isTrue);

        await room.disconnect();
        expect(recorder.activeDataCryptors, isEmpty);
        expect(recorder.disposedDataCryptors.length, 1);
        expect(room.e2eeManager, isNull);
        expect(room.engine.e2eeManager, isNull);
        // KeyProvider is caller-owned; E2EEManager/Room must NOT dispose it.
        expect(recorder.disposedKeyProviders, isEmpty);
        expect(recorder.activeKeyProviders.length, 1);

        // Subsequent Room.dispose() must be idempotent (no double-dispose).
        await room.dispose();
        expect(recorder.disposedDataCryptors.length, 1);
        expect(
          recorder.dataCryptorDisposeCallsById.values.every((c) => c == 1),
          isTrue,
        );

        // Caller explicitly disposes KeyProvider afterwards.
        await kp.keyProvider.dispose();
        expect(recorder.activeKeyProviders, isEmpty);
        expect(recorder.disposedKeyProviders.length, 1);
      },
    );

    test(
      'failed JWT / connect error after E2EEManager.setup() disposes DataPacketCryptor immediately (1:1)',
      () async {
        final kp = await createTestKeyProvider();
        final room = makeRoom(
          kp,
          connectAction: () async => throw ConnectException(
            '401 bad jwt',
            reason: ConnectionErrorReason.NotAllowed,
            statusCode: 401,
          ),
        );

        await expectLater(
          room.connect('wss://127.0.0.1:7880', 'bad.jwt.token'),
          throwsA(isA<ConnectException>()),
        );

        // Immediately after connect() throws (even before Room.dispose()),
        // DataPacketCryptor is retired and zero native cryptors remain.
        expect(recorder.createdDataCryptors.length, 1);
        expect(recorder.disposedDataCryptors.length, 1);
        expect(recorder.activeDataCryptors, isEmpty);
        expect(room.e2eeManager, isNull);
        expect(room.engine.e2eeManager, isNull);

        await room.dispose();
        expect(recorder.disposedDataCryptors.length, 1);
        expect(recorder.activeKeyProviders.length, 1);
        await kp.keyProvider.dispose();
        expect(recorder.activeKeyProviders, isEmpty);
      },
    );

    test(
      'cancelled/superseded Room during in-flight createDataPacketCryptor disposes created cryptor 1:1',
      () async {
        final kp = await createTestKeyProvider();
        final gate = Completer<void>();
        recorder.createDataCryptorGate = gate;
        final room = makeRoom(kp);
        final engine = room.engine as _StubLiveKitEngine;

        final connectFuture = room.connect(
          'wss://127.0.0.1:7880',
          'synthetic.jwt',
        );
        final connectExpectation = expectLater(
          connectFuture,
          throwsA(isA<LiveKitE2EEException>()),
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(room.e2eeManager, isNotNull);

        // Supersede/cancel the Room while createDataPacketCryptor is in flight.
        final disposeFuture = room.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(room.isDisposed, isTrue);

        // Now unblock native createDataPacketCryptor.
        gate.complete();
        await disposeFuture;
        await connectExpectation;

        // Allocated cryptor was immediately disposed; engine.connect never ran.
        expect(engine.connectCalls, 0);
        expect(recorder.createdDataCryptors.length, 1);
        expect(recorder.disposedDataCryptors.length, 1);
        expect(recorder.activeDataCryptors, isEmpty);
        expect(
          recorder.dataCryptorDisposeCallsById.values.every((c) => c == 1),
          isTrue,
        );

        await kp.keyProvider.dispose();
        expect(recorder.activeKeyProviders, isEmpty);
      },
    );

    test(
      'cancelled/superseded Room during in-flight engine.connect() retires E2EEManager 1:1',
      () async {
        final kp = await createTestKeyProvider();
        final connectGate = Completer<void>();
        final room = makeRoom(
          kp,
          connectAction: () => connectGate.future,
        );

        final connectFuture = room.connect(
          'wss://127.0.0.1:7880',
          'synthetic.jwt',
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(recorder.activeDataCryptors.length, 1);

        await room.dispose();
        expect(recorder.activeDataCryptors, isEmpty);
        expect(recorder.disposedDataCryptors.length, 1);

        connectGate.completeError(
          ConnectException(
            'aborted',
            reason: ConnectionErrorReason.InternalError,
          ),
        );
        await expectLater(connectFuture, throwsA(isA<ConnectException>()));
        expect(recorder.disposedDataCryptors.length, 1);
        expect(recorder.activeDataCryptors, isEmpty);

        await kp.keyProvider.dispose();
        expect(recorder.activeKeyProviders, isEmpty);
      },
    );

    test(
      'concurrent E2EEManager.dispose() calls are idempotent and refuse post-disposal setup/encrypt/decrypt',
      () async {
        final kp = await createTestKeyProvider();
        final room = makeRoom(kp);
        final manager = E2EEManager(kp, dcEncryptionEnabled: true);
        await manager.setup(room);
        expect(recorder.activeDataCryptors.length, 1);

        // Fire 5 concurrent dispose() calls.
        await Future.wait(<Future<void>>[
          manager.dispose(),
          manager.dispose(),
          manager.dispose(),
          manager.dispose(),
          manager.dispose(),
        ]);

        expect(manager.isDisposed, isTrue);
        expect(manager.isDataChannelEncryptionEnabled, isFalse);
        expect(recorder.disposedDataCryptors.length, 1);
        expect(recorder.dataCryptorDisposeCallsById.values.single, 1);
        expect(recorder.activeDataCryptors, isEmpty);

        // Post-disposal operations fail closed and allocate zero new cryptors.
        await expectLater(manager.setup(room), throwsStateError);
        await expectLater(
          manager.encryptData(data: Uint8List.fromList(<int>[1, 2, 3])),
          throwsException,
        );
        await expectLater(
          manager.handleEncryptedData(
            data: Uint8List.fromList(<int>[1, 2, 3]),
            iv: Uint8List(12),
            participantIdentity: 'peer_b',
            keyIndex: 0,
          ),
          throwsException,
        );
        expect(recorder.createdDataCryptors.length, 1);

        await room.dispose();
        await kp.keyProvider.dispose();
      },
    );

    test(
      'partial initialization failure (createDataPacketCryptor throws) cleans up cleanly without leaks',
      () async {
        final kp = await createTestKeyProvider();
        recorder.createDataCryptorError = StateError(
          'native allocation failed',
        );
        final room = makeRoom(kp);
        final engine = room.engine as _StubLiveKitEngine;

        await expectLater(
          room.connect('wss://127.0.0.1:7880', 'synthetic.jwt'),
          throwsException,
        );

        expect(recorder.createdDataCryptors, isEmpty);
        expect(recorder.activeDataCryptors, isEmpty);
        expect(room.e2eeManager, isNull);
        expect(engine.e2eeManager, isNull);
        expect(engine.connectCalls, 0);

        await room.dispose();
        await kp.keyProvider.dispose();
        expect(recorder.activeKeyProviders, isEmpty);
      },
    );

    test(
      'in-flight FrameCryptor creation during dispose() immediately disposes cryptor and suppresses stale events',
      () async {
        final kp = await createTestKeyProvider();
        final room = makeRoom(kp);
        final manager = E2EEManager(kp, dcEncryptionEnabled: true);
        await manager.setup(room);

        final emittedStates = <TrackE2EEStateEvent>[];
        final roomListener = room.createListener()..on<TrackE2EEStateEvent>(emittedStates.add);

        final fcGate = Completer<void>();
        recorder.createFrameCryptorGate = fcGate;

        final fakeParticipant = _FakeLocalParticipant(room);
        final fakeTrack = _FakeLocalVideoTrack(_FakeRtpSender());
        final fakePub = _FakeLocalTrackPublication(fakeTrack);

        room.events.emit(
          LocalTrackPublishedEvent(
            participant: fakeParticipant,
            publication: fakePub,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));

        // Dispose E2EEManager while FrameCryptor creation is still in flight.
        final disposeFuture = manager.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        fcGate.complete();
        await disposeFuture;

        expect(recorder.createdFrameCryptors.length, 1);
        expect(recorder.disposedFrameCryptors.length, 1);
        expect(recorder.activeFrameCryptors, isEmpty);
        expect(recorder.activeDataCryptors, isEmpty);
        expect(emittedStates, isEmpty);

        await roomListener.dispose();
        await fakeParticipant.events.dispose();
        await room.dispose();
        await kp.keyProvider.dispose();
      },
    );

    test(
      'late onFrameCryptorStateChanged callback after dispose() never emits stale TrackE2EEStateEvent',
      () async {
        final kp = await createTestKeyProvider();
        final room = makeRoom(kp);
        final manager = E2EEManager(kp, dcEncryptionEnabled: true);
        await manager.setup(room);

        final emittedStates = <TrackE2EEStateEvent>[];
        final roomListener = room.createListener()..on<TrackE2EEStateEvent>(emittedStates.add);

        final fakeParticipant = _FakeLocalParticipant(room);
        final fakeTrack = _FakeLocalVideoTrack(_FakeRtpSender());
        final fakePub = _FakeLocalTrackPublication(fakeTrack);

        room.events.emit(
          LocalTrackPublishedEvent(
            participant: fakeParticipant,
            publication: fakePub,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(recorder.createdFrameCryptors.length, 1);
        final fcId = recorder.createdFrameCryptors.single;

        // While active, state event propagates.
        await recorder.emitFrameCryptorStateEvent(fcId, 'peer_a', 'ok');
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(emittedStates.length, 1);

        // Dispose E2EEManager, then fire a late native state callback.
        await manager.dispose();
        expect(recorder.activeFrameCryptors, isEmpty);
        expect(recorder.activeDataCryptors, isEmpty);

        await recorder.emitFrameCryptorStateEvent(fcId, 'peer_a', 'ok');
        await Future<void>.delayed(const Duration(milliseconds: 10));
        // Still only the pre-disposal event; late callback suppressed.
        expect(emittedStates.length, 1);

        await roomListener.dispose();
        await fakeParticipant.events.dispose();
        await room.dispose();
        await kp.keyProvider.dispose();
      },
    );

    test(
      'disconnect and rejoin on same Room allocates and disposes 2:2 without residual cryptors',
      () async {
        final kp = await createTestKeyProvider();
        final room = makeRoom(kp);

        // Session 1
        await room.connect('wss://127.0.0.1:7880', 'session1.jwt');
        expect(recorder.activeDataCryptors.length, 1);
        await room.disconnect();
        expect(recorder.activeDataCryptors, isEmpty);
        expect(recorder.disposedDataCryptors.length, 1);

        // Session 2 rejoin on same Room
        await room.connect('wss://127.0.0.1:7880', 'session2.jwt');
        expect(recorder.createdDataCryptors.length, 2);
        expect(recorder.activeDataCryptors.length, 1);
        expect(room.e2eeManager, isNotNull);
        expect(room.e2eeManager!.isDataChannelEncryptionEnabled, isTrue);

        await room.disconnect();
        await room.dispose();
        expect(recorder.createdDataCryptors.length, 2);
        expect(recorder.disposedDataCryptors.length, 2);
        expect(recorder.activeDataCryptors, isEmpty);

        await kp.keyProvider.dispose();
        expect(recorder.activeKeyProviders, isEmpty);
      },
    );

    test(
      'bounded repeated failed connects (10x) exhibit zero native DataPacketCryptor growth',
      () async {
        final kp = await createTestKeyProvider();
        for (var i = 0; i < 10; i++) {
          final room = makeRoom(
            kp,
            connectAction: () async => throw ConnectException(
              '401 attempt $i',
              reason: ConnectionErrorReason.NotAllowed,
              statusCode: 401,
            ),
          );
          await expectLater(
            room.connect('wss://127.0.0.1:7880', 'bad.jwt.$i'),
            throwsA(isA<ConnectException>()),
          );
          await room.dispose();
          expect(recorder.activeDataCryptors, isEmpty);
        }

        expect(recorder.createdDataCryptors.length, 10);
        expect(recorder.disposedDataCryptors.length, 10);
        expect(recorder.activeDataCryptors, isEmpty);
        expect(
          recorder.dataCryptorDisposeCallsById.values.every((c) => c == 1),
          isTrue,
        );

        await kp.keyProvider.dispose();
        expect(recorder.activeKeyProviders, isEmpty);
      },
    );
  });
}
