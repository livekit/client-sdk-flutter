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
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:dart_webrtc/dart_webrtc.dart' show MediaStreamTrackWeb;
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:web/web.dart' as web;

import '../../../e2ee/key_provider.dart';
import '../../../exceptions.dart';
import '../../../logger.dart';
import '../../../options.dart';
import '../../../proto/livekit_models.pb.dart' as lk_models;
import '../../../proto/livekit_rtc.pb.dart' as lk_rtc;
import '../../../track/local/local.dart';
import '../../../types/other.dart';
import '../../../types/rpc.dart';
import '../room_backend.dart';
import '../room_backend_event.dart';
import 'convert.dart';
import 'js_data_streams.dart';
import 'js_event_bridge.dart';
import 'js_key_provider.dart';
import 'livekit_js.dart';

/// [RoomBackend] on top of livekit-client, the LiveKit JS SDK.
///
/// livekit-client owns the signal connection, peer connections, reconnects
/// and simulcast. Dart keeps owning capture, rendering, adaptive stream
/// decisions and the participant model, so the public API is unchanged.
/// Events reach [Room] through [JsEventBridge].
class JsRoomBackend implements RoomBackend {
  JsRoomBackend(this._sink);

  final RoomBackendSink _sink;

  JsRoom? _room;
  JsEventBridge? _events;

  /// The loaded module, once a connect has loaded it.
  JsLiveKitModule? _module;

  /// The app's RPC handlers. They outlive a room, each new room gets them.
  final Map<String, RpcRequestHandler> _rpcHandlers = {};

  @override
  late final JsDataStreams dataStreams = JsDataStreams(_requireRoom);

  /// The app's key provider and where it sends its keys, while a room with
  /// encryption exists.
  ({BaseKeyProvider provider, JsKeyProviderBackend keys})? _encryption;

  /// The state livekit-client reports.
  ConnectionState _state = ConnectionState.disconnected;

  /// Where this backend is in its own connect and disconnect calls.
  _Phase _phase = _Phase.idle;

  /// What this backend published, by sid. The track is kept beside its
  /// publication because livekit-client clears a publication's track when it
  /// unpublishes it.
  final Map<TrackSid, _LocalPublication> _localPublications = {};

  /// The sid a republished track had before to the sid it has now. Dart keeps
  /// using the old sid until it has handled LocalTrackRepublished.
  final Map<TrackSid, TrackSid> _republishedSids = {};

  /// The current sid of a track Dart knows as [trackSid].
  TrackSid _currentSid(TrackSid trackSid) {
    var sid = trackSid;
    for (var next = _republishedSids[sid]; next != null; next = _republishedSids[sid]) {
      sid = next;
    }
    return sid;
  }

  @override
  String get name => 'the livekit-client web backend';

  @override
  Set<RoomBackendFeature> get supportedFeatures => const {
    RoomBackendFeature.e2ee,
    RoomBackendFeature.rpc,
    RoomBackendFeature.dataStreams,
    RoomBackendFeature.trackSubscriptionPermissions,
  };

  @override
  ConnectionState get connectionState => _state;

  @override
  Future<void> prepareConnection(String url, String? token) async {
    final room = _room ?? (await LiveKitJs.load()).createRoom(jsRoomOptions(const RoomOptions()));
    await room.prepareConnection(url, token).toDart;
  }

