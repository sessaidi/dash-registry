import DashKit
import DashKitTesting
import Foundation
import Testing

/// A change goes to the cluster its card named, and Secret values never reach Dash's store.
@MainActor
struct ClusterSafetyTests {
    let staging = "staging-\(UUID().uuidString.prefix(8).lowercased()).test"
    let production = "production-\(UUID().uuidString.prefix(8).lowercased()).test"
    let dash: TestHost
    let k8s: KubernetesIntegration
    let pods = PodsFeature()

    init() throws {
        k8s = try makeIntegration("""
            apiVersion: v1
            kind: Config
            clusters:
            - {name: s, cluster: {server: "https://\(staging)"}}
            - {name: p, cluster: {server: "https://\(production)"}}
            contexts:
            - {name: staging, context: {cluster: s, user: u, namespace: team-a}}
            - {name: production, context: {cluster: p, user: u, namespace: team-b}}
            current-context: staging
            users:
            - {name: u, user: {token: t0ken}}
            """)
        dash = try TestHost([k8s, pods])
        k8s.start(host: dash)
        k8s.schedule.stop()
        for host in [staging, production] {
            StubProtocol.serve(host) { request in
                request.url?.path.hasSuffix("/pods") == true
                    ? (200, Data("{\"items\":[{\"metadata\":{\"name\":\"\(host.prefix(4))-0\",\"namespace\":\"team-a\"},\"status\":{\"phase\":\"Running\"}}]}".utf8))
                    : (200, Data(#"{"spec":{"replicas":3}}"#.utf8))
            }
        }
    }

    private func writes(_ host: String) -> [String] {
        StubProtocol.requests(host).filter { $0.httpMethod != "GET" }.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }
    }

    @Test(arguments: ["kubernetes.deployment.restart", "kubernetes.deployment.scale", "kubernetes.pod.delete"])
    func anApprovedChangeStaysOnItsCluster(_ action: String) async throws {
        let proposed = try await dash.propose(action, ["name": "web", "replicas": 5], by: .dashii)
        #expect(proposed.summary.contains("team-a/web") && proposed.summary.hasSuffix(" on staging"))
        k8s.selectedContext = "production"
        let done = try #require(await dash.actionQueue.approve(proposed.id))
        #expect(done.status == .done, "\(done.error ?? "")")
        #expect(writes(production).isEmpty)
        #expect(writes(staging).count == 1 && writes(staging)[0].contains("/namespaces/team-a/"))
    }

    @Test func undoGoesBackToTheSameCluster() async throws {
        let scaled = try await dash.perform("kubernetes.deployment.scale", ["name": "web", "replicas": 5])
        k8s.selectedContext = "production"
        #expect(try await dash.actionQueue.undo(scaled.id).status == .done)
        #expect(writes(production).isEmpty && writes(staging).count == 2)
    }

    @Test func anotherClusterCanBeNamedWithItsOwnNamespace() async throws {
        let proposed = try await dash.propose("kubernetes.deployment.restart", ["name": "web", "context": "production"], by: .dashii)
        #expect(proposed.summary == "Restart deployment team-b/web on production")
        await #expect(throws: ToolError.self) {
            try await dash.propose("kubernetes.deployment.restart", ["name": "web", "context": "elsewhere"], by: .dashii)
        }
        #expect(dash.actionQueue.records.count == 1)
    }

    @Test func aChangeQueuedWithoutItsClusterIsRefused() async throws {
        let restart = try #require(k8s.executors.first { $0.id == "kubernetes.deployment.restart" })
        await #expect(throws: ToolError.self) { _ = try await restart.run(["name": "web"]) }
        #expect(writes(staging).isEmpty)
    }

    @Test func aSwitchHidesTheOtherClustersPods() async throws {
        pods.start(host: dash)
        pods.stop()
        let key = PodsFeature.BrowseKey(context: nil, namespace: "", labelSelector: nil, events: false)
        await pods.refresh(browsing: key)
        #expect(pods.browse(key)?.pods.map(\.name) == ["stag-0"] && pods.browse(key)?.context == "staging")
        k8s.selectedContext = "production"
        #expect(pods.browse(key) == nil)
        await pods.refresh(browsing: key)
        #expect(pods.browse(key)?.pods.map(\.name) == ["prod-0"] && pods.browse(key)?.context == "production")
    }

    /// The dataset SRE and hooks read: the previous cluster's pods aren't the new one's problems.
    @Test func aSwitchDropsTheOtherClustersPodsFromQueries() async throws {
        pods.start(host: dash)
        pods.stop()
        await pods.refresh()
        let dataset = try #require(pods.datasets.first)
        #expect(try await dataset.rows(nil).map { $0["name"] } == ["stag-0"] && pods.watch()["current"] == true)
        StubProtocol.serve(production) { _ in (503, Data("{}".utf8)) }
        k8s.selectedContext = "production"
        await pods.refresh()
        #expect(try await dataset.rows(nil).isEmpty)
        #expect(pods.watch()["current"] == false && pods.watch()["synced_at"] == .null && pods.watch()["error"]?.string != nil)
    }

    /// A widget on another namespace that stops answering is a gap, until it's gone.
    @Test func aWidgetsClusterThatFailsIsAGap() async throws {
        pods.start(host: dash)
        pods.stop()
        await pods.refresh()
        let key = PodsFeature.BrowseKey(context: "production", namespace: "team-b", labelSelector: nil, events: false)
        await pods.refresh(browsing: key)
        #expect(pods.watch()["current"] == true)
        let rows = try await #require(pods.datasets.first).rows(nil)
        #expect(rows.map { $0["stale"] } == [false, false] && rows.allSatisfy { $0["synced_at"]?.string != nil })

        let failing = PodsFeature.BrowseKey(context: "production", namespace: "team-c", labelSelector: nil, events: false)
        StubProtocol.serve(production) { _ in (503, Data("{}".utf8)) }
        await pods.refresh(browsing: failing)
        #expect(pods.watch()["current"] == false && pods.watch()["error"]?.string?.hasPrefix("team-c on production: ") == true)
        // Its widget went away: it isn't asked for any more. (The pods in use are old by then.)
        #expect(pods.watch(at: .now.addingTimeInterval(11 * 60))["error"] == .null)
    }

