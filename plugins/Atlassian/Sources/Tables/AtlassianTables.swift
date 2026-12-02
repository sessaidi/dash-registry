import DashKit
import Foundation
import Ingestor
import SwiftData

/// Atlassian's own database (`atlassian.store`): typed tables of the Jira data its fetchers
/// stored, which features read directly and DashQL queries (`jira_issues`, `jira_boards`,
/// `jira_sprints`, `jira_comments`). The fetch cache stays the source of truth: the tables mirror
/// it and are rebuilt from it when the file is made again.
extension AtlassianIntegration {
    /// For features that read the tables (`IngestDatabase.reading`): the file and its schema
    /// version. Absent while the tables are only in memory.
    var databaseExport: JSONValue? {
        guard let databaseFolder, database != nil else { return nil }
        return ["name": .string(AtlassianSchema.name), "folder": .string(databaseFolder.path(percentEncoded: false)),
                "schema": .number(Double(AtlassianSchema.version))]
    }

    /// The tables, the resources that fill them, and how a stored item fills a row.
    var ingestTables: [IngestTable] {
        let resources = ingestResources
        func filling(_ kinds: [String]) -> [IngestResource] { resources.filter { kinds.contains($0.kind) } }
        return [
            IngestTable(AtlassianIssue.self, from: filling(["jira.my_issues", "jira.search", "jira.board", "jira.issue"]), items: "issues", id: "key") { row, item in
                row.key = item.string("key")
                row.project = String(row.key.split(separator: "-").first ?? "")
                row.summary = item.string("summary")
                row.status = item.string("status")
                row.statusID = item.string("status_id")
                row.statusCategory = item.string("status_category")
                row.type = item.string("type")
                row.priority = item.string("priority")
                row.assignee = item.string("assignee")
                row.labels = item.strings("labels")
                row.updated = item.date("updated")
                row.inStatusSince = item.date("in_status_since")
                row.parentKey = item.string("parent.key")
                row.parentType = item.string("parent.type")
                row.points = item["points"]?.double
                row.sprintID = item.int("sprint_id")
                row.url = item.string("url")
            },
            IngestTable(AtlassianBoard.self, from: filling(["jira.board"]), id: "board") { row, item in
                row.boardID = item.int("board")
                row.name = item.string("name")
                let columns = item["columns"]?.array ?? []
                row.columnNames = columns.map { $0.string("name") }
                row.columnStatusIDs = columns.map { $0.strings("status_ids") }
                row.pointsField = item.string("points_field")
                row.pointsName = item.string("points_name")
            },
            IngestTable(AtlassianSprint.self, from: filling(["jira.board"]), items: "sprints", inherit: ["board"], id: "id") { row, item in
                row.sprintID = item.int("id")
                row.boardID = item.int("board")
                row.name = item.string("name")
                row.state = item.string("state")
                row.start = item.date("start")
                row.end = item.date("end")
                row.goal = item.string("goal")
            },
            IngestTable(AtlassianComment.self, from: filling(["jira.comments"]), items: "comments", inherit: ["key"], id: "id") { row, item in
                row.key = item.string("key")
                row.commentID = item.string("id")
                row.author = item.string("author")
                row.authorID = item.string("author_id")
                row.created = item.date("created")
                row.text = item.string("text")
            },
        ]
    }

    /// Opens `atlassian.store` (made again, then rebuilt from the cache, when it can't be opened).
    func openDatabase() {
        do {
            database = try IngestDatabase(name: AtlassianSchema.name, models: AtlassianSchema.models, folder: databaseFolder, inMemory: databaseFolder == nil)
            try ingestor.syncTables()
        } catch {
            database = nil
        }
    }

    /// A table's rows as DashQL rows: the stored item with `synced_at` and `stale`.
    func tableRows<Row: IngestRow>(_ descriptor: FetchDescriptor<Row>) -> [JSONValue] {
        guard let database, let rows = try? database.context.fetch(descriptor) else { return [] }
        return rows.map { row in
            let freshness = Freshness(syncedAt: row.syncedAt, maxAge: maxAge, refresh: nil, now: now())
            let item = (try? JSONValue.parse(Data(row.item.utf8))) ?? [:]
            return item.merging(["synced_at": freshness.json["synced_at"] ?? .null, "stale": .bool(freshness.stale)])
        }
    }

    /// The tables for DashQL.
    var tableDatasets: [QueryDataset] {
        let fresh: [QueryDataset.Field] = [.init("synced_at", "date", "When Dash fetched it"), .init("stale", "bool", "Older than the freshness window")]
        return [
            QueryDataset(name: "jira_issues", aliases: ["atlassian_issues"],
                         summary: "Jira issues Atlassian fetched (your issues, searches, boards, issues read in full), the newest copy of each, from Atlassian's own tables. Points and sprint are set when the copy came from a board.",
                         fields: [.init("key", "string", "Issue key (joins prs.tickets)", aliases: ["ticket"]), .init("summary"), .init("status"),
                                  .init("status_category", "string", "new, indeterminate or done"), .init("type"), .init("priority"), .init("assignee"),
                                  .init("labels", "list"), .init("updated", "date"), .init("in_status_since", "date", "When it entered its status"),
                                  .init("parent.key", "string", "Parent or epic", aliases: ["epic"]), .init("points", "number", "Story points"),
                                  .init("sprint_id", "number", "Active sprint on its board"), .init("url")] + fresh) { [weak self] _ in
                self?.tableRows(FetchDescriptor<AtlassianIssue>(sortBy: [SortDescriptor(\.updated, order: .reverse)])) ?? []
            },
            QueryDataset(name: "jira_boards", aliases: ["atlassian_boards"], summary: "Jira boards Atlassian fetched: name, columns and their status ids, estimate field.",
                         fields: [.init("board", "number", "Board id"), .init("name"), .init("columns.name", "list", "Columns in order"),
                                  .init("points_name", "string", "How it estimates")] + fresh) { [weak self] _ in
                self?.tableRows(FetchDescriptor<AtlassianBoard>(sortBy: [SortDescriptor(\.name)])) ?? []
            },
            QueryDataset(name: "jira_sprints", aliases: ["atlassian_sprints", "sprints"], summary: "Active sprints of the Jira boards Atlassian fetched: name, state, start, end and goal.",
                         fields: [.init("id", "number", "Sprint id"), .init("board", "number", "Board id"), .init("name"), .init("state"),
                                  .init("start", "date"), .init("end", "date"), .init("goal")] + fresh) { [weak self] _ in
                self?.tableRows(FetchDescriptor<AtlassianSprint>(sortBy: [SortDescriptor(\.start, order: .reverse)])) ?? []
            },
            QueryDataset(name: "jira_comments", aliases: ["atlassian_comments"], summary: "Comments on Jira issues Atlassian fetched (jira.comments), newest pages as fetched.",
                         fields: [.init("key", "string", "Issue key", aliases: ["ticket"]), .init("id", "string", "Comment id"), .init("author"),
                                  .init("created", "date"), .init("text")] + fresh) { [weak self] _ in
                self?.tableRows(FetchDescriptor<AtlassianComment>(sortBy: [SortDescriptor(\.created, order: .reverse)])) ?? []
            },
        ]
    }
}
