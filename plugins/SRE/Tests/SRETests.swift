import DashKit
import DashKitTesting
import DashKitUI
import Foundation
import Testing

/// Stands in for Datadog Monitors, Kubernetes Pods and their readers (answering like the real
/// ones: rows with freshness, or "not fetched"), plus a tool that changes things and one that calls
/// a service, which the SRE must never call.
@MainActor
final class FakeOps: DashExtension {
    let id = "fake-ops"
    let name = "Fake ops"
    let systemImage = "server.rack"
    let metadata = ExtensionMetadata(version: "1.0.0", summary: "Test.")
    var monitors: [JSONValue] = []
    var pods: [JSONValue] = []
    var calls: [String] = []
    /// What the readers have: current data, stale data, or nothing yet.
    enum Stored { case fresh, stale, none }
    var stored = Stored.fresh

    func answer(_ fetcher: String, _ data: JSONValue) -> JSONValue {
        switch stored {
        case .none: notFetched(fetcher, input: [:])
        case .fresh, .stale:
            data.merging(["synced_at": "2026-11-15T10:05:00Z", "stale": .bool(stored == .stale), "refresh": ["fetcher": .string(fetcher), "input": [:]]])
        }
    }

    var datasets: [QueryDataset] {
        [QueryDataset(name: "monitors", summary: "") { [weak self] _ in self?.monitors ?? [] },
         QueryDataset(name: "pods", summary: "") { [weak self] _ in self?.pods ?? [] }]
    }

    var tools: [DashiiTool] {
        [
            DashiiTool(name: "k8s_events", description: "") { [weak self] _ in
                self?.calls.append("k8s_events")
                return self?.answer("k8s.events", ["items": [["object": "Pod/api-1", "reason": "BackOff", "message": "Back-off restarting failed container",
                                                              "lastSeen": "2026-11-15T10:03:00Z"]]]) ?? .null
            },
            DashiiTool(name: "datadog_events", description: "") { [weak self] _ in
                self?.calls.append("datadog_events")
                return self?.answer("datadog.events", ["data": [["attributes": ["title": "Deployed api v1.42", "timestamp": "2026-11-15T10:01:00Z"]]]]) ?? .null
            },
            DashiiTool(name: "datadog_logs_search", description: "") { [weak self] _ in
                self?.calls.append("datadog_logs_search")
                return self?.answer("datadog.logs", ["items": [["status": "error", "message": "missing key FEATURE_FLAGS_URL"],
                                                               ["status": "error", "message": "missing key FEATURE_FLAGS_URL"]]]) ?? .null
            },
            DashiiTool(name: "gcp_logs_query", description: "", callsService: true) { [weak self] _ in
                self?.calls.append("gcp_logs_query (service)")
                return "should not be called"
            },
            DashiiTool(name: "k8s_logs", description: "", requiresApproval: true) { [weak self] _ in
                self?.calls.append("k8s_logs (approval)")
                return "should not be called"
            },
        ]
    }
}

/// Stands in for the integration behind a dataset: its connection, and when it last read.
@MainActor
final class FakeIntegration: Integration {
    let id: String
    let name = "Fake"
    let systemImage = "link"
    let metadata = ExtensionMetadata(version: "1.0.0", summary: "Test.")
    var connection: IntegrationConnection?
    var connectionState: ConnectionState = .connected(nil)
    var isConnected: Bool { if case .connected = connectionState { true } else { false } }
    /// nil: a version that doesn't say.
    var watch: JSONValue?
    var exports: JSONValue { watch.map { ["watch": $0] } ?? [:] }

    init(_ id: String) { self.id = id }

    /// The integration says itself whether that's recent enough.
    func read(minutesAgo: Double?, current: Bool = false, error: String? = nil) {
        watch = ["current": .bool(current), "synced_at": minutesAgo.map { .string(Date.now.addingTimeInterval(-$0 * 60).ISO8601Format()) } ?? .null,
                 "error": error.map(JSONValue.string) ?? .null]
    }
}

/// "All clear" is only said of what answered: a source that's off, never set up, failing or
/// silent for too long has an empty list too.
@MainActor
@Suite(.serialized)
struct SilentSourceTests {
    let sre = SREFeature(), ops = FakeOps(), datadog = FakeIntegration("datadog"), kubernetes = FakeIntegration("kubernetes")
    let host: TestHost

    init() throws {
        host = try TestHost([sre, ops, datadog, kubernetes])
        host.start([sre, ops, datadog, kubernetes])
        datadog.read(minutesAgo: 1, current: true)
        kubernetes.read(minutesAgo: 1, current: true)
    }

