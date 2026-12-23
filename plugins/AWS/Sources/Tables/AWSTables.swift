import DashKit
import Foundation
import Ingestor
import SwiftData

/// AWS's tables, in `aws.store`, for the profile and region in use.
enum AWSSchema {
    static let name = "aws"
    /// Bump when a model changes: features built with another version read through the readers.
    static let version = 1
    static var models: [any PersistentModel.Type] { [AWSFunction.self, AWSCluster.self, AWSLogGroup.self] }
}

/// A Lambda function from `aws.lambda_functions`.
@Model
final class AWSFunction: IngestRow {
    #Index<AWSFunction>([\.rowKey])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var name = ""
    var runtime = ""
    var handler = ""
    var memory = 0
    var timeout = 0
    var codeSize = 0
    var lastModified: Date?

    init() {}
}

/// An EKS cluster from `aws.eks_clusters`.
@Model
final class AWSCluster: IngestRow {
    #Index<AWSCluster>([\.rowKey])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var name = ""
    var version = ""
    var status = ""
    var platform = ""
    var endpoint = ""
    var created: Date?

    init() {}
}

/// A CloudWatch Logs log group from `aws.log_groups`.
@Model
final class AWSLogGroup: IngestRow {
    #Index<AWSLogGroup>([\.rowKey])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var name = ""
    var storedBytes = 0
    /// 0: kept forever.
    var retentionDays = 0
    var created: Date?

    init() {}
}

/// AWS's own database (`aws.store`): typed tables of what its fetchers stored for the profile and
/// region in use, which features read directly and DashQL queries (`aws_lambda_functions`,
/// `aws_eks_clusters`, `aws_log_groups`). The fetch cache stays the source of truth: the tables
/// mirror it and are rebuilt from it when the file is made again.
extension AWSIntegration {
    /// Its tables: a database Dash opens and hands over at start. Shared: features read it.
    var databases: [DatabaseSpec] {
        [.mirror(version: AWSSchema.version, models: AWSSchema.models, shared: true, summary: "Lambda functions, ECS clusters and log groups Dash fetched.")]
    }

    /// Where the tables are, for features built before DashKit 2.8 (`host.reading` since).
    var databaseExport: JSONValue? { database?.export(version: AWSSchema.version) }

    var ingestTables: [IngestTable] {
        let resources = ingestResources
        func filling(_ kind: String) -> [IngestResource] { resources.filter { $0.kind == kind } }
        return [
            IngestTable(AWSFunction.self, from: filling("aws.lambda_functions"), id: "name") { row, item in
                row.name = item.string("name")
                row.runtime = item.string("runtime")
                row.handler = item.string("handler")
                row.memory = item.int("memory")
                row.timeout = item.int("timeout")
                row.codeSize = item.int("code_size")
                row.lastModified = item.date("last_modified")
            },
            IngestTable(AWSCluster.self, from: filling("aws.eks_clusters"), id: "name") { row, item in
                row.name = item.string("name")
                row.version = item.string("version")
                row.status = item.string("status")
                row.platform = item.string("platform")
                row.endpoint = item.string("endpoint")
                row.created = item.date("created")
            },
            IngestTable(AWSLogGroup.self, from: filling("aws.log_groups"), id: "name") { row, item in
                row.name = item.string("name")
                row.storedBytes = item.int("stored_bytes")
                row.retentionDays = item.int("retention_days")
                row.created = item.date("created")
            },
        ]
    }

    /// Opens `aws.store` (made again, then rebuilt from the cache, when it can't be opened).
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
            QueryDataset(name: "aws_lambda_functions", aliases: ["lambda_functions"], summary: "Lambda functions AWS fetched for the profile and region in use, from AWS's own table.",
                         fields: [.init("name"), .init("runtime"), .init("handler"), .init("memory", .number, "MB"), .init("timeout", .number, "Seconds"),
                                  .init("code_size", .number, "Bytes"), .init("last_modified", .date)] + fresh) { [weak self] _ in
                self?.tableRows(FetchDescriptor<AWSFunction>(sortBy: [SortDescriptor(\.name)]), maxAge: .seconds(15 * 60)) ?? []
            },
            QueryDataset(name: "aws_eks_clusters", aliases: ["eks_clusters"], summary: "EKS clusters AWS fetched for the profile and region in use, from AWS's own table.",
                         fields: [.init("name"), .init("version"), .init("status"), .init("platform"), .init("endpoint"), .init("created", .date)] + fresh) { [weak self] _ in
                self?.tableRows(FetchDescriptor<AWSCluster>(sortBy: [SortDescriptor(\.name)]), maxAge: .seconds(3600)) ?? []
            },
            QueryDataset(name: "aws_log_groups", aliases: ["log_groups"], summary: "CloudWatch Logs log groups AWS fetched for the profile and region in use, from AWS's own table.",
                         fields: [.init("name"), .init("stored_bytes", .number), .init("retention_days", .number, "Empty: kept forever"),
                                  .init("created", .date)] + fresh) { [weak self] _ in
                self?.tableRows(FetchDescriptor<AWSLogGroup>(sortBy: [SortDescriptor(\.name)]), maxAge: .seconds(15 * 60)) ?? []
            },
        ]
    }
}
