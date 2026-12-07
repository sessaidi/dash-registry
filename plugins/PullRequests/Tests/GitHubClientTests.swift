import DashKit
import Foundation
import Testing

/// The one thing Pull Requests still asks GitHub itself: the review conversation (a GraphQL read).
@MainActor
struct GitHubClientTests {
    let host = "gh-\(UUID().uuidString.lowercased()).test"

    var client: GitHubClient {
        GitHubClient(connection: IntegrationConnection(
            baseURL: URL(string: "https://\(host)")!, headers: ["Authorization": "Bearer t0ken", "Accept": "application/vnd.github+json"],
            session: StubProtocol.session()))
    }

    @Test func theConversationIsAQueryWithTheIntegrationsHeaders() async throws {
        StubProtocol.serve(host, routes: ["POST /graphql": .json(#"{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[]},"comments":{"nodes":[]},"reviews":{"nodes":[]}}}}}"#)])
        let conversation = try await client.conversation("acme/api", 7)
        #expect(conversation.threads.isEmpty && conversation.comments.isEmpty)
        let sent = try #require(StubProtocol.requests(host).last)
        #expect(sent.httpMethod == "POST" && sent.bodyJSON?["variables"] == ["owner": "acme", "name": "api", "number": 7])
        #expect(sent.value(forHTTPHeaderField: "Authorization") == "Bearer t0ken" && sent.value(forHTTPHeaderField: "X-GitHub-Api-Version") == "2022-11-28")
    }

    @Test func errorsCarryGitHubsMessage() async throws {
        StubProtocol.serve(host, routes: ["/graphql": .json(#"{"message":"Bad credentials"}"#, status: 401)])
        do {
            _ = try await client.conversation("acme/api", 7)
            Issue.record("expected an error")
        } catch let error as HTTPError {
            #expect(error.status == 401 && error.service == "GitHub" && error.message == "Bad credentials")
        }
    }
}
