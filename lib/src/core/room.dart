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
import 'dart:typed_data' show Uint8List;

import 'package:collection/collection.dart';
import 'package:meta/meta.dart';
import 'package:synchronized/synchronized.dart' as sync;

import '../audio/audio_manager.dart';
import '../core/signal_client.dart';
import '../data_stream/data_streams.dart';
import '../data_stream/errors.dart';
import '../e2ee/e2ee_manager.dart';
import '../e2ee/events.dart';
import '../events.dart';
import '../exceptions.dart';
import '../extensions.dart';
import '../hardware/hardware.dart';
import '../internal/events.dart';
import '../logger.dart';
import '../managers/event.dart';
import '../options.dart';
import '../participant/local.dart';
import '../participant/participant.dart';
import '../participant/remote.dart';
import '../preconnect/pre_connect_audio_buffer.dart';
import '../proto/livekit_models.pb.dart' as lk_models;
import '../proto/livekit_rtc.pb.dart' as lk_rtc;
import '../publication/track_publication.dart';
import '../rpc/rpc_client_manager.dart';
import '../rpc/rpc_server_manager.dart';
import '../support/disposable.dart';
import '../support/platform.dart';
import '../support/region_url_provider.dart';
import '../support/websocket.dart';
import '../track/audio_management.dart';
import '../track/local/audio.dart';
import '../track/local/video.dart';
import '../track/track.dart';
import '../track/web/_audio_api.dart' if (dart.library.js_interop) '../track/web/_audio_html.dart' as audio;
import '../types/data_stream.dart';
import '../types/fec_protection.dart';
import '../types/other.dart';
import '../types/rpc.dart';
import '../types/transcription_segment.dart';
import '../utils.dart' show isSVCCodec, unpackStreamId;
import 'backend/backend.dart';
import 'backend/backend_event_queue.dart';
import 'backend/room_backend.dart';
import 'backend/room_backend_event.dart';
import 'engine.dart';
import 'participant_collection.dart';
import 'pending_track_queue.dart';

/// Room is the primary construct for LiveKit conferences. It contains a
/// group of [Participant]s, each publishing and subscribing to [Track]s.
/// Notifies changes to its state via two ways, by assigning a delegate, or using
/// it as a provider.
/// Room will trigger a change notification update when
/// * state changes
/// * participant membership changes
/// * active speakers are different
/// {@category Room}
class Room extends DisposableChangeNotifier with EventsEmittable<RoomEvent> {
  // expose engine's params
  /// connection state of the room
  ConnectionState get connectionState => _backend?.connectionState ?? engine.connectionState;
  ConnectOptions get connectOptions => engine.connectOptions;
  RoomOptions get roomOptions => engine.roomOptions;

  final ParticipantCollection<RemoteParticipant> _remoteParticipants = ParticipantCollection();

  // FlexFEC protection requested for remote video tracks before a full reconnect, keyed by track SID. The server
  // forgets subscription settings with the old session, so each is requested again when its track is published again.
  final Map<String, FecProtection> _fecProtectionsToRestore = {};

  // Remote participant creation and updates await between reading and
  // writing participant state, so overlapping signal events must not
  // interleave.
  final _participantUpdateLock = sync.Lock();

  UnmodifiableMapView<String, RemoteParticipant> get remoteParticipants => _remoteParticipants.byIdentity;

  /// the current participant
  LocalParticipant? get localParticipant => _localParticipant;
  LocalParticipant? _localParticipant;

  /// name of the room
  String? get name => _name;
  String? _name;

  /// metadata of the room
  String? get metadata => _metadata;
  String? _metadata;

  /// Server version
  String? get serverVersion => _serverVersion;
  String? _serverVersion;

  /// Server region
  String? get serverRegion => _serverRegion;
  String? _serverRegion;

  E2EEManager? get e2eeManager => _e2eeManager;

  E2EEManager? _e2eeManager;
  bool get isRecording => _isRecording;
  bool _isRecording = false;
  bool _audioEnabled = true;

  // Whether the one-time RoomOptions speaker preference bridge has run.
  bool _legacySpeakerBridged = false;

  lk_models.Room? _roomInfo;

  // Pending getSid() waiters, completed with '' at disposal so a Room.dispose
  // without a disconnect event can't leave them hanging. Tracked as a field
  // (and drained by the constructor's dispose routine) so repeated getSid()
  // calls don't accumulate per-call onDispose closures.
  final Set<Completer<String>> _pendingSidCompleters = {};

  /// a list of participants that are actively speaking, including local participant.
  UnmodifiableListView<Participant> get activeSpeakers => UnmodifiableListView<Participant>(_activeSpeakers);
  List<Participant> _activeSpeakers = [];

  @internal
  final Engine engine;

  /// Runs the session instead of [engine] when set, see [RoomBackend]. Null on
  /// native platforms, where the Dart engine is used.
  late final RoomBackend? _backend;

  /// The encryption state [_backend] last reported for each participant
  /// identity.
  final Map<String, E2EEState> _backendE2EEStates = {};

  /// Orders what [_backend] reports and holds it while a join is applied.
  late final _backendEvents = BackendEventQueue(_handleBackendEvent);

  @internal
  RoomBackend? get backend => _backend;

  /// Whether this room can use [feature]. Always true on the Dart engine.
  @internal
  bool supportsFeature(RoomBackendFeature feature) => _backend?.supportedFeatures.contains(feature) ?? true;

  /// Throws [UnsupportedError] when this room runs on a [RoomBackend] without
  /// [feature].
  @internal
  void requireFeature(RoomBackendFeature feature) {
    if (!supportsFeature(feature)) {
      throw UnsupportedError('${feature.label} is not supported yet on ${_backend!.name}');
    }
  }

  // suppport for multiple event listeners
  late final EventsListener<EngineEvent> _engineListener;

  // true while disconnect() is tearing the room down itself
  bool _disconnecting = false;
  //
  late EventsListener<SignalEvent> _signalListener;

  RegionUrlProvider? _regionUrlProvider;

  /// True while [connect] is running. A failed attempt tears the engine down
  /// and reports a disconnect before [connect] retries another region, and
  /// that cleanup must not throw away state the retry still needs.
  bool _connectInProgress = false;

  /// Lets tests install a provider with known regions, so a failover can be
  /// exercised without reaching a real LiveKit Cloud endpoint.
  @internal
  @visibleForTesting
  set regionUrlProviderForTesting(RegionUrlProvider? provider) {
    _regionUrlProvider = provider;
  }

  String? _regionUrl;

  // Agents
  final Map<String, DateTime> _transcriptionReceivedTimes = {};

  // RPC managers (caller and handler roles)
  late final RpcClientManager _rpcClientManager;
  late final RpcServerManager _rpcServerManager;

  /// Owns the data-stream subsystem: the topic registry, the send path and inbound routing. On
  /// native this is backed by the Rust core (data streams v2); on web by the original Dart
  /// implementation. Created eagerly below so there is exactly one for the room's lifetime, and it
  /// survives disconnect so handler registrations outlive a reconnect.
  @internal
  late final DataStreams dataStreams;

  @internal
  late final PreConnectAudioBuffer preConnectAudioBuffer;

  // Pending subscriber tracks keyed by participantSid, for tracks arriving before metadata or before the room connected.
  late final PendingTrackQueue _pendingTrackQueue;

  // for testing — pass-through to the server manager's handler map.
  @internal
  Map<String, RpcRequestHandler> get rpcHandlers => Map.unmodifiable(_rpcServerManager.handlers);

  // Internal RPC v2 reserved topics are also stored in `_textStreamHandlers` so
  // they ride the same dispatch path, but exposing them via the public-facing
  // getter would surprise SDK consumers — filter them out here.
  @internal
  Map<String, TextStreamHandler> get textStreamHandlers => Map.fromEntries(
    dataStreams.textStreamHandlers.entries.where(
      (e) => e.key != kRpcRequestTopic && e.key != kRpcResponseTopic,
    ),
  );

  @internal
  Map<String, ByteStreamHandler> get byteStreamHandlers => dataStreams.byteStreamHandlers;

