import DashKit
import DashKitUI
import Foundation
import Ingestor
import Observation
import SwiftUI

/// The Monitors feature: the Datadog monitors that aren't OK, as Datadog's schedule fetches them
/// (every minute by default), with activity when one starts alerting. It makes no request itself.
@MainActor
@Observable
final class DatadogMonitorsFeature: DashExtension {
    let id = "datadog-monitors"
    let name = "Datadog Monitors"
    let systemImage = "bell.badge"
    let metadata = ExtensionMetadata(
        version: "1.10.1", author: .dash,
        summary: "A dashboard widget of the Datadog monitors in Alert, Warn or No Data, with activity when one starts alerting.",
        category: .monitoring, tags: ["datadog", "monitors", "alerts"], minimumDashKit: "2.9.0")
    let requires = ["datadog"]

    private(set) var monitors: [DatadogMonitor] = []
    /// What failed at the last fetch, read from the schedule: a failure stores nothing, so nothing
    /// announces it.
    var error: String? { datadog.flatMap { $0.isConnected ? $0.monitorsProblem : nil } }
    private(set) var lastUpdated: Date?
    private(set) var loading = false
    @ObservationIgnored private(set) weak var host: (any ExtensionContext)?
    @ObservationIgnored private var observer: (any NSObjectProtocol)?

    var widgets: [WidgetType] { [WidgetType(DatadogMonitorsWidget.self)] }

    var datadog: DatadogIntegration? { host?.integration(DatadogIntegration.self) }

    func start(host: any ExtensionContext) {
        self.host = host
        reload()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = NotificationCenter.default.addObserver(forName: IngestNotification.name, object: nil, queue: .main) { [weak self] note in
            guard note.userInfo?["fetcher"] as? String == "datadog.monitors" else { return }
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    /// Reads the monitors Datadog stored, and announces each that started alerting since the last read.
    func reload() {
        guard let datadog, datadog.isConnected else {
            monitors = []
            lastUpdated = nil
            return
        }
        // Nothing stored for this site (another one was set, or the cache was cleared): what was
        // shown is no longer known.
        guard let stored = datadog.storedMonitors() else {
            monitors = []
            lastUpdated = nil
            return
        }
        let current = stored.monitors.sorted { ($0.severity, $0.name) < ($1.severity, $1.name) }
        // A monitor that wasn't alerting at the last read and is now.
        if lastUpdated != nil, stored.syncedAt != lastUpdated, let host {
            let before = Set(monitors.filter { $0.severity == 0 }.map(\.id))
            for monitor in current where monitor.severity == 0 && !before.contains(monitor.id) {
                host.emit("datadog.alert", from: self, title: "Datadog: \(monitor.name) is alerting",
                          link: monitorURL(monitor)?.absoluteString, importance: .notable)
            }
        }
        monitors = current
        lastUpdated = stored.syncedAt
    }

    /// Fetches the monitors now, through Datadog's schedule, then reads them.
    func refresh() async {
        guard let datadog, datadog.isConnected else { return reload() }
        loading = true
        defer { loading = false }
        await datadog.schedule.runNow("monitors")
        reload()
    }

    /// Another site or key: what was shown is the other account's, and what the new one already
    /// has alerting isn't news.
    func accountChanged() {
        monitors = []
        lastUpdated = nil
        reload()
    }

    /// Whether the monitors shown were read recently enough to say what's alerting.
    func isCurrent(at now: Date = .now) -> Bool { datadog?.monitorsAreCurrent(readAt: lastUpdated, at: now) ?? false }

    func monitorURL(_ monitor: DatadogMonitor) -> URL? {
        datadog.map { $0.appURL.appending(path: "monitors/\(monitor.id)") }
    }
}
