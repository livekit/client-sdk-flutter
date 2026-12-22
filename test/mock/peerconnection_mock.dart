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

import 'dart:async';

import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'datachannel_mock.dart';

List<MockDataChannel> _dataChannels = [];

MockDataChannel? findMockDataChannelByLabel(String label, {bool requireListener = false}) {
  for (final dc in _dataChannels) {
    if (dc.label == label) {
      if (requireListener && dc.onMessage == null) {
        continue;
      }
      return dc;
    }
  }
  return null;
}

/// All mock data channels created in the current test process. Test code can wrap
/// `onMessageSend` to capture outbound packets without breaking the existing
/// publisher↔subscriber loopback.
List<MockDataChannel> get mockDataChannels => _dataChannels;

/// Called with every reliable channel the SDK creates, so a test can watch the
/// channel a full reconnect creates from the moment it exists.
void Function(MockDataChannel dc)? onMockReliableChannelCreated;

/// Reset the global mock-channel list. Tests that create a fresh `E2EContainer`
/// after an earlier one finished must call this before re-connecting, otherwise
/// the publisher↔subscriber pairing (which only fires when the list reaches
/// length 2) will not happen on the new channels.
void resetMockDataChannels() {
  _dataChannels.clear();
  onMockReliableChannelCreated = null;
  mockReportsSelectedPair = true;
  mockPairReportsHaveUfrags = true;
  mockEchoReliableChannel = false;
}

/// Whether a new reliable channel the SDK creates receives what it sends, as the
/// server forwards it back on a single peer connection. The pair of channels of
/// two peer connections does this on its own. Reset by [resetMockDataChannels].
bool mockEchoReliableChannel = false;

/// Whether new mock peer connections report their selected candidate pair, as flutter_webrtc does
/// on iOS, macOS and Android once it has the event. Reset by [resetMockDataChannels].
bool mockReportsSelectedPair = true;

/// Whether the candidates of those reports carry their ICE username fragment, as they do on a
/// platform that reports it. Reset by [resetMockDataChannels].
bool mockPairReportsHaveUfrags = true;

RTCIceCandidate _mockPairCandidate(String ufrag) => RTCIceCandidate(
  'candidate:1 1 udp 2130706431 192.0.2.1 50000 typ host generation 0 network-id 1',
  '0',
  -1,
  usernameFragment: mockPairReportsHaveUfrags ? ufrag : null,
);

class MockPeerConnection extends RTCPeerConnection {
  static const _offerType = 'offer';
  static const _answerType = 'answer';

  bool closed = false;

  /// Whether this connection reports its selected candidate pair, see [mockReportsSelectedPair].
  final bool reportsSelectedPair = mockReportsSelectedPair;

  /// ICE username fragment of the local offers, new after every [restartIce].
  String localUfrag = 'local0';
  int _iceGeneration = 0;
  bool _restartPending = false;

  /// Username fragments of the selected candidate pair, null before one is selected.
  ({String local, String remote})? selectedPair;

  /// Whether [getStats] names the username fragments of the selected pair's candidates.
  bool statsHaveUfrags = false;

  /// Selects the pair with these username fragments, reporting it where the connection reports
  /// pairs, and naming it in the stats.
  void selectPair(String localUfrag, String remoteUfrag) {
    selectedPair = (local: localUfrag, remote: remoteUfrag);
    selectedCandidatePairId = 'pair-$localUfrag-$remoteUfrag';
    if (!reportsSelectedPair) return;
    onSelectedCandidatePairChanged?.call(
      RTCIceCandidatePair(
        _mockPairCandidate(localUfrag),
        _mockPairCandidate(remoteUfrag),
        reason: 'candidate pair state changed',
        lastDataReceivedMs: 0,
      ),
    );
  }

  RTCSessionDescription? _localDescription;
  RTCSessionDescription? _remoteDescription;

  RTCPeerConnectionState _connectionState = RTCPeerConnectionState.RTCPeerConnectionStateNew;
  RTCIceConnectionState _iceConnectionState = RTCIceConnectionState.RTCIceConnectionStateNew;
  RTCIceGatheringState _iceGatheringState = RTCIceGatheringState.RTCIceGatheringStateNew;

