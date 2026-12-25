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

// ignore_for_file: deprecated_member_use_from_same_package

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data' show Uint8List;

import 'package:flutter/foundation.dart' show kDebugMode, kIsWeb;

import 'package:collection/collection.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:meta/meta.dart';

import '../e2ee/e2ee_manager.dart';
import '../e2ee/options.dart';
import '../events.dart';
import '../exceptions.dart';
import '../extensions.dart';
import '../internal/events.dart';
import '../internal/types.dart';
import '../logger.dart' show logger;
import '../managers/event.dart';
import '../options.dart';
import '../proto/livekit_models.pb.dart' as lk_models;
import '../proto/livekit_rtc.pb.dart' as lk_rtc;
import '../publication/local.dart';
import '../support/abort_token.dart';
import '../support/disposable.dart';
import '../support/platform.dart' show lkBrowser, lkPlatformIsTest, lkPlatformIs, BrowserType, PlatformType;
import '../support/region_url_provider.dart';
import '../support/reusable_completer.dart';
import '../support/websocket.dart';
import '../track/local/local.dart';
import '../track/local/video.dart';
import '../types/internal.dart';
import '../types/other.dart';
import '../utils/data_packet_buffer.dart';
import '../utils/ttl_map.dart';
import 'ice_restart_stats_fallback.dart';
import 'signal_client.dart';
import 'transport.dart';

const maxRetryDelay = 7000;

const defaultRetryDelaysInMs = [
  0,
  300,
  2 * 2 * 300,
  3 * 3 * 300,
  4 * 4 * 300,
  maxRetryDelay,
  maxRetryDelay,
  maxRetryDelay,
  maxRetryDelay,
  maxRetryDelay,
];

/// Upper bound of the random delay used for the first retry, whose base delay is 0.
///
/// Kept well under the 300ms of the second retry: the first attempt exists to recover from a
/// brief blip straight away, so the window only has to be wide enough to pull a herd of clients
/// apart, not to back off.
const maxFirstRetryJitterInMs = 150;

/// The delay to wait before reconnect attempt [retryCount], with jitter applied
/// so that clients disconnected by the same event do not retry in lockstep.
@internal
int reconnectDelayInMs(int retryCount) {
  final retryDelay = defaultRetryDelaysInMs[retryCount];

  // A zero base delay has nothing to scale, so it draws from a fixed window instead.
  if (retryDelay == 0) {
    return (math.Random().nextDouble() * maxFirstRetryJitterInMs).round();
  }

  // Jitter scales with the delay (+/-50%) so clients spread out further on later retries.
  return (retryDelay * (0.5 + math.Random().nextDouble())).round();
}

@internal
class Engine extends Disposable with EventsEmittable<EngineEvent> {
  static const _lossyDCLabel = '_lossy';
  static const _reliableDCLabel = '_reliable';
  @internal
  final SignalClient signalClient;

  final PeerConnectionCreate _peerConnectionCreate;

  @internal
  Transport? publisher;

  @internal
  Transport? subscriber;

  @internal
  Transport? get primary => _singlePCMode ? publisher : (_subscriberPrimary ? subscriber : publisher);

  rtc.RTCDataChannel? get dataChannel => _singlePCMode
      ? _reliableDCPub ?? _lossyDCPub
      : (_subscriberPrimary ? _reliableDCSub ?? _lossyDCSub : _reliableDCPub ?? _lossyDCPub);

  // data channels for packets
  rtc.RTCDataChannel? _reliableDCPub;
  rtc.RTCDataChannel? _lossyDCPub;
  rtc.RTCDataChannel? _reliableDCSub;
  rtc.RTCDataChannel? _lossyDCSub;

  /// Connection state of the [Room].
  ConnectionState get connectionState => signalClient.connectionState;

  // true if publisher connection has already been established.
  // this is helpful to know if we need to restart ICE on the publisher connection
  bool _hasPublished = false;

  /// Whether the publisher transport has to be connected and restarted with the
  /// session. In single PC mode it carries subscribed media and data from the
  /// start, as `needsPublisher` is for client-sdk-js's publisher-only mode.
  bool get _publisherRequired => _singlePCMode || _hasPublished;

  bool _failNextV1Path = false;

  /// Set when the server answered /rtc/v1 with ServiceNotFound and the session
  /// fell back to /rtc. Kept across full reconnects, reset by [connect].
  bool _v1PathUnavailable = false;

  /// Testing only: the next connect over the /rtc/v1 path fails as if the server
  /// did not have it (ServiceNotFound), so the client falls back to /rtc and
  /// dual peer connection. Mirrors client-sdk-js's `failNextV1Path`.
  @internal
  void failNextV1Path() => _failNextV1Path = true;

  lk_models.ClientConfiguration? _clientConfiguration;

  // remember url and token for reconnect
  String? url;
  String? token;

  ConnectOptions connectOptions;
  RoomOptions roomOptions;
  FastConnectOptions? fastConnectOptions;

  bool _subscriberPrimary = false;
  bool _singlePCMode = false;

  /// Track sid per media section mid, from the latest server description that
  /// carried one. In single PC mode the receiving track's id is generated
  /// locally, so this is the only way to tell which track arrived.
  Map<String, String> _midToTrackId = const {};

  String? _connectedServerAddress;
  String? get connectedServerAddress => _connectedServerAddress;

  /// A *pending* full-reconnect request. Consumed at the start of each
  /// reconnect attempt, so it is false while an attempt runs unless a new
  /// request arrived mid-attempt — use [isFullReconnectInProgress] to ask
  /// what the running attempt is doing.
  bool get fullReconnectOnNext => _fullReconnectOnNext;

  /// Sets the pending full-reconnect request. A request made while a resume runs also ends that
  /// resume at its next wait, and the next attempt is the full reconnect.
  @internal
  void setFullReconnectOnNext(bool value) {
    final requested = value && !_fullReconnectOnNext;
    _fullReconnectOnNext = value;
    // the server has given up on the session a running resume would restore
    if (requested && _attemptingReconnect && !_attemptIsFullReconnect) {
      _attemptAbort?.abort(_FullReconnectRequested());
    }
  }

  bool _fullReconnectOnNext = false;

  bool _attemptIsFullReconnect = false;

  /// Whether the reconnect attempt currently running is a full reconnect
  /// (as opposed to a resume). False when no attempt is in flight.
  bool get isFullReconnectInProgress => _attemptIsFullReconnect;

  // server-provided ice servers
  List<RTCIceServer> _serverProvidedIceServers = [];

  late EventsListener<SignalEvent> _signalListener = signalClient.createListener(synchronized: true);

  int _reconnectAttempts = 0;
  Timer? _reconnectTimeout;
  DateTime? _reconnectStart;

  // Every connect() starts a new session and closes the one before it. A closed session never
  // reopens, so work that captured one can tell it no longer owns the connection.
  _Session _session = _Session();

  bool get isClosed => _session.isClosed;

  bool get isPendingReconnect => _reconnectStart != null && _reconnectTimeout != null;

  final int _reconnectCount = defaultRetryDelaysInMs.length;

  bool _attemptingReconnect = false;

  /// Ends the running reconnect attempt early: a full reconnect request, a signal drop or the
  /// engine closing.
  AbortToken? _attemptAbort;

  /// A Leave asking for a full reconnect that already ended a resume, see resumeConnection. Its
  /// turn in the serialized signal handlers comes later and must not request another one.
  SignalLeaveEvent? _leaveActedOn;

  RegionUrlProvider? _regionUrlProvider;

  lk_models.ServerInfo? _serverInfo;

  lk_models.ServerInfo? get serverInfo => _serverInfo;

  final Map<Reliability, bool> _dcBufferStatus = {
    Reliability.reliable: true,
    Reliability.lossy: false,
  };

  // Completed whenever something a waiting send depends on changes: a buffer status, the reconnect
  // state or closure. A wait checks its condition again each time it wakes.
  final ReusableCompleter<void> _sendStateChanged = ReusableCompleter<void>();

  void _setBufferStatus(Reliability kind, bool isLow) {
    _dcBufferStatus[kind] = isLow;
    _sendStateChanged.complete();
  }

  List<lk_models.Codec>? _enabledPublishCodecs;

  List<lk_models.Codec>? get enabledPublishCodecs => _enabledPublishCodecs;

  E2EEManager? _e2eeManager;

  E2EEManager? get e2eeManager => _e2eeManager;

  void setE2eeManager(E2EEManager? e2eeManager) {
    _e2eeManager = e2eeManager;
  }

  // E2E reliability for data channels
  int _reliableDataSequence = 1;
  final DataPacketBuffer _reliableMessageBuffer = DataPacketBuffer(
    maxBufferSize: 64 * 1024 * 1024, // 64MB
    maxPacketCount: 1000, // max 1000 packets
  );
  final TTLMap<String, int> _reliableReceivedState = TTLMap<String, int>(30000);
  bool _reconnecting = false;
  bool get _isReconnecting => _reconnecting;
  set _isReconnecting(bool value) {
    _reconnecting = value;
    _sendStateChanged.complete();
  }

  Completer<void>? _publisherConnectionCompleter;

  String? _reliableParticipantKey(lk_models.DataPacket packet) {
    if (packet.hasParticipantSid() && packet.participantSid.isNotEmpty) {
      return packet.participantSid;
    }
    logger.fine(
      'Reliable packet missing participant SID (identity: ${packet.participantIdentity}), skipping dedupe handling',
    );
    return null;
  }

  void _clearReconnectTimeout() {
    if (_reconnectTimeout != null) {
      _reconnectTimeout?.cancel();
      _reconnectTimeout = null;
    }
  }

  void _clearPendingReconnect() {
    _clearReconnectTimeout();
    _reconnectAttempts = 0;
    _reconnectStart = null;
  }

  Engine({
    required this.connectOptions,
    required this.roomOptions,
    SignalClient? signalClient,
    PeerConnectionCreate? peerConnectionCreate,
    E2EEManager? e2eeManager,
  }) : signalClient = signalClient ?? SignalClient(LiveKitWebSocket.connect),
       _peerConnectionCreate = peerConnectionCreate ?? rtc.createPeerConnection,
       _e2eeManager = e2eeManager {
    if (kDebugMode) {
      // log all EngineEvents
      events.listen((event) => logger.fine('[EngineEvent] $objectId $event'));
    }

    _setUpEngineListeners();
    _setUpSignalListeners();

    onDispose(() async {
      await cleanUp();
      await events.dispose();
      await _signalListener.dispose();
      _reliableReceivedState.dispose();
    });
  }

  @override
  Future<bool> dispose() {
    // Disposal callbacks run in reverse registration order and may await engine work.
    markClosed();
    return super.dispose();
  }

  Future<void> connect(
    String url,
    String token, {
    ConnectOptions? connectOptions,
    RoomOptions? roomOptions,
    FastConnectOptions? fastConnectOptions,
    RegionUrlProvider? regionUrlProvider,
  }) async {
    // Work from the previous connection, such as a full reconnect still tearing down, may still
    // be running. Closing its session stops it, and it leaves the reconnect state to this one.
    _closeSession();
    _session = _Session();
    _attemptingReconnect = false;
    _attemptIsFullReconnect = false;
    // a new connection, possibly to another server, probes /rtc/v1 again
    _v1PathUnavailable = false;
    // disconnect() cancels the signal listeners when it stops a pending
    // reconnect, so a connect starts from a fresh set.
    await _signalListener.cancelAll();
    _recreateSignalListener();
    await _connect(
      url,
      token,
      connectOptions: connectOptions,
      roomOptions: roomOptions,
      fastConnectOptions: fastConnectOptions,
      regionUrlProvider: regionUrlProvider,
    );
  }

