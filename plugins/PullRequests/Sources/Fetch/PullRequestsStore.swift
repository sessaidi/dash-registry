import DashKit
import Foundation
import Ingestor

/// Pull Requests reads GitHub through the GitHub integration: GitHub's fetchers call GitHub (with
/// retries, ETags and rate limits, secrets cleaned out) and store the answer in Dash's database,
/// and GitHub's readers return it. Nothing here sends GitHub a read of its own.
extension PullRequestsFeature {
    /// PRs move fast: a stored answer is stale after this long.
    static let freshMinutes = 10
    /// GitHub's pull lists stop at this many (two pages of 100): a list this long may miss open PRs.
    static let githubListLimit = 200

    var fetchers: [DataFetcher] { [branchPullsFetcher] }

    /// Asks GitHub to fetch `github.<what>`, then returns what it stored, without the freshness fields.
    func fromGitHub(_ what: String, _ input: JSONValue) async throws -> JSONValue {
        guard let host else { throw ToolError("Pull Requests isn't started.") }
        guard github != nil else { throw ToolError("The GitHub integration is not installed.") }
        _ = try await host.fetch("github." + what, input)
        let answer = try await githubReader(what, input)
        guard answer["fetched"] != false else { throw ToolError("GitHub stored nothing for github.\(what).") }
        return Ingestor.data(of: answer)
    }

    /// GitHub's reader `github_<what>`: the stored answer with its freshness, or what to fetch.
    func githubReader(_ what: String, _ input: JSONValue) async throws -> JSONValue {
        guard let github else { throw ToolError("The GitHub integration is not installed.") }
        guard let reader = github.tools.first(where: { $0.name == "github_" + what }) else {
            throw ToolError("The GitHub plugin has no github_\(what): update it.")
        }
        return try await reader.run(input)
    }

    nonisolated static func prInput(_ repo: String, _ number: Int) -> JSONValue {
        ["repo": .string(repo), "number": .number(Double(number))]
    }

    /// A PR's diff as GitHub stored it, and its full length when GitHub cut it under the cap.
    func fetchDiff(_ pr: PullRequest) async throws -> (text: String, total: Int?) {
        let answer = try await fromGitHub("pull_diff", Self.prInput(pr.repo, pr.number))
        return (answer["diff"]?.string ?? "", answer["truncated"] == true ? answer["total_characters"]?.int : nil)
    }

    /// The input as Dashii gives it, checked: the repository trimmed and in lower case, the number.
    nonisolated static func checkedInput(_ raw: JSONValue) throws -> (input: JSONValue, repo: String, number: Int) {
        let repo = (raw["repo"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let number = raw["number"]?.int, !repo.isEmpty else { throw ToolError("Give repo and number.") }
        guard Self.isRepo(repo) else { throw ToolError("Give repo as owner/name.") }
        guard number > 0 else { throw ToolError("Give a PR number.") }
        return (prInput(repo, number), repo, number)
    }

    nonisolated static func isRepo(_ text: String) -> Bool {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { part in
            !part.isEmpty && part != "." && part != ".." && part.allSatisfy { $0.isLetter || $0.isNumber || "-_.".contains($0) }
        }
    }

    /// `{stored, unchanged, keys, synced_at, read_with}`.
    nonisolated static func receipt(stored: Int, unchanged: Int, keys: [String], syncedAt: Date, readWith: String) -> JSONValue {
        ["stored": .number(Double(stored)), "unchanged": .number(Double(unchanged)), "keys": .array(keys.map(JSONValue.string)),
         "synced_at": .string(syncedAt.formatted(.iso8601)), "read_with": .string(readWith)]
    }
}
