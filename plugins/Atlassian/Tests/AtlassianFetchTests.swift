import DashKit
import DashKitTesting
import Foundation
import Testing

/// Fetch, then read: each fetcher calls Jira or Confluence and stores a sanitized answer with a
/// receipt; each reader answers from the mirror with its freshness, or says what to fetch. No tool
/// Dashii or an agent gets makes a request. Every test has its own site host.
@MainActor
struct AtlassianFetchTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let fetcher: String
        let input: JSONValue
        let routes: [String: String]
        /// A request the fetch must make.
        let path: String
        let check: @Sendable (JSONValue) -> Bool
        var testDescription: String { fetcher }
    }

    nonisolated static let issue = #"{"key":"KAN-12","fields":{"summary":"Fix login","status":{"name":"In Progress"},"issuetype":{"name":"Bug"},"priority":{"name":"High"},"assignee":{"displayName":"Ada"},"reporter":{"displayName":"Bob"},"updated":"2026-11-10T10:00:00.000+0000","labels":["auth"],"description":{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"Users can't sign in. Set "},{"type":"text","text":"DB_PASSWORD=hunter2secret","marks":[{"type":"code"}]}]},{"type":"bulletList","content":[{"type":"listItem","content":[{"type":"paragraph","content":[{"type":"text","text":"iOS"}]}]},{"type":"listItem","content":[{"type":"paragraph","content":[{"type":"text","text":"web","marks":[{"type":"strong"}]}]}]}]}]},"subtasks":[{"key":"KAN-13","fields":{"summary":"Test","status":{"name":"To Do"}}}],"issuelinks":[{"type":{"inward":"is blocked by","outward":"blocks"},"inwardIssue":{"key":"CAP-1","fields":{"summary":"Gateway","status":{"name":"Done"}}}}],"comment":{"total":1,"comments":[{"author":{"displayName":"Ada"},"created":"2026-11-10","body":{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"On it"}]}]}}]}}}"#
    nonisolated static let page = #"{"id":"12345","title":"Runbook","spaceId":"70","parentId":"2","parentType":"folder","version":{"number":7,"createdAt":"2026-11-01T10:00:00Z","authorId":"712020:acc-ada"},"_links":{"webui":"/spaces/OPS/pages/12345/Runbook"},"labels":{"results":[{"id":"5","name":"oncall","prefix":"global"}]},"body":{"storage":{"representation":"storage","value":"<p>Hello &amp; bye. Token ghp_abcdefghijklmnopqrstuvwxyz0123456789</p>"}}}"#
    /// What a page read asks for, as Confluence's v2 API (and Jira, for the author) answers it.
    nonisolated static let pageRoutes = [
        "/wiki/api/v2/pages/12345": page,
        "/wiki/api/v2/spaces/70": #"{"id":"70","key":"OPS","name":"Ops","type":"global"}"#,
        "/wiki/api/v2/pages/12345/ancestors": #"{"results":[{"id":"1","type":"page"},{"id":"2","type":"folder"}]}"#,
        "/wiki/api/v2/pages": #"{"results":[{"id":"1","title":"Ops home"}]}"#,
        "/wiki/api/v2/folders/2": #"{"id":"2","type":"folder","title":"Runbooks"}"#,
        "/rest/api/3/user": #"{"accountId":"712020:acc-ada","displayName":"Ada"}"#,
    ]
    nonisolated static let search = #"{"issues":[{"id":"10001","key":"KAN-1","fields":{"summary":"Token ghp_abcdefghijklmnopqrstuvwxyz0123456789 leaked","status":{"id":"1","name":"To Do","statusCategory":{"key":"new"}},"priority":{"name":"High"},"labels":["auth"],"updated":"2026-11-01T10:00:00.000+0000","statuscategorychangedate":"2026-10-30T08:00:00.000+0000","parent":{"key":"KAN-100","fields":{"summary":"Sign-in","status":{"name":"In Progress"},"issuetype":{"name":"Epic"}}},"customfield_10016":3}}]}"#
    nonisolated static let board = #"{"name":"Billing board","columnConfig":{"columns":[{"name":"To Do","statuses":[{"id":"1"}]},{"name":"Done","statuses":[{"id":"3"},{"id":"4"}]}]},"estimation":{"type":"field","field":{"fieldId":"customfield_10016","displayName":"Story point estimate"}}}"#
    nonisolated static let sprints = #"{"values":[{"id":3,"name":"Sprint 3","state":"active","startDate":"2026-11-02T09:00:00.000Z","endDate":"2026-11-16T09:00:00.000Z","goal":"Ship sign-in"}]}"#
    /// An issue as `fields=*all&expand=names` answers it: people with emails and avatars, a worklog, empty custom fields.
    nonisolated static let issueView = #"{"id":"10012","key":"KAN-12","names":{"customfield_10016":"Story point estimate","customfield_10020":"Sprint","customfield_10050":"Team Lead","customfield_10060":"Unused"},"fields":{"summary":"Fix login","status":{"self":"https://acme.test/rest/api/3/status/3","id":"3","name":"In Progress","statusCategory":{"key":"indeterminate"}},"statuscategorychangedate":"2026-11-08T09:00:00.000+0000","issuetype":{"name":"Story","iconUrl":"https://acme.test/icon.png"},"assignee":{"accountId":"acc-ada","displayName":"Ada","emailAddress":"ada@acme.dev","avatarUrls":{"48x48":"https://acme.test/a.png"}},"parent":{"key":"KAN-1","fields":{"summary":"Sign-in epic","status":{"name":"In Progress"},"issuetype":{"name":"Epic"}}},"description":{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"Set DB_PASSWORD=hunter2secret"}]}]},"worklog":{"worklogs":[{"id":"1"}]},"customfield_10016":5,"customfield_10020":[{"id":2,"name":"Sprint 2","state":"closed"},{"id":3,"name":"Sprint 3","state":"active","startDate":"2026-11-02T09:00:00.000Z","endDate":"2026-11-16T09:00:00.000Z","goal":"Ship sign-in"}],"customfield_10050":{"accountId":"acc-grace","displayName":"Grace","emailAddress":"grace@acme.dev"},"customfield_10060":null,"comment":{"total":1,"comments":[{"id":"10001","author":{"accountId":"acc-sam","displayName":"Sam","emailAddress":"sam@acme.dev"},"created":"2026-11-10T10:00:00.000+0000","body":{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"On it"}]}]}}]}}}"#

    nonisolated static let cases: [Case] = [
        Case(fetcher: "confluence.search", input: ["query": "c++ \"deploy\"", "space": "ENG"],
             routes: ["/wiki/rest/api/search": #"{"results":[{"content":{"id":"9","title":"Deploys"},"resultGlobalContainer":{"title":"Eng"},"excerpt":"how to","url":"/spaces/ENG/pages/9"}]}"#],
             path: "/wiki/rest/api/search") { $0["items"]?[0]?["id"] == "9" && $0["items"]?[0]?["url"]?.string?.hasSuffix("/wiki/spaces/ENG/pages/9") == true },
        Case(fetcher: "confluence.page", input: ["id": "12345"], routes: pageRoutes,
             path: "/wiki/api/v2/pages/12345") {
            $0["title"] == "Runbook" && $0["space"] == ["key": "OPS", "name": "Ops"] && $0["version"] == 7 && $0["labels"] == ["oncall"]
                && $0["updated"] == "2026-11-01T10:00:00Z" && $0["updated_by"] == "Ada"
                && $0["ancestors"] == [["id": "1", "title": "Ops home"], ["id": "2", "title": "Runbooks"]] && $0["markdown"]?.string?.hasPrefix("Hello & bye.") == true
        },
        Case(fetcher: "confluence.children", input: ["id": "1"],
             routes: ["/wiki/api/v2/pages/1/direct-children": #"{"results":[{"id":"3","title":"Drafts","type":"folder"},{"id":"2","title":"Restart","type":"page"}],"_links":{"next":"/wiki/api/v2/pages/1/direct-children?limit=250&cursor=x"}}"#],
             path: "/wiki/api/v2/pages/1/direct-children") {
            $0["children"]?.array?.count == 1 && $0["children"]?[0]?["title"] == "Restart" && $0["page_id"] == "1" && $0["more"] == true
                && $0["children"]?[0]?["url"]?.string?.hasSuffix(".atlassian.net/wiki/pages/viewpage.action?pageId=2") == true
        },
        Case(fetcher: "confluence.attachments", input: ["id": "1"],
             routes: ["/wiki/api/v2/pages/1/attachments": #"{"results":[{"id":"att9","title":"graph.png","mediaType":"image/png","fileSize":2048,"version":{"number":1,"createdAt":"2026-11-01T10:00:00Z"},"downloadLink":"/download/attachments/1/graph.png"}]}"#],
             path: "/wiki/api/v2/pages/1/attachments") {
            $0["attachments"]?[0]?["media_type"] == "image/png" && $0["attachments"]?[0]?["size"] == 2048 && $0["more"] == false
                && $0["attachments"]?[0]?["updated"] == "2026-11-01T10:00:00Z"
                && $0["attachments"]?[0]?["download"]?.string?.hasSuffix("/wiki/download/attachments/1/graph.png") == true
        },
        Case(fetcher: "confluence.spaces", input: [:], routes: ["/wiki/api/v2/spaces": #"{"results":[{"key":"OPS","name":"Operations","type":"global"}]}"#],
             path: "/wiki/api/v2/spaces") { $0["spaces"]?[0]?["key"] == "OPS" },
        Case(fetcher: "jira.my_issues", input: [:], routes: ["/rest/api/3/search/jql": search],
             path: "/rest/api/3/search/jql") { $0["items"]?[0]?["key"] == "KAN-1" && $0["items"]?[0]?["status"] == "To Do" },
        Case(fetcher: "jira.search", input: ["jql": "project = KAN"], routes: ["/rest/api/3/search/jql": search],
             path: "/rest/api/3/search/jql") { $0["items"]?[0]?["key"] == "KAN-1" && $0["items"]?[0]?["priority"] == "High" },
        Case(fetcher: "jira.issue", input: ["key": "kan-12"], routes: ["/rest/api/3/issue/KAN-12": issue], path: "/rest/api/3/issue/KAN-12") {
            $0["summary"] == "Fix login" && $0["description"]?.string?.contains("- iOS\n- **web**") == true
                && $0["links"]?[0]?["relation"] == "is blocked by" && $0["subtasks"]?[0]?["key"] == "KAN-13" && $0["latest_comments"]?[0]?["text"] == "On it"
        },
        Case(fetcher: "jira.comments", input: ["key": "KAN-12"],
             routes: ["/rest/api/3/issue/KAN-12/comment": #"{"total":1,"comments":[{"author":{"displayName":"Ada"},"created":"2026-11-10","body":{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"Done"}]}]}}]}"#],
             path: "/rest/api/3/issue/KAN-12/comment") { $0["comments"]?[0]?["text"] == "Done" && $0["total"] == 1 },
        Case(fetcher: "jira.changelog", input: ["key": "KAN-12"],
             routes: ["/rest/api/3/issue/KAN-12/changelog": #"{"values":[{"author":{"displayName":"Ada"},"created":"2026-11-10","items":[{"field":"status","fromString":"To Do","toString":"Done"}]}]}"#],
             path: "/rest/api/3/issue/KAN-12/changelog") { $0["changes"]?[0]?["items"]?[0]?["to"] == "Done" },
        Case(fetcher: "jira.projects", input: [:],
             routes: ["/rest/api/3/project/search": #"{"values":[{"key":"KAN","name":"Kanban","projectTypeKey":"software","lead":{"displayName":"Ada"}}]}"#],
             path: "/rest/api/3/project/search") { $0["projects"]?[0]?["lead"] == "Ada" },
        Case(fetcher: "jira.boards", input: ["name": "billing"],
             routes: ["/rest/agile/1.0/board": #"{"values":[{"id":7,"name":"Billing board","type":"scrum","location":{"projectKey":"KAN"}}]}"#],
             path: "/rest/agile/1.0/board") { $0["items"]?[0] == ["id": 7, "name": "Billing board", "type": "scrum", "project": "KAN"] },
        Case(fetcher: "jira.board", input: ["board": 7],
             routes: ["/rest/agile/1.0/board/7/configuration": board, "/rest/agile/1.0/board/7/sprint": sprints,
                      "/rest/agile/1.0/board/7/sprint/3/issue": search],
             path: "/rest/agile/1.0/board/7/sprint/3/issue") {
            $0["columns"] == [["name": "To Do", "status_ids": ["1"]], ["name": "Done", "status_ids": ["3", "4"]]]
                && $0["sprints"] == [["id": 3, "name": "Sprint 3", "state": "active", "start": "2026-11-02T09:00:00.000Z", "end": "2026-11-16T09:00:00.000Z",
                                      "goal": "Ship sign-in"]]
                && $0["points_field"] == "customfield_10016" && $0["issues"]?[0]?["key"] == "KAN-1" && $0["issues"]?[0]?["status_category"] == "new"
                && $0["issues"]?[0]?["points"] == 3 && $0["issues"]?[0]?["sprint_id"] == 3
                && $0["issues"]?[0]?["in_status_since"] == "2026-10-30T08:00:00.000+0000"
                && $0["issues"]?[0]?["parent"] == ["key": "KAN-100", "summary": "Sign-in", "type": "Epic", "status": "In Progress"]
        },
        Case(fetcher: "jira.development", input: ["issue_id": "10042"],
             routes: ["/rest/dev-status/latest/issue/summary": #"{"summary":{"pullrequest":{"overall":{"count":1,"state":"OPEN"},"byInstanceType":{"GitHub":{"count":1,"name":"GitHub"},"bitbucket":{"count":0}}}}}"#,
                      "/rest/dev-status/latest/issue/detail": ##"{"detail":[{"pullRequests":[{"id":"#7","name":"KAN-12 Fix login","url":"https://github.com/acme/billing-api/pull/7","status":"OPEN","lastUpdate":"2026-11-10T10:00:00.000+0000","source":{"branch":"kan-12-login"},"destination":{"branch":"main"},"repositoryName":"acme/billing-api","author":{"name":"Ada","avatar":"https://acme.test/a.png"}}]}]}"##],
             path: "/rest/dev-status/latest/issue/detail") {
            $0["pull_requests"] == 1 && $0["state"] == "OPEN" && $0["issue_id"] == "10042"
                && $0["pulls"] == [["id": "#7", "title": "KAN-12 Fix login", "url": "https://github.com/acme/billing-api/pull/7", "status": "OPEN",
                                    "branch": "kan-12-login", "target": "main", "repo": "acme/billing-api", "author": "Ada",
                                    "updated": "2026-11-10T10:00:00.000+0000"]]
        },
        Case(fetcher: "jira.issue_view", input: ["key": "kan-12"], routes: ["/rest/api/3/issue/KAN-12": issueView], path: "/rest/api/3/issue/KAN-12") {
            let text = $0.jsonString()
            return $0["key"] == "KAN-12" && $0["id"] == "10012" && $0["story_points"] == 5 && $0["status_category"] == "indeterminate"
                && $0["sprint"] == ["id": 3, "name": "Sprint 3", "state": "active", "start": "2026-11-02T09:00:00.000Z", "end": "2026-11-16T09:00:00.000Z",
                                    "goal": "Ship sign-in"]
                && $0["in_status_since"] == "2026-11-08T09:00:00.000+0000" && $0["parent"]?["type"] == "Epic"
                && $0["url"]?.string?.hasSuffix("/browse/KAN-12") == true
                // Jira's shape, for a view to parse: fields and the names of the custom fields kept.
                && $0["fields"]?["assignee"] == ["accountId": "acc-ada", "displayName": "Ada"] && $0["fields"]?["description"]?["type"] == "doc"
                && $0["names"] == ["customfield_10016": "Story point estimate", "customfield_10020": "Sprint", "customfield_10050": "Team Lead"]
                && $0["comments"]?[0]?["id"] == "10001" && $0["comments"]?[0]?["author"]?["accountId"] == "acc-sam" && $0["comment_count"] == 1
                && $0["fields"]?["comment"] == nil && $0["fields"]?["worklog"] == nil && $0["trimmed"] == nil
                // No emails, avatars or API links.
                && !text.contains("@acme.dev") && !text.contains("avatarUrls") && !text.contains("iconUrl") && !text.contains("\"self\"")
        },
        Case(fetcher: "jira.transitions", input: ["key": "KAN-12"],
             routes: ["/rest/api/3/issue/KAN-12/transitions": #"{"transitions":[{"id":"21","name":"Code Review","to":{"id":"10002","name":"In Review","statusCategory":{"key":"indeterminate"}}},{"name":"broken"}]}"#],
             path: "/rest/api/3/issue/KAN-12/transitions") {
            $0["key"] == "KAN-12" && $0["transitions"] == [["id": "21", "name": "Code Review", "to": ["id": "10002", "name": "In Review", "category": "indeterminate"]]]
        },
        Case(fetcher: "jira.myself", input: [:],
             routes: ["/rest/api/3/myself": #"{"accountId":"acc-ada","displayName":"Ada","emailAddress":"ada@acme.dev","avatarUrls":{"48x48":"https://acme.test/a.png"}}"#],
             path: "/rest/api/3/myself") { $0["account_id"] == "acc-ada" && $0["display_name"] == "Ada" && !$0.jsonString().contains("acme") },
        Case(fetcher: "jira.reactions", input: ["comment_ids": ["10001", "10002"]],
             routes: ["/rest/reactions/1.0/reactions/view": #"[{"commentId":10001,"emojiId":"1f44d","count":2,"reacted":true},{"commentId":"10002","emojiId":"1f525"},{"emojiId":"2764"}]"#],
             path: "/rest/reactions/1.0/reactions/view") {
            $0["comment_ids"] == ["10001", "10002"] && $0["reactions"] == [["comment_id": "10001", "emoji_id": "1f44d", "count": 2, "mine": true],
                                                                           ["comment_id": "10002", "emoji_id": "1f525", "count": 1, "mine": false]]
        },
    ]

    final class Clock { var now = Date(timeIntervalSince1970: 1_800_000_000) }

    let site = "acme-\(UUID().uuidString.prefix(8).lowercased()).atlassian.net"
    let sandbox = Sandbox()
    let atlassian: AtlassianIntegration
    let mirror = MemorySyncedStore()
    let clock = Clock()

    init() {
        sandbox.configure(site: "https://" + site)
        atlassian = sandbox.integration()
        atlassian.mirror = mirror
        let clock = clock
        atlassian.now = { clock.now }
    }

    func serve(_ routes: [String: String], status: Int = 200) {
        StubURLProtocol.serve(site) { request in
            routes[request.url?.path() ?? ""].map { .init(status: status, body: Data($0.utf8)) } ?? .init(status: 404, body: Data("{}".utf8))
        }
    }

    func fetch(_ name: String, _ input: JSONValue = [:]) async throws -> JSONValue {
        try await #require(atlassian.fetchers.first { $0.name == name }).fetch(input)
    }

    func run(_ name: String, _ input: JSONValue = [:]) async throws -> JSONValue {
        try await #require(atlassian.tools.first { $0.name == name }).run(input)
    }

    // MARK: Fetchers and readers

    @Test(arguments: cases)
    func fetcherStoresAndReaderReads(_ c: Case) async throws {
        defer { sandbox.cleanUp() }
        serve(c.routes)
        let resource = try #require(atlassian.resources.first { $0.fetcher == c.fetcher })

        let before = try await run(resource.reader, c.input)
        #expect(before["fetched"] == false && before["rows"] == [] && before["refresh"]?["fetcher"] == .string(c.fetcher))

        let receipt = try await fetch(c.fetcher, c.input)
        #expect(receipt["stored"] == 1 && receipt["unchanged"] == 0 && receipt["synced_at"]?.string != nil)
        #expect(receipt["keys"]?.array?.count == 1 && receipt["keys"]?[0]?.string?.hasPrefix(resource.kind + "/") == true)
        #expect(receipt["read_with"]?.string?.hasPrefix(resource.reader + " {") == true)
        let sent = StubURLProtocol.requests(site)
        #expect(sent.contains { $0.request.url?.path() == c.path })
        #expect(sent.allSatisfy { $0.request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true })

        let answer = try await run(resource.reader, c.input)
        #expect(c.check(answer), "\(answer.jsonString())")
        #expect(answer["stale"] == false && answer["synced_at"]?.string != nil && answer["refresh"]?["fetcher"] == .string(c.fetcher))

        clock.now += 60
        #expect(try await fetch(c.fetcher, c.input)["unchanged"] == 1)
        // Secrets never reach the mirror (or Dashii).
        let stored = mirror.records(kind: resource.kind, scope: site)
        #expect(stored.count == 1 && stored.allSatisfy { $0.source == "atlassian" })
        #expect(stored.allSatisfy { !$0.value.jsonString().contains("hunter2secret") && !$0.value.jsonString().contains("ghp_abcdefghij") })
        #expect(!answer.jsonString().contains("hunter2secret") && !answer.jsonString().contains("ghp_abcdefghij"))
    }

    @Test func requestsAskForWhatTheReadersShow() async throws {
        defer { sandbox.cleanUp() }
        serve(["/wiki/rest/api/search": #"{"results":[]}"#, "/rest/api/3/search/jql": #"{"issues":[]}"#].merging(Self.pageRoutes) { $1 })
        _ = try await fetch("confluence.page", ["id": "12345"])
        let pageURL = try #require(StubURLProtocol.requests(site).first?.request.url)
        #expect(URLComponents(url: pageURL, resolvingAgainstBaseURL: false)?.queryItems == [
            URLQueryItem(name: "body-format", value: "storage"), URLQueryItem(name: "include-labels", value: "true"),
        ])
        #expect(try await run("confluence_get_page", ["id": "12345"])["url"] == .string("https://\(site)/wiki/spaces/OPS/pages/12345/Runbook"))
        _ = try await fetch("confluence.search", ["query": "c++ \"deploy\"", "space": "ENG"])
        let url = try #require(StubURLProtocol.requests(site).last?.request.url)
        #expect(url.query()?.contains("c%2B%2B") == true)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.first { $0.name == "cql" }?.value == #"siteSearch ~ "c++ \"deploy\"" AND type = page AND space = "ENG""#)
        #expect(items.first { $0.name == "limit" }?.value == "15")

        func query(_ request: URLRequest?) -> [String: String] {
            Dictionary(uniqueKeysWithValues: (request?.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []).map { ($0.name, $0.value ?? "") })
        }
        _ = try await fetch("jira.my_issues")
        let mine = try #require(StubURLProtocol.requests(site).last?.request)
        #expect(mine.httpMethod == "GET" && query(mine) == [
            "jql": "assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC", "fields": AtlassianIntegration.hitFields, "maxResults": "50",
        ])
        _ = try await fetch("jira.search", ["jql": "project = KAN"])
        #expect(query(StubURLProtocol.requests(site).last?.request) == ["jql": "project = KAN", "fields": AtlassianIntegration.hitFields, "maxResults": "25"])
        _ = try await fetch("jira.search", ["jql": "project = KAN", "limit": 500])
        #expect(query(StubURLProtocol.requests(site).last?.request)["maxResults"] == "100")
    }

    /// The page comes back when only its extras can't be read, without inventing them.
    @Test func aPageIsReadWithoutItsExtras() async throws {
        defer { sandbox.cleanUp() }
        serve(["/wiki/api/v2/pages/12345": Self.page])
        _ = try await fetch("confluence.page", ["id": "12345"])
        let page = try await run("confluence_get_page", ["id": "12345"])
        #expect(page["title"] == "Runbook" && page["markdown"]?.string?.hasPrefix("Hello & bye.") == true)
        #expect(page["space"] == ["key": "OPS", "name": .null] && page["ancestors"] == .null && page["updated_by"] == .null)
    }

    /// v2 keeps blog posts apart from pages; v1 read both by id.
    @Test func aBlogPostIsReadByItsID() async throws {
        defer { sandbox.cleanUp() }
        serve(["/wiki/api/v2/blogposts/88": #"{"id":"88","title":"Release day","spaceId":"70","version":{"number":1,"createdAt":"2026-11-01T10:00:00Z"},"_links":{"webui":"/spaces/OPS/blog/2026/11/01/88"},"body":{"storage":{"value":"<p>Shipped</p>"}}}"#])
        _ = try await fetch("confluence.page", ["id": "88"])
        let post = try await run("confluence_get_page", ["id": "88"])
        #expect(post["title"] == "Release day" && post["markdown"] == "Shipped" && post["ancestors"] == [])
        await #expect(throws: HTTPError.self) { _ = try await fetch("confluence.page", ["id": "89"]) }
    }

    /// Atlassian answers 410 on v1's content endpoints: only the search may still use v1.
    @Test func onlySearchUsesTheOldConfluenceAPI() async throws {
        defer { sandbox.cleanUp() }
        serve(["/wiki/rest/api/search": #"{"results":[{"content":{"id":"12345"}}]}"#].merging(Self.pageRoutes) { $1 })
        for name in ["confluence.page", "confluence.children", "confluence.attachments", "confluence.spaces"] {
            _ = try? await fetch(name, ["id": "12345"])
        }
        _ = try await fetch("confluence.pages", ["query": "billing"])
        let old = StubURLProtocol.requests(site).compactMap { $0.request.url?.path() }.filter { $0.hasPrefix("/wiki/rest/") }
        #expect(old == ["/wiki/rest/api/search"])
    }

    @Test func searchesPageUntilTheyHaveTheIssuesAskedFor() async throws {
        defer { sandbox.cleanUp() }
        StubURLProtocol.serve(site) { request in
            let next = request.url?.query()?.contains("nextPageToken=p2") == true
            let body = next ? #"{"issues":[{"key":"KAN-3","fields":{}}]}"# : #"{"issues":[{"key":"KAN-1","fields":{}},{"key":"KAN-2","fields":{}}],"nextPageToken":"p2"}"#
            return .init(body: Data(body.utf8))
        }
        _ = try await fetch("jira.search", ["jql": "project = KAN", "limit": 150])
        #expect(try await run("jira_jql_search", ["jql": "project = KAN", "limit": 150])["items"]?.array?.compactMap { $0["key"]?.string } == ["KAN-1", "KAN-2", "KAN-3"])
        #expect(StubURLProtocol.requests(site).count == 2)
        _ = try await fetch("jira.search", ["jql": "project = KAN", "limit": 2])
        #expect(try await run("jira_jql_search", ["jql": "project = KAN", "limit": 2])["items"]?.array?.count == 2)
        #expect(StubURLProtocol.requests(site).count == 3)
    }

    @Test func aKanbanBoardShowsItsOpenAndRecentIssues() async throws {
        defer { sandbox.cleanUp() }
        StubURLProtocol.serve(site) { request in
            switch request.url?.path() ?? "" {
            case "/rest/agile/1.0/board/9/configuration": .init(body: Data(Self.board.utf8))
            case "/rest/agile/1.0/board/9/issue": .init(body: Data(Self.search.utf8))
            default: .init(status: 400, body: Data(#"{"errorMessages":["The board does not support sprints"]}"#.utf8))
            }
        }
        _ = try await fetch("jira.board", ["board": 9])
        let board = try await run("jira_board", ["board": 9])
        #expect(board["sprints"] == [] && board["issues"]?[0]?["key"] == "KAN-1" && board["name"] == "Billing board")
        // No sprint on a kanban board; the estimate field is asked for by the id the board names.
        #expect(board["issues"]?[0]?["sprint_id"] == nil && board["issues"]?[0]?["points"] == 3)
        let issues = try #require(StubURLProtocol.requests(site).last?.request.url)
        let query = URLComponents(url: issues, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(query.first { $0.name == "jql" }?.value == "statusCategory != Done OR resolved >= -14d")
        #expect(query.first { $0.name == "fields" }?.value == AtlassianIntegration.hitFields + ",customfield_10016")
    }

    @Test func aBoardWithoutAnEstimateFieldAsksForNoCustomField() async throws {
        defer { sandbox.cleanUp() }
        let odd = #"{"name":"Ops","columnConfig":{"columns":[]},"estimation":{"type":"field","field":{"fieldId":"timeoriginalestimate,summary"}}}"#
        serve(["/rest/agile/1.0/board/4/configuration": odd, "/rest/agile/1.0/board/4/sprint": #"{"values":[]}"#, "/rest/agile/1.0/board/4/issue": Self.search])
        _ = try await fetch("jira.board", ["board": 4])
        let issues = try #require(StubURLProtocol.requests(site).last?.request.url)
        #expect(URLComponents(url: issues, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "fields" }?.value == AtlassianIntegration.hitFields)
        #expect(try await run("jira_board", ["board": 4])["issues"]?[0]?["points"] == nil)
    }

    // MARK: Issue view

    @Test func theIssueViewAsksForEveryFieldAndTheNewestComments() async throws {
        defer { sandbox.cleanUp() }
        serve(["/rest/api/3/issue/KAN-9": #"{"id":"9","key":"KAN-9","fields":{"summary":"Busy","comment":{"total":120,"comments":[{"id":"1","body":{"type":"doc","content":[]}}]}}}"#,
               "/rest/api/3/issue/KAN-9/comment": #"{"comments":[{"id":"120","body":{"type":"doc","content":[]}},{"id":"119","body":{"type":"doc","content":[]}}]}"#])
        _ = try await fetch("jira.issue_view", ["key": "KAN-9"])
        let requests = StubURLProtocol.requests(site).compactMap { $0.request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) } }
        #expect(requests.map(\.path) == ["/rest/api/3/issue/KAN-9", "/rest/api/3/issue/KAN-9/comment"])
        #expect(requests[0].queryItems == [URLQueryItem(name: "fields", value: "*all"), URLQueryItem(name: "expand", value: "names")])
        #expect(requests[1].queryItems == [URLQueryItem(name: "orderBy", value: "-created"), URLQueryItem(name: "maxResults", value: "100")])
        let view = try await run("jira_issue_view", ["key": "KAN-9"])
        #expect(view["comments"]?.array?.compactMap { $0["id"]?.string } == ["120", "119"] && view["comment_count"] == 120)
        #expect(view["story_points"] == .null && view["sprint"] == .null && view["parent"] == .null)
    }

    @Test func aHugeIssueIsTrimmedToFitRatherThanCut() async throws {
        defer { sandbox.cleanUp() }
        let words = String(repeating: "lorem ipsum ", count: 2_000)
        let comment = #"{"id":"%@","author":{"accountId":"acc-sam","displayName":"Sam"},"body":{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"\#(words)"}]}]}}"#
        let comments = (1...40).map { String(format: comment, "\($0)") }.joined(separator: ",")
        let issue = #"{"id":"5","key":"KAN-5","names":{"customfield_1":"Story Points"},"fields":{"summary":"Long","customfield_1":8,"comment":{"total":40,"comments":[\#(comments)]}}}"#
        serve(["/rest/api/3/issue/KAN-5": issue])
        _ = try await fetch("jira.issue_view", ["key": "KAN-5"])
        let view = try await run("jira_issue_view", ["key": "KAN-5"])
        // Still the issue, not Ingestor's truncated string: the oldest comments went.
        #expect(view["key"] == "KAN-5" && view["story_points"] == 8 && view["trimmed"] == ["comments"] && view["comment_count"] == 40)
        let kept = view["comments"]?.array?.compactMap { $0["id"]?.string } ?? []
        #expect(!kept.isEmpty && kept.count < 40 && kept.first == "40")
        #expect(view.jsonString().utf8.count <= AtlassianIntegration.issueViewBudget + 1_000)
    }

    @Test func aHugeDescriptionLosesItsFormattingFirstThenCustomFields() {
        let words = String(repeating: "lorem ipsum ", count: 1_000)
        let blocks = (1...30).map { _ in ["type": "paragraph", "content": [["type": "text", "text": .string(words), "marks": [["type": "strong"]]]]] as JSONValue }
        let raw: JSONValue = ["id": "6", "key": "KAN-6", "names": ["customfield_1": "Sprint", "customfield_2": "Notes"],
                              "fields": ["description": ["type": "doc", "content": .array(blocks)], "customfield_1": [["id": 1, "name": "S1", "state": "active"]],
                                         "customfield_2": .string(String(repeating: "n", count: 50_000))]]
        let view = AtlassianIntegration.issueView(raw, latestComments: nil, site: "https://acme.test")
        #expect(view["trimmed"] == ["description"] && view["fields"]?["description"]?["content"]?[0]?["content"]?[0]?["marks"] == nil)
        let tighter = AtlassianIntegration.fitted(summary: ["key": "KAN-6"], fields: raw["fields"]?.object ?? [:], names: raw["names"]?.object ?? [:],
                                                  comments: [], budget: 20_000)
        #expect(tighter["trimmed"] == ["description", "custom_fields"] && tighter["fields"]?["customfield_2"] == nil)
        #expect(tighter["fields"]?["customfield_1"] != nil && tighter["names"] == ["customfield_1": "Sprint"])
    }

    @Test func reactionsAskForTheCommentsGiven() async throws {
        defer { sandbox.cleanUp() }
        serve(["/rest/reactions/1.0/reactions/view": #"{"reactions":[{"commentId":"7","emojiId":"2705","count":1}]}"#])
        _ = try await fetch("jira.reactions", ["comment_ids": ["7", "8"]])
        let url = try #require(StubURLProtocol.requests(site).last?.request.url)
        #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems == [URLQueryItem(name: "commentIds", value: "7,8")])
        #expect(try await run("jira_comment_reactions", ["comment_ids": ["7", "8"]])["reactions"]?[0]?["emoji_id"] == "2705")
    }

    @Test func readersFlagStaleDataAndOfflineKeepsTheCopy() async throws {
        defer { sandbox.cleanUp() }
        serve(["/rest/api/3/issue/KAN-12": Self.issue])
        _ = try await fetch("jira.issue", ["key": "KAN-12"])
        clock.now += 16 * 60
        let stale = try await run("jira_issue", ["key": "KAN-12"])
        #expect(stale["stale"] == true && stale["summary"] == "Fix login")
        #expect(stale["refresh"] == ["fetcher": "jira.issue", "input": ["key": "KAN-12"]])
        // Offline: the fetch says so; the stored copy is still read.
        serve(["/rest/api/3/issue/KAN-12": "{}"], status: 503)
        await #expect(throws: (any Error).self) { _ = try await fetch("jira.issue", ["key": "KAN-12"]) }
        #expect(try await run("jira_issue", ["key": "KAN-12"])["summary"] == "Fix login")
    }

    @Test func recordsFromEarlierVersionsAreDropped() async throws {
        defer { sandbox.cleanUp() }
        // 1.7 kept a page under its id and each search hit on its own; its searches had today's shape.
        let search = SyncedRecord(kind: "jira.search", scope: site, key: (["jql": "project = KAN"] as JSONValue).queryKey,
                                  value: ["input": ["jql": "project = KAN"], "data": [["key": "KAN-1"]]], source: "atlassian", updatedAt: clock.now)
        mirror.upsert([SyncedRecord(kind: "confluence.page", scope: site, key: "77", value: ["id": "77", "title": "Old"], source: "atlassian", updatedAt: clock.now),
                       SyncedRecord(kind: "jira.hit", scope: site, key: "KAN-1", value: ["key": "KAN-1"], source: "atlassian", updatedAt: clock.now), search])
        atlassian.dropRetiredRecords()
        #expect(mirror.records(kind: "confluence.page", scope: site).isEmpty && mirror.records(kind: "jira.hit", scope: site).isEmpty)
        #expect(try await run("confluence_get_page", ["id": "77"])["fetched"] == false)
        #expect(try await run("jira_jql_search", ["jql": "project = KAN"])["items"] == [["key": "KAN-1"]])
    }

    @Test func inputsAreChecked() async throws {
        defer { sandbox.cleanUp() }
        await #expect(throws: ToolError("Issue key should look like KAN-1234.")) { _ = try await run("jira_issue", ["key": "not a key"]) }
        await #expect(throws: ToolError("Page id should be letters and digits, like 123456.")) { _ = try await fetch("confluence.page", ["id": "../../x"]) }
        await #expect(throws: ToolError("Give jql.")) { _ = try await run("jira_jql_search", ["jql": "  "]) }
        await #expect(throws: ToolError("Issue id should be digits, like 10042.")) { _ = try await fetch("jira.development", ["issue_id": "KAN-12"]) }
        let badIDs = ToolError("Comment ids should be 1 to 100 ids of digits, like [\"10001\", \"10002\"].")
        await #expect(throws: badIDs) { _ = try await fetch("jira.reactions", ["comment_ids": ["1,2&x=3"]]) }
        await #expect(throws: badIDs) { _ = try await fetch("jira.reactions", ["comment_ids": []]) }
        await #expect(throws: badIDs) { _ = try await run("jira_comment_reactions", ["comment_ids": .array((1...101).map { .string("\($0)") })]) }
        // Same issue, however it's written: one record.
        serve(["/rest/api/3/issue/KAN-12": Self.issue])
        _ = try await fetch("jira.issue", ["key": " kan-12 "])
        #expect(try await run("jira_issue", ["key": "KAN-12", "fresh": true])["summary"] == "Fix login")
    }

    @Test func searchesAreSearchableOfflineAndExpireAfterADay() async throws {
        defer { sandbox.cleanUp() }
        serve(["/rest/api/3/search/jql": Self.search])
        _ = try await fetch("jira.search", ["jql": "project = KAN"])
        let cached = try await run("atlassian_cached", ["text": "leaked"])
        #expect(cached[0]?["key"] == "KAN-1" && cached[0]?["kind"] == "jira.search" && cached[0]?["status"] == "To Do")
        #expect(try await run("atlassian_cached", ["text": "nothing like it"]) == [])

        clock.now += 2 * 86_400
        _ = try await fetch("jira.search", ["jql": "project = WEB"])
        #expect(mirror.records(kind: "jira.search", scope: site).map { $0.value["input"]?["jql"] } == ["project = WEB"])

        #expect(atlassian.cachedCount("jira.search") == 1)
        atlassian.clearCache()
        #expect(atlassian.cachedCount("jira.search") == 0)
    }

    @Test func theScheduleKeepsYourIssuesFetched() async throws {
        defer { sandbox.cleanUp() }
        serve(["/rest/api/3/search/jql": Self.search, "/rest/api/3/myself": #"{"displayName":"Ada"}"#])
        let dash = try TestHost([atlassian])
        dash.start([atlassian])
        let schedule = atlassian.schedule
        schedule.stop()
        #expect(schedule.items.filter { schedule.isOn($0) }.map(\.fetcher) == ["jira.my_issues"])
        await schedule.runDue()
        #expect(schedule.status["mine"]?.fetched == 1 && schedule.status["mine"]?.error == nil)
        #expect(try await dash.runTool("jira_myself_issues", [:])?["items"]?[0]?["key"] == "KAN-1")
        #expect(schedule.due.isEmpty)

        let bare = Sandbox()
        defer { bare.cleanUp() }
        let unset = bare.integration()
        let other = try TestHost([unset])
        other.start([unset])
        unset.schedule.stop()
        await unset.schedule.runNow()
        #expect(unset.schedule.status["mine"]?.error == "Add your site, email and API token first.")
    }

    @Test func fetchersNeedTheSite() async throws {
        let bare = Sandbox()
        defer { bare.cleanUp(); sandbox.cleanUp() }
        let atlassian = bare.integration()
        atlassian.mirror = MemorySyncedStore()
        await #expect(throws: ToolError("Set your Atlassian site (https://your-team.atlassian.net) in Settings › Atlassian.")) {
            _ = try await #require(atlassian.fetchers.first { $0.name == "jira.my_issues" }).fetch([:])
        }
        // Readers don't.
        #expect(try await #require(atlassian.tools.first { $0.name == "jira_myself_issues" }).run([:])["fetched"] == false)
    }

    @Test func storageBecomesMarkdown() {
        defer { sandbox.cleanUp() }
        let html = """
            <h2>Restart</h2><p>Run <code>make up</code> then <strong>check</strong> <a href="https://x.dev/logs">logs</a>.</p>\
            <ol><li><p>First</p></li><li>Second<ul><li>nested</li></ul></li></ol>\
            <table><tbody><tr><th>Env</th><th>URL</th></tr><tr><td>qa</td><td>q.dev</td></tr></tbody></table>\
            <ac:structured-macro ac:name="code"><ac:parameter ac:name="language">bash</ac:parameter><ac:plain-text-body><![CDATA[kubectl get pods <x>]]></ac:plain-text-body></ac:structured-macro>\
            <ac:structured-macro ac:name="warning"><ac:rich-text-body><p>Prod only</p></ac:rich-text-body></ac:structured-macro>\
            <p>See <ac:link><ri:page ri:content-title="Deploys" /></ac:link> &amp; more.</p>
            """
        let markdown = AtlassianFormats.markdown(fromStorage: html)
        #expect(markdown.contains("## Restart"))
        #expect(markdown.contains("Run `make up` then **check** [logs](https://x.dev/logs)."))
        #expect(markdown.contains("1. First\n1. Second\n  - nested"))
        #expect(markdown.contains("| Env | URL |\n| --- | --- |\n| qa | q.dev |"))
        #expect(markdown.contains("```bash\nkubectl get pods <x>\n```"))
        #expect(markdown.contains("> **Warning:** Prod only"))
        #expect(markdown.contains("See [[Deploys]] & more."))
    }

    @Test func fetchedDataIsQueryable() async throws {
        defer { sandbox.cleanUp() }
        serve(["/rest/api/3/issue/KAN-12": Self.issue,
               "/rest/api/3/search/jql": #"{"issues":[{"key":"KAN-99","fields":{"summary":"Other","status":{"name":"To Do"}}},{"key":"KAN-12","fields":{}}]}"#])
        _ = try await fetch("jira.search", ["jql": "project = KAN"])
        clock.now += 3600
        _ = try await fetch("jira.issue", ["key": "KAN-12"])

        let engine = QueryEngine(datasets: atlassian.datasets)
        let rows = try await engine.run("from jira_cache | sort key | select key, full, priority, stale").rows
        #expect(rows == [["key": "KAN-12", "full": true, "priority": "High", "stale": false], ["key": "KAN-99", "full": false, "priority": .null, "stale": true]])
        #expect(try await engine.run("from confluence").rows.isEmpty)
    }

    // MARK: No network for Dashii and agents

    @Test func noToolDashiiGetsCallsTheSite() async throws {
        defer { sandbox.cleanUp() }
        let values: [String: JSONValue] = ["id": "12345", "key": "KAN-12", "query": "deploy", "jql": "project = KAN", "board": 7, "issue_id": "10042",
                                       "comment_ids": ["10001"]]
        #expect(await NetworkSentinel.requests(running: atlassian.tools, values: values) == [])
        // With data stored, the readers still only read.
        serve(Self.cases.reduce(into: [:]) { routes, c in routes.merge(c.routes) { first, _ in first } })
        for c in Self.cases { _ = try await fetch(c.fetcher, c.input) }
        #expect(await NetworkSentinel.requests(running: atlassian.tools, values: values) == [])
    }

    @Test func toolsFetchersAndVerbsLineUp() {
        defer { sandbox.cleanUp() }
        let readers = atlassian.tools.filter(\.isForDashii).map(\.name)
        #expect(readers == atlassian.tools.map(\.name) && atlassian.tools.allSatisfy { !$0.requiresApproval && !$0.writesRemotely })
        #expect(atlassian.fetchers.map(\.name) == atlassian.resources.map(\.fetcher) + ["confluence.pages"])
        #expect(atlassian.resources.allSatisfy { AtlassianIntegration.cacheKinds.map(\.kind).contains($0.kind) })
        // The DashQL verbs still name tools Dashii gets.
        #expect(atlassian.verbs.allSatisfy { readers.contains($0.tool) })
    }
}
