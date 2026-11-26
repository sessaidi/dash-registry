import DashKit
import Foundation
import Ingestor

/// What Datadog keeps fetched in the background (Settings › Datadog). The Monitors widget shows
/// what the first item stores.
extension DatadogIntegration {
    var syncItems: [IngestSyncItem] {
        [
            IngestSyncItem(id: "monitors", title: "Monitors not OK", detail: "Alert, Warn and No Data, for the Monitors widget.",
                           fetcher: "datadog.monitors", defaultMinutes: 1),
            IngestSyncItem(id: "incidents", title: "Active incidents", fetcher: "datadog.incidents", defaultMinutes: 5, defaultOn: false),
            IngestSyncItem(id: "slos", title: "SLOs", fetcher: "datadog.slos", defaultMinutes: 60, defaultOn: false),
        ]
    }

    /// Why the schedule can't fetch now.
    var syncBlocked: String? {
        guard isConnected else { return "Add the API key and the application key first." }
        if let until = IngestRateLimit.pausedUntil(service: Self.service, scope: storeScope, now: now()) {
            return "Datadog's rate limit is used up until \(until.formatted(date: .omitted, time: .shortened))."
        }
        return nil
    }
}
