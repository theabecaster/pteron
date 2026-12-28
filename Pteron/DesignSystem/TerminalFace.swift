import CoreText
import UIKit

/// The font family the person picked, as `Prefs` saves it.
struct FontChoice: Codable, Hashable, Sendable {
    var family: String
    /// PostScript name of the family's regular face.
    var regular: String

    /// The bundled font's family.
    static let pteron = "MesloLGS NF"
}

extension FontChoice {
    /// What the system's font picker returned: a family.
    init(_ picked: UIFontDescriptor) {
        let font = UIFont(descriptor: picked, size: 12)
        family = picked.object(forKey: .family) as? String ?? font.familyName
        let plain = UIFont(descriptor: UIFontDescriptor(fontAttributes: [.family: family]), size: 12)
        regular = (plain.familyName == family ? plain : font).fontName
    }
}

/// A chosen font that iOS has. Where one is optional, nil is Pteron's own: Meslo.
struct TerminalFace: Hashable, Sendable {
    let choice: FontChoice
    /// The files its styles are in and their versions: a font replaced by another under the same
    /// name, or a style that came or went, is another face, so no atlas of the old one is used for it.
    let source: String
    /// The faces, loaded: an atlas only takes them at its size.
    let family: FaceFamily

    enum Found: Equatable, Sendable {
        case ready(TerminalFace)
        case notFixedWidth
        case missing
    }

    /// Asks iOS for a font and loads its faces, once for every size and pane.
    /// It can take a while: not on the main thread, but for a replay.
    /// `variant` finds the family's own bold, italic and bold italic; a test's own.
    static func find(_ choice: FontChoice, variant: (CTFont, CTFontSymbolicTraits) -> CTFont? = FaceFamily.variant) -> Found {
        guard let regular = font(choice.regular, size: 36) else { return .missing }
        guard isFixedWidth(regular) else { return .notFixedWidth }
        let bold = variant(regular, .traitBold), italic = variant(regular, .traitItalic)
        let both = variant(regular, [.traitBold, .traitItalic])
        let source = [regular, bold, italic, both].map { $0.map(Self.source) ?? "" }.joined(separator: "|")
        return .ready(TerminalFace(choice: choice, source: source,
                                   family: FaceFamily(regular: regular, bold: bold, italic: italic, boldItalic: both)))
    }

    private static func source(_ font: CTFont) -> String {
        let file = (CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL)?.path ?? ""
        let version = CTFontCopyName(font, kCTFontVersionNameKey) as String? ?? ""
        return "\(file) \(CTFontCopyPostScriptName(font)) \(version)"
    }

    static func == (a: TerminalFace, b: TerminalFace) -> Bool { a.choice == b.choice && a.source == b.source }

    func hash(into hasher: inout Hasher) {
        hasher.combine(choice)
        hasher.combine(source)
    }

    /// The regular face, for text outside a pane.
    func font(size: CGFloat) -> CTFont { FaceFamily.sized(family.fonts[0], size) }

    /// The regular face at `size`. Nil when iOS doesn't have it: CoreText names another font then.
    static func font(_ name: String, size: CGFloat) -> CTFont? {
        let font = CTFontCreateWithName(name as CFString, size, nil)
        return CTFontCopyPostScriptName(font) as String == name ? font : nil
    }

    /// Whether a terminal can be drawn in it: `i`, `M`, `W`, `0` and `.` are equally wide. The
    /// letters decide, not the font's own fixed-width flag, which can be wrong.
    static func isFixedWidth(_ font: CTFont) -> Bool {
        var chars = Array("iMW0.".utf16)
        var glyphs = [CGGlyph](repeating: 0, count: chars.count)
        guard CTFontGetGlyphsForCharacters(font, &chars, &glyphs, chars.count) else { return false }
        var advances = [CGSize](repeating: .zero, count: chars.count)
        CTFontGetAdvancesForGlyphs(font, .horizontal, &glyphs, &advances, chars.count)
        let width = advances[1].width
        return width.isFinite && width > 0 && advances.allSatisfy { sameWidth($0.width, width) }
    }

    static func sameWidth(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= b * 0.005 }
}

