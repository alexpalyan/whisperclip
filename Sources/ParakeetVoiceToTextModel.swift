import Foundation
@preconcurrency import AVFoundation
import FluidAudio

/// Manages one streaming ASR session for a single utterance.
///
/// Encapsulates `StreamingEouAsrManager` and serializes `process`, `finish`,
/// and `teardown` calls via an internal FIFO task chain (`inFlightOperation`).
/// Partial tokens are processed in strict FIFO order through an `AsyncStream`.
actor ParakeetStreamingSession {
    enum State: Equatable {
        case active
        case finishing
        case finalized(String)
        case tornDown
    }

    nonisolated let id = UUID()
    let source: AudioSource
    private let manager: StreamingEouAsrManager
    private(set) var state: State = .active
    private var inFlightOperation: Task<Void, Never>?
    private var finishTask: Task<String, Error>?
    private var latestText: String = ""
    private var finalizedText: String? = nil
    private var currentTokenCallback: (@MainActor @Sendable (String) -> Void)?
    private var didSetupCallbacks = false
    private var partialContinuation: AsyncStream<String>.Continuation?
    private var partialConsumerTask: Task<Void, Never>?

    init(source: AudioSource, manager: StreamingEouAsrManager) {
        self.source = source
        self.manager = manager
    }

    var isTornDown: Bool {
        state == .tornDown
    }

    var isActive: Bool {
        state == .active
    }

    func setupCallbacks(model: ParakeetVoiceToTextModel?) async {
        guard !didSetupCallbacks else { return }
        didSetupCallbacks = true
        let source = self.source

        // FIFO stream for partial transcripts
        let (stream, continuation) = AsyncStream.makeStream(of: String.self)
        self.partialContinuation = continuation

        self.partialConsumerTask = Task { [weak self] in
            for await text in stream {
                guard let self, !Task.isCancelled else { break }
                await self.applyPartial(text)
            }
        }

        await manager.setPartialCallback { text in
            continuation.yield(text)
        }

        await manager.setEouCallback { [weak self] _ in
            guard let self else { return }
            Task {
                let isActive = await self.isActive
                guard isActive else { return }
                await MainActor.run {
                    model?.onEOU?(source)
                }
            }
        }
    }

    func setTokenCallback(_ callback: @escaping @MainActor @Sendable (String) -> Void) {
        self.currentTokenCallback = callback
    }

    private func applyPartial(_ text: String) async {
        guard state == .active || state == .finishing else { return }
        latestText = text
        if let onToken = currentTokenCallback {
            let truncated = applyLastWordTruncation(text)
            await MainActor.run {
                onToken(truncated)
            }
        }
    }

    private func enqueue<T: Sendable>(_ operation: @escaping @Sendable (StreamingEouAsrManager) async throws -> T) async throws -> T {
        guard state == .active else {
            throw CancellationError()
        }
        let manager = self.manager
        let previous = inFlightOperation
        let task = Task<T, Error> {
            _ = await previous?.result
            return try await operation(manager)
        }
        inFlightOperation = Task { _ = await task.result }
        return try await task.value
    }

    func process(samples: [Float]) async throws {
        _ = try await enqueue { manager in
            let buffer = try ParakeetVoiceToTextModel.audioBuffer(from: samples)
            _ = try await manager.process(audioBuffer: buffer)
        }
    }

    var bestText: String? {
        if let finalized = finalizedText?.trimmingCharacters(in: .whitespacesAndNewlines), !finalized.isEmpty {
            return finalized
        }
        let latest = latestText.trimmingCharacters(in: .whitespacesAndNewlines)
        return latest.isEmpty ? nil : latest
    }

    func setFinalizedText(_ text: String) {
        finalizedText = text
        latestText = text
        state = .finalized(text)
    }

    func finish() async throws -> String {
        switch state {
        case .finalized(let text):
            return text
        case .tornDown:
            return finalizedText ?? latestText
        case .finishing:
            if let finishTask {
                return (try? await finishTask.value) ?? finalizedText ?? latestText
            }
            return finalizedText ?? latestText
        case .active:
            state = .finishing
            let manager = self.manager
            let previous = inFlightOperation
            let task = Task<String, Error> {
                _ = await previous?.result
                return try await manager.finish().trimmingCharacters(in: .whitespacesAndNewlines)
            }
            self.finishTask = task
            inFlightOperation = Task { _ = await task.result }
            do {
                let transcript = try await task.value
                self.finalizedText = transcript
                if state == .finishing {
                    self.state = .finalized(transcript)
                }
                return transcript
            } catch {
                if state == .finishing {
                    self.state = .tornDown
                }
                throw error
            }
        }
    }

    func teardown() async {
        guard state != .tornDown else { return }
        let previousState = state
        state = .tornDown

        partialContinuation?.finish()
        partialConsumerTask?.cancel()

        // Wait for all in-flight operations on manager (process / finish) to finish completely
        _ = await inFlightOperation?.result

        if case .finalized = previousState {
            // Already finished
        } else if case .finishing = previousState {
            // Finish was in-flight and called manager.finish() via inFlightOperation above.
            // Do not call manager.finish() again.
        } else {
            _ = try? await manager.finish()
        }
        await manager.reset()
    }
}

