@_spi(DashHost) import DashKit
import DashKitTesting
import Foundation
import Ingestor
import SwiftData
import Testing

/// Atlassian's own tables: what Jira fetches fill, how features find the file, what DashQL reads.
@MainActor
@Suite(.serialized)
struct AtlassianTablesTests {
    let site = "tables-\(UUID().uuidString.prefix(8).lowercased()).atlassian.net"
    let sandbox = Sandbox()
    let atlassian: AtlassianIntegration
    let mirror = MemorySyncedStore()
    let host: TestHost

    init() throws {
        sandbox.configure(site: "https://" + site)
        atlassian = sandbox.integration()
        atlassian.mirror = mirror
        host = try TestHost([atlassian])
        atlassian.openDatabase(host)
    }

    func serve(_ routes: [String: String]) {
        StubURLProtocol.serve(site) { request in
            routes[request.url?.path() ?? ""].map { .init(status: 200, body: Data($0.utf8)) } ?? .init(status: 404, body: Data("{}".utf8))
        }
    }

    func fetch(_ name: String, _ input: JSONValue = [:]) async throws {
        _ = try await #require(atlassian.fetchers.first { $0.name == name }).fetch(input)
    }

    func rows<Row: IngestRow>(_ type: Row.Type) throws -> [Row] {
        try #require(atlassian.database).context.fetch(FetchDescriptor<Row>(sortBy: [SortDescriptor(\.rowKey)]))
    }

    @Test func aBoardFillsItsIssuesColumnsAndSprints() async throws {
        defer { sandbox.cleanUp() }
        serve(["/rest/agile/1.0/board/7/configuration": AtlassianFetchTests.board, "/rest/agile/1.0/board/7/sprint": AtlassianFetchTests.sprints,
               "/rest/agile/1.0/board/7/sprint/3/issue": AtlassianFetchTests.search])
        try await fetch("jira.board", ["board": 7])

        let issue = try #require(try rows(AtlassianIssue.self).first)
        #expect(try rows(AtlassianIssue.self).count == 1)
        #expect(issue.key == "KAN-1" && issue.project == "KAN" && issue.status == "To Do" && issue.statusCategory == "new" && issue.priority == "High")
        #expect(issue.labels == ["auth"] && issue.parentKey == "KAN-100" && issue.parentType == "Epic")
        #expect(issue.points == 3 && issue.sprintID == 3 && issue.inStatusSince == DashDate.parse("2026-10-30T08:00:00.000+0000"))
        #expect(issue.url == "https://\(site)/browse/KAN-1")
        // Fetched data is sanitized before it's stored, the tables included.
        #expect(!issue.summary.contains("ghp_abcdefghij") && !issue.item.contains("ghp_abcdefghij"))

        let board = try #require(try rows(AtlassianBoard.self).first)
        #expect(board.boardID == 7 && board.name == "Billing board" && board.columnNames == ["To Do", "Done"] && board.columnStatusIDs == [["1"], ["3", "4"]])
        #expect(board.pointsField == "customfield_10016" && board.pointsName == "Story point estimate")

        let sprint = try #require(try rows(AtlassianSprint.self).first)
        #expect(sprint.sprintID == 3 && sprint.boardID == 7 && sprint.name == "Sprint 3" && sprint.state == "active" && sprint.goal == "Ship sign-in")
        #expect(sprint.start == DashDate.parse("2026-11-02T09:00:00.000Z") && sprint.end == DashDate.parse("2026-11-16T09:00:00.000Z"))
    }

