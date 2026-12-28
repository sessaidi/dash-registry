import AppKit
import DashKit
import DashKitTesting
import Foundation
import Synchronization
import Testing

/// Google's answer when an organization's limit on a sign-in's length has passed.
private let reauthNeeded = json(["error": "invalid_grant", "error_description": "reauth related error (invalid_rapt)", "error_subtype": "invalid_rapt"])

private func user(_ refreshToken: String) -> Data {
    json(["type": "authorized_user", "client_id": "id", "client_secret": "secret", "refresh_token": .string(refreshToken)])
}

/// Accepts the sign-in "new" and refuses any other.
private let onlyNew: StubProtocol.Handler = { request, body in
    if request.url?.path() == "/tokeninfo" { return (200, json(["email": "me@example.com"])) }
    if request.url?.host() != "oauth2.googleapis.com" { return (200, json(["projects": []])) }
    return formFields(body)["refresh_token"] == "new" ? (200, tokenResponse) : (400, reauthNeeded)
}

/// Waits for `condition`, five seconds at most.
@MainActor
private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
    for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    return condition()
}

// In the serialized suite: the HTTP stub is shared.
extension GCPPluginTests {
    @MainActor
    private func signedOut(isGcloudFile: Bool = true, signIn: GoogleSignIn = GoogleSignIn(runner: { Issue.record("gcloud must not run") }))
    throws -> (gcp: GCPIntegration, file: URL) {
        let file = FileManager.default.temporaryDirectory.appending(path: "gcp-sign-in-\(UUID().uuidString).json")
        try user("old").write(to: file)
        let gcp = GCPIntegration(credentialsPath: file.path, session: StubProtocol.session(onlyNew), defaults: UserDefaults(suiteName: "gcp-sign-in-\(UUID())")!,
                                 gcloudFile: isGcloudFile ? file : URL(filePath: "/elsewhere/adc.json"), signIn: signIn)
        gcp.watchInterval = .milliseconds(10)
        return (gcp, file)
    }

    private var tokenRequests: Int { StubProtocol.requests.filter { $0.request.url?.path() == "/token" }.count }

    // MARK: Noticing

    @Test func aRefusedSignInIsNotJustAnError() async throws {
        let credentials = try GoogleCredentials(json: authorizedUser, session: StubProtocol.session { _, _ in (400, reauthNeeded) })
        await #expect(throws: GCPAuthError.signInExpired) { try await credentials.accessToken() }
    }

    @Test func aRefusedKeyIsNothingToSignInWith() async throws {
        let key = try GoogleCredentials(json: ["type": "service_account", "client_email": "bot@example.com", "private_key": .string(try TestKeys.pkcs8PEM(TestKeys.rsa()))],
                                        session: StubProtocol.session { _, _ in (400, json(["error": "invalid_grant", "error_description": "Invalid JWT"])) })
        await #expect(throws: GCPAuthError.oauth(status: 400, message: "Invalid JWT")) { try await key.accessToken() }
    }

    @MainActor
    @Test func anExpiryIsNoticedByARequestAndGoogleIsLeftAlone() async throws {
        let (gcp, file) = try signedOut()
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(!gcp.signInNeeded && gcp.syncBlocked == nil)
        let connection = try #require(gcp.connection)
        for _ in 0..<3 {
            await #expect(throws: GCPAuthError.signInExpired) { try await connection.authorize(URLRequest(url: GCPIntegration.baseURL)) }
        }
        #expect(tokenRequests == 1)
        #expect(gcp.signInNeeded && !gcp.isConnected)
        #expect(gcp.connectionState == .failed("Google needs you to sign in again."))
        #expect(gcp.syncBlocked == "Google needs you to sign in again.")
        #expect(gcp.exports["signIn"]?["needed"] == true && gcp.exports["signIn"]?["running"] == false)
    }

    @MainActor
    @Test func theNextRequestUsesANewSignIn() async throws {
        let (gcp, file) = try signedOut()
        defer { try? FileManager.default.removeItem(at: file) }
        await gcp.verify()
        #expect(gcp.signInNeeded)
        // Kept from before the sign-in, as a feature might.
        let connection = try #require(gcp.connection)
        // Half written: the old sign-in stays until the file can be read.
        try Data("{".utf8).write(to: file)
        await #expect(throws: GCPAuthError.signInExpired) { try await connection.authorize(URLRequest(url: GCPIntegration.baseURL)) }
        try user("new").write(to: file)
        let signed = try await connection.authorize(URLRequest(url: GCPIntegration.baseURL))
        #expect(signed.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.test")
        #expect(await eventually { gcp.connectionState == .connected("Signed in as me@example.com") })
        #expect(!gcp.signInNeeded && gcp.syncBlocked == nil)
    }

