import DashKit
import Foundation
import Ingestor
import SwiftData

/// GitHub's tables, read here directly, with the models compiled from GitHub's
/// schema file (`plugins/GitHub/Schema`). Read-only; GitHub alone fills them.
extension PullRequestsFeature {
    /// nil when GitHub doesn't share its database, or its tables are at another version than the ones
    /// this plugin was built with (the readers still answer then).
    var githubDatabase: IngestDatabase? {
        guard let source = host?.reading("github", "mirror", models: GitHubSchema.models, versions: GitHubSchema.version...GitHubSchema.version) else { return nil }
        if let opened = githubDatabaseCache, opened.source === source { return opened.database }
        let database = IngestDatabase(source)
        githubDatabaseCache = (source, database)
        return database
    }

    /// A branch's latest Actions runs, newest first.
    static func branchRuns(repo: String, branch: String, limit: Int = 5) -> FetchDescriptor<GitHubRun> {
        let repo = repo.lowercased()
        var descriptor = FetchDescriptor<GitHubRun>(predicate: #Predicate { $0.repo == repo && $0.branch == branch },
                                                    sortBy: [SortDescriptor(\.started, order: .reverse)])
        descriptor.fetchLimit = limit
        return descriptor
    }
}
