import DashKit
import DashKitUI
import Foundation
import Ingestor
import Observation
import SwiftUI

/// Release timelines read from git tags: in a local checkout with git, or, for a repository from
/// the GitHub or GitLab integration without a checkout, from the mirror the integration keeps in
/// Dash. The integration fetches the tags on this feature's schedule (each repository on its own
/// interval) and the timeline is read again when they land; Releases sends no request itself.
/// Which release each train had live when, what each one brought, and launches or incidents
/// around them.
@MainActor
@Observable
final class ReleasesFeature: DashExtension {
    let id = "releases"
    let name = "Releases"
    let systemImage = "point.bottomleft.forward.to.point.topright.scurvepath"
    let metadata = ExtensionMetadata(
        version: "1.10.0", author: .dash,
        summary: "A release timeline from your repositories' git tags: trains, builds, hotfixes, what each release shipped and what was live when.",
        category: .sourceControl, tags: ["git", "releases", "timeline"], minimumDashKit: "2.6.0")

    /// How often the poller looks for local checkouts due a refresh (each has its own interval).
    static let tick: Duration = .seconds(60)
    /// A local checkout's timeline younger than this answers tools without asking git again.
    static let freshness: TimeInterval = 120

    /// Configured in Settings › Releases; starts empty.
    var repositories: [RepositoryConfig] {
        didSet {
            save(repositories, "repositories")
            schedule.items = syncItems
            let ids = Set(repositories.map(\.id))
            timelines = timelines.filter { ids.contains($0.key) }
            errors = errors.filter { ids.contains($0.key) }
        }
    }
    /// Launches, incidents and milestones; edited in Settings or added by Claude.
    var timelineEvents: [ReleaseEvent] { didSet { save(timelineEvents, "events") } }

    private(set) var timelines: [String: RepositoryTimeline] = [:]
    private(set) var errors: [String: String] = [:]
    private(set) var loading: Set<String> = []
    private(set) var lastRefresh: Date?
    /// When each repository was last read (successfully or not), for its refresh interval.
    @ObservationIgnored private var attempted: [String: Date] = [:]

    @ObservationIgnored private(set) weak var host: (any ExtensionContext)?
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored private var observer: (any NSObjectProtocol)?
    /// Keeps remote repositories' tags fetched through their integration (`github.tags`, `gitlab.tags`).
    let schedule: IngestSchedule
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored let loader: ReleaseLoader
    /// Overridable "now", for tests.
    @ObservationIgnored var now: () -> Date = { .now }

    /// `cacheFile`: where commit ranges are kept between launches (nil keeps them in memory only).
    init(defaults: UserDefaults = DashStorage.defaults, cacheFile: URL? = ReleaseLoader.defaultCacheFile) {
        self.defaults = defaults
        loader = ReleaseLoader(cacheFile: cacheFile)
        // Repositories added while Releases kept bare clones are read from the mirror now.
        repositories = (Self.load([RepositoryConfig].self, "repositories", defaults) ?? []).map { repository in
            var repository = repository
            if repository.source != nil, repository.path.contains("releases-mirrors") { repository.path = "" }
            return repository
        }
        timelineEvents = Self.load([ReleaseEvent].self, "events", defaults) ?? []
        schedule = IngestSchedule(prefix: "releases", defaults: defaults)
        schedule.items = syncItems
    }

    /// One item per remote repository: its integration's tags fetcher, on the repository's interval.
    var syncItems: [IngestSyncItem] {
        repositories.compactMap { repository in
            guard repository.isRemote, let service = repository.service, let slug = repository.slug else { return nil }
            return IngestSyncItem(id: repository.id, title: repository.name, detail: "Tags, through the \(service == "gitlab" ? "GitLab" : "GitHub") integration.",
                                  fetcher: service + ".tags", defaultMinutes: repository.refreshMinutes ?? 10) { [["repo": .string(slug)]] }
        }
    }

    /// Shows `timeline` without reading git: the widget gallery's sample data.
    func showSample(_ timeline: RepositoryTimeline, events: [ReleaseEvent], now: Date) {
        repositories = [timeline.repository]
        timelines[timeline.repository.id] = timeline
        timelineEvents = events
        self.now = { now }
    }

