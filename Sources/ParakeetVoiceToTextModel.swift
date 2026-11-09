import Foundation
import AVFoundation
import FluidAudio

/// Manages a single active streaming ASR session for an AudioSource.
///
/// Encapsulates `StreamingEouAsrManager` and serializes `process`, `finish`,
/// and `teardown` calls via an internal FIFO task chain (`processingChain`).
/// This prevents FluidAudio actor re-entrancy from allowing `reset()` to
/// wipe encoder states while a `processChunkAndDecode` is in flight.
actor ParakeetStreamingSession {
    nonisolated let id = UUID()
    let source: AudioSource
    private let manager: StreamingEouAsrManager
    private(set) var isTornDown: Bool = false
    private var inFlightProcessingCount = 0
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var latestText: String = ""
    private var finalizedText: String? = nil
    private var currentTokenCallback: (@MainActor @Sendable (String) -> Void)?
    private var didSetupCallbacks = false

    init(source: AudioSource, manager: StreamingEouAsrManager) {
        self.source = source
        self.manager = manager
    }

    func setupCallbacks(onEOU: (@MainActor @Sendable (AudioSource) -> Void)?) async {
        guard !didSetupCallbacks else { return }
        didSetupCallbacks = true
        let source = self.source
        await manager.setPartialCallback { [weak self] text in
            guard let self else { return }
            Task {
                await self.handlePartial(text)
            }
        }
        await manager.setEouCallback { _ in
            Task { @MainActor in
                onEOU?(source)
            }
        }
    }

    func setTokenCallback(_ callback: @escaping @MainActor @Sendable (String) -> Void) {
        self.currentTokenCallback = callback
    }

    private func handlePartial(_ text: String) {
        guard !isTornDown else { return }
        latestText = text
        if let onToken = currentTokenCallback {
            let truncated = applyLastWordTruncation(text)
            Task { @MainActor in
                onToken(truncated)
            }
        }
    }

    func process(samples: [Float]) async throws {
        guard !isTornDown else {
            throw CancellationError()
        }
        let buffer = try ParakeetVoiceToTextModel.audioBuffer(from: samples)
        inFlightProcessingCount += 1
        defer {
            inFlightProcessingCount -= 1
            if inFlightProcessingCount == 0 && !idleWaiters.isEmpty {
                let waiters = idleWaiters
                idleWaiters.removeAll()
                for waiter in waiters {
                    waiter.resume()
                }
            }
        }
        _ = try await manager.process(audioBuffer: buffer)
    }

    private func waitUntilIdle() async {
        guard inFlightProcessingCount > 0 else { return }
        await withCheckedContinuation { continuation in
            idleWaiters.append(continuation)
        }
    }

    var bestText: String? {
        if let finalized = finalizedText?.trimmingCharacters(in: .whitespacesAndNewlines), !finalized.isEmpty {
            return finalized
        }
        let latest = latestText.trimmingCharacters(in: .whitespacesAndNewlines)
        return latest.isEmpty ? nil : latest
    }

    var currentFinalizedText: String? {
        if let finalized = finalizedText?.trimmingCharacters(in: .whitespacesAndNewlines), !finalized.isEmpty {
            return finalized
        }
        return nil
    }

    func setFinalizedText(_ text: String) {
        finalizedText = text
        latestText = text
    }

    func finish() async throws -> String {
        if let finalized = currentFinalizedText {
            return finalized
        }

        await waitUntilIdle()
        guard !isTornDown else {
            return currentFinalizedText ?? latestText
        }
        if let finalized = currentFinalizedText {
            return finalized
        }
        let transcript = try await manager.finish().trimmingCharacters(in: .whitespacesAndNewlines)
        if !transcript.isEmpty {
            finalizedText = transcript
            latestText = transcript
        }
        return currentFinalizedText ?? latestText
    }

    func teardown() async {
        guard !isTornDown else { return }
        isTornDown = true
        // Wait for all in-flight process() chunks to finish completely before touching states.
        await waitUntilIdle()
        if finalizedText == nil {
            _ = try? await manager.finish()
        }
        await manager.reset()
    }
}

