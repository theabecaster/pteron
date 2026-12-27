import Foundation

/// File names as they reach the server, which types them into the pane inside a path. The share
/// sheet shows and keeps the same names.
public enum UploadName {
    /// The longest name sent, in UTF-8 bytes. The server's own limit is 255; it cuts longer ones.
    public static let maxBytes = 200
    /// An extension longer than this isn't kept whole when a name is cut.
    static let maxExtensionBytes = 16

    /// One path component: the last one of `raw`, NFC normalized, without control characters, with
    /// spaces at either end trimmed, at most `maxBytes` with its extension kept. A name that is
    /// left empty, or is `.` or `..`, becomes `fallback`.
    public static func sanitize(_ raw: String, fallback: String = "File") -> String {
        let last = raw.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? ""
        let clean = String(String.UnicodeScalarView(last.unicodeScalars.filter { !isControl($0) }))
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // A cut can end in a space, or leave nothing of a name that is one long character.
        let name = cut(clean).trimmingCharacters(in: .whitespaces)
        return name.isEmpty || name == "." || name == ".." ? fallback : name
    }

    /// Control characters (C0, DEL, C1), line separators, and the characters that show nothing or
    /// make a name read in another order (the bidi marks, embeddings, overrides and isolates). The
    /// zero-width joiner and non-joiner stay: scripts such as Persian and Hindi and emoji need them.
    static func isControl(_ s: Unicode.Scalar) -> Bool {
        if s.properties.generalCategory == .control { return true }
        switch s.value {
        case 0x061C, 0x200B, 0x200E, 0x200F, 0x2028...0x202E, 0x2060...0x206F, 0xFEFF: return true
        default: return false
        }
    }

    /// `name` cut to `maxBytes`, keeping its extension, never inside a character.
    static func cut(_ name: String) -> String {
        guard name.utf8.count > maxBytes else { return name }
        let ext = (name as NSString).pathExtension
        let keep = !ext.isEmpty && ext.utf8.count <= maxExtensionBytes && ext.utf8.count < name.utf8.count - 1
        let suffix = keep ? "." + ext : ""
        let base = keep ? String(name.dropLast(suffix.count)) : name
        var out = ""
        var bytes = 0
        for ch in base {
            let n = String(ch).utf8.count
            if bytes + n + suffix.utf8.count > maxBytes { break }
            out.append(ch)
            bytes += n
        }
        return out + suffix
    }
}