  // Shared by connect() and restartConnection(). Keeps the session, so a disconnect()
  // that lands while a full reconnect is connecting stays in effect.
  Future<void> _connect(
    String url,
    String token, {
    ConnectOptions? connectOptions,
    RoomOptions? roomOptions,
    FastConnectOptions? fastConnectOptions,
    RegionUrlProvider? regionUrlProvider,
  }) async {
    this.url = url;
    this.token = token;
    // update new options (if exists)
    this.connectOptions = connectOptions ?? this.connectOptions;
    this.roomOptions = roomOptions ?? this.roomOptions;
    this.fastConnectOptions = fastConnectOptions;

    if (regionUrlProvider != null) {
      _regionUrlProvider = regionUrlProvider;
    }

    final connectStopwatch = Stopwatch()..start();
    // disconnect() or Room.dispose() can land while this runs. They close the session, and what
    // this method opened after that is theirs to find nothing of.
    final session = _session;

    try {
      // wait for socket to connect rtc server
      // once this server turned out not to serve /rtc/v1, full reconnects go
      // straight to /rtc instead of probing v1 again
      final signalOptions = _v1PathUnavailable
          ? this.connectOptions.copyWith(singlePeerConnection: false)
          : this.connectOptions;
      try {
        if (_failNextV1Path && signalOptions.singlePeerConnection) {
          _failNextV1Path = false;
          throw ConnectException('Simulated v1 path failure', reason: ConnectionErrorReason.ServiceNotFound);
        }
        await signalClient.connect(
          url,
          token,
          connectOptions: signalOptions,
          roomOptions: this.roomOptions,
        );
      } on ConnectException catch (e) {
        // If v1 path returned ServiceNotFound, fall back to v0 (dual PC)
        if (e.reason == ConnectionErrorReason.ServiceNotFound && signalOptions.singlePeerConnection) {
          logger.warning('v1 signal path not found, falling back to dual PC mode');
          _v1PathUnavailable = true;
          await signalClient.connect(
            url,
            token,
            connectOptions: signalOptions.copyWith(singlePeerConnection: false),
            roomOptions: this.roomOptions,
          );
        } else {
          rethrow;
        }
      }
      if (session.isClosed) {
        await signalClient.cleanUp();
        throw UnexpectedConnectionState('Engine closed while connecting');
      }

      // wait for join response
      await events.waitFor<EngineJoinResponseEvent>(
        duration: this.connectOptions.timeouts.connection,
        onTimeout: () => throw ConnectException(
          'Timed out waiting for SignalJoinResponseEvent',
          reason: ConnectionErrorReason.Timeout,
        ),
      );
      // The join response created the publisher. It derives the start bitrate hint from this
      // attempt's setup time, or from the time elapsed so far for an offer created before then.
      publisher?.setConnectStopwatch(connectStopwatch);

      logger.fine('Waiting for engine to connect...');

      // wait until primary pc is connected
      await events.waitFor<EnginePeerStateUpdatedEvent>(
        filter: (event) => event.isPrimary && event.state.isConnected(),
        duration: this.connectOptions.timeouts.connection,
        onTimeout: () => throw MediaConnectException(
          'Timed out waiting for PeerConnection to connect, please check your network for ice connectivity',
        ),
      );
      if (session.isClosed) {
        await cleanUp();
        throw UnexpectedConnectionState('Engine closed while connecting');
      }
      connectStopwatch.stop();
      logger.info('connection setup took ${connectStopwatch.elapsedMilliseconds} ms');
      events.emit(const EngineConnectedEvent());
    } catch (error) {
      logger.fine('Connect Error $error');

      // A closed session has nothing left to announce to.
      if (session.isClosed) rethrow;

      // during a reconnect this connect() runs inside restartConnection and
      // attemptReconnect owns disconnect emission, emitting here as well
      // would produce two events for one failure
      if (!_isReconnecting && !_attemptingReconnect) {
        events.emit(
          EngineDisconnectedEvent(
            reason: error is CertificatePinningException
                ? DisconnectReason.signalingConnectionFailure
                : DisconnectReason.joinFailure,
          ),
        );
      }
      rethrow;
    }
  }

  // resets internal state to a re-usable state
  Future<void> cleanUp() async {
    logger.fine('[$objectId] cleanUp()');

    await publisher?.dispose();
    publisher = null;
    _hasPublished = false;

    await subscriber?.dispose();
    subscriber = null;

    _singlePCMode = false;
    _midToTrackId = const {};

    await signalClient.cleanUp();

    setFullReconnectOnNext(false);
    _attemptingReconnect = false;

    // Reset reliability state
    _reliableDataSequence = 1;
    _reliableMessageBuffer.clear();
    _reliableReceivedState.clear();
    _isReconnecting = false;

    _clearPendingReconnect();
  }

  @internal
  Future<lk_models.TrackInfo> addTrack(lk_rtc.AddTrackRequest req) async {
    // send request to add track
    signalClient.sendAddTrack(req);

    // wait for response, or timeout
    final event = await _signalListener.waitFor<SignalLocalTrackPublishedEvent>(
      filter: (event) => event.cid == req.cid,
      duration: connectOptions.timeouts.publish,
      onTimeout: () => throw TrackPublishException(),
    );

    return event.track;
  }

  @internal
  Future<void> negotiate({bool? iceRestart}) async {
    if (publisher == null) {
      return;
    }
    _hasPublished = true;
    publisher!.negotiate(null);
  }

  Future<void> _onPublisherNegotiationError(Object error) async {
    if (error is NegotiationError) {
      setFullReconnectOnNext(true);
    }
    await handleReconnect(
      ClientDisconnectReason.negotiationFailed,
      reconnectReason: lk_models.ReconnectReason.RR_UNKNOWN,
    );
  }

  bool? isBufferStatusLow(Reliability kind) {
    final dc = _publisherDataChannel(kind);
    if (dc != null) {
      return dc.bufferedAmount! <= dc.bufferedAmountLowThreshold!;
    }
    return null;
  }

  // A full reconnect creates its empty channel before it finishes, and a send made in between
  // is parked for a resume that never comes, so the wait also holds until the reconnect is over.
  Future<void> waitForBufferStatusLow(Reliability kind) =>
      _waitUntil(() => !_isReconnecting && (_dcBufferStatus[kind]! || isBufferStatusLow(kind) == true));

  // Resolves once [isReady] holds, checking it again each time [_sendStateChanged] fires. Fails
  // as soon as the session it started on closes, even when [isReady] already holds, so a wait
  // never carries over to a later connect().
  Future<void> _waitUntil(bool Function() isReady) async {
    final session = _session;
    while (true) {
      if (session.isClosed || isDisposed) {
        throw UnexpectedConnectionState('Engine disconnected');
      }
      if (isReady()) return;
      await _sendStateChanged.future;
    }
  }

  // Holds a reliable send until a reconnect in progress finishes. Fails if the engine closes
  // instead, which is how a reconnect that gives up ends.
  Future<void> _waitForReconnection() async {
    if (_isReconnecting) await _waitUntil(() => !_isReconnecting);
  }

  /// Last reliable sequence the server received, from the reconnect response of the resume in
  /// progress. Messages after it are resent when the resume is done.
  int? _resumeLastMessageSeq;

  Future<void> _resendReliableMessagesForResume(int lastMessageSeq) async {
    logger.fine('Resending reliable messages from sequence $lastMessageSeq');

    final channel = _publisherDataChannel(Reliability.reliable);
    if (channel == null) {
      logger.warning('Reliable data channel is null, cannot resend messages');
      return;
    }

    // Remove acknowledged messages from buffer
    _reliableMessageBuffer.popToSequence(lastMessageSeq);

    // Get remaining messages to resend
    final messagesToResend = _reliableMessageBuffer.getAll();

    if (messagesToResend.isEmpty) {
      logger.fine('No reliable messages to resend');
      return;
    }

    logger.fine('Resending ${messagesToResend.length} reliable messages');

    for (final item in messagesToResend) {
      try {
        await channel.send(item.message);
        logger.fine('Resent reliable message with sequence ${item.sequence}');
      } catch (e) {
        logger.warning('Failed to resend reliable message ${item.sequence}: $e');
      }
    }
  }

  @internal
  Future<void> sendDataPacket(
    lk_models.DataPacket packet, {
    Reliability reliability = Reliability.lossy,
  }) async {
    final isReliable = reliability == Reliability.reliable;
    rtc.RTCDataChannel? channel;
    lk_models.EncryptedPacket? encryptedPacket;

    // A reliable packet sent during a full reconnect has no replay to wait for, so a reliable send
    // waits the reconnect out, the way rust-sdks does. Every wait happens before the sequence
    // number is taken, and the loop runs again if a reconnect started during them.
    while (true) {
      if (isReliable) {
        await _waitForReconnection();
      }

      try {
        if (_subscriberPrimary || _singlePCMode) {
          // make sure publisher transport is connected
          await ensurePublisherConnected();
        }
        await _waitForPublisherDataChannel(reliability);

        // chose data channel
        channel = _publisherDataChannel(reliability);

        if (channel == null) {
          throw UnexpectedStateException('Data channel for ${packet.kind.toSDKType()} is null');
        }
      } catch (_) {
        // A full reconnect that starts during these waits resets the publisher connection and drops
        // the channels. A reliable send waits it out and tries again, a lossy one is not worth
        // sending late.
        if (_isReconnecting) {
          if (isReliable) continue;
          logger.fine('Dropping lossy data packet during reconnection');
          return;
        }
        rethrow;
      }

      encryptedPacket = null;
      if (_e2eeManager != null && _e2eeManager!.isDataChannelEncryptionEnabled) {
        final encryptablePacket = asEncryptablePacket(packet);
        if (encryptablePacket != null) {
          final encryptedData = await _e2eeManager?.encryptData(data: encryptablePacket.writeToBuffer());

          if (encryptedData == null) {
            logger.warning('Failed to encrypt data packet');
            return;
          }

          encryptedPacket = lk_models.EncryptedPacket(
            encryptionType: lk_models.Encryption_Type.GCM,
            encryptedValue: encryptedData.data,
            iv: encryptedData.iv,
            keyIndex: encryptedData.keyIndex,
          );
        }
      }

      if (!isReliable || !_isReconnecting) break;
    }

    // Nothing below awaits before the send, so a reconnect cannot start in between.

    // Add sequence number for reliable packets
    if (isReliable) {
      packet.sequence = _reliableDataSequence++;
    }

    // construct the data channel message
    final dataToSend = encryptedPacket == null
        ? packet
        : lk_models.DataPacket(
            participantIdentity: packet.participantIdentity,
            kind: packet.kind,
            encryptedPacket: encryptedPacket,
            destinationIdentities: packet.destinationIdentities,
            sequence: packet.hasSequence() ? packet.sequence : null,
            participantSid: packet.hasParticipantSid() ? packet.participantSid : null,
          );
    final message = rtc.RTCDataChannelMessage.fromBinary(dataToSend.writeToBuffer());

    // Buffer reliable packets for potential resending
    if (isReliable) {
      _reliableMessageBuffer.push(
        BufferedDataPacket(
          packet: packet,
          message: message,
          sequence: packet.sequence,
        ),
      );
    }

    // A lossy packet is not held through a reconnect, it would only arrive stale.
    if (_isReconnecting) {
      logger.fine('Dropping lossy data packet during reconnection');
      return;
    }

    logger.fine('sendDataPacket(label:${channel.label}, sequence:${packet.sequence})');
    try {
      await channel.send(message);
    } catch (e) {
      if (isClosed) throw UnexpectedConnectionState('Engine closed before the data packet was sent: $e');
      rethrow;
    }
    await _recordBufferedAmount(channel, reliability);
  }

