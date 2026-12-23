import DashKit
import DashKitTesting
import ClaudeCodeKit
import Foundation
import SwiftData
import SwiftUI

/// Serves canned responses per host, so parallel tests (each with its own host) don't collide.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (status: Int, body: Data)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    nonisolated(unsafe) private static var log: [String: [URLRequest]] = [:]

    static func serve(_ host: String, _ handler: @escaping Handler) {
        lock.withLock {
            handlers[host] = handler
            log[host] = []
        }
    }

    static func serve(_ host: String, json: String, status: Int = 200) {
        serve(host) { _ in (status, Data(json.utf8)) }
    }

    static func requests(_ host: String) -> [URLRequest] { lock.withLock { log[host] ?? [] } }

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url?.host() ?? ""
        let handler = Self.lock.withLock { () -> Handler? in
            Self.log[host, default: []].append(request)
            return Self.handlers[host]
        }
        let (status, body) = handler?(request) ?? (599, Data("no stub for \(host)".utf8))
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
final class FakePermissions: PermissionAsking {
    func ask(_ prompt: PermissionPrompt) async -> Bool { false }
}

@MainActor
final class FakeDashii: DashiiService {
    var model: String { "test" }
    func complete(_ request: DashiiRequest) async throws -> String { "" }
}

/// Stands in for an integration (`atlassian`, `github`) with a stubbed connection.
@MainActor
final class FakeIntegration: Integration {
    let id: String
    let name: String
    let systemImage = "link"
    let baseURL: URL
    var isConnected: Bool { true }

    init(id: String, baseURL: URL) {
        self.id = id
        name = id
        self.baseURL = baseURL
    }

    var connection: IntegrationConnection? {
        IntegrationConnection(baseURL: baseURL, headers: ["Authorization": "Bearer fake"], session: URLSession(configuration: StubProtocol.configuration()))
    }

    /// The actions it runs (a GitHub that can open pull requests), and what each one was given.
    var actionIDs: [String] = []
    private(set) var performed: [(id: String, input: JSONValue)] = []

    var executors: [ActionExecutor] {
        actionIDs.map { id in
            ActionExecutor(id: id, title: id, summary: id) { [weak self] input in
                self?.performed.append((id, input))
                return ["number": 9, "url": "https://github.com/acme/api/pull/9"]
            }
        }
    }
}

@MainActor
final class FakeHost: ExtensionContext, @unchecked Sendable {
    let context: ModelContext
    var extensions: [any DashExtension]
    let permissions: any PermissionAsking = FakePermissions()
    let dashii: any DashiiService = FakeDashii()
    let activity = ActivityLog()
    /// Extensions hold their host weakly; keep test hosts alive for the whole run.
    static var alive: [FakeHost] = []

    init(_ extensions: [any DashExtension]) {
        let container = try! ModelContainer(for: Schema([]), configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = ModelContext(container)
        self.extensions = extensions
    }

    /// The databases extensions declare, in memory.
    private let databases = try! TestHost()
    func database(_ name: String, of owner: any DashExtension) throws -> ExtensionDatabase { try databases.database(name, of: owner) }
    /// The rows of the extension under test.
    var storage: ModelContext { extensions.compactMap { $0 as? AgentsExtension }.first!.storage! }

    func isEnabled(_ item: any DashExtension) -> Bool { true }
    func askDashii(_ prompt: String) {}
    func openManager(_ extensionID: String?) {}
    func addWidget(kind: String) throws {}
}

/// An agents extension on its own preferences domain, started on a fake host.
@MainActor
func makeAgents(_ integrations: [any DashExtension] = [], configure: (UserDefaults) -> Void = { _ in }) -> (AgentsExtension, FakeHost) {
    let suite = "AgentsPluginTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    configure(defaults)
    let agents = AgentsExtension(defaults: defaults)
    let host = FakeHost([agents] + integrations)
    FakeHost.alive.append(host)
    agents.start(host: host)
    return (agents, host)
}

/// A CLI stream-json line as ClaudeCodeKit parses it.
func cliMessage(_ line: String) throws -> Message {
    Message(try ClaudeCodeKit.JSON.parse(line))
}

/// Another plugin's readers and fetchers (Atlassian's jira_issue, Pull Requests' github.branch_pulls),
/// recording what ran.
@MainActor
final class FakeReaders: DashExtension {
    let id: String
    let name: String
    let systemImage = "tray"
    var answers: [String: JSONValue] = [:]
    var fetcherNames: [String] = []
    private(set) var calls: [String] = []

    init(id: String) {
        self.id = id
        name = id
    }

    var tools: [DashiiTool] {
        answers.keys.sorted().map { name in
            DashiiTool(name: name, description: "") { [weak self] _ in
                self?.calls.append(name)
                return self?.answers[name] ?? .null
            }
        }
    }

    var fetchers: [DataFetcher] {
        fetcherNames.map { name in
            DataFetcher(name: name, summary: "") { [weak self] _ in
                self?.calls.append(name)
                return ["stored": 0]
            }
        }
    }
}
