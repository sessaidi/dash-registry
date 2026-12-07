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
/// feature's, read live). Docker
/// stores its answers itself (`DockerStore`), in Ingestor's shape: the tables mirror them and are
/// rebuilt from them when the file is made again.
extension DockerIntegration {
    /// For features that read the tables (`IngestDatabase.reading`); absent while they're only in memory.
    var databaseExport: JSONValue? {
        guard let databaseFolder, database != nil else { return nil }
        return ["name": .string(DockerSchema.name), "folder": .string(databaseFolder.path(percentEncoded: false)),
                "schema": .number(Double(DockerSchema.version))]
    }

    /// The stored kinds the tables come from, as Ingestor resources (only their kind and freshness matter here).
    private func tableSource(_ what: String) -> [IngestResource] {
        resources.filter { $0.what == what }.map { resource in
            IngestResource(kind: resource.kind, fetcher: resource.fetcherName, reader: resource.readerName, summary: resource.summary,
                           maxAge: resource.freshFor) { _ in .null }
        }
    }

    var ingestTables: [IngestTable] {
        [
            IngestTable(DockerContainerRow.self, from: tableSource("containers"), id: "id") { row, item in
                row.containerID = item.string("id")
                row.name = item.string("name")
                row.image = item.string("image")
                row.state = item.string("state")
                row.status = item.string("status")
            },
            IngestTable(DockerImageRow.self, from: tableSource("images"), id: "id") { row, item in
                row.imageID = item.string("id")
                row.tags = item.strings("tags")
                row.dangling = item.bool("dangling")
                row.size = item.string("size")
                row.created = item.date("created")
            },
        ]
    }

    /// The kinds that fill a table: a fetch of one of them updates the tables.
    static let tableKinds: Set<String> = ["docker.containers", "docker.images"]

    /// Reads Docker's stored answers into the tables (it doesn't fetch: `DockerStore` does).
    var tableIngestor: Ingestor {
        var ingestor = Ingestor(source: id, scope: storeScope, store: host?.synced, maxAge: .seconds(60), notStarted: "Docker isn't started.")
        ingestor.clock = { [weak self] in self?.now() ?? .now }
        ingestor.database = database
        ingestor.tables = ingestTables
        return ingestor
    }

    /// Opens `docker.store` (made again, then rebuilt from the stored answers, when it can't be opened).
    func openDatabase() {
        do {
            database = try IngestDatabase(name: DockerSchema.name, models: DockerSchema.models, folder: databaseFolder, inMemory: databaseFolder == nil)
            try tableIngestor.syncTables()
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
