import Foundation

/// One recognised word, with its time in the audio (seconds from the start).
public struct SpokenWord: Hashable, Sendable, Codable {
    public let text: String
    public let start: TimeInterval
    public let end: TimeInterval
    public let confidence: Float

    public init(text: String, start: TimeInterval, end: TimeInterval, confidence: Float = 1) {
        self.text = text
        self.start = start
        self.end = end
        self.confidence = confidence
    }

    /// Words from a recogniser's subword pieces: a piece starting with a space (or "▁") starts a
    /// word, the others ("ose", ".") continue the one before. Confidence is the lowest piece's.
    public static func words(pieces: [(text: String, start: TimeInterval, end: TimeInterval, confidence: Float)]) -> [SpokenWord] {
        var words: [SpokenWord] = []
        for piece in pieces {
            let startsWord = piece.text.hasPrefix(" ") || piece.text.hasPrefix("▁")
            let text = piece.text.replacingOccurrences(of: "▁", with: " ").trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            if startsWord || words.isEmpty {
                words.append(SpokenWord(text: text, start: piece.start, end: piece.end, confidence: piece.confidence))
            } else {
                let last = words.removeLast()
                words.append(SpokenWord(text: last.text + text, start: last.start, end: piece.end, confidence: min(last.confidence, piece.confidence)))
            }
        }
        return words
    }
}

/// A stretch of audio one voice speaks, by its label in this recording ("S1", "S2"…).
public struct SpeakerTurn: Hashable, Sendable, Codable {
    public let speaker: String
    public let start: TimeInterval
    public let end: TimeInterval

    public init(speaker: String, start: TimeInterval, end: TimeInterval) {
        self.speaker = speaker
        self.start = start
        self.end = end
    }
}

/// Who spoke when in one track, and a voiceprint per voice to recognise it in later meetings.
public struct Diarization: Sendable, Codable {
    public let turns: [SpeakerTurn]
    public let voiceprints: [String: [Float]]

    public init(turns: [SpeakerTurn], voiceprints: [String: [Float]]) {
        self.turns = turns
        self.voiceprints = voiceprints
    }
}

/// A meeting recording heard in full: Zoom's track (everyone else) and yours transcribed, and
/// Zoom's voices told apart.
public struct RecordingSpeech: Sendable, Codable {
    public let others: [SpokenWord]
    public let mine: [SpokenWord]
    public let diarization: Diarization

    public init(others: [SpokenWord], mine: [SpokenWord], diarization: Diarization) {
        self.others = others
        self.mine = mine
        self.diarization = diarization
    }
}

/// Speech recognition and voice separation over 16 kHz mono samples.
public protocol SpeechEngine: Sendable {
    /// The models are on this Mac (nothing to download).
    var isReady: Bool { get }
    /// Downloads (once) and loads the models; `progress` gets 0…1 while downloading.
    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws
    func transcribe(_ samples: [Float]) async throws -> [SpokenWord]
    func diarize(_ samples: [Float]) async throws -> Diarization
    /// The recording at `url`: its first track (Zoom) and second (your microphone) transcribed,
    /// the first split into voices. `tracks` reads the file as samples for engines that work on
    /// samples; `step` hears what's happening ("Separating the voices").
    func transcribeRecording(_ url: URL, tracks: @escaping @Sendable (URL) async throws -> [[Float]],
                             step: @escaping @Sendable (String) -> Void) async throws -> RecordingSpeech
}

extension SpeechEngine {
    public func transcribeRecording(_ url: URL, tracks: @escaping @Sendable (URL) async throws -> [[Float]],
                                    step: @escaping @Sendable (String) -> Void) async throws -> RecordingSpeech {
        step("Transcribing the recording")
        let decoded = try await tracks(url)
        guard let zoom = decoded.first else { throw SpeechEngineError.noAudio }
        let others = try await transcribe(zoom)
        let mine = decoded.count > 1 ? try await transcribe(decoded[1]) : []
        step("Separating the voices")
        return RecordingSpeech(others: others, mine: mine, diarization: try await diarize(zoom))
    }
}

public enum SpeechEngineError: LocalizedError, Equatable {
    case notPrepared
    case noAudio
    case unsupported
    /// The helper process failed: its message, or that it stopped.
    case helper(String)

    public var errorDescription: String? {
        switch self {
        case .notPrepared: "The speech models aren't loaded."
        case .noAudio: "The recording has no audio."
        case .unsupported: "This speech engine only transcribes whole recordings."
        case .helper(let message): message
        }
    }
}
