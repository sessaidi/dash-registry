import DashKit
import Foundation
import Ingestor
import SwiftData

/// Datadog's tables, in `datadog.store`.
enum DatadogSchema {
    static let name = "datadog"
    /// Bump when a model changes: features built with another version read through the readers.
    static let version = 1
    static var models: [any PersistentModel.Type] { [DatadogMonitorRow.self, DatadogIncident.self, DatadogSLO.self] }
}

/// A monitor as a `datadog.monitors` search last stored it, one row per monitor. A monitor that
/// left the search (it recovered) keeps its last copy until that answer expires: `syncedAt` says how old.
@Model
final class DatadogMonitorRow: IngestRow {
    #Index<DatadogMonitorRow>([\.rowKey], [\.status])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var monitorID = 0
    var name = ""
    /// OK, Alert, Warn, No Data…
    var status = ""
    var type = ""
    var tags: [String] = []
    var lastTriggered: Date?

    init() {}
}

/// An incident from `datadog.incidents`.
@Model
final class DatadogIncident: IngestRow {
    #Index<DatadogIncident>([\.rowKey], [\.state])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var incidentID = ""
    var number = 0
    var title = ""
    var severity = ""
    var state = ""
    var created: Date?
    var resolved: Date?

    init() {}
}

/// A service level objective from `datadog.slos`.
@Model
final class DatadogSLO: IngestRow {
    #Index<DatadogSLO>([\.rowKey])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var sloID = ""
    var name = ""
    var type = ""
    /// The first threshold's target (99.9) and timeframe (7d, 30d…).
    var target: Double?
    var timeframe = ""
    var tags: [String] = []

    init() {}
}

/// Datadog's own database (`datadog.store`): typed tables of what its fetchers stored, which
/// widgets and features read directly and DashQL queries (`datadog_monitors`, `datadog_incidents`,
/// `datadog_slos`). The fetch cache stays the source of truth: the tables mirror it and are
/// rebuilt from it when the file is made again.
extension DatadogIntegration {
    /// Its tables: a database Dash opens and hands over at start. Shared: features read it.
    var databases: [DatabaseSpec] {
        [.mirror(version: DatadogSchema.version, models: DatadogSchema.models, shared: true, summary: "Monitors, incidents and SLOs Dash fetched.")]
    }

    /// Where the tables are, for features built before DashKit 2.8 (`host.reading` since).
    var databaseExport: JSONValue? { database?.export(version: DatadogSchema.version) }

    var ingestTables: [IngestTable] {
        let resources = ingestResources
        func filling(_ kind: String) -> [IngestResource] { resources.filter { $0.kind == kind } }
        return [
            IngestTable(DatadogMonitorRow.self, from: filling("datadog.monitors"), id: "id") { row, item in
                row.monitorID = item.int("id")
                row.name = item.string("name")
                row.status = item.string("status")
                row.type = item.string("type")
                row.tags = item.strings("tags")
                row.lastTriggered = item.date("last_triggered")
            },
            // The search answer wraps each incident: {"data": {"id", "attributes": {…}}}.
            IngestTable(DatadogIncident.self, from: filling("datadog.incidents"), items: "data.attributes.incidents", id: "data.id|id") { row, item in
                let attributes = item["data"]?["attributes"] ?? item["attributes"] ?? item
                row.incidentID = item.string("data.id|id")
                row.number = attributes.int("public_id")
                row.title = attributes.string("title")
                row.severity = attributes.string("severity")
                row.state = attributes.string("state")
                row.created = attributes.date("created")
                row.resolved = attributes.date("resolved")
            },
            IngestTable(DatadogSLO.self, from: filling("datadog.slos"), items: "data", id: "id") { row, item in
                row.sloID = item.string("id")
                row.name = item.string("name")
                row.type = item.string("type")
                row.target = item["thresholds"]?[0]?["target"]?.double
                row.timeframe = item["thresholds"]?[0]?["timeframe"]?.string ?? ""
                row.tags = item.strings("tags")
            },
        ]
    }

    /// Opens `datadog.store` (made again, then rebuilt from the cache, when it can't be opened).
    func openDatabase(_ host: any ExtensionContext) {
        do {
            database = IngestDatabase(try host.database("mirror", of: self))
            try ingestor.syncTables()
        } catch {
            database = nil
        }
    }

    /// A table's rows for DashQL: the typed fields with `synced_at` and `stale`.
    func tableRows<Row: IngestRow>(_ descriptor: FetchDescriptor<Row>, maxAge: Duration, _ fields: (Row) -> JSONValue) -> [JSONValue] {
        guard let database, let rows = try? database.context.fetch(descriptor) else { return [] }
        return rows.map { row in
            let freshness = Freshness(syncedAt: row.syncedAt, maxAge: maxAge, refresh: nil, now: now())
            return fields(row).merging(["synced_at": freshness.json["synced_at"] ?? .null, "stale": .bool(freshness.stale)])
        }
    }

    var tableDatasets: [QueryDataset] {
        let fresh = [QueryDataset.Field("synced_at", .date, "When Dash fetched it"), QueryDataset.Field("stale", .bool, "Older than its freshness window")]
        let date = { (value: Date?) in value.map { JSONValue.string($0.ISO8601Format()) } ?? .null }
        return [
            QueryDataset(name: "datadog_monitors", summary: "Monitors Datadog fetched (any monitor search, the schedule's included), the newest copy of each, from Datadog's own table.",
                         fields: [.init("id", .number), .init("name"), .init("status"), .init("type"), .init("tags", .list), .init("last_triggered", .date)] + fresh) { [weak self] _ in
                self?.tableRows(FetchDescriptor<DatadogMonitorRow>(sortBy: [SortDescriptor(\.name)]), maxAge: .seconds(60)) { row in
                    ["id": .number(Double(row.monitorID)), "name": .string(row.name), "status": .string(row.status), "type": .string(row.type),
                     "tags": .array(row.tags.map(JSONValue.string)), "last_triggered": date(row.lastTriggered)]
                } ?? []
            },
            QueryDataset(name: "datadog_incidents", summary: "Incidents Datadog fetched, newest first, from Datadog's own table.",
                         fields: [.init("id"), .init("number", .number), .init("title"), .init("severity"), .init("state"), .init("created", .date), .init("resolved", .date)] + fresh) { [weak self] _ in
                self?.tableRows(FetchDescriptor<DatadogIncident>(sortBy: [SortDescriptor(\.created, order: .reverse)]), maxAge: .seconds(5 * 60)) { row in
                    ["id": .string(row.incidentID), "number": .number(Double(row.number)), "title": .string(row.title), "severity": .string(row.severity),
                     "state": .string(row.state), "created": date(row.created), "resolved": date(row.resolved)]
                } ?? []
            },
            QueryDataset(name: "datadog_slos", summary: "Service level objectives Datadog fetched, from Datadog's own table.",
                         fields: [.init("id"), .init("name"), .init("type"), .init("target", .number), .init("timeframe"), .init("tags", .list)] + fresh) { [weak self] _ in
                self?.tableRows(FetchDescriptor<DatadogSLO>(sortBy: [SortDescriptor(\.name)]), maxAge: .seconds(15 * 60)) { row in
                    ["id": .string(row.sloID), "name": .string(row.name), "type": .string(row.type), "target": row.target.map(JSONValue.number) ?? .null,
                     "timeframe": .string(row.timeframe), "tags": .array(row.tags.map(JSONValue.string))]
                } ?? []
            },
        ]
    }
}
