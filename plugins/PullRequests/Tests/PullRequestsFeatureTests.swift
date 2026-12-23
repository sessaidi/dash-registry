import DashKit
import DashKitUI
import Foundation
import SwiftData
import Testing

/// Identity, sync and the automatic review queue, on a fake host and a stubbed GitHub.
@MainActor
struct PullRequestsFeatureTests {
    // MARK: Identity

    @Test func identityAndContracts() {
        let feature = PullRequestsFeature(defaults: UserDefaults(suiteName: "pr-\(UUID())")!)
        #expect(feature.id == "pull-requests" && feature.name == "Pull Requests")
        #expect(feature.layer == .feature && feature.requires == ["github"])
        #expect(feature.metadata.category == .sourceControl && feature.metadata.author == .dash)
        #expect(feature.metadata.version == "1.21.0" && feature.metadata.minimumDashKit == "2.6.0")
        #expect(feature.databases.flatMap(\.models).map { String(describing: $0) } == ["PullRequest", "PRReview", "PRDiscussion"])
        #expect(feature.widgets.map(\.kind) == ["github.pulls"])
        #expect(feature.tools.map(\.name) == [
            "github_list_prs", "github_get_pr", "github_get_diff", "github_branch_pulls", "github_rerun_review", "pull_request_save_review", "github_create_pr",
        ])
        #expect(feature.tools.filter(\.requiresApproval).map(\.name) == ["github_create_pr"])
    }

    @Test func pluginEntryPoint() {
        #expect(PullRequestsPlugin.makeExtensions().map(\.id) == ["pull-requests"])
    }

    @Test func preferencesKeepTheBuiltInKeys() {
        let suite = "pr-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let fresh = PullRequestsFeature(defaults: defaults)
        #expect(fresh.pollMinutes == 2 && fresh.autoReview && !fresh.reviewDrafts && fresh.reviewInstructions.isEmpty)
        fresh.pollMinutes = 5
        fresh.autoReview = false
        fresh.reviewDrafts = true
        fresh.reviewInstructions = "Flag unchecked errors."
        #expect(defaults.integer(forKey: "pull-requests.poll") == 5)
        #expect(defaults.object(forKey: "pull-requests.autoReview") as? Bool == false)
        #expect(defaults.object(forKey: "pull-requests.reviewDrafts") as? Bool == true)
        #expect(defaults.string(forKey: "pull-requests.reviewInstructions") == "Flag unchecked errors.")
        let reloaded = PullRequestsFeature(defaults: defaults)
        #expect(reloaded.pollMinutes == 5 && !reloaded.autoReview && reloaded.reviewDrafts && reloaded.reviewInstructions == "Flag unchecked errors.")
    }

    @Test func readsTheGitHubIntegrationThroughExports() {
        let harness = Harness(repos: ["acme/api", "acme/web"], login: "octocat")
        #expect(harness.feature.github?.id == "github")
        #expect(harness.feature.repos == ["acme/api", "acme/web"])
        #expect(harness.feature.viewer == "octocat")
        harness.github.isConnected = false
        #expect(throws: ToolError.self) { _ = try harness.feature.client }
    }

    // MARK: Sync

    @Test func syncKeepsWhatGitHubFetchedAndEmitsActivity() async throws {
        let harness = Harness(autoReview: false)
        harness.pullsOnGitHub(Fixtures.pull(1, sha: "a1", author: "me"), Fixtures.pull(2, sha: "b1", requested: ["me"], title: "Add retries"))
        await harness.feature.sync()
        #expect(harness.feature.lastError == nil && harness.feature.lastSync != nil)
        #expect(harness.github.fetched("github.pulls") == [["repo": "acme/api"]])

        let pulls = harness.pulls()
        #expect(pulls.map(\.uid) == ["acme/api#1", "acme/api#2"])
        #expect(pulls[0].isMine && !pulls[0].reviewRequested)
        #expect(!pulls[1].isMine && pulls[1].reviewRequested && pulls[1].title == "Add retries")
        #expect(pulls[1].headRef == "feature-2" && pulls[1].baseRef == "main" && pulls[1].headSHA == "b1" && pulls[1].body == "Fixes the thing.")
        #expect(pulls[1].updatedAt == ISO8601DateFormatter.date("2026-11-10T09:30:00Z"))
        #expect(pulls[1].createdAt == ISO8601DateFormatter.date("2026-11-09T08:00:00Z"))
        let opened = harness.host.activity.events.filter { $0.kind == "pr.opened" }
        #expect(opened.count == 2 && opened.allSatisfy { $0.source == "pull-requests" })
        #expect(opened.first { $0.title.contains("#2") }?.importance == .notable)
        #expect(harness.reviews().isEmpty)
        // GitHub fetched; Pull Requests sent nothing itself.
        #expect(harness.requests.isEmpty)
    }

    @Test func pushesClosuresAndUnwatchedRepos() async throws {
        let harness = Harness(autoReview: false)
        harness.pullsOnGitHub(Fixtures.pull(1, sha: "a1"), Fixtures.pull(2, sha: "b1"))
        await harness.feature.sync()
        harness.host.storage.insert(PullRequest(uid: "old/repo#9", repo: "old/repo", number: 9))
        harness.pullsOnGitHub(Fixtures.pull(1, sha: "a2"))
        await harness.feature.sync()

        #expect(harness.pulls().map(\.uid) == ["acme/api#1"])
        #expect(harness.pulls().first?.headSHA == "a2")
        let kinds = harness.host.activity.events.map(\.kind)
        #expect(kinds.filter { $0 == "pr.updated" }.count == 1 && kinds.filter { $0 == "pr.closed" }.count == 1)
    }

    @Test func aListGitHubCutClosesNothing() async throws {
        let harness = Harness(autoReview: false)
        harness.pullsOnGitHub(Fixtures.pull(1, sha: "a1"), Fixtures.pull(2, sha: "b1"))
        await harness.feature.sync()
        harness.answer("github.pulls", ["items": [Fixtures.pull(1, sha: "a1")], "truncated": true, "total": 300])
        await harness.feature.sync()
        #expect(harness.pulls().map(\.uid) == ["acme/api#1", "acme/api#2"])
        let full = (1...PullRequestsFeature.githubListLimit).map { Fixtures.pull($0 + 10, sha: "s\($0)") }
        harness.answer("github.pulls", .array(full))
        await harness.feature.sync()
        #expect(harness.pulls().count == PullRequestsFeature.githubListLimit + 2)
        #expect(!harness.host.activity.events.contains { $0.kind == "pr.closed" })
    }

    @Test func aFullDescriptionIsntCutBackToTheListsExcerpt() {
        let pr = PullRequest(uid: "acme/api#1", repo: "acme/api", number: 1)
        pr.body = "Fixes the thing. And explains why at length."
        pr.apply(Fixtures.pull(1, sha: "a1"), viewer: "me")
        #expect(pr.body == "Fixes the thing. And explains why at length.")
        pr.apply(Fixtures.pull(1, sha: "a1").merging(["body": "Rewritten."]), viewer: "me")
        #expect(pr.body == "Rewritten.")
    }

    @Test func syncFailureIsReported() async throws {
        let harness = Harness()
        await harness.feature.sync()
        #expect(harness.feature.lastError?.contains("404") == true)
        await #expect(throws: ToolError.self) { try await harness.feature.prepare(host: harness.host) }
    }

    @Test func noGitHubTokenFetchesNothing() async throws {
        let harness = Harness()
        harness.github.isConnected = false
        await harness.feature.sync()
        #expect(harness.github.fetches.isEmpty && harness.feature.lastError == nil)
    }

    @Test func fetchesTheViewerWhenTheIntegrationDoesNotExportIt() async throws {
        let harness = Harness(login: "", autoReview: false)
        harness.answer("github.whoami", ["login": "me", "organizations": []])
        harness.pullsOnGitHub(Fixtures.pull(1, sha: "a1", author: "me"))
        await harness.feature.sync()
        #expect(harness.feature.viewer == "me")
        #expect(harness.pulls().first?.isMine == true)
    }

    // MARK: Reviews

    @Test func newPullsAreReviewedAutomatically() async throws {
        let harness = Harness()
        harness.feature.reviewInstructions = "We use Go."
        harness.dashii.reply = Fixtures.review
        harness.pullsOnGitHub(Fixtures.pull(1, sha: "abc1234567"), Fixtures.pull(2, sha: "d1", draft: true))
        harness.answer("github.pull", number: 1, ["body": "Fixes the thing, and the retry storm behind it."])
        harness.diffOnGitHub("diff --git a/Sources/Fetcher.swift b/Sources/Fetcher.swift\n+retry()\n")
        await harness.feature.sync()
        await harness.feature.reviewsFinished()

        // Drafts are skipped unless reviewDrafts is on.
        let review = try #require(harness.feature.latestReview("acme/api#1"))
        #expect(harness.feature.latestReview("acme/api#2") == nil)
        #expect(review.uid == "acme/api#1@abc1234567" && review.model == DashiiModel.strong.rawValue)
        #expect(review.status == "done" && review.verdict == "request_changes" && review.risk == "high")
        #expect(review.summary == "Adds retries; 4xx responses are retried too.")
        #expect(review.testing == "No test for the give-up path.")
        #expect(review.findings.count == 2 && review.findings[0].line == 58 && review.findings[1].suggestion.isEmpty)
        #expect(harness.github.fetched("github.pull_diff") == [["repo": "acme/api", "number": 1]])

        let call = try #require(harness.dashii.calls.first)
        #expect(harness.dashii.calls.count == 1)
        // The AI tab's defaults for reviews: Opus at high effort.
        #expect(call.effort == "high" && call.model == DashiiModel.strong.rawValue && call.outputSchema == PullRequestsFeature.reviewSchema)
        #expect(call.system.hasSuffix("The user's review instructions:\nWe use Go."))
        #expect(call.prompt.contains("Repository: acme/api\nPR #1: PR 1\nAuthor: octocat\nBranch: feature-1 → main"))
        // The whole description, from the PR GitHub fetched.
        #expect(call.prompt.contains("Description:\nFixes the thing, and the retry storm behind it."))
        #expect(call.prompt.contains("<diff>\ndiff --git a/Sources/Fetcher.swift b/Sources/Fetcher.swift\n+retry()\n\n</diff>"))
        #expect(!call.prompt.contains("NOTE:"))

        let completed = try #require(harness.host.activity.events.first { $0.kind == "review.completed" })
        #expect(completed.importance == .critical && completed.detail == "request changes, high risk, 2 findings")
    }

    @Test func draftsAreReviewedWhenAskedFor() async throws {
        let harness = Harness()
        harness.feature.reviewDrafts = true
        harness.dashii.reply = #"{"verdict":"approve","risk":"low","summary":"Fine.","testing":"","findings":[]}"#
        harness.pullsOnGitHub(Fixtures.pull(2, sha: "d1", draft: true))
        harness.diffOnGitHub("+x\n")
        await harness.feature.sync()
        await harness.feature.reviewsFinished()
        let review = try #require(harness.feature.latestReview("acme/api#2"))
        #expect(review.status == "done" && review.verdict == "approve" && review.findings.isEmpty)
        #expect(harness.host.activity.events.first { $0.kind == "review.completed" }?.importance == .notable)
    }

    @Test func diffsGitHubCutAreMarkedPartial() async throws {
        let harness = Harness()
        harness.dashii.reply = Fixtures.review
        harness.pullsOnGitHub(Fixtures.pull(1, sha: "a1"))
        harness.answer("github.pull_diff", ["truncated": true, "total_characters": 600_010, "diff": .string(String(repeating: "+", count: 190_000))])
        await harness.feature.sync()
        await harness.feature.reviewsFinished()
        let prompt = try #require(harness.dashii.calls.first?.prompt)
        #expect(prompt.contains("NOTE: the diff is 600010 characters; only the first 190000 are included."))
        // Without the PR itself, the list's description is used.
        #expect(prompt.contains("Description:\nFixes the thing."))
    }

    @Test func failedReviewsKeepTheError() async throws {
        let harness = Harness()
        harness.dashii.error = ToolError("Dashii is overloaded")
        harness.pullsOnGitHub(Fixtures.pull(1, sha: "a1"))
        harness.diffOnGitHub("+x\n")
        await harness.feature.sync()
        await harness.feature.reviewsFinished()
        let review = try #require(harness.feature.latestReview("acme/api#1"))
        #expect(review.status == "failed" && review.error == "Dashii is overloaded")
        #expect(harness.host.activity.events.contains { $0.kind == "review.failed" && $0.detail == "Dashii is overloaded" })
    }

    @Test func aDiffGitHubCouldntFetchFailsTheReview() async throws {
        let harness = Harness()
        harness.pullsOnGitHub(Fixtures.pull(1, sha: "a1"))
        await harness.feature.sync()
        await harness.feature.reviewsFinished()
        let review = try #require(harness.feature.latestReview("acme/api#1"))
        #expect(review.status == "failed" && review.error?.contains("404") == true)
        #expect(harness.dashii.calls.isEmpty)
    }

    @Test func malformedReviewOutputFails() async throws {
        let harness = Harness()
        harness.dashii.reply = "Sure! Here is my review."
        harness.pullsOnGitHub(Fixtures.pull(1, sha: "a1"))
        harness.diffOnGitHub("+x\n")
        await harness.feature.sync()
        await harness.feature.reviewsFinished()
        #expect(harness.feature.latestReview("acme/api#1")?.status == "failed")
    }

    @Test func missingFieldsFallBackToDefaults() async throws {
        let harness = Harness()
        harness.dashii.reply = #"{"findings":[{"file":"a.swift"}]}"#
        harness.pullsOnGitHub(Fixtures.pull(1, sha: "a1"))
        harness.diffOnGitHub("+x\n")
        await harness.feature.sync()
        await harness.feature.reviewsFinished()
        let review = try #require(harness.feature.latestReview("acme/api#1"))
        #expect(review.status == "done" && review.verdict == "comment" && review.risk == "medium" && review.findings.isEmpty)
    }

    @Test func rerunReplacesAFinishedReviewOfTheSameCommit() async throws {
        let harness = Harness()
        harness.dashii.reply = Fixtures.review
        harness.pullsOnGitHub(Fixtures.pull(1, sha: "a1"))
        harness.diffOnGitHub("+x\n")
        await harness.feature.sync()
        await harness.feature.reviewsFinished()
        let pr = try #require(harness.feature.pull("acme/api#1"))
        harness.feature.requestReview(pr)
        // A second request while one is queued is a no-op.
        harness.feature.requestReview(pr)
        #expect(harness.reviews().count == 1 && harness.reviews().first?.status == "queued")
        await harness.feature.reviewsFinished()
        #expect(harness.reviews().count == 1 && harness.reviews().first?.status == "done")
        #expect(harness.dashii.calls.count == 2)
    }

    @Test func interruptedReviewsResumeOnStart() async throws {
        let harness = Harness(autoReview: false)
        harness.dashii.reply = Fixtures.review
        harness.pullsOnGitHub(Fixtures.pull(1, sha: "a1"))
        harness.diffOnGitHub("+x\n")
        await harness.feature.sync()
        let interrupted = PRReview(prUID: "acme/api#1", headSHA: "a1", model: "claude-test")
        interrupted.status = "running"
        harness.host.storage.insert(interrupted)
        try harness.host.storage.save()

        // A relaunch: start() puts the running review back in the queue.
        harness.feature.start(host: harness.host)
        defer { harness.feature.stop() }
        #expect(harness.feature.reviewQueue == ["acme/api#1"])
        await harness.feature.reviewsFinished()
        #expect(harness.feature.latestReview("acme/api#1")?.status == "done")
        #expect(harness.dashii.calls.count == 1)
    }

    @Test func reviewsNeverTouchGitHub() async throws {
        let harness = Harness()
        harness.dashii.reply = Fixtures.review
        harness.pullsOnGitHub(Fixtures.pull(1, sha: "abc1234567"))
        harness.diffOnGitHub("+x\n")
        await harness.feature.sync()
        await harness.feature.reviewsFinished()
        #expect(harness.feature.latestReview("acme/api#1")?.status == "done")
        // Only GitHub's fetchers read; nothing was sent.
        #expect(harness.requests.isEmpty)
        #expect(Set(harness.github.fetches.map(\.fetcher)) == ["github.pulls", "github.pull", "github.pull_diff"])
    }
}
