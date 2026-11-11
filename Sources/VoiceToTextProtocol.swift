import Foundation

struct TimedWord: Sendable, Equatable {
    let text: String
    let start: TimeInterval
    let end: TimeInterval
}

struct TimedTranscription: Sendable, Equatable {
    let text: String
    let words: [TimedWord]?
}

enum StreamingTranscriptionEvent: Sendable, Equatable {
    case convertingAudio
    case decodingStarted
    case firstToken
    case lcpCommitted
    case sessionStarted
    case sessionStopped
    case finished
}

/// Protocol defining the interface for audio transcription
protocol VoiceToTextProtocol {
    /// Transcribe an audio file to text
    /// - Parameter filepath: The path to the audio file (m4a format)
    /// - Returns: The transcribed text
    /// - Throws: TranscriptionError if the transcription fails
    func process(filepath: String) async throws -> String

    /// Transcribe an audio file while emitting partial cumulative text updates.
    /// - Parameters:
    ///   - filepath: The path to the audio file.
    ///   - onToken: Called on the main actor whenever partial text changes.
    /// - Returns: The final transcription text.
    func processStream(
        filepath: String,
        onEvent: @escaping @MainActor @Sendable (StreamingTranscriptionEvent) -> Void,
        onToken: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> String

    func processStreamWithTimings(
        filepath: String,
        onEvent: @escaping @MainActor @Sendable (StreamingTranscriptionEvent) -> Void,
        onToken: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> TimedTranscription

    func startStreamingSession(source: AudioSource, utteranceID: UUID) async throws

    func feedFragment(
        _ samples: [Float],
        source: AudioSource,
        utteranceID: UUID,
        onToken: @escaping @MainActor @Sendable (String) -> Void
    ) async throws

    /// Terminally stops one utterance's streaming session.
    func stopStreamingSession(utteranceID: UUID) async throws

    /// Stops every streaming session on a source (meeting stop).
    func stopStreamingSessions(source: AudioSource) async throws

    func bestStreamingText(source: AudioSource, utteranceID: UUID) async -> String?

    func finalizeStreamingText(source: AudioSource, utteranceID: UUID) async throws -> String?

    func finalizeStreamingText(samples: [Float], source: AudioSource, utteranceID: UUID) async throws -> String?
}

extension VoiceToTextProtocol {
    func processStream(
        filepath: String,
        onEvent: @escaping @MainActor @Sendable (StreamingTranscriptionEvent) -> Void,
        onToken: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> String {
        await MainActor.run {
            onEvent(.decodingStarted)
        }
        let result = try await process(filepath: filepath)
        await MainActor.run {
            onToken(result)
            onEvent(.firstToken)
            onEvent(.finished)
        }
        return result
    }

    func processStreamWithTimings(
        filepath: String,
        onEvent: @escaping @MainActor @Sendable (StreamingTranscriptionEvent) -> Void,
        onToken: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> TimedTranscription {
        let text = try await processStream(filepath: filepath, onEvent: onEvent, onToken: onToken)
        return TimedTranscription(text: text, words: nil)
    }

    func startStreamingSession(source: AudioSource, utteranceID: UUID) async throws { }

    func feedFragment(
        _ samples: [Float],
        source: AudioSource,
        utteranceID: UUID,
        onToken: @escaping @MainActor @Sendable (String) -> Void
    ) async throws {
        guard !samples.isEmpty else { return }
        Logger.log(
            "feedFragment: fallback path (no streaming session) for \(source)",
            log: Logger.general,
            type: .debug
        )
    }

    func stopStreamingSession(utteranceID: UUID) async throws { }

    func stopStreamingSessions(source: AudioSource) async throws { }

    func bestStreamingText(source: AudioSource, utteranceID: UUID) async -> String? { nil }

    func finalizeStreamingText(source: AudioSource, utteranceID: UUID) async throws -> String? {
        await bestStreamingText(source: source, utteranceID: utteranceID)
    }

    func finalizeStreamingText(samples: [Float], source: AudioSource, utteranceID: UUID) async throws -> String? {
        try await finalizeStreamingText(source: source, utteranceID: utteranceID)
    }
}
