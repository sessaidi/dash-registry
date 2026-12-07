import DashKit
import Foundation
import Ingestor

/// What Dash can change in a cluster for the user, run only through the actions queue (DashKit
/// 2.5): the write tools and the pod sheet `perform` these (the user's command), and Dashii, agents
/// and Flows `propose` them (the user approves each).
extension KubernetesIntegration {
    var executors: [ActionExecutor] {
        let namespaceProperty = JSONSchema.string("Namespace; default: the one set in Settings.")
        let deployment: @MainActor (JSONValue) -> String = { [weak self] input in
            "\(input["namespace"]?.string ?? self?.namespace ?? "default")/\(input.string("name"))"
        }
        return [
            ActionExecutor(
                id: "kubernetes.deployment.restart", title: "Restart a deployment",
                summary: "Restart a deployment's pods (kubectl rollout restart).",
                properties: ["name": JSONSchema.string("Deployment name."), "namespace": namespaceProperty], required: ["name"],
                risk: .medium, target: deployment, describe: { "Restart deployment \(deployment($0))" }
            ) { [weak self] input in
                guard let self else { throw ToolError("Kubernetes isn't ready.") }
                let path = try deploymentPath(input)
                try await patch(path, ["spec": ["template": ["metadata": ["annotations": ["kubectl.kubernetes.io/restartedAt": .string(ISO8601DateFormatter().string(from: now()))]]]]],
                                contentType: "application/strategic-merge-patch+json")
                return ["deployment": .string(deployment(input)), "restarted": true]
            },
            ActionExecutor(
                id: "kubernetes.deployment.scale", title: "Scale a deployment",
                summary: "Set a deployment's replica count, 0 to 50 (kubectl scale).",
                properties: ["name": JSONSchema.string("Deployment name."), "namespace": namespaceProperty, "replicas": JSONSchema.integer("Replicas, 0-50.")],
                required: ["name", "replicas"], risk: .medium, idempotent: true, target: deployment,
                describe: { "Scale deployment \(deployment($0)) to \($0["replicas"]?.int ?? 0)" },
                snapshot: { [weak self] input in
                    guard let self else { return .null }
                    return ["replicas": try await requireConnection().get(try deploymentPath(input), service: "Kubernetes")["spec"]?["replicas"] ?? nil]
                },
                undo: { input, before, _ in
                    before["replicas"]?.int.map { ActionUndo(action: "kubernetes.deployment.scale", input: input.merging(["replicas": .number(Double($0))])) }
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("Kubernetes isn't ready.") }
                guard let replicas = input["replicas"]?.int, (0...50).contains(replicas) else { throw ToolError("Replicas must be between 0 and 50.") }
                try await patch(try deploymentPath(input), ["spec": ["replicas": .number(Double(replicas))]], contentType: "application/merge-patch+json")
                return ["deployment": .string(deployment(input)), "replicas": .number(Double(replicas))]
            },
            ActionExecutor(
                id: "kubernetes.pod.delete", title: "Delete a pod",
                summary: "Delete a pod; its controller (a deployment, a job…) usually starts a new one. Optionally on another kubeconfig context.",
                properties: ["name": JSONSchema.string("Pod name."), "namespace": namespaceProperty, "context": JSONSchema.string("Kubeconfig context; default: the one Dash uses.")],
                required: ["name"], risk: .medium, idempotent: true, target: deployment,
                describe: { input in "Delete pod \(deployment(input))" + (input["context"]?.string.map { " on \($0)" } ?? "") }
            ) { [weak self] input in
                guard let self else { throw ToolError("Kubernetes isn't ready.") }
                let space = input["namespace"]?.string ?? namespace, name = input.string("name")
                guard Self.validNamespace(space), Self.validName(name) else { throw ToolError("\"\(space)/\(name)\" is not a valid pod.") }
                let context = input["context"]?.string
                guard let connection = context.map({ connection(context: $0) }) ?? connection else {
                    throw ToolError(blockingProblem ?? "Kubernetes can't reach \(context ?? "the current context").")
                }
                guard let url = connection.url("/api/v1/namespaces/\(space)/pods/\(name)") else { throw ToolError("Bad pod path.") }
                do {
                    _ = try await connection.send(try HTTP.request(url, method: "DELETE"), service: "Kubernetes")
                } catch let error as HTTPError where error.status == 404 {
                    // Already gone (a retry after a first try that landed).
                }
                return ["pod": .string("\(space)/\(name)"), "deleted": true]
            },
        ]
    }

    /// Runs one of the cluster's actions because the user asked here (a write tool, the pod sheet).
    func performAction(_ action: String, _ input: JSONValue, cause: String = "From Kubernetes") async throws -> JSONValue {
        guard let host else { throw ToolError("Kubernetes isn't started.") }
        return try await host.perform(action, input, cause: cause).result ?? .null
    }

    private func deploymentPath(_ input: JSONValue) throws -> String {
        let space = input["namespace"]?.string?.trimmingCharacters(in: .whitespaces).nilIfEmpty ?? namespace
        let name = input.string("name")
        guard Self.validNamespace(space) else { throw ToolError("\"\(space)\" is not a valid namespace name.") }
        guard Self.validName(name) else { throw ToolError("\"\(name)\" is not a valid deployment name.") }
        return "/apis/apps/v1/namespaces/\(space)/deployments/\(name)"
    }

    private func patch(_ path: String, _ body: JSONValue, contentType: String) async throws {
        let connection = try requireConnection()
        guard let url = connection.url(path) else { throw ToolError("Bad path \(path)") }
        var request = URLRequest(url: url)
        request.httpMethod = "PATCH"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.jsonString().utf8)
        _ = try await connection.send(request, service: "Kubernetes")
    }
}
