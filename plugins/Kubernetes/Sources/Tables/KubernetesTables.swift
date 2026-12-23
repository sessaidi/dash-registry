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
/// `k8s_events` reads every stored answer, `pods` is the Pods feature's, read live). The fetch
/// cache stays the source of truth: the tables mirror it and are rebuilt from it when the file is
/// made again.
extension KubernetesIntegration {
    /// Its tables: a database Dash opens and hands over at start. Shared: features read it.
    var databases: [DatabaseSpec] {
        [.mirror(version: KubernetesSchema.version, models: KubernetesSchema.models, shared: true, summary: "Pods, events and namespaces Dash fetched.")]
    }

    /// Where the tables are, for features built before DashKit 2.8 (`host.reading` since).
    var databaseExport: JSONValue? { database?.export(version: KubernetesSchema.version) }

    var ingestTables: [IngestTable] {
        [
            IngestTable(KubernetesPodRow.self, from: ingestResources.filter { $0.kind == "k8s.pods" }, items: "pods", id: { "\($0.string("namespace"))/\($0.string("name"))" }) { row, item in
                row.namespace = item.string("namespace")
                row.name = item.string("name")
                row.phase = item.string("phase")
                row.status = item.string("status")
                row.ready = item.string("ready")
                row.restarts = item.int("restarts")
                row.node = item.string("node")
            },
            IngestTable(KubernetesEventRow.self, from: ingestResources.filter { $0.kind == "k8s.events" }, stamp: ["namespace"],
                        id: { [$0.string("object"), $0.string("reason"), $0.string("message")].joined(separator: "|") }) { row, item in
                row.namespace = item.string("namespace")
                row.object = item.string("object")
                row.type = item.string("type")
                row.reason = item.string("reason")
                row.message = item.string("message")
                row.count = max(item.int("count"), 1)
                row.lastSeen = item.date("lastSeen")
            },
            IngestTable(KubernetesNamespaceRow.self, from: ingestResources.filter { $0.kind == "k8s.namespaces" }, id: "name") { row, item in
                row.name = item.string("name")
                row.status = item.string("status")
            },
        ]
    }

    /// Opens `kubernetes.store` (made again, then rebuilt from the cache, when it can't be opened).
    func openDatabase(_ host: any ExtensionContext) {
        do {
            database = IngestDatabase(try host.database("mirror", of: self))
            try ingestor.syncTables()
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
