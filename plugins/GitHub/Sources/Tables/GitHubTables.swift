import DashKit
import Foundation
import Ingestor
import SwiftData

extension GitHubIntegration {
    /// Its tables: a database Dash opens and hands over at start. Shared: features read it.
    var databases: [DatabaseSpec] {
        [.mirror(version: GitHubSchema.version, models: GitHubSchema.models, shared: true, summary: "Pull requests and workflow runs Dash fetched.")]
    }

    /// Where the tables are, for features built before DashKit 2.8 (`host.reading` since).
    var databaseExport: JSONValue? { database?.export(version: GitHubSchema.version) }

    /// The tables, the resources that fill them, and how a stored item fills a row.
    var ingestTables: [IngestTable] {
        let resources = ingestResources
        func filling(_ whats: [String]) -> [IngestResource] { resources.filter { whats.contains(String($0.kind.dropFirst("github.".count))) } }
        return [
            IngestTable(GitHubPull.self, from: filling(["pulls", "pull"]), stamp: ["repo"], id: "number") { row, item in
                row.repo = item.string("repo")
                row.number = item.int("number")
                row.title = item.string("title")
                row.author = item.string("author")
                row.state = item.string("state")
                row.draft = item.bool("draft")
                row.merged = item.bool("merged")
                row.head = item.string("head")
                row.base = item.string("base")
                row.updated = item.date("updated")
                row.url = item.string("url")
                row.labels = item.strings("labels")
            },
            IngestTable(GitHubRun.self, from: filling(["workflow_runs"]), stamp: ["repo"], id: "id") { row, item in
                row.repo = item.string("repo")
                row.runID = item.int("id")
                row.workflow = item.string("workflow")
                row.branch = item.string("branch")
                row.sha = item.string("sha")
                row.event = item.string("event")
                row.status = item.string("status")
                row.conclusion = item.string("conclusion")
                row.started = item.date("started")
                row.url = item.string("url")
            },
        ]
    }

    /// Takes the database Dash opened (made again, empty, when it couldn't be) and fills it from the cache.
    func openDatabase(_ host: any ExtensionContext) {
        do {
            database = IngestDatabase(try host.database("mirror", of: self))
            try ingestor.syncTables()
        } catch {
            database = nil
        }
    }

    /// A table's rows as DashQL rows: the stored item with `synced_at` and `stale`.
    func tableRows<Row: IngestRow>(_ descriptor: FetchDescriptor<Row>) -> [JSONValue]? {
        guard let database, let rows = try? database.context.fetch(descriptor) else { return nil }
        return rows.map { row in
            let freshness = Freshness(syncedAt: row.syncedAt, maxAge: maxAge, refresh: nil, now: now())
            let item = (try? JSONValue.parse(Data(row.item.utf8))) ?? [:]
            return item.merging(["synced_at": freshness.json["synced_at"] ?? .null, "stale": .bool(freshness.stale)])
        }
    }
}