    func snapshot(criticalOnly: Bool = false) async throws -> StatusSnapshot {
        try await StatusProvider(host: host).snapshot(for: .init(criticalOnly: criticalOnly))
    }

    @Test func everythingThatAnsweredIsAllClear() async throws {
        let status = try await snapshot()
        #expect(status.level == .ok && status.title == "All clear" && status.quietNote == "Nothing alerting and every pod healthy.")
        // One failed read since isn't a gap yet, whatever the connection said when Dash started.
        kubernetes.read(minutesAgo: 5, current: true, error: "timed out")
        kubernetes.connectionState = .failed("No route to the cluster.")
        #expect(try await snapshot().level == .ok)
    }

    @Test func aSourceThatStoppedAnsweringIsNeverHealthy() async throws {
        kubernetes.read(minutesAgo: 120, error: "The cluster didn't answer.")
        let status = try await snapshot()
        #expect(status.level == .unknown && status.title == "Can't tell" && status.tone == .neutral)
        #expect(status.quietNote.hasPrefix("Couldn't check Kubernetes (last checked ") && status.quietNote.hasSuffix(": The cluster didn't answer). Nothing alerting."))
        #expect(!status.quietNote.contains("healthy") && !status.signals.emptyText(.kubernetes).contains("healthy"))
        let json = try #require(await host.runTool("sre_status"))
        #expect(json["quiet"] == false && json["sources"] == ["datadog"] && json["not_checked"]?[0]?["source"] == "kubernetes")
    }

    @Test func neverReadOrDisconnectedIsAGap() async throws {
        datadog.read(minutesAgo: nil)
        kubernetes.watch = nil
        kubernetes.connectionState = .failed("Google needs you to sign in again.")
        let signals = await Ops(host: host).signals()
        #expect(signals.gaps == [.init(source: .datadog, reason: "not checked yet"), .init(source: .kubernetes, reason: "Google needs you to sign in again; update the Kubernetes plugin to see whether it answers now")])
        #expect(signals.sources.isEmpty && !signals.isQuiet)
        // A version that doesn't say when it read is judged by its connection.
        kubernetes.connectionState = .connected(nil)
        #expect(await Ops(host: host).signals().sources == ["kubernetes"])
        kubernetes.connectionState = .checking
        #expect(await Ops(host: host).signals().gaps.last?.reason == "still connecting")
    }

    @Test func aSourceNeverSetUpIsNotCalledQuiet() async throws {
        datadog.connectionState = .notConfigured
        let status = try await snapshot()
        #expect(status.level == .ok && status.quietNote == "Every pod healthy. Datadog isn't watched.")
        // No kubeconfig: its connection failed, but it says it was never set up.
        kubernetes.connectionState = .failed("Can't read kubeconfig.")
        kubernetes.watch = ["set_up": false, "current": false, "synced_at": .null, "error": .null]
        let none = try await snapshot()
        #expect(none.level == .unknown && none.title == "Nothing to watch yet" && none.quietNote.hasPrefix("Nothing is watched"))
    }

    @Test func whatWasWrongStillCountsWhenTheSourceGoesSilent() async throws {
        ops.pods = [SRETests.crashing]
        kubernetes.read(minutesAgo: 60)
        let status = try await snapshot()
        #expect(status.level == .down && status.countLine == "1 critical · Kubernetes not checked")
        #expect(status.signals.text.contains("- Couldn't check Kubernetes (last checked "))
    }

    @Test func oldRowsOfWhatIsNoLongerWatchedDontCount() async throws {
        ops.pods = [SRETests.crashing.merging(["stale": true])]
        #expect(try await snapshot().level == .ok)
        kubernetes.read(minutesAgo: 60)
        #expect(try await snapshot().level == .down)
    }

    @Test func hiddenWarningsAreNotAllClear() async throws {
        ops.monitors = [["id": 2, "name": "latency", "status": "Warn"]]
        let status = try await snapshot(criticalOnly: true)
        #expect(status.title == "Nothing critical" && status.quietNote == "1 warning is hidden (this widget shows only what's critical).")
        let json = await StatusWidget.snapshot(config: .init(criticalOnly: true), context: WidgetContext(widgetID: UUID(), host: host))
        #expect(json["quiet"] == false && json["hidden_warnings"] == 1)
    }

