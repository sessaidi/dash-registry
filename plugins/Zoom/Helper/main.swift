import Foundation
import MeetingSpeech
import MeetingSpeechFluid

// dash-speech: the Zoom plugin's transcription, in its own process (see `HelperSpeechEngine`).
// Writes one JSON line per step on standard output; ends when standard input closes.

func emit(_ message: SpeechHelperMessage) {
    FileHandle.standardOutput.write(Data((message.line + "\n").utf8))
}

// Dash quit or gave up: nothing left to do this for.
Thread.detachNewThread {
    while !FileHandle.standardInput.availableData.isEmpty {}
    exit(0)
}

let arguments = CommandLine.arguments.dropFirst()
let engine = FluidSpeechEngine()

do {
    switch arguments.first {
    case "prepare":
        try await engine.prepare { emit(SpeechHelperMessage(fraction: $0)) }
        emit(SpeechHelperMessage(ready: true))
    case "transcribe":
        guard let path = arguments.dropFirst().first else { throw SpeechEngineError.helper("Give the recording's path.") }
        let folder = FileManager.default.temporaryDirectory.appending(path: "dash-speech-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        emit(SpeechHelperMessage(step: "Reading the recording"))
        let tracks = try await MeetingAudio.writeTracks(of: URL(filePath: path), to: folder)
        guard let zoom = tracks.first else { throw SpeechEngineError.noAudio }
        emit(SpeechHelperMessage(step: "Loading the speech models"))
        try await engine.prepare { _ in }
        emit(SpeechHelperMessage(step: "Transcribing the recording"))
        let others = try await engine.transcribe(file: zoom)
        let mine = tracks.count > 1 ? try await engine.transcribe(file: tracks[1]) : []
        await engine.unload()
        emit(SpeechHelperMessage(step: "Separating the voices"))
        let diarization = try await engine.diarize(file: zoom)
        emit(SpeechHelperMessage(result: RecordingSpeech(others: others, mine: mine, diarization: diarization)))
    default:
        throw SpeechEngineError.helper("Usage: dash-speech prepare | transcribe <recording>")
    }
} catch {
    emit(SpeechHelperMessage(error: error.localizedDescription))
    exit(1)
}
exit(0)
