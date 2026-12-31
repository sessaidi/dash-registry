import DashKit
import DashKitUI
import Foundation
import Ingestor
import Observation
import SwiftUI

/// What Google Cloud's plugin and this one say to each other about signing in. The names are the
/// `gcp` plugin's (see its README): the two share no code.
enum GoogleSignInNotice {
    static let requested = Notification.Name("DashGoogleSignInRequested")
    static let restored = Notification.Name("DashGoogleSignInRestored")
    static let message = "Google needs you to sign in again."
}

/// Layer 1 for Kubernetes: the kubeconfig read in-process ($KUBECONFIG's first file or
/// ~/.kube/config), one context at a time. No kubectl and no credential plugins are run:
/// tokens, token files, basic auth and client certificates are used directly, and
/// `gke-gcloud-auth-plugin` contexts get their token from the Google Cloud integration.
@MainActor
@Observable
final class KubernetesIntegration: Integration {
    let id = "kubernetes"
    let name = "Kubernetes"
    let systemImage = "helm"
    let optional = ["gcp"]
    let metadata = ExtensionMetadata(
        version: "1.18.2", author: .dash, summary: "Your kubeconfig's clusters, read in-process: read-only API access for Dashii and features.",
        category: .cloud, tags: ["kubernetes", "k8s", "kubeconfig", "gke"], minimumDashKit: "2.9.0")

    static let googleProbe = URL(string: "https://www.googleapis.com")!

    /// The kubeconfig file in use.
    let configURL: URL
    private(set) var config: KubeConfig?
    private(set) var loadError: String?
    /// Context chosen in Settings; empty follows the kubeconfig's current-context.
    var selectedContext: String {
        didSet {
            defaults.set(selectedContext, forKey: "kubernetes.context")
            rebuild()
            Task { await verify() }
        }
    }
    /// Namespace override; empty uses the context's namespace (or "default").
    var namespaceSetting: String {
        didSet { defaults.set(namespaceSetting.trimmingCharacters(in: .whitespaces), forKey: "kubernetes.namespace") }
    }
    private(set) var resolved: ResolvedContext?
    private(set) var resolveError: String?
    private(set) var lastError: String?
    private(set) var credentialsRejected = false
    private(set) var serverVersion: String?
    private(set) var isChecking = false

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let sessionConfiguration: URLSessionConfiguration
    @ObservationIgnored private var session: URLSession?
    @ObservationIgnored private(set) weak var host: (any ExtensionContext)?
    /// The clock for freshness (tests move it).
    @ObservationIgnored var now: @MainActor () -> Date = { .now }
    /// Where gke-gcloud-auth-plugin contexts get their Google token. Default: the `gcp` integration.
    @ObservationIgnored var googleConnection: @MainActor @Sendable () -> IntegrationConnection?
    /// What's kept fetched while Dash runs (Settings › Kubernetes).
    let schedule: IngestSchedule
    @ObservationIgnored private var signInObserver: (any NSObjectProtocol)?
    /// The tables, once started.
    @ObservationIgnored var database: IngestDatabase?

    init(configURL: URL = KubeConfig.defaultPath(), defaults: UserDefaults = DashStorage.defaults, sessionConfiguration: URLSessionConfiguration = .ephemeral) {
        self.configURL = configURL
        self.defaults = defaults
        self.sessionConfiguration = sessionConfiguration
        selectedContext = defaults.string(forKey: "kubernetes.context") ?? ""
        namespaceSetting = defaults.string(forKey: "kubernetes.namespace") ?? ""
        googleConnection = { nil }
        schedule = IngestSchedule(prefix: "kubernetes", defaults: defaults)
        googleConnection = { [weak self] in self?.host?.integration("gcp")?.connection }
        schedule.items = syncItems
        schedule.blocked = { [weak self] in self?.syncBlocked }
        schedule.clock = { [weak self] in self?.now() ?? .now }
        reload()
    }

    // MARK: State