  @override
  Future<RTCSessionDescription?> getLocalDescription() async => _localDescription;

  /// While set, [setLocalDescription] waits for it, so a test decides when applying ends.
  Future<void>? setLocalDescriptionGate;

  /// Completes when a [setLocalDescription] call starts while [setLocalDescriptionGate] is set.
  final setLocalDescriptionHeld = Completer<void>();

  /// While set, [setLocalDescription] throws it.
  Object? setLocalDescriptionError;

  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {
    if (setLocalDescriptionGate != null && !setLocalDescriptionHeld.isCompleted) setLocalDescriptionHeld.complete();
    await setLocalDescriptionGate;
    final error = setLocalDescriptionError;
    if (error != null) throw error;
    _localDescription = description;
    assignMids();
    _updateSignalingState(description, local: true);
    _handleIceConnection();
  }

  /// Gives every transceiver without a mid one, as applying a local offer does.
  void assignMids() {
    for (final transceiver in _addedTransceivers) {
      transceiver.state.mid ??= transceiver._id;
    }
  }

  @override
  Future<RTCSessionDescription?> getRemoteDescription() async => _remoteDescription;

  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) async {
    _remoteDescription = description;
    _updateSignalingState(description, local: false);
    _handleIceConnection();
  }

  void _handleIceConnection() {
    if ((_localDescription?.type == _offerType && _remoteDescription?.type == _answerType) ||
        (_localDescription?.type == _answerType && _remoteDescription?.type == _offerType)) {
      iceConnectionState = RTCIceConnectionState.RTCIceConnectionStateCompleted;
      _connectionState = RTCPeerConnectionState.RTCPeerConnectionStateConnected;
      onConnectionState?.call(_connectionState);
      // The first pair is selected when the connection first connects. A test moves it later.
      if (selectedPair == null) {
        selectPair(_ufragOf(_localDescription) ?? localUfrag, _ufragOf(_remoteDescription) ?? 'remote');
      }

      if (onDataChannel != null) {
        // open data channels
        final dc = MockDataChannel(1, '_reliable');
        _dataChannels.add(dc);
        if (_dataChannels.length == 2) {
          _dataChannels[0].onMessageSend = (RTCDataChannelMessage message) {
            _dataChannels[1].onMessage?.call(message);
          };
          _dataChannels[1].onMessageSend = (RTCDataChannelMessage message) {
            _dataChannels[0].onMessage?.call(message);
          };
        }

        onDataChannel?.call(dc);

        dc.stateChangeStreamController.add(RTCDataChannelState.RTCDataChannelOpen);
      }
    }
  }

  static String? _ufragOf(RTCSessionDescription? description) =>
      RegExp(r'a=ice-ufrag:(\S+)').firstMatch(description?.sdp ?? '')?.group(1);

  @override
  RTCPeerConnectionState get connectionState => _connectionState;

  set connectionState(RTCPeerConnectionState newState) {
    if (newState != _connectionState) {
      _connectionState = newState;
      onConnectionState?.call(newState);
    }
  }

  @override
  RTCIceConnectionState get iceConnectionState => _iceConnectionState;

  set iceConnectionState(RTCIceConnectionState newState) {
    if (newState != _iceConnectionState) {
      _iceConnectionState = newState;
      onIceConnectionState?.call(newState);

      switch (newState) {
        case RTCIceConnectionState.RTCIceConnectionStateNew:
          connectionState = RTCPeerConnectionState.RTCPeerConnectionStateNew;
          break;
        case RTCIceConnectionState.RTCIceConnectionStateChecking:
          connectionState = RTCPeerConnectionState.RTCPeerConnectionStateConnecting;
          break;
        case RTCIceConnectionState.RTCIceConnectionStateConnected:
        case RTCIceConnectionState.RTCIceConnectionStateCompleted:
          connectionState = RTCPeerConnectionState.RTCPeerConnectionStateConnected;
          break;
        case RTCIceConnectionState.RTCIceConnectionStateFailed:
          connectionState = RTCPeerConnectionState.RTCPeerConnectionStateFailed;
          break;
        case RTCIceConnectionState.RTCIceConnectionStateDisconnected:
          connectionState = RTCPeerConnectionState.RTCPeerConnectionStateDisconnected;
          break;
        case RTCIceConnectionState.RTCIceConnectionStateClosed:
          connectionState = RTCPeerConnectionState.RTCPeerConnectionStateClosed;
          break;
        case RTCIceConnectionState.RTCIceConnectionStateCount:
          throw Exception("This state shouldn't exist (not in RFC).");
      }
    }
  }

  @override
  RTCIceGatheringState get iceGatheringState => _iceGatheringState;

  set iceGatheringState(RTCIceGatheringState newState) {
    if (newState != _iceGatheringState) {
      _iceGatheringState = newState;
      onIceGatheringState?.call(newState);
    }
  }

  @override
  Future<void> addCandidate(RTCIceCandidate candidate) async {}

  @override
  Future<void> addStream(MediaStream stream) async {}

  @override
  Future<RTCRtpSender> addTrack(MediaStreamTrack track, [MediaStream? stream]) async {
    // TODO: implement addTrack
    throw UnimplementedError();
  }

  @override
  Future<RTCRtpTransceiver> addTransceiver({
    MediaStreamTrack? track,
    RTCRtpMediaType? kind,
    RTCRtpTransceiverInit? init,
  }) async {
    final transceiver = MockRtpTransceiver(
      MockRtpSender(track, senderId: 'sender-${_addedTransceivers.length}'),
      id: 'mid-${_addedTransceivers.length}',
      kind: track?.kind ?? (kind == RTCRtpMediaType.RTCRtpMediaTypeAudio ? 'audio' : 'video'),
      direction: init?.direction ?? TransceiverDirection.SendRecv,
      peerConnection: this,
    );
    _addedTransceivers.add(transceiver);
    return transceiver;
  }

  final List<MockRtpTransceiver> _addedTransceivers = [];

  /// Offers created so far, so a test can tell whether something happened before an offer.
  int createdOffers = 0;

  /// While set, [MockRtpTransceiver.setCodecPreferences] waits for it before finding its target,
  /// so a test decides when the call lands.
  Future<void>? setCodecPreferencesGate;

  /// Completes when a [MockRtpTransceiver.setCodecPreferences] call starts while
  /// [setCodecPreferencesGate] is set.
  final setCodecPreferencesHeld = Completer<void>();

  @override
  Future<void> close() async {
    closed = true;
  }

  @override
  Future<RTCSessionDescription> createAnswer([Map<String, dynamic>? constraints]) async {
    return RTCSessionDescription('''
v=0
o=bob 2808844564 2808844564 IN IP4 host.biloxi.example.com
s=
c=IN IP4 host.biloxi.example.com
t=0 0
m=audio 49172 RTP/AVP 0 8
a=rtpmap:0 PCMU/8000
a=rtpmap:8 PCMA/8000
m=video 0 RTP/AVP 31
a=rtpmap:31 H261/90000
''', 'answer');
  }

  @override
  Future<RTCSessionDescription> createOffer([Map<String, dynamic>? constraints]) async {
    createdOffers++;
    if (_restartPending || constraints?['iceRestart'] == true) {
      _restartPending = false;
      localUfrag = 'local${++_iceGeneration}';
    }
    return RTCSessionDescription('''
v=0
o=alice 2890844526 2890844526 IN IP4 host.atlanta.example.com
s=
c=IN IP4 host.atlanta.example.com
t=0 0
a=ice-ufrag:$localUfrag
m=audio 49170 RTP/AVP 0 8 97
a=rtpmap:0 PCMU/8000
a=rtpmap:8 PCMA/8000
a=rtpmap:97 iLBC/8000
m=video 51372 RTP/AVP 31 32
a=rtpmap:31 H261/90000
a=rtpmap:32 MPV/90000
''', 'offer');
  }

  @override
  RTCSignalingState? get signalingState {
    if (closed) {
      return RTCSignalingState.RTCSignalingStateClosed;
    }

    return _signalingState;
  }

  // Follows the last description applied, like a real connection: an offer waits for its answer
  // in have-local-offer (or have-remote-offer), and the answer brings it back to stable. A later
  // offer leaves stable again, so the SDK defers a renegotiation until the pending one is answered.
  RTCSignalingState _signalingState = RTCSignalingState.RTCSignalingStateStable;

  void _updateSignalingState(RTCSessionDescription description, {required bool local}) {
    if (description.type == _offerType) {
      _signalingState = local
          ? RTCSignalingState.RTCSignalingStateHaveLocalOffer
          : RTCSignalingState.RTCSignalingStateHaveRemoteOffer;
    } else if (description.type == _answerType) {
      _signalingState = RTCSignalingState.RTCSignalingStateStable;
    }
  }

  @override
  Future<RTCDataChannel> createDataChannel(String label, RTCDataChannelInit dataChannelDict) async {
    final dc = MockDataChannel(dataChannelDict.id, label);
    if (label == '_reliable') {
      if (mockEchoReliableChannel) dc.onMessageSend = (message) => dc.onMessage?.call(message);
      _dataChannels.add(dc);
      onMockReliableChannelCreated?.call(dc);
    }
    return dc;
  }

  @override
  RTCDTMFSender createDtmfSender(MediaStreamTrack track) {
    // TODO: implement createDtmfSender
    throw UnimplementedError();
  }

  @override
  Future<void> dispose() async {
    await close();
  }

  @override
  // TODO: implement getConfiguration
  Map<String, dynamic> get getConfiguration => throw UnimplementedError();

  @override
  List<MediaStream?> getLocalStreams() => List.empty();

  @override
  Future<List<RTCRtpReceiver>> getReceivers() async => List.empty();

  @override
  List<MediaStream?> getRemoteStreams() => List.empty();

  @override
  Future<List<RTCRtpSender>> getSenders() async => List.empty();

  /// While set, [getStats] waits for it, so a test decides when a stats read ends.
  Future<void>? statsGate;

  /// Completes when a [getStats] call starts while [statsGate] is set.
  final statsHeld = Completer<void>();

  @override
  Future<List<StatsReport>> getStats([MediaStreamTrack? track]) async {
    if (statsGate != null && !statsHeld.isCompleted) statsHeld.complete();
    await statsGate;
    return [
      if (selectedCandidatePairId != null) ...[
        StatsReport('T01', 'transport', 0, {'selectedCandidatePairId': selectedCandidatePairId}),
        StatsReport(selectedCandidatePairId!, 'candidate-pair', 0, {
          'localCandidateId': 'L-$selectedCandidatePairId',
          'remoteCandidateId': 'R-$selectedCandidatePairId',
        }),
        StatsReport('L-$selectedCandidatePairId', 'local-candidate', 0, {
          if (statsHaveUfrags && selectedPair != null) 'usernameFragment': selectedPair!.local,
        }),
        StatsReport('R-$selectedCandidatePairId', 'remote-candidate', 0, {
          if (statsHaveUfrags && selectedPair != null) 'usernameFragment': selectedPair!.remote,
        }),
      ],
    ];
  }

  /// Reported as the transport's selected candidate pair by [getStats], which reports no
  /// transport while it is null.
  String? selectedCandidatePairId;

  @override
  /// New objects on every call, as the native platforms return, sharing the state of the
  /// transceivers [addTransceiver] made. Unlike the ones [addTransceiver] returned they carry
  /// their transceiver id, see [MockRtpTransceiver.transceiverId].
  Future<List<RTCRtpTransceiver>> getTransceivers() async => _addedTransceivers.map((t) => t.copy()).toList();

  @override
  Future<void> removeStream(MediaStream stream) async {}

  @override
  Future<bool> removeTrack(RTCRtpSender sender) async => true;

  /// Last configuration applied via [setConfiguration] (set on resume, when the
  /// server hands out new ICE servers in the `ReconnectResponse`).
  Map<String, dynamic>? appliedConfiguration;

  /// While set, [setConfiguration] waits for it, so a test decides when applying ends.
  Future<void>? setConfigurationGate;

  /// Completes when a [setConfiguration] call starts while [setConfigurationGate] is set.
  final setConfigurationHeld = Completer<void>();

  @override
  Future<void> setConfiguration(Map<String, dynamic> configuration) async {
    if (setConfigurationGate != null && !setConfigurationHeld.isCompleted) setConfigurationHeld.complete();
    await setConfigurationGate;
    appliedConfiguration = configuration;
  }

  /// Configuration the SDK created this peer connection with.
  Map<String, dynamic>? createConfiguration;

  static Future<RTCPeerConnection> create(
    Map<String, dynamic> configuration, [
    Map<String, dynamic>? constraints,
  ]) async => MockPeerConnection()..createConfiguration = configuration;

  // The next offer carries new ICE credentials. The mock has no ICE agent to restart.
  @override
  Future<void> restartIce() async => _restartPending = true;
}

