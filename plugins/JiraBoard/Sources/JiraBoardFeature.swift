import DashKit
import DashKitUI
import Foundation
import Ingestor
import Observation
import SwiftData
import SwiftUI

/// Layer 2 on Jira: your board and followed issues, synced into SwiftData through the Atlassian
/// integration's fetchers on a schedule, plus Dashii tools to list and follow them and to read
/// what the Atlassian integration fetched.
@MainActor
@Observable
final class JiraBoardFeature: DashExtension {
    let id = "jira-board"
    let name = "Jira Board"
    let systemImage = "checklist"
    let metadata = ExtensionMetadata(
        version: "1.19.0", author: .dash, summary: "The Jira issues you follow, in your board's columns or by status.", category: .projectManagement,
        tags: ["jira", "board"], homepage: "https://github.com/sessaidi/dash-extensions", minimumDashKit: "2.6.0")
    let requires = ["atlassian"]

    /// A followed board, with the columns it had at the last sync.
    struct Board: Codable, Hashable, Identifiable, Sendable {
        let id: Int
        var name: String
        var columns: [JiraClient.Column] = []
    }

    var boards: [Board] { didSet { defaults.set(try? JSONEncoder().encode(boards), forKey: "jira-board.boards") } }
    /// Tickets followed one by one, e.g. "PROJ-123".
    var followedKeys: [String] { didSet { defaults.set(followedKeys, forKey: "jira-board.keys") } }
    /// Stop following a ticket once it's done and its PRs are merged.
    var autoUnfollow: Bool { didSet { defaults.set(autoUnfollow, forKey: "jira-board.autoUnfollow") } }
    /// The first board's id, as text (the setting before several boards could be followed).
    var boardID: String {
        get { boards.first.map { String($0.id) } ?? "" }
        set { boards = Int(newValue.trimmingCharacters(in: .whitespaces)).map { [Board(id: $0, name: "Board \($0)")] } ?? [] }
    }
    var followJQL: String { didSet { defaults.set(followJQL, forKey: "jira-board.jql") } }
    /// When the boards and followed tickets are synced (Settings › Jira Board).
    let schedule: IngestSchedule

    /// The first board's columns.
    var columns: [JiraClient.Column] { boards.first?.columns ?? [] }
    func columns(board: Int?) -> [JiraClient.Column] { boards.first { $0.id == board }?.columns ?? columns }
    private(set) var lastSync: Date?
    private(set) var lastError: String?
    private(set) var isSyncing = false
    /// Atlassian's database, opened once per file.
    @ObservationIgnored var atlassianDatabaseCache: (source: ExtensionDatabase, database: IngestDatabase)?

    @ObservationIgnored private(set) weak var host: (any ExtensionContext)?
    @ObservationIgnored private let defaults: UserDefaults

    /// Empty: only the tickets followed by hand show. Assignees change while a ticket is still
    /// yours to track, so the board doesn't follow by assignee unless the user sets a query.
    static let defaultJQL = ""

    /// `defaults` is injectable for tests; Dash uses the standard suite (the built-in feature's keys).
    init(defaults: UserDefaults = DashStorage.defaults) {
        self.defaults = defaults
        if let data = defaults.data(forKey: "jira-board.boards"), let saved = try? JSONDecoder().decode([Board].self, from: data) {
            boards = saved
        } else if let old = Int(defaults.string(forKey: "jira-board.boardID") ?? "") {
            // One board, from before several could be followed; keep its cached columns.
            let columns = defaults.data(forKey: "jira-board.columns").flatMap { try? JSONDecoder().decode([JiraClient.Column].self, from: $0) }
            boards = [Board(id: old, name: "Board \(old)", columns: columns ?? [])]
        } else {
            boards = []
        }
        followedKeys = defaults.stringArray(forKey: "jira-board.keys") ?? []
        autoUnfollow = defaults.object(forKey: "jira-board.autoUnfollow") as? Bool ?? true
        followJQL = defaults.string(forKey: "jira-board.jql") ?? Self.defaultJQL
        schedule = IngestSchedule(prefix: "jira-board", defaults: defaults)
        // Before the schedule, "Refresh every" was kept under jira-board.poll.
        schedule.items = [IngestSyncItem(id: "sync", title: "Boards and followed tickets",
                                         detail: "Each followed board's columns and issues, and the tickets you follow, through Atlassian.",
                                         fetcher: Self.syncFetcher, defaultMinutes: defaults.object(forKey: "jira-board.poll") as? Int ?? 5)]
        schedule.blocked = { [weak self] in self?.syncBlocked }
    }