  Room({
    @Deprecated('deprecated, please use connectOptions in room.connect()')
    ConnectOptions connectOptions = const ConnectOptions(),
    RoomOptions roomOptions = const RoomOptions(),
    Engine? engine,
  }) : engine =
           engine ??
           Engine(
             connectOptions: connectOptions,
             roomOptions: roomOptions,
           ) {
    _backend = createPlatformRoomBackend(_backendEvents.add);

    //
    dataStreams = _backend?.dataStreams ?? createDataStreams(this);

    _engineListener = this.engine.createListener();
    _setUpEngineListeners();

    _signalListener = this.engine.signalClient.createListener();
    _setUpSignalListeners();

    _rpcClientManager = RpcClientManager(this);
    _rpcServerManager = RpcServerManager(this);

    _pendingTrackQueue = PendingTrackQueue(
      ttl: this.engine.connectOptions.timeouts.subscribe,
      emitException: (event) => events.emit(event),
    );

    // Any event emitted will trigger ChangeNotifier
    events.listen((event) {
      logger.finer('[RoomEvent] $event, will notifyListeners()');
      notifyListeners();
    });
    // Keep a connected flush as a fallback in case tracks arrive pre-connected but before metadata.
    events.on<RoomConnectedEvent>((event) => _flushPendingTracks());

    if (_backend != null) {
      // A backend reports encryption per participant, a publication added
      // later gets the participant's last state.
      events
        ..on<LocalTrackPublishedEvent>((event) => _reportBackendE2EEState(event.participant, event.publication))
        ..on<TrackSubscribedEvent>((event) => _reportBackendE2EEState(event.participant, event.publication));
    }

    _setupRpcListeners();

    _setupDataStreamListeners();

    preConnectAudioBuffer = PreConnectAudioBuffer(this);

    onDispose(() async {
      // complete pending getSid() waiters so they don't hang on teardown
      for (final completer in _pendingSidCompleters) {
        if (!completer.isCompleted) {
          completer.complete('');
        }
      }
      _pendingSidCompleters.clear();
      // backend events must not reach the room while it is torn down
      _backendEvents.reset();
      // clean up routine
      await _cleanUp();
      // reject any in-flight RPC calls
      _rpcClientManager.dispose();
      await dataStreams.dispose();
      // dispose preConnectAudioBuffer
      await preConnectAudioBuffer.dispose();
      // dispose events
      await events.dispose();
      // dispose local participant
      await localParticipant?.dispose();
      // dispose all listeners for SignalClient
      await _signalListener.dispose();
      // dispose all listeners for Engine
      await _engineListener.dispose();
      await _backend?.dispose();
      // dispose the engine
      await this.engine.dispose();
    });
  }

  @override
  Future<bool> dispose() {
    // Room cleanup tears down transports before Engine.dispose() is reached.
    engine.markClosed();
    return super.dispose();
  }

  /// prepareConnection should be called as soon as the page is loaded, in order
  /// to speed up the connection attempt. This function will
  /// - perform DNS resolution and pre-warm the DNS cache
  /// - establish TLS connection and cache TLS keys
  ///
  /// On native platforms, for an eligible `wss` server, the next [connect] to
  /// the same server within 30 seconds sends its signal upgrade over the
  /// connection opened here, without a new TCP or TLS handshake. A server is
  /// eligible without certificate pinning, an HTTP proxy, or IO or HTTP
  /// overrides. This is best effort: when the connection is gone or the server
  /// differs, [connect] opens its own.
  ///
  /// The hand-off is skipped whenever an `HttpOverrides` or `IOOverrides` is
  /// active, including a global one. Otherwise the prepared connection follows
  /// the current zone: trust from `SecurityContext.defaultContext` and the
  /// environment proxy. If `dart:io` initialized its cached WebSocket client
  /// inside a scoped `HttpOverrides.runWithHttpOverrides` (reading or setting
  /// `WebSocket.userAgent` also initializes it), and a later prepare and
  /// connect run outside it, the prepared connect does not use the policy that
  /// the cached client kept. TLS verification always runs.
  ///
  /// With LiveKit Cloud, it will also determine the best edge data center for
  /// the current client to connect to if a token is provided.

  Future<void> prepareConnection(String url, String? token) async {
    if (connectionState != ConnectionState.disconnected) {
      return;
    }
    if (_backend case final backend?) {
      try {
        await backend.prepareConnection(url, token);
      } catch (e) {
        logger.warning('could not prepare connection: $e');
      }
      return;
    }
    logger.info('prepareConnection to $url');
    final ticket = startSignalPrepare();
    try {
      if (isCloudUrl(Uri.parse(url)) && token != null) {
        // the region of an earlier project must not outlive its provider
        if (!isSameServer(_regionUrlProvider?.getServerUrl(), Uri.parse(url))) _regionUrl = null;
        final provider = _regionUrlProvider = RegionUrlProvider(
          token: token,
          url: url,
          networkOptions: roomOptions.networkOptions,
        );
        final regionUrl = await provider.getNextBestRegionUrl();
        // the Room moved on to another provider while this lookup ran
        if (!identical(provider, _regionUrlProvider)) return;
        // we will not replace the regionUrl if an attempt had already started
        // to avoid overriding regionUrl after a new connection attempt had started
        if (regionUrl != null && connectionState == ConnectionState.disconnected) {
          _regionUrl = regionUrl;
          await prepareSignalConnection(Uri.parse(toHttpUrl(regionUrl)), roomOptions.networkOptions, ticket: ticket);
          logger.fine('prepared connection to ${regionUrl}');
        }
      } else {
        await prepareSignalConnection(Uri.parse(toHttpUrl(url)), roomOptions.networkOptions, ticket: ticket);
      }
    } catch (e) {
      logger.warning('could not prepare connection: $e');
    }
  }

  Future<void> connect(
    String url,
    String token, {
    ConnectOptions? connectOptions,
    @Deprecated('deprecated, please use roomOptions in Room constructor') RoomOptions? roomOptions,
    FastConnectOptions? fastConnectOptions,
  }) async {
    var effectiveRoomOptions = roomOptions ?? this.roomOptions;
    if (lkPlatformIs(PlatformType.web) &&
        (effectiveRoomOptions.networkOptions.certificatePinning?.isEnabled ?? false)) {
      throw UnsupportedError(
        'Certificate pinning is not supported on Flutter web, '
        'remove certificatePinning from NetworkOptions when targeting web',
      );
    }
    connectOptions ??= ConnectOptions();
    _pendingTrackQueue.updateTtl(connectOptions.timeouts.subscribe);

    if (_backend case final backend?) {
      return _connectWithBackend(
        backend,
        url,
        token,
        connectOptions: connectOptions,
        roomOptions: effectiveRoomOptions,
        fastConnectOptions: fastConnectOptions,
      );
    }
    // ignore: deprecated_member_use_from_same_package
    if ((effectiveRoomOptions.encryption != null || effectiveRoomOptions.e2eeOptions != null) &&
        engine.e2eeManager == null) {
      if (!lkPlatformSupportsE2EE()) {
        throw LiveKitE2EEException('E2EE is not supported on this platform');
      }
      // ignore: deprecated_member_use_from_same_package
      final e2eeOptions = effectiveRoomOptions.encryption ?? effectiveRoomOptions.e2eeOptions;
      _e2eeManager = E2EEManager(
        e2eeOptions!.keyProvider,
        dcEncryptionEnabled: effectiveRoomOptions.encryption != null,
      );
      await _e2eeManager!.setup(this);
      engine.setE2eeManager(_e2eeManager);
    } else {
      _e2eeManager = engine.e2eeManager;
    }

    if (_e2eeManager != null) {
      // Disable backup codec when e2ee is enabled
      effectiveRoomOptions = effectiveRoomOptions.copyWith(
        defaultVideoPublishOptions: effectiveRoomOptions.defaultVideoPublishOptions.copyWith(
          backupVideoCodec: const BackupVideoCodec(enabled: false),
        ),
      );
    }

    if (_regionUrlProvider?.getServerUrl().toString() != url) {
      _regionUrl = null;
      _regionUrlProvider = null;
    }
    if (isCloudUrl(Uri.parse(url))) {
      if (_regionUrlProvider == null) {
        _regionUrlProvider = RegionUrlProvider(
          url: url,
          token: token,
          networkOptions: effectiveRoomOptions.networkOptions,
        );
      } else {
        _regionUrlProvider?.updateToken(token);
      }
      // trigger the first fetch without waiting for a response
      // if initial connection fails, this will speed up picking regional url
      // on subsequent runs
      unawaited(
        _regionUrlProvider
            ?.fetchRegionSettings()
            .then((settings) {
              _regionUrlProvider?.setServerReportedRegions(settings);
            })
            .catchError((e) {
              logger.warning('could not fetch region settings $e');
            }),
      );
    }

    // Bridge a legacy RoomOptions speaker preference into the process-wide
    // AudioManager once, on the first connect. Skipping it on a later manual
    // connect of the same Room keeps a runtime speaker change from being
    // reverted. New code should call setSpeakerOutputPreferred directly.
    final legacySpeakerOn = effectiveRoomOptions.defaultAudioOutputOptions.speakerOn;
    if (legacySpeakerOn != null && !_legacySpeakerBridged && lkPlatformIsMobile()) {
      _legacySpeakerBridged = true;
      await AudioManager.instance.setSpeakerOutputPreferred(legacySpeakerOn);
    }

    // configure audio for native platform
    await NativeAudioManagement.start();

    var didConnect = false;
    _connectInProgress = true;
    try {
      await engine.connect(
        _regionUrl ?? url,
        token,
        connectOptions: connectOptions,
        roomOptions: effectiveRoomOptions,
        fastConnectOptions: fastConnectOptions,
        regionUrlProvider: _regionUrlProvider,
      );
      didConnect = true;
    } catch (e) {
      logger.warning('could not connect to $url $e');
      if (_regionUrlProvider != null && canFailOverToAnotherRegion(e)) {
        try {
          String? nextUrl;
          try {
            nextUrl = await _regionUrlProvider!.getNextBestRegionUrl();
          } catch (error) {
            if (error is ConnectException && (error.statusCode == 401)) {
              rethrow;
            }
          }
          if (nextUrl != null) {
            logger.fine('Initial connection failed with ConnectionError: $e. Retrying with another region: ${nextUrl}');
            await engine.connect(
              nextUrl,
              token,
              connectOptions: connectOptions,
              roomOptions: effectiveRoomOptions,
              fastConnectOptions: fastConnectOptions,
              regionUrlProvider: _regionUrlProvider,
            );
            didConnect = true;
          } else {
            rethrow;
          }
        } catch (error) {
          // The cleanup for the failed attempt left the pre-connect audio
          // buffer recording for a retry, and no retry connected. Stop it
          // with the error, the way withPreConnectAudio ends a failed
          // operation, so the native recorder is stopped as well.
          await preConnectAudioBuffer.stopRecording(withError: error);
          await preConnectAudioBuffer.reset();
          rethrow;
        }
      } else {
        rethrow;
      }
    } finally {
      _connectInProgress = false;
      if (!didConnect) {
        await NativeAudioManagement.stop();
      }
    }
  }