  @override
  Future<RoomBackendJoin> connect(
    String url,
    String token, {
    required ConnectOptions connectOptions,
    required RoomOptions roomOptions,
  }) async {
    final module = await LiveKitJs.load();
    _disposeRoom();
    final options = jsRoomOptions(roomOptions);
    // ignore: deprecated_member_use_from_same_package
    final encryption = roomOptions.encryption ?? roomOptions.e2eeOptions;
    if (encryption != null) {
      if (!module.isE2EESupported()) {
        throw LiveKitE2EEException('E2EE is not supported by this browser');
      }
      final keys = JsKeyProviderBackend(
        module.createKeyProvider(JsKeyProviderBackend.optionsOf(encryption.keyProvider)),
      );
      final e2ee = JsE2EEOptions(keyProvider: keys.keyProvider, worker: LiveKitJs.createE2EEWorker());
      // The deprecated option leaves data unencrypted, as on the Dart engine.
      if (roomOptions.encryption != null) {
        options.encryption = e2ee;
      } else {
        options.e2ee = e2ee;
      }
      _encryption = (provider: encryption.keyProvider, keys: keys);
      await encryption.keyProvider.attachBackend(keys);
    }
    final room = module.createRoom(options);
    _room = room;
    _module = module;
    for (final MapEntry(key: method, value: handler) in _rpcHandlers.entries) {
      room.registerRpcMethod(method, _jsRpcHandler(module, method, handler));
    }
    dataStreams.attach(room);
    _events = JsEventBridge(
      room,
      _sink,
      onConnectionState: (state) => _state = state,
      reportsDisconnect: () => _phase == _Phase.connected,
      onLocalTrackPublished: _onLocalTrackPublished,
      encryption: encryption != null,
    );
    _state = ConnectionState.connecting;
    _phase = _Phase.connecting;
    try {
      await room.connect(url, token, jsConnectOptions(connectOptions)).toDart;
    } catch (error) {
      _state = ConnectionState.disconnected;
      _phase = _Phase.idle;
      _disposeRoom();
      throw toConnectException(error, module);
    }
    // Encryption starts on, as on the Dart engine. Nothing is published yet,
    // so this republishes nothing.
    if (encryption != null) await room.setE2EEEnabled(true).toDart;
    _state = ConnectionState.connected;
    _phase = _Phase.connected;
    return RoomBackendJoin(
      room: roomInfoOf(room),
      localParticipant: participantInfoOf(room.localParticipant),
      otherParticipants: [for (final participant in room.remoteParticipants.values) participantInfoOf(participant)],
      serverVersion: room.serverInfo?.version,
      serverRegion: room.serverInfo?.region,
    );
  }

  @override
  Future<String> getSid() async {
    final room = _room;
    if (room == null) return '';
    return (await room.getSid().toDart).toDart;
  }

  @override
  Future<void> simulateScenario(String scenario) => _requireRoom().simulateScenario(scenario).toDart;

  @override
  Future<void> disconnect() async {
    final room = _room;
    if (room == null) return;
    _phase = _Phase.leaving;
    try {
      await room.disconnect(false).toDart;
    } finally {
      _state = ConnectionState.disconnected;
      _phase = _Phase.idle;
      _disposeRoom();
    }
  }

  @override
  Future<void> dispose() async {
    if (_state != ConnectionState.disconnected) {
      await disconnect();
    }
    _disposeRoom();
  }

  void _disposeRoom() {
    _events?.close();
    _events = null;
    if (_encryption case (:final provider, :final keys)?) provider.detachBackend(keys);
    _encryption = null;
    if (_room case final room?) {
      dataStreams.detach(room);
      // Releases the extensions, the E2EE worker among them.
      unawaited(
        room.dispose().toDart.catchError((Object error) {
          logger.warning('[JsRoomBackend] room dispose() did throw $error');
          return null;
        }),
      );
    }
    _room = null;
    _localPublications.clear();
    _republishedSids.clear();
  }

  @override
  Future<void> setE2EEEnabled(bool enabled) => _requireRoom().setE2EEEnabled(enabled).toDart;

  // RPC

  @override
  void registerRpcMethod(String method, RpcRequestHandler handler) {
    if (_rpcHandlers.containsKey(method)) {
      throw Exception('Method $method already registered');
    }
    _rpcHandlers[method] = handler;
    if ((_room, _module) case (final room?, final module?)) {
      room.registerRpcMethod(method, _jsRpcHandler(module, method, handler));
    }
  }

  @override
  void unregisterRpcMethod(String method) {
    if (_rpcHandlers.remove(method) != null) _room?.unregisterRpcMethod(method);
  }

