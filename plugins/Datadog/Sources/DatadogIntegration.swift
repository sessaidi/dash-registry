import DashKit
import DashKitUI
import Foundation
import Ingestor
import Observation
import SwiftUI

/// The Datadog account: a site, an API key and an application key (both in the user's secret
/// store), and a read-only connection for Claude and features. Nothing here changes Datadog.
@MainActor
@Observable
final class DatadogIntegration: Integration {
    let id = "datadog"
    let name = "Datadog"
    let systemImage = "dog"
    let metadata = ExtensionMetadata(
        version: "1.10.1", author: .dash,
        summary: "Your Datadog site, read-only: monitors, metrics, logs, events, incidents, dashboards, SLOs, hosts and services.",
        category: .monitoring, tags: ["datadog", "monitoring", "observability", "apm", "logs"], minimumDashKit: "2.9.0")
    let secretKeys = [SecretKey("api_key", "API key"), SecretKey("app_key", "Application key")]
    let secrets: SecretStore? = SecretStore(extensionID: "datadog")

    /// Datadog sites (the API is `api.<site>`, the app `app.<site>`).
    static let sites = ["datadoghq.com", "us3.datadoghq.com", "us5.datadoghq.com", "datadoghq.eu", "ap1.datadoghq.com", "ap2.datadoghq.com", "ddog-gov.com"]
    /// Tool output larger than this is cut, so one call can't flood the conversation.
    static let maxToolCharacters = 60_000

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let readSecret: @MainActor (String) -> String?
    @ObservationIgnored private let session: URLSession?
    @ObservationIgnored private(set) weak var host: (any ExtensionContext)?
    /// The clock for freshness and relative windows (tests move it).
    @ObservationIgnored var now: @MainActor () -> Date = { .now }
    /// The tables, once started.
    @ObservationIgnored var database: IngestDatabase?

    var site: String {
        didSet {
            defaults.set(site, forKey: "datadog.site")
            account = nil
            accountChanged()
            Task { await verify() }
        }
    }
    private(set) var account: String?
    private(set) var lastError: String?
    /// What's fetched in the background, and how often.
    let schedule: IngestSchedule
    /// Bumped when a key changes, so views re-read `isConnected`.
    private var keysVersion = 0

    /// `secret` and `session` are for tests; Dash uses the user's secret store and the shared session.
    init(defaults: UserDefaults = DashStorage.defaults, secret: (@MainActor (String) -> String?)? = nil, session: URLSession? = nil) {
        self.defaults = defaults
        let store = SecretStore(extensionID: "datadog")
        readSecret = secret ?? { store.read($0) }
        self.session = session
        site = defaults.string(forKey: "datadog.site") ?? "datadoghq.com"
        schedule = IngestSchedule(prefix: "datadog", defaults: defaults)
        schedule.items = syncItems
        schedule.blocked = { [weak self] in self?.syncBlocked }
        schedule.clock = { [weak self] in self?.now() ?? .now }
    }

    private func key(_ name: String) -> String? {
        _ = keysVersion
        return readSecret(name).flatMap { $0.isEmpty ? nil : $0 }
    }

    var apiURL: URL { URL(string: "https://api.\(site)")! }
    var appURL: URL { URL(string: "https://app.\(site)")! }
    var isConnected: Bool { key("api_key") != nil && key("app_key") != nil }
    var connectionState: ConnectionState { state(error: lastError, configured: isConnected, account: account) }

    var connection: IntegrationConnection? {
        guard let api = key("api_key"), let app = key("app_key") else { return nil }
        return IntegrationConnection(baseURL: apiURL, headers: ["DD-API-KEY": api, "DD-APPLICATION-KEY": app, "Accept": "application/json"],
                                     session: session)
    }

    var exports: JSONValue {
        let exports: JSONValue = ["site": .string(site), "app_url": .string(appURL.absoluteString), "account": account.map { .string($0) } ?? .null, "watch": watch]
        return databaseExport.map { exports.merging(["database": $0]) } ?? exports
    }

    func start(host: any ExtensionContext) {
        self.host = host
        openDatabase(host)
        schedule.start(host: host)
        Task { await verify() }
    }

    func stop() {
        schedule.stop()
    }

    func prepare(host: any ExtensionContext) async throws {
        self.host = host
        await verify()
        if let lastError { throw ToolError(lastError) }
    }

    func setKey(_ name: String, _ value: String) {
        secrets?.write(name, value)
        keysVersion += 1
        account = nil
        // Answers are kept by site, and the new key may be another organization's: its monitors
        // aren't known until they're fetched again.
        host?.synced.replace(kind: "datadog.monitors", scope: storeScope, with: [])
        accountChanged()
        Task { await verify() }
    }

    /// Checks the API key (`/api/v1/validate`), then reads who the application key belongs to.
    func verify() async {
        guard connection != nil else { lastError = nil; return }
        do {
            let client = try ingestClient
            guard try await client.json("/api/v1/validate")["valid"] == true else {
                lastError = "Datadog rejected the API key."
                return
            }
            let user = try? await client.json("/api/v2/current_user")
            account = user?["data"]?["attributes"]?["handle"]?.string ?? user?["data"]?["attributes"]?["email"]?.string ?? site
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// The Monitors feature forgets what the previous site or key showed.
    private func accountChanged() { host?.ext(DatadogMonitorsFeature.self)?.accountChanged() }

    func settingsView() -> AnyView { AnyView(DatadogSettings(integration: self)) }

    // MARK: Requests

    func requireConnection() throws -> IntegrationConnection {
        guard let connection else { throw ToolError("Connect Datadog in Settings › Datadog (API key and application key).") }
        return connection
    }

    /// A GET with query parameters, encoded strictly (Datadog queries contain `+`, `:` and `&`), through `ingestClient`.
    func get(_ path: String, _ query: [String: String?] = [:]) async throws -> JSONValue {
        try await ingestClient.json(Self.path(path, query))
    }

    /// Logs search is a POST but only reads; it's the one POST this integration sends, through
    /// `ingestClient` like its GETs (retries, rate-limit pause).
    func searchLogs(query: String, from: String, to: String, limit: Int) async throws -> JSONValue {
        let body: JSONValue = ["filter": ["query": .string(query), "from": .string(from), "to": .string(to)],
                               "page": ["limit": .number(Double(limit))], "sort": "-timestamp"]
        return try await ingestClient.query("/api/v2/logs/events/search", body: body)
    }

    static func path(_ path: String, _ query: [String: String?]) -> String {
        let items = query.compactMap { name, value in value.map { (name, $0) } }.sorted { $0.0 < $1.0 }
        guard !items.isEmpty else { return path }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=?#[]")
        let encoded = items.map { name, value in
            "\(name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }
        return path + (path.contains("?") ? "&" : "?") + encoded.joined(separator: "&")
    }

    /// Cuts output Claude doesn't need whole.
    static func limited(_ value: JSONValue) -> JSONValue {
        guard value.jsonString().count > maxToolCharacters else { return value }
        // Cleaned before it's cut: in cut JSON, a value can't be told secret by its name.
        return .string(String(Sanitizer.clean(value).jsonString().prefix(maxToolCharacters)) + "\n[truncated]")
    }
}
