import DashKit
import Foundation
import Ingestor

/// Fetch, then read, through Ingestor: fetchers store the engine's answers in Dash's mirror
/// (`host.synced`), sanitized and capped at 200 KB; the Dashii tools read them back with their
/// freshness. Records are per socket, kind `docker.<what>`, keyed by the normalized input's hash;
/// the value keeps the input next to the data.
extension DockerIntegration {
    /// One scope per socket: two engines never share records.
    var storeScope: String { "docker:" + (socketPath ?? "none") }

    /// GETs to the engine over its socket, tried again on passing failures. The engine sends no
    /// ETags, so nothing is kept for conditional requests.
    var ingestClient: IngestClient {
        get throws {
            var client = IngestClient(connection: try requireConnection(), service: "Docker", scope: storeScope, source: id)
            client.clock = { [weak self] in self?.now() ?? .now }
            return client
        }
    }

    /// Stores and reads the resources; container and image names are checked before anything is sent.
    var ingestor: Ingestor {
        var ingestor = Ingestor(source: id, scope: storeScope, store: host?.synced, maxAge: .seconds(60), notStarted: "Docker isn't started.")
        ingestor.clock = { [weak self] in self?.now() ?? .now }
        ingestor.validate = { input in
            for name in ["id", "container"] { if let reference = input[name]?.string { _ = try Self.containerPath(reference, "") } }
            if let image = input["image"]?.string { _ = try Self.objectPath("images", image) }
        }
        ingestor.database = database
        ingestor.tables = ingestTables
        return ingestor
    }

    var ingestResources: [IngestResource] {
        resources.map { resource in
            IngestResource(kind: resource.kind, fetcher: resource.fetcherName, reader: resource.readerName, summary: resource.summary,
                           properties: resource.properties, required: resource.required, queryShaped: resource.queryShaped,
                           maxAge: resource.freshFor) { [weak self] input in
                guard let self else { throw ToolError("Docker isn't started.") }
                return try await resource.load(self, input)
            }
        }
    }

    var fetchers: [DataFetcher] {
        Ingestor.fetchers(ingestResources) { [weak self] in self?.ingestor }
    }

    /// The readers Dashii and agents use.
    var readers: [DashiiTool] {
        Ingestor.readers(ingestResources) { [weak self] in self?.ingestor }
    }

    /// Events from every stored `docker.events` answer, stamped with `synced_at` and `stale`.
    /// Events found in several answers (overlapping windows) come once, the newest copy.
    func storedEventRows() -> [JSONValue] {
        guard let host, let resource = resources.first(where: { $0.what == "events" }) else { return [] }
        let rows = host.synced.rows(kind: resource.kind, scope: storeScope, maxAge: resource.freshFor) {
            ["fetcher": .string(resource.fetcherName), "input": $0.value["input"] ?? [:]]
        }
        var seen = Set<String>()
        return rows.sorted { ($0.freshness.syncedAt ?? .distantPast) > ($1.freshness.syncedAt ?? .distantPast) }.flatMap { value, freshness in
            let stamp: JSONValue = ["synced_at": freshness.json["synced_at"] ?? .null, "stale": .bool(freshness.stale)]
            return (value["data"]?.array ?? []).filter { seen.insert($0.jsonString()).inserted }.map { $0.merging(stamp) }
        }
    }
}
