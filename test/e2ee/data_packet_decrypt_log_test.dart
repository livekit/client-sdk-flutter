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

@TestOn('vm')
library;

import 'dart:async';

import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:logging/logging.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/e2ee/decrypt_failure_log.dart';
import 'package:livekit_client/src/internal/events.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/support/sdk_logger.dart' show telemetryLogBodyKey;
import '../mock/e2e_container.dart';
import '../mock/e2ee_fake_manager.dart';
import '../mock/peerconnection_mock.dart';

/// An encrypted data packet from [peer] with [keyIndex]. The test's mock decides whether it decrypts.
lk_models.DataPacket encrypted(int n, {String peer = 'remote', int keyIndex = 0}) => lk_models.DataPacket(
  kind: lk_models.DataPacket_Kind.RELIABLE,
  participantIdentity: peer,
  encryptedPacket: lk_models.EncryptedPacket(encryptedValue: [n], iv: Uint8List(12), keyIndex: keyIndex),
);

final payload = lk_models.EncryptedPacketPayload(user: lk_models.UserPacket(payload: [1])).writeToBuffer();

/// Returns null for every packet while [failing], like an implementation that reports no error.
class NullingE2EEManager extends TestE2EEManager {
  bool failing = true;
  @override
  Future<Uint8List?> handleEncryptedData({
    required Uint8List data,
    required Uint8List iv,
    required String participantIdentity,
    required int keyIndex,
  }) async => failing ? null : Uint8List.fromList(payload);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late E2EContainer container;
  late List<LogRecord> records;
  late List<lk_models.UserPacket> delivered;

  setUp(() async {
    hierarchicalLoggingEnabled = true;
    final level = logger.level;
    logger.level = Level.ALL;
    addTearDown(() => logger.level = level);
    records = [];
    final listening = logger.onRecord.listen(records.add);
    addTearDown(listening.cancel);
    resetMockDataChannels();
    container = E2EContainer();
    addTearDown(container.dispose);
    await container.connectRoom();
    delivered = [];
    final cancel = container.engine.events.on<EngineDataPacketReceivedEvent>((e) => delivered.add(e.packet));
    addTearDown(cancel);
  });