  Future<void> _connectWithBackend(
    RoomBackend backend,
    String url,
    String token, {
    required ConnectOptions connectOptions,
    required RoomOptions roomOptions,
    FastConnectOptions? fastConnectOptions,
  }) async {
    _backendE2EEStates.clear();
    // ignore: deprecated_member_use_from_same_package
    if (roomOptions.encryption ?? roomOptions.e2eeOptions case final e2eeOptions?) {
      requireFeature(RoomBackendFeature.e2ee);
      // The backend encrypts. The manager keeps the public E2EE API working.
      _e2eeManager = E2EEManager(e2eeOptions.keyProvider, dcEncryptionEnabled: roomOptions.encryption != null)
        ..useBackend(this);
      // As on the Dart engine, encrypted rooms publish no backup codec.
      roomOptions = roomOptions.copyWith(
        defaultVideoPublishOptions: roomOptions.defaultVideoPublishOptions.copyWith(
          backupVideoCodec: const BackupVideoCodec(enabled: false),
        ),
      );
    } else {
      _e2eeManager = null;
    }
    engine.connectOptions = connectOptions;
    engine.roomOptions = roomOptions;

    // Events reported while connecting wait until the join is applied.
    _backendEvents.hold();
    final RoomBackendJoin join;
    try {
      join = await backend.connect(url, token, connectOptions: connectOptions, roomOptions: roomOptions);
    } catch (_) {
      _backendEvents.reset();
      rethrow;
    }
    try {
      // The first room info is state, not a change, so no events for it.
      _roomInfo = join.room;
      _name = join.room.name;
      _metadata = join.room.metadata;
      _isRecording = join.room.activeRecording;
      _serverVersion = join.serverVersion;
      _serverRegion = join.serverRegion;

      _localParticipant ??= await LocalParticipant.createFromInfo(room: this, info: join.localParticipant);

      final joinedParticipants = await _participantUpdateLock.synchronized(() async {
        final participants = <RemoteParticipant>[];
        for (final info in join.otherParticipants) {
          participants.add((await _getOrCreateRemoteParticipant(info)).participant);
        }
        return participants;
      });
      for (final participant in joinedParticipants) {
        await _flushPendingTracks(participant: participant);
      }

      events.emit(RoomConnectedEvent(room: this, metadata: _metadata));
    } finally {
      // Deliver what happened since the join, now that the snapshot is applied.
      _backendEvents.release();
    }

    if (fastConnectOptions != null) {
      final participant = _localParticipant!;
      final microphone = fastConnectOptions.microphone;
      if (microphone.track != null) {
        await participant.publishAudioTrack(microphone.track as LocalAudioTrack);
      } else if (microphone.enabled == true) {
        await participant.setMicrophoneEnabled(true, audioCaptureOptions: roomOptions.defaultAudioCaptureOptions);
      }
      final camera = fastConnectOptions.camera;
      if (camera.track != null) {
        await participant.publishVideoTrack(camera.track as LocalVideoTrack);
      } else if (camera.enabled == true) {
        await participant.setCameraEnabled(true, cameraCaptureOptions: roomOptions.defaultCameraCaptureOptions);
      }
      final screen = fastConnectOptions.screen;
      if (screen.track != null) {
        await participant.publishVideoTrack(screen.track as LocalVideoTrack);
      } else if (screen.enabled == true) {
        await participant.setScreenShareEnabled(
          true,
          screenShareCaptureOptions: roomOptions.defaultScreenShareCaptureOptions,
        );
      }
    }
  }

  void _setUpSignalListeners() => _signalListener
    ..on<SignalParticipantUpdateEvent>((event) => _onParticipantUpdateEvent(event.participants))
    ..on<SignalSpeakersChangedEvent>((event) => _onSignalSpeakersChangedEvent(event.speakers))
    ..on<SignalConnectionQualityUpdateEvent>((event) => _onSignalConnectionQualityUpdateEvent(event.updates))
    ..on<SignalStreamStateUpdatedEvent>((event) => _onSignalStreamStateUpdateEvent(event.updates))
    ..on<SignalSubscribedQualityUpdatedEvent>((event) async {
      // Dynacast is off or is unsupported
      if (!roomOptions.dynacast || _serverVersion == '0.15.1') {
        logger.fine(
          'Received subscribed quality update'
          ' but Dynacast is off or server version is not supported.',
        );
        return;
      }
      // Find the publication
      final publication = localParticipant?.trackPublications[event.trackSid];
      if (publication == null) {
        logger.warning('Received subscribed quality update for unknown track (${event.trackSid})');
        return;
      }
      if (event.subscribedCodecs.isNotEmpty) {
        if (publication.track! is! LocalVideoTrack) {
          return;
        }
        final videoTrack = publication.track as LocalVideoTrack;
        final newCodecs = await videoTrack.setPublishingCodecs(event.subscribedCodecs, videoTrack);
        for (var codec in newCodecs) {
          if (isBackupCodec(codec)) {
            logger.info('publishing backup codec ${codec} for ${publication.track?.sid}');
            await localParticipant?.publishAdditionalCodecForPublication(publication, codec);
          }
        }
      } else if (event.subscribedQualities.isNotEmpty) {
        final videoTrack = publication.track as LocalVideoTrack;
        await videoTrack.setPublishingLayers(
          videoTrack,
          event.subscribedQualities,
          isSVC: isSVCCodec(videoTrack.codec ?? ''),
        );
      }
    })
    ..on<SignalSubscriptionPermissionUpdateEvent>((event) async {
      logger.fine(
        'SignalSubscriptionPermissionUpdateEvent '
        'participantSid:${event.participantSid} '
        'trackSid:${event.trackSid} '
        'allowed:${event.allowed}',
      );

      // find participant
      final participant = _remoteParticipants.findBySid(event.participantSid);
      if (participant == null) {
        return;
      }
      // find track
      final publication = participant.getTrackPublicationBySid(event.trackSid);
      if (publication == null) {
        return;
      }
      //
      await publication.updateSubscriptionAllowed(event.allowed);
      emitWhenConnected(
        TrackSubscriptionPermissionChangedEvent(
          participant: participant,
          publication: publication,
          state: publication.subscriptionState,
        ),
      );
    })
    ..on<SignalRoomUpdateEvent>((event) async => _applyRoomUpdate(event.room))
    ..on<SignalRemoteMuteTrackEvent>((event) async {
      final publication = localParticipant?.trackPublications[event.sid];

      final stopOnMute = switch (publication?.source) {
        TrackSource.camera => roomOptions.defaultCameraCaptureOptions.stopCameraCaptureOnMute,
        TrackSource.microphone => roomOptions.defaultAudioCaptureOptions.stopAudioCaptureOnMute,
        _ => true,
      };

      if (event.muted) {
        await publication?.mute(stopOnMute: stopOnMute);
      } else {
        await publication?.unmute(stopOnMute: stopOnMute);
      }
    })
    ..on<SignalTrackUnpublishedEvent>((event) async {
      // unpublish local track
      await localParticipant?.removePublishedTrack(event.trackSid);
    });

