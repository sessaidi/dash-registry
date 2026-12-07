import DashKit
import Foundation
import Ingestor

/// The extensions this plugin adds; Dash gets them through `dash_plugin_entry`.
enum DatadogPlugin {
    @MainActor static func makeExtensions() -> [any DashExtension] { [DatadogIntegration(databaseFolder: IngestDatabase.folder), DatadogMonitorsFeature()] }
}

/// The entry point Dash loads: hands over this plugin's integrations and features.
@_cdecl("dash_plugin_entry")
public func dashPluginEntry() -> UnsafeMutableRawPointer {
    DashPluginFactory.export { DatadogPlugin.makeExtensions() }
}
