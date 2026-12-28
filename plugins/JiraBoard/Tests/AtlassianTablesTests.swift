import DashKit
import Foundation
import Ingestor
import SwiftData
import Testing

/// Jira Board reads what a ticket says from Atlassian's tables (Atlassian 1.10), and keeps only
/// which tickets it shows; without them it shows its own copy.
@MainActor
@Suite(.serialized)
struct AtlassianTablesTests {
    /// Atlassian's database, declared and written as Atlassian would, in a folder of its own.
    func shareTables(of atlassian: FakeAtlassian, on host: FakeHost, version: Int = AtlassianSchema.version,
                     _ rows: [(key: String, summary: String, points: Double?, sprint: Int)]) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "atlassian tables \(UUID().uuidString)")
        host.databases.databaseFolder = folder
        atlassian.databases = [.mirror(version: version, models: AtlassianSchema.models, shared: true)]
        let database = try host.database("mirror", of: atlassian)
        for row in rows {
            let issue = AtlassianIssue()
            issue.rowKey = "#" + row.key
            issue.key = row.key
            issue.summary = row.summary
            issue.status = "In Review"
            issue.statusID = "10002"
            issue.statusCategory = "indeterminate"
            issue.assignee = "Ada"
            issue.points = row.points
            issue.sprintID = row.sprint
            issue.parentKey = "WEB-400"
            issue.inStatusSince = Date(timeIntervalSince1970: 1_800_000_000)
            issue.url = "https://acme.atlassian.net/browse/\(row.key)"
            database.context.insert(issue)
        }
        try database.context.save()
        return folder
    }

    @Test func ticketsComeFromAtlassiansTables() async throws {
        let (feature, host, atlassian) = makeFeature(host: "tables.test", boardID: "7", followJQL: "assignee = currentUser()")
        defer { withExtendedLifetime(host) {} }
        JiraBoardFeatureTests.serve(atlassian, board: [issueItem("WEB-1", summary: "Old summary"), issueItem("WEB-2")], followed: [issueItem("WEB-1", summary: "Old summary")])
        await feature.sync()
        let issues = try host.storage.fetch(FetchDescriptor<JiraIssue>(sortBy: [SortDescriptor(\.key)]))

        // Before Atlassian publishes its tables: Jira Board's own copy.
        #expect(feature.atlassianDatabase == nil)
        #expect(feature.tickets(issues).map(\.summary) == ["Old summary", "Summary"])

        let folder = try shareTables(of: atlassian, on: host, [("WEB-1", "Migrate order history", 5, 42)])
        defer { try? FileManager.default.removeItem(at: folder) }

        let tickets = feature.tickets(issues)
        let first = try #require(tickets.first)
        #expect(first.summary == "Migrate order history" && first.statusName == "In Review" && first.assignee == "Ada")
        #expect(first.points == 5 && first.sprintID == 42 && first.parentKey == "WEB-400" && first.inStatusSince == Date(timeIntervalSince1970: 1_800_000_000))
        // Jira Board still says which tickets show; a ticket Atlassian has no row for keeps its own copy.
        #expect(first.followed && first.onBoard && first.boardIDs == [7])
        #expect(tickets[1].summary == "Summary" && tickets[1].points == nil)

        let row = try #require(feature.queryRows(issues).first)
        #expect(row["summary"] == "Migrate order history" && row["points"] == 5 && row["sprint_id"] == 42 && row["parent"] == "WEB-400")
        let listed = try await #require(feature.tools.first { $0.name == "jira_list_issues" }).run(["scope": "followed"])
        #expect(listed.array?.first?["summary"] == "Migrate order history" && listed.array?.first?["points"] == 5)
    }

    /// The board reads only what it shows: every ticket read is tracked by SwiftUI at each redraw.
    @Test func theBoardReadsOnlyFollowedTickets() async throws {
        let (feature, host, atlassian) = makeFeature(host: "followed.test", boardID: "7", followJQL: "assignee = currentUser()")
        defer { withExtendedLifetime(host) {} }
        let older = issueItem("WEB-1", updated: "2026-03-01T10:00:00.000+0000"), newer = issueItem("WEB-3", updated: "2026-03-05T10:00:00.000+0000")
        JiraBoardFeatureTests.serve(atlassian, board: [older, issueItem("WEB-2"), newer], followed: [older, newer])
        await feature.sync()
        #expect(try host.storage.fetchCount(FetchDescriptor<JiraIssue>()) == 3)
        #expect(try host.storage.fetch(JiraIssue.followedFirstUpdated).map(\.key) == ["WEB-3", "WEB-1"])
    }

    @Test func anotherSchemaVersionIsNotRead() throws {
        for (version, isRead) in [(AtlassianSchema.version + 1, false), (AtlassianSchema.version, true)] {
            let (feature, host, atlassian) = makeFeature(host: "schema.test")
            defer { withExtendedLifetime(host) {} }
            let folder = try shareTables(of: atlassian, on: host, version: version, [("WEB-1", "From Atlassian", nil, 0)])
            defer { try? FileManager.default.removeItem(at: folder) }
            #expect((feature.atlassianDatabase != nil) == isRead)
            #expect(feature.storedIssues(["WEB-1", "WEB-9"]).keys.sorted() == (isRead ? ["WEB-1"] : []))
        }
    }
}