  void _setUpEngineListeners() => _engineListener
    ..on<EngineJoinResponseEvent>((event) async {
      _applyRoomUpdate(event.response.room);
      _serverVersion = event.response.serverVersion;
      _serverRegion = event.response.serverRegion;

      logger.fine(
        '[Engine] Received JoinResponse, '
        'serverVersion: ${event.response.serverVersion}',
      );

      _localParticipant ??= await LocalParticipant.createFromInfo(
        room: this,
        info: event.response.participant,
      );

      if (engine.isFullReconnectInProgress) {
        await _localParticipant!.updateFromInfo(event.response.participant);
      }

      // Check if preconnect buffer is recording and publish its track
      if (preConnectAudioBuffer.isRecording && preConnectAudioBuffer.localTrack != null) {
        logger.info('Publishing preconnect audio track');
        await _localParticipant!.publishAudioTrack(
          preConnectAudioBuffer.localTrack!,
          publishOptions: roomOptions.defaultAudioPublishOptions.copyWith(preConnect: true),
        );
      }

      if (connectOptions.protocolVersion.index >= ProtocolVersion.v8.index &&
          engine.fastConnectOptions != null &&
          !engine.isFullReconnectInProgress) {
        final options = engine.fastConnectOptions!;

        final audio = options.microphone;
        final bool audioEnabled = audio.enabled == true || audio.track != null;

        // Only enable microphone if preconnect buffer is not active
        if (audioEnabled && !preConnectAudioBuffer.isRecording) {
          if (audio.track != null) {
            await _localParticipant!.publishAudioTrack(
              audio.track as LocalAudioTrack,
              publishOptions: roomOptions.defaultAudioPublishOptions,
            );
          } else {
            await _localParticipant!.setMicrophoneEnabled(
              true,
              audioCaptureOptions: roomOptions.defaultAudioCaptureOptions,
            );
          }
        }

        final video = options.camera;
        final bool videoEnabled = video.enabled == true || video.track != null;
        if (videoEnabled) {
          if (video.track != null) {
            await _localParticipant!.publishVideoTrack(
              video.track as LocalVideoTrack,
              publishOptions: roomOptions.defaultVideoPublishOptions,
            );
          } else {
            await _localParticipant!.setCameraEnabled(
              true,
              cameraCaptureOptions: roomOptions.defaultCameraCaptureOptions,
            );
          }
        }

        final screen = options.screen;
        final bool screenEnabled = screen.enabled == true || screen.track != null;
        if (screenEnabled) {
          if (screen.track != null) {
            await _localParticipant!.publishVideoTrack(
              screen.track as LocalVideoTrack,
              publishOptions: roomOptions.defaultVideoPublishOptions,
            );
          } else {
            await _localParticipant!.setScreenShareEnabled(
              true,
              screenShareCaptureOptions: roomOptions.defaultScreenShareCaptureOptions,
            );
          }
        }
      }

      final joinedParticipants = await _participantUpdateLock.synchronized(() async {
        final participants = <RemoteParticipant>[];
        for (final info in event.response.otherParticipants) {
          logger.fine(
            'Creating RemoteParticipant: sid = ${info.sid}(identity:${info.identity}) '
            'tracks:${info.tracks.map((e) => e.sid)}',
          );
          participants.add((await _getOrCreateRemoteParticipant(info)).participant);
        }
        return participants;
      });
      for (final participant in joinedParticipants) {
        await _flushPendingTracks(participant: participant);
      }

      if (e2eeManager != null && event.response.sifTrailer.isNotEmpty) {
        await e2eeManager!.keyProvider.setSifTrailer(Uint8List.fromList(event.response.sifTrailer));
      }

      logger.fine('Room Connect completed');

      events.emit(RoomConnectedEvent(room: this, metadata: _metadata));
    })
    ..on<EngineResumedEvent>((event) async {
      // re-send tracks permissions
      localParticipant?.sendTrackSubscriptionPermissions();
      events.emit(const RoomReconnectedEvent());
      notifyListeners();
    })
    ..on<EngineFullRestartingEvent>((event) async {
      events.emit(const RoomReconnectingEvent());

      // reset params
      _name = null;
      _metadata = null;
      _serverVersion = null;
      _serverRegion = null;

      final participants = _remoteParticipants.toList();

      // Remember the requested FEC protection, to request it again on the new session. Entries for tracks that do
      // not come back are replaced on the next full reconnect.
      _fecProtectionsToRestore
        ..clear()
        ..addAll({
          for (final participant in participants)
            for (final publication in participant.trackPublications.values)
              publication.sid: ?publication.requestedFecProtection,
        });

      _remoteParticipants.clear();
      _activeSpeakers.clear();
      for (final participant in participants) {
        _rpcClientManager.onParticipantDisconnected(participant.identity);
        events.emit(ParticipantDisconnectedEvent(participant: participant));
        await participant.removeAllPublishedTracks(notify: false);
        await participant.dispose();
      }

      notifyListeners();
    })
    ..on<EngineRestartedEvent>((event) async {
      // re-publish all tracks
      await localParticipant?.rePublishAllTracks();
      // The room may have closed or started another reconnect while the tracks were republished.
      if (engine.isClosed || connectionState != ConnectionState.connected) return;

      for (var participant in _remoteParticipants.toList()) {
        for (var pub in participant.trackPublications.values.toList()) {
          if (pub.subscribed) {
            pub.sendUpdateTrackSettings();
          }
        }
      }
      events.emit(const RoomReconnectedEvent());
      notifyListeners();
    })
    ..on<EngineResumingEvent>((event) async {
      events.emit(const RoomResumingEvent());
      notifyListeners();
    })
    ..on<SignalReconnectedEvent>((event) async {
      await _sendSyncState();
    })
    ..on<EngineAttemptReconnectEvent>((event) async {
      events.emit(
        RoomAttemptReconnectEvent(
          attempt: event.attempt,
          maxAttemptsRetry: event.maxAttempts,
          nextRetryDelaysInMs: event.nextRetryDelaysInMs,
        ),
      );
      notifyListeners();
    })
    ..on<EngineDisconnectedEvent>((event) async {
      // disconnect() tears down and reports the disconnect it started itself
      if (_disconnecting) return;
      // Suppress while a full reconnect is either pending or running — the
      // engine is going to re-establish the session, this is not a real
      // disconnect. Both flags are needed since the attempt consumes the
      // pending one when it starts.
      if ((!engine.fullReconnectOnNext && !engine.isFullReconnectInProgress) ||
          event.reason == DisconnectReason.clientInitiated) {
        // A failed first attempt lands here before connect() retries another
        // region. The pre-connect audio buffer has to survive that, or the
        // retry connects without ever publishing the microphone. A disconnect
        // the app asked for is not a retry: it resets the buffer as always, so
        // nothing is published if that connect still completes.
        await _cleanUp(
          disposeLocalParticipant: false,
          preservePreConnectAudio: _connectInProgress && event.reason != DisconnectReason.clientInitiated,
        );
        events.emit(RoomDisconnectedEvent(reason: event.reason));
        notifyListeners();
      }
    })
    ..on<EngineLocalTrackSubscribedEvent>(
      (event) => events.emit(
        LocalTrackSubscribedEvent(
          trackSid: event.trackSid,
        ),
      ),
    )
    ..on<EngineSubscribedCodecRefreshRequestedEvent>((event) async {
      if (!roomOptions.dynacast || _serverVersion == '0.15.1') {
        return;
      }
      final publications = localParticipant?.videoTrackPublications.toList() ?? [];
      for (final publication in publications) {
        await publication.track?.refreshSubscribedCodecs();
      }
    })
    ..on<EngineActiveSpeakersUpdateEvent>((event) => _onEngineActiveSpeakersUpdateEvent(event.speakers))
    ..on<EngineDataPacketReceivedEvent>(_onDataMessageEvent)
    ..on<EngineTranscriptionReceivedEvent>(_onTranscriptionEvent)
    ..on<EngineRequestResponseEvent>((event) {
      localParticipant?.handleSignalRequestResponse(event.response);
    })
    ..on<EngineRoomMovedEvent>((event) async {
      final response = event.response;
      logger.fine('Room moved to: ${response.room.name}');

      // Apply room info from move response
      if (response.hasRoom()) {
        _applyRoomUpdate(response.room);
      }

      // Disconnect all remote participants
      final identities = _remoteParticipants.byIdentity.keys.toList();
      for (final identity in identities) {
        await _handleParticipantDisconnect(identity);
      }

      // Emit public event
      events.emit(RoomMovedEvent(roomName: response.room.name));

      // Update local participant info
      if (response.hasParticipant()) {
        await localParticipant?.updateFromInfo(response.participant);
      }

      // Add new participants
      if (response.otherParticipants.isNotEmpty) {
        await _onParticipantUpdateEvent(response.otherParticipants);
      }

      notifyListeners();
    })
    ..on<AudioPlaybackStarted>((event) {
      _handleAudioPlaybackStarted();
    })
    ..on<AudioPlaybackFailed>((event) {
      _handleAudioPlaybackFailed();
    })
    ..on<EngineTrackAddedEvent>((event) async {
      logger.fine('EngineTrackAddedEvent trackSid:${event.track.id}');

      final idParts = unpackStreamId(event.stream.id);
      final participantSid = idParts[0];
      final streamId = idParts[1];
      var trackSid = event.track.id;

      // firefox will get streamId (pID|trackId) instead of (pID|streamId) as it doesn't support sync tracks by stream
      // and generates its own track id instead of infer from sdp track id.
      if (streamId.isNotEmpty && streamId.startsWith('TR')) {
        trackSid = streamId;
      }

      // In single peer connection mode the track id is generated locally, not the
      // TR_ prefixed sid from the server, so the media section's mid finds the track.
      if (trackSid == null || !trackSid.startsWith('TR')) {
        final mapped = await engine.getTrackIdForReceiver(event.receiver);
        if (mapped != null) {
          trackSid = mapped;
        } else {
          logger.warning(
            'could not map track ${event.track.id} of participant $participantSid to a track sid, '
            'stream $streamId',
          );
        }
      }

      final participant = _remoteParticipants.findBySid(participantSid);
      try {
        if (trackSid == null || trackSid.isEmpty) {
          throw TrackSubscriptionExceptionEvent(
            participant: participant,
            reason: TrackSubscribeFailReason.invalidServerResponse,
          );
        }

        final shouldDefer = connectionState != ConnectionState.connected || participant == null;
        if (shouldDefer) {
          _pendingTrackQueue.enqueue(
            track: event.track,
            stream: event.stream,
            receiver: event.receiver,
            participantSid: participantSid,
            trackSid: trackSid,
            connectionState: connectionState,
          );
          return;
        }
        await participant.addSubscribedMediaTrack(
          event.track,
          event.stream,
          trackSid,
          receiver: event.receiver,
          audioOutputOptions: roomOptions.defaultAudioOutputOptions,
        );
      } on TrackSubscriptionExceptionEvent catch (event) {
        logger.severe('addSubscribedMediaTrack() throwed ${event}');
        events.emit(event);
      } catch (exception) {
        // We don't want to pass up any exception so catch everything here.
        logger.warning('Unknown exception on addSubscribedMediaTrack() ${exception}');
      }
    });

