import AppKit
import DashKit
import DashKitUI
import Foundation
import Ingestor
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Layer 1 for Google Cloud: credentials read and refreshed in-process (no gcloud, no
/// gke-gcloud-auth-plugin at run time, except gcloud's sign-in when the user clicks for it).
/// GKE/GCP features build on its `connection`.
@MainActor
@Observable
final class GCPIntegration: Integration {
    let id = "gcp"
    let name = "Google Cloud"
    let systemImage = "cloud"
    let metadata = ExtensionMetadata(
        version: "1.10.0", author: .dash, summary: "Google credentials refreshed in-process; fetchers and readers for GKE, Cloud Run, Pub/Sub, Cloud SQL, Artifact Registry, IAM, Compute, Cloud Build, Error Reporting, logs and metrics.",
        category: .cloud, tags: ["gcp", "google", "cloud", "gke", "cloud-run", "pubsub"], homepage: "https://github.com/sessaidi/dash", minimumDashKit: "2.8.0")

    static let baseURL = URL(string: "https://www.googleapis.com")!
    nonisolated static let tokenInfoURL = URL(string: "https://oauth2.googleapis.com/tokeninfo")!
    static let projectsURL = URL(string: "https://cloudresourcemanager.googleapis.com/v1/projects")!
    static let responseLimit = 100_000
    static let projectsKey = "gcp.projects"

    /// Empty: Application Default Credentials (gcloud's file). Otherwise a service-account key file.
    var credentialsPath: String {
        didSet {
            preferences.set(credentialsPath, "credentials")
            reload()
            Task { await verify() }
        }
    }
    /// Projects whose builds, errors and services the schedule keeps fetched, one per line.
    var projectsText: String { didSet { defaults.set(projectsText, forKey: Self.projectsKey) } }
    /// What's fetched in the background, and how often.
    let schedule: IngestSchedule
    private(set) var account: String?
    private(set) var lastError: String?
    private(set) var checking = false
    /// Google refused the saved sign-in. Nothing is asked of Google until the file changes or the
    /// user checks again.
    private(set) var signInExpired = false
    let signIn: GoogleSignIn
    @ObservationIgnored private(set) var credentials: GoogleCredentials?
    /// nil: `URLSession.shared`. Tests inject a stubbed session.
    @ObservationIgnored private let session: URLSession?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private(set) weak var host: (any ExtensionContext)?
    /// The clock for freshness and relative windows (tests move it).
    @ObservationIgnored var now: @MainActor () -> Date = { .now }
    /// How often to look for a new sign-in while the saved one is refused.
    @ObservationIgnored var watchInterval: Duration = .seconds(5)
    @ObservationIgnored private let gcloudFile: URL
    @ObservationIgnored private var loadedStamp: FileStamp?
    @ObservationIgnored private var watcher: Task<Void, Never>?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var isStarted = false
    /// A failure was shown: say so when a token can be had again.
    @ObservationIgnored private var wasBroken = false
    /// The tables, once started.
    @ObservationIgnored var database: IngestDatabase?

    init(credentialsPath: String? = nil, session: URLSession? = nil, defaults: UserDefaults = DashStorage.defaults,
         gcloudFile: URL = GoogleCredentials.gcloudPath, signIn: GoogleSignIn = GoogleSignIn()) {
        self.session = session
        self.gcloudFile = gcloudFile
        self.signIn = signIn
        self.defaults = defaults
        self.credentialsPath = credentialsPath ?? PreferenceStore(prefix: "gcp").string("credentials") ?? ""
        projectsText = defaults.string(forKey: Self.projectsKey) ?? ""
        schedule = IngestSchedule(prefix: "gcp", defaults: defaults)
        reload()
        schedule.items = syncItems
        schedule.blocked = { [weak self] in self?.syncBlocked }
        schedule.clock = { [weak self] in self?.now() ?? .now }
    }

    /// Watched project ids.
    var projects: [String] {
        projectsText.split(whereSeparator: { $0.isNewline || $0 == "," }).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { (try? Self.checkSegment("project", $0)) != nil && !$0.isEmpty }
    }

    var isConnected: Bool { credentials != nil && lastError == nil }
    var connectionState: ConnectionState {
        if checking && lastError == nil && account == nil { return .checking }
        return state(error: lastError, configured: credentials != nil, account: account)
    }

    /// Any *.googleapis.com URL, with a fresh OAuth token added to each request.
    var connection: IntegrationConnection? {
        guard credentials != nil else { return nil }
        return IntegrationConnection(baseURL: Self.baseURL, hosts: [".googleapis.com"], sign: { [weak self] request in
            guard let self else { throw ToolError("Google Cloud isn't started.") }
            var request = request
            request.setValue("Bearer \(try await self.accessToken())", forHTTPHeaderField: "Authorization")
            return request
        }, session: session)
    }

    var exports: JSONValue {
        let exports: JSONValue = ["account": account.map(JSONValue.string) ?? .null, "credentialsFile": .string(credentialsFile.path),
                                  "signIn": ["needed": .bool(signInNeeded), "running": .bool(signIn.isRunning),
                                             "error": signIn.error.map(JSONValue.string) ?? .null, "command": .string(GoogleSignIn.command)]]
        return databaseExport.map { exports.merging(["database": $0]) } ?? exports
    }

    var credentialsFile: URL {
        credentialsPath.isEmpty ? GoogleCredentials.defaultPath : URL(filePath: (credentialsPath as NSString).expandingTildeInPath)
    }

    func reload() {
        let stamp = FileStamp(credentialsFile)
        // The same file again: Google's refusal stands until Google says otherwise.
        if stamp != loadedStamp { signInExpired = false }
        loadedStamp = stamp
        do {
            credentials = try GoogleCredentials(file: credentialsFile, session: session ?? .shared)
            account = credentials?.account
            lastError = signInExpired ? GCPAuthError.signInExpired.errorDescription : nil
        } catch {
            credentials = nil
            account = nil
            signInExpired = false
            lastError = error.localizedDescription
            wasBroken = true
            watchForSignIn()
        }
    }

    /// Loads the credentials file again if it was rewritten (a sign-in, in Terminal or from here).
    /// A file that can't be read yet is left for next time.
    @discardableResult
    func reloadIfChanged() -> Bool {
        guard let stamp = FileStamp(credentialsFile), stamp != loadedStamp,
              let fresh = try? GoogleCredentials(file: credentialsFile, session: session ?? .shared) else { return false }
        loadedStamp = stamp
        credentials = fresh
        account = fresh.account
        signInExpired = false
        lastError = nil
        // Others may have been refused with the old sign-in without this integration knowing.
        wasBroken = true
        return true
    }

    /// The token every request is signed with, from the newest sign-in.
    func accessToken() async throws -> String {
        if reloadIfChanged() { Task { await verify() } }
        guard let credentials else { throw ToolError(lastError ?? "Connect Google Cloud in Settings › Google Cloud.") }
        if signInExpired { throw GCPAuthError.signInExpired }
        do {
            let token = try await credentials.accessToken()
            if credentials === self.credentials { recovered() }
            return token
        } catch GCPAuthError.signInExpired {
            if credentials === self.credentials { failed(GCPAuthError.signInExpired) }
            throw GCPAuthError.signInExpired
        }
    }

    func start(host: any ExtensionContext) {
        self.host = host
        isStarted = true
        openDatabase(host)
        schedule.start(host: host)
        observers = [
            NotificationCenter.default.addObserver(forName: GoogleSignInNotice.requested, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.signInAgain() }
            },
            // gcloud would go on waiting for the browser after Dash is gone.
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.signIn.cancel() }
            },
        ]
        if credentials == nil { watchForSignIn() }
        Task { await verify() }
    }

    func stop() {
        isStarted = false
        schedule.stop()
        signIn.cancel()
        watcher?.cancel()
        watcher = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }

    /// Gets a token and, for user credentials, the signed-in email (tokeninfo).
    func verify() async {
        guard let credentials else { return }
        checking = true
        defer { checking = false }
        do {
            let token = try await credentials.accessToken()
            guard credentials === self.credentials else { return }
            recovered()
            if account == nil {
                let email = try? await Self.email(token: token, session: session ?? .shared)
                if credentials === self.credentials { account = email }
            }
        } catch {
            if credentials === self.credentials { failed(error) }
        }
    }

    // MARK: Signing in again

    /// Whether gcloud's sign-in would help: Dash reads the file gcloud writes, and Google refuses
    /// what's in it or it isn't there. Another file (a key, `$GOOGLE_APPLICATION_CREDENTIALS`)
    /// isn't gcloud's to renew.
    var signInNeeded: Bool {
        readsGcloudFile && (signInExpired || (credentials == nil && FileStamp(credentialsFile) == nil))
    }

    private var readsGcloudFile: Bool { credentialsFile.standardizedFileURL == gcloudFile.standardizedFileURL }

    /// Opens the browser to sign in. For the user's click only.
    func signInAgain() {
        guard signInNeeded else { return }
        signIn.start { [weak self] in
            self?.reload()
            await self?.verify()
        }
    }

    private func failed(_ error: any Error) {
        lastError = error.localizedDescription
        wasBroken = true
        // Another failure (no network) doesn't make a refused sign-in good again.
        if error as? GCPAuthError == .signInExpired { signInExpired = true }
        if signInExpired { watchForSignIn() }
    }

    private func recovered() {
        signInExpired = false
        lastError = nil
        guard wasBroken else { return }
        signIn.forgetError()
        wasBroken = false
        NotificationCenter.default.post(name: GoogleSignInNotice.restored, object: nil)
    }

    /// While there's no sign-in Google takes, notices one made in Terminal: looks at the file's
    /// date, and asks Google only about a new file (again now and then if it couldn't be reached).
    private func watchForSignIn() {
        guard isStarted, watcher == nil, readsGcloudFile || signInExpired else { return }
        watcher = Task(priority: .utility) { [weak self] in
            var looks = 0
            while let interval = self?.watchInterval {
                try? await Task.sleep(for: DashResources.pollInterval(interval))
                guard !Task.isCancelled else { return }
                looks += 1
                if self?.reloadIfChanged() == true || (looks.isMultiple(of: 12) && self?.isUnverified == true) { await self?.verify() }
                guard !Task.isCancelled else { return }
                if self?.isConnected != false { break }
            }
            self?.watcher = nil
        }
    }

    /// Credentials Google hasn't refused, but couldn't be asked about.
    private var isUnverified: Bool { credentials != nil && !signInExpired && lastError != nil }

    /// Which version of a file was read.
    private struct FileStamp: Equatable {
        let path: String
        let modified: Date
        let size: Int

        init?(_ file: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let modified = attributes[.modificationDate] as? Date, let size = attributes[.size] as? Int else { return nil }
            path = file.path
            self.modified = modified
            self.size = size
        }
    }

    /// The email a token belongs to, from oauth2.googleapis.com/tokeninfo (token sent in the form body, not the URL).
    nonisolated static func email(token: String, session: URLSession) async throws -> String? {
        var request = URLRequest(url: tokenInfoURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = GoogleCredentials.form(["access_token": token])
        let (data, _) = try await HTTP.send(request, service: "Google OAuth", session: session)
        return try JSONValue.parse(data)["email"]?.string
    }

    func settingsView() -> AnyView { AnyView(GCPSettings(gcp: self)) }

    func requireConnection() throws -> IntegrationConnection {
        guard let connection else { throw ToolError(lastError ?? "Connect Google Cloud in Settings › Google Cloud.") }
        return connection
    }
}
