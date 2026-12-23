import DashKit
import Foundation
import Ingestor
import SwiftData

/// Google Cloud's tables, in `gcp.store`, for the credentials in use.
enum GCPSchema {
    static let name = "gcp"
    /// Bump when a model changes: features built with another version read through the readers.
    static let version = 1
    static var models: [any PersistentModel.Type] { [GCPProject.self, GCPBuild.self, GCPErrorGroup.self, GCPRunService.self, GCPCluster.self] }
}

/// A project the credentials can see (`gcp.projects`).
@Model
final class GCPProject: IngestRow {
    #Index<GCPProject>([\.rowKey])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var projectID = ""
    var name = ""
    var state = ""

    init() {}
}

/// A Cloud Build build (`gcp.cloud_builds`), per project.
@Model
final class GCPBuild: IngestRow {
    #Index<GCPBuild>([\.rowKey], [\.project, \.status])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var project = ""
    var buildID = ""
    /// SUCCESS, FAILURE, WORKING, QUEUED, TIMEOUT, CANCELLED…
    var status = ""
    var repo = ""
    var branch = ""
    var commit = ""
    var started: Date?
    var finished: Date?
    var failure = ""
    var log = ""

    init() {}
}

/// An Error Reporting group (`gcp.error_groups`), per project.
@Model
final class GCPErrorGroup: IngestRow {
    #Index<GCPErrorGroup>([\.rowKey], [\.project])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var project = ""
    var groupID = ""
    var message = ""
    var service = ""
    var version = ""
    var count = 0
    var users = 0
    var firstSeen: Date?
    var lastSeen: Date?

    init() {}
}

/// A Cloud Run service (`gcp.cloud_run_services`), per project.
@Model
final class GCPRunService: IngestRow {
    #Index<GCPRunService>([\.rowKey], [\.project])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var project = ""
    var name = ""
    var uri = ""
    var revision = ""
    var image = ""
    /// The terminal condition's state: CONDITION_SUCCEEDED when it serves.
    var ready = ""
    var updated: Date?
    var updatedBy = ""

    init() {}
}

/// A GKE cluster (`gcp.gke_clusters`), per project.
@Model
final class GCPCluster: IngestRow {
    #Index<GCPCluster>([\.rowKey], [\.project])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var project = ""
    var name = ""
    var location = ""
    var status = ""
    var version = ""
    var nodes = 0
    var autopilot = false

    init() {}
}

/// Google Cloud's own database (`gcp.store`): typed tables of what its fetchers stored, which
/// features read directly and DashQL queries (`gcp_projects`, `gcp_run_services`, `gcp_clusters`;
/// `gcp_builds` and `gcp_errors` read every stored answer). The fetch cache stays the source of
/// truth: the tables mirror it and are rebuilt from it when the file is made again.
extension GCPIntegration {
    /// Its tables: a database Dash opens and hands over at start. Shared: features read it.
    var databases: [DatabaseSpec] {
        [.mirror(version: GCPSchema.version, models: GCPSchema.models, shared: true, summary: "Projects, builds, errors, Cloud Run services and clusters Dash fetched.")]
    }

    /// Where the tables are, for features built before DashKit 2.8 (`host.reading` since).
    var databaseExport: JSONValue? { database?.export(version: GCPSchema.version) }