  /// Leaves the room. Sends a best effort Leave request and returns once the
  /// engine and the room are torn down, without waiting on the server, so
  /// connect() may be called again immediately. A call made while another
  /// disconnect() is tearing down returns at once, without waiting for it.
  Future<void> disconnect() async {
    // A call while a disconnect() is tearing down, from the app or from a
    // callback that teardown runs, has nothing left to do.
    if (_disconnecting) return;
    if (_backend case final backend?) {
      if (backend.connectionState == ConnectionState.disconnected && _localParticipant == null) {
        logger.warning('Room is already disconnected');
        return;
      }
      _disconnecting = true;
      // What the backend reports while it leaves belongs to the ended session.
      _backendEvents.reset();
      try {
        await backend.disconnect();
        await _cleanUp();
      } finally {
        _disconnecting = false;
      }
      events.emit(RoomDisconnectedEvent(reason: DisconnectReason.clientInitiated));
      notifyListeners();
      return;
    }
    if (engine.isClosed && !engine.isPendingReconnect && engine.connectionState == ConnectionState.disconnected) {
      logger.warning('Engine is already closed');
      return;
    }
    _disconnecting = true;
    try {
      await engine.disconnect();
      await _cleanUp();
    } finally {
      _disconnecting = false;
    }
    // Reported only once the room is torn down, so a listener that connects
    // again on this event cannot have its new session cleared by the teardown.
    events.emit(RoomDisconnectedEvent(reason: DisconnectReason.clientInitiated));
    notifyListeners();
  }

  Future<void> setE2EEEnabled(bool enabled) async {
    if (_e2eeManager != null) {
      await _e2eeManager!.setEnabled(enabled);
    } else {
      throw LiveKitE2EEException('_e2eeManager not setup!');
    }
  }

  /// retrieves a participant by identity
  Participant? getParticipantByIdentity(String identity) {
    if (_localParticipant?.identity == identity) {
      return _localParticipant;
    }
    return _remoteParticipants.byIdentity[identity];
  }

  Future<ParticipantCreationResult> _getOrCreateRemoteParticipant(lk_models.ParticipantInfo info) async {
    if (!info.hasIdentity() || !info.hasSid()) {
      throw Exception('ParticipantInfo must have identity and sid');
    }

    final participant = _remoteParticipants.byIdentity[info.identity];
    if (participant != null) {
      // Return existing participant with no new publications; caller handles updates.
      return ParticipantCreationResult(
        participant: participant,
        newPublications: const [],
      );
    }

    final result = await RemoteParticipant.createFromInfo(
      room: this,
      info: info,
    );

    _remoteParticipants.set(result.participant);
    return result;
  }

  Future<void> _onParticipantUpdateEvent(List<lk_models.ParticipantInfo> updates) async {
    // The local participant is not ready yet, waiting for the
    // `RoomConnectedEvent` to create the local participant.
    if (_localParticipant == null) {
      await events.waitFor<RoomConnectedEvent>(
        duration: const Duration(seconds: 10),
      );
    }

    final updatedParticipants = await _participantUpdateLock.synchronized(() => _applyParticipantUpdates(updates));

    // A pending track can wait for a later update to publish it, so flush
    // only after the lock is released.
    for (final participant in updatedParticipants) {
      await _flushPendingTracks(participant: participant);
    }
  }

  /// Returns the remote participants that were created or updated.
  Future<List<RemoteParticipant>> _applyParticipantUpdates(List<lk_models.ParticipantInfo> updates) async {
    final updatedParticipants = <RemoteParticipant>[];
    // trigger change notifier only if list of participants membership is changed
    var hasChanged = false;
    for (final info in updates) {
      if (localParticipant?.identity == info.identity) {
        await localParticipant?.updateFromInfo(info);
        continue;
      }

      final isNew = !_remoteParticipants.containsIdentity(info.identity);

      if (info.state == lk_models.ParticipantInfo_State.DISCONNECTED) {
        hasChanged = await _handleParticipantDisconnect(info.identity);
        continue;
      }

      final result = await _getOrCreateRemoteParticipant(info);

      if (isNew) {
        hasChanged = true;
        // Emit connected event
        emitWhenConnected(ParticipantConnectedEvent(participant: result.participant));
        // Emit TrackPublishedEvent for each new track
        if (connectionState == ConnectionState.connected) {
          for (final pub in result.newPublications) {
            final event = TrackPublishedEvent(
              participant: result.participant,
              publication: pub,
            );
            [result.participant.events, events].emit(event);
          }
        }
        _remoteParticipants.set(result.participant);
        updatedParticipants.add(result.participant);
      } else {
        final wasUpdated = await result.participant.updateFromInfo(info);
        if (wasUpdated) {
          _remoteParticipants.set(result.participant);
          updatedParticipants.add(result.participant);
        }
      }
    }

    if (hasChanged) {
      notifyListeners();
    }
    return updatedParticipants;
  }

  void _onSignalSpeakersChangedEvent(List<lk_models.SpeakerInfo> speakers) {
    final lastSpeakers = {
      for (final p in _activeSpeakers) p.sid: p,
    };

    for (final speaker in speakers) {
      Participant? p = _remoteParticipants.findBySid(speaker.sid);
      if (speaker.sid == localParticipant?.sid) p = localParticipant;
      if (p == null) continue;

      p.audioLevel = speaker.level;
      p.isSpeaking = speaker.active;
      if (speaker.active) {
        lastSpeakers[speaker.sid] = p;
      } else {
        lastSpeakers.remove(speaker.sid);
      }
    }

    final activeSpeakers = lastSpeakers.values.toList();
    activeSpeakers.sort((a, b) => b.audioLevel.compareTo(a.audioLevel));
    _activeSpeakers = activeSpeakers;
    emitWhenConnected(ActiveSpeakersChangedEvent(speakers: activeSpeakers));
  }

  Future<void> _flushPendingTracks({RemoteParticipant? participant}) => _pendingTrackQueue.flush(
    isConnected: connectionState == ConnectionState.connected,
    participantSid: participant?.sid,
    subscriber: (pending) async {
      final target = participant ?? _remoteParticipants.findBySid(pending.participantSid);
      if (target == null) return false;
      try {
        await target.addSubscribedMediaTrack(
          pending.track,
          pending.stream,
          pending.trackSid,
          receiver: pending.receiver,
          audioOutputOptions: roomOptions.defaultAudioOutputOptions,
        );
        return true;
      } on TrackSubscriptionExceptionEvent catch (event) {
        logger.severe('Track subscription failed during flush: ${event}');
        events.emit(event);
        return true;
      } catch (exception) {
        logger.warning('Unknown exception during pending track flush: ${exception}');
        return false;
      }
    },
  );

  // from data channel
  // updates are sent only when there's a change to speaker ordering
  void _onEngineActiveSpeakersUpdateEvent(List<lk_models.SpeakerInfo> speakers) {
    final List<Participant> activeSpeakers = [];

    // localParticipant & remote participants
    final allParticipants = <String, Participant>{
      ?localParticipant?.sid: ?localParticipant,
      for (final participant in _remoteParticipants) participant.sid: participant,
    };

    for (final speaker in speakers) {
      final p = allParticipants[speaker.sid];
      if (p != null) {
        p.audioLevel = speaker.level;
        p.isSpeaking = true;
        activeSpeakers.add(p);
      }
    }

    // clear if not in the speakers list
    final speakerSids = speakers.map((e) => e.sid).toSet();
    for (final p in allParticipants.values) {
      if (!speakerSids.contains(p.sid)) {
        p.audioLevel = 0;
        p.isSpeaking = false;
      }
    }

    _activeSpeakers = activeSpeakers;
    emitWhenConnected(ActiveSpeakersChangedEvent(speakers: activeSpeakers));
  }

  void _onSignalConnectionQualityUpdateEvent(List<lk_rtc.ConnectionQualityInfo> updates) {
    for (final entry in updates) {
      Participant? participant;
      if (entry.participantSid == localParticipant?.sid) {
        participant = localParticipant;
      } else {
        participant = _remoteParticipants.findBySid(entry.participantSid);
      }

      if (participant != null) {
        // update the connection quality if the participant is found
        participant.updateConnectionQuality(entry.quality.toLKType());
      }
    }
  }

