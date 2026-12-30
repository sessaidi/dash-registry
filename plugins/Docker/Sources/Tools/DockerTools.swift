import DashKit
import Foundation
import Ingestor

/// The engine's answers shaped like the docker CLI's (stats, images, events…), and the changes
/// the user can make: pause, kill, remove, exec, pull, prune.
extension DockerIntegration {
    // MARK: Pure helpers (tested)

    /// The Engine's `filters` query value: `{"label":["a=b"],"status":["running"]}`, URL-encoded.
    nonisolated static func filtersQuery(_ filters: [String: [String]]) -> String? {
        let kept = filters.filter { !$0.value.isEmpty }
        guard !kept.isEmpty else { return nil }
        let json = JSONValue.object(kept.mapValues { .array($0.map { .string($0) }) }).jsonString()
        return "filters=" + (json.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? json)
    }

    /// `docker stats --no-stream` for one container, from GET /containers/{id}/stats?stream=false.
    nonisolated static func statsSummary(_ stats: JSONValue) -> JSONValue {
        let cpu = stats["cpu_stats"]
        let previous = stats["precpu_stats"]
        let cpuDelta = (cpu?["cpu_usage"]?["total_usage"]?.double ?? 0) - (previous?["cpu_usage"]?["total_usage"]?.double ?? 0)
        let systemDelta = (cpu?["system_cpu_usage"]?.double ?? 0) - (previous?["system_cpu_usage"]?.double ?? 0)
        let cpus = cpu?["online_cpus"]?.double ?? Double(cpu?["cpu_usage"]?["percpu_usage"]?.array?.count ?? 1)
        let cpuPercent = systemDelta > 0 && cpuDelta > 0 ? cpuDelta / systemDelta * cpus * 100 : 0

        let memory = stats["memory_stats"]
        // Like the CLI: page cache doesn't count as used.
        let cache = memory?["stats"]?["inactive_file"]?.double ?? memory?["stats"]?["cache"]?.double ?? 0
        let used = max(0, (memory?["usage"]?.double ?? 0) - cache)
        let limit = memory?["limit"]?.double ?? 0

        var received = 0.0
        var sent = 0.0
        for network in (stats["networks"]?.object ?? [:]).values {
            received += network["rx_bytes"]?.double ?? 0
            sent += network["tx_bytes"]?.double ?? 0
        }
        var read = 0.0
        var written = 0.0
        for entry in stats["blkio_stats"]?["io_service_bytes_recursive"]?.array ?? [] {
            switch entry["op"]?.string?.lowercased() {
            case "read": read += entry["value"]?.double ?? 0
            case "write": written += entry["value"]?.double ?? 0
            default: break
            }
        }
        let name = stats["name"]?.string.map { $0.hasPrefix("/") ? String($0.dropFirst()) : $0 }
        return [
            "name": name.map { .string($0) } ?? .null,
            "cpu_percent": .number((cpuPercent * 100).rounded() / 100),
            "memory": .string("\(bytes(used)) / \(bytes(limit))"),
            "memory_percent": .number(limit > 0 ? (used / limit * 10_000).rounded() / 100 : 0),
            "network_rx_tx": .string("\(bytes(received)) / \(bytes(sent))"),
            "block_read_write": .string("\(bytes(read)) / \(bytes(written))"),
            "pids": stats["pids_stats"]?["current"] ?? .null,
        ]
    }

    /// Bytes as the CLI shows them: 512B, 1.5KiB, 20.3MiB, 1.2GiB.
    nonisolated static func bytes(_ value: Double) -> String {
        let units = ["B", "KiB", "MiB", "GiB", "TiB"]
        var amount = value
        var unit = 0
        while amount >= 1024, unit < units.count - 1 {
            amount /= 1024
            unit += 1
        }
        return unit == 0 ? "\(Int(amount))B" : String(format: "%.1f%@", amount, units[unit])
    }

