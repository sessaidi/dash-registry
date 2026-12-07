import CryptoKit
import DashKit
import Foundation
import Ingestor

/// Fetch, then read, through Ingestor: fetchers store Google Cloud's answers in Dash's mirror
/// (`host.synced`), sanitized and capped at 200 KB; the Dashii tools read them back with their
/// freshness. Records are per credentials, kind `gcp.<what>`, keyed by the normalized input's
/// hash; the value keeps the input next to the data.
extension GCPIntegration {
    static let service = "Google Cloud"

    /// One scope per credentials file, so two Google identities never share records (the path
    /// itself isn't stored).
    var storeScope: String {
        let digest = SHA256.hash(data: Data(credentialsFile.path.utf8))
        return "gcp:" + digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// GETs on *.googleapis.com with a fresh token: retried on passing failures, with the last
    /// answer's ETag, and paused for a minute after a 429.
    var ingestClient: IngestClient {
        get throws {
            var client = IngestClient(connection: try requireConnection(), service: Self.service, scope: storeScope, store: host?.synced, source: id)
            client.clock = { [weak self] in self?.now() ?? .now }
            return client
        }
    }

    /// Stores and reads `resource`; the inputs that go into its URL are checked before anything is sent.
    func ingestor(for resource: GCPResource) -> Ingestor {
        var ingestor = Ingestor(source: id, scope: storeScope, store: host?.synced, maxAge: resource.freshFor, notStarted: "Google Cloud isn't started.")
        ingestor.clock = { [weak self] in self?.now() ?? .now }
        let segments = resource.segments
        let isAPI = resource.what == "api"
        ingestor.validate = { input in
            for name in segments {
                if let value = input[name]?.string { try Self.checkSegment(name, value) }
            }
            if isAPI { _ = try Self.apiURL(input) }
        }
        do { ingestor.client = try ingestClient } catch { ingestor.notConnected = error.localizedDescription }
        ingestor.database = database
        ingestor.tables = ingestTables
        return ingestor
    }

    func ingestResource(_ resource: GCPResource) -> IngestResource {
        if let route = resource.route {
            return IngestResource(kind: resource.kind, fetcher: resource.fetcherName, reader: resource.readerName, summary: resource.summary,
                                  properties: resource.properties, required: resource.required, queryShaped: resource.queryShaped,
                                  maxAge: resource.freshFor, route: route)
        }
        return IngestResource(kind: resource.kind, fetcher: resource.fetcherName, reader: resource.readerName, summary: resource.summary,
                              properties: resource.properties, required: resource.required, queryShaped: resource.queryShaped,
                              maxAge: resource.freshFor) { [weak self] input in
            guard let self else { throw ToolError("Google Cloud isn't started.") }
            return try await resource.load(self, input)
        }
    }

    var ingestResources: [IngestResource] { resources.map(ingestResource) }

    var fetchers: [DataFetcher] {
        resources.flatMap { resource in
            Ingestor.fetchers([ingestResource(resource)]) { [weak self] in self?.ingestor(for: resource) }
        }
    }

    /// The readers Dashii and agents use: same names and inputs as the old live tools.
    var readers: [DashiiTool] {
        resources.flatMap { resource in
            Ingestor.readers([ingestResource(resource)]) { [weak self] in self?.ingestor(for: resource) }
        }
    }
}
