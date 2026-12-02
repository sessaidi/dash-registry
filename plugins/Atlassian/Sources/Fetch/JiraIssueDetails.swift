import DashKit
import Foundation
import Ingestor

/// The Jira data a feature's issue view needs that a compact mapper can't give: the issue with
/// every field and the site's field names (rich text kept as Atlassian Document Format), the pull
/// requests in its development panel, and the reactions on its comments. Each takes several calls
/// or reshapes Jira's answer, so they're custom loads; Ingestor still sanitizes, caps and stores
/// what they return.
extension AtlassianIntegration {
    /// The standard fields an issue view shows. Everything else `fields=*all` sends (worklogs,
    /// watchers, votes, attachments, time tracking…) is left out to keep the record small.
    nonisolated static let issueViewFields: Set<String> = [
        "summary", "status", "assignee", "reporter", "priority", "issuetype", "project", "description", "created", "updated", "duedate",
        "labels", "components", "fixVersions", "parent", "subtasks", "issuelinks", "statuscategorychangedate", "resolution", "resolutiondate",
    ]
    /// Keys dropped everywhere in a stored issue: links back to the API, avatars and icons (URLs
    /// with nothing to read), and people's email addresses.
    nonisolated static let droppedKeys: Set<String> = ["self", "avatarUrls", "iconUrl", "emailAddress", "expand", "timeZone"]
    /// The newest comments kept with an issue (the issue itself only carries the oldest page).
    nonisolated static let issueViewComments = 100
    /// What a stored issue view may weigh, in bytes of JSON: under Ingestor's 200 KB cap, which
    /// would otherwise replace the whole answer with a truncated string no view can read.
    nonisolated static let issueViewBudget = 180_000

    // MARK: Issue view

    /// One issue as an issue view needs it: GET issue?fields=*all&expand=names, then the newest
    /// comments when the issue has more than its own comment page holds.
    func fetchIssueView(_ input: JSONValue) async throws -> JSONValue {
        let client = try ingestClient
        let raw = try await client.fetch(IngestRoute("/rest/api/3/issue/{key}", query: ["fields": "*all", "expand": "names"]), input: input)
        let page = raw["fields"]?["comment"]
        var latest: [JSONValue]?
        if (page?["total"]?.int ?? 0) > (page?["comments"]?.array?.count ?? 0) {
            let route = IngestRoute("/rest/api/3/issue/{key}/comment", query: ["orderBy": "-created", "maxResults": .value(String(Self.issueViewComments))],
                                    items: "comments", optional: true)
            latest = try await client.fetch(route, input: input).array.flatMap { $0.isEmpty ? nil : $0 }
        }
        return Self.issueView(raw, latestComments: latest, site: siteBase)
    }

    /// Jira's issue reduced to what an issue view reads, in Jira's own shape (`id`, `key`,
    /// `fields`, `names`) so a view parses it like the live answer, plus plain fields Dashii and
    /// boards read without knowing the site's custom field ids: story points and sprint (found by
    /// their names), when the issue entered its status category, and its parent with its type.
    /// `comments` are the newest first, with their rich text; `latestComments` (newest first)
    /// replaces the issue's own page, which holds the oldest.
    nonisolated static func issueView(_ raw: JSONValue, latestComments: [JSONValue]?, site: String) -> JSONValue {
        let allNames = raw["names"]?.object ?? [:]
        var fields: [String: JSONValue] = [:]
        for (id, value) in raw["fields"]?.object ?? [:] where value != .null {
            if issueViewFields.contains(id) || (id.hasPrefix("customfield_") && allNames[id] != nil) { fields[id] = slim(value) }
        }
        let names = allNames.filter { fields[$0.key] != nil && $0.key.hasPrefix("customfield_") }
        let page = raw["fields"]?["comment"]
        let comments = (latestComments ?? Array((page?["comments"]?.array ?? []).reversed())).prefix(issueViewComments).map(slim)
        let key = raw["key"]?.string ?? ""
        let summary: [String: JSONValue] = [
            "id": raw["id"] ?? .null, "key": .string(key), "url": .string(site + "/browse/" + key),
            "summary": fields["summary"] ?? .null, "status": fields["status"]?["name"] ?? .null,
            "status_category": fields["status"]?["statusCategory"]?["key"] ?? .null,
            "in_status_since": fields["statuscategorychangedate"] ?? .null,
            "type": fields["issuetype"]?["name"] ?? .null, "priority": fields["priority"]?["name"] ?? .null,
            "assignee": fields["assignee"]?["displayName"] ?? .null,
            "parent": fields["parent"].map(parentSummary) ?? .null,
            "story_points": storyPoints(fields, names: names), "sprint": sprint(fields, names: names),
            "comment_count": page?["total"] ?? .number(Double(comments.count)),
        ]
        return fitted(summary: summary, fields: fields, names: names, comments: Array(comments), budget: issueViewBudget)
    }

