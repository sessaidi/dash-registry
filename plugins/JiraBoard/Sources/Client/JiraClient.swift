import DashKit
import Foundation

/// Jira Cloud REST client over the `atlassian` integration's connection, for what the user does
/// (comment, move, react). Everything Jira Board reads, the issue sheet included, comes through
/// the Atlassian integration's fetchers into Dash's database (`JiraBoardFeature.fromAtlassian`).
struct JiraClient: Sendable {
    let connection: IntegrationConnection
    var site: URL { connection.baseURL }

    init(connection: IntegrationConnection) {
        self.connection = connection
    }

    struct Issue: Sendable, Equatable {
        /// Jira's numeric id (the development panel is looked up by it).
        var id: String = ""
        let key: String
        let summary: String
        let statusID: String
        let statusName: String
        let statusCategory: String
        let assignee: String?
        let priority: String?
        let issueType: String?
        let updated: Date?
        let labels: [String]

        init(json: JSONValue) {
            let fields = json["fields"] ?? .null
            id = json["id"]?.string ?? ""
            key = json["key"]?.string ?? ""
            summary = fields["summary"]?.string ?? ""
            statusID = fields["status"]?["id"]?.string ?? ""
            statusName = fields["status"]?["name"]?.string ?? ""
            statusCategory = fields["status"]?["statusCategory"]?["key"]?.string ?? ""
            assignee = fields["assignee"]?["displayName"]?.string
            priority = fields["priority"]?["name"]?.string
            issueType = fields["issuetype"]?["name"]?.string
            updated = ISO8601DateFormatter.date(fields["updated"]?.string)
            labels = fields["labels"]?.array?.compactMap(\.string) ?? []
        }

        /// An issue as the Atlassian integration's readers give it (`jira_jql_search`, `jira_board`).
        init(item: JSONValue) {
            id = item["id"]?.string ?? ""
            key = item["key"]?.string ?? ""
            summary = item["summary"]?.string ?? ""
            statusID = item["status_id"]?.string ?? ""
            statusName = item["status"]?.string ?? ""
            statusCategory = item["status_category"]?.string ?? ""
            assignee = item["assignee"]?.string
            priority = item["priority"]?.string
            issueType = item["type"]?.string
            updated = ISO8601DateFormatter.date(item["updated"]?.string)
            labels = item["labels"]?.array?.compactMap(\.string) ?? []
        }
    }

    struct Column: Sendable, Hashable, Codable {
        let name: String
        let statusIDs: [String]
    }