    /// One line of GET /images/json.
    nonisolated static func imageSummary(_ image: JSONValue) -> JSONValue {
        let tags = image["RepoTags"]?.array?.compactMap(\.string).filter { $0 != "<none>:<none>" } ?? []
        return [
            "id": .string(String((image["Id"]?.string ?? "").replacingOccurrences(of: "sha256:", with: "").prefix(12))),
            "tags": .array(tags.map { .string($0) }),
            "dangling": .bool(tags.isEmpty),
            "size": .string(bytes(image["Size"]?.double ?? 0)),
            "created": image["Created"]?.double.map { .string(Date(timeIntervalSince1970: $0).formatted(.iso8601)) } ?? .null,
            "containers": image["Containers"] ?? .null,
        ]
    }

    /// Containers grouped by Compose project and service, from their com.docker.compose labels.
    nonisolated static func composeProjects(_ containers: JSONValue) -> JSONValue {
        var projects: [String: [String: [JSONValue]]] = [:]
        for container in containers.array ?? [] {
            let labels = container["Labels"]
            guard let project = labels?["com.docker.compose.project"]?.string else { continue }
            let service = labels?["com.docker.compose.service"]?.string ?? "?"
            let summary = DockerContainer(json: container)?.json ?? .null
            projects[project, default: [:]][service, default: []].append(summary)
        }
        return .array(projects.keys.sorted().map { project in
            let services = projects[project] ?? [:]
            let running = services.values.joined().filter { $0["state"]?.string == "running" }.count
            let total = services.values.joined().count
            return ["project": .string(project), "running": .string("\(running)/\(total)"),
                    "services": .object(services.mapValues { .array($0) })]
        })
    }