  @override
  Future<String> performRpc(PerformRpcParams params) async {
    final room = _requireRoom();
    final module = _module!;
    final JSString response;
    try {
      response = await room.localParticipant
          .performRpc(
            JsPerformRpcParams(
              destinationIdentity: params.destinationIdentity,
              method: params.method,
              payload: params.payload,
              responseTimeout: params.responseTimeoutMs.inMilliseconds,
            ),
          )
          .toDart;
    } catch (error) {
      throw toRpcError(error, module);
    }
    return response.toDart;
  }

  /// [handler] as a livekit-client RPC handler. An error the handler throws
  /// reaches the caller as the module's RpcError, livekit-client sends
  /// anything else as an application error without its message.
  static JSFunction _jsRpcHandler(JsLiveKitModule module, String method, RpcRequestHandler handler) =>
      ((JsRpcInvocationData data) => JSPromise<JSString>(
        ((JSFunction resolve, JSFunction reject) {
          Future<void> run() async {
            try {
              final response = await handler(
                RpcInvocationData(
                  requestId: data.requestId,
                  callerIdentity: data.callerIdentity,
                  payload: data.payload,
                  responseTimeoutMs: data.responseTimeout,
                ),
              );
              resolve.callAsFunction(null, response.toJS);
            } catch (error) {
              // As the Dart engine answers.
              final rpcError = switch (error) {
                final RpcError rpcError => rpcError,
                _ => RpcError(code: RpcError.applicationError, message: error.toString()),
              };
              if (error is! RpcError) {
                logger.warning(
                  'Uncaught error returned by RPC handler for $method. '
                  'Returning RpcError.applicationError instead. $error',
                );
              }
              reject.callAsFunction(null, module.createRpcError(rpcError.code, rpcError.message, rpcError.data));
            }
          }

          unawaited(run());
        }).toJS,
      )).toJS;

  // Local participant

  @override
  Future<lk_models.TrackInfo> publishTrack(
    LocalTrack track, {
    required String name,
    AudioPublishOptions? audioOptions,
    VideoPublishOptions? videoOptions,
  }) async {
    final room = _requireRoom();
    final options = jsTrackPublishOptions(
      name: name,
      source: track.source,
      audio: audioOptions,
      video: videoOptions,
    );
    final publication = await room.localParticipant.publishTrack(_browserTrack(track.mediaStreamTrack), options).toDart;
    final info = trackInfoOf(publication);
    // A disconnect while publishing replaced or dropped the room.
    if (!identical(_room, room)) return info;
    if (publication.track case final jsTrack?) {
      _localPublications[TrackSid(info.sid)] = (publication: publication, track: jsTrack);
    }
    return info;
  }

  @override
  Future<void> replaceTrack(TrackSid trackSid, rtc.MediaStreamTrack track) async {
    final jsTrack = _localPublications[_currentSid(trackSid)]?.track;
    if (jsTrack == null) return;
    await jsTrack.replaceTrack(_browserTrack(track), true).toDart;
  }

  @override
  Future<void> unpublishTrack(TrackSid trackSid) async {
    final jsTrack = _localPublications.remove(_currentSid(trackSid))?.track;
    final room = _room;
    if (jsTrack == null || room == null) return;
    // Dart owns capture and decides whether the track stops.
    await room.localParticipant.unpublishTrack(jsTrack, false).toDart;
  }

  @override
  Future<void> setTrackMuted(TrackSid trackSid, bool muted) async {
    final publication = _localPublications[_currentSid(trackSid)]?.publication;
    if (publication == null) return;
    await (muted ? publication.mute() : publication.unmute()).toDart;
  }

  @override
  Future<void> publishData(
    List<int> data, {
    required bool reliable,
    List<String>? destinationIdentities,
    String? topic,
  }) async {
    final options = jsDataPublishOptions(
      reliable: reliable,
      destinationIdentities: destinationIdentities,
      topic: topic,
    );
    await _requireRoom().localParticipant.publishData(Uint8List.fromList(data).toJS, options).toDart;
  }

