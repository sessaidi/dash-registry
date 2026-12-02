import DashKit
import DashKitUI
import Foundation
import Ingestor

/// What Dashii gets from Jira and Confluence: readers of what Dash fetched (see `resources`), and
/// `atlassian_cached` to search everything stored. All read Dash's mirror; none goes online.
extension AtlassianIntegration {
    private struct CachedInput: Decodable { let kind: String?; let text: String?; let limit: Int? }

    nonisolated static let maxText = 60_000

    nonisolated static func validPageID(_ id: String) -> Bool { !id.isEmpty && id.allSatisfy { $0.isLetter || $0.isNumber } }
    nonisolated static func validIssueKey(_ key: String) -> Bool { key.wholeMatch(of: /[A-Z][A-Z0-9_]+-[0-9]+/) != nil }

    var siteBase: String { siteURL?.absoluteString ?? "" }

    nonisolated static func cut(_ text: String) -> String {
        text.count > maxText ? String(text.prefix(maxText)) + "\n[truncated]" : text
    }

    var tools: [DashiiTool] { readers + [cacheTool] }

    // MARK: Jira

    static let issueFields = "summary,status,assignee,reporter,priority,issuetype,description,created,updated,labels,components,fixVersions,parent,subtasks,issuelinks,comment,statuscategorychangedate"
    static let hitFields = "summary,status,assignee,priority,issuetype,updated,labels,statuscategorychangedate,parent"

    /// An issue in a list (searches, a board): what a board shows. `in_status_since` is Jira's
    /// `statuscategorychangedate`, when the issue entered its status category (a move between
    /// two statuses of one category doesn't reset it): how long a card has sat in its column.
    static func hitMapper(site: String) -> IngestMapper {
        IngestMapper([
            "id": "id", "key": "key", "summary": "fields.summary", "status": "fields.status.name", "status_id": "fields.status.id",
            "status_category": "fields.status.statusCategory.key", "type": "fields.issuetype.name", "priority": "fields.priority.name",
            "assignee": "fields.assignee.displayName", "labels": .path("fields.labels", or: []), "updated": "fields.updated",
            "in_status_since": "fields.statuscategorychangedate",
            "parent": .compute { $0["fields"]?["parent"].map(parentSummary) ?? .null },
            "url": .compute { .string(site + "/browse/" + $0.string("key")) },
        ])
    }

    /// One issue read in full.
    static func issueMapper(site: String) -> IngestMapper {
        hitMapper(site: site).adding([
            "reporter": "fields.reporter.displayName", "created": "fields.created",
            "description": .compute { .string(cut(AtlassianFormats.text(fromADF: $0["fields"]?["description"]))) },
            "components": "fields.components[].name", "fix_versions": "fields.fixVersions[].name",
            "subtasks": .list("fields.subtasks", IngestMapper(["key": "key", "summary": "fields.summary", "status": "fields.status.name"])),
            "links": .compute { issue in
                .array((issue["fields"]?["issuelinks"]?.array ?? []).compactMap { link in
                    let outward = link["outwardIssue"] != nil
                    guard let other = link["outwardIssue"] ?? link["inwardIssue"] else { return nil }
                    return ["relation": (outward ? link["type"]?["outward"] : link["type"]?["inward"]) ?? .null,
                            "key": other["key"] ?? .null, "summary": other["fields"]?["summary"] ?? .null,
                            "status": other["fields"]?["status"]?["name"] ?? .null]
                })
            },
            "comment_count": "fields.comment.total",
            "latest_comments": .compute { issue in
                .array((issue["fields"]?["comment"]?["comments"]?.array ?? []).suffix(10).reversed().map { commentMapper.map($0) })
            },
        ])
    }

    static var commentMapper: IngestMapper {
        IngestMapper([
            "id": "id", "author": "author.displayName", "author_id": "author.accountId", "created": "created",
            "text": .compute { comment in
                let text = AtlassianFormats.text(fromADF: comment["body"])
                return .string(text.count > 4000 ? String(text.prefix(4000)) + "…" : text)
            },
        ])
    }

    // MARK: Offline lookup

    private var cacheTool: DashiiTool {
        DashiiTool(
            name: "atlassian_cached",
            description: "What's already stored from Jira and Confluence on this Mac (pages and issues read before, the issues and pages in searches, lists), searchable by text, without going online. Use it when offline or to find something read earlier.",
            properties: ["kind": JSONSchema.string("Only this kind.", enum: Self.cacheKinds.map(\.kind)),
                         "text": JSONSchema.string("Words to look for (title, key, summary, body)."),
                         "limit": JSONSchema.integer("How many (default 20, at most 100).")]
        ) { [weak self] input in
            guard let self else { return nil }
            let request = try input.toolInput(CachedInput.self)
            let kinds = request.kind.map { [$0] } ?? Self.cacheKinds.map(\.kind)
            let words = (request.text ?? "").lowercased().split(separator: " ").map(String.init)
            let found = kinds.flatMap(storedItems)
                .filter { entry in
                    guard !words.isEmpty else { return true }
                    let haystack = (entry.key + " " + entry.item.jsonString()).lowercased()
                    return words.allSatisfy(haystack.contains)
                }
                .sorted { $0.syncedAt > $1.syncedAt }
                .prefix(min(max(request.limit ?? 20, 1), 100))
            return .array(found.map { entry in
                ["kind": .string(entry.kind), "key": .string(entry.key),
                 "title": entry.item["title"] ?? entry.item["summary"] ?? entry.item["name"] ?? .null, "status": entry.item["status"] ?? .null,
                 "url": entry.item["url"] ?? .null, "synced_at": .string(entry.syncedAt.formatted(.iso8601))]
            })
        }
    }

    /// Every issue, page or list stored under a kind, newest copy first: the items of lists and
    /// searches one by one, keyed by issue key or page id.
    func storedItems(_ kind: String) -> [(kind: String, key: String, item: JSONValue, syncedAt: Date)] {
        var seen = Set<String>()
        return (mirror?.records(kind: kind, scope: cacheScope) ?? [])
            .sorted { $0.updatedAt > $1.updatedAt }
            .flatMap { record -> [(kind: String, key: String, item: JSONValue, syncedAt: Date)] in
                let data = record.value["data"] ?? record.value
                let items = data.array ?? data["issues"]?.array ?? [data]
                return items.map { item in (kind, item["key"]?.string ?? item["id"]?.string ?? record.key, item, record.updatedAt) }
            }
            .filter { seen.insert($0.key).inserted }
    }
}
