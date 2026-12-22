// Copyright 2024 LiveKit, Inc.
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

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'audio/audio_manager.dart';
import 'audio/audio_session.dart';
import 'support/native.dart';
import 'support/platform.dart' show PlatformType, lkPlatformIs, lkPlatformIsMobile, lkPlatformIsDesktop;
import 'support/webrtc_initialize_options.dart';

/// Main entry point to connect to a room.
/// {@category Room}
class LiveKitClient {
  static const version = '2.16.0';

  /// Initialize the WebRTC plugin.
  ///
  /// Optional: call once at startup to enable [bypassVoiceProcessing] before
  /// connecting, or to apply Android [initialAudioSessionOptions] before WebRTC
  /// creates its audio device module. Otherwise WebRTC initializes lazily with
  /// defaults.
  ///
  /// LiveKit owns the platform audio session, and flutter_webrtc's own native
  /// audio management is disabled automatically when the LiveKit plugin loads
  /// (done natively at registration), so that does not depend on this call.
  ///
  /// Configure explicit runtime audio-session behavior through [AudioManager]
  /// before connecting, e.g.
  /// `await AudioManager.instance.setAudioSessionManagementMode(...)` and
  /// `await AudioManager.instance.setAudioSessionOptions(...)`.
  ///
  /// [initialAudioSessionOptions] currently affects Android's WebRTC
  /// initialization-time playout attributes, such as media vs voice
  /// communication usage. It also seeds [AudioManager]'s initial automatic
  /// runtime session policy until the app explicitly replaces it with
  /// [AudioManager.setAudioSessionOptions]. A future SDK/WebRTC integration may
  /// make those Android playout attributes runtime-updatable; for now, pass them
  /// here before WebRTC initializes.
  ///
  /// [enableWARP] and [zeroPlayoutDelay] are enabled by default on native
  /// platforms. Pass `false` to opt out. They are applied only through this
  /// call, so an app that never calls [initialize] keeps WebRTC's defaults.
  ///
  /// [enableFlexFec] lets published video tracks sent as a single stream offer
  /// FlexFEC (`flexfec-03`) forward error correction and send repair packets to
  /// the server, see [VideoPublishOptions.fecProtection]. Enabled by default.
  /// Receiving needs no switch: WebRTC always accepts `flexfec-03` on subscribed
  /// video tracks, see [RemoteTrackPublication.setFecProtection]. It is a
  /// process-wide WebRTC setting, so it takes effect only when passed here
  /// before WebRTC initializes. Native platforms only; ignored on the web.
  /// Use [RoomOptions.enableFlexFec] to turn FlexFEC off for a single room.
  static Future<void> initialize({
    bool bypassVoiceProcessing = false,
    AudioSessionOptions? initialAudioSessionOptions,
    bool enableWARP = true,
    bool zeroPlayoutDelay = true,
    bool enableFlexFec = true,
  }) async {
    if (lkPlatformIsMobile()) {
      // bypassVoiceProcessing controls only WebRTC voice processing. Android
      // playout attributes are passed here because WebRTC reads them when it
      // creates the audio device module.
      Native.bypassVoiceProcessing = bypassVoiceProcessing;
      await rtc.WebRTC.initialize(
        options: liveKitWebRTCInitializeOptions(
          bypassVoiceProcessing: bypassVoiceProcessing,
          initialAudioSessionOptions: initialAudioSessionOptions,
          includeAndroidAudioConfiguration: lkPlatformIs(PlatformType.android),
          enableWARP: enableWARP,
          zeroPlayoutDelay: zeroPlayoutDelay,
          enableFlexFec: enableFlexFec,
        ),
      );
      if (lkPlatformIs(PlatformType.android) && initialAudioSessionOptions != null) {
        AudioManager.instance.setInitialAudioSessionOptions(initialAudioSessionOptions);
      }
    } else if (lkPlatformIsDesktop()) {
      await rtc.WebRTC.initialize(
        options: liveKitWebRTCInitializeOptions(
          bypassVoiceProcessing: false,
          initialAudioSessionOptions: null,
          includeAndroidAudioConfiguration: false,
          enableWARP: enableWARP,
          zeroPlayoutDelay: zeroPlayoutDelay,
          enableFlexFec: enableFlexFec,
        ),
      );
    }
  }
}
