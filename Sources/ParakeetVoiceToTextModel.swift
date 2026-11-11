import Foundation
@preconcurrency import AVFoundation
import FluidAudio

/// Manages a single active streaming ASR session for an AudioSource.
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

    var isFinalized: Bool {
        switch state {
        case .finalized: return true
        default: return false
        }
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

    var currentFinalizedText: String? {
        if let finalized = finalizedText?.trimmingCharacters(in: .whitespacesAndNewlines), !finalized.isEmpty {
            return finalized
        }
        return nil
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

/// Actor managing per-source streaming sessions.
actor ParakeetStreamingSessions {
    private var sessions: [AudioSource: ParakeetStreamingSession] = [:]
    private var retiringSessions: [AudioSource: [ParakeetStreamingSession]] = [:]
    private var starting: [AudioSource: Task<ParakeetStreamingSession, Error>] = [:]
    private var startGenerations: [AudioSource: UUID] = [:]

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

    /// Starts a fresh streaming session for the source, retiring any existing session.
    func startNewSession(
        for source: AudioSource,
        model: ParakeetVoiceToTextModel? = nil,
        onSessionCreated: (@Sendable (ParakeetStreamingSession) -> Void)? = nil,
        loader: @escaping @Sendable () async throws -> StreamingEouAsrManager
    ) async throws -> ParakeetStreamingSession {
        if let existing = sessions.removeValue(forKey: source) {
            if await existing.isFinalized {
                Task { await existing.teardown() }
            } else {
                retiringSessions[source, default: []].append(existing)
            }
        }
        if let inFlight = starting.removeValue(forKey: source) {
            inFlight.cancel()
            startGenerations.removeValue(forKey: source)
        }

        return try await self.session(for: source, model: model, onSessionCreated: onSessionCreated, loader: loader)
    }

    func session(
        for source: AudioSource,
        model: ParakeetVoiceToTextModel? = nil,
        onSessionCreated: (@Sendable (ParakeetStreamingSession) -> Void)? = nil,
        loader: @escaping @Sendable () async throws -> StreamingEouAsrManager
    ) async throws -> ParakeetStreamingSession {
        if let existing = sessions[source] {
            if await existing.isActive {
                return existing
            }
            if sessions[source] === existing {
                sessions.removeValue(forKey: source)
                Task { await existing.teardown() }
            }
        }
        if let inFlight = starting[source] {
            return try await inFlight.value
        }

        let generation = UUID()
        startGenerations[source] = generation

        let task = Task { [self] () -> ParakeetStreamingSession in
            do {
                let manager = try await loader()
                return try await self.storeSession(
                    source: source,
                    manager: manager,
                    generation: generation,
                    model: model,
                    onSessionCreated: onSessionCreated
                )
            } catch {
                self.cleanupFailedStart(source: source, generation: generation)
                throw error
            }
        }
        starting[source] = task

        return try await task.value
    }

    private func storeSession(
        source: AudioSource,
        manager: StreamingEouAsrManager,
        generation: UUID,
        model: ParakeetVoiceToTextModel?,
        onSessionCreated: (@Sendable (ParakeetStreamingSession) -> Void)?
    ) async throws -> ParakeetStreamingSession {
        guard startGenerations[source] == generation else {
            // Detach was called while loader was running.
            // Tear down the newly loaded session and throw CancellationError to avoid an orphan session.
            let orphan = ParakeetStreamingSession(source: source, manager: manager)
            onSessionCreated?(orphan)
            Task { await orphan.teardown() }
            throw CancellationError()
        }
        let session = ParakeetStreamingSession(source: source, manager: manager)
        onSessionCreated?(session)
        await session.setupCallbacks(model: model)
        sessions[source] = session
        starting[source] = nil
        return session
    }

    private func cleanupFailedStart(source: AudioSource, generation: UUID) {
        if startGenerations[source] == generation {
            starting.removeValue(forKey: source)
            startGenerations.removeValue(forKey: source)
        }
    }

    /// Pops the oldest retired session for the given source that was superseded before being finalized.
    func popRetiringSession(for source: AudioSource) -> ParakeetStreamingSession? {
        guard var list = retiringSessions[source], !list.isEmpty else {
            return nil
        }
        let session = list.removeFirst()
        if list.isEmpty {
            retiringSessions.removeValue(forKey: source)
        } else {
            retiringSessions[source] = list
        }
        return session
    }

    func detach(_ source: AudioSource) -> ParakeetStreamingSession? {
        startGenerations.removeValue(forKey: source)
        let inFlight = starting.removeValue(forKey: source)
        inFlight?.cancel()
        return sessions.removeValue(forKey: source)
    }

    func detachAll(_ source: AudioSource) -> (active: ParakeetStreamingSession?, retiring: [ParakeetStreamingSession]) {
        startGenerations.removeValue(forKey: source)
        let inFlight = starting.removeValue(forKey: source)
        inFlight?.cancel()
        let active = sessions.removeValue(forKey: source)
        let retiring = retiringSessions.removeValue(forKey: source) ?? []
        return (active, retiring)
    }

    func best(source: AudioSource) async -> String? {
        if let session = sessions[source] {
            return await session.bestText
        }
        if let lastRetiring = retiringSessions[source]?.last {
            return await lastRetiring.bestText
        }
        return nil
    }

    func finalized(source: AudioSource) async -> String? {
        if let session = sessions[source] {
            return await session.currentFinalizedText
        }
        return nil
    }

    func reset(source: AudioSource) {
        retiringSessions.removeValue(forKey: source)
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

    func startStreamingSession(source: AudioSource) async throws {
        _ = try await streaming.startNewSession(for: source, model: self) { [weak self] in
            guard let self else {
                throw NSError(domain: "Transcriber", code: -1,
                              userInfo: [NSLocalizedDescriptionKey: "Parakeet model deallocated"])
            }
            return try await self.createStreamingManager()
        }
    }

    private func getOrStartSession(for source: AudioSource) async throws -> ParakeetStreamingSession {
        try await streaming.session(for: source, model: self) { [weak self] in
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
        do {
            let session = try await getOrStartSession(for: source)
            await session.setTokenCallback(onToken)
            try await session.process(samples: samples)
        } catch is CancellationError {
            // Session was stopped or start cancelled while fragment was being processed
        }
    }

    func bestStreamingText(source: AudioSource) async -> String? {
        await streaming.best(source: source)
    }

    func finalizeStreamingText(source: AudioSource) async throws -> String? {
        // If a previous session was retired because a new session started before it finalized,
        // pop and finalize that retiring session!
        if let retiring = await streaming.popRetiringSession(for: source) {
            let transcript = try? await retiring.finish()
            await retiring.teardown()
            if let transcript, !transcript.isEmpty {
                return transcript
            }
            return await retiring.bestText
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
            return offlineTranscript
        }

        return nil
    }

    func stopStreamingSession(source: AudioSource) async throws {
        let (active, retiring) = await streaming.detachAll(source)
        await active?.teardown()
        for session in retiring {
            await session.teardown()
        }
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