    @MainActor
    @Test func aSignInMadeInTerminalIsNoticedByItself() async throws {
        let (gcp, file) = try signedOut()
        defer { try? FileManager.default.removeItem(at: file) }
        let restored = Mutex(0)
        let observer = NotificationCenter.default.addObserver(forName: GoogleSignInNotice.restored, object: nil, queue: nil) { _ in restored.withLock { $0 += 1 } }
        defer { NotificationCenter.default.removeObserver(observer) }
        let dash = try TestHost([gcp])
        dash.start([gcp])
        gcp.schedule.stop()
        defer { gcp.stop() }
        #expect(await eventually { gcp.signInNeeded })
        try user("new").write(to: file)
        #expect(await eventually { gcp.isConnected && gcp.account == "me@example.com" })
        #expect(restored.withLock { $0 } == 1)
    }

    @MainActor
    @Test func aFirstSignInMadeInTerminalIsNoticedToo() async throws {
        let (gcp, file) = try signedOut()
        defer { try? FileManager.default.removeItem(at: file) }
        try FileManager.default.removeItem(at: file)
        gcp.reload()
        let dash = try TestHost([gcp])
        dash.start([gcp])
        gcp.schedule.stop()
        defer { gcp.stop() }
        #expect(gcp.signInNeeded && gcp.connection == nil)
        try user("new").write(to: file)
        #expect(await eventually { gcp.isConnected && gcp.connection != nil && !gcp.signInNeeded })
    }

    @MainActor
    @Test func aNewSignInIsCheckedAgainWhenGoogleCouldntBeReached() async throws {
        let (gcp, file) = try signedOut()
        defer { try? FileManager.default.removeItem(at: file) }
        let dash = try TestHost([gcp])
        dash.start([gcp])
        gcp.schedule.stop()
        defer { gcp.stop() }
        #expect(await eventually { gcp.signInNeeded })
        StubProtocol.handler.withLock { $0 = { _, _ in (503, Data()) } }
        // Checking without a network doesn't take the refusal, or the button, away.
        gcp.reload()
        #expect(gcp.signInNeeded)
        await gcp.verify()
        #expect(gcp.signInNeeded && gcp.lastError?.contains("503") == true)
        try user("new").write(to: file)
        #expect(await eventually { !gcp.signInExpired })
        #expect(!gcp.isConnected || gcp.account == nil)
        StubProtocol.handler.withLock { $0 = onlyNew }
        #expect(await eventually { gcp.isConnected && gcp.account == "me@example.com" })
    }

    @MainActor
    @Test func turnedOffItNoLongerLooks() async throws {
        let (gcp, file) = try signedOut()
        defer { try? FileManager.default.removeItem(at: file) }
        let dash = try TestHost([gcp])
        dash.start([gcp])
        gcp.stop()
        // The check begun by the start ends after the stop.
        #expect(await eventually { gcp.signInExpired })
        try user("new").write(to: file)
        try await Task.sleep(for: .milliseconds(300))
        #expect(gcp.signInExpired)
        // Kubernetes may still ask it for a token: that request finds the new sign-in.
        #expect(try await gcp.accessToken() == "ya29.test")
    }

    // MARK: The button

    @MainActor
    @Test func theButtonSignsIn() async throws {
        let file = Mutex<URL?>(nil)
        let (gcp, path) = try signedOut(signIn: GoogleSignIn(runner: { try user("new").write(to: file.withLock { $0! }) }))
        file.withLock { $0 = path }
        defer { try? FileManager.default.removeItem(at: path) }
        await gcp.verify()
        gcp.signInAgain()
        #expect(gcp.signIn.isRunning && gcp.exports["signIn"]?["running"] == true)
        #expect(await eventually { !gcp.signIn.isRunning })
        #expect(gcp.isConnected && !gcp.signInNeeded && gcp.signIn.error == nil)
    }

    @MainActor
    @Test func gcloudRunsOnlyWhenASignInWouldHelp() async throws {
        // Working credentials.
        let (working, first) = try signedOut()
        try user("new").write(to: first)
        working.reload()
        await working.verify()
        working.signInAgain()
        // Refused, but in a file gcloud doesn't write.
        let (other, second) = try signedOut(isGcloudFile: false)
        await other.verify()
        other.signInAgain()
        defer { for file in [first, second] { try? FileManager.default.removeItem(at: file) } }
        #expect(working.isConnected && !working.signIn.isRunning)
        #expect(other.signInExpired && !other.signInNeeded && !other.signIn.isRunning)
        // No tool or action signs in: only the button does.
        #expect(working.executors.isEmpty && !working.tools.contains { $0.name.contains("sign") || $0.name.contains("login") })
    }

