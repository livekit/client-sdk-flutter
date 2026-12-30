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

import 'dart:async';

import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/core/engine.dart';
import 'package:livekit_client/src/core/signal_client.dart';
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/support/region_url_provider.dart';
import 'package:livekit_client/src/support/websocket.dart';
import '../mock/e2ee_fake_manager.dart';

// Exercise the actual Flutter WebRTC channel boundary without a real server
// or a native plugin. Count matching create/dispose calls rather than
// inspecting private fields or forcibly cleaning up after the assertion.
class _CryptorRecorder {
  static const channel = MethodChannel('FlutterWebRTC.Method');

  var _sequence = 0;
  final activeCryptors = <String>{};
  final activeProviders = <String>{};
  final disposeCounts = <String, int>{};
  int creations = 0;

  Future<dynamic> handle(MethodCall call) async {
    final args = Map<String, dynamic>.from((call.arguments as Map?) ?? {});
    switch (call.method) {
      case 'frameCryptorFactoryCreateKeyProvider':
        final id = 'key-provider-${++_sequence}';
        activeProviders.add(id);
        return {'keyProviderId': id};
      case 'keyProviderSetSharedKey':
        return {'result': true};
      case 'keyProviderDispose':
        activeProviders.remove(args['keyProviderId']);
        return {'result': 'success'};
      case 'createDataPacketCryptor':
        final id = 'data-cryptor-${++_sequence}';
        creations++;
        activeCryptors.add(id);
        return {'dataCryptorId': id};
      case 'dataPacketCryptorDispose':
        final id = args['dataCryptorId'] as String;
        disposeCounts.update(id, (count) => count + 1, ifAbsent: () => 1);
        activeCryptors.remove(id);
        return null;
      default:
        return null;
    }
  }
}

class _TestEngine extends Engine {
  _TestEngine({required super.roomOptions, this.failConnect = false, this.failFirstConnect = false})
    : super(
        connectOptions: const ConnectOptions(),
        signalClient: SignalClient((
          Uri uri, {
          WebSocketEventHandlers? options,
          Map<String, String>? headers,
          NetworkOptions? networkOptions,
        }) async {
          throw StateError('WebSocket is not used in this test');
        }),
      );

  final bool failConnect;
  final bool failFirstConnect;
  int connectCalls = 0;
  bool _connected = false;

  @override
  ConnectionState get connectionState => _connected ? ConnectionState.connected : ConnectionState.disconnected;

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
    if (failFirstConnect && connectCalls == 1) {
      throw ConnectException(
        'Synthetic region failure',
        reason: ConnectionErrorReason.NotAllowed,
        statusCode: 403,
      );
    }
    if (failConnect) {
      throw ConnectException(
        'Synthetic connection failure',
        reason: ConnectionErrorReason.NotAllowed,
        statusCode: 401,
      );
    }
    _connected = true;
  }

  @override
  Future<void> disconnect({DisconnectReason reason = DisconnectReason.clientInitiated}) async {
    _connected = false;
    markClosed();
  }

  @override
  Future<void> cleanUp() async {
    _connected = false;
  }
}

class _GatedRegionProvider extends RegionUrlProvider {
  _GatedRegionProvider() : super(url: 'wss://test.livekit.cloud', token: 'test-token');

  final lookupStarted = Completer<void>();
  final nextRegion = Completer<String?>();

  @override
  Future<lk_rtc.RegionSettings> fetchRegionSettings() async => lk_rtc.RegionSettings();

  @override
  Future<String?> getNextBestRegionUrl() {
    lookupStarted.complete();
    return nextRegion.future;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _CryptorRecorder recorder;
  setUp(() {
    recorder = _CryptorRecorder();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_CryptorRecorder.channel, recorder.handle);
    messenger.setMockMethodCallHandler(const MethodChannel('livekit_client'), (_) async => true);
  });