class MockRtpSender implements RTCRtpSender {
  MockRtpSender(this.track, {this.senderId = 'sender'});

  @override
  final String senderId;

  @override
  MediaStreamTrack? track;

  @override
  Future<void> replaceTrack(MediaStreamTrack? track) async => this.track = track;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// What the copies of one mock transceiver share, as the native objects behind them do.
class MockTransceiverState {
  MockTransceiverState(this.direction);

  TransceiverDirection direction;
  TransceiverDirection? currentDirection;

  /// Set once an offer includes the transceiver.
  String? mid;

  List<RTCRtpCodecCapability>? codecPreferences;

  /// While set, [MockRtpTransceiver.stop] throws it.
  Object? stopError;

  /// [MockPeerConnection.createdOffers] when the transceiver stopped, null while it runs.
  int? stoppedAfterOffers;
}

class MockRtpTransceiver implements RTCRtpTransceiver {
  MockRtpTransceiver(
    RTCRtpSender sender, {
    String id = 'transceiver',
    String kind = 'video',
    TransceiverDirection direction = TransceiverDirection.SendRecv,
    MockPeerConnection? peerConnection,
  }) : this._(sender, id, MockRtpReceiver(id, kind), MockTransceiverState(direction), peerConnection, true);

  MockRtpTransceiver._(this.sender, this._id, this.receiver, this.state, this._peerConnection, this._fromAdd);

