import DashKit
import Foundation
import Ingestor

/// What Dash can change on GitLab for the user, run only through the actions queue (DashKit 2.5):
/// a feature's button `perform`s one (the user's click), Dashii, agents and Flows `propose` one
/// (the user approves each). The token needs the `api` scope for these; `read_api` only reads.
extension GitLabIntegration {
    var executors: [ActionExecutor] {
        let project = JSONSchema.string("Project path, group/project.")
        let iid = JSONSchema.integer("Merge request number (iid) in the project.")
        let request: @MainActor (JSONValue) -> String = { "\($0.string("project"))!\($0["iid"]?.int ?? 0)" }
        let state = { (id: String, title: String, event: String, reverse: String, risk: ActionRisk) in
            ActionExecutor(
                id: id, title: title, summary: "\(title) on GitLab.",
                properties: ["project": project, "iid": iid], required: ["project", "iid"],
                risk: risk, idempotent: true, target: request, describe: { "\(title.split(separator: " ").first ?? "") \(request($0))" },
                undo: { input, _, _ in ActionUndo(action: reverse, input: input) }
            ) { [weak self] input in
                guard let self else { throw ToolError("GitLab isn't ready.") }
                let (path, number) = try Self.requestInput(input)
                let answer = try await write("PUT", "/projects/\(Self.projectID(path))/merge_requests/\(number)", ["state_event": .string(event)])
                return ["project": .string(path), "iid": .number(Double(number)), "state": answer["state"] ?? nil]
            }
        }
        return [
            ActionExecutor(
                id: "gitlab.mr.merge", title: "Merge a merge request",
                summary: "Merge a merge request, optionally squashing its commits (squash true).",
                properties: ["project": project, "iid": iid, "squash": JSONSchema.boolean("Squash the commits (default: the project's setting).")],
                required: ["project", "iid"], risk: .high, idempotent: true, target: request,
                describe: { "Merge \(request($0))" + ($0["squash"]?.bool == true ? " (squash)" : "") }
            ) { [weak self] input in
                guard let self else { throw ToolError("GitLab isn't ready.") }
                let (path, number) = try Self.requestInput(input)
                var body: JSONValue = [:]
                if let squash = input["squash"]?.bool { body = ["squash": .bool(squash)] }
                let merged = try await write("PUT", "/projects/\(Self.projectID(path))/merge_requests/\(number)/merge", body)
                return ["project": .string(path), "iid": .number(Double(number)), "state": merged["state"] ?? nil, "sha": merged["merge_commit_sha"] ?? nil]
            },
            ActionExecutor(
                id: "gitlab.mr.approve", title: "Approve a merge request", summary: "Approve a merge request.",
                properties: ["project": project, "iid": iid], required: ["project", "iid"],
                risk: .medium, idempotent: true, target: request, describe: { "Approve \(request($0))" },
                undo: { input, _, _ in ActionUndo(action: "gitlab.mr.unapprove", input: input) }
            ) { [weak self] input in
                guard let self else { throw ToolError("GitLab isn't ready.") }
                return try await approval(input, "approve")
            },
            ActionExecutor(
                id: "gitlab.mr.unapprove", title: "Withdraw an approval", summary: "Withdraw the user's approval of a merge request.",
                properties: ["project": project, "iid": iid], required: ["project", "iid"],
                idempotent: true, target: request, describe: { "Withdraw the approval of \(request($0))" },
                undo: { input, _, _ in ActionUndo(action: "gitlab.mr.approve", input: input) }
            ) { [weak self] input in
                guard let self else { throw ToolError("GitLab isn't ready.") }
                return try await approval(input, "unapprove")
            },
            state("gitlab.mr.close", "Close a merge request", "close", "gitlab.mr.reopen", .medium),
            state("gitlab.mr.reopen", "Reopen a merge request", "reopen", "gitlab.mr.close", .low),
            ActionExecutor(
                id: "gitlab.mr.comment", title: "Comment on a merge request",
                summary: "Post a comment (note) on a merge request (Markdown).",
                properties: ["project": project, "iid": iid, "body": JSONSchema.string("Markdown text.")], required: ["project", "iid", "body"],
                target: request, describe: { "Comment on \(request($0)): “\(Self.preview($0.string("body")))”" },
                undo: { input, _, result in
                    result["id"]?.int.map { ActionUndo(action: "gitlab.note.delete", input: ["project": input["project"] ?? nil, "iid": input["iid"] ?? nil, "id": .number(Double($0))]) }
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("GitLab isn't ready.") }
                let (path, number) = try Self.requestInput(input)
                let body = input.string("body").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !body.isEmpty else { throw ToolError("Give the text (body).") }
                let note = try await write("POST", "/projects/\(Self.projectID(path))/merge_requests/\(number)/notes", ["body": .string(body)])
                return ["project": .string(path), "iid": .number(Double(number)), "id": note["id"] ?? nil]
            },
            ActionExecutor(
                id: "gitlab.note.delete", title: "Delete own comment",
                summary: "Delete one of the user's comments on a merge request.",
                properties: ["project": project, "iid": iid, "id": JSONSchema.integer("Note id.")], required: ["project", "iid", "id"],
                risk: .medium, idempotent: true, target: request, describe: { "Delete a comment on \(request($0))" },
                snapshot: { [weak self] input in
                    guard let self else { return .null }
                    let (path, number) = try Self.requestInput(input)
                    return ["body": try await get("/projects/\(Self.projectID(path))/merge_requests/\(number)/notes/\(try Self.noteID(input))")["body"] ?? nil]
                },
                undo: { input, before, _ in
                    before["body"]?.string.map { ActionUndo(action: "gitlab.mr.comment", input: ["project": input["project"] ?? nil, "iid": input["iid"] ?? nil, "body": .string($0)]) }
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("GitLab isn't ready.") }
                let (path, number) = try Self.requestInput(input)
                let id = try Self.noteID(input)
                do {
                    _ = try await write("DELETE", "/projects/\(Self.projectID(path))/merge_requests/\(number)/notes/\(id)")
                } catch let error as HTTPError where error.status == 404 {
                    // Already gone (a retry after a first try that landed).
                }
                return ["project": .string(path), "iid": .number(Double(number)), "deleted": .number(Double(id))]
            },
            ActionExecutor(
                id: "gitlab.discussion.resolve", title: "Resolve or reopen a discussion",
                summary: "Mark a merge request discussion resolved (resolved true, the default) or unresolved.",
                properties: ["project": project, "iid": iid, "discussion_id": JSONSchema.string("Discussion id."), "resolved": JSONSchema.boolean("Default true.")],
                required: ["project", "iid", "discussion_id"], idempotent: true, target: request,
                describe: { (($0["resolved"]?.bool ?? true) ? "Resolve a discussion on " : "Reopen a discussion on ") + request($0) },
                undo: { input, _, _ in
                    ActionUndo(action: "gitlab.discussion.resolve", input: input.merging(["resolved": .bool(!(input["resolved"]?.bool ?? true))]))
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("GitLab isn't ready.") }
                let (path, number) = try Self.requestInput(input)
                let discussion = input.string("discussion_id")
                guard !discussion.isEmpty, discussion.allSatisfy({ $0.isLetter || $0.isNumber }) else { throw ToolError("Give discussion_id.") }
                let resolved = input["resolved"]?.bool ?? true
                _ = try await write("PUT", "/projects/\(Self.projectID(path))/merge_requests/\(number)/discussions/\(discussion)?resolved=\(resolved)")
                return ["project": .string(path), "iid": .number(Double(number)), "discussion_id": .string(discussion), "resolved": .bool(resolved)]
            },
        ]
    }

