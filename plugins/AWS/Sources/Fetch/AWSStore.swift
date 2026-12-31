import DashKit
import Foundation
import Ingestor

/// Fetch, then read, through Ingestor: fetchers store AWS's answers in Dash's mirror
/// (`host.synced`), sanitized and capped at 200 KB; the Dashii tools read them back with their
/// freshness. Records are per profile and region, kind `aws.<what>`, keyed by the normalized
/// input's hash; the value keeps the input next to the data.
extension AWSIntegration {
    static let service = "AWS"

    /// One scope per profile and region: two accounts or regions never share records.
    var storeScope: String { "aws:" + profileName + "/" + region }

    /// Stores and reads the resources; a raw call's host and action are checked before anything is sent.
    var ingestor: Ingestor {
        var ingestor = Ingestor(source: id, scope: storeScope, store: host?.synced, maxAge: .seconds(5 * 60), notStarted: "AWS isn't started.")
        ingestor.clock = { [weak self] in self?.now() ?? .now }
        ingestor.validate = { input in if input["url"] != nil { _ = try Self.apiRequest(input) } }
        ingestor.database = database
        ingestor.tables = ingestTables
        return ingestor
    }

    /// Signed GETs on REST-JSON services: retried on passing failures, with the last answer's
    /// ETag, and paused for a minute after a 429. JSON-protocol calls are POSTs and go through `send`.
    var ingestClient: IngestClient {
        get throws {
            if profile != nil, let regionProblem { throw ToolError(regionProblem) }
            guard let connection else { throw ToolError("Choose an AWS profile in Settings › AWS.") }
            var client = IngestClient(connection: connection, service: Self.service, scope: storeScope, store: host?.synced, source: id)
            client.clock = { [weak self] in self?.now() ?? .now }
            return client
        }
    }

    var ingestResources: [IngestResource] {
        resources.map { resource in
            IngestResource(kind: resource.kind, fetcher: resource.fetcherName, reader: resource.readerName, summary: resource.summary,
                           properties: resource.properties, required: resource.required, queryShaped: resource.queryShaped,
                           maxAge: resource.freshFor) { [weak self] input in
                guard let self else { throw ToolError("AWS isn't started.") }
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
}
