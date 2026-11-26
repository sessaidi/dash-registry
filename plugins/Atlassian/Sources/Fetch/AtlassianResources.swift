import DashKit
import Foundation
import Ingestor

/// Something Dash can fetch from Jira or Confluence and read back: the fetcher calls the site and
/// stores the compact answer; the reader (same input) returns it with its freshness, or says to
/// fetch first. Each is a route Ingestor fetches and maps itself.
struct AtlassianResource {
    enum Source {
        case route(IngestRoute)
    }

    /// The fetcher's name, also the stored kind: "confluence.page", "jira.issue".
    let fetcher: String
    /// The Dashii tool that reads it.
    let reader: String
    /// What it is, for Dashii (the fetcher's summary and the reader's description).
    let summary: String
    let properties: [String: JSONValue]
    var required: [String] = []
    /// Answers to a query (searches, lists by name): dropped a day later, when their kind is fetched again.
    var queryShaped = false
    let source: Source

    var kind: String { fetcher }
}

extension AtlassianIntegration {
    /// Everything the Atlassian tools used to read online, now fetched into Dash and read there.
    var resources: [AtlassianResource] {
        let site = siteBase
        let pageID = JSONSchema.string("Page id.")
        let issueKey = JSONSchema.string("Issue key, e.g. KAN-1234.")
        let wiki: (String) -> IngestField = { path in .compute { .string(site + "/wiki" + $0.string(path)) } }
        let hits = Self.hitMapper(site: site)
        return [
            // MARK: Confluence
            AtlassianResource(
                fetcher: "confluence.search", reader: "confluence_search",
                summary: "Confluence pages matching some words (CQL siteSearch): id, title, space, excerpt and link. For docs, runbooks, designs or decisions that might be written down.",
                properties: ["query": JSONSchema.string("Words to search for."), "space": JSONSchema.string("Optional space key to search in."),
                             "limit": JSONSchema.integer("How many (default 15, at most 50).")],
                required: ["query"], queryShaped: true,
                source: .route(IngestRoute("/wiki/rest/api/search", query: ["cql": .compute(Self.searchCQL), "limit": .compute { String(Self.limit($0, 15, 50)) }],
                                           items: "results", map: IngestMapper([
                                               "id": "content.id", "title": "content.title|title", "space": "resultGlobalContainer.title",
                                               "excerpt": "excerpt", "url": wiki("url"),
                                           ])))),
            AtlassianResource(
                fetcher: "confluence.page", reader: "confluence_get_page",
                summary: "A Confluence page by id (from confluence_search): title, space, version, last update, labels, ancestors (breadcrumb) and the body as Markdown (cut at 60,000 characters).",
                properties: ["id": pageID], required: ["id"],
                source: .route(IngestRoute("/wiki/rest/api/content/{id}", query: ["expand": "body.storage,version,space,ancestors,metadata.labels"],
                                           map: IngestMapper([
                                               "id": "id", "title": "title",
                                               "space": .compute { ["key": $0["space"]?["key"] ?? .null, "name": $0["space"]?["name"] ?? .null] },
                                               "version": "version.number", "updated": "version.when", "updated_by": "version.by.displayName",
                                               "url": wiki("_links.webui"), "labels": .path("metadata.labels.results[].name", or: []),
                                               "ancestors": .list("ancestors", IngestMapper(["id": "id", "title": "title"])),
                                               "markdown": .compute { .string(Self.cut(AtlassianFormats.markdown(fromStorage: $0.string("body.storage.value")))) },
                                           ])))),
            AtlassianResource(
                fetcher: "confluence.children", reader: "confluence_page_children",
                summary: "The child pages of a Confluence page (id, title), e.g. to walk a runbook section.",
                properties: ["id": JSONSchema.string("Parent page id.")], required: ["id"],
                source: .route(IngestRoute("/wiki/rest/api/content/{id}/child/page", query: ["limit": "100"], map: IngestMapper([
                    "page_id": IngestField { _, input in input["id"] },
                    "children": .list("results", IngestMapper(["id": "id", "title": "title", "url": wiki("_links.webui")])),
                ])))),
            AtlassianResource(
                fetcher: "confluence.attachments", reader: "confluence_page_attachments",
                summary: "Attachments of a Confluence page: file name, type, size, last update and download link (metadata only, files aren't downloaded).",
                properties: ["id": pageID], required: ["id"],
                source: .route(IngestRoute("/wiki/rest/api/content/{id}/child/attachment", query: ["limit": "100", "expand": "version"], map: IngestMapper([
                    "page_id": IngestField { _, input in input["id"] },
                    "attachments": .list("results", IngestMapper([
                        "title": "title", "media_type": "metadata.mediaType|extensions.mediaType", "size": "extensions.fileSize",
                        "updated": "version.when", "download": wiki("_links.download"),
                    ])),
                ])))),
            AtlassianResource(
                fetcher: "confluence.spaces", reader: "confluence_spaces",
                summary: "Confluence spaces (key, name, type), to know where to search.",
                properties: [:],
                source: .route(IngestRoute("/wiki/rest/api/space", query: ["limit": "250"], map: IngestMapper([
                    "spaces": .list("results", IngestMapper(["key": "key", "name": "name", "type": "type"])),
                ])))),
            // MARK: Jira
            AtlassianResource(
                fetcher: "jira.my_issues", reader: "jira_myself_issues",
                summary: "The open Jira issues assigned to the signed-in user (not Done), most recently updated first, up to 50: key, summary, status, type, priority and url.",
                properties: [:],
                source: .route(IngestRoute("/rest/api/3/search/jql", query: ["jql": .value(Self.myIssuesJQL), "fields": .value(Self.hitFields), "maxResults": "50"],
                                           items: "issues", map: hits))),
            AtlassianResource(
                fetcher: "jira.search", reader: "jira_jql_search",
                summary: "Jira issues matching a JQL query (read-only), e.g. project = KAN AND status = \"In Progress\" ORDER BY updated DESC: key, summary, status, type, priority, assignee, updated and url, up to 50.",
                properties: ["jql": JSONSchema.string("JQL query."), "limit": JSONSchema.integer("How many (default 25, at most 50).")],
                required: ["jql"], queryShaped: true,
                source: .route(IngestRoute("/rest/api/3/search/jql", query: ["jql": .input("jql"), "fields": .value(Self.hitFields),
                                                                              "maxResults": .compute { String(Self.limit($0, 25, 50)) }],
                                           items: "issues", map: hits))),
            AtlassianResource(
                fetcher: "jira.issue", reader: "jira_issue",
                summary: "A Jira issue by key: summary, status, type, priority, assignee, reporter, description (as text), labels, components, fix versions, parent, subtasks, linked issues and the latest comments.",
                properties: ["key": issueKey], required: ["key"],
                source: .route(IngestRoute("/rest/api/3/issue/{key}", query: ["fields": .value(Self.issueFields)], map: Self.issueMapper(site: site)))),
            AtlassianResource(
                fetcher: "jira.comments", reader: "jira_issue_comments",
                summary: "A Jira issue's comments, newest first (author, date, text).",
                properties: ["key": JSONSchema.string("Issue key."), "limit": JSONSchema.integer("How many (default 20, at most 100).")],
                required: ["key"],
                source: .route(IngestRoute("/rest/api/3/issue/{key}/comment",
                                           query: ["orderBy": "-created", "maxResults": .compute { String(Self.limit($0, 20, 100)) }],
                                           map: IngestMapper([
                                               "key": IngestField { _, input in input["key"] }, "total": "total",
                                               "comments": .list("comments", Self.commentMapper),
                                           ])))),
            AtlassianResource(
                fetcher: "jira.changelog", reader: "jira_issue_changelog",
                summary: "A Jira issue's history: who changed which field from what to what, and when (newest first, up to 50 changes).",
                properties: ["key": JSONSchema.string("Issue key.")], required: ["key"],
                source: .route(IngestRoute("/rest/api/3/issue/{key}/changelog", query: ["maxResults": "50"], map: IngestMapper([
                    "key": IngestField { _, input in input["key"] },
                    "changes": .compute { answer in
                        .array((answer["values"]?.array ?? []).reversed().map { entry in
                            ["author": entry["author"]?["displayName"] ?? .null, "created": entry["created"] ?? .null,
                             "items": .array((entry["items"]?.array ?? []).map { item in
                                 ["field": item["field"] ?? .null, "from": item["fromString"] ?? .null, "to": item["toString"] ?? .null]
                             })]
                        })
                    },
                ])))),
            AtlassianResource(
                fetcher: "jira.projects", reader: "jira_projects",
                summary: "Jira projects (key, name, type, lead).",
                properties: [:],
                source: .route(IngestRoute("/rest/api/3/project/search", query: ["maxResults": "100", "expand": "lead"], map: IngestMapper([
                    "projects": .list("values", IngestMapper(["key": "key", "name": "name", "type": "projectTypeKey", "lead": "lead.displayName"])),
                ])))),
        ]
    }

    /// The CQL for a Confluence search: the words, pages only, optionally in one space.
    nonisolated static func searchCQL(_ input: JSONValue) -> String {
        var cql = "siteSearch ~ \"\((input["query"]?.string ?? "").replacingOccurrences(of: "\"", with: "\\\""))\" AND type = page"
        if let space = input["space"]?.string { cql += " AND space = \"\(space.replacingOccurrences(of: "\"", with: ""))\"" }
        return cql
    }

    /// The input's `limit`, between 1 and `most` (`fallback` when absent).
    nonisolated static func limit(_ input: JSONValue, _ fallback: Int, _ most: Int) -> Int {
        min(max(input["limit"]?.int ?? fallback, 1), most)
    }
}
