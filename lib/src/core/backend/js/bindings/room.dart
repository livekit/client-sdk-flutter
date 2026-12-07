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

import 'dart:js_interop';
import 'dart:typed_data';

import '../../../../logger.dart';
import 'errors.dart';
import 'js_map.dart';
import 'options.dart';
import 'participant.dart';
import 'proto.dart';
import 'track.dart';

extension type JsServerInfo._(JSObject _) implements JSObject {
  external String? get version;
  external String? get region;
}

extension type JsRoom._(JSObject _) implements JSObject {
  external JSPromise<JSAny?> prepareConnection(String url, [String? token]);
  external JSPromise<JSAny?> connect(String url, String token, [JsRoomConnectOptions? options]);
  external JSPromise<JSAny?> disconnect([bool? stopTracks]);
  external JsLocalParticipant get localParticipant;

  /// Identity to participant.
  external JsMap<JSString, JsRemoteParticipant> get remoteParticipants;
  external JsServerInfo? get serverInfo;
  external String get name;
  external String? get metadata;
  external bool get isRecording;
  external JsRemoteParticipant? getParticipantByIdentity(String identity);
  external JSPromise<JSString> getSid();
  external JSPromise<JSAny?> simulateScenario(String scenario);
  external JSPromise<JSAny?> setE2EEEnabled(bool enabled);

  /// Throws if [method] already has a handler. [handler] takes a
  /// JsRpcInvocationData and returns a promise of the response.
  external void registerRpcMethod(String method, JSFunction handler);
  external void unregisterRpcMethod(String method);

  /// Throw if [topic] already has a handler. [handler] takes a
  /// JsStreamReader and a JsStreamSender.
  external void registerTextStreamHandler(String topic, JSFunction handler);
  external void unregisterTextStreamHandler(String topic);
  external void registerByteStreamHandler(String topic, JSFunction handler);
  external void unregisterByteStreamHandler(String topic);

  /// Disconnects if needed and releases what the room's extensions hold, the
  /// E2EE worker among them.
  external JSPromise<JSAny?> dispose();

  /// The server's Room. livekit-client keeps it in a private field.
  @JS('roomInfo')
  external JsProtoMessage? get privateRoomInfo;

  external void on(String event, JSFunction listener);
  external void removeAllListeners();
}

/// Room events that pass the participant whose info changed as their second
/// argument. The names are livekit-client's RoomEvent values.
enum JsParticipantInfoEvent {
  trackPublished,
  trackUnpublished,
  trackMuted,
  trackUnmuted,
  participantMetadataChanged,
  participantNameChanged,
  participantAttributesChanged,
  participantPermissionsChanged,
}

/// Typed subscriptions to the room events the backend uses.
///
/// Each listener declares the arguments livekit-client 2.26.2 passes to its
/// event, never more: dart2js throws when a JS caller passes fewer arguments
/// than the Dart function declares. Each listener is also guarded, a throw
/// would land in livekit-client's emit and break the code that emitted, for
/// example its signal message handler.
extension JsRoomEvents on JsRoom {
  void onConnectionStateChanged(void Function(String state) listener) => on(
    'connectionStateChanged',
    ((JSString state) => _guard('connectionStateChanged', () => listener(state.toDart))).toJS,
  );

  void onSignalReconnecting(void Function() listener) =>
      on('signalReconnecting', (() => _guard('signalReconnecting', listener)).toJS);

  void onReconnecting(void Function() listener) => on('reconnecting', (() => _guard('reconnecting', listener)).toJS);

  void onReconnected(void Function() listener) => on('reconnected', (() => _guard('reconnected', listener)).toJS);

  /// [reason] is a protocol DisconnectReason value, null when livekit-client
  /// gives none.
  void onDisconnected(void Function(int? reason) listener) => on(
    'disconnected',
    ((JSAny? reason) => _guard(
      'disconnected',
      () => listener(reason.isA<JSNumber>() ? (reason as JSNumber).toDartInt : null),
    )).toJS,
  );

  void onParticipantConnected(void Function(JsRemoteParticipant participant) listener) => on(
    'participantConnected',
    ((JsRemoteParticipant participant) => _guard('participantConnected', () => listener(participant))).toJS,
  );

