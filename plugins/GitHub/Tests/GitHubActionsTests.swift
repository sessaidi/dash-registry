import DashKit
import DashKitTesting
import Foundation
import Testing

/// GitHub's actions: what each sends, Undo, and that nobody but the user writes without approval.
/// In the serialized suite: they share `StubURLProtocol`'s table.
extension GitHubIntegrationTests {
    /// What a request sent: URLProtocol hands the body over as a stream.
    func body(_ request: URLRequest) -> JSONValue? {
        if let data = request.httpBody { return try? JSONValue.parse(data) }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return try? JSONValue.parse(data)
    }

    @Test func everyWriteIsAGitHubAction() {
        let ids = make().executors.map(\.id)
        #expect(ids == ["github.pull.merge", "github.pull.create", "github.pull.close", "github.pull.reopen", "github.pull.comment",
                        "github.comment.delete", "github.review.reply", "github.review_comment.delete", "github.review.submit", "github.thread.resolve"])
        #expect(make().executors.allSatisfy { $0.effect == .remoteWrite && $0.integration == "github" })
    }

    @Test func theUsersMergeRunsAtOnce() async throws {
        StubURLProtocol.reset(["/repos/acme/api/pulls/12/merge": .json(#"{"sha":"abc","merged":true}"#)])
        let github = make()
        let dash = try TestHost([github])
        let record = try await dash.perform("github.pull.merge", ["repo": "acme/api", "number": 12, "method": "squash"])
        #expect(record.status == .done && record.summary == "Merge acme/api#12 (squash)" && record.result?["sha"] == "abc")
        let sent = try #require(StubURLProtocol.requests.last)
        #expect(sent.httpMethod == "PUT" && body(sent) == ["merge_method": "squash"])
        await #expect(throws: ToolError.self) { try await dash.perform("github.pull.merge", ["repo": "acme/api", "number": 12, "method": "octopus"]) }
    }

    @Test func dashiiProposesAndTheUserApproves() async throws {
        StubURLProtocol.reset(["/repos/acme/api/issues/12/comments": .json(#"{"id":77,"html_url":"https://github.com/acme/api/pull/12#issuecomment-77"}"#)])
        let github = make()
        let dash = try TestHost([github])
        let proposed = try await dash.propose("github.pull.comment", ["repo": "acme/api", "number": 12, "body": "Rebased on main."], by: .dashii)
        #expect(proposed.status == .awaitingApproval && StubURLProtocol.requests.isEmpty)
        let approved = try #require(await dash.actionQueue.approve(proposed.id))
        #expect(approved.status == .done && approved.result?["id"] == 77)
        #expect(StubURLProtocol.requests.last.flatMap(body) == ["body": "Rebased on main."])
        #expect(approved.undo == ActionUndo(action: "github.comment.delete", input: ["repo": "acme/api", "id": 77]))
    }

    @Test func undoingACommentDeletesIt() async throws {
        StubURLProtocol.reset([
            "/repos/acme/api/issues/12/comments": .json(#"{"id":77}"#),
            "/repos/acme/api/issues/comments/77": .json(#"{"body":"Rebased on main.","issue_url":"https://api.github.com/repos/acme/api/issues/12"}"#),
        ])
        let github = make()
        let dash = try TestHost([github])
        let posted = try await dash.perform("github.pull.comment", ["repo": "acme/api", "number": 12, "body": "Rebased on main."])
        let undone = try await dash.actionQueue.undo(posted.id)
        #expect(undone.action == "github.comment.delete" && undone.status == .done)
        #expect(StubURLProtocol.requests.contains { $0.httpMethod == "DELETE" && $0.url?.path() == "/repos/acme/api/issues/comments/77" })
        // The delete kept what it removed: undoing it posts the comment again on the same pull request.
        #expect(undone.undo == ActionUndo(action: "github.pull.comment", input: ["repo": "acme/api", "number": 12, "body": "Rebased on main."]))
    }

    @Test func resolvingAThreadIsAMutationUndoneByTheReverse() async throws {
        StubURLProtocol.reset(["/graphql": .json(#"{"data":{"node":{"repository":{"nameWithOwner":"Acme/API"},"pullRequest":{"number":12}},"resolveReviewThread":{"thread":{"isResolved":true}}}}"#)])
        let github = make()
        let dash = try TestHost([github])
        let record = try await dash.perform("github.thread.resolve", ["thread_id": "PRRT_1", "repo": "acme/api", "number": 12])
        #expect(record.result?["resolved"] == true && record.summary == "Resolve a thread on acme/api#12")
        let query = StubURLProtocol.requests.last.flatMap(body)?["query"]?.string ?? ""
        #expect(query.contains("resolveReviewThread") && StubURLProtocol.requests.last.flatMap(body)?["variables"] == ["id": "PRRT_1"])
        #expect(record.undo?.input["resolved"] == false)
        // A thread of another pull request: nothing is changed.
        let before = StubURLProtocol.requests.count
        await #expect(throws: ToolError.self) { try await dash.perform("github.thread.resolve", ["thread_id": "PRRT_1", "repo": "acme/api", "number": 13]) }
        #expect(StubURLProtocol.requests.count == before + 1)
    }

    @Test func reviewsAndPullRequestsCheckTheirInput() async throws {
        StubURLProtocol.reset([
            "/repos/acme/api": .json(#"{"default_branch":"trunk"}"#),
            "/repos/acme/api/pulls": .json(#"{"number":31,"html_url":"https://github.com/acme/api/pull/31"}"#),
        ])
        let github = make()
        let dash = try TestHost([github])
        await #expect(throws: ToolError.self) { try await dash.perform("github.review.submit", ["repo": "acme/api", "number": 12, "event": "LGTM"]) }
        // The card says what GitHub will get, however it was asked for.
        let review = try await dash.propose("github.review.submit", ["repo": " acme/api ", "number": 12, "event": "approve", "body": "Ship it\n\nand merge"], by: .dashii)
        #expect(review.summary == "Approve acme/api#12: “Ship it …”" && review.input["event"] == "APPROVE" && review.input["repo"] == "acme/api")
        let opened = try await dash.propose("github.pull.create", ["repo": "acme/api", "head": "feat/a", "base": "release", "title": "A", "draft": false], by: .dashii)
        #expect(opened.summary == "Open a pull request on acme/api from feat/a into release: “A”")
        await #expect(throws: ToolError.self) { try await dash.perform("github.pull.comment", ["repo": "acme/api", "number": 12, "body": "  "]) }
        await #expect(throws: ToolError.self) { try await dash.perform("github.pull.merge", ["repo": "../api", "number": 12]) }
        let created = try await dash.perform("github.pull.create", ["repo": "acme/api", "head": "feat/kan-12", "title": "Renew invoices"])
        #expect(created.result?["number"] == 31 && created.undo == ActionUndo(action: "github.pull.close", input: ["repo": "acme/api", "number": 31]))
        #expect(StubURLProtocol.requests.last.flatMap(body) == ["title": "Renew invoices", "head": "feat/kan-12", "base": "trunk", "body": "", "draft": true])
    }
}
