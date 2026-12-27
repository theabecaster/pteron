import CoreText
import Metal
import UIKit
import XCTest
@testable import Pteron

/// The fonts an atlas draws with: Meslo exactly as before there was a choice, and another font
/// (Menlo, which every device has) inside a cell that is always usable.
final class TerminalFaceTests: XCTestCase {
    private let menlo = FontChoice(family: "Menlo", regular: "Menlo-Regular")
    /// Two of the fonts scripts/make-test-fonts.py wrote: every ASCII letter is a box, and there is
    /// nothing else in them. The first has a bold too, installed apart.
    private let box = FontChoice(family: "Pteron Box", regular: "PteronBox-Regular")
    private let huge = FontChoice(family: "Pteron Huge", regular: "PteronHuge-Regular")
    private let px: CGFloat = 36

    private func face(_ choice: FontChoice) throws -> TerminalFace {
        guard case .ready(let face) = TerminalFace.find(choice) else { return try XCTUnwrap(nil, "no \(choice.regular) here") }
        return face
    }

    /// Installs a test font until the test is over.
    private func install(_ name: String) throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "ttf")) as CFURL
        XCTAssertTrue(CTFontManagerRegisterFontsForURL(url, .process, nil), name)
        addTeardownBlock { CTFontManagerUnregisterFontsForURL(url, .process, nil) }
    }

    private func bytes(_ b: GhosttyGlyphRasterizer.Bitmap) -> [UInt8] {
        guard let pixels = b.pixels else { return [] }
        let width = Int(b.glyph.w) * (b.glyph.kind == GhosttyGlyph.color ? 4 : 1)
        return (0..<Int(b.glyph.h)).flatMap { Array(UnsafeBufferPointer(start: pixels + $0 * b.bytesPerRow, count: width)) }
    }

    private func ink(_ b: GhosttyGlyphRasterizer.Bitmap) -> Int { bytes(b).reduce(0) { $0 + Int($1) } }

    /// The one pixel gutter `draw(bounds:)` leaves is empty: nothing was cut off.
    private func isWhole(_ b: GhosttyGlyphRasterizer.Bitmap) -> Bool {
        let w = Int(b.glyph.w), h = Int(b.glyph.h), p = bytes(b)
        guard w > 2, h > 2 else { return false }
        return (0..<w).allSatisfy { p[$0] == 0 && p[(h - 1) * w + $0] == 0 }
            && (0..<h).allSatisfy { p[$0 * w] == 0 && p[$0 * w + w - 1] == 0 }
    }

    // MARK: Meslo

    /// The cell and the drawing as they were before a font could be chosen, written out here.
    private enum Before {
        static let names = ["MesloLGS-NF-Regular", "MesloLGS-NF-Bold", "MesloLGS-NF-Italic", "MesloLGS-NF-Bold-Italic"]

        static func measure(_ font: CTFont, scale: CGFloat) -> GhosttyCellMetrics {
            var chars: [UniChar] = Array("M".utf16)
            var glyph: [CGGlyph] = [0]
            CTFontGetGlyphsForCharacters(font, &chars, &glyph, 1)
            var advance = CGSize.zero
            CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &advance, 1)
            let ascent = CTFontGetAscent(font), descent = CTFontGetDescent(font), leading = CTFontGetLeading(font)
            let faceHeight = ascent + descent + leading
            let cellWidth = max(1, Int(advance.width.rounded()))
            let cellHeight = max(1, Int(faceHeight.rounded()))
            let fromBottom = (leading / 2 + descent + (CGFloat(cellHeight) - faceHeight) / 2).rounded()
            let baseline = cellHeight - Int(fromBottom)
            let thickness = max(1, Int(CTFontGetUnderlineThickness(font).rounded(.up)))
            let underlineTop = min(cellHeight - thickness,
                                   Int((CGFloat(baseline) - CTFontGetUnderlinePosition(font) - CGFloat(thickness) / 2).rounded()))
            let strikeTop = Int((CGFloat(baseline) - CTFontGetXHeight(font) / 2 - CGFloat(thickness) / 2).rounded())
            return GhosttyCellMetrics(cellWidth: cellWidth, cellHeight: cellHeight, baseline: baseline,
                                      underlineTop: max(0, underlineTop), underlineThickness: thickness,
                                      strikeTop: max(0, strikeTop), strikeThickness: thickness,
                                      boxThickness: thickness, scale: scale)
        }

        /// A glyph of Meslo's: the bitmap's box on the baseline (y up) and its bytes.
        static func draw(_ cp: UInt32, font: CTFont, limit: CGFloat, fit: Bool) -> (box: CGRect, bytes: [UInt8])? {
            guard let scalar = Unicode.Scalar(cp) else { return nil }
            var chars = Array(String(scalar).utf16)
            var glyphs = [CGGlyph](repeating: 0, count: chars.count)
            guard CTFontGetGlyphsForCharacters(font, &chars, &glyphs, chars.count), glyphs[0] != 0 else { return nil }
            var rect = CGRect.zero
            CTFontGetBoundingRectsForGlyphs(font, .horizontal, &glyphs, &rect, 1)
            guard rect.width > 0, rect.height > 0 else { return nil }
            var scale: CGFloat = 1
            if fit, rect.maxX > limit + 0.5 { scale = min(1, limit / max(rect.maxX, rect.width)) }
            let ink = rect.applying(CGAffineTransform(scaleX: scale, y: scale))
            let x0 = ink.minX.rounded(.down) - 1, x1 = ink.maxX.rounded(.up) + 1
            let y0 = ink.minY.rounded(.down) - 1, y1 = ink.maxY.rounded(.up) + 1
            let w = Int(x1 - x0), h = Int(y1 - y0)
            var out = [UInt8](repeating: 0, count: w * h)
            out.withUnsafeMutableBytes { p in
                let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
                ctx.setAllowsAntialiasing(true)
                ctx.setShouldAntialias(true)
                ctx.setAllowsFontSmoothing(false)
                ctx.setShouldSmoothFonts(false)
                ctx.setAllowsFontSubpixelPositioning(false)
                ctx.setShouldSubpixelPositionFonts(false)
                ctx.setAllowsFontSubpixelQuantization(false)
                ctx.setShouldSubpixelQuantizeFonts(false)
                ctx.setFillColor(gray: 1, alpha: 1)
                ctx.textMatrix = .identity
                ctx.translateBy(x: -x0, y: -y0)
                ctx.scaleBy(x: scale, y: scale)
                var position = CGPoint.zero
                CTFontDrawGlyphs(font, &glyphs, &position, 1, ctx)
            }
            return (CGRect(x: x0, y: y0, width: CGFloat(w), height: CGFloat(h)), out)
        }
    }

    /// With nothing chosen the cell is the same at every size and scale, so every pane claims the
    /// size it did, and every glyph is the same pixel for pixel in the same place.
    func testDefaultFaceIsIdentical() {
        for scale: CGFloat in [2, 3] {
            for step in 14...40 {
                let px = CGFloat(step) / 2 * scale
                XCTAssertEqual(FaceSet(px: px, scale: scale).metrics,
                               Before.measure(CTFontCreateWithName(Before.names[0] as CFString, px, nil), scale: scale), "\(px) px")
                XCTAssertEqual(GhosttyGlyphAtlas(pointSize: CGFloat(step) / 2, scale: scale).metrics,
                               FaceSet(px: px, scale: scale).metrics)
            }
        }
        for px: CGFloat in [22, 33, 36] {
            let faces = FaceSet(px: px, scale: 3)
            XCTAssertEqual(faces.fonts.count, 4, "nothing stands behind it")
            XCTAssertEqual(faces.strokes, [0, 0, 0, 0])
            XCTAssertEqual(faces.fonts.map { CTFontCopyPostScriptName($0) as String }, Before.names)
            let r = GhosttyGlyphRasterizer(faces)
            let m = faces.metrics
            var drawn = 0
            for style in 0..<4 {
                let font = CTFontCreateWithName(Before.names[style] as CFString, px, nil)
                for cp in Array(UInt32(0x21)...0x7e) + [0xe9, 0x416, 0x2192, 0xe0a0, 0xf115, 0xf408] {
                    let fit = GhosttyGlyphAtlas.isPrivateUse(cp)
                    guard let old = Before.draw(cp, font: font, limit: CGFloat(m.cellWidth), fit: fit) else {
                        XCTAssertNil(r.ownGlyph(cp, style: style))
                        continue
                    }
                    guard let own = r.ownGlyph(cp, style: style) else { XCTFail("\(cp) is gone"); continue }
                    XCTAssertEqual(own.face, style)
                    let new = r.draw(own.glyph, face: own.face, cells: 1, fit: fit)
                    XCTAssertEqual(bytes(new), old.bytes, "U+\(String(cp, radix: 16)) style \(style) at \(px) px")
                    XCTAssertEqual(Int(new.glyph.ox), Int(old.box.minX))
                    XCTAssertEqual(Int(new.glyph.oy), m.baseline - Int(old.box.maxY))
                    drawn += 1
                }
            }
            XCTAssertGreaterThan(drawn, 4 * 94)
        }
    }

    /// Clusters and CoreText's own choices start from the style's Meslo face, as before.
    func testDefaultFaceSendsTextToCoreTextInItsOwnStyle() {
        let r = GhosttyGlyphRasterizer(FaceSet(px: px, scale: 3))
        for style in 0..<4 {
            XCTAssertEqual(r.fallbackFace(style), style)
            XCTAssertEqual(bytes(r.draw(cluster: [0x65, 0x301], style: style, cells: 1)),
                           bytes(r.draw(text: "e\u{301}", face: style, cells: 1)))
        }
    }

    // MARK: Which fonts

    func testProportionalIsRefused() throws {
        XCTAssertEqual(TerminalFace.find(FontChoice(family: "Helvetica", regular: "Helvetica")), .notFixedWidth)
        XCTAssertEqual(TerminalFace.find(FontChoice(family: "Gone", regular: "Gone-Regular")), .missing)
        XCTAssertEqual(try face(menlo).choice, menlo)
    }

    /// The picker gives a family; its regular face is what is kept.
    func testAPickedFamilyIsItsRegularFace() {
        XCTAssertEqual(FontChoice(UIFontDescriptor(fontAttributes: [.family: "Menlo"])), menlo)
        XCTAssertEqual(FontChoice(UIFontDescriptor(name: "Menlo-Bold", size: 12)).family, "Menlo")
        XCTAssertEqual(FontChoice(RexFont.ui(12).fontDescriptor).family, FontChoice.pteron)
    }

    /// The regular file stays as it is, and still no atlas with a made-up bold may be used once the
    /// family's own is there, nor the other way round.
    func testAStyleThatComesOrGoesMakesAnotherFace() throws {
        try install("PteronBox-Regular")
        let alone = try face(box)
        XCTAssertEqual(alone, try face(box), "nothing changed, so no pane changes")
        let bold = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "PteronBox-Bold", withExtension: "ttf")) as CFURL
        XCTAssertTrue(CTFontManagerRegisterFontsForURL(bold, .process, nil))
        let both = try face(box)
        XCTAssertTrue(CTFontManagerUnregisterFontsForURL(bold, .process, nil))
        XCTAssertNotEqual(alone, both)
        let first = GhosttyGlyphAtlas.shared(face: alone, pointSize: 12, scale: 3)
        XCTAssertFalse(first === GhosttyGlyphAtlas.shared(face: both, pointSize: 12, scale: 3))
        XCTAssertGreaterThan(FaceSet(alone, px: px, scale: 3).strokes[1], 0)
        XCTAssertEqual(FaceSet(both, px: px, scale: 3).strokes[1], 0)
        XCTAssertEqual(try face(box), alone, "and back")
    }

    /// An atlas is made on the main thread, under the lock every pane's atlas is looked up with:
    /// it takes the faces that were found and never looks for them again.
    func testAnAtlasTakesTheFacesThatWereFound() throws {
        guard case .ready(let face) = TerminalFace.find(menlo, variant: { _, _ in nil }) else { return XCTFail("no Menlo here") }
        for px: CGFloat in [22, 36, 60] {
            let set = FaceSet(face, px: px, scale: 3)
            XCTAssertEqual(set.fonts.prefix(4).map { CTFontCopyPostScriptName($0) as String }, [String](repeating: "Menlo-Regular", count: 4))
            XCTAssertEqual(set.fonts.prefix(4).map { CTFontGetSize($0) }, [CGFloat](repeating: px, count: 4))
            XCTAssertEqual(set.coverage?.count, 8, "what the faces have is known too")
        }
        XCTAssertNil(FaceSet(px: px, scale: 3).coverage, "Meslo's is made on first use, as before")
    }

    // MARK: Broken metrics

    func testBrokenMetricsStayInsideTheCell() {
        let bad: [CGFloat] = [0, -1, 0.01, 0.3, 1, 5, 1000, .nan, .infinity, -.infinity]
        for px: CGFloat in [7, 22, 60] {
            for ascent in bad {
                for descent in bad {
                    for leading: CGFloat in [0, 0.2, 50, .nan, -3] {
                        for other in bad {
                            let n = FaceNumbers(advance: other * px, ascent: ascent * px, descent: descent * px, leading: leading * px,
                                                underlineThickness: other * px, underlinePosition: -other * px, xHeight: other * px)
                            let m = GhosttyCellMetrics(n.held(px: px), scale: 3)
                            let ok = m.cellHeight >= Int(px.rounded()) && m.cellHeight <= Int((px * 1.8).rounded())
                                && m.cellWidth >= 1 && m.cellWidth <= Int((px * 1.5).rounded())
                                && m.baseline >= m.cellHeight / 2 && m.baseline < m.cellHeight
                                && m.underlineThickness >= 1 && m.underlineThickness <= max(1, Int((px * 0.12).rounded(.up)))
                                && m.boxThickness == m.underlineThickness
                                && m.underlineTop >= m.baseline - 1 && m.underlineTop + m.underlineThickness <= m.cellHeight
                                && m.strikeTop >= 0 && m.strikeTop + m.strikeThickness <= m.baseline + 1
                            if !ok { return XCTFail("\(n) at \(px): \(m)") }
                        }
                    }
                }
            }
        }
    }

    func testASoundFontKeepsItsNumbers() {
        for name in ["Menlo-Regular", "Courier"] {
            let n = FaceNumbers(CTFontCreateWithName(name as CFString, px, nil)), held = n.held(px: px)
            XCTAssertEqual(held.advance, n.advance, name)
            XCTAssertEqual(held.ascent, n.ascent, accuracy: 0.001, name)
            XCTAssertEqual(held.descent, n.descent, accuracy: 0.001, name)
            XCTAssertEqual(held.xHeight, n.xHeight, name)
        }
    }

    // MARK: Bold and italic

    func testFamilyBoldIsNotDoubled() throws {
        let set = FaceSet(try face(menlo), px: px, scale: 3)
        XCTAssertEqual(set.fonts.prefix(4).map { CTFontCopyPostScriptName($0) as String },
                       ["Menlo-Regular", "Menlo-Bold", "Menlo-Italic", "Menlo-BoldItalic"])
        XCTAssertEqual(set.strokes, [CGFloat](repeating: 0, count: 8))
        XCTAssertTrue(set.fonts.allSatisfy { CTFontGetMatrix($0).c == 0 }, "nor slanted")
    }

    func testMissingFacesAreMadeUpFromTheClosestOne() throws {
        func make(_ has: [CTFontSymbolicTraits]) throws -> FaceSet {
            guard case .ready(let face) = TerminalFace.find(menlo, variant: { has.contains($1) ? FaceFamily.variant($0, $1) : nil }) else {
                return try XCTUnwrap(nil, "no Menlo here")
            }
            return FaceSet(face, px: px, scale: 3)
        }
        func names(_ s: FaceSet) -> [String] { s.fonts.prefix(4).map { CTFontCopyPostScriptName($0) as String } }
        func slants(_ s: FaceSet) -> [Bool] { s.fonts.prefix(4).map { CTFontGetMatrix($0).c > 0 } }
        func outlined(_ s: FaceSet) -> [Bool] { s.strokes.prefix(4).map { $0 > 0 } }

        let none = try make([])
        XCTAssertEqual(names(none), [String](repeating: "Menlo-Regular", count: 4))
        XCTAssertEqual(slants(none), [false, false, true, true])
        XCTAssertEqual(outlined(none), [false, true, false, true])
        let bold = try make([.traitBold])
        XCTAssertEqual(names(bold), ["Menlo-Regular", "Menlo-Bold", "Menlo-Regular", "Menlo-Bold"])
        XCTAssertEqual(slants(bold), [false, false, true, true])
        XCTAssertEqual(outlined(bold), [false, false, false, false], "a real bold is never made bolder")
        let italic = try make([.traitItalic])
        XCTAssertEqual(names(italic), ["Menlo-Regular", "Menlo-Regular", "Menlo-Italic", "Menlo-Italic"])
        XCTAssertEqual(slants(italic), [false, false, false, false])
        XCTAssertEqual(outlined(italic), [false, true, false, true])

        // Every face is as wide as regular, so text never shifts.
        for set in [none, bold, italic] {
            for font in set.fonts.prefix(4) {
                XCTAssertTrue(TerminalFace.sameWidth(FaceNumbers.advance(font), FaceNumbers.advance(set.fonts[0])))
            }
        }
        // Made-up faces are drawn whole, and bold has more ink.
        let r = GhosttyGlyphRasterizer(none)
        for cp in UInt32(0x21)...0x7e {
            var drawn: [Int] = []
            for style in 0..<4 {
                let own = try XCTUnwrap(r.ownGlyph(cp, style: style))
                let b = r.draw(own.glyph, face: own.face, cells: 1, fit: false)
                XCTAssertTrue(isWhole(b), "U+\(String(cp, radix: 16)) style \(style) is cut")
                drawn.append(ink(b))
            }
            XCTAssertGreaterThan(drawn[1], drawn[0])
            XCTAssertGreaterThan(drawn[3], drawn[2])
        }
        let plain = ink(r.draw(cluster: [0x65, 0x301], style: 0, cells: 1))
        let made = r.draw(cluster: [0x65, 0x301], style: 1, cells: 1)
        XCTAssertTrue(isWhole(made))
        XCTAssertGreaterThan(ink(made), plain, "a letter with an accent is bold too")
    }

    // MARK: Ink larger than its cells

    /// Advances say nothing about ink. Letters 25 times the text size would fill the pages before
    /// one screen is built, and no frame would ever be drawn.
    func testAFontWithHugeInkStillDrawsAWholeFrame() throws {
        try install("PteronHuge-Regular")
        let huge = try face(huge)
        let atlas = GhosttyGlyphAtlas(face: huge, pointSize: 12, scale: 3)
        let m = atlas.metrics
        let core = GhosttyCore(cols: 47, rows: 8)
        // Every letter in the four styles, two rows each.
        let letters = String(String.UnicodeScalarView((UInt32(0x21)...0x7e).compactMap(Unicode.Scalar.init)))
        core.feed(Array(["", "1", "3", "1;3"].map { "\u{1b}[0;\($0)m\(letters)" }.joined().utf8))
        core.sync()
        let renderer = GhosttyRenderer(core: core, atlas: atlas)
        let device = try XCTUnwrap(GhosttyMetal.shared).device
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 47 * m.cellWidth, height: 8 * m.cellHeight, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        XCTAssertTrue(renderer.renderOffscreen(into: try XCTUnwrap(device.makeTexture(descriptor: d))), "a frame")
        XCTAssertEqual(renderer.frame.rows.reduce(0) { $0 + $1.glyphs.count }, 4 * 94, "with every letter")
        XCTAssertEqual(atlas.generation, 0, "and room left in the pages")
        // Clusters go another way.
        for cells in 1...2 {
            let g = GhosttyGlyphRasterizer(FaceSet(huge, px: px, scale: 3)).draw(text: "AB", face: 1, cells: cells).glyph
            XCTAssertLessThanOrEqual(Int(g.w), (cells + 1) * m.cellWidth + 6)
            XCTAssertLessThanOrEqual(Int(g.h), 2 * m.cellHeight + 6)
        }
    }

    func testASoundFontKeepsItsInk() throws {
        for choice in [menlo, FontChoice(family: "Courier", regular: "Courier")] {
            let set = FaceSet(try face(choice), px: px, scale: 3)
            let r = GhosttyGlyphRasterizer(set)
            for style in 0..<4 where set.strokes[style] == 0 {
                for cp in UInt32(0x21)...0x7e {
                    let own = try XCTUnwrap(r.ownGlyph(cp, style: style))
                    var g = own.glyph, rect = CGRect.zero
                    CTFontGetBoundingRectsForGlyphs(set.fonts[style], .horizontal, &g, &rect, 1)
                    let b = r.draw(own.glyph, face: own.face, cells: 1, fit: false).glyph
                    XCTAssertEqual(Int(b.w), Int(rect.maxX.rounded(.up) - rect.minX.rounded(.down)) + 2, "\(choice.regular) \(cp)")
                    XCTAssertEqual(Int(b.h), Int(rect.maxY.rounded(.up) - rect.minY.rounded(.down)) + 2, "\(choice.regular) \(cp)")
                }
            }
        }
    }

    // MARK: Meslo behind another font

    /// A letter the font has with a mark it lacks: CoreText takes another font for both, and a
    /// made-up bold still shows.
    func testAClusterTheFontLacksAPartOfKeepsItsStyle() throws {
        try install("PteronBox-Regular")
        let r = GhosttyGlyphRasterizer(FaceSet(try face(box), px: px, scale: 3))
        for cluster in [[0x78, 0x301], [0x67, 0x333]] as [[UInt32]] {
            XCTAssertNotEqual(r.ownGlyph(cluster[1], style: 0)?.face, 0, "the test font has no marks")
            // Read at once: a bitmap is good until the next draw.
            let drawn = (0..<4).map { style -> [UInt8] in
                let b = r.draw(cluster: cluster, style: style, cells: 1)
                XCTAssertTrue(isWhole(b), "style \(style) is cut")
                return bytes(b)
            }
            func ink(_ style: Int) -> Int { drawn[style].reduce(0) { $0 + Int($1) } }
            XCTAssertGreaterThan(ink(1), ink(0), "bold")
            XCTAssertGreaterThan(ink(3), ink(2), "bold italic")
            XCTAssertNotEqual(drawn[2], drawn[0], "italic")
        }
    }

    func testIconFallsBackToMesloAndFitsItsCell() throws {
        for size: CGFloat in [7, 11, 20] {
            let atlas = GhosttyGlyphAtlas(face: try face(menlo), pointSize: size, scale: 3)
            let m = atlas.metrics
            var drawn = 0
            for cp in [0xe0a0, 0xe5ff, 0xe70c, 0xf015, 0xf07b, 0xf115, 0xf121, 0xf17c, 0xf408, 0xf0e7] as [UInt32] {
                for style in 0..<4 {
                    for cells in 1...2 {
                        let g = atlas.glyph(cp, style: style, cells: cells)
                        if GhosttySprites.isSprite(cp) { continue }
                        XCTAssertEqual(g.kind, GhosttyGlyph.mask, "U+\(String(cp, radix: 16))")
                        // The bitmap has a pixel of its own around the ink.
                        XCTAssertGreaterThanOrEqual(Int(g.ox), -1)
                        XCTAssertGreaterThanOrEqual(Int(g.oy), -1)
                        XCTAssertLessThanOrEqual(Int(g.ox) + Int(g.w), cells * m.cellWidth + 2, "U+\(String(cp, radix: 16)) at \(size)")
                        XCTAssertLessThanOrEqual(Int(g.oy) + Int(g.h), m.cellHeight + 2, "U+\(String(cp, radix: 16)) at \(size)")
                        drawn += 1
                    }
                }
            }
            XCTAssertGreaterThan(drawn, 40)
        }
    }

    /// The worker, and a frame that leaves slow glyphs to it, find Meslo behind the font as well:
    /// such an icon is there in the first frame.
    func testAFrameDrawsAFallbackIconAtOnce() throws {
        let atlas = GhosttyGlyphAtlas(face: try face(menlo), pointSize: 12, scale: 3)
        atlas.lock()
        atlas.defersSlowGlyphs = true
        XCTAssertEqual(atlas.glyph(0xf115, style: 0, cells: 1).kind, GhosttyGlyph.mask)
        XCTAssertEqual(atlas.glyph(0x65e5, style: 0, cells: 2).kind, GhosttyGlyph.pending, "CJK is CoreText's")
        let count = atlas.rasterCount
        _ = atlas.glyph(0xf115, style: 0, cells: 1)
        XCTAssertEqual(atlas.rasterCount, count, "cached")
        atlas.unlock()
        atlas.waitForHelper()
    }

    func testAtlasesAreSharedByFont() throws {
        let face = try face(menlo)
        let meslo = GhosttyGlyphAtlas.shared(face: nil, pointSize: 12, scale: 3)
        let other = GhosttyGlyphAtlas.shared(face: face, pointSize: 12, scale: 3)
        XCTAssertTrue(meslo === GhosttyGlyphAtlas.shared(face: nil, pointSize: 12, scale: 3))
        XCTAssertTrue(other === GhosttyGlyphAtlas.shared(face: face, pointSize: 12, scale: 3))
        XCTAssertFalse(meslo === other)
        let replaced = TerminalFace(choice: face.choice, source: face.source + " 2", family: face.family)
        XCTAssertFalse(other === GhosttyGlyphAtlas.shared(face: replaced, pointSize: 12, scale: 3), "another font under the same name")
    }

    // MARK: A change of font while the screen is held

    /// A pane that comes back holds its last screen while its stream catches up. Rows kept that way
    /// point into the atlas they were built from, whatever font is chosen meanwhile.
    func testAHeldScreenIsDrawnInItsOwnFontUntilTheHoldEnds() throws {
        let old = GhosttyGlyphAtlas(pointSize: 12, scale: 2), new = GhosttyGlyphAtlas(face: try face(menlo), pointSize: 15, scale: 2)
        let core = GhosttyCore(cols: 20, rows: 4)
        core.feed(Array("left here".utf8))
        core.sync()
        let renderer = GhosttyRenderer(core: core, atlas: old)
        renderer.setFocused(false)
        let width = 20 * new.metrics.cellWidth, height = 4 * new.metrics.cellHeight
        let device = try XCTUnwrap(GhosttyMetal.shared).device
        func draw() throws -> [UInt8] {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            let texture = try XCTUnwrap(device.makeTexture(descriptor: d))
            XCTAssertTrue(renderer.renderOffscreen(into: texture))
            var out = [UInt8](repeating: 0, count: width * height * 4)
            texture.getBytes(&out, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            return out
        }
        let left = try draw()

        core.setCatchUpHold(true, limited: false)
        let source = GhosttyCore(cols: 20, rows: 4)
        source.feed(Array("new".utf8))
        source.sync()
        core.restore(snapshot: try XCTUnwrap(source.encodeSnapshot())) { _ in }
        core.sync()
        // Glyphs of its own, at places the old rows know nothing of.
        for cp in (UInt32(0x21)...0x7e).reversed() { _ = new.asciiGlyph(cp, style: 0) }
        renderer.setAtlas(new)
        XCTAssertTrue(try draw() == left, "the screen the person left, pixel for pixel")
        XCTAssertTrue(renderer.frame.atlas === old)

        core.setCatchUpHold(false)
        XCTAssertFalse(try draw() == left)
        XCTAssertTrue(renderer.frame.atlas === new, "the first new rows are in the new font")
        XCTAssertEqual(renderer.frame.rows[0].glyphs.count, 3)
    }
}
