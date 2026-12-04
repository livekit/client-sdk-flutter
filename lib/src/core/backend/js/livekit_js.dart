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

// Typed bindings for the parts of livekit-client the web backend uses, and
// the loader for the bundled module.

import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:ui_web' as ui_web;

import 'package:web/web.dart' as web;

import '../../../livekit.dart' show LiveKitClient;

/// The livekit-client build shipped with this package as a web-only asset.
/// `scripts/fetch_livekit_js.sh` writes it, keep both in sync.
const kBundledLiveKitJsVersion = '2.26.2';

const _assetKey = 'packages/livekit_client/assets/js/livekit-client.esm.js';

/// Overrides where the module is loaded from, for apps that host or pin it
/// themselves.
const _moduleUrlOverride = String.fromEnvironment('LIVEKIT_JS_URL');

extension type JsLiveKitModule._(JSObject _) implements JSObject {
  external JSString get version;
  external void setWrapperSdkInfo(JSObject? info);
  external void setLogLevel(JSString level);
}

/// Loads livekit-client once per page.
abstract final class LiveKitJs {
  static Future<JsLiveKitModule>? _module;

  static Future<JsLiveKitModule> load() => _module ??= _load().catchError((Object error) {
    // Let a later attempt try again, for example after a network error.
    _module = null;
    throw error;
  });

  static Future<JsLiveKitModule> _load() async {
    final url = _moduleUrlOverride.isNotEmpty
        ? _moduleUrlOverride
        : Uri.base.resolve(ui_web.assetManager.getAssetUrl(_assetKey)).toString();
    final module = (await importModule(url.toJS).toDart) as JsLiveKitModule;
    // The server should see this client as the Flutter SDK. livekit-client
    // moves its own version to ClientInfo.other_sdks.
    module.setWrapperSdkInfo({'sdk': 'FLUTTER', 'version': LiveKitClient.version}.jsify() as JSObject);
    module.setLogLevel('warn'.toJS);
    return module;
  }

  static JsRoom createRoom(JsLiveKitModule module, JSObject options) =>
      (module['Room'] as JSFunction).callAsConstructor<JsRoom>(options);
}

/// A protobuf-es message from @livekit/protocol.
extension type JsProtoMessage._(JSObject _) implements JSObject {
  external JSUint8Array toBinary();
}

extension type JsServerInfo._(JSObject _) implements JSObject {
  external JSString? get version;
  external JSString? get region;
}

extension type JsRoom._(JSObject _) implements JSObject {
  external JSPromise<JSAny?> prepareConnection(JSString url, [JSString? token]);
  external JSPromise<JSAny?> connect(JSString url, JSString token, [JSObject? options]);
  external JSPromise<JSAny?> disconnect([JSBoolean? stopTracks]);
  external JsLocalParticipant get localParticipant;
  external JSObject get remoteParticipants;
  external JsServerInfo? get serverInfo;
  external JSString get name;
  external JSString? get metadata;
  external JSBoolean get isRecording;
  external JsParticipant? getParticipantByIdentity(JSString identity);
  external JSPromise<JSString> getSid();
  external JSPromise<JSAny?> simulateScenario(JSString scenario);
  external void on(JSString event, JSFunction listener);
  external void removeAllListeners();
}

extension type JsParticipant._(JSObject _) implements JSObject {
  external JSString get sid;
  external JSString get identity;
  external JSNumber get audioLevel;

  /// Map of track sid to publication.
  external JSObject get trackPublications;
}

extension type JsLocalParticipant._(JSObject _) implements JsParticipant {
  external JSPromise<JsLocalTrackPublication> publishTrack(web.MediaStreamTrack track, JSObject options);
  external JSPromise<JSAny?> unpublishTrack(JsTrack track, JSBoolean stopOnUnpublish);
  external JSPromise<JSAny?> publishData(JSUint8Array data, JSObject options);
  external JSPromise<JSAny?> setMetadata(JSString metadata);
  external JSPromise<JSAny?> setName(JSString name);
  external JSPromise<JSAny?> setAttributes(JSObject attributes);
}

extension type JsTrack._(JSObject _) implements JSObject {
  external web.MediaStreamTrack get mediaStreamTrack;
  external JSPromise<JSAny?> replaceTrack(web.MediaStreamTrack track, JSBoolean userProvidedTrack);
}

extension type JsTrackPublication._(JSObject _) implements JSObject {
  external JSString get trackSid;
  external JsProtoMessage? get trackInfo;
  external JsTrack? get track;
}

extension type JsLocalTrackPublication._(JSObject _) implements JsTrackPublication {
  external JSPromise<JSAny?> mute();
  external JSPromise<JSAny?> unmute();
}

extension type JsRemoteTrackPublication._(JSObject _) implements JsTrackPublication {
  external void setSubscribed(JSBoolean subscribed);
  external void setEnabled(JSBoolean enabled);
  external void setVideoQuality(JSNumber quality);
  external void setVideoDimensions(JSObject dimensions);
  external void setVideoFPS(JSNumber fps);
}

/// The values of a JS `Map`.
List<JSObject> jsMapValues(JSObject map) {
  final values = map.callMethod<JSObject>('values'.toJS);
  final array = (globalContext['Array'] as JSObject).callMethod<JSArray<JSObject>>('from'.toJS, values);
  return array.toDart;
}

/// The value of a JS `Map` entry, or null.
JSObject? jsMapGet(JSObject map, String key) => map.callMethod<JSObject?>('get'.toJS, key.toJS);