    @MainActor
    @Test func anotherPluginsButtonSignsInToo() async throws {
        let runs = Mutex(0)
        let (gcp, file) = try signedOut(signIn: GoogleSignIn(runner: { runs.withLock { $0 += 1 } }))
        defer { try? FileManager.default.removeItem(at: file) }
        let dash = try TestHost([gcp])
        dash.start([gcp])
        gcp.schedule.stop()
        #expect(await eventually { gcp.signInNeeded })
        NotificationCenter.default.post(name: GoogleSignInNotice.requested, object: nil)
        #expect(await eventually { runs.withLock { $0 } == 1 && !gcp.signIn.isRunning })
        // Turned off, it doesn't listen any more.
        gcp.stop()
        NotificationCenter.default.post(name: GoogleSignInNotice.requested, object: nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(runs.withLock { $0 } == 1)
    }

    @MainActor
    @Test func aSignInCanFailBeCancelledOrTimeOut() async throws {
        let failing = GoogleSignIn(runner: { throw ToolError("No browser.") })
        failing.start { Issue.record("it failed") }
        #expect(await eventually { !failing.isRunning })
        #expect(failing.error == "No browser.")

        let waiting = GoogleSignIn(runner: { try await Task.sleep(for: .seconds(60)) })
        waiting.start { Issue.record("it was cancelled") }
        waiting.cancel()
        #expect(await eventually { !waiting.isRunning })
        #expect(waiting.error == nil)

        waiting.timeout = .milliseconds(20)
        waiting.start { Issue.record("it timed out") }
        #expect(await eventually { !waiting.isRunning })
        #expect(waiting.error?.contains("wasn't finished") == true)
    }

    @MainActor
    @Test func anOldFailureIsForgottenOnceSignedIn() async throws {
        let (gcp, file) = try signedOut(signIn: GoogleSignIn(runner: { throw ToolError("No browser.") }))
        defer { try? FileManager.default.removeItem(at: file) }
        await gcp.verify()
        gcp.signInAgain()
        #expect(await eventually { gcp.signIn.error == "No browser." })
        #expect(gcp.signInNeeded && gcp.exports["signIn"]?["error"] == "No browser.")
        try user("new").write(to: file)
        _ = try await gcp.accessToken()
        #expect(gcp.signIn.error == nil)
    }

    @MainActor
    @Test func quittingDashStopsTheSignIn() async throws {
        let (gcp, file) = try signedOut(signIn: GoogleSignIn(runner: { try await Task.sleep(for: .seconds(60)) }))
        defer { try? FileManager.default.removeItem(at: file) }
        let dash = try TestHost([gcp])
        dash.start([gcp])
        gcp.schedule.stop()
        defer { gcp.stop() }
        #expect(await eventually { gcp.signInNeeded })
        gcp.signInAgain()
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        #expect(await eventually { !gcp.signIn.isRunning })
    }

    // MARK: Running gcloud

    @Test func gcloudIsNeverLeftWithAQuestion() {
        #expect(Gcloud.environment(from: ["GOOGLE_APPLICATION_CREDENTIALS": "/adc.json", "CLOUDSDK_CONFIG": "/gcloud", "PATH": "/bin"]) == ["CLOUDSDK_CONFIG": "/gcloud", "PATH": "/bin"])
    }

    @Test func aProgramThatIgnoresTheStopIsKilled() async throws {
        let tool = try script(#"trap '' TERM; echo ready > "$OUT"; while :; do /bin/sleep 1; done"#)
        let out = tool.deletingLastPathComponent().appending(path: "ready")
        let run = Task { try await Gcloud.run(tool, [], environment: ["OUT": out.path]) }
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: out.path) { try await Task.sleep(for: .milliseconds(10)) }
        run.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
    }

    private func script(_ body: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "gcloud-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "gcloud")
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    @Test func theCommandIsAlwaysTheSame() throws {
        #expect(GoogleSignIn.command == "gcloud auth login --update-adc --add-quota-project-to-adc")
        let tool = try script("exit 0")
        #expect(Gcloud.find(path: "/nowhere:" + tool.deletingLastPathComponent().path)?.path == tool.path)
    }

    @Test func gcloudsFailureIsToldWithoutTheSignInLink() async throws {
        let tool = try script(#"echo "$1 $2 $3 $4" > "$OUT"; echo "Go to https://accounts.google.com/?state=private" >&2; echo "ERROR: (gcloud.auth.login) Access blocked" >&2; exit 1"#)
        let out = tool.deletingLastPathComponent().appending(path: "arguments")
        await #expect(throws: ToolError("gcloud couldn't sign in: (gcloud.auth.login) Access blocked")) {
            try await Gcloud.run(tool, GoogleSignIn.arguments, environment: ["OUT": out.path])
        }
        #expect(try String(contentsOf: out, encoding: .utf8) == "auth login --update-adc --add-quota-project-to-adc\n")
        #expect(!Gcloud.failure("https://accounts.google.com/?state=private").contains("private"))
        try await Gcloud.run(script("exit 0"), [], environment: [:])
    }

    /// Many times: waiting for a program to end can miss it now and then.
    @Test func cancellingStopsGcloud() async throws {
        let tool = try script(#"echo $$ > "$OUT"; exec /bin/sleep 30"#)
        for turn in 0..<25 {
            let out = tool.deletingLastPathComponent().appending(path: "pid-\(turn)")
            let run = Task { try await Gcloud.run(tool, [], environment: ["OUT": out.path]) }
            var pid: pid_t?
            for _ in 0..<2000 where pid == nil {
                try await Task.sleep(for: .milliseconds(2))
                pid = (try? String(contentsOf: out, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            }
            let started = try #require(pid)
            run.cancel()
            await #expect(throws: CancellationError.self) { try await run.value }
            #expect(kill(started, 0) != 0)
        }
    }
}