    /// The view within `budget` bytes: the oldest comments go first, then the description loses
    /// its formatting (kept as plain paragraphs), then the custom fields other than story points
    /// and sprint. `trimmed` says what was given up, so a reader knows the copy is partial.
    nonisolated static func fitted(summary: [String: JSONValue], fields: [String: JSONValue], names: [String: JSONValue],
                                   comments: [JSONValue], budget: Int) -> JSONValue {
        var fields = fields
        var names = names
        var comments = comments
        var trimmed: [JSONValue] = []
        func view() -> JSONValue {
            var object = summary
            object["fields"] = .object(fields)
            object["names"] = .object(names)
            object["comments"] = .array(comments)
            if !trimmed.isEmpty { object["trimmed"] = .array(trimmed) }
            return .object(object)
        }
        var size = view().jsonString().utf8.count
        guard size > budget else { return view() }
        if !comments.isEmpty {
            while size > budget, let oldest = comments.popLast() { size -= oldest.jsonString().utf8.count + 1 }
            trimmed.append("comments")
        }
        if size > budget, let description = fields["description"] {
            fields["description"] = plainDocument(cut(plainText(description)))
            trimmed.append("description")
            size = view().jsonString().utf8.count
        }
        if size > budget {
            let kept = [storyPointsField(fields, names: names), sprintField(fields, names: names)].compactMap(\.self)
            for id in fields.keys where id.hasPrefix("customfield_") && !kept.contains(id) { fields[id] = nil }
            names = names.filter { kept.contains($0.key) }
            trimmed.append("custom_fields")
        }
        return view()
    }

    /// A Jira value without its API links, avatars, icons or email addresses; a person is their
    /// display name and account id.
    nonisolated static func slim(_ value: JSONValue) -> JSONValue {
        switch value {
        case .object(let object):
            if let account = object["accountId"] {
                return ["accountId": account, "displayName": object["displayName"] ?? .null]
            }
            return .object(object.filter { !droppedKeys.contains($0.key) }.mapValues(slim))
        case .array(let items):
            return .array(items.map(slim))
        default:
            return value
        }
    }

    /// An issue's parent (an epic, or the story of a sub-task) as lists show it.
    nonisolated static func parentSummary(_ parent: JSONValue) -> JSONValue {
        ["key": parent["key"] ?? .null, "summary": parent["fields"]?["summary"] ?? .null,
         "type": parent["fields"]?["issuetype"]?["name"] ?? .null, "status": parent["fields"]?["status"]?["name"] ?? .null]
    }

    /// The first custom field (in key order, so the same one every time) whose name matches.
    nonisolated static func customField(_ fields: [String: JSONValue], names: [String: JSONValue], where matches: (String) -> Bool) -> String? {
        fields.keys.filter { $0.hasPrefix("customfield_") }.sorted().first { id in
            fields[id] != .null && (names[id]?.string).map { matches($0.lowercased()) } == true
        }
    }

    /// "Story Points" on company-managed projects, "Story point estimate" on team-managed ones.
    nonisolated static func storyPointsField(_ fields: [String: JSONValue], names: [String: JSONValue]) -> String? {
        customField(fields, names: names) { $0.contains("story point") }
    }

    nonisolated static func sprintField(_ fields: [String: JSONValue], names: [String: JSONValue]) -> String? {
        customField(fields, names: names) { $0 == "sprint" }
    }

    nonisolated static func storyPoints(_ fields: [String: JSONValue], names: [String: JSONValue]) -> JSONValue {
        storyPointsField(fields, names: names).flatMap { fields[$0] } ?? .null
    }

    /// The issue's active sprint, else its latest one: id, name, state, dates and goal.
    nonisolated static func sprint(_ fields: [String: JSONValue], names: [String: JSONValue]) -> JSONValue {
        guard let id = sprintField(fields, names: names), let sprints = fields[id]?.array, !sprints.isEmpty else { return .null }
        let sprint = sprints.first { $0["state"]?.string == "active" } ?? sprints.last ?? .null
        return sprintMapper.map(sprint)
    }

    /// A sprint as boards and issues store it.
    nonisolated static var sprintMapper: IngestMapper {
        IngestMapper(["id": "id", "name": "name", "state": "state", "start": "startDate", "end": "endDate", "goal": "goal"])
    }

