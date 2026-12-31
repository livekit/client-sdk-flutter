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
import 'dart:collection';

import 'package:flutter/foundation.dart' show kIsWeb, setEquals;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:fixnum/fixnum.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:meta/meta.dart';

import '../events.dart';
import '../exceptions.dart' hide TimeoutException;
import '../extensions.dart';
import '../internal/events.dart';
import '../logger.dart';
import '../managers/event.dart';
import '../options.dart';
import '../proto/livekit_models.pb.dart' as lk_models;
import '../proto/livekit_rtc.pb.dart' as lk_rtc;
import '../support/disposable.dart';
import '../support/http_client.dart';
import '../support/platform.dart';
import '../support/websocket.dart';
import '../types/other.dart';
import '../utils.dart' show Utils, UriExt;

@internal
class SignalClient extends Disposable with EventsEmittable<SignalEvent> {
  static const _maxValidateTimeout = Duration(seconds: 3);

  ConnectionState _connectionState = ConnectionState.disconnected;
  ConnectionState get connectionState => _connectionState;

  final WebSocketConnector _wsConnector;

  // Id of the socket whose callbacks are honored. connect() gives each new
  // socket the next id, and cleanUp() advances it too so the socket it disposes
  // stops being current. A real socket reports its close after dispose()
  // returns, a few milliseconds later on a good path but seconds later in a
  // browser when the server keeps TCP open after the close handshake. That
  // report used to be attributed to whatever connection was current by then,
  // clobbering its state and starting a reconnect against a healthy socket,
  // over and over when every reconnect replaced the socket again.
  int _socketId = 0;
  LiveKitWebSocket? _ws;

  final _queue = Queue<lk_rtc.SignalRequest>();
  Duration? _pingTimeoutDuration;
  Timer? _pingTimeoutTimer;

  Duration? _pingIntervalDuration;
  Timer? _pingIntervalTimer;

  int get pingCount => _pingCount;
  int _pingCount = 0;

  /// Signal round-trip time in milliseconds, calculated from pingReq/pongResp.
  int get rtt => _rtt;
  int _rtt = 0;
  String? participantSid;

  int _requestId = 0;

  @internal
  int getNextRequestId() {
    _requestId += 1;
    return _requestId;
  }

  final Connectivity? _connectivity;
  List<ConnectivityResult> _connectivityResult = [];
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;

  bool get _shouldTrackConnectivity => _connectivity != null || (!kIsWeb && !lkPlatformIsTest());
  Connectivity get _effectiveConnectivity => _connectivity ?? Connectivity();

  Future<bool> networkIsAvailable() async {
    // Skip check for web or flutter test
    if (!_shouldTrackConnectivity) {
      return true;
    }
    _connectivityResult = await _effectiveConnectivity.checkConnectivity();
    return _connectivityResult.isNotEmpty && !_connectivityResult.contains(ConnectivityResult.none);
  }

  @internal
  SignalClient(
    WebSocketConnector wsConnector, {
    @visibleForTesting Connectivity? connectivity,
  }) : _wsConnector = wsConnector,
       _connectivity = connectivity {
    events.listen((event) {
      logger.fine('[SignalEvent] $event');
    });

    onDispose(() async {
      await _connectivitySubscription?.cancel();
      _connectivitySubscription = null;
      await cleanUp();
      await events.cancelAll();
      await events.dispose();
    });
  }

  // Whether the established connection used the v1 signal path (single PC mode).
  bool _useV1SignalPath = false;

  @internal
  bool get useV1SignalPath => _useV1SignalPath;

