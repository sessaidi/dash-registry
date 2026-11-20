import DashKit
import Foundation
import Testing

/// What the user sends GitHub over the integration's connection, against stubbed responses.
@MainActor
struct GitHubClientTests {
    let host = "gh-\(UUID().uuidString.lowercased()).test"

    var client: GitHubClient {
        GitHubClient(connection: IntegrationConnection(
            baseURL: URL(string: "https://\(host)")!, headers: ["Authorization": "Bearer t0ken", "Accept": "application/vnd.github+json"],
            session: StubProtocol.session()))
    }

    @Test func writesSendTheRightMethodsBodiesAndHeaders() async throws {
        StubProtocol.serve(host, routes: [
            "PUT /repos/acme/api/pulls/7/merge": .json(#"{"merged":true}"#),
            "POST /repos/acme/api/pulls": .json(#"{"number":8,"html_url":"https://github.com/acme/api/pull/8"}"#, status: 201),
        ])
        try await client.merge("acme/api", 7, method: "squash")
        let created = try await client.createPull("acme/api", title: "T", head: "h", base: "main", body: "B", draft: true)
        #expect(created["number"]?.int == 8)

        let sent = StubProtocol.requests(host)
        #expect(sent.map { $0.httpMethod ?? "" } == ["PUT", "POST"])
        #expect(sent[0].url?.absoluteString == "https://\(host)/repos/acme/api/pulls/7/merge")
        #expect(sent[0].bodyJSON == ["merge_method": "squash"])
        #expect(sent[1].bodyJSON == ["title": "T", "head": "h", "base": "main", "body": "B", "draft": true])
        #expect(sent.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer t0ken" })
        #expect(sent.allSatisfy { $0.value(forHTTPHeaderField: "X-GitHub-Api-Version") == "2022-11-28" })
    }

    @Test func errorsCarryGitHubsMessage() async throws {
        StubProtocol.serve(host, routes: ["/repos/acme/api/pulls/7/merge": .json(#"{"message":"Bad credentials"}"#, status: 401)])
        do {
            try await client.merge("acme/api", 7, method: "squash")
            Issue.record("expected an error")
        } catch let error as HTTPError {
            #expect(error.status == 401 && error.service == "GitHub" && error.message == "Bad credentials")
        }
    }
}
