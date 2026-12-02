import DashKit
import Foundation
import SwiftData

/// Jira issues for DashQL: the `jira` dataset (Dash's local copy) and the board widget's query bar.
extension JiraIssue {
    static let queryFields: [QueryDataset.Field] = [
        .init("key", "string", "Issue key, e.g. KAN-1234 (joins prs.tickets and agents.issue_key)", aliases: ["ticket", "id"]),
        .init("summary", "string", "Title", aliases: ["title"]),
        .init("status", "string", "Status name, e.g. In Progress"),
        .init("status_category", "string", "new (to do), indeterminate (in progress) or done", aliases: ["category"]),
        .init("assignee", "string", "Assignee's name"),
        .init("priority", "string", "Highest, High, Medium, Low…"),
        .init("type", "string", "Story, Bug, Task…", aliases: ["issue_type"]),
        .init("labels", "list", "Labels"),
        .init("project", "string", "Project key, e.g. KAN"),
        .init("updated", "date", "Last update"),
        .init("followed", "bool", "The user follows it"),
        .init("on_board", "bool", "On a followed board"),
        .init("board_ids", "list", "Followed boards it's on"),
        .init("url", "string", "Browse link"),
        .init("points", "number", "Story points (from Atlassian, when it came from a board)", aliases: ["story_points"]),
        .init("sprint_id", "number", "Active sprint on its board (from Atlassian)"),
        .init("in_status_since", "date", "When it entered its status category (from Atlassian)"),
        .init("parent", "string", "Parent or epic key (from Atlassian)", aliases: ["epic"]),
    ]

    @MainActor var queryRow: JSONValue { queryRow(stored: nil) }

    /// The row, from Atlassian's copy of the ticket when there is one.
    @MainActor
    func queryRow(stored: AtlassianIssue?) -> JSONValue {
        let ticket = JiraTicket(self, stored: stored)
        return [
            "key": .string(key), "summary": .string(ticket.summary), "status": .string(ticket.statusName), "status_category": .string(ticket.statusCategory),
            "assignee": ticket.assignee.queryValue, "priority": ticket.priority.queryValue, "type": ticket.issueType.queryValue,
            "labels": .array(ticket.labels.map(JSONValue.string)), "project": .string(String(key.split(separator: "-").first ?? "")),
            "updated": ticket.updated.queryValue, "followed": .bool(followed), "on_board": .bool(onBoard),
            "board_ids": .array(boardIDs.map { .number(Double($0)) }), "url": .string(ticket.url),
            "points": ticket.points.map { .number($0) } ?? .null, "sprint_id": ticket.sprintID.map { .number(Double($0)) } ?? .null,
            "in_status_since": ticket.inStatusSince.queryValue, "parent": ticket.parentKey.queryValue,
        ]
    }
}

extension JiraBoardFeature {
    var datasets: [QueryDataset] {
        [QueryDataset(name: "jira", aliases: ["tickets", "issues"], summary: "Jira issues on the followed boards and the tickets the user follows, as Atlassian stored them (points, sprint, time in status and parent when Atlassian has them).",
                      fields: JiraIssue.queryFields) { [weak self] _ in
            guard let context = self?.host?.context else { return [] }
            let issues = (try? context.fetch(FetchDescriptor<JiraIssue>(sortBy: [SortDescriptor(\.updated, order: .reverse)]))) ?? []
            return self?.queryRows(issues) ?? []
        }]
    }
}