  @override
  final RTCRtpSender sender;

  @override
  final RTCRtpReceiver receiver;

  final String _id;
  final bool _fromAdd;

  /// The mid, as on iOS and macOS. Empty until an offer gives the transceiver one, and for good on
  /// the object addTransceiver returned. Objects from getTransceivers carry the current one.
  @override
  String get transceiverId => _fromAdd ? '' : state.mid ?? '';

  final MockTransceiverState state;
  final MockPeerConnection? _peerConnection;

  /// Another object for the same transceiver, as getTransceivers returns.
  MockRtpTransceiver copy() => MockRtpTransceiver._(sender, _id, receiver, state, _peerConnection, false);

  /// Finds the transceiver by mid, as on iOS and macOS, so an empty id reaches the first
  /// transceiver without one.
  @override
  Future<void> setCodecPreferences(List<RTCRtpCodecCapability> codecs) async {
    final pc = _peerConnection;
    if (pc?.setCodecPreferencesGate != null && !pc!.setCodecPreferencesHeld.isCompleted) {
      pc.setCodecPreferencesHeld.complete();
    }
    await pc?.setCodecPreferencesGate;
    final id = transceiverId;
    final target = (_peerConnection?._addedTransceivers ?? [this])
        .where((t) => id.isEmpty ? t.state.mid == null : t.state.mid == id)
        .firstOrNull;
    if (target == null) throw Exception('transceiver not found');
    target.state.codecPreferences = List.of(codecs);
  }

  @override
  Future<TransceiverDirection> getDirection() async => state.direction;

  @override
  Future<TransceiverDirection?> getCurrentDirection() async => state.currentDirection;

  @override
  Future<void> stop() async {
    final error = state.stopError;
    if (error != null) throw error;
    state.direction = TransceiverDirection.Stopped;
    state.stoppedAfterOffers = _peerConnection?.createdOffers ?? 0;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class MockRtpReceiver implements RTCRtpReceiver {
  MockRtpReceiver(String id, String kind) : receiverId = 'receiver-$id', track = _MockReceiverTrack(id, kind);

  @override
  final String receiverId;

  @override
  final MediaStreamTrack track;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MockReceiverTrack implements MediaStreamTrack {
  _MockReceiverTrack(this.id, this.kind);

  @override
  final String id;

  @override
  final String kind;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
