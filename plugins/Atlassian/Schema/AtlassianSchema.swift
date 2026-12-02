import DashKit
import Foundation
import Ingestor
import SwiftData

/// Atlassian's Jira tables, in `atlassian.store`. Atlassian fills them from what its fetchers
/// stored (`ingestTables`); the features that depend on Atlassian compile this file too and read
/// them (`IngestDatabase.reading`), so keep it to the models.
enum AtlassianSchema {
    static let name = "atlassian"
    /// Bump when a model changes: features built with another version read through the readers
    /// until they're rebuilt with this file.
    static let version = 1
    static var models: [any PersistentModel.Type] { [AtlassianIssue.self, AtlassianBoard.self, AtlassianSprint.self, AtlassianComment.self] }
}

/// A Jira issue as the fetchers last stored it (`jira.my_issues`, `jira.search`, `jira.board`,
/// `jira.issue`), one row per key: the newest copy wins, so `points` and `sprintID` are set when
/// that copy came from a board.
@Model
final class AtlassianIssue: IngestRow {
    #Index<AtlassianIssue>([\.rowKey], [\.key], [\.project, \.statusCategory])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var key = ""
    /// The key's project part ("KAN" for KAN-123).
    var project = ""
    var summary = ""
    var status = ""
    var statusID = ""
    /// Jira's category key: "new", "indeterminate" or "done".
    var statusCategory = ""
    var type = ""
    var priority = ""
    var assignee = ""
    var labels: [String] = []
    var updated: Date?
    /// When it entered its current status category.
    var inStatusSince: Date?
    var parentKey = ""
    var parentType = ""
    /// The board's estimate (story points), when the copy came from a board that has one.
    var points: Double?
    /// The active sprint it was in on its board (0: none, or not from a board).
    var sprintID = 0
    var url = ""

    init() {}
}

/// A Jira board Dash fetched (`jira.board`): its columns and how it estimates.
@Model
final class AtlassianBoard: IngestRow {
    #Index<AtlassianBoard>([\.rowKey], [\.boardID])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var boardID = 0
    var name = ""
    /// The columns in order, and the status ids each holds.
    var columnNames: [String] = []
    var columnStatusIDs: [[String]] = []
    var pointsField = ""
    var pointsName = ""

    init() {}
}

/// An active sprint of a fetched board (`jira.board`).
@Model
final class AtlassianSprint: IngestRow {
    #Index<AtlassianSprint>([\.rowKey], [\.boardID])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var sprintID = 0
    var boardID = 0
    var name = ""
    var state = ""
    var start: Date?
    var end: Date?
    var goal = ""

    init() {}
}

/// A comment on a Jira issue (`jira.comments`), newest pages as fetched.
@Model
final class AtlassianComment: IngestRow {
    #Index<AtlassianComment>([\.rowKey], [\.key])

    var rowKey = ""
    var item = ""
    var syncedAt = Date.distantPast
    var key = ""
    var commentID = ""
    var author = ""
    var authorID = ""
    var created: Date?
    var text = ""

    init() {}
}