/// What a font says about its own lines, in pixels.
struct FaceNumbers: Equatable {
    var advance: CGFloat
    var ascent: CGFloat
    var descent: CGFloat
    var leading: CGFloat
    var underlineThickness: CGFloat
    /// The line's centre, negative below the baseline.
    var underlinePosition: CGFloat
    var xHeight: CGFloat
}

extension FaceNumbers {
    init(_ font: CTFont) {
        self.init(advance: Self.advance(font), ascent: CTFontGetAscent(font), descent: CTFontGetDescent(font),
                  leading: CTFontGetLeading(font), underlineThickness: CTFontGetUnderlineThickness(font),
                  underlinePosition: CTFontGetUnderlinePosition(font), xHeight: CTFontGetXHeight(font))
    }

    static func advance(_ font: CTFont) -> CGFloat {
        var chars: [UniChar] = Array("M".utf16)
        var glyph: [CGGlyph] = [0]
        CTFontGetGlyphsForCharacters(font, &chars, &glyph, 1)
        var advance = CGSize.zero
        CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &advance, 1)
        return advance.width
    }

    /// The same, with what a broken font gets wrong put right, so that every row is between 1.0
    /// and 1.8 times the text size `px`, the baseline is inside it with room for descenders, and
    /// the underline and the strike are thin lines inside it too. A sound font keeps its numbers.
    /// Never asked of Meslo.
    func held(px: CGFloat) -> FaceNumbers {
        func sane(_ v: CGFloat) -> CGFloat { v.isFinite ? max(0, v) : 0 }
        var n = self
        n.advance = advance.isFinite ? min(max(advance, px * 0.2), px * 1.5) : px * 0.6
        n.ascent = sane(ascent)
        n.descent = sane(descent)
        n.leading = sane(leading)
        if n.ascent <= 0 { (n.ascent, n.descent) = (px * 0.95, px * 0.25) }
        let least = px, most = px * 1.8
        var face = n.ascent + n.descent
        let share = min(max(n.descent / face, 0.1), 0.45)
        if share != n.descent / face { (n.ascent, n.descent) = (face * (1 - share), face * share) }
        // Letters that claim almost no height under a tall gap would stick out of the row.
        if face > most || face < least * 0.8 || face + n.leading < least {
            let k = (face > most ? most : least) / face
            n.ascent *= k
            n.descent *= k
            face *= k
            n.leading = 0
        }
        n.leading = min(n.leading, most - face)
        let thickest = min(px * 0.12, n.descent)
        n.underlineThickness = underlineThickness.isFinite && underlineThickness > 0 ? min(underlineThickness, thickest) : min(px * 0.05, thickest)
        // On or over the baseline it would strike the letters' feet.
        n.underlinePosition = underlinePosition.isFinite && underlinePosition < 0
            ? min(underlinePosition, -n.underlineThickness / 2) : -px * 0.1
        n.xHeight = xHeight.isFinite && xHeight >= n.ascent * 0.3 && xHeight <= n.ascent ? xHeight : n.ascent * 0.5
        return n
    }
}

/// A chosen font's faces and Meslo's behind them, and what finding them out costs: made once, off
/// the main thread (`TerminalFace.find`). Another size of a loaded face takes microseconds.
///
/// `@unchecked Sendable`: nothing in it changes, and CoreText's fonts and Core Foundation's
/// immutable sets may be read from any thread.
final class FaceFamily: @unchecked Sendable {
    /// Regular, bold, italic, bold italic, then Meslo's four in the same order.
    let fonts: [CTFont]
    /// Which of the first four the family lacks a bold for: an outline makes it.
    let outlined: [Bool]
    /// What each face has a glyph for.
    let coverage: [CFCharacterSet]

    /// A face is made up only where the family has none. An outline and a slant keep the advance.
    init(regular: CTFont, bold: CTFont?, italic: CTFont?, boldItalic: CTFont?) {
        var last = (font: Self.slanted(regular), outlined: true)
        if let boldItalic {
            last = (boldItalic, false)
        } else if let bold {
            last = (Self.slanted(bold), false)
        } else if let italic {
            last = (italic, true)
        }
        fonts = [regular, bold ?? regular, italic ?? Self.slanted(regular), last.font] + FaceSet.meslo(CTFontGetSize(regular))
        outlined = [false, bold == nil, false, last.outlined]
        coverage = fonts.map { CTFontCopyCharacterSet($0) }
    }

