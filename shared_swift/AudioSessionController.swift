/*
 * Copyright 2026 LiveKit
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

// Owns this plugin's activation of the shared audio session.
//
// The session counts activations. It is released only when the last one is
// given back, and every deactivation lowers the count, also below zero. So the
// plugin holds at most one activation and gives back exactly the one it took.
//
// Like the policy resolver this file has no Flutter, WebRTC or AVFoundation
// dependency. The session is reached through `LKAudioSessionDriver`, so the
// operations below are unit tested on the host against a fake session.

/// The audio session as the controller uses it. Everything except `withLock`
/// is called inside `withLock`.
protocol LKAudioSessionDriver: AnyObject {
    associatedtype Configuration

    /// Runs `body` with the session locked for configuration. Not recursive.
    func withLock<T>(_ body: () -> T) -> T

    var isActive: Bool { get }
    var activationCount: Int { get }

    /// Sets the category, the mode and the preferred hardware settings. Never
    /// activates. Some settings only reach an active session.
    func configure(_ configuration: Configuration) throws

    /// Sets the output route the configuration asks for. Needs an active
    /// session.
    func applyOutputRoute(_ configuration: Configuration) throws

    /// Takes one activation. Returns normally only when it took one.
    func activate() throws

    /// Gives one activation back. The session drops it also when this throws.
    func deactivate() throws
}

/// What the engine is doing, as last reported by the audio device module.
struct LKAudioEngineState: Equatable {
    var isPlayoutEnabled = false
    var isRecordingEnabled = false
    /// Sticky while the engine runs, see `stickyHasRecorded`.
    var hasRecorded = false

    var isEnabled: Bool { isPlayoutEnabled || isRecordingEnabled }
}

/// The result of an operation that may configure the session.
enum LKAudioSessionOutcome {
    /// The session has the configuration.
    case applied
    /// Nothing was configured, and nothing went wrong.
    case skipped
    case failed(Error)

    var error: Error? {
        if case let .failed(error) = self { return error }
        return nil
    }
}

final class LKAudioSessionController<Session: LKAudioSessionDriver> {
    /// What a configuration is resolved from.
    struct Inputs {
        /// Whether the engine lifecycle configures the session.
        let configuresSessionFromEngine: Bool
        let engine: LKAudioEngineState
        /// Whether the next capture is expected to run through the platform's
        /// voice processing.
        let isPlatformVoiceProcessingExpected: Bool
    }

    struct Resolved {
        let configuration: Session.Configuration
        /// A built in configuration nobody pushed. It is best effort: failing
        /// to apply it does not reject an engine start.
        let isDefaultPreset: Bool
    }

    /// Returns the configuration for the inputs, or nil when there is none to
    /// apply. Called with the session locked.
    typealias Resolver = (Inputs) -> Resolved?

    private let session: Session
    private let resolve: Resolver

    // All of these are read and written only inside `session.withLock`,
    // together with the session calls they belong to. An engine callback on
    // the audio thread and a call from the app then never see half of each
    // other.
    //
    // The first two are what a management mode comes down to. They are kept
    // apart because they change apart: every policy push says again whether
    // the engine lifecycle configures the session, and only the mode call
    // says who activates it.
    private var configuresSessionFromEngine = true
    private var ownsActivation = true
    private var engine = LKAudioEngineState()
    private var holdsActivation = false
    private var isPlatformVoiceProcessingExpected = true
    // True while a configuration pass is owed for the expectation above.
    // Stays set until one succeeds, so repeating a request after a failed
    // one applies again.
    private var needsVoiceProcessingUpdate = false

    init(session: Session, resolve: @escaping Resolver) {
        self.session = session
        self.resolve = resolve
    }

    var engineState: LKAudioEngineState {
        session.withLock { engine }
    }

    /// Changing the mode never touches the session. Switching to
    /// `externalCallSystem` while the engine runs is not supported: an
    /// activation taken before the switch stays held.
    func setMode(_ mode: LKAudioSessionManagementMode) {
        session.withLock {
            configuresSessionFromEngine = mode.configuresSessionFromEngine
            ownsActivation = mode.ownsActivation
        }
    }

    // MARK: Engine lifecycle

    /// The engine is about to enable. A failure rejects the enable, and the
    /// audio device module then sends no disable for it.
    func engineWillEnable(isPlayoutEnabled: Bool, isRecordingEnabled: Bool) -> LKAudioSessionOutcome {
        session.withLock {
            var next = engine
            next.isPlayoutEnabled = isPlayoutEnabled
            next.isRecordingEnabled = isRecordingEnabled

            let outcome = configureFromEngine(next, isStartFromIdle: !engine.isEnabled)
            if LKAudioSessionPolicyResolver.recordsEngineState(after: .willEnable,
                                                              sessionUpdateSucceeded: outcome.error == nil)
            {
                commit(next)
            }
            return outcome
        }
    }

    /// The engine has disabled, fully or on one side. It already happened, so
    /// the new state is recorded whatever the session does.
    func engineDidDisable(isPlayoutEnabled: Bool, isRecordingEnabled: Bool) -> LKAudioSessionOutcome {
        session.withLock {
            var next = engine
            next.isPlayoutEnabled = isPlayoutEnabled
            next.isRecordingEnabled = isRecordingEnabled
            defer { commit(next) }

            // One side still runs, for example playout after the microphone
            // stopped. The category follows the new state.
            if next.isEnabled { return configureFromEngine(next, isStartFromIdle: false) }

            guard configuresSessionFromEngine, ownsActivation, holdsActivation else { return .skipped }
            return giveActivationBack()
        }
    }

    // MARK: Calls from the app

    /// The app pushes a new policy. `store` caches it. It runs with the
    /// session locked, so an engine callback sees the new policy together
    /// with what the push says about the engine lifecycle, or neither.
    ///
    /// An explicit policy, which the app asked to have applied, is applied
    /// now. A managed one is applied now only while the engine runs. Applying
    /// it to a stopped engine would activate a session with nothing behind
    /// it, so it is left for the next enable.
    ///
    /// The mode is one value for the process, and another Flutter engine can
    /// have set it since. So the push also says again whether the engine
    /// lifecycle configures the session, which the pushing side knows for
    /// itself. It never says who activates: an external call system keeps
    /// the session.
    func policyUpdated(appliesNow: Bool, store: () -> Void = {}) -> LKAudioSessionOutcome {
        session.withLock {
            store()
            configuresSessionFromEngine = !appliesNow
            guard appliesNow || engine.isEnabled else { return .skipped }
            return configure(for: engine).outcome
        }
    }

    /// Records which voice processing the next capture resolves to. A
    /// session the engine lifecycle drives is reconfigured for it at once
    /// while the engine runs, so a change on a capturing track moves the
    /// session mode with it. Otherwise the update waits for the next
    /// configuration.
    func setPlatformVoiceProcessingExpected(_ expected: Bool) -> LKAudioSessionOutcome {
        session.withLock {
            let update = LKAudioSessionPolicyResolver.voiceProcessingSessionUpdate(
                expectationChanged: isPlatformVoiceProcessingExpected != expected,
                isUpdatePending: needsVoiceProcessingUpdate,
                isAutomaticManagementEnabled: configuresSessionFromEngine,
                isSessionActive: engine.isEnabled
            )
            isPlatformVoiceProcessingExpected = expected
            needsVoiceProcessingUpdate = update.isPending
            guard update.shouldApplyNow else { return .skipped }
            return configure(for: engine).outcome
        }
    }

    /// The app asks for the session to be released. Besides the plugin's own
    /// activation this also gives back one that someone else holds, as it
    /// always did.
    func releaseExplicitly() -> LKAudioSessionOutcome {
        session.withLock { giveActivationBack() }
    }

    // MARK: Private, session locked

    private func commit(_ next: LKAudioEngineState) {
        var next = next
        next.hasRecorded = LKAudioSessionPolicyResolver.stickyHasRecorded(
            previous: engine.hasRecorded,
            isPlayoutEnabled: next.isPlayoutEnabled,
            isRecordingEnabled: next.isRecordingEnabled
        )
        engine = next
    }

    private func configureFromEngine(_ next: LKAudioEngineState, isStartFromIdle: Bool) -> LKAudioSessionOutcome {
        guard configuresSessionFromEngine else { return .skipped }
        let heldBefore = holdsActivation
        let (outcome, isDefaultPreset) = configure(for: next)
        guard let error = outcome.error else { return outcome }
        if isDefaultPreset {
            // The engine goes on without the preset, so it still gets the
            // activation.
            print("[LiveKit] AudioEngine: default audio session preset not applied, continuing: \(error)")
            _ = try? activateIfNeeded()
            return .skipped
        }
        // No disable follows a rejected enable. From idle nothing else would
        // give back an activation this enable took. One held from before
        // stays, the app took it with an explicit configuration.
        if isStartFromIdle, !heldBefore, holdsActivation {
            _ = giveActivationBack()
        }
        return outcome
    }

    private func configure(for engine: LKAudioEngineState) -> (outcome: LKAudioSessionOutcome, isDefaultPreset: Bool) {
        let inputs = Inputs(configuresSessionFromEngine: configuresSessionFromEngine, engine: engine,
                            isPlatformVoiceProcessingExpected: isPlatformVoiceProcessingExpected)
        guard let resolved = resolve(inputs) else { return (.skipped, false) }
        do {
            try apply(resolved.configuration)
        } catch {
            return (.failed(error), resolved.isDefaultPreset)
        }
        // The pass owed for the expectation is done. A manual configuration
        // does not count: there the expectation waits for the engine
        // lifecycle to drive the session.
        if configuresSessionFromEngine { needsVoiceProcessingUpdate = false }
        return (.applied, resolved.isDefaultPreset)
    }

    private func apply(_ configuration: Session.Configuration) throws {
        try session.configure(configuration)
        if try activateIfNeeded() {
            // Now that the session is active, the settings that need it.
            try session.configure(configuration)
        }
        do {
            try session.applyOutputRoute(configuration)
        } catch {
            // Before an external call system activates the session the route
            // can be refused. The next engine event applies it.
            guard !ownsActivation else { throw error }
            print("[LiveKit] Audio output route not applied, session not active yet: \(error)")
        }
    }

    /// Takes the activation when the mode allows it and none is held. Also
    /// activates under a held one when the session went inactive, as it does
    /// when an interruption begins: the interruption end can fail to activate
    /// again, or never arrive. Returns whether it activated the session.
    private func activateIfNeeded() throws -> Bool {
        guard ownsActivation, !holdsActivation || !session.isActive else { return false }
        try session.activate()
        if !holdsActivation {
            holdsActivation = true
        } else if session.activationCount > 1 {
            // The held one is still counted. Giving the second back only
            // lowers the count, the session stays active.
            try? session.deactivate()
        }
        return true
    }

    private func giveActivationBack() -> LKAudioSessionOutcome {
        holdsActivation = false
        // When someone else already gave it back, another deactivation would
        // take the count below zero.
        guard session.activationCount > 0 else { return .skipped }
        do {
            try session.deactivate()
            return .skipped
        } catch {
            return .failed(error)
        }
    }
}