  /// Reads the channel's buffered amount after a send, to keep the cached buffer status honest and
  /// trim the resend buffer. A channel the engine closed or replaced since the send has nothing to
  /// report, and the packet it carried is already out, so the send does not fail over it.
  Future<void> _recordBufferedAmount(rtc.RTCDataChannel channel, Reliability reliability) async {
    bool dropped() => isClosed || !identical(channel, _publisherDataChannel(reliability));
    // Null once the channel is gone, which ends the bookkeeping quietly.
    Future<int?> read() async {
      try {
        final amount = await channel.getBufferedAmount();
        return dropped() ? null : amount;
      } catch (e) {
        if (dropped()) {
          logger.fine('Skipped the buffer bookkeeping of a ${reliability.name} channel the engine dropped: $e');
          return null;
        }
        rethrow;
      }
    }

    final buffered = await read();
    if (buffered == null) return;
    _setBufferStatus(reliability, buffered <= channel.bufferedAmountLowThreshold!);
    if (reliability != Reliability.reliable) return;
    // The resend buffer is trimmed from a second reading taken after the status write, so a packet
    // another send queued in the meantime is counted as still buffered.
    final aligned = await read();
    if (aligned == null) return;
    _reliableMessageBuffer.alignBufferedAmount(aligned);
  }

  Future<void> _waitForPublisherDataChannel(Reliability reliability) async {
    final elapsed = Stopwatch()..start();
    final timeout = connectOptions.timeouts.connection;
    while (true) {
      if (_isClosed || isDisposed) {
        throw UnexpectedConnectionState('Engine disconnected');
      }
      final channel = _publisherDataChannel(reliability);
      if (channel == null) {
        throw UnexpectedStateException('Data channel for $reliability is null');
      }
      final state = channel.state;
      if (state == rtc.RTCDataChannelState.RTCDataChannelOpen) return;
      if (state == rtc.RTCDataChannelState.RTCDataChannelClosing ||
          state == rtc.RTCDataChannelState.RTCDataChannelClosed) {
        throw UnexpectedConnectionState('Data channel for $reliability closed before opening');
      }
      final remaining = timeout - elapsed.elapsed;
      if (remaining <= Duration.zero) throw TimeoutException('Data channel for $reliability did not open');
      final event = await events.waitFor<EngineEvent>(
        duration: remaining,
        filter: (event) =>
            event is EngineClosingEvent ||
            event is EngineDisconnectedEvent ||
            (event is PublisherDataChannelStateUpdatedEvent &&
                event.type == reliability &&
                event.state != rtc.RTCDataChannelState.RTCDataChannelConnecting),
      );
      // Terminal on the event itself, not on the flags it travels with: the one emission that
      // does not set `_isClosed` first is a failed initial connect, and the wait has to end there
      // too instead of running out the connection timeout.
      if (event is EngineClosingEvent || event is EngineDisconnectedEvent) {
        throw UnexpectedConnectionState('Engine disconnected');
      }
    }
  }

  Future<void> _publisherEnsureConnected() async {
    final state = await publisher?.pc.getConnectionState();
    if (state?.isConnected() != true) {
      logger.fine('Publisher is not connected...');

      // start negotiation
      if (state != rtc.RTCPeerConnectionState.RTCPeerConnectionStateConnecting) {
        await negotiate();
      }
      if (!lkPlatformIsTest()) {
        logger.fine('Waiting for publisher to ice-connect...');
        await events.waitFor<EnginePublisherPeerStateUpdatedEvent>(
          filter: (event) => event.state.isConnected(),
          duration: connectOptions.timeouts.peerConnection,
        );
      }
    }
  }

  @internal
  Future<void> ensurePublisherConnected() {
    final existing = _publisherConnectionCompleter;
    if (existing != null && !existing.isCompleted) {
      return existing.future;
    }

    final completer = Completer<void>();
    _publisherConnectionCompleter = completer;

    unawaited(
      _publisherEnsureConnected()
          .then(
            (_) {
              if (!completer.isCompleted) {
                completer.complete();
              }
            },
            onError: (Object error, StackTrace stackTrace) {
              if (!completer.isCompleted) {
                completer.completeError(error, stackTrace);
              }
            },
          )
          .whenComplete(() {
            if (identical(_publisherConnectionCompleter, completer)) {
              _publisherConnectionCompleter = null;
            }
          }),
    );

    return completer.future;
  }

