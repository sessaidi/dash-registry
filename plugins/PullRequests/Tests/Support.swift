import DashKit
import DashKitTesting
import Foundation
import Ingestor
import SwiftData
import SwiftUI

/// Serves canned responses per host, so parallel tests (each with its own host) don't collide.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    struct Reply: Sendable {
        var status = 200
        var body = Data()
        var headers: [String: String] = ["Content-Type": "application/json"]

        static func json(_ text: String, status: Int = 200, etag: String? = nil) -> Reply {
            var reply = Reply(status: status, body: Data(text.utf8))
            if let etag { reply.headers["ETag"] = etag }
            return reply
        }

        static func text(_ text: String) -> Reply { Reply(body: Data(text.utf8), headers: ["Content-Type": "text/plain"]) }
    }

    typealias Handler = @Sendable (URLRequest) -> Reply

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    nonisolated(unsafe) private static var log: [String: [URLRequest]] = [:]

    static func serve(_ host: String, _ handler: @escaping Handler) {
        lock.withLock {
            handlers[host] = handler
            log[host] = []
        }
    }

    /// Replies keyed by "METHOD /path" or "/path" (any method); unknown routes get a 404.
    static func serve(_ host: String, routes: [String: Reply]) {
        serve(host) { request in
            let path = request.url?.path() ?? ""
            return routes["\(request.httpMethod ?? "GET") \(path)"] ?? routes[path] ?? .json(#"{"message":"Not Found"}"#, status: 404)
        }
    }

    static func requests(_ host: String) -> [URLRequest] { lock.withLock { log[host] ?? [] } }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        // URLSession moves the body into a stream; keep it readable for assertions.
        var request = self.request
        if request.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            var body = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            stream.close()
            request.httpBody = body
        }
        let host = request.url?.host() ?? ""
        let handler = Self.lock.withLock { () -> Handler? in
            Self.log[host, default: []].append(request)
            return Self.handlers[host]
        }
        let reply = handler?(request) ?? Reply(status: 599, body: Data("no stub for \(host)".utf8))
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

extension URLRequest {
    var bodyJSON: JSONValue? { httpBody.flatMap { try? JSONValue.parse($0) } }
}

@MainActor
final class FakePermissions: PermissionAsking {
    func ask(_ prompt: PermissionPrompt) async -> Bool { false }
}

/// Answers every review with `reply` (or throws `error`) and records what it was asked.
@MainActor
final class FakeDashii: DashiiService {
    struct Call {
        let system: String
        let prompt: String
        let outputSchema: JSONValue?
        let effort: String?
        var model: String?
    }

    var model: String { "claude-test" }
    var reply = ""
    var error: (any Error)?
    private(set) var calls: [Call] = []

    func complete(_ request: DashiiRequest) async throws -> String {
        calls.append(Call(system: request.system, prompt: request.prompt, outputSchema: request.outputSchema, effort: request.effort, model: request.model))
        if let error { throw error }
        return reply
    }
}

/// Stands in for the `github` integration plugin: a stubbed connection (for what the user sends),
/// the exports it publishes, and its fetchers and readers. A fetch stores what `answers` holds for
/// it, already in GitHub's stored shape, as GitHub's would; a reader returns what's stored with its
/// freshness, or says what to fetch.
@MainActor
final class FakeGitHub: Integration {
    let id = "github"
    let name = "GitHub"
    let systemImage = "chevron.left.forwardslash.chevron.right"
    var isConnected = true
    var exports: JSONValue
    /// GitHub's tables, when a test shares them.
    var databases: [DatabaseSpec] = []
    let host: String
    /// What GitHub answers each fetch: by "github.<what> #<number>", then by "github.<what>"; missing is a 404.
    var answers: [String: JSONValue] = [:]
    private(set) var fetches: [(fetcher: String, input: JSONValue)] = []
    private var stored: [String: (data: JSONValue, at: Date)] = [:]
    static let resources = ["whoami", "repo", "pulls", "pull", "pull_reviews", "pull_diff"]

