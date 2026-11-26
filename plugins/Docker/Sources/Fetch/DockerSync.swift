import DashKit
import Foundation
import Ingestor

/// What Docker keeps fetched in the background (Settings › Docker).
extension DockerIntegration {
    var syncItems: [IngestSyncItem] {
        [
            IngestSyncItem(id: "containers", title: "Containers", detail: "Every container, running or stopped.",
                           fetcher: "docker.containers", defaultMinutes: 5),
            IngestSyncItem(id: "compose_projects", title: "Compose projects", detail: "Their services and how many containers are up.",
                           fetcher: "docker.compose_projects", defaultMinutes: 15, defaultOn: false),
            IngestSyncItem(id: "images", title: "Images", detail: "Local images with their size.",
                           fetcher: "docker.images", defaultMinutes: 60, defaultOn: false),
            IngestSyncItem(id: "disk_usage", title: "Disk usage", detail: "What images, containers, volumes and the build cache take.",
                           fetcher: "docker.disk_usage", defaultMinutes: 360, defaultOn: false),
        ]
    }

    /// Why the schedule can't fetch now.
    var syncBlocked: String? {
        connection == nil ? "No Docker socket found." : nil
    }
}