  void _resetPublisherConnection() {
    final completer = _publisherConnectionCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(
        ConnectException('Publisher connection reset', reason: ConnectionErrorReason.InternalError),
      );
    }
    _publisherConnectionCompleter = null;
  }

  lk_models.EncryptedPacketPayload? asEncryptablePacket(lk_models.DataPacket packet) {
    if ([
          lk_models.DataPacket_Value.sipDtmf,
          lk_models.DataPacket_Value.metrics,
          lk_models.DataPacket_Value.speaker,
          lk_models.DataPacket_Value.transcription,
          lk_models.DataPacket_Value.encryptedPacket,
        ].contains(packet.whichValue()) ==
        false) {
      switch (packet.whichValue()) {
        case lk_models.DataPacket_Value.user:
          return lk_models.EncryptedPacketPayload(user: packet.user);
        case lk_models.DataPacket_Value.rpcRequest:
          return lk_models.EncryptedPacketPayload(rpcRequest: packet.rpcRequest);
        case lk_models.DataPacket_Value.rpcResponse:
          return lk_models.EncryptedPacketPayload(rpcResponse: packet.rpcResponse);
        case lk_models.DataPacket_Value.rpcAck:
          return lk_models.EncryptedPacketPayload(rpcAck: packet.rpcAck);
        case lk_models.DataPacket_Value.streamHeader:
          return lk_models.EncryptedPacketPayload(streamHeader: packet.streamHeader);
        case lk_models.DataPacket_Value.streamChunk:
          return lk_models.EncryptedPacketPayload(streamChunk: packet.streamChunk);
        case lk_models.DataPacket_Value.streamTrailer:
          return lk_models.EncryptedPacketPayload(streamTrailer: packet.streamTrailer);
        default:
          return null;
      }
    }
    return null;
  }

  lk_models.DataPacket asDataPacket(lk_models.EncryptedPacketPayload packet) {
    switch (packet.whichValue()) {
      case lk_models.EncryptedPacketPayload_Value.user:
        return lk_models.DataPacket(user: packet.user);
      case lk_models.EncryptedPacketPayload_Value.rpcRequest:
        return lk_models.DataPacket(rpcRequest: packet.rpcRequest);
      case lk_models.EncryptedPacketPayload_Value.rpcResponse:
        return lk_models.DataPacket(rpcResponse: packet.rpcResponse);
      case lk_models.EncryptedPacketPayload_Value.rpcAck:
        return lk_models.DataPacket(rpcAck: packet.rpcAck);
      case lk_models.EncryptedPacketPayload_Value.streamHeader:
        return lk_models.DataPacket(streamHeader: packet.streamHeader);
      case lk_models.EncryptedPacketPayload_Value.streamChunk:
        return lk_models.DataPacket(streamChunk: packet.streamChunk);
      case lk_models.EncryptedPacketPayload_Value.streamTrailer:
        return lk_models.DataPacket(streamTrailer: packet.streamTrailer);
      default:
        throw Exception('Unknown encrypted packet type: ${packet.whichValue()}');
    }
  }

  Future<RTCConfiguration> _buildRtcConfiguration({
    required lk_models.ClientConfigSetting serverResponseForceRelay,
    required List<RTCIceServer> serverProvidedIceServers,
  }) async {
    // RTCConfiguration? config;
    RTCConfiguration rtcConfiguration = connectOptions.rtcConfiguration;

    // The server provided iceServers are only used if
    // the client's iceServers are not set.
    if (rtcConfiguration.iceServers == null && serverProvidedIceServers.isNotEmpty) {
      rtcConfiguration = connectOptions.rtcConfiguration.copyWith(iceServers: serverProvidedIceServers);
    }

    // set forceRelay if server response is enabled
    if (serverResponseForceRelay == lk_models.ClientConfigSetting.ENABLED) {
      rtcConfiguration = rtcConfiguration.copyWith(
        iceTransportPolicy: RTCIceTransportPolicy.relay,
      );
    }

    if (kIsWeb && (roomOptions.e2eeOptions != null || roomOptions.encryption != null)) {
      rtcConfiguration = rtcConfiguration.copyWith(encodedInsertableStreams: true);
    }

    // Keep gathering candidates after the connection is up, like the Swift, Android and JS SDKs,
    // so a network change (e.g. Wi-Fi to cellular) yields new candidates without an ICE restart.
    // libwebrtc defaults to gathering once. An explicit value from the app wins.
    if (rtcConfiguration.continualGatheringPolicy == null) {
      rtcConfiguration = rtcConfiguration.copyWith(
        continualGatheringPolicy: RTCContinualGatheringPolicy.gatherContinually,
      );
    }

    return rtcConfiguration;
  }

  void _handleOnTrack(rtc.RTCTrackEvent event) {
    logger.fine('[WebRTC] pc.onTrack');

    final stream = event.streams.firstOrNull;
    if (stream == null) {
      // we need the stream to get the track's id
      logger.severe('received track without mediastream');
      return;
    }

    // doesn't get called reliably
    event.track.onEnded = () {
      logger.fine('[WebRTC] track.onEnded');
    };

    // doesn't get called reliably
    stream.onRemoveTrack = (_) {
      logger.fine('[WebRTC] stream.onRemoveTrack');
    };

    if (signalClient.connectionState == ConnectionState.reconnecting ||
        signalClient.connectionState == ConnectionState.connecting) {
      final track = event.track;
      final receiver = event.receiver;
      events.once<EngineConnectedEvent>((event) async {
        Timer(const Duration(milliseconds: 10), () {
          events.emit(
            EngineTrackAddedEvent(
              track: track,
              stream: stream,
              receiver: receiver,
            ),
          );
        });
      });
      return;
    }

    if (connectionState == ConnectionState.disconnected) {
      logger.warning('skipping incoming track after Room disconnected');
      return;
    }

    events.emit(
      EngineTrackAddedEvent(
        track: event.track,
        stream: stream,
        receiver: event.receiver,
      ),
    );
  }

  /// The track sid for the media section [receiver] belongs to, from the
  /// server's mid to track id mapping. Null when the receiver's transceiver is
  /// not found or its mid is not mapped.
  @internal
  Future<String?> getTrackIdForReceiver(rtc.RTCRtpReceiver? receiver) async {
    if (receiver == null || _midToTrackId.isEmpty) return null;
    final pc = (subscriber ?? publisher)?.pc;
    if (pc == null) return null;
    try {
      final transceivers = await pc.getTransceivers();
      final receiverId = receiver.receiverId;
      for (final transceiver in transceivers) {
        if (transceiver.receiver.receiverId == receiverId) {
          return _midToTrackId[transceiver.mid];
        }
      }
    } catch (e) {
      logger.warning('[$objectId] getTrackIdForReceiver() failed: $e');
    }
    return null;
  }

  Future<void> _createPeerConnections(RTCConfiguration rtcConfiguration) async {
    publisher = await Transport.create(
      _peerConnectionCreate,
      rtcConfig: rtcConfiguration,
      connectOptions: connectOptions,
    );

    if (!_singlePCMode) {
      subscriber = await Transport.create(
        _peerConnectionCreate,
        rtcConfig: rtcConfiguration,
        connectOptions: connectOptions,
      );
    }

    publisher?.pc.onIceCandidate = (rtc.RTCIceCandidate candidate) {
      logger.fine('publisher onIceCandidate');
      signalClient.sendIceCandidate(candidate, lk_rtc.SignalTarget.PUBLISHER);
    };

    publisher?.pc.onIceConnectionState = (rtc.RTCIceConnectionState state) async {
      logger.fine('publisher iceConnectionState: $state');
      if (state == rtc.RTCIceConnectionState.RTCIceConnectionStateConnected) {
        await _handleGettingConnectedServerAddress(publisher!.pc);
      }
    };

    if (!_singlePCMode) {
      subscriber?.pc.onIceCandidate = (rtc.RTCIceCandidate candidate) {
        logger.fine('subscriber onIceCandidate');
        signalClient.sendIceCandidate(candidate, lk_rtc.SignalTarget.SUBSCRIBER);
      };

      subscriber?.pc.onIceConnectionState = (rtc.RTCIceConnectionState state) async {
        logger.fine('subscriber iceConnectionState: $state');
        if (state == rtc.RTCIceConnectionState.RTCIceConnectionStateConnected) {
          await _handleGettingConnectedServerAddress(subscriber!.pc);
        }
      };

      // in subscriber primary mode, the server opens the data channels on the subscriber
      if (_subscriberPrimary) {
        subscriber?.pc.onDataChannel = _onDataChannel;
      }

      subscriber?.pc.onConnectionState = (state) async {
        events.emit(
          EngineSubscriberPeerStateUpdatedEvent(
            state: state,
            isPrimary: _subscriberPrimary,
          ),
        );
        logger.fine('subscriber connectionState: $state');
        // A peer connection of a running full reconnect can fail and then connect before the
        // attempt ends. The attempt checks its peer connections before it succeeds, so a request from
        // here would only start another full reconnect after it.
        if (!_attemptIsFullReconnect && (state.isDisconnected() || state.isFailed())) {
          await handleReconnect(
            state.isFailed()
                ? ClientDisconnectReason.peerConnectionFailed
                : ClientDisconnectReason.peerConnectionClosed,
            reconnectReason: lk_models.ReconnectReason.RR_SUBSCRIBER_FAILED,
          );
        }
      };
    }

    publisher?.onOffer = (offer, offerId) {
      logger.fine('publisher onOffer (offerId: $offerId)');
      signalClient.sendOffer(offer, offerId);
    };

    publisher?.onNegotiationError = _onPublisherNegotiationError;
    // subscribed video arrives on the publisher's recvonly sections in single PC mode
    publisher?.negotiateReceivedVideoDependencyDescriptor = _singlePCMode;
    publisher?.negotiateOpusNack = _singlePCMode;

    publisher?.pc.onConnectionState = (state) async {
      publisher?.updateConnectionState(state);
      if ([
        rtc.RTCPeerConnectionState.RTCPeerConnectionStateClosed,
        rtc.RTCPeerConnectionState.RTCPeerConnectionStateFailed,
        rtc.RTCPeerConnectionState.RTCPeerConnectionStateDisconnected,
      ].contains(state)) {
        _resetPublisherConnection();
      }
      events.emit(
        EnginePublisherPeerStateUpdatedEvent(
          state: state,
          isPrimary: _singlePCMode || !_subscriberPrimary,
        ),
      );
      logger.fine('publisher connectionState: $state');
      // left to the running full reconnect, as for the subscriber
      if (!_attemptIsFullReconnect && (state.isDisconnected() || state.isFailed())) {
        await handleReconnect(
          state.isFailed() ? ClientDisconnectReason.peerConnectionFailed : ClientDisconnectReason.peerConnectionClosed,
          reconnectReason: lk_models.ReconnectReason.RR_PUBLISHER_FAILED,
        );
      }
    };

    // In single PC mode, tracks arrive via publisher; otherwise via subscriber.
    if (_singlePCMode) {
      publisher?.pc.onTrack = _handleOnTrack;
    } else {
      subscriber?.pc.onTrack = _handleOnTrack;
    }

    // doesn't get called reliably, doesn't work on mac
    if (!_singlePCMode) {
      subscriber?.pc.onRemoveTrack = (rtc.MediaStream stream, rtc.MediaStreamTrack track) {
        logger.fine('[WebRTC] ${track.id} pc.onRemoveTrack');
      };
    }

    // also handle messages over the pub channel, for backwards compatibility
    try {
      final lossyInit = rtc.RTCDataChannelInit()
        ..binaryType = 'binary'
        ..ordered = false
        ..maxRetransmits = 0;
      _lossyDCPub = await publisher?.pc.createDataChannel(_lossyDCLabel, lossyInit);
      _lossyDCPub?.onMessage = _onDCMessage;
      _lossyDCPub?.stateChangeStream.listen(
        (state) => events.emit(
          PublisherDataChannelStateUpdatedEvent(
            isPrimary: _singlePCMode || !_subscriberPrimary,
            state: state,
            type: Reliability.lossy,
          ),
        ),
      );
      // _onDCStateUpdated(Reliability.lossy, state)
      _lossyDCPub?.bufferedAmountLowThreshold = 2 * 1024 * 1024;
      // A new channel starts empty, whatever the one it replaces had buffered.
      _setBufferStatus(Reliability.lossy, true);
      final lossy = _lossyDCPub;
      lossy?.onBufferedAmountLow = (_) {
        // A channel a reconnect has dropped says nothing about the current one.
        if (!identical(lossy, _lossyDCPub)) return;
        _setBufferStatus(Reliability.lossy, lossy.bufferedAmount! <= lossy.bufferedAmountLowThreshold!);
      };
    } catch (err) {
      logger.severe('[$objectId] createDataChannel() did throw $err');
    }

    try {
      final reliableInit = rtc.RTCDataChannelInit()
        ..binaryType = 'binary'
        ..ordered = true;
      _reliableDCPub = await publisher?.pc.createDataChannel(_reliableDCLabel, reliableInit);
      _reliableDCPub?.onMessage = _onDCMessage;
      _reliableDCPub?.stateChangeStream.listen(
        (state) => events.emit(
          PublisherDataChannelStateUpdatedEvent(
            isPrimary: _singlePCMode || !_subscriberPrimary,
            state: state,
            type: Reliability.reliable,
          ),
        ),
      );
      _reliableDCPub?.bufferedAmountLowThreshold = 2 * 1024 * 1024;
      _setBufferStatus(Reliability.reliable, true);
      final reliable = _reliableDCPub;
      reliable?.onBufferedAmountLow = (_) {
        if (!identical(reliable, _reliableDCPub)) return;
        _setBufferStatus(Reliability.reliable, reliable.bufferedAmount! <= reliable.bufferedAmountLowThreshold!);
      };
    } catch (err) {
      logger.severe('[$objectId] createDataChannel() did throw $err');
    }
  }

  void _onDataChannel(rtc.RTCDataChannel dc) {
    switch (dc.label) {
      case _reliableDCLabel:
        logger.fine('Server opened DC label: ${dc.label}');
        _reliableDCSub = dc;
        _reliableDCSub?.onMessage = _onDCMessage;
        _reliableDCSub?.stateChangeStream.listen(
          (state) => events.emit(
            SubscriberDataChannelStateUpdatedEvent(
              isPrimary: _subscriberPrimary,
              state: state,
              type: Reliability.reliable,
            ),
          ),
        );
        break;
      case _lossyDCLabel:
        logger.fine('Server opened DC label: ${dc.label}');
        _lossyDCSub = dc;
        _lossyDCSub?.onMessage = _onDCMessage;
        _lossyDCSub?.stateChangeStream.listen(
          (state) => events.emit(
            SubscriberDataChannelStateUpdatedEvent(
              isPrimary: _subscriberPrimary,
              state: state,
              type: Reliability.lossy,
            ),
          ),
        );
        break;
      default:
        logger.warning('Unknown DC label: ${dc.label}');
        break;
    }
  }

  Future<void> _handleGettingConnectedServerAddress(rtc.RTCPeerConnection pc) async {
    try {
      final remoteAddress = await getConnectedAddress(pc);
      logger.fine('Connected address: $remoteAddress');
      if (_connectedServerAddress == null || _connectedServerAddress != remoteAddress) {
        _connectedServerAddress = remoteAddress;
      }
    } catch (e) {
      logger.warning('could not get connected server address ${e.toString()}');
    }
  }

  void _onDCMessage(rtc.RTCDataChannelMessage message) async {
    // always expect binary
    if (!message.isBinary) {
      logger.warning('Data message is not binary');
      return;
    }
    final dp = lk_models.DataPacket.fromBuffer(message.binary);
    if (dp.whichValue() == lk_models.DataPacket_Value.encryptedPacket) {
      if (_e2eeManager == null) {
        logger.warning('Received encrypted packet but E2EE not set up');
        return;
      }
      final decryptedData = await _e2eeManager?.handleEncryptedData(
        data: Uint8List.fromList(dp.encryptedPacket.encryptedValue),
        iv: Uint8List.fromList(dp.encryptedPacket.iv),
        participantIdentity: dp.participantIdentity,
        keyIndex: dp.encryptedPacket.keyIndex,
      );
      if (decryptedData == null) {
        logger.warning('Failed to decrypt data packet');
        return;
      }
      final decryptedPacketPayload = lk_models.EncryptedPacketPayload.fromBuffer(decryptedData);
      final newDp = asDataPacket(decryptedPacketPayload);

      // Handle sequence numbers for reliable packets (encrypted outer packet)
      if (dp.kind == lk_models.DataPacket_Kind.RELIABLE && dp.hasSequence()) {
        final participantKey = _reliableParticipantKey(dp);
        if (participantKey != null) {
          final sequence = dp.sequence;
          final lastReceived = _reliableReceivedState.get(participantKey) ?? 0;
          if (sequence <= lastReceived) {
            logger.fine(
              'Ignoring duplicate or out-of-order packet: '
              'sequence=$sequence, lastReceived=$lastReceived, participantSid=$participantKey',
            );
            return;
          }
          _reliableReceivedState.set(participantKey, sequence);
        }
      }

      // Preserve metadata from the outer packet on the decrypted packet
      newDp
        ..kind = dp.kind
        ..sequence = dp.sequence
        ..participantIdentity = dp.participantIdentity
        ..participantSid = dp.participantSid
        ..destinationIdentities.addAll(dp.destinationIdentities);

      _emitDataPacket(newDp, encryptionType: dp.encryptedPacket.encryptionType.toLkType());
    } else {
      // Handle sequence numbers for reliable packets (plaintext)
      if (dp.kind == lk_models.DataPacket_Kind.RELIABLE && dp.hasSequence()) {
        final participantKey = _reliableParticipantKey(dp);
        if (participantKey != null) {
          final sequence = dp.sequence;
          final lastReceived = _reliableReceivedState.get(participantKey) ?? 0;
          if (sequence <= lastReceived) {
            logger.fine(
              'Ignoring duplicate or out-of-order packet: '
              'sequence=$sequence, lastReceived=$lastReceived, participantSid=$participantKey',
            );
            return;
          }
          _reliableReceivedState.set(participantKey, sequence);
        } else {
          logger.fine('Reliable packet without participant SID, skipping dedupe');
        }
      }

      _emitDataPacket(dp);
    }
  }

  void _emitDataPacket(lk_models.DataPacket dp, {EncryptionType encryptionType = EncryptionType.kNone}) {
    if (dp.whichValue() == lk_models.DataPacket_Value.speaker) {
      // Speaker packet
      events.emit(
        EngineActiveSpeakersUpdateEvent(
          speakers: dp.speaker.speakers,
        ),
      );
    } else if (dp.whichValue() == lk_models.DataPacket_Value.user) {
      // User packet
      events.emit(
        EngineDataPacketReceivedEvent(
          packet: dp.user,
          kind: dp.kind,
          identity: dp.participantIdentity,
        ),
      );
    } else if (dp.whichValue() == lk_models.DataPacket_Value.transcription) {
      // Transcription packet
      events.emit(
        EngineTranscriptionReceivedEvent(
          transcription: dp.transcription,
          identity: dp.participantIdentity,
        ),
      );
    } else if (dp.whichValue() == lk_models.DataPacket_Value.sipDtmf) {
      // SIP DTMF packet
      events.emit(
        EngineSipDtmfReceivedEvent(
          dtmf: dp.sipDtmf,
          identity: dp.participantIdentity,
        ),
      );
    } else if (dp.whichValue() == lk_models.DataPacket_Value.rpcRequest) {
      // RPC Request
      events.emit(
        EngineRPCRequestReceivedEvent(
          request: dp.rpcRequest,
          identity: dp.participantIdentity,
        ),
      );
    } else if (dp.whichValue() == lk_models.DataPacket_Value.rpcResponse) {
      // RPC Response
      events.emit(
        EngineRPCResponseReceivedEvent(
          response: dp.rpcResponse,
          identity: dp.participantIdentity,
        ),
      );
    } else if (dp.whichValue() == lk_models.DataPacket_Value.rpcAck) {
      // RPC Ack
      events.emit(
        EngineRPCAckReceivedEvent(
          ack: dp.rpcAck,
          identity: dp.participantIdentity,
        ),
      );
    } else if (dp.whichValue() == lk_models.DataPacket_Value.streamHeader ||
        dp.whichValue() == lk_models.DataPacket_Value.streamChunk ||
        dp.whichValue() == lk_models.DataPacket_Value.streamTrailer) {
      // Data stream header / chunk / trailer, forwarded whole — see EngineDataStreamPacketEvent.
      events.emit(
        EngineDataStreamPacketEvent(
          packet: dp,
          identity: dp.participantIdentity,
          encryptionType: encryptionType,
        ),
      );
    } else {
      logger.warning('Unknown data packet type: ${dp.whichValue()}');
    }
  }

  @internal
  Future<void> handleReconnect(
    ClientDisconnectReason reason, {
    lk_models.ReconnectReason? reconnectReason,
  }) async {
    if (isClosed) {
      logger.fine('handleReconnect: engine is closed, skip');
      return;
    }

    logger.info('onDisconnected state:${connectionState} reason:${reason.name}');

    // Decide the escalation now rather than when the retry timer fires. A later
    // request replaces the pending timer together with its reason, so a
    // Leave{RESUME} that lands right after a peer connection failure would
    // otherwise downgrade that failure into a resume.
    //
    // `leaveReconnect` is intentionally not escalated: since protocol v13 a server
    // Leave carries an action, and `RESUME` (what the server sends for a node
    // migration) must stay a resume. The callers that need a full reconnect
    // (`RECONNECT` leave, connection check) call `setFullReconnectOnNext` themselves.
    if ([
      ClientDisconnectReason.negotiationFailed,
      ClientDisconnectReason.peerConnectionFailed,
    ].contains(reason)) {
      setFullReconnectOnNext(true);
    }

    _isReconnecting = true;

    if (_reconnectAttempts == 0) {
      _reconnectStart = DateTime.timestamp();
    }

    if (_reconnectAttempts >= _reconnectCount) {
      logger.fine('reconnectAttempts exceeded, disconnecting...');
      markClosed();
      await cleanUp();

      events.emit(
        EngineDisconnectedEvent(
          reason: DisconnectReason.reconnectAttemptsExceeded,
        ),
      );
      return;
    }

    final delay = reconnectDelayInMs(_reconnectAttempts);

    events.emit(
      EngineAttemptReconnectEvent(
        attempt: _reconnectAttempts + 1,
        maxAttempts: _reconnectCount,
        nextRetryDelaysInMs: delay,
      ),
    );

    _clearReconnectTimeout();
    if (token != null && _regionUrlProvider != null) {
      // token may have been refreshed, we do not want to recreate the regionUrlProvider
      // since the current engine may have inherited a regional url
      _regionUrlProvider!.updateToken(token!);
    }
    logger.fine('WebSocket reconnecting in $delay ms, retry times $_reconnectAttempts');
    _reconnectTimeout = Timer(Duration(milliseconds: delay), () async {
      await attemptReconnect(
        reason,
        reconnectReason: reconnectReason,
      );
    });
  }

  @internal
  Future<void> attemptReconnect(
    ClientDisconnectReason reason, {
    lk_models.ReconnectReason? reconnectReason,
  }) async {
    if (isClosed) {
      return;
    }

    // guard for attempting reconnection multiple times while one attempt is still not finished
    if (_attemptingReconnect) {
      return;
    }

    // Reason based escalation is decided in handleReconnect. The server side
    // switch is checked here so the latest ClientConfiguration wins.
    if (_clientConfiguration?.resumeConnection == lk_models.ClientConfigSetting.DISABLED) {
      setFullReconnectOnNext(true);
    }

    // Consume the flag up front: this attempt's mode is now fixed, and from
    // here a `true` value unambiguously means a *new* full-reconnect request
    // arrived while we were running (e.g. a server RECONNECT leave during a
    // resume), which the finally block dispatches. Mirrors client-sdk-js.
    final fullReconnect = fullReconnectOnNext;
    setFullReconnectOnNext(false);
    _attemptIsFullReconnect = fullReconnect;

    // Once disconnect() closes this session the attempt neither succeeded nor failed. Once a
    // connect() replaces it, the reconnect state belongs to the new connection.
    final session = _session;
    var succeeded = false;
    final abort = AbortToken();
    _attemptAbort = abort;
    try {
      _attemptingReconnect = true;

      if (await signalClient.networkIsAvailable() == false) {
        logger.fine('no internet connection, waiting...');
        await abort.guard(
          signalClient.events.waitFor<SignalConnectivityChangedEvent>(
            duration: connectOptions.timeouts.connection * 10,
            filter: (event) => !event.state.contains(ConnectivityResult.none),
            onTimeout: () => throw ConnectException(
              'attemptReconnect: Timed out waiting for SignalConnectivityChangedEvent',
              reason: ConnectionErrorReason.Timeout,
            ),
          ),
        );
      }

      if (fullReconnect) {
        await restartConnection();
      } else {
        await _resumeConnection(reason, reconnectReason, abort);
      }
      if (session.isClosed) return;
      _clearPendingReconnect();
      _attemptingReconnect = false;
      _isReconnecting = false;
      succeeded = true;
    } catch (error) {
      if (session.isClosed) return;
      // certificate pinning failures are deterministic, retrying would only
      // repeat TLS handshakes against an untrusted endpoint
      final recoverable = error is! UnexpectedConnectionState && error is! CertificatePinningException;
      // A full reconnect requested first decides a recoverable failure, also one of a step it led
      // to, such as an offer that failed after the server asked for the full reconnect. It switches
      // the mode of the next attempt and is no failed attempt: it only ends a resume, and the full
      // reconnect after it is counted.
      final fullReconnectRequested = recoverable && abort.reason is _FullReconnectRequested;
      if (!fullReconnectRequested) _reconnectAttempts = _reconnectAttempts + 1;
      logger.fine('attemptReconnect: ${fullReconnect ? 'full reconnect' : 'resume'} failed: $error');
      if (fullReconnect || fullReconnectRequested || error is WebSocketException || error is MediaConnectException) {
        // a failed full reconnect stays a full reconnect. A resume that failed
        // at the transport or media layer cannot be resumed again. Set without the setter, this
        // attempt has already ended and nothing waits for a request any more.
        _fullReconnectOnNext = true;
      }

      if (recoverable) {
        unawaited(handleReconnect(ClientDisconnectReason.reconnectRetry));
      } else {
        logger.fine('attemptReconnect: disconnecting...');
        markClosed();
        // clean up before emitting, room's EngineDisconnectedEvent handler
        // drops the event while fullReconnectOnNext is still true and
        // cleanUp() is what resets it
        await cleanUp();
        events.emit(
          EngineDisconnectedEvent(
            reason: error is CertificatePinningException
                ? DisconnectReason.signalingConnectionFailure
                : DisconnectReason.disconnected,
          ),
        );
      }
    } finally {
      if (identical(_attemptAbort, abort)) _attemptAbort = null;
      if (identical(session, _session)) {
        _attemptingReconnect = false;
        _attemptIsFullReconnect = false;

        // A full reconnect requested while this attempt was running that a
        // successful attempt didn't act on — dispatch it now. The failure path
        // already retries, so only the success path needs this.
        if (succeeded && fullReconnectOnNext && !isClosed) {
          logger.fine('attemptReconnect: full reconnect requested mid-attempt, dispatching');
          unawaited(handleReconnect(ClientDisconnectReason.reconnectRetry));
        }
      }
    }
  }

  /// Resumes outside a reconnect attempt, with a token of its own. [attemptReconnect] resumes
  /// with the attempt's token instead, which a full reconnect request and the engine closing
  /// also abort.
  Future<void> resumeConnection(
    ClientDisconnectReason reason, {
    lk_models.ReconnectReason? reconnectReason,
  }) => _resumeConnection(reason, reconnectReason, AbortToken());

  Future<void> _resumeConnection(
    ClientDisconnectReason reason,
    lk_models.ReconnectReason? reconnectReason,
    AbortToken abort,
  ) async {
    if (isClosed) {
      return;
    }

    events.emit(const EngineResumingEvent());
    // from this resume's reconnect response only
    _resumeLastMessageSeq = null;

    // a resume that was aborted before it dials does not dial
    abort.throwIfAborted();
    // wait for socket to connect rtc server
    await signalClient.connect(
      url!,
      token!,
      connectOptions: connectOptions,
      roomOptions: roomOptions,
      reconnect: true,
      reconnectReason: reconnectReason,
    );

    // Armed only now: until connect() replaced the old socket, its close is no reason to give up
    // on the new one. Watched apart from the serialized signal handlers, which can still be busy
    // with the reconnect response, so a Leave asking for a full reconnect is seen before the close
    // that follows it and the retry is the full reconnect.
    void severed() => abort.abort(
      ConnectException('resumeConnection: signal connection severed', reason: ConnectionErrorReason.InternalError),
    );
    final watcher = signalClient.createListener()
      ..on<SignalLeaveEvent>((event) {
        if (!event.requestsFullReconnect || abort.isAborted) return;
        _leaveActedOn = event;
        abort.abort(_FullReconnectRequested());
      })
      ..on<SignalDisconnectedEvent>((event) {
        if (event.reason == DisconnectReason.disconnected) severed();
      });
    try {
      // a socket that closed before the listener was added
      if (signalClient.connectionState != ConnectionState.connected) severed();
      await _resumeOnSignalConnection(reason, abort);
    } finally {
      await watcher.dispose();
    }
  }

  Future<void> _resumeOnSignalConnection(ClientDisconnectReason reason, AbortToken abort) async {
    await abort.guard(
      events.waitFor<SignalReconnectedEvent>(
        duration: connectOptions.timeouts.connection,
        onTimeout: () => throw ConnectException(
          'resumeConnection: Timed out waiting for SignalReconnectedEvent',
          reason: ConnectionErrorReason.Timeout,
        ),
      ),
    );

    logger.fine('resumeConnection: reason: ${reason.name}');

    // Only a publisher that is restarted has an ICE restart to wait for. In dual PC mode that is a
    // publisher negotiated before the resume, so a client that never published resumes as fast as
    // before. In single PC mode the publisher is the only peer connection and carries everything,
    // so it is always restarted and always waited for.
    Transport? restartingPublisher;
    IceRestartStatsFallback? statsFallback;
    if (_publisherRequired) {
      logger.fine('resumeConnection: negotiating publisher...');
      final publisher = this.publisher!;
      // legacy, for a publisher that does not report its selected candidate pair
      statsFallback = await abort.guard(IceRestartStatsFallback.beforeRestart(publisher));
      final previousRestart = publisher.iceRestartOfferId;
      await publisher.createAndSendOffer(
        const RTCOfferOptions(
          iceRestart: true,
        ),
      );
      if (publisher.iceRestartOfferId != previousRestart) {
        restartingPublisher = publisher;
      } else {
        logger.warning('resumeConnection: the publisher ICE restart offer was not sent, not waiting for it');
      }
    }
    final publisherWait = Stopwatch()..start();

    final isConnected = (await primary?.pc.getConnectionState())?.isConnected() ?? false;

    logger.fine('resumeConnection: primary is connected: $isConnected');

    if (!isConnected) {
      // Do not hold the subscriber's candidates here. The publisher's ICE restart
      // offer is awaited above, and by then the server's subscriber offer may
      // already have been applied. Applying that offer clears restartingIce and
      // flushes the candidates held so far. Setting the flag again afterwards
      // queues every later candidate, and no further subscriber offer arrives to
      // flush them, so the subscriber never connects and the resume times out.
      // The server sends an offer before the candidates that belong to it, so
      // holding them back protects nothing. Same as livekit/client-sdk-js#2054.
      logger.fine('resumeConnection: Waiting for primary to connect...');
      await abort.guard(
        events.waitFor<EnginePeerStateUpdatedEvent>(
          filter: (event) => event.isPrimary && event.state.isConnected(),
          duration: connectOptions.timeouts.peerConnection,
          onTimeout: () =>
              throw MediaConnectException('resumeConnection: Timed out waiting for EnginePeerStateUpdatedEvent'),
        ),
      );
      logger.fine('resumeConnection: primary connected');
    }

    // The primary check above passes on a publisher or subscriber that still reports connected over
    // its old candidate pair, which after a migration leads to the old media node. Until the
    // publisher has finished its ICE restart, reliable data sent now would be lost, so the resume
    // is not done before that. Both waits count from the restart offer.
    if (restartingPublisher != null) {
      logger.fine('resumeConnection: waiting for the publisher to finish its ICE restart...');
      await _waitForPublisherIceRestart(
        restartingPublisher,
        statsFallback,
        abort,
        connectOptions.timeouts.peerConnection - publisherWait.elapsed,
      );
      logger.fine('resumeConnection: publisher reconnected after ${publisherWait.elapsedMilliseconds} ms');
    }

    // Resent only now: before the publisher finished its ICE restart they could take the old
    // candidate pair, after a migration to the old node, and be lost again. Sends held during the
    // reconnect go out after these, once _isReconnecting is cleared.
    final lastMessageSeq = _resumeLastMessageSeq;
    _resumeLastMessageSeq = null;
    if (lastMessageSeq != null) {
      await _resendReliableMessagesForResume(lastMessageSeq);
    }

    // The socket can drop, the engine close or the server give up while the peer connections
    // were being restored or the messages above were resent. Reporting the room as reconnected
    // then would cancel the retry the drop requested. The connection state is read as well, it
    // changes with the close itself, before any listener hears of it. Mirrors the re-check in
    // client-sdk-js and rust-sdks.
    abort.throwIfAborted();
    if (signalClient.connectionState != ConnectionState.connected) {
      throw ConnectException(
        'resumeConnection: signal connection severed during resume',
        reason: ConnectionErrorReason.InternalError,
      );
    }

    _isReconnecting = false;
    events.emit(const EngineResumedEvent());
  }

  // A restart is finished once its answer is applied, the publisher is connected and its selected
  // candidate pair was set up by this restart. Neither the state nor the answer is enough on its
  // own: the publisher keeps reporting connected over its old pair, and a resume on the same node
  // changes no state at all. The pair moves to the new ICE generation in both cases, and never
  // moves when the publisher cannot reach the server.
  //
  // The pair is told apart by the ICE username fragments of the restart offer and its answer,
  // which are new in every restart, from the pair reports of the publisher. A publisher that does
  // not report its pair uses [statsFallback] instead.
  //
  // Fails with a MediaConnectException when the restart does not finish in time or the publisher
  // fails, so the next attempt is a full reconnect, and with the reason of [abort] once the attempt
  // is aborted.
  Future<void> _waitForPublisherIceRestart(
    Transport publisher,
    IceRestartStatsFallback? statsFallback,
    AbortToken abort,
    Duration timeout,
  ) async {
    final waited = Stopwatch()..start();
    while (true) {
      abort.throwIfAborted();
      if (isDisposed || publisher.isDisposed) {
        throw ConnectException(
          'resumeConnection: engine closed while waiting for the publisher',
          reason: ConnectionErrorReason.InternalError,
        );
      }
      final state = publisher.reportedConnectionState;
      // the first pair report can come during the wait, from then on it is used
      final fallback = publisher.reportsSelectedPair ? null : statsFallback;
      if (publisher.iceRestartAnswered && state == rtc.RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        final done = fallback != null
            ? await abort.guard(fallback.showsIceRestartPair())
            : publisher.selectedPairIsFromIceRestart;
        if (done) return;
      }
      if (state == rtc.RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          state == rtc.RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
        throw MediaConnectException('resumeConnection: publisher $state during its ICE restart');
      }
      final remaining = timeout - waited.elapsed;
      if (remaining <= Duration.zero) {
        throw MediaConnectException('resumeConnection: Timed out waiting for the publisher ICE restart');
      }
      if (publisher.isDisposed) continue;
      await Future.any([
        publisher.iceRestartChanged,
        abort.future,
        if (fallback != null) Future<void>.delayed(IceRestartStatsFallback.pollInterval),
      ]).timeout(remaining, onTimeout: () {});
    }
  }

  @internal
  Future<void> restartConnection({String? regionUrl}) async {
    if (isClosed) {
      return;
    }

    // disconnect() can run during the teardown below, and a connect() after it owns the
    // transports. Either one closes this session, so stop before touching them.
    final session = _session;

    try {
      events.emit(const EngineFullRestartingEvent());

      if (signalClient.connectionState == ConnectionState.connected) {
        await signalClient.cleanUp();
        if (session.isClosed) return;
      }

      // Drop the channels before the transports go, so a send whose bookkeeping lands during the
      // teardown sees them as replaced instead of asking a closed channel for its buffered amount.
      _reliableDCSub = null;
      _reliableDCPub = null;
      _lossyDCSub = null;
      _lossyDCPub = null;

      await publisher?.dispose();
      if (session.isClosed) return;
      publisher = null;

      _resetPublisherConnection();

      await subscriber?.dispose();
      if (session.isClosed) return;
      subscriber = null;

      // The new session starts its reliable sequence over, and nothing sent on the old one is
      // replayed into it.
      _reliableDataSequence = 1;
      _reliableMessageBuffer.clear();

      await _signalListener.cancelAll();
      if (session.isClosed) {
        logger.fine('restartConnection: engine closed or reconnected during teardown, not reconnecting');
        return;
      }

      _recreateSignalListener();

      await _connect(
        regionUrl ?? url!,
        token!,
        roomOptions: roomOptions,
        connectOptions: connectOptions,
        fastConnectOptions: fastConnectOptions,
      );

      if (_publisherRequired) {
        await ensurePublisherConnected();
      }
      // A closed session also closes its peer connections, which is no failure of this attempt.
      if (session.isClosed) return;

      // Their handlers leave failures to this attempt, and a failed or closed peer connection
      // reports no further change. A disconnected one does, and is handled then like any other.
      for (final transport in [subscriber, publisher]) {
        final state = transport?.pc.connectionState;
        if (state != null && (state.isFailed() || state == rtc.RTCPeerConnectionState.RTCPeerConnectionStateClosed)) {
          throw MediaConnectException('restartConnection: a peer connection is $state after the join');
        }
      }

      // fullReconnectOnNext is not cleared here. attemptReconnect consumed the
      // request that started this restart, so a true value at this point is a
      // new request (e.g. a RECONNECT leave from the node we just joined) that
      // the finally block in attemptReconnect dispatches once we return.
      _regionUrlProvider?.resetAttempts();
      events.emit(const EngineRestartedEvent());
    } catch (error) {
      // Certificate pinning failures skip region failover. The pin set is
      // client-wide config, so every region would be validated against the
      // same pins and each attempt is another TLS handshake with an endpoint
      // that already failed validation. Initial connect behaves the same way,
      // room.connect only fails over on WebSocketException/ConnectException.
      if (error is CertificatePinningException) {
        _regionUrlProvider?.resetAttempts();
        rethrow;
      }
      // A session closed while connecting has no region to fail over to.
      if (session.isClosed) return;
      final nextRegionUrl = await _regionUrlProvider?.getNextBestRegionUrl();
      if (nextRegionUrl != null) {
        await restartConnection(regionUrl: nextRegionUrl);
        return;
      } else {
        // no more regions to try (or we're not on cloud)
        _regionUrlProvider?.resetAttempts();
        rethrow;
      }
    }
  }

  @internal
  Future<void> sendSyncState({
    required lk_rtc.UpdateSubscription subscription,
    required Iterable<lk_rtc.TrackPublishedResponse>? publishTracks,
    required List<String> trackSidsDisabled,
  }) async {
    lk_rtc.SessionDescription? previousAnswer;
    lk_rtc.SessionDescription? previousOffer;

    if (_singlePCMode) {
      // In single PC mode, answer = publisher's remoteDescription,
      // offer = publisher's localDescription.
      previousAnswer = (await publisher?.pc.getRemoteDescription())?.toPBType();
      previousOffer = (await publisher?.pc.getLocalDescription())?.toPBType();
    } else {
      previousAnswer = (await subscriber?.pc.getLocalDescription())?.toPBType();
      previousOffer = (await subscriber?.pc.getRemoteDescription())?.toPBType();
    }

    // Build data channel receive states for reliability
    final dataChannelReceiveStates = <lk_rtc.DataChannelReceiveState>[];
    for (final participantId in List.of(_reliableReceivedState.keys)) {
      final lastSequence = _reliableReceivedState.get(participantId);
      if (lastSequence != null) {
        final receiveState = lk_rtc.DataChannelReceiveState();
        receiveState.publisherSid = participantId;
        receiveState.lastSeq = lastSequence;
        dataChannelReceiveStates.add(receiveState);
      }
    }
    signalClient.sendSyncState(
      answer: previousAnswer,
      offer: previousOffer,
      subscription: subscription,
      publishTracks: publishTracks,
      dataChannelInfo: dataChannelInfo(),
      trackSidsDisabled: trackSidsDisabled,
      dataChannelReceiveStates: dataChannelReceiveStates,
    );
  }

  void _setUpEngineListeners() => events.on<SignalReconnectedEvent>((event) async {
    // send queued requests if engine re-connected
    signalClient.sendQueuedRequests();
  });

  void _recreateSignalListener() {
    _signalListener = signalClient.createListener(synchronized: true);
    _setUpSignalListeners();
  }

  void _setUpSignalListeners() => _signalListener
    ..on<SignalJoinResponseEvent>((event) async {
      // create peer connections
      _subscriberPrimary = event.response.subscriberPrimary;
      // Derive single PC mode from the actual signal path, not just the option.
      // If v1 was unavailable, signalClient falls back to v0 and useV1SignalPath=false.
      _singlePCMode = signalClient.useV1SignalPath;
      _serverInfo = event.response.serverInfo;
      final iceServersFromServer = event.response.iceServers.map((e) => e.toSDKType()).toList();

      if (iceServersFromServer.isNotEmpty) {
        _serverProvidedIceServers = iceServersFromServer;
      }

      _clientConfiguration = event.response.clientConfiguration;

      logger.fine(
        'onConnected subscriberPrimary: ${_subscriberPrimary}, '
        'serverVersion: ${event.response.serverVersion}, '
        'iceServers: ${event.response.iceServers}, '
        'forceRelay: ${event.response.clientConfiguration.forceRelay}',
      );

      final rtcConfiguration = await _buildRtcConfiguration(
        serverResponseForceRelay: event.response.clientConfiguration.forceRelay,
        serverProvidedIceServers: _serverProvidedIceServers,
      );

      if (publisher == null && subscriber == null) {
        await _createPeerConnections(rtcConfiguration);
      }

      if (_singlePCMode || !_subscriberPrimary || event.response.fastPublish) {
        _enabledPublishCodecs = event.response.enabledPublishCodecs;

        /// for subscriberPrimary, we negotiate when necessary (lazy)
        /// and if `response.fastPublish == true`, we need to negotiate
        /// immediately
        await negotiate();
      }

      events.emit(EngineJoinResponseEvent(response: event.response));
    })
    ..on<SignalReconnectResponseEvent>((event) async {
      // A response whose socket was replaced, while it waited behind other signal handlers or
      // while it was applied, must not configure the peer connections or complete the resume
      // that already runs on the next socket. A full reconnect can also replace the peer
      // connections themselves meanwhile, so this is checked again after every await.
      bool replaced() {
        if (event.socketStillCurrent()) return false;
        logger.fine('ignoring the reconnect response of a socket that was already replaced');
        return true;
      }

      if (replaced()) return;
      final iceServersFromServer = event.response.iceServers.map((e) => e.toSDKType()).toList();

      if (iceServersFromServer.isNotEmpty) {
        _serverProvidedIceServers = iceServersFromServer;
      }

      _clientConfiguration = event.response.clientConfiguration;

      logger.fine(
        'Handle ReconnectResponse: '
        'iceServers: ${event.response.iceServers}, '
        'forceRelay: ${event.response.clientConfiguration.forceRelay}, '
        'lastMessageSeq: ${event.response.lastMessageSeq}',
      );

      final rtcConfiguration = await _buildRtcConfiguration(
        serverResponseForceRelay: event.response.clientConfiguration.forceRelay,
        serverProvidedIceServers: _serverProvidedIceServers,
      );
      if (replaced()) return;

      await publisher?.pc.setConfiguration(rtcConfiguration.toMap());
      if (replaced()) return;
      if (!_singlePCMode) {
        await subscriber?.pc.setConfiguration(rtcConfiguration.toMap());
        if (replaced()) return;
      }

      if (_singlePCMode || !_subscriberPrimary) {
        await negotiate();
      }
      if (replaced()) return;

      // the resume resends unacknowledged reliable messages once the publisher is back
      _resumeLastMessageSeq = event.response.hasLastMessageSeq() ? event.response.lastMessageSeq : null;

      events.emit(const SignalReconnectedEvent());
    })
    ..on<SignalConnectedEvent>((event) async {
      logger.fine('Signal connected');
      // The attempt counter is not reset here. A resume opens its socket before
      // the peer connections are restored, so a reset on socket connect would
      // let an attempt that fails afterwards start again from zero and never
      // reach the retry limit. _clearPendingReconnect resets it once an attempt
      // has fully succeeded, and cleanUp on disconnect.
      events.emit(const EngineConnectedEvent());
    })
    ..on<SignalConnectingEvent>((event) async {
      logger.fine('Signal connecting');
      events.emit(const EngineConnectingEvent());
    })
    ..on<SignalReconnectingEvent>((event) async {
      logger.fine('Signal reconnecting');
      events.emit(const EngineReconnectingEvent());
    })
    ..on<SignalDisconnectedEvent>((event) async {
      logger.fine('Signal disconnected ${event.reason}');
      // disconnect() marks the engine closed before it tears anything down,
      // so a close that arrives during that teardown starts no reconnect.
      // A close that waited here while a newer socket took over, such as
      // one a full reconnect opened, is no reason to reconnect that one.
      if (event.reason == DisconnectReason.disconnected && !isClosed && event.socketStillCurrent()) {
        await handleReconnect(
          ClientDisconnectReason.signal,
          reconnectReason: lk_models.ReconnectReason.RR_SIGNAL_DISCONNECTED,
        );
      }
      // signalingConnectionFailure is intentionally not relayed as
      // EngineDisconnectedEvent here. The signal client emits it while the
      // connect() call is failing, so connect()'s own catch (initial connect)
      // or attemptReconnect (reconnect) already emits the engine event, and
      // relaying here produced a duplicate disconnect per failure.
    })
    ..on<SignalOfferEvent>((event) async {
      if (_singlePCMode) {
        // In single PC mode, server uses mediaSectionsRequirement instead of offers.
        logger.warning('Received SignalOfferEvent in single PC mode, ignoring');
        return;
      }
      // Read once: disconnect() or a full reconnect can dispose and clear the
      // subscriber while this handler awaits.
      final subscriber = this.subscriber;
      if (subscriber == null) {
        logger.warning('[$objectId] subscriber is null');
        return;
      }
      final signalingState = await subscriber.pc.getSignalingState();
      logger.fine(
        '[$objectId] Received server offer(type: ${event.sd.type}, '
        'offerId: ${event.offerId}, $signalingState)',
      );
      logger.finer('sdp: ${event.sd.sdp}');

      _midToTrackId = event.midToTrackId;
      await subscriber.setRemoteDescription(event.sd, offerId: event.offerId);
      // The subscriber answers, so receivers only get codec preferences once the offer created them.
      if (!roomOptions.enableFlexFec) {
        await _excludeFlexFecFromReceivers(await _videoReceivers(subscriber.pc));
      }

      try {
        final answer = await subscriber.createAndSetAnswer(event.sd);
        logger.fine('Created answer');
        logger.finer('sdp: ${answer.sdp}');
        signalClient.sendAnswer(answer, event.offerId);
      } catch (_) {
        logger.severe('[$objectId] Failed to createAnswer()');
      }
    })
    ..on<SignalAnswerEvent>((event) async {
      if (publisher == null) {
        return;
      }
      // an answer to an older offer is never applied by the publisher transport, so
      // neither its mapping nor anything else in it may replace the current state
      if (publisher!.isStaleAnswer(event.offerId)) {
        logger.warning(
          'ignoring answer for old offer ${event.offerId}, latest is ${publisher!.latestOfferId}',
        );
        return;
      }
      logger.fine('received answer (type: ${event.sd.type}, offerId: ${event.offerId})');
      logger.finer('sdp: ${event.sd.sdp}, midToTrackId: ${event.midToTrackId}');
      // In dual PC mode the publisher answer carries no mapping and must not clobber
      // the subscriber offer's. An empty mapping would wipe the current one as well.
      if (_singlePCMode && event.midToTrackId.isNotEmpty) {
        _midToTrackId = event.midToTrackId;
      }
      await publisher!.setRemoteDescription(event.sd, offerId: event.offerId);
      events.emit(const EngineSubscribedCodecRefreshRequestedEvent());
    })
    ..on<SignalTrickleEvent>((event) async {
      if (_singlePCMode) {
        if (publisher == null) {
          logger.warning('Received ${SignalTrickleEvent} but publisher was null.');
          return;
        }
        logger.fine('got ICE candidate from peer (single PC mode)');
        await publisher!.addIceCandidate(event.candidate);
        return;
      }
      if (publisher == null || subscriber == null) {
        logger.warning('Received ${SignalTrickleEvent} but publisher or subscriber was null.');
        return;
      }
      logger.fine('got ICE candidate from peer (target: ${event.target})');
      if (event.target == lk_rtc.SignalTarget.SUBSCRIBER) {
        await subscriber!.addIceCandidate(event.candidate);
      } else if (event.target == lk_rtc.SignalTarget.PUBLISHER) {
        await publisher!.addIceCandidate(event.candidate);
      }
    })
    ..on<SignalLocalTrackSubscribedEvent>((event) async {
      events.emit(
        EngineLocalTrackSubscribedEvent(
          trackSid: event.trackSid,
        ),
      );
    })
    ..on<SignalTokenUpdatedEvent>((event) {
      logger.fine('Server refreshed the token');
      token = event.token;
    })
    ..on<SignalLeaveEvent>((event) async {
      logger.fine('[Signal] Leave received, action: ${event.action}, reason: ${event.reason}');
      if (event.regions != null && _regionUrlProvider != null) {
        logger.fine('updating regions');
        _regionUrlProvider?.setServerReportedRegions(event.regions!);
      }
      // A Leave that waited behind other signal handlers while a reconnect replaced its socket
      // asks to reconnect a session that reconnect already left. Asking again would only start
      // another full reconnect once the running one ends.
      final asksToReconnect = event.action == lk_rtc.LeaveRequest_Action.RESUME || event.requestsFullReconnect;
      if (asksToReconnect && !event.socketStillCurrent()) {
        logger.fine('[Signal] ignoring a Leave from a socket that was already replaced');
        if (identical(event, _leaveActedOn)) _leaveActedOn = null;
        return;
      }
      // Protocol v13: LeaveRequest.action replaces the deprecated canReconnect boolean.
      // canReconnect is still checked for backward compatibility with v12 servers
      // (where action defaults to DISCONNECT=0 since it's unset).
      if (event.action == lk_rtc.LeaveRequest_Action.RESUME) {
        // The server (e.g. a node migration) expects us to resume the session, so
        // fullReconnectOnNext is deliberately left alone rather than forced to false:
        // an escalation from an already-failed resume must not be downgraded here.
        // reconnect immediately instead of waiting for next attempt
        await handleReconnect(ClientDisconnectReason.leaveReconnect);
      } else if (event.requestsFullReconnect) {
        // the resume already ended for this Leave, and its retry is the full reconnect
        if (identical(event, _leaveActedOn)) {
          _leaveActedOn = null;
          return;
        }
        setFullReconnectOnNext(true);
        // reconnect immediately instead of waiting for next attempt
        await handleReconnect(ClientDisconnectReason.leaveReconnect);
      } else {
        // DISCONNECT or v12 server with canReconnect=false
        if (isClosed) {
          // the echo of our own Leave, or a server Leave that raced
          // disconnect(). The local teardown has run or is running.
          logger.fine('[Signal] Leave received after disconnect() started, ignoring');
          return;
        }
        await signalClient.cleanUp();
        setFullReconnectOnNext(false);
        await disconnect(reason: event.reason.toSDKType());
      }
    })
    ..on<SignalRequestResponseEvent>((event) async {
      events.emit(EngineRequestResponseEvent(response: event.response));
    })
    ..on<SignalRoomMovedEvent>((event) async {
      logger.fine('[Signal] RoomMoved received, room: ${event.response.room.name}');
      if (event.response.hasParticipant()) {
        signalClient.participantSid = event.response.participant.sid;
      }
      events.emit(EngineRoomMovedEvent(response: event.response));
    })
    ..on<SignalMediaSectionsRequirementEvent>((event) async {
      if (!_singlePCMode || publisher == null) {
        logger.warning('Received media sections requirement but not in single PC mode or publisher is null');
        return;
      }
      // The server sends delta counts (how many *new* transceivers to add),
      // not absolute totals. This matches the JS SDK behavior — we blindly
      // add the requested number of recvonly transceivers each time.
      // In single PC mode only the offerer (client) can add new m-lines,
      // so the server signals when it needs additional media sections to
      // deliver subscribed tracks.
      logger.fine('Adding recvonly transceivers: audio=${event.numAudios}, video=${event.numVideos}');

      final transceiverInit = rtc.RTCRtpTransceiverInit(
        direction: rtc.TransceiverDirection.RecvOnly,
      );

      for (int i = 0; i < event.numAudios; i++) {
        await publisher!.pc.addTransceiver(
          kind: rtc.RTCRtpMediaType.RTCRtpMediaTypeAudio,
          init: transceiverInit,
        );
      }
      final videoReceivers = <rtc.RTCRtpTransceiver>[];
      for (int i = 0; i < event.numVideos; i++) {
        videoReceivers.add(
          await publisher!.pc.addTransceiver(
            kind: rtc.RTCRtpMediaType.RTCRtpMediaTypeVideo,
            init: transceiverInit,
          ),
        );
      }
      if (!roomOptions.enableFlexFec) {
        await _excludeFlexFecFromReceivers(videoReceivers);
      }

      await negotiate();
    });

  // Announce terminal closure before tearing down transports or event listeners.
  // Closes the current session. Work that captured it stops, and a running resume is aborted.
  void _closeSession() {
    _session.isClosed = true;
    _attemptAbort?.abort(
      ConnectException('resumeConnection: engine closed', reason: ConnectionErrorReason.InternalError),
    );
  }

  // A full reconnect also disposes transports, but must keep the engine open.
  @internal
  void markClosed() {
    if (isClosed) return;
    _closeSession();
    _sendStateChanged.complete();
    events.emit(EngineClosingEvent());
  }

  Future<void> disconnect({
    DisconnectReason reason = DisconnectReason.clientInitiated,
  }) async {
    markClosed();
    if (connectionState == ConnectionState.connected) {
      // Tell the server, then tear down locally without waiting for its Leave
      // echo, the same as the other SDKs. The echo is not guaranteed: media
      // nodes drop queued leave messages when they close the signal sink, and
      // waiting for it cost a 10 s timeout whenever it was lost.
      await signalClient.sendLeave();
    } else if (isPendingReconnect) {
      logger.fine('disconnect: Cancel the reconnection processing!');
      await signalClient.cleanUp();
      await _signalListener.cancelAll();
      _clearPendingReconnect();
    }
    await cleanUp();
    events.emit(EngineDisconnectedEvent(reason: reason));
  }

  void setRegionUrlProvider(RegionUrlProvider provider) {
    _regionUrlProvider = provider;
  }
}