  @internal
  Future<void> connect(
    String uriString,
    String token, {
    required ConnectOptions connectOptions,
    required RoomOptions roomOptions,
    bool reconnect = false,
    lk_models.ReconnectReason? reconnectReason,
  }) async {
    if (_shouldTrackConnectivity && _connectivitySubscription == null) {
      final connectivity = _effectiveConnectivity;
      _connectivityResult = await connectivity.checkConnectivity();
      if (!isDisposed) {
        _connectivitySubscription ??= connectivity.onConnectivityChanged.listen((List<ConnectivityResult> result) {
          if (!setEquals(_connectivityResult.toSet(), result.toSet())) {
            if (result.isEmpty || result.contains(ConnectivityResult.none)) {
              logger.warning('lost connectivity');
            } else {
              logger.info('Connectivity changed, ${_connectivityResult} => ${result}');
            }
            events.emit(
              SignalConnectivityChangedEvent(
                oldState: _connectivityResult,
                state: result,
              ),
            );
            _connectivityResult = result;
          }
        });
      }
    }

    // Use v1 path for initial connection when singlePeerConnection is requested.
    // For quick reconnect, use the same path version as the established connection.
    final useV1 = reconnect ? _useV1SignalPath : connectOptions.singlePeerConnection;

    final Uri rtcUri;
    if (useV1) {
      rtcUri = await Utils.buildV1Uri(
        uriString,
        token: token,
        connectOptions: connectOptions,
        roomOptions: roomOptions,
        reconnect: reconnect,
        sid: reconnect ? participantSid : null,
        reconnectReason: reconnectReason,
      );
    } else {
      rtcUri = await Utils.buildV0Uri(
        uriString,
        token: token,
        connectOptions: connectOptions,
        roomOptions: roomOptions,
        reconnect: reconnect,
        sid: reconnect ? participantSid : null,
        reconnectReason: reconnectReason,
      );
    }

    if (!reconnect) {
      _useV1SignalPath = useV1;
    }

    logger.fine('SignalClient connecting with url: ${rtcUri.redactingAccessToken}');

    try {
      if (reconnect == true) {
        _connectionState = ConnectionState.reconnecting;
        events.emit(const SignalReconnectingEvent());
      } else {
        _connectionState = ConnectionState.connecting;
        events.emit(const SignalConnectingEvent());
      }
      // Clean up existing socket
      await cleanUp();
      // Attempt to connect. Callbacks carry the id of the socket they belong to
      // so a late report from a replaced socket is ignored.
      final socketId = ++_socketId;
      var future = _wsConnector(
        rtcUri,
        options: WebSocketEventHandlers(
          onData: (data) => _ifCurrentSocket(socketId, () => _onSocketData(data)),
          onDispose: () => _ifCurrentSocket(socketId, _onSocketDispose),
          onError: (error) => _ifCurrentSocket(socketId, () => _onSocketError(error)),
        ),
        headers: {
          'Authorization': 'Bearer $token',
        },
        networkOptions: roomOptions.networkOptions,
      );
      future = future.timeout(connectOptions.timeouts.connection);
      try {
        _ws = await future;
      } catch (_) {
        // A dial that timed out can still open later. The SDK gave up on that
        // socket, so nothing it reports applies, not even before the next
        // connect() or cleanUp().
        if (socketId == _socketId) _socketId++;
        rethrow;
      }
      // Successful connection
      _connectionState = ConnectionState.connected;
      events.emit(const SignalConnectedEvent());
    } catch (socketError) {
      if (socketError is CertificatePinningException) {
        // In reconnect mode the engine owns state and event emission,
        // emitting here would race its reconnect handling.
        if (!reconnect) {
          _connectionState = ConnectionState.disconnected;
          events.emit(
            SignalDisconnectedEvent(
              reason: DisconnectReason.signalingConnectionFailure,
              socketStillCurrent: _stillCurrent(_socketId),
            ),
          );
        }
        rethrow;
      }

      // Skip validation if reconnect mode
      if (reconnect) rethrow;

      // Attempt Validation
      var finalError = socketError;
      try {
        // Re-build same uri for validate mode, matching the signal path version
        final validateUri = useV1
            ? Utils.buildV1ValidateUri(rtcUri, forceSecure: rtcUri.isSecureScheme)
            : await Utils.buildV0Uri(
                uriString,
                token: token,
                connectOptions: connectOptions,
                roomOptions: roomOptions,
                validate: true,
                forceSecure: rtcUri.isSecureScheme,
              );

        final validateTimeout = connectOptions.timeouts.connection < _maxValidateTimeout
            ? connectOptions.timeouts.connection
            : _maxValidateTimeout;
        final validateResponse = await sdkHttpGet(
          validateUri,
          headers: {
            'Authorization': 'Bearer $token',
          },
          networkOptions: roomOptions.networkOptions,
          timeout: validateTimeout,
        );
        if (useV1 && validateResponse.statusCode == 404) {
          finalError = ConnectException(
            validateResponse.body,
            reason: ConnectionErrorReason.ServiceNotFound,
            statusCode: 404,
          );
        } else if (validateResponse.statusCode != 200) {
          finalError = ConnectException(
            validateResponse.body,
            reason: validateResponse.statusCode >= 400
                ? ConnectionErrorReason.NotAllowed
                : ConnectionErrorReason.InternalError,
            statusCode: validateResponse.statusCode,
          );
        }
      } on TimeoutException {
        // Validation timed out; keep the original socket error.
      } catch (error) {
        if (socketError.runtimeType != error.runtimeType) {
          finalError = error;
        }
      } finally {
        events.emit(
          SignalDisconnectedEvent(
            reason: DisconnectReason.signalingConnectionFailure,
            socketStillCurrent: _stillCurrent(_socketId),
          ),
        );
        throw finalError;
      }
    }
  }

