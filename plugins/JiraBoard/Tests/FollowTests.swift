import DashKit
import Foundation
import SwiftData
import Testing

/// Several boards, tickets followed by key, and the old single-board setting.
@MainActor
struct FollowTests {
    /// Boards 7 and 8; the JQL search answers by what it asks for.
    static func serve(_ atlassian: FakeAtlassian) {
        atlassian.serve(boards: [7: ([("Doing", ["3"])], [issueItem("WEB-1"), issueItem("WEB-2")]),
                                 8: ([("Ops", ["3"])], [issueItem("OPS-1"), issueItem("WEB-2")])],
                        boardList: [["id": 7, "name": "Web", "type": "scrum", "project": "WEB"], ["id": 8, "name": "Ops", "type": "kanban", "project": nil]]) { jql in
            if jql.contains("GONE-1") && jql.hasPrefix("key in") || jql == "key = GONE-1" {
                // A missing key fails the whole query.
                throw HTTPError(service: "Atlassian", status: 400, message: "An issue with key 'GONE-1' does not exist")
            }
            return jql.hasPrefix("key") ? [issueItem("KAN-9")] : []
        }
    }

    @Test func oldSingleBoardSettingBecomesTheFirstBoard() {
        let (feature, _, _) = makeFeature(host: "old.test", boardID: "7")
        #expect(feature.boards.map(\.id) == [7] && feature.boardID == "7")
    }

    @Test func followsSeveralBoardsAndTicketsByKey() async throws {
        let (feature, host, atlassian) = makeFeature(host: "follow.test", boardID: "7")
        Self.serve(atlassian)
        let found = try await feature.findBoards()
        #expect(found.map(\.name) == ["Web", "Ops"] && found[0].project == "WEB")
        await feature.follow(board: found[1])
        await feature.follow("kan-9")
        await feature.follow("GONE-1")
        #expect(feature.lastError == nil)
        #expect(feature.boards.map(\.id) == [7, 8] && feature.columns(board: 8).map(\.name) == ["Ops"])
        #expect(feature.followedKeys == ["KAN-9", "GONE-1"])

        let issues = Dictionary(uniqueKeysWithValues: try host.context.fetch(FetchDescriptor<JiraIssue>()).map { ($0.key, $0) })
        #expect(issues.keys.sorted() == ["KAN-9", "OPS-1", "WEB-1", "WEB-2"])
        #expect(issues["WEB-2"]?.boardIDs == [7, 8] && issues["OPS-1"]?.boardIDs == [8])
        #expect(issues["KAN-9"]?.pinned == true && issues["KAN-9"]?.followed == true && issues["KAN-9"]?.onBoard == false)

        // The widget shows only followed tickets, even in a board's columns.
        let tickets = try host.context.fetch(FetchDescriptor<JiraIssue>()).map { JiraTicket($0) }
        let ops = JiraTicket.visible(tickets, config: .init(mode: "board", hideDone: false, board: 8))
        #expect(ops.map(\.key) == ["KAN-9"])

        await feature.unfollow("KAN-9")
        #expect(try host.context.fetch(FetchDescriptor<JiraIssue>()).contains { $0.key == "KAN-9" } == false)
    }
}
