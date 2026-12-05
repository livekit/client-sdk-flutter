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

JSObject jsRoomOptions(RoomOptions options) =>
    <String, Object?>{
          // Dart decides what each video view needs and forwards it through
          // updateTrackSettings, so the JS side must not apply its own.
          'adaptiveStream': false,
          'dynacast': options.dynacast,
          // Dart owns capture, unpublishing never stops a track on the JS side.
          'stopLocalTrackOnUnpublish': false,
        }.jsify()
        as JSObject;

JSObject jsConnectOptions(ConnectOptions options) =>
    <String, Object?>{
          'autoSubscribe': options.autoSubscribe,
        }.jsify()
        as JSObject;

Map<String, Object?> jsAudioPublishOptions(AudioPublishOptions options) => {
  'dtx': options.dtx,
  if (options.red != null) 'red': options.red,
  if (options.encoding != null) 'audioPreset': {'maxBitrate': options.encoding!.maxBitrate},
  if (options.stream != null) 'stream': options.stream,
  if (options.preConnect) 'preConnectBuffer': true,
};

Map<String, Object?> jsVideoPublishOptions(VideoPublishOptions options, TrackSource source) {
  final encoding = source == TrackSource.screenShareVideo ? options.screenShareEncoding : options.videoEncoding;
  return {
    'videoCodec': options.videoCodec,
    'simulcast': options.simulcast,
    if (encoding != null) 'videoEncoding': {'maxBitrate': encoding.maxBitrate, 'maxFramerate': encoding.maxFramerate},
    if (options.scalabilityMode != null) 'scalabilityMode': options.scalabilityMode,
    if (!options.backupVideoCodec.enabled) 'backupCodec': false,
    if (options.stream != null) 'stream': options.stream,
  };
}

/// livekit-client rejects a failed connect with a ConnectionError. Anything
/// else falls back to its string form.
ConnectException toConnectException(Object error, JsLiveKitModule module) {
  // A JS value thrown into Dart is checked against the module's class.
  // ignore: invalid_runtime_check_with_js_interop_types
  if (error is JSObject && error.instanceof(module.connectionErrorClass)) {
    final connectionError = error as JsConnectionError;
    final reason = switch (connectionError.reasonName) {
      'NotAllowed' => ConnectionErrorReason.NotAllowed,
      'ServerUnreachable' || 'ServiceNotFound' => ConnectionErrorReason.ServiceNotFound,
      'Timeout' => ConnectionErrorReason.Timeout,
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
