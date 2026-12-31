import DashKit
import Foundation
import Ingestor

/// Confluence pages through its v2 API. Atlassian is removing the v1 content endpoints (they
/// answer 410), which gave a page with its space, breadcrumb and author's name in one call; v2
/// gives their ids, so each is read on its own. Searching stays on v1: v2 has no search.
extension AtlassianIntegration {
    /// What a breadcrumb can hold besides pages, and where v2 keeps each.
    nonisolated static let containerPaths = ["folder": "folders", "whiteboard": "whiteboards", "database": "databases", "embed": "embeds"]

    /// A page as `confluence_get_page` shows it. Its space, breadcrumb and author are extras: the
    /// page is still returned when one of them can't be read (null then, never a guess).
    func fetchPage(_ input: JSONValue) async throws -> JSONValue {
        let page = try await pageContent(input["id"]?.string ?? "")
        let space = try await pageSpace(page)
        return ["id": page["id"] ?? .null, "title": page["title"] ?? .null,
                "space": ["key": space["key"] ?? .null, "name": space["name"] ?? .null],
                "version": page["version"]?["number"] ?? .null, "updated": page["version"]?["createdAt"] ?? .null,
                "updated_by": try await authorName(page["version"]?["authorId"]?.string),
                "url": .string(siteBase + "/wiki" + (page["_links"]?["webui"]?.string ?? "")),
                "labels": Self.labels(page), "ancestors": try await ancestors(of: page),
                "markdown": .string(Self.cut(AtlassianFormats.markdown(fromStorage: page["body"]?["storage"]?["value"]?.string ?? "")))]
    }

    /// The page with its text and labels, as v2 answers it. v2 keeps blog posts apart (v1 read
    /// both by id), so an id that isn't a page's is tried as a post's.
    func pageContent(_ id: String) async throws -> JSONValue {
        let query = [URLQueryItem(name: "body-format", value: "storage"), URLQueryItem(name: "include-labels", value: "true")]
        do {
            return try await get("/wiki/api/v2/pages/\(id)", query: query)
        } catch let missing as HTTPError where missing.status == 404 {
            do {
                return try await get("/wiki/api/v2/blogposts/\(id)", query: query)
            } catch let error as HTTPError where error.status == 404 {
                throw missing
            }
        }
    }

    /// The key and name of the page's space; the key alone, from the page's link, when the space can't be read.
    func pageSpace(_ page: JSONValue) async throws -> JSONValue {
        var space: JSONValue = [:]
        if let id = page["spaceId"]?.string, Self.validPageID(id) {
            space = try await ingestClient.fetch(IngestRoute("/wiki/api/v2/spaces/{space}", optional: true), input: ["space": .string(id)])
        }
        let parts = (page["_links"]?["webui"]?.string ?? "").split(separator: "/")
        let linked = parts.count > 1 && parts[0] == "spaces" ? JSONValue.string(String(parts[1])) : .null
        return ["key": space["key"] ?? linked, "name": space["name"] ?? .null]
    }

    /// The breadcrumb, from the top: v2 lists ids only, so the pages' titles come from one more
    /// call, and each folder's from its own. Null when it can't be read (a blog post has none).
    private func ancestors(of page: JSONValue) async throws -> JSONValue {
        guard let id = page["id"]?.string, page["parentId"]?.string != nil else { return [] }
        let client = try ingestClient
        let answer = try await client.fetch(IngestRoute("/wiki/api/v2/pages/{id}/ancestors", query: ["limit": "250"], optional: true), input: ["id": .string(id)])
        guard let found = answer["results"]?.array else { return .null }
        let above = found.compactMap { item in
            item["id"]?.string.flatMap { Self.validPageID($0) ? (id: $0, type: item["type"]?.string ?? "page") : nil }
        }
        var titles: [String: JSONValue] = [:]
        let pages = above.filter { $0.type == "page" }.map(\.id)
        if !pages.isEmpty {
            let ids = pages.map { "id=" + $0 }.joined(separator: "&")
            let named = try await client.fetch(IngestRoute("/wiki/api/v2/pages?limit=250&" + ids, optional: true), input: [:])
            for item in named["results"]?.array ?? [] { titles[item["id"]?.string ?? ""] = item["title"] }
        }
        for item in above {
            guard let path = Self.containerPaths[item.type] else { continue }
            titles[item.id] = try await client.fetch(IngestRoute("/wiki/api/v2/\(path)/{id}", optional: true), input: ["id": .string(item.id)])["title"]
        }
        return .array(above.map { ["id": .string($0.id), "title": titles[$0.id] ?? .null] })
    }

    /// Who an account id is. v2 has no GET for it; Jira, on the same site, does.
    private func authorName(_ account: String?) async throws -> JSONValue {
        guard let account, !account.isEmpty else { return .null }
        let route = IngestRoute("/rest/api/3/user", query: ["accountId": .input("account")], optional: true)
        return try await ingestClient.fetch(route, input: ["account": .string(account)])["displayName"] ?? .null
    }

    nonisolated static func labels(_ page: JSONValue) -> JSONValue {
        .array((page["labels"]?["results"]?.array ?? []).compactMap { $0["name"] })
    }
}