extension EnginePrivateMethods on Engine {
  // publisher data channel for the reliability
  rtc.RTCDataChannel? _publisherDataChannel(Reliability reliability) =>
      reliability == Reliability.reliable ? _reliableDCPub : _lossyDCPub;
}

extension EngineInternalMethods on Engine {
  @internal
  Future<rtc.RTCRtpTransceiver> createTransceiverRTCRtpSender(
    LocalTrack track,
    PublishOptions opts,
    List<rtc.RTCRtpEncoding>? encodings,
  ) async {
    final publisher = this.publisher;
    if (publisher == null) {
      throw UnexpectedConnectionState('publisher is closed');
    }

    final videoCodec = track.mediaStreamTrack.kind == 'video' && opts is VideoPublishOptions ? opts.videoCodec : null;
    if (videoCodec != null) track.codec = videoCodec;
    final transceiverInit = rtc.RTCRtpTransceiverInit(
      direction: rtc.TransceiverDirection.SendOnly,
    );
    if (encodings != null) {
      transceiverInit.sendEncodings = encodings;
    }
    final codecPreferences = videoCodec != null && lkBrowser() != BrowserType.firefox
        ? await preferredCodecs('video', videoCodec, removeFlexFec: !roomOptions.enableFlexFec)
        : null;
    return publisher.addTransceiver(
      track: track.mediaStreamTrack,
      kind: track is LocalVideoTrack
          ? rtc.RTCRtpMediaType.RTCRtpMediaTypeVideo
          : rtc.RTCRtpMediaType.RTCRtpMediaTypeAudio,
      init: transceiverInit,
      codecPreferences: codecPreferences,
    );
  }