    /// A document's words, one block per paragraph, heading, list item or code block, without
    /// formatting marks.
    nonisolated static func plainText(_ document: JSONValue) -> String {
        var blocks: [String] = []
        var line = ""
        func walk(_ node: JSONValue) {
            let type = node["type"]?.string ?? ""
            if let text = node["text"]?.string { line += text }
            if type == "hardBreak" { line += "\n" }
            if type == "mention" { line += node["attrs"]?["text"]?.string ?? "" }
            for child in node["content"]?.array ?? [] { walk(child) }
            if ["paragraph", "heading", "codeBlock", "listItem", "taskItem"].contains(type), !line.isEmpty {
                blocks.append(line)
                line = ""
            }
        }
        walk(document)
        if !line.isEmpty { blocks.append(line) }
        return blocks.joined(separator: "\n\n")
    }

    /// Text as a document of plain paragraphs, one per blank-line-separated block.
    nonisolated static func plainDocument(_ text: String) -> JSONValue {
        let paragraphs = text.components(separatedBy: "\n\n").filter { !$0.isEmpty }.map { block -> JSONValue in
            ["type": "paragraph", "content": [["type": "text", "text": .string(block)]]]
        }
        return ["type": "doc", "version": 1, "content": .array(paragraphs)]
    }

    // MARK: Development panel

    /// The development panel's pull requests: the summary (how many, overall state), then the
    /// list from each code host it names (GitHub, GitLab, Bitbucket…). A host whose list fails
    /// leaves the summary standing.
    func fetchDevelopment(_ input: JSONValue) async throws -> JSONValue {
        let client = try ingestClient
        let answer = try await client.fetch(IngestRoute("/rest/dev-status/latest/issue/summary", query: ["issueId": .input("issue_id")]), input: input)
        let pullRequests = answer["summary"]?["pullrequest"]
        let count = pullRequests?["overall"]?["count"]?.int ?? 0
        var pulls: [JSONValue] = []
        if count > 0 {
            let hosts = (pullRequests?["byInstanceType"]?.object ?? [:]).filter { ($0.value["count"]?.int ?? 0) > 0 }.keys.sorted()
            for host in hosts {
                let route = IngestRoute("/rest/dev-status/latest/issue/detail",
                                        query: ["issueId": .input("issue_id"), "applicationType": .value(host), "dataType": "pullrequest"],
                                        items: "detail", optional: true, map: IngestMapper(["pulls": .list("pullRequests", Self.pullMapper)]))
                pulls += (try await client.fetch(route, input: input).array ?? []).flatMap { $0["pulls"]?.array ?? [] }
            }
        }
        return ["issue_id": input["issue_id"] ?? .null, "pull_requests": .number(Double(count)),
                "state": pullRequests?["overall"]?["state"] ?? .null, "pulls": .array(pulls)]
    }

    /// A pull request in the development panel.
    nonisolated static var pullMapper: IngestMapper {
        IngestMapper(["id": "id", "title": "name", "url": "url", "status": "status", "branch": "source.branch", "target": "destination.branch",
                      "repo": "repositoryName", "author": "author.name", "updated": "lastUpdate"])
    }

    // MARK: Reactions

    /// Reactions on comments. Jira's reactions service is the one its web app uses (not part of
    /// the documented REST API): it answers a list, or an object holding one.
    func fetchReactions(_ input: JSONValue) async throws -> JSONValue {
        let ids = Self.commentIDs(input)
        let answer = try await ingestClient.fetch(IngestRoute("/rest/reactions/1.0/reactions/view", query: ["commentIds": .value(ids.joined(separator: ","))]),
                                                  input: input)
        let reactions = (answer.array ?? answer["reactions"]?.array ?? []).compactMap { item -> JSONValue? in
            guard let comment = item["commentId"]?.string ?? item["commentId"]?.int.map(String.init), let emoji = item["emojiId"]?.string else { return nil }
            return ["comment_id": .string(comment), "emoji_id": .string(emoji), "count": .number(Double(item["count"]?.int ?? 1)),
                    "mine": .bool(item["reacted"]?.bool ?? false)]
        }
        return ["comment_ids": .array(ids.map(JSONValue.string)), "reactions": .array(reactions)]
    }

    /// The input's comment ids: a list, or one comma-separated string.
    nonisolated static func commentIDs(_ input: JSONValue) -> [String] {
        let values = input["comment_ids"]?.array ?? (input["comment_ids"]?.string?.split(separator: ",").map { .string(String($0)) } ?? [])
        return values.compactMap { $0.string?.trimmingCharacters(in: .whitespaces) ?? $0.int.map(String.init) }.filter { !$0.isEmpty }
    }
}