    var ingestTables: [IngestTable] {
        let resources = ingestResources
        func filling(_ kind: String) -> [IngestResource] { resources.filter { $0.kind == kind } }
        return [
            IngestTable(GCPProject.self, from: filling("gcp.projects"), items: "projects", id: "projectId") { row, item in
                row.projectID = item.string("projectId")
                row.name = item.string("name")
                row.state = item.string("state")
            },
            IngestTable(GCPBuild.self, from: filling("gcp.cloud_builds"), stamp: ["project"], id: "id") { row, item in
                row.project = item.string("project")
                row.buildID = item.string("id")
                row.status = item.string("status")
                row.repo = item.string("repo")
                row.branch = item.string("branch")
                row.commit = item.string("commit")
                row.started = item.date("started")
                row.finished = item.date("finished")
                row.failure = item.string("failure")
                row.log = item.string("log")
            },
            IngestTable(GCPErrorGroup.self, from: filling("gcp.error_groups"), stamp: ["project"], id: "group") { row, item in
                row.project = item.string("project")
                row.groupID = item.string("group")
                row.message = item.string("message")
                row.service = item.string("service")
                row.version = item.string("version")
                // Error Reporting sends counts as strings ("12").
                row.count = item.int("count") == 0 ? Int(item.string("count")) ?? 0 : item.int("count")
                row.users = item.int("users") == 0 ? Int(item.string("users")) ?? 0 : item.int("users")
                row.firstSeen = item.date("first_seen")
                row.lastSeen = item.date("last_seen")
            },
            IngestTable(GCPRunService.self, from: filling("gcp.cloud_run_services"), stamp: ["project"], id: "name") { row, item in
                row.project = item.string("project")
                row.name = item.string("name")
                row.uri = item.string("uri")
                row.revision = item.string("revision")
                row.image = item.string("image")
                row.ready = item.string("ready")
                row.updated = item.date("updated")
                row.updatedBy = item.string("by")
            },
            IngestTable(GCPCluster.self, from: filling("gcp.gke_clusters"), stamp: ["project"], id: { "\($0.string("location"))/\($0.string("name"))" }) { row, item in
                row.project = item.string("project")
                row.name = item.string("name")
                row.location = item.string("location")
                row.status = item.string("status")
                row.version = item.string("version")
                row.nodes = item.int("nodes")
                row.autopilot = item.bool("autopilot")
            },
        ]
    }

    /// Opens `gcp.store` (made again, then rebuilt from the cache, when it can't be opened).
    func openDatabase(_ host: any ExtensionContext) {
        do {
            database = IngestDatabase(try host.database("mirror", of: self))
            if let any = resources.first { try ingestor(for: any).syncTables() }
        } catch {
            database = nil
        }
    }

    /// A table's rows for DashQL: the stored item with `synced_at` and `stale`.
    func tableRows<Row: IngestRow>(_ descriptor: FetchDescriptor<Row>, maxAge: Duration) -> [JSONValue] {
        guard let database, let rows = try? database.context.fetch(descriptor) else { return [] }
        return rows.map { row in
            let freshness = Freshness(syncedAt: row.syncedAt, maxAge: maxAge, refresh: nil, now: now())
            let item = (try? JSONValue.parse(Data(row.item.utf8))) ?? [:]
            return item.merging(["synced_at": freshness.json["synced_at"] ?? .null, "stale": .bool(freshness.stale)])
        }
    }

    var tableDatasets: [QueryDataset] {
        let fresh = [QueryDataset.Field("synced_at", .date, "When Dash fetched it"), QueryDataset.Field("stale", .bool, "Older than its freshness window")]
        return [
            QueryDataset(name: "gcp_projects", summary: "Google Cloud projects the credentials can see, from Google Cloud's own table.",
                         fields: [.init("projectId"), .init("name"), .init("state")] + fresh) { [weak self] _ in
                self?.tableRows(FetchDescriptor<GCPProject>(sortBy: [SortDescriptor(\.projectID)]), maxAge: .seconds(3600)) ?? []
            },
            QueryDataset(name: "gcp_run_services", aliases: ["cloud_run_services"], summary: "Cloud Run services Google Cloud fetched, per project, from its own table.",
                         fields: [.init("project"), .init("name"), .init("uri"), .init("revision"), .init("image"), .init("ready"), .init("updated", .date),
                                  .init("by", .string, "Who changed it last")] + fresh) { [weak self] _ in
                self?.tableRows(FetchDescriptor<GCPRunService>(sortBy: [SortDescriptor(\.project), SortDescriptor(\.name)]), maxAge: .seconds(5 * 60)) ?? []
            },
            QueryDataset(name: "gcp_clusters", aliases: ["gke_clusters"], summary: "GKE clusters Google Cloud fetched, per project, from its own table.",
                         fields: [.init("project"), .init("name"), .init("location"), .init("status"), .init("version"), .init("nodes", .number),
                                  .init("autopilot", .bool)] + fresh) { [weak self] _ in
                self?.tableRows(FetchDescriptor<GCPCluster>(sortBy: [SortDescriptor(\.project), SortDescriptor(\.name)]), maxAge: .seconds(15 * 60)) ?? []
            },
        ]
    }
}
