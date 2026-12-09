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
import 'dart:convert';
import 'dart:typed_data';

import 'package:fixnum/fixnum.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show RTCDataChannelMessage;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/core/engine.dart';
import 'package:livekit_client/src/core/signal_client.dart';
import 'package:livekit_client/src/core/transport.dart' show PeerConnectionCreate, Transport;
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import '../core/signal_client_test.dart';
import 'peerconnection_mock.dart';
import 'test_data.dart';
import 'websocket_mock.dart';

/// The peer connection mode of this test run, picked with
/// `flutter test --dart-define=LK_TEST_SINGLE_PC=true` or `=false`. Unset, tests
/// follow the SDK default.
const bool? testSinglePeerConnection = bool.hasEnvironment('LK_TEST_SINGLE_PC')
    ? bool.fromEnvironment('LK_TEST_SINGLE_PC')
    : null;

/// [options] in the mode of this test run, or in [pinned] when a test needs one mode.
ConnectOptions testConnectOptions([ConnectOptions options = const ConnectOptions(), bool? pinned]) {
  final mode = pinned ?? testSinglePeerConnection;
  return mode == null ? options : options.copyWith(singlePeerConnection: mode);
}

/// Whether [uri] opens a resume: `reconnect=1` on /rtc, a JoinRequest marked
/// as a reconnect on /rtc/v1.
bool isResumeUri(Uri uri) {
  if (uri.queryParameters['reconnect'] == '1') return true;
  final joinRequest = uri.queryParameters['join_request'];
  if (joinRequest == null) return false;
  final wrapped = lk_rtc.WrappedJoinRequest.fromBuffer(base64Url.decode(joinRequest));
  return lk_rtc.JoinRequest.fromBuffer(wrapped.joinRequest).reconnect;
}

class E2EContainer {
  late MockWebSocketConnector wsConnector;
  late SignalClient client;
  late Room room;
  late Engine engine;

  /// All `DataPacket`s sent by the SDK over the (publisher) reliable data channel
  /// since [connectRoom] returned. Populated only when [captureOutbound] is true.
  final List<lk_models.DataPacket> capturedDataPackets = [];

  /// Whether the mock server answers the offers of a single peer connection by
  /// itself. Tests that answer them, or hold a join, turn it off.
  bool autoAnswerOffers;

  /// Offers of a single peer connection the mock has not answered yet, oldest
  /// first. A server answers every offer, in order.
  final List<lk_rtc.SessionDescription> _pendingOffers = [];
  int _answeredOffers = 0;

  /// The transport a connect and a resume wait for: the subscriber with two
  /// peer connections, the one peer connection otherwise.
  Transport get primaryTransport => engine.subscriber ?? engine.publisher!;

  E2EContainer({
    RoomOptions roomOptions = const RoomOptions(),
    PeerConnectionCreate peerConnectionCreate = MockPeerConnection.create,
    this.autoAnswerOffers = true,
  }) {
    wsConnector = MockWebSocketConnector()..onSend = _onSignalRequest;
    client = SignalClient(wsConnector.connect);
    engine = Engine(
      connectOptions: testConnectOptions(),
      roomOptions: roomOptions,
      signalClient: client,
      peerConnectionCreate: peerConnectionCreate,
    );
    room = Room(engine: engine);
  }

  Future<void> dispose() async {
    await room.dispose();
  }

  /// Connect the room. If [localClientProtocol] is non-null, the join response
  /// is rewritten so the local participant's [Participant.clientProtocol] takes
  /// that value (used to exercise v1 vs v2 caller paths in self-loop tests).
  /// When [captureOutbound] is true, all DataPackets sent over the reliable
  /// data channel are recorded in [capturedDataPackets]. [otherParticipants]
  /// are already in the room when it joins.
  Future<void> connectRoom({
    int? localClientProtocol,
    bool captureOutbound = false,
    ConnectOptions? connectOptions,
    @Deprecated('mirrors the deprecated Room.connect parameter') RoomOptions? roomOptions,
    lk_models.ClientConfiguration? clientConfiguration,
    List<lk_models.ParticipantInfo> otherParticipants = const [],
    bool? singlePeerConnection,
  }) async {
    final options = testConnectOptions(connectOptions ?? const ConnectOptions(), singlePeerConnection);
    final connectFuture = room.connect(
      exampleUri,
      token,
      connectOptions: options,
      // ignore: deprecated_member_use_from_same_package
      roomOptions: roomOptions,
    );
    unawaited(
      answerJoin(
        localClientProtocol: localClientProtocol,
        clientConfiguration: clientConfiguration,
        otherParticipants: otherParticipants,
      ),
    );

    await connectFuture;
    _expectMode(options.singlePeerConnection);

    // Simulate the SFU stamping `participantIdentity` on forwarded packets that
    // don't carry it (data-stream header/chunk/trailer come from streamText without
    // it). Without this shim, the v2 RPC sender-validation check (correctly) rejects
    // every self-loop response as "from an empty sender".
    _installSfuIdentityShim();

    if (captureOutbound) {
      _installOutboundCapture();
    }
  }

