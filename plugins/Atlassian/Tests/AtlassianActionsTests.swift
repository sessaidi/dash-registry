@_spi(DashHost) import DashKit
import Foundation
import Testing

/// Jira writes as actions: what each sends, what it reads first for undo, and how the queue
/// holds, retries or refuses them. Stubbed site, no network.
@MainActor
@Suite(.serialized)
struct AtlassianActionsTests {
    nonisolated static let host = "actions-test.atlassian.net"

    /// An integration on its own stubbed site, and a queue over its executors.
    func make(_ answer: @escaping @Sendable (URLRequest) -> StubURLProtocol.Response) -> (Sandbox, AtlassianIntegration, ActionQueue) {
        let sandbox = Sandbox()
        sandbox.configure(site: "https://\(Self.host)")
        StubURLProtocol.serve(Self.host, answer)
        let atlassian = sandbox.integration()
        let queue = ActionQueue(executors: { atlassian.executors }, sleep: { _ in })
        return (sandbox, atlassian, queue)
    }

    nonisolated static func json(_ value: JSONValue, status: Int = 200) -> StubURLProtocol.Response {
        StubURLProtocol.Response(status: status, body: Data(value.jsonString().utf8))
    }

    func sent() -> [(method: String, path: String, body: JSONValue?)] {
        StubURLProtocol.requests(Self.host).map { entry in
            (entry.request.httpMethod ?? "GET", entry.request.url?.path() ?? "", entry.body.flatMap { try? JSONValue.parse($0) })
        }
    }

