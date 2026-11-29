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

@testable import LiveKitAudioSessionPolicy
import XCTest

/// Counts activations the way the real session does: every activation adds
/// one, every deactivation takes one away, also below zero, and the session
/// is only released when the count goes from one to zero.
private final class FakeSession: LKAudioSessionDriver {
    enum Call: Equatable {
        case configure(String)
        case route(String)
        case activate
        case deactivate
    }

    struct Failure: Error, Equatable {
        let step: String
    }

    private(set) var calls: [Call] = []
    private(set) var isActive = false
    private(set) var activationCount = 0
    private let lock = NSLock()
    private let ownerLock = NSLock()
    private var owner: Thread?
    private var isLocked: Bool {
        ownerLock.lock(); defer { ownerLock.unlock() }
        return owner === Thread.current
    }

    private func setOwner(_ thread: Thread?) {
        ownerLock.lock(); defer { ownerLock.unlock() }
        owner = thread
    }

    var refusesActivation = false
    var refusesRoute = false
    var refusesDeactivation = false
    /// Fails the configure call with this number, counting from one.
    var failsConfigureCall: Int?
    private var configureCalls = 0
    /// Runs once, inside the next `activate`, before it counts.
    var duringNextActivation: (() -> Void)?
    /// Runs once, inside the next `deactivate`, after it counted.
    var duringNextDeactivation: (() -> Void)?

    /// Runs once, when the next caller finds the lock taken, before it waits.
    var whenNextCallerHasToWait: (() -> Void)?

    func withLock<T>(_ body: () -> T) -> T {
        precondition(!isLocked, "the session lock is not recursive")
        if !lock.try() {
            whenNextCallerHasToWait?()
            whenNextCallerHasToWait = nil
            lock.lock()
        }
        setOwner(Thread.current)
        defer {
            setOwner(nil)
            lock.unlock()
        }
        return body()
    }

    func configure(_ configuration: String) throws {
        precondition(isLocked)
        calls.append(.configure(configuration))
        configureCalls += 1
        if failsConfigureCall == configureCalls { throw Failure(step: "configure") }
    }

    func applyOutputRoute(_ configuration: String) throws {
        precondition(isLocked)
        calls.append(.route(configuration))
        if refusesRoute { throw Failure(step: "route") }
    }

    func activate() throws {
        precondition(isLocked)
        calls.append(.activate)
        duringNextActivation?()
        duringNextActivation = nil
        if refusesActivation { throw Failure(step: "activate") }
        isActive = true
        activationCount += 1
    }

    func deactivate() throws {
        precondition(isLocked)
        calls.append(.deactivate)
        let wasLast = activationCount == 1
        activationCount -= 1
        if wasLast { isActive = false }
        duringNextDeactivation?()
        duringNextDeactivation = nil
        if refusesDeactivation { throw Failure(step: "deactivate") }
    }

    // What happens to the session from outside the plugin.

    func interruptionBegins() {
        isActive = false
    }

    func interruptionEnds() {
        if activationCount > 0 { isActive = true }
    }

    /// An external call system reports its activation. It does not take the lock.
    func externalActivation() {
        activationCount += 1
        isActive = true
    }

    func externalDeactivation() {
        activationCount -= 1
        isActive = false
    }

    func count(of call: Call) -> Int {
        calls.filter { $0 == call }.count
    }

    func clearCalls() {
        calls = []
    }
}

private typealias Controller = LKAudioSessionController<FakeSession>

final class AudioSessionControllerTests: XCTestCase {
    private var session: FakeSession!
    private var controller: Controller!
    /// What the app pushed. Nil stands for nothing pushed.
    private var pushed: String?

    override func setUp() {
        session = FakeSession()
        pushed = "pushed"
        controller = Controller(session: session) { [unowned self] inputs in
            if let pushed {
                // "+media" stands for the session mode of a capture without
                // the platform's voice processing.
                let side = inputs.engine.isRecordingEnabled ? "rec" : "play"
                let mode = inputs.isPlatformVoiceProcessingExpected ? "" : "+media"
                return .init(configuration: "\(pushed)/\(side)\(mode)", isDefaultPreset: false)
            }
            guard inputs.mode.configuresSessionFromEngine else { return nil }
            return .init(configuration: "preset", isDefaultPreset: true)
        }
    }

