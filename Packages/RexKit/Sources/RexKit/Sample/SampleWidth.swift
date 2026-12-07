import Foundation

/// How many cells a terminal gives text, as Ghostty does with grapheme clustering (mode 2027,
/// which the app turns on): a whole cluster takes the width of its first scalar, 2 for East
/// Asian wide and full-width characters and emoji, 0 for a cluster that starts with a combining
/// mark or a zero-width character, 1 for everything else. A text-style character made emoji
/// by U+FE0F takes 2.
///
/// The sample's own content keeps to 1-cell characters; this is for what is typed into it.
enum SampleWidth {
    static func cells(_ s: String) -> Int { s.reduce(0) { $0 + cells($1) } }

    static func cells(_ c: Character) -> Int {
        guard let first = c.unicodeScalars.first else { return 0 }
        if isZeroWidth(first) { return 0 }
        if isWide(first) { return 2 }
        if first.properties.isEmoji, c.unicodeScalars.contains("\u{FE0F}") { return 2 }
        return 1
    }

    private static func isZeroWidth(_ s: Unicode.Scalar) -> Bool {
        switch s.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format: return true
        default: return false
        }
    }

    private static func isWide(_ s: Unicode.Scalar) -> Bool {
        if s.properties.isEmojiPresentation { return true }
        let v = s.value
        return wide.contains { $0.contains(v) }
    }

    /// East Asian Wide and Fullwidth blocks (emoji come from `isEmojiPresentation`).
    private static let wide: [ClosedRange<UInt32>] = [
        0x1100...0x115F,    // Hangul Jamo initials
        0x2329...0x232A,    // angle brackets
        0x2E80...0x303E,    // CJK radicals, Kangxi, ideographic description, CJK symbols
        0x3041...0x33FF,    // kana, Bopomofo, Hangul compatibility Jamo, CJK compatibility
        0x3400...0x4DBF,    // CJK extension A
        0x4E00...0x9FFF,    // CJK unified ideographs
        0xA000...0xA4CF,    // Yi
        0xA960...0xA97F,    // Hangul Jamo extended A
        0xAC00...0xD7A3,    // Hangul syllables
        0xF900...0xFAFF,    // CJK compatibility ideographs
        0xFE10...0xFE19,    // vertical forms
        0xFE30...0xFE6F,    // CJK compatibility forms, small forms
        0xFF00...0xFF60,    // full-width forms
        0xFFE0...0xFFE6,    // full-width signs
        0x16FE0...0x16FE4,  // ideographic symbols
        0x17000...0x18AFF,  // Tangut
        0x1B000...0x1B2FF,  // kana supplement and extensions, Nüshu
        0x20000...0x2FFFD,  // CJK extensions B to F
        0x30000...0x3FFFD,  // CJK extensions G and H
    ]
}
