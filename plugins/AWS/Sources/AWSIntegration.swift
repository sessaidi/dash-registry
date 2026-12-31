import DashKit
import DashKitUI
import Foundation
import Ingestor
import Observation
import SwiftUI

/// Layer 1 for AWS: a profile from ~/.aws (keys or IAM Identity Center), with every request
/// signed in-process (SigV4). Features send full `url`s on *.amazonaws.com with
/// `"integration": "aws"`; the service and region are read from the host.
@MainActor
@Observable
final class AWSIntegration: Integration {
    static let profileKey = "aws.profile"
    static let regionKey = "aws.region"
    nonisolated static let maxToolCharacters = 100_000

    let id = "aws"
    let name = "AWS"
    let systemImage = "server.rack"
    let metadata = ExtensionMetadata(version: "1.9.2", summary: "Profiles from ~/.aws (keys or SSO), SigV4-signed in-process.", category: .cloud, homepage: "https://github.com/sessaidi/dash", minimumDashKit: "2.9.0")

    @ObservationIgnored private let defaults: UserDefaults
    /// URLSession for signed requests; nil uses the shared session. Tests inject a stubbed one.
    @ObservationIgnored private let session: URLSession?
    /// The host from `start(host:)`, for the "Features using this integration" section.
    @ObservationIgnored private(set) weak var host: (any ExtensionContext)?
    /// The identity check `start(host:)` runs.
    @ObservationIgnored private(set) var loading: Task<Void, Never>?
    @ObservationIgnored var now: @MainActor () -> Date = { .now }

    var profileName: String { didSet { defaults.set(profileName, forKey: Self.profileKey); Task { await reload() } } }
    /// Empty: the profile's region.
    var regionOverride: String { didSet { defaults.set(regionOverride, forKey: Self.regionKey) } }
    private(set) var profiles: [AWSCredentialsProvider.Profile] = []
    private(set) var identity: String?
    private(set) var lastError: String?
    /// When `identity` (or `lastError`) was last checked with STS.
    private(set) var checkedAt: Date?
    /// What's fetched in the background, and how often.
    let schedule: IngestSchedule

    @ObservationIgnored let provider: AWSCredentialsProvider
    /// The tables, once started.
    @ObservationIgnored var database: IngestDatabase?

    /// Everything but the defaults exists for tests; the app reads ~/.aws and uses the shared session.
    init(defaults: UserDefaults = DashStorage.defaults, environment: [String: String] = ShellEnvironment.current,
         provider: AWSCredentialsProvider = AWSCredentialsProvider(), session: URLSession? = nil) {
        self.defaults = defaults
        self.provider = provider
        self.session = session
        profileName = defaults.string(forKey: Self.profileKey) ?? environment["AWS_PROFILE"] ?? "default"
        regionOverride = defaults.string(forKey: Self.regionKey) ?? ""
        schedule = IngestSchedule(prefix: "aws", defaults: defaults)
        schedule.items = syncItems
        schedule.blocked = { [weak self] in self?.syncBlocked }
        schedule.clock = { [weak self] in self?.now() ?? .now }
    }

    var profile: AWSCredentialsProvider.Profile? { profiles.first { $0.name == profileName } }
    /// The one typed in Settings, else the profile's.
    var region: String {
        let typed = regionOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? (profile?.region ?? "us-east-1") : typed
    }
    /// Why the region can't be used (nil when it can). It goes into the address signed requests
    /// are sent to, so it can only be what a region's name is made of.
    var regionProblem: String? {
        Self.isRegion(region) ? nil : "“\(region)” isn't an AWS region. It should look like eu-west-1."
    }
    nonisolated static func isRegion(_ text: String) -> Bool { text.wholeMatch(of: /[a-z0-9]+(-[a-z0-9]+)*/) != nil }
    var isConnected: Bool { profile != nil && lastError == nil && regionProblem == nil }
    var connectionState: ConnectionState {
        if profile != nil, let regionProblem { return .failed(regionProblem) }
        if let lastError { return .failed(lastError) }
        return identity.map { .connected($0) } ?? (profile == nil ? .notConfigured : .checking)
    }

    var connection: IntegrationConnection? {
        let region = region
        guard profile != nil, regionProblem == nil, let sts = URL(string: "https://sts.\(region).amazonaws.com") else { return nil }
        let provider = provider
        let profileName = profileName
        return IntegrationConnection(baseURL: sts, hosts: [".amazonaws.com"], sign: { request in
            let scope = SigV4.scope(for: request.url?.host() ?? "", defaultRegion: region)
            let credentials = try await provider.credentials(profile: profileName)
            return SigV4.sign(request, credentials: credentials, service: scope.service, region: scope.region)
        }, session: session)
    }

    /// Where features find AWS's tables, once they're in a file.
    var exports: JSONValue { databaseExport.map { ["database": $0] } ?? [:] }

    func start(host: any ExtensionContext) {
        self.host = host
        openDatabase(host)
        loading = Task { await reload() }
        schedule.start(host: host)
    }

    func stop() {
        schedule.stop()
    }

    func reload() async {
        await provider.clearCache()
        profiles = await provider.profiles()
        guard profile != nil else {
            identity = nil
            checkedAt = nil
            lastError = profiles.isEmpty ? "No profiles in ~/.aws/config or ~/.aws/credentials." : "Choose a profile."
            return
        }
        do {
            identity = try await callerIdentity()
            lastError = nil
        } catch {
            identity = nil
            lastError = error.localizedDescription
        }
        checkedAt = now()
    }

    /// STS GetCallerIdentity -> the ARN of who Dash acts as.
    func callerIdentity() async throws -> String {
        let data = try await ingestClient.query("https://sts.\(region).amazonaws.com/", data: Data("Action=GetCallerIdentity&Version=2011-06-15".utf8),
                                                headers: ["Content-Type": "application/x-www-form-urlencoded; charset=utf-8"])
        let xml = String(decoding: data, as: UTF8.self)
        return xml.firstMatch(of: /<Arn>([^<]+)<\/Arn>/).map { String($0.1) } ?? "unknown"
    }

    func prepare(host: any ExtensionContext) async throws {
        await reload()
        if let lastError, profile != nil { throw ToolError(lastError) }
    }

    func settingsView() -> AnyView { AnyView(AWSSettingsView(aws: self)) }
}
