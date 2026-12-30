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