    @Test func theCatalogCoversJiraBoardsWrites() {
        let (sandbox, atlassian, _) = make { _ in StubURLProtocol.Response() }
        defer { sandbox.cleanUp() }
        #expect(atlassian.executors.map(\.id) == [
            "atlassian.issue.transition", "atlassian.issue.assign", "atlassian.issue.comment.add", "atlassian.issue.comment.edit",
            "atlassian.issue.comment.delete", "atlassian.issue.comment.react", "atlassian.issue.comment.unreact", "atlassian.issue.priority.set",
            "atlassian.issue.label.add", "atlassian.issue.label.remove", "atlassian.issue.field.update", "atlassian.issue.link.add",
            "atlassian.issue.link.remove", "atlassian.issue.watch", "atlassian.issue.unwatch", "atlassian.issue.sprint.move",
            "atlassian.worklog.add", "atlassian.worklog.delete",
        ])
        #expect(atlassian.executors.allSatisfy { $0.effect == .remoteWrite && $0.integration == "atlassian" })
    }

    @Test func aTransitionMovesByStatusNameAndCanBeUndone() async throws {
        let (sandbox, _, queue) = make { request in
            switch (request.httpMethod ?? "GET", request.url?.path() ?? "") {
            case ("GET", "/rest/api/3/issue/KAN-123"):
                return Self.json(["fields": ["status": ["name": "In Progress"]]])
            case ("GET", "/rest/api/3/issue/KAN-123/transitions"):
                return Self.json(["transitions": [["id": "21", "name": "Start", "to": ["name": "In Progress"]],
                                                  ["id": "31", "name": "Ship it", "to": ["name": "Done"]]]])
            default:
                return StubURLProtocol.Response(status: 204)
            }
        }
        defer { sandbox.cleanUp() }
        let record = try await queue.submit(ActionRequest(action: "atlassian.issue.transition", input: ["key": "KAN-123", "status": "done"], requester: .user))
        #expect(record.status == .done && record.summary == "Move KAN-123 to done" && record.target == "KAN-123")
        #expect(record.result?["via"] == "Ship it")
        let post = try #require(sent().first { $0.method == "POST" })
        #expect(post.path == "/rest/api/3/issue/KAN-123/transitions" && post.body == ["transition": ["id": "31"]])
        #expect(record.undo == ActionUndo(action: "atlassian.issue.transition", input: ["key": "KAN-123", "status": "In Progress"]))

        let nowhere = try await queue.submit(ActionRequest(action: "atlassian.issue.transition", input: ["key": "KAN-123", "status": "Archived"], requester: .user))
        #expect(nowhere.status == .failed && nowhere.error?.contains("It can move to: In Progress, Done") == true)
    }

    @Test func aCommentIsPostedAsADocumentAndUndoneByDeletingIt() async throws {
        let (sandbox, _, queue) = make { request in
            request.httpMethod == "POST" ? Self.json(["id": "10001"], status: 201) : StubURLProtocol.Response(status: 204)
        }
        defer { sandbox.cleanUp() }
        let record = try await queue.submit(ActionRequest(action: "atlassian.issue.comment.add", input: ["key": "KAN-123", "text": "Ready.\n\nPR #88 is up."], requester: .user))
        #expect(record.status == .done && record.result?["id"] == "10001")
        #expect(sent().first?.body?["body"]?["content"]?.array?.count == 2)
        #expect(record.undo == ActionUndo(action: "atlassian.issue.comment.delete", input: ["key": "KAN-123", "id": "10001"]))
        _ = try await queue.undo(record.id)
        #expect(sent().last.map { $0.method == "DELETE" && $0.path == "/rest/api/3/issue/KAN-123/comment/10001" } == true)
    }

    @Test func proposedWritesSendNothingUntilApproved() async throws {
        let (sandbox, _, queue) = make { _ in Self.json(["id": "10002"], status: 201) }
        defer { sandbox.cleanUp() }
        let proposed = try await queue.submit(ActionRequest(action: "atlassian.issue.comment.add", input: ["key": "KAN-123", "text": "Hi"],
                                                            requester: .agent("dev"), cause: "Agent run on KAN-123"))
        #expect(proposed.status == .awaitingApproval && sent().isEmpty)
        #expect(proposed.summary == "Comment on KAN-123: “Hi”")
        #expect(await queue.approve(proposed.id)?.status == .done && sent().count == 1)
    }

    @Test func aCommentThatMayHaveLandedIsNotPostedTwice() async throws {
        let (sandbox, _, queue) = make { _ in StubURLProtocol.Response(status: 504) }
        defer { sandbox.cleanUp() }
        let record = try await queue.submit(ActionRequest(action: "atlassian.issue.comment.add", input: ["key": "KAN-123", "text": "Hi"], requester: .user))
        #expect(record.status == .failed && record.attempts == 1 && sent().count == 1)
        #expect(record.error?.contains("may have gone through") == true)
        // A label is safe to set again: it's tried three times.
        let label = try await queue.submit(ActionRequest(action: "atlassian.issue.label.add", input: ["key": "KAN-123", "label": "security"], requester: .user))
        #expect(label.status == .failed && label.attempts == 3)
    }

    nonisolated static let harmful: [(String, JSONValue)] = [
        ("atlassian.issue.comment.delete", ["key": "KAN-9?x=", "id": "1"]),
        ("atlassian.issue.comment.delete", ["key": "KAN-9", "id": "../../KAN-9"]), ("atlassian.issue.comment.delete", ["key": "KAN-9", "id": ""]),
        ("atlassian.worklog.delete", ["key": "KAN-9", "id": "1?x="]), ("atlassian.issue.watch", ["key": "KAN-9/../KAN-1"]),
        ("atlassian.issue.link.add", ["key": "KAN-9", "other": "KAN", "type": "Blocks"]),
        ("atlassian.issue.comment.unreact", ["comment_id": "1", "emoji": "../x"]),
        ("atlassian.issue.comment.add", ["key": "KAN-9", "text": "Looks good", "document": ["type": "doc", "version": 1, "content": []]]),
    ]

    @Test(arguments: harmful)
    func anInputThatChangesTheRequestIsNeverQueued(_ action: String, _ input: JSONValue) async throws {
        let (sandbox, atlassian, queue) = make { _ in StubURLProtocol.Response(status: 204) }
        defer { sandbox.cleanUp() }
        await #expect(throws: ToolError.self) { try await queue.submit(ActionRequest(action: action, input: input, requester: .dashii)) }
        #expect(queue.records.isEmpty)
        // One queued by an older Dash is refused when it runs.
        if action.hasSuffix("delete") {
            let executor = try #require(atlassian.executors.first { $0.id == action })
            _ = try? await executor.run(input)
            #expect(sent().isEmpty, "\(sent().map(\.path))")
        }
    }

    @Test func cardsSayWhatWillBeSent() async throws {
        let (sandbox, _, queue) = make { _ in StubURLProtocol.Response(status: 204) }
        defer { sandbox.cleanUp() }
        func card(_ action: String, _ input: JSONValue) async throws -> String {
            try await queue.submit(ActionRequest(action: action, input: input, requester: .dashii)).summary
        }
        #expect(try await card("atlassian.issue.assign", ["key": "kan-9", "account_id": "acc-1", "name": "Sam"])
            == "Assign KAN-9 to account acc-1 (called “Sam” in the request)")
        #expect(try await card("atlassian.issue.assign", ["key": "KAN-9", "account_id": "acc-1", "name": "Sam", "name_checked": true])
            == "Assign KAN-9 to account acc-1 (called “Sam” in the request)")
        #expect(try await card("atlassian.issue.sprint.move", ["key": "KAN-9", "sprint": 42]) == "Move KAN-9 to sprint 42")
        let document = AtlassianFormats.document("From the document")
        #expect(try await card("atlassian.issue.comment.edit", ["key": "KAN-9", "id": "1", "document": document]) == "Edit a comment on KAN-9: “From the document”")
        let known = try AtlassianIntegration.settled(["key": "KAN-9", "account_id": "acc-1", "name": "Sam"], sprint: { _ in nil }, person: { _ in "Alex" })
        // One name Dash knows doesn't vouch for the other.
        let mixed = try AtlassianIntegration.settled(["key": "KAN-9", "account_id": "acc-1", "name": "Sam", "sprint": 12], sprint: { _ in "Sprint 12" }, person: { _ in nil })
        #expect(AtlassianIntegration.label(mixed, name: "name", id: "account acc-1").hasPrefix("account acc-1"))
        #expect(known["name"] == "Alex" && AtlassianIntegration.label(known, name: "name", id: "x") == "Alex")
    }

    @Test func aReactionStaysOnTheIssueItsCardNamed() async throws {
        let (sandbox, _, queue) = make { request in
            StubURLProtocol.Response(status: request.url?.path() == "/rest/api/3/issue/KAN-9/comment/7" || request.httpMethod == "POST" ? 200 : 404)
        }
        defer { sandbox.cleanUp() }
        func react(_ comment: String) async throws -> ActionRecord {
            try await queue.submit(ActionRequest(action: "atlassian.issue.comment.react", input: ["key": "KAN-9", "comment_id": .string(comment), "emoji": "1f44d"], requester: .user))
        }
        #expect(try await react("8").status == .failed && !sent().contains { $0.method == "POST" })
        #expect(try await react("7").status == .done && sent().contains { $0.method == "POST" })
    }

    @Test func inputsAreCheckedAndShaped() async throws {
        let (sandbox, _, queue) = make { request in
            request.url?.path() == "/rest/api/3/issue/KAN-123/worklog" ? Self.json(["id": "777"], status: 201) : StubURLProtocol.Response(status: 204)
        }
        defer { sandbox.cleanUp() }
        let spaced = try await queue.submit(ActionRequest(action: "atlassian.issue.label.add", input: ["key": "KAN-123", "label": "needs design"], requester: .user))
        #expect(spaced.status == .failed && sent().isEmpty)

        let backlog = try await queue.submit(ActionRequest(action: "atlassian.issue.sprint.move", input: ["key": "KAN-123"], requester: .user))
        #expect(backlog.summary == "Move KAN-123 to the backlog")
        #expect(sent().contains { $0.method == "POST" && $0.path == "/rest/agile/1.0/backlog/issue" && $0.body == ["issues": ["KAN-123"]] })

        let logged = try await queue.submit(ActionRequest(action: "atlassian.worklog.add", input: ["key": "KAN-123", "time_spent": "1h 30m", "started": "2026-12-02T09:30:00Z"], requester: .user))
        #expect(logged.undo == ActionUndo(action: "atlassian.worklog.delete", input: ["key": "KAN-123", "id": "777"]))
        let body = try #require(sent().first { $0.path.hasSuffix("/worklog") }?.body)
        #expect(body["timeSpent"] == "1h 30m")
        #expect(body["started"]?.string?.range(of: #"^2026-12-02T\d{2}:30:00\.000[+-]\d{4}$"#, options: .regularExpression) != nil)

        let fields = try await queue.submit(ActionRequest(action: "atlassian.issue.field.update", input: ["key": "KAN-123", "summary": "Rotate the staging credentials", "fields": ["customfield_10016": 5]], requester: .user))
        #expect(fields.summary == "Update summary, customfield_10016 on KAN-123")
        #expect(sent().last?.body?["fields"]?["customfield_10016"] == 5)
    }
}
