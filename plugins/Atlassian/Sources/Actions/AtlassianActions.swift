import DashKit
import Foundation
import SwiftData

/// What Dash can change in Jira for the user, run only through the actions queue (DashKit 2.5).
///
/// Features never write to Jira themselves: Jira Board's buttons `perform` these (the user's
/// click), and Dashii, agents and Flows `propose` them (the user approves each). Each one reads
/// what it changes first where that's cheap, so the queue can offer Undo.
///
/// What identifies something (issue keys, comment and worklog ids) is checked when the action is
/// asked for and again when its address is built: it can't turn one request into another.
extension AtlassianIntegration {
    var executors: [ActionExecutor] {
        uncheckedExecutors.map { executor in
            executor.resolving { [weak self] input in try Self.settled(input, sprint: { self?.sprintName($0) }, person: { self?.personName($0) }) }
        }
    }

    private var uncheckedExecutors: [ActionExecutor] {
        let key = JSONSchema.string("Issue key, e.g. KAN-123.")
        let target: @MainActor (JSONValue) -> String = { $0["key"]?.string ?? "" }
        return [
            ActionExecutor(
                id: "atlassian.issue.transition", title: "Move to a status",
                summary: "Move a Jira issue through one of its workflow transitions, by the transition's or the target status's name (To Do, In Progress, Review, Done).",
                properties: ["key": key, "status": JSONSchema.string("Transition or status name.")], required: ["key", "status"],
                idempotent: true, target: target,
                describe: { "Move \($0.string("key")) to \($0.string("status"))" },
                snapshot: { [weak self] input in ["status": try await self?.issueFields(input.string("key"), "status")["status"]?["name"] ?? .null] },
                undo: { input, before, _ in
                    before["status"]?.string.map { ActionUndo(action: "atlassian.issue.transition", input: ["key": input["key"] ?? nil, "status": .string($0)]) }
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("Atlassian isn't ready.") }
                let issue = input.string("key"), wanted = input.string("status")
                let options = try await jira("GET", "rest/api/3/issue/\(issue)/transitions")["transitions"]?.array ?? []
                guard let match = options.first(where: { option in
                    [option["name"]?.string, option["to"]?["name"]?.string].contains { $0?.localizedCaseInsensitiveCompare(wanted) == .orderedSame }
                }), let id = match["id"]?.string else {
                    let names = options.compactMap { $0["to"]?["name"]?.string ?? $0["name"]?.string }
                    throw ToolError("\(issue) can't move to “\(wanted)”. It can move to: \(names.joined(separator: ", ")).")
                }
                _ = try await jira("POST", "rest/api/3/issue/\(issue)/transitions", ["transition": ["id": .string(id)]])
                return ["key": .string(issue), "status": match["to"]?["name"] ?? .string(wanted), "via": match["name"] ?? nil]
            },
            ActionExecutor(
                id: "atlassian.issue.assign", title: "Assign or unassign",
                summary: "Assign a Jira issue to someone by account id, or unassign it (account_id empty).",
                properties: ["key": key, "account_id": JSONSchema.string("The assignee's Atlassian account id; empty to unassign."),
                             "name": JSONSchema.string("Their name, for the approval card.")],
                required: ["key"], idempotent: true, target: target,
                describe: { input in input.string("account_id").isEmpty ? "Unassign \(input.string("key"))" : "Assign \(input.string("key")) to \(Self.label(input, name: "name", id: "account \(input.string("account_id"))"))" },
                snapshot: { [weak self] input in
                    let assignee = try await self?.issueFields(input.string("key"), "assignee")["assignee"] ?? .null
                    return ["account_id": assignee["accountId"] ?? "", "name": assignee["displayName"] ?? nil]
                },
                undo: { input, before, _ in ActionUndo(action: "atlassian.issue.assign", input: ["key": input["key"] ?? nil, "account_id": before["account_id"] ?? "", "name": before["name"] ?? nil]) }
            ) { [weak self] input in
                guard let self else { throw ToolError("Atlassian isn't ready.") }
                let account = input.string("account_id")
                _ = try await jira("PUT", "rest/api/3/issue/\(input.string("key"))/assignee", ["accountId": account.isEmpty ? .null : .string(account)])
                return ["key": input["key"] ?? nil, "account_id": .string(account)]
            },
            ActionExecutor(
                id: "atlassian.issue.comment.add", title: "Add a comment",
                summary: "Post a comment on a Jira issue: plain text (blank lines separate paragraphs), or an Atlassian Document Format `document` (a reply with a mention and a quote).",
                properties: ["key": key, "text": JSONSchema.string("Comment text."), "document": JSONSchema.object("Optional ADF document instead of text.")],
                required: ["key"], target: target,
                describe: { input in "Comment on \(input.string("key")): “\(Self.commentPreview(input))”" },
                undo: { input, _, result in
                    result["id"]?.string.map { ActionUndo(action: "atlassian.issue.comment.delete", input: ["key": input["key"] ?? nil, "id": .string($0)]) }
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("Atlassian isn't ready.") }
                let body = try Self.body(input)
                let posted = try await jira("POST", "rest/api/3/issue/\(input.string("key"))/comment", ["body": body])
                return ["key": input["key"] ?? nil, "id": posted["id"] ?? nil]
            },
            ActionExecutor(
                id: "atlassian.issue.comment.edit", title: "Edit own comment",
                summary: "Replace the text of one of the user's comments on a Jira issue.",
                properties: ["key": key, "id": JSONSchema.string("Comment id."), "text": JSONSchema.string("New text."),
                             "document": JSONSchema.object("Optional ADF document instead of text.")],
                required: ["key", "id"], idempotent: true, target: target,
                describe: { "Edit a comment on \($0.string("key")): “\(Self.commentPreview($0))”" },
                snapshot: { [weak self] input in
                    ["document": try await self?.jira("GET", "rest/api/3/issue/\(input.string("key"))/comment/\(input.string("id"))")["body"] ?? .null]
                },
                undo: { input, before, _ in
                    before["document"].flatMap { $0 == .null ? nil : $0 }.map {
                        ActionUndo(action: "atlassian.issue.comment.edit", input: ["key": input["key"] ?? nil, "id": input["id"] ?? nil, "document": $0])
                    }
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("Atlassian isn't ready.") }
                _ = try await jira("PUT", "rest/api/3/issue/\(input.string("key"))/comment/\(input.string("id"))", ["body": try Self.body(input)])
                return ["key": input["key"] ?? nil, "id": input["id"] ?? nil]
            },
            ActionExecutor(
                id: "atlassian.issue.comment.delete", title: "Delete own comment",
                summary: "Delete one of the user's comments on a Jira issue.",
                properties: ["key": key, "id": JSONSchema.string("Comment id.")], required: ["key", "id"],
                risk: .medium, idempotent: true, target: target,
                describe: { "Delete a comment on \($0.string("key"))" },
                snapshot: { [weak self] input in
                    ["document": try await self?.jira("GET", "rest/api/3/issue/\(input.string("key"))/comment/\(input.string("id"))")["body"] ?? .null]
                },
                undo: { input, before, _ in
                    before["document"].flatMap { $0 == .null ? nil : $0 }.map {
                        ActionUndo(action: "atlassian.issue.comment.add", input: ["key": input["key"] ?? nil, "document": $0])
                    }
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("Atlassian isn't ready.") }
                do {
                    _ = try await jira("DELETE", "rest/api/3/issue/\(input.string("key"))/comment/\(input.string("id"))")
                } catch let error as HTTPError where error.status == 404 {
                    // Already gone (a retry after a first try that landed): nothing left to do.
                }
                return ["key": input["key"] ?? nil, "deleted": input["id"] ?? nil]
            },
            ActionExecutor(
                id: "atlassian.issue.comment.react", title: "React to a comment",
                summary: "Add an emoji reaction (Atlassian's emoji id, the code point in hex, e.g. 1f44d) to a comment.",
                properties: ["key": key, "comment_id": JSONSchema.string("Comment id."), "emoji": JSONSchema.string("Emoji id, e.g. 1f44d.")],
                required: ["comment_id", "emoji"], idempotent: true, target: target,
                describe: { "React to \(Self.comment($0))" },
                undo: { input, _, _ in ActionUndo(action: "atlassian.issue.comment.unreact", input: input) }
            ) { [weak self] input in
                guard let self else { throw ToolError("Atlassian isn't ready.") }
                try await checkComment(input)
                _ = try await jira("POST", "rest/reactions/1.0/reactions", ["commentId": .string(input.string("comment_id")), "emojiId": .string(input.string("emoji"))])
                return [:]
            },
            ActionExecutor(
                id: "atlassian.issue.comment.unreact", title: "Remove a reaction",
                summary: "Remove the user's emoji reaction from a comment.",
                properties: ["key": key, "comment_id": JSONSchema.string("Comment id."), "emoji": JSONSchema.string("Emoji id, e.g. 1f44d.")],
                required: ["comment_id", "emoji"], idempotent: true, target: target,
                describe: { "Remove a reaction on \(Self.comment($0))" },
                undo: { input, _, _ in ActionUndo(action: "atlassian.issue.comment.react", input: input) }
            ) { [weak self] input in
                guard let self else { throw ToolError("Atlassian isn't ready.") }
                try await checkComment(input)
                _ = try await jira("DELETE", "rest/reactions/1.0/reactions/\(input.string("comment_id"))/\(input.string("emoji"))")
                return [:]
            },
            ActionExecutor(
                id: "atlassian.issue.priority.set", title: "Change priority",
                summary: "Set a Jira issue's priority by name (Highest, High, Medium, Low, Lowest).",
                properties: ["key": key, "priority": JSONSchema.string("Priority name.")], required: ["key", "priority"],
                idempotent: true, target: target,
                describe: { "Set \($0.string("key"))'s priority to \($0.string("priority"))" },
                snapshot: { [weak self] input in ["priority": try await self?.issueFields(input.string("key"), "priority")["priority"]?["name"] ?? .null] },
                undo: { input, before, _ in
                    before["priority"]?.string.map { ActionUndo(action: "atlassian.issue.priority.set", input: ["key": input["key"] ?? nil, "priority": .string($0)]) }
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("Atlassian isn't ready.") }
                _ = try await jira("PUT", "rest/api/3/issue/\(input.string("key"))", ["fields": ["priority": ["name": .string(input.string("priority"))]]])
                return ["key": input["key"] ?? nil, "priority": input["priority"] ?? nil]
            },
            labelExecutor(add: true, key: key, target: target),
            labelExecutor(add: false, key: key, target: target),
            ActionExecutor(
                id: "atlassian.issue.field.update", title: "Update fields",
                summary: "Update a Jira issue's summary, description (plain text), due date (YYYY-MM-DD) or other fields by id (`fields`, e.g. a story points custom field).",
                properties: ["key": key, "summary": JSONSchema.string("New summary."), "description": JSONSchema.string("New description, plain text."),
                             "duedate": JSONSchema.string("Due date, YYYY-MM-DD."), "fields": JSONSchema.object("Other fields by id, e.g. {\"customfield_10016\": 5}.")],
                required: ["key"], risk: .medium, idempotent: true, target: target,
                describe: { input in
                    let names = ["summary", "description", "duedate"].filter { input[$0] != nil } + (input["fields"]?.object?.keys.sorted() ?? [])
                    return "Update \(names.joined(separator: ", ")) on \(input.string("key"))"
                },
                snapshot: { [weak self] input in
                    guard let self else { return .null }
                    let ids = Self.fieldIDs(input)
                    let fields = try await issueFields(input.string("key"), ids.joined(separator: ","))
                    return .object(Dictionary(uniqueKeysWithValues: ids.map { ($0, fields[$0] ?? .null) }))
                },
                undo: { input, before, _ in
                    guard case .object(let fields) = before, !fields.isEmpty else { return nil }
                    return ActionUndo(action: "atlassian.issue.field.update", input: ["key": input["key"] ?? nil, "fields": .object(fields)])
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("Atlassian isn't ready.") }
                let fields = Self.fieldValues(input)
                guard !fields.isEmpty else { throw ToolError("Give at least one field to update.") }
                _ = try await jira("PUT", "rest/api/3/issue/\(input.string("key"))", ["fields": .object(fields)])
                return ["key": input["key"] ?? nil, "updated": .array(fields.keys.sorted().map { .string($0) })]
            },
            ActionExecutor(
                id: "atlassian.issue.link.add", title: "Link issues",
                summary: "Link two Jira issues with a link type (Blocks, Relates, Duplicates…): `key` is the outward issue (\"KAN-1 blocks KAN-2\" has key KAN-1, other KAN-2).",
                properties: ["key": key, "other": JSONSchema.string("The other issue's key."), "type": JSONSchema.string("Link type name, e.g. Blocks.")],
                required: ["key", "other", "type"], target: target,
                describe: { "Link \($0.string("key")) to \($0.string("other")) (\($0.string("type")))" },
                undo: { input, _, _ in ActionUndo(action: "atlassian.issue.link.remove", input: input) }
            ) { [weak self] input in
                guard let self else { throw ToolError("Atlassian isn't ready.") }
                _ = try await jira("POST", "rest/api/3/issueLink", ["type": ["name": .string(input.string("type"))],
                                                                    "outwardIssue": ["key": .string(input.string("key"))],
                                                                    "inwardIssue": ["key": .string(input.string("other"))]])
                return [:]
            },
            ActionExecutor(
                id: "atlassian.issue.link.remove", title: "Remove a link",
                summary: "Remove the link of a type between two Jira issues.",
                properties: ["key": key, "other": JSONSchema.string("The other issue's key."), "type": JSONSchema.string("Link type name, e.g. Blocks.")],
                required: ["key", "other", "type"], idempotent: true, target: target,
                describe: { "Unlink \($0.string("key")) from \($0.string("other")) (\($0.string("type")))" },
                undo: { input, _, _ in ActionUndo(action: "atlassian.issue.link.add", input: input) }
            ) { [weak self] input in
                guard let self else { throw ToolError("Atlassian isn't ready.") }
                let links = try await issueFields(input.string("key"), "issuelinks")["issuelinks"]?.array ?? []
                let wanted = input.string("type").lowercased(), other = input.string("other").uppercased()
                let ids = links.filter { link in
                    link["type"]?["name"]?.string?.lowercased() == wanted
                        && [link["outwardIssue"]?["key"]?.string, link["inwardIssue"]?["key"]?.string].contains(other)
                }.compactMap { $0["id"]?.string }
                for id in ids { _ = try await jira("DELETE", "rest/api/3/issueLink/\(id)") }
                return ["removed": .number(Double(ids.count))]
            },
            ActionExecutor(
                id: "atlassian.issue.watch", title: "Follow an issue in Jira",
                summary: "Add the user as a watcher of a Jira issue (Jira's own notifications).",
                properties: ["key": key], required: ["key"], idempotent: true, target: target,
                describe: { "Watch \($0.string("key")) in Jira" },
                undo: { input, _, _ in ActionUndo(action: "atlassian.issue.unwatch", input: ["key": input["key"] ?? nil]) }
            ) { [weak self] input in
                guard let self else { throw ToolError("Atlassian isn't ready.") }
                // No body adds the calling user.
                _ = try await jira("POST", "rest/api/3/issue/\(input.string("key"))/watchers")
                return [:]
            },
            ActionExecutor(
                id: "atlassian.issue.unwatch", title: "Stop following an issue in Jira",
                summary: "Remove the user from a Jira issue's watchers.",
                properties: ["key": key], required: ["key"], idempotent: true, target: target,
                describe: { "Stop watching \($0.string("key")) in Jira" },
                undo: { input, _, _ in ActionUndo(action: "atlassian.issue.watch", input: ["key": input["key"] ?? nil]) }
            ) { [weak self] input in
                guard let self else { throw ToolError("Atlassian isn't ready.") }
                let me = try await jira("GET", "rest/api/3/myself")["accountId"]?.string ?? ""
                _ = try await jira("DELETE", "rest/api/3/issue/\(input.string("key"))/watchers", query: [URLQueryItem(name: "accountId", value: me)])
                return [:]
            },
            ActionExecutor(
                id: "atlassian.issue.sprint.move", title: "Move to a sprint or backlog",
                summary: "Move a Jira issue into a sprint (by sprint id) or to the backlog (sprint empty).",
                properties: ["key": key, "sprint": JSONSchema.integer("Sprint id; leave out for the backlog."),
                             "sprint_name": JSONSchema.string("The sprint's name, for the approval card.")],
                required: ["key"], idempotent: true, target: target,
                describe: { input in input["sprint"]?.int == nil ? "Move \(input.string("key")) to the backlog" : "Move \(input.string("key")) to \(Self.label(input, name: "sprint_name", id: "sprint \(input["sprint"]?.int ?? 0)"))" },
                snapshot: { [weak self] input in
                    let sprint = try await self?.jira("GET", "rest/agile/1.0/issue/\(input.string("key"))", query: [URLQueryItem(name: "fields", value: "sprint")])["fields"]?["sprint"] ?? .null
                    return ["sprint": sprint["id"] ?? .null, "sprint_name": sprint["name"] ?? .null]
                },
                undo: { input, before, _ in
                    var back: [String: JSONValue] = ["key": input["key"] ?? nil]
                    if let sprint = before["sprint"], sprint != .null { back["sprint"] = sprint; back["sprint_name"] = before["sprint_name"] ?? nil }
                    return ActionUndo(action: "atlassian.issue.sprint.move", input: .object(back))
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("Atlassian isn't ready.") }
                let issues: JSONValue = ["issues": [.string(input.string("key"))]]
                if let sprint = input["sprint"]?.int {
                    _ = try await jira("POST", "rest/agile/1.0/sprint/\(sprint)/issue", issues)
                } else {
                    _ = try await jira("POST", "rest/agile/1.0/backlog/issue", issues)
                }
                return ["key": input["key"] ?? nil, "sprint": input["sprint"] ?? nil]
            },
            ActionExecutor(
                id: "atlassian.worklog.add", title: "Log time",
                summary: "Log time spent on a Jira issue (Jira's format: \"1h 30m\", \"2d\"), optionally with a comment and a start time (ISO 8601).",
                properties: ["key": key, "time_spent": JSONSchema.string("e.g. 1h 30m."), "comment": JSONSchema.string("Optional comment."),
                             "started": JSONSchema.string("Optional start, ISO 8601 (default now).")],
                required: ["key", "time_spent"], target: target,
                describe: { "Log \($0.string("time_spent")) on \($0.string("key"))" },
                undo: { input, _, result in
                    result["id"]?.string.map { ActionUndo(action: "atlassian.worklog.delete", input: ["key": input["key"] ?? nil, "id": .string($0)]) }
                }
            ) { [weak self] input in
                guard let self else { throw ToolError("Atlassian isn't ready.") }
                var body: [String: JSONValue] = ["timeSpent": .string(input.string("time_spent")),
                                                 "started": .string(Self.jiraDate(input["started"]?.string))]
                if let comment = input["comment"]?.string, !comment.isEmpty { body["comment"] = AtlassianFormats.document(comment) }
                let logged = try await jira("POST", "rest/api/3/issue/\(input.string("key"))/worklog", .object(body))
                return ["key": input["key"] ?? nil, "id": logged["id"] ?? nil]
            },
            ActionExecutor(
                id: "atlassian.worklog.delete", title: "Delete logged time",
                summary: "Delete a worklog entry from a Jira issue.",
                properties: ["key": key, "id": JSONSchema.string("Worklog id.")], required: ["key", "id"],
                risk: .medium, idempotent: true, target: target,
                describe: { "Delete a time entry on \($0.string("key"))" }
            ) { [weak self] input in
                guard let self else { throw ToolError("Atlassian isn't ready.") }
                do {
                    _ = try await jira("DELETE", "rest/api/3/issue/\(input.string("key"))/worklog/\(input.string("id"))")
                } catch let error as HTTPError where error.status == 404 {}
                return ["key": input["key"] ?? nil, "deleted": input["id"] ?? nil]
            },
        ]
    }

