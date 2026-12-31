import AppKit
import DashKit
import DashKitUI
import Foundation
import Observation
import SwiftUI

/// Layer 2 on Kubernetes: pods of the configured namespace, refreshed every 30 seconds,
/// with an activity event when a pod starts crash-looping.
@MainActor
@Observable
final class PodsFeature: DashExtension {
    let id = "kubernetes-pods"
    let name = "Pods"
    let systemImage = "cube.box"
    let requires = ["kubernetes"]
    let metadata = ExtensionMetadata(
        version: "1.18.3", author: .dash, summary: "Browse pods like k9s: context, namespace, filters, and a detail view with logs, events and YAML.",
        category: .cloud, tags: ["kubernetes", "pods"], minimumDashKit: "2.9.0")

    static let refreshInterval: Duration = .seconds(30)

    private(set) var pods: [PodSummary] = []
    private(set) var namespace: String?
    private(set) var context: String?
    private(set) var lastSync: Date?
    private(set) var lastError: String?
    private(set) var isRefreshing = false

    @ObservationIgnored private(set) weak var host: (any ExtensionContext)?
    @ObservationIgnored private var poller: Task<Void, Never>?
    /// Pods last seen in CrashLoopBackOff, so each episode is reported once.
    @ObservationIgnored private var crashLooping: Set<String> = []

    var widgets: [WidgetType] { [WidgetType(PodsWidget.self)] }

    var kubernetes: (any Integration)? { host?.integration("kubernetes") }
    var cluster: KubernetesIntegration? { kubernetes as? KubernetesIntegration }

    /// What a widget lists: a context (nil is the active one), a namespace ("" is the context's own,
    /// "*" every namespace), a server-side label selector, and whether to fetch events too.
    struct BrowseKey: Hashable, Sendable {
        var context: String?
        var namespace: String
        var labelSelector: String?
        var events: Bool
    }

    struct Browse: Equatable {
        var pods: [PodSummary] = []
        /// Recent Warning event reasons per pod id ("namespace/name"), when the widget asked for events.
        var warnings: [String: [String]] = [:]
        var lastSync: Date?
        var error: String?
        /// The context the pods came from.
        var context: String?
    }

    private(set) var browsing: [BrowseKey: Browse] = [:]
    /// When a widget last asked for each, and how often it does: one that stopped asking (removed,
    /// changed, off screen) isn't watched any more.
    @ObservationIgnored private var asked: [BrowseKey: (at: Date, every: Int)] = [:]

    /// What was fetched for a widget, if it's from the context the widget shows now: after a
    /// switch, one cluster's pods must not appear (or be deleted) under another's name.
    func browse(_ key: BrowseKey) -> Browse? {
        browsing[key].flatMap { $0.context == key.context ?? cluster?.activeContext ? $0 : nil }
    }

    /// Each context's namespaces, for the widget settings ("" is the active context).
    private(set) var namespaces: [String: [String]] = [:]

    /// The namespace a context uses when a widget doesn't pick one.
    func defaultNamespace(context: String?) -> String {
        guard let cluster else { return "default" }
        guard let context, !context.isEmpty, context != cluster.activeContext else { return cluster.namespace }
        return (try? cluster.config?.resolve(context))?.namespace ?? "default"
    }

    /// Fetches what a widget shows. Each widget calls this on its own refresh interval.
    func refresh(browsing key: BrowseKey, every seconds: Int? = nil) async {
        asked[key] = (.now, seconds ?? asked[key]?.every ?? 30)
        let context = key.context ?? cluster?.activeContext
        /// The user may have switched while the cluster answered: that answer is another one's.
        func isCurrent() -> Bool { context == key.context ?? self.cluster?.activeContext }
        func fail(_ message: String) {
            guard isCurrent() else { return }
            var kept = browsing[key].flatMap { $0.context == context ? $0 : nil } ?? Browse(context: context)
            kept.error = message
            browsing[key] = kept
        }
        guard let cluster, let connection = cluster.connection(context: context) else {
            fail("Can't connect to context \(context ?? "in use").")
            return
        }
        let namespace = key.namespace.isEmpty ? defaultNamespace(context: key.context) : key.namespace
        do {
            let list = try await connection.get(PodSummary.path(namespace: namespace, labelSelector: key.labelSelector), service: "Kubernetes")
            var warnings: [String: [String]] = [:]
            if key.events {
                let path = namespace == "*" ? "/api/v1/events" : "/api/v1/namespaces/\(namespace)/events"
                let selector = "type=Warning,involvedObject.kind=Pod".addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
                if let events = try? await connection.get("\(path)?fieldSelector=\(selector)", service: "Kubernetes") {
                    warnings = PodSummary.warnings(events)
                }
            }
            guard isCurrent() else { return }
            browsing[key] = Browse(pods: PodSummary.list(list), warnings: warnings, lastSync: .now, context: context)
        } catch {
            fail(error.localizedDescription)
        }
    }

