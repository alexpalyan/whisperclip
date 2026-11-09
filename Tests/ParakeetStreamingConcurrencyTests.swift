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

        await withTaskGroup(of: StreamingEouAsrManager.self) { group in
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
    }

    func testSessionDetachAndReload() async throws {
        let streaming = ParakeetStreamingSessions()
        let manager1 = try await streaming.session(for: .microphone) {
            StreamingEouAsrManager(chunkSize: .ms160)
        }
        let detached = await streaming.detach(.microphone)
        XCTAssertNotNil(detached)
        let sessionCount = await streaming.sessionCount(for: .microphone)
        XCTAssertEqual(sessionCount, 0)

        let manager2 = try await streaming.session(for: .microphone) {
            StreamingEouAsrManager(chunkSize: .ms160)
        }
        XCTAssertFalse(manager1 === manager2)
    }

    func testStreamingSessionsTextIsolation() async {
        let streaming = ParakeetStreamingSessions()
        await streaming.setLatest("hello wor", for: .microphone)
        var best = await streaming.best(source: .microphone)
        XCTAssertEqual(best, "hello wor")

        await streaming.setFinalized("hello world", for: .microphone)
        best = await streaming.best(source: .microphone)
        XCTAssertEqual(best, "hello world")

        let finalized = await streaming.finalized(source: .microphone)
        XCTAssertEqual(finalized, "hello world")

        await streaming.reset(source: .microphone)
        best = await streaming.best(source: .microphone)
        XCTAssertNil(best)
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
