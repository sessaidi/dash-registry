import DashKit
import Foundation
import Ingestor

/// Fetch, then read, through Ingestor: fetchers store Datadog's answers in Dash's mirror
/// (`host.synced`), sanitized and capped at 200 KB; the Dashii tools read them back with their
/// freshness. Records are per site, kind `datadog.<what>`, keyed by the normalized input's hash;
/// the value keeps the input next to the data.
extension DatadogIntegration {
    static let service = "Datadog"

    var storeScope: String { "datadog:" + site }

    /// Stores and reads the resources; a raw path is checked before anything is sent.
    var ingestor: Ingestor {
        var ingestor = Ingestor(source: id, scope: storeScope, store: host?.synced, maxAge: .seconds(5 * 60), notStarted: "Datadog isn't started.")
        ingestor.clock = { [weak self] in self?.now() ?? .now }
        ingestor.validate = { input in if input["path"] != nil { _ = try Self.apiPath(input) } }
        do { ingestor.client = try ingestClient } catch { ingestor.notConnected = error.localizedDescription }
        ingestor.database = database
        ingestor.tables = ingestTables
        return ingestor
    }

    /// GETs on the site's API: retried on passing failures, with the last answer's ETag, and
    /// paused for a minute after a 429.
    var ingestClient: IngestClient {
        get throws {
            var client = IngestClient(connection: try requireConnection(), service: Self.service, scope: storeScope, store: host?.synced, source: id)
            client.clock = { [weak self] in self?.now() ?? .now }
            return client
        }
    }

    var ingestResources: [IngestResource] {
        resources.map { resource in
            if let route = resource.route {
                return IngestResource(kind: resource.kind, fetcher: resource.fetcherName, reader: resource.readerName, summary: resource.summary,
                                      properties: resource.properties, required: resource.required, queryShaped: resource.queryShaped,
                                      maxAge: resource.freshFor, route: route)
            }
            return IngestResource(kind: resource.kind, fetcher: resource.fetcherName, reader: resource.readerName, summary: resource.summary,
                                  properties: resource.properties, required: resource.required, queryShaped: resource.queryShaped,
                                  maxAge: resource.freshFor) { [weak self] input in
                guard let self else { throw ToolError("Datadog isn't started.") }
                return try await resource.load(self, input)
            }
        }
    }

    var fetchers: [DataFetcher] {
        Ingestor.fetchers(ingestResources) { [weak self] in self?.ingestor }
    }

    /// The readers Dashii and agents use: same names and inputs as the old live tools.
    var readers: [DashiiTool] {
        Ingestor.readers(ingestResources) { [weak self] in self?.ingestor }
    }

    /// The monitors not OK, as the schedule last fetched them (`datadog.monitors` with no input);
    /// nil when there are none stored or they can't be read, which isn't the same as none alerting.
    func storedMonitors() -> (monitors: [DatadogMonitor], syncedAt: Date?)? {
        guard let resource = ingestResources.first(where: { $0.fetcher == "datadog.monitors" }),
              let stored = try? ingestor.stored(resource, [:]),
              // A list over the size limit is kept as its first items.
              let monitors = stored.data.array ?? stored.data["items"]?.array else { return nil }
        return (monitors.compactMap(DatadogMonitor.init(json:)), stored.freshness.syncedAt)
    }
}