    /// One write to GitLab, sent once: the actions queue decides whether to try again.
    func write(_ method: String, _ path: String, _ body: JSONValue? = nil) async throws -> JSONValue {
        guard let connection else { throw ToolError("Connect GitLab in Settings › GitLab.") }
        guard let url = connection.url(path) else { throw ToolError("Bad GitLab path \(path)") }
        let request = try HTTP.request(url, method: method, body: body, headers: body == nil ? [:] : ["Content-Type": "application/json"])
        let (data, _) = try await connection.send(request, service: Self.service)
        return data.isEmpty ? .null : try JSONValue.parse(data)
    }

    private func approval(_ input: JSONValue, _ verb: String) async throws -> JSONValue {
        let (path, number) = try Self.requestInput(input)
        _ = try await write("POST", "/projects/\(Self.projectID(path))/merge_requests/\(number)/\(verb)")
        return ["project": .string(path), "iid": .number(Double(number)), "approved": .bool(verb == "approve")]
    }

    nonisolated static func requestInput(_ input: JSONValue) throws -> (String, Int) {
        guard let iid = input["iid"]?.int, iid > 0 else { throw ToolError("Give the merge request's number (iid).") }
        return (try projectPath(input.string("project")), iid)
    }

    nonisolated static func noteID(_ input: JSONValue) throws -> Int {
        guard let id = input["id"]?.int, id > 0 else { throw ToolError("Give the comment's id.") }
        return id
    }

    /// The start of a text, for approval cards.
    nonisolated static func preview(_ text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline)
        let line = lines.first.map(String.init) ?? ""
        // "…" also says there's more below: the card shows it all under Input.
        return line.count > 80 ? String(line.prefix(79)) + "…" : lines.count > 1 ? line + " …" : line
    }
}