  void _onSignalStreamStateUpdateEvent(List<lk_rtc.StreamStateInfo> updates) async {
    for (final update in updates) {
      // try to find RemoteParticipant
      final participant = _remoteParticipants.findBySid(update.participantSid);
      if (participant == null) {
        logger.warning('Participant not found for sid ${update.participantSid}');
        continue;
      }
      // try to find RemoteTrackPublication
      final trackPublication = participant.trackPublications[update.trackSid];
      if (trackPublication == null) continue;
      // update the stream state
      await trackPublication.updateStreamState(update.state.toLKType());
      emitWhenConnected(
        TrackStreamStateUpdatedEvent(
          participant: participant,
          publication: trackPublication,
          streamState: update.state.toLKType(),
        ),
      );
    }
  }

  void _onTranscriptionEvent(EngineTranscriptionReceivedEvent event) {
    final participant = getParticipantByIdentity(event.transcription.transcribedParticipantIdentity);
    if (participant == null || event.transcription.segments.isEmpty) {
      return;
    }

    final publication = participant.getTrackPublicationBySid(event.transcription.trackId);

    final segments = event.transcription.segments.map((segment) {
      return TranscriptionSegment(
        text: segment.text,
        id: segment.id,
        firstReceivedTime: _transcriptionReceivedTimes[segment.id] ?? DateTime.timestamp(),
        lastReceivedTime: DateTime.timestamp(),
        isFinal: segment.final_5,
        language: segment.language,
      );
    }).toList();

    for (var segment in segments) {
      segment.isFinal
          ? _transcriptionReceivedTimes.remove(segment.id)
          : _transcriptionReceivedTimes[segment.id] = DateTime.timestamp();
    }

    final transcription = TranscriptionEvent(
      participant: participant,
      publication: publication,
      segments: segments,
    );

    participant.events.emit(transcription);
    events.emit(transcription);
  }

  void _onDataMessageEvent(EngineDataPacketReceivedEvent dataPacketEvent) {
    // participant may be null if data is sent from Server-API
    RemoteParticipant? senderParticipant;
    if (dataPacketEvent.identity.isNotEmpty) {
      senderParticipant = getParticipantByIdentity(dataPacketEvent.identity) as RemoteParticipant?;
    }

    final event = DataReceivedEvent(
      participant: senderParticipant,
      participantIdentity: dataPacketEvent.identity,
      data: dataPacketEvent.packet.payload,
      topic: dataPacketEvent.packet.topic,
    );

    senderParticipant?.events.emit(event);
    events.emit(event);
  }

  /// [whileReconnecting] also reports the departure while the room is
  /// reconnecting. A backend reports the participants a full reconnect drops
  /// that way, where the Dart engine reports them on EngineFullRestartingEvent.
  Future<bool> _handleParticipantDisconnect(String identity, {bool whileReconnecting = false}) async {
    final participant = _remoteParticipants.removeByIdentity(identity);
    if (participant == null) return false;

    _rpcClientManager.onParticipantDisconnected(identity);

    await validateParticipantHasNoActiveDataStreams(identity);

    await participant.removeAllPublishedTracks(notify: true);

    final event = ParticipantDisconnectedEvent(participant: participant);
    if (whileReconnecting && connectionState == ConnectionState.reconnecting) {
      events.emit(event);
    } else {
      emitWhenConnected(event);
    }
    return true;
  }

  Future<void> _sendSyncState() async {
    final autoSubscribe = connectOptions.autoSubscribe;

    final trackSids = <String>[];
    final trackSidsDisabled = <String>[];

    for (var participant in _remoteParticipants.toList()) {
      for (var track in participant.trackPublications.values.toList()) {
        if (track.subscribed != autoSubscribe) {
          trackSids.add(track.sid);
        }
        if (!track.enabled) {
          trackSidsDisabled.add(track.sid);
        }
      }
    }

    await engine.sendSyncState(
      subscription: lk_rtc.UpdateSubscription(
        participantTracks: [],
        trackSids: trackSids,
        subscribe: !autoSubscribe,
      ),
      trackSidsDisabled: trackSidsDisabled,
      publishTracks: localParticipant?.publishedTracksInfo(),
    );
  }
}

extension RoomPrivateMethods on Room {
  // resets internal state to a re-usable state
  Future<void> _cleanUp({bool disposeLocalParticipant = true, bool preservePreConnectAudio = false}) async {
    logger.fine('[${objectId}] cleanUp()');

    // Fail any open data streams so their handlers return rather than awaiting a reader that will
    // never finish. Handler registrations deliberately survive, so streams arriving after a
    // reconnect are still routed.
    await dataStreams.reset();

    // clean up RemoteParticipants
    final participants = _remoteParticipants.toList();
    _remoteParticipants.clear();
    for (final participant in participants) {
      await participant.removeAllPublishedTracks(notify: false);
      // RemoteParticipant is responsible for disposing resources
      await participant.dispose();
    }
    _pendingTrackQueue.clear();
    _fecProtectionsToRestore.clear();

    // clean up LocalParticipant
    await localParticipant?.unpublishAllTracks();

    if (disposeLocalParticipant) {
      await localParticipant?.dispose();
      _localParticipant = null;
    }

    _activeSpeakers.clear();

    if (!preservePreConnectAudio) {
      await preConnectAudioBuffer.reset();
    }

    // clean up engine
    await engine.cleanUp();

    await NativeAudioManagement.stop();

    // reset params
    _roomInfo = null;
    _name = null;
    _metadata = null;
    _isRecording = false;
    _serverVersion = null;
    _serverRegion = null;
  }

  /// Applies room info from server. Skips metadata event on first join
  /// since there is no previous state to compare against.
  void _applyRoomUpdate(lk_models.Room room) {
    final oldRoom = _roomInfo;
    _roomInfo = room;
    _name = room.name;
    _metadata = room.metadata;
    if (oldRoom != null && oldRoom.metadata != room.metadata) {
      emitWhenConnected(RoomMetadataChangedEvent(metadata: room.metadata));
    }
    if (oldRoom?.activeRecording != room.activeRecording) {
      _isRecording = room.activeRecording;
      emitWhenConnected(RoomRecordingStatusChanged(activeRecording: _isRecording));
    }
  }

  /// FlexFEC protection a new remote video publication with [trackSid] requests: the one requested before a full
  /// reconnect, else adaptive. Null when [RoomOptions.enableFlexFec] is disabled.
  @internal
  FecProtection? initialFecProtection(String trackSid) {
    final restored = _fecProtectionsToRestore.remove(trackSid);
    if (!roomOptions.enableFlexFec) return null;
    return restored ?? FecProtection.adaptive;
  }

  @internal
  void emitWhenConnected(RoomEvent event) {
    if (connectionState == ConnectionState.connected) {
      events.emit(event);
    }
  }

  /// server assigned unique room id.
  /// returns once a sid has been issued by the server.
  Future<String> getSid() async {
    if (connectionState == ConnectionState.disconnected) {
      return '';
    }

    if (_backend case final backend?) {
      return backend.getSid();
    }

    if (_roomInfo != null && _roomInfo!.sid.isNotEmpty) {
      return _roomInfo!.sid;
    }

    final completer = Completer<String>();

    // SignalRoomUpdateEvent is emitted on the signal client's emitter (and
    // consumed by _setUpSignalListeners) — it never appears on the Room's
    // [events], so listen where it actually fires or the future returned
    // here never completes. Created via createListener() so it is cancelled
    // with its owner.
    final roomUpdateListener = engine.signalClient.createListener();
    roomUpdateListener.on<SignalRoomUpdateEvent>((event) {
      if (event.room.sid.isNotEmpty && !completer.isCompleted) {
        completer.complete(event.room.sid);
      }
    });

    // A caller waiting while the connection is still being established: the
    // sid may arrive inside the JoinResponse, which is applied via
    // EngineJoinResponseEvent without a SignalRoomUpdateEvent.
    final joinListener = engine.createListener();
    joinListener.on<EngineJoinResponseEvent>((event) {
      if (event.response.room.sid.isNotEmpty && !completer.isCompleted) {
        completer.complete(event.response.room.sid);
      }
    });

    final cancelDisconnectListen = events.once<RoomDisconnectedEvent>((event) {
      if (!completer.isCompleted) {
        completer.complete('');
      }
    });

    // Disposal without a disconnect event (Room.dispose during teardown)
    // cancels the listeners above — the constructor's dispose routine
    // completes every tracked waiter with '' instead of leaving the returned
    // future pending forever.
    _pendingSidCompleters.add(completer);

    // The update may have been applied between the check above and the
    // listener registration.
    if (_roomInfo != null && _roomInfo!.sid.isNotEmpty && !completer.isCompleted) {
      completer.complete(_roomInfo!.sid);
    }

    return completer.future.whenComplete(() async {
      _pendingSidCompleters.remove(completer);
      await roomUpdateListener.dispose();
      await joinListener.dispose();
      await cancelDisconnectListen?.call();
    });
  }
}

