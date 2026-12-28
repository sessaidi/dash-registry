import DashKit
import Foundation
import Ingestor

/// What Kubernetes keeps fetched in the background (Settings › Kubernetes).
extension KubernetesIntegration {
    var syncItems: [IngestSyncItem] {
        [
            IngestSyncItem(id: "pods", title: "Pods", detail: "In the namespace set above, with their status and restarts.",
                           fetcher: "k8s.pods", defaultMinutes: 5),
            IngestSyncItem(id: "events", title: "Warning events", detail: "In the namespace set above.",
                           fetcher: "k8s.events", defaultMinutes: 15, defaultOn: false),
            IngestSyncItem(id: "namespaces", title: "Namespaces", detail: "On the current context.",
                           fetcher: "k8s.namespaces", defaultMinutes: 60, defaultOn: false),
        ]
    }

    /// Why the schedule can't fetch now.
    var syncBlocked: String? {
        if googleSignInNeeded { return GoogleSignInNotice.message }
        if connection == nil { return blockingProblem ?? "Set up Kubernetes in Settings › Kubernetes." }
        return credentialsRejected ? "The cluster rejected the credentials." : nil
    }
}
