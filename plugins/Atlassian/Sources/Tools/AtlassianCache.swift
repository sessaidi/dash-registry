import DashKit
import Foundation
import Ingestor

/// What Dash fetched from Jira and Confluence is kept in its mirror of online data
/// (`host.synced`), only what was asked for or scheduled. Online stays the source of truth: a
/// record is fresh for `cacheMinutes`, then readers flag it stale until it's fetched again. Every
/// stored value goes through `Sanitizer` first.
extension AtlassianIntegration {
    /// Stored kinds and what Settings calls them.
    static let cacheKinds: [(kind: String, label: String)] = [
        ("confluence.doc", "Confluence docs (knowledge)"), ("confluence.page", "Confluence pages"), ("confluence.search", "Confluence searches"),
        ("confluence.children", "Confluence child lists"), ("confluence.attachments", "Confluence attachment lists"),
        ("confluence.spaces", "Confluence space lists"),
        ("jira.issue", "Jira issues"), ("jira.search", "Jira searches"), ("jira.my_issues", "Jira issues assigned to me"),
        ("jira.comments", "Jira comment lists"), ("jira.changelog", "Jira changelogs"), ("jira.projects", "Jira project lists"),
        ("jira.boards", "Jira board lists"), ("jira.board", "Jira boards"), ("jira.development", "Jira development panels"),
        ("jira.issue_view", "Jira issues in full (issue view)"), ("jira.transitions", "Jira transition lists"), ("jira.myself", "Your Jira account"),
        ("jira.reactions", "Jira comment reactions"),
    ]

    /// Records are per site.
    var cacheScope: String { siteURL?.host() ?? "atlassian" }

    /// Stores one value (sanitized) in the mirror.
    func remember(_ kind: String, key: String, value: JSONValue) {
        mirror?.upsert([SyncedRecord(kind: kind, scope: cacheScope, key: key, value: Sanitizer.clean(value), source: id, updatedAt: now())])
    }

    func cachedCount(_ kind: String) -> Int { mirror?.records(kind: kind, scope: cacheScope).count ?? 0 }

    /// Forgets everything stored for this site, and the site's ETags (online data is untouched).
    func clearCache() {
        try? ingestor.clear(ingestResources)
        mirror?.replace(kind: Self.docKind, scope: cacheScope, with: [])
    }
}