    @Test func theAgentsDontCallAnUnknownQuiet() async throws {
        let oncall = try #require(SREAgents.oncall.precheck), review = try #require(SREAgents.review.precheck)
        #expect(await review(host) == .skip("Nothing alerting and every pod healthy."))
        kubernetes.read(minutesAgo: nil, error: "No route to the cluster.")
        guard case .run(let context) = await oncall(host) else { Issue.record("should look"); return }
        #expect(context == "- Couldn't check Kubernetes (No route to the cluster)")
        #expect(await review(host) == .skip("Couldn't check Kubernetes (No route to the cluster). Nothing alerting."))
        host.testDashii.reply = #"{"summary":"Unclear.","hypotheses":[]}"#
        let result = try #require(await host.runTool("sre_investigate", ["symptom": "is prod ok?"]))
        #expect(result["gaps"]?.array?.contains("Couldn't check Kubernetes (No route to the cluster).") == true)
    }
}

@MainActor
@Suite(.serialized)
struct SRETests {
    func make() throws -> (SREFeature, FakeOps, TestHost) {
        let sre = SREFeature(), ops = FakeOps()
        let host = try TestHost([sre, ops])
        host.start([sre, ops])
        return (sre, ops, host)
    }

    static let alerting: JSONValue = ["id": 1201, "name": "api 5xx rate", "status": "Alert", "service": "api", "env": "prod"]
    static let crashing: JSONValue = ["name": "api-1", "namespace": "bill-eu", "status": "CrashLoopBackOff", "restarts": 14, "healthy": false]

    @Test func statusListsWhatNeedsAttentionWorstFirst() async throws {
        let (_, ops, host) = try make()
        ops.monitors = [["id": 2, "name": "latency", "status": "Warn"], Self.alerting, ["id": 3, "name": "fine", "status": "OK"]]
        ops.pods = [Self.crashing, ["name": "ok", "namespace": "x", "status": "Running", "healthy": true]]
        let status = try #require(await host.runTool("sre_status"))
        #expect(status["monitors"]?.array?.map { $0["title"]?.string } == ["api 5xx rate", "latency"])
        #expect(status["unhealthy_pods"]?.array?.first?["id"] == "bill-eu/api-1")
        #expect(status["quiet"] == false && status["sources"] == ["datadog", "kubernetes"])
    }

    @Test func investigateGathersEvidenceAndAsksASmallerModel() async throws {
        let (_, ops, host) = try make()
        ops.monitors = [Self.alerting]
        ops.pods = [Self.crashing]
        host.testDashii.reply = #"{"summary":"v1.42 broke api","hypotheses":[{"cause":"v1.42 misses a config key","likelihood":0.8,"evidence":["e1","e3","e4"],"nextCheck":"logs of api-1"}]}"#
        let result = try #require(await host.runTool("sre_investigate", ["symptom": "api 5xx", "namespace": "bill-eu", "service": "api"]))
        let sources = result["evidence"]?.array?.compactMap { $0["source"]?.string } ?? []
        #expect(sources == ["datadog monitor 1201", "pod bill-eu/api-1", "k8s event Pod/api-1", "datadog event"])
        #expect(result["analysis"]?["hypotheses"]?[0]?["likelihood"] == 0.8)
        let call = try #require(host.testDashii.calls.last)
        #expect(call.prompt.contains("Deployed api v1.42") && call.source == "extension.sre/root_cause")
    }

    @Test func noEvidenceNeedsNoModel() async throws {
        let sre = SREFeature()
        let host = try TestHost([sre])
        host.start([sre])
        let result = try #require(await host.runTool("sre_investigate", ["symptom": "is prod ok?"]))
        #expect(result["analysis"]?.string?.hasPrefix("No evidence") == true)
        #expect(host.testDashii.calls.isEmpty)
        #expect(result["gaps"]?.array?.isEmpty == false)
    }

    @Test func logsAreDigestedAndToolsThatChangeThingsAreNeverUsed() async throws {
        let (_, ops, host) = try make()
        host.testDashii.reply = #"{"summary":"Config key missing.","patterns":[{"pattern":"missing key <key>","count":2,"severity":"error","example":"missing key FEATURE_FLAGS_URL"}]}"#
        let digest = try #require(await host.runTool("sre_logs", ["source": "datadog", "query": "service:api status:error"]))
        #expect(digest["lines"] == 2 && digest["patterns"]?[0]?["count"] == 2)
        #expect(digest["synced_at"] == "2026-11-15T10:05:00Z" && digest["stale"] == false && digest["refresh"] == .null)
        await #expect(throws: (any Error).self) { try await host.runTool("sre_logs", ["source": "kubernetes", "pod": "api-1"]) }
        await #expect(throws: (any Error).self) { try await host.runTool("sre_logs", ["source": "gcp", "project": "acme-prod"]) }
        #expect(!ops.calls.contains("k8s_logs (approval)") && !ops.calls.contains("gcp_logs_query (service)"))
    }

