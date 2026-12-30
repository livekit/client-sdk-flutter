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
//
// Modified 2026-12-26 (itswork-app): Retire E2EEManager
// via idempotent dispose() on Room.dispose(), Room.disconnect(), non-failover
// EngineDisconnectedEvent, and failed/cancelled Room.connect() paths.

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
  ConnectionState get connectionState => engine.connectionState;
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
  E2EEManager? _ownedE2eeManager;

  // SDK-owned managers are recreated on rejoin; keep the app's explicit mode
  // without retaining the retired native cryptors. Caller-owned managers
  // continue to manage their own mode.
  bool _ownedE2eeEnabled = true;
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
  int _connectGeneration = 0;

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
    //
    dataStreams = createDataStreams(this);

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

    _setupRpcListeners();

    _setupDataStreamListeners();

    preConnectAudioBuffer = PreConnectAudioBuffer(this);

    onDispose(_disposeE2eeManager);
    onDispose(() async {
      // complete pending getSid() waiters so they don't hang on teardown
      for (final completer in _pendingSidCompleters) {
        if (!completer.isCompleted) {
          completer.complete('');
        }
      }
      _pendingSidCompleters.clear();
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
      // dispose the engine
      await this.engine.dispose();
    });
  }

  Future<void> _disposeE2eeManager({E2EEManager? expected}) async {
    final manager = _ownedE2eeManager;
    if (manager == null || (expected != null && !identical(expected, manager))) return;
    _ownedE2eeManager = null;
    if (identical(_e2eeManager, manager)) _e2eeManager = null;
    if (identical(engine.e2eeManager, manager)) engine.setE2eeManager(null);
    await manager.dispose();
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
    if (engine.connectionState != ConnectionState.disconnected) {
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
    if (isDisposed) {
      throw LiveKitE2EEException('Room has been disposed');
    }

    var didConnect = false;
    var didStartAudio = false;
    E2EEManager? createdE2eeManager;
    E2EEManager? expectedOwnedManager = _ownedE2eeManager;
    final generation = ++_connectGeneration;
    final recordingOwner = preConnectAudioBuffer.recordingOwner;
    preConnectAudioBuffer.expectPublication(recordingOwner);
    _connectInProgress = true;

    // Capture the manager for this attempt, not the mutable Room reference.
    // A disconnect can clear it while audio setup or region lookup awaits.
    // A cancelled encrypted join must not reopen the engine without E2EE
    // or borrow the manager from a new connection on the same Room.
    bool isE2eeAttemptCurrent() {
      final expected = expectedOwnedManager;
      return !isDisposed &&
          (expected == null ||
              (!_disconnecting &&
                  generation == _connectGeneration &&
                  !expected.isDisposed &&
                  identical(_ownedE2eeManager, expected) &&
                  identical(engine.e2eeManager, expected)));
    }

    void ensureE2eeAttemptCurrent() {
      if (!isE2eeAttemptCurrent()) {
        throw LiveKitE2EEException('Room E2EE setup was cancelled during connect');
      }
    }

    try {
      // ignore: deprecated_member_use_from_same_package
      if ((effectiveRoomOptions.encryption != null || effectiveRoomOptions.e2eeOptions != null) &&
          engine.e2eeManager == null) {
        if (!lkPlatformSupportsE2EE()) {
          throw LiveKitE2EEException('E2EE is not supported on this platform');
        }
        // ignore: deprecated_member_use_from_same_package
        final e2eeOptions = effectiveRoomOptions.encryption ?? effectiveRoomOptions.e2eeOptions;
        final manager = E2EEManager(
          e2eeOptions!.keyProvider,
          dcEncryptionEnabled: effectiveRoomOptions.encryption != null,
        );
        _e2eeManager = manager;
        _ownedE2eeManager = manager;
        engine.setE2eeManager(manager);
        createdE2eeManager = manager;
        expectedOwnedManager = manager;
        if (!_ownedE2eeEnabled) {
          await manager.setEnabled(false);
          ensureE2eeAttemptCurrent();
        }
        await manager.setup(this);
        ensureE2eeAttemptCurrent();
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
      didStartAudio = true;

      ensureE2eeAttemptCurrent();

      try {
        await engine.connect(
          _regionUrl ?? url,
          token,
          connectOptions: connectOptions,
          roomOptions: effectiveRoomOptions,
          fastConnectOptions: fastConnectOptions,
          regionUrlProvider: _regionUrlProvider,
        );
        ensureE2eeAttemptCurrent();
        didConnect = true;
      } catch (e) {
        // Keep the original connect failure for callers, but never retry a
        // cancelled encrypted attempt.
        if (!isE2eeAttemptCurrent()) rethrow;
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
            ensureE2eeAttemptCurrent();
            if (nextUrl != null) {
              logger.fine(
                'Initial connection failed with ConnectionError: $e. Retrying with another region: ${nextUrl}',
              );
              await engine.connect(
                nextUrl,
                token,
                connectOptions: connectOptions,
                roomOptions: effectiveRoomOptions,
                fastConnectOptions: fastConnectOptions,
                regionUrlProvider: _regionUrlProvider,
              );
              ensureE2eeAttemptCurrent();
              didConnect = true;
            } else {
              rethrow;
            }
          } catch (error) {
            // The cleanup for the failed attempt left the pre-connect audio
            // buffer recording for a retry, and no retry connected. Stop it
            // with the error, the way withPreConnectAudio ends a failed
            // operation, so the native recorder is stopped as well.
            if (generation == _connectGeneration) {
              await preConnectAudioBuffer.resetRecordingIfCurrent(recordingOwner, withError: error);
            }
            rethrow;
          }
        } else {
          rethrow;
        }
      }
    } catch (error) {
      if (recordingOwner != null && generation == _connectGeneration) {
        await preConnectAudioBuffer.resetRecordingIfCurrent(recordingOwner, withError: error);
      }
      rethrow;
    } finally {
      // An older cancelled attempt may finish after a fresh connect starts.
      // It must not clear the new attempt's flag or stop its audio session.
      if (generation == _connectGeneration) {
        _connectInProgress = false;
        if (!didConnect && didStartAudio) {
          await NativeAudioManagement.stop();
        }
      }
      if (!didConnect && createdE2eeManager != null) {
        await _disposeE2eeManager(expected: createdE2eeManager);
      } else if (isDisposed) {
        await _disposeE2eeManager();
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
      final generation = _connectGeneration;
      final publisher = engine.publisher;
      bool joinIsCurrent() =>
          !isDisposed &&
          !_disconnecting &&
          !engine.isClosed &&
          generation == _connectGeneration &&
          identical(engine.publisher, publisher);
      if (!joinIsCurrent()) return;
      _applyRoomUpdate(event.response.room);
      _serverVersion = event.response.serverVersion;
      _serverRegion = event.response.serverRegion;

      logger.fine(
        '[Engine] Received JoinResponse, '
        'serverVersion: ${event.response.serverVersion}',
      );

      if (_localParticipant == null) {
        final participant = await LocalParticipant.createFromInfo(
          room: this,
          info: event.response.participant,
        );
        if (!joinIsCurrent() || _localParticipant != null) {
          await participant.dispose();
          if (!joinIsCurrent()) return;
        } else {
          _localParticipant = participant;
        }
      }
      final joinedLocalParticipant = _localParticipant!;
      bool participantIsCurrent() =>
          joinIsCurrent() && identical(_localParticipant, joinedLocalParticipant) && !joinedLocalParticipant.isDisposed;
      if (!participantIsCurrent()) return;

      if (engine.isFullReconnectInProgress) {
        await joinedLocalParticipant.updateFromInfo(event.response.participant);
      }
      if (!participantIsCurrent()) return;

      // A pre-connect microphone can outlive the buffering deadline while
      // publication waits for signaling. Capture this decision before await
      // so fast-connect cannot open a duplicate microphone after handoff.
      final usedPreConnectAudio = preConnectAudioBuffer.isRecording || preConnectAudioBuffer.hasTrackForPublication;
      if (preConnectAudioBuffer.hasTrackForPublication) {
        logger.info('Publishing preconnect audio track');
        try {
          await preConnectAudioBuffer.publishTo(
            joinedLocalParticipant,
            roomOptions.defaultAudioPublishOptions.copyWith(preConnect: true),
          );
        } on PreConnectPublicationCancelled {
          if (!participantIsCurrent()) return;
          logger.fine('Pre-connect recording was cancelled while the room remained connected');
        }
        if (!participantIsCurrent()) return;
      }

      if (connectOptions.protocolVersion.index >= ProtocolVersion.v8.index &&
          engine.fastConnectOptions != null &&
          !engine.isFullReconnectInProgress) {
        final options = engine.fastConnectOptions!;

        final audio = options.microphone;
        final bool audioEnabled = audio.enabled == true || audio.track != null;

        // Only enable microphone if preconnect buffer is not active
        if (audioEnabled && !usedPreConnectAudio) {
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

        if (!participantIsCurrent()) return;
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

        if (!participantIsCurrent()) return;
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

      if (!participantIsCurrent()) return;
      final joinedParticipants = await _participantUpdateLock.synchronized(() async {
        final participants = <RemoteParticipant>[];
        for (final info in event.response.otherParticipants) {
          if (!participantIsCurrent()) break;
          logger.fine(
            'Creating RemoteParticipant: sid = ${info.sid}(identity:${info.identity}) '
            'tracks:${info.tracks.map((e) => e.sid)}',
          );
          participants.add((await _getOrCreateRemoteParticipant(info)).participant);
        }
        return participants;
      });
      for (final participant in joinedParticipants) {
        if (!participantIsCurrent()) return;
        await _flushPendingTracks(participant: participant);
      }

      if (!participantIsCurrent()) return;
      if (e2eeManager != null && event.response.sifTrailer.isNotEmpty) {
        await e2eeManager!.keyProvider.setSifTrailer(Uint8List.fromList(event.response.sifTrailer));
      }

      if (!participantIsCurrent()) return;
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
        if (!_connectInProgress || event.reason == DisconnectReason.clientInitiated) {
          await _disposeE2eeManager();
        }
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
    if (engine.isClosed && !engine.isPendingReconnect && engine.connectionState == ConnectionState.disconnected) {
      logger.warning('Engine is already closed');
      // A pre-connect wrapper can request microphone access before another
      // engine connection exists. Cancel it even when the engine is closed.
      if (preConnectAudioBuffer.isRecording || preConnectAudioBuffer.recordingOwner != null) {
        await preConnectAudioBuffer.reset();
      }
      await _disposeE2eeManager();
      return;
    }
    _disconnecting = true;
    preConnectAudioBuffer.invalidateForTeardown();
    try {
      await engine.disconnect();
      await _cleanUp();
      await _disposeE2eeManager();
    } finally {
      _disconnecting = false;
    }
    // Reported only once the room is torn down, so a listener that connects
    // again on this event cannot have its new session cleared by the teardown.
    events.emit(RoomDisconnectedEvent(reason: DisconnectReason.clientInitiated));
    notifyListeners();
  }

  Future<void> setE2EEEnabled(bool enabled) async {
    final manager = _e2eeManager;
    if (manager != null) {
      if (identical(manager, _ownedE2eeManager)) {
        _ownedE2eeEnabled = enabled;
      }
      await manager.setEnabled(enabled);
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

  Future<bool> _handleParticipantDisconnect(String identity) async {
    final participant = _remoteParticipants.removeByIdentity(identity);
    if (participant == null) return false;

    _rpcClientManager.onParticipantDisconnected(identity);

    await validateParticipantHasNoActiveDataStreams(identity);

    await participant.removeAllPublishedTracks(notify: true);

    emitWhenConnected(ParticipantDisconnectedEvent(participant: participant));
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

    // Keep an unpublished recording across a regional retry, but never reuse
    // a track the participant has already taken ownership of and will dispose.
    final preserveRecording = preservePreConnectAudio && !preConnectAudioBuffer.hasPublishedTrack;
    if (!preserveRecording) preConnectAudioBuffer.invalidateForTeardown();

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

    if (!preserveRecording) {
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
    if (engine.connectionState == ConnectionState.disconnected) {
      return '';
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
    _rpcServerManager.registerMethod(method, handler);
  }

  /// Unregister a handler for incoming RPC requests.
  /// @param method, the method name to unregister.
  void unregisterRpcMethod(String method) {
    _rpcServerManager.unregisterMethod(method);
  }
}

extension RPCMethods on LocalParticipant {
  /// Initiate an RPC call to a remote participant.
  /// @param [params] - RPC call parameters.
  /// @returns A future that resolves with the response payload or rejects with [RpcError].
  /// @throws [RpcError] on failure. Details in `message`.
  Future<String> performRpc(PerformRpcParams params) {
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
