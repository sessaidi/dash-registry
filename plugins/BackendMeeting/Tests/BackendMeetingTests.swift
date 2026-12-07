import DashKit
import DashKitTesting
import Foundation
import SwiftUI
import Testing

@MainActor
struct BackendMeetingTests {
    private func make(jira: Bool = true) throws -> (BackendMeetingFeature, TestHost, FakeSource, FakeSource, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "backend-meeting-\(UUID().uuidString)")
        let feature = BackendMeetingFeature(defaults: UserDefaults(suiteName: "backend-meeting-\(UUID().uuidString)")!)
        feature.outputFolder = folder.path
        let github = FakeSource(id: "github", exports: ["login": "me"],
                                readers: ["github.search": "github_search", "github.api": "github_api_read", "github.whoami": "github_whoami"])
        let atlassian = FakeSource(id: "atlassian", readers: ["jira.search": "jira_jql_search"])
        var items: [any DashExtension] = [github, feature]
        if jira { items.insert(atlassian, at: 0) }
        let host = try TestHost(items)
        host.start(items)
        return (feature, host, github, atlassian, folder)
    }

    /// GitHub's stored search items (`github.search`, kind issues), as its reader returns them.
    nonisolated private static let found: JSONValue = ["count": 4, "items": [
        ["number": 12, "title": "KAN-12 renew subscriptions", "state": "closed", "pr": true, "repo": "acme/api", "url": "https://github.com/acme/api/pull/12",
         "updated": "2026-11-10T10:00:00Z", "merged": "2026-11-10T10:00:00Z", "draft": false],
        ["number": 13, "title": "KAN-13 observability", "state": "open", "pr": true, "repo": "acme/api", "url": "https://github.com/acme/api/pull/13",
         "updated": "2026-11-11T10:00:00Z", "draft": false],
        ["number": 14, "title": "abandoned", "state": "closed", "pr": true, "repo": "acme/api", "url": "https://github.com/acme/api/pull/14",
         "updated": "2026-11-09T10:00:00Z", "draft": false],
        ["number": 15, "title": "an issue, not a PR", "state": "open", "pr": false, "repo": "acme/api", "url": "https://github.com/acme/api/issues/15",
         "updated": "2026-11-09T10:00:00Z"],
    ]]

    private func serveGitHub(_ github: FakeSource) {
        github.answers["github.api"] = { _ in [["login": "acme"]] }
        github.answers["github.search"] = { _ in Self.found }
    }

    private func serveJira(_ atlassian: FakeSource) {
        atlassian.answers["jira.search"] = { _ in
            [["key": "KAN-12", "summary": "Renewals", "status": "Done", "status_category": "done", "type": "Story", "in_status_since": "2026-11-10T09:00:00Z"]]
        }
    }

    @Test func rangeStartsAtTheLastReportOrTheCycle() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = ISO8601DateFormatter().date(from: "2026-11-15T12:00:00Z")!
        let cycle = ReportRange.make(cycleWeeks: 2, sinceLastReport: true, lastEnd: nil, now: now, calendar: calendar)
        #expect(ReportRange.day(cycle.start, calendar: calendar) == "2026-11-01")
        let last = ISO8601DateFormatter().date(from: "2026-11-08T09:00:00Z")!
        let since = ReportRange.make(cycleWeeks: 2, sinceLastReport: true, lastEnd: last, now: now, calendar: calendar)
        #expect(ReportRange.day(since.start, calendar: calendar) == "2026-11-08" && since.end == now)
        let fixed = ReportRange.make(cycleWeeks: 4, sinceLastReport: false, lastEnd: last, now: now, calendar: calendar)
        #expect(ReportRange.day(fixed.start, calendar: calendar) == "2026-10-18")
        // Capped: ten weeks at most, and 1–10 weeks.
        let old = ISO8601DateFormatter().date(from: "2025-01-01T00:00:00Z")!
        #expect(ReportRange.day(ReportRange.make(cycleWeeks: 2, sinceLastReport: true, lastEnd: old, now: now, calendar: calendar).start, calendar: calendar) == "2026-09-06")
        #expect(ReportRange.day(ReportRange.make(cycleWeeks: 40, sinceLastReport: false, lastEnd: nil, now: now, calendar: calendar).start, calendar: calendar) == "2026-09-06")
    }

    @Test func pullsAreClassifiedAndDeduplicated() async throws {
        let (feature, host, github, _, _) = try make(jira: false)
        defer { withExtendedLifetime(host) {} }
        serveGitHub(github)
        let range = ReportRange(start: .now.addingTimeInterval(-14 * 86400), end: .now)
        let pulls = try await feature.pullRequests(range: range)
        // Same items from the org-less and the org query: kept once; the issue is dropped.
        #expect(pulls.map(\.number) == [13, 12, 14])
        #expect(pulls.map(\.state) == [.open, .merged, .closed])
        #expect(pulls.first?.repo == "acme/api" && pulls.first?.tickets == ["KAN-13"])
        let queries = github.fetched.filter { $0.fetcher == "github.search" }.compactMap { $0.input["query"]?.string }
        #expect(queries.count == 2 && queries.allSatisfy { $0.hasPrefix("author:me is:pr updated:") })
        #expect(queries.last?.hasSuffix(" org:acme") == true)
        // Through GitHub's fetchers only: the organisations from github.api, the PRs from github.search.
        #expect(github.fetched.map(\.fetcher) == ["github.api", "github.search", "github.search"])
    }

    @Test func generatesStoresAndWritesTheReport() async throws {
        let (feature, host, github, atlassian, folder) = try make()
        defer { try? FileManager.default.removeItem(at: folder) }
        serveGitHub(github)
        serveJira(atlassian)
        host.activity.emit("agent.pr_opened", source: "agents", title: "Draft PR opened for KAN-13", importance: .notable)
        host.testDashii.reply = "```markdown\n- **Renewals**: subscriptions renew automatically\n- **In chantier**:\n  - observability on renewals (open PR)\n```"
        let range = feature.nextRange(cycleWeeks: 2, sinceLastReport: true)
        let report = try await feature.generate(range: range, cycleWeeks: 2)

        #expect(report.markdown == "- **Renewals**: subscriptions renew automatically\n- **In chantier**:\n  - observability on renewals (open PR)")
        let call = try #require(host.testDashii.calls.last)
        #expect(call.system.contains("In chantier") && call.system.contains("Debug & Fix") && call.system.contains("English"))
        let data = try JSONValue.parse(Data(call.prompt.utf8))
        // Closed-unmerged PRs never reach Claude.
        #expect(data["pull_requests"]?.array?.compactMap { $0["number"]?.int } == [13, 12])
        #expect(data["tickets"]?.array?.first?["key"] == "KAN-12")
        #expect(data["dash_activity"]?.array?.first?["title"] == "Draft PR opened for KAN-13")
        #expect(atlassian.fetched.first?.input["jql"]?.string?.contains("currentUser") == true)
        #expect(data["tickets"]?.array?.first?["project"] == "KAN" && data["tickets"]?.array?.first?["resolved"] == "2026-11-10T09:00:00Z")

        // Stored: the next report starts where this one ended.
        #expect(feature.reports().map(\.id) == [report.id])
        #expect(feature.nextRange(cycleWeeks: 2, sinceLastReport: true).start == Calendar.current.startOfDay(for: range.end))
        // Written like the skill: fait-marquant-<start>-to-<end>.md.
        let file = try #require(feature.fileURL(for: report))
        #expect(file.lastPathComponent == "fait-marquant-\(range.startDay)-to-\(range.endDay).md")
        #expect(try String(contentsOf: file, encoding: .utf8).hasPrefix("# Fait marquant — \(range.startDay) → \(range.endDay)\n\n- **Renewals**"))
        #expect(host.activity.events.contains { $0.kind == "backend-meeting.report" })

        let listed = try await host.runTool("backend_meeting_reports")
        #expect(listed?.array?.first?["markdown"]?.string == report.markdown)
    }

    @Test func jiraIsOptional() async throws {
        let (feature, host, github, _, folder) = try make(jira: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        serveGitHub(github)
        host.testDashii.reply = "- **Renewals**: done"
        _ = try await feature.generate(range: feature.nextRange(cycleWeeks: 1, sinceLastReport: false), cycleWeeks: 1)
        let data = try JSONValue.parse(Data(try #require(host.testDashii.calls.last).prompt.utf8))
        #expect(data["tickets"] == nil)
        #expect(feature.requires == ["github"] && feature.optional == ["atlassian"])
    }

    @Test func markdownLines() {
        let lines = ReportMarkdown.lines("- **A**: one\n- **In chantier**:\n  - x\n\n- **Debug & Fix**")
        #expect(lines == [.init(level: 0, text: "**A**: one"), .init(level: 0, text: "**In chantier**:"), .init(level: 1, text: "x"), .init(level: 0, text: "**Debug & Fix**")])
    }

    @Test func contracts() {
        let feature = BackendMeetingFeature(defaults: UserDefaults(suiteName: "backend-meeting-\(UUID().uuidString)")!)
        #expect(feature.id == "backend-meeting" && feature.metadata.version == "1.5.0" && feature.metadata.minimumDashKit == "2.4.0")
        #expect(feature.defaultCycleWeeks == 2)
        #expect(feature.tools.allSatisfy { !$0.requiresApproval && !$0.writesRemotely })
        #expect(BackendMeetingWidget.kind == "backend-meeting.report")
        #expect(BackendMeetingWidget.defaultConfig == .init(cycleWeeks: 2, sinceLastReport: true))
        #expect(WidgetType(BackendMeetingWidget.self).preview != nil)
        #expect(BackendMeetingPlugin.makeExtensions().map(\.id) == ["backend-meeting"])
        #expect(BackendMeetingFeature.ticketsJQL(range: ReportRange(start: .now, end: .now)).hasPrefix("assignee = currentUser() AND updated >= "))
    }
}

/// An integration with fetchers and readers in the shape Dash's integrations store: a fetcher
/// stores what `answers` gives for its input, and the reader with the same input reads it back
/// (lists under `items`).
@MainActor
final class FakeSource: Integration {
    let id: String
    let name: String
    let systemImage = "testtube.2"
    var isConnected: Bool { true }
    var exports: JSONValue
    /// Fetcher name → reader name.
    let readerNames: [String: String]
    var answers: [String: (JSONValue) -> JSONValue] = [:]
    private(set) var fetched: [(fetcher: String, input: JSONValue)] = []
    private var stored: [String: JSONValue] = [:]

    init(id: String, exports: JSONValue = [:], readers: [String: String]) {
        self.id = id
        name = id.capitalized
        self.exports = exports
        readerNames = readers
    }

    var connection: IntegrationConnection? { IntegrationConnection(baseURL: URL(string: "https://\(id).test")!, headers: [:], session: StubHTTP.session) }

    var fetchers: [DataFetcher] {
        readerNames.keys.sorted().map { name in
            DataFetcher(name: name, summary: name) { [weak self] input in
                guard let self, let answer = answers[name] else { throw ToolError("\(name): not found") }
                fetched.append((name, input))
                stored[name + input.jsonString()] = answer(input)
                return ["stored": 1]
            }
        }
    }

    var tools: [DashiiTool] {
        readerNames.sorted { $0.key < $1.key }.map { fetcher, reader in
            DashiiTool(name: reader, description: reader) { [weak self] input in
                guard let data = self?.stored[fetcher + input.jsonString()] else { return ["fetched": false] }
                return data.array.map { ["items": .array($0), "stale": false] } ?? data.merging(["stale": false])
            }
        }
    }
}
