import Foundation
import AVFoundation
import FluidAudio

actor ParakeetStreamingSessions {
    private var sessions: [AudioSource: StreamingEouAsrManager] = [:]
    private var starting: [AudioSource: Task<StreamingEouAsrManager, Error>] = [:]
    private var startGenerations: [AudioSource: UUID] = [:]
    private var latestText: [AudioSource: String] = [:]
    private var finalizedText: [AudioSource: String] = [:]

    var activeSessionCount: Int {
        sessions.count
    }

    func sessionCount(for source: AudioSource) -> Int {
        sessions[source] != nil ? 1 : 0
    }

    func session(for source: AudioSource) async -> StreamingEouAsrManager? {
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
        loader: @escaping @Sendable () async throws -> StreamingEouAsrManager
    ) async throws -> StreamingEouAsrManager {
        if let existing = sessions[source] {
            return existing
        }
        if let inFlight = starting[source] {
            return try await inFlight.value
        }

        latestText[source] = ""
        finalizedText[source] = ""

        let generation = UUID()
        startGenerations[source] = generation

        let task = Task {
            try await loader()
        }
        starting[source] = task

        do {
            let manager = try await task.value
            if startGenerations[source] == generation {
                starting[source] = nil
                sessions[source] = manager
            }
            return manager
        } catch {
            if startGenerations[source] == generation {
                starting[source] = nil
            }
            throw error
        }
    }

    func detach(_ source: AudioSource) async -> StreamingEouAsrManager? {
        startGenerations.removeValue(forKey: source)
        let inFlight = starting.removeValue(forKey: source)
        inFlight?.cancel()
        let existing = sessions.removeValue(forKey: source)
        latestText[source] = nil
        finalizedText[source] = nil

        if let existing {
            return existing
        }
        if let inFlight {
            return try? await inFlight.value
        }
        return nil
    }

    func setLatest(_ text: String, for source: AudioSource) {
        latestText[source] = text
    }

    func setFinalized(_ text: String, for source: AudioSource) {
        finalizedText[source] = text
        latestText[source] = text
    }

    func best(source: AudioSource) -> String? {
        let finalized = finalizedText[source]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !finalized.isEmpty {
            return finalized
        }
        let latest = latestText[source]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !latest.isEmpty {
            return latest
        }
        return nil
    }

    func finalized(source: AudioSource) -> String? {
        let finalized = finalizedText[source]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return finalized.isEmpty ? nil : finalized
    }

    func reset(source: AudioSource) {
        latestText[source] = nil
        finalizedText[source] = nil
    }
}

class ParakeetVoiceToTextModel: VoiceToTextProtocol {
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

    private func getOrStartSession(for source: AudioSource) async throws -> StreamingEouAsrManager {
        try await streaming.session(for: source) { [weak self] in
            guard let self else {
                throw NSError(domain: "Transcriber", code: -1,
                              userInfo: [NSLocalizedDescriptionKey: "Parakeet model deallocated"])
            }
            return try await self.createStreamingSession(source: source)
        }
    }

    private func createStreamingSession(source: AudioSource) async throws -> StreamingEouAsrManager {
        let session = StreamingEouAsrManager(chunkSize: .ms160)
        await session.setPartialCallback { _ in }
        await session.setEouCallback { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onEOU?(source)
            }
        }
        try await session.loadModels(from: streamingModelsDirectory())
        return session
    }

    func feedFragment(
        _ samples: [Float],
        source: AudioSource,
        onToken: @escaping @MainActor @Sendable (String) -> Void
    ) async throws {
        guard !samples.isEmpty else { return }
        let session = try await getOrStartSession(for: source)

        let streaming = self.streaming
        await session.setPartialCallback { text in
            Task {
                await streaming.setLatest(text, for: source)
            }
            let truncatedText = applyLastWordTruncation(text)
            Task { @MainActor in
                onToken(truncatedText)
            }
        }

        let buffer = try audioBuffer(from: samples)
        _ = try await session.process(audioBuffer: buffer)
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

        let transcript = try await session.finish().trimmingCharacters(in: .whitespacesAndNewlines)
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
        let wasFinalized = await streaming.finalized(source: source) != nil
        guard let session = await streaming.detach(source) else { return }
        if !wasFinalized {
            _ = try? await session.finish()
        }
        await session.reset()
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

    private func audioBuffer(from samples: [Float]) throws -> AVAudioPCMBuffer {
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
