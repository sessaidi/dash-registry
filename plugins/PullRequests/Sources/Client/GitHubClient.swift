import DashKit
import DashKitUI
import Foundation

/// What the user sends GitHub, over the `github` integration's connection (auth added by the
/// integration). Reads go through GitHub's fetchers instead (`PullRequestsStore`).
struct GitHubClient: Sendable {
    let connection: IntegrationConnection

    init(connection: IntegrationConnection) {
        self.connection = connection
    }

    private func request(_ path: String, method: String, body: JSONValue? = nil) throws -> URLRequest {
        let headers = ["Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"]
        guard let url = connection.url(path) else { throw ToolError("Bad GitHub path \(path)") }
        return try HTTP.request(url, method: method, body: body, headers: headers)
    }

    func send(_ path: String, method: String, body: JSONValue? = nil) async throws -> JSONValue {
        let (data, _) = try await connection.send(try request(path, method: method, body: body), service: "GitHub")
        return data.isEmpty ? .null : try JSONValue.parse(data)
    }

    func merge(_ repo: String, _ number: Int, method: String) async throws {
        _ = try await send("/repos/\(repo)/pulls/\(number)/merge", method: "PUT", body: ["merge_method": .string(method)])
    }

    func createPull(_ repo: String, title: String, head: String, base: String, body: String, draft: Bool) async throws -> JSONValue {
        try await send("/repos/\(repo)/pulls", method: "POST", body: [
            "title": .string(title), "head": .string(head), "base": .string(base), "body": .string(body), "draft": .bool(draft),
        ])
    }
}