    /// Its own database: Dash opens it, updates its tables and keeps copies of it.
    var databases: [DatabaseSpec] {
        [.owned(models: [JiraIssue.self], summary: "The tickets you follow and pinned, and which boards they are on.")]
    }
    /// Where its rows are. nil until it's started, or when the database couldn't be opened
    /// (Settings says why).
    var storage: ModelContext? { host.flatMap { try? $0.database(of: self).context } }
    /// The same for work that must not be lost: says so before starting it.
    func requireStorage() throws -> ModelContext {
        guard let host else { throw ToolError("\(name) isn't running.") }
        return try host.database(of: self).context
    }
    var widgets: [WidgetType] { [WidgetType(JiraBoardWidget.self)] }
    func prepare(host: any ExtensionContext) async throws {
        await sync()
        if let lastError { throw ToolError(lastError) }
    }

    func settingsView() -> AnyView { AnyView(JiraBoardSettings(jira: self)) }

    /// The `atlassian` integration (built in or a plugin), found by id.
    var atlassian: (any Integration)? { host?.integration("atlassian") }

    var client: JiraClient {
        get throws {
            guard let atlassian else { throw ToolError("The Atlassian integration is not installed.") }
            guard let connection = atlassian.connection else { throw ToolError("Connect Atlassian in Settings › Integrations.") }
            return JiraClient(connection: connection)
        }
    }

    func start(host: any ExtensionContext) {
        self.host = host
        schedule.start(host: host)
    }

    func stop() {
        schedule.stop()
    }

    /// Why the schedule can't sync now.
    var syncBlocked: String? {
        guard let atlassian else { return "Install the Atlassian integration first." }
        return atlassian.connection == nil ? "Connect Atlassian first (Settings › Atlassian)." : nil
    }

