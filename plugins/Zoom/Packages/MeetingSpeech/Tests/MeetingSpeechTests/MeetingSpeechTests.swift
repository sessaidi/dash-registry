@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import MeetingSpeech

/// Recordings become WAV files the models read in place; the helper process is driven through
/// JSON lines and stops when it should.
struct MeetingSpeechTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "meeting-speech-\(UUID().uuidString)", directoryHint: .isDirectory)

    @Test func theWAVHeaderIsSixteenKilohertzSixteenBitMono() {
        let header = MeetingAudio.wavHeader(dataBytes: 32_000)
        #expect(header.count == 44)
        #expect(String(decoding: header[0..<4], as: UTF8.self) == "RIFF" && String(decoding: header[8..<16], as: UTF8.self) == "WAVEfmt ")
        func number<T: FixedWidthInteger>(_ offset: Int, _: T.Type) -> T { header[offset..<offset + MemoryLayout<T>.size].withUnsafeBytes { T(littleEndian: $0.loadUnaligned(as: T.self)) } }
        #expect(number(20, UInt16.self) == 1 && number(22, UInt16.self) == 1 && number(24, UInt32.self) == 16_000)
        #expect(number(34, UInt16.self) == 16 && number(40, UInt32.self) == 32_000 && number(4, UInt32.self) == 36 + 32_000)
    }

    @Test func aRecordingIsStreamedToOneWAVPerTrack() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Two seconds of a 440 Hz tone, as AAC at 48 kHz like the recorder writes.
        let source = folder.appending(path: "meeting.m4a")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        do {
            let file = try AVAudioFile(forWriting: source, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1])
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000))
            buffer.frameLength = 96_000
            for index in 0..<96_000 { buffer.floatChannelData![0][index] = 0.3 * sin(Float(index) * 2 * .pi * 440 / 48_000) }
            try file.write(from: buffer)
        }
        let tracks = try await MeetingAudio.writeTracks(of: source, to: folder.appending(path: "tracks"))
        #expect(tracks.map(\.lastPathComponent) == ["track-1.wav"])
        let samples = MeetingAudio.sampleCount(ofWAV: tracks[0])
        #expect(abs(samples - 32_000) < 2_000, "\(samples) samples")
        let data = try Data(contentsOf: tracks[0])
        #expect(data.prefix(44) == MeetingAudio.wavHeader(dataBytes: data.count - 44))
    }

    /// A stand-in for dash-speech: a shell script printing `lines`, then exiting with `status`.
    func helper(_ lines: [String], status: Int = 0, sleep: Int = 0) throws -> HelperSpeechEngine {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appending(path: "dash-speech")
        let body = lines.map { "echo '\($0)'" }.joined(separator: "\n")
        try "#!/bin/sh\n\(body)\nsleep \(sleep)\nexit \(status)\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return HelperSpeechEngine(executable: script, modelsFolder: folder.appending(path: "models"))
    }

    @Test func theHelperReportsStepsThenTheTranscript() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = RecordingSpeech(others: [SpokenWord(text: "Hello", start: 1, end: 1.4)], mine: [],
                                     diarization: Diarization(turns: [SpeakerTurn(speaker: "S1", start: 0, end: 2)], voiceprints: ["S1": [0.5, 0.25]]))
        let engine = try helper([SpeechHelperMessage(step: "Transcribing the recording").line, "not json",
                                 SpeechHelperMessage(step: "Separating the voices").line, SpeechHelperMessage(result: result).line])
        let steps = Steps()
        let speech = try await engine.transcribeRecording(URL(filePath: "/tmp/meeting.m4a"), tracks: { _ in [] }) { steps.add($0) }
        #expect(steps.all == ["Transcribing the recording", "Separating the voices"])
        #expect(speech.others.map(\.text) == ["Hello"] && speech.diarization.voiceprints["S1"] == [0.5, 0.25])
    }

    @Test func theHelpersErrorOrSilenceIsThrown() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let failing = try helper([SpeechHelperMessage(error: "The recording has no audio.").line], status: 1)
        await #expect(throws: SpeechEngineError.helper("The recording has no audio.")) {
            try await failing.transcribeRecording(URL(filePath: "/tmp/x.m4a"), tracks: { _ in [] }) { _ in }
        }
        let crashing = try helper([SpeechHelperMessage(step: "Reading the recording").line], status: 9)
        await #expect(throws: SpeechEngineError.helper("The speech helper stopped before it finished.")) {
            try await crashing.transcribeRecording(URL(filePath: "/tmp/x.m4a"), tracks: { _ in [] }) { _ in }
        }
        let missing = HelperSpeechEngine(executable: folder.appending(path: "nowhere"))
        await #expect(throws: SpeechEngineError.self) { try await missing.transcribeRecording(URL(filePath: "/tmp/x.m4a"), tracks: { _ in [] }) { _ in } }
    }

    @Test func cancellingStopsTheHelper() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let slow = try helper([SpeechHelperMessage(step: "Transcribing the recording").line], sleep: 30)
        let started = Date()
        let task = Task { try await slow.transcribeRecording(URL(filePath: "/tmp/x.m4a"), tracks: { _ in [] }) { _ in } }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(Date().timeIntervalSince(started) < 10)
    }

    @Test func modelsAreReadyWhenEveryCompiledModelIsThere() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let models = folder.appending(path: "models")
        #expect(!SpeechModels.areDownloaded(in: models))
        for name in ["Preprocessor", "Encoder", "Decoder", "JointDecisionv3"] {
            try FileManager.default.createDirectory(at: models.appending(path: "parakeet-ultra/\(name).mlmodelc"), withIntermediateDirectories: true)
        }
        #expect(!SpeechModels.areDownloaded(in: models))
        try FileManager.default.createDirectory(at: models.appending(path: "speaker-diarization/Segmentation.mlmodelc"), withIntermediateDirectories: true)
        #expect(SpeechModels.areDownloaded(in: models) && HelperSpeechEngine(executable: models, modelsFolder: models).isReady)
    }
}

private final class Steps: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [String] = []
    func add(_ step: String) { lock.withLock { steps.append(step) } }
    var all: [String] { lock.withLock { steps } }
}