    var widgets: [WidgetType] { [WidgetType(ReleaseTimelineWidget.self)] }
    var events: [EventDefinition] { [EventDefinition("release.tagged", "A new release tag appeared in a repository set up in Releases.")] }

    func settingsView() -> AnyView { AnyView(ReleasesSettingsView(feature: self)) }

    func start(host: any ExtensionContext) {
        self.host = host
        poller?.cancel()
        try? FileManager.default.removeItem(at: URL.cachesDirectory.appending(path: "Dash/releases-mirrors"))
        poller = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshDue()
                try? await Task.sleep(for: DashResources.pollInterval(Self.tick))
            }
        }
        schedule.start(host: host)
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = NotificationCenter.default.addObserver(forName: IngestNotification.name, object: nil, queue: .main) { [weak self] note in
            guard (note.userInfo?["fetcher"] as? String)?.hasSuffix(".tags") == true, let scope = note.userInfo?["scope"] as? String else { return }
            MainActor.assumeIsolated { self?.tagsLanded(scope) }
        }
    }

    func stop() {
        poller?.cancel()
        poller = nil
        schedule.stop()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    /// An integration stored a repository's tags: read its timeline again from the mirror.
    func tagsLanded(_ scope: String) {
        for repository in repositories where repository.source == scope {
            Task { await reload(repository) }
        }
    }

    // MARK: Loading

    /// Reloads every repository (or one), keeping the last good timeline when reading fails.
    /// Remote repositories are synced from their service first.
    func refresh(_ only: String? = nil) async {
        for repository in repositories where only == nil || only == repository.id {
            await reload(repository, force: true)
        }
        lastRefresh = now()
    }

    /// Reads again the local checkouts whose refresh interval has passed, and the remote
    /// repositories never read yet whose tags are already stored. The schedule fetches the rest.
    func refreshDue() async {
        for repository in repositories where now().timeIntervalSince(attempted[repository.id] ?? .distantPast) >= repository.refreshInterval {
            if repository.isRemote, attempted[repository.id] != nil || host?.synced.lastSynced(kind: SyncedReleaseSource.tagKind, scope: repository.source ?? "") == nil {
                continue
            }
            await reload(repository)
        }
        lastRefresh = now()
    }

    /// A remote repository's tags are fetched through its integration when the mirror has none,
    /// or with `force`; otherwise it's read from the mirror as the schedule keeps it.
    private func reload(_ repository: RepositoryConfig, force: Bool = false) async {
        guard !loading.contains(repository.id) else { return }
        loading.insert(repository.id)
        attempted[repository.id] = now()
        defer { loading.remove(repository.id) }
        do {
            let source = repository.isRemote ? try await syncedSource(repository, force: force) : nil
            let timeline = try await loader.load(repository, now: now(), source: source)
            // The settings may have changed while git ran.
            guard repositories.first(where: { $0.id == repository.id }) == repository else { return }
            announceNewTags(old: timelines[repository.id], new: timeline)
            timelines[repository.id] = timeline
            errors[repository.id] = nil
        } catch {
            errors[repository.id] = error.localizedDescription
        }
    }

    private func announceNewTags(old: RepositoryTimeline?, new: RepositoryTimeline) {
        guard let old else { return }
        let known = Set(old.releases.flatMap(\.builds).map(\.tag))
        for release in new.releases {
            for build in release.builds where !known.contains(build.tag) {
                host?.emit("release.tagged", from: self, title: "\(new.repository.name): \(build.tag)",
                           detail: "\(new.trainTitle(release.train)) train · \(release.newCommits.count) new commits", importance: .info)
            }
        }
    }

    /// What the tools read: the loaded timeline whatever its age. A local checkout is read again
    /// with git when older than `freshness`; a remote repository's timeline is only built by the
    /// poller, Refresh or `data_fetch releases.timeline` (nil until then), never synced here.
    func storedTimeline(_ repository: RepositoryConfig) async throws -> RepositoryTimeline? {
        if repository.isRemote { return timelines[repository.id] }
        if let cached = timelines[repository.id], now().timeIntervalSince(cached.loadedAt) < Self.freshness { return cached }
        await reload(repository)
        if let timeline = timelines[repository.id] { return timeline }
        throw ToolError(errors[repository.id] ?? "Couldn't read \(repository.name).")
    }

    /// How fresh a timeline is: stale once the poller should have read it again.
    func freshness(_ repository: RepositoryConfig, _ timeline: RepositoryTimeline) -> Freshness {
        Freshness(syncedAt: timeline.loadedAt, maxAge: .seconds(repository.refreshInterval) + Self.tick,
                  refresh: ["fetcher": "releases.timeline", "input": ["repo": .string(repository.name)]], now: now())
    }

    /// Reads repositories again (synced from GitHub or GitLab first for remote ones): the fetcher
    /// Dashii and agents call when a timeline is missing or stale.
    var fetchers: [DataFetcher] {
        [DataFetcher(name: "releases.timeline",
                     summary: "Reads a repository's release timeline again: its tags and the commits between them, with git in the checkout or synced from GitHub or GitLab. Read it with releases_list, release_detail, release_live_at or releases_containing.",
                     properties: ["repo": JSONSchema.string("Repository name (omit for every configured one).")]) { [weak self] input in
            guard let self else { return nil }
            var changed = 0
            var keys: [String] = []
            let targets = try repositories(input["repo"]?.string)
            for repository in targets {
                let before = timelines[repository.id]?.releases.flatMap(\.builds).map(\.tag)
                await reload(repository, force: true)
                if let error = errors[repository.id] { throw ToolError("\(repository.name): \(error)") }
                if timelines[repository.id]?.releases.flatMap(\.builds).map(\.tag) != before { changed += 1 }
                keys.append("releases/" + repository.name)
            }
            lastRefresh = now()
            let readWith: JSONValue = input["repo"].map { ["repo": $0] } ?? [:]
            return ["stored": .number(Double(changed)), "unchanged": .number(Double(targets.count - changed)), "keys": .array(keys.map(JSONValue.string)),
                    "synced_at": .string(now().formatted(.iso8601)), "read_with": .string("releases_list " + readWith.jsonString())]
        }]
    }

    /// Repositories a tool asks about: one by name, path or id, or every one when nil.
    func repositories(_ reference: String?) throws -> [RepositoryConfig] {
        guard !repositories.isEmpty else { throw ToolError("No repositories yet: add one in Settings › Releases.") }
        guard let reference = reference?.trimmingCharacters(in: .whitespaces), !reference.isEmpty else { return repositories }
        let lowered = reference.lowercased()
        let expanded = (reference as NSString).expandingTildeInPath
        if let match = repositories.first(where: { $0.id == reference || $0.name.lowercased() == lowered || $0.url.path == expanded })
            ?? repositories.first(where: { $0.url.lastPathComponent.lowercased() == lowered }) {
            return [match]
        }
        throw ToolError("No repository \(reference). Configured: \(repositories.map(\.name).joined(separator: ", ")).")
    }

    /// Events for a repository (its own and the ones for every repository), oldest first.
    func events(for repository: String?) -> [ReleaseEvent] {
        timelineEvents.filter { $0.repository == nil || repository == nil || $0.repository == repository }.sorted { $0.date < $1.date }
    }

    /// Adds a checkout, guessing its tag scheme (release-* builds, else semver), and loads it.
    func addRepository(path: String) async {
        let url = URL(filePath: (path as NSString).expandingTildeInPath)
        var repository = RepositoryConfig(name: url.lastPathComponent, path: path)
        if let scheme = await ReleaseLoader.guessScheme(url) {
            repository.tagPattern = scheme.pattern
            repository.trainRule = scheme.train
            repository.buildRule = scheme.build
        }
        repositories.append(repository)
        await refresh(repository.id)
    }

    /// Adds a repository from the GitHub or GitLab integration (or returns the one already added):
    /// its local checkout when there is one, else it's read from the integration's mirror in Dash.
    /// Returns its id.
    func addRemote(_ remote: RemoteRepository) async -> String {
        if let existing = repositories.first(where: { $0.source == remote.source }) { return existing.id }
        let checkouts = await ReleasesSettingsView.findCheckouts()
        var repository = RepositoryConfig(name: remote.name, path: await remote.localCheckout(among: checkouts) ?? "")
        repository.source = remote.source
        repositories.append(repository)
        let id = repository.id
        Task {
            // The tag scheme is guessed from the tags, synced first for a remote repository.
            var scheme: TagScheme?
            if repository.isRemote {
                if let source = try? await syncedSource(repository, force: true) { scheme = TagScheme.guess(source.tagList.map(\.name)) }
            } else {
                scheme = await ReleaseLoader.guessScheme(repository.url)
            }
            if let scheme, let index = repositories.firstIndex(where: { $0.id == id }) {
                repositories[index].tagPattern = scheme.pattern
                repositories[index].trainRule = scheme.train
                repositories[index].buildRule = scheme.build
            }
            await refresh(id)
        }
        return id
    }

    // MARK: Mirror

    /// The integration's tool, e.g. github_sync_tags (integrations older than DashKit 2.4).
    private func syncTool(_ integration: any Integration, _ service: String, _ name: String) throws -> DashiiTool {
        guard let tool = integration.tools.first(where: { $0.name == "\(service)_\(name)" }) else {
            throw ToolError("Update the \(integration.name) integration: it can't sync release data yet.")
        }
        return tool
    }

    /// Asks the integration to mirror something: its fetcher (e.g. github.tags), or its sync tool
    /// when it predates fetchers.
    private func mirror(_ service: String, _ what: String, tool: String, _ input: JSONValue) async throws -> JSONValue {
        guard let host, let integration = host.integration(service) else {
            throw ToolError("Install and connect the \(service == "gitlab" ? "GitLab" : "GitHub") integration to read this repository.")
        }
        if host.fetchers.contains(where: { $0.name == "\(service).\(what)" }) { return try await host.fetch("\(service).\(what)", input) }
        return try await syncTool(integration, service, tool).run(input)
    }

    /// Tags from the mirror, fetched through the integration first when they're missing or `force` is set.
    func syncedSource(_ repository: RepositoryConfig, force: Bool = false) async throws -> SyncedReleaseSource {
        guard let service = repository.service, let slug = repository.slug, let host else { throw ToolError("Releases isn't started.") }
        let scope = repository.source ?? ""
        let synced = host.synced.lastSynced(kind: SyncedReleaseSource.tagKind, scope: scope)
        if force || synced == nil {
            _ = try await mirror(service, "tags", tool: "sync_tags", ["repo": .string(slug)])
        }
        let (tags, onBase) = SyncedReleaseSource.tags(host.synced.records(kind: SyncedReleaseSource.tagKind, scope: scope))
        let defaultBranch = host.synced.record(kind: SyncedReleaseSource.repoKind, scope: scope, key: "info")?.value["default_branch"]?.string ?? "main"
        return SyncedReleaseSource(tagList: tags, onBase: onBase, defaultBranch: defaultBranch) { [weak self] base, head in
            guard let self else { return [] }
            return try await self.syncedRange(service: service, slug: slug, scope: scope, base: base, head: head)
        }
    }

    /// Commits between two commits, from the mirror or fetched once through the integration.
    private func syncedRange(service: String, slug: String, scope: String, base: String, head: String) async throws -> [ReleaseCommit] {
        let key = base + "..." + head
        if let cached = host?.synced.record(kind: SyncedReleaseSource.rangeKind, scope: scope, key: key) {
            return SyncedReleaseSource.commits(cached.value)
        }
        let answer = try await mirror(service, "range", tool: "sync_compare", ["repo": .string(slug), "base": .string(base), "head": .string(head)])
        // A fetcher answers with a receipt; the commits are in the mirror.
        return SyncedReleaseSource.commits(host?.synced.record(kind: SyncedReleaseSource.rangeKind, scope: scope, key: key)?.value ?? answer)
    }

    // MARK: Storage

    private func save<T: Encodable>(_ value: T, _ key: String) {
        defaults.set(try? JSONEncoder().encode(value), forKey: "releases.\(key)")
    }

    private static func load<T: Decodable>(_ type: T.Type, _ key: String, _ defaults: UserDefaults) -> T? {
        defaults.data(forKey: "releases.\(key)").flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
}
