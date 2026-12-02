import DashKit
import Foundation
import Testing

@Suite("Jira parsing")
struct JiraParsingTests {
    @Test func issueFields() throws {
        let issue = JiraClient.Issue(json: try JSONValue.parse(issueJSON("WEB-1", summary: "Fix checkout", statusID: "10002", status: "Code Review")))
        #expect(issue.key == "WEB-1")
        #expect(issue.summary == "Fix checkout")
        #expect(issue.statusID == "10002" && issue.statusName == "Code Review" && issue.statusCategory == "indeterminate")
        #expect(issue.assignee == "Maya Chen" && issue.priority == "High" && issue.issueType == "Story")
        #expect(issue.labels == ["web", "q2"])
        // Jira's "+0000" offset without a colon.
        #expect(issue.updated == Date(timeIntervalSince1970: 1_772_619_630))
    }

    @Test func missingFieldsDefault() throws {
        let issue = JiraClient.Issue(json: try JSONValue.parse(#"{"key":"WEB-2","fields":{"assignee":null}}"#))
        #expect(issue.key == "WEB-2" && issue.summary == "" && issue.statusName == "")
        #expect(issue.assignee == nil && issue.priority == nil && issue.updated == nil && issue.labels.isEmpty)
    }

    @Test func readerItems() {
        let issue = JiraClient.Issue(item: issueItem("WEB-1", summary: "Fix checkout", statusID: "10002", status: "Code Review", id: "501"))
        #expect(issue.id == "501" && issue.key == "WEB-1" && issue.summary == "Fix checkout")
        #expect(issue.statusID == "10002" && issue.statusName == "Code Review" && issue.statusCategory == "indeterminate")
        #expect(issue.assignee == "Maya Chen" && issue.priority == "High" && issue.issueType == "Story" && issue.labels == ["web", "q2"])
        #expect(issue.updated == Date(timeIntervalSince1970: 1_772_619_630))
        #expect(JiraClient.Issue(item: ["key": "WEB-2", "assignee": nil]).assignee == nil)
        #expect(JiraClient.Column(item: ["name": "Doing", "status_ids": ["3", "10002"]]) == JiraClient.Column(name: "Doing", statusIDs: ["3", "10002"]))
        #expect(JiraClient.BoardInfo(item: ["id": 7, "name": "Web", "type": "scrum", "project": "WEB"]) == JiraClient.BoardInfo(id: 7, name: "Web", type: "scrum", project: "WEB"))
        #expect(JiraClient.BoardInfo(item: ["name": "No id"]) == nil)
    }

    @Test func plainTextFlattensADF() throws {
        let doc = try JSONValue.parse("""
            {"type":"doc","version":1,"content":[
              {"type":"heading","content":[{"type":"text","text":"Steps"}]},
              {"type":"paragraph","content":[{"type":"text","text":"Ping "},{"type":"mention","attrs":{"text":"@Sam"}},
                {"type":"hardBreak"},{"type":"text","text":"then retry."}]},
              {"type":"bulletList","content":[{"type":"listItem","content":[{"type":"paragraph","content":[{"type":"text","text":"one"}]}]}]}
            ]}
            """)
        #expect(JiraClient.plainText(doc) == "Steps\nPing @Sam\nthen retry.\n• one")
        #expect(JiraClient.plainText(.string("plain")) == "plain")
        #expect(JiraClient.plainText(nil) == "")
    }
}

@MainActor
@Suite("Jira client")
struct JiraClientTests {
    static func client(_ host: String) -> JiraClient {
        JiraClient(connection: FakeAtlassian(host: host).connection!)
    }

    @Test func transitionAndComment() async throws {
        StubProtocol.serve("write.test", routes: [
            "POST /rest/api/3/issue/WEB-3/transitions": "",
            "POST /rest/api/3/issue/WEB-3/comment": #"{"id":"100"}"#,
        ])
        let client = Self.client("write.test")
        try await client.transition("WEB-3", to: "21")
        try await client.comment("WEB-3", text: "First.\n\nSecond.")
        let requests = StubProtocol.requests("write.test")
        #expect(requests.allSatisfy { $0.httpMethod == "POST" })
        #expect(requests[0].jsonBody == ["transition": ["id": "21"]])
        #expect(requests[1].jsonBody == [
            "body": ["type": "doc", "version": 1, "content": [
                ["type": "paragraph", "content": [["type": "text", "text": "First."]]],
                ["type": "paragraph", "content": [["type": "text", "text": "Second."]]],
            ]],
        ])
    }

