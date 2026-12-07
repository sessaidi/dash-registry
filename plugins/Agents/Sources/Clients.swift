import DashKit
import Foundation

/// Links to Jira tickets on the `atlassian` integration's site (tickets themselves are read from
/// what Dash stored, `jira_issue`).
struct JiraClient: Sendable {
    let connection: IntegrationConnection
    var site: URL { connection.baseURL }

    func browseURL(_ key: String) -> URL { site.appending(path: "browse/\(key)") }
}