    @Test func searchesAndBoardsShareOneIssueRow() async throws {
        defer { sandbox.cleanUp() }
        serve(["/rest/api/3/search/jql": AtlassianFetchTests.search,
               "/rest/agile/1.0/board/7/configuration": AtlassianFetchTests.board, "/rest/agile/1.0/board/7/sprint": AtlassianFetchTests.sprints,
               "/rest/agile/1.0/board/7/sprint/3/issue": AtlassianFetchTests.search])
        try await fetch("jira.search", ["jql": "project = KAN"])
        #expect(try rows(AtlassianIssue.self).map(\.key) == ["KAN-1"] && rows(AtlassianIssue.self).first?.sprintID == 0)
        try await fetch("jira.board", ["board": 7])
        #expect(try rows(AtlassianIssue.self).map(\.key) == ["KAN-1"] && rows(AtlassianIssue.self).first?.sprintID == 3)
    }

    @Test func commentsKeepTheirIdsAndAuthors() async throws {
        defer { sandbox.cleanUp() }
        serve(["/rest/api/3/issue/KAN-12/comment": #"{"total":2,"comments":[{"id":"10002","author":{"accountId":"acc-sam","displayName":"Sam"},"created":"2026-11-11T10:00:00.000+0000","body":{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"Merged"}]}]}},{"id":"10001","author":{"accountId":"acc-ada","displayName":"Ada"},"created":"2026-11-10T10:00:00.000+0000","body":{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"On it"}]}]}}]}"#])
        try await fetch("jira.comments", ["key": "KAN-12"])
        let comments = try rows(AtlassianComment.self)
        #expect(comments.map(\.commentID) == ["10001", "10002"] && comments.allSatisfy { $0.key == "KAN-12" })
        #expect(comments.map(\.author) == ["Ada", "Sam"] && comments.map(\.authorID) == ["acc-ada", "acc-sam"] && comments.map(\.text) == ["On it", "Merged"])
    }

    @Test func dashQLReadsTheTables() async throws {
        defer { sandbox.cleanUp() }
        serve(["/rest/agile/1.0/board/7/configuration": AtlassianFetchTests.board, "/rest/agile/1.0/board/7/sprint": AtlassianFetchTests.sprints,
               "/rest/agile/1.0/board/7/sprint/3/issue": AtlassianFetchTests.search])
        try await fetch("jira.board", ["board": 7])
        func dataset(_ name: String) throws -> QueryDataset { try #require(atlassian.datasets.first { $0.name == name }) }
        let issues = try await dataset("jira_issues").rows(nil)
        #expect(issues.count == 1 && issues[0]["key"] == "KAN-1" && issues[0]["sprint_id"] == 3 && issues[0]["stale"] == false && issues[0]["synced_at"] != nil)
        #expect(try await dataset("jira_sprints").rows(nil).first?["goal"] == "Ship sign-in")
        #expect(try await dataset("jira_boards").rows(nil).first?["name"] == "Billing board")
        #expect(try await dataset("jira_comments").rows(nil).isEmpty)
        // The cache datasets stay.
        #expect(atlassian.datasets.map(\.name) == ["jira_issues", "jira_boards", "jira_sprints", "jira_comments", "confluence", "confluence_docs", "jira_cache"])
    }

    @Test func featuresFindTheFileInTheExports() throws {
        defer { sandbox.cleanUp() }
        // In memory (tests): nothing to read from another plugin.
        #expect(atlassian.exports["database"] == nil)
        let folder = FileManager.default.temporaryDirectory.appending(path: "atlassian tables \(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let onDisk = AtlassianIntegration(defaults: sandbox.defaults, secrets: sandbox.secrets, session: StubURLProtocol.session())
        let host = try TestHost([onDisk])
        host.databaseFolder = folder
        onDisk.mirror = mirror
        onDisk.openDatabase(host)
        let export = try #require(onDisk.exports["database"])
        #expect(export["name"] == "mirror" && export["schema"] == 1)
        // Built before DashKit 2.8, a feature opens that place; since, it asks the host.
        #expect(IngestDatabase.reading(name: "mirror", models: AtlassianSchema.models, folder: URL(filePath: export["folder"]?.string ?? "")) != nil)
        #expect(host.reading("atlassian", "mirror", models: AtlassianSchema.models, versions: 1...1)?.isReadOnly == true)
    }
}
