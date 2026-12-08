@preconcurrency import FluidAudio
import Foundation
import MeetingSpeech

/// `SpeechEngine` on FluidAudio: Parakeet Ultra (25 European languages, found per stretch of
/// audio, so French and English can mix) and pyannote's offline diarization with 256-value
/// WeSpeaker voiceprints. Models download once from Hugging Face into
/// ~/Library/Application Support/FluidAudio/Models; inference runs on the Neural Engine.
///
/// Tuned to share the Mac: two chunks transcribed at a time (FluidAudio's default is four) and
/// segmentation in batches of 8 (32 by default, about 400 MB at its peak for the same result).
/// The `…(file:)` methods read 16 kHz 16-bit mono WAVs in place instead of whole-file arrays.
public actor FluidSpeechEngine: SpeechEngine {
    static let version: AsrModelVersion = .ultra

    private var asr: AsrManager?
    private var diarizerReady = false
    private let concurrency: Int
    private let segmentationBatch: Int

    public init(concurrency: Int = 2, segmentationBatch: Int = 8) {
        self.concurrency = concurrency
        self.segmentationBatch = segmentationBatch
    }

    public nonisolated var isReady: Bool {
        let diarization = OfflineDiarizerModels.defaultModelsDirectory().appending(path: "speaker-diarization")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: diarization.path)) ?? []
        return AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: Self.version), version: Self.version)
            && files.contains { $0.hasSuffix(".mlmodelc") }
    }

    public func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        if asr == nil {
            let models = try await AsrModels.downloadAndLoad(version: Self.version) { progress($0.fractionCompleted * 0.95) }
            let manager = AsrManager(config: ASRConfig(parallelChunkConcurrency: concurrency))
            try await manager.loadModels(models)
            asr = manager
        }
        if !diarizerReady {
            try await OfflineDiarizerManager(config: diarizerConfig).prepareModels()
            diarizerReady = true
        }
        progress(1)
    }

    /// Frees the recognition models.
    public func unload() async {
        await asr?.cleanup()
        asr = nil
    }

    private var diarizerConfig: OfflineDiarizerConfig {
        var config = OfflineDiarizerConfig()
        config.segmentation.batchSize = segmentationBatch
        return config
    }

    public func transcribe(_ samples: [Float]) async throws -> [SpokenWord] {
        guard let asr else { throw SpeechEngineError.notPrepared }
        // Under a second of audio has nothing to say (and is below the model's minimum).
        guard samples.count >= 16_000 else { return [] }
        var state = TdtDecoderState.make()
        let result = try await asr.transcribe(samples, decoderState: &state)
        return Self.words(result)
    }

    /// A 16 kHz mono WAV, read from disk as the model goes.
    public func transcribe(file: URL) async throws -> [SpokenWord] {
        guard let asr else { throw SpeechEngineError.notPrepared }
        guard MeetingAudio.sampleCount(ofWAV: file) >= 16_000 else { return [] }
        var state = TdtDecoderState.make()
        return Self.words(try await asr.transcribeDiskBacked(file, decoderState: &state))
    }

    public func diarize(_ samples: [Float]) async throws -> Diarization {
        guard diarizerReady else { throw SpeechEngineError.notPrepared }
        guard samples.count >= 16_000 * 5 else { return Diarization(turns: [], voiceprints: [:]) }
        // One per recording (the models load from disk in well under a second): the manager isn't
        // Sendable, so the actor doesn't keep one.
        let diarizer = OfflineDiarizerManager(config: diarizerConfig)
        try await diarizer.prepareModels()
        return Self.diarization(try await diarizer.process(audio: samples))
    }

    /// The same for a 16 kHz mono WAV, read from disk.
    public func diarize(file: URL) async throws -> Diarization {
        guard diarizerReady else { throw SpeechEngineError.notPrepared }
        guard MeetingAudio.sampleCount(ofWAV: file) >= 16_000 * 5 else { return Diarization(turns: [], voiceprints: [:]) }
        let diarizer = OfflineDiarizerManager(config: diarizerConfig)
        try await diarizer.prepareModels()
        return Self.diarization(try await diarizer.process(file))
    }

    private static func words(_ result: ASRResult) -> [SpokenWord] {
        SpokenWord.words(pieces: (result.tokenTimings ?? []).map { ($0.token, $0.startTime, $0.endTime, $0.confidence) })
    }

    private static func diarization(_ result: DiarizationResult) -> Diarization {
        let turns = result.segments.map { SpeakerTurn(speaker: $0.speakerId, start: TimeInterval($0.startTimeSeconds), end: TimeInterval($0.endTimeSeconds)) }
        var voiceprints = result.speakerDatabase ?? [:]
        // Without a database, the voice's longest segment stands for it.
        for segment in result.segments.sorted(by: { $0.durationSeconds > $1.durationSeconds }) where voiceprints[segment.speakerId] == nil && !segment.embedding.isEmpty {
            voiceprints[segment.speakerId] = segment.embedding
        }
        return Diarization(turns: turns.sorted { $0.start < $1.start }, voiceprints: voiceprints)
    }
}
