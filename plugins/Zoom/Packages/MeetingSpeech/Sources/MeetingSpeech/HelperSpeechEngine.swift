import Foundation

/// One line the `dash-speech` helper writes on its standard output, as JSON: a step or a
/// download fraction while it works, then the result (or an error) last.
public struct SpeechHelperMessage: Codable, Sendable {
    public var step: String?
    public var fraction: Double?
    public var result: RecordingSpeech?
    public var ready: Bool?
    public var error: String?

    public init(step: String? = nil, fraction: Double? = nil, result: RecordingSpeech? = nil, ready: Bool? = nil, error: String? = nil) {
        self.step = step
        self.fraction = fraction
        self.result = result
        self.ready = ready
        self.error = error
    }

    /// The message as one line of JSON.
    public var line: String {
        let data = (try? JSONEncoder().encode(self)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

/// Where FluidAudio keeps the models, checked without loading FluidAudio.
public enum SpeechModels {
    public static var folder: URL { URL.applicationSupportDirectory.appending(path: "FluidAudio/Models") }

    /// Parakeet Ultra's four compiled models and the diarizer's are on this Mac.
    public static func areDownloaded(in folder: URL = folder) -> Bool {
        let fileManager = FileManager.default
        let asr = folder.appending(path: "parakeet-ultra")
        let asrModels = ["Preprocessor", "Encoder", "Decoder", "JointDecisionv3"]
        let diarizer = (try? fileManager.contentsOfDirectory(atPath: folder.appending(path: "speaker-diarization").path)) ?? []
        return asrModels.allSatisfy { fileManager.fileExists(atPath: asr.appending(path: "\($0).mlmodelc").path) }
            && diarizer.contains { $0.hasSuffix(".mlmodelc") }
    }
}

/// `SpeechEngine` in its own process: the `dash-speech` helper inside the plugin. The models,
/// the decoded audio and the inference threads live and die with it, so Dash's memory is what it
/// was before once a transcription ends, and the work runs at background priority.
///
///     dash-speech prepare           downloads and compiles the models
///     dash-speech transcribe <file> the recording's speech (`RecordingSpeech`)
///
/// It stops when its standard input closes: when Dash quits, or the task is cancelled.
public struct HelperSpeechEngine: SpeechEngine {
    public let executable: URL
    public var modelsFolder: URL

    public init(executable: URL, modelsFolder: URL = SpeechModels.folder) {
        self.executable = executable
        self.modelsFolder = modelsFolder
    }

    public var isReady: Bool { SpeechModels.areDownloaded(in: modelsFolder) }

    public func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        if !isReady {
            _ = try await run(["prepare"]) { message in
                if let fraction = message.fraction { progress(min(fraction, 0.99)) }
            }
        }
        progress(1)
    }

    public func transcribe(_ samples: [Float]) async throws -> [SpokenWord] { throw SpeechEngineError.unsupported }
    public func diarize(_ samples: [Float]) async throws -> Diarization { throw SpeechEngineError.unsupported }

    public func transcribeRecording(_ url: URL, tracks: @escaping @Sendable (URL) async throws -> [[Float]],
                                    step: @escaping @Sendable (String) -> Void) async throws -> RecordingSpeech {
        let last = try await run(["transcribe", url.path]) { message in
            if let name = message.step { step(name) }
        }
        guard let result = last.result else { throw SpeechEngineError.helper("The speech helper returned no transcript.") }
        return result
    }

    /// Runs the helper with `arguments`, passing its progress to `progress`; the last message
    /// (result or error) is returned or thrown.
    func run(_ arguments: [String], progress: @escaping @Sendable (SpeechHelperMessage) -> Void) async throws -> SpeechHelperMessage {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.qualityOfService = .utility
        let output = Pipe(), input = Pipe()
        process.standardOutput = output
        process.standardInput = input
        process.standardError = FileHandle.nullDevice
        let running = RunningHelper(process: process, input: input)
        do {
            try process.run()
        } catch {
            throw SpeechEngineError.helper("The speech helper couldn't start: \(error.localizedDescription)")
        }
        return try await withTaskCancellationHandler {
            defer { running.finish() }
            var last: SpeechHelperMessage?
            for try await line in output.fileHandleForReading.bytes.lines {
                guard let message = try? JSONDecoder().decode(SpeechHelperMessage.self, from: Data(line.utf8)) else { continue }
                if message.result != nil || message.ready != nil || message.error != nil {
                    last = message
                } else {
                    progress(message)
                }
            }
            try Task.checkCancellation()
            if let error = last?.error { throw SpeechEngineError.helper(error) }
            guard let last else { throw SpeechEngineError.helper("The speech helper stopped before it finished.") }
            return last
        } onCancel: {
            running.finish()
        }
    }
}

/// The helper's process and the pipe it watches: closing it (or terminating) ends the helper.
private final class RunningHelper: @unchecked Sendable {
    private let lock = NSLock()
    private let process: Process
    private let input: Pipe
    private var finished = false

    init(process: Process, input: Pipe) {
        self.process = process
        self.input = input
    }

    func finish() {
        lock.withLock {
            guard !finished else { return }
            finished = true
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        }
    }
}
