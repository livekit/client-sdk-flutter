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
import 'dart:js_interop_unsafe';

import '../../../exceptions.dart';
import '../../../options.dart';
import '../../../proto/livekit_models.pb.dart' as lk_models;
import '../../../types/other.dart';
import 'livekit_js.dart';

lk_models.ParticipantInfo participantInfoOf(JsParticipant participant) {
  // livekit-client keeps the server's ParticipantInfo in a protected field.
  // Reading it gives Dart the exact same model as the native path.
  final info = participant['participantInfo'] as JsProtoMessage?;
  if (info == null) {
    throw StateError(
      'livekit-client participant ${participant.identity.toDart} has no participantInfo, '
      'this livekit-client version is not supported',
    );
  }
  return lk_models.ParticipantInfo.fromBuffer(info.toBinary().toDart);
}

lk_models.TrackInfo trackInfoOf(JsTrackPublication publication) {
  final info = publication.trackInfo;
  if (info == null) {
    throw StateError('livekit-client publication ${publication.trackSid.toDart} has no trackInfo');
  }
  return lk_models.TrackInfo.fromBuffer(info.toBinary().toDart);
}

lk_models.Room roomInfoOf(JsRoom room) {
  final info = room['roomInfo'] as JsProtoMessage?;
  if (info != null) {
    return lk_models.Room.fromBuffer(info.toBinary().toDart);
  }
  return lk_models.Room(
    name: room.name.toDart,
    metadata: room.metadata?.toDart,
    activeRecording: room.isRecording.toDart,
  );
}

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

String jsTrackSource(TrackSource source) => switch (source) {
  TrackSource.camera => 'camera',
  TrackSource.microphone => 'microphone',
  TrackSource.screenShareVideo => 'screen_share',
  TrackSource.screenShareAudio => 'screen_share_audio',
  TrackSource.unknown => 'unknown',
};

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

ConnectException toConnectException(Object error) {
  // livekit-client rejects with a ConnectionError, which arrives here as the JS
  // object itself. Anything else falls back to its string form.
  // ignore: invalid_runtime_check_with_js_interop_types
  if (error is JSObject) {
    final message = (error['message'] as JSString?)?.toDart ?? 'could not connect';
    final status = (error['status'] as JSNumber?)?.toDartInt ?? 0;
    final reason = switch ((error['reasonName'] as JSString?)?.toDart) {
      'NotAllowed' => ConnectionErrorReason.NotAllowed,
      'ServerUnreachable' || 'ServiceNotFound' => ConnectionErrorReason.ServiceNotFound,
      'Timeout' => ConnectionErrorReason.Timeout,
      _ => ConnectionErrorReason.InternalError,
    };
    return ConnectException(message, reason: reason, statusCode: status);
  }
  return ConnectException(error.toString(), reason: ConnectionErrorReason.InternalError);
}
