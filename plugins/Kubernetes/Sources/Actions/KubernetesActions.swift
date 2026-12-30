import DashKit
import Foundation
import Ingestor

/// What Dash can change in a cluster for the user, run only through the actions queue (DashKit
/// 2.5): the write tools and the pod sheet `perform` these (the user's command), and Dashii, agents
/// and Flows `propose` them (the user approves each).
///
/// The cluster and the namespace are written into the action when it's asked for (`settled`): the
/// card names them, and what runs later, or is undone, goes there even if the user has switched to
/// another context meanwhile.
extension KubernetesIntegration {
    var executors: [ActionExecutor] {
        let namespaceProperty = JSONSchema.string("Namespace; default: the one set in Settings.")
        let contextProperty = JSONSchema.string("Kubeconfig context; default: the one Dash uses now.")
        let object: @MainActor (JSONValue) -> String = { "\($0.string("namespace"))/\($0.string("name"))" }
        let place: @MainActor (JSONValue) -> String = { "on \($0.string("context"))" }
        let settle: @MainActor (JSONValue) throws -> JSONValue = { [weak self] input in
            guard let self else { throw ToolError("Kubernetes isn't ready.") }
            return try settled(input)
        }
        return [
            ActionExecutor(
                id: "kubernetes.deployment.restart", title: "Restart a deployment",
                summary: "Restart a deployment's pods (kubectl rollout restart).",
                properties: ["name": JSONSchema.string("Deployment name."), "namespace": namespaceProperty, "context": contextProperty], required: ["name"],
                risk: .medium, target: object, describe: { "Restart deployment \(object($0)) \(place($0))" }
            ) { [weak self] input in
                guard let self else { throw ToolError("Kubernetes isn't ready.") }
                try await patch(input, ["spec": ["template": ["metadata": ["annotations": ["kubectl.kubernetes.io/restartedAt": .string(ISO8601DateFormatter().string(from: now()))]]]]],
                                contentType: "application/strategic-merge-patch+json")
                return ["deployment": .string(object(input)), "restarted": true]
            }.resolving(settle),
            ActionExecutor(
                id: "kubernetes.deployment.scale", title: "Scale a deployment",
                summary: "Set a deployment's replica count, 0 to 50 (kubectl scale).",
                properties: ["name": JSONSchema.string("Deployment name."), "namespace": namespaceProperty, "context": contextProperty, "replicas": JSONSchema.integer("Replicas, 0-50.")],
                required: ["name", "replicas"], risk: .medium, idempotent: true, target: object,
                describe: { "Scale deployment \(object($0)) to \($0["replicas"]?.int ?? 0) \(place($0))" },
                snapshot: { [weak self] input in
                    guard let self else { return .null }
                    return ["replicas": try await cluster(of: input).get(try deploymentPath(input), service: "Kubernetes")["spec"]?["replicas"] ?? nil]
                },
                undo: { input, before, _ in
                    before["replicas"]?.int.map { ActionUndo(action: "kubernetes.deployment.scale", input: input.merging(["replicas": .number(Double($0))])) }
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("Kubernetes isn't ready.") }
                let replicas = try Self.replicas(input)
                try await patch(input, ["spec": ["replicas": .number(Double(replicas))]], contentType: "application/merge-patch+json")
                return ["deployment": .string(object(input)), "replicas": .number(Double(replicas))]
            }.resolving { input in
                _ = try Self.replicas(input)
                return try settle(input)
            },
            ActionExecutor(
                id: "kubernetes.pod.delete", title: "Delete a pod",
                summary: "Delete a pod; its controller (a deployment, a job…) usually starts a new one. Optionally on another kubeconfig context.",
                properties: ["name": JSONSchema.string("Pod name."), "namespace": namespaceProperty, "context": contextProperty],
                required: ["name"], risk: .medium, idempotent: true, target: object,
                describe: { "Delete pod \(object($0)) \(place($0))" }
            ) { [weak self] input in
                guard let self else { throw ToolError("Kubernetes isn't ready.") }
                let connection = try cluster(of: input)
                let space = input.string("namespace"), name = input.string("name")
                guard Self.validNamespace(space), Self.validName(name) else { throw ToolError("\"\(space)/\(name)\" is not a valid pod.") }
                guard let url = connection.url("/api/v1/namespaces/\(space)/pods/\(name)") else { throw ToolError("Bad pod path.") }
                do {
                    _ = try await connection.send(try HTTP.request(url, method: "DELETE"), service: "Kubernetes")
                } catch let error as HTTPError where error.status == 404 {
                    // Already gone (a retry after a first try that landed).
                }
                return ["pod": .string("\(space)/\(name)"), "deleted": true]
            }.resolving(settle),
        ]
    }