extension RoomDebugMethods on Room {
  /// To be used for internal testing purposes only.
  ///
  /// Client side scenarios, no server involvement:
  /// - [signalReconnect] drops the signal socket, the engine resumes.
  /// - [fullReconnect] drops the signal socket with a full reconnect pending.
  ///
  /// Server side scenarios, forwarded as a `SimulateScenario` request. What the
  /// server does with them depends on the deployment; the open source server
  /// and Cloud differ for [migration] and [nodeFailure].
  /// - [disconnectSignalOnResume] arms the server to close the signal socket
  ///   right after answering the next resume, once its response messages have
  ///   been sent. The socket is dropped immediately after arming so the resume
  ///   starts, matching client-sdk-js.
  /// - [disconnectSignalOnResumeNoMessages] is the same, but the server closes
  ///   the socket before sending anything, for the next three resumes.
  /// - [leaveRequestFullReconnect] makes the server send a `Leave{RECONNECT}`.
  /// - [failOnV1Path] makes the next connect over the /rtc/v1 signal path fail
  ///   as if the server lacked it, so the client falls back to /rtc and dual
  ///   peer connection. Client side only, it can be set before connecting.
  Future<void> sendSimulateScenario({
    int? speakerUpdate,
    bool? nodeFailure,
    bool? migration,
    bool? serverLeave,
    bool? switchCandidate,
    bool? signalReconnect,
    bool? fullReconnect,
    int? subscriberBandwidth,
    bool? disconnectSignalOnResume,
    bool? disconnectSignalOnResumeNoMessages,
    bool? leaveRequestFullReconnect,
    bool? failOnV1Path,
  }) async {
    if (_backend case final backend?) {
      final scenario = switch ((nodeFailure, migration, serverLeave, signalReconnect, fullReconnect)) {
        (true, _, _, _, _) => 'node-failure',
        (_, true, _, _, _) => 'migration',
        (_, _, true, _, _) => 'server-leave',
        (_, _, _, true, _) => 'signal-reconnect',
        (_, _, _, _, true) => 'full-reconnect',
        _ => null,
      };
      if (scenario == null) throw UnsupportedError('This simulated scenario is not supported yet on ${backend.name}');
      return backend.simulateScenario(scenario);
    }
    if (failOnV1Path ?? false) {
      engine.failNextV1Path();
      return;
    }
    if (signalReconnect != null && signalReconnect) {
      await engine.signalClient.simulateSignalDrop();
      return;
    }
    if (fullReconnect != null && fullReconnect) {
      // With no socket there is nothing to drop, and a pending full reconnect
      // would turn the next real resume into one.
      if (!engine.signalClient.hasSocket) return;
      engine.setFullReconnectOnNext(true);
      await engine.signalClient.simulateSignalDrop();
      return;
    }
    engine.signalClient.sendSimulateScenario(
      speakerUpdate: speakerUpdate,
      nodeFailure: nodeFailure,
      migration: migration,
      serverLeave: serverLeave,
      switchCandidate: switchCandidate,
      subscriberBandwidth: subscriberBandwidth,
      disconnectSignalOnResume: disconnectSignalOnResume,
      disconnectSignalOnResumeNoMessages: disconnectSignalOnResumeNoMessages,
      leaveRequestFullReconnect: leaveRequestFullReconnect,
    );
    // The server only acts on the next resume, so start one now. Mirrors the
    // post action in client-sdk-js.
    if ((disconnectSignalOnResume ?? false) || (disconnectSignalOnResumeNoMessages ?? false)) {
      await engine.signalClient.simulateSignalDrop();
    }
  }
}

/// Room extension methods for managing audio, video.
extension RoomHardwareManagementMethods on Room {
  /// Get current audio output device.
  String? get selectedAudioOutputDeviceId =>
      roomOptions.defaultAudioOutputOptions.deviceId ?? Hardware.instance.selectedAudioOutput?.deviceId;

  /// Get current audio input device.
  String? get selectedAudioInputDeviceId =>
      roomOptions.defaultAudioCaptureOptions.deviceId ?? Hardware.instance.selectedAudioInput?.deviceId;

  /// Get current video input device.
  String? get selectedVideoInputDeviceId =>
      roomOptions.defaultCameraCaptureOptions.deviceId ?? Hardware.instance.selectedVideoInput?.deviceId;

  /// Get mobile device's speaker status.
  @Deprecated('Use AudioManager.instance.isSpeakerOutputPreferred instead')
  bool? get speakerOn => AudioManager.instance.isSpeakerOutputPreferred;

  /// Set audio output device.
  Future<void> setAudioOutputDevice(MediaDevice device) async {
    if (lkPlatformIs(PlatformType.web)) {
      for (final participant in _remoteParticipants.toList()) {
        for (final audioTrack in participant.audioTrackPublications) {
          audioTrack.track?.setSinkId(device.deviceId);
        }
      }
      Hardware.instance.selectedAudioOutput = device;
    } else {
      await Hardware.instance.selectAudioOutput(device);
    }
    engine.roomOptions = engine.roomOptions.copyWith(
      defaultAudioOutputOptions: roomOptions.defaultAudioOutputOptions.copyWith(
        deviceId: device.deviceId,
      ),
    );
  }

  /// Set audio input device.
  Future<void> setAudioInputDevice(MediaDevice device) async {
    if (lkPlatformIs(PlatformType.web) && localParticipant != null) {
      for (var audioTrack in localParticipant!.audioTrackPublications) {
        await audioTrack.track?.setDeviceId(device.deviceId);
      }
      Hardware.instance.selectedAudioInput = device;
    } else {
      await Hardware.instance.selectAudioInput(device);
    }
    engine.roomOptions = engine.roomOptions.copyWith(
      defaultAudioCaptureOptions: roomOptions.defaultAudioCaptureOptions.copyWith(
        deviceId: device.deviceId,
      ),
    );
  }

  /// Set video input device.
  Future<void> setVideoInputDevice(MediaDevice device) async {
    final track = localParticipant?.videoTrackPublications.firstOrNull?.track;

    final currentDeviceId = engine.roomOptions.defaultCameraCaptureOptions.deviceId;

    // Always update roomOptions so future tracks use the correct device
    engine.roomOptions = engine.roomOptions.copyWith(
      defaultCameraCaptureOptions: roomOptions.defaultCameraCaptureOptions.copyWith(deviceId: device.deviceId),
    );

    try {
      if (track != null && currentDeviceId != device.deviceId) {
        await track.switchCamera(device.deviceId);
        Hardware.instance.selectedVideoInput = device;
      }
    } catch (e) {
      // if the switching actually fails, reset it to the previous deviceId
      engine.roomOptions = engine.roomOptions.copyWith(
        defaultCameraCaptureOptions: roomOptions.defaultCameraCaptureOptions.copyWith(deviceId: currentDeviceId),
      );
    }
  }

  /// [speakerOn] set speakerphone on or off, by default wired/bluetooth headsets will still
  /// be prioritized even if set to true.
  /// [forceSpeakerOutput] if true, will force speaker output even if headphones
  /// or bluetooth is connected.
  @Deprecated('Use AudioManager.instance.setSpeakerOutputPreferred instead')
  Future<void> setSpeakerOn(bool speakerOn, {bool forceSpeakerOutput = false}) =>
      AudioManager.instance.setSpeakerOutputPreferred(speakerOn, force: forceSpeakerOutput);

  Future<void> startAudio() async {
    try {
      final audioContextRunning = await audio.startAllAudioElement();
      if (audioContextRunning) {
        _handleAudioPlaybackStarted();
      } else {
        _handleAudioPlaybackFailed();
      }
    } catch (err) {
      logger.warning('could not playback audio $err');
      _handleAudioPlaybackFailed();
    }
  }

  bool get canPlaybackAudio {
    return _audioEnabled;
  }

  void _handleAudioPlaybackStarted() {
    if (canPlaybackAudio) {
      return;
    }
    _audioEnabled = true;
    events.emit(const AudioPlaybackStatusChanged(isPlaying: true));
  }

  void _handleAudioPlaybackFailed() {
    if (!canPlaybackAudio) {
      return;
    }
    _audioEnabled = false;
    events.emit(const AudioPlaybackStatusChanged(isPlaying: false));
  }
}

extension RoomRPCMethods on Room {
  void _setupRpcListeners() {
    // listen for incoming v1 packet-based requests/acks/responses
    _engineListener
      ..on<EngineRPCRequestReceivedEvent>((event) async {
        final request = event.request;
        await _rpcServerManager.handleIncomingV1Request(
          event.identity,
          request.id,
          request.method,
          request.payload,
          request.responseTimeoutMs,
          request.version,
        );
      })
      ..on<EngineRPCAckReceivedEvent>((event) {
        _rpcClientManager.handleIncomingRpcAck(event.requestId);
      })
      ..on<EngineRPCResponseReceivedEvent>((event) {
        String? payload;
        RpcError? error;

        if (event.payload.isNotEmpty) {
          payload = event.response.payload;
        } else if (event.error != null) {
          error = RpcError.fromProto(event.error!);
        }
        _rpcClientManager.handleIncomingRpcResponse(event.requestId, payload, error);
      });

    // A backend with RPC answers requests itself.
    if (_backend != null && supportsFeature(RoomBackendFeature.rpc)) return;

    // Register v2 data-stream-based request/response handlers. These topics
    // are reserved by the SDK, so bypass the public registration guard.
    dataStreams.registerTextStreamHandler(kRpcRequestTopic, _rpcServerManager.handleIncomingV2RequestStream);
    dataStreams.registerTextStreamHandler(kRpcResponseTopic, _rpcClientManager.handleIncomingV2ResponseStream);
  }

