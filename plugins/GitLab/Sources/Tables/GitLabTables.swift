import DashKit
import Foundation
import Ingestor
import SwiftData

/// GitLab's tables, in `gitlab.store`.
enum GitLabSchema {
    static let name = "gitlab"
    /// Bump when a model changes: features built with another version read through the readers.
    static let version = 1
    static var models: [any PersistentModel.Type] { [GitLabMergeRequest.self] }
}

/// An open merge request as `gitlab.merge_requests` last stored it, one row per project and number.
@Model
final class GitLabMergeRequest: IngestRow {
    #Index<GitLabMergeRequest>([\.rowKey], [\.project])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var project = ""
    var iid = 0
    var title = ""
    var author = ""
    var draft = false
    var updated: Date?
    /// The head pipeline's status (success, failed, running…), empty without one.
    var pipeline = ""
    var url = ""

    init() {}
}

/// GitLab's own database (`gitlab.store`): typed tables of what its fetchers stored, which features
/// read directly and DashQL queries (`gitlab_merge_requests`). The fetch cache stays the source of
/// truth: the tables mirror it and are rebuilt from it when the file is made again.
extension GitLabIntegration {
    /// Its tables: a database Dash opens and hands over at start. Shared: features read it.
    var databases: [DatabaseSpec] {
        [.mirror(version: GitLabSchema.version, models: GitLabSchema.models, shared: true, summary: "Merge requests Dash fetched.")]
    }

    /// Where the tables are, for features built before DashKit 2.8 (`host.reading` since).
    var databaseExport: JSONValue? { database?.export(version: GitLabSchema.version) }

    var ingestTables: [IngestTable] {
        [
            // `project` is GitLab's full reference ("group/project!12"): the row keeps the path and the number apart.
            IngestTable(GitLabMergeRequest.self, from: ingestResources.filter { $0.kind == "gitlab.merge_requests" }, id: "project") { row, item in
                let reference = item.string("project")
                row.project = String(reference.split(separator: "!").first ?? "")
                row.iid = item.int("iid") == 0 ? Int(reference.split(separator: "!").last ?? "") ?? 0 : item.int("iid")
                row.title = item.string("title")
                row.author = item.string("author")
                row.draft = item.bool("draft")
                row.updated = item.date("updated_at")
                row.pipeline = item.string("pipeline")
                row.url = item.string("url")
            },
        ]
    }

    /// Opens `gitlab.store` (made again, then rebuilt from the cache, when it can't be opened).
    func openDatabase(_ host: any ExtensionContext) {
        do {
            database = IngestDatabase(try host.database("mirror", of: self))
            try ingestor.syncTables()
        } catch {
            database = nil
        }
    }

    /// A table's rows as DashQL rows: the stored item with `synced_at` and `stale`.
    func tableRows<Row: IngestRow>(_ descriptor: FetchDescriptor<Row>) -> [JSONValue] {
        guard let database, let rows = try? database.context.fetch(descriptor) else { return [] }
        return rows.map { row in
            let freshness = Freshness(syncedAt: row.syncedAt, maxAge: Self.maxAge, refresh: nil, now: now())
            let item = (try? JSONValue.parse(Data(row.item.utf8))) ?? [:]
            return item.merging(["synced_at": freshness.json["synced_at"] ?? .null, "stale": .bool(freshness.stale)])
        }
    }

    var datasets: [QueryDataset] {
        [
            QueryDataset(name: "gitlab_merge_requests", aliases: ["merge_requests", "mrs"],
                         summary: "Open GitLab merge requests GitLab fetched (watched projects, or the instance-wide lists), from GitLab's own table.",
                         fields: [.init("project", "string", "Reference, group/project!number"), .init("iid", "number", "Number in the project"), .init("title"), .init("author"),
                                  .init("draft", "bool"), .init("updated_at", "date"), .init("pipeline", "string", "Head pipeline status"), .init("url"),
                                  .init("synced_at", "date", "When Dash fetched it"), .init("stale", "bool", "Older than the freshness window")]) { [weak self] _ in
                self?.tableRows(FetchDescriptor<GitLabMergeRequest>(sortBy: [SortDescriptor(\.updated, order: .reverse)])) ?? []
            },
        ]
    }
}