  @internal
  List<lk_rtc.DataChannelInfo> dataChannelInfo() =>
      [_reliableDCPub, _lossyDCPub].nonNulls.where((e) => e.id != -1).map((e) => e.toLKInfoType()).toList();

  @internal
  Future<rtc.RTCRtpSender> createSimulcastTransceiverSender(
    LocalVideoTrack track,
    SimulcastTrackInfo simulcastTrack,
    List<rtc.RTCRtpEncoding>? encodings,
    LocalTrackPublication publication,
    String videoCodec,
  ) async {
    final publisher = this.publisher;
    if (publisher == null) {
      throw Exception('publisher is closed');
    }
    final transceiverInit = rtc.RTCRtpTransceiverInit(
      direction: rtc.TransceiverDirection.SendOnly,
    );
    if (encodings != null) {
      transceiverInit.sendEncodings = encodings;
    }
    final transceiver = await publisher.addTransceiver(
      track: simulcastTrack.mediaStreamTrack,
      kind: rtc.RTCRtpMediaType.RTCRtpMediaTypeVideo,
      init: transceiverInit,
      codecPreferences: await preferredCodecs('video', videoCodec, removeFlexFec: !roomOptions.enableFlexFec),
    );
    return transceiver.sender;
  }

  /// The receiver's [kind] codecs ordered so [videoCodec] comes first, or null when there are none.
  ///
  /// [removeFlexFec] also stops offering FlexFEC (`flexfec-03`), keeping the order of the other codecs. Pass it in
  /// rooms without [RoomOptions.enableFlexFec].
  Future<List<rtc.RTCRtpCodecCapability>?> preferredCodecs(
    String kind,
    String videoCodec, {
    bool removeFlexFec = false,
  }) async {
    // when setting codec preferences, the capabilites need to be read from
    // the RTCRtpReceiver
    final caps = await rtc.getRtpReceiverCapabilities(kind);
    if (caps.codecs == null) return null;

    logger.fine('get capabilities ${caps.codecs}');

    final List<rtc.RTCRtpCodecCapability> matched = [];
    final List<rtc.RTCRtpCodecCapability> partialMatched = [];
    final List<rtc.RTCRtpCodecCapability> unmatched = [];
    for (var c in caps.codecs!) {
      final codec = c.mimeType.toLowerCase();
      if (removeFlexFec && codec == _flexFecMimeType) {
        continue;
      }
      if (codec == 'audio/opus') {
        matched.add(c);
        continue;
      }

      final matchesVideoCodec = codec == 'video/$videoCodec';
      if (!matchesVideoCodec) {
        if (lkPlatformIs(PlatformType.android) && codec == 'video/vp9') {
          if (c.sdpFmtpLine != null &&
              (c.sdpFmtpLine!.contains('profile-id=0') || c.sdpFmtpLine!.contains('profile-id=1'))) {
            unmatched.add(c);
          }
        } else {
          unmatched.add(c);
        }
        continue;
      }
      // for h264 codecs that have sdpFmtpLine available, use only if the
      // profile-level-id is 42e01f for cross-browser compatibility
      if (videoCodec.toLowerCase() == 'h264') {
        if (c.sdpFmtpLine != null && c.sdpFmtpLine!.contains('profile-level-id=42e01f')) {
          matched.add(c);
        } else {
          partialMatched.add(c);
        }
        continue;
      }
      if (lkPlatformIs(PlatformType.android) && codec == 'video/vp9') {
        if (c.sdpFmtpLine != null &&
            (c.sdpFmtpLine!.contains('profile-id=0') || c.sdpFmtpLine!.contains('profile-id=1'))) {
          matched.add(c);
        }
      } else {
        matched.add(c);
      }
    }
    matched.addAll([...partialMatched, ...unmatched]);
    return matched;
  }