    var contextNames: [String] { config?.contexts.map(\.name) ?? [] }
    /// The context in use: the Settings choice, else current-context.
    var activeContext: String? { selectedContext.isEmpty ? config?.currentContext : selectedContext }
    var namespace: String {
        let override = namespaceSetting.trimmingCharacters(in: .whitespaces)
        return override.isEmpty ? resolved?.namespace ?? "default" : override
    }
    var needsGoogle: Bool { resolved?.auth == .gcp }
    var googleAvailable: Bool { googleConnection() != nil }

    /// Where Google Cloud's sign-in stands (its `exports["signIn"]`: needed, running, error), for
    /// a context that uses its token. nil with a Google Cloud plugin that doesn't say, or that is
    /// turned off.
    var googleSignIn: JSONValue? {
        guard needsGoogle, let google = host?.integration("gcp") else { return nil }
        return google.exports["signIn"]
    }
    /// Google Cloud is installed but off: its account is out of use, here too.
    var googleIsTurnedOff: Bool {
        guard needsGoogle, let host, let google = host.extensions.first(where: { $0.id == "gcp" }) else { return false }
        return !host.isEnabled(google)
    }
    var googleSignInNeeded: Bool { googleSignIn?["needed"]?.bool == true }

    /// Asks Google Cloud to sign in again, in the browser. For the user's click only.
    func signInToGoogle() { NotificationCenter.default.post(name: GoogleSignInNotice.requested, object: nil) }

    /// There's a kubeconfig with a context to use. Without one Kubernetes was never set up, which
    /// isn't the same as a cluster that doesn't answer.
    var isSetUp: Bool { config?.contexts.isEmpty == false || (config == nil && FileManager.default.fileExists(atPath: configURL.path(percentEncoded: false))) }

    /// Why the context can't be used at all (nil when it can).
    var blockingProblem: String? {
        if let loadError { return loadError }
        if let resolveError { return resolveError }
        guard let resolved else { return "No context selected." }
        if case .unsupported(let reason) = resolved.auth { return reason }
        if googleIsTurnedOff { return "Context \(resolved.name) signs in through Google Cloud, which is turned off. Turn it on in Settings › Integrations." }
        if needsGoogle, !googleAvailable { return "Context \(resolved.name) uses gke-gcloud-auth-plugin: connect the Google Cloud integration first." }
        return nil
    }

    var isConnected: Bool { blockingProblem == nil && session != nil && !credentialsRejected }

    var connectionState: ConnectionState {
        if isChecking { return .checking }
        if googleSignInNeeded { return .failed(GoogleSignInNotice.message) }
        if let problem = blockingProblem { return .failed(problem) }
        if let lastError { return .failed(lastError) }
        guard let resolved else { return .notConfigured }
        return .connected("\(resolved.name)" + (serverVersion.map { " · Kubernetes \($0)" } ?? ""))
    }

    var connection: IntegrationConnection? {
        guard blockingProblem == nil, let resolved, let session else { return nil }
        return makeConnection(resolved, session: session)
    }

    /// Contexts other than the active one, resolved on demand (widgets browsing another cluster).
    @ObservationIgnored private var otherContexts: [String: (context: ResolvedContext, session: URLSession)] = [:]

    /// A connection to any kubeconfig context; nil (or a blank name) is the active one.
    /// Doesn't change the context Dash and Claude use.
    func connection(context name: String?) -> IntegrationConnection? {
        guard let name, !name.isEmpty, name != activeContext else { return connection }
        if let cached = otherContexts[name] { return makeConnection(cached.context, session: cached.session) }
        guard let config, let context = try? config.resolve(name), context.auth.isSupported,
              context.auth != .gcp || googleAvailable,
              let session = try? session(for: context) else { return nil }
        otherContexts[name] = (context, session)
        return makeConnection(context, session: session)
    }