    @Test func errorsSurfaceJiraMessages() async throws {
        StubProtocol.serve("error.test") { _ in (400, Data(#"{"errorMessages":["The value 'NOPE' does not exist for the field 'project'."]}"#.utf8)) }
        await #expect(throws: HTTPError.self) { try await Self.client("error.test").transition("NOPE-1", to: "11") }
        do {
            try await Self.client("error.test").transition("NOPE-1", to: "11")
        } catch {
            #expect(error.localizedDescription == "Jira error 400: The value 'NOPE' does not exist for the field 'project'.")
        }
    }
}

@MainActor
@Suite("Jira issue view")
struct JiraIssueViewTests {
    /// The sheet reads the issue Atlassian stored (`jira.issue_view`), in Jira's shape: nothing
    /// is asked of Jira by Jira Board.
    @Test func issueViewReadsEveryStoredField() async throws {
        let (feature, host, atlassian) = makeFeature(host: "view.test")
        defer { withExtendedLifetime(host) {} }
        let stored = try storedIssueView("KAN-6107")
        atlassian.jira = { fetcher, input in fetcher == "jira.issue_view" && input["key"] == "KAN-6107" ? stored : nil }
        let detail = try await feature.issueDetail("KAN-6107")
        #expect(detail.issue.id == "501" && detail.issue.summary == "Export account data" && detail.project == "Platform Squad" && detail.reporter == "Grace")
        #expect(detail.url.absoluteString == "https://acme.atlassian.net/browse/KAN-6107")
        #expect(detail.parent?.key == "KAN-6042" && detail.parent?.type == "Epic")
        #expect(detail.subtasks.map(\.key) == ["KAN-1"])
        #expect(detail.links.first?.relation == "is related to" && detail.links.first?.key == "KAN-6106")
        // Atlassian keeps the newest comments first, with their authors' account ids.
        #expect(detail.comments.map(\.id) == ["10002", "10001"] && detail.comments.first?.authorID == "acc-sam")
        #expect(detail.storyPoints == "3" && detail.sprint == "KAN - Sprint 4")
        #expect(detail.fields == [JiraIssueDetail.Field(id: "customfield_3", name: "Domain(s)", value: "Backend")])
        #expect(detail.components == ["API"] && detail.due == "2026-12-01")
        #expect(atlassian.fetched("jira.issue_view") == [["key": "KAN-6107"]])
        #expect(StubProtocol.requests("view.test").isEmpty)
    }

    @Test func displayValues() {
        #expect(JiraIssueDetail.display(.string("  ")) == nil)
        #expect(JiraIssueDetail.display(["value": "Parent", "child": ["value": "Child"]]) == "Parent › Child")
        #expect(JiraIssueDetail.display(["type": "doc", "content": []]) == nil)
        #expect(JiraIssueDetail.display(2.5) == "2.5")
        #expect(JiraIssueDetail.display(3) == "3")
        #expect(JiraIssueDetail.display(.number(1e300)) != nil)
    }

    @Test func inlineMarks() throws {
        let nodes = try JSONValue.parse("""
            [{"type":"text","text":"bold","marks":[{"type":"strong"}]},
             {"type":"text","text":"link","marks":[{"type":"link","attrs":{"href":"https://x.test/a"}}]},
             {"type":"inlineCard","attrs":{"url":"https://site.test/browse/KAN-1"}}]
            """).array ?? []
        let text = ADFView.inline(nodes, site: "site.test")
        #expect(String(text.characters) == "boldlinkKAN-1")
        #expect(text.runs.contains { $0.inlinePresentationIntent == .stronglyEmphasized })
        #expect(text.runs.contains { $0.link == URL(string: "https://x.test/a") })
    }

    @Test func linksCantPassForTheSiteOrOpenLocalThings() throws {
        // Another site's /browse/ link shows its host, not a key that looks like ours.
        #expect(ADFView.shortLink("https://evil.test/browse/KAN-1", site: "site.test") == "evil.test/browse/KAN-1")
        #expect(ADFView.safeLink("file:///etc/passwd") == nil)
        #expect(ADFView.safeLink("shortcuts://run-shortcut?name=x") == nil)
        #expect(ADFView.safeLink("https://site.test/a") != nil && ADFView.safeLink("mailto:a@b.test") != nil)
        let nodes = try JSONValue.parse(#"[{"type":"text","text":"x","marks":[{"type":"link","attrs":{"href":"file:///etc/passwd"}}]}]"#).array ?? []
        #expect(ADFView.inline(nodes).runs.allSatisfy { $0.link == nil })
    }

    @Test func onlyPlainCommentsAreEditableAsText() throws {
        #expect(JiraClient.isPlainText(JiraClient.document("a\nb\n\nc")))
        let linked = try JSONValue.parse(#"{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"x","marks":[{"type":"link","attrs":{"href":"https://a.test"}}]}]}]}"#)
        let mention = try JSONValue.parse(#"{"type":"doc","content":[{"type":"paragraph","content":[{"type":"mention","attrs":{"id":"1","text":"@A"}}]}]}"#)
        let list = try JSONValue.parse(#"{"type":"doc","content":[{"type":"bulletList","content":[]}]}"#)
        #expect(!JiraClient.isPlainText(linked) && !JiraClient.isPlainText(mention) && !JiraClient.isPlainText(list))
    }

    @Test func acceptanceCriteriaLeaveTheDescription() throws {
        let doc = try JSONValue.parse("""
            {"type":"doc","content":[
              {"type":"paragraph","content":[{"type":"text","text":"Context"}]},
              {"type":"paragraph","content":[{"type":"text","text":"Acceptance Criteria:","marks":[{"type":"strong"}]}]},
              {"type":"bulletList","content":[
                {"type":"listItem","content":[{"type":"paragraph","content":[{"type":"text","text":"one"}]}]},
                {"type":"listItem","content":[{"type":"paragraph","content":[{"type":"text","text":"two"}]},{"type":"bulletList","content":[]}]}]},
              {"type":"paragraph","content":[{"type":"text","text":"References:","marks":[{"type":"strong"}]}]},
              {"type":"paragraph","content":[{"type":"text","text":"link"}]}]}
            """)
        let (rest, criteria) = JiraIssueDetail.splitCriteria(doc)
        #expect(criteria.count == 2 && criteria[1].content.count == 2)
        #expect(JiraClient.plainText(rest) == "Context\nReferences:\nlink")
        // Ticks from a task list.
        let tasks = try JSONValue.parse("""
            [{"type":"taskList","content":[{"type":"taskItem","attrs":{"state":"DONE"},"content":[{"type":"text","text":"a"}]},
                                           {"type":"taskItem","attrs":{"state":"TODO"},"content":[{"type":"text","text":"b"}]}]}]
            """).array ?? []
        #expect(JiraIssueDetail.criteria(in: tasks).map(\.done) == [true, false])
        #expect(JiraIssueDetail.splitCriteria(["type": "doc", "content": []]).1.isEmpty)
    }

    @Test func replyQuotesAndMentions() {
        let reply = JiraClient.reply(to: "acc-1", name: "Grace", quoting: "Looks good", text: "Thanks")
        #expect(reply["content"]?.array?.first?["type"] == "blockquote")
        let line = reply["content"]?.array?.last?["content"]?.array ?? []
        #expect(line.first?["type"] == "mention" && line.first?["attrs"]?["id"] == "acc-1" && line.last?["text"] == "Thanks")
        #expect(JiraClient.Reaction.emoji("1f44d") == "👍")
        #expect(JiraClient.plainText(JiraClient.document("a\nb\n\nc")) == "a\nb\nc")
        // Nothing to quote (an attachment-only comment): no empty text node, which Jira refuses.
        let bare = JiraClient.reply(to: "", name: "Sam", quoting: "", text: "one\n\ntwo")
        #expect(bare["content"]?.array?.map { $0["type"] } == ["paragraph", "paragraph"])
        #expect(bare["content"]?.array?.first?["content"]?.array?.first?["text"] == "@Sam ")
    }
}
