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

// Conversions between the SDK's Dart types and livekit-client's.

import 'dart:js_interop';

import '../../../exceptions.dart';
import '../../../extensions.dart';
import '../../../options.dart';
import '../../../proto/livekit_models.pb.dart' as lk_models;
import '../../../types/other.dart';
import '../../../types/rpc.dart';
import '../../../types/video_encoding.dart';
import 'livekit_js.dart';

lk_models.ParticipantInfo participantInfoOf(JsParticipant participant) {
  final info = participant.protectedParticipantInfo;
  if (info == null) {
    throw StateError(
      'livekit-client participant ${participant.identity} has no participantInfo, '
      'this livekit-client version is not supported',
    );
  }
  return lk_models.ParticipantInfo.fromBuffer(info.bytes);
}

lk_models.TrackInfo trackInfoOf(JsTrackPublication publication) {
  final info = publication.trackInfo;
  if (info == null) {
    throw StateError('livekit-client publication ${publication.trackSid} has no trackInfo');
  }
  return lk_models.TrackInfo.fromBuffer(info.bytes);
}

lk_models.Room roomInfoOf(JsRoom room) {
  if (room.privateRoomInfo case final info?) {
    return lk_models.Room.fromBuffer(info.bytes);
  }
  return lk_models.Room(name: room.name, metadata: room.metadata, activeRecording: room.isRecording);
}

ConnectionState connectionStateOf(String state) => switch (state) {
  'connected' => ConnectionState.connected,
  'connecting' => ConnectionState.connecting,
  'reconnecting' || 'signalReconnecting' => ConnectionState.reconnecting,
  _ => ConnectionState.disconnected,
};

DisconnectReason disconnectReasonOf(int? reason) =>
    lk_models.DisconnectReason.valueOf(reason ?? 0)?.toSDKType() ?? DisconnectReason.unknown;

String jsTrackSource(TrackSource source) => switch (source) {
  TrackSource.camera => 'camera',
  TrackSource.microphone => 'microphone',
  TrackSource.screenShareVideo => 'screen_share',
  TrackSource.screenShareAudio => 'screen_share_audio',
  TrackSource.unknown => 'unknown',
};

JsRoomOptions jsRoomOptions(RoomOptions options) => JsRoomOptions(
  // Dart decides what each video view needs and forwards it through
  // updateTrackSettings, so the JS side must not apply its own.
  adaptiveStream: false,
  dynacast: options.dynacast,
  // Dart owns capture, unpublishing never stops a track on the JS side.
  stopLocalTrackOnUnpublish: false,
);

JsRoomConnectOptions jsConnectOptions(ConnectOptions options) =>
    JsRoomConnectOptions(autoSubscribe: options.autoSubscribe);

JsTrackPublishOptions jsTrackPublishOptions({
  required String name,
  required TrackSource source,
  AudioPublishOptions? audio,
  VideoPublishOptions? video,
}) {
  final options = JsTrackPublishOptions(name: name, source: jsTrackSource(source));
  if (audio != null) {
    options.dtx = audio.dtx;
    if (audio.red case final red?) options.red = red;
    if (audio.encoding case final encoding?) options.audioPreset = JsAudioPreset(maxBitrate: encoding.maxBitrate);
    if (audio.stream case final stream?) options.stream = stream;
    if (audio.preConnect) options.preConnectBuffer = true;
  }
  if (video != null) {
    options
      ..videoCodec = video.videoCodec
      ..simulcast = video.simulcast;
    // livekit-client reads screenShareEncoding for screen shares and
    // videoEncoding for everything else.
    if (video.videoEncoding case final encoding?) options.videoEncoding = _jsVideoEncoding(encoding);
    if (video.screenShareEncoding case final encoding?) options.screenShareEncoding = _jsVideoEncoding(encoding);
    if (video.scalabilityMode case final mode?) options.scalabilityMode = mode;
    if (!video.backupVideoCodec.enabled) options.backupCodec = false;
    if (video.stream case final stream?) options.stream = stream;
  }
  return options;
}

JsVideoEncoding _jsVideoEncoding(VideoEncoding encoding) =>
    JsVideoEncoding(maxBitrate: encoding.maxBitrate, maxFramerate: encoding.maxFramerate);

JsDataPublishOptions jsDataPublishOptions({
  required bool reliable,
  List<String>? destinationIdentities,
  String? topic,
}) {
  final options = JsDataPublishOptions(reliable: reliable);
  if (destinationIdentities != null) {
    options.destinationIdentities = [for (final identity in destinationIdentities) identity.toJS].toJS;
  }
  if (topic != null) options.topic = topic;
  return options;
}

/// livekit-client rejects a failed connect with a ConnectionError. Anything
/// else falls back to its string form.
ConnectException toConnectException(Object error, JsLiveKitModule module) {
  // A JS value thrown into Dart is checked against the module's class.
  // ignore: invalid_runtime_check_with_js_interop_types
  if (error is JSObject && error.instanceof(module.connectionErrorClass)) {
    final connectionError = error as JsConnectionError;
    final reason = switch (connectionError.reason) {
      JsConnectionErrorReason.notAllowed => ConnectionErrorReason.NotAllowed,
      JsConnectionErrorReason.serverUnreachable ||
      JsConnectionErrorReason.serviceNotFound => ConnectionErrorReason.ServiceNotFound,
      JsConnectionErrorReason.timeout => ConnectionErrorReason.Timeout,
      _ => ConnectionErrorReason.InternalError,
    };
    return ConnectException(
      connectionError.message ?? 'could not connect',
      reason: reason,
      statusCode: connectionError.status ?? 0,
    );
  }
  return ConnectException(error.toString(), reason: ConnectionErrorReason.InternalError);
}

/// The [RpcError] for what performRpc() rejected with.
RpcError toRpcError(Object error, JsLiveKitModule module) {
  // ignore: invalid_runtime_check_with_js_interop_types
  if (error is JSObject && error.instanceof(module.rpcErrorClass)) {
    final rpcError = error as JsRpcError;
    return RpcError(code: rpcError.code, message: rpcError.message, data: rpcError.data);
  }
  return RpcError(code: RpcError.sendFailed, message: error.toString());
}