  /// Keeps FlexFEC (`flexfec-03`) out of what the video [receivers] negotiate, for rooms without
  /// [RoomOptions.enableFlexFec].
  ///
  /// Never throws: where codec preferences are not supported, FlexFEC stays negotiable and the receivers only miss
  /// the repair packets the room does not request anyway.
  Future<void> _excludeFlexFecFromReceivers(List<rtc.RTCRtpTransceiver> receivers) async {
    if (receivers.isEmpty) return;
    final List<rtc.RTCRtpCodecCapability> codecs;
    try {
      final caps = await rtc.getRtpReceiverCapabilities('video');
      codecs = [...?caps.codecs?.where((c) => c.mimeType.toLowerCase() != _flexFecMimeType)];
    } catch (e) {
      logger.warning('Failed to read the video receiver capabilities to exclude flexfec-03: $e');
      return;
    }
    if (codecs.isEmpty) return;
    for (final receiver in receivers) {
      try {
        await receiver.setCodecPreferences(codecs);
      } catch (e) {
        logger.warning('Failed to exclude flexfec-03 from a video receiver: $e');
      }
    }
  }

  /// The transceivers of [pc] that receive video only, as every transceiver of the subscriber does.
  Future<List<rtc.RTCRtpTransceiver>> _videoReceivers(rtc.RTCPeerConnection pc) async {
    final receivers = <rtc.RTCRtpTransceiver>[];
    try {
      for (final transceiver in await pc.getTransceivers()) {
        if (transceiver.receiver.track?.kind != 'video') continue;
        if (await transceiver.getDirection() != rtc.TransceiverDirection.RecvOnly) continue;
        receivers.add(transceiver);
      }
    } catch (e) {
      logger.warning('Failed to list the video receivers to exclude flexfec-03: $e');
    }
    return receivers;
  }
}