    /// Syncs the boards and followed tickets, through Atlassian's fetchers: what the schedule runs.
    func sync() async {
        guard let host, !isSyncing, atlassian?.connection != nil else { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            var refreshed = boards
            var onBoards: [Int: [JiraClient.Issue]] = [:]
            for index in refreshed.indices {
                let id = refreshed[index].id
                let board = try await fromAtlassian("board", ["board": .number(Double(id))])
                refreshed[index].columns = (board["columns"]?.array ?? []).map(JiraClient.Column.init(item:))
                onBoards[id] = (board["issues"]?.array ?? []).map(JiraClient.Issue.init(item:))
            }
            if refreshed != boards { boards = refreshed }
            let followed = followJQL.isEmpty ? [] : try await search(followJQL)
            var pinned = try await pinnedIssues()
            pinned = await unfollowFinished(pinned)
            upsert(boards: onBoards, followed: followed, pinned: pinned, context: try requireStorage())
            lastSync = .now
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Stops following tickets that are done and whose pull requests are merged (or that have
    /// none linked); a ticket done with a PR still open stays. Returns the ones still followed.
    func unfollowFinished(_ pinned: [JiraClient.Issue]) async -> [JiraClient.Issue] {
        guard autoUnfollow else { return pinned }
        var kept: [JiraClient.Issue] = []
        for issue in pinned {
            guard issue.statusCategory == "done", !issue.id.isEmpty,
                  let pulls = try? await pullRequests(issueID: issue.id), Self.isFinished(pulls) else {
                kept.append(issue)
                continue
            }
            followedKeys.removeAll { $0 == issue.key }
            _ = host?.emit("jira.unfollowed", from: self, title: "Stopped following \(issue.key)",
                       detail: pulls.count == 0 ? "Done" : "Done and its PR merged", link: browseURL(issue.key), importance: .info)
        }
        return kept
    }

    /// No open pull request: all merged (or declined), or none linked.
    nonisolated static func isFinished(_ pulls: (count: Int, state: String?)) -> Bool {
        pulls.count == 0 || pulls.state?.uppercased() != "OPEN"
    }

    /// The tickets followed by key. One query for all of them; if Jira rejects it (a key that
    /// no longer exists fails the whole JQL), one query per key, skipping the missing ones.
    private func pinnedIssues() async throws -> [JiraClient.Issue] {
        guard !followedKeys.isEmpty else { return [] }
        if let all = try? await search("key in (\(followedKeys.joined(separator: ",")))") { return all }
        var found: [JiraClient.Issue] = []
        for key in followedKeys { found += (try? await search("key = \(key)")) ?? [] }
        return found
    }

    private func upsert(boards onBoards: [Int: [JiraClient.Issue]], followed: [JiraClient.Issue], pinned: [JiraClient.Issue], context: ModelContext) {
        let existing = Dictionary(
            ((try? context.fetch(FetchDescriptor<JiraIssue>())) ?? []).map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let board = onBoards.keys.sorted().flatMap { onBoards[$0] ?? [] }
        let boardKeys = Set(board.map(\.key))
        let pinnedKeys = Set(pinned.map(\.key))
        let followedKeys = Set(followed.map(\.key)).union(pinnedKeys)
        for issue in board + followed + pinned {
            let record = existing[issue.key] ?? {
                let record = JiraIssue(issue, url: browseURL(issue.key))
                context.insert(record)
                return record
            }()
            if existing[issue.key] != nil, record.statusName != issue.statusName {
                host?.emit("issue.status_changed", from: self, title: "\(issue.key) moved to \(issue.statusName)", detail: issue.summary,
                           link: record.url, importance: followedKeys.contains(issue.key) ? .notable : .info)
            } else if existing[issue.key] == nil, boardKeys.contains(issue.key) || followedKeys.contains(issue.key) {
                host?.emit("issue.appeared", from: self, title: "\(issue.key) on your board: \(issue.summary)", link: record.url)
            }
            record.apply(issue)
            if record.onBoard != boardKeys.contains(issue.key) { record.onBoard = boardKeys.contains(issue.key) }
            if record.followed != followedKeys.contains(issue.key) { record.followed = followedKeys.contains(issue.key) }
            let ids = onBoards.keys.sorted().filter { id in onBoards[id]?.contains { $0.key == issue.key } == true }
            if record.boardIDs != ids { record.boardIDs = ids }
            if record.pinned != pinnedKeys.contains(issue.key) { record.pinned = pinnedKeys.contains(issue.key) }
        }
        for (key, record) in existing where !boardKeys.contains(key) && !followedKeys.contains(key) {
            context.delete(record)
        }
        try? context.save()
    }

    /// Follows a ticket by key (stored locally; nothing changes in Jira).
    func follow(_ key: String) async {
        let key = key.trimmingCharacters(in: .whitespaces).uppercased()
        guard Self.isIssueKey(key), !followedKeys.contains(key) else { return }
        followedKeys.append(key)
        await sync()
    }

    func unfollow(_ key: String) async {
        followedKeys.removeAll { $0 == key.uppercased() }
        await sync()
    }

    /// Follows or unfollows a ticket by key without waiting for Jira (the next sync picks it up).
    func setFollowed(_ key: String, _ follow: Bool) {
        let key = key.trimmingCharacters(in: .whitespaces).uppercased()
        if !follow { followedKeys.removeAll { $0 == key } } else if Self.isIssueKey(key), !followedKeys.contains(key) { followedKeys.append(key) }
    }

    /// Syncs now, outside the caller's task: a Dashii tool answers at once and never goes online
    /// itself; the sync is the schedule's job.
    func syncInBackground() {
        Task.detached { [weak self] in await self?.schedule.runNow("sync") }
    }

    static func isIssueKey(_ text: String) -> Bool {
        text.range(of: #"^[A-Z][A-Z0-9_]+-\d+$"#, options: .regularExpression) != nil
    }

    /// Follows a board (its columns and issues arrive with the next sync).
    func follow(board: JiraClient.BoardInfo) async {
        guard !boards.contains(where: { $0.id == board.id }) else { return }
        boards.append(Board(id: board.id, name: board.name))
        await sync()
    }

    func issue(_ key: String) -> JiraIssue? {
        let descriptor = FetchDescriptor<JiraIssue>(predicate: #Predicate { $0.key == key })
        return try? storage?.fetch(descriptor).first
    }

    /// Moves an issue to the transition whose name or target status matches `name`: an exact
    /// name first, then an exact target status, then a name containing it. The transitions are
    /// what Atlassian fetched into Dash just now (a move depends on the current status); the move
    /// itself is the user's write, sent as them.
    func move(_ key: String, toStatus name: String) async throws -> String {
        let options = try await transitions(key)
        guard let match = options.first(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame })
            ?? options.first(where: { $0.to?.localizedCaseInsensitiveCompare(name) == .orderedSame })
            ?? options.first(where: { $0.name.localizedCaseInsensitiveContains(name) }) else {
            throw ToolError("No transition named \"\(name)\" for \(key). Available: \(options.map(\.name).joined(separator: ", ")).")
        }
        try await perform("atlassian.issue.transition", ["key": .string(key), "status": .string(match.name)])
        await sync()
        return match.name
    }

    /// Runs one of Atlassian's actions because the user clicked something here: Jira Board never
    /// writes to Jira itself, the actions queue does (and keeps the record, retries and undo).
    @discardableResult
    func perform(_ action: String, _ input: JSONValue) async throws -> ActionRecord {
        guard let host else { throw ToolError("Jira Board isn't started.") }
        guard host.executors.contains(where: { $0.id == action }) else {
            throw ToolError("Update the Atlassian plugin (1.9 or later): Jira Board writes to Jira through its actions.")
        }
        return try await host.perform(action, input, cause: "From Jira Board")
    }
}