  Future<void> sendLeave() async {
    _sendRequest(
      lk_rtc.SignalRequest(
        leave: lk_rtc.LeaveRequest(
          reason: lk_models.DisconnectReason.CLIENT_INITIATED,
          // server doesn't process this field, keeping it here to indicate the intent of a full disconnect
          action: lk_rtc.LeaveRequest_Action.DISCONNECT,
        ),
      ),
    );
  }

  // resets internal state to a re-usable state
  @internal
  Future<void> cleanUp() async {
    logger.fine('[${objectId}] cleanUp()');
    _socketId++;
    _connectionState = ConnectionState.disconnected;
    // Detached before the await, so a connect() that runs while the old
    // socket is still closing keeps its own socket, queue and pings.
    final ws = _ws;
    _ws = null;
    _queue.clear();
    _clearPingInterval();
    await ws?.dispose();
  }

  void _sendRequest(
    lk_rtc.SignalRequest req, {
    bool enqueueIfReconnecting = true,
  }) {
    if (isDisposed) {
      logger.warning('[$objectId] Could not send message, already disposed');
      return;
    }

    if (connectionState == ConnectionState.reconnecting && req._canQueue() && enqueueIfReconnecting) {
      _queue.add(req);
      return;
    }

    if (connectionState != ConnectionState.connected) {
      logger.warning('[$objectId] Could not send message, socket not connected');
      return;
    }

    _ws?.send(req.writeToBuffer());
  }