  void _installSfuIdentityShim() {
    final localIdentity = room.localParticipant?.identity ?? '';
    if (localIdentity.isEmpty) return;
    for (final dc in mockDataChannels) {
      final existing = dc.onMessageSend;
      dc.onMessageSend = (RTCDataChannelMessage message) {
        RTCDataChannelMessage forwarded = message;
        try {
          final packet = lk_models.DataPacket.fromBuffer(message.binary);
          if (packet.participantIdentity.isEmpty) {
            packet.participantIdentity = localIdentity;
            forwarded = RTCDataChannelMessage.fromBinary(Uint8List.fromList(packet.writeToBuffer()));
          }
        } catch (_) {
          // not a DataPacket — forward unchanged
        }
        existing?.call(forwarded);
      };
    }
  }

  /// Answer the signal connection the SDK just opened the way the server does
  /// for a (re)join. On /rtc that is a `JoinResponse` followed by the subscriber
  /// offer. On /rtc/v1 the client offers its one peer connection instead, and
  /// [autoAnswerOffers] answers it. Used by [connectRoom] and by tests that
  /// drive a full reconnect.
  Future<void> answerJoin({
    int? localClientProtocol,
    lk_models.ClientConfiguration? clientConfiguration,
    List<lk_models.ParticipantInfo> otherParticipants = const [],
  }) async {
    // Give the SDK a tick to start waiting for the join response.
    await Future<void>.delayed(const Duration(milliseconds: 1));
    var resp = _buildJoinResponse(localClientProtocol, clientConfiguration);
    if (otherParticipants.isNotEmpty) {
      // A copy: the default response is shared by every test.
      resp = lk_rtc.SignalResponse(join: resp.join.deepCopy()..otherParticipants.addAll(otherParticipants));
    }
    final singlePC = isSinglePeerConnectionPath;
    // The one connection carries the data both ways, so the server echoes what
    // its reliable channel sends, as the pair of channels does for two.
    mockEchoReliableChannel = singlePC;
    wsConnector.onData(resp.writeToBuffer());
    if (!singlePC) wsConnector.onData(offerResponse.writeToBuffer());
  }

  /// Whether the signal connection the SDK opened last is on the single peer
  /// connection path.
  bool get isSinglePeerConnectionPath {
    final segments = wsConnector.uri?.pathSegments ?? const [];
    return segments.length >= 2 && segments[segments.length - 2] == 'rtc' && segments.last == 'v1';
  }

  /// Answers an offer of a single peer connection, as the server does. An ICE
  /// restart offer also moves the connection to a new candidate pair, which a
  /// resume waits for.
  void _onSignalRequest(List<int> data) {
    final lk_rtc.SignalRequest request;
    try {
      request = lk_rtc.SignalRequest.fromBuffer(data);
    } catch (_) {
      return;
    }
    if (!request.hasOffer() || !isSinglePeerConnectionPath) return;
    _pendingOffers.add(request.offer);
    if (autoAnswerOffers) _answerPendingOffers();
  }

  void _answerPendingOffers() {
    final offers = [..._pendingOffers];
    _pendingOffers.clear();
    offers.forEach(_answerOffer);
  }

  void _answerOffer(lk_rtc.SessionDescription offer) {
    _answeredOffers++;
    final localUfrag = RegExp(r'a=ice-ufrag:(\S+)').firstMatch(offer.sdp)?.group(1) ?? 'local0';
    final remoteUfrag = localUfrag.replaceFirst('local', 'remote');
    unawaited(
      Future<void>(() {
        wsConnector.onData(
          lk_rtc.SignalResponse(
            answer: lk_rtc.SessionDescription(type: 'answer', sdp: 'v=0\r\na=ice-ufrag:$remoteUfrag\r\n', id: offer.id),
          ).writeToBuffer(),
        );
        final pc = engine.publisher?.pc;
        if (pc is MockPeerConnection && pc.selectedPair != null && pc.selectedPair!.local != localUfrag) {
          pc.selectPair(localUfrag, remoteUfrag);
        }
      }),
    );
  }

