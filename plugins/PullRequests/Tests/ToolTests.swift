import DashKit
import DashKitTesting
import DashKitUI
import Foundation
import SwiftData
import Testing

/// Claude tools and the widget, on a fake host and a fake GitHub plugin.
@MainActor
struct ToolTests {
    /// Three open PRs on acme/api: #1 mine, #2 requests my review (reviewed by Claude), #3 neither.
    func seeded() async throws -> Harness {
        let harness = Harness(autoReview: false)
        harness.dashii.reply = Fixtures.review
        harness.pullsOnGitHub(
            Fixtures.pull(1, sha: "a1", author: "me", updated: "2026-11-10T09:00:00Z"),
            Fixtures.pull(2, sha: "b1", requested: ["me"], updated: "2026-11-10T11:00:00Z"),
            Fixtures.pull(3, sha: "c1", updated: "2026-11-10T10:00:00Z"))
        harness.diffOnGitHub("+x\n")
        await harness.feature.sync()
        harness.feature.requestReview(try #require(harness.feature.pull("acme/api#2")))
        await harness.feature.reviewsFinished()
        return harness
    }

    @Test func listPRsFiltersAndIncludesTheLatestReview() async throws {
        let harness = try await seeded()
        let list = try harness.tool("github_list_prs")
        let all = try #require(try await list.run([:]).array)
        #expect(all.map { $0["number"]?.int } == [2, 3, 1])
        #expect(all[0]["dashii_review"] == ["status": "done", "verdict": "request_changes", "risk": "high"])
        #expect(all[1]["dashii_review"] == .null)
        #expect(all[0]["url"] == "https://github.com/acme/api/pull/2" && all[0]["draft"] == false)
        #expect(all.allSatisfy { $0["synced_at"]?.string != nil })
        #expect(try await list.run(["filter": "mine"]).array?.map { $0["number"]?.int } == [1])
        #expect(try await list.run(["filter": "review_requested"]).array?.map { $0["number"]?.int } == [2])
        #expect(try await list.run(["repo": "acme/web"]).array?.isEmpty == true)
        await #expect(throws: ToolError.self) { _ = try await list.run(["repo": 5]) }
    }

    @Test func getPRReadsWhatGitHubFetchedAndTheDashiiReview() async throws {
        let harness = try await seeded()
        harness.answer("github.pull", number: 2, ["number": 2, "title": "T", "body": "Why.", "author": "octocat", "state": "open", "mergeable": "clean",
                                                  "head": "h", "base": "main"])
        let reader = try harness.tool("github_get_pr")
        // Not fetched yet: GitHub's hint, and Dash's own review all the same.
        let before = try await reader.run(["repo": "Acme/API ", "number": 2])
        #expect(before["fetched"] == false && before["refresh"] == ["fetcher": "github.pull", "input": ["repo": "acme/api", "number": 2]])
        #expect(before["dashii_review"]?["verdict"] == "request_changes")

        _ = try await harness.host.fetch("github.pull", ["repo": "acme/api", "number": 2])
        let result = try await reader.run(["repo": "acme/api", "number": 2])
        #expect(result["title"] == "T" && result["author"] == "octocat" && result["mergeable"] == "clean" && result["head"] == "h")
        #expect(result["dashii_review"]?["verdict"] == "request_changes" && result["dashii_review"]?["findings"]?.array?.count == 2)
        #expect(result["stale"] == false && result["refresh"]?["fetcher"] == "github.pull")
        await #expect(throws: ToolError("Give repo as owner/name.")) { _ = try await reader.run(["repo": "../x", "number": 2]) }
        await #expect(throws: ToolError("Give repo and number.")) { _ = try await reader.run(["repo": "acme/api"]) }
    }

    @Test func getDiffReadsTheDiffGitHubFetched() async throws {
        let harness = Harness(autoReview: false)
        harness.diffOnGitHub("+small\n")
        let tool = try harness.tool("github_get_diff")
        #expect(try await tool.run(["repo": "acme/api", "number": 1])["refresh"] == ["fetcher": "github.pull_diff", "input": ["repo": "acme/api", "number": 1]])
        _ = try await harness.host.fetch("github.pull_diff", ["repo": "acme/api", "number": 1])
        let small = try await tool.run(["repo": "acme/api", "number": 1])
        #expect(small["truncated"] == false && small["diff"] == "+small\n" && small["stale"] == false)
    }

    // MARK: No network for Dashii and agents

    @Test func noToolDashiiGetsCallsGitHub() async throws {
        let harness = try await seeded()
        let values: [String: JSONValue] = ["repo": "acme/api", "number": 2, "branch": "feature-2"]
        // A queued review runs later as the feature's own job (it fetches the diff); only the queueing is the tool's.
        let inputs: [String: JSONValue] = ["github_rerun_review": ["repo": "acme/api", "number": 99]]
        #expect(await NetworkSentinel.requests(running: harness.feature.tools, values: values, inputs: inputs) == [])
        // With data stored, the readers still only read.
        harness.answer("github.pull", ["title": "T"])
        _ = try await harness.host.fetch("github.pull", ["repo": "acme/api", "number": 2])
        _ = try await harness.host.fetch("github.pull_diff", ["repo": "acme/api", "number": 2])
        _ = try await harness.host.fetch("github.branch_pulls", ["repo": "acme/api", "branch": "feature-2"])
        #expect(await NetworkSentinel.requests(running: harness.feature.tools, values: values, inputs: inputs) == [])
        // Opening a PR is the user's: Dashii and agents never get it.
        let remote = harness.feature.tools.filter { !$0.isForDashii }
        #expect(remote.map(\.name) == ["github_create_pr"] && remote.allSatisfy { $0.writesRemotely && $0.requiresApproval })
    }

    @Test func fetchersAndVerbsLineUp() throws {
        let harness = Harness(autoReview: false)
        #expect(harness.feature.fetchers.map(\.name) == ["github.branch_pulls"])
        let readers = harness.feature.tools.filter(\.isForDashii).map(\.name)
        #expect(harness.feature.verbs.allSatisfy { readers.contains($0.tool) })
    }

    @Test func rerunReviewQueuesOnlyWatchedPRs() async throws {
        let harness = try await seeded()
        let tool = try harness.tool("github_rerun_review")
        await #expect(throws: ToolError("That PR is not in the watched list.")) { _ = try await tool.run(["repo": "acme/api", "number": 99]) }
        #expect(try await tool.run(["repo": "acme/api", "number": 3]) == "queued")
        #expect(harness.feature.latestReview("acme/api#3")?.status == "queued")
        await harness.feature.reviewsFinished()
        #expect(harness.feature.latestReview("acme/api#3")?.status == "done")
    }

    @Test func reviewsAreNeverPostedToGitHub() throws {
        let harness = Harness(autoReview: false)
        let names = harness.feature.tools.map(\.name)
        #expect(!names.contains("github_comment") && !names.contains("github_submit_review"))
        #expect(!names.contains { $0.contains("comment") || $0.contains("submit") })
    }

    @Test func aChatReviewIsStoredOnThePRBesideTheAutomaticOne() async throws {
        let harness = try await seeded()
        let before = harness.github.fetches.count
        let saved = try await harness.tool("pull_request_save_review").run([
            "repo": "acme/api", "number": 2, "verdict": "approve", "risk": "low", "summary": "Looks right.",
            "findings": [["file": "a.swift", "line": 3, "severity": "nit", "title": "Name", "detail": "Unclear.", "suggestion": ""]],
        ])
        #expect(saved["posted_to_github"] == false)
        let latest = try #require(harness.feature.latestReview("acme/api#2"))
        #expect(latest.isFromChat && latest.verdict == "approve" && latest.findings.first?.title == "Name")
        // The automatic review of the same commit is kept, and nothing went to GitHub.
        let all = try harness.host.context.fetch(FetchDescriptor<PRReview>(predicate: #Predicate { $0.prUID == "acme/api#2" }))
        #expect(all.count == 2 && all.contains { !$0.isFromChat && $0.verdict == "request_changes" })
        #expect(harness.github.fetches.count == before && harness.requests.isEmpty)
        await #expect(throws: ToolError.self) {
            _ = try await harness.tool("pull_request_save_review").run(["repo": "acme/api", "number": 99, "verdict": "comment", "risk": "low", "summary": "x"])
        }
    }

    @Test func branchPullsAreFetchedIntoTheMirror() async throws {
        let harness = Harness(autoReview: false)
        harness.pullsOnGitHub(["number": 790, "title": "Read the flag once", "url": "https://github.com/acme/api/pull/790", "state": "closed",
                               "merged": true, "draft": false, "updated": "2026-11-10T10:00:00Z"])
        let fetcher = try #require(harness.feature.fetchers.first { $0.name == "github.branch_pulls" })
        let reader = try harness.tool("github_branch_pulls")
        let input: JSONValue = ["repo": "acme/api", "branch": "KAN-3-flags"]
        #expect(try await reader.run(input)["refresh"] == ["fetcher": "github.branch_pulls", "input": input])
        let receipt = try await fetcher.fetch(input)
        // The Agents plugin reads `pulls` from the receipt.
        #expect(receipt["pulls"]?[0]?["merged"] == true && receipt["pulls"]?[0]?["number"] == 790)
        #expect(receipt["stored"] == 1 && receipt["unchanged"] == 0 && receipt["keys"] == ["github.branch_pulls/acme/api/KAN-3-flags"])
        #expect(receipt["read_with"] == #"github_branch_pulls {"branch":"KAN-3-flags","repo":"acme/api"}"#)
        #expect(harness.github.fetched("github.pulls") == [["repo": "acme/api", "state": "all", "head": "KAN-3-flags"]])
        #expect(harness.host.synced.record(kind: "github.branch_pulls", scope: "acme/api", key: "KAN-3-flags") != nil)
        let read = try await reader.run(input)
        #expect(read["items"]?[0]?["number"] == 790 && read["stale"] == false)
        #expect(try await fetcher.fetch(input)["unchanged"] == 1)
        await #expect(throws: ToolError.self) { _ = try await fetcher.fetch(["repo": "api", "branch": "x"]) }
    }

    @Test func createPRDefaultsToTheDefaultBranchAndDraft() async throws {
        let harness = Harness(autoReview: false)
        harness.answer("github.repo", ["name": "acme/api", "default_branch": "develop"])
        let tool = try harness.tool("github_create_pr")
        let created = try await tool.run(["repo": "acme/api", "head": "feature", "title": "T", "body": "B"])
        #expect(created == ["url": "https://github.com/acme/api/pull/12", "number": 12])
        #expect(harness.github.actions.last?.id == "github.pull.create")
        #expect(harness.github.actions.last?.input == ["repo": "acme/api", "head": "feature", "base": "develop", "title": "T", "body": "B", "draft": true])

        _ = try await tool.run(["repo": "acme/api", "head": "feature", "base": "release", "title": "T", "body": "B", "draft": false])
        #expect(harness.github.actions.last?.input["base"] == "release" && harness.github.actions.last?.input["draft"] == false)
        // The default branch is what GitHub fetched; the PR is GitHub's action: Pull Requests sent nothing itself.
        #expect(harness.github.fetched("github.repo").count == 1 && harness.requests.isEmpty)
    }

    @Test func writesAreGitHubsActions() async throws {
        let harness = Harness(autoReview: false)
        let record = try await harness.feature.perform("github.pull.merge", ["repo": "acme/api", "number": 7, "method": "squash"])
        #expect(record.status == .done && record.requester == .user && record.cause == "From Pull Requests")
        #expect(harness.github.actions.map(\.id) == ["github.pull.merge"] && harness.requests.isEmpty)
        await #expect(throws: ToolError("Update the GitHub plugin (1.14 or later): Pull Requests writes to GitHub through its actions.")) {
            try await harness.feature.perform("github.pull.close", ["repo": "acme/api", "number": 7])
        }
    }

    @Test func fetchingNeedsTheGitHubPlugin() async throws {
        let harness = Harness(autoReview: false)
        harness.github.isConnected = false
        await #expect(throws: ToolError("Add a GitHub token first.")) {
            _ = try await harness.host.fetch("github.branch_pulls", ["repo": "acme/api", "branch": "x"])
        }
        // Readers don't need the connection.
        #expect(try await harness.tool("github_get_diff").run(["repo": "acme/api", "number": 1])["fetched"] == false)
        harness.host.extensions.removeAll { $0.id == "github" }
        await #expect(throws: ToolError("The GitHub integration is not installed.")) {
            _ = try await harness.host.fetch("github.branch_pulls", ["repo": "acme/api", "branch": "x"])
        }
    }

    // MARK: Widget

    @Test func widgetKeepsItsKindLimitsAndConfig() throws {
        let widget = WidgetType(PullRequestsWidget.self)
        #expect(widget.kind == "github.pulls" && widget.defaultSize == .large && widget.hasSettings)
        #expect(widget.sizeLimits == GridLimits(minW: 3, minH: 4, maxW: 12, maxH: 24))
        #expect(widget.defaultConfig == ["repo": "", "filter": "all"])
        #expect(widget.preview != nil)
        #expect(throws: ToolError.self) { _ = try widget.normalize(["repo": 1]) }
    }

    @Test func widgetSnapshotRunsTheListTool() async throws {
        let harness = try await seeded()
        let context = WidgetContext(widgetID: UUID(), host: harness.host)
        let mine = await PullRequestsWidget.snapshot(config: .init(repo: "", filter: "mine"), context: context)
        #expect(mine["pull_requests"]?.array?.map { $0["number"]?.int } == [1])
        #expect(mine["explanation"]?.string?.contains("review_requested") == true)
        let scoped = await PullRequestsWidget.snapshot(config: .init(repo: "acme/api", filter: "all"), context: context)
        #expect(scoped["pull_requests"]?.array?.count == 3)
    }

    @Test func dashiiSearchesFiltersAndOpensPRs() throws {
        #expect(PullRequestsWidget.actions.map(\.name) == ["search", "set_filter", "set_repo", "select", "clear_selection", "clear"])
        #expect(PullRequestsWidget.actions.filter { ["set_filter", "set_repo"].contains($0.name) }.allSatisfy { $0.description.contains("Temporary") })
        let pulls = PullRequestSamples.pulls()
        var config = PullRequestsWidget.defaultConfig
        var search = ""
        let found = try PullRequestsWidgetActions.perform("search", ["text": "checkout"], config: &config, search: &search, pulls: pulls)
        #expect(search == "checkout" && found.reply["matches"] == 1)
        #expect(PullRequestsWidgetActions.matches(pulls[0], search: "#482") && !PullRequestsWidgetActions.matches(pulls[1], search: "#482"))
        _ = try PullRequestsWidgetActions.perform("set_filter", ["filter": "mine"], config: &config, search: &search, pulls: pulls)
        #expect(config.filter == "mine")
        #expect(throws: ToolError.self) { try PullRequestsWidgetActions.perform("set_filter", ["filter": "everything"], config: &config, search: &search, pulls: pulls) }
        _ = try PullRequestsWidgetActions.perform("set_repo", ["repo": "acme/web"], config: &config, search: &search, pulls: pulls)
        #expect(config.repo == "acme/web")
        #expect(try PullRequestsWidgetActions.perform("select", ["pr": "acme/orders#479"], config: &config, search: &search, pulls: pulls).select?.number == 479)
        #expect(try PullRequestsWidgetActions.perform("select", ["pr": "1207"], config: &config, search: &search, pulls: pulls).select?.number == 1207)
        #expect(try PullRequestsWidgetActions.perform("select", ["pr": "tax rounding"], config: &config, search: &search, pulls: pulls).select?.number == 479)
        #expect(throws: ToolError.self) { try PullRequestsWidgetActions.perform("select", ["pr": "#9999"], config: &config, search: &search, pulls: pulls) }
        _ = try PullRequestsWidgetActions.perform("clear", [:], config: &config, search: &search, pulls: pulls)
        #expect(search.isEmpty && config == PullRequestsWidget.defaultConfig)
    }

    @Test func previewSamplesAreSelfContained() {
        let pulls = PullRequestSamples.pulls()
        let reviews = PullRequestSamples.reviews()
        #expect(pulls.count == 9 && Set(pulls.map(\.uid)).count == 9)
        #expect(pulls.allSatisfy { $0.headSHA.count == 40 && !$0.title.isEmpty && $0.url.hasPrefix("https://github.com/") })
        #expect(pulls.contains { $0.isDraft } && pulls.contains { $0.isMine } && pulls.contains { $0.reviewRequested })
        // Each review belongs to a sample PR, at its head commit.
        for review in reviews {
            let pr = pulls.first { $0.uid == review.prUID }
            #expect(pr?.headSHA == review.headSHA)
        }
        let done = reviews.first { $0.prUID == "acme/orders#482" }
        #expect(done?.findings.count == 2 && done?.markdown.contains("| major |") == true)
        let mine = pulls.filter { PullRequestsWidget.matches($0, .init(repo: "", filter: "mine")) }
        #expect(mine.map(\.number) == [479, 805])
        _ = PullRequestsWidget.preview(config: PullRequestsWidget.defaultConfig)
    }
}
