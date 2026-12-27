import Foundation

/// A title someone's script or plugin wrote, made safe to show in the app's own text: on one line,
/// with nothing that hides or reorders what stands around it.
public enum LabelText {
    /// `text` without control characters (each is a space) and without invisible format
    /// characters (the ones that change the writing direction), cut to `limit` characters.
    public static func clean(_ text: String, limit: Int) -> String {
        var out = String.UnicodeScalarView()
        // Enough for `limit` characters, whatever they are made of: a title may be half a megabyte.
        for u in text.unicodeScalars.prefix(limit * 16) {
            switch u.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: out.append(" ")
            // The joiner holds an emoji of several together.
            case .format where u != "\u{200D}": continue
            default: out.append(u)
            }
        }
        let line = String(out).split(separator: " ").joined(separator: " ")
        return line.count > limit ? line.prefix(limit - 1).trimmingCharacters(in: .whitespaces) + "…" : line
    }
}
