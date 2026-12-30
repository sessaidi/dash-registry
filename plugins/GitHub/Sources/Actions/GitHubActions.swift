import DashKit
import Foundation
import Ingestor

/// What Dash can change on GitHub for the user, run only through the actions queue (DashKit 2.5).
///
/// Features never write to GitHub themselves: Pull Requests' buttons `perform` these (the user's
/// click), and Dashii, agents and Flows `propose` them (the user approves each). Where it's cheap,
/// an action reads what it changes first so the queue can offer Undo.
///
/// Inputs are checked and written the way GitHub gets them when an action is asked for: the card
/// is drawn from that, so it can't say one thing and do another.
extension GitHubIntegration {
    var executors: [ActionExecutor] {
        uncheckedExecutors.map { executor in executor.resolving { try Self.settled(executor.id, $0) } }
    }

    private var uncheckedExecutors: [ActionExecutor] {
        let repo = JSONSchema.string("Repository, owner/name.")
        let number = JSONSchema.integer("Pull request number.")
        let pull: @MainActor (JSONValue) -> String = { "\($0.string("repo"))#\($0["number"]?.int ?? 0)" }
        let repoOnly: @MainActor (JSONValue) -> String = { $0.string("repo") }
        return [
            ActionExecutor(
                id: "github.pull.merge", title: "Merge a pull request",
                summary: "Merge a pull request with a merge commit, a squash or a rebase (method: merge, squash or rebase; default merge).",
                properties: ["repo": repo, "number": number, "method": JSONSchema.string("merge, squash or rebase.")], required: ["repo", "number"],
                risk: .high, idempotent: true, target: pull,
                describe: { input in
                    let method = input["method"]?.string ?? "merge"
                    return "Merge \(pull(input))" + (method == "merge" ? "" : " (\(method))")
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("GitHub isn't ready.") }
                let (slug, id) = try Self.pullInput(input)
                let method = input["method"]?.string ?? "merge"
                guard ["merge", "squash", "rebase"].contains(method) else { throw ToolError("method is merge, squash or rebase.") }
                let merged = try await write("PUT", "/repos/\(slug)/pulls/\(id)/merge", ["merge_method": .string(method)])
                return ["repo": .string(slug), "number": .number(Double(id)), "sha": merged["sha"] ?? nil, "merged": merged["merged"] ?? true]
            },
            ActionExecutor(
                id: "github.pull.create", title: "Open a pull request",
                summary: "Open a pull request from a branch that is already pushed (base defaults to the repository's default branch; draft by default).",
                properties: ["repo": repo, "head": JSONSchema.string("Branch to merge."), "base": JSONSchema.string("Target branch."),
                             "title": JSONSchema.string("Title."), "body": JSONSchema.string("Markdown description."),
                             "draft": JSONSchema.boolean("Open as draft (default true).")],
                required: ["repo", "head", "title"], risk: .medium, target: { "\($0.string("repo")):\($0.string("head"))" },
                describe: { input in
                    let base = input.string("base")
                    return "Open a \(input["draft"]?.bool == false ? "" : "draft ")pull request on \(input.string("repo")) from \(input.string("head"))"
                        + (base.isEmpty ? "" : " into \(base)") + ": “\(Self.preview(input.string("title")))”"
                },
                undo: { input, _, result in
                    result["number"]?.int.map { ActionUndo(action: "github.pull.close", input: ["repo": input["repo"] ?? nil, "number": .number(Double($0))]) }
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("GitHub isn't ready.") }
                let slug = try Self.slug(input)
                var base = input.string("base")
                if base.isEmpty { base = try await toolAPI.get("/repos/\(slug)")["default_branch"]?.string ?? "main" }
                let created = try await write("POST", "/repos/\(slug)/pulls", [
                    "title": .string(input.string("title")), "head": .string(input.string("head")), "base": .string(base),
                    "body": .string(input.string("body")), "draft": .bool(input["draft"]?.bool ?? true),
                ])
                return ["repo": .string(slug), "number": created["number"] ?? nil, "url": created["html_url"] ?? nil]
            },
            ActionExecutor(
                id: "github.pull.close", title: "Close a pull request",
                summary: "Close a pull request without merging it.",
                properties: ["repo": repo, "number": number], required: ["repo", "number"],
                risk: .medium, idempotent: true, target: pull, describe: { "Close \(pull($0)) without merging" },
                undo: { input, _, _ in ActionUndo(action: "github.pull.reopen", input: input) }
            ) { [weak self] input in
                guard let self else { throw ToolError("GitHub isn't ready.") }
                return try await setState(input, "closed")
            },
            ActionExecutor(
                id: "github.pull.reopen", title: "Reopen a pull request",
                summary: "Reopen a closed pull request.",
                properties: ["repo": repo, "number": number], required: ["repo", "number"],
                idempotent: true, target: pull, describe: { "Reopen \(pull($0))" },
                undo: { input, _, _ in ActionUndo(action: "github.pull.close", input: input) }
            ) { [weak self] input in
                guard let self else { throw ToolError("GitHub isn't ready.") }
                return try await setState(input, "open")
            },
            ActionExecutor(
                id: "github.pull.comment", title: "Comment on a pull request",
                summary: "Post a comment on a pull request's conversation (Markdown).",
                properties: ["repo": repo, "number": number, "body": JSONSchema.string("Markdown text.")], required: ["repo", "number", "body"],
                target: pull, describe: { "Comment on \(pull($0)): “\(Self.preview($0.string("body")))”" },
                undo: { input, _, result in
                    result["id"]?.int.map { ActionUndo(action: "github.comment.delete", input: ["repo": input["repo"] ?? nil, "id": .number(Double($0))]) }
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("GitHub isn't ready.") }
                let (slug, id) = try Self.pullInput(input)
                let posted = try await write("POST", "/repos/\(slug)/issues/\(id)/comments", ["body": .string(try Self.text(input))])
                return ["repo": .string(slug), "number": .number(Double(id)), "id": posted["id"] ?? nil, "url": posted["html_url"] ?? nil]
            },
            ActionExecutor(
                id: "github.comment.delete", title: "Delete own comment",
                summary: "Delete one of the user's comments on a pull request's conversation.",
                properties: ["repo": repo, "id": JSONSchema.integer("Comment id.")], required: ["repo", "id"],
                risk: .medium, idempotent: true, target: repoOnly, describe: { "Delete a comment on \($0.string("repo"))" },
                snapshot: { [weak self] input in
                    guard let self else { return .null }
                    let comment = try await toolAPI.get("/repos/\(try Self.slug(input))/issues/comments/\(try Self.id(input))")
                    return ["body": comment["body"] ?? nil, "number": comment["issue_url"]?.string.flatMap(Self.trailingNumber).map { .number(Double($0)) } ?? nil]
                },
                undo: { input, before, _ in
                    guard let body = before["body"]?.string, let number = before["number"]?.int else { return nil }
                    return ActionUndo(action: "github.pull.comment", input: ["repo": input["repo"] ?? nil, "number": .number(Double(number)), "body": .string(body)])
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("GitHub isn't ready.") }
                let slug = try Self.slug(input), id = try Self.id(input)
                try await deleteIfThere("/repos/\(slug)/issues/comments/\(id)")
                return ["repo": .string(slug), "deleted": .number(Double(id))]
            },
            ActionExecutor(
                id: "github.review.reply", title: "Reply in a review thread",
                summary: "Reply to a review thread on a pull request's code, under its first comment (comment_id).",
                properties: ["repo": repo, "number": number, "comment_id": JSONSchema.integer("The thread's first comment id."),
                             "body": JSONSchema.string("Markdown text.")],
                required: ["repo", "number", "comment_id", "body"], target: pull,
                describe: { "Reply on \(pull($0)): “\(Self.preview($0.string("body")))”" },
                undo: { input, _, result in
                    result["id"]?.int.map { ActionUndo(action: "github.review_comment.delete", input: ["repo": input["repo"] ?? nil, "id": .number(Double($0))]) }
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("GitHub isn't ready.") }
                let (slug, id) = try Self.pullInput(input)
                guard let comment = input["comment_id"]?.int else { throw ToolError("Give comment_id.") }
                let posted = try await write("POST", "/repos/\(slug)/pulls/\(id)/comments/\(comment)/replies", ["body": .string(try Self.text(input))])
                return ["repo": .string(slug), "number": .number(Double(id)), "id": posted["id"] ?? nil]
            },
            ActionExecutor(
                id: "github.review_comment.delete", title: "Delete own review comment",
                summary: "Delete one of the user's comments on a pull request's code.",
                properties: ["repo": repo, "id": JSONSchema.integer("Review comment id.")], required: ["repo", "id"],
                risk: .medium, idempotent: true, target: repoOnly, describe: { "Delete a review comment on \($0.string("repo"))" },
                snapshot: { [weak self] input in
                    guard let self else { return .null }
                    let comment = try await toolAPI.get("/repos/\(try Self.slug(input))/pulls/comments/\(try Self.id(input))")
                    return ["body": comment["body"] ?? nil, "in_reply_to": comment["in_reply_to_id"] ?? nil,
                            "number": comment["pull_request_url"]?.string.flatMap(Self.trailingNumber).map { .number(Double($0)) } ?? nil]
                },
                undo: { input, before, _ in
                    guard let body = before["body"]?.string, let first = before["in_reply_to"]?.int, let number = before["number"]?.int else { return nil }
                    return ActionUndo(action: "github.review.reply", input: ["repo": input["repo"] ?? nil, "number": .number(Double(number)),
                                                                              "comment_id": .number(Double(first)), "body": .string(body)])
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("GitHub isn't ready.") }
                let slug = try Self.slug(input), id = try Self.id(input)
                try await deleteIfThere("/repos/\(slug)/pulls/comments/\(id)")
                return ["repo": .string(slug), "deleted": .number(Double(id))]
            },
            ActionExecutor(
                id: "github.review.submit", title: "Review a pull request",
                summary: "Submit a review on a pull request: APPROVE, REQUEST_CHANGES or COMMENT, with its text.",
                properties: ["repo": repo, "number": number, "event": JSONSchema.string("APPROVE, REQUEST_CHANGES or COMMENT."),
                             "body": JSONSchema.string("The review's text (required to request changes or comment).")],
                required: ["repo", "number", "event"], risk: .medium, target: pull,
                describe: { input in
                    let verb = switch input.string("event") { case "APPROVE": "Approve"; case "REQUEST_CHANGES": "Request changes on"; default: "Review" }
                    let body = input.string("body")
                    return "\(verb) \(pull(input))" + (body.isEmpty ? "" : ": “\(Self.preview(body))”")
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("GitHub isn't ready.") }
                let (slug, id) = try Self.pullInput(input)
                let event = input.string("event").uppercased()
                guard ["APPROVE", "REQUEST_CHANGES", "COMMENT"].contains(event) else { throw ToolError("event is APPROVE, REQUEST_CHANGES or COMMENT.") }
                let review = try await write("POST", "/repos/\(slug)/pulls/\(id)/reviews", ["event": .string(event), "body": .string(input.string("body"))])
                return ["repo": .string(slug), "number": .number(Double(id)), "id": review["id"] ?? nil, "state": review["state"] ?? nil]
            },
            ActionExecutor(
                id: "github.thread.resolve", title: "Resolve or reopen a review thread",
                summary: "Mark a review thread on a pull request's code resolved (resolved true, the default) or unresolved.",
                properties: ["thread_id": JSONSchema.string("The thread's GraphQL id."), "resolved": JSONSchema.boolean("Default true."),
                             "repo": repo, "number": number],
                required: ["thread_id"], idempotent: true, target: pull,
                describe: { input in
                    (input["resolved"]?.bool ?? true ? "Resolve " : "Reopen ") + (input["repo"] == nil ? "thread \(input.string("thread_id"))" : "a thread on \(pull(input))")
                },
                undo: { input, _, _ in
                    ActionUndo(action: "github.thread.resolve", input: input.merging(["resolved": .bool(!(input["resolved"]?.bool ?? true))]))
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("GitHub isn't ready.") }
                let thread = input.string("thread_id"), resolved = input["resolved"]?.bool ?? true
                guard !thread.isEmpty else { throw ToolError("Give thread_id.") }
                // GitHub only takes the thread's id: check it's on the pull request the card named.
                if input["repo"] != nil {
                    let (slug, number) = try Self.pullInput(input)
                    let found = try await mutate("query($id: ID!) { node(id: $id) { ... on PullRequestReviewThread { repository { nameWithOwner } pullRequest { number } } } }",
                                                 ["id": .string(thread)])["node"]
                    guard found?["repository"]?["nameWithOwner"]?.string?.lowercased() == slug.lowercased(), found?["pullRequest"]?["number"]?.int == number else {
                        throw ToolError("That thread isn't on \(slug)#\(number).")
                    }
                }
                let field = resolved ? "resolveReviewThread" : "unresolveReviewThread"
                let data = try await mutate("mutation($id: ID!) { \(field)(input: {threadId: $id}) { thread { isResolved } } }", ["id": .string(thread)])
                return ["thread_id": .string(thread), "resolved": data[field]?["thread"]?["isResolved"] ?? .bool(resolved)]
            },
        ]
    }