  Future<void> _onSocketData(dynamic message) async {
    if (message is! List<int>) return;
    final msg = lk_rtc.SignalResponse.fromBuffer(message);

    switch (msg.whichMessage()) {
      case lk_rtc.SignalResponse_Message.join:
        // A zero interval would ping in a tight loop, so both must be set, as in the Swift SDK.
        if (msg.join.pingTimeout > 0 && msg.join.pingInterval > 0) {
          _pingTimeoutDuration = Duration(seconds: msg.join.pingTimeout);
          _pingIntervalDuration = Duration(seconds: msg.join.pingInterval);
          logger.info('ping config timeout: ${msg.join.pingTimeout}, interval: ${msg.join.pingInterval} ');
          _startPingInterval();
        } else {
          _pingTimeoutDuration = null;
          _pingIntervalDuration = null;
        }
        participantSid = msg.join.participant.sid;
        events.emit(SignalJoinResponseEvent(response: msg.join));
        break;
      case lk_rtc.SignalResponse_Message.answer:
        events.emit(
          SignalAnswerEvent(
            sd: msg.answer.toSDKType(),
            offerId: msg.answer.id,
            midToTrackId: Map.of(msg.answer.midToTrackId),
          ),
        );
        break;
      case lk_rtc.SignalResponse_Message.offer:
        events.emit(
          SignalOfferEvent(
            sd: msg.offer.toSDKType(),
            offerId: msg.offer.id,
            midToTrackId: Map.of(msg.offer.midToTrackId),
          ),
        );
        break;
      case lk_rtc.SignalResponse_Message.trickle:
        events.emit(
          SignalTrickleEvent(
            candidate: RTCIceCandidateExt.fromJson(msg.trickle.candidateInit),
            target: msg.trickle.target,
          ),
        );
        break;
      case lk_rtc.SignalResponse_Message.update:
        events.emit(SignalParticipantUpdateEvent(participants: msg.update.participants));
        break;
      case lk_rtc.SignalResponse_Message.trackPublished:
        events.emit(
          SignalLocalTrackPublishedEvent(
            cid: msg.trackPublished.cid,
            track: msg.trackPublished.track,
          ),
        );
        break;
      case lk_rtc.SignalResponse_Message.trackUnpublished:
        events.emit(
          SignalTrackUnpublishedEvent(
            trackSid: msg.trackUnpublished.trackSid,
          ),
        );
        break;
      case lk_rtc.SignalResponse_Message.trackSubscribed:
        events.emit(
          SignalLocalTrackSubscribedEvent(
            trackSid: msg.trackSubscribed.trackSid,
          ),
        );
        break;
      case lk_rtc.SignalResponse_Message.speakersChanged:
        events.emit(SignalSpeakersChangedEvent(speakers: msg.speakersChanged.speakers));
        break;
      case lk_rtc.SignalResponse_Message.roomUpdate:
        events.emit(SignalRoomUpdateEvent(room: msg.roomUpdate.room));
        break;
      case lk_rtc.SignalResponse_Message.connectionQuality:
        events.emit(
          SignalConnectionQualityUpdateEvent(
            updates: msg.connectionQuality.updates,
          ),
        );
        break;
      case lk_rtc.SignalResponse_Message.leave:
        events.emit(SignalLeaveEvent(request: msg.leave));
        break;
      case lk_rtc.SignalResponse_Message.mute:
        events.emit(
          SignalRemoteMuteTrackEvent(
            sid: msg.mute.sid,
            muted: msg.mute.muted,
          ),
        );
        break;
      case lk_rtc.SignalResponse_Message.streamStateUpdate:
        events.emit(
          SignalStreamStateUpdatedEvent(
            updates: msg.streamStateUpdate.streamStates,
          ),
        );
        break;
      case lk_rtc.SignalResponse_Message.subscribedQualityUpdate:
        events.emit(
          SignalSubscribedQualityUpdatedEvent(
            trackSid: msg.subscribedQualityUpdate.trackSid,
            // ignore: deprecated_member_use_from_same_package
            subscribedQualities: msg.subscribedQualityUpdate.subscribedQualities,
            subscribedCodecs: msg.subscribedQualityUpdate.subscribedCodecs,
          ),
        );
        break;
      case lk_rtc.SignalResponse_Message.subscriptionPermissionUpdate:
        events.emit(
          SignalSubscriptionPermissionUpdateEvent(
            participantSid: msg.subscriptionPermissionUpdate.participantSid,
            trackSid: msg.subscriptionPermissionUpdate.trackSid,
            allowed: msg.subscriptionPermissionUpdate.allowed,
          ),
        );
        break;
      case lk_rtc.SignalResponse_Message.refreshToken:
        events.emit(SignalTokenUpdatedEvent(token: msg.refreshToken));
        break;
      case lk_rtc.SignalResponse_Message.notSet:
        logger.info('signal message not set');
        break;
      case lk_rtc.SignalResponse_Message.pong:
        _pingCount++;
        _resetPingTimeout();
        break;
      case lk_rtc.SignalResponse_Message.pongResp:
        _rtt = DateTime.timestamp().millisecondsSinceEpoch - msg.pongResp.lastPingTimestamp.toInt();
        _pingCount++;
        _resetPingTimeout();
        break;
      case lk_rtc.SignalResponse_Message.reconnect:
        // A resume gets no JoinResponse, so the pings restart here on the new
        // socket with the settings of the JoinResponse. Without them a socket
        // that goes dead after a resume would never time out.
        if (_pingIntervalDuration != null) _startPingInterval();
        events.emit(
          SignalReconnectResponseEvent(response: msg.reconnect, socketStillCurrent: _stillCurrent(_socketId)),
        );
        break;
      case lk_rtc.SignalResponse_Message.requestResponse:
        logger.fine('received request response: ${msg.requestResponse.reason}');
        events.emit(SignalRequestResponseEvent(response: msg.requestResponse));
        break;
      case lk_rtc.SignalResponse_Message.roomMoved:
        logger.fine('received room moved: ${msg.roomMoved.room.name}');
        if (msg.roomMoved.token.isNotEmpty) {
          events.emit(SignalTokenUpdatedEvent(token: msg.roomMoved.token));
        }
        events.emit(SignalRoomMovedEvent(response: msg.roomMoved));
        break;
      case lk_rtc.SignalResponse_Message.mediaSectionsRequirement:
        logger.fine(
          'received media sections requirement: '
          'audios=${msg.mediaSectionsRequirement.numAudios}, '
          'videos=${msg.mediaSectionsRequirement.numVideos}',
        );
        events.emit(
          SignalMediaSectionsRequirementEvent(
            numAudios: msg.mediaSectionsRequirement.numAudios,
            numVideos: msg.mediaSectionsRequirement.numVideos,
          ),
        );
        break;
      default:
        logger.warning('received unknown signal message');
    }
  }

