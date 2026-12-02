import DashKit
import Foundation
import Ingestor
import SwiftData

/// Atlassian's tables, read here directly: `atlassian.store`, with the models compiled from
/// Atlassian's schema file (`plugins/Atlassian/Schema`). Read-only; Atlassian alone fills them.
/// Jira Board's own `JiraIssue` rows only say which tickets it shows (followed, on a board); what
/// a ticket says comes from Atlassian's copy when there is one.
extension JiraBoardFeature {
    /// nil when Atlassian doesn't publish its database (before 1.10) or publishes another schema
    /// version: the board then shows Jira Board's own copy.
    var atlassianDatabase: IngestDatabase? {
        guard let export = atlassian?.exports["database"], export["schema"]?.int == AtlassianSchema.version,
              let name = export["name"]?.string, let folder = export["folder"]?.string else { return nil }
        let key = name + "|" + folder
        if let opened = atlassianDatabaseCache, opened.key == key { return opened.database }
        let database = IngestDatabase.reading(name: name, models: AtlassianSchema.models, folder: URL(filePath: folder))
        atlassianDatabaseCache = (key, database)
        return database
    }

    /// Atlassian's rows for these keys.
    func storedIssues(_ keys: [String]) -> [String: AtlassianIssue] {
        guard let database = atlassianDatabase, !keys.isEmpty else { return [:] }
        let wanted = Set(keys)
        let rows = (try? database.context.fetch(FetchDescriptor<AtlassianIssue>(predicate: #Predicate { wanted.contains($0.key) }))) ?? []
        return Dictionary(rows.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// What the board draws for these issues: Atlassian's copy of each, with Jira Board's own
    /// state (followed, on which boards).
    func tickets(_ issues: [JiraIssue]) -> [JiraTicket] {
        let stored = storedIssues(issues.map(\.key))
        return issues.map { JiraTicket($0, stored: stored[$0.key]) }
    }

    /// The `jira` dataset's rows, likewise.
    func queryRows(_ issues: [JiraIssue]) -> [JSONValue] {
        let stored = storedIssues(issues.map(\.key))
        return issues.map { $0.queryRow(stored: stored[$0.key]) }
    }
}