/// Actor managing the collection of per-source streaming sessions.
actor ParakeetStreamingSessions {
    private var sessions: [AudioSource: ParakeetStreamingSession] = [:]
    private var starting: [AudioSource: Task<ParakeetStreamingSession, Error>] = [:]
    private var startGenerations: [AudioSource: UUID] = [:]
    private var lastFinalizedText: [AudioSource: String] = [:]

    var activeSessionCount: Int {
        sessions.count
    }

    func sessionCount(for source: AudioSource) -> Int {
        sessions[source] != nil ? 1 : 0
    }

    /// Returns the active session for the given source, or awaits an in-flight starting session.
    /// Does not start a new session if none is active or starting.
    func session(for source: AudioSource) async -> ParakeetStreamingSession? {
        if let existing = sessions[source] {
            return existing
        }
        if let inFlight = starting[source] {
            return try? await inFlight.value
        }
        return nil
    }

    func session(
        for source: AudioSource,
        onEOU: (@MainActor @Sendable (AudioSource) -> Void)? = nil,
        loader: @escaping @Sendable () async throws -> StreamingEouAsrManager
    ) async throws -> ParakeetStreamingSession {
        if let existing = sessions[source] {
            return existing
        }
        if let inFlight = starting[source] {
            return try await inFlight.value
        }

        let generation = UUID()
        startGenerations[source] = generation

        let task = Task {
            let manager = try await loader()
            let session = ParakeetStreamingSession(source: source, manager: manager)
            await session.setupCallbacks(onEOU: onEOU)
            return session
        }
        starting[source] = task

        do {
            let session = try await task.value
            guard startGenerations[source] == generation else {
                // Detach was called while loader was running.
                // Tear down the newly loaded session and throw CancellationError to avoid an orphan session.
                Task { await session.teardown() }
                throw CancellationError()
            }
            starting[source] = nil
            sessions[source] = session
            return session
        } catch {
            if startGenerations[source] == generation {
                starting[source] = nil
                startGenerations.removeValue(forKey: source)
            }
            throw error
        }
    }

    func detach(_ source: AudioSource) async -> ParakeetStreamingSession? {
        startGenerations.removeValue(forKey: source)
        let inFlight = starting.removeValue(forKey: source)
        inFlight?.cancel()
        let existing = sessions.removeValue(forKey: source)

        if let existing {
            return existing
        }
        if let inFlight, let session = try? await inFlight.value {
            return session
        }
        return nil
    }

    func best(source: AudioSource) async -> String? {
        if let session = sessions[source] {
            return await session.bestText
        }
        return lastFinalizedText[source]
    }

    func finalized(source: AudioSource) async -> String? {
        if let session = sessions[source] {
            return await session.currentFinalizedText
        }
        return lastFinalizedText[source]
    }

    func setFinalized(_ text: String, for source: AudioSource) async {
        lastFinalizedText[source] = text
        if let session = sessions[source] {
            await session.setFinalizedText(text)
        }
    }

    func reset(source: AudioSource) {
        lastFinalizedText[source] = nil
    }
}

final class ParakeetVoiceToTextModel: VoiceToTextProtocol, @unchecked Sendable {
    static let shared = ParakeetVoiceToTextModel()
    private var manager: AsrManager?
    let streaming = ParakeetStreamingSessions()
    var onEOU: (@MainActor @Sendable (AudioSource) -> Void)?

    private init() {
        self.manager = nil
    }