    init(host: String, login: String = "me", repos: [String] = ["acme/api"]) {
        self.host = host
        exports = ["login": .string(login), "repos": .array(repos.map(JSONValue.string)), "apiURL": .string("https://\(host)")]
    }

    var connection: IntegrationConnection? {
        guard isConnected else { return nil }
        return IntegrationConnection(
            baseURL: URL(string: "https://\(host)")!,
            headers: ["Authorization": "Bearer t0ken", "Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"],
            session: StubProtocol.session())
    }

    var fetchers: [DataFetcher] {
        Self.resources.map { what in
            DataFetcher(name: "github." + what, summary: what) { [weak self] input in
                guard let self else { return [:] }
                guard isConnected else { throw ToolError("Add a GitHub token first.") }
                fetches.append(("github." + what, input))
                let answer = input["number"]?.int.flatMap { answers["github.\(what) #\($0)"] } ?? answers["github." + what]
                guard let answer else { throw HTTPError(service: "GitHub", status: 404, message: "Not Found") }
                stored[Self.key(what, input)] = (answer, .now)
                return ["stored": 1]
            }
        }
    }

    var tools: [DashiiTool] {
        Self.resources.map { what in
            DashiiTool(name: "github_" + what, description: what) { [weak self] input in
                let refresh: JSONValue = ["fetcher": .string("github." + what), "input": input]
                guard let found = self?.stored[Self.key(what, input)] else { return ["fetched": false, "refresh": refresh] }
                return Ingestor.answer(found.data, Freshness(syncedAt: found.at, maxAge: .seconds(600), refresh: refresh))
            }
        }
    }

    func fetched(_ fetcher: String) -> [JSONValue] { fetches.filter { $0.fetcher == fetcher }.map(\.input) }

    /// The actions run, in order, and what each answers.
    private(set) var actions: [(id: String, input: JSONValue)] = []
    var actionResults: [String: JSONValue] = ["github.pull.create": ["number": 12, "url": "https://github.com/acme/api/pull/12"]]
    static let actionIDs = ["github.pull.merge", "github.pull.create", "github.pull.comment", "github.review.submit", "github.review.reply", "github.thread.resolve"]

    var executors: [ActionExecutor] {
        Self.actionIDs.map { id in
            ActionExecutor(id: id, title: id, summary: id) { [weak self] input in
                self?.actions.append((id, input))
                return self?.actionResults[id] ?? ["ok": true]
            }
        }
    }

    private static func key(_ what: String, _ input: JSONValue) -> String {
        what + " " + input.merging(["repo": input["repo"]?.string.map { .string($0.lowercased()) } ?? .null]).queryKey
    }
}

@MainActor
final class FakeHost: ExtensionContext, @unchecked Sendable {
    let context: ModelContext
    var extensions: [any DashExtension]
    let permissions: any PermissionAsking = FakePermissions()
    let fakeDashii = FakeDashii()
    var dashii: any DashiiService { fakeDashii }
    let activity = ActivityLog()
    /// Its own mirror: the default one is shared by every test in the process.
    let synced: any SyncedStore = MemorySyncedStore()
    private(set) var asked: [String] = []
    private(set) var opened: [String?] = []