    /// Runs one of the cluster's actions because the user asked here (a write tool, the pod sheet).
    func performAction(_ action: String, _ input: JSONValue, cause: String = "From Kubernetes") async throws -> JSONValue {
        guard let host else { throw ToolError("Kubernetes isn't started.") }
        return try await host.perform(action, input, cause: cause).result ?? .null
    }

    /// The input with its cluster and namespace written down and its names checked: what the card
    /// shows, and all a run or an Undo goes by.
    private func settled(_ input: JSONValue) throws -> JSONValue {
        let given = input["context"]?.string?.trimmingCharacters(in: .whitespaces).nilIfEmpty
        guard let context = given ?? activeContext else { throw ToolError("Choose a Kubernetes context in Settings › Kubernetes first.") }
        guard contextNames.contains(context) else { throw ToolError("Your kubeconfig has no context named \"\(context)\".") }
        // Another cluster has its own default namespace; the one in Settings is for the one in use.
        let own = context == activeContext ? namespace : (try? config?.resolve(context))?.namespace ?? "default"
        let space = input["namespace"]?.string?.trimmingCharacters(in: .whitespaces).nilIfEmpty ?? own
        let name = input.string("name").trimmingCharacters(in: .whitespaces)
        guard Self.validNamespace(space) else { throw ToolError("\"\(space)\" is not a valid namespace name.") }
        guard Self.validName(name) else { throw ToolError("\"\(name)\" is not a valid name.") }
        return input.merging(["context": .string(context), "namespace": .string(space), "name": .string(name)])
    }

    /// The cluster an action was asked for, never just the one in use. An action queued before
    /// Dash wrote it down doesn't say which: it has to be asked for again.
    private func cluster(of input: JSONValue) throws -> IntegrationConnection {
        guard let context = input["context"]?.string?.nilIfEmpty, input["namespace"]?.string?.nilIfEmpty != nil else {
            throw ToolError("This was asked for before Dash recorded which cluster it's for. Ask for it again.")
        }
        guard let connection = connection(context: context) else {
            throw ToolError("Can't reach \(context): " + (context == activeContext ? blockingProblem ?? "it isn't connected." : "check it in Settings › Kubernetes."))
        }
        return connection
    }

    private static func replicas(_ input: JSONValue) throws -> Int {
        guard let replicas = input["replicas"]?.int, (0...50).contains(replicas) else { throw ToolError("Replicas must be between 0 and 50.") }
        return replicas
    }

    private func deploymentPath(_ input: JSONValue) throws -> String {
        let space = input.string("namespace"), name = input.string("name")
        guard Self.validNamespace(space), Self.validName(name) else { throw ToolError("\"\(space)/\(name)\" is not a valid deployment.") }
        return "/apis/apps/v1/namespaces/\(space)/deployments/\(name)"
    }

    private func patch(_ input: JSONValue, _ body: JSONValue, contentType: String) async throws {
        let connection = try cluster(of: input), path = try deploymentPath(input)
        guard let url = connection.url(path) else { throw ToolError("Bad path \(path)") }
        var request = URLRequest(url: url)
        request.httpMethod = "PATCH"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.jsonString().utf8)
        _ = try await connection.send(request, service: "Kubernetes")
    }
}
