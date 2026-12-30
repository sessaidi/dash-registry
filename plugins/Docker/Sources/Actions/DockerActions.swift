import DashKit
import Foundation
import Ingestor

/// What Dash can change in the Docker engine for the user, run only through the actions queue
/// (DashKit 2.5): the change tools and DashQL verbs `perform` these (the user's command), and
/// Dashii, agents and Flows `propose` them (the user approves each).
///
/// The engine is written into the action when it's asked for (`settled`): with several installed
/// (Docker Desktop, Colima, OrbStack…), what runs later, or is undone, goes to the one the card named.
extension DockerIntegration {
    var executors: [ActionExecutor] {
        unsettledExecutors.map { executor in
            executor.resolving { [weak self] input in
                guard let self else { throw ToolError("Docker isn't ready.") }
                return try settled(input)
            }
        }
    }

    private var unsettledExecutors: [ActionExecutor] {
        let id = Self.idProperty
        let place: @MainActor (JSONValue) -> String = { $0["socket"]?.string.map { " on \(($0 as NSString).abbreviatingWithTildeInPath)" } ?? "" }
        let target: @MainActor (JSONValue) -> String = { $0.string("id") }
        func power(_ verb: String, _ title: String, reverse: String?) -> ActionExecutor {
            var undo: (@MainActor (JSONValue, JSONValue, JSONValue) -> ActionUndo?)?
            if let reverse { undo = { input, _, _ in ActionUndo(action: reverse, input: input) } }
            let verbTitle = String(title.split(separator: " ").first ?? "")
            let describe: @MainActor (JSONValue) -> String = { "\(verbTitle) container \($0.string("id"))\(place($0))" }
            return ActionExecutor(
                id: "docker.container.\(verb)", title: title, summary: "\(title) (docker \(verb)).",
                properties: ["id": id], required: ["id"], risk: verb == "start" ? .low : .medium, idempotent: true, target: target,
                describe: describe, undo: undo
            ) { [weak self] input in
                guard let self else { throw ToolError("Docker isn't ready.") }
                let container = try Self.id(input)
                let connection = try engine(of: input)
                guard let url = connection.url(try Self.containerPath(container, verb)) else { throw ToolError("Bad id") }
                noteAction(on: container)
                let (_, response) = try await connection.send(try HTTP.request(url, method: "POST"), service: "Docker")
                host?.emit("docker.container.\(verb)", from: self, title: "Ran \(verb) on container \(container)")
                return ["ok": true, "id": .string(container), "action": .string(verb),
                        "note": response.statusCode == 304 ? "Container was already in that state." : nil]
            }
        }
        return [
            power("start", "Start a container", reverse: "docker.container.stop"),
            power("stop", "Stop a container", reverse: "docker.container.start"),
            power("restart", "Restart a container", reverse: nil),
            power("pause", "Pause a container", reverse: "docker.container.unpause"),
            power("unpause", "Unpause a container", reverse: "docker.container.pause"),
            ActionExecutor(
                id: "docker.container.kill", title: "Kill a container",
                summary: "Send a container's main process a signal (default SIGKILL).",
                properties: ["id": id, "signal": JSONSchema.string("SIGTERM, SIGINT, SIGHUP… (default SIGKILL).")], required: ["id"],
                risk: .high, idempotent: true, target: target,
                describe: { "Kill container \($0.string("id"))" + ($0["signal"]?.string.map { " with \($0)" } ?? "") + place($0) }
            ) { [weak self] input in
                guard let self else { throw ToolError("Docker isn't ready.") }
                let container = try Self.id(input)
                var path = try Self.containerPath(container, "kill")
                if let signal = input["signal"]?.string {
                    guard signal.allSatisfy({ $0.isLetter || $0.isNumber }) else { throw ToolError("Invalid signal \(signal)") }
                    path += "?signal=\(signal)"
                }
                noteAction(on: container)
                _ = try await raw(path, method: "POST", on: engine(of: input))
                host?.emit("docker.container.kill", from: self, title: "Ran kill on container \(container)")
                return ["ok": true, "id": .string(container), "action": "kill"]
            },
            ActionExecutor(
                id: "docker.container.remove", title: "Remove a container",
                summary: "Remove a stopped container (docker rm). With force, a running one too; with volumes, its anonymous volumes as well.",
                properties: ["id": id, "force": JSONSchema.boolean("Kill and remove a running container."),
                             "volumes": JSONSchema.boolean("Also remove its anonymous volumes.")],
                required: ["id"], risk: .high, idempotent: true, target: target,
                describe: { input in
                    let extras = [input["force"]?.bool == true ? "force" : nil, input["volumes"]?.bool == true ? "with its volumes" : nil].compactMap { $0 }
                    return "Remove container \(input.string("id"))" + (extras.isEmpty ? "" : " (\(extras.joined(separator: ", ")))") + place(input)
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("Docker isn't ready.") }
                let container = try Self.id(input)
                let path = try Self.containerPath(container, "").dropLast() + "?force=\(input["force"]?.bool == true ? 1 : 0)&v=\(input["volumes"]?.bool == true ? 1 : 0)"
                noteAction(on: container)
                _ = try await raw(String(path), method: "DELETE", on: engine(of: input))
                host?.emit("docker.container.removed", from: self, title: "Removed container \(container)")
                return ["ok": true, "removed": .string(container)]
            },
            ActionExecutor(
                id: "docker.container.exec", title: "Run a command in a container",
                summary: "Run a command inside a running container (docker exec, no TTY) and return its output and exit code. Times out after 60 seconds.",
                properties: ["id": id, "command": ["type": "array", "items": ["type": "string"], "description": "The command and its arguments, e.g. [\"ls\", \"-la\", \"/app\"]."],
                             "workdir": JSONSchema.string("Working directory."), "user": JSONSchema.string("User to run as.")],
                required: ["id", "command"], risk: .high, target: target,
                describe: { "Run “\(($0["command"]?.array?.compactMap(\.string) ?? []).joined(separator: " "))” in container \($0.string("id"))\(place($0))" }
            ) { [weak self] input in
                guard let self else { throw ToolError("Docker isn't ready.") }
                let container = try Self.id(input)
                let command = input["command"]?.array?.compactMap(\.string) ?? []
                guard !command.isEmpty else { throw ToolError("Missing command") }
                var body: [String: JSONValue] = ["Cmd": .array(command.map { .string($0) }), "AttachStdout": true, "AttachStderr": true, "Tty": false]
                if let workdir = input["workdir"]?.string { body["WorkingDir"] = .string(workdir) }
                if let user = input["user"]?.string { body["User"] = .string(user) }
                let engine = try engine(of: input)
                let created = try await json(try Self.containerPath(container, "exec"), method: "POST", body: .object(body), on: engine)
                guard let execID = created["Id"]?.string else { throw ToolError("Docker did not create the exec.") }
                let output = try await raw(try Self.objectPath("exec", execID, "start"), method: "POST", body: ["Detach": false, "Tty": false], timeout: 60, on: engine)
                let result = try await json(try Self.objectPath("exec", execID), on: engine)
                let (text, truncated) = DockerLogs.truncate(DockerLogs.text(output, markStderr: true))
                host?.emit("docker.container.exec", from: self, title: "Ran \(command.joined(separator: " ")) in \(container)")
                return Sanitizer.clean(["exit_code": result["ExitCode"] ?? .null, "output": .string(text), "truncated": .bool(truncated)])
            },
            ActionExecutor(
                id: "docker.image.pull", title: "Pull an image",
                summary: "Pull an image from its registry (docker pull). Waits up to 10 minutes.",
                properties: ["image": JSONSchema.string("e.g. postgres:16 or ghcr.io/org/app:1.2. Without a tag, latest.")], required: ["image"],
                idempotent: true, target: { $0.string("image") }, describe: { "Pull image \($0.string("image"))\(place($0))" }
            ) { [weak self] input in
                guard let self else { throw ToolError("Docker isn't ready.") }
                let image = input.string("image")
                guard !image.isEmpty else { throw ToolError("Missing image") }
                _ = try Self.objectPath("images", image)
                let encoded = image.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? image
                let tagged = image.split(separator: "/").last?.contains(":") == true || image.contains("@")
                let data = try await raw("/images/create?fromImage=\(encoded)" + (tagged ? "" : "&tag=latest"), method: "POST", timeout: 600, on: engine(of: input))
                let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { try? JSONValue.parse(Data($0.utf8)) }
                if let failure = lines.first(where: { $0["error"] != nil }) { throw ToolError(failure["error"]?.string ?? "Pull failed") }
                host?.emit("docker.image.pulled", from: self, title: "Pulled \(image)")
                return ["ok": true, "image": .string(image), "status": lines.last?["status"] ?? .null]
            },
            ActionExecutor(
                id: "docker.system.prune", title: "Free space",
                summary: "Remove stopped containers, dangling images, unused networks or build cache (docker … prune). Volumes are never pruned.",
                properties: ["what": JSONSchema.string("What to remove.", enum: ["containers", "images", "networks", "build_cache"])], required: ["what"],
                risk: .medium, idempotent: true, target: { $0.string("what") },
                describe: { "Prune unused Docker \($0.string("what").replacingOccurrences(of: "_", with: " "))\(place($0))" }
            ) { [weak self] input in
                guard let self else { throw ToolError("Docker isn't ready.") }
                let paths = ["containers": "/containers/prune", "images": "/images/prune", "networks": "/networks/prune", "build_cache": "/build/prune"]
                let what = input.string("what")
                guard let path = paths[what] else { throw ToolError("what must be containers, images, networks or build_cache") }
                let result = try await json(path, method: "POST", timeout: 300, on: engine(of: input))
                let removed = (result["ContainersDeleted"] ?? result["ImagesDeleted"] ?? result["NetworksDeleted"] ?? result["CachesDeleted"])?.array?.count ?? 0
                host?.emit("docker.pruned", from: self, title: "Pruned Docker \(what.replacingOccurrences(of: "_", with: " "))")
                return ["removed": .number(Double(removed)), "space_reclaimed": .string(Self.bytes(result["SpaceReclaimed"]?.double ?? 0))]
            },
        ]
    }

