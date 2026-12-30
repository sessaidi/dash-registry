import DashKit
import Foundation
import Ingestor

/// Dashii and agents get the readers: they answer from what the fetchers stored in Dash. Nothing
/// they get calls the cluster; `data_fetch k8s.<what>` does. Besides the readers: the kubeconfig's
/// contexts (read locally) and the two writes, which only the user approves and never reach Dashii.
extension KubernetesIntegration {
    var tools: [DashiiTool] { [contextsTool] + readers + writeTools }

    static let maxCharacters = 100_000

    /// Rejects anything that isn't a plain read of something that isn't secret: full URLs, `..`,
    /// watches, follows, streaming subresources and Secrets. Judged on the decoded path, as the
    /// API server reads it.
    static func checkReadOnly(_ path: String) throws {
        let target = try RequestTarget(path)
        let parts = target.segments.map { $0.lowercased() }
        let streaming: Set<String> = ["exec", "attach", "portforward", "proxy"]
        if let segment = parts.first(where: { streaming.contains($0) }) {
            throw ToolError("\(segment) is not a read-only request; k8s.api only reads resources.")
        }
        // The old form of a watch: /api/v1/watch/… and /apis/<group>/<version>/watch/….
        if parts.dropFirst(2).first == "watch" || (parts.first == "apis" && parts.dropFirst(3).first == "watch") {
            throw ToolError("Watches stream forever; ask for a plain list instead.")
        }
        for item in target.query where ["watch", "follow"].contains(item.name.lowercased()) && !["false", "0"].contains(item.value?.lowercased() ?? "") {
            throw ToolError("\(item.name) requests stream forever; ask for a plain list instead.")
        }
        // A namespace may be called "secrets"; anything else by that name is the resource.
        if parts.indices.contains(where: { parts[$0] == "secrets" && ($0 == 0 || parts[$0 - 1] != "namespaces") }) {
            throw ToolError("Dash never reads Secret values. k8s.list and k8s.describe with kind secret give their names and keys.")
        }
    }

    /// An answer as Dash may keep it: a Secret's values, and the copy of the whole object kubectl
    /// leaves in an annotation (a Secret's values or a pod's variables again), are gone; so are
    /// values whose name says they're secret.
    static func withoutSecrets(_ value: JSONValue) -> JSONValue { Sanitizer.clean(stripped(value)) }

    private static func stripped(_ value: JSONValue) -> JSONValue {
        switch value {
        case .array(let items): return .array(items.map(stripped))
        case .object(var fields):
            let secret = fields["kind"]?.string == "Secret"
            for (name, field) in fields {
                if secret, name == "data" || name == "stringData" {
                    fields[name] = .object((field.object ?? [:]).mapValues { _ in "<redacted>" })
                } else {
                    fields[name] = stripped(field)
                }
            }
            fields["kubectl.kubernetes.io/last-applied-configuration"] = nil
            return .object(fields)
        default: return value
        }
    }

    static func validNamespace(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 63 && text.allSatisfy { ($0.isASCII && ($0.isLowercase || $0.isNumber)) || $0 == "-" }
            && text.first != "-" && text.last != "-"
    }

    func requireConnection() throws -> IntegrationConnection {
        guard let connection else { throw ToolError(blockingProblem ?? "Set up Kubernetes in Settings › Kubernetes.") }
        return connection
    }

    /// GETs a path and returns JSON, or text cut at `maxCharacters`.
    static func get(_ path: String, connection: IntegrationConnection) async throws -> JSONValue {
        try await get(path, client: IngestClient(connection: connection, service: "Kubernetes", scope: "k8s:"))
    }

    /// The same through a client (retries, rate-limit pause).
    static func get(_ path: String, client: IngestClient) async throws -> JSONValue {
        let data = try await client.data(path)
        // Cleaned before it's cut: cut JSON is only text, where a value can't be told by its name.
        let json = (try? JSONValue.parse(data)).map(withoutSecrets)
        let text = json?.jsonString() ?? String(decoding: data, as: UTF8.self)
        if text.count > maxCharacters { return .string(String(text.prefix(maxCharacters)) + "\n[truncated]") }
        return json ?? .string(text)
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
