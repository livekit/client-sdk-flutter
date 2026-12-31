# CHANGELOG

## 2.16.1

### Patch Changes

- Keep the dependency descriptor RTP header extension on a one-byte id when the next free id would be above 14. - [#1386](https://github.com/livekit/client-sdk-flutter/pull/1386) ([@ninglinLiu](https://github.com/ninglinLiu))
- Wait for the selected data channel to open before sending packets and prevent an in-flight offer from being signaled after its transport is disposed. - [#1372](https://github.com/livekit/client-sdk-flutter/pull/1372) ([@xianshijing-lk](https://github.com/xianshijing-lk))
- Keep applying the subscriber's ICE candidates after a resume in dual peer connection mode. - [#1384](https://github.com/livekit/client-sdk-flutter/pull/1384) ([@ninglinLiu](https://github.com/ninglinLiu))

## 2.16.0

### Minor Changes

- Emit `ParticipantPermissionsUpdatedEvent` for remote participants, and only when the permissions actually change - [#1338](https://github.com/livekit/client-sdk-flutter/pull/1338) ([@Ghon4](https://github.com/Ghon4))
- Add `RoomOptions.enableFlexFec`, enabled by default, which makes every subscribed video track request adaptive FlexFEC protection and keeps the protection requested for each track across full reconnects; when disabled, subscribed video does not negotiate `flexfec-03` and `RemoteTrackPublication.setFecProtection` is ignored. - [#1334](https://github.com/livekit/client-sdk-flutter/pull/1334) ([@cloudwebrtc](https://github.com/cloudwebrtc))
- Add `LocalTrackPublication.setFecProtection` to change the FlexFEC protection of a published video track without renegotiation, kept when the track is republished after a full reconnect, and stop offering `flexfec-03` from published video tracks when `RoomOptions.enableFlexFec` is disabled. - [#1363](https://github.com/livekit/client-sdk-flutter/pull/1363) ([@cloudwebrtc](https://github.com/cloudwebrtc))
- Add `enableFlexFec` to `LiveKitClient.initialize` and `VideoPublishOptions.fecProtection` to send FlexFEC for published video tracks, with the same modes and levels as subscriber FEC protection; both default to enabled (adaptive protection) and follow `RoomOptions.enableFlexFec`. - [#1363](https://github.com/livekit/client-sdk-flutter/pull/1363) ([@cloudwebrtc](https://github.com/cloudwebrtc))
- Connect over a single peer connection by default, falling back to two peer connections on servers without the v1 signal path - [#1371](https://github.com/livekit/client-sdk-flutter/pull/1371) ([@hiroshihorie](https://github.com/hiroshihorie))
- Add `RemoteTrackPublication.setFecProtection` to request FlexFEC repair packets from the server for a subscribed video track, and update the protocol to v1.55.0. - [#1334](https://github.com/livekit/client-sdk-flutter/pull/1334) ([@cloudwebrtc](https://github.com/cloudwebrtc))

### Patch Changes

- Apply the preferred codec order to backup video codec transceivers, which asked for the capabilities of an unknown media kind and never got it. - [#1356](https://github.com/livekit/client-sdk-flutter/pull/1356) ([@hiroshihorie](https://github.com/hiroshihorie))
- `BackupVideoCodec.simulcast` now only applies when the primary track uses simulcast, so the backup codec of a track published without simulcast is sent as a single stream. A single-stream backup without an `encoding` now gets bitrate and frame rate limits based on its captured dimensions, and `BackupVideoCodec.encoding` also applies to screen shares. - [#1363](https://github.com/livekit/client-sdk-flutter/pull/1363) ([@cloudwebrtc](https://github.com/cloudwebrtc))
- Apply video codec preferences before any offer can include the new transceiver, so a publish that races another negotiation keeps its preferred codec. - [#1356](https://github.com/livekit/client-sdk-flutter/pull/1356) ([@hiroshihorie](https://github.com/hiroshihorie))
- Run the connection check's WebSocket and TURN checks on the /rtc signal path, so they pass on servers that do not support a single peer connection. - [#1380](https://github.com/livekit/client-sdk-flutter/pull/1380) ([@hiroshihorie](https://github.com/hiroshihorie))
- Update flutter_webrtc to 1.8.0 and the Android WebRTC SDK to 150.7871.10, which stops an Android crash when a remote track arrives while the app reads the peer connection's transceivers - [#1370](https://github.com/livekit/client-sdk-flutter/pull/1370) ([@hiroshihorie](https://github.com/hiroshihorie))
- Fix the crash on 32-bit Android (armeabi-v7a) as soon as a Room is created, by updating livekit_ffi to 0.19.0 - [#1376](https://github.com/livekit/client-sdk-flutter/pull/1376) ([@hiroshihorie](https://github.com/hiroshihorie))
- On native platforms, for an eligible `wss` server, `connect` sends the signal upgrade over the connection that `prepareConnection` opened, without a new TCP and TLS handshake - [#1359](https://github.com/livekit/client-sdk-flutter/pull/1359) ([@pblazej](https://github.com/pblazej))
- Stop `connect` from using a prepared connection that has outlived its 30 seconds while the device slept - [#1362](https://github.com/livekit/client-sdk-flutter/pull/1362) ([@hiroshihorie](https://github.com/hiroshihorie))
- Bump proto to v1.56.0 - [#1364](https://github.com/livekit/client-sdk-flutter/pull/1364) ([@hiroshihorie](https://github.com/hiroshihorie))
- Keep the access token out of the error of a failed connect on web, where the validate request or a WebSocket URL the browser rejected repeated it in SDK logs and in the exception thrown to the app - [#1343](https://github.com/livekit/client-sdk-flutter/pull/1343) ([@hiroshihorie](https://github.com/hiroshihorie))

## 2.15.0

### Minor Changes

- RTCConfiguration.continualGatheringPolicy. Peer connections now gather ICE candidates continually by default, like the Swift, Android and JS SDKs, so a network change such as Wi-Fi to cellular produces new candidates without waiting for an ICE restart. Set RTCContinualGatheringPolicy.gatherOnce to keep the previous behavior. - [#1299](https://github.com/livekit/client-sdk-flutter/pull/1299) ([@evgeniy-gera-it](https://github.com/evgeniy-gera-it))
- LiveKitClient.initialize() now enables enableWARP and zeroPlayoutDelay by default. Pass false to keep the previous behavior - [#1321](https://github.com/livekit/client-sdk-flutter/pull/1321) ([@cloudwebrtc](https://github.com/cloudwebrtc))
- Data published without reliable: true is no longer retransmitted, because the maxRetransmits of 0 on the lossy data channel now reaches the platform - [#1323](https://github.com/livekit/client-sdk-flutter/pull/1323) ([@hiroshihorie](https://github.com/hiroshihorie))
- Single peer connection support - [#1025](https://github.com/livekit/client-sdk-flutter/pull/1025) ([@hiroshihorie](https://github.com/hiroshihorie))

### Patch Changes

- Keep one dependency descriptor extension id across the SDP bundle - [#1310](https://github.com/livekit/client-sdk-flutter/pull/1310) ([@cloudwebrtc](https://github.com/cloudwebrtc))
- disconnect() tears the room down locally after sending the Leave instead of waiting for the server to echo it, so it no longer stalls 10 s when the echo is lost. A disconnect() call while one is already tearing down returns at once, so one Leave is sent and one disconnect reported - [#1208](https://github.com/livekit/client-sdk-flutter/pull/1208) ([@hiroshihorie](https://github.com/hiroshihorie))
- A late close from a signal socket the SDK already replaced no longer starts another reconnect. In a browser it arrives up to seconds later, which made a room resume every 2 s after its first reconnect - [#1211](https://github.com/livekit/client-sdk-flutter/pull/1211) ([@hiroshihorie](https://github.com/hiroshihorie))
- Update the Rust core (livekit_ffi) to 0.16.0 - [#1329](https://github.com/livekit/client-sdk-flutter/pull/1329) ([@hiroshihorie](https://github.com/hiroshihorie))
- Mark SDK plumbing members such as `LocalVideoTrack.subscribedCodecs`, the `prevStats` fields of tracks and the proto conversions of `RpcError` as `@internal`, so the analyzer warns when an app uses them. - [#1314](https://github.com/livekit/client-sdk-flutter/pull/1314) ([@hiroshihorie](https://github.com/hiroshihorie))
- Offers and answers now carry offer ids, so a late answer to an offer that an ICE restart or a newer offer replaced is ignored instead of being applied to the wrong offer - [#1262](https://github.com/livekit/client-sdk-flutter/pull/1262) ([@hiroshihorie](https://github.com/hiroshihorie))
- A track that fails to republish after a full reconnect no longer leaves the tracks after it unpublished or the room without a `RoomReconnectedEvent`. The failure is logged, the track is reported with a `LocalTrackUnpublishedEvent`, and the remaining tracks are republished - [#1302](https://github.com/livekit/client-sdk-flutter/pull/1302) ([@j-mercker](https://github.com/j-mercker))
- Signal pings and the ping timeout now restart after a resume, so a signal connection that goes dead after a resume is detected and recovered instead of going unnoticed for the rest of the session - [#1328](https://github.com/livekit/client-sdk-flutter/pull/1328) ([@hiroshihorie](https://github.com/hiroshihorie))
- Fully reconnect when a resume cannot restart ICE because the pending offer no longer matches the last answer - [#1025](https://github.com/livekit/client-sdk-flutter/pull/1025) ([@hiroshihorie](https://github.com/hiroshihorie))
- A resume now ends as soon as the server asks for a full reconnect or the signal connection drops, instead of waiting out a timeout of up to 10 seconds, and a resume the server gave up on is no longer reported as reconnected before the full reconnect - [#1322](https://github.com/livekit/client-sdk-flutter/pull/1322) ([@hiroshihorie](https://github.com/hiroshihorie))
- A resume now waits until the publisher has finished its ICE restart before the room reports it reconnected, so reliable data sent right after a node migration is no longer lost, and a publisher that cannot reconnect leads to a full reconnect instead of repeated resumes. - [#1315](https://github.com/livekit/client-sdk-flutter/pull/1315) ([@hiroshihorie](https://github.com/hiroshihorie))
- Negotiate Opus NACK on every audio section in single peer connection mode, including send-only offers created before any subscriptions, enabling retransmission of lost audio in both publish and subscribe directions when RED is disabled, such as with end-to-end encryption. Accept server-offered Opus NACK in dual peer connection subscriber answers, with fallback if the modified answer is rejected - [#1025](https://github.com/livekit/client-sdk-flutter/pull/1025) ([@hiroshihorie](https://github.com/hiroshihorie))
- Web: a signal connection that fails after it opened no longer throws an uncaught Future already completed error - [#1303](https://github.com/livekit/client-sdk-flutter/pull/1303) ([@j-mercker](https://github.com/j-mercker))
- Update flutter_webrtc to 1.7.0 and WebRTC-SDK to 150.7871.09, which on iOS stops the audio engine from starting twice when an audio interruption ends and lets it start again after a failed audio session deactivation - [#1323](https://github.com/livekit/client-sdk-flutter/pull/1323) ([@hiroshihorie](https://github.com/hiroshihorie))

## 2.14.0

* Added: Wire in the livekit_ffi Rust core behind a native-only facade, delivered as a bundled cdylib via Native Assets
* Added: ConnectOptions.dataStream with maxPayloadByteLength, bounding the payload a single incoming data stream may deliver
* Added: `DataReceivedEvent.participantIdentity` reports the sender even when `participant` is null, for example when data arrives before the sender's join is announced or after the sender has left
* Changed: Require livekit_ffi 0.15.0, whose Dart bindings no longer leak the byte and string payloads that cross to the Rust core
* Changed: Import package:flutter/widgets.dart instead of the deprecated package:flutter/material.dart wherever Material is not used, so the package analyzes cleanly on Flutter 3.50
* Changed: Data streams are now backed by the Rust core (livekit-ffi) on native platforms, adding data streams v2: single-packet inline sends, deflate-raw compression and MTU-bounded headers. Adds LocalParticipant.sendBytes, a compress option, Participant.capabilities and ClientProtocolVersion.v2. Web keeps the existing Dart implementation and interoperates as a pre-v2 peer.
* Fixed: The signalling URL is no longer logged with the access token in it. On web the token is carried as a query parameter, because browsers cannot set headers on a WebSocket, and the whole URL was logged at FINE level — so an app that enabled FINE logging, or forwarded SDK logs, wrote a usable access token to its logs. The token is now masked in that log line, matching the JS SDK; the remaining query parameters are still logged
* Fixed: A data stream send completes once its packets are handed to the data channel, so a failed send throws and a large send no longer buffers the whole payload in memory
* Fixed: Prevent stale video renderer attachments and listener leaks during async initialization, track changes, and disposal
* Fixed: Audio tracks now publish with RED (redundant audio data) enabled by default as documented. AudioPublishOptions.red was inverted, so the default red: true disabled RED and red: false enabled it. Apps that set red: false to get RED working should remove it
* Fixed: Fix a room that rejoined after being disposed while a full reconnect was tearing down, and fail data stream writes started after the room was disposed
* Fixed: RPC error `message` and `data` are now truncated by UTF-8 byte length rather than by UTF-16 code unit count, so the 15 KB cap actually bounds the packet and a truncated field no longer ends in half a surrogate pair
* Fixed: Calling disconnect() while a full reconnect is in progress no longer reconnects the room and joins again with the old token
* Fixed: Closing a data stream writer more than once ends the stream once instead of sending another trailer, and a write after close fails with DataStreamErrorReason.AlreadyClosed instead of sending a chunk after the stream ended
* Fixed: iOS: remote audio no longer has to drop to the device's call volume as soon as local capture starts. iOS applies a reduced, call-tuned output gain while the audio session runs a chat mode (`videoChat`/`voiceChat`), which Apple's Voice Processing I/O compensates for; without VPIO there is nothing to compensate, so a capture that resolves to WebRTC software voice processing now gets `playAndRecord` with the `default` mode and keeps media loudness. The new `AudioManager.setPlatformVoiceProcessingAllowed` guarantees Voice Processing I/O is never used, which is what lets the `default` mode stick — iOS rewrites the mode back to `voiceChat` whenever VPIO is instantiated, so a session mode alone cannot avoid the call-tuned gain. In automatic mode `playAndRecord` is additionally kept across mute toggles until the engine stops, instead of flipping back to `playback` on every mute: that flip moved playback between iOS's media and call volume registers (audible as a loud-then-quiet jump) and tore down echo cancellation mid-call. `LiveKitClient.initialize(bypassVoiceProcessing: true)` now also tells the audio device module to drop processing, matching what it already does to the `getUserMedia` constraints; previously it left Apple voice processing requested, so the session kept a chat mode whose call-tuned gain had nothing left to compensate it and remote audio became close to inaudible. The automatic speaker policy now also sets `defaultToSpeaker`, which the `default` mode needs to stay on the speaker
* Fixed: Reliable data sent during a reconnect now goes out once the reconnect finishes, instead of being reported as sent and dropped. Such sends wait for the reconnect and fail with UnexpectedConnectionState if the room disconnects instead
* Fixed: A duplicated server answer is now ignored instead of being applied a second time, which failed on the peer connection and re-ran the transport's post-answer work for a message that should have been dropped
* Fixed: Keep the pre-connect audio buffer recording through a region failover on connect, so the microphone is still published when the first attempt is rejected (for example by a region-pinned LiveKit Cloud project)
* Fixed: `setLoggingLevel` and `disableLogging` no longer throw `UnsupportedError` in an app that has not turned on `hierarchicalLoggingEnabled` itself. They now turn it on, so the SDK logger can have a level of its own. Loggers without their own level keep following `Logger.root`
* Fixed: Apply kotlin-android through pluginManager on Android so Flutter no longer warns that livekit_client applies the Kotlin Gradle Plugin when built-in Kotlin is active
* Fixed: The access token the server refreshes during a session is no longer written to the log. The internal event that carries it printed the token, and every emitted event is logged at FINEST level, so an app that enabled the most verbose logging or forwarded SDK logs wrote a usable token to its logs
* Fixed: A data stream packet that arrives after the room closed no longer opens a stream that nothing finishes or fails
* Fixed: iOS/macOS: audio device module and local track calls act on the calling Flutter engine's WebRTC instance when more than one engine initializes WebRTC
* Fixed: In shared-key E2EE mode, newly published tracks and encrypted data packets now use the key index passed to `setSharedKey` instead of always starting at index 0, which made them unreadable to other participants when the key lived at another index
* Fixed: Region URLs returned by region discovery are now validated before the SDK fails over to them. Only encrypted (`wss`/`https`) LiveKit Cloud URLs are accepted, and the check is applied to both sources of a region list: the `/settings/regions` response and the regions the server reports over signalling. `isCloudUrl` also now matches the Cloud domains on the host suffix rather than with `contains`, so a host such as `project.livekit.cloud.example.com` is no longer treated as LiveKit Cloud
* Fixed: A track published right after another one is no longer left unpublished. Its offer was dropped when the request arrived while the answer to the previous offer was being applied, for example a microphone enabled right after the camera
* Fixed: Stop resolving a remote participant by its old sid after another session takes over its identity
* Fixed: Fix remote tracks going missing and duplicate participants when participant updates arrive back to back or out of order
* Fixed: `DataStreamError` is now a `LiveKitException`, so `on LiveKitException` also catches data stream failures, such as a write cut off by disposing the room
* Fixed: A data packet in flight when the room is disposed no longer fails with a PlatformException from the closed data channel. The send completes when the packet went out and fails with UnexpectedConnectionState when it did not
* Fixed: Fix data stream writes that could hang after a full reconnect, carried on after the room disconnected, or leaked a listener while waiting for the send buffer to drain. Writes now also wait for a reconnect to finish
* Fixed: A track processor now stays attached across mute and unmute with the default stop-on-mute capture options, and across restartTrack such as a camera switch, instead of being silently dropped. It is restarted on the new media track, and the sender carries its processed track when it has one
* Fixed: Reconnect delays now carry proportional jitter, so clients disconnected by the same event no longer retry in lockstep. The first retry draws from a small random window instead of firing immediately, and later retries are scaled by a random factor between 0.5 and 1.5
* Fixed: The last subscribed codecs are now re-applied to the local video senders after each publisher renegotiation, so simulcast layers that dynacast paused are no longer re-enabled by the SFU answer
* Fixed: Data stream writes on a closed engine fail with UnexpectedConnectionState instead of a plain string error
* Fixed: `LiveKitVideoGrant` now reads the camelCase keys of the `video` claim (`roomJoin`, `canPublish`, and so on), so `TokenSourceResponse.jwtPayload?.video` returns the grants of a real LiveKit token instead of null fields

## 2.13.2

* Security: Bump flutter_webrtc to 1.6.3 and WebRTC-SDK to 150.7871.04. The bundled TURN/TLS roots no longer include AAA Certificate Services, which cross-signs the compromised eMudhra intermediate CAs (CVE-2026-111943)

## 2.13.1

* Changed: Bump flutter_webrtc to 1.6.2+hotfix.4, which fixes a crash on iOS and macOS when a video renderer is disposed while frames are still arriving
* Changed: Scale the video start bitrate hint by connection setup time: the 1 Mbps camera cap now applies to connections that set up within 1.5 s and ramps linearly down to 300 kbps at 3.5 s or slower; screen share stays uncapped
* Fixed: Associate inbound RTP receiver stats with the referenced codec report rather than the first codec
* Fixed: A failed publisher negotiation (for example a `setLocalDescription` rejection) is now routed to the reconnect path instead of escaping as an unhandled `NegotiationError`
* Fixed: Prevent overlapping stats polls when a receiver takes longer than the monitoring interval
* Fixed: The video start bitrate hint is now one connection-level value written once per publisher connection, capped at 1 Mbps for camera tracks (screen share stays uncapped so its content is legible immediately) and skipped below a 300 kbps target. libwebrtc applies this hint to the whole peer connection, so a per-track value rewritten on every offer resolved to last-writer-wins on m-section order, and an unpublished track could still seed the connection through the section it left behind. The target is also taken from the sum of the simulcast encodings rather than the lowest layer alone

## 2.13.0

* Changed: Bump libwebrtc to m150(flutter-webrtc 1.6.2), added `enableWARP` and `zeroPlayoutDelay` options to LiveKitClient.initialize
* Changed: Bump flutter-webrtc to 1.6.2+hotfix.1, fixed crash on Linux/Windows and fix resource leak by releasing event channel on Darwin
* Changed: Bump flutter_webrtc to 1.6.2+hotfix.3
* Fixed: Session migration (server `Leave{action: RESUME}`) now resumes the session instead of escalating to a full reconnect, so remote participants are no longer dropped and re-added
* Fixed: Reconnect requests are no longer dropped when one attempt is already running, and a reason that requires a full reconnect is no longer lost when a later request replaces it
* Fixed: A resume whose signal connection drops before it completes is retried instead of being reported as reconnected
* Fixed: Fail over to other Cloud regions when the initial connection is rejected with 403

## 2.12.0

* Added: Add AudioSessionException for iOS audio session failures
* Changed: Microphone permission and audio session failures now throw TrackCreateException / AudioSessionException instead of AudioProcessingException
* Changed: Raise minimum supported versions to Flutter 3.38 / Dart 3.10, the floor for stable native assets support
* Changed: Update json_annotation to 4.12 and regenerate serialization code with json_serializable 6.14
* Fixed: BaseKeyProvider.create now honors the discardFrameWhenCryptorNotReady option instead of always using the default
* Fixed: Pre-connect audio buffer returns to a reusable state when recording fails to start, instead of ignoring retries and leaking the agent timeout
* Fixed: Subscriber data channel state events now report the subscriber channel state and correct reliability type, and no longer leak listeners
* Fixed: CachingTokenSource.fetch now awaits its result, so errors surface and the in-flight entry is cleared correctly
* Fixed: sendText declares the UTF-8 byte length in the stream header, fixing rejected text streams containing non-ASCII characters
* Fixed: Android: a failed local recording pre-warm no longer aborts microphone capture with AudioProcessingException(applyFailed)
* Fixed: iOS: the audio session is configured from engine state even before a policy is pushed (pre-connect audio, pre-join mic, playout-only), fixing audio engine error -9001
* Fixed: iOS/macOS: request microphone permission before audio capture starts, failing fast with TrackCreateException while the app is not in the foreground
* Fixed: Fix use-after-free crash in TaskRunnerLinux::EnqueueTask when the runner is destroyed before the main loop dispatches a queued task

## 2.11.0

* Added: New DisconnectReason members for newer server disconnect reasons, previously reported as unknown
* Added: Add DevelopmentTokenSource, the new name for the now-deprecated SandboxTokenSource
* Changed: Default video degradation preference is now based on the track source (camera maintains framerate, screen share maintains resolution, others balanced) and is applied to the backup codec's sender as well
* Changed: Update generated protocol definitions to v1.50.4
* Changed: Unrecognized protobuf enum values from newer servers now fall back to safe defaults, for example a new DisconnectReason maps to unknown
* Changed: Update dependencies: device_info_plus to 13.x, connectivity_plus 7.3.1, dart_webrtc 1.8.1, synchronized 3.4.1, uuid 4.6.0
* Changed: Modernize the example app with a redesigned connect page, connection history, room header, focus layout, and an in-room messages panel
* Fixed: Room.connect no longer ignores the roomOptions argument passed to it
* Fixed: Room.getSid() now resolves when the room sid is issued after the join response
* Fixed: Backup codec state is cleared on unpublish and full reconnect, so republishing no longer acts on senders from a torn down connection
* Fixed: DegradationPreference.disabled now maps to maintainFramerateAndResolution, as WebRTC defines it

## 2.10.0

* Added: Swift Package Manager support for iOS and macOS. CocoaPods remains fully supported.
* Added: Add ScreenSelectDialog.show and Hardware.requestCapturePermission so apps can start screen share without importing flutter_webrtc
* Fixed: Omit data stream totalLength when size is unknown
* Fixed: Fix compile errors on Dart 3.13 where nullable publish options are no longer promoted across await
* Fixed: Harden the example RPC tester

## 2.9.0

* Added: Add native certificate pinning for SDK-owned connections
* Added: Add RPC v2 (data-stream-based payloads) with v1 fallback
* Added: Audio engine availability and externalCallSystem mode for CallKit
* Added: AudioManager audio session options with engine-driven native lifecycle and platform routing controls
* Added: Add ConnectionCheck utility for diagnosing connection issues (port of the client-sdk-js connection helper)
* Added: Audio frame capture on Linux/Windows
* Added: Microphone mute mode control on iOS/macOS
* Added: Runtime audio processing controls for local audio tracks
* Added: Widget Placeholder added for VideoTrackRenderer
* Changed: Default VideoTrackRenderer renderMode to auto, which currently resolves to texture rendering
* Fixed: Apply Android media audio attributes during WebRTC initialization
* Fixed: Use initialization audio options as the default Android session policy
* Fixed: Avoid sticky Android speaker routing when updating route preference
* Fixed: Clean up local audio tracks when recording start fails
* Fixed: Throw platformUnavailable when runtime audio processing is unsupported
* Fixed: Apply create-time audio processing when local recording is prepared
* Fixed: Remove non-public buttonPressed: selector from broadcast picker activation
* Fixed: Allow selectAudioOutput on Android
* Fixed: Support platform video rendering on macOS
* Fixed: Emit a single disconnected event when connecting fails
* Fixed: Handle switching video render modes without stale renderers
* Docs: Add AGENTS.md with agent/contributor guidelines

## 2.8.1

* Added: Add agent deployment targeting to token source options
* Fixed: Android plugin compatibility with AGP 9 built-in Kotlin
* Fixed: Use maintain-resolution as the default video degradation preference for local video publishing

## 2.8.0

* Added: Session API support for simpler E2EE setup
* Changed: Manual video quality selection can be used with adaptive stream enabled
* Changed: Generated protocol definitions for LiveKit protocol v1.45.8
* Fixed: waitForBufferStatusLow busy-waiting after engine close
* Fixed: Simulcast lower layers exceeding the top layer
* Fixed: forceRelay log message interpolation
* Fixed: sendSyncState error handling so sync-state preparation failures are not swallowed
* Fixed: Screen share simulcast default low layer alignment
* Fixed: Region failover null-provider dereference
* Fixed: Android builds with dependencies that require compileSdk 36
* Fixed: Deferred track listener leaks across reconnects
* Fixed: Adaptive stream dimensions on high-density displays
* Fixed: Session.start() reentrancy during concurrent calls
* Fixed: Connected server address resolving from the wrong peer connection
* Fixed: Reconnect counter null assertion on the first reconnect attempt
* Fixed: Premature publication disposal during unpublish

## 2.7.0

* Added: Add setVideoDimensions for remote track publications
* Added: Add audio renderer API for receiving raw audio frames
* Changed: Bump flutter-webrtc to 1.4.0 and upgrade to libwebrtc m144
* Fixed: Add signal RTT tracking via pingReq/pongResp
* Fixed: Add jitter to reconnect retry delays
* Fixed: Fix missing params in CameraCaptureOptions.copyWith
* Fixed: Fix missing RoomReconnectedEvent and incorrect SyncState timing during signal-only reconnection
* Fixed: Fix VP9/SVC dynacast layer handling
* Fixed: Stop processor on track end
* Fixed: Include last server offer in SyncState during reconnection

## 2.6.5

* Added: Send reconnect reason to server during WebSocket reconnection
* Fixed: setProcessor() now uses VideoProcessorOptions for video tracks instead of AudioProcessorOptions
* Fixed: Fix wildcard variable lint warnings to improve pub.dev score
* Fixed: Preserve Bluetooth and AirPlay options when forcing speaker output on iOS
* Fixed: MissingPluginException when stopping audio visualizer on Android/iOS
* Fixed: Fix microphone stopping after pre-connect audio completes
* Fixed: Duplicate tracks published when setCameraEnabled called rapidly

## 2.6.4

* Added: Add web support for pre-connect audio buffer
* Fixed: Remove duplicate sendLeave
* Fixed: Fix setVideoInputDevice not switching camera
* Fixed: Web pre-connect audio buffer using wrong sample rate
* Fixed: Fix iOS audio renderer resource leak and remove Android 32-bit dead code
* Fixed: Fix web audio capture not starting on Safari due to suspended AudioContext
* Performance: Send raw PCM bytes in audio renderer instead of boxed int arrays

## 2.6.3

* Fixed: Fix publisher connection causing redundant renegotiations on lower-end devices
* Fixed: Use explicit show clauses for foundation imports
* Fixed: Fix concurrent modification on collection iteration during async operations
* Fixed: Fix crash when writing to closed data stream controllers
* Fixed: Fix region URL provider cache using wrong time unit and wrong field check for regions in leave event
* Chore: Update protobuf to v1.44.0

## 2.6.2

* Added: Bitrate priority control APIs
* Fixed: Windows: stop camera after unpublishing video track
* Fixed: Keep mute state in sync with server
* Fixed: Fix example prejoin device dropdown handling
* Chore: Mark LocalVideoTrack constructor as internal for consistency with LocalAudioTrack
* Chore: Update protobuf dependency to v6.0.0
* Chore: Skip iOS platform download in CI

## 2.6.1

* Fixed: Enable E2EE for VP9 codec
* Fixed: Correct spelling in E2EE log and error messages
* Fixed: Ensure all dispose functions are executed even if one throws
* Fixed: Fix microphone label typo in example app prejoin audio settings
* Docs: Fix typos and inconsistencies in README and CHANGELOG

## 2.6.0

* Session API
* Allow customizing screen share dialog labels for localization

## 2.5.4

* Added pre-connect audio buffering
* Added token source API with caching and endpoint helpers
* Enabled software AEC/NS/AGC for Linux
* Added event logging with public/internal tagging
* Migrated manual JSON serialization to json_serializable code generation
* Re-enabled Flutter lint warnings and fixed existing issues
* Improved reliable data channel buffering, sequencing, and added integration tests
* Fixed race condition with pending tracks

## 2.5.3

* Feat: Data Packet Cryptor (#873)
* Feat: Add E2EE support for H265 (#864)
* Fix: fix async call for update participant info (#897)
* Move the accessToken to header (#891)
* Bumpup and clamp connection timeout, fix the comment (#893)
* Fix events emit order (#902)

## 2.5.2

* Fix missing properties for TextStreamInfo (#881)
* Enum for TextStreamOperationType (#882)
* Fix stream progress (#884)

## 2.5.1

* Fix Publication's track property initialization (#867)
* Fix Missing attributes in data stream (#865)
* Fix Internal WebRTC pod version conflict (#876)

## 2.5.0+hotfix.3

* fix: Fix @internal conflicting imports from package meta or flutter/foundation.

## 2.5.0+hotfix.2

* hotfix: bump libwebrtc to m137.7151.03 to support H.265 (#837)
* feat: Expose ParticipantState (#848)
* chore: Update protobuf to v1.39.2 (#847)

## 2.5.0+hotfix.1

* fix: Switch to livekit fork of noise for 16KB page support (#839)
* hotfix: bump libwebrtc to m137.7151.01 for android (#837)
* fix: tighten VideoTrackRenderer Widget (#695)

## 2.5.0

* Bump flutter-webrtc to 1.0.0.
* Upgrade libwebrtc to m137.7151
* fix: E2EE bug for Chrome. (#832)
* fix(web, firefox): backup old values before overwriting them (#819)
* fix: memory leak visualizer stop android (#831)
* fix: ensure engine always has correct device id if switching camera fails (#820)
* fix: Always emit RoomDisconnectedEvent when the reason is clientInitiated. (#821)
* fix: sif frame enqueuing with e2ee (#822)
* fix: update camera `deviceId` when track is null (#814)
* feat: Audio Visualizer for Windows/Linux. (#739)

## 2.4.9

* Added: Attribute typings for agent and transcription (#811)
* Changed: Enum for VideoView.fit (#806)
* Chore: Update protobuf protocol to v1.39.2 (#812)

## 2.4.8

* fix: fix room.disconnect when pending reconnect. (#802)
* fix: fix bitrate display for remote video track. (#801)
* feat: add a flag to skip auto native audio config (#797)
* fix: sif detection for e2ee (#788)
* chore: Update protobuf dep (#790)

## 2.4.7

* fix: interop for encode and decode function in e2ee cryptor (#785)
* chore: Unorder the lossy data channel (#783)
* chore: bump flutter-webrtc to 0.14.1.
* fix: mitigate reconnect loop (#780)

## 2.4.6

* feat: Add smoothTransition option for AudioVisualizer. (#773)
* fix: Fix deadlock when creating a frame cryptor on iOS/macOS.
* fix: add task runner for linux to fix crashes.

## 2.4.5

* feat: noise filter for flutter web. (#762)

## 2.4.4

* feat: data stream
* fix: calling setSourceEnabled should not affect the current output settings (#754)
* fix: Calling connect on a disconnected room instance should reset _isClosed. (#752)
* fix: Fix for Chrome getUserMedia "ideal" Constraint Change.
* fix: fix duplicate fmtp for vp9 on some old Android devices. (#758)

## 2.4.3

* feat: Automatically configure audio mode for Android. (#746)

## 2.4.2+hotfix.2

* fix: Fix creation timing for local participant. (#749)
* fix: Filter out non-video codecs for fast video track publication. (#747)

## 2.4.2+hotfix.1

* fix: fixed bug for fast track publish.

## 2.4.2

* fix: Fixed the echo issue on some specific models of Android devices.
* chore: Bbmp version for flutter-webrtc.
* fix: Improve browser version detection, fix issue #730 (#738)
* feat: Fast track publication. (#720)
* chore: Remove `bypassVoiceProcessing = true` settings for connect page. (#693)
* fix: [bug] Crash when join room on Windows.
* fix: Disable selectAudioInput for mobile platforms.

## 2.4.1

* feat: VideoRenderer support cache renderer. (#723)
* feat: Visualizer for web. (#718)
* fix: Fix bar Visualizer overflow for Android. (#717)
* fix: disconnect reason inconsistent. (#715)
* fix: remove stats video data print from logs (#716)

## 2.4.0

* feat: RPC. (#682)
* fix: Properly handle broadcast capture state (#705)

## 2.3.6

* Emit a final empty AudioVisualizerEvent after track stops (#701)
* fix: Improve speaker switching logic for iOS. (#692)

## 2.3.5

* feat: add TrackProcessor support. (#657)
* fix: bug for mute/unmute and speaker switch. (#684)

## 2.3.4+hotfix.2

* fix: side effects for stop remote track.

## 2.3.4+hotfix.1

* fix: bug for speakerPhone switch. (#672)

## 2.3.4

* fix bypass voice processing not work. (#668)
* fix track.stop for remote track. (#669)
* fix Visualizer block UI. (#667)

## 2.3.3

* Support FocusMode/ExposureMode for camera capture options. (#658)
* Fix Swift compilation errors (#662)
* Improve reconnect logic. (#654)
* Fixed bug for Screen Share on iOS/Android.

## 2.3.2

* Add support for audio visualizer.

## 2.3.1+hotfix.1

* Fix version mismatch for CocoaPods (#648)
* Android AGP upgrade (#649)

## 2.3.0

* fix: Fixed speaker cannot be switched on iOS. (#617)
* feat: Increase default audio bitrate. (#616)

## 2.2.8

* Fix TrackStreamStateUpdatedEvent not emitted. (#612)

## 2.2.7

* feat: support bypass voice processing. (#595)
* fix: Dispose LocalParticipant when room.disconnect. (#609)
* Fix spelling error in method name: _checkPremissions to_checkPermissions (#605)
* fix: fix speaker switching behavior for android. (#604)
* fix: Optimize stats display (#602)
* fix: Handle disconnect reasons correctly. (#594)

## 2.2.6

* fix: android build failure. (#587)
* Update README.md for Android Screenshare (#583)

## 2.2.5

* upgrade flutter-webrtc to 0.11.7
* upgrade web to 1.0.0
* feat: Add timestamps to TranscriptionSegment. (#577)
* feat: Prepare connection/region pinning. (#574)

## 2.2.4

* fix bug for PlatformView on iOS (#570)
* Deprecated `connectOptions` in `Room` constructor.
* Deprecated `roomOptions` int `room.connect`.
* Added `screenShareEncoding` for `VideoPublishOptions`.
* Change `CameraCaptureOptions.params.encoding` to optional.
   It is recommended to use `VideoPublishOptions.videoEncoding/screenShareEncoding`
   to control the video sending bitrate.

## 2.2.3

* add PlatformView for iOS (#509)
* update lints to 4.0.0. (#563)

## 2.2.2

* feat: expose DegradationPreference for publish options. (#556)
* fix room.disconnect issue. (#559)
* fix: use getSettings() to get actual dimensions for mobile (#560)
* Add support for participant attributes (#558)

## 2.2.1

* fix: fix crash for windows
* feat: bump version for flutter-webrtc.
* fix: ratchet on a single frame until ratchetWindowSize (#544)
* fix: fix mediaStreamTrack.getSettings() on Flutter Web.

## 2.2.0

* feat: add Transcription Event. (#531)
* feat: Expose Participant.Kind. (#532)
* fix: ignore unable to parse frames completely (#530)

## 2.1.6

* Framecryptor decrypting fixes (#520)
* feat: add voiceIsolation support (#523)
* fix: audio session control for ios.

## 2.1.5

fix: audio devcie ids consistency (#513)
feat: provide option to skip stop/restartTrack for mute/unmute (#516)

## 2.1.4

* bump version of flutter-webrtc with privacy manifest files

## 2.1.3

* upgrade to connectivity plus 6.x.
* bump dart_webrtc to 1.4.3.

## 2.1.2

* fix: Expose keyRingSize/discardFrameWhenCryptorNotReady parameters for KeyProvider

## 2.1.1

* update to package:web (#484)
* feat: add keyRingSize/discardFrameWhenCryptorNotReady to KeyProviderOptions. (#493)

## 2.1.0

* Fix: bug for sync state (#491)

## 2.0.3

* Read capabilities from RtcRTPReceiver instead of from sender. (#488)
* Update screenshare logic for svc publishing (#487)
* Prevent screen-sharing on flutter web mobile. (#486)
* feat: add setKey variant, setRawKey (#482)

## 2.0.2

* Add Android 14 media projection perm to docs (#470)
* fix package of MainActivity.kt (#472)
* Fix: Remember last settings for republish all tracks (full-reconnect). (#475)
* Fix: Add screenshareAudioEnabled method (#473)
* Fix: use latest key index for new rtp nodes (#476)

## 2.0.1

* bug fix for sync streams.

## 2.0.0

## Breaking Changes

There are several breaking changes between v1 and v2. Please consult our [migration guide](https://docs.livekit.io/guides/migrate-from-v1/) when upgrading to v2.

* `Room.participants` was renamed to `Room.remoteParticipants`
* `Room.{audio/video}Tracks` was renamed to `Room.{audio/video}TrackPublications`
* `LocalParticipant.publishData` now uses participant identity as destinations instead of participant sids.
* `Room.sid` now changed to `await room.getSid();`.
* Removed `VideoQuality.OFF` from `VideoQuality` enum.

## Removal of previously deprecated APIs

* `LiveKitClient.connect` - Please use `var room = Room(...)` and `room.connect` instead.
* `track in TrackMutedEvent/TrackUnmutedEvent` - Use `publication` instead
* `TrackStreamStateUpdatedEvent.trackPublication` - Use `TrackStreamStateUpdatedEvent.publication` instead
* `RemotePublication.videoQuality` - Use `RemotePublication.setVideoQuality(quality)` instead
* `RemotePublication.subscribed` - Use `RemotePublication.subscribe()` or `unsubscribe()` instead
* `RemotePublication.enabled` - Use `RemotePublication.enable()` or `disable()` instead
* `Participant.unpublishTrack` - Use `Participant.removePublishedTrack` instead
* Removed `AudioPublishOptions.stopMicTrackOnMute`

## Other changes

* Do not emit Reconnecting event during connection resume. (#459)
* Cleanup when remove remote participants. (#460)
* Support change key index for encryptors. (#457)
* Bug fixes for e2ee (Web/Firefox). (#453)
* Add lost quality (Protocol v11). (#443)
* [E2EE] Add key handler for web worker. (#449)
* E2EE improvement. (#461)

## 1.5.6

* Set different rendering methods for web and native.
* Improve reconnection events, add RoomAttemptReconnectEvent.
* upgrade protocol.

## 1.5.5

* Improve reconnect logic for websocket (#406)
* Fix: Prevent ReplayKitChannel related code from being executed on non-iOS platforms. (#432)

## 1.5.4

* Add AudioSourceStats.
* Fix: invalid muted state for local publication.
* Add MediaConnectException.
* Fix preview bug for desktop screen share.
* Fix errors caused by window close handler for web.
* Add topic for search optimization in pub.dev.
* Fix safari screen sharing failure.
* Fix e2ee worker compile for flutter web.
* Fix video renderer issue.
* Fix: video renderer dispose issue and correctly handle metadataMuted for TrackPublication.
* Fix getStats for remote track.
* Fix set setScreenShareEnabled when detect replaykit state changed.
* Improve room/participants metadata update.
* Simplify backupCodec setting.

## 1.5.3

* Handling of incompatible published codecs.
* Fix/unpublish screen audio track when stop screen share.
* Upgrade connectivity_plus version.
* Fix: low-resolution screen sharing for safari 17.
* Update build.gradle for gradle 8.0.0 namespace.
* Fix captureScreenAudio conditional.
* Fix iOSBroadcastExtension always false after copyWith invoked.
* Fix: VP9 svc screenshare.
* Fix iOS example compilation after upgrading to XCode 15.
* Fix: Crop video output size to target settings (iOS/macOS).
* Fix: Fix bluetooth sco not stopping after room disconnect (Android).

## 1.5.2

* Non-functional update, forcing the versions in
  `'ios/livekit_client.podspec', 'macos/livekit_client.podspec', 'lib/src/livekit.dart'`
  consistent with pubspec.yaml

## 1.5.1

* Fixed Renderer bug for Windows.
* E2EE Improvements.
* Fixed error when sending events on non-platform thread [iOS/macOS].

## 1.5.0

* Update default bitrates according to VMAF guide
* Support multi-codec simulcast.
* Support SVC publishing with AV1/VP9.
* More robustness for E2EE.
* Configurable Audio Modes for Android.

## 1.4.3

* Fix: remove js_bindings and use the built-in AudioContext for js interop to support flutter 3.13.0.

## 1.4.2

* Fix: fix the speakerPhone switch issue for Android.
* Fix: fix iOS cannot publish the audio track correctly.
* Fix: fix crash when re-publish video track on Windows/Linux.
* Fix: set preferCurrentTab to false by default

## 1.4.1

* Fix: fix Android earpiece not being replaced after wired headset is disconnected.
* Fix: SpeakerPhone switch for Android.
* Feat: expose Android audio modes.
* Fix: Correctly save speakerOn state and restore in AudioManagement.

## 1.4.0

* Upgrade flutter-webrtc to 0.9.36 (libwebrtc m114).
* Fix: Skip decryption when ratchet exceeded.
* Fix SpeakerPhone switch for mobile.
* Fix: Fix data channel cannot be opened due to events loss.

## 1.3.5

* Fix: Fix ScreenShareCaptureOptions not passed correctly.
* Fix: facingMode for mobile web.
* Fix: add name to AudioPublishOptions.
* Fix: track not stop stats monitor correctly.
* Feat: add preferCurrentTab support for flutter web.
* Fix incorrect 4:3 preset bitrates
* Fix: fix wrong override when options is not null when LocalTrack.create.

## 1.3.4

* Fix: Frame drops for Android.

## 1.3.3

* Fix: issue for get user audio on Android.

## 1.3.2

* Fix: Improve iOS/macOS H264 encoder.
* Fix: Default capture/publish options for fast connect.

## 1.3.1

* Feat: add linux support.
* Fix: audio play bug for ios safari.
* Fix: fix bluetooth device enumerate on android.
* Fix: Do not operate on inactive tracks.
* Fix: use the correct transceiver id.
* Fix: Support restart camera for windows/linux.
* Fix: Move the call of capturer.stopCapture() outside the main thread
       to avoid blocking of flutter method call.
* Fix: Handle exceptions for framerate settings for darwin.

## 1.3.0

* Fix resolution/framerate/bitrate issue for publishVideoTrack.
* End-to-end encryption support.

## 1.2.2

* Feat: Support setVideoFPS for subscribe.
* Feat: topic for data-channel.
* Feat: support metadata update.
* Feat: handle reconnect response to re-configuration PCs.
* Docs: readme manager initial setup.
* Feat: upgrade protocol version to v9.
* Chore: Use participantIdentity instead of Sid for track permissions.
* Feat: Bump flutter-webrtc to 0.9.25.
* Fix: Fix empty label for Wired Headset on Android.
* Fix: ICE Connectivity doesn't establish with DualSIM iPhones.

## 1.2.1

* Fix: fix memory leak for screen capture (macOS).
* Feat: web/native device consistency management (native/web).
* Fix: fix renderer issue for Safari/Firefox.
* Fix: set forceRelay if server response is enabled.
* Feat: Forward leave reason of disconnected events.
* Feat: expose logger level api.
* Feat: expose Room recording event.

## 1.2.0

* Fix: re-publish tracks after re connect
* Fix the bug for firefox.
* Fix crash when using virtual camera (OBS) for osx.
* Fix crash when screen sharing with simulcast on macOS
* Feat: support fast switch camera for LocalVideoTrack.

## 1.1.12

* Fix: Audio output list is empty in android (#231)
* Update flutter-webrtc to 0.9.19
  * As a result of this, the BLUETOOTH_CONNECT permission for Android is no longer needed.

## 1.1.11

* Fix: fix connection fails for firefox. (#222, close #221)

## 1.1.10

* Fix: Disconnect from room before app closes.
* Fix: Correctly throws final error when connection fails.

## 1.1.9

* Bump flutter-webrtc to 0.9.17
* Enable BroadCastExtension for iOS in example.

## 1.1.8

* Fix resume/full-reconnect.
* Support stop audio track on mute(turn off the mic indicator).

## 1.1.7

* Fixed ice config issues. (#192).
* Make timeouts configurable.
* Fixed Hardware.setSpeakerphoneOn() not working on iOS.
* Fixed track not being correctly passed to localParticipant in FastConnectOptions,
  causing the camera to apply twice and not be released.
* Clean up pingIntervalTimer when closing SignalClient.

## 1.1.6

* Supports getting the connected remote address.

## 1.1.5

* Make MediaDevice data class.
* Add simulate for candidate protocol switch.
* Fix VideoTrackRenderer for local has been blacked when toggle video status #166

## 1.1.4

* Fixed timestamp type error in ping/pong.

## 1.1.3

* Add sid for reconnecting. (#168)
* Add force relay config. (#169)
* Bump flutter_webrtc version to 0.9.7.

## 1.1.2

* feat: Support for capturing audio for chrome tab.
* Expose dataChannel for e2e testing.
* Expose RTPReceiver for getting track statistics.
* fix: Do not set mandatory & optional parameters, when used in web (#164)
* fix: fix setSpeakerphoneOn, close #167.

## 1.1.1-hotfix

* Fix compilation error caused by webrtc-interface version jumping.

## 1.1.1

* Add hardware api for camera and audio input/output selection.
* Fixed UI stuck when get thumbnails on screen sharing. (#149)

## 1.1.0-hotfix

* Align the version in .podspec with the package version (fix compilation errors under ios/mac).

## 1.1.0

* Set subscription to allowed when subscribed.
* Handle combined participant update.
* Downgrade version settings to support flutter 2.8.0+.
* Fix: camera release.
* Feat: iOS screen share.
* Feat: Screen sharing for desktop.
* Feat: protocol v8.

## 1.0.1

* Re-send tracks permissions after reconnected.
* Add audioBitrate option for publishAudioTrack.
* Bump version for flutter_webrtc (up to 0.8.9).
* Fix: SIGTERM / Crash on connection (Windows) #121
* Fix: Microphone not published on windows build #64

## 1.0.0

* Ready for Flutter 3.
* `mirrorMode` for `VideoTrackRenderer`.
* Fix url building logic for validation mode.
* Changed `AVAudioSessionCategory` switch timing to publish / unpublish.
* Support for Bluetooth on Android 11.

## 0.5.9

* Fix: iOS audio issue which prevents `AVAudioSessionCategory` to switch correctly.

## 0.5.8

* Support for protocol 7, remote unpublish.
* Fixes simulcast issues with Android devices.
* Adds ability to select capture device by id.
* `serverRegion` property on Room.
* Minor optimizations.

## 0.5.7

* Using WebRTC version M97.
* New track subscription permissions API.
* Improvements to reconnect logic.
* Room metadata update event.

## 0.5.6

* Using WebRTC version M93.
* New `dynacast` option to `RoomOptions`. Dynacast dynamically pauses
  video layers that are not being consumed by any subscribers, significantly
  reducing publishing CPU and bandwidth usage. (currently defaults to off)
* Rename `optimizeVideo` to `adaptiveStream` and improve stability.
  AdaptiveStream lets LiveKit automatically manage quality of subscribed
  video tracks to optimize for bandwidth and CPU.
* Ensure data channel is ready state when `LocalParticipant.publishData` api is called.

## 0.5.5

* Default capture options for setCameraEnabled, setMicrophoneEnabled
* Track stream update events
* Send video layers to server for more video optimization
* Room instance can be created without connecting
* Release Camera/Mic when track is muted
* Better type handling
* Option to unpublish without stopping track
* Fixed RemoteTrackPublication mute events
* Fixed data channel publish bug
* Initial Windows support

## 0.5.4

* Screen sharing support for Android
* Fixed TrackPublication/Track mute status
* Fixed bug with updateTrack
* Fixed being able to apply capture resolution constraints
* Initial macOS support

## 0.5.3

* Connection quality information
* Automatic video optimizations
* Simplified track APIs
* Fix ios camera switch issue
* Looser podspec constraint for WebRTC-SDK to avoid build issues
* Better URL parsing

## 0.5.2

* change ios audio session defaults to support voice isolation
* fix explicit subscribe/unsubscribe issue
* fix WebRTC-SDK resolve issue

## 0.5.1

* include plugins for Android and Web

## 0.5.0

* major update with new event system
* supports simulcast for iOS
* support for background audio for iOS
* support for protocol 3, subscriber as primary connection
* improved audio management for iOS, mic indicator only when audio tracks published
* fires TrackUnpublished for local tracks
* fixed occasional crashes during publishing

## 0.4.1

* fixed video rendering blank after widget changes

## 0.4.0

* fixed audio track playback for web
* fixed publishing tracks for web
* updated constants to be lowerCamelCase
* updated style & formatting guide

## 0.3.0

* `replaceTrack` API to switch camera sources
* example app works on Android

## 0.2.0

* pass more detailed connect error message
* bugfixes with publishing duplicate video tracks
* removed use of media stream during publishing

## 0.1.1

* Minor improvements to error handling

## 0.1.0

* Initial beta release.