    /// The input with its engine written down: the socket in use, or one the caller named that Dash
    /// knows. Links are followed: /var/run/docker.sock moves from one engine to another.
    private func settled(_ input: JSONValue) throws -> JSONValue {
        guard transport == nil else { return input }
        func real(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
        guard let given = DockerSocket.normalize(input["socket"]?.string) else {
            guard let socketPath else { throw ToolError("No Docker socket found. Start Docker or set the socket in Settings → Docker.") }
            return input.merging(["socket": .string(real(socketPath))])
        }
        let known = ([socketPath].compactMap { $0 } + DockerSocket.candidates()).map(real)
        guard known.contains(real(given)) else { throw ToolError("Dash doesn't use a Docker engine at \(given).") }
        return input.merging(["socket": .string(real(given))])
    }

    /// The engine an action was asked for, never just the one in use.
    private func engine(of input: JSONValue) throws -> IntegrationConnection {
        if transport != nil { return try requireConnection() }
        guard let socket = input["socket"]?.string else {
            throw ToolError("This was asked for before Dash recorded which Docker engine it's for. Ask for it again.")
        }
        return connection(socket: socket)
    }

    /// Runs one of Docker's actions because the user asked here (a change tool, a DashQL verb).
    func performAction(_ action: String, _ input: JSONValue) async throws -> JSONValue {
        guard let host else { throw ToolError("Docker isn't started.") }
        return try await host.perform(action, input, cause: "From Docker").result ?? .null
    }
}
