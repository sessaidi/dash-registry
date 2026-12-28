import DashKit
import Foundation
import Ingestor

/// What Google Cloud keeps fetched in the background (Settings › Google Cloud): the projects you
/// can see, and for each watched project its builds, errors, Cloud Run services and GKE clusters.
extension GCPIntegration {
    var syncItems: [IngestSyncItem] {
        let perProject: @MainActor () -> [JSONValue] = { [weak self] in (self?.projects ?? []).map { ["project": .string($0)] } }
        return [
            IngestSyncItem(id: "projects", title: "Projects", detail: "The projects your credentials can see.",
                           fetcher: "gcp.projects", defaultMinutes: 1440),
            IngestSyncItem(id: "builds", title: "Cloud Build builds", detail: "The latest builds of each watched project.",
                           fetcher: "gcp.cloud_builds", defaultMinutes: 10, inputs: perProject),
            IngestSyncItem(id: "errors", title: "Error groups", detail: "The most frequent errors of the last day, per watched project.",
                           fetcher: "gcp.error_groups", defaultMinutes: 30, inputs: perProject),
            IngestSyncItem(id: "run", title: "Cloud Run services", detail: "Of each watched project.",
                           fetcher: "gcp.cloud_run_services", defaultMinutes: 30, defaultOn: false, inputs: perProject),
            IngestSyncItem(id: "gke", title: "GKE clusters", detail: "Of each watched project.",
                           fetcher: "gcp.gke_clusters", defaultMinutes: 60, defaultOn: false, inputs: perProject),
        ]
    }

    /// Why the schedule can't fetch now.
    var syncBlocked: String? {
        guard credentials != nil else { return lastError ?? "Choose credentials first." }
        if signInExpired { return GCPAuthError.signInExpired.errorDescription }
        if let until = IngestRateLimit.pausedUntil(service: Self.service, scope: storeScope, now: now()) {
            return "Google Cloud's rate limit is used up until \(until.formatted(date: .omitted, time: .shortened))."
        }
        return nil
    }
}
