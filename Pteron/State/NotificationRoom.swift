import UIKit

/// Whether a request's notification was surely shown whole, so that Allow Once may answer from there. iOS cuts
/// an opened notification at a fixed height, says nothing of it, and keeps Allow Once in reach. What was
/// measured to be whole is in docs/agent-choices.md, What a notification shows whole. Pure.
struct NotificationRoom: Equatable {
    /// The text size now.
    var text: UIContentSizeCategory
    /// The screen upright, in points: less with Display Zoom.
    var screen: CGSize

    /// Smaller screens that were measured to have the room: iPhone SE's, and iPhone Duo's, folded (a real one said 461 points,
    /// the simulator 466) and open. `UIScreen.main` was the folded one also while the Duo was open.
    static let known = [CGSize(width: 375, height: 667), CGSize(width: 461, height: 678), CGSize(width: 466, height: 678), CGSize(width: 669, height: 951)]

    /// Whether this screen is known to have `rooms`, at this text size. Every other is refused: iPhone 13 mini shows a line
    /// less on its side, Display Zoom makes a screen smaller, and an iPad shows a notification in another form. From
    /// iPhone 17e's size on, the room grew with the screen. A watch showed the whole text above its buttons wherever it was
    /// measured, and nothing tells the app where a button was tapped, so this is asked for a tap there too.
    var showsWhole: Bool {
        let short = min(screen.width, screen.height), long = max(screen.width, screen.height)
        return text != .unspecified && text <= .large
            && ((390...500).contains(short) && long >= 844 || Self.known.contains(CGSize(width: short, height: long)))
    }

    /// The room for a request below a line each for its title and its subtitle: the most lines, and the columns of
    /// one. A request has to fit both, since nothing says how the phone is held. Beacon's `ROOMS` (Relay/src/push.rs).
    static let rooms = [(lines: 6, columns: 26), (lines: 4, columns: 46)]
    static let title = 22, subtitle = 20

    /// Whether these texts are within what was measured. Beacon keeps to it, but an older one had a larger limit, and the
    /// title and the subtitle came through the push gateway as they are.
    static func holds(title: String, subtitle: String, body: String) -> Bool {
        func fits(_ text: String, _ most: Int) -> Bool {
            let wide = text.unicodeScalars.map(columns)
            return !wide.contains(nil) && wide.reduce(0) { $0 + ($1 ?? 0) } <= most
        }
        return fits(title, Self.title) && fits(subtitle, Self.subtitle) && rooms.allSatisfy { room in lines(body, of: room.columns).map { $0 <= room.lines } ?? false }
    }

    /// The most lines a text takes where one has room for `wide` columns: Beacon's `lines`, which says how. Nil: a
    /// character has no known size, or a piece has no room on a line.
    static func lines(_ text: String, of wide: Int) -> Int? {
        var lines = 0
        for line in text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false) {
            lines += 1
            var used = 0, piece = 0, last: Unicode.Scalar = " "
            for c in line {
                let held = "!/;:,.?)]}|…".unicodeScalars.contains(c) || last != " " && ("0"..."9").contains(c)
                if c != " ", [" ", "/", "-"].contains(last), !held { (used, piece) = (used + piece, 0) }
                guard let room = columns(c) else { return nil }
                piece += room
                if c != " ", used + piece > wide {
                    guard used > 0, piece <= wide else { return nil }
                    (lines, used) = (lines + 1, 0)
                }
                last = c
            }
        }
        return lines
    }

    /// How much room a character takes: Beacon's `columns`. Nil: it could be any size.
    private static func columns(_ c: Unicode.Scalar) -> Int? {
        switch c {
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