  /// Tells whether the socket [socketId] names is still the current one, for an event about it
  /// that a listener may handle only after other events.
  bool Function() _stillCurrent(int socketId) =>
      () => socketId == _socketId;

  void _ifCurrentSocket(int socketId, void Function() action) {
    if (socketId != _socketId) {
      logger.fine('[$objectId] ignoring a callback from a socket that was already replaced');
      return;
    }
    action();
  }

  /// Whether there is a connected signal socket, the one [simulateSignalDrop]
  /// would drop. A socket that closed but is not cleaned up yet does not count.
  @internal
  bool get hasSocket => _ws != null && _connectionState == ConnectionState.connected;

  /// Drops the signal socket the way a server side close does: the socket goes
  /// away and the engine sees a disconnect it has to recover from. For the
  /// debug scenarios and the connection checker. [cleanUp] alone is a quiet
  /// teardown, the disposed socket's own close is ignored.
  @internal
  Future<void> simulateSignalDrop() async {
    if (!hasSocket) {
      logger.fine('[$objectId] simulateSignalDrop(): no signal socket to drop');
      return;
    }
    // The loss is reported before the socket has finished closing, which can
    // take a while, so it is charged to the socket that was dropped.
    final dropped = cleanUp();
    _onSocketDispose();
    await dropped;
  }

  void _onSocketError(dynamic error) {
    logger.warning('received websocket error $error');
  }

  void _onSocketDispose() {
    // don't emit event's when reconnecting state
    logger.fine('SignalClient did disconnect ${_connectionState}');
    if (_connectionState == ConnectionState.reconnecting) {
      return;
    }
    _connectionState = ConnectionState.disconnected;
    events.emit(
      SignalDisconnectedEvent(reason: DisconnectReason.disconnected, socketStillCurrent: _stillCurrent(_socketId)),
    );
  }

  void _sendPing() {
    final now = DateTime.timestamp().millisecondsSinceEpoch;
    // Send both ping and pingReq for compatibility with old and new servers
    _sendRequest(lk_rtc.SignalRequest()..ping = Int64(now));
    _sendRequest(
      lk_rtc.SignalRequest()
        ..pingReq = lk_rtc.Ping(
          timestamp: Int64(now),
          rtt: Int64(_rtt),
        ),
    );
  }

  void _startPingInterval() {
    _clearPingInterval();
    _resetPingTimeout();

    if (_pingIntervalDuration == null) {
      logger.warning('ping timeout duration not set');
      return;
    }

    _pingIntervalTimer ??= Timer.periodic(_pingIntervalDuration!, (_) => _sendPing());
  }

  void _clearPingInterval() {
    _clearPingTimeout();
    _pingIntervalTimer?.cancel();
    _pingIntervalTimer = null;
  }

  void _resetPingTimeout() {
    _clearPingTimeout();
    if (_pingTimeoutDuration == null) {
      logger.warning('ping timeout duration not set');
      return;
    }
    _pingTimeoutTimer ??= Timer(_pingTimeoutDuration!, () {
      logger.warning('ping timeout');
      _onSocketDispose();
    });
  }

  void _clearPingTimeout() {
    _pingTimeoutTimer?.cancel();
    _pingTimeoutTimer = null;
  }
}

extension SignalClientRequests on SignalClient {
  @internal
  void sendOffer(rtc.RTCSessionDescription offer, int offerId) => _sendRequest(
    lk_rtc.SignalRequest(
      offer: offer.toPBType(id: offerId),
    ),
  );

  @internal
  void sendAnswer(rtc.RTCSessionDescription answer, int offerId) => _sendRequest(
    lk_rtc.SignalRequest(
      answer: answer.toPBType(id: offerId),
    ),
  );

  @internal
  void sendIceCandidate(rtc.RTCIceCandidate candidate, lk_rtc.SignalTarget target) => _sendRequest(
    lk_rtc.SignalRequest(
      trickle: lk_rtc.TrickleRequest(
        candidateInit: candidate.toJson(),
        target: target,
      ),
    ),
  );