/// Actor managing streaming sessions, keyed by utterance ID.
///
/// A session belongs to exactly one utterance, so late work for utterance A
/// (queued fragments, finalize, stop) can never touch utterance B, even when
/// both are on the same audio source. Stopping an utterance is terminal.
actor ParakeetStreamingSessions {
    private struct Starting {
        let source: AudioSource
        let task: Task<ParakeetStreamingSession, Error>
    }

    private var sessions: [UUID: ParakeetStreamingSession] = [:]
    private var starting: [UUID: Starting] = [:]
    private var stopped: Set<UUID> = []

    /// Returns the session for the utterance, or awaits an in-flight start.
    /// Does not start a new session.
    func existing(utteranceID: UUID) async -> ParakeetStreamingSession? {
        if let session = sessions[utteranceID] {
            return session
        }
        if let inFlight = starting[utteranceID] {
            return try? await inFlight.task.value
        }
        return nil
    }

    /// Returns the session for the utterance, starting it (single-flight) if needed.
    /// Throws `CancellationError` if the utterance was already stopped.
    func session(
        for utteranceID: UUID,
        source: AudioSource,
        model: ParakeetVoiceToTextModel? = nil,
        onSessionCreated: (@Sendable (ParakeetStreamingSession) -> Void)? = nil,
        loader: @escaping @Sendable () async throws -> StreamingEouAsrManager
    ) async throws -> ParakeetStreamingSession {
        guard !stopped.contains(utteranceID) else { throw CancellationError() }
        if let existing = sessions[utteranceID] {
            return existing
        }
        if let inFlight = starting[utteranceID] {
            return try await inFlight.task.value
        }

        let task = Task { [self] () -> ParakeetStreamingSession in
            do {
                let manager = try await loader()
                return try await self.storeSession(
                    utteranceID: utteranceID,
                    source: source,
                    manager: manager,
                    model: model,
                    onSessionCreated: onSessionCreated
                )
            } catch {
                self.starting.removeValue(forKey: utteranceID)
                throw error
            }
        }
        starting[utteranceID] = Starting(source: source, task: task)
        return try await task.value
    }

    private func storeSession(
        utteranceID: UUID,
        source: AudioSource,
        manager: StreamingEouAsrManager,
        model: ParakeetVoiceToTextModel?,
        onSessionCreated: (@Sendable (ParakeetStreamingSession) -> Void)?
    ) async throws -> ParakeetStreamingSession {
        let session = ParakeetStreamingSession(source: source, manager: manager)
        onSessionCreated?(session)
        guard !stopped.contains(utteranceID) else {
            // Stopped while the loader was running: do not leave an orphan session.
            Task { await session.teardown() }
            throw CancellationError()
        }
        await session.setupCallbacks(model: model)
        guard !stopped.contains(utteranceID) else {
            Task { await session.teardown() }
            throw CancellationError()
        }
        sessions[utteranceID] = session
        starting.removeValue(forKey: utteranceID)
        return session
    }

    /// Terminally stops one utterance. Returns its session (if any) for teardown.
    func stop(utteranceID: UUID) -> ParakeetStreamingSession? {
        stopped.insert(utteranceID)
        starting.removeValue(forKey: utteranceID)?.task.cancel()
        return sessions.removeValue(forKey: utteranceID)
    }

    /// Terminally stops every utterance on a source (meeting stop).
    func stopAll(source: AudioSource) -> [ParakeetStreamingSession] {
        let startingIDs = starting.filter { $0.value.source == source }.map(\.key)
        let sessionIDs = sessions.filter { $0.value.source == source }.map(\.key)
        for id in startingIDs {
            stopped.insert(id)
            starting.removeValue(forKey: id)?.task.cancel()
        }
        return sessionIDs.compactMap { id in
            stopped.insert(id)
            return sessions.removeValue(forKey: id)
        }
    }

    func best(utteranceID: UUID) async -> String? {
        await sessions[utteranceID]?.bestText
    }
}