  /// Ends a join that a test held by sending the join response itself: sends
  /// the subscriber offer on /rtc, or answers the client's offer on /rtc/v1.
  /// Turns [autoAnswerOffers] back on.
  Future<void> completeJoin() async {
    if (isSinglePeerConnectionPath) return answerHeldOffer();
    autoAnswerOffers = true;
    wsConnector.onData(offerResponse.writeToBuffer());
  }

  /// Answers the offer of a single peer connection that a test held by turning
  /// [autoAnswerOffers] off, waiting for it if it was not sent yet, and turns
  /// [autoAnswerOffers] back on. Does nothing on /rtc, where the client offers
  /// nothing the server must answer for a join or a resume.
  Future<void> answerHeldOffer() async {
    autoAnswerOffers = true;
    if (!isSinglePeerConnectionPath) return;
    // An offer sent from here on is answered on its own.
    final answeredBefore = _answeredOffers;
    for (var i = 0; i < 300; i++) {
      _answerPendingOffers();
      if (_answeredOffers > answeredBefore) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    throw StateError('the SDK sent no offer to answer');
  }

  /// Fails a connect that did not end in the mode it asked for, which would
  /// otherwise let a run in one mode quietly test the other.
  void _expectMode(bool singlePeerConnection) {
    final v1 = engine.signalClient.useV1SignalPath;
    final hasSubscriber = engine.subscriber != null;
    if (v1 != singlePeerConnection || hasSubscriber == singlePeerConnection) {
      throw StateError(
        'asked for ${singlePeerConnection ? 'one' : 'two'} peer connections, '
        'connected with v1 path $v1 and subscriber ${hasSubscriber ? 'present' : 'absent'}',
      );
    }
  }

  lk_rtc.SignalResponse _buildJoinResponse(
    int? localClientProtocol,
    lk_models.ClientConfiguration? clientConfiguration,
  ) {
    if (localClientProtocol == null && clientConfiguration == null) {
      return joinResponse;
    }
    final localInfo = localParticipantData.deepCopy();
    if (localClientProtocol != null) {
      localInfo.clientProtocol = localClientProtocol;
    }
    final join = lk_rtc.JoinResponse(
      room: lk_models.Room(name: 'room_name', sid: 'room_sid'),
      participant: localInfo,
      subscriberPrimary: true,
      serverVersion: '99.999',
      serverInfo: lk_models.ServerInfo(version: '1.8.0'),
    );
    if (clientConfiguration != null) {
      join.clientConfiguration = clientConfiguration;
    }
    return lk_rtc.SignalResponse(join: join);
  }

  void _installOutboundCapture() {
    // Wrap every reliable data channel's onMessageSend so we record outbound packets
    // before the loopback fires. The mock pairs two channels into a publisher/subscriber
    // loop; wrapping both keeps the loop intact.
    for (final dc in mockDataChannels) {
      final existing = dc.onMessageSend;
      dc.onMessageSend = (RTCDataChannelMessage message) {
        try {
          capturedDataPackets.add(lk_models.DataPacket.fromBuffer(message.binary));
        } catch (_) {
          // ignore non-DataPacket messages
        }
        existing?.call(message);
      };
    }
  }

  /// Inject a remote participant into the room with the given identity and
  /// client protocol. Returns the [RemoteParticipant] once the SDK has processed
  /// the synthetic [ParticipantUpdate].
  Future<void> simulateRemoteParticipantJoin(
    String identity, {
    int? clientProtocol,
    String? sid,
    List<lk_models.ClientInfo_Capability> capabilities = const [],
  }) async {
    clientProtocol ??= ClientProtocolVersion.current.toIntValue();
    final info = lk_models.ParticipantInfo(
      sid: sid ?? '${identity}_sid',
      identity: identity,
      state: lk_models.ParticipantInfo_State.ACTIVE,
      clientProtocol: clientProtocol,
      capabilities: capabilities,
    );
    final resp = lk_rtc.SignalResponse(
      update: lk_rtc.ParticipantUpdate(participants: [info]),
    );
    wsConnector.onData(resp.writeToBuffer());
    // Let the signal listener process the update.
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }

  /// Synthesize a disconnect for a previously injected remote participant.
  Future<void> simulateRemoteParticipantDisconnect(String identity, {String? sid}) async {
    final info = lk_models.ParticipantInfo(
      sid: sid ?? '${identity}_sid',
      identity: identity,
      state: lk_models.ParticipantInfo_State.DISCONNECTED,
    );
    final resp = lk_rtc.SignalResponse(
      update: lk_rtc.ParticipantUpdate(participants: [info]),
    );
    wsConnector.onData(resp.writeToBuffer());
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }

  /// Feed a raw DataPacket into the subscriber-side data channel as if a remote
  /// participant had sent it.
  void deliverInboundDataPacket(lk_models.DataPacket packet) {
    // Find the subscriber data channel (the one whose `onMessage` is wired up by
    // the engine to receive incoming packets). In the mock both channels in a
    // pair end up with an onMessage handler — feed it into the one that the
    // local engine treats as inbound.
    final channel = findMockDataChannelByLabel('_reliable', requireListener: true);
    if (channel == null) {
      throw StateError('No reliable mock data channel available; was connectRoom() awaited?');
    }
    channel.onMessage?.call(RTCDataChannelMessage.fromBinary(Uint8List.fromList(packet.writeToBuffer())));
  }

  void simulateInboundRpcAck(String fromIdentity, String requestId) {
    deliverInboundDataPacket(
      lk_models.DataPacket(
        kind: lk_models.DataPacket_Kind.RELIABLE,
        participantIdentity: fromIdentity,
        rpcAck: lk_models.RpcAck(requestId: requestId),
      ),
    );
  }

  void simulateInboundRpcResponse(
    String fromIdentity,
    String requestId, {
    String? payload,
    lk_models.RpcError? error,
  }) {
    deliverInboundDataPacket(
      lk_models.DataPacket(
        kind: lk_models.DataPacket_Kind.RELIABLE,
        participantIdentity: fromIdentity,
        rpcResponse: lk_models.RpcResponse(
          requestId: requestId,
          payload: error == null ? payload : null,
          error: error,
        ),
      ),
    );
  }

  /// Simulate a v2 RPC response data stream from [fromIdentity] for [requestId].
  /// Sends the header, one chunk containing [payload], and a trailer.
  void simulateInboundV2RpcResponseStream(String fromIdentity, String requestId, String payload) {
    _simulateInboundTextStream(
      fromIdentity: fromIdentity,
      topic: kRpcResponseTopic,
      attributes: {kRpcAttrRequestId: requestId},
      body: payload,
    );
  }

  /// Simulate a malformed v2 RPC response data stream without a request ID.
  void simulateInboundV2RpcResponseStreamWithoutRequestId(String fromIdentity, String payload) {
    _simulateInboundTextStream(
      fromIdentity: fromIdentity,
      topic: kRpcResponseTopic,
      attributes: const {},
      body: payload,
    );
  }

  /// Simulate a v2 RPC request data stream from [fromIdentity].
  void simulateInboundV2RpcRequestStream({
    required String fromIdentity,
    required String requestId,
    required String method,
    required String payload,
    int responseTimeoutMs = 10000,
  }) {
    _simulateInboundTextStream(
      fromIdentity: fromIdentity,
      topic: kRpcRequestTopic,
      attributes: {
        kRpcAttrRequestId: requestId,
        kRpcAttrMethod: method,
        kRpcAttrResponseTimeoutMs: responseTimeoutMs.toString(),
        kRpcAttrVersion: '2',
      },
      body: payload,
    );
  }

  void _simulateInboundTextStream({
    required String fromIdentity,
    required String topic,
    required Map<String, String> attributes,
    required String body,
  }) {
    final streamId = '$topic-${attributes[kRpcAttrRequestId] ?? DateTime.now().microsecondsSinceEpoch}';
    final header = lk_models.DataStream_Header(
      streamId: streamId,
      mimeType: 'text/plain',
      topic: topic,
      timestamp: Int64(DateTime.now().millisecondsSinceEpoch),
      totalLength: Int64(body.length),
      attributes: attributes.entries,
      textHeader: lk_models.DataStream_TextHeader(),
    );
    deliverInboundDataPacket(
      lk_models.DataPacket(
        kind: lk_models.DataPacket_Kind.RELIABLE,
        participantIdentity: fromIdentity,
        streamHeader: header,
      ),
    );

    final chunk = lk_models.DataStream_Chunk(
      streamId: streamId,
      chunkIndex: Int64(0),
      content: Uint8List.fromList(body.codeUnits),
    );
    deliverInboundDataPacket(
      lk_models.DataPacket(
        kind: lk_models.DataPacket_Kind.RELIABLE,
        participantIdentity: fromIdentity,
        streamChunk: chunk,
      ),
    );

    final trailer = lk_models.DataStream_Trailer(streamId: streamId);
    deliverInboundDataPacket(
      lk_models.DataPacket(
        kind: lk_models.DataPacket_Kind.RELIABLE,
        participantIdentity: fromIdentity,
        streamTrailer: trailer,
      ),
    );
  }
}