    @Test func aSlowerWidgetHasLonger() async throws {
        pods.start(host: dash)
        pods.stop()
        #expect(PodsFeature.limit(every: 30) == 600 && PodsFeature.limit(every: 900) == 3600)
        let key = PodsFeature.BrowseKey(context: nil, namespace: "", labelSelector: nil, events: false)
        await pods.refresh(browsing: key, every: 900)
        // A refresh that doesn't say (after a change to a pod) keeps the widget's interval.
        await pods.refresh(browsing: key)
        #expect(pods.isCurrent(key, at: .now.addingTimeInterval(50 * 60)) && !pods.isCurrent(key, at: .now.addingTimeInterval(61 * 60)))
    }

    /// Logs being followed hold their connection: a request on a session closed by a context change
    /// or a kubeconfig reload would end the whole app.
    @Test func aConnectionOutlivesAContextChangeAndAReload() async throws {
        let followed = try #require(k8s.connection), other = try #require(k8s.connection(context: "production"))
        k8s.selectedContext = "production"
        k8s.reload()
        k8s.selectedContext = "staging"
        k8s.rebuild()
        for connection in [followed, other] {
            #expect(try await connection.get("/api/v1/namespaces/team-a/pods", service: "Kubernetes")["items"]?.array?.count == 1)
        }
        // The same context keeps its session, so changing back and forth doesn't pile them up.
        #expect(k8s.connection?.session === followed.session)
    }

    @Test func withoutAKubeconfigItWasNeverSetUp() throws {
        let missing = KubernetesIntegration(configURL: URL(filePath: "/nonexistent/kube/config"), defaults: UserDefaults(suiteName: UUID().uuidString)!)
        #expect(!missing.isSetUp && k8s.isSetUp)
        let none = PodsFeature(), host = try TestHost([missing, none])
        none.start(host: host)
        none.stop()
        missing.start(host: host)
        missing.schedule.stop()
        #expect(missing.exports["watch"]?["set_up"] == false)
        #expect(try !makeIntegration("apiVersion: v1\nkind: Config\ncontexts: []").isSetUp)
    }

    @Test func secretsNeverReachTheStore() async throws {
        let applied = #"{\"env\":[{\"name\":\"DB_PASSWORD\",\"value\":\"hunter2\"}]}"#
        let pod = #"{"kind":"Pod","metadata":{"name":"web","annotations":{"team":"a","kubectl.kubernetes.io/last-applied-configuration":"\#(applied)"}},"#
            + #""spec":{"containers":[{"env":[{"name":"DB_PASSWORD","value":"hunter2"},{"name":"LOG_LEVEL","value":"debug"}]}]}}"#
        StubProtocol.serve(staging) { _ in (200, Data(pod.utf8)) }
        _ = try await dash.fetch("k8s.api", ["path": "/api/v1/namespaces/team-a/pods/web"])
        _ = try await dash.fetch("k8s.describe", ["kind": "pod", "name": "web"])
        for kind in ["k8s.api", "k8s.describe"] {
            let stored = try #require(dash.testSynced.records(kind: kind, scope: k8s.storeScope).first).value.jsonString()
            #expect(!stored.contains("hunter2") && !stored.contains("last-applied") && stored.contains("debug"), "\(kind)")
        }
        await #expect(throws: ToolError.self) { try await dash.fetch("k8s.api", ["path": "/api/v1/namespaces/team-a/secrets/db"]) }
    }

    @Test func aListOfSecretsLosesItsValues() {
        let list: JSONValue = ["kind": "SecretList", "items": [["metadata": ["name": "db"], "data": ["url": "cG9zdGdyZXM", "tls.key": "a2V5"]]]]
        #expect(KubernetesIntegration.withoutSecrets(list)["items"]?[0]?["data"] == ["url": "<redacted>", "tls.key": "<redacted>"])
    }

    @Test func undoOfAChangeFromBeforeSaysItCannot() async throws {
        let store = MemoryActionStore()
        var old = ActionRecord(action: "kubernetes.deployment.scale", input: ["name": "web", "replicas": 5], target: "team-a/web", summary: "Scale", requester: .user,
                               cause: nil, effect: .remoteWrite, risk: .medium, status: .done, maxAttempts: 3)
        old.undo = ActionUndo(action: "kubernetes.deployment.scale", input: ["name": "web", "replicas": 3])
        store.save(old)
        let queue = ActionQueue(store: store, executors: { [k8s] in k8s.executors })
        await #expect(throws: ToolError.self) { try await queue.undo(old.id) }
        #expect(writes(staging).isEmpty)
    }

    @Test func aCutAnswerIsCleanedFirst() async throws {
        let filler = String(repeating: "a", count: 120_000)
        StubProtocol.serve(staging) { _ in (200, Data(#"{"a":[{"name":"DB_PASSWORD","value":"hunter2"}],"b":"\#(filler)"}"#.utf8)) }
        _ = try await dash.fetch("k8s.api", ["path": "/api/v1/nodes"])
        let stored = try #require(dash.testSynced.records(kind: "k8s.api", scope: k8s.storeScope).first).value.jsonString()
        #expect(stored.contains("truncated") && !stored.contains("hunter2"))
    }
}
