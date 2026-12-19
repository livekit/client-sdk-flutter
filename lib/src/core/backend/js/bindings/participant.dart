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

import 'package:web/web.dart' as web;

import 'data_stream.dart';
import 'js_map.dart';
import 'options.dart';
import 'proto.dart';
import 'rpc.dart';
import 'track.dart';

extension type JsParticipant._(JSObject _) implements JSObject {
  external String get sid;
  external String get identity;
  external double get audioLevel;

  /// Track sid to publication.
  external JsMap<JSString, JsTrackPublication> get trackPublications;

  /// The server's ParticipantInfo. livekit-client keeps it in a protected
  /// field, a public accessor upstream would make this safe across versions.
  @JS('participantInfo')
  external JsProtoMessage? get protectedParticipantInfo;
}

extension type JsRemoteParticipant._(JSObject _) implements JsParticipant {
  external JsMap<JSString, JsRemoteTrackPublication> get trackPublications;
}

extension type JsLocalParticipant._(JSObject _) implements JsParticipant {
  external JSPromise<JsLocalTrackPublication> publishTrack(web.MediaStreamTrack track, JsTrackPublishOptions options);
  external JSPromise<JSAny?> unpublishTrack(JsLocalTrack track, bool stopOnUnpublish);
  external JSPromise<JSAny?> publishData(JSUint8Array data, JsDataPublishOptions options);
  external JSPromise<JSAny?> setMetadata(String metadata);
  external JSPromise<JSAny?> setName(String name);
  external JSPromise<JSAny?> setAttributes(JSObject attributes);

  /// livekit-client sends them again after a reconnect.
  external void setTrackSubscriptionPermissions(
    bool allParticipantsAllowed,
    JSArray<JsParticipantTrackPermission> permissions,
  );

  /// Rejects with a JsRpcError.
  external JSPromise<JSString> performRpc(JsPerformRpcParams params);

  external JSPromise<JsTextStreamInfo> sendText(String text, JsSendTextOptions options);
  external JSPromise<JsByteStreamInfo> sendBytes(JSUint8Array bytes, JsSendBytesOptions options);
  external JSPromise<JsStreamWriter> streamText(JsStreamTextOptions options);
  external JSPromise<JsStreamWriter> streamBytes(JsStreamBytesOptions options);
}
