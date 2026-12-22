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

// Option objects passed to livekit-client.
//
// Fields that are always sent are factory parameters. Optional fields are
// setters, set only when Dart has a value: livekit-client spreads these
// objects over its defaults, so a key present with null or undefined would
// replace a default.

import 'dart:js_interop';

import 'e2ee.dart';

extension type JsWrapperSdkInfo._(JSObject _) implements JSObject {
  external factory JsWrapperSdkInfo({required String sdk, required String version});
}

extension type JsRoomOptions._(JSObject _) implements JSObject {
  external factory JsRoomOptions({
    required bool adaptiveStream,
    required bool dynacast,
    required bool stopLocalTrackOnUnpublish,
  });

  /// Encrypts media and data.
  external set encryption(JsE2EEOptions value);

  /// Encrypts media only, the deprecated option.
  external set e2ee(JsE2EEOptions value);
}

extension type JsRoomConnectOptions._(JSObject _) implements JSObject {
  external factory JsRoomConnectOptions({required bool autoSubscribe});
}

extension type JsAudioPreset._(JSObject _) implements JSObject {
  external factory JsAudioPreset({required int maxBitrate});
}

extension type JsVideoEncoding._(JSObject _) implements JSObject {
  external factory JsVideoEncoding({required int maxBitrate, required int maxFramerate});
}

extension type JsTrackPublishOptions._(JSObject _) implements JSObject {
  external factory JsTrackPublishOptions({required String name, required String source});

  external set stream(String value);

  // Audio
  external set dtx(bool value);
  external set red(bool value);
  external set audioPreset(JsAudioPreset value);
  external set preConnectBuffer(bool value);

  // Video
  external set videoCodec(String value);
  external set simulcast(bool value);
  external set videoEncoding(JsVideoEncoding value);
  external set screenShareEncoding(JsVideoEncoding value);
  external set scalabilityMode(String value);
  external set backupCodec(bool value);
}

extension type JsSendTextOptions._(JSObject _) implements JSObject {
  external factory JsSendTextOptions({required bool compress});

  external set topic(String value);
  external set destinationIdentities(JSArray<JSString> value);
  external set attributes(JSObject value);

  /// Called with the progress, from 0 to 1.
  external set onProgress(JSFunction value);
}

extension type JsSendBytesOptions._(JSObject _) implements JSObject {
  external factory JsSendBytesOptions({required bool compress});

  external set topic(String value);
  external set name(String value);
  external set mimeType(String value);
  external set destinationIdentities(JSArray<JSString> value);
  external set attributes(JSObject value);
}

extension type JsStreamTextOptions._(JSObject _) implements JSObject {
  // An external factory without parameters would call a constructor.
  factory JsStreamTextOptions() => JsStreamTextOptions._(JSObject());

  external set topic(String value);
  external set destinationIdentities(JSArray<JSString> value);
  external set streamId(String value);
  external set version(int value);
  external set attachedStreamIds(JSArray<JSString> value);
  external set replyToStreamId(String value);
  external set totalSize(int value);

  /// 'create', 'update', 'delete' or 'reaction'.
  external set type(String value);
  external set attributes(JSObject value);
}

extension type JsStreamBytesOptions._(JSObject _) implements JSObject {
  factory JsStreamBytesOptions() => JsStreamBytesOptions._(JSObject());

  external set name(String value);
  external set mimeType(String value);
  external set topic(String value);
  external set destinationIdentities(JSArray<JSString> value);
  external set attributes(JSObject value);
  external set streamId(String value);
  external set totalSize(int value);
}

extension type JsParticipantTrackPermission._(JSObject _) implements JSObject {
  external factory JsParticipantTrackPermission({required String participantIdentity, required bool allowAll});

  external set allowedTrackSids(JSArray<JSString> value);
}

extension type JsDataPublishOptions._(JSObject _) implements JSObject {
  external factory JsDataPublishOptions({required bool reliable});

  external set destinationIdentities(JSArray<JSString> value);
  external set topic(String value);
}

extension type JsVideoDimensions._(JSObject _) implements JSObject {
  external factory JsVideoDimensions({required int width, required int height});
}
