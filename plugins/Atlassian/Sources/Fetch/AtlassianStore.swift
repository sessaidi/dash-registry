import DashKit
import Foundation
import Ingestor

/// Fetch, then read, through Ingestor: fetchers store Jira's and Confluence's answers in Dash's
/// mirror (`host.synced`), sanitized and capped at 200 KB; the Dashii tools read them back with
/// their freshness. Records are per site, kind = the fetcher's name, keyed by the normalized
/// input's hash; the value keeps the input next to the data.
extension AtlassianIntegration {
    /// Search answers older than this are dropped when their kind is stored again.
    static let queryRetention: TimeInterval = 86_400
    static let service = "Atlassian"

    var maxAge: Duration { .seconds(cacheMinutes * 60) }

    /// Stores and reads the resources; issue keys in upper case.
    var ingestor: Ingestor {
        var ingestor = Ingestor(source: id, scope: cacheScope, store: mirror, maxAge: maxAge, notStarted: "Atlassian isn't started.")
        ingestor.clock = { [weak self] in self?.now() ?? .now }
        ingestor.retention = Self.queryRetention
        ingestor.transform = { field, value in field == "key" ? value.uppercased() : value }
        ingestor.validate = Self.validate
        ingestor.database = database
        ingestor.tables = ingestTables
        do { ingestor.client = try ingestClient } catch { ingestor.notConnected = error.localizedDescription }
        return ingestor
    }

    /// GETs to the site: tried again after passing failures; a 429 pauses the site's calls.
    var ingestClient: IngestClient {
        get throws {
            var client = IngestClient(connection: try requireConnection(), service: Self.service, scope: cacheScope, store: mirror, source: id)
            client.clock = { [weak self] in self?.now() ?? .now }
            return client
        }
    }

    var ingestResources: [IngestResource] {
        resources.map { resource in
            switch resource.source {
            case .route(let route):
                IngestResource(kind: resource.kind, fetcher: resource.fetcher, reader: resource.reader, summary: resource.summary,
                               properties: resource.properties, required: resource.required, queryShaped: resource.queryShaped, route: route)
            case .load(let load):
                IngestResource(kind: resource.kind, fetcher: resource.fetcher, reader: resource.reader, summary: resource.summary,
                               properties: resource.properties, required: resource.required, queryShaped: resource.queryShaped) { [weak self] input in
                    guard let self else { throw ToolError("Atlassian isn't started.") }
                    return try await load(self, input)
                }
            }
        }
    }

    var fetchers: [DataFetcher] {
        Ingestor.fetchers(ingestResources) { [weak self] in self?.ingestor } + [docsFetcher]
    }

    /// The readers Dashii and agents use.
    var readers: [DashiiTool] {
        Ingestor.readers(ingestResources) { [weak self] in self?.ingestor }
    }

    /// Refuses page ids, issue keys, issue ids and comment ids of the wrong shape (they go into
    /// paths and queries).
    nonisolated static func validate(_ input: JSONValue) throws {
        if let id = input["id"]?.string, !validPageID(id) { throw ToolError("Page id should be letters and digits, like 123456.") }
        if let key = input["key"]?.string, !validIssueKey(key) { throw ToolError("Issue key should look like KAN-1234.") }
        if let id = input["issue_id"]?.string, id.isEmpty || !id.allSatisfy(\.isNumber) { throw ToolError("Issue id should be digits, like 10042.") }
        if input["comment_ids"] != nil {
            let ids = commentIDs(input)
            guard !ids.isEmpty, ids.count <= 100, ids.allSatisfy({ $0.allSatisfy(\.isNumber) }) else {
                throw ToolError("Comment ids should be 1 to 100 ids of digits, like [\"10001\", \"10002\"].")
            }
        }
    }

    /// Why the schedule can't fetch now.
    var syncBlocked: String? {
        guard connection != nil else { return "Add your site, email and API token first." }
        if let until = IngestRateLimit.pausedUntil(service: Self.service, scope: cacheScope, now: now()) {
            return "Atlassian's rate limit is used up until \(until.formatted(date: .omitted, time: .shortened))."
        }
        return nil
    }

    /// Up to 1.7, one page or issue was stored as it was under its id, and the issues and pages
    /// of searches one by one as hits. Those records aren't read any more: they go, and what's
    /// needed is fetched again.
    func dropRetiredRecords() {
        guard let mirror else { return }
        for kind in ["jira.hit", "confluence.hit"] where !mirror.records(kind: kind, scope: cacheScope).isEmpty {
            mirror.replace(kind: kind, scope: cacheScope, with: [])
        }
        for resource in resources {
            let records = mirror.records(kind: resource.kind, scope: cacheScope)
            let kept = records.filter { $0.value["input"] != nil && $0.value["data"] != nil }
            if kept.count < records.count { mirror.replace(kind: resource.kind, scope: cacheScope, with: kept) }
        }
    }
}
