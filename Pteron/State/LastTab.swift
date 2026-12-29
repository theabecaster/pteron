import CoreGraphics
import Foundation

/// A tab as it was last seen, to read while its computer doesn't answer: the text of the panes that
/// showed, where they stood, and since when that text is not the newest (docs/architecture.md, Last tab).
struct SavedTab: Codable, Equatable, Sendable {
    struct Pane: Codable, Equatable, Sendable {
        var block: String
        /// Its place in the splits' area, normalized; nil for a pane alone in the tab.
        var rect: CGRect?
        /// VT text (`GhosttyCore.savedText`), written for a grid of `cols` by `rows`.
        var text: String
        var cols: Int
        var rows: Int
    }

    /// What a grid was made for: with another font the same area holds another one.
    struct Look: Codable, Equatable, Sendable {
        var font: String
        var size: Double
    }

    var selection: Selection
    /// The computer's address then. At another one it is another computer.
    var address: String
    /// The pane that was active: the tab is live again when this one is.
    var active: String
    var title: String
    /// The panes' area with the keyboard down, and how far of it runs past the safe area. Zero where the
    /// panes' places can't be used again (a floating window on screen): then only the active one shows.
    var canvas: CGSize
    var reach: CGFloat
    var look: Look
    /// When the active pane was last current.
    var date: Date
    var panes: [Pane]
}

/// How the panes of the tab on screen stand with the keyboard down. Written by `WindowScreen`.
struct PanePlaces: Equatable {
    struct Pane: Equatable {
        var block: String
        /// As `SavedTab.Pane.rect`.
        var rect: CGRect?
    }

    var tab: Selection
    var canvas: CGSize
    var reach: CGFloat
    var panes: [Pane]
}

/// A tab's text still in the terminals that hold it. They are named on the main thread; `read` is for
/// another, one pane after the other.
struct SavedTabSource: Sendable {
    /// Its panes have no text yet.
    var tab: SavedTab
    /// One for each pane.
    var cores: [GhosttyCore]

    /// Nil when the active pane has no text to give. Without another pane's the places don't hold, and
    /// only the active one is kept.
    func read() -> SavedTab? {
        var out = tab
        out.panes = []
        for (pane, core) in zip(tab.panes, cores) {
            guard let saved = core.savedText() else { continue }
            var full = pane
            (full.text, full.cols, full.rows) = (saved.text, saved.cols, saved.rows)
            out.panes.append(full)
        }
        guard out.panes.contains(where: { $0.block == out.active }) else { return nil }
        if out.panes.count < tab.panes.count {
            out.panes.removeAll { $0.block != out.active }
            out.canvas = .zero
        }
        return out
    }
}

/// "Last seen 5 min ago".
enum LastSeen {
    static func text(_ date: Date, now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(date) / 60)
        if minutes < 1 { return "Last seen just now" }
        if minutes < 60 { return "Last seen \(minutes) min ago" }
        let hours = minutes / 60
        if hours < 24 { return "Last seen \(hours) \(hours == 1 ? "hour" : "hours") ago" }
        return "Last seen \(hours / 24) \(hours / 24 == 1 ? "day" : "days") ago"
    }
}