    func load() async throws {
        // Always reload to ensure manager is valid (handles stale cache)
        do {
            self.manager = try await LocalParakeet.loadModel()
        } catch {
            // Clear manager on failure
            self.manager = nil
            throw error
        }

        guard let manager = self.manager, await manager.isAvailable else {
            self.manager = nil
            throw NSError(domain: "Transcriber", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to load Parakeet model. Please try again later."])
        }
    }

    func process(filepath: String) async throws -> String {
        try await load()

        guard let manager = self.manager else {
            throw NSError(domain: "Transcriber", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Parakeet manager not available"])
        }

        if GenericHelper.logSensitiveData() {
            Logger.log("Sending transcription query to Parakeet (FluidAudio)", log: Logger.general)
        }
        let ts = TimeSpenter()

        // Transcribe using FluidAudio's URL-based API
        let audioURL = URL(fileURLWithPath: filepath)
        var decoderState = try TdtDecoderState()
        let result = try await manager.transcribe(audioURL, decoderState: &decoderState)
        let transcription = result.text

        if GenericHelper.logSensitiveData() {
            Logger.log("Received transcription result from Parakeet in \(ts.getDelay()) us", log: Logger.general)
            Logger.log("Parakeet transcription: '\(transcription)'", log: Logger.general)
        }

        if transcription.isEmpty {
            Logger.log("No transcription result received from Parakeet", log: Logger.general, type: .error)
            throw NSError(domain: "Transcriber", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "No transcription result received"])
        }

        return transcription
    }

    func processStream(
        filepath: String,
        onEvent: @escaping @MainActor @Sendable (StreamingTranscriptionEvent) -> Void,
        onToken: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> String {
        try await processStreamWithTimings(filepath: filepath, onEvent: onEvent, onToken: onToken).text
    }

    static func mapWordTimings(_ timings: [TokenTiming]?) -> [TimedWord]? {
        guard let timings, !timings.isEmpty else { return nil }
        let words = buildWordTimings(from: timings).map {
            TimedWord(text: $0.word, start: $0.startTime, end: $0.endTime)
        }
        return words.isEmpty ? nil : words
    }

    func processStreamWithTimings(
        filepath: String,
        onEvent: @escaping @MainActor @Sendable (StreamingTranscriptionEvent) -> Void,
        onToken: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> TimedTranscription {
        try await load()

        guard let manager = self.manager else {
            throw NSError(domain: "Transcriber", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Parakeet manager not available"])
        }

        if GenericHelper.logSensitiveData() {
            Logger.log("Sending streaming transcription query to Parakeet (FluidAudio)", log: Logger.general)
        }
        let ts = TimeSpenter()
        await MainActor.run {
            onEvent(.convertingAudio)
            onEvent(.decodingStarted)
        }

        let audioURL = URL(fileURLWithPath: filepath)
        var decoderState = try TdtDecoderState()
        let result = try await manager.transcribe(audioURL, decoderState: &decoderState)
        let transcription = result.text

        if GenericHelper.logSensitiveData() {
            Logger.log("Received streaming transcription result from Parakeet in \(ts.getDelay()) us", log: Logger.general)
            Logger.log("Parakeet streaming transcription: '\(transcription)'", log: Logger.general)
        }

        if !transcription.isEmpty {
            await MainActor.run {
                onEvent(.firstToken)
                onToken(transcription)
            }
        }

        await MainActor.run {
            onEvent(.finished)
        }

        return TimedTranscription(text: transcription, words: Self.mapWordTimings(result.tokenTimings))
    }

    func startStreamingSession(source: AudioSource) async throws {
        _ = try await getOrStartSession(for: source)
    }

    private func getOrStartSession(for source: AudioSource) async throws -> ParakeetStreamingSession {
        let onEOU = self.onEOU
        return try await streaming.session(for: source, onEOU: onEOU) { [weak self] in
            guard let self else {
                throw NSError(domain: "Transcriber", code: -1,
                              userInfo: [NSLocalizedDescriptionKey: "Parakeet model deallocated"])
            }
            return try await self.createStreamingManager()
        }
    }

    private func createStreamingManager() async throws -> StreamingEouAsrManager {
        let manager = StreamingEouAsrManager(chunkSize: .ms160)
        try await manager.loadModels(from: streamingModelsDirectory())
        return manager
    }

    func feedFragment(
        _ samples: [Float],
        source: AudioSource,
        onToken: @escaping @MainActor @Sendable (String) -> Void
    ) async throws {
        guard !samples.isEmpty else { return }
        let session = try await getOrStartSession(for: source)
        await session.setTokenCallback(onToken)
        do {
            try await session.process(samples: samples)
        } catch is CancellationError {
            // Session was stopped while fragment was in flight
        }
    }

    func bestStreamingText(source: AudioSource) async -> String? {
        await streaming.best(source: source)
    }

    func finalizeStreamingText(source: AudioSource) async throws -> String? {
        if let finalized = await streaming.finalized(source: source) {
            return finalized
        }

        guard let session = await streaming.session(for: source) else {
            return await bestStreamingText(source: source)
        }

        let transcript: String
        do {
            transcript = try await session.finish()
        } catch is CancellationError {
            return await bestStreamingText(source: source)
        }

        if !transcript.isEmpty {
            await streaming.setFinalized(transcript, for: source)
            return transcript
        }

        return await bestStreamingText(source: source)
    }

    func finalizeStreamingText(samples: [Float], source: AudioSource) async throws -> String? {
        let streamingTranscript = try await finalizeStreamingText(source: source)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !streamingTranscript.isEmpty {
            return streamingTranscript
        }

        let offlineTranscript = try await transcribeSamplesOffline(samples)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !offlineTranscript.isEmpty {
            await streaming.setFinalized(offlineTranscript, for: source)
            return offlineTranscript
        }

        return nil
    }

    func stopStreamingSession(source: AudioSource) async throws {
        guard let detached = await streaming.detach(source) else { return }
        await detached.teardown()
        await streaming.reset(source: source)
    }

    private func streamingModelsDirectory() -> URL {
        return LocalParakeet.getStreamingModelsDirectory(chunkSize: .ms160)
    }

    func transcribeSamplesForPreview(_ samples: [Float]) async throws -> String {
        try await transcribeSamplesOffline(samples)
    }

    private func transcribeSamplesOffline(_ samples: [Float]) async throws -> String {
        guard !samples.isEmpty else { return "" }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("parakeet_stream_finalize_\(UUID().uuidString).wav")
        defer {
            try? FileManager.default.removeItem(at: tempURL)
        }

        try writeWAVFile(samples: samples, to: tempURL)
        let manager = try await LocalParakeet.loadModel()
        var decoderState = try TdtDecoderState()
        let result = try await manager.transcribe(tempURL, decoderState: &decoderState)
        return result.text
    }

    static func audioBuffer(from samples: [Float]) throws -> AVAudioPCMBuffer {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16000,
            channels: 1,
            interleaved: false
        )!

        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.count)
        ) else {
            throw NSError(
                domain: "Transcriber",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to create streaming audio buffer"]
            )
        }

        buffer.frameLength = AVAudioFrameCount(samples.count)
        guard let channelData = buffer.floatChannelData?[0] else {
            throw NSError(
                domain: "Transcriber",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to access streaming audio channel data"]
            )
        }

        channelData.update(from: samples, count: samples.count)
        return buffer
    }

    private func writeWAVFile(samples: [Float], to url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.count)
        ) else {
            throw NSError(
                domain: "Transcriber",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to create Parakeet finalize buffer"]
            )
        }

        buffer.frameLength = AVAudioFrameCount(samples.count)
        guard let channelData = buffer.floatChannelData?[0] else {
            throw NSError(
                domain: "Transcriber",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to access Parakeet finalize buffer channel data"]
            )
        }

        channelData.update(from: samples, count: samples.count)
        let outputFile = try AVAudioFile(forWriting: url, settings: format.settings)
        try outputFile.write(from: buffer)
    }
}
