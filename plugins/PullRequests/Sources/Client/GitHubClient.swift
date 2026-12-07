import DashKit
import DashKitUI
import Foundation

/// The review conversation, read over the `github` integration's connection (auth added by the
/// integration). Other reads go through GitHub's fetchers (`PullRequestsStore`); writes are
/// GitHub's actions (`PullRequestsFeature.perform`).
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
}