    /// One line per event of GET /events (a JSON object per line).
    nonisolated static func eventLines(_ data: Data) -> [JSONValue] {
        String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
            guard let event = try? JSONValue.parse(Data(line.utf8)) else { return nil }
            let attributes = event["Actor"]?["Attributes"]
            let time = event["time"]?.double.map { Date(timeIntervalSince1970: $0).formatted(.iso8601) }
            return [
                "time": time.map { .string($0) } ?? .null,
                "type": event["Type"] ?? .null,
                "action": event["Action"] ?? event["status"] ?? .null,
                "name": attributes?["name"] ?? .null,
                "image": attributes?["image"] ?? .null,
                "exit_code": attributes?["exitCode"] ?? .null,
            ]
        }
    }

    /// `docker system df` from GET /system/df.
    nonisolated static func diskUsage(_ df: JSONValue) -> JSONValue {
        func sum(_ items: [JSONValue]?, _ key: String) -> Double { (items ?? []).reduce(0) { $0 + ($1[key]?.double ?? 0) } }
        let images = df["Images"]?.array
        let containers = df["Containers"]?.array
        let volumes = df["Volumes"]?.array
        let cache = df["BuildCache"]?.array
        return [
            "images": ["count": .number(Double(images?.count ?? 0)), "size": .string(bytes(sum(images, "Size"))),
                       "unused": .number(Double(images?.filter { ($0["Containers"]?.int ?? 0) == 0 }.count ?? 0))],
            "containers": ["count": .number(Double(containers?.count ?? 0)), "writable_layers": .string(bytes(sum(containers, "SizeRw")))],
            "volumes": ["count": .number(Double(volumes?.count ?? 0)),
                        "size": .string(bytes((volumes ?? []).reduce(0) { $0 + max(0, $1["UsageData"]?["Size"]?.double ?? 0) }))],
            "build_cache": ["count": .number(Double(cache?.count ?? 0)), "size": .string(bytes(sum(cache, "Size")))],
            "layers_size": .string(bytes(df["LayersSize"]?.double ?? 0)),
        ]
    }

    /// Image references and volume/network names go into paths; keep them to what Docker allows.
    nonisolated static func objectPath(_ prefix: String, _ reference: String, _ suffix: String = "json") throws -> String {
        let name = reference.trimmingCharacters(in: .whitespaces)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-:/@")
        guard !name.isEmpty, name.unicodeScalars.allSatisfy(allowed.contains), !name.contains(".."), !name.hasPrefix("/") else {
            throw ToolError("Invalid name: \(reference)")
        }
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "_.-"))) ?? name
        return "/\(prefix)/\(encoded)/\(suffix)"
    }

    // MARK: Engine calls

    /// A GET goes through `ingestClient` (retries); anything else is one of Docker's actions, sent
    /// once, on the engine the action is for (`engine`).
    func raw(_ path: String, method: String = "GET", body: JSONValue? = nil, timeout: TimeInterval? = nil, on engine: IntegrationConnection? = nil) async throws -> Data {
        if method == "GET", body == nil, engine == nil { return try await ingestClient.data(path, timeout: timeout) }
        let connection = try engine ?? requireConnection()
        guard let url = connection.url(path) else { throw ToolError("Bad path \(path)") }
        var request = try HTTP.request(url, method: method, body: body)
        if let timeout { request.timeoutInterval = timeout }
        return try await connection.send(request, service: "Docker").0
    }

    func json(_ path: String, method: String = "GET", body: JSONValue? = nil, timeout: TimeInterval? = nil, on engine: IntegrationConnection? = nil) async throws -> JSONValue {
        let data = try await raw(path, method: method, body: body, timeout: timeout, on: engine)
        return data.isEmpty ? .null : try JSONValue.parse(data)
    }

    // MARK: Changes (the user's: asked first, never given to Dashii or agents; run as Docker's actions)

    var changeTools: [DashiiTool] {
        let idProperty = Self.idProperty
        return [
            DashiiTool(
                name: "docker_container_state", description: "Pause, unpause or kill (with a signal) a Docker container.",
                properties: ["id": idProperty, "action": JSONSchema.string("What to do.", enum: ["pause", "unpause", "kill"]),
                             "signal": JSONSchema.string("For kill: SIGTERM, SIGINT, SIGHUP… (default SIGKILL).")],
                required: ["id", "action"], requiresApproval: true, writesRemotely: true
            ) { [weak self] input in
                guard let self else { return .null }
                let action = input["action"]?.string ?? ""
                guard ["pause", "unpause", "kill"].contains(action) else { throw ToolError("action must be pause, unpause or kill") }
                var forwarded: JSONValue = ["id": input["id"] ?? .null]
                if action == "kill", let signal = input["signal"] { forwarded = forwarded.merging(["signal": signal]) }
                return try await performAction("docker.container.\(action)", forwarded)
            },
            DashiiTool(
                name: "docker_remove_container", description: "Remove a stopped container (docker rm). With force, a running one too; with volumes, its anonymous volumes as well.",
                properties: ["id": idProperty, "force": JSONSchema.boolean("Kill and remove a running container."),
                             "volumes": JSONSchema.boolean("Also remove its anonymous volumes.")],
                required: ["id"], requiresApproval: true, writesRemotely: true
            ) { [weak self] input in
                guard let self else { return .null }
                return try await performAction("docker.container.remove", input)
            },
            DashiiTool(
                name: "docker_exec", description: "Run a command inside a running container (docker exec, no TTY) and return its output and exit code. Times out after 60 seconds.",
                properties: ["id": idProperty, "command": ["type": "array", "items": ["type": "string"], "description": "The command and its arguments, e.g. [\"ls\", \"-la\", \"/app\"]."],
                             "workdir": JSONSchema.string("Working directory."), "user": JSONSchema.string("User to run as.")],
                required: ["id", "command"], requiresApproval: true, writesRemotely: true
            ) { [weak self] input in
                guard let self else { return .null }
                return try await performAction("docker.container.exec", input)
            },
            DashiiTool(
                name: "docker_image_pull", description: "Pull an image from its registry (docker pull). Waits up to 10 minutes.",
                properties: ["image": JSONSchema.string("e.g. postgres:16 or ghcr.io/org/app:1.2. Without a tag, latest.")], required: ["image"], requiresApproval: true, writesRemotely: true
            ) { [weak self] input in
                guard let self else { return .null }
                return try await performAction("docker.image.pull", input)
            },
            DashiiTool(
                name: "docker_prune", description: "Free space: remove stopped containers, dangling images, unused networks or build cache (docker … prune). Volumes are never pruned.",
                properties: ["what": JSONSchema.string("What to remove.", enum: ["containers", "images", "networks", "build_cache"])],
                required: ["what"], requiresApproval: true, writesRemotely: true
            ) { [weak self] input in
                guard let self else { return .null }
                return try await performAction("docker.system.prune", input)
            },
        ]
    }
}