    private func makeConnection(_ resolved: ResolvedContext, session: URLSession) -> IntegrationConnection {
        var headers = ["Accept": "application/json"]
        var sign: (@Sendable (URLRequest) async throws -> URLRequest)?
        switch resolved.auth {
        case .none, .unsupported: break
        case .bearer(let token): headers["Authorization"] = "Bearer \(token)"
        case .basic(let username, let password): headers["Authorization"] = "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
        case .tokenFile(let path):
            sign = { request in
                var request = request
                request.setValue("Bearer \(try Self.readToken(path))", forHTTPHeaderField: "Authorization")
                return request
            }
        case .gcp:
            let google = googleConnection
            sign = { request in
                guard let gcp = await google() else { throw ToolError("Connect Google Cloud in Settings to reach this GKE cluster.") }
                let probe = try await gcp.authorize(URLRequest(url: Self.googleProbe))
                guard let authorization = probe.value(forHTTPHeaderField: "Authorization") else {
                    throw ToolError("Google Cloud didn't provide a token for this GKE cluster.")
                }
                var request = request
                request.setValue(authorization, forHTTPHeaderField: "Authorization")
                return request
            }
        }
        return IntegrationConnection(baseURL: resolved.server, headers: headers, sign: sign, session: session)
    }

    var exports: JSONValue {
        let exports: JSONValue = [
            "contexts": .array(contextNames.map(JSONValue.string)),
            "currentContext": activeContext.map(JSONValue.string) ?? .null,
            "namespace": .string(namespace),
            "server": resolved.map { .string($0.server.absoluteString) } ?? .null,
        ]
        let watched = host?.ext(PodsFeature.self).map { exports.merging(["watch": $0.watch()]) } ?? exports
        return databaseExport.map { watched.merging(["database": $0]) } ?? watched
    }

    nonisolated static func readToken(_ path: String) throws -> String {
        guard let data = FileManager.default.contents(atPath: path) else { throw ToolError("Can't read the token file \(path).") }
        let token = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw ToolError("The token file \(path) is empty.") }
        return token
    }

    // MARK: Loading

    /// Re-reads the kubeconfig file.
    func reload() {
        do {
            config = try KubeConfig.load(configURL)
            loadError = nil
        } catch {
            config = nil
            loadError = error.localizedDescription
        }
        rebuild()
    }

    /// The TLS session of each context used, kept across context changes and kubeconfig reloads.
    ///
    /// Never invalidated: a connection handed out before (logs being followed, a request waiting
    /// for its token or its next try) still holds its session, and a request on an invalidated one
    /// ends the whole app. One whose context changed in the kubeconfig is only let go of: it keeps
    /// a few KB, which is nothing next to that.
    @ObservationIgnored private var sessions: [String: (context: ResolvedContext, session: URLSession)] = [:]

    private func session(for context: ResolvedContext) throws -> URLSession {
        if let kept = sessions[context.name], kept.context == context { return kept.session }
        let session = try KubeTrust.session(for: context, configuration: sessionConfiguration)
        sessions[context.name] = (context, session)
        return session
    }

    /// Resolves the active context and builds its TLS session.
    func rebuild() {
        session = nil
        otherContexts = [:]
        resolved = nil
        resolveError = nil
        lastError = nil
        credentialsRejected = false
        serverVersion = nil
        guard let config else { return }
        do {
            let context = try config.resolve(activeContext)
            resolved = context
            if context.auth.isSupported { session = try self.session(for: context) }
        } catch {
            resolveError = error.localizedDescription
        }
    }

    func start(host: any ExtensionContext) {
        self.host = host
        openDatabase(host)
        // Google Cloud can give a token again: what this pane says is out of date.
        signInObserver = NotificationCenter.default.addObserver(forName: GoogleSignInNotice.restored, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.needsGoogle else { return }
                Task { await self.verify() }
            }
        }
        Task { await verify() }
        schedule.start(host: host)
    }

    func stop() {
        schedule.stop()
        if let signInObserver { NotificationCenter.default.removeObserver(signInObserver) }
        signInObserver = nil
    }

    /// GET /version: proves the server, trust and credentials work.
    func verify() async {
        guard connection != nil else { return }
        isChecking = true
        defer { isChecking = false }
        do {
            let version = try await ingestClient.json("/version")
            serverVersion = version["gitVersion"]?.string
            lastError = nil
            credentialsRejected = false
        } catch let error as HTTPError {
            credentialsRejected = error.status == 401
            lastError = error.localizedDescription
        } catch {
            lastError = error.localizedDescription
        }
    }

    func settingsView() -> AnyView { AnyView(KubernetesSettings(kubernetes: self)) }
}