  void onParticipantActive(void Function(JsParticipant participant) listener) => on(
    'participantActive',
    ((JsParticipant participant) => _guard('participantActive', () => listener(participant))).toJS,
  );

  void onParticipantDisconnected(void Function(JsRemoteParticipant participant) listener) => on(
    'participantDisconnected',
    ((JsRemoteParticipant participant) => _guard('participantDisconnected', () => listener(participant))).toJS,
  );

  void onParticipantInfoEvent(JsParticipantInfoEvent event, void Function(JsParticipant participant) listener) => on(
    event.name,
    ((JSAny? first, JsParticipant participant) => _guard(event.name, () => listener(participant))).toJS,
  );

  void onTrackSubscribed(
    void Function(JsTrack track, JsRemoteTrackPublication publication, JsRemoteParticipant participant) listener,
  ) => on(
    'trackSubscribed',
    ((JsTrack track, JsRemoteTrackPublication publication, JsRemoteParticipant participant) => _guard(
      'trackSubscribed',
      () => listener(track, publication, participant),
    )).toJS,
  );

  void onTrackUnsubscribed(
    void Function(JsTrack track, JsRemoteTrackPublication publication, JsRemoteParticipant participant) listener,
  ) => on(
    'trackUnsubscribed',
    ((JsTrack track, JsRemoteTrackPublication publication, JsRemoteParticipant participant) => _guard(
      'trackUnsubscribed',
      () => listener(track, publication, participant),
    )).toJS,
  );

  /// [status] is 'allowed' or 'not_allowed'.
  void onTrackSubscriptionPermissionChanged(
    void Function(JsRemoteTrackPublication publication, String status, JsRemoteParticipant participant) listener,
  ) => on(
    'trackSubscriptionPermissionChanged',
    ((JsRemoteTrackPublication publication, String status, JsRemoteParticipant participant) => _guard(
      'trackSubscriptionPermissionChanged',
      () => listener(publication, status, participant),
    )).toJS,
  );

  void onLocalTrackPublished(void Function(JsLocalTrackPublication publication) listener) => on(
    'localTrackPublished',
    ((JsLocalTrackPublication publication) => _guard('localTrackPublished', () => listener(publication))).toJS,
  );

  void onActiveSpeakersChanged(void Function(List<JsParticipant> speakers) listener) => on(
    'activeSpeakersChanged',
    ((JSArray<JsParticipant> speakers) => _guard('activeSpeakersChanged', () => listener(speakers.toDart))).toJS,
  );

  void onRoomMetadataChanged(void Function() listener) =>
      on('roomMetadataChanged', ((JSAny? metadata) => _guard('roomMetadataChanged', listener)).toJS);

  void onRecordingStatusChanged(void Function() listener) =>
      on('recordingStatusChanged', ((JSAny? recording) => _guard('recordingStatusChanged', listener)).toJS);

  void onParticipantEncryptionStatusChanged(void Function(bool enabled, JsParticipant participant) listener) => on(
    'participantEncryptionStatusChanged',
    ((JSBoolean enabled, JsParticipant participant) => _guard(
      'participantEncryptionStatusChanged',
      () => listener(enabled.toDart, participant),
    )).toJS,
  );

  /// Only for a room with encryption. livekit-client also emits this event
  /// with the error alone, for an encrypted track in a room without
  /// encryption, and that call would throw in dart2js.
  void onEncryptionError(void Function(String message, JsParticipant? participant) listener) => on(
    'encryptionError',
    ((JsError error, JsParticipant? participant) => _guard(
      'encryptionError',
      () => listener(error.message ?? '', participant),
    )).toJS,
  );

  /// [participant] is null for data the server sent.
  void onDataReceived(void Function(Uint8List payload, JsRemoteParticipant? participant, String? topic) listener) => on(
    'dataReceived',
    ((JSUint8Array payload, JsRemoteParticipant? participant, JSAny? kind, JSString? topic) => _guard(
      'dataReceived',
      () => listener(payload.toDart, participant, topic?.toDart),
    )).toJS,
  );
}

void _guard(String event, void Function() body) {
  try {
    body();
  } catch (error, stackTrace) {
    logger.warning('[JsRoomBackend] $event listener failed: $error', error, stackTrace);
  }
}
