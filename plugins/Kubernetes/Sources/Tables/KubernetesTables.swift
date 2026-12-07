import DashKit
import Foundation
import Ingestor
import SwiftData

/// Kubernetes' tables, in `kubernetes.store`, for the context in use.
enum KubernetesSchema {
    static let name = "kubernetes"
    /// Bump when a model changes: features built with another version read through the readers.
    static let version = 1
    static var models: [any PersistentModel.Type] { [KubernetesPodRow.self, KubernetesEventRow.self, KubernetesNamespaceRow.self] }
}

/// A pod as `k8s.pods` last stored it.
@Model
final class KubernetesPodRow: IngestRow {
    #Index<KubernetesPodRow>([\.rowKey], [\.namespace])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var namespace = ""
    var name = ""
    var phase = ""
    /// kubectl's status: Running, CrashLoopBackOff, ImagePullBackOff, Completed…
    var status = ""
    /// "2/3".
    var ready = ""
    var restarts = 0
    var node = ""

    init() {}
}

/// An event from `k8s.events` (warnings by default).
@Model
final class KubernetesEventRow: IngestRow {
    #Index<KubernetesEventRow>([\.rowKey], [\.namespace])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var namespace = ""
    /// "Pod/web-1".
    var object = ""
    var type = ""
    var reason = ""
    var message = ""
    var count = 0
    var lastSeen: Date?

    init() {}
}

/// A namespace from `k8s.namespaces`.
@Model
final class KubernetesNamespaceRow: IngestRow {
    #Index<KubernetesNamespaceRow>([\.rowKey])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var name = ""
    var status = ""

    init() {}
}

/// Kubernetes' own database (`kubernetes.store`): typed tables of what its fetchers stored on the
/// context in use, which widgets read directly and DashQL queries (`k8s_pods`, `k8s_namespaces`;
/// `k8s_events` reads every stored answer, `pods` is the Pods feature's, read live). Kubernetes
/// stores its answers itself (`KubernetesStore`), in Ingestor's shape: the tables mirror them and
/// are rebuilt from them when the file is made again.
extension KubernetesIntegration {
    /// For features that read the tables (`IngestDatabase.reading`); absent while they're only in memory.
    var databaseExport: JSONValue? {
        guard let databaseFolder, database != nil else { return nil }
        return ["name": .string(KubernetesSchema.name), "folder": .string(databaseFolder.path(percentEncoded: false)),
                "schema": .number(Double(KubernetesSchema.version))]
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
            IngestTable(KubernetesPodRow.self, from: tableSource("pods"), items: "pods", id: { "\($0.string("namespace"))/\($0.string("name"))" }) { row, item in
                row.namespace = item.string("namespace")
                row.name = item.string("name")
                row.phase = item.string("phase")
                row.status = item.string("status")
                row.ready = item.string("ready")
                row.restarts = item.int("restarts")
                row.node = item.string("node")
            },
            IngestTable(KubernetesEventRow.self, from: tableSource("events"), stamp: ["namespace"],
                        id: { [$0.string("object"), $0.string("reason"), $0.string("message")].joined(separator: "|") }) { row, item in
                row.namespace = item.string("namespace")
                row.object = item.string("object")
                row.type = item.string("type")
                row.reason = item.string("reason")
                row.message = item.string("message")
                row.count = max(item.int("count"), 1)
                row.lastSeen = item.date("lastSeen")
            },
            IngestTable(KubernetesNamespaceRow.self, from: tableSource("namespaces"), id: "name") { row, item in
                row.name = item.string("name")
                row.status = item.string("status")
            },
        ]
    }

    /// The kinds that fill a table: a fetch of one of them updates the tables.
    static let tableKinds: Set<String> = ["k8s.pods", "k8s.events", "k8s.namespaces"]

    /// Reads Kubernetes' stored answers into the tables (it doesn't fetch: `KubernetesStore` does).
    var tableIngestor: Ingestor {
        var ingestor = Ingestor(source: id, scope: storeScope, store: host?.synced, maxAge: .seconds(60), notStarted: "Kubernetes isn't started.")
        ingestor.clock = { [weak self] in self?.now() ?? .now }
        ingestor.database = database
        ingestor.tables = ingestTables
        return ingestor
    }

    /// Opens `kubernetes.store` (made again, then rebuilt from the stored answers, when it can't be opened).
    func openDatabase() {
        do {
            database = try IngestDatabase(name: KubernetesSchema.name, models: KubernetesSchema.models, folder: databaseFolder, inMemory: databaseFolder == nil)
            try tableIngestor.syncTables()
        } catch {
            database = nil
        }
    }

    /// A table's rows for DashQL: the stored item with `context`, `synced_at` and `stale`.
    func tableRows<Row: IngestRow>(_ descriptor: FetchDescriptor<Row>, maxAge: Duration) -> [JSONValue] {
        guard let database, let rows = try? database.context.fetch(descriptor) else { return [] }
        return rows.map { row in
            let freshness = Freshness(syncedAt: row.syncedAt, maxAge: maxAge, refresh: nil, now: now())
            let item = (try? JSONValue.parse(Data(row.item.utf8))) ?? [:]
            return item.merging(["context": activeContext.map(JSONValue.string) ?? .null, "synced_at": freshness.json["synced_at"] ?? .null,
                                 "stale": .bool(freshness.stale)])
        }
    }

    var tableDatasets: [QueryDataset] {
        let fresh = [QueryDataset.Field("context", .string, "Kubeconfig context"), QueryDataset.Field("synced_at", .date, "When Dash fetched it"),
                     QueryDataset.Field("stale", .bool, "Older than its freshness window")]
        return [
            QueryDataset(name: "k8s_pods", summary: "Pods Kubernetes fetched on the current context (k8s.pods, the schedule's included), from its own table.",
                         fields: [.init("namespace"), .init("name"), .init("phase"), .init("status"), .init("ready"), .init("restarts", .number),
                                  .init("node")] + fresh) { [weak self] _ in
                self?.tableRows(FetchDescriptor<KubernetesPodRow>(sortBy: [SortDescriptor(\.namespace), SortDescriptor(\.name)]), maxAge: .seconds(60)) ?? []
            },
            QueryDataset(name: "k8s_namespaces", summary: "Namespaces on the current context, from Kubernetes' own table.",
                         fields: [.init("name"), .init("status")] + fresh) { [weak self] _ in
                self?.tableRows(FetchDescriptor<KubernetesNamespaceRow>(sortBy: [SortDescriptor(\.name)]), maxAge: .seconds(3600)) ?? []
            },
        ]
    }
}