    func loadNamespaces(context: String?) async {
        guard let connection = cluster?.connection(context: context),
              let list = try? await connection.get("/api/v1/namespaces", service: "Kubernetes") else { return }
        namespaces[context ?? ""] = (list["items"]?.array ?? []).compactMap { $0["metadata"]?["name"]?.string }.sorted()
    }

    func start(host: any ExtensionContext) {
        self.host = host
        poller?.cancel()
        poller = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: DashResources.pollInterval(Self.refreshInterval))
            }
        }
    }

    func stop() {
        poller?.cancel()
        poller = nil
    }

    var isRunning: Bool { poller != nil }

    func refresh() async {
        guard !isRefreshing, let kubernetes, kubernetes.isConnected, let connection = kubernetes.connection else { return }
        let namespace = kubernetes.exports["namespace"]?.string ?? "default"
        let context = kubernetes.exports["currentContext"]?.string
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let list = try await connection.get(PodSummary.path(namespace: namespace), service: "Kubernetes")
            apply(PodSummary.list(list), namespace: namespace, context: context)
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Stores a fresh list and reports pods that entered CrashLoopBackOff since the last one.
    func apply(_ list: [PodSummary], namespace: String, context: String?) {
        if namespace != self.namespace || context != self.context { crashLooping = [] }
        for pod in list where pod.isCrashLooping && !crashLooping.contains(pod.id) {
            host?.emit(
                "pod.crashloop", from: self, title: "Pod \(pod.name) is in CrashLoopBackOff",
                detail: "\(pod.namespace) on \(context ?? "the current context") · \(pod.restarts) restarts", importance: .notable)
        }
        crashLooping = Set(list.filter(\.isCrashLooping).map(\.id))
        pods = list
        self.namespace = namespace
        self.context = context
        lastSync = .now
        lastError = nil
    }

    // MARK: What's known now

    /// Pods read this long ago still say how things are: one or two failed reads aren't a gap yet.
    static let currentFor: TimeInterval = 10 * 60

    /// How long a widget's pods stay current: `currentFor`, or two of its reads when they're
    /// further apart (twice its interval while Dash isn't in front).
    static func limit(every seconds: Int) -> TimeInterval { max(currentFor, Double(seconds) * 4) }

    /// The pods kept in `pods` are those of the context and namespace in use.
    var showsPodsInUse: Bool { context == cluster?.activeContext && namespace == cluster?.namespace }

    func podsAreCurrent(at now: Date = .now) -> Bool {
        showsPodsInUse && lastSync.map { now.timeIntervalSince($0) <= Self.currentFor } ?? false
    }

    /// The same for a widget's.
    func isCurrent(_ key: BrowseKey, at now: Date = .now) -> Bool {
        guard let last = browse(key)?.lastSync else { return false }
        return now.timeIntervalSince(last) <= Self.limit(every: asked[key]?.every ?? 30)
    }

    /// Whether pods are known now everywhere they're watched (the context and namespace in use,
    /// and each widget on screen), when the oldest of them was read, and what failed. An empty
    /// `pods` dataset alone can't tell "every pod healthy" from "the cluster didn't answer".
    func watch(at now: Date = .now) -> JSONValue {
        guard let cluster, cluster.isSetUp else { return ["set_up": false, "current": false, "synced_at": .null, "error": .null] }
        var reads: [(current: Bool, last: Date?, error: String?)] = [(podsAreCurrent(at: now), showsPodsInUse ? lastSync : nil, lastError)]
        for (key, use) in asked where now.timeIntervalSince(use.at) <= Self.limit(every: use.every) {
            // Nothing yet, not even an error: the widget just appeared.
            guard let browse = browse(key), browse.lastSync != nil || browse.error != nil else { continue }
            let place = (key.namespace == "*" ? "every namespace" : key.namespace.isEmpty ? "its namespace" : key.namespace) + " on \(browse.context ?? "the current context")"
            reads.append((isCurrent(key, at: now), browse.lastSync, browse.error.map { "\(place): \($0)" }))
        }
        let worst = reads.filter { !$0.current }.min { ($0.last ?? .distantPast) < ($1.last ?? .distantPast) }
        let last = worst.map(\.last) ?? reads.compactMap(\.last).min()
        return ["set_up": true, "current": .bool(worst == nil), "synced_at": last.map { .string($0.ISO8601Format()) } ?? .null,
                "error": worst?.error.map(JSONValue.string) ?? .null]
    }

    var snapshot: JSONValue {
        [
            "context": context.map(JSONValue.string) ?? .null, "namespace": namespace.map(JSONValue.string) ?? .null,
            "lastSync": lastSync.map { .string($0.formatted(.iso8601)) } ?? .null, "error": lastError.map(JSONValue.string) ?? .null,
            "pods": .array(pods.map(\.json)),
        ]
    }
}
