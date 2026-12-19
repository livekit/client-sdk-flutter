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

import 'options.dart';
import 'proto.dart';

extension type JsTrack._(JSObject _) implements JSObject {
  external web.MediaStreamTrack get mediaStreamTrack;
}

extension type JsLocalTrack._(JSObject _) implements JsTrack {
  external JSPromise<JSAny?> replaceTrack(web.MediaStreamTrack track, bool userProvidedTrack);
}

extension type JsTrackPublication._(JSObject _) implements JSObject {
  external String get trackSid;
  external JsProtoMessage? get trackInfo;
  external JsTrack? get track;
}

extension type JsLocalTrackPublication._(JSObject _) implements JsTrackPublication {
  external JsLocalTrack? get track;
  external JSPromise<JSAny?> mute();
  external JSPromise<JSAny?> unmute();
}

extension type JsRemoteTrackPublication._(JSObject _) implements JsTrackPublication {
  external void setSubscribed(bool subscribed);
  external void setEnabled(bool enabled);

  /// A `VideoQuality` value, the same numbers as the protocol enum.
  external void setVideoQuality(int quality);
  external void setVideoDimensions(JsVideoDimensions dimensions);
  external void setVideoFPS(int fps);
}
