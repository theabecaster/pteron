import UIKit

/// Whether a request's notification was surely shown whole, so that Allow Once may answer from there. iOS cuts
/// an opened notification at a fixed height, says nothing of it, and keeps Allow Once in reach. What was
/// measured to be whole is in docs/agent-choices.md, What a notification shows whole. Pure.
struct NotificationRoom: Equatable {
    /// The text size now.
    var text: UIContentSizeCategory
    /// The screen upright, in points: less with Display Zoom.
    var screen: CGSize

    /// The smallest screen that was measured, whole up to the standard text size, and the height from which it
    /// was whole at every size but the accessibility ones.
    static let smallest = CGSize(width: 375, height: 667)
    static let tall: CGFloat = 844
    /// Wider is an iPad or the open Duo, which show a notification in another form that wasn't measured.
    static let widest: CGFloat = 500

    /// It holds for the iPhone. A watch showed the whole text above its buttons wherever it was measured, and
    /// nothing tells the app where a button was tapped, so this is asked for a tap there too.
    var showsWhole: Bool {
        !text.isAccessibilityCategory && text != .unspecified && (Self.smallest.width...Self.widest).contains(screen.width) && screen.height >= Self.smallest.height
            && (text <= .large || screen.height >= Self.tall)
    }

    /// Whether these texts are within what was measured. Beacon keeps to it (`WHOLE_COLUMNS` in
    /// Relay/src/push.rs), but the title and the subtitle came through the push gateway as they are.
    static func holds(title: String, subtitle: String, body: String) -> Bool {
        func fits(_ text: String, _ most: Int, lines: Int) -> Bool {
            let wide = text.unicodeScalars.map(columns)
            return !wide.contains(nil) && wide.reduce(0) { $0 + ($1 ?? 0) } <= most && text.unicodeScalars.count { $0 == "\n" } < lines
        }
        return fits(title, 28, lines: 1) && fits(subtitle, 20, lines: 1) && fits(body, 100, lines: 6)
    }

    /// How much room a character takes: Beacon's `columns`. Nil: it could be any size.
    private static func columns(_ c: Unicode.Scalar) -> Int? {
        switch c {
        case "\n": 8
        case "A"..."Z", "m", "w", "@", "%", "&", "…": 2
        case " "..."~", "·": 1
        case "\u{a1}"..."\u{ac}", "\u{ae}"..."\u{17f}", "\u{370}"..."\u{482}", "\u{48a}"..."\u{52f}": 2
        case "\u{3041}"..."\u{3096}", "\u{30a1}"..."\u{30fc}", "\u{4e00}"..."\u{9fff}", "\u{ac00}"..."\u{d7a3}": 2
        default: nil
        }
    }

    @MainActor
    static func now() -> NotificationRoom {
        NotificationRoom(text: UIApplication.shared.preferredContentSizeCategory, screen: UIScreen.main.fixedCoordinateSpace.bounds.size)
    }
}
