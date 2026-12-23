import DashKit
import DashKitTesting
import Foundation
import Ingestor
import SwiftData
import SwiftUI

/// Serves canned responses per host, so parallel tests (each with its own host) don't collide.
/// Request bodies are read into `httpBody` before handlers and the log see them.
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

    /// Replies by "METHOD /path"; anything else is a 404.
    static func serve(_ host: String, routes: [String: String]) {
        serve(host) { request in
            let route = "\(request.httpMethod ?? "GET") \(request.url?.path() ?? "")"
            guard let body = routes[route] else { return (404, Data(#"{"errorMessages":["no route \#(route)"]}"#.utf8)) }
            return (200, Data(body.utf8))
        }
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
        var request = self.request
        if request.httpBody == nil, let stream = request.httpBodyStream { request.httpBody = Self.read(stream) }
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

    private static func read(_ stream: InputStream) -> Data {
        var data = Data()
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

extension URLRequest {
    /// The JSON body a test request carried.
    var jsonBody: JSONValue? { httpBody.flatMap { try? JSONValue.parse($0) } }

    func query(_ name: String) -> String? {
        url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems?.first { $0.name == name }?.value
    }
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

/// Stands in for the `atlassian` plugin: a Basic-auth connection to `https://<host>` (for the
/// user's writes), and the fetchers and readers Jira Board reads Jira through.
@MainActor
final class FakeAtlassian: Integration {
    let id = "atlassian"
    let name = "Atlassian"
    let systemImage = "building.columns"
    var connected = true
    private let host: String
    private let session = URLSession(configuration: StubProtocol.configuration())

    init(host: String) {
        self.host = host
    }

    /// Actions Jira Board asked Atlassian to run (DashKit 2.5): id and input.
    private(set) var performed: [(action: String, input: JSONValue)] = []

    /// Atlassian 1.9's writes, sent to the stubbed site like the real executors do.
    var executors: [ActionExecutor] {
        func executor(_ id: String, send: @escaping @MainActor (JSONValue) async throws -> JSONValue) -> ActionExecutor {
            ActionExecutor(id: id, title: id, summary: id, target: { $0["key"]?.string ?? "" }) { [weak self] input in
                self?.performed.append((id, input))
                return try await send(input)
            }
        }
        return [
            executor("atlassian.issue.transition") { [weak self] input in
                guard let self else { return nil }
                let key = input["key"]?.string ?? ""
                let options = try jira("jira.transitions", ["key": .string(key)])?["transitions"]?.array ?? []
                guard let id = options.first(where: { $0["name"]?.string == input["status"]?.string })?["id"] else { throw ToolError("No such transition.") }
                return try await post("rest/api/3/issue/\(key)/transitions", ["transition": ["id": id]])
            },
            executor("atlassian.issue.comment.add") { [weak self] input in
                let body = input["document"] ?? JiraClient.document(input["text"]?.string ?? "")
                return try await self?.post("rest/api/3/issue/\(input["key"]?.string ?? "")/comment", ["body": body]) ?? nil
            },
            executor("atlassian.issue.comment.edit") { _ in [:] },
            executor("atlassian.issue.comment.delete") { _ in [:] },
            executor("atlassian.issue.comment.react") { _ in [:] },
            executor("atlassian.issue.comment.unreact") { _ in [:] },
        ]
    }

    private func post(_ path: String, _ body: JSONValue) async throws -> JSONValue {
        guard let connection, let url = connection.url(path) else { throw ToolError("Not connected.") }
        let (data, _) = try await connection.send(try HTTP.request(url, method: "POST", body: body), service: "Jira")
        return data.isEmpty ? [:] : try JSONValue.parse(data)
    }

    var isConnected: Bool { connected }
    var connection: IntegrationConnection? {
        guard connected else { return nil }
        return IntegrationConnection(
            baseURL: URL(string: "https://\(host)")!,
            headers: ["Authorization": "Basic dGVzdEBleGFtcGxlLmNvbTp0b2tlbg==", "Accept": "application/json"], session: session)
    }
    /// Atlassian's tables, when a test shares them.
    var databases: [DatabaseSpec] = []
    var exports: JSONValue {
        ["site": .string("https://\(host)"), "email": "test@example.com", "accountName": "Test User"]
    }

    /// Atlassian 1.8 and later: fetchers answering from `jira`, readers of what they stored (or of
    /// `stored`, by reader name).
    var fetchesThenReads = true
    /// What Jira answers a fetch (fetcher, input), as Atlassian stores it; nil is a 404.
    var jira: (String, JSONValue) throws -> JSONValue? = { _, _ in nil }
    var stored: [String: JSONValue] = [:]
    private var fetched: [String: JSONValue] = [:]
    private(set) var reads: [(reader: String, input: JSONValue)] = []
    private(set) var fetches: [(fetcher: String, input: JSONValue)] = []
    static let readers = ["jira.issue": "jira_issue", "jira.search": "jira_jql_search", "jira.board": "jira_board", "jira.boards": "jira_boards",
                          "jira.development": "jira_issue_development", "jira.issue_view": "jira_issue_view", "jira.transitions": "jira_issue_transitions",
                          "jira.myself": "jira_myself", "jira.reactions": "jira_comment_reactions"]
    /// Fetchers this Atlassian doesn't have yet (an older version).
    var without: Set<String> = []
    private var readers: [String: String] { Self.readers.filter { !without.contains($0.key) } }

    var tools: [DashiiTool] {
        guard fetchesThenReads else { return [] }
        return readers.sorted { $0.key < $1.key }.map { fetcher, name in
            DashiiTool(name: name, description: name) { [weak self] input in
                guard let self else { return nil }
                reads.append((name, input))
                if let data = fetched[fetcher + " " + input.queryKey] {
                    return Ingestor.answer(data, Freshness(syncedAt: .now, maxAge: .seconds(600), refresh: nil))
                }
                return stored[name] ?? ["fetched": false, "rows": []]
            }
        }
    }

    var fetchers: [DataFetcher] {
        guard fetchesThenReads else { return [] }
        return readers.keys.sorted().map { fetcher in
            DataFetcher(name: fetcher, summary: fetcher) { [weak self] input in
                guard let self else { return [:] }
                fetches.append((fetcher, input))
                guard let data = try jira(fetcher, input) else { throw HTTPError(service: "Atlassian", status: 404, message: "Not Found") }
                fetched[fetcher + " " + input.queryKey] = data
                return ["stored": 1]
            }
        }
    }

    func fetched(_ fetcher: String) -> [JSONValue] { fetches.filter { $0.fetcher == fetcher }.map(\.input) }

    /// Jira with boards (id: columns and issues) and a search answering by JQL.
    func serve(boards: [Int: (columns: [(String, [String])], issues: [JSONValue])] = [:], boardList: [JSONValue] = [],
               search: @escaping (String) throws -> [JSONValue]? = { _ in [] }) {
        jira = { fetcher, input in
            switch fetcher {
            case "jira.board":
                guard let board = input["board"]?.int.flatMap({ boards[$0] }) else { return nil }
                return ["columns": .array(board.columns.map { ["name": .string($0.0), "status_ids": .array($0.1.map(JSONValue.string))] }),
                        "sprints": [], "issues": .array(board.issues)]
            case "jira.boards": return .array(boardList)
            case "jira.search": return try search(input["jql"]?.string ?? "").map(JSONValue.array)
            case "jira.development": return ["pull_requests": 0, "state": nil]
            default: return nil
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
    var storage: ModelContext { extensions.compactMap { $0 as? JiraBoardFeature }.first!.storage! }

    func isEnabled(_ item: any DashExtension) -> Bool { true }
    func askDashii(_ prompt: String) {}
    func openManager(_ extensionID: String?) {}
    func addWidget(kind: String) throws {}
}

/// A feature wired to a fake Atlassian on `host`, with its own preferences suite.
/// The schedule is stopped before it runs, so tests drive `sync()` themselves. The feature holds
/// the host weakly (as in Dash), so tests keep the returned host alive.
@MainActor
func makeFeature(host name: String, boardID: String = "", followJQL: String = "") -> (JiraBoardFeature, FakeHost, FakeAtlassian) {
    let defaults = UserDefaults(suiteName: "jira-board-tests-\(UUID().uuidString)")!
    defaults.set(boardID, forKey: "jira-board.boardID")
    defaults.set(followJQL, forKey: "jira-board.jql")
    let feature = JiraBoardFeature(defaults: defaults)
    let atlassian = FakeAtlassian(host: name)
    let host = FakeHost([atlassian, feature])
    feature.start(host: host)
    feature.stop()
    return (feature, host, atlassian)
}

/// A Jira issue as Atlassian's readers give it (`jira_jql_search`, `jira_board`).
func issueItem(_ key: String, summary: String = "Summary", statusID: String = "3", status: String = "In Progress",
               category: String = "indeterminate", assignee: String? = "Maya Chen", updated: String = "2026-03-04T10:20:30.000+0000", id: String = "") -> JSONValue {
    ["id": .string(id), "key": .string(key), "summary": .string(summary), "status": .string(status), "status_id": .string(statusID),
     "status_category": .string(category), "type": "Story", "priority": "High", "assignee": assignee.map(JSONValue.string) ?? .null,
     "labels": ["web", "q2"], "updated": .string(updated), "url": .string("https://acme.atlassian.net/browse/\(key)")]
}

/// An issue as Atlassian's `jira_issue_view` stores it: Jira's shape (`fields`, the custom fields'
/// `names`), the newest comments first beside it, and its link.
func storedIssueView(_ key: String, id: String = "501") throws -> JSONValue {
    try JSONValue.parse("""
        {"id":"\(id)","key":"\(key)","url":"https://acme.atlassian.net/browse/\(key)","story_points":3,
         "names":{"customfield_1":"Story Points","customfield_2":"Sprint","customfield_3":"Domain(s)","customfield_4":"Rank"},
         "fields":{"summary":"Export account data","status":{"id":"1","name":"Backlog","statusCategory":{"key":"new"}},
          "issuetype":{"name":"Story"},"priority":{"name":"High"},"project":{"name":"Platform Squad"},
          "assignee":{"accountId":"acc-ada","displayName":"Ada"},"reporter":{"accountId":"acc-grace","displayName":"Grace"},
          "parent":{"key":"KAN-6042","fields":{"summary":"Account data export","issuetype":{"name":"Epic"}}},
          "subtasks":[{"key":"KAN-1","fields":{"summary":"Sub","status":{"name":"Done","statusCategory":{"key":"done"}}}}],
          "issuelinks":[{"type":{"inward":"is related to","outward":"relates to"},
            "inwardIssue":{"key":"KAN-6106","fields":{"summary":"Export audit log","status":{"name":"In Review","statusCategory":{"key":"indeterminate"}}}}}],
          "components":[{"name":"API"}],"fixVersions":[],"duedate":"2026-12-01",
          "customfield_1":3.0,"customfield_2":[{"name":"S1","state":"closed"},{"name":"KAN - Sprint 4","state":"active"}],
          "customfield_3":[{"value":"Backend"}],"customfield_4":"0|i0abc:"},
         "comments":[{"id":"10002","author":{"accountId":"acc-sam","displayName":"Sam"},"created":"2026-11-10T10:00:00.000+0000","body":{"type":"doc","content":[]}},
                     {"id":"10001","author":{"accountId":"acc-ada","displayName":"Ada"},"created":"2026-11-09T10:00:00.000+0000","body":{"type":"doc","content":[]}}]}
        """)
}

/// A Jira issue as the REST API returns it (the issue sheet reads it whole).
func issueJSON(_ key: String, summary: String = "Summary", statusID: String = "3", status: String = "In Progress",
               category: String = "indeterminate", assignee: String? = "Maya Chen", updated: String = "2026-03-04T10:20:30.000+0000") -> String {
    let assigneeJSON = assignee.map { #"{"displayName":"\#($0)"}"# } ?? "null"
    return """
        {"key":"\(key)","fields":{"summary":"\(summary)","status":{"id":"\(statusID)","name":"\(status)","statusCategory":{"key":"\(category)"}},
         "assignee":\(assigneeJSON),"priority":{"name":"High"},"issuetype":{"name":"Story"},"updated":"\(updated)","labels":["web","q2"]}}
        """
}

func issuesPage(_ issues: [String], next: String? = nil) -> String {
    #"{"issues":[\#(issues.joined(separator: ","))]"# + (next.map { #","nextPageToken":"\#($0)""# } ?? "") + "}"
}