  @internal
  void sendMuteTrack(String trackSid, bool muted) => _sendRequest(
    lk_rtc.SignalRequest(
      mute: lk_rtc.MuteTrackRequest(
        sid: trackSid,
        muted: muted,
      ),
    ),
  );

  @internal
  void sendAddTrack(lk_rtc.AddTrackRequest req) => _sendRequest(
    lk_rtc.SignalRequest(
      addTrack: req,
    ),
  );

  @internal
  int sendUpdateLocalMetadata(lk_rtc.UpdateParticipantMetadata metadata) {
    final requestId = getNextRequestId();
    metadata.requestId = requestId;
    _sendRequest(lk_rtc.SignalRequest(updateMetadata: metadata));
    return requestId;
  }

  @internal
  void sendUpdateTrackSettings(lk_rtc.UpdateTrackSettings settings) => _sendRequest(
    lk_rtc.SignalRequest(
      trackSetting: settings,
    ),
  );

  @internal
  void sendUpdateSubscription(lk_rtc.UpdateSubscription subscription) => _sendRequest(
    lk_rtc.SignalRequest(
      subscription: subscription,
    ),
  );

  @internal
  void sendUpdateSubscriptionPermissions({
    required bool allParticipants,
    required Iterable<lk_rtc.TrackPermission> trackPermissions,
  }) => _sendRequest(
    lk_rtc.SignalRequest(
      subscriptionPermission: lk_rtc.SubscriptionPermission(
        allParticipants: allParticipants,
        trackPermissions: trackPermissions,
      ),
    ),
  );

  @internal
  void sendSyncState({
    required lk_rtc.SessionDescription? answer,
    required lk_rtc.SessionDescription? offer,
    required lk_rtc.UpdateSubscription subscription,
    required Iterable<lk_rtc.TrackPublishedResponse>? publishTracks,
    required Iterable<lk_rtc.DataChannelInfo>? dataChannelInfo,
    required List<String> trackSidsDisabled,
    List<lk_rtc.DataChannelReceiveState>? dataChannelReceiveStates,
  }) => _sendRequest(
    lk_rtc.SignalRequest(
      syncState: lk_rtc.SyncState(
        answer: answer,
        offer: offer,
        subscription: subscription,
        publishTracks: publishTracks,
        dataChannels: dataChannelInfo,
        trackSidsDisabled: trackSidsDisabled,
        datachannelReceiveStates: dataChannelReceiveStates,
      ),
    ),
  );

  @internal
  void sendSimulateScenario({
    int? speakerUpdate,
    bool? nodeFailure,
    bool? migration,
    bool? serverLeave,
    bool? switchCandidate,
    int? subscriberBandwidth,
    bool? disconnectSignalOnResume,
    bool? disconnectSignalOnResumeNoMessages,
    bool? leaveRequestFullReconnect,
  }) => _sendRequest(
    lk_rtc.SignalRequest(
      simulate: lk_rtc.SimulateScenario(
        speakerUpdate: speakerUpdate,
        nodeFailure: nodeFailure,
        migration: migration,
        serverLeave: serverLeave,
        switchCandidateProtocol: (switchCandidate != null && switchCandidate) ? lk_rtc.CandidateProtocol.TCP : null,
        subscriberBandwidth: subscriberBandwidth != null ? Int64(subscriberBandwidth) : null,
        disconnectSignalOnResume: disconnectSignalOnResume,
        disconnectSignalOnResumeNoMessages: disconnectSignalOnResumeNoMessages,
        leaveRequestFullReconnect: leaveRequestFullReconnect,
      ),
    ),
  );
}

// private methods
extension on lk_rtc.SignalRequest {
  // returns if this request can be queued
  bool _canQueue() => ![
    // list of types that cannot be queued
    lk_rtc.SignalRequest_Message.syncState,
    lk_rtc.SignalRequest_Message.trickle,
    lk_rtc.SignalRequest_Message.answer,
    lk_rtc.SignalRequest_Message.simulate,
  ].contains(whichMessage());
}

// internal methods
extension SignalClientInternalMethods on SignalClient {
  @internal
  void sendQueuedRequests() {
    // queue is empty
    if (_queue.isEmpty) return;
    // send requests
    final queueCopy = List.of(_queue);
    _queue.clear();
    for (final request in queueCopy) {
      _sendRequest(request, enqueueIfReconnecting: false);
    }
  }

  @internal
  void clearQueue() => _queue.clear();
}
