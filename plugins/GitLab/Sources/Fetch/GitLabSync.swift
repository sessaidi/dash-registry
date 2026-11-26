import DashKit
import Foundation
import Ingestor

/// What GitLab keeps fetched in the background (Settings › GitLab).
extension GitLabIntegration {
    var syncItems: [IngestSyncItem] {
        [
            IngestSyncItem(id: "merge_requests", title: "Open merge requests", detail: "Of every watched project.",
                           fetcher: "gitlab.merge_requests", defaultMinutes: 5) { [weak self] in self?.projects.isEmpty == false ? [[:]] : [] },
            IngestSyncItem(id: "assigned", title: "Merge requests assigned to you", detail: "Across the instance.",
                           fetcher: "gitlab.merge_requests", defaultMinutes: 10, defaultOn: false) { [["scope": "assigned_to_me"]] },
            IngestSyncItem(id: "tags", title: "Tags", detail: "Of each watched project, for release timelines.",
                           fetcher: "gitlab.tags", defaultMinutes: 60, defaultOn: false) { [weak self] in
                (self?.projects ?? []).map { ["repo": .string($0)] }
            },
        ]
    }

    /// Why the schedule can't fetch now.
    var syncBlocked: String? {
        guard hasToken else { return "Add a token first." }
        guard connection != nil else { return "The instance must be an https URL." }
        if let until = IngestRateLimit.pausedUntil(service: Self.service, scope: storeScope, now: now()) {
            return "GitLab's rate limit is used up until \(until.formatted(date: .omitted, time: .shortened))."
        }
        return nil
    }
}
