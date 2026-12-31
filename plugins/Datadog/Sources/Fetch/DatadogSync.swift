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

    /// Whether the monitors not OK are known now, when they were last read, and why they aren't:
    /// an empty `monitors` dataset alone can't tell "nothing alerting" from "Datadog didn't answer".
    var watch: JSONValue {
        let last = isConnected ? storedMonitors()?.syncedAt : nil
        return ["current": .bool(monitorsAreCurrent(readAt: last, at: now())), "synced_at": last.map { .string($0.ISO8601Format()) } ?? .null,
                "error": monitorsProblem.map(JSONValue.string) ?? .null]
    }

    /// Whether monitors read then still say what's alerting: ten minutes, or longer on a slower
    /// schedule, so that one failed fetch isn't a gap yet (two intervals, and the schedule's own delay).
    func monitorsAreCurrent(readAt last: Date?, at now: Date) -> Bool {
        guard let last else { return false }
        return now.timeIntervalSince(last) <= Double(max(10, 2 * (monitorsItem.map(schedule.minutes) ?? 1) + 5)) * 60
    }

    private var monitorsItem: IngestSyncItem? { schedule.items.first { $0.id == "monitors" } }

    /// What failed at the last fetch of the monitors, or why there's none.
    var monitorsProblem: String? {
        if let error = schedule.status["monitors"]?.error { return error }
        guard isConnected, let item = monitorsItem else { return nil }
        return schedule.isOn && schedule.isOn(item) ? nil : "Background fetching of monitors is off in Settings › Datadog."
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
