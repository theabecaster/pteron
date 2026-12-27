import Foundation

/// Text from a repository as it may be shown: file, folder and branch names, and lines of code.
/// Only for showing. What goes back to the computer is the name as it came.
public enum VisibleText {
    /// Every character that could hide text, or make a name or a line read as another one, becomes
    /// U+FFFD: control characters, direction marks, line separators and everything Unicode says to
    /// draw nothing for. Tabs stay, and so do the joiner and the style mark inside an emoji.
    public static func clean(_ text: String, keepsNewlines: Bool = false) -> String {
        let all = text.unicodeScalars
        func hides(_ s: Unicode.Scalar) -> Bool {
            switch s.value {
            case 0x09, 0x20..<0x7f: false
            case 0x0a: !keepsNewlines
            case 0..<0x20, 0x7f..<0xa0, 0x2028, 0x2029, 0xfff9...0xfffb: true
            default: s.properties.isDefaultIgnorableCodePoint
            }
        }
        guard all.contains(where: hides) else { return text }
        var out = String.UnicodeScalarView()
        for i in all.indices {
            out.append(hides(all[i]) && !joinsEmoji(all, at: i) && !stylesEmoji(all, at: i) ? "\u{FFFD}" : all[i])
        }
        return String(out)
    }

    /// The mark after an emoji that says how to draw it (U+FE0E, U+FE0F), or in a keycap (1️⃣).
    private static func stylesEmoji(_ all: String.UnicodeScalarView, at i: String.Index) -> Bool {
        guard all[i].value == 0xfe0e || all[i].value == 0xfe0f, let before = all[..<i].last else { return false }
        return isEmoji(before) || (before.properties.isEmoji && all[all.index(after: i)...].first?.value == 0x20e3)
    }

    /// A joiner with an emoji on both sides, as in a family or a profession.
    private static func joinsEmoji(_ all: String.UnicodeScalarView, at i: String.Index) -> Bool {
        guard all[i].value == 0x200d else { return false }
        // A skin tone or the emoji style may stand between the emoji and the joiner.
        let before = all[..<i].last { $0.value != 0xfe0f && !$0.properties.isEmojiModifier }
        guard let before, let after = all[all.index(after: i)...].first else { return false }
        return isEmoji(before) && isEmoji(after)
    }

    /// Digits, `#` and `*` count as emoji in Unicode; they are not here.
    private static func isEmoji(_ s: Unicode.Scalar) -> Bool { s.value > 0x7f && s.properties.isEmoji }
}
