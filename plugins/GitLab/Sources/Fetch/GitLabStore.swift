import DashKit
import Foundation
import Ingestor

/// Something Dash can fetch from GitLab and read back: the fetcher `gitlab.<what>` calls the API
/// and stores the answer; the reader (same input) returns it with its freshness, or says to fetch
/// first.
struct GitLabResource {
    let what: String
    /// What it is, for Dashii (the fetcher's summary and the reader's description).
    let summary: String
    let properties: [String: JSONValue]
    var required: [String] = []
    /// Answers to a query (raw calls): kept a day, then dropped.
    var queryShaped = false
    /// The reader's name when it isn't `gitlab_<what>`.
    var reader: String?
    /// Calls GitLab (through `ingestClient`) and returns the answer that gets stored.
    let load: @MainActor (GitLabIntegration, JSONValue) async throws -> JSONValue

    var fetcherName: String { "gitlab." + what }
    var readerName: String { reader ?? "gitlab_" + what }
    var kind: String { "gitlab." + what }
}

/// Fetch, then read, through Ingestor: fetchers store GitLab's answers in Dash's mirror
/// (`host.synced`), sanitized and capped at 200 KB; the Dashii tools read them back with their
/// freshness. Records are per instance, kind `gitlab.<what>`, keyed by the normalized input's
/// hash; the value keeps the input next to the data. Tags and ranges keep the release mirror's
/// shape (GitLabReleaseSync).
extension GitLabIntegration {
    static let service = "GitLab"
    /// Fetched answers older than this are stale.
    static let maxAge: Duration = .seconds(5 * 60)

    /// One scope per instance: gitlab.com and a self-managed instance never share records.
    var storeScope: String { "gitlab:" + (URL(string: instanceURL)?.host() ?? instanceURL) }

    /// Stores and reads the resources; project paths and raw paths are checked before anything is sent.
    var ingestor: Ingestor {
        var ingestor = Ingestor(source: id, scope: storeScope, store: host?.synced, maxAge: Self.maxAge, notStarted: "GitLab isn't started.")
        ingestor.clock = { [weak self] in self?.now() ?? .now }
        ingestor.validate = { input in
            if let project = input["project"]?.string { _ = try Self.projectPath(project) }
            if let path = input["path"]?.string { _ = try Self.validatedPath(path) }
        }
        do { ingestor.client = try ingestClient } catch { ingestor.notConnected = error.localizedDescription }
        ingestor.database = database
        ingestor.tables = ingestTables
        return ingestor
    }

    /// GETs under /api/v4: retried once on a dropped connection, with the last answer's ETag, and
    /// paused for a minute after a 429.
    var ingestClient: IngestClient {
        get throws {
            guard let connection else { throw ToolError("Connect GitLab in Settings › GitLab.") }
            var client = IngestClient(connection: connection, service: Self.service, scope: storeScope, store: host?.synced, source: id)
            client.clock = { [weak self] in self?.now() ?? .now }
            return client
        }
    }

    var resources: [GitLabResource] {
        [
            GitLabResource(what: "merge_requests",
                           summary: "Open merge requests on a GitLab project (default: every watched project), or across the instance for the user with scope assigned_to_me / created_by_me.",
                           properties: [
                               "project": JSONSchema.string("Project path, e.g. group/service."),
                               "scope": JSONSchema.string("For instance-wide lists.", enum: ["assigned_to_me", "created_by_me", "all"]),
                           ]) { gitlab, input in
                try await gitlab.mergeRequests(project: input["project"]?.string, scope: input["scope"]?.string)
            },
            GitLabResource(what: "api",
                           summary: "Any GitLab REST v4 endpoint, read as the user (GET only), when no other GitLab fetcher fits, e.g. /projects/group%2Fservice/pipelines?per_page=5.",
                           properties: ["path": JSONSchema.string("Path and query after /api/v4, starting with /.")],
                           required: ["path"], queryShaped: true, reader: "gitlab_api_read") { gitlab, input in
                try await gitlab.ingestClient.json(try Self.validatedPath(input["path"]?.string ?? ""))
            },
        ]
    }

