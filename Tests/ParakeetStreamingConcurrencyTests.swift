import AVFoundation
import XCTest
import FluidAudio
@testable import WhisperClip

final class ParakeetStreamingConcurrencyTests: XCTestCase {
    func testSingleFlightStartLoaderInvokedOnce() async throws {
        let streaming = ParakeetStreamingSessions()
        final class Counter: @unchecked Sendable {
            var count = 0
            let lock = NSLock()
            func increment() {
                lock.lock()
                defer { lock.unlock() }
                count += 1
            }
        }
        let counter = Counter()

        await withTaskGroup(of: ParakeetStreamingSession.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    try! await streaming.session(for: .microphone) {
                        counter.increment()
                        try await Task.sleep(nanoseconds: 50_000_000)
                        return StreamingEouAsrManager(chunkSize: .ms160)
                    }
                }
            }
        }

        XCTAssertEqual(counter.count, 1, "Loader should be invoked exactly once for 20 concurrent start calls")
        let count = await streaming.sessionCount(for: .microphone)
        XCTAssertEqual(count, 1, "Actor should hold exactly 1 session")
        let activeCount = await streaming.activeSessionCount
        XCTAssertEqual(activeCount, 1, "Total active session count should be 1")
    }

    func testSessionDetachAndReload() async throws {
        let streaming = ParakeetStreamingSessions()
        let session1 = try await streaming.session(for: .microphone) {
            StreamingEouAsrManager(chunkSize: .ms160)
        }
        let detached = await streaming.detach(.microphone)
        XCTAssertNotNil(detached)
        let sessionCount = await streaming.sessionCount(for: .microphone)
        XCTAssertEqual(sessionCount, 0)
        let activeCount = await streaming.activeSessionCount
        XCTAssertEqual(activeCount, 0)

        let session2 = try await streaming.session(for: .microphone) {
            StreamingEouAsrManager(chunkSize: .ms160)
        }
        XCTAssertFalse(session1.id == session2.id)
    }

    func testDetachDuringSlowLoaderThrowsCancellationAndLeavesNoOrphan() async throws {
        let streaming = ParakeetStreamingSessions()

        final class ContinuationBox: @unchecked Sendable {
            private var continuation: CheckedContinuation<StreamingEouAsrManager, Never>?
            private var orphanSession: ParakeetStreamingSession?
            private let lock = NSLock()

            func setContinuation(_ cont: CheckedContinuation<StreamingEouAsrManager, Never>) {
                lock.lock()
                defer { lock.unlock() }
                self.continuation = cont
            }

            var hasContinuation: Bool {
                lock.lock()
                defer { lock.unlock() }
                return self.continuation != nil
            }

            func resume(with manager: StreamingEouAsrManager) {
                lock.lock()
                let cont = self.continuation
                self.continuation = nil
                lock.unlock()
                cont?.resume(returning: manager)
            }

            func setOrphanSession(_ session: ParakeetStreamingSession) {
                lock.lock()
                defer { lock.unlock() }
                self.orphanSession = session
            }

            var session: ParakeetStreamingSession? {
                lock.lock()
                defer { lock.unlock() }
                return self.orphanSession
            }
        }

        let box = ContinuationBox()

        let startTask = Task<ParakeetStreamingSession, Error> {
            try await streaming.session(
                for: .microphone,
                onSessionCreated: { session in
                    box.setOrphanSession(session)
                }
            ) {
                await withCheckedContinuation { cont in
                    box.setContinuation(cont)
                }
            }
        }

        // Wait until loader has started and entered withCheckedContinuation
        while !box.hasContinuation {
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        // Detach while loader is waiting on continuation
        _ = await streaming.detach(.microphone)

        // Resume continuation to allow loader to complete without throwing Task cancellation
        box.resume(with: StreamingEouAsrManager(chunkSize: .ms160))

        do {
            _ = try await startTask.value
            XCTFail("Start task should have thrown CancellationError because it was detached during loading")
        } catch is CancellationError {
            // Expected: generation check failed and triggered session.teardown()
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        guard let orphan = box.session else {
            XCTFail("Orphan session should have been created before generation check failed")
            return
        }

        // Verify that the orphan session gets torn down
        var isTornDown = false
        for _ in 0..<50 {
            if await orphan.isTornDown {
                isTornDown = true
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(isTornDown, "Orphan session must be torn down via Task { await session.teardown() }")

        let sessionCount = await streaming.sessionCount(for: .microphone)
        XCTAssertEqual(sessionCount, 0, "No orphan session should be stored in sessions dictionary")
        let activeCount = await streaming.activeSessionCount
        XCTAssertEqual(activeCount, 0, "Active session count must be 0")
    }

    func testLateTextFromOldSessionDoesNotCorruptNewSession() async throws {
        let streaming = ParakeetStreamingSessions()
        let session1 = try await streaming.session(for: .microphone) {
            StreamingEouAsrManager(chunkSize: .ms160)
        }
        await session1.setFinalizedText("utterance 1")
        let best1 = await streaming.best(source: .microphone)
        XCTAssertEqual(best1, "utterance 1")

        // Detach session 1 and start session 2
        let detached = await streaming.detach(.microphone)
        await detached?.teardown()
        await streaming.reset(source: .microphone)

        let session2 = try await streaming.session(for: .microphone) {
            StreamingEouAsrManager(chunkSize: .ms160)
        }
        XCTAssertFalse(session1.id == session2.id)

        // Old session 1 tries to write finalized text or late partial
        await session1.setFinalizedText("stale late text from session 1")

        // Active session 2 must still report empty/nil, not session 1's text
        let best2 = await streaming.best(source: .microphone)
        XCTAssertNil(best2, "Active session 2 must not be corrupted by late text from old session 1")
    }

    func testStreamingSessionsTextIsolation() async throws {
        let streaming = ParakeetStreamingSessions()
        let micSession = try await streaming.session(for: .microphone) {
            StreamingEouAsrManager(chunkSize: .ms160)
        }
        let sysSession = try await streaming.session(for: .system) {
            StreamingEouAsrManager(chunkSize: .ms160)
        }

        await micSession.setFinalizedText("mic text")
        await sysSession.setFinalizedText("system text")

        let micBest = await streaming.best(source: .microphone)
        XCTAssertEqual(micBest, "mic text")

        let sysBest = await streaming.best(source: .system)
        XCTAssertEqual(sysBest, "system text")

        let (detachedMic, _) = await streaming.detachAll(.microphone)
        XCTAssertTrue(detachedMic === micSession)

        // Detached microphone source now returns nil from container
        let micAfterDetach = await streaming.best(source: .microphone)
        XCTAssertNil(micAfterDetach)

        // System source remains unaffected
        let sysAfterDetach = await streaming.best(source: .system)
        XCTAssertEqual(sysAfterDetach, "system text")

        // The detached session still preserves its own text
        let micSessionText = await micSession.bestText
        XCTAssertEqual(micSessionText, "mic text")
    }

    func testConcurrentStreamingStress() async throws {
        guard LocalParakeet.streamingModelsExist() else {
            throw XCTSkip("Parakeet streaming models are not installed.")
        }

        let wrapper = ParakeetVoiceToTextModel.shared
        // 160 ms of silence at 16000 Hz = 2560 samples
        let silenceChunk = Array(repeating: Float(0.0), count: 2560)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<200 {
                group.addTask {
                    do {
                        switch i % 4 {
                        case 0:
                            try await wrapper.startStreamingSession(source: .microphone)
                        case 1:
                            try await wrapper.feedFragment(silenceChunk, source: .microphone) { _ in }
                        case 2:
                            _ = try await wrapper.finalizeStreamingText(source: .microphone)
                        case 3:
                            try await wrapper.stopStreamingSession(source: .microphone)
                        default:
                            break
                        }
                    } catch is CancellationError {
                        // Expected when start/feed/finalize races with concurrent stop
                    }
                }
            }
            try await group.waitForAll()
        }

        // Cleanup afterwards
        try? await wrapper.stopStreamingSession(source: .microphone)
        let count = await wrapper.streaming.sessionCount(for: .microphone)
        XCTAssertLessThanOrEqual(count, 1, "Actor must hold at most 1 session per source")
    }

    func testSpeechDuringGracePeriodAfterFinalizeStartsNewSessionAndProcessesAudio() async throws {
        guard LocalParakeet.streamingModelsExist() else {
            throw XCTSkip("Parakeet streaming models are not installed.")
        }
        let wrapper = ParakeetVoiceToTextModel.shared
        let silenceChunk = Array(repeating: Float(0.0), count: 2560)

        // Utterance A starts, feeds audio, and finalizes
        try await wrapper.startStreamingSession(source: .microphone)
        let sessionA = await wrapper.streaming.session(for: .microphone)
        XCTAssertNotNil(sessionA)
        try await wrapper.feedFragment(silenceChunk, source: .microphone) { _ in }
        _ = try await wrapper.finalizeStreamingText(source: .microphone)

        let isAActive = await sessionA?.isActive
        XCTAssertEqual(isAActive, false, "Session A must be finalized after finalizeStreamingText")

        // Speech B starts during grace period (before stopStreamingSession is called)
        try await wrapper.startStreamingSession(source: .microphone)
        let sessionB = await wrapper.streaming.session(for: .microphone)
        XCTAssertNotNil(sessionB)
        XCTAssertFalse(sessionA?.id == sessionB?.id, "Session B must be a fresh session, not finalized session A")
        let isBActive = await sessionB?.isActive
        XCTAssertEqual(isBActive, true, "Session B must be active")

        // Speech B should process without throwing CancellationError
        try await wrapper.feedFragment(silenceChunk, source: .microphone) { _ in }

        // Speech B finalizes without error
        _ = try await wrapper.finalizeStreamingText(source: .microphone)

        try await wrapper.stopStreamingSession(source: .microphone)
    }

    func testSpeechBStartsWhileSpeechAIsStillActive() async throws {
        guard LocalParakeet.streamingModelsExist() else {
            throw XCTSkip("Parakeet streaming models are not installed.")
        }
        let wrapper = ParakeetVoiceToTextModel.shared
        let silenceChunk = Array(repeating: Float(0.0), count: 2560)

        // Utterance A starts and feeds audio
        try await wrapper.startStreamingSession(source: .microphone)
        let sessionA = await wrapper.streaming.session(for: .microphone)
        XCTAssertNotNil(sessionA)
        try await wrapper.feedFragment(silenceChunk, source: .microphone) { _ in }

        // Speech B starts while Speech A is still active (before finalize is called on A)
        try await wrapper.startStreamingSession(source: .microphone)
        let sessionB = await wrapper.streaming.session(for: .microphone)
        XCTAssertNotNil(sessionB)
        XCTAssertFalse(sessionA?.id == sessionB?.id, "Session B must be a new session")
        let isBActive = await sessionB?.isActive
        XCTAssertEqual(isBActive, true, "Session B must be active")

        // Speech B feeds audio into its own session without throwing CancellationError
        try await wrapper.feedFragment(silenceChunk, source: .microphone) { _ in }

        // Speech A finalizes (pops retiring session A)
        _ = try await wrapper.finalizeStreamingText(source: .microphone)
        let isAActiveAfterFinalize = await sessionA?.isActive
        XCTAssertEqual(isAActiveAfterFinalize, false, "Retiring session A must be finished and torn down")

        // Active session B is still active while session A was finalized
        let isBStillActive = await sessionB?.isActive
        XCTAssertEqual(isBStillActive, true, "Session B must still be active while session A was finalized")

        // Speech B finalizes (finalizes active session B)
        _ = try await wrapper.finalizeStreamingText(source: .microphone)
        let isBActiveAfterFinalize = await sessionB?.isActive
        XCTAssertEqual(isBActiveAfterFinalize, false, "Session B must now be finalized")

        try await wrapper.stopStreamingSession(source: .microphone)
    }

    func testOfflineFallbackDoesNotMutateNewActiveSessionB() async throws {
        guard LocalParakeet.streamingModelsExist() else {
            throw XCTSkip("Parakeet streaming models are not installed.")
        }
        let wrapper = ParakeetVoiceToTextModel.shared
        let silenceChunk = Array(repeating: Float(0.0), count: 2560)

        // Speech A starts
        try await wrapper.startStreamingSession(source: .microphone)
        try await wrapper.feedFragment(silenceChunk, source: .microphone) { _ in }

        // Speech B starts before offline fallback finishes
        try await wrapper.startStreamingSession(source: .microphone)
        let sessionB = await wrapper.streaming.session(for: .microphone)
        XCTAssertNotNil(sessionB)
        let isBActiveBeforeFallback = await sessionB?.isActive
        XCTAssertEqual(isBActiveBeforeFallback, true)

        // Offline fallback for Speech A finishes with samples
        _ = try? await wrapper.finalizeStreamingText(samples: silenceChunk, source: .microphone)

        // Session B must NOT have been mutated into .finalized by Speech A's fallback
        let isBActiveAfterFallback = await sessionB?.isActive
        XCTAssertEqual(isBActiveAfterFallback, true, "Session B must remain active after Speech A offline fallback")

        // Speech B feeds audio and does NOT throw CancellationError
        do {
            try await wrapper.feedFragment(silenceChunk, source: .microphone) { _ in }
        } catch {
            XCTFail("Session B must not throw error on feeding audio after offline fallback: \(error)")
        }

        try await wrapper.stopStreamingSession(source: .microphone)
    }

    func testTeardownDuringFinishDoesNotResurrectState() async throws {
        guard LocalParakeet.streamingModelsExist() else {
            throw XCTSkip("Parakeet streaming models are not installed.")
        }
        let manager = StreamingEouAsrManager(chunkSize: .ms160)
        try await manager.loadModels(from: LocalParakeet.getStreamingModelsDirectory(chunkSize: .ms160))
        let session = ParakeetStreamingSession(source: .microphone, manager: manager)

        // Launch real finish task (running CoreML decode in background)
        let finishTask = Task {
            try await session.finish()
        }

        // Give finishTask a moment to enter manager.finish()
        try await Task.sleep(nanoseconds: 2_000_000)

        // Call teardown concurrently while finish() is in-flight
        await session.teardown()
        let transcript = try await finishTask.value

        let isTornDown = await session.isTornDown
        XCTAssertTrue(isTornDown, "Session must stay torn down and not resurrect to .finalized")
        // Computed transcript is returned and not discarded
        XCTAssertNotNil(transcript)
    }

    func testParallelFinishCallsReturnSameResult() async throws {
        guard LocalParakeet.streamingModelsExist() else {
            throw XCTSkip("Parakeet streaming models are not installed.")
        }
        let manager = StreamingEouAsrManager(chunkSize: .ms160)
        try await manager.loadModels(from: LocalParakeet.getStreamingModelsDirectory(chunkSize: .ms160))
        let session = ParakeetStreamingSession(source: .microphone, manager: manager)

        // Parallel finish calls on an ACTIVE session
        async let res1 = session.finish()
        async let res2 = session.finish()

        let (t1, t2) = try await (res1, res2)
        XCTAssertEqual(t1, t2, "Parallel finish calls on active session must return identical transcript via finishTask")
    }
}
