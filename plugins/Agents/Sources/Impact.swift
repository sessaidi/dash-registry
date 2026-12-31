import DashKit
import Foundation

/// A service a ticket touches, and the repository it lives in.
struct ImpactedService: Equatable, Hashable, Sendable {
    var name: String
    /// "owner/name" or the bare repository name; may be empty when only the service is known.
    var repo: String

    /// What two mentions of one service share: the repository's folder name, else the service name.
    var key: String { (repo.isEmpty ? name : (repo.split(separator: "/").last.map(String.init) ?? repo)).lowercased() }
    var nameKey: String { name.lowercased() }
    func matches(_ other: ImpactedService) -> Bool { key == other.key || nameKey == other.nameKey || nameKey == other.key || key == other.nameKey }
}

/// The services a ticket affects: the plan names them, Dash Knowledge's graph checks them and adds
/// the services between the gateway and each one.
enum Impact {
    /// The block the plan ends with:
    /// ```impact
    /// papi | fubotv/papi
    /// ```
    /// One service per line, "service | repository". The last such block in the text wins.
    static func parseBlock(_ text: String) -> [ImpactedService] {
        guard let open = text.range(of: "```impact", options: .backwards) else { return [] }
        let rest = text[open.upperBound...]
        let body = rest.range(of: "```").map { rest[..<$0.lowerBound] } ?? rest
        return body.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "|", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let name = parts.first, !name.isEmpty else { return nil }
            return ImpactedService(name: name, repo: parts.count > 1 ? parts[1] : "")
        }
    }

    /// Knowledge's `answered_by` entries: "papi (fubotv/papi)", or just a repository.
    static func parseAnswer(_ text: String) -> ImpactedService {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.hasSuffix(")"), let open = trimmed.range(of: " (", options: .backwards) {
            return ImpactedService(name: String(trimmed[..<open.lowerBound]), repo: String(trimmed[open.upperBound...].dropLast()))
        }
        let name = trimmed.split(separator: "/").last.map(String.init) ?? trimmed
        return ImpactedService(name: name, repo: trimmed)
    }

    /// The services `knowledge_service_map` says answer what a service calls.
    static func downstream(of map: JSONValue) -> [ImpactedService] {
        var seen = Set<ImpactedService>()
        return (map["calls"]?.array ?? []).flatMap { $0["answered_by"]?.array ?? [] }.compactMap(\.string).map(parseAnswer).filter { seen.insert($0).inserted }
    }

    struct Entry: Equatable {
        var service: ImpactedService
        /// confirmed: the plan names it and the graph reaches it from the gateway. path: the graph
        /// puts it between the gateway and one the plan names. unverified: the plan names it and the
        /// graph doesn't reach it (not indexed, or called some way it can't see).
        var status: String
        /// Calls from the gateway, nil when unverified.
        var hops: Int?
    }

    /// Walks the graph from `start` (the gateway), breadth first, up to `maxHops`, and keeps the
    /// plan's services with the chains that reach them. `map` is `knowledge_service_map` for a
    /// service or repository name; nil when the graph doesn't know it.
    static func resolve(plan: [ImpactedService], start: ImpactedService, maxHops: Int = 4,
                        map: @Sendable (String) async -> JSONValue?) async -> [Entry] {
        var parents: [String: (service: ImpactedService, parent: String?, hops: Int)] = [start.key: (start, nil, 0)]
        var frontier = [start]
        var hops = 0
        while !frontier.isEmpty, hops < maxHops, !plan.allSatisfy({ target in parents.values.contains { $0.service.matches(target) } }) {
            hops += 1
            var next: [ImpactedService] = []
            for node in frontier {
                var found = await map(node.repo.isEmpty ? node.name : node.repo)
                if found == nil, !node.repo.isEmpty { found = await map(node.name) }
                guard let found else { continue }
                for callee in downstream(of: found) where parents[callee.key] == nil {
                    parents[callee.key] = (callee, node.key, hops)
                    next.append(callee)
                }
            }
            frontier = next
        }
        var entries: [Entry] = []
        var included = Set<String>()
        func add(_ service: ImpactedService, _ status: String, _ hops: Int?) {
            guard included.insert(service.key).inserted else { return }
            entries.append(Entry(service: service, status: status, hops: hops))
        }
        for target in plan {
            guard let (key, node) = parents.first(where: { $0.value.service.matches(target) }).map({ ($0.key, $0.value) }) else { continue }
            // The chain from the gateway down to it, outermost first.
            var chain: [(ImpactedService, Int)] = []
            var cursor: String? = key
            while let current = cursor, let step = parents[current], current != start.key {
                chain.insert((step.service, step.hops), at: 0)
                cursor = step.parent
            }
            for (service, depth) in chain where !service.matches(target) { add(service, "path", depth) }
            add(target.repo.isEmpty ? node.service : target, "confirmed", node.hops)
        }
        for target in plan where !entries.contains(where: { $0.service.matches(target) }) { add(target, "unverified", nil) }
        return entries
    }
}