    /// One write to GitHub, sent once: the actions queue decides whether to try again.
    func write(_ method: String, _ path: String, _ body: JSONValue? = nil) async throws -> JSONValue {
        let connection = try toolAPI.connection
        guard let url = connection.url(path) else { throw ToolError("Bad GitHub path \(path)") }
        let request = try HTTP.request(url, method: method, body: body,
                                       headers: ["Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"])
        let (data, _) = try await connection.send(request, service: GitHubAPI.service)
        return data.isEmpty ? .null : try JSONValue.parse(data)
    }

    /// A GraphQL mutation, or the check before one; GitHub reports its errors in the answer.
    func mutate(_ query: String, _ variables: JSONValue) async throws -> JSONValue {
        let connection = try toolAPI.connection
        guard let url = graphQLURL else { throw ToolError("Connect GitHub in Settings first.") }
        let request = try HTTP.request(url, method: "POST", body: ["query": .string(query), "variables": variables],
                                       headers: ["Content-Type": "application/json"])
        let (data, _) = try await connection.send(request, service: GitHubAPI.service)
        let answer = try JSONValue.parse(data)
        if let message = answer["errors"]?[0]?["message"]?.string { throw ToolError("GitHub: \(message)") }
        return answer["data"] ?? .null
    }

    private func setState(_ input: JSONValue, _ state: String) async throws -> JSONValue {
        let (slug, id) = try Self.pullInput(input)
        let pull = try await write("PATCH", "/repos/\(slug)/pulls/\(id)", ["state": .string(state)])
        return ["repo": .string(slug), "number": .number(Double(id)), "state": pull["state"] ?? .string(state)]
    }

