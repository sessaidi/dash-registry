import DashKit
import Foundation
import Ingestor
import SwiftData

/// Docker's tables, in `docker.store`, for the socket in use.
enum DockerSchema {
    static let name = "docker"
    /// Bump when a model changes: features built with another version read through the readers.
    static let version = 1
    static var models: [any PersistentModel.Type] { [DockerContainerRow.self, DockerImageRow.self] }
}

/// A container as `docker.containers` last stored it.
@Model
final class DockerContainerRow: IngestRow {
    #Index<DockerContainerRow>([\.rowKey], [\.state])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var containerID = ""
    var name = ""
    var image = ""
    /// running, exited, paused, restarting, created, dead.
    var state = ""
    /// "Up 2 hours (healthy)", "Exited (137) 3 minutes ago".
    var status = ""

    init() {}
}

/// A local image from `docker.images`.
@Model
final class DockerImageRow: IngestRow {
    #Index<DockerImageRow>([\.rowKey])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var imageID = ""
    var tags: [String] = []
    var dangling = false
    /// As Docker shows it: "512.0MiB".
    var size = ""
    var created: Date?

    init() {}
}

/// Docker's own database (`docker.store`): typed tables of what its fetchers stored, which
/// widgets read directly and DashQL queries (`docker_images`; `containers` is the Containers
/// feature's, read live). The fetch cache stays the source of truth: the tables mirror it and are
/// rebuilt from it when the file is made again.
extension DockerIntegration {
    /// Its tables: a database Dash opens and hands over at start. Shared: features read it.
    var databases: [DatabaseSpec] {
        [.mirror(version: DockerSchema.version, models: DockerSchema.models, shared: true, summary: "Containers and images Dash fetched.")]
    }

    /// Where the tables are, for features built before DashKit 2.8 (`host.reading` since).
    var databaseExport: JSONValue? { database?.export(version: DockerSchema.version) }

    var ingestTables: [IngestTable] {
        [
            IngestTable(DockerContainerRow.self, from: ingestResources.filter { $0.kind == "docker.containers" }, id: "id") { row, item in
                row.containerID = item.string("id")
                row.name = item.string("name")
                row.image = item.string("image")
                row.state = item.string("state")
                row.status = item.string("status")
            },
            IngestTable(DockerImageRow.self, from: ingestResources.filter { $0.kind == "docker.images" }, id: "id") { row, item in
                row.imageID = item.string("id")
                row.tags = item.strings("tags")
                row.dangling = item.bool("dangling")
                row.size = item.string("size")
                row.created = item.date("created")
            },
        ]
    }

    /// Opens `docker.store` (made again, then rebuilt from the cache, when it can't be opened).
    func openDatabase(_ host: any ExtensionContext) {
        do {
            database = IngestDatabase(try host.database("mirror", of: self))
            try ingestor.syncTables()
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
            QueryDataset(name: "docker_images", summary: "Local Docker images Docker fetched (docker.images), from Docker's own table.",
                         fields: [.init("id"), .init("tags", .list), .init("dangling", .bool), .init("size"), .init("created", .date)] + fresh) { [weak self] _ in
                self?.tableRows(FetchDescriptor<DockerImageRow>(sortBy: [SortDescriptor(\.created, order: .reverse)]), maxAge: .seconds(5 * 60)) ?? []
            },
        ]
    }
}
