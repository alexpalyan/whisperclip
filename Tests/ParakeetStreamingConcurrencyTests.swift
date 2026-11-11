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
        let session = try await streaming.session(for: .microphone) {
            StreamingEouAsrManager(chunkSize: .ms160)
        }

        await session.setFinalizedText("hello world")
        var best = await streaming.best(source: .microphone)
        XCTAssertEqual(best, "hello world")

        let finalized = await streaming.finalized(source: .microphone)
        XCTAssertEqual(finalized, "hello world")

        await streaming.reset(source: .microphone)
        // Reset clears container's lastFinalizedText, session's text remains on session
        best = await session.bestText
        XCTAssertEqual(best, "hello world")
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
        let streaming = ParakeetStreamingSessions()

        // Utterance A
        let sessionA = try await streaming.session(for: .microphone) {
            StreamingEouAsrManager(chunkSize: .ms160)
        }
        await sessionA.setFinalizedText("Segment A text")
        await streaming.setFinalized("Segment A text", for: .microphone)
        let isAActive = await sessionA.isActive
        XCTAssertFalse(isAActive)

        // Speech B starts during grace period (before stopStreamingSession is called)
        let sessionB = try await streaming.session(for: .microphone) {
            StreamingEouAsrManager(chunkSize: .ms160)
        }
        XCTAssertFalse(sessionA.id == sessionB.id, "A new session must be created for speech B, not the finalized session A")
        let isBActive = await sessionB.isActive
        XCTAssertTrue(isBActive, "New session B must be active")

        // sessionB should be able to process without throwing CancellationError
        let silenceChunk = Array(repeating: Float(0.0), count: 2560)
        do {
            try await sessionB.process(samples: silenceChunk)
        } catch is CancellationError {
            XCTFail("Active session B process must not throw CancellationError")
        } catch {
            // Expected uninitialized error from FluidAudio manager when models aren't loaded in unit tests
        }

        // Finalized text on streaming container must NOT return segment A text during segment B
        let candidate = await streaming.finalized(source: .microphone)
        XCTAssertNil(candidate, "finalized(source:) must not return Segment A text while Session B is active")
    }

    func testTeardownDuringFinishDoesNotResurrectState() async throws {
        let session = ParakeetStreamingSession(source: .microphone, manager: StreamingEouAsrManager(chunkSize: .ms160))

        // Launch finish task
        let finishTask = Task {
            try await session.finish()
        }

        // Call teardown concurrently
        await session.teardown()
        _ = try? await finishTask.value

        let isTornDown = await session.isTornDown
        XCTAssertTrue(isTornDown, "Session must stay torn down and not resurrect to .finalized")
    }

    func testParallelFinishCallsReturnSameResult() async throws {
        let session = ParakeetStreamingSession(source: .microphone, manager: StreamingEouAsrManager(chunkSize: .ms160))
        await session.setFinalizedText("Final transcript")

        async let res1 = session.finish()
        async let res2 = session.finish()

        let (t1, t2) = try await (res1, res2)
        XCTAssertEqual(t1, "Final transcript")
        XCTAssertEqual(t2, "Final transcript")
    }
}