    /// A delete that already happened (a retry after a first try that landed) is done.
    private func deleteIfThere(_ path: String) async throws {
        do {
            _ = try await write("DELETE", path)
        } catch let error as HTTPError where error.status == 404 {}
    }

    /// The input as GitHub will get it, or an error when it couldn't run.
    nonisolated static func settled(_ action: String, _ input: JSONValue) throws -> JSONValue {
        guard var fields = input.object else { throw ToolError("Give the action's input.") }
        if let repo = fields["repo"], repo != .null { fields["repo"] = .string(try slug(input)) }
        if let method = fields["method"]?.string, action == "github.pull.merge" {
            guard ["merge", "squash", "rebase"].contains(method.lowercased()) else { throw ToolError("method is merge, squash or rebase.") }
            fields["method"] = .string(method.lowercased())
        }
        if action == "github.review.submit" {
            let event = input.string("event").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard ["APPROVE", "REQUEST_CHANGES", "COMMENT"].contains(event) else { throw ToolError("event is APPROVE, REQUEST_CHANGES or COMMENT.") }
            fields["event"] = .string(event)
        }
        return .object(fields)
    }

    nonisolated static func pullInput(_ input: JSONValue) throws -> (String, Int) {
        guard let number = input["number"]?.int, number > 0 else { throw ToolError("Give the pull request's number.") }
        return (try slug(input), number)
    }

    nonisolated static func id(_ input: JSONValue) throws -> Int {
        guard let id = input["id"]?.int, id > 0 else { throw ToolError("Give the comment's id.") }
        return id
    }

    nonisolated static func text(_ input: JSONValue) throws -> String {
        let body = input["body"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !body.isEmpty else { throw ToolError("Give the text (body).") }
        return body
    }

    /// The number at the end of an API URL (".../issues/12" → 12).
    nonisolated static func trailingNumber(_ url: String) -> Int? {
        url.split(separator: "/").last.flatMap { Int($0) }
    }

    /// The start of a text, for approval cards.
    nonisolated static func preview(_ text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline)
        let line = lines.first.map(String.init) ?? ""
        // "…" also says there's more below: the card shows it all under Input.
        return line.count > 80 ? String(line.prefix(79)) + "…" : lines.count > 1 ? line + " …" : line
    }
}
