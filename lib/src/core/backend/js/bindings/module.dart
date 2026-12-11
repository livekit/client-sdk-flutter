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
import 'dart:js_interop_unsafe';
import 'dart:ui_web' as ui_web;

import '../../../../livekit.dart' show LiveKitClient;
import 'options.dart';
import 'room.dart';

/// The livekit-client build shipped with this package as a web-only asset.
/// `scripts/fetch_livekit_js.sh` writes it, keep both in sync.
const kBundledLiveKitJsVersion = '2.26.2';

const _assetKey = 'packages/livekit_client/assets/js/livekit-client.esm.js';

/// Overrides where the module is loaded from, for apps that host or pin it
/// themselves.
const _moduleUrlOverride = String.fromEnvironment('LIVEKIT_JS_URL');

/// The exports of the livekit-client ES module.
extension type JsLiveKitModule._(JSObject _) implements JSObject {
  external String get version;
  external void setWrapperSdkInfo(JsWrapperSdkInfo info);
  external void setLogLevel(String level);

  @JS('Room')
  external JSFunction get roomClass;

  @JS('ConnectionError')
  external JSFunction get connectionErrorClass;

  JsRoom createRoom(JsRoomOptions options) => roomClass.callAsConstructor<JsRoom>(options);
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
    module.setWrapperSdkInfo(JsWrapperSdkInfo(sdk: 'FLUTTER', version: LiveKitClient.version));
    module.setLogLevel('warn');
    return module;
  }
}
