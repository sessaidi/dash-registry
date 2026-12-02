import DashKit
import Foundation
import Ingestor
import SwiftData

/// Jira Board reads Jira through the Atlassian integration: it asks Atlassian's fetcher
/// (`jira.<what>`) to fetch, then reads the stored answer with Atlassian's reader, so Jira data has
/// one store and one client (retries, rate limits). Its own fetcher, `jira.followed`, syncs the
/// boards and followed tickets into Dash's copy; the schedule runs it.
extension JiraBoardFeature {
    static let syncFetcher = "jira.followed"
    /// Atlassian's reader for each fetcher Jira Board uses.
    static let atlassianReaders = ["board": "jira_board", "search": "jira_jql_search", "development": "jira_issue_development", "boards": "jira_boards",
                                   "issue_view": "jira_issue_view", "transitions": "jira_issue_transitions", "myself": "jira_myself",
                                   "reactions": "jira_comment_reactions"]
    /// The Atlassian version that brought each fetcher, for the "update it" message.
    static let atlassianSince = ["issue_view": "1.9", "transitions": "1.9", "myself": "1.9", "reactions": "1.9"]

    var fetchers: [DataFetcher] {
        [DataFetcher(name: Self.syncFetcher,
                     summary: "Syncs Jira Board's copy of the followed boards and tickets through the Atlassian integration's fetchers. Read it with jira_list_issues.") { [weak self] _ in
            guard let self else { throw ToolError("Jira Board isn't ready.") }
            if let reason = syncBlocked { throw ToolError(reason) }
            await sync()
            if let lastError { throw ToolError(lastError) }
            let count = (try? host?.context.fetchCount(FetchDescriptor<JiraIssue>())) ?? 0
            return ["issues": .number(Double(count)), "synced_at": .string((lastSync ?? .now).formatted(.iso8601)), "read_with": "jira_list_issues"]
        }]
    }

    /// Fetches `jira.<what>` through Atlassian, then returns what its reader stored (without the
    /// freshness fields).
    func fromAtlassian(_ what: String, _ input: JSONValue) async throws -> JSONValue {
        guard let host else { throw ToolError("Jira Board isn't started.") }
        let reader = try atlassianReader(what)
        _ = try await host.fetch("jira." + what, input)
        let answer = try await reader.run(input)
        guard answer["fetched"] != false else { throw ToolError("Atlassian stored nothing for jira.\(what).") }
        return Ingestor.data(of: answer)
    }

    /// What Atlassian already stored for `jira.<what>`, without fetching: nil when nothing is.
    /// Shows a ticket at once, and offline.
    func storedInAtlassian(_ what: String, _ input: JSONValue) async throws -> JSONValue? {
        let answer = try await atlassianReader(what).run(input)
        // Not a ternary: JSONValue takes `nil` as .null, which would read as something stored.
        guard answer["fetched"] != false else { return Optional<JSONValue>.none }
        return Ingestor.data(of: answer)
    }

    /// Atlassian's reader for `jira.<what>`; refused when Atlassian is too old to fetch it.
    private func atlassianReader(_ what: String) throws -> DashiiTool {
        guard let host else { throw ToolError("Jira Board isn't started.") }
        guard let atlassian else { throw ToolError("The Atlassian integration is not installed.") }
        guard host.fetchers.contains(where: { $0.name == "jira." + what }), let reader = atlassian.tools.first(where: { $0.name == Self.atlassianReaders[what] }) else {
            throw ToolError("Update the Atlassian plugin (\(Self.atlassianSince[what] ?? "1.8") or later): Jira Board reads Jira through it.")
        }
        return reader
    }

    /// Up to `limit` issues matching the JQL.
    func search(_ jql: String, limit: Int = 200) async throws -> [JiraClient.Issue] {
        (try await fromAtlassian("search", ["jql": .string(jql), "limit": .number(Double(limit))]).array ?? []).map(JiraClient.Issue.init(item:))
    }

    /// The issue's linked pull requests from Jira's development panel: how many, and their
    /// overall state (OPEN, MERGED, DECLINED).
    func pullRequests(issueID: String) async throws -> (count: Int, state: String?) {
        let panel = try await fromAtlassian("development", ["issue_id": .string(issueID)])
        return (panel["pull_requests"]?.int ?? 0, panel["state"]?.string)
    }