    /// What Dash keeps of a merge request.
    nonisolated static var mergeRequestMapper: IngestMapper {
        IngestMapper(["project": "references.full", "iid": "iid", "title": "title", "author": "author.username", "draft": "draft",
                      "updated_at": "updated_at", "url": "web_url", "pipeline": "head_pipeline.status"])
    }

    func mergeRequests(project: String?, scope: String?) async throws -> JSONValue {
        let client = try ingestClient
        let query: KeyValuePairs<String, IngestParam> = ["state": "opened", "scope": .input("scope"), "per_page": "50"]
        if scope != nil, project == nil {
            return try await client.fetch(IngestRoute("/merge_requests", query: query, map: Self.mergeRequestMapper), input: ["scope": .string(scope ?? "")])
        }
        var items: [JSONValue] = []
        for project in project.map({ [$0] }) ?? projects {
            let route = IngestRoute("/projects/\(Self.projectID(project))/merge_requests", query: ["state": "opened", "per_page": "50"], map: Self.mergeRequestMapper)
            items += try await client.fetch(route, input: [:]).array ?? []
        }
        return .array(items)
    }

    /// A path for `gitlab.api`: relative to /api/v4, starting with one "/", with no scheme, host,
    /// "." or ".." segment or whitespace, and not one that returns CI variables or tokens.
    nonisolated static func validatedPath(_ raw: String) throws -> String {
        let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/") else { throw ToolError("path must start with /") }
        let route = path.split(separator: "?", maxSplits: 1).first ?? ""
        guard !route.hasPrefix("//"), !route.contains("://") else { throw ToolError("path must be relative to /api/v4, not a full URL") }
        guard !path.contains(where: \.isWhitespace) else { throw ToolError("path must not contain spaces; percent-encode them") }
        _ = try RequestTarget(path)
        guard !returnsSecrets(String(route)) else { throw ToolError("CI variables, tokens and state files are secret: Dash never reads or stores them.") }
        return path
    }

    /// CI variables, tokens, Terraform state and secure files, and a pipeline schedule (its answer
    /// holds its variables). Not judged inside a repository: its files, branches and tags can have
    /// any name.
    nonisolated static func returnsSecrets(_ route: String) -> Bool {
        let own = route.split(separator: "/").map { ($0.removingPercentEncoding ?? String($0)).lowercased() }
        if own.count > 2, ["projects", "groups"].contains(own[0]), own[2] == "repository" { return false }
        // "variables.json" is "variables" too, and a proxy may undo the escapes first.
        let decoded = (try? RequestTarget(route).segments) ?? []
        let parts = decoded.map { String($0.lowercased().prefix { $0 != "." && $0 != ";" }) }
        let secret: Set<String> = ["variables", "triggers", "access_tokens", "deploy_tokens", "personal_access_tokens", "secure_files", "terraform"]
        if parts.contains(where: secret.contains) { return true }
        return parts.firstIndex(of: "pipeline_schedules").map { parts.count > $0 + 1 } ?? false
    }

    var ingestResources: [IngestResource] {
        resources.map { resource in
            IngestResource(kind: resource.kind, fetcher: resource.fetcherName, reader: resource.readerName, summary: resource.summary,
                           properties: resource.properties, required: resource.required, queryShaped: resource.queryShaped) { [weak self] input in
                guard let self else { throw ToolError("GitLab isn't started.") }
                return try await resource.load(self, input)
            }
        }
    }

    var fetchers: [DataFetcher] {
        Ingestor.fetchers(ingestResources) { [weak self] in self?.ingestor } + releaseFetchers
    }

    /// The readers Dashii and agents use.
    var readers: [DashiiTool] {
        Ingestor.readers(ingestResources) { [weak self] in self?.ingestor } + releaseReaders
    }
}
