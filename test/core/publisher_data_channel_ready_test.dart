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

@Timeout(Duration(seconds: 10))
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as models;
import '../mock/datachannel_mock.dart';
import '../mock/e2e_container.dart';
import '../mock/peerconnection_mock.dart';

class _StrictDataChannel extends MockDataChannel {
  _StrictDataChannel(super.id, super.label);

  rtc.RTCDataChannelState reportedState = rtc.RTCDataChannelState.RTCDataChannelOpen;
  int sends = 0;

  @override
  rtc.RTCDataChannelState get state => reportedState;

  void report(rtc.RTCDataChannelState value) {
    reportedState = value;
    stateChangeStreamController.add(value);
  }

  @override
  Future<void> send(rtc.RTCDataChannelMessage message) async {
    if (state != rtc.RTCDataChannelState.RTCDataChannelOpen) {
      throw StateError('Data channel is not open');
    }
    sends++;
    await super.send(message);
  }
}

class _StrictPeerConnection extends MockPeerConnection {
  final channels = <String, _StrictDataChannel>{};

  @override
  Future<rtc.RTCDataChannel> createDataChannel(String label, rtc.RTCDataChannelInit init) async {
    final channel = _StrictDataChannel(init.id, label);
    channels[label] = channel;
    return channel;
  }
}

Future<void> _flushEvents() => Future<void>.delayed(Duration.zero);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(resetMockDataChannels);

  for (final singlePC in [true, false]) {
    for (final reliability in Reliability.values) {
      group('${singlePC ? 'single' : 'dual'} PC ${reliability.name}', () {
        late E2EContainer container;
        late _StrictDataChannel channel;
        late _StrictDataChannel otherChannel;

        setUp(() async {
          container = E2EContainer(
            peerConnectionCreate: (Map<String, dynamic> config, [Map<String, dynamic>? constraints]) async =>
                _StrictPeerConnection(),
          );
          await container.connectRoom(singlePeerConnection: singlePC);
          if (!singlePC) {
            // Subscriber-primary leaves the publisher unnegotiated until the first send.
            await container.engine.ensurePublisherConnected();
          }
          final pc = container.engine.publisher!.pc as _StrictPeerConnection;
          channel = pc.channels[reliability == Reliability.reliable ? '_reliable' : '_lossy']!;
          otherChannel = pc.channels[reliability == Reliability.reliable ? '_lossy' : '_reliable']!;
          channel.reportedState = rtc.RTCDataChannelState.RTCDataChannelConnecting;
        });

        tearDown(() => container.dispose());

        Future<void> send() => container.engine.sendDataPacket(
          models.DataPacket(
            kind: reliability == Reliability.reliable ? models.DataPacket_Kind.RELIABLE : models.DataPacket_Kind.LOSSY,
            user: models.UserPacket(payload: [42]),
          ),
          reliability: reliability,
        );

        test('ignores CONNECTING and another channel opening', () async {
          var finished = false;
          final pending = send().whenComplete(() => finished = true);
          await _flushEvents();
          expect(finished, isFalse);
          expect(channel.sends, 0);

          channel.report(rtc.RTCDataChannelState.RTCDataChannelConnecting);
          otherChannel.report(rtc.RTCDataChannelState.RTCDataChannelOpen);
          await _flushEvents();
          expect(finished, isFalse);
          expect(channel.sends, 0);

          channel.report(rtc.RTCDataChannelState.RTCDataChannelOpen);
          await pending;
          expect(channel.sends, 1);
        });

        test('fails when the channel closes before opening', () async {
          final pending = send();
          final failed = expectLater(pending, throwsA(isA<UnexpectedConnectionState>()));
          await _flushEvents();
          channel.report(rtc.RTCDataChannelState.RTCDataChannelClosed);
          await failed;
          expect(channel.sends, 0);
        });

        test('fails promptly when the room disconnects', () async {
          final pending = send();
          final failed = expectLater(pending, throwsA(isA<UnexpectedConnectionState>()));
          await _flushEvents();
          await container.room.disconnect();
          await failed;
          expect(channel.sends, 0);
        });
      });
    }
  }
}