  /// Register a handler for incoming RPC requests.
  /// @param method, the method name to listen for.
  /// When a request with this method name is received, the handler will be called.
  /// The handler should return a string payload to send back to the caller.
  /// If the handler returns null, an error will be sent back to the caller.
  void registerRpcMethod(String method, RpcRequestHandler handler) {
    requireFeature(RoomBackendFeature.rpc);
    _rpcServerManager.registerMethod(method, handler);
    _backend?.registerRpcMethod(method, handler);
  }

  /// Unregister a handler for incoming RPC requests.
  /// @param method, the method name to unregister.
  void unregisterRpcMethod(String method) {
    _rpcServerManager.unregisterMethod(method);
    if (supportsFeature(RoomBackendFeature.rpc)) _backend?.unregisterRpcMethod(method);
  }
}

extension RPCMethods on LocalParticipant {
  /// Initiate an RPC call to a remote participant.
  /// @param [params] - RPC call parameters.
  /// @returns A future that resolves with the response payload or rejects with [RpcError].
  /// @throws [RpcError] on failure. Details in `message`.
  Future<String> performRpc(PerformRpcParams params) {
    room.requireFeature(RoomBackendFeature.rpc);
    if (room._backend case final backend?) return backend.performRpc(params);
    return room._rpcClientManager.performRpc(params);
  }
}

const _reservedRpcTopicPrefix = 'lk.rpc';

extension DataStreamRoomMethods on Room {
  void _setupDataStreamListeners() {
    _engineListener.on<EngineDataStreamPacketEvent>((event) async {
      // Events are delivered asynchronously, so a packet the engine received before it closed can
      // get here after the cleanup that failed the open streams. A stream opened for it then
      // would have nothing left to finish or fail it.
      if (engine.isClosed) return;
      dataStreams.handleIncomingPacket(event.packet, event.encryptionType);
    });
  }

  void registerTextStreamHandler(String topic, TextStreamHandler callback) {
    _ensureNotReservedRpcTopic(topic);
    if (dataStreams.textStreamHandlers.containsKey(topic)) {
      throw DataStreamError(
        message: 'A text stream handler for topic "${topic}" has already been set.',
        reason: DataStreamErrorReason.HandlerAlreadyRegistered,
      );
    }
    if (!supportsFeature(RoomBackendFeature.dataStreams)) {
      logger.warning('Incoming data streams are not delivered yet on ${_backend?.name} ("$topic")');
    }
    dataStreams.registerTextStreamHandler(topic, callback);
  }

  void unregisterTextStreamHandler(String topic) {
    if (_isReservedRpcTopic(topic)) return;
    dataStreams.unregisterTextStreamHandler(topic);
  }

  void registerByteStreamHandler(String topic, ByteStreamHandler callback) {
    _ensureNotReservedRpcTopic(topic);
    if (dataStreams.byteStreamHandlers.containsKey(topic)) {
      throw DataStreamError(
        message: 'A byte stream handler for topic "${topic}" has already been set.',
        reason: DataStreamErrorReason.HandlerAlreadyRegistered,
      );
    }
    if (!supportsFeature(RoomBackendFeature.dataStreams)) {
      logger.warning('Incoming data streams are not delivered yet on ${_backend?.name} ("$topic")');
    }
    dataStreams.registerByteStreamHandler(topic, callback);
  }

  void unregisterByteStreamHandler(String topic) {
    if (_isReservedRpcTopic(topic)) return;
    dataStreams.unregisterByteStreamHandler(topic);
  }

  void _ensureNotReservedRpcTopic(String topic) {
    if (_isReservedRpcTopic(topic)) {
      throw DataStreamError(
        message: 'The stream topic prefix "$_reservedRpcTopicPrefix" is reserved for internal SDK use.',
        reason: DataStreamErrorReason.HandlerAlreadyRegistered,
      );
    }
  }

  bool _isReservedRpcTopic(String topic) => topic.startsWith(_reservedRpcTopicPrefix);

  @internal
  Future<void> validateParticipantHasNoActiveDataStreams(String participantIdentity) =>
      dataStreams.closeStreamsFrom(participantIdentity);
}

/// Applies what a [RoomBackend] reports through the same paths the Dart
/// engine's events take.
extension _RoomBackendEvents on Room {
  void _reportBackendE2EEState(Participant participant, TrackPublication publication) {
    final state = _backendE2EEStates[participant.identity];
    if (state == null) return;
    [participant.events, events].emit(
      TrackE2EEStateEvent(participant: participant, publication: publication, state: state),
    );
  }

  Future<void> _handleBackendEvent(RoomBackendEvent event) async {
    switch (event) {
      case ParticipantInfoChanged(:final info):
        // Late events for a session that already ended.
        if (_localParticipant == null) return;
        await _onParticipantUpdateEvent([info]);
      case ParticipantLeft(:final identity):
        _backendE2EEStates.remove(identity);
        if (await _participantUpdateLock.synchronized(
          () => _handleParticipantDisconnect(identity, whileReconnecting: true),
        )) {
          notifyListeners();
        }
      case RemoteTrackSubscribed():
        await _onBackendTrackSubscribed(event);
      case RemoteTrackUnsubscribed(:final participantIdentity, :final trackSid):
        final participant = _remoteParticipants.byIdentity[participantIdentity];
        final publication = participant?.getTrackPublicationBySid(trackSid);
        final track = publication?.track;
        if (participant == null || publication == null || track == null) return;
        [participant.events, events].emit(
          TrackUnsubscribedEvent(participant: participant, track: track, publication: publication),
        );
        await publication.updateTrack(null);
      case RemoteTrackSubscriptionAllowedChanged(:final participantIdentity, :final trackSid, :final allowed):
        final participant = _remoteParticipants.byIdentity[participantIdentity];
        final publication = participant?.getTrackPublicationBySid(trackSid);
        if (participant == null || publication == null) return;
        await publication.updateSubscriptionAllowed(allowed);
        emitWhenConnected(
          TrackSubscriptionPermissionChangedEvent(
            participant: participant,
            publication: publication,
            state: publication.subscriptionState,
          ),
        );
      case ActiveSpeakersChanged(:final speakers):
        final activeSids = {for (final speaker in speakers) speaker.sid};
        _onSignalSpeakersChangedEvent([
          for (final speaker in speakers) lk_models.SpeakerInfo(sid: speaker.sid, level: speaker.level, active: true),
          // The backend reports the full list, the Dart path expects changes.
          for (final previous in _activeSpeakers)
            if (!activeSids.contains(previous.sid)) lk_models.SpeakerInfo(sid: previous.sid, level: 0, active: false),
        ]);
      case RoomInfoChanged(:final info):
        _applyRoomUpdate(info);
      case DataPacketReceived(:final participantIdentity, :final payload, :final topic):
        final sender = participantIdentity.isEmpty ? null : _remoteParticipants.byIdentity[participantIdentity];
        final received = DataReceivedEvent(
          participant: sender,
          participantIdentity: participantIdentity,
          data: payload,
          topic: topic,
        );
        sender?.events.emit(received);
        events.emit(received);
      case LocalTrackRepublished(:final previousSid, :final info):
        await _localParticipant?.didRepublishViaBackend(previousSid, info);
      case EncryptionStateChanged(:final participantIdentity, :final state):
        _backendE2EEStates[participantIdentity] = state;
        final Participant? participant = participantIdentity == _localParticipant?.identity
            ? _localParticipant
            : _remoteParticipants.byIdentity[participantIdentity];
        if (participant == null) return;
        for (final publication in participant.trackPublications.values.toList()) {
          [participant.events, events].emit(
            TrackE2EEStateEvent(participant: participant, publication: publication, state: state),
          );
        }
      case SessionResuming():
        events.emit(const RoomResumingEvent());
      case SessionReconnecting():
        events.emit(const RoomReconnectingEvent());
      case SessionReconnected():
        events.emit(const RoomReconnectedEvent());
      case SessionEnded(:final reason):
        if (_disconnecting) return;
        // Nothing queued after the end belongs to a live session.
        _backendEvents.reset();
        // A disconnect() from a callback the cleanup runs has nothing left to
        // do and must not report a second disconnect.
        _disconnecting = true;
        try {
          await _cleanUp();
        } finally {
          _disconnecting = false;
        }
        events.emit(RoomDisconnectedEvent(reason: reason));
        notifyListeners();
    }
  }

  Future<void> _onBackendTrackSubscribed(RemoteTrackSubscribed event) async {
    final participant = _remoteParticipants.byIdentity[event.participantIdentity];
    if (participant == null) {
      logger.warning(
        '[RoomBackend] track ${event.trackSid} subscribed for unknown participant ${event.participantIdentity}',
      );
      return;
    }
    try {
      await participant.addSubscribedMediaTrack(
        event.track,
        event.stream,
        event.trackSid,
        audioOutputOptions: roomOptions.defaultAudioOutputOptions,
      );
    } on TrackSubscriptionExceptionEvent catch (exception) {
      events.emit(exception);
    }
  }
}