    init(_ extensions: [any DashExtension]) {
        let container = try! ModelContainer(for: Schema([]), configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = ModelContext(container)
        self.extensions = extensions
    }

    /// The databases extensions declare, in memory.
    let databases = try! TestHost()
    func database(_ name: String, of owner: any DashExtension) throws -> ExtensionDatabase { try databases.database(name, of: owner) }
    /// From files, as in Dash: a test sets `databases.databaseFolder`.
    func reading(_ extensionID: String, _ name: String, models: [any PersistentModel.Type], versions: ClosedRange<Int>) -> ExtensionDatabase? {
        databases.extensions = extensions
        return databases.reading(extensionID, name, models: models, versions: versions)
    }
    /// The rows of the extension under test.
    var storage: ModelContext { extensions.compactMap { $0 as? PullRequestsFeature }.first!.storage! }

    func isEnabled(_ item: any DashExtension) -> Bool { true }
    func askDashii(_ prompt: String) { asked.append(prompt) }
    func openManager(_ extensionID: String?) { opened.append(extensionID) }
    func addWidget(kind: String) throws {}
}

/// A feature wired to a fake host and GitHub on a unique stub host. Polling is stopped; tests call `sync()`.
@MainActor
struct Harness {
    let feature: PullRequestsFeature
    let github: FakeGitHub
    let host: FakeHost
    let apiHost: String

    init(repos: [String] = ["acme/api"], login: String = "me", autoReview: Bool = true) {
        apiHost = "gh-\(UUID().uuidString.lowercased()).test"
        let suite = "PullRequestsPluginTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        feature = PullRequestsFeature(defaults: defaults)
        feature.autoReview = autoReview
        github = FakeGitHub(host: apiHost, login: login, repos: repos)
        host = FakeHost([github, feature])
        feature.start(host: host)
        feature.stop()
    }

    var dashii: FakeDashii { host.fakeDashii }
    var requests: [URLRequest] { StubProtocol.requests(apiHost) }

    func serve(_ routes: [String: StubProtocol.Reply]) { StubProtocol.serve(apiHost, routes: routes) }
    /// What GitHub answers `fetcher` (for PR `number` only, when given), in GitHub's stored shape.
    func answer(_ fetcher: String, number: Int? = nil, _ data: JSONValue) {
        github.answers[fetcher + (number.map { " #\($0)" } ?? "")] = data
    }
    func pullsOnGitHub(_ items: JSONValue...) { answer("github.pulls", .array(items)) }
    func diffOnGitHub(_ diff: String, number: Int? = nil) { answer("github.pull_diff", number: number, ["truncated": false, "diff": .string(diff)]) }

    func tool(_ name: String) throws -> DashiiTool {
        guard let tool = feature.tools.first(where: { $0.name == name }) else { throw ToolError("no tool \(name)") }
        return tool
    }

    func pulls() -> [PullRequest] { (try? host.storage.fetch(FetchDescriptor<PullRequest>(sortBy: [SortDescriptor(\.number)]))) ?? [] }
    func reviews() -> [PRReview] { (try? host.storage.fetch(FetchDescriptor<PRReview>())) ?? [] }
}

/// Pull requests as GitHub stores them (`github.pulls` items), and a review reply.
enum Fixtures {
    static func pull(_ number: Int, sha: String, author: String = "octocat", draft: Bool = false, requested: [String] = [],
                     title: String? = nil, updated: String = "2026-11-10T09:30:00Z") -> JSONValue {
        ["number": .number(Double(number)), "title": .string(title ?? "PR \(number)"), "author": .string(author), "body": "Fixes the thing.",
         "url": .string("https://github.com/acme/api/pull/\(number)"), "state": "open", "draft": .bool(draft), "merged": false,
         "sha": .string(sha), "head": .string("feature-\(number)"), "base": "main", "created": "2026-11-09T08:00:00Z",
         "updated": .string(updated), "labels": [], "requested_reviewers": .array(requested.map(JSONValue.string))]
    }

    static let review = """
        {"verdict":"request_changes","risk":"high","summary":"Adds retries; 4xx responses are retried too.",
         "testing":"No test for the give-up path.",
         "findings":[
           {"file":"Sources/Fetcher.swift","line":58,"severity":"major","title":"Retries 4xx",
            "detail":"shouldRetry is true for | every error\\nincluding 404.","suggestion":"Retry 429 and 5xx only."},
           {"file":"README.md","line":0,"severity":"nit","title":"Typo","detail":"recieve","suggestion":""}
         ]}
        """
}
