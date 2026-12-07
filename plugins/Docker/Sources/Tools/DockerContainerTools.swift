import DashKit
import Foundation

/// The tools: readers for Dashii and agents; start/stop/restart and the other changes for the user (asked first).
extension DockerIntegration {
    func requireConnection() throws -> IntegrationConnection {
        guard let connection else { throw ToolError("No Docker socket found. Start Docker or set the socket in Settings → Docker.") }
        return connection
    }

    nonisolated static func containerPath(_ reference: String, _ suffix: String) throws -> String {
        var name = reference.trimmingCharacters(in: .whitespaces)
        if name.hasPrefix("/") { name.removeFirst() }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        guard !name.isEmpty, name.unicodeScalars.allSatisfy(allowed.contains), name != ".", name != ".." else {
            throw ToolError("Invalid container id or name: \(reference)")
        }
        return "/containers/\(name)/\(suffix)"
    }

    /// The readers of what Dash fetched, then the changes only the user makes.
    var tools: [DashiiTool] {
        readers + [
            DashiiTool(
                name: "docker_container_action", description: "Start, stop or restart a Docker container.",
                properties: [
                    "id": JSONSchema.string("Container id, id prefix or name."),
                    "action": JSONSchema.string("What to do.", enum: ["start", "stop", "restart"]),
                ], required: ["id", "action"], requiresApproval: true, writesRemotely: true
            ) { [weak self] input in
                guard let self else { return .null }
                let action = input["action"]?.string ?? ""
                guard ["start", "stop", "restart"].contains(action) else { throw ToolError("action must be start, stop or restart") }
                return try await performAction("docker.container.\(action)", ["id": input["id"] ?? .null])
            },
        ] + changeTools
    }

    /// The parts of GET /containers/{id}/json worth showing; environment variables are left out (secrets).
    nonisolated static func inspectSummary(_ info: JSONValue) -> JSONValue {
        var state = info["State"]?.object ?? [:]
        if var health = state["Health"]?.object {
            health["Log"] = health["Log"]?.array.map { .array(Array($0.suffix(3))) }
            state["Health"] = .object(health)
        }
        let config = info["Config"]
        let mounts: [JSONValue] = (info["Mounts"]?.array ?? []).map {
            ["type": $0["Type"] ?? .null, "source": $0["Source"] ?? .null, "destination": $0["Destination"] ?? .null, "rw": $0["RW"] ?? .null]
        }
        let name = info["Name"]?.string.map { $0.hasPrefix("/") ? String($0.dropFirst()) : $0 }
        return [
            "id": info["Id"] ?? .null,
            "name": name.map { .string($0) } ?? .null,
            "image": config?["Image"] ?? .null,
            "created": info["Created"] ?? .null,
            "state": .object(state),
            "restartCount": info["RestartCount"] ?? .null,
            "command": config?["Cmd"] ?? .null,
            "entrypoint": config?["Entrypoint"] ?? .null,
            "workingDir": config?["WorkingDir"] ?? .null,
            "labels": config?["Labels"] ?? .null,
            "ports": info["NetworkSettings"]?["Ports"] ?? .null,
            "mounts": .array(mounts),
            "restartPolicy": info["HostConfig"]?["RestartPolicy"] ?? .null,
        ]
    }
}
