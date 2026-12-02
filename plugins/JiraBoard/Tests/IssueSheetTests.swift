import DashKit
import Foundation
import Testing

/// The issue sheet reads what the Atlassian integration fetched into Dash: the issue in full,
/// your account, the comments' reactions, the transitions and the linked pull requests. Jira
/// Board itself makes no request to Jira to show a ticket.
@MainActor
@Suite("Issue sheet")
struct IssueSheetTests {
    /// Atlassian answering every fetcher the sheet uses for KAN-6107.
    static func serve(_ atlassian: FakeAtlassian, reactions: Bool = true) throws {
        let issue = try storedIssueView("KAN-6107")
        atlassian.jira = { fetcher, input in
            switch fetcher {
            case "jira.issue_view": return input["key"] == "KAN-6107" ? issue : nil
            case "jira.myself": return ["account_id": "acc-ada", "display_name": "Ada"]
            case "jira.reactions":
                guard reactions else { return nil }
                return ["comment_ids": input["comment_ids"] ?? [],
                        "reactions": [["comment_id": "10001", "emoji_id": "1f44d", "count": 2, "mine": true]]]
            case "jira.transitions": return ["key": "KAN-6107", "transitions": [["id": "21", "name": "Code Review", "to": ["name": "In Review"]]]]
            case "jira.development": return ["issue_id": "501", "pull_requests": 1, "state": "OPEN", "pulls": []]
            default: return nil
            }
        }
    }

    @Test func theSheetLoadsFromWhatAtlassianStored() async throws {
        let (feature, host, atlassian) = makeFeature(host: "sheet.test")
        defer { withExtendedLifetime(host) {} }
        try Self.serve(atlassian)
        let data = try await feature.sheetData("KAN-6107")
        #expect(data.detail.issue.key == "KAN-6107" && data.detail.comments.map(\.id) == ["10002", "10001"])
        #expect(data.me == "acc-ada")
        #expect(data.reactions == ["10001": [JiraClient.Reaction(emojiID: "1f44d", count: 2, mine: true)]])
        #expect(data.transitions == [JiraClient.Transition(id: "21", name: "Code Review", to: "In Review")])
        #expect(data.pullRequests?.count == 1 && data.pullRequests?.state == "OPEN")
        // Reactions are asked for by the comments' ids, in one order whatever the sheet's.
        #expect(atlassian.fetched("jira.reactions") == [["comment_ids": ["10001", "10002"]]])
        #expect(atlassian.fetched("jira.development") == [["issue_id": "501"]])
        #expect(StubProtocol.requests("sheet.test").isEmpty)

        // The account doesn't change: read from Dash the next time, not fetched again.
        _ = try await feature.sheetData("KAN-6107")
        #expect(atlassian.fetched("jira.myself").count == 1 && atlassian.fetched("jira.issue_view").count == 2)
    }

    @Test func aStoredTicketShowsOfflineAndUnstoredOnesSaySo() async throws {
        let (feature, host, atlassian) = makeFeature(host: "sheet-offline.test")
        defer { withExtendedLifetime(host) {} }
        #expect(await feature.storedIssueDetail("KAN-6107") == nil)
        try Self.serve(atlassian)
        _ = try await feature.sheetData("KAN-6107")
        // Jira unreachable: the stored copy still shows; a fresh load fails and says why.
        atlassian.jira = { _, _ in throw HTTPError(service: "Atlassian", status: 503, message: "Unavailable") }
        let stored = await feature.storedIssueDetail("KAN-6107")
        #expect(stored?.issue.summary == "Export account data" && stored?.storyPoints == "3")
        await #expect(throws: HTTPError.self) { _ = try await feature.sheetData("KAN-6107") }
        #expect(StubProtocol.requests("sheet-offline.test").isEmpty)
    }

    @Test func noReactionsServiceMeansNoPicker() async throws {
        let (feature, host, atlassian) = makeFeature(host: "sheet-reactions.test")
        defer { withExtendedLifetime(host) {} }
        try Self.serve(atlassian, reactions: false)
        let data = try await feature.sheetData("KAN-6107")
        #expect(data.reactions == nil && data.detail.comments.count == 2 && data.transitions.count == 1)
    }

    @Test func anOlderAtlassianIsAskedToUpdate() async throws {
        let (feature, host, atlassian) = makeFeature(host: "sheet-old.test")
        defer { withExtendedLifetime(host) {} }
        try Self.serve(atlassian)
        atlassian.without = ["jira.issue_view", "jira.transitions", "jira.myself", "jira.reactions"]
        await #expect(throws: ToolError("Update the Atlassian plugin (1.9 or later): Jira Board reads Jira through it.")) {
            _ = try await feature.sheetData("KAN-6107")
        }
        await #expect(throws: ToolError("Update the Atlassian plugin (1.9 or later): Jira Board reads Jira through it.")) {
            _ = try await feature.move("KAN-6107", toStatus: "Code Review")
        }
        #expect(await feature.storedIssueDetail("KAN-6107") == nil)
        #expect(StubProtocol.requests("sheet-old.test").isEmpty)
    }
}