  tearDown(() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_CryptorRecorder.channel, null);
    messenger.setMockMethodCallHandler(const MethodChannel('livekit_client'), null);
  });

  Future<(Room, BaseKeyProvider)> makeRoom({bool failConnect = false}) async {
    final provider = await BaseKeyProvider.create(sharedKey: true);
    await provider.setSharedKey('synthetic-test-only-key');
    final options = RoomOptions(encryption: E2EEOptions(keyProvider: provider));
    final room = Room(
      roomOptions: options,
      engine: _TestEngine(roomOptions: options, failConnect: failConnect),
    );
    return (room, provider);
  }

  test('final Room disposal releases its owned data cryptor exactly once', () async {
    final (room, provider) = await makeRoom();
    await room.connect('wss://127.0.0.1:7880', 'test-token');
    expect(recorder.creations, 1);
    expect(recorder.activeCryptors, hasLength(1));

    await room.dispose();
    await room.dispose();
    expect(recorder.activeCryptors, isEmpty, reason: 'Room must retire its native data cryptor');
    expect(recorder.disposeCounts.values, [1]);
    expect(recorder.activeProviders, hasLength(1), reason: 'key provider is caller-owned');
    await provider.keyProvider.dispose();
    expect(recorder.activeProviders, isEmpty);
  });

  test('disconnect and final disposal release the owned data cryptor', () async {
    final (room, provider) = await makeRoom();
    await room.connect('wss://127.0.0.1:7880', 'test-token');
    expect(recorder.activeCryptors, hasLength(1));

    await room.disconnect();
    await room.dispose();
    expect(recorder.activeCryptors, isEmpty);
    expect(recorder.disposeCounts.values, [1]);
    expect(recorder.activeProviders, hasLength(1));
    await provider.keyProvider.dispose();
  });

  test('failed connection followed by final disposal releases owned data cryptor', () async {
    final (room, provider) = await makeRoom(failConnect: true);
    await expectLater(room.connect('wss://127.0.0.1:7880', 'test-token'), throwsA(isA<ConnectException>()));
    expect(recorder.creations, 1);
    await room.dispose();
    expect(recorder.activeCryptors, isEmpty);
    expect(recorder.disposeCounts.values, [1]);
    expect(recorder.activeProviders, hasLength(1));
    await provider.keyProvider.dispose();
  });
  test('disconnect and rejoin preserve the requested encryption mode on a replacement manager', () async {
    final (room, provider) = await makeRoom();
    try {
      await room.connect('wss://127.0.0.1:7880', 'test-token');
      final original = room.e2eeManager!;
      expect(original.isDataChannelEncryptionEnabled, isTrue);
      await room.setE2EEEnabled(false);
      expect(original.isDataChannelEncryptionEnabled, isFalse);
      await room.disconnect();
      expect(recorder.activeCryptors, isEmpty);

      await room.connect('wss://127.0.0.1:7880', 'test-token');
      expect(room.e2eeManager, isNot(same(original)));
      expect(room.e2eeManager!.isDataChannelEncryptionEnabled, isFalse);
      await room.setE2EEEnabled(true);
      await room.disconnect();
      await room.connect('wss://127.0.0.1:7880', 'test-token');
      expect(room.e2eeManager!.isDataChannelEncryptionEnabled, isTrue);
      expect(recorder.creations, 3);
    } finally {
      await room.dispose();
      await provider.keyProvider.dispose();
    }
    expect(recorder.activeCryptors, isEmpty);
  });

  test('disconnect during encrypted region lookup cannot start an unencrypted retry', () async {
    final provider = await BaseKeyProvider.create(sharedKey: true);
    await provider.setSharedKey('synthetic-test-only-key');
    final options = RoomOptions(encryption: E2EEOptions(keyProvider: provider));
    final engine = _TestEngine(roomOptions: options, failFirstConnect: true);
    final room = Room(roomOptions: options, engine: engine);
    final regions = _GatedRegionProvider();
    room.regionUrlProviderForTesting = regions;
    try {
      final connecting = room.connect('wss://test.livekit.cloud', 'test-token');
      final rejected = expectLater(connecting, throwsA(isA<LiveKitE2EEException>()));
      await regions.lookupStarted.future;
      expect(engine.e2eeManager!.isDataChannelEncryptionEnabled, isTrue);
      await room.disconnect();
      expect(engine.e2eeManager, isNull);
      expect(recorder.activeCryptors, isEmpty);
      regions.nextRegion.complete('wss://other.livekit.cloud');
      await rejected;
      expect(engine.connectCalls, 1, reason: 'cancelled join must not reach the engine again');
      expect(room.connectionState, ConnectionState.disconnected);
    } finally {
      if (!regions.nextRegion.isCompleted) regions.nextRegion.complete(null);
      await room.dispose();
      await provider.keyProvider.dispose();
    }
  });

  test('encrypted region failover keeps the same live manager when not cancelled', () async {
    final provider = await BaseKeyProvider.create(sharedKey: true);
    await provider.setSharedKey('synthetic-test-only-key');
    final options = RoomOptions(encryption: E2EEOptions(keyProvider: provider));
    final engine = _TestEngine(roomOptions: options, failFirstConnect: true);
    final room = Room(roomOptions: options, engine: engine);
    final regions = _GatedRegionProvider();
    room.regionUrlProviderForTesting = regions;
    try {
      final connecting = room.connect('wss://test.livekit.cloud', 'test-token');
      await regions.lookupStarted.future;
      final manager = engine.e2eeManager!;
      expect(manager.isDataChannelEncryptionEnabled, isTrue);
      regions.nextRegion.complete('wss://other.livekit.cloud');
      await connecting;
      expect(engine.connectCalls, 2);
      expect(engine.e2eeManager, same(manager));
      expect(engine.e2eeManager!.isDataChannelEncryptionEnabled, isTrue);
      expect(recorder.creations, 1);
    } finally {
      if (!regions.nextRegion.isCompleted) regions.nextRegion.complete(null);
      await room.dispose();
      await provider.keyProvider.dispose();
    }
    expect(recorder.activeCryptors, isEmpty);
  });

  test('cancelled encrypted attempt cannot retry with the replacement manager of a new join', () async {
    final provider = await BaseKeyProvider.create(sharedKey: true);
    await provider.setSharedKey('synthetic-test-only-key');
    final options = RoomOptions(encryption: E2EEOptions(keyProvider: provider));
    final engine = _TestEngine(roomOptions: options, failFirstConnect: true);
    final room = Room(roomOptions: options, engine: engine);
    final regions = _GatedRegionProvider();
    room.regionUrlProviderForTesting = regions;
    try {
      final connecting = room.connect('wss://test.livekit.cloud', 'test-token');
      final rejected = expectLater(connecting, throwsA(isA<LiveKitE2EEException>()));
      await regions.lookupStarted.future;
      final original = engine.e2eeManager!;
      await room.disconnect();
      await room.connect('wss://127.0.0.1:7880', 'test-token');
      final replacement = engine.e2eeManager!;
      expect(replacement, isNot(same(original)));
      regions.nextRegion.complete('wss://other.livekit.cloud');
      await rejected;
      expect(engine.connectCalls, 2);
      expect(engine.e2eeManager, same(replacement));
      expect(replacement.isDataChannelEncryptionEnabled, isTrue);
      expect(recorder.activeCryptors, hasLength(1));
      expect(room.connectionState, ConnectionState.connected);
    } finally {
      if (!regions.nextRegion.isCompleted) regions.nextRegion.complete(null);
      await room.dispose();
      await provider.keyProvider.dispose();
    }
    expect(recorder.activeCryptors, isEmpty);
  });

  test('cancelled wrapped encrypted join does not reset replacement recording', () async {
    final provider = await BaseKeyProvider.create(sharedKey: true);
    await provider.setSharedKey('synthetic-test-only-key');
    final options = RoomOptions(encryption: E2EEOptions(keyProvider: provider));
    final engine = _TestEngine(roomOptions: options, failFirstConnect: true);
    final room = Room(roomOptions: options, engine: engine);
    final regions = _GatedRegionProvider();
    room.regionUrlProviderForTesting = regions;
    final replacementStarted = Completer<void>();
    final replacementGate = Completer<void>();
    Future<void>? replacementRejected;
    try {
      room.preConnectAudioBuffer.markRecordingForTesting();
      final original = room.withPreConnectAudio(() => room.connect('wss://test.livekit.cloud', 'test-token'));
      final originalRejected = expectLater(original, throwsA(isA<LiveKitE2EEException>()));
      await regions.lookupStarted.future;
      await room.disconnect();
      expect(room.preConnectAudioBuffer.isRecording, isFalse);

      room.preConnectAudioBuffer.markRecordingForTesting();
      final replacement = room.withPreConnectAudio(() async {
        await room.connect('wss://127.0.0.1:7880', 'test-token');
        replacementStarted.complete();
        await replacementGate.future;
      });
      replacementRejected = expectLater(replacement, throwsStateError);
      await replacementStarted.future;
      expect(room.preConnectAudioBuffer.isRecording, isTrue);
      regions.nextRegion.complete('wss://other.livekit.cloud');
      await originalRejected;
      expect(
        room.preConnectAudioBuffer.isRecording,
        isTrue,
        reason: 'the old wrapper must not reset the replacement recording',
      );
      expect(engine.connectCalls, 2);
    } finally {
      if (!regions.nextRegion.isCompleted) regions.nextRegion.complete(null);
      if (replacementRejected != null) {
        replacementGate.completeError(StateError('test cleanup'));
        await replacementRejected;
      }
      await room.dispose();
      await provider.keyProvider.dispose();
    }
  });

  test('cancelled join cannot reset replacement audio while its token operation has not connected', () async {
    final provider = await BaseKeyProvider.create(sharedKey: true);
    await provider.setSharedKey('synthetic-test-only-key');
    final options = RoomOptions(encryption: E2EEOptions(keyProvider: provider));
    final engine = _TestEngine(roomOptions: options, failFirstConnect: true);
    final room = Room(roomOptions: options, engine: engine);
    final regions = _GatedRegionProvider();
    room.regionUrlProviderForTesting = regions;
    final replacementStarted = Completer<void>();
    final replacementGate = Completer<void>();
    Future<void>? replacementRejected;
    try {
      room.preConnectAudioBuffer.markRecordingForTesting();
      final original = room.withPreConnectAudio(() => room.connect('wss://test.livekit.cloud', 'test-token'));
      final originalRejected = expectLater(original, throwsA(isA<LiveKitE2EEException>()));
      await regions.lookupStarted.future;
      await room.disconnect();

      room.preConnectAudioBuffer.markRecordingForTesting();
      final replacement = room.withPreConnectAudio(() async {
        // Simulate obtaining the next connection token before Room.connect.
        replacementStarted.complete();
        await replacementGate.future;
      });
      replacementRejected = expectLater(replacement, throwsStateError);
      await replacementStarted.future;
      final owner = room.preConnectAudioBuffer.recordingOwner;
      regions.nextRegion.complete('wss://other.livekit.cloud');
      await originalRejected;
      expect(room.preConnectAudioBuffer.isRecording, isTrue);
      expect(room.preConnectAudioBuffer.recordingOwner, same(owner));
      expect(engine.connectCalls, 1);
    } finally {
      if (!regions.nextRegion.isCompleted) regions.nextRegion.complete(null);
      if (replacementRejected != null) {
        replacementGate.completeError(StateError('test cleanup'));
        await replacementRejected;
      }
      await room.dispose();
      await provider.keyProvider.dispose();
    }
  });

  test('Room preserves a manager supplied to the engine by its caller', () async {
    const options = RoomOptions();
    final engine = _TestEngine(roomOptions: options);
    final room = Room(roomOptions: options, engine: engine);
    final supplied = TestE2EEManager();
    await supplied.setup(room);
    engine.setE2eeManager(supplied);
    await room.connect('wss://127.0.0.1:7880', 'test-token');
    expect(room.e2eeManager, same(supplied));
    await room.disconnect();
    await room.dispose();
    expect(engine.e2eeManager, same(supplied));
    expect(recorder.creations, 0);
  });
}
