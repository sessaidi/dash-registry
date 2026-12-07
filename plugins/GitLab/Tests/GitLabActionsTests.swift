import DashKit
import DashKitTesting
import Foundation
import Testing

/// GitLab's actions: what each sends, Undo, and that nobody but the user writes without approval.
/// In the serialized suite: they share `StubURLProtocol`'s table.
extension GitLabIntegrationTests {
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

    static let mr = "/api/v4/projects/acme%2Fapi/merge_requests/9"

    @Test func everyWriteIsAGitLabAction() {
        #expect(make().executors.map(\.id) == ["gitlab.mr.merge", "gitlab.mr.approve", "gitlab.mr.unapprove", "gitlab.mr.close", "gitlab.mr.reopen",
                                              "gitlab.mr.comment", "gitlab.note.delete", "gitlab.discussion.resolve"])
        #expect(make().executors.allSatisfy { $0.effect == .remoteWrite && $0.integration == "gitlab" })
    }

    @Test func theUsersMergeRunsAtOnce() async throws {
        StubURLProtocol.reset([Self.mr + "/merge": .json(#"{"state":"merged","merge_commit_sha":"abc"}"#)])
        let gitlab = make()
        let dash = try TestHost([gitlab])
        let record = try await dash.perform("gitlab.mr.merge", ["project": "acme/api", "iid": 9, "squash": true])
        #expect(record.status == .done && record.summary == "Merge acme/api!9 (squash)" && record.result?["sha"] == "abc")
        let sent = try #require(StubURLProtocol.requests.last)
        #expect(sent.httpMethod == "PUT" && body(sent) == ["squash": true] && sent.value(forHTTPHeaderField: "PRIVATE-TOKEN") == "glpat-t0ken")
        await #expect(throws: ToolError.self) { try await dash.perform("gitlab.mr.merge", ["project": "api", "iid": 9]) }
    }

    @Test func anAgentProposesACommentAndTheUserApproves() async throws {
        StubURLProtocol.reset([
            Self.mr + "/notes": .json(#"{"id":41}"#),
            Self.mr + "/notes/41": .json(#"{"id":41,"body":"Pipeline is green."}"#),
        ])
        let gitlab = make()
        let dash = try TestHost([gitlab])
        let proposed = try await dash.propose("gitlab.mr.comment", ["project": "acme/api", "iid": 9, "body": "Pipeline is green."], by: .agent("dev"))
        #expect(proposed.status == .awaitingApproval && StubURLProtocol.requests.isEmpty)
        let approved = try #require(await dash.actionQueue.approve(proposed.id))
        #expect(approved.status == .done && StubURLProtocol.requests.last.flatMap(body) == ["body": "Pipeline is green."])

        let undone = try await dash.actionQueue.undo(approved.id)
        #expect(undone.action == "gitlab.note.delete" && undone.status == .done)
        #expect(StubURLProtocol.requests.contains { $0.httpMethod == "DELETE" && $0.url?.path() == Self.mr + "/notes/41" })
        #expect(undone.undo == ActionUndo(action: "gitlab.mr.comment", input: ["project": "acme/api", "iid": 9, "body": "Pipeline is green."]))
    }

    @Test func approvalsStateAndDiscussionsUndoEachOther() async throws {
        StubURLProtocol.reset([
            Self.mr + "/approve": .json("{}"),
            Self.mr: .json(#"{"state":"closed"}"#),
            Self.mr + "/discussions/abc123": .json("{}"),
        ])
        let gitlab = make()
        let dash = try TestHost([gitlab])
        let input: JSONValue = ["project": "acme/api", "iid": 9]
        #expect(try await dash.perform("gitlab.mr.approve", input).undo == ActionUndo(action: "gitlab.mr.unapprove", input: input))
        let closed = try await dash.perform("gitlab.mr.close", input)
        #expect(closed.summary == "Close acme/api!9" && closed.undo?.action == "gitlab.mr.reopen")
        #expect(StubURLProtocol.requests.last.flatMap(body) == ["state_event": "close"])
        let resolved = try await dash.perform("gitlab.discussion.resolve", input.merging(["discussion_id": "abc123"]))
        #expect(StubURLProtocol.requests.last?.url?.query() == "resolved=true" && resolved.undo?.input["resolved"] == false)
        await #expect(throws: ToolError.self) { try await dash.perform("gitlab.discussion.resolve", input.merging(["discussion_id": "../x"])) }
    }
}
