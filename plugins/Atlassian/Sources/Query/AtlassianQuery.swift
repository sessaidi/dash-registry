import DashKit
import Foundation
import Ingestor

/// The Confluence and Jira data Dash has stored, for DashQL: `confluence` (pages, or search hits
/// until a page is read), `confluence_docs` (pages kept for the knowledge graph) and `jira_cache`
/// (issues fetched for Dashii). Offline, from the synced mirror; nothing is fetched.
extension AtlassianIntegration {
    var datasets: [QueryDataset] {
        tableDatasets + [
            QueryDataset(name: "confluence", aliases: ["wiki", "pages"], summary: "Confluence pages Dash fetched for Dashii (full pages, else search hits), from the local mirror.",
                         fields: [.init("id", "string", "Page id"), .init("title"), .init("space.key", "string", "Space key", aliases: ["space"]),
                                  .init("updated", "date", "Last edit"), .init("updated_by", "string", "Who edited it last"),
                                  .init("labels", "list"), .init("ancestors.title", "list", "Parent pages", aliases: ["parents"]),
                                  .init("markdown", "string", "Body (full pages)", aliases: ["body"]), .init("excerpt", "string", "Search excerpt (hits)"),
                                  .init("url"), .init("full", "bool", "A full page, not just a hit"), .init("synced_at", "date", "When Dash read it"),
                                  .init("stale", "bool", "Older than the freshness window")]) { [weak self] _ in
                self?.storedRows(full: "confluence.page", hits: ["confluence.search"], key: "id") ?? []
            },
            QueryDataset(name: "confluence_docs", aliases: ["docs"], summary: "Confluence pages Dash keeps for the knowledge graph (fetched with data_fetch confluence.pages), with the words and repositories they were fetched for.",
                         fields: [.init("id", "string", "Page id"), .init("title"), .init("space", "string", "Space key"), .init("updated", "date", "Last edit"),
                                  .init("labels", "list"), .init("terms", "list", "Words the page was fetched for"),
                                  .init("repos", "list", "Repositories it's about (owner/name)"), .init("markdown", "string", "Body", aliases: ["body"]),
                                  .init("url")]) { [weak self] _ in
                self?.docs ?? []
            },
            QueryDataset(name: "jira_cache", aliases: ["issues_read"], summary: "Jira issues Dash fetched for Dashii (with description, links and comments when read in full), from the local mirror. For the board and followed tickets, use `jira`.",
                         fields: [.init("key", "string", "Issue key (joins prs.tickets)", aliases: ["ticket"]), .init("summary"), .init("status"),
                                  .init("type"), .init("priority"), .init("assignee"), .init("updated", "date"), .init("labels", "list"),
                                  .init("description"), .init("links.key", "list", "Linked issues"), .init("url"),
                                  .init("full", "bool", "Read in full, not just a search hit"), .init("synced_at", "date", "When Dash read it"),
                                  .init("stale", "bool", "Older than the freshness window")]) { [weak self] _ in
                self?.storedRows(full: "jira.issue", hits: ["jira.search", "jira.my_issues"], key: "key") ?? []
            },
        ]
    }

    /// Things read in full first; then the search hits of the others. Each with when it was read
    /// and whether that's older than the freshness window.
    private func storedRows(full: String, hits: [String], key: String) -> [JSONValue] {
        let ingestor = ingestor
        let resources = ingestResources
        let id: (JSONValue) -> String = { $0[key]?.string ?? "" }
        let read = ingestor.rows(resources.filter { $0.kind == full }, id: id)
        let seen = Set(read.map(id))
        let found = ingestor.rows(resources.filter { hits.contains($0.kind) }, id: id).filter { !seen.contains(id($0)) }
        return read.map { $0.merging(["full": true]) } + found.map { $0.merging(["full": false]) }
    }
}