final class ParakeetVoiceToTextModel: VoiceToTextProtocol, @unchecked Sendable {
    static let shared = ParakeetVoiceToTextModel()
    private let managerLock = NSLock()
    private var _manager: AsrManager?
    private var manager: AsrManager? {
        get { managerLock.withLock { _manager } }
        set { managerLock.withLock { _manager = newValue } }
    }
    let streaming = ParakeetStreamingSessions()
    @MainActor var onEOU: (@MainActor @Sendable (AudioSource) -> Void)?

    private init() {
        self._manager = nil
    }

    func load() async throws {
        // Always reload to ensure manager is valid (handles stale cache)
        do {
            let loaded = try await LocalParakeet.loadModel()
            self.manager = loaded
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

    func startStreamingSession(source: AudioSource, utteranceID: UUID) async throws {
        _ = try await getOrStartSession(source: source, utteranceID: utteranceID)
    }

    private func getOrStartSession(source: AudioSource, utteranceID: UUID) async throws -> ParakeetStreamingSession {
        try await streaming.session(for: utteranceID, source: source, model: self) { [weak self] in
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
        utteranceID: UUID,
        onToken: @escaping @MainActor @Sendable (String) -> Void
    ) async throws {
        guard !samples.isEmpty else { return }
        do {
            let session = try await getOrStartSession(source: source, utteranceID: utteranceID)
            await session.setTokenCallback(onToken)
            try await session.process(samples: samples)
        } catch is CancellationError {
            // Utterance was stopped or finalized while the fragment was being processed
        }
    }

    func bestStreamingText(source: AudioSource, utteranceID: UUID) async -> String? {
        await streaming.best(utteranceID: utteranceID)
    }

    func finalizeStreamingText(source: AudioSource, utteranceID: UUID) async throws -> String? {
        guard let session = await streaming.existing(utteranceID: utteranceID) else {
            return nil
        }

        let transcript: String
        do {
            transcript = try await session.finish()
        } catch is CancellationError {
            return await bestStreamingText(source: source, utteranceID: utteranceID)
        }

        if !transcript.isEmpty {
            return transcript
        }

        return await bestStreamingText(source: source, utteranceID: utteranceID)
    }

    func finalizeStreamingText(samples: [Float], source: AudioSource, utteranceID: UUID) async throws -> String? {
        let streamingTranscript = try await finalizeStreamingText(source: source, utteranceID: utteranceID)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !streamingTranscript.isEmpty {
            return streamingTranscript
        }

        let offlineTranscript = try await transcribeSamplesOffline(samples)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !offlineTranscript.isEmpty {
            return offlineTranscript
        }

        return nil
    }

    func stopStreamingSession(utteranceID: UUID) async throws {
        await streaming.stop(utteranceID: utteranceID)?.teardown()
    }

    func stopStreamingSessions(source: AudioSource) async throws {
        for session in await streaming.stopAll(source: source) {
            await session.teardown()
        }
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
