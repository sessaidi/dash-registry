import DashKit
import Foundation
import Ingestor

/// Fetch, then read, through Ingestor: fetchers store the cluster's answers in Dash's mirror
/// (`host.synced`), sanitized and capped at 200 KB; the Dashii tools read them back with their
/// freshness. Records are per kubeconfig context, kind `k8s.<what>`, keyed by the normalized
/// input's hash; the value keeps the input next to the data. The input is checked here first
/// (`checkedInput` fills in the namespace from Settings), then handed to the ingestor.
extension KubernetesIntegration {
    /// One scope per context, so clusters never share records.
    var storeScope: String { "k8s:" + (activeContext ?? "") }

    /// GETs on the current context, tried again on passing failures and paused after a 429.
    var ingestClient: IngestClient {
        get throws {
            var client = IngestClient(connection: try requireConnection(), service: "Kubernetes", scope: storeScope, source: id)
            client.clock = { [weak self] in self?.now() ?? .now }
            return client
        }
    }

    /// Stores and reads the resources, and keeps the tables.
    var ingestor: Ingestor {
        var ingestor = Ingestor(source: id, scope: storeScope, store: host?.synced, maxAge: .seconds(60), notStarted: "Kubernetes isn't started.")
        ingestor.clock = { [weak self] in self?.now() ?? .now }
        ingestor.database = database
        ingestor.tables = ingestTables
        return ingestor
    }

    func ingestResource(_ resource: KubernetesResource) -> IngestResource {
        IngestResource(kind: resource.kind, fetcher: resource.fetcherName, reader: resource.readerName, summary: resource.summary,
                       properties: resource.properties, required: resource.required, queryShaped: resource.queryShaped,
                       maxAge: resource.freshFor) { [weak self] input in
            guard let self else { throw ToolError("Kubernetes isn't started.") }
            return try await resource.load(self, input)
        }
    }

    var ingestResources: [IngestResource] { resources.map(ingestResource) }

    var fetchers: [DataFetcher] {
        resources.map { resource in
            DataFetcher(name: resource.fetcherName, summary: resource.summary + " Read it with \(resource.readerName).",
                        properties: resource.properties, required: resource.required) { [weak self] input in
                guard let self else { return nil }
                return try await ingestor.fetch(ingestResource(resource), try checkedInput(resource, input)).json
            }
        }
    }

    /// The readers Dashii and agents use: same names and inputs as the old live tools.
    var readers: [DashiiTool] {
        resources.map { resource in
            DashiiTool(name: resource.readerName,
                       description: resource.summary + " Reads what Dash fetched (data_fetch \(resource.fetcherName)), with synced_at and stale.",
                       properties: resource.properties, required: resource.required) { [weak self] input in
                guard let self else { return nil }
                return try ingestor.read(ingestResource(resource), try checkedInput(resource, input))
            }
        }
    }

    /// The input as stored and hashed: only the schema's properties, strings trimmed, empty
    /// values dropped.
    nonisolated static func normalized(_ input: JSONValue, properties: [String: JSONValue]) -> JSONValue {
        var result: [String: JSONValue] = [:]
        for (name, value) in input.object ?? [:] where properties[name] != nil {
            switch value {
            case .null: continue
            case .string(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result[name] = .string(trimmed) }
            default: result[name] = value
            }
        }
        return .object(result)
    }

    /// The input, normalized and checked: required fields, the namespace filled in from Settings
    /// (so the key names the namespace actually read), the kind's canonical name, names that stay
    /// in their path segment, and read-only raw paths.
    func checkedInput(_ resource: KubernetesResource, _ raw: JSONValue) throws -> JSONValue {
        guard case .object(var input) = Self.normalized(raw, properties: resource.properties) else { return [:] }
        let missing = resource.required.filter { input[$0] == nil }
        if !missing.isEmpty { throw ToolError("Give \(missing.joined(separator: " and ")).") }
        if resource.properties["namespace"] != nil {
            let space = input["namespace"]?.string ?? namespace
            guard Self.isAll(space) || Self.validNamespace(space) else { throw ToolError("\"\(space)\" is not a valid namespace name.") }
            input["namespace"] = .string(Self.isAll(space) ? "all" : space)
        }
        if let kind = input["kind"]?.string { input["kind"] = .string(try Self.resolveKind(kind).name) }
        for field in ["name", "pod", "container"] {
            if let value = input[field]?.string, !Self.validName(value) { throw ToolError("\"\(value)\" is not a valid \(field) name.") }
        }
        if let path = input["path"]?.string { try Self.checkReadOnly(path) }
        return .object(input)
    }
}