    private func url(_ path: String, query: [URLQueryItem] = []) -> URL {
        var components = URLComponents(url: site.appending(path: path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        return components.url!
    }

    private func send(_ path: String, method: String = "GET", query: [URLQueryItem] = [], body: JSONValue? = nil) async throws -> JSONValue {
        let request = try HTTP.request(url(path, query: query), method: method, body: body, headers: ["Accept": "application/json"])
        let (data, _) = try await connection.send(request, service: "Jira")
        return data.isEmpty ? .null : try JSONValue.parse(data)
    }

    func browseURL(_ key: String) -> URL { site.appending(path: "browse/\(key)") }

    struct BoardInfo: Sendable, Hashable, Identifiable {
        let id: Int
        let name: String
        let type: String
        let project: String
    }

    /// A workflow move, as Atlassian's `jira_issue_transitions` gives it.
    struct Transition: Sendable, Hashable, Identifiable {
        let id: String
        let name: String
        /// The status it leads to.
        var to: String?

        init(id: String, name: String, to: String? = nil) {
            self.id = id
            self.name = name
            self.to = to
        }

        init?(item: JSONValue) {
            guard let id = item["id"]?.string, let name = item["name"]?.string else { return nil }
            self.init(id: id, name: name, to: item["to"]?["name"]?.string)
        }
    }

    func transition(_ key: String, to transitionID: String) async throws {
        _ = try await send("rest/api/3/issue/\(key)/transitions", method: "POST", body: ["transition": ["id": .string(transitionID)]])
    }

    func comment(_ key: String, text: String) async throws {
        try await comment(key, document: Self.document(text))
    }

    /// Posts a comment written as Atlassian Document Format (a reply with a mention and a quote).
    func comment(_ key: String, document: JSONValue) async throws {
        _ = try await send("rest/api/3/issue/\(key)/comment", method: "POST", body: ["body": document])
    }

    func editComment(_ key: String, id: String, text: String) async throws {
        _ = try await send("rest/api/3/issue/\(key)/comment/\(id)", method: "PUT", body: ["body": Self.document(text)])
    }

    func deleteComment(_ key: String, id: String) async throws {
        _ = try await send("rest/api/3/issue/\(key)/comment/\(id)", method: "DELETE")
    }

    /// A reaction on a comment: an emoji (Atlassian's id is the Unicode code point in hex), how
    /// many people chose it, and whether the user did.
    struct Reaction: Sendable, Hashable {
        let emojiID: String
        var count: Int
        var mine: Bool
        var emoji: String { Self.emoji(emojiID) }

        static func emoji(_ id: String) -> String {
            String(String.UnicodeScalarView(id.split(separator: "-").compactMap { UInt32($0, radix: 16).flatMap(Unicode.Scalar.init) }))
        }

        static let choices = ["1f44d", "1f44f", "1f525", "2764", "1f604", "1f440", "2705", "1f64f"]
    }

    func react(commentID: String, emojiID: String) async throws {
        _ = try await send("rest/reactions/1.0/reactions", method: "POST", body: ["commentId": .string(commentID), "emojiId": .string(emojiID)])
    }

    func unreact(commentID: String, emojiID: String) async throws {
        _ = try await send("rest/reactions/1.0/reactions/\(commentID)/\(emojiID)", method: "DELETE")
    }

    /// Plain text as a document: one paragraph per blank-line-separated block, lines kept.
    static func document(_ text: String) -> JSONValue {
        let paragraphs: [JSONValue] = text.components(separatedBy: "\n\n").map { paragraph in
            let lines = paragraph.components(separatedBy: "\n")
            var content: [JSONValue] = []
            for (index, line) in lines.enumerated() {
                if index > 0 { content.append(["type": "hardBreak"]) }
                if !line.isEmpty { content.append(["type": "text", "text": .string(line)]) }
            }
            return ["type": "paragraph", "content": .array(content)]
        }
        return ["type": "doc", "version": 1, "content": .array(paragraphs)]
    }

    /// A reply: the quoted start of the comment (when it has text), then a mention of its author
    /// and the text, with its paragraphs and line breaks.
    static func reply(to authorID: String, name: String, quoting quote: String, text: String) -> JSONValue {
        let excerpt = quote.count > 240 ? String(quote.prefix(240)) + "…" : quote
        let mention: [JSONValue] = authorID.isEmpty
            ? [["type": "text", "text": .string("@\(name) ")]]
            : [["type": "mention", "attrs": ["id": .string(authorID), "text": .string("@\(name)")]], ["type": "text", "text": " "]]
        var paragraphs = document(text)["content"]?.array ?? []
        if paragraphs.isEmpty { paragraphs = [["type": "paragraph", "content": []]] }
        paragraphs[0] = ["type": "paragraph", "content": .array(mention + (paragraphs[0]["content"]?.array ?? []))]
        // Jira refuses empty text nodes: a comment with no text (an image, a card) isn't quoted.
        let quoteBlock: [JSONValue] = excerpt.isEmpty ? []
            : [["type": "blockquote", "content": [["type": "paragraph", "content": [["type": "text", "text": .string(excerpt)]]]]]]
        return ["type": "doc", "version": 1, "content": .array(quoteBlock + paragraphs)]
    }

    /// True when a document is only paragraphs of unformatted text and line breaks: editing it as
    /// plain text and saving it with `document(_:)` loses nothing.
    static func isPlainText(_ node: JSONValue?) -> Bool {
        guard let node else { return true }
        if node.string != nil { return true }
        switch node["type"]?.string {
        case "doc", "paragraph": break
        case "hardBreak": return true
        case "text": return (node["marks"]?.array ?? []).isEmpty
        default: return false
        }
        return (node["content"]?.array ?? []).allSatisfy(isPlainText)
    }

    /// Flattens Atlassian Document Format to plain text.
    static func plainText(_ node: JSONValue?) -> String {
        guard let node else { return "" }
        if let text = node.string { return text }
        var output = ""
        func walk(_ node: JSONValue) {
            switch node["type"]?.string {
            case "text": output += node["text"]?.string ?? ""
            case "hardBreak": output += "\n"
            case "mention": output += node["attrs"]?["text"]?.string ?? ""
            case "listItem": output += "• "
            default: break
            }
            for child in node["content"]?.array ?? [] { walk(child) }
            if ["paragraph", "heading", "listItem", "codeBlock", "blockquote"].contains(node["type"]?.string ?? "") { output += "\n" }
        }
        walk(node)
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension JiraClient.Column {
    /// A column as `jira_board` gives it.
    init(item: JSONValue) {
        self.init(name: item["name"]?.string ?? "", statusIDs: item["status_ids"]?.array?.compactMap(\.string) ?? [])
    }
}

extension JiraClient.BoardInfo {
    /// A board as `jira_boards` gives it.
    init?(item: JSONValue) {
        guard let id = item["id"]?.int else { return nil }
        self.init(id: id, name: item["name"]?.string ?? "Board \(id)", type: item["type"]?.string ?? "", project: item["project"]?.string ?? "")
    }
}