  @override
  Future<void> setMetadata(String metadata) => _requireRoom().localParticipant.setMetadata(metadata).toDart;

  @override
  Future<void> setName(String name) => _requireRoom().localParticipant.setName(name).toDart;

  @override
  Future<void> setAttributes(Map<String, String> attributes) =>
      _requireRoom().localParticipant.setAttributes(attributes.jsify() as JSObject).toDart;

  @override
  void setTrackSubscriptionPermissions({
    required bool allParticipantsAllowed,
    required List<ParticipantTrackPermission> trackPermissions,
  }) {
    final permissions = [
      for (final permission in trackPermissions)
        JsParticipantTrackPermission(
          participantIdentity: permission.participantIdentity,
          allowAll: permission.allTracksAllowed,
        )..allowedTrackSids = [...?permission.allowedTrackSids?.map((sid) => sid.toJS)].toJS,
    ];
    _requireRoom().localParticipant.setTrackSubscriptionPermissions(allParticipantsAllowed, permissions.toJS);
  }

  /// livekit-client republishes every local track after a full reconnect: it
  /// unpublishes the same track object and publishes it again, under a new
  /// sid. A publish of a track this backend already knows under another sid is
  /// that, and the publication is moved to the new sid. A publish started by
  /// [publishTrack] is not known yet and is left to it.
  void _onLocalTrackPublished(JsLocalTrackPublication publication) {
    final jsTrack = publication.track;
    final sid = TrackSid(publication.trackSid);
    if (jsTrack == null || _localPublications.containsKey(sid)) return;
    final previousSid = _localPublications.entries
        .firstWhereOrNull((entry) => entry.value.track.strictEquals(jsTrack).toDart)
        ?.key;
    if (previousSid == null) return;
    _localPublications
      ..remove(previousSid)
      ..[sid] = (publication: publication, track: jsTrack);
    _republishedSids[previousSid] = sid;
    _events?.emitLater(
      'republished track',
      () => LocalTrackRepublished(previousSid: previousSid, info: trackInfoOf(publication)),
    );
  }

  // Remote participants

  @override
  void setSubscribed(ParticipantIdentity participantIdentity, TrackSid trackSid, bool subscribed) {
    _remotePublication(participantIdentity, trackSid)?.setSubscribed(subscribed);
  }

  @override
  void updateTrackSettings(ParticipantIdentity participantIdentity, lk_rtc.UpdateTrackSettings settings) {
    for (final trackSid in settings.trackSids) {
      final publication = _remotePublication(participantIdentity, TrackSid(trackSid));
      if (publication == null) continue;
      // livekit-client runs with its own adaptive stream off, so these
      // requests are what the server gets.
      publication.setEnabled(!settings.disabled);
      if (settings.hasWidth() && settings.hasHeight()) {
        publication.setVideoDimensions(JsVideoDimensions(width: settings.width, height: settings.height));
      } else if (settings.hasQuality()) {
        publication.setVideoQuality(settings.quality.value);
      }
      if (settings.hasFps() && settings.fps > 0) {
        publication.setVideoFPS(settings.fps);
      }
    }
  }

  JsRemoteTrackPublication? _remotePublication(ParticipantIdentity participantIdentity, TrackSid trackSid) =>
      _room?.getParticipantByIdentity(participantIdentity)?.trackPublications.get(trackSid.toJS);

  JsRoom _requireRoom() {
    final room = _room;
    if (room == null || _state == ConnectionState.disconnected) {
      throw UnexpectedConnectionState('Room is not connected');
    }
    return room;
  }
}

enum _Phase { idle, connecting, connected, leaving }

typedef _LocalPublication = ({JsLocalTrackPublication publication, JsLocalTrack track});

/// The browser track behind [track]. Only tracks captured in the browser can
/// be published on web.
web.MediaStreamTrack _browserTrack(rtc.MediaStreamTrack track) => switch (track) {
  final MediaStreamTrackWeb browserTrack => browserTrack.jsTrack,
  _ => throw UnsupportedError('Only browser media tracks can be published on web'),
};