  /// Delivers one packet per (peer, key index, value), in order.
  Future<void> receiveFrom(List<(String, int, int)> packets) async {
    final channel = findMockDataChannelByLabel('_reliable', requireListener: true)!;
    for (final (peer, keyIndex, n) in packets) {
      final packet = encrypted(n, peer: peer, keyIndex: keyIndex);
      channel.onMessage!(rtc.RTCDataChannelMessage.fromBinary(packet.writeToBuffer()));
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> receive(List<int> packets) => receiveFrom([for (final n in packets) ('remote', 0, n)]);

  /// The SDK's manager, with a native decrypt that throws `native <peer> key <index>` for the
  /// pairs in [failing] and decrypts every other packet.
  Future<E2EEManager> sdkManager(Set<(String, int)> failing) async {
    const channel = MethodChannel('FlutterWebRTC.Method');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'createDataPacketCryptor') return {'dataCryptorId': 'dc'};
      if (call.method == 'dataPacketCryptorDecrypt') {
        final (peer, keyIndex) = (call.arguments['participantId'] as String, call.arguments['keyIndex'] as int);
        if (failing.contains((peer, keyIndex))) {
          throw PlatformException(code: 'decrypt', message: 'native $peer key $keyIndex');
        }
        return {'data': payload};
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final manager = E2EEManager(TestE2EEManager().keyProvider, dcEncryptionEnabled: true);
    await manager.setup(container.room);
    container.engine.setE2eeManager(manager);
    return manager;
  }

  List<(Level, String)> decryptLogs() => [
    for (final r in records)
      if (r.message.startsWith('handleEncryptedData error') || r.message.startsWith('Failed to decrypt data packet'))
        (r.level, r.message),
  ];

  test('a native decrypt that throws: one warning per run of failures, again after a packet decrypts', () async {
    const sentinel = 'peer-native-text';
    var failing = true;
    const channel = MethodChannel('FlutterWebRTC.Method');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'createDataPacketCryptor') return {'dataCryptorId': 'dc'};
      if (call.method == 'dataPacketCryptorDecrypt') {
        if (failing) throw PlatformException(code: 'decrypt', message: '$sentinel ${call.arguments['data']}');
        return {'data': payload};
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final manager = E2EEManager(TestE2EEManager().keyProvider, dcEncryptionEnabled: true);
    await manager.setup(container.room);
    container.engine.setE2eeManager(manager);

    await receive([1, 2, 3, 4, 5]); // a burst: one warning, the rest at fine
    failing = false;
    await receive([6, 7]); // recovery
    failing = true;
    await receive([8, 9]); // a new run warns again

    final logs = decryptLogs();
    expect(logs.map((l) => l.$1), [
      Level.WARNING, Level.FINE, Level.FINE, Level.FINE, Level.FINE, // 1-5
      Level.WARNING, Level.FINE, // 8-9
    ]);
    // The app keeps the native text; the manager reported it, so the engine adds nothing.
    expect(logs.every((l) => l.$2.startsWith('handleEncryptedData error: ') && l.$2.contains(sentinel)), isTrue);
    final warnings = records.where((r) => r.level == Level.WARNING && r.message.startsWith('handleEncryptedData'));
    expect(warnings.map((r) => r.zone?[telemetryLogBodyKey]).toSet(), {'handleEncryptedData error (_Exception)'});
    expect(delivered, hasLength(2), reason: 'the packets that decrypt are delivered');
  });

  test('a manager that returns null without an error: the engine warns once per run of failures', () async {
    final manager = NullingE2EEManager();
    await manager.setup(container.room);
    container.engine.setE2eeManager(manager);

    await receive([1, 2, 3, 4]);
    manager.failing = false;
    await receive([5]);
    manager.failing = true;
    await receive([6, 7]);

    expect(decryptLogs(), [
      (Level.WARNING, 'Failed to decrypt data packet'),
      (Level.FINE, 'Failed to decrypt data packet'),
      (Level.FINE, 'Failed to decrypt data packet'),
      (Level.FINE, 'Failed to decrypt data packet'),
      (Level.WARNING, 'Failed to decrypt data packet'),
      (Level.FINE, 'Failed to decrypt data packet'),
    ]);
    expect(delivered, hasLength(1));
  });

  test('the SDK manager keeps a run per peer and key index', () async {
    final failing = {('A', 0), ('B', 0), ('B', 1)};
    await sdkManager(failing);

    await receiveFrom([('A', 0, 1), ('B', 0, 2), ('B', 1, 3)]); // three distinct pairs: three warnings
    failing.remove(('B', 0));
    await receiveFrom([('B', 0, 4), ('A', 0, 5), ('B', 0, 6), ('A', 0, 7)]); // B decrypts, A keeps failing
    await receiveFrom([('B', 1, 8)]); // B's key 0 decrypting does not end B's key 1 run
    failing.add(('B', 0));
    await receiveFrom([('B', 0, 9)]); // B's key 0 run ended, so it warns again

    // The app's log keeps the native text of each failure; the engine adds nothing.
    final logs = [for (final (level, message) in decryptLogs()) (level, RegExp('native . key .').stringMatch(message))];
    expect(logs, [
      (Level.WARNING, 'native A key 0'),
      (Level.WARNING, 'native B key 0'),
      (Level.WARNING, 'native B key 1'),
      (Level.FINE, 'native A key 0'),
      (Level.FINE, 'native A key 0'),
      (Level.FINE, 'native B key 1'),
      (Level.WARNING, 'native B key 0'),
    ]);
    final warnings = records.where((r) => r.level == Level.WARNING && r.message.startsWith('handleEncryptedData'));
    expect(warnings.map((r) => r.zone?[telemetryLogBodyKey]).toSet(), {'handleEncryptedData error (_Exception)'});
    expect(delivered, hasLength(2));
  });

  test('a manager that returns null: a run per peer and key, a replaced manager starts over', () async {
    var nulling = NullingE2EEManager();
    container.engine.setE2eeManager(nulling);
    await receiveFrom([('A', 0, 1), ('B', 0, 2), ('A', 0, 3), ('B', 1, 4), ('B', 0, 5)]);
    container.engine.setE2eeManager(nulling); // the same manager again keeps its runs
    await receiveFrom([('A', 0, 6)]);
    nulling = NullingE2EEManager();
    container.engine.setE2eeManager(nulling); // a new manager: its first failures warn
    await receiveFrom([('A', 0, 7), ('B', 0, 8), ('A', 0, 9)]);

    expect(decryptLogs().map((l) => l.$1), [
      Level.WARNING, Level.WARNING, Level.FINE, Level.WARNING, Level.FINE, // A, B, A, B key 1, B
      Level.FINE, // A, same manager
      Level.WARNING, Level.WARNING, Level.FINE, // A, B, A after the replacement
    ]);
    expect(decryptLogs().every((l) => l.$2 == 'Failed to decrypt data packet'), isTrue);
  });

  test('replacing a custom manager with the SDK manager warns on its first failure', () async {
    container.engine.setE2eeManager(NullingE2EEManager());
    await receive([1, 2]);
    await sdkManager({('remote', 0)});
    await receive([3, 4]);

    expect(decryptLogs().map((l) => (l.$1, l.$2.split(':').first)), [
      (Level.WARNING, 'Failed to decrypt data packet'),
      (Level.FINE, 'Failed to decrypt data packet'),
      (Level.WARNING, 'handleEncryptedData error'),
      (Level.FINE, 'handleEncryptedData error'),
    ]);
  });

  for (final custom in [false, true]) {
    test('a peer that leaves and rejoins warns again (${custom ? 'custom' : 'SDK'} manager)', () async {
      custom ? container.engine.setE2eeManager(NullingE2EEManager()) : await sdkManager({('remote', 0)});
      await container.simulateRemoteParticipantJoin('remote');
      await receive([1, 2]);
      await container.simulateRemoteParticipantDisconnect('remote');
      await container.simulateRemoteParticipantJoin('remote');
      await receive([3]);

      expect(decryptLogs().map((l) => l.$1), [Level.WARNING, Level.FINE, Level.WARNING]);
    });
  }

  test('a Room that reconnects with the same manager starts new runs', () async {
    final manager = await sdkManager({('remote', 0)});
    await receive([1, 2]);
    await container.room.disconnect();
    resetMockDataChannels();
    await container.connectRoom();
    expect(container.engine.e2eeManager, same(manager));
    await receive([3]);

    expect(decryptLogs().map((l) => l.$1), [Level.WARNING, Level.FINE, Level.WARNING]);
  });

  /// Waits until the SDK opens a new signal socket after [previous].
  Future<void> newSocket(Object? previous) async {
    final ws = container.wsConnector;
    for (var i = 0; i < 200 && identical(ws.handlers, previous); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(identical(ws.handlers, previous), isFalse, reason: 'the SDK did not reconnect');
  }

  test('a full reconnect: a peer that comes back warns again', () async {
    await sdkManager({('remote', 0)});
    await container.simulateRemoteParticipantJoin('remote', sid: 'first');
    await receive([1, 2]);
    final rejoined = container.room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));
    final previous = container.wsConnector.handlers;
    resetMockDataChannels();
    final restart = container.engine.restartConnection();
    await newSocket(previous);
    await container.answerJoin();
    await restart;
    await rejoined;
    await container.simulateRemoteParticipantJoin('remote', sid: 'second');
    await receive([3]);

    expect(decryptLogs().map((l) => l.$1), [Level.WARNING, Level.FINE, Level.WARNING]);
  });

  test('a quick resume keeps the runs', () async {
    await sdkManager({('remote', 0)});
    await container.simulateRemoteParticipantJoin('remote');
    await receive([1]);
    final resumed = container.room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));
    final previous = container.wsConnector.handlers;
    container.wsConnector.onDispose();
    await newSocket(previous);
    container.wsConnector.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    await resumed;
    await receive([2]);

    expect(decryptLogs().map((l) => l.$1), [Level.WARNING, Level.FINE]);
  });

  test('a failure that completes after its peer left does not hide the returning peer\'s first failure', () async {
    final first = Completer<void>();
    var calls = 0;
    const channel = MethodChannel('FlutterWebRTC.Method');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'createDataPacketCryptor') return {'dataCryptorId': 'dc'};
      if (call.method != 'dataPacketCryptorDecrypt') return null;
      if (++calls == 1) await first.future;
      throw PlatformException(code: 'decrypt', message: 'native call $calls');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final manager = E2EEManager(TestE2EEManager().keyProvider, dcEncryptionEnabled: true);
    await manager.setup(container.room);
    container.engine.setE2eeManager(manager);
    await container.simulateRemoteParticipantJoin('remote', sid: 'first');
    await receive([1]); // pending
    await container.simulateRemoteParticipantDisconnect('remote', sid: 'first');
    await container.simulateRemoteParticipantJoin('remote', sid: 'second');
    first.complete();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await receive([2, 3]);

    final logs = decryptLogs();
    expect(logs.map((l) => l.$1), [Level.WARNING, Level.WARNING, Level.FINE]);
    expect(logs.map((l) => RegExp(r'native call \d').stringMatch(l.$2)), [
      'native call 1',
      'native call 2',
      'native call 3',
    ]);
  });

  test('a bystander that leaves does not change the runs of a sender with decrypts in flight', () async {
    var gate = Completer<void>();
    var fail = true;
    const channel = MethodChannel('FlutterWebRTC.Method');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'createDataPacketCryptor') return {'dataCryptorId': 'dc'};
      if (call.method != 'dataPacketCryptorDecrypt') return null;
      await gate.future;
      if (fail) throw PlatformException(code: 'decrypt', message: 'native survivor');
      return {'data': payload};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final manager = E2EEManager(TestE2EEManager().keyProvider, dcEncryptionEnabled: true);
    await manager.setup(container.room);
    container.engine.setE2eeManager(manager);
    await container.simulateRemoteParticipantJoin('survivor');

    /// Receives [count] packets from the survivor, lets the bystander leave while they are in
    /// flight, then completes them.
    Future<void> inFlightWhileBystanderLeaves(int count, {required bool decrypts}) async {
      await container.simulateRemoteParticipantJoin('bystander');
      gate = Completer<void>();
      fail = !decrypts;
      await receiveFrom([for (var i = 0; i < count; i++) ('survivor', 0, i)]);
      await container.simulateRemoteParticipantDisconnect('bystander');
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    await inFlightWhileBystanderLeaves(3, decrypts: false);
    await inFlightWhileBystanderLeaves(1, decrypts: true);
    await inFlightWhileBystanderLeaves(2, decrypts: false);

    expect(decryptLogs().map((l) => l.$1), [Level.WARNING, Level.FINE, Level.FINE, Level.WARNING, Level.FINE]);
    expect(delivered, hasLength(1));
  });

  test('the log forgets a sender\'s decrypts in flight when they complete or it leaves', () {
    final log = DecryptFailureLog();
    final survivor = [log.started('survivor'), log.started('survivor')];
    final bystander = log.started('bystander');
    expect(log.pendingSenders, 2);

    log.forget('bystander');
    expect(log.pendingSenders, 1);
    log.failed(bystander, 'bystander', 0, 'body', 'late');
    log.failed(survivor[0], 'survivor', 0, 'body', 'first');
    log.failed(survivor[1], 'survivor', 0, 'body', 'second');

    expect(log.pendingSenders, 0);
    expect(records.where((r) => {'late', 'first', 'second'}.contains(r.message)).map((r) => (r.level, r.message)), [
      (Level.WARNING, 'late'),
      (Level.WARNING, 'first'),
      (Level.FINE, 'second'),
    ]);
  });

  test('a sender that leaves with decrypts in flight warns once per departure, and starts fresh', () {
    final log = DecryptFailureLog();
    for (var departure = 0; departure < 2; departure++) {
      final inFlight = [for (var i = 0; i < 3; i++) log.started('leaver')];
      log.forget('leaver');
      final rejoined = log.started('leaver');
      for (final token in inFlight) {
        log.failed(token, 'leaver', 0, 'body', 'late $departure');
      }
      log.failed(rejoined, 'leaver', 0, 'body', 'fresh $departure');
      log.forget('leaver');
    }

    expect(log.pendingSenders, 0);
    expect(
      records
          .where((r) => r.message.startsWith('late') || r.message.startsWith('fresh'))
          .map((r) => (r.level, r.message)),
      [
        for (final departure in [0, 1]) ...[
          (Level.WARNING, 'late $departure'),
          (Level.FINE, 'late $departure'),
          (Level.FINE, 'late $departure'),
          (Level.WARNING, 'fresh $departure'),
        ],
      ],
    );
  });

  test('late warnings are bounded across departures; a returning sender still warns', () {
    final log = DecryptFailureLog();
    for (var departure = 0; departure <= DecryptFailureLog.maxFailing; departure++) {
      final token = log.started('leaver');
      log.forget('leaver');
      log.failed(token, 'leaver', 0, 'body', 'late');
    }
    log.failed(log.started('leaver'), 'leaver', 0, 'body', 'fresh');

    final late = records.where((r) => r.message == 'late').map((r) => r.level);
    expect(late, [...List.filled(DecryptFailureLog.maxFailing, Level.WARNING), Level.FINE]);
    expect(records.where((r) => r.message == 'fresh').map((r) => r.level), [Level.WARNING]);
    expect(log.pendingSenders, 0);
  });

  test(
    'parallel failures of a sender that leaves: one warning per departure, a staying sender keeps its run',
    () async {
      var gate = Completer<void>();
      const channel = MethodChannel('FlutterWebRTC.Method');
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'createDataPacketCryptor') return {'dataCryptorId': 'dc'};
        if (call.method != 'dataPacketCryptorDecrypt') return null;
        await gate.future;
        throw PlatformException(code: 'decrypt', message: 'native ${call.arguments['participantId']}');
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final manager = E2EEManager(TestE2EEManager().keyProvider, dcEncryptionEnabled: true);
      await manager.setup(container.room);
      container.engine.setE2eeManager(manager);
      await container.simulateRemoteParticipantJoin('stayer');

      for (var departure = 0; departure < 3; departure++) {
        await container.simulateRemoteParticipantJoin('leaver');
        await container.simulateRemoteParticipantJoin('bystander');
        gate = Completer<void>();
        await receiveFrom([for (var i = 0; i < 8; i++) ('leaver', 0, i), ('stayer', 0, 0)]);
        await container.simulateRemoteParticipantDisconnect('leaver');
        await container.simulateRemoteParticipantDisconnect('bystander');
        gate.complete();
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      List<Level> levelsOf(String peer) => [
        for (final (level, message) in decryptLogs())
          if (message.contains('native $peer')) level,
      ];
      expect(levelsOf('leaver'), [
        for (var departure = 0; departure < 3; departure++) ...[Level.WARNING, ...List.filled(7, Level.FINE)],
      ]);
      expect(levelsOf('stayer'), [Level.WARNING, Level.FINE, Level.FINE]);
      expect(container.engine.decryptFailures.pendingSenders, 0);
    },
  );

  test('a custom manager that throws: the caller gets the error, and the log keeps nothing', () async {
    final manager = _ThrowingManager();
    container.engine.setE2eeManager(manager);
    final errors = <Object>[];
    await runZonedGuarded(() async {
      await receiveFrom([('sync', 0, 1), ('async', 0, 2)]);
      // A throw that completes after its sender left releases the departed sender's decrypt.
      final gate = Completer<void>();
      manager.gate = gate.future;
      await container.simulateRemoteParticipantJoin('leaver');
      await receiveFrom([('leaver', 0, 3), ('leaver', 0, 4)]);
      await container.simulateRemoteParticipantDisconnect('leaver');
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }, (error, _) => errors.add(error));

    expect(errors, hasLength(4));
    expect(errors, everyElement(same(manager.error)));
    expect(decryptLogs(), isEmpty, reason: 'the engine logs nothing for an error it does not catch');
    expect(container.engine.decryptFailures.pendingSenders, 0);
  });

  test('a late result of a replaced manager does not touch the new manager\'s runs', () async {
    final old = _PendingManager();
    container.engine.setE2eeManager(old);
    await receive([1]); // still pending
    container.engine.setE2eeManager(NullingE2EEManager());
    old.result.complete(null);
    await receive([2]);

    expect(decryptLogs().map((l) => l.$1), [Level.WARNING, Level.WARNING]);
  });

  test('more failing pairs than the log tracks: one notice, no eviction churn', () async {
    final pairs = [for (var i = 0; i <= DecryptFailureLog.maxFailing; i++) ('peer-$i', 0)];
    await sdkManager(pairs.toSet());
    await receiveFrom([
      for (var round = 0; round < 5; round++)
        for (final (peer, key) in pairs) (peer, key, round),
    ]);

    final warnings = records.where((r) => r.level >= Level.WARNING).toList();
    expect(warnings, hasLength(DecryptFailureLog.maxFailing + 1));
    expect(warnings.where((r) => r.message.contains('native peer-0 key 0')), hasLength(1), reason: 'not evicted');
    final notice = warnings.last;
    expect(notice.message, contains('native peer-${DecryptFailureLog.maxFailing} key 0'));
    expect(notice.zone?[telemetryLogBodyKey], 'Data packet decrypt failures from more than 64 senders and keys');
    expect(decryptLogs(), hasLength(pairs.length * 5), reason: 'every failure keeps its local record');
  });
}

/// A manager whose decrypt completes only when the test completes [result].
class _PendingManager extends TestE2EEManager {
  final result = Completer<Uint8List?>();
  @override
  Future<Uint8List?> handleEncryptedData({
    required Uint8List data,
    required Uint8List iv,
    required String participantIdentity,
    required int keyIndex,
  }) => result.future;
}

/// A manager that throws [error]: at once for `sync`, otherwise once [gate] completes.
class _ThrowingManager extends TestE2EEManager {
  final error = StateError('custom manager');
  var gate = Future<void>.value();

  @override
  Future<Uint8List?> handleEncryptedData({
    required Uint8List data,
    required Uint8List iv,
    required String participantIdentity,
    required int keyIndex,
  }) {
    if (participantIdentity == 'sync') throw error;
    return gate.then((_) => throw error);
  }
}