    private func labelExecutor(add: Bool, key: JSONValue, target: @escaping @MainActor (JSONValue) -> String) -> ActionExecutor {
        ActionExecutor(
            id: add ? "atlassian.issue.label.add" : "atlassian.issue.label.remove", title: add ? "Add a label" : "Remove a label",
            summary: add ? "Add a label to a Jira issue." : "Remove a label from a Jira issue.",
            properties: ["key": key, "label": JSONSchema.string("Label, without spaces.")], required: ["key", "label"],
            idempotent: true, target: target,
            describe: { "\(add ? "Add" : "Remove") the label \($0.string("label")) \(add ? "to" : "from") \($0.string("key"))" },
            undo: { input, _, _ in ActionUndo(action: add ? "atlassian.issue.label.remove" : "atlassian.issue.label.add", input: input) }
        ) { [weak self] input in
            guard let self else { throw ToolError("Atlassian isn't ready.") }
            let label = input.string("label")
            guard !label.isEmpty, !label.contains(" ") else { throw ToolError("A Jira label has no spaces: “\(label)”.") }
            _ = try await jira("PUT", "rest/api/3/issue/\(input.string("key"))", ["update": ["labels": [[add ? "add" : "remove": .string(label)]]]])
            return ["key": input["key"] ?? nil, "label": .string(label)]
        }
    }

