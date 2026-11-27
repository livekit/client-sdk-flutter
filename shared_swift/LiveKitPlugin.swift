/*
 * Copyright 2025 LiveKit
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

import AVFoundation
import flutter_webrtc
import WebRTC

#if os(macOS)
import Cocoa
import FlutterMacOS
#else
import Combine
import Flutter
import UIKit
#endif

let trackIdKey = "trackId"
let visualizerIdKey = "visualizerId"
let rendererIdKey = "rendererId"
let formatKey = "format"

let commonFormatKey = "commonFormat"
let sampleRateKey = "sampleRate"
let channelsKey = "channels"

class AudioProcessors {
    var track: AudioTrack
    var visualizers: [String: Visualizer] = [:]
    var renderers: [String: AudioRenderer] = [:]

    init(track: AudioTrack) {
        self.track = track
    }
}

@available(iOS 13.0, *)
public class LiveKitPlugin: NSObject, FlutterPlugin {
    // TrackId: AudioProcessors
    var audioProcessors: [String: AudioProcessors] = [:]

    var binaryMessenger: FlutterBinaryMessenger?

    // Retained strong reference to the audio-engine delegate. flutter_webrtc and
    // the audio device module both hold it weakly, so LiveKit must keep it alive.
    var channel: FlutterMethodChannel?
    var audioEngineObserver: LKAudioEngineObserver?
    // Process-wide engine observer, kept across plugin registrations so a
    // second Flutter engine does not wipe the pushed policy / management mode.
    private static var sharedAudioEngineObserver: LKAudioEngineObserver?

    /// The WebRTC plugin instance registered with this plugin's Flutter engine. Each engine registers its
    /// own instance and the process-wide singleton can belong to another engine. Falls back to the singleton
    /// while this engine has not created a peer connection factory, for example a background engine that
    /// only toggles engine availability.
    var webrtcPlugin: FlutterWebRTCPlugin? {
        if let messenger = binaryMessenger as? NSObject & FlutterBinaryMessenger,
           let plugin = FlutterWebRTCPlugin.instance(for: messenger),
           plugin.peerConnectionFactory != nil
        {
            return plugin
        }
        return FlutterWebRTCPlugin.sharedSingleton()
    }

    #if os(iOS)
    var cancellable = Set<AnyCancellable>()
    #endif

    public static func register(with registrar: FlutterPluginRegistrar) {
        #if os(macOS)
        let messenger = registrar.messenger
        #else
        let messenger = registrar.messenger()
        #endif

        let channel = FlutterMethodChannel(name: "livekit_client", binaryMessenger: messenger)
        let instance = LiveKitPlugin()
        instance.binaryMessenger = messenger
        registrar.addMethodCallDelegate(instance, channel: channel)

        // LiveKit owns the platform audio session, so disable flutter_webrtc's
        // own native audio management. Set at registration, before any audio op.
        FlutterWebRTCPlugin.setAudioSessionManagementEnabled(false)

        // Own the audio device module's engine-lifecycle delegate so LiveKit
        // drives the audio session from real engine events (configure + activate
        // on enable, deactivate on disable) instead of track counting. The
        // engine emits these events on both iOS and macOS. macOS has no
        // AVAudioSession to configure, so there it only surfaces engine state.
        // Set before the peer connection factory is created.
        //
        // The observer is shared across plugin registrations: its state (the
        // pushed policy and management mode) describes the process-wide audio
        // session, so a later registration (e.g. a second Flutter engine in
        // the same process) must not reset it. Only the notification channel
        // is rebound to the latest registration.
        instance.channel = channel
        let audioEngineObserver = sharedAudioEngineObserver ?? LKAudioEngineObserver(channel: channel)
        audioEngineObserver.updateChannel(channel)
        sharedAudioEngineObserver = audioEngineObserver
        instance.audioEngineObserver = audioEngineObserver
        FlutterWebRTCPlugin.setAudioDeviceModuleObserver(audioEngineObserver)

        // An AppDelegate may have gated engine availability before the Flutter engine existed (CallKit
        // killed-state wake). Apply it now if the audio device module already exists, before any audio
        // operation can start the engine.
        applyPendingEngineAvailabilityIfNeeded()

        #if os(iOS)
        BroadcastManager.shared.isBroadcastingPublisher
            .sink { isBroadcasting in
                channel.invokeMethod("broadcastStateChanged", arguments: isBroadcasting)
            }
            .store(in: &instance.cancellable)
        #endif
    }

    #if !os(macOS)
    // https://developer.apple.com/documentation/avfaudio/avaudiosession/category
    let categoryMap: [String: AVAudioSession.Category] = [
        "ambient": .ambient,
        "multiRoute": .multiRoute,
        "playAndRecord": .playAndRecord,
        "playback": .playback,
        "record": .record,
        "soloAmbient": .soloAmbient,
    ]

    // https://developer.apple.com/documentation/avfaudio/avaudiosession/categoryoptions
    let categoryOptionsMap: [String: AVAudioSession.CategoryOptions] = [
        "mixWithOthers": .mixWithOthers,
        "duckOthers": .duckOthers,
        "interruptSpokenAudioAndMixWithOthers": .interruptSpokenAudioAndMixWithOthers,
        "allowBluetooth": .allowBluetooth,
        "allowBluetoothA2DP": .allowBluetoothA2DP,
        "allowAirPlay": .allowAirPlay,
        "defaultToSpeaker": .defaultToSpeaker,
        //        @available(iOS 14.5, *)
        //        "overrideMutedMicrophoneInterruption": .overrideMutedMicrophoneInterruption,
    ]

    // https://developer.apple.com/documentation/avfaudio/avaudiosession/mode
    let modeMap: [String: AVAudioSession.Mode] = [
        "default": .default,
        "gameChat": .gameChat,
        "measurement": .measurement,
        "moviePlayback": .moviePlayback,
        "spokenAudio": .spokenAudio,
        "videoChat": .videoChat,
        "videoRecording": .videoRecording,
        "voiceChat": .voiceChat,
        "voicePrompt": .voicePrompt,
    ]

    private func categoryOptions(fromFlutter options: [String]) -> AVAudioSession.CategoryOptions {
        var result: AVAudioSession.CategoryOptions = []
        for option in categoryOptionsMap {
            if options.contains(option.key) {
                result.insert(option.value)
            }
        }
        return result
    }
    #endif

    private func audioProcessors(for trackId: String) -> AudioProcessors? {
        if let existing = audioProcessors[trackId] {
            return existing
        }

        let webrtc = webrtcPlugin

        var audioTrack: AudioTrack?
        if let track = webrtc?.localTracks![trackId] as? LocalAudioTrack {
            audioTrack = LKLocalAudioTrack(name: trackId, track: track)
        } else if let track = webrtc?.remoteTrack(forId: trackId) as? RTCAudioTrack {
            audioTrack = LKRemoteAudioTrack(name: trackId, track: track)
        }

        guard let audioTrack else {
            return nil
        }

        let processor = AudioProcessors(track: audioTrack)
        audioProcessors[trackId] = processor
        return processor
    }

    public func handleStartAudioVisualizer(args: [String: Any?], result: @escaping FlutterResult) {
        // Required params
        let trackId = args[trackIdKey] as? String
        let visualizerId = args[visualizerIdKey] as? String

        guard let trackId else {
            result(FlutterError(code: trackIdKey, message: "\(trackIdKey) is required", details: nil))
            return
        }

        guard let visualizerId else {
            result(FlutterError(code: visualizerIdKey, message: "\(visualizerIdKey) is required", details: nil))
            return
        }

        // Optional params
        let barCount = args["barCount"] as? Int ?? 7
        let isCentered = args["isCentered"] as? Bool ?? true
        let smoothTransition = args["smoothTransition"] as? Bool ?? true

        guard let processors = audioProcessors(for: trackId) else {
            result(FlutterError(code: trackIdKey, message: "No such track", details: nil))
            return
        }

        // Already exists
        if processors.visualizers[visualizerId] != nil {
            result(true)
            return
        }

        let visualizer = Visualizer(track: processors.track,
                                    binaryMessenger: binaryMessenger!,
                                    bandCount: barCount,
                                    isCentered: isCentered,
                                    smoothTransition: smoothTransition,
                                    visualizerId: visualizerId)
        // Retain
        processors.visualizers[visualizerId] = visualizer

        result(true)
    }

    public func handleStopAudioVisualizer(args: [String: Any?], result: @escaping FlutterResult) {
        // let trackId = args["trackId"] as? String
        let visualizerId = args[visualizerIdKey] as? String

        guard let visualizerId else {
            result(FlutterError(code: visualizerIdKey, message: "\(visualizerIdKey) is required", details: nil))
            return
        }

        for processors in audioProcessors.values {
            processors.visualizers[visualizerId]?.stop()
            processors.visualizers.removeValue(forKey: visualizerId)
        }

        result(true)
    }

    public func parseAudioFormat(args: [String: Any?]) -> AVAudioFormat? {
        guard let commonFormatString = args[commonFormatKey] as? String,
              let sampleRate = args[sampleRateKey] as? Int,
              let channels = args[channelsKey] as? Int
        else {
            return nil
        }

        let commonFormat: AVAudioCommonFormat
        switch commonFormatString {
        case "float32":
            commonFormat = .pcmFormatFloat32
        case "int16":
            commonFormat = .pcmFormatInt16
        default:
            return nil
        }

        return AVAudioFormat(commonFormat: commonFormat,
                             sampleRate: Double(sampleRate),
                             channels: AVAudioChannelCount(channels),
                             interleaved: false)
    }

    public func handleStartAudioRenderer(args: [String: Any?], result: @escaping FlutterResult) {
        // Required params
        let trackId = args[trackIdKey] as? String
        let rendererId = args[rendererIdKey] as? String

        let formatMap = args[formatKey] as? [String: Any?]

        guard let formatMap else {
            result(FlutterError(code: formatKey, message: "\(formatKey) is required", details: nil))
            return
        }

        guard let format = parseAudioFormat(args: formatMap) else {
            result(FlutterError(code: formatKey, message: "Failed to parse format", details: nil))
            return
        }

        guard let trackId else {
            result(FlutterError(code: trackIdKey, message: "\(trackIdKey) is required", details: nil))
            return
        }

        guard let rendererId else {
            result(FlutterError(code: rendererIdKey, message: "\(rendererIdKey) is required", details: nil))
            return
        }

        guard let processors = audioProcessors(for: trackId) else {
            result(FlutterError(code: trackIdKey, message: "No such track", details: nil))
            return
        }

        // Already exists
        if processors.renderers[rendererId] != nil {
            result(true)
            return
        }

        let renderer = AudioRenderer(track: processors.track,
                                     binaryMessenger: binaryMessenger!,
                                     rendererId: rendererId,
                                     format: format)
        // Retain
        processors.renderers[rendererId] = renderer

        result(true)
    }

    public func handleStopAudioRenderer(args: [String: Any?], result: @escaping FlutterResult) {
        let rendererId = args[rendererIdKey] as? String

        guard let rendererId else {
            result(FlutterError(code: rendererIdKey, message: "\(rendererIdKey) is required", details: nil))
            return
        }

        for processors in audioProcessors.values {
            if let renderer = processors.renderers[rendererId] {
                renderer.detach()
                processors.renderers.removeValue(forKey: rendererId)
            }
        }

        result(true)
    }

    public func handleConfigureNativeAudio(args: [String: Any?], result: @escaping FlutterResult) {
        #if os(macOS)
        result(FlutterMethodNotImplemented)
        #else

        let configuration = RTCAudioSessionConfiguration.webRTC()

        // Category
        if let string = args["appleAudioCategory"] as? String,
           let category = categoryMap[string]
        {
            configuration.category = category.rawValue
        }

        // CategoryOptions
        if let strings = args["appleAudioCategoryOptions"] as? [String] {
            configuration.categoryOptions = categoryOptions(fromFlutter: strings)
        }

        // Mode
        if let string = args["appleAudioMode"] as? String,
           let mode = modeMap[string]
        {
            configuration.mode = mode.rawValue
        }

        // Cache the policy so the audio-engine delegate can (re)apply it on
        // engine lifecycle events. In automatic mode the delegate owns
        // activation timing (configure + activate on engine enable), so here we
        // only apply immediately if the engine is already running. Manual mode
        // applies immediately.
        guard let managementMode = (args["managementMode"] as? String).flatMap(LKAudioSessionManagementMode.init(rawValue:)) else {
            result(FlutterError(code: "configure", message: "Unknown audio session management mode", details: args["managementMode"] ?? nil))
            return
        }
        let automatic = managementMode.configuresSessionFromEngine
        let selectCategoryByEngineState = args["selectCategoryByEngineState"] as? Bool ?? false
        let forceSpeakerOutput = args["forceSpeakerOutput"] as? Bool ?? false
        audioEngineObserver?.updatePolicy(configuration,
                                          managementMode: managementMode,
                                          selectCategoryByEngineState: selectCategoryByEngineState,
                                          forceSpeakerOutput: forceSpeakerOutput)

        let shouldApplyNow = !automatic || (audioEngineObserver?.isSessionActive ?? false)
        guard shouldApplyNow else {
            result(true)
            return
        }

        // Apply through the observer so the category is resolved from the live
        // engine state (when category selection is enabled), matching what the
        // engine-lifecycle callbacks would apply.
        if let error = audioEngineObserver?.applyCachedConfiguration() {
            print("[LiveKit] Configure audio error: ", error)
            result(FlutterError(code: "configure", message: error.localizedDescription, details: nil))
        } else {
            result(true)
        }
        #endif
    }

    public func handleSetAppleAudioSessionManagementMode(args: [String: Any?], result: @escaping FlutterResult) {
        #if os(macOS)
        result(FlutterMethodNotImplemented)
        #else
        guard let mode = (args["mode"] as? String).flatMap(LKAudioSessionManagementMode.init(rawValue:)) else {
            result(FlutterError(code: "managementMode", message: "Unknown audio session management mode", details: args["mode"] ?? nil))
            return
        }
        audioEngineObserver?.setManagementMode(mode)
        result(true)
        #endif
    }

    public func handleDeactivateAppleAudioSession(result: @escaping FlutterResult) {
        #if os(macOS)
        result(FlutterMethodNotImplemented)
        #else
        // Not `observer?.deactivateSession() ?? ...`: a successful deactivation
        // returns nil, which would run the fallback and deactivate twice.
        let error: Error?
        if let audioEngineObserver {
            error = audioEngineObserver.deactivateSessionExplicitly()
        } else {
            error = LiveKitPlugin.deactivateAudioSession()
        }
        if let error {
            print("[LiveKit] Deactivate audio session error: ", error)
            result(FlutterError(code: "deactivateAudioSession", message: error.localizedDescription, details: nil))
        } else {
            result(true)
        }
        #endif
    }

    private static let processInfo = ProcessInfo()

    /// Returns os version as a string.
    /// format: `12.1`, `15.3.1`, `15.0.1`
    private static func osVersionString() -> String {
        let osVersion = processInfo.operatingSystemVersion
        var versions = [osVersion.majorVersion]
        if osVersion.minorVersion != 0 || osVersion.patchVersion != 0 {
            versions.append(osVersion.minorVersion)
        }
        if osVersion.patchVersion != 0 {
            versions.append(osVersion.patchVersion)
        }
        return versions.map { String($0) }.joined(separator: ".")
    }

    public func handleSetAudioProcessingOptions(args: [String: Any?], result: @escaping FlutterResult) {
        guard let trackId = args["trackId"] as? String else {
            result(FlutterError(code: "setAudioProcessingOptions", message: "trackId is required", details: nil))
            return
        }

        let webrtc = webrtcPlugin
        guard let localTrack = webrtc?.localTracks?[trackId] as? LocalAudioTrack,
              let audioTrack = localTrack.track() as? RTCAudioTrack
        else {
            result(FlutterError(code: "setAudioProcessingOptions", message: "track is not a local audio track", details: nil))
            return
        }

        let options = LiveKitPlugin.audioProcessingOptions(from: args)
        let processingResult = audioTrack.setAudioProcessingOptions(options)
        // Track-level requests reach the audio device module through the
        // sender, so the session observer has to be told separately -- but only
        // once the request actually governs the shared engine. A rejected
        // request leaves the previous processing in place (and Dart keeps the
        // previous track options), and a stored one is reapplied later by
        // whichever sender is active, so in both cases moving the session mode
        // now would point playback at a processing path that is not running.
        #if !os(macOS)
        if LKAudioSessionPolicyResolver.commitsExpectation(for: LiveKitPlugin.outcome(from: processingResult.code)),
           let adm = webrtc?.peerConnectionFactory?.audioDeviceModule
        {
            updateExpectedPlatformVoiceProcessing(from: args, adm: adm)
        }
        #endif
        result([
            "result": processingResult.isSuccess,
            "code": LiveKitPlugin.audioProcessingResultCodeString(processingResult.code),
            "message": processingResult.message,
        ])
    }

    // MARK: - Engine availability

    private static let engineAvailabilityLock = NSLock()
    private static var pendingEngineAvailability: RTCAudioEngineAvailability?

    /// Sets whether the WebRTC audio engine is allowed to run. This is the
    /// highest-priority gate over anything that may start the engine. Requests
    /// made while unavailable are honored once availability allows.
    ///
    /// Public native API so an AppDelegate can gate audio before the Flutter
    /// engine exists (e.g. a CallKit killed-state wake): when the audio device
    /// module is not created yet, the value is stored and applied at plugin
    /// registration, before any audio operation can start the engine.
    ///
    /// Returns `false` when the value was stored for deferred application,
    /// `true` when it was applied to the live audio device module.
    @objc @discardableResult
    public static func setEngineAvailability(isInputAvailable: Bool, isOutputAvailable: Bool) -> Bool {
        let availability = RTCAudioEngineAvailability(isInputAvailable: ObjCBool(isInputAvailable),
                                                      isOutputAvailable: ObjCBool(isOutputAvailable))
        engineAvailabilityLock.lock()
        pendingEngineAvailability = availability
        engineAvailabilityLock.unlock()

        guard let adm = FlutterWebRTCPlugin.sharedSingleton()?.peerConnectionFactory?.audioDeviceModule else {
            return false
        }
        return adm.setEngineAvailability(availability) == 0
    }

    private static func applyPendingEngineAvailabilityIfNeeded() {
        engineAvailabilityLock.lock()
        let pending = pendingEngineAvailability
        engineAvailabilityLock.unlock()
        guard let pending else { return }

        // The factory is created by the WebRTC initialize call, not on access, so this only applies the value
        // when another engine has already initialized WebRTC.
        guard let adm = FlutterWebRTCPlugin.sharedSingleton()?.peerConnectionFactory?.audioDeviceModule else {
            print("[LiveKit] engine availability pending but audio device module is unavailable")
            return
        }
        if adm.setEngineAvailability(pending) != 0 {
            print("[LiveKit] failed to apply pending engine availability")
        }
    }

    public func handleSetEngineAvailability(args: [String: Any?], result: @escaping FlutterResult) {
        let isInputAvailable = (args["isInputAvailable"] as? Bool) ?? true
        let isOutputAvailable = (args["isOutputAvailable"] as? Bool) ?? true

        // The audio device module exists once LiveKitClient.initialize has run.
        guard let adm = webrtcPlugin?.peerConnectionFactory?.audioDeviceModule else {
            result(FlutterError(code: "setEngineAvailability", message: "audio device module is unavailable", details: nil))
            return
        }

        let availability = RTCAudioEngineAvailability(isInputAvailable: ObjCBool(isInputAvailable),
                                                      isOutputAvailable: ObjCBool(isOutputAvailable))

        // Keep the pending value in sync so both the native static and this
        // channel path record the latest intent. A later plugin registration
        // (e.g. a second Flutter engine in the same process) re-applies the
        // pending value, so it must never lag behind a Dart-side update.
        LiveKitPlugin.engineAvailabilityLock.lock()
        LiveKitPlugin.pendingEngineAvailability = availability
        LiveKitPlugin.engineAvailabilityLock.unlock()

        // Availability changes can stop/start the engine, so keep that work
        // off the platform thread.
        DispatchQueue.global(qos: .userInitiated).async {
            let admResult = adm.setEngineAvailability(availability)
            DispatchQueue.main.async {
                if admResult == 0 {
                    result(nil)
                } else {
                    result(LiveKitPlugin.flutterError(forAudioEngineResult: admResult,
                                                      fallbackCode: "setEngineAvailability"))
                }
            }
        }
    }

    // MARK: - Microphone permission

    /// Ensures microphone access is granted before audio capture starts.
    ///
    /// The WebRTC audio device does not request microphone permission itself. It
    /// only checks it and fails with kAudioEngineErrorInsufficientDevicePermission,
    /// so requesting is the SDK's job. On iOS the request is only made while the
    /// app is active: while inactive or in the background the system defers the
    /// alert, and waiting on it would suspend the caller, and the publish queue
    /// behind it, for as long as the app stays there. Failing fast lets the next
    /// attempt prompt normally. macOS can present the prompt regardless.
    ///
    /// Method channel handlers run on the main thread, which UIApplication needs.
    public func handleEnsureMicrophoneAccess(result: @escaping FlutterResult) {
        // With engine input availability disabled (the CallKit flow, see
        // setEngineAvailability) the audio device module defers opening input
        // entirely and runs no permission check, so gating here would turn a
        // working background connect into a deviceAccessDenied failure. The
        // last-set value is tracked by both the channel and native static
        // paths, so it covers gating done before the Flutter engine exists.
        LiveKitPlugin.engineAvailabilityLock.lock()
        let pendingAvailability = LiveKitPlugin.pendingEngineAvailability
        LiveKitPlugin.engineAvailabilityLock.unlock()
        if let pendingAvailability, !pendingAvailability.isInputAvailable.boolValue {
            result(nil)
            return
        }

        let denied = { (message: String) in
            result(FlutterError(code: LiveKitPlugin.deviceAccessDeniedErrorCode, message: message, details: nil))
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            result(nil)
        case .notDetermined:
            #if !os(macOS)
            guard UIApplication.shared.applicationState == .active else {
                denied("Microphone permission could not be requested because the app is not in the foreground. Request it while the app is active before enabling recording.")
                return
            }
            #endif
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    if granted {
                        result(nil)
                    } else {
                        denied("Microphone permission was denied.")
                    }
                }
            }
        case .denied, .restricted:
            denied("Microphone permission is not granted.")
        @unknown default:
            denied("Microphone permission is not granted.")
        }
    }

    // MARK: - Microphone mute mode

    static func muteModeString(_ mode: RTCAudioEngineMuteMode) -> String {
        switch mode {
        case .voiceProcessing: return "voiceProcessing"
        case .restartEngine: return "restart"
        case .inputMixer: return "inputMixer"
        default: return "unknown"
        }
    }

    static func muteMode(from string: String) -> RTCAudioEngineMuteMode {
        switch string {
        case "voiceProcessing": return .voiceProcessing
        case "restart": return .restartEngine
        case "inputMixer": return .inputMixer
        default: return .unknown
        }
    }

    public func handleSetMicrophoneMuteMode(args: [String: Any?], result: @escaping FlutterResult) {
        let modeString = args["mode"] as? String ?? ""
        let mode = LiveKitPlugin.muteMode(from: modeString)
        if mode == .unknown {
            result(FlutterError(code: "setMicrophoneMuteMode", message: "invalid mute mode: \(modeString)", details: nil))
            return
        }

        guard let adm = webrtcPlugin?.peerConnectionFactory?.audioDeviceModule else {
            result(FlutterError(code: "setMicrophoneMuteMode", message: "audio device module is unavailable", details: nil))
            return
        }

        // Changing the mode while muted can rebuild the audio engine, so keep
        // that work off the platform thread.
        DispatchQueue.global(qos: .userInitiated).async {
            let admResult = adm.setMuteMode(mode)
            DispatchQueue.main.async {
                if admResult == 0 {
                    result(nil)
                } else {
                    // A mute-mode change can rebuild the engine and hit the same
                    // permission / audio session checks as a recording start.
                    result(LiveKitPlugin.flutterError(forAudioEngineResult: admResult,
                                                      fallbackCode: "setMicrophoneMuteMode"))
                }
            }
        }
    }

    public func handleGetMicrophoneMuteMode(result: @escaping FlutterResult) {
        guard let adm = webrtcPlugin?.peerConnectionFactory?.audioDeviceModule else {
            result(FlutterError(code: "getMicrophoneMuteMode", message: "audio device module is unavailable", details: nil))
            return
        }
        result(LiveKitPlugin.muteModeString(adm.muteMode))
    }

    public func handleStartLocalRecording(args: [String: Any?], result: @escaping FlutterResult) {
        guard let adm = webrtcPlugin?.peerConnectionFactory?.audioDeviceModule else {
            result(FlutterError(code: "rejectedPlatformUnavailable", message: "audio device module is unavailable", details: nil))
            return
        }

        let options = LiveKitPlugin.audioProcessingOptions(from: args)
        // Before the engine transition: the session is configured from inside
        // it, and the chat modes are only correct when Apple voice processing
        // is what the capture actually resolves to.
        #if !os(macOS)
        updateExpectedPlatformVoiceProcessing(from: args, adm: adm)
        #endif
        DispatchQueue.global(qos: .userInitiated).async {
            let admResult = adm.initAndStartRecording(audioProcessingOptions: options)
            DispatchQueue.main.async {
                if admResult == 0 {
                    result(nil)
                } else {
                    // Permission and audio session failures get their own codes so
                    // Dart does not report them as audio processing failures.
                    result(LiveKitPlugin.flutterError(forAudioEngineResult: admResult,
                                                      fallbackCode: "applyFailed"))
                }
            }
        }
    }

    public func handleStopLocalRecording(result: @escaping FlutterResult) {
        guard let adm = webrtcPlugin?.peerConnectionFactory?.audioDeviceModule else {
            result(FlutterError(code: "stopLocalRecording", message: "audio device module is unavailable", details: nil))
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let admResult = adm.stopRecording()
            DispatchQueue.main.async {
                if admResult == 0 {
                    result(nil)
                } else {
                    result(LiveKitPlugin.flutterError(forAudioEngineResult: admResult,
                                                      fallbackCode: "stopLocalRecording"))
                }
            }
        }
    }

    static func audioProcessingOptions(from args: [String: Any?]) -> RTCAudioProcessingOptions {
        RTCAudioProcessingOptions(
            echoCancellationOptions: RTCAudioProcessingComponentOptions(
                enabled: (args["echoCancellation"] as? Bool) ?? true,
                mode: LiveKitPlugin.audioProcessingMode(from: args["echoCancellationMode"] as? String)
            ),
            noiseSuppressionOptions: RTCAudioProcessingComponentOptions(
                enabled: (args["noiseSuppression"] as? Bool) ?? true,
                mode: LiveKitPlugin.audioProcessingMode(from: args["noiseSuppressionMode"] as? String)
            ),
            autoGainControlOptions: RTCAudioProcessingComponentOptions(
                enabled: (args["autoGainControl"] as? Bool) ?? true,
                mode: LiveKitPlugin.audioProcessingMode(from: args["autoGainControlMode"] as? String)
            ),
            highPassFilterOptions: RTCAudioProcessingComponentOptions(
                enabled: (args["highPassFilter"] as? Bool) ?? false,
                mode: LiveKitPlugin.audioProcessingMode(from: args["highPassFilterMode"] as? String)
            )
        )
    }

    static func audioProcessingMode(from string: String?) -> RTCAudioProcessingMode {
        switch string {
        case "platform": return .platform
        case "software": return .software
        default: return .automatic
        }
    }

    /// Whether the given capture options resolve to Apple's Voice Processing
    /// I/O. AEC and NS are coupled through VPIO, so the platform path needs
    /// both enabled and neither forced to software, matching how the audio
    /// device module resolves the same options.
    static func requestsPlatformEchoNoisePath(from args: [String: Any?]) -> Bool {
        LKAudioSessionPolicyResolver.requestsPlatformEchoNoisePath(
            echoCancellationEnabled: (args["echoCancellation"] as? Bool) ?? true,
            echoCancellationForcesSoftware: audioProcessingMode(from: args["echoCancellationMode"] as? String) == .software,
            noiseSuppressionEnabled: (args["noiseSuppression"] as? Bool) ?? true,
            noiseSuppressionForcesSoftware: audioProcessingMode(from: args["noiseSuppressionMode"] as? String) == .software
        )
    }

    /// Tells the session observer which voice processing implementation the
    /// capture described by `args` resolves to. The session category and mode
    /// are configured during the engine transition, before the audio device
    /// module commits its own decision, so the expectation has to be pushed up
    /// front.
    #if !os(macOS)
    private func updateExpectedPlatformVoiceProcessing(from args: [String: Any?],
                                                       adm: RTCAudioDeviceModule)
    {
        let expected = LiveKitPlugin.requestsPlatformEchoNoisePath(from: args) && adm.isPlatformVoiceProcessingAllowed
        // Best-effort on the capture path: the engine transition that follows
        // applies the session from this expectation anyway, so a failure here
        // does not need to abort the capture.
        // Bound through a `let` rather than optional chaining: chaining a method
        // that already returns `Error?` yields `Error??`, which `if let` would
        // unwrap to a non-nil `Error?` on success.
        guard let audioEngineObserver else { return }
        if let error = audioEngineObserver.setPlatformVoiceProcessingExpected(expected) {
            print("[LiveKit] audio session not reconfigured for the capture's voice processing yet: \(error)")
        }
    }
    #endif

    /// Maps the WebRTC result code onto the platform-free outcome the policy
    /// resolver reasons about. Anything that is not applied or stored refused
    /// the request, so the previous processing is what keeps running.
    static func outcome(from code: RTCAudioProcessingOptionsResultCode) -> LKAudioProcessingRequestOutcome {
        switch code {
        case .applied: return .applied
        case .stored: return .stored
        default: return .rejected
        }
    }

    static func audioProcessingResultCodeString(_ code: RTCAudioProcessingOptionsResultCode) -> String {
        switch code {
        case .applied: return "applied"
        case .stored: return "stored"
        case .rejectedRemoteTrack: return "unknown"
        case .rejectedInvalidCombination: return "rejectedInvalidCombination"
        case .rejectedPlatformUnavailable: return "rejectedPlatformUnavailable"
        case .applyFailed: return "applyFailed"
        @unknown default: return "unknown"
        }
    }

    public func handleGetPlatformVoiceProcessingAllowed(result: @escaping FlutterResult) {
        guard let adm = webrtcPlugin?.peerConnectionFactory?.audioDeviceModule else {
            result(FlutterError(code: "rejectedPlatformUnavailable",
                                message: "audio device module is unavailable",
                                details: nil))
            return
        }
        result(adm.isPlatformVoiceProcessingAllowed)
    }

    public func handleSetPlatformVoiceProcessingAllowed(args: [String: Any?], result: @escaping FlutterResult) {
        guard let allowed = args["allowed"] as? Bool else {
            result(FlutterError(code: "setPlatformVoiceProcessingAllowed", message: "allowed is required", details: nil))
            return
        }
        guard let adm = webrtcPlugin?.peerConnectionFactory?.audioDeviceModule else {
            result(FlutterError(code: "rejectedPlatformUnavailable",
                                message: "audio device module is unavailable",
                                details: nil))
            return
        }

        let admResult = adm.setPlatformVoiceProcessingAllowed(allowed)
        guard admResult == 0 else {
            result(LiveKitPlugin.flutterError(forAudioEngineResult: admResult,
                                              fallbackCode: "setPlatformVoiceProcessingAllowed"))
            return
        }
        #if !os(macOS)
        // Disallowing tears down any requested VPIO path and makes every future
        // capture resolve to software, so the session must drop the chat-mode
        // expectation now. Re-allowing does not enable VPIO by itself — the next
        // capture's options decide — so that case is left to the capture path.
        if !allowed, let observer = audioEngineObserver,
           let error = observer.setPlatformVoiceProcessingExpected(false)
        {
            // The device module policy did change, so this is a partial result:
            // reporting success would tell the app it had media loudness while
            // playback is still on a chat mode with no VPIO to compensate it.
            result(FlutterError(code: "audioSessionConfigureFailed",
                                message: "Platform voice processing was disallowed, but the audio session "
                                    + "could not be reconfigured for it: \(error.localizedDescription)",
                                details: nil))
            return
        }
        #endif
        result(nil)
    }

    public func handleGetAudioProcessingState(result: @escaping FlutterResult) {
        guard let factory = webrtcPlugin?.peerConnectionFactory else {
            result(nil)
            return
        }
        result(LiveKitPlugin.toMap(state: factory.audioProcessingState))
    }

    static func audioProcessingModeString(_ mode: RTCAudioProcessingMode) -> String {
        switch mode {
        case .platform: return "platform"
        case .software: return "software"
        default: return "auto"
        }
    }

    static func audioProcessingImplementationString(_ implementation: RTCAudioProcessingImplementation) -> String {
        switch implementation {
        case .disabled: return "disabled"
        case .software: return "software"
        case .platform: return "platform"
        case .softwareAndPlatform: return "softwareAndPlatform"
        default: return "unknown"
        }
    }

    static func toMap(component state: RTCAudioProcessingComponentState) -> [String: Any] {
        var map: [String: Any] = [
            "isSoftwareResolved": state.isSoftwareResolved,
            "isSoftwareActive": state.isSoftwareActive,
            "isPlatformAvailable": state.isPlatformAvailable,
            "isPlatformResolved": state.isPlatformResolved,
            "isPlatformActive": state.isPlatformActive,
            "effective": audioProcessingImplementationString(state.effective),
        ]
        if let requested = state.requested {
            map["requested"] = [
                "enabled": requested.isEnabled,
                "mode": audioProcessingModeString(requested.mode),
            ]
        }
        return map
    }

    static func toMap(state: RTCAudioProcessingState) -> [String: Any] {
        [
            "hasAudioProcessingModule": state.hasAudioProcessingModule,
            "echoCancellation": toMap(component: state.echoCancellation),
            "noiseSuppression": toMap(component: state.noiseSuppression),
            "autoGainControl": toMap(component: state.autoGainControl),
            "highPassFilter": toMap(component: state.highPassFilter),
        ]
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any?] else {
            print("[LiveKit] arguments must be a dictionary")
            result(FlutterMethodNotImplemented)
            return
        }

        switch call.method {
        case "configureNativeAudio":
            handleConfigureNativeAudio(args: args, result: result)
        case "setAppleAudioSessionManagementMode":
            handleSetAppleAudioSessionManagementMode(args: args, result: result)
        case "deactivateAppleAudioSession":
            handleDeactivateAppleAudioSession(result: result)
        case "startVisualizer":
            handleStartAudioVisualizer(args: args, result: result)
        case "stopVisualizer":
            handleStopAudioVisualizer(args: args, result: result)
        case "startAudioRenderer":
            handleStartAudioRenderer(args: args, result: result)
        case "stopAudioRenderer":
            handleStopAudioRenderer(args: args, result: result)
        case "setMicrophoneMuteMode":
            handleSetMicrophoneMuteMode(args: args, result: result)
        case "getMicrophoneMuteMode":
            handleGetMicrophoneMuteMode(result: result)
        case "startLocalRecording":
            handleStartLocalRecording(args: args, result: result)
        case "stopLocalRecording":
            handleStopLocalRecording(result: result)
        case "setEngineAvailability":
            handleSetEngineAvailability(args: args, result: result)
        case "ensureMicrophoneAccess":
            handleEnsureMicrophoneAccess(result: result)
        case "setAudioProcessingOptions":
            handleSetAudioProcessingOptions(args: args, result: result)
        case "isPlatformVoiceProcessingAllowed":
            handleGetPlatformVoiceProcessingAllowed(result: result)
        case "setPlatformVoiceProcessingAllowed":
            handleSetPlatformVoiceProcessingAllowed(args: args, result: result)
        case "getAudioProcessingState":
            handleGetAudioProcessingState(result: result)
        case "osVersionString":
            result(LiveKitPlugin.osVersionString())
        #if os(iOS)
        case "broadcastRequestActivation":
            BroadcastManager.shared.requestActivation()
            result(true)
        case "broadcastRequestStop":
            BroadcastManager.shared.requestStop()
            result(true)
        #endif
        default:
            print("[LiveKit] method not found: ", call.method)
            result(FlutterMethodNotImplemented)
        }
    }
}

extension LiveKitPlugin {
    /// SDK-side audio engine error code (mirrors client-sdk-swift): returned
    /// from a delegate callback when the audio session cannot be configured.
    /// From a setup hook (`willEnableEngine`) it makes WebRTC roll the engine
    /// operation back. From a teardown hook (`didDisableEngine`) WebRTC only
    /// logs it and the operation completes.
    static let kAudioEngineErrorFailedToConfigureAudioSession = -4100

    /// Error codes originating from the WebRTC AudioEngineDevice. Keep in sync
    /// with `audio_engine_device.h` in the webrtc-sdk fork.
    static let kAudioEngineErrorInsufficientDevicePermission = -9000
    static let kAudioEngineErrorAudioSessionInvalidCategory = -9001

    /// FlutterError code for missing microphone permission. Dart maps it to
    /// TrackCreateException (see audio_engine_error.dart).
    static let deviceAccessDeniedErrorCode = "deviceAccessDenied"

    /// Maps a non-zero audio device module result to a `FlutterError` whose code
    /// the Dart side can act on. Codes with a known cause get their own error
    /// code, mirroring client-sdk-swift's `checkAdmResult`. Anything else falls
    /// back to `fallbackCode` with the raw value in the message.
    static func flutterError(forAudioEngineResult result: Int, fallbackCode: String) -> FlutterError {
        switch result {
        case kAudioEngineErrorInsufficientDevicePermission:
            return FlutterError(code: deviceAccessDeniedErrorCode,
                                message: "Microphone permission is not granted (audio engine error \(result))",
                                details: result)
        case kAudioEngineErrorAudioSessionInvalidCategory:
            return FlutterError(code: "audioSessionInvalidCategory",
                                message: "Audio session category does not support recording (audio engine error \(result))",
                                details: result)
        case kAudioEngineErrorFailedToConfigureAudioSession:
            return FlutterError(code: "audioSessionConfigureFailed",
                                message: "Failed to configure the audio session (audio engine error \(result))",
                                details: result)
        default:
            return FlutterError(code: fallbackCode,
                                message: "Audio engine returned error code: \(result)",
                                details: result)
        }
    }
}

#if !os(macOS)
@available(iOS 13.0, *)
extension LiveKitPlugin {
    /// Applies an `RTCAudioSessionConfiguration` to the shared `RTCAudioSession`.
    /// The caller holds the session's configuration lock.
    ///
    /// `RTCAudioSession` counts every activation and only releases the session
    /// when the last one is given back, so this plugin holds at most one.
    /// `holdsActivation` says whether it holds it now. `ownsActivation` is false
    /// when an external call system activates the session, and then this only
    /// configures.
    ///
    /// Returns the thrown error, if any, and whether the activation is held
    /// afterwards. The two are independent: the configuration can fail after
    /// the session was activated.
    static func applyAudioSessionConfiguration(_ configuration: RTCAudioSessionConfiguration,
                                               forceSpeakerOutput: Bool,
                                               ownsActivation: Bool,
                                               holdsActivation: Bool,
                                               lockedSession rtcSession: RTCAudioSession) -> (error: Error?, holdsActivation: Bool) {
        let activate = LKAudioSessionPolicyResolver.requestsActivation(ownsActivation: ownsActivation,
                                                                       holdsActivation: holdsActivation,
                                                                       isSessionActive: rtcSession.isActive)
        // This plugin's activations only change under the configuration lock,
        // so the count tells whether a requested one was taken.
        let activationsBefore = Int(rtcSession.activationCount)
        func settle() -> Bool {
            let settlement = LKAudioSessionPolicyResolver.settleActivation(
                requested: activate,
                heldBefore: holdsActivation,
                activationsBefore: activationsBefore,
                activationsAfter: Int(rtcSession.activationCount)
            )
            if settlement.givesOneBack {
                // The count is above one here, so this only lowers it and the
                // session stays active.
                try? rtcSession.setActive(false)
            }
            return settlement.holdsActivation
        }
        do {
            if activate {
                try rtcSession.setConfiguration(configuration, active: true)
            } else {
                // Configure-only variant. setConfiguration(_:active:) always
                // forwards its active flag to setActive, so passing false here
                // would deactivate the session an external call system just
                // activated, and passing true again would take a second
                // activation.
                try rtcSession.setConfiguration(configuration)
            }
            // overrideOutputAudioPort hard-routes to the speaker even over a
            // connected headset. Plain speaker preference is expressed by the
            // selected audio mode/category options, so clear any stale hard
            // override unless the app explicitly forced speaker output.
            // Only valid for the playAndRecord category. Applied regardless of
            // who owns activation, since under an external call system the
            // session is active during a call even though this plugin never
            // activates it.
            if configuration.category == AVAudioSession.Category.playAndRecord.rawValue {
                do {
                    try rtcSession.overrideOutputAudioPort(forceSpeakerOutput ? .speaker : .none)
                } catch {
                    // Before the external call system activates the session the
                    // override can fail. Tolerate it, the configuration itself
                    // succeeded and the override is re-applied on the next
                    // engine lifecycle event.
                    guard !ownsActivation else { throw error }
                    print("[LiveKit] overrideOutputAudioPort skipped, session not active yet: \(error)")
                }
            }
            return (nil, settle())
        } catch {
            return (error, settle())
        }
    }

    /// Deactivates the shared `RTCAudioSession`. Returns `nil` on success.
    static func deactivateAudioSession() -> Error? {
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.lockForConfiguration()
        defer { rtcSession.unlockForConfiguration() }
        return deactivate(lockedSession: rtcSession)
    }

    /// The caller holds the session's configuration lock.
    static func deactivate(lockedSession rtcSession: RTCAudioSession) -> Error? {
        do {
            try rtcSession.setActive(false)
            return nil
        } catch {
            return error
        }
    }
}
#endif

/// Receives the WebRTC audio device module's engine-lifecycle callbacks and,
/// on iOS, drives the audio session: configure + activate when the engine
/// enables, deactivate when it disables. Replaces the old track-counting
/// trigger. On macOS there is no `AVAudioSession`, so it only surfaces engine
/// state to Dart (keeping engine state the single source of truth there too).
///
/// The engine-lifecycle methods are invoked synchronously on WebRTC's worker
/// thread, and the engine blocks on the return value, so the session work
/// here is synchronous and never calls back into the audio device module.
/// Non-zero from a setup hook (`willEnableEngine`) rolls the operation back,
/// and from a teardown hook (`didDisableEngine`) it is only logged. The Dart
/// notification is dispatched asynchronously and is purely informational. It
/// never blocks the engine.
@available(iOS 13.0, macOS 10.15, *)
class LKAudioEngineObserver: NSObject, RTCAudioDeviceModuleDelegate {
    private let lock = NSLock()
    private weak var channel: FlutterMethodChannel?

    #if !os(macOS)
    // Policy pushed from Dart, if any. It is an override: when nothing has been
    // pushed yet (recording before the room connects, or an engine start driven
    // from native before the Flutter side exists) the observer resolves a
    // built-in preset from engine state instead, so the engine never enables
    // against the app-default soloAmbient category. Mirrors the Swift SDK's
    // AudioSessionEngineObserver, which derives the session from engine state
    // alone.
    private var cachedConfiguration: RTCAudioSessionConfiguration?
    // When true, the category is chosen from the live engine state at apply time
    // (playAndRecord while recording, playback for playout-only) rather than
    // taken from the pushed config. This is what keeps the category correct as
    // recording/playout come and go. The pushed config still supplies the mode,
    // options and speaker preference. False for an explicit per-platform
    // override or manual mode, where the config is applied verbatim.
    private var selectCategoryByEngineState = false
    private var forceSpeakerOutput = false
    // Under an external call system (CallKit) configurations are applied
    // without activating, and the session is never deactivated from engine
    // lifecycle. CallKit activates/deactivates.
    private var managementMode = LKAudioSessionManagementMode.automatic
    // True when cached policy changes should apply immediately. This includes
    // an engine already running under manual mode, because switching back to
    // automatic should configure the live session without waiting for another
    // engine lifecycle event.
    private var sessionActive = false
    // True while this plugin holds its one activation of the shared
    // RTCAudioSession. Reconfiguring while it is held must not activate again:
    // RTCAudioSession counts activations, and the single deactivation at a
    // full stop only releases the session when the count is back at one.
    // Guarded by the RTCAudioSession configuration lock, not by `lock`. See
    // withActivationLock.
    private var holdsActivation = false
    // Last recording state seen, so an immediate re-apply (e.g. speaker toggle
    // while the engine is running) can resolve the category from current state.
    private var lastIsRecordingEnabled = false
    // Whether the next capture is expected to run through Apple's Voice
    // Processing I/O. Pushed before the engine transition starts, since the
    // session is configured during that transition and the audio device module
    // has not committed its decision yet. Only the chat modes get iOS's
    // call-tuned output gain, which VPIO compensates for, so this selects
    // between the chat and media session modes.
    private var isPlatformVoiceProcessingExpected = true
    // True while the live session does not yet reflect the expectation above.
    // Sticky until a configuration succeeds, so repeating a request after a
    // failed one actually reapplies instead of reporting success against a
    // session still in the old mode.
    private var needsVoiceProcessingSessionUpdate = false
    // Sticky: true once recording engaged, cleared when the engine stops
    // entirely. Keeps playAndRecord across mute toggles instead of flipping the
    // category (and tearing down VPIO with it) on every toggle.
    private var hasRecorded = false
    #endif

    init(channel: FlutterMethodChannel) {
        self.channel = channel
        super.init()
    }

    /// Rebinds Dart notifications to the given channel. Called on every plugin
    /// registration, since the observer itself outlives registrations.
    func updateChannel(_ channel: FlutterMethodChannel) {
        lock.lock()
        self.channel = channel
        lock.unlock()
    }

    #if !os(macOS)
    var isSessionActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return sessionActive
    }

    func setManagementMode(_ mode: LKAudioSessionManagementMode) {
        lock.lock()
        managementMode = mode
        lock.unlock()
    }

    /// Stores the audio session policy pushed from Dart. Pure cache, where the
    /// delegate callbacks apply it. Callers decide whether to apply immediately.
    func updatePolicy(_ configuration: RTCAudioSessionConfiguration,
                      managementMode: LKAudioSessionManagementMode,
                      selectCategoryByEngineState: Bool,
                      forceSpeakerOutput: Bool) {
        let cachedConfiguration = copyConfiguration(configuration)
        lock.lock()
        self.cachedConfiguration = cachedConfiguration
        self.managementMode = managementMode
        self.selectCategoryByEngineState = selectCategoryByEngineState
        self.forceSpeakerOutput = forceSpeakerOutput
        lock.unlock()
    }

    /// Applies the cached configuration immediately, resolving the category from
    /// the last known engine state when category selection is enabled. Used for
    /// manual mode and for re-applying while the engine is already running.
    func applyCachedConfiguration() -> Error? {
        lock.lock()
        let resolved = effectiveConfigurationLocked(isRecordingEnabled: lastIsRecordingEnabled)
        let forceSpeakerOutput = self.forceSpeakerOutput
        let ownsActivation = managementMode.ownsActivation
        let followsEngine = managementMode.configuresSessionFromEngine
        lock.unlock()
        guard let resolved else { return nil }
        return apply(resolved.configuration,
                     forceSpeakerOutput: forceSpeakerOutput,
                     ownsActivation: ownsActivation,
                     onlyWhileEngineEnabled: followsEngine)
    }

    /// Runs `body` under the session's configuration lock. Every read and
    /// write of `holdsActivation` goes through here, together with the
    /// activation or deactivation it belongs to. An apply on the audio thread
    /// and a release from the app then cannot interleave: the second one sees
    /// the count and `holdsActivation` the first one left.
    ///
    /// The lock is not recursive, and `lock` must not be held when calling.
    private func withActivationLock<T>(_ body: (RTCAudioSession) -> T) -> T {
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.lockForConfiguration()
        defer { rtcSession.unlockForConfiguration() }
        return body(rtcSession)
    }

    /// Applies a configuration, taking this plugin's activation when it owns
    /// activation and does not hold one, or holds one for a session that went
    /// inactive.
    ///
    /// `onlyWhileEngineEnabled` is for a policy push outside manual mode. The
    /// caller saw a running engine before it got the lock, and a full stop can
    /// have come first. The engine state is read again under the lock, so the
    /// push does not activate a session with no engine behind it. The policy
    /// stays cached for the next engine enable.
    ///
    /// `isFatalEnableFromIdle` is for an engine enable from idle whose failure
    /// rejects the start. No disable follows a rejected start, so an
    /// activation this call took is given back before the lock is released.
    /// One that was held before stays: it belongs to an earlier explicit
    /// configuration from the app.
    private func apply(_ configuration: RTCAudioSessionConfiguration,
                       forceSpeakerOutput: Bool,
                       ownsActivation: Bool,
                       onlyWhileEngineEnabled: Bool = false,
                       isFatalEnableFromIdle: Bool = false) -> Error? {
        withActivationLock { rtcSession in
            guard LKAudioSessionPolicyResolver.appliesPolicyPush(followsEngine: onlyWhileEngineEnabled,
                                                                 isEngineEnabled: isSessionActive)
            else { return nil }
            let heldBefore = holdsActivation
            let outcome = LiveKitPlugin.applyAudioSessionConfiguration(configuration,
                                                                     forceSpeakerOutput: forceSpeakerOutput,
                                                                     ownsActivation: ownsActivation,
                                                                     holdsActivation: heldBefore,
                                                                     lockedSession: rtcSession)
            holdsActivation = outcome.holdsActivation
            if outcome.error != nil,
               LKAudioSessionPolicyResolver.givesActivationBackAfterFailedEnable(
                   isFatalEnableFromIdle: isFatalEnableFromIdle,
                   heldBefore: heldBefore,
                   holdsAfter: outcome.holdsActivation
               )
            {
                holdsActivation = false
                if let error = LiveKitPlugin.deactivate(lockedSession: rtcSession) {
                    print("[LiveKit] AudioEngine: failed to deactivate audio session after a rejected start: \(error)")
                }
            }
            return outcome.error
        }
    }

    /// Gives this plugin's activation back at a full stop, when it holds one.
    /// `RTCAudioSession` drops it whether or not deactivating the session
    /// succeeds, so it is no longer held either way.
    ///
    /// The engine is marked idle under the same lock, so a policy push that
    /// waited for it sees the stop.
    func deactivateSession() -> Error? {
        withActivationLock { rtcSession in
            lock.lock()
            sessionActive = false
            lock.unlock()
            let holds = holdsActivation
            holdsActivation = false
            guard LKAudioSessionPolicyResolver.givesActivationBackAtFullStop(holdsActivation: holds) else { return nil }
            return LiveKitPlugin.deactivate(lockedSession: rtcSession)
        }
    }

    /// An explicit deactivation from the app. It also reaches the session when
    /// this plugin holds nothing but another activation is counted. The count
    /// is read under the lock, so an activation still in flight is counted
    /// before this decides.
    func deactivateSessionExplicitly() -> Error? {
        withActivationLock { rtcSession in
            let holds = holdsActivation
            holdsActivation = false
            guard LKAudioSessionPolicyResolver.forwardsExplicitDeactivation(holdsActivation: holds,
                                                                            activations: Int(rtcSession.activationCount))
            else { return nil }
            return LiveKitPlugin.deactivate(lockedSession: rtcSession)
        }
    }

    private func applyManagedConfiguration(isRecordingEnabled: Bool, isEnableFromIdle: Bool = false) -> Error? {
        lock.lock()
        let shouldManageSession = managementMode.configuresSessionFromEngine
        let resolved = effectiveConfigurationLocked(isRecordingEnabled: isRecordingEnabled)
        let forceSpeakerOutput = self.forceSpeakerOutput
        let ownsActivation = managementMode.ownsActivation
        let appliedExpectation = isPlatformVoiceProcessingExpected
        lock.unlock()

        guard shouldManageSession, let resolved else { return nil }
        // A failed default preset does not reject the start, see below.
        guard let error = apply(resolved.configuration,
                                forceSpeakerOutput: forceSpeakerOutput,
                                ownsActivation: ownsActivation,
                                isFatalEnableFromIdle: isEnableFromIdle && !resolved.isDefaultPreset)
        else {
            // The engine transition reconciled the session, so an expectation
            // still waiting on a configuration is now satisfied.
            settleVoiceProcessingSessionUpdate(for: appliedExpectation)
            return nil
        }
        // The built-in preset is best-effort: before it existed, engine starts
        // with nothing pushed proceeded against whatever session the app had,
        // and the ADM's own pre-enable checks still gate recording on an
        // unsuitable category. Only a policy the app actually pushed aborts
        // the engine operation when it cannot be applied.
        if resolved.isDefaultPreset {
            print("[LiveKit] AudioEngine: default audio session preset not applied, continuing: \(error)")
            return nil
        }
        return error
    }

    private func recordEngineState(isPlayoutEnabled: Bool, isRecordingEnabled: Bool) {
        lock.lock()
        lastIsRecordingEnabled = isRecordingEnabled
        hasRecorded = LKAudioSessionPolicyResolver.stickyHasRecorded(
            previous: hasRecorded,
            isPlayoutEnabled: isPlayoutEnabled,
            isRecordingEnabled: isRecordingEnabled
        )
        sessionActive = isPlayoutEnabled || isRecordingEnabled
        lock.unlock()
    }

    /// Records which voice processing implementation the next capture resolves
    /// to. Applied immediately when the session is already live, so a runtime
    /// options change on a capturing track moves the session mode with it.
    ///
    /// Returns the session configuration error, if applying it failed. The
    /// expectation is still recorded in that case: it describes the capture, not
    /// the session, and the next engine lifecycle event reconciles the session
    /// from it. Callers that promised the caller a loudness policy should
    /// surface the error rather than report success.
    @discardableResult
    func setPlatformVoiceProcessingExpected(_ expected: Bool) -> Error? {
        lock.lock()
        let update = LKAudioSessionPolicyResolver.voiceProcessingSessionUpdate(
            expectationChanged: isPlatformVoiceProcessingExpected != expected,
            isUpdatePending: needsVoiceProcessingSessionUpdate,
            isAutomaticManagementEnabled: managementMode.configuresSessionFromEngine,
            isSessionActive: sessionActive
        )
        isPlatformVoiceProcessingExpected = expected
        needsVoiceProcessingSessionUpdate = update.isPending
        lock.unlock()

        guard update.shouldApplyNow else { return nil }
        if let error = applyCachedConfiguration() { return error }
        settleVoiceProcessingSessionUpdate(for: expected)
        return nil
    }

    /// Marks the session as reflecting `expected`, unless a newer expectation
    /// landed while the session was being configured — clearing the flag for
    /// that one would strand it.
    private func settleVoiceProcessingSessionUpdate(for expected: Bool) {
        lock.lock()
        if isPlatformVoiceProcessingExpected == expected {
            needsVoiceProcessingSessionUpdate = false
        }
        lock.unlock()
    }

    /// Resolves the configuration to apply for a given engine state. Must be
    /// called with `lock` held.
    ///
    /// When category selection is disabled (explicit Apple override or manual
    /// mode) the pushed config is applied verbatim. When enabled, recording
    /// uses the pushed config (resolved as a playAndRecord policy by Dart),
    /// while playout-only uses a coherent playback policy: flipping only the
    /// category would leave playAndRecord-only mode/options (e.g. videoChat,
    /// allowBluetooth) that are invalid for the playback category. Mirrors the
    /// Swift SDK's `.playback` preset (playback + spokenAudio + mixWithOthers).
    ///
    /// playAndRecord stays selected until the engine stops (`hasRecorded`), so
    /// muting the microphone no longer flips the category back: a mid-session
    /// category change tears down Apple's Voice Processing I/O, and it also
    /// moved playback between iOS's media and call volume registers on every
    /// mute toggle.
    ///
    /// With no pushed config and automatic management on, the built-in
    /// recording preset stands in for the Dart policy, so the result is the
    /// same as if the default policy had been pushed. Returns `nil` only in
    /// manual mode with nothing pushed, where the app owns the session.
    private func effectiveConfigurationLocked(isRecordingEnabled: Bool)
        -> (configuration: RTCAudioSessionConfiguration, isDefaultPreset: Bool)?
    {
        let usesDefaultPreset = cachedConfiguration == nil
        guard let configuration = cachedConfiguration
            ?? (managementMode.configuresSessionFromEngine ? defaultRecordingConfigurationLocked() : nil)
        else { return nil }

        // The default preset is always resolved by engine state, like the Dart
        // automatic-mode push it stands in for. The decision itself lives in
        // LKAudioSessionPolicyResolver so the state matrix stays unit testable;
        // only the mapping onto AVAudioSession values happens here.
        switch LKAudioSessionPolicyResolver.decision(
            resolvesByEngineState: usesDefaultPreset || selectCategoryByEngineState,
            isRecordingEnabled: isRecordingEnabled,
            hasRecorded: hasRecorded,
            isPlatformVoiceProcessingExpected: isPlatformVoiceProcessingExpected
        ) {
        case .pushedVerbatim:
            return (configuration, usesDefaultPreset)

        case .playbackPreset:
            let playback = copyConfiguration(configuration)
            playback.category = AVAudioSession.Category.playback.rawValue
            playback.categoryOptions = [.mixWithOthers]
            playback.mode = AVAudioSession.Mode.spokenAudio.rawValue
            return (playback, usesDefaultPreset)

        case .recordingMediaMode:
            // Keep the category and options and drop only the chat mode. The
            // speaker route then comes from defaultToSpeaker, which the chat
            // modes apply automatically and `default` does not.
            let media = copyConfiguration(configuration)
            media.mode = AVAudioSession.Mode.default.rawValue
            return (media, usesDefaultPreset)
        }
    }

    /// Built-in playAndRecord preset used until Dart pushes a policy. Must be
    /// called with `lock` held.
    ///
    /// Keep in sync with the automatic-mode branch of
    /// `ResolvedAudioSessionPolicy.appleConfiguration` in
    /// `lib/src/audio/audio_session_policy.dart`, so a later push of the default
    /// policy (on connect) does not change the live session.
    private func defaultRecordingConfigurationLocked() -> RTCAudioSessionConfiguration {
        // `webRTC()` returns the process-wide shared configuration object;
        // mutating it would rewrite WebRTC's defaults for every other consumer
        // (and the result escapes `lock`), so start from a copy.
        let configuration = copyConfiguration(RTCAudioSessionConfiguration.webRTC())
        configuration.category = AVAudioSession.Category.playAndRecord.rawValue
        // defaultToSpeaker because the mode is replaced with `default` for a
        // capture that does not use Apple voice processing, and `default`
        // routes to the receiver without it.
        configuration.categoryOptions = [.allowBluetooth, .allowBluetoothA2DP, .allowAirPlay, .defaultToSpeaker]
        // videoChat routes to the speaker, matching the Dart AudioManager's
        // default speaker preference. A non-default preference always arrives
        // as a pushed policy (its mode carries the preference), which bypasses
        // this preset entirely.
        configuration.mode = AVAudioSession.Mode.videoChat.rawValue
        return configuration
    }

    private func copyConfiguration(_ configuration: RTCAudioSessionConfiguration) -> RTCAudioSessionConfiguration {
        let copy = RTCAudioSessionConfiguration()
        copy.category = configuration.category
        copy.categoryOptions = configuration.categoryOptions
        copy.mode = configuration.mode
        copy.sampleRate = configuration.sampleRate
        copy.ioBufferDuration = configuration.ioBufferDuration
        copy.inputNumberOfChannels = configuration.inputNumberOfChannels
        copy.outputNumberOfChannels = configuration.outputNumberOfChannels
        return copy
    }
    #endif

    // MARK: RTCAudioDeviceModuleDelegate, engine lifecycle

    func audioDeviceModule(_: RTCAudioDeviceModule,
                           willEnableEngine _: AVAudioEngine,
                           isPlayoutEnabled: Bool,
                           isRecordingEnabled: Bool) -> Int {
        var resultCode = 0
        #if !os(macOS)
        if isPlayoutEnabled || isRecordingEnabled {
            // The session can be activated before its configuration fails. No
            // didDisable follows a failed willEnable, so a start from idle
            // gives back the activation it took.
            if let error = applyManagedConfiguration(isRecordingEnabled: isRecordingEnabled,
                                                     isEnableFromIdle: !isSessionActive)
            {
                print("[LiveKit] AudioEngine willEnable: failed to configure audio session: \(error)")
                resultCode = LiveKitPlugin.kAudioEngineErrorFailedToConfigureAudioSession
            }
            if LKAudioSessionPolicyResolver.recordsEngineState(after: .willEnable,
                                                              sessionUpdateSucceeded: resultCode == 0)
            {
                recordEngineState(isPlayoutEnabled: isPlayoutEnabled, isRecordingEnabled: isRecordingEnabled)
            }
        }
        #endif
        // A failed willEnable rolls the operation back and no didDisable
        // follows, so Dart must not hear about an engine state that never
        // happened.
        if resultCode == 0 {
            notifyEngineState(isPlayoutEnabled: isPlayoutEnabled, isRecordingEnabled: isRecordingEnabled)
        }
        return resultCode
    }

    /// Teardown hook. The engine has already been disabled when this fires, and
    /// the audio device module only logs a non-zero result, so the engine state
    /// is recorded and reported to Dart even when the session update fails.
    ///
    /// Also called as compensation when an enable fails after a successful
    /// `willEnableEngine`, with the state from before that enable. That state
    /// replaces what `willEnableEngine` recorded, and when it is a full stop
    /// the session that `willEnableEngine` activated is deactivated. When the
    /// earlier state still has playout, the session keeps the configuration it
    /// got for recording until the next full stop.
    func audioDeviceModule(_: RTCAudioDeviceModule,
                           didDisableEngine _: AVAudioEngine,
                           isPlayoutEnabled: Bool,
                           isRecordingEnabled: Bool) -> Int {
        var resultCode = 0
        #if !os(macOS)
        if isPlayoutEnabled || isRecordingEnabled {
            // A disable event can leave one side of the engine running (for
            // example, mic off while remote playout continues). Re-apply so
            // dynamic category selection follows the new engine state.
            if let error = applyManagedConfiguration(isRecordingEnabled: isRecordingEnabled) {
                print("[LiveKit] AudioEngine didDisable: failed to configure audio session: \(error)")
                resultCode = LiveKitPlugin.kAudioEngineErrorFailedToConfigureAudioSession
            }
        } else {
            lock.lock()
            let shouldManageSession = managementMode.releasesSessionAtFullStop
            lock.unlock()

            if shouldManageSession, let error = deactivateSession() {
                // The engine has stopped regardless, so the state below still
                // goes to idle. A later policy change is then cached for the
                // next engine enable instead of reactivating a session with no
                // engine behind it, and that enable configures the session
                // again. The next full stop retries the deactivation.
                print("[LiveKit] AudioEngine didDisable: failed to deactivate audio session: \(error)")
                resultCode = LiveKitPlugin.kAudioEngineErrorFailedToConfigureAudioSession
            }
        }
        if LKAudioSessionPolicyResolver.recordsEngineState(after: .didDisable,
                                                          sessionUpdateSucceeded: resultCode == 0)
        {
            recordEngineState(isPlayoutEnabled: isPlayoutEnabled, isRecordingEnabled: isRecordingEnabled)
        }
        #endif
        notifyEngineState(isPlayoutEnabled: isPlayoutEnabled, isRecordingEnabled: isRecordingEnabled)
        // Non-zero is only logged by the audio device module.
        return resultCode
    }

    // Remaining callbacks are not needed for session management (proceed / no-op).
    func audioDeviceModule(_: RTCAudioDeviceModule, didCreateEngine _: AVAudioEngine) -> Int { 0 }
    func audioDeviceModule(_: RTCAudioDeviceModule, willStartEngine _: AVAudioEngine, isPlayoutEnabled _: Bool, isRecordingEnabled _: Bool) -> Int { 0 }
    func audioDeviceModule(_: RTCAudioDeviceModule, didStopEngine _: AVAudioEngine, isPlayoutEnabled _: Bool, isRecordingEnabled _: Bool) -> Int { 0 }
    func audioDeviceModule(_: RTCAudioDeviceModule, willReleaseEngine _: AVAudioEngine) -> Int { 0 }
    func audioDeviceModule(_: RTCAudioDeviceModule, engine _: AVAudioEngine, configureInputFromSource _: AVAudioNode?, toDestination _: AVAudioNode, format _: AVAudioFormat, context _: [AnyHashable: Any]) -> Int { 0 }
    func audioDeviceModule(_: RTCAudioDeviceModule, engine _: AVAudioEngine, configureOutputFromSource _: AVAudioNode, toDestination _: AVAudioNode?, format _: AVAudioFormat, context _: [AnyHashable: Any]) -> Int { 0 }
    func audioDeviceModule(_: RTCAudioDeviceModule, didReceiveSpeechActivityEvent _: RTCSpeechActivityEvent) {}
    func audioDeviceModuleDidUpdateDevices(_ audioDeviceModule: RTCAudioDeviceModule) {
        FlutterWebRTCPlugin.sharedSingleton()?.audioDeviceModuleDidUpdateDevices(audioDeviceModule)
    }

    private func notifyEngineState(isPlayoutEnabled: Bool, isRecordingEnabled: Bool) {
        lock.lock()
        let channel = channel
        lock.unlock()
        guard let channel else { return }
        DispatchQueue.main.async {
            channel.invokeMethod("onAudioEngineState", arguments: [
                "isPlayoutEnabled": isPlayoutEnabled,
                "isRecordingEnabled": isRecordingEnabled,
            ])
        }
    }
}