    private func enable(playout: Bool = true, recording: Bool = true) -> LKAudioSessionOutcome {
        controller.engineWillEnable(isPlayoutEnabled: playout, isRecordingEnabled: recording)
    }

    private func disable(playout: Bool = false, recording: Bool = false) -> LKAudioSessionOutcome {
        controller.engineDidDisable(isPlayoutEnabled: playout, isRecordingEnabled: recording)
    }

    /// The app selects a mode, then pushes a policy the way that mode does:
    /// explicitly in manual mode, managed otherwise.
    private func push(in mode: LKAudioSessionManagementMode) -> LKAudioSessionOutcome {
        controller.setMode(mode)
        return controller.policyUpdated(appliesNow: mode == .manual)
    }

    private func assertApplied(_ outcome: LKAudioSessionOutcome, file: StaticString = #filePath, line: UInt = #line) {
        guard case .applied = outcome else { return XCTFail("expected applied, got \(outcome)", file: file, line: line) }
    }

    private func assertSkipped(_ outcome: LKAudioSessionOutcome, file: StaticString = #filePath, line: UInt = #line) {
        guard case .skipped = outcome else { return XCTFail("expected skipped, got \(outcome)", file: file, line: line) }
    }

    private func assertFailed(_ outcome: LKAudioSessionOutcome, at step: String,
                              file: StaticString = #filePath, line: UInt = #line)
    {
        XCTAssertEqual(outcome.error as? FakeSession.Failure, FakeSession.Failure(step: step), file: file, line: line)
    }

    // MARK: A call in automatic mode

    func testACallTakesOneActivationAndGivesItBack() {
        assertApplied(enable())
        XCTAssertEqual(session.activationCount, 1)

        // Microphone off while playout continues, then on again.
        assertApplied(disable(playout: true, recording: false))
        assertApplied(enable())
        // A speaker toggle.
        assertApplied(push(in: .automatic))
        // The publisher leaves, then everyone.
        assertApplied(disable(playout: true, recording: false))
        XCTAssertEqual(session.activationCount, 1)
        XCTAssertEqual(session.count(of: .activate), 1)

        assertSkipped(disable())
        XCTAssertEqual(session.activationCount, 0)
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(session.count(of: .deactivate), 1)
    }

    func testTheSessionIsConfiguredBeforeAndAfterTheActivation() {
        assertApplied(enable())
        // The second configure reaches the settings that need an active session.
        XCTAssertEqual(session.calls, [.configure("pushed/rec"), .activate, .configure("pushed/rec"), .route("pushed/rec")])
    }

    func testAReconfigurationDoesNotActivate() {
        _ = enable()
        session.clearCalls()
        assertApplied(disable(playout: true, recording: false))
        XCTAssertEqual(session.calls, [.configure("pushed/play"), .route("pushed/play")])
    }

    func testASecondCallStartsFromZeroAgain() {
        _ = enable()
        _ = disable()
        assertApplied(enable())
        _ = disable()
        XCTAssertEqual(session.activationCount, 0)
        XCTAssertEqual(session.count(of: .activate), 2)
        XCTAssertEqual(session.count(of: .deactivate), 2)
    }

    func testAFullStopWithNothingHeldGivesNothingBack() {
        assertSkipped(disable())
        XCTAssertEqual(session.activationCount, 0)
        XCTAssertEqual(session.calls, [])
    }

    func testAFailedReleaseAtFullStopIsReportedAndNotRepeated() {
        _ = enable()
        session.refusesDeactivation = true
        assertFailed(disable(), at: "deactivate")
        // The session dropped the activation anyway, so it is not held, and
        // the engine is recorded as stopped.
        XCTAssertEqual(session.activationCount, 0)
        XCTAssertFalse(controller.state.engine.isEnabled)
        assertSkipped(disable())
        XCTAssertEqual(session.count(of: .deactivate), 1)
    }

    // MARK: Interruptions

    func testAReconfigurationReactivatesAnInterruptedSession() {
        _ = enable()
        session.interruptionBegins()
        assertApplied(push(in: .automatic))
        XCTAssertTrue(session.isActive)
        XCTAssertEqual(session.activationCount, 1)

        assertSkipped(disable())
        XCTAssertEqual(session.activationCount, 0)
    }

    func testARefusedRecoveryKeepsTheActivationForTheInterruptionEnd() {
        _ = enable()
        session.interruptionBegins()
        session.refusesActivation = true
        assertFailed(push(in: .automatic), at: "activate")
        XCTAssertEqual(session.activationCount, 1)

        // With a count above zero the session activates again by itself.
        session.interruptionEnds()
        XCTAssertTrue(session.isActive)

        session.refusesActivation = false
        assertSkipped(disable())
        XCTAssertEqual(session.activationCount, 0)
        XCTAssertFalse(session.isActive)
    }

    func testARecoveryDoesNotGiveBackTheOnlyActivationLeft() {
        _ = enable()
        // Someone else gave the plugin's activation back.
        session.externalDeactivation()
        XCTAssertEqual(session.activationCount, 0)

        assertApplied(push(in: .automatic))
        XCTAssertEqual(session.activationCount, 1)
        XCTAssertTrue(session.isActive)
        XCTAssertEqual(session.count(of: .deactivate), 0)
    }

    func testAFullStopDoesNotGiveBackAnActivationSomeoneElseAlreadyDid() {
        _ = enable()
        session.externalDeactivation()
        session.clearCalls()

        assertSkipped(disable())
        XCTAssertEqual(session.activationCount, 0)
        XCTAssertEqual(session.calls, [])

        // It is no longer held, so the next call is balanced.
        _ = enable()
        _ = disable()
        XCTAssertEqual(session.activationCount, 0)
    }

    func testAnExplicitReleaseDoesNotGiveBackAnActivationSomeoneElseAlreadyDid() {
        _ = push(in: .manual)
        session.externalDeactivation()
        session.clearCalls()

        assertSkipped(controller.releaseExplicitly())
        XCTAssertEqual(session.activationCount, 0)
        XCTAssertEqual(session.calls, [])
    }

    // MARK: Rejected starts

    func testAStartRejectedBeforeTheActivationTakesNone() {
        session.failsConfigureCall = 1
        assertFailed(enable(), at: "configure")
        XCTAssertEqual(session.activationCount, 0)
        XCTAssertEqual(session.count(of: .activate), 0)
        XCTAssertFalse(controller.state.engine.isEnabled)
    }

    func testAStartRejectedAfterTheActivationGivesItBack() {
        // No disable follows a rejected enable.
        session.failsConfigureCall = 2
        assertFailed(enable(), at: "configure")
        XCTAssertEqual(session.activationCount, 0)
        XCTAssertFalse(session.isActive)
        XCTAssertFalse(controller.state.engine.isEnabled)

        // Nothing is left held: the next call is balanced.
        assertApplied(enable())
        _ = disable()
        XCTAssertEqual(session.activationCount, 0)
    }

    func testAStartRejectedOnTheRouteGivesTheActivationBack() {
        session.refusesRoute = true
        assertFailed(enable(), at: "route")
        XCTAssertEqual(session.activationCount, 0)
    }

    func testARefusedActivationRejectsTheStartAndHoldsNothing() {
        session.refusesActivation = true
        assertFailed(enable(), at: "activate")
        XCTAssertEqual(session.activationCount, 0)
        XCTAssertEqual(session.count(of: .deactivate), 0)
    }

    func testARejectedStartKeepsAnActivationTheAppTookBefore() {
        // An explicit configuration in manual mode, then back to automatic.
        assertApplied(push(in: .manual))
        controller.setMode(.automatic)
        XCTAssertEqual(session.activationCount, 1)

        // The manual push configured twice, so this is the enable's first.
        session.failsConfigureCall = 3
        assertFailed(enable(), at: "configure")
        XCTAssertEqual(session.activationCount, 1)
        XCTAssertTrue(session.isActive)
        XCTAssertEqual(session.count(of: .deactivate), 0)
    }

    func testARejectedEnableOnARunningEngineKeepsTheSession() {
        _ = enable(playout: true, recording: false)
        session.failsConfigureCall = 3
        assertFailed(enable(playout: true, recording: true), at: "configure")
        // The engine goes on with the earlier state.
        XCTAssertEqual(session.activationCount, 1)
        XCTAssertEqual(controller.state.engine, LKAudioEngineState(isPlayoutEnabled: true, isRecordingEnabled: false, hasRecorded: false))
    }

    func testAFailedDefaultPresetDoesNotRejectTheStart() {
        pushed = nil
        session.failsConfigureCall = 1
        assertSkipped(enable())
        XCTAssertTrue(controller.state.engine.isEnabled)
    }

    // MARK: Calls from the app against the engine

    func testAPolicyPushWithTheEngineStoppedIsLeftForTheNextEnable() {
        assertSkipped(push(in: .automatic))
        XCTAssertEqual(session.calls, [])
    }

    func testAPolicyPushAfterAFullStopDoesNotActivate() {
        _ = enable()
        _ = disable()
        session.clearCalls()
        assertSkipped(push(in: .automatic))
        XCTAssertEqual(session.activationCount, 0)
        XCTAssertEqual(session.calls, [])
    }

    func testAReleaseBeforeTheEnableLeavesNothingActive() {
        // The app moves to manual mode and releases, then an enable that was
        // already on its way arrives. It reads the mode under the lock.
        controller.setMode(.manual)
        assertSkipped(controller.releaseExplicitly())
        assertSkipped(enable())
        XCTAssertEqual(session.activationCount, 0)
        XCTAssertEqual(session.calls, [])
    }

    func testAReleaseAfterTheEnableGivesItsActivationBack() {
        _ = enable()
        controller.setMode(.manual)
        assertSkipped(controller.releaseExplicitly())
        XCTAssertEqual(session.activationCount, 0)

        // The engine stops in manual mode, where the app releases.
        assertSkipped(disable())
        XCTAssertEqual(session.activationCount, 0)
        XCTAssertEqual(session.count(of: .deactivate), 1)
    }

    func testCategoryResolutionSeesThatTheCallRecorded() {
        var seen: [LKAudioEngineState] = []
        controller = Controller(session: session) { inputs in
            seen.append(inputs.engine)
            return .init(configuration: "c", isDefaultPreset: false)
        }
        _ = enable(playout: true, recording: true)
        _ = disable(playout: true, recording: false)
        XCTAssertEqual(seen.last, LKAudioEngineState(isPlayoutEnabled: true, isRecordingEnabled: false, hasRecorded: true))
        _ = disable()
        XCTAssertEqual(controller.state.engine, LKAudioEngineState())
    }

    func testAPolicyPushThatWaitedForAFullStopMakesNoSessionCalls() {
        _ = enable()
        session.clearCalls()
        let timeout = DispatchTime.now() + 5

        // The stop holds the session lock inside its deactivation.
        let stopIsDeactivating = DispatchSemaphore(value: 0)
        let stopMayFinish = DispatchSemaphore(value: 0)
        session.duringNextDeactivation = {
            stopIsDeactivating.signal()
            _ = stopMayFinish.wait(timeout: timeout)
        }
        let stop = DispatchGroup()
        DispatchQueue.global().async(group: stop) { _ = self.disable() }
        // On a timeout the workers may still be running, so nothing they
        // write is read after one.
        guard stopIsDeactivating.wait(timeout: timeout) == .success else { return XCTFail("the stop never deactivated") }

        // The push arrives now. The stop goes on only once the push has found
        // the lock taken.
        let pushIsWaiting = DispatchSemaphore(value: 0)
        session.whenNextCallerHasToWait = { pushIsWaiting.signal() }
        var pushOutcome: LKAudioSessionOutcome?
        let push = DispatchGroup()
        DispatchQueue.global().async(group: push) {
            pushOutcome = self.controller.policyUpdated(appliesNow: false)
        }
        let pushWaited = pushIsWaiting.wait(timeout: timeout) == .success
        stopMayFinish.signal()
        guard pushWaited else { return XCTFail("the push never waited for the lock") }
        guard stop.wait(timeout: timeout) == .success, push.wait(timeout: timeout) == .success else {
            return XCTFail("the stop or the push did not finish")
        }

        assertSkipped(pushOutcome ?? .applied)
        XCTAssertEqual(session.calls, [.deactivate])
        XCTAssertEqual(session.activationCount, 0)
    }

    // MARK: Voice processing expectation

    private func expectVoiceProcessing(_ expected: Bool) -> LKAudioSessionOutcome {
        controller.setPlatformVoiceProcessingExpected(expected)
    }

    func testAChangeOnARunningEngineReconfiguresTheSession() {
        _ = enable()
        session.clearCalls()
        assertApplied(expectVoiceProcessing(false))
        XCTAssertEqual(session.calls, [.configure("pushed/rec+media"), .route("pushed/rec+media")])
    }

    func testRepeatingAnAppliedExpectationDoesNothing() {
        _ = enable()
        _ = expectVoiceProcessing(false)
        session.clearCalls()
        assertSkipped(expectVoiceProcessing(false))
        XCTAssertEqual(session.calls, [])
    }

    func testAChangeWithTheEngineStoppedWaitsForTheNextEnable() {
        assertSkipped(expectVoiceProcessing(false))
        XCTAssertEqual(session.calls, [])

        assertApplied(enable())
        XCTAssertEqual(session.calls.first, .configure("pushed/rec+media"))

        // The enable applied it, so nothing is left to do.
        session.clearCalls()
        assertSkipped(expectVoiceProcessing(false))
        XCTAssertEqual(session.calls, [])
    }

    func testAFailedLiveUpdateIsRetriedByTheSameRequest() {
        _ = enable()
        session.failsConfigureCall = 3
        assertFailed(expectVoiceProcessing(false), at: "configure")

        session.clearCalls()
        assertApplied(expectVoiceProcessing(false))
        XCTAssertEqual(session.calls, [.configure("pushed/rec+media"), .route("pushed/rec+media")])
    }

    func testAnEarlierSuccessDoesNotCoverALaterFailedUpdate() {
        // The engine enables with the old expectation and that succeeds.
        assertApplied(enable(playout: true, recording: false))
        XCTAssertEqual(session.calls.first, .configure("pushed/play"))

        // The new expectation fails to apply to the live session.
        session.failsConfigureCall = 3
        assertFailed(expectVoiceProcessing(false), at: "configure")

        // The session still has the old one, so the same request applies again.
        session.clearCalls()
        assertApplied(expectVoiceProcessing(false))
        XCTAssertEqual(session.calls, [.configure("pushed/play+media"), .route("pushed/play+media")])
    }

    func testAFailedLiveUpdateIsSettledByTheNextEngineEvent() {
        _ = enable()
        session.failsConfigureCall = 3
        _ = expectVoiceProcessing(false)

        assertApplied(disable(playout: true, recording: false))
        session.clearCalls()
        assertSkipped(expectVoiceProcessing(false))
        XCTAssertEqual(session.calls, [])
    }

    func testARejectedEnableLeavesTheUpdatePending() {
        _ = expectVoiceProcessing(false)
        session.refusesActivation = true
        assertFailed(enable(), at: "activate")
        session.refusesActivation = false

        assertApplied(enable())
        XCTAssertEqual(session.calls.last, .route("pushed/rec+media"))
    }

    func testManualModeRecordsTheExpectationWithoutTouchingTheSession() {
        _ = push(in: .manual)
        _ = enable()
        session.clearCalls()
        assertSkipped(expectVoiceProcessing(false))
        XCTAssertEqual(session.calls, [])
    }

    func testAManualPushDoesNotSettleTheUpdate() {
        // The engine runs in manual mode and the expectation changes.
        controller.setMode(.manual)
        _ = enable()
        _ = expectVoiceProcessing(false)
        // A manual configuration is applied as pushed and reflects no
        // expectation.
        assertApplied(push(in: .manual))

        // Back in automatic mode the update is still waiting.
        controller.setMode(.automatic)
        session.clearCalls()
        assertApplied(expectVoiceProcessing(false))
        XCTAssertFalse(session.calls.isEmpty)
    }

    // MARK: Manual mode

    func testManualModeAppliesAPushAtOnceAndLeavesTheEngineAlone() {
        assertApplied(push(in: .manual))
        XCTAssertEqual(session.activationCount, 1)

        session.clearCalls()
        assertSkipped(enable())
        assertSkipped(disable())
        XCTAssertEqual(session.calls, [])
        XCTAssertEqual(session.activationCount, 1)
    }

    func testRepeatedManualPushesShareOneActivation() {
        _ = push(in: .manual)
        _ = push(in: .manual)
        _ = push(in: .manual)
        XCTAssertEqual(session.activationCount, 1)

        assertSkipped(controller.releaseExplicitly())
        XCTAssertEqual(session.activationCount, 0)
        XCTAssertFalse(session.isActive)
    }

    func testAReleaseWithNothingCountedDoesNotGoBelowZero() {
        assertSkipped(controller.releaseExplicitly())
        assertSkipped(controller.releaseExplicitly())
        XCTAssertEqual(session.activationCount, 0)
        XCTAssertEqual(session.calls, [])
    }

    // MARK: External call system

    func testAnExternalCallSystemKeepsTheActivation() {
        controller.setMode(.externalCallSystem)
        session.externalActivation()

        assertApplied(enable())
        assertApplied(disable(playout: true, recording: false))
        assertApplied(push(in: .externalCallSystem))
        assertSkipped(disable())
        XCTAssertEqual(session.count(of: .activate), 0)
        XCTAssertEqual(session.count(of: .deactivate), 0)
        XCTAssertEqual(session.activationCount, 1)

        session.externalDeactivation()
        XCTAssertEqual(session.activationCount, 0)
    }

    // MARK: A push and the mode
    //
    // The mode is one value for the process. Another Flutter engine can have
    // set it since this one pushed, so a push must behave under any mode.

    func testAManagedPushLeavesTheModeAlone() {
        controller.setMode(.externalCallSystem)
        assertSkipped(controller.policyUpdated(appliesNow: false))
        XCTAssertEqual(controller.state.mode, .externalCallSystem)

        session.externalActivation()
        assertApplied(enable())
        assertApplied(controller.policyUpdated(appliesNow: false))
        XCTAssertEqual(session.count(of: .activate), 0)
        XCTAssertEqual(session.activationCount, 1)
    }

    func testAnExplicitPushUnderAnExternalCallSystemConfiguresWithoutActivating() {
        controller.setMode(.externalCallSystem)
        assertApplied(controller.policyUpdated(appliesNow: true))
        XCTAssertEqual(session.calls, [.configure("pushed/play"), .route("pushed/play")])
        XCTAssertEqual(controller.state.mode, .externalCallSystem)
    }

    func testAManagedPushInManualModeWaitsForTheEngine() {
        controller.setMode(.manual)
        assertSkipped(controller.policyUpdated(appliesNow: false))
        XCTAssertEqual(session.calls, [])
        XCTAssertEqual(session.activationCount, 0)
    }

    func testAnExplicitPushInAutomaticModeIsAppliedAtOnce() {
        assertApplied(controller.policyUpdated(appliesNow: true))
        XCTAssertEqual(session.activationCount, 1)
        XCTAssertEqual(controller.state.mode, .automatic)
    }

    func testARefusedRouteBeforeTheExternalActivationIsTolerated() {
        controller.setMode(.externalCallSystem)
        session.refusesRoute = true
        assertApplied(enable())
        XCTAssertTrue(controller.state.engine.isEnabled)
    }

    func testAnExternalChangeOfTheCountDuringAnActivationDoesNotChangeWhatIsHeld() {
        // The count is not what tells whether the activation was taken. Here
        // another owner gives one back in the middle of the plugin's own.
        session.externalActivation()
        session.duringNextActivation = { [session] in session!.externalDeactivation() }
        assertApplied(enable())
        XCTAssertEqual(session.activationCount, 1)

        // The plugin took one, so the full stop gives one back.
        assertSkipped(disable())
        XCTAssertEqual(session.activationCount, 0)
        XCTAssertEqual(session.count(of: .deactivate), 1)
    }

    func testARefusedActivationIsNotMistakenForOneWhenTheCountRises() {
        session.refusesActivation = true
        session.duringNextActivation = { [session] in session!.externalActivation() }
        assertFailed(enable(), at: "activate")
        // The count belongs to the other owner. The rejected start gives
        // nothing back.
        XCTAssertEqual(session.activationCount, 1)
        XCTAssertEqual(session.count(of: .deactivate), 0)
    }
}
