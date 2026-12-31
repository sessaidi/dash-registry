import DashKit
import Foundation

/// What the Monitors widget may say. "All clear" needs a recent answer from Datadog with nothing
/// in it: not an old one, a failed fetch, or monitors the widget's own filters hide.
enum MonitorsVerdict: Equatable {
    /// The first fetch is on its way.
    case checking
    /// No recent answer, and nothing known to be wrong.
    case unknown(String)
    case clear
    /// Everything not OK is filtered out (how many).
    case hidden(Int)
    /// The monitors not OK; the text says since when they haven't been checked, if they're old.
    case list(outdated: String?)

    init(monitors: Int, shown: Int, lastUpdated: Date?, isCurrent: Bool, error: String?) {
        guard let lastUpdated else {
            self = error.map(Self.unknown) ?? .checking
            return
        }
        let outdated = isCurrent ? nil : "Last checked \(lastUpdated.relative)." + (error.map { " " + $0 } ?? "")
        if shown > 0 {
            self = .list(outdated: outdated)
        } else if let outdated {
            self = .unknown(outdated)
        } else {
            self = monitors > 0 ? .hidden(monitors) : .clear
        }
    }
}