    @Test func investigateSaysWhatToFetchWhenDashHasNothing() async throws {
        let (_, ops, host) = try make()
        ops.stored = .none
        let result = try #require(await host.runTool("sre_investigate", ["symptom": "api 5xx", "service": "api"]))
        #expect(result["refresh"]?.array?.compactMap { $0["fetcher"]?.string } == ["k8s.events", "datadog.events"])
        #expect(result["gaps"]?.array?.contains { $0.string?.contains("not in Dash yet (data_fetch k8s.events") == true } == true)
        #expect(result["analysis"]?.string?.hasPrefix("No evidence in Dash yet") == true)
        #expect(host.testDashii.calls.isEmpty)
    }

    @Test func staleReadingsStillCountAndAskForAFetch() async throws {
        let (_, ops, host) = try make()
        ops.monitors = [Self.alerting]
        ops.stored = .stale
        host.testDashii.reply = #"{"summary":"v1.42 broke api","hypotheses":[]}"#
        let result = try #require(await host.runTool("sre_investigate", ["symptom": "api 5xx"]))
        #expect(result["evidence"]?.array?.compactMap { $0["source"]?.string } == ["datadog monitor 1201", "k8s event Pod/api-1", "datadog event"])
        #expect(result["refresh"]?.array?.count == 2)
        #expect(result["gaps"]?.array?.contains { $0.string?.contains("as of 2026-11-15T10:05:00Z, stale") == true } == true)
    }

    @Test func logsNotInDashComeBackWithTheirRefresh() async throws {
        let (_, ops, host) = try make()
        ops.stored = .none
        let result = try #require(await host.runTool("sre_logs", ["source": "datadog", "query": "service:api"]))
        #expect(result["fetched"] == false && result["lines"] == 0 && result["refresh"]?["fetcher"] == "datadog.logs")
        #expect(host.testDashii.calls.isEmpty)
    }

    @Test func oncallSkipsQuietScheduledRunsAndWakesOnAlerts() async throws {
        let (_, ops, host) = try make()
        let precheck = try #require(SREAgents.oncall.precheck)
        #expect(await precheck(host) == .skip("Nothing alerting and every pod healthy."))
        ops.monitors = [Self.alerting]
        guard case .run(let context) = await precheck(host) else { Issue.record("should run"); return }
        #expect(context.contains("api 5xx rate"))
        #expect(SREAgents.oncall.schedule.events == ["datadog.alert", "pod.crashloop"])
        #expect(SREAgents.oncall.access == .readOnly)
    }

    @Test func severityFunctionIsPublished() async throws {
        let (_, _, host) = try make()
        host.testDashii.reply = #"{"severity":"S2","page":true,"blastRadius":"all api users","reason":"5xx alert on api"}"#
        let rating = try await host.runFunction("sre.severity", input: ["symptom": "api 5xx", "signals": ["api 5xx rate Alert"]])
        #expect(rating["severity"] == "S2" && rating["page"] == true)
    }

    @Test func statusWidgetProviderSnapshots() async throws {
        let (_, ops, host) = try make()
        ops.monitors = [Self.alerting, ["id": 2, "name": "latency", "status": "Warn"]]
        let loader = WidgetSnapshotLoader(provider: StatusProvider(host: host))
        await loader.load(.init(criticalOnly: true))
        #expect(loader.snapshot?.signals.monitors.map(\.title) == ["api 5xx rate"])
        #expect(loader.snapshot?.level == .down)
        #expect(StatusSnapshot.sample.level == .down)
    }

    @Test func noToolDashiiGetsMakesARequest() async throws {
        let (sre, ops, host) = try make()
        ops.monitors = [Self.alerting]
        ops.pods = [Self.crashing]
        host.testDashii.reply = #"{"summary":"ok","hypotheses":[],"patterns":[]}"#
        let tools = sre.tools.filter { $0.isForDashii && !$0.requiresApproval }
        #expect(tools.map(\.name) == ["sre_status", "sre_investigate", "sre_logs"])
        #expect(await NetworkSentinel.requests(running: tools, values: ["symptom": "api 5xx", "source": "datadog"]) == [])
        #expect(sre.tools.first { $0.name == "sre_incident_note" }?.requiresApproval == true)
    }

    @Test func verbsAndDatasets() throws {
        let sre = SREFeature()
        #expect(sre.verbs.map(\.usage).contains("sre investigate <symptom> [key=value…]"))
        #expect(sre.datasets.map(\.name) == ["signals"])
        #expect(sre.metadata.version == "1.3.4" && sre.metadata.minimumDashKit == "2.4.0")
        #expect(Set(sre.verbs.map(\.tool)).isSubset(of: Set(sre.tools.map(\.name))))
    }
}