    /// The same face at another size: its slant stays.
    static func sized(_ font: CTFont, _ size: CGFloat) -> CTFont { CTFontCreateCopyWithAttributes(font, size, nil, nil) }

    /// The family's own face with exactly these traits, if its letters are as wide as `regular`'s.
    static func variant(_ regular: CTFont, _ traits: CTFontSymbolicTraits) -> CTFont? {
        let mask: CTFontSymbolicTraits = [.traitBold, .traitItalic]
        guard let font = CTFontCreateCopyWithSymbolicTraits(regular, CTFontGetSize(regular), nil, traits, mask),
              CTFontGetSymbolicTraits(font).intersection(mask) == traits,
              CTFontCopyFamilyName(font) as String == CTFontCopyFamilyName(regular) as String,
              TerminalFace.isFixedWidth(font),
              TerminalFace.sameWidth(FaceNumbers.advance(font), FaceNumbers.advance(regular)) else { return nil }
        return font
    }

    /// `font` leaning by 12 degrees. CoreText's bounds and its drawing both follow the matrix.
    private static func slanted(_ font: CTFont) -> CTFont {
        var lean = CGAffineTransform(a: 1, b: 0, c: tan(12 * .pi / 180), d: 1, tx: 0, ty: 0)
        return CTFontCreateCopyWithAttributes(font, CTFontGetSize(font), &lean, nil)
    }
}

/// The fonts an atlas draws with, at pixel size, and the cell they share.
struct FaceSet {
    /// Regular, bold, italic, bold italic. Behind another font than Meslo, Meslo's four in the
    /// same order, at the size that fits the cell: for the characters the font lacks.
    var fonts: [CTFont]
    /// The width of the outline that makes a font bold, 0 for one that is as its family has it.
    var strokes: [CGFloat]
    var metrics: GhosttyCellMetrics
    /// What each font has a glyph for, where it is known already: another font than Meslo.
    var coverage: [CFCharacterSet]?

    /// MesloLGS NF.
    init(px: CGFloat, scale: CGFloat) {
        fonts = Self.meslo(px)
        strokes = [0, 0, 0, 0]
        metrics = GhosttyCellMetrics(FaceNumbers(fonts[0]), scale: scale)
    }

    /// A chosen font, with Meslo behind it.
    init(_ face: TerminalFace, px: CGFloat, scale: CGFloat) {
        let family = face.family
        let own = family.fonts.prefix(4).map { FaceFamily.sized($0, px) }
        metrics = GhosttyCellMetrics(FaceNumbers(own[0]).held(px: px), scale: scale)
        let behind = FaceNumbers(FaceFamily.sized(family.fonts[4], px))
        let fits = min(CGFloat(metrics.cellWidth) / behind.advance,
                       CGFloat(metrics.cellHeight) / (behind.ascent + behind.descent + behind.leading))
        fonts = own + family.fonts.suffix(4).map { FaceFamily.sized($0, px * fits) }
        let outline = max(0.5, px / 28)
        strokes = family.outlined.map { $0 ? outline : 0 } + [0, 0, 0, 0]
        coverage = family.coverage
    }

    /// The bundled MesloLGS NF faces.
    fileprivate static func meslo(_ px: CGFloat) -> [CTFont] {
        func font(_ name: String, _ fallbackTraits: CTFontSymbolicTraits) -> CTFont {
            if UIFont(name: name, size: 12) != nil { return CTFontCreateWithName(name as CFString, px, nil) }
            let base = CTFontCreateUIFontForLanguage(.userFixedPitch, px, nil) ?? CTFontCreateWithName("Menlo" as CFString, px, nil)
            if fallbackTraits.isEmpty { return base }
            return CTFontCreateCopyWithSymbolicTraits(base, px, nil, fallbackTraits, fallbackTraits) ?? base
        }
        return [
            font("MesloLGS-NF-Regular", []),
            font("MesloLGS-NF-Bold", .traitBold),
            font("MesloLGS-NF-Italic", .traitItalic),
            font("MesloLGS-NF-Bold-Italic", [.traitBold, .traitItalic]),
        ]
    }
}
