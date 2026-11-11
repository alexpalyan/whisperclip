import AVFoundation
import XCTest
import FluidAudio
@testable import WhisperClip

final class ParakeetStreamingConcurrencyTests: XCTestCase {
    private func makeManager() -> StreamingEouAsrManager {
        StreamingEouAsrManager(chunkSize: .ms160)
    }

    func testSingleFlightStartLoaderInvokedOncePerUtterance() async throws {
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
        let utterance = UUID()

        let sessions = await withTaskGroup(of: ParakeetStreamingSession.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    try! await streaming.session(for: utterance, source: .microphone) {
                        counter.increment()
                        try await Task.sleep(nanoseconds: 50_000_000)
                        return StreamingEouAsrManager(chunkSize: .ms160)
                    }
                }
            }
            var result: [ParakeetStreamingSession] = []
            for await session in group { result.append(session) }
            return result
        }

        XCTAssertEqual(counter.count, 1, "Loader should be invoked exactly once for 20 concurrent start calls")
        XCTAssertEqual(Set(sessions.map(\.id)).count, 1, "All callers must receive the same session")
    }

    func testSessionsForSameSourceAreIndependentPerUtterance() async throws {
        let streaming = ParakeetStreamingSessions()
        let utteranceA = UUID()
        let utteranceB = UUID()
        let sessionA = try await streaming.session(for: utteranceA, source: .microphone) { self.makeManager() }
        let sessionB = try await streaming.session(for: utteranceB, source: .microphone) { self.makeManager() }
        XCTAssertFalse(sessionA === sessionB)

        // Routing is by utterance: a late fragment for A resolves to A even though B is newer.
        let routedA = try await streaming.session(for: utteranceA, source: .microphone) { self.makeManager() }
        XCTAssertTrue(routedA === sessionA, "Fragments for utterance A must never be routed into B")

        await sessionA.setFinalizedText("text A")
        await sessionB.setFinalizedText("text B")
        let bestA = await streaming.best(utteranceID: utteranceA)
        let bestB = await streaming.best(utteranceID: utteranceB)
        XCTAssertEqual(bestA, "text A")
        XCTAssertEqual(bestB, "text B")
    }

    func testStopOneUtteranceDoesNotAffectAnother() async throws {
        let streaming = ParakeetStreamingSessions()
        let utteranceA = UUID()
        let utteranceB = UUID()
        let sessionA = try await streaming.session(for: utteranceA, source: .microphone) { self.makeManager() }
        let sessionB = try await streaming.session(for: utteranceB, source: .microphone) { self.makeManager() }
        await sessionB.setFinalizedText("text B")

        let stopped = await streaming.stop(utteranceID: utteranceA)
        XCTAssertTrue(stopped === sessionA)
        await stopped?.teardown()

        let existingB = await streaming.existing(utteranceID: utteranceB)
        XCTAssertTrue(existingB === sessionB)
        let bestB = await streaming.best(utteranceID: utteranceB)
        XCTAssertEqual(bestB, "text B")
        let isBTornDown = await sessionB.isTornDown
        XCTAssertFalse(isBTornDown)
    }

    func testStoppedUtteranceIsNotResurrected() async throws {
        let streaming = ParakeetStreamingSessions()
        let utterance = UUID()
        _ = try await streaming.session(for: utterance, source: .microphone) { self.makeManager() }
        _ = await streaming.stop(utteranceID: utterance)

        do {
            _ = try await streaming.session(for: utterance, source: .microphone) { self.makeManager() }
            XCTFail("A stopped utterance must not start a new session")
        } catch is CancellationError {
            // Expected
        }
        let existing = await streaming.existing(utteranceID: utterance)
        XCTAssertNil(existing)

        // Model-level feed for a stopped utterance is a silent no-op (no models needed: it never reaches the loader).
        let wrapper = ParakeetVoiceToTextModel.shared
        let stoppedAtModel = UUID()
        try await wrapper.stopStreamingSession(utteranceID: stoppedAtModel)
        try await wrapper.feedFragment([0.1, 0.2], source: .microphone, utteranceID: stoppedAtModel) { _ in }
        let afterFeed = await wrapper.streaming.existing(utteranceID: stoppedAtModel)
        XCTAssertNil(afterFeed)
    }

    func testStopAllForSourceLeavesOtherSourceUntouched() async throws {
        let streaming = ParakeetStreamingSessions()
        let mic1 = UUID(), mic2 = UUID(), sys = UUID()
        _ = try await streaming.session(for: mic1, source: .microphone) { self.makeManager() }
        _ = try await streaming.session(for: mic2, source: .microphone) { self.makeManager() }
        let sysSession = try await streaming.session(for: sys, source: .system) { self.makeManager() }

        let stopped = await streaming.stopAll(source: .microphone)
        XCTAssertEqual(stopped.count, 2)
        for session in stopped { await session.teardown() }

        let micAfter1 = await streaming.existing(utteranceID: mic1)
        let micAfter2 = await streaming.existing(utteranceID: mic2)
        XCTAssertNil(micAfter1)
        XCTAssertNil(micAfter2)
        let sysAfter = await streaming.existing(utteranceID: sys)
        XCTAssertTrue(sysAfter === sysSession)
    }

    func testStopDuringSlowLoaderThrowsCancellationAndLeavesNoOrphan() async throws {
        let streaming = ParakeetStreamingSessions()
        let utterance = UUID()

        final class Box: @unchecked Sendable {
            private var continuation: CheckedContinuation<StreamingEouAsrManager, Never>?
            private var created: ParakeetStreamingSession?
            private let lock = NSLock()

            func setContinuation(_ cont: CheckedContinuation<StreamingEouAsrManager, Never>) {
                lock.withLock { continuation = cont }
            }

            var hasContinuation: Bool { lock.withLock { continuation != nil } }

            func resume(with manager: StreamingEouAsrManager) {
                let cont = lock.withLock { () -> CheckedContinuation<StreamingEouAsrManager, Never>? in
                    let c = continuation
                    continuation = nil
                    return c
                }
                cont?.resume(returning: manager)
            }

            func setCreated(_ session: ParakeetStreamingSession) { lock.withLock { created = session } }
            var session: ParakeetStreamingSession? { lock.withLock { created } }
        }
        let box = Box()

        let startTask = Task<ParakeetStreamingSession, Error> {
            try await streaming.session(
                for: utterance,
                source: .microphone,
                onSessionCreated: { box.setCreated($0) }
            ) {
                await withCheckedContinuation { box.setContinuation($0) }
            }
        }

        while !box.hasContinuation {
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        _ = await streaming.stop(utteranceID: utterance)
        box.resume(with: StreamingEouAsrManager(chunkSize: .ms160))

        do {
            _ = try await startTask.value
            XCTFail("Start must throw CancellationError because the utterance was stopped during loading")
        } catch is CancellationError {
            // Expected
        }

        guard let orphan = box.session else {
            XCTFail("Session should have been created before the stopped check failed")
            return
        }
        var isTornDown = false
        for _ in 0..<50 {
            if await orphan.isTornDown {
                isTornDown = true
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(isTornDown, "Orphan session must be torn down")
        let existing = await streaming.existing(utteranceID: utterance)
        XCTAssertNil(existing)
    }

    func testConcurrentStreamingStress() async throws {
        guard LocalParakeet.streamingModelsExist() else {
            throw XCTSkip("Parakeet streaming models are not installed.")
        }

        let wrapper = ParakeetVoiceToTextModel.shared
        // 160 ms of silence at 16000 Hz = 2560 samples
        let silenceChunk = Array(repeating: Float(0.0), count: 2560)
        let utterances = (0..<4).map { _ in UUID() }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<200 {
                let utterance = utterances[(i / 4) % utterances.count]
                group.addTask {
                    do {
                        switch i % 4 {
                        case 0:
                            try await wrapper.startStreamingSession(source: .microphone, utteranceID: utterance)
                        case 1:
                            try await wrapper.feedFragment(silenceChunk, source: .microphone, utteranceID: utterance) { _ in }
                        case 2:
                            _ = try await wrapper.finalizeStreamingText(source: .microphone, utteranceID: utterance)
                        case 3:
                            try await wrapper.stopStreamingSession(utteranceID: utterance)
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

        try? await wrapper.stopStreamingSessions(source: .microphone)
        for utterance in utterances {
            let leftover = await wrapper.streaming.existing(utteranceID: utterance)
            XCTAssertNil(leftover, "No session may remain after stopping the source")
        }
    }

    func testUtteranceBStartsWhileAIsFinishingKeepsSessionsSeparate() async throws {
        guard LocalParakeet.streamingModelsExist() else {
            throw XCTSkip("Parakeet streaming models are not installed.")
        }
        let wrapper = ParakeetVoiceToTextModel.shared
        let silenceChunk = Array(repeating: Float(0.0), count: 2560)
        let utteranceA = UUID()
        let utteranceB = UUID()

        try await wrapper.startStreamingSession(source: .microphone, utteranceID: utteranceA)
        try await wrapper.feedFragment(silenceChunk, source: .microphone, utteranceID: utteranceA) { _ in }
        guard let sessionA = await wrapper.streaming.existing(utteranceID: utteranceA) else {
            return XCTFail("Session A must exist")
        }

        // A's finalize decodes in the background while B starts.
        let finalizeA = Task {
            try await wrapper.finalizeStreamingText(source: .microphone, utteranceID: utteranceA)
        }
        try await wrapper.startStreamingSession(source: .microphone, utteranceID: utteranceB)
        try await wrapper.feedFragment(silenceChunk, source: .microphone, utteranceID: utteranceB) { _ in }
        guard let sessionB = await wrapper.streaming.existing(utteranceID: utteranceB) else {
            return XCTFail("Session B must exist")
        }
        XCTAssertFalse(sessionA === sessionB)

        _ = try await finalizeA.value
        let isAActive = await sessionA.isActive
        let isBActive = await sessionB.isActive
        XCTAssertFalse(isAActive, "A must be finalized by its own finalize call")
        XCTAssertTrue(isBActive, "A's finalize must not finish B")

        _ = try await wrapper.finalizeStreamingText(source: .microphone, utteranceID: utteranceB)
        let isBActiveAfter = await sessionB.isActive
        XCTAssertFalse(isBActiveAfter, "B is finalized by its own finalize call")

        try await wrapper.stopStreamingSession(utteranceID: utteranceA)
        try await wrapper.stopStreamingSession(utteranceID: utteranceB)
    }

    func testTailFragmentsForAAfterBStartedDoNotReachB() async throws {
        guard LocalParakeet.streamingModelsExist() else {
            throw XCTSkip("Parakeet streaming models are not installed.")
        }
        let wrapper = ParakeetVoiceToTextModel.shared
        let silenceChunk = Array(repeating: Float(0.0), count: 2560)
        let utteranceA = UUID()
        let utteranceB = UUID()

        try await wrapper.startStreamingSession(source: .microphone, utteranceID: utteranceA)
        try await wrapper.startStreamingSession(source: .microphone, utteranceID: utteranceB)

        // Late fragment of A is processed by A's session; B's session stays untouched and active.
        try await wrapper.feedFragment(silenceChunk, source: .microphone, utteranceID: utteranceA) { _ in }
        let routed = try await wrapper.streaming.session(for: utteranceA, source: .microphone) {
            StreamingEouAsrManager(chunkSize: .ms160)
        }
        let sessionB = await wrapper.streaming.existing(utteranceID: utteranceB)
        XCTAssertFalse(routed === sessionB)
        let isBActive = await sessionB?.isActive
        XCTAssertEqual(isBActive, true)

        // A is stopped; a still-queued tail fragment for A must not resurrect it or touch B.
        try await wrapper.stopStreamingSession(utteranceID: utteranceA)
        try await wrapper.feedFragment(silenceChunk, source: .microphone, utteranceID: utteranceA) { _ in }
        let resurrected = await wrapper.streaming.existing(utteranceID: utteranceA)
        XCTAssertNil(resurrected)
        let isBStillActive = await sessionB?.isActive
        XCTAssertEqual(isBStillActive, true)

        try await wrapper.stopStreamingSession(utteranceID: utteranceB)
    }

    func testOfflineFallbackForADoesNotMutateB() async throws {
        guard LocalParakeet.streamingModelsExist() else {
            throw XCTSkip("Parakeet streaming models are not installed.")
        }
        let wrapper = ParakeetVoiceToTextModel.shared
        let silenceChunk = Array(repeating: Float(0.0), count: 2560)
        let utteranceA = UUID()
        let utteranceB = UUID()

        try await wrapper.startStreamingSession(source: .microphone, utteranceID: utteranceA)
        try await wrapper.feedFragment(silenceChunk, source: .microphone, utteranceID: utteranceA) { _ in }
        try await wrapper.startStreamingSession(source: .microphone, utteranceID: utteranceB)
        let sessionB = await wrapper.streaming.existing(utteranceID: utteranceB)

        _ = try? await wrapper.finalizeStreamingText(samples: silenceChunk, source: .microphone, utteranceID: utteranceA)

        let isBActive = await sessionB?.isActive
        XCTAssertEqual(isBActive, true, "B must remain active after A's finalize + offline fallback")
        try await wrapper.feedFragment(silenceChunk, source: .microphone, utteranceID: utteranceB) { _ in }

        try await wrapper.stopStreamingSessions(source: .microphone)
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

        // Teardown races with finish(); whichever order the actor picks, teardown must win the final state
        // and finish() must still return its transcript.
        await session.teardown()
        _ = try await finishTask.value

        let isTornDown = await session.isTornDown
        XCTAssertTrue(isTornDown, "Session must stay torn down and not resurrect to .finalized")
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
