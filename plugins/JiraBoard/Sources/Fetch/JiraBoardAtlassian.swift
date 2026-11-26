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
    static let atlassianReaders = ["board": "jira_board", "search": "jira_jql_search", "development": "jira_issue_development", "boards": "jira_boards"]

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
        guard let atlassian else { throw ToolError("The Atlassian integration is not installed.") }
        let fetcher = "jira." + what
        guard host.fetchers.contains(where: { $0.name == fetcher }), let reader = atlassian.tools.first(where: { $0.name == Self.atlassianReaders[what] }) else {
            throw ToolError("Update the Atlassian plugin (1.8 or later): Jira Board reads Jira through it.")
        }
        _ = try await host.fetch(fetcher, input)
        let answer = try await reader.run(input)
        guard answer["fetched"] != false else { throw ToolError("Atlassian stored nothing for \(fetcher).") }
        return Ingestor.data(of: answer)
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

    func browseURL(_ key: String) -> String {
        atlassian?.connection?.baseURL.appending(path: "browse/\(key)").absoluteString ?? ""
    }
}