    // MARK: Requests

    /// One Jira request through the connection (retries are the queue's).
    @discardableResult
    func jira(_ method: String, _ path: String, _ body: JSONValue? = nil, query: [URLQueryItem] = []) async throws -> JSONValue {
        let connection = try requireConnection()
        // Every part was checked where it came from; this is where a missed one would do harm.
        guard !path.contains(".."), !path.contains("//"), !path.hasSuffix("/"), path.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "/-_.".contains($0)) }) else {
            throw ToolError("Bad Jira path \(path).")
        }
        guard var components = connection.url(path).flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }) else {
            throw ToolError("Bad Jira path \(path).")
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw ToolError("Bad Jira path \(path).") }
        let request = try HTTP.request(url, method: method, body: body, headers: ["Accept": "application/json"])
        let (data, _) = try await connection.send(request, service: "Jira")
        return data.isEmpty ? .null : ((try? JSONValue.parse(data)) ?? .null)
    }

    /// Some of an issue's fields, as Jira returns them.
    func issueFields(_ key: String, _ fields: String) async throws -> JSONValue {
        try await jira("GET", "rest/api/3/issue/\(key)", query: [URLQueryItem(name: "fields", value: fields)])["fields"] ?? .null
    }

    // MARK: Inputs

    /// The input as the card shows it and the run uses it: keys and ids of the right shape, one
    /// text, and the names of the person and the sprint as Dash knows them, not as the caller says.
    nonisolated static func settled(_ input: JSONValue, sprint: (Int) -> String?, person: (String) -> String?) throws -> JSONValue {
        guard var fields = input.object else { throw ToolError("Give the action's input.") }
        for name in ["key", "other"] {
            guard let value = fields[name], value != .null else { continue }
            let key = value.string?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
            guard validIssueKey(key) else { throw ToolError("Issue key should look like KAN-1234.") }
            fields[name] = .string(key)
        }
        for name in ["id", "comment_id"] {
            guard let value = fields[name], value != .null else { continue }
            let id = value.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? value.int.map(String.init) ?? ""
            guard !id.isEmpty, id.allSatisfy({ $0.isASCII && $0.isNumber }) else { throw ToolError("\(name) should be digits, like 10042.") }
            fields[name] = .string(id)
        }
        if let emoji = fields["emoji"]?.string, emoji.isEmpty || !emoji.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) {
            throw ToolError("emoji should be an emoji id, like 1f44d.")
        }
        if let document = fields["document"], document != .null, fields["text"]?.string?.isEmpty == false {
            throw ToolError("Give the comment as text or as a document, not both: only one can be posted.")
        }
        // Each name has its own mark, and only Dash gives it.
        func check(_ name: String, _ known: String?) {
            fields[name + "_checked"] = nil
            if let known, !known.isEmpty {
                fields[name] = .string(known)
                fields[name + "_checked"] = true
            }
        }
        check("name", fields["account_id"]?.string.flatMap { $0.isEmpty ? nil : person($0) })
        check("sprint_name", fields["sprint"]?.int.flatMap(sprint))
        return .object(fields)
    }

    /// A person or a sprint on a card: its name when Dash knows it, else what will really be sent,
    /// with the name the caller gave marked as such.
    nonisolated static func label(_ input: JSONValue, name: String, id: String) -> String {
        guard let given = input[name]?.string, !given.isEmpty else { return id }
        return input[name + "_checked"]?.bool == true ? given : "\(id) (called “\(preview(given))” in the request)"
    }

    /// A sprint's name in the tables Dash filled.
    private func sprintName(_ id: Int) -> String? {
        let rows = try? database?.context.fetch(FetchDescriptor<AtlassianSprint>(predicate: #Predicate { $0.sprintID == id }))
        return rows?.first?.name
    }

    /// Someone's name from the comments Dash fetched.
    private func personName(_ account: String) -> String? {
        let rows = try? database?.context.fetch(FetchDescriptor<AtlassianComment>(predicate: #Predicate { $0.authorID == account }))
        return rows?.first?.author
    }

    /// The comment a reaction goes to. Jira's reactions only take the comment's id: the issue on the
    /// card is the caller's word until `checkComment`.
    nonisolated static func comment(_ input: JSONValue) -> String {
        input.string("key").isEmpty ? "comment \(input.string("comment_id"))" : "a comment on \(input.string("key"))"
    }

    /// Throws unless the comment is on the issue the card named.
    private func checkComment(_ input: JSONValue) async throws {
        guard !input.string("key").isEmpty else { return }
        do {
            try await jira("GET", "rest/api/3/issue/\(input.string("key"))/comment/\(input.string("comment_id"))")
        } catch let error as HTTPError where error.status == 404 {
            throw ToolError("Comment \(input.string("comment_id")) isn't on \(input.string("key")).")
        }
    }

    /// The start of the comment that will be posted.
    nonisolated static func commentPreview(_ input: JSONValue) -> String {
        if let document = input["document"], document != .null { return preview(AtlassianFormats.text(fromADF: document)) }
        return preview(input["text"]?.string ?? "")
    }

    /// A comment's body: the given ADF document, or the text as paragraphs.
    nonisolated static func body(_ input: JSONValue) throws -> JSONValue {
        if let document = input["document"], document != .null { return document }
        guard let text = input["text"]?.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ToolError("Give the comment's text.") }
        return AtlassianFormats.document(text)
    }

    /// The fields an update sets: summary, description (as ADF), due date and any by id.
    nonisolated static func fieldValues(_ input: JSONValue) -> [String: JSONValue] {
        var fields = input["fields"]?.object ?? [:]
        if let summary = input["summary"]?.string { fields["summary"] = .string(summary) }
        if let description = input["description"]?.string { fields["description"] = AtlassianFormats.document(description) }
        if let due = input["duedate"] { fields["duedate"] = due }
        return fields
    }

    nonisolated static func fieldIDs(_ input: JSONValue) -> [String] { fieldValues(input).keys.sorted() }

    /// Jira's worklog time: "2026-12-02T09:30:00.000+0100".
    nonisolated static func jiraDate(_ text: String?) -> String {
        let date = text.flatMap { try? Date($0, strategy: .iso8601) } ?? .now
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
        return formatter.string(from: date)
    }

    nonisolated static func preview(_ text: String) -> String {
        let line = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return line.count > 80 ? String(line.prefix(80)) + "…" : line
    }
}

private extension JSONValue {
    func string(_ key: String) -> String { self[key]?.string ?? "" }
}
