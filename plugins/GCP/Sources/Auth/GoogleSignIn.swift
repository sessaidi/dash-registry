import DashKit
import Foundation
import Observation

/// What Google Cloud and the plugins that borrow its token say to each other about signing in.
/// They share no code, so they use notifications; `exports["signIn"]` says where things stand.
enum GoogleSignInNotice {
    /// Posted by a plugin's button (Kubernetes): the user clicked "Sign In to Google".
    static let requested = Notification.Name("DashGoogleSignInRequested")
    /// Posted by Google Cloud when a token can be had again after a failure.
    static let restored = Notification.Name("DashGoogleSignInRestored")
}

/// Signs in to Google again through gcloud, in the browser. It's the only program this
/// integration runs, always the same command, and only when the user clicks: no tool, action or
/// background work reaches it.
@MainActor
@Observable
final class GoogleSignIn {
    /// `--update-adc` also writes the sign-in where Dash reads it. Alone, it leaves the file without
    /// a quota project, which other Google tools use; `--add-quota-project-to-adc` puts gcloud's.
    nonisolated static let arguments = ["auth", "login", "--update-adc", "--add-quota-project-to-adc"]
    nonisolated static let command = "gcloud " + arguments.joined(separator: " ")

    typealias Runner = @Sendable () async throws -> Void

    private(set) var isRunning = false
    private(set) var error: String?
    /// How long the browser page may stay unanswered.
    @ObservationIgnored var timeout: Duration = .seconds(300)
    @ObservationIgnored private let runner: Runner
    @ObservationIgnored private var task: Task<Void, Never>?

    init(runner: @escaping Runner = { try await Gcloud.run(GoogleSignIn.arguments) }) {
        self.runner = runner
    }

    /// Starts a sign-in, unless one is running; `finished` runs once it succeeded.
    func start(finished: @escaping @MainActor () async -> Void) {
        guard !isRunning else { return }
        isRunning = true
        error = nil
        let runner = runner, timeout = timeout
        task = Task { [weak self] in
            do {
                try await Self.within(timeout, runner)
                await finished()
            } catch is CancellationError {
                // The user cancelled, or Google Cloud was turned off.
            } catch {
                self?.error = error.localizedDescription
            }
            self?.isRunning = false
        }
    }

    func cancel() { task?.cancel() }

    /// Signed in some other way: what went wrong here no longer matters.
    func forgetError() { error = nil }

    private nonisolated static func within(_ timeout: Duration, _ work: @escaping Runner) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask(operation: work)
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ToolError("The sign-in wasn't finished in the browser. Try again.")
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }
}

/// Runs the gcloud command-line tool.
enum Gcloud {
    static func run(_ arguments: [String]) async throws {
        let environment = environment(from: ShellEnvironment.current)
        guard let executable = find(path: environment["PATH"] ?? "") else {
            throw ToolError("gcloud isn't installed, or isn't in your PATH. Install the Google Cloud CLI, then try again.")
        }
        try await run(executable, arguments, environment: environment)
    }

    /// With `GOOGLE_APPLICATION_CREDENTIALS` set, gcloud asks before writing its file, even when the
    /// variable names that file. Nobody can answer, so the sign-in would be lost.
    static func environment(from shell: [String: String]) -> [String: String] {
        shell.filter { $0.key != "GOOGLE_APPLICATION_CREDENTIALS" }
    }

    /// gcloud in `path`, else where its installers put it.
    static func find(path: String, home: String = NSHomeDirectory()) -> URL? {
        let usual = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/homebrew/share/google-cloud-sdk/bin", home + "/google-cloud-sdk/bin"]
        return (path.split(separator: ":").map(String.init) + usual).lazy
            .map { URL(filePath: $0).appending(path: "gcloud") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Waits for the program to end; stops it when the task is cancelled.
    static func run(_ executable: URL, _ arguments: [String], environment: [String: String]) async throws {
        let running = Running()
        running.process.executableURL = executable
        running.process.arguments = arguments
        running.process.environment = environment
        // No terminal: gcloud fails instead of waiting for an answer nobody can give.
        running.process.standardInput = FileHandle.nullDevice
        running.process.standardOutput = FileHandle.nullDevice
        let errors = Collected()
        running.process.standardError = errors.pipe
        let output = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, any Error>) in
                // Not `waitUntilExit`: away from the main thread it can miss the end and wait forever.
                running.process.terminationHandler = { _ in continuation.resume(returning: errors.text()) }
                do { try running.start() } catch { continuation.resume(throwing: error) }
            }
        } onCancel: {
            running.stop()
        }
        try Task.checkCancellation()
        guard running.process.terminationStatus == 0 else { throw ToolError(failure(output)) }
    }

    /// gcloud's own "ERROR: …" line. The rest isn't shown: it holds the sign-in link.
    static func failure(_ output: String) -> String {
        let line = output.split(whereSeparator: \.isNewline).last { $0.hasPrefix("ERROR:") }
        return line.map { "gcloud couldn't sign in: " + $0.dropFirst("ERROR:".count).trimmingCharacters(in: .whitespaces) }
            ?? "gcloud couldn't sign in. Run `\(GoogleSignIn.command)` in Terminal to see why."
    }

    /// What a program writes to a pipe, read as it comes so the program never waits for room.
    private final class Collected: @unchecked Sendable {
        let pipe = Pipe()
        private let lock = NSLock()
        private let ended = DispatchSemaphore(value: 0)
        private var data = Data()

        init() {
            pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                guard let self, !chunk.isEmpty else {
                    handle.readabilityHandler = nil
                    self?.ended.signal()
                    return
                }
                self.lock.withLock { self.data.append(chunk) }
            }
        }

        /// Everything written, once the program ended. A program it left behind may keep the pipe
        /// open: that one isn't waited for.
        func text() -> String {
            _ = ended.wait(timeout: .now() + 1)
            pipe.fileHandleForReading.readabilityHandler = nil
            return lock.withLock { String(decoding: data, as: UTF8.self) }
        }
    }

    /// A process that can be stopped from another thread, also before it started.
    private final class Running: @unchecked Sendable {
        let process = Process()
        private let lock = NSLock()
        private var stopped = false

        func start() throws {
            try lock.withLock {
                if stopped { throw CancellationError() }
                try process.run()
            }
        }

        func stop() {
            lock.withLock {
                stopped = true
                guard process.isRunning else { return }
                process.terminate()
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [self] in
                lock.withLock { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
            }
        }
    }
}
