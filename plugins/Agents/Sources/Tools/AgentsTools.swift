import DashKit
import Foundation
import SwiftData

/// Dashii tools: start, list, message and read agent sessions, open their windows.
extension AgentsExtension {
    private struct StartInput: Decodable { let issue_key: String; let repo_path: String? }
    private struct SendInput: Decodable { let session_id: String; let message: String }
    private struct SessionInput: Decodable { let session_id: String; let last: Int? }

    /// The ticket's session for a repository (folder name or owner/name); the most recent when none is named.
    static func session(in sessions: [AgentSession], repo: String?) -> AgentSession? {
        guard let repo, !repo.isEmpty else { return sessions.first }
        let wanted = (repo.split(separator: "/").last.map(String.init) ?? repo).lowercased()
        return sessions.first { ($0.repoPath as NSString).lastPathComponent.lowercased() == wanted }
    }

    func session(from text: String) throws -> AgentSession {
        guard let id = UUID(uuidString: text), let session = session(id) else { throw ToolError("No agent session \(text). Call agents_list.") }
        return session
    }

    private struct EnsureInput: Decodable { let issue_key: String; let repo: String? }
    private struct ImpactInput: Decodable { let issue_key: String; let gateway: String? }
    private struct OpenInput: Decodable { let session_id: String }

    var tools: [DashiiTool] {
        [
            DashiiTool(name: "agents_list", description: "List coding-agent sessions with their ticket, branch, phase (planning or implementing), status and cost.") { [weak self] _ in
                guard let self, let host else { return [] }
                let sessions = (try? storage?.fetch(FetchDescriptor<AgentSession>(sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]))) ?? []
                return .array(sessions.map(\.json))
            },
            DashiiTool(
                name: "agents_start",
                description: "Start a Dashii agent on a Jira ticket: creates a git worktree and branch in a repository already cloned on this Mac, then the agent proposes a TDD plan from the ticket as Dash stored it (data_fetch jira.issue first if it says not fetched).",
                properties: [
                    "issue_key": JSONSchema.string("Jira issue key."),
                    "repo_path": JSONSchema.string("Local repository path; defaults to the project's mapping in settings."),
                ],
                required: ["issue_key"], requiresApproval: true
            ) { [weak self] input in
                guard let self else { return nil }
                let request = try input.toolInput(StartInput.self)
                let key = request.issue_key.uppercased()
                if let ticket = await storedTicket(key), ticket["fetched"]?.bool == false {
                    return ticket.merging(["hint": .string("Dash hasn't stored \(key) yet: call data_fetch with fetcher jira.issue and key \(key), then agents_start again.")])
                }
                return try await start(issueKey: key, repoPath: request.repo_path, offline: true).json
            },
            DashiiTool(
                name: "agents_open",
                description: "Open an agent session's chat window so the user can follow and talk to the agent.",
                properties: ["session_id": JSONSchema.string("Session id.")],
                required: ["session_id"]
            ) { [weak self] input in
                guard let self else { return nil }
                let session = try session(from: try input.toolInput(OpenInput.self).session_id)
                openWindow(session.id)
                return .string("opened")
            },
            DashiiTool(
                name: "agents_send",
                description: "Send a message to an agent session (it must be idle). The agent answers in its own window; read the reply with agents_read.",
                properties: ["session_id": JSONSchema.string("Session id."), "message": JSONSchema.string("Message to the agent.")],
                required: ["session_id", "message"], requiresApproval: true
            ) { [weak self] input in
                guard let self else { return nil }
                let request = try input.toolInput(SendInput.self)
                let session = try session(from: request.session_id)
                guard !isRunning(session.id) else { throw ToolError("The agent is busy. Try again when it is idle.") }
                send(session, message: request.message)
                return "sent"
            },
            DashiiTool(
                name: "agents_read",
                description: "Read an agent session's recent transcript.",
                properties: ["session_id": JSONSchema.string("Session id."), "last": JSONSchema.integer("Number of recent messages (default 30).")],
                required: ["session_id"]
            ) { [weak self] input in
                guard let self else { return nil }
                let request = try input.toolInput(SessionInput.self)
                let session = try session(from: request.session_id)
                return session.json.merging(["messages": .array(messages(session.id).suffix(request.last ?? 30).map {
                    ["role": .string($0.role), "text": .string($0.text)]
                })])
            },
            DashiiTool(
                name: "agents_ensure_worktree",
                description: "Recreate a ticket's worktree for one repository from its branch when it was removed (Dash removes it once the PR is open); returns its path. Local only.",
                properties: ["issue_key": JSONSchema.string("Jira issue key."), "repo": JSONSchema.string("Repository folder name or owner/name; optional when the ticket has one.")],
                required: ["issue_key"]
            ) { [weak self] input in
                guard let self else { return nil }
                let request = try input.toolInput(EnsureInput.self)
                let key = request.issue_key.uppercased()
                let sessions = (try? storage?.fetch(FetchDescriptor<AgentSession>(predicate: #Predicate { $0.issueKey == key }, sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]))) ?? []
                guard let session = Self.session(in: sessions, repo: request.repo) else {
                    throw ToolError(request.repo.map { "No agent session for \(key) in \($0)." } ?? "No agent session for \(key).")
                }
                try await Self.ensureWorktree(at: URL(filePath: session.worktreePath), repo: URL(filePath: session.repoPath), branch: session.branch)
                return ["worktree": .string(session.worktreePath), "branch": .string(session.branch), "repo": .string(session.repoPath)]
            },
            DashiiTool(
                name: "agents_impact",
                description: "The services a ticket affects: the ones its plan names (the impact block that ends the plan), checked against Knowledge's graph from the gateway down. Each has a status: confirmed (the graph reaches it), path (between the gateway and a planned one) or unverified (the graph doesn't reach it), and its hops from the gateway.",
                properties: ["issue_key": JSONSchema.string("Jira issue key."), "gateway": JSONSchema.string("Where to start in the graph (default common-api-gateway).")],
                required: ["issue_key"]
            ) { [weak self] input in
                guard let self else { return nil }
                let request = try input.toolInput(ImpactInput.self)
                let entries = try await impact(of: request.issue_key.uppercased(), gateway: request.gateway ?? "common-api-gateway")
                return .array(entries.map { entry in
                    ["service": .string(entry.service.name), "repo": .string(entry.service.repo), "status": .string(entry.status),
                     "hops": entry.hops.map { .number(Double($0)) } ?? .null]
                })
            },
        ] + worktreeTools
    }
}