const _flexFecMimeType = 'video/flexfec-03';

Future<String?> getConnectedAddress(rtc.RTCPeerConnection pc) async {
  var selectedCandidatePairId = '';
  final candidatePairs = <String, rtc.StatsReport>{};
  // id -> candidate ip
  final candidates = <String, String>{};
  final List<rtc.StatsReport> stats = await pc.getStats();
  for (var v in stats) {
    switch (v.type) {
      case 'transport':
        selectedCandidatePairId = v.values['selectedCandidatePairId'] as String;
        break;
      case 'candidate-pair':
        if (selectedCandidatePairId == '') {
          if (v.values['selected'] != null && v.values['selected'] == true) {
            selectedCandidatePairId = v.id;
          }
        }
        candidatePairs[v.id] = v;
        break;
      case 'remote-candidate':
        var address = '';
        var port = 0;
        if (v.values['address'] != null) {
          address = v.values['address'] as String;
        }
        if (v.values['port'] != null) {
          port = v.values['port'] as int;
        }
        candidates[v.id] = '$address:$port';
        break;
      default:
    }
  }

  if (selectedCandidatePairId == '') {
    return null;
  }

  final report = candidatePairs[selectedCandidatePairId];
  if (report == null) {
    return null;
  }
  final selectedID = report.values['remoteCandidateId'] as String;
  return candidates[selectedID];
}

class _Session {
  bool isClosed = false;
}

/// Ends a resume because a full reconnect was requested while it ran. A [MediaConnectException],
/// so the next attempt re-joins.
class _FullReconnectRequested extends MediaConnectException {
  _FullReconnectRequested() : super('resumeConnection: a full reconnect was requested during the resume');
}