    /// Boards the user can see, optionally by name.
    func findBoards(matching name: String = "") async throws -> [JiraClient.BoardInfo] {
        (try await fromAtlassian("boards", name.isEmpty ? [:] : ["name": .string(name)]).array ?? []).compactMap(JiraClient.BoardInfo.init(item:))
    }

    // MARK: Issue sheet

    /// The issue view's data (`jira.issue_view`), fetched into Dash by Atlassian, then read.
    func issueDetail(_ key: String) async throws -> JiraIssueDetail {
        try detail(from: try await fromAtlassian("issue_view", ["key": .string(key)]), key: key)
    }

    /// The issue view's data as Dash stored it earlier; nil when it never was.
    func storedIssueDetail(_ key: String) async -> JiraIssueDetail? {
        guard let stored = try? await storedInAtlassian("issue_view", ["key": .string(key)]) else { return nil }
        return try? detail(from: stored, key: key)
    }

    /// Atlassian stores the issue in Jira's shape with its newest comments beside it.
    private func detail(from stored: JSONValue, key: String) throws -> JiraIssueDetail {
        guard let url = URL(string: stored["url"]?.string ?? "").flatMap({ $0.host() == nil ? nil : $0 }) ?? URL(string: browseURL(key)) else {
            throw ToolError("Set your Atlassian site first.")
        }
        return JiraIssueDetail(json: stored, url: url, latestComments: stored["comments"]?.array)
    }

    /// The workflow moves the issue has now.
    func transitions(_ key: String) async throws -> [JiraClient.Transition] {
        (try await fromAtlassian("transitions", ["key": .string(key)])["transitions"]?.array ?? []).compactMap(JiraClient.Transition.init(item:))
    }

    /// The signed-in user's account id (whose comments can be edited): stored once, it doesn't change.
    func myAccountID() async throws -> String {
        if let id = try await storedInAtlassian("myself", [:])?["account_id"]?.string, !id.isEmpty { return id }
        return try await fromAtlassian("myself", [:])["account_id"]?.string ?? ""
    }

    /// Reactions on comments, by comment id.
    func reactions(commentIDs: [String]) async throws -> [String: [JiraClient.Reaction]] {
        guard !commentIDs.isEmpty else { return [:] }
        let stored = try await fromAtlassian("reactions", ["comment_ids": .array(commentIDs.sorted().map(JSONValue.string))])
        var byComment: [String: [JiraClient.Reaction]] = [:]
        for item in stored["reactions"]?.array ?? [] {
            guard let comment = item["comment_id"]?.string, let emoji = item["emoji_id"]?.string else { continue }
            byComment[comment, default: []].append(JiraClient.Reaction(emojiID: emoji, count: item["count"]?.int ?? 1, mine: item["mine"]?.bool ?? false))
        }
        return byComment
    }

    /// Everything the issue sheet shows for one issue, from what Atlassian fetched into Dash.
    /// Only the issue itself must load; the rest is left empty when it can't be read (reactions
    /// are nil when the site's reactions service didn't answer, so the sheet offers no picker).
    func sheetData(_ key: String) async throws -> IssueSheetData {
        let detail = try await issueDetail(key)
        let me = (try? await myAccountID()) ?? ""
        let reactions = try? await reactions(commentIDs: Array(detail.comments.map(\.id).prefix(100)))
        let moves = (try? await transitions(key)) ?? []
        let pulls = detail.issue.id.isEmpty ? nil : try? await pullRequests(issueID: detail.issue.id)
        return IssueSheetData(detail: detail, me: me, reactions: reactions, transitions: moves, pullRequests: pulls)
    }

    func browseURL(_ key: String) -> String {
        atlassian?.connection?.baseURL.appending(path: "browse/\(key)").absoluteString ?? ""
    }
}

/// What the issue sheet shows for one issue, read from Dash's copy of Jira.
struct IssueSheetData {
    let detail: JiraIssueDetail
    /// The signed-in user's account id; empty when unknown (then no comment is editable).
    let me: String
    let reactions: [String: [JiraClient.Reaction]]?
    let transitions: [JiraClient.Transition]
    let pullRequests: (count: Int, state: String?)?
}
