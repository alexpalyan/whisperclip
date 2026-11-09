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
        let startTask = Task<ParakeetStreamingSession, Error> {
            try await streaming.session(for: .microphone) {
                try await Task.sleep(nanoseconds: 100_000_000)
                return StreamingEouAsrManager(chunkSize: .ms160)
            }
        }

        // Give the task a moment to enter loader
        try await Task.sleep(nanoseconds: 10_000_000)

        // Detach while loader is still running
        _ = await streaming.detach(.microphone)

        do {
            _ = try await startTask.value
            XCTFail("Start task should have thrown CancellationError because it was detached during loading")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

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
}
