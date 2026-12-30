import CoreGraphics
import CoreText
import Foundation
import QuartzCore
import Synchronization
import UIKit

/// Pixel metrics of one cell. Everything is whole pixels at the layer's scale, so glyphs and
/// lines land on pixel boundaries.
struct GhosttyCellMetrics: Equatable {
    var cellWidth: Int
    var cellHeight: Int
    /// From the top of the cell down to the baseline.
    var baseline: Int
    var underlineTop: Int
    var underlineThickness: Int
    var strikeTop: Int
    var strikeThickness: Int
    /// The light line width of box drawing.
    var boxThickness: Int
    var scale: CGFloat

    var cellSizePoints: CGSize {
        CGSize(width: CGFloat(cellWidth) / scale, height: CGFloat(cellHeight) / scale)
    }
}

extension GhosttyCellMetrics {
    /// Cell metrics the way Ghostty's `font/Metrics.zig` derives them: round the advance and the
    /// line height to whole pixels, then centre the face in the rounded cell.
    init(_ font: FaceNumbers, scale: CGFloat) {
        let ascent = font.ascent, descent = font.descent, leading = font.leading
        let faceHeight = ascent + descent + leading
        let cellWidth = max(1, Int(font.advance.rounded()))
        let cellHeight = max(1, Int(faceHeight.rounded()))
        // Baseline from the bottom: half the line gap plus the descent, shifted to keep the face centred.
        let fromBottom = (leading / 2 + descent + (CGFloat(cellHeight) - faceHeight) / 2).rounded()
        let baseline = cellHeight - Int(fromBottom)
        let thickness = max(1, Int(font.underlineThickness.rounded(.up)))
        // CoreText's underline position is the line's centre, negative below the baseline.
        let underlineTop = min(cellHeight - thickness,
                               Int((CGFloat(baseline) - font.underlinePosition - CGFloat(thickness) / 2).rounded()))
        let strikeTop = Int((CGFloat(baseline) - font.xHeight / 2 - CGFloat(thickness) / 2).rounded())
        self.init(cellWidth: cellWidth, cellHeight: cellHeight, baseline: baseline,
                  underlineTop: max(0, underlineTop), underlineThickness: thickness,
                  strikeTop: max(0, strikeTop), strikeThickness: thickness,
                  boxThickness: thickness, scale: scale)
    }
}

/// Where a rasterized glyph sits in an atlas and how to place it in its cell.
struct GhosttyGlyph {
    static let empty: UInt8 = 0
    static let mask: UInt8 = 1
    static let color: UInt8 = 2
    /// Being drawn on the atlas's glyph worker. Nothing to show yet: leave it out and build the
    /// row again once `GhosttyGlyphAtlas.arrivals` has moved. A pending glyph has no place in a
    /// page; inside the atlas its `u` and `v` hold the frame stamp of the last lookup instead.
    static let pending: UInt8 = 0xfe
    static let unknown: UInt8 = 0xff

    var u: UInt16 = 0
    var v: UInt16 = 0
    var w: UInt16 = 0
    var h: UInt16 = 0
    /// Offset of the bitmap's top-left from the cell's top-left.
    var ox: Int16 = 0
    var oy: Int16 = 0
    var kind: UInt8 = GhosttyGlyph.empty
}

/// A growable bitmap with shelf packing. CPU side only; the renderer mirrors it into a texture.
final class GhosttyAtlasPage {
    let width: Int
    private(set) var height: Int
    let maxHeight: Int
    let bytesPerPixel: Int
    private(set) var pixels: UnsafeMutablePointer<UInt8>
    private var shelfX = 1
    private var shelfY = 1
    private var shelfHeight = 0
    /// The box of pixels changed since the renderer last uploaded. Empty when
    /// `dirtyMinY >= dirtyMaxY`.
    private(set) var dirtyMinX = Int.max
    private(set) var dirtyMaxX = 0
    private(set) var dirtyMinY = Int.max
    private(set) var dirtyMaxY = 0
    /// Bumped when the texture that mirrors this page must be replaced by a new one: the bitmap
    /// was reallocated, or it was wiped. A wipe puts new glyphs where old ones were, and frames
    /// already handed to the GPU may still read the old ones from the old texture.
    private(set) var textureGeneration = 0

    init(width: Int, height: Int, maxHeight: Int, bytesPerPixel: Int) {
        self.width = width
        self.height = height
        self.maxHeight = maxHeight
        self.bytesPerPixel = bytesPerPixel
        pixels = .allocate(capacity: width * height * bytesPerPixel)
        pixels.initialize(repeating: 0, count: width * height * bytesPerPixel)
    }

    deinit { pixels.deallocate() }

    var bytesPerRow: Int { width * bytesPerPixel }

    /// Rows that hold glyphs, from the top. Nothing below them is ever sampled.
    var usedHeight: Int { min(height, shelfY + shelfHeight + 1) }

    /// Reserves `w` × `h` pixels with a one pixel gutter. Grows the page if needed. Nil when full.
    func allocate(_ w: Int, _ h: Int) -> (x: Int, y: Int)? {
        guard w + 2 <= width else { return nil }
        if shelfX + w + 1 > width {
            shelfY += shelfHeight + 1
            shelfX = 1
            shelfHeight = 0
        }
        while shelfY + h + 1 > height {
            guard height < maxHeight else { return nil }
            grow()
        }
        let pos = (shelfX, shelfY)
        shelfX += w + 1
        shelfHeight = max(shelfHeight, h)
        return pos
    }

    private func grow() {
        let newHeight = min(maxHeight, height * 2)
        let fresh = UnsafeMutablePointer<UInt8>.allocate(capacity: width * newHeight * bytesPerPixel)
        fresh.initialize(repeating: 0, count: width * newHeight * bytesPerPixel)
        fresh.update(from: pixels, count: width * height * bytesPerPixel)
        pixels.deallocate()
        pixels = fresh
        height = newHeight
        // The renderer makes a new texture and fills it with the rows in use (`markUsedDirty`).
        textureGeneration += 1
    }

    /// Copies `h` rows of `w` pixels from `src` (with `srcBytesPerRow`) to (x, y).
    func write(x: Int, y: Int, w: Int, h: Int, from src: UnsafePointer<UInt8>, srcBytesPerRow: Int) {
        for row in 0..<h {
            (pixels + ((y + row) * width + x) * bytesPerPixel)
                .update(from: src + row * srcBytesPerRow, count: w * bytesPerPixel)
        }
        dirtyMinX = min(dirtyMinX, x)
        dirtyMaxX = max(dirtyMaxX, x + w)
        dirtyMinY = min(dirtyMinY, y)
        dirtyMaxY = max(dirtyMaxY, y + h)
    }

    func clearDirty() {
        dirtyMinX = Int.max
        dirtyMaxX = 0
        dirtyMinY = Int.max
        dirtyMaxY = 0
    }

    /// Everything in use must be uploaded again (a new texture).
    func markUsedDirty() {
        dirtyMinX = 0
        dirtyMaxX = width
        dirtyMinY = 0
        dirtyMaxY = usedHeight
    }

    /// Forgets every glyph. Nothing is marked dirty: the renderer starts a new texture
    /// (`textureGeneration`) and uploads the rows in use by then.
    func reset() {
        pixels.update(repeating: 0, count: width * height * bytesPerPixel)
        shelfX = 1
        shelfY = 1
        shelfHeight = 0
        clearDirty()
        textureGeneration += 1
    }
}

/// Draws glyphs with CoreText into scratch bitmaps of its own.
///
/// It shares only the fonts and the metrics, which never change, so each thread that draws has
/// one: the atlas keeps one for glyphs drawn inside a frame and one for its glyph worker.
final class GhosttyGlyphRasterizer {
    /// A drawn glyph. `pixels` points into a scratch bitmap and is good until the next draw.
    struct Bitmap {
        /// Size, offset and kind. The atlas fills in the position.
        var glyph = GhosttyGlyph()
        var pixels: UnsafePointer<UInt8>?
        var bytesPerRow = 0
    }

    /// `FaceSet.fonts`. A face is an index in it: the four styles, then Meslo's four behind
    /// another font. With Meslo chosen there are only the four.
    let fonts: [CTFont]
    private let strokes: [CGFloat]
    let metrics: GhosttyCellMetrics
    // Scratch bitmaps, reused for every glyph.
    private var maskScratch: Scratch?
    private var colorScratch: Scratch?
    /// One per face. Building it per glyph showed in the cost of a fallback glyph.
    private let lineAttributes: [[NSAttributedString.Key: Any]]

    private final class Scratch {
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let data: UnsafeMutablePointer<UInt8>
        let context: CGContext

        init?(width: Int, height: Int, color: Bool) {
            self.width = width
            self.height = height
            bytesPerRow = width * (color ? 4 : 1)
            data = .allocate(capacity: bytesPerRow * height)
            data.initialize(repeating: 0, count: bytesPerRow * height)
            let space = color ? CGColorSpaceCreateDeviceRGB() : CGColorSpaceCreateDeviceGray()
            // BGRA premultiplied, the layout of MTLPixelFormat.bgra8Unorm.
            let info = color
                ? CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
                : CGImageAlphaInfo.none.rawValue
            guard let ctx = CGContext(data: data, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow, space: space, bitmapInfo: info) else {
                data.deallocate()
                return nil
            }
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            // Grayscale antialiasing at whole-pixel origins: crisp, and the same on every background.
            ctx.setAllowsFontSmoothing(false)
            ctx.setShouldSmoothFonts(false)
            ctx.setAllowsFontSubpixelPositioning(false)
            ctx.setShouldSubpixelPositionFonts(false)
            ctx.setAllowsFontSubpixelQuantization(false)
            ctx.setShouldSubpixelQuantizeFonts(false)
            if color { ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1) } else { ctx.setFillColor(gray: 1, alpha: 1) }
            context = ctx
        }

        deinit { data.deallocate() }

        func clear() { data.update(repeating: 0, count: bytesPerRow * height) }
    }

    init(_ faces: FaceSet) {
        fonts = faces.fonts
        strokes = faces.strokes
        metrics = faces.metrics
        lineAttributes = fonts.map { font in
            [NSAttributedString.Key(kCTFontAttributeName as String): font,
             NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true]
        }
    }

    /// The glyph for `cp` in one of our own faces, the chosen font's or else Meslo's behind it.
    /// Nil if neither has it. Cheap: a table lookup.
    func ownGlyph(_ cp: UInt32, style: Int) -> (glyph: CGGlyph, face: Int)? {
        guard let scalar = Unicode.Scalar(cp) else { return nil }
        var chars = Array(String(scalar).utf16)
        var out = [CGGlyph](repeating: 0, count: chars.count)
        for face in stride(from: style, to: fonts.count, by: 4)
        where CTFontGetGlyphsForCharacters(fonts[face], &chars, &out, chars.count) && out[0] != 0 {
            return (out[0], face)
        }
        return nil
    }

    /// The face that text goes to CoreText in when the chosen font lacks it: Meslo's.
    func fallbackFace(_ style: Int) -> Int { fonts.count - 4 + style }

    /// A glyph of one of our own faces, drawn at its natural position on the baseline. With
    /// `fit` (icons), a glyph wider than its cells is scaled down to fit them. Meslo's glyphs
    /// behind another font always stay inside their cells.
    func draw(_ glyph: CGGlyph, face: Int, cells: Int, fit: Bool) -> Bitmap {
        let font = fonts[face]
        var g = glyph
        var rect = CGRect.zero
        CTFontGetBoundingRectsForGlyphs(font, .horizontal, &g, &rect, 1)
        guard rect.width > 0, rect.height > 0 else { return Bitmap() }
        if face >= 4 { return drawInside(rect, cells: cells, glyph: g, font: font) }
        var scale: CGFloat = 1
        let limit = CGFloat(cells * metrics.cellWidth)
        if fit, rect.maxX > limit + 0.5 {
            scale = min(1, limit / max(rect.maxX, rect.width))
        }
        if fonts.count > 4 { scale = min(scale, bounding(rect, cells: cells)) }
        guard scale > 0 else { return Bitmap() }
        var bounds = rect.applying(CGAffineTransform(scaleX: scale, y: scale))
        // An icon is a picture: it has no bold.
        let stroke = fit ? 0 : strokes[face]
        if stroke > 0 { bounds = bounds.insetBy(dx: -stroke / 2, dy: -stroke / 2) }
        return draw(bounds: bounds, color: false) { ctx in
            if stroke > 0 { Self.embolden(ctx, by: stroke) }
            ctx.scaleBy(x: scale, y: scale)
            var position = CGPoint.zero
            CTFontDrawGlyphs(font, &g, &position, 1, ctx)
        }
    }

    /// How far down a chosen font's ink is scaled to reach at most half a cell out of its cells on
    /// each side. A sound font's stays as it is; without a bound, letters many cells large fill
    /// the pages before one screen is built, over and over. 0 for ink that is no size at all.
    private func bounding(_ ink: CGRect, cells: Int) -> CGFloat {
        guard ink.minX.isFinite, ink.minY.isFinite, ink.maxX.isFinite, ink.maxY.isFinite else { return 0 }
        let w = CGFloat(metrics.cellWidth), h = CGFloat(metrics.cellHeight), up = CGFloat(metrics.baseline)
        let reach = [(-ink.minX, w / 2), (ink.maxX, (CGFloat(cells) + 0.5) * w), (ink.maxY, up + h / 2), (-ink.minY, h - up + h / 2)]
        return reach.reduce(1) { $1.0 > $1.1 ? min($0, $1.1 / $1.0) : $0 }
    }

    /// Meslo's glyph on another font's baseline: scaled down where it is larger than its cells,
    /// and moved where it would stick out of them.
    private func drawInside(_ rect: CGRect, cells: Int, glyph: CGGlyph, font: CTFont) -> Bitmap {
        let width = CGFloat(cells * metrics.cellWidth), height = CGFloat(metrics.cellHeight)
        let top = CGFloat(metrics.baseline), bottom = top - height
        let scale = min(1, width / rect.width, height / rect.height)
        let ink = rect.applying(CGAffineTransform(scaleX: scale, y: scale))
        let dx = ink.minX < 0 ? -ink.minX : min(0, width - ink.maxX)
        let dy = ink.minY < bottom ? bottom - ink.minY : min(0, top - ink.maxY)
        return draw(bounds: ink.offsetBy(dx: dx, dy: dy), color: false) { ctx in
            ctx.translateBy(x: dx, y: dy)
            ctx.scaleBy(x: scale, y: scale)
            var g = glyph
            var position = CGPoint.zero
            CTFontDrawGlyphs(font, &g, &position, 1, ctx)
        }
    }

    /// Letters are drawn with an outline of their own colour from here on. Part of the graphics
    /// state, which `draw(bounds:)` restores.
    private static func embolden(_ ctx: CGContext, by width: CGFloat) {
        ctx.setTextDrawingMode(.fillStroke)
        ctx.setStrokeColor(gray: 1, alpha: 1)
        ctx.setLineWidth(width)
        ctx.setLineJoin(.round)
    }

    /// A grapheme cluster, in the face that has its base character.
    func draw(cluster: [UInt32], style: Int, cells: Int) -> Bitmap {
        let face = fonts.count == 4 ? style : cluster.first.flatMap { ownGlyph($0, style: style)?.face } ?? fallbackFace(style)
        return draw(text: GhosttyGlyphAtlas.text(cluster), face: face, cells: cells)
    }

    /// Text CoreText lays out for us, with font fallback (CJK, symbols, emoji, clusters). Scaled
    /// down if it is larger than its cells; colour glyphs (emoji) are centred in them.
    ///
    /// This is the slow path: CoreText looks for a font that has the text, and the first use of
    /// a fallback font in the process loads it (hundreds of milliseconds were measured).
    func draw(text: String, face: Int, cells: Int) -> Bitmap {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: lineAttributes[face]))
        var isColor = false
        for run in (CTLineGetGlyphRuns(line) as? [CTRun]) ?? [] {
            let attrs = CTRunGetAttributes(run) as NSDictionary
            if let f = attrs[kCTFontAttributeName as String] {
                // swiftlint:disable:next force_cast
                if CTFontGetSymbolicTraits(f as! CTFont).contains(.traitColorGlyphs) { isColor = true }
            }
        }
        let isChosen = face < fonts.count - 4
        // An emoji made from a letter (a keycap) looks as it does in Meslo: never slanted.
        if isChosen, isColor { return draw(text: text, face: fallbackFace(face), cells: cells) }
        guard let scratch = scratch(color: isColor, width: 16, height: 16) else { return Bitmap() }
        scratch.context.textMatrix = .identity
        scratch.context.textPosition = .zero
        let image = CTLineGetImageBounds(line, scratch.context)
        guard image.width > 0, image.height > 0, image.width.isFinite, image.height.isFinite else { return Bitmap() }
        let advance = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let limitW = CGFloat(cells * metrics.cellWidth), limitH = CGFloat(metrics.cellHeight)
        var scale: CGFloat = 1
        let widest = max(advance, image.maxX)
        if widest > limitW + 0.5 { scale = min(scale, limitW / widest) }
        if image.height > limitH { scale = min(scale, limitH / image.height) }
        if isChosen { scale = min(scale, bounding(image, cells: cells)) }
        var dx: CGFloat = 0, dy: CGFloat = 0
        if isColor {
            // Centre the picture in its cells. `dy` is relative to the baseline, y up.
            dx = ((limitW - image.width * scale) / 2 - image.minX * scale).rounded()
            let bottom = (limitH - image.height * scale) / 2
            dy = (bottom - CGFloat(metrics.cellHeight - metrics.baseline) - image.minY * scale).rounded()
        } else if advance * scale < limitW - 0.5 {
            dx = ((limitW - advance * scale) / 2).rounded()
        }
        var bounds = image.applying(CGAffineTransform(scaleX: scale, y: scale)).offsetBy(dx: dx, dy: dy)
        // Also where the chosen font lacks a mark and CoreText took another for the whole cluster: it
        // follows the face, which has no bold of its own when there is an outline, and leans with it.
        // Not Meslo instead: its marks take room of their own, so the letter would be drawn small.
        let stroke = strokes[face]
        if stroke > 0 { bounds = bounds.insetBy(dx: -stroke / 2, dy: -stroke / 2) }
        return draw(bounds: bounds, color: isColor) { ctx in
            if stroke > 0 { Self.embolden(ctx, by: stroke) }
            ctx.translateBy(x: dx, y: dy)
            ctx.scaleBy(x: scale, y: scale)
            ctx.textPosition = .zero
            CTLineDraw(line, ctx)
        }
    }

    private func scratch(color: Bool, width: Int, height: Int) -> Scratch? {
        let current = color ? colorScratch : maskScratch
        if let s = current, s.width >= width, s.height >= height { return s }
        let w = max(width, 4 * metrics.cellWidth + 8, current?.width ?? 0)
        let h = max(height, 2 * metrics.cellHeight + 8, current?.height ?? 0)
        let s = Scratch(width: w, height: h, color: color)
        if color { colorScratch = s } else { maskScratch = s }
        return s
    }

    /// Draws into the scratch bitmap.
    /// `bounds` is the ink box relative to the pen origin on the baseline, y up, in pixels.
    /// `body` draws with the same origin.
    private func draw(bounds: CGRect, color: Bool, _ body: (CGContext) -> Void) -> Bitmap {
        let x0 = Int(bounds.minX.rounded(.down)) - 1, x1 = Int(bounds.maxX.rounded(.up)) + 1
        let y0 = Int(bounds.minY.rounded(.down)) - 1, y1 = Int(bounds.maxY.rounded(.up)) + 1
        let w = x1 - x0, h = y1 - y0
        guard w > 0, h > 0, w < 1024, h < 1024, let s = scratch(color: color, width: w, height: h) else { return Bitmap() }
        s.clear()
        let ctx = s.context
        ctx.saveGState()
        // The text matrix isn't part of the graphics state, and CTLineDraw leaves it changed.
        ctx.textMatrix = .identity
        // The bitmap's memory starts at its top row; our box occupies the bottom-left w × h.
        ctx.translateBy(x: CGFloat(-x0), y: CGFloat(-y0))
        body(ctx)
        ctx.restoreGState()
        var g = GhosttyGlyph()
        g.kind = color ? GhosttyGlyph.color : GhosttyGlyph.mask
        g.w = UInt16(w)
        g.h = UInt16(h)
        g.ox = Int16(clamping: x0)
        g.oy = Int16(clamping: metrics.baseline - y1)
        return Bitmap(glyph: g, pixels: UnsafePointer(s.data + (s.height - h) * s.bytesPerRow), bytesPerRow: s.bytesPerRow)
    }
}

/// Work for the glyph worker: the newest request comes out first, and when it is full the
/// oldest one falls out. Both in constant time. Storage grows with use, up to `limit`.
struct GhosttyRequestStack<T> {
    let limit: Int
    private var slots: [T?]
    /// Where the next push goes. The oldest element is `count` slots before it.
    private var head = 0
    private(set) var count = 0

    init(limit: Int) {
        self.limit = max(1, limit)
        slots = Array(repeating: nil, count: min(self.limit, 64))
    }

    var isEmpty: Bool { count == 0 }

    /// Returns the oldest element if it had to make room.
    @discardableResult
    mutating func push(_ value: T) -> T? {
        var evicted: T?
        if count == slots.count {
            if slots.count < limit {
                grow()
            } else {
                // Full: `head` is also where the oldest element sits.
                evicted = slots[head]
                count -= 1
            }
        }
        slots[head] = value
        head = head + 1 == slots.count ? 0 : head + 1
        count += 1
        return evicted
    }

    mutating func pop() -> T? {
        guard count > 0 else { return nil }
        head = head == 0 ? slots.count - 1 : head - 1
        let value = slots[head]
        slots[head] = nil
        count -= 1
        return value
    }

    private mutating func grow() {
        var bigger = [T?](repeating: nil, count: min(limit, slots.count * 2))
        // Oldest first, from slot 0.
        var from = head >= count ? head - count : head - count + slots.count
        for i in 0..<count {
            bigger[i] = slots[from]
            from = from + 1 == slots.count ? 0 : from + 1
        }
        slots = bigger
        head = count
    }
}

/// The thread that draws slow glyphs, for every atlas. It is made once and then parks: asking a
/// dispatch queue instead meant a new thread for nearly every batch, and making one stalled the
/// frame that asked for 0.5 to 2 ms (measured). Parked, it wakes for nothing.
private final class GhosttyGlyphWorker: @unchecked Sendable {
    static let shared = GhosttyGlyphWorker()

    // Guarded by `condition`.
    private let condition = NSCondition()
    private var jobs: [@Sendable () -> Void] = []
    private var started = false

    /// Runs `job` on the worker thread, after the jobs before it. Any thread.
    func run(_ job: @escaping @Sendable () -> Void) {
        condition.lock()
        jobs.append(job)
        if !started {
            started = true
            let thread = Thread { [self] in work() }
            thread.name = "rex.ghostty.glyphs"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
        condition.signal()
        condition.unlock()
    }

    private func work() {
        while true {
            condition.lock()
            while jobs.isEmpty { condition.wait() }
            let job = jobs.removeFirst()
            condition.unlock()
            job()
        }
    }
}

/// Fonts, cell metrics and the glyph cache for one font size at one scale.
///
/// Threads:
/// - `metrics` and `pointSize` are fixed at init and safe to read anywhere.
/// - Everything else (the lookups, the pages, `generation`, `arrivals`, `rendererResources`) is
///   guarded by the atlas lock. The render thread takes it once per frame for the row build
///   (`GhosttyFrameBuilder.update`) and once for the texture upload, not per glyph. Lookups
///   therefore don't lock: call them with the lock held. (A test that owns an atlas it made
///   with `init` and builds without deferring may skip the lock: nothing else touches it.)
/// - The glyph worker thread draws the slow glyphs with a rasterizer of its own and takes the
///   lock only to copy a finished bitmap into a page, so a frame never waits for CoreText.
///
/// `@unchecked Sendable`: for the reasons above.
final class GhosttyGlyphAtlas: @unchecked Sendable {
    static let regular = 0
    static let bold = 1
    static let italic = 2
    static let boldItalic = 3

    let pointSize: CGFloat
    let metrics: GhosttyCellMetrics

    let maskPage = GhosttyAtlasPage(width: 2048, height: 512, maxHeight: 4096, bytesPerPixel: 1)
    let colorPage = GhosttyAtlasPage(width: 1024, height: 256, maxHeight: 2048, bytesPerPixel: 4)
    /// Bumped when the pages are wiped because they filled up. Every cached glyph position is
    /// then stale, so rows built before must be rebuilt.
    private(set) var generation = 0
    /// Glyphs rasterized so far (for tests and tuning).
    private(set) var rasterCount = 0
    /// Bumped when the glyph worker has put a glyph in that a lookup answered `pending` for.
    private(set) var arrivals = 0
    /// While true, a lookup answers `GhosttyGlyph.pending` for a glyph that needs the slow path
    /// (font fallback, clusters) and has the glyph worker draw it. Glyphs of our own faces and
    /// sprites are always drawn at once: they cost tens of microseconds. Whoever takes the lock
    /// sets it for the lookups it makes.
    var defersSlowGlyphs = false

    /// Opaque storage for the renderer's textures, so panes sharing an atlas share them too.
    var rendererResources: AnyObject?

    private let guardLock = GhosttyLock()
    /// What each face has a glyph for. Meslo's are made on first use (a fraction of a millisecond per
    /// face); a chosen font, which can be far larger, brings its own.
    private var coverage: [CFCharacterSet]?
    private let ascii: UnsafeMutablePointer<GhosttyGlyph>
    private var glyphs: [UInt64: GhosttyGlyph] = [:]
    private var clusters: [ClusterKey: GhosttyGlyph] = [:]
    /// Draws inside a frame. Used with the lock held.
    private let rasterizer: GhosttyGlyphRasterizer

    private struct ClusterKey: Hashable {
        var codepoints: [UInt32]
        var style: UInt8
        var cells: UInt8
    }

    // MARK: Glyph worker

    private enum Request {
        case ascii(cp: UInt32, style: Int)
        case codepoint(key: UInt64, cp: UInt32, style: Int, cells: Int)
        case cluster(ClusterKey)
        /// Draw and throw away: makes CoreText load its fallback fonts.
        case prime(String)
    }

    /// Glyph worker thread only.
    private let helperRasterizer: GhosttyGlyphRasterizer
    /// Requests the worker holds at most. More than any screen has cells for; a burst that
    /// asks for more loses its oldest requests (`request`).
    static let requestLimit = 16_384
    /// Guarded by the lock. The newest request is drawn first: after a burst (a large file of
    /// CJK text going by) what is on screen now comes before what scrolled away.
    private var requests = GhosttyRequestStack<Request>(limit: GhosttyGlyphAtlas.requestLimit)
    private var helperBusy = false
    /// Counts frame builds that defer glyphs (`beginFrame`). A pending glyph carries the stamp
    /// of the last build that looked it up, a row the stamp of the build that made it.
    private(set) var frameStamp: UInt32 = 0
    /// For each frame builder with rows that wait for glyphs: the stamp of the oldest such
    /// row. A request last looked up before every one of these is for rows that are gone.
    private var needs: [ObjectIdentifier: UInt32] = [:]
    /// Every pane must look again once the lock is released: the pages were wiped, a request
    /// that may still be waited for was dropped, or a glyph arrived without the worker.
    private var redrawOnUnlock = false
    /// Requests the worker drew, and requests left undrawn because no frame waited for them
    /// any more or the stack was full (for tests and tuning).
    private(set) var helperDrawn = 0
    private(set) var helperDropped = 0
    /// CoreText's fallback fonts are loaded once per process.
    private static let primed = Atomic<Bool>(false)

    // MARK: Shared instances

    private static let shared = Mutex<[String: Weak]>([:])
    private struct Weak {
        weak var atlas: GhosttyGlyphAtlas?
    }

    /// One atlas per font, font size and scale, shared by every pane that uses them. A new one is
    /// warmed in the background (`warm`). Any thread.
    static func shared(face: TerminalFace?, pointSize: CGFloat, scale: CGFloat) -> GhosttyGlyphAtlas {
        var key = "\(Int((pointSize * 100).rounded()))@\(Int((scale * 100).rounded()))"
        if let face { key += "/\(face.choice.regular)/\(face.source)" }
        return shared.withLock { shared in
            if let a = shared[key]?.atlas { return a }
            let a = GhosttyGlyphAtlas(face: face, pointSize: pointSize, scale: scale)
            a.warm()
            shared = shared.filter { $0.value.atlas != nil }
            shared[key] = Weak(atlas: a)
            return a
        }
    }

    /// `face`: nil for Meslo.
    init(face: TerminalFace? = nil, pointSize: CGFloat, scale: CGFloat) {
        self.pointSize = pointSize
        let px = max(1, pointSize * scale)
        let faces = face.map { FaceSet($0, px: px, scale: scale) } ?? FaceSet(px: px, scale: scale)
        coverage = faces.coverage
        metrics = faces.metrics
        rasterizer = GhosttyGlyphRasterizer(faces)
        helperRasterizer = GhosttyGlyphRasterizer(faces)
        ascii = .allocate(capacity: 4 * 128)
        ascii.initialize(repeating: GhosttyGlyph(kind: GhosttyGlyph.unknown), count: 4 * 128)
    }

    deinit { ascii.deallocate() }

    // MARK: Lock

    /// Takes the atlas: for a frame's row build, or to read the pages.
    func lock() { guardLock.lock() }

    /// The worker is started here, not by the lookup that asks for a glyph: it couldn't store
    /// anything before the lock is free anyway, and waking it in the middle of a row build
    /// stalled the build.
    func unlock() {
        let start = !requests.isEmpty && !helperBusy
        if start { helperBusy = true }
        let redraw = redrawOnUnlock
        redrawOnUnlock = false
        guardLock.unlock()
        if start { GhosttyGlyphWorker.shared.run { self.drain() } }
        // A wipe hits every pane that shares the atlas, also one that is idle and would never
        // look: its frame on screen is fine, but its rows point at slots that hold other glyphs
        // now, and its next frame must not be built from them. The other reasons are in
        // `request` and `arrivedInFrame`.
        if redraw { GhosttyRenderThread.shared.glyphsReady() }
    }

    // MARK: Frame stamps (with the lock held)

    /// A frame build that defers glyphs begins. Lookups from now on stamp what they wait for.
    func beginFrame() { frameStamp &+= 1 }

    /// `client` (a frame builder) has rows that wait for glyphs, the oldest built at stamp
    /// `oldest`; nil: it waits for nothing. Tell before releasing the lock a build was made
    /// under, or the worker may take a request of that build for one nobody waits for.
    func setNeed(_ client: ObjectIdentifier, oldest: UInt32?) {
        if let oldest { needs[client] = oldest } else if !needs.isEmpty { needs[client] = nil }
    }

    /// True if `a` was stamped before `b`. The counter may wrap.
    @inline(__always)
    static func stamp(_ a: UInt32, isBefore b: UInt32) -> Bool { Int32(bitPattern: a &- b) < 0 }

    @inline(__always)
    private static func pendingGlyph(_ stamp: UInt32) -> GhosttyGlyph {
        GhosttyGlyph(u: UInt16(truncatingIfNeeded: stamp), v: UInt16(truncatingIfNeeded: stamp >> 16), kind: GhosttyGlyph.pending)
    }

    /// True if some frame builder may still have a row that waits for this pending glyph. A row
    /// stamps its glyphs when it is built, so a glyph last looked up before the oldest waiting
    /// row of every builder is in none of them.
    private func isAwaited(_ g: GhosttyGlyph) -> Bool {
        let stamp = UInt32(g.u) | UInt32(g.v) << 16
        for oldest in needs.values where !Self.stamp(stamp, isBefore: oldest) { return true }
        return false
    }

    // MARK: Lookup (with the lock held)

    /// Printable ASCII in one of the four faces. One array read once the glyph is cached.
    @inline(__always)
    func asciiGlyph(_ cp: UInt32, style: Int) -> GhosttyGlyph {
        let slot = ascii + (style &* 128 &+ Int(cp))
        if slot.pointee.kind != GhosttyGlyph.unknown { return slot.pointee }
        return rasterAscii(cp, style: style)
    }

    private func rasterAscii(_ cp: UInt32, style: Int) -> GhosttyGlyph {
        // If the pages were wiped while rasterizing, the table was cleared and this glyph is still valid.
        let g = store(drawNow(cp, style: style, cells: 1))
        ascii[style * 128 + Int(cp)] = g
        return g
    }

    /// Any single codepoint. `cells` is how many cells the glyph may cover (1 or 2).
    func glyph(_ cp: UInt32, style: Int, cells: Int) -> GhosttyGlyph {
        let sprite = GhosttySprites.isSprite(cp) || cp >= GhosttySprites.curlyUnderline
        let key = UInt64(cp) | UInt64(sprite ? 0 : style) << 24 | UInt64(cells) << 28
        if let at = glyphs.index(forKey: key) {
            let g = glyphs.values[at]
            if g.kind != GhosttyGlyph.pending { return g }
            if defersSlowGlyphs {
                // Still waited for, by the frame being built now.
                glyphs.values[at] = Self.pendingGlyph(frameStamp)
                return g
            }
            // Drawn here and now, for a frame that doesn't defer. Frames that wait for it
            // must hear of it: the worker will find nothing left to do.
            arrivedInFrame()
        }
        let g: GhosttyGlyph
        if sprite {
            g = rasterizeSprite(cp, cells: cells)
        } else if defersSlowGlyphs, Unicode.Scalar(cp) != nil, !covers(cp, style: style) {
            // Not in our own faces: CoreText has to find a fallback font. Not inside a frame.
            g = Self.pendingGlyph(frameStamp)
            request(.codepoint(key: key, cp: cp, style: style, cells: cells))
        } else if let own = rasterizer.ownGlyph(cp, style: style) {
            g = store(rasterizer.draw(own.glyph, face: own.face, cells: cells, fit: Self.isPrivateUse(cp)))
        } else if defersSlowGlyphs, Unicode.Scalar(cp) != nil {
            g = Self.pendingGlyph(frameStamp)
            request(.codepoint(key: key, cp: cp, style: style, cells: cells))
        } else {
            g = store(drawNow(cp, style: style, cells: cells))
        }
        glyphs[key] = g
        return g
    }

    /// A grapheme cluster: base codepoint plus combining marks, joiners, variation selectors.
    func glyph(cluster: UnsafeBufferPointer<UInt32>, style: Int, cells: Int) -> GhosttyGlyph {
        let key = ClusterKey(codepoints: Array(cluster), style: UInt8(style), cells: UInt8(cells))
        if let at = clusters.index(forKey: key) {
            let g = clusters.values[at]
            if g.kind != GhosttyGlyph.pending { return g }
            if defersSlowGlyphs {
                clusters.values[at] = Self.pendingGlyph(frameStamp)
                return g
            }
            arrivedInFrame()
        }
        let g: GhosttyGlyph
        if defersSlowGlyphs {
            g = Self.pendingGlyph(frameStamp)
            request(.cluster(key))
        } else {
            g = store(rasterizer.draw(cluster: key.codepoints, style: style, cells: cells))
        }
        clusters[key] = g
        return g
    }

    /// A glyph that frames wait for is being drawn by a lookup instead of the worker.
    private func arrivedInFrame() {
        arrivals += 1
        redrawOnUnlock = true
    }

    /// False if our own faces surely have no glyph for `cp`. A set lookup: asking CoreText for the
    /// glyph of every character a face lacks took milliseconds on a screen of CJK text.
    private func covers(_ cp: UInt32, style: Int) -> Bool {
        if coverage == nil { coverage = rasterizer.fonts.map { CTFontCopyCharacterSet($0) } }
        guard let coverage else { return true }
        if CFCharacterSetIsLongCharacterMember(coverage[style], cp) { return true }
        // Meslo's, behind another font.
        return coverage.count > 4 && CFCharacterSetIsLongCharacterMember(coverage[4 + style], cp)
    }

    static func text(_ codepoints: [UInt32]) -> String {
        var scalars = String.UnicodeScalarView()
        for cp in codepoints { if let s = Unicode.Scalar(cp) { scalars.append(s) } }
        return String(scalars)
    }

    @inline(__always)
    static func isPrivateUse(_ cp: UInt32) -> Bool {
        (cp >= 0xe000 && cp <= 0xf8ff) || cp >= 0xf0000
    }

    // MARK: Rasterizing

    /// One codepoint, drawn on this thread whatever it takes. With the lock held.
    private func drawNow(_ cp: UInt32, style: Int, cells: Int) -> GhosttyGlyphRasterizer.Bitmap {
        Self.draw(cp, style: style, cells: cells, with: rasterizer)
    }

    private static func draw(_ cp: UInt32, style: Int, cells: Int, with r: GhosttyGlyphRasterizer) -> GhosttyGlyphRasterizer.Bitmap {
        guard let scalar = Unicode.Scalar(cp) else { return GhosttyGlyphRasterizer.Bitmap() }
        if let own = r.ownGlyph(cp, style: style) {
            return r.draw(own.glyph, face: own.face, cells: cells, fit: isPrivateUse(cp))
        }
        // Not in our own faces: let CoreText pick a fallback font (CJK, symbols, emoji).
        return r.draw(text: String(scalar), face: r.fallbackFace(style), cells: cells)
    }

    private func rasterizeSprite(_ cp: UInt32, cells: Int) -> GhosttyGlyph {
        let decoration = cp >= GhosttySprites.curlyUnderline
        let w = metrics.cellWidth * (decoration ? 1 : max(1, cells))
        let h = decoration ? min(metrics.cellHeight, max(3, metrics.underlineThickness * 3)) : metrics.cellHeight
        let canvas = GhosttySprites.draw(cp, width: w, height: h, thickness: metrics.boxThickness)
        var g = GhosttyGlyph()
        g.kind = GhosttyGlyph.mask
        g.w = UInt16(w)
        g.h = UInt16(h)
        return canvas.pixels.withUnsafeBufferPointer {
            store(GhosttyGlyphRasterizer.Bitmap(glyph: g, pixels: $0.baseAddress, bytesPerRow: w))
        }
    }

    /// Copies a drawn glyph into its page. With the lock held.
    private func store(_ bitmap: GhosttyGlyphRasterizer.Bitmap) -> GhosttyGlyph {
        var g = bitmap.glyph
        guard g.kind != GhosttyGlyph.empty, let pixels = bitmap.pixels else { return GhosttyGlyph() }
        let page = g.kind == GhosttyGlyph.color ? colorPage : maskPage
        var slot = page.allocate(Int(g.w), Int(g.h))
        if slot == nil {
            wipe()
            slot = page.allocate(Int(g.w), Int(g.h))
        }
        guard let slot else { return GhosttyGlyph() }
        page.write(x: slot.x, y: slot.y, w: Int(g.w), h: Int(g.h), from: pixels, srcBytesPerRow: bitmap.bytesPerRow)
        g.u = UInt16(slot.x)
        g.v = UInt16(slot.y)
        rasterCount += 1
        return g
    }

    /// The pages are full: forget everything and start over.
    private func wipe() {
        maskPage.reset()
        colorPage.reset()
        glyphs.removeAll(keepingCapacity: true)
        clusters.removeAll(keepingCapacity: true)
        ascii.update(repeating: GhosttyGlyph(kind: GhosttyGlyph.unknown), count: 4 * 128)
        generation += 1
        redrawOnUnlock = true
    }

    /// Test hook: behaves as if the pages had filled up. With the lock held if anything else
    /// uses the atlas.
    func wipeForTesting() { wipe() }

    /// Test hook: parks the glyph worker (every atlas's) until the returned closure is called. It is
    /// parked when this returns: a worker still busy with an atlas's first glyphs would draw what
    /// the test asks for next, the newest request first.
    static func parkHelperForTesting() -> @Sendable () -> Void {
        let parked = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
        GhosttyGlyphWorker.shared.run {
            parked.signal()
            gate.wait()
        }
        parked.wait()
        return { gate.signal() }
    }

    /// The mask coverage at a glyph's pixel (x, y). For tests.
    func maskCoverage(_ g: GhosttyGlyph, x: Int, y: Int) -> UInt8 {
        guard g.kind == GhosttyGlyph.mask, x >= 0, y >= 0, x < Int(g.w), y < Int(g.h) else { return 0 }
        return maskPage.pixels[(Int(g.v) + y) * maskPage.width + Int(g.u) + x]
    }

    // MARK: Glyph worker

    /// Draws printable ASCII in the four faces on the glyph worker and makes CoreText load its
    /// fallback fonts, so the first frames find their glyphs. Any thread. A frame that comes
    /// first draws what it needs itself.
    func warm() {
        lock()
        // Pushed last to first, because the newest request is drawn first: the order drawn is
        // the faces in turn, each from "!" on (`drain` treats a face's first glyph specially),
        // then the fallback fonts.
        if !Self.primed.exchange(true, ordering: .relaxed) {
            // A symbol, a CJK character and an emoji: the fonts a terminal falls back to most.
            for text in ["\u{1f600}", "\u{65e5}", "\u{25cf}"] { requests.push(.prime(text)) }
        }
        for style in (0..<4).reversed() {
            for cp in (UInt32(0x21)...UInt32(0x7e)).reversed() { requests.push(.ascii(cp: cp, style: style)) }
        }
        unlock()
    }

    /// With the lock held. The worker starts when the lock is released.
    private func request(_ r: Request) {
        guard let evicted = requests.push(r) else { return }
        // Full: the oldest request goes undrawn. Forget that it was asked for, so a later
        // lookup asks again; and if a row may still wait for it, have the panes build their
        // waiting rows again, which asks again now (and so puts it first).
        helperDropped += 1
        var awaited = false
        switch evicted {
        case .codepoint(let key, _, _, _):
            if let g = glyphs[key], g.kind == GhosttyGlyph.pending {
                awaited = isAwaited(g)
                glyphs[key] = nil
            }
        case .cluster(let key):
            if let g = clusters[key], g.kind == GhosttyGlyph.pending {
                awaited = isAwaited(g)
                clusters[key] = nil
            }
        case .ascii, .prime:
            break
        }
        if awaited {
            arrivals += 1
            redrawOnUnlock = true
        }
    }

    /// Blocks until the glyph worker has drawn everything asked of it so far. For tests.
    func waitForHelper() {
        let done = DispatchSemaphore(value: 0)
        GhosttyGlyphWorker.shared.run { done.signal() }
        done.wait()
    }

    /// Glyph worker thread. Draws without the lock, then takes it to store the result.
    private func drain() {
        var unannounced = false
        var announced = CACurrentMediaTime()
        while true {
            lock()
            guard let r = requests.pop() else {
                helperBusy = false
                unlock()
                break
            }
            var wanted = true
            switch r {
            case .ascii(let cp, let style):
                wanted = ascii[style * 128 + Int(cp)].kind == GhosttyGlyph.unknown
                // The first glyph of each face is drawn the way a frame draws: with the frame's
                // rasterizer, under the lock. The first draw of a face into a bitmap context
                // sets things up (milliseconds were measured), and a frame shouldn't be the one.
                if wanted, cp == 0x21 {
                    _ = rasterAscii(cp, style: style)
                    _ = covers(cp, style: style)
                    // The first insertion into a dictionary makes its storage type at run time:
                    // 0.5 to 2 ms were measured for the first cluster of a frame.
                    glyphs.reserveCapacity(256)
                    clusters.reserveCapacity(64)
                    wanted = false
                }
            case .codepoint(let key, _, _, _):
                // Drawn meanwhile by a frame that doesn't defer, forgotten by a wipe, or asked
                // for by rows that are gone (output that scrolled away): nothing to draw. A
                // glyph nobody waits for is forgotten, so a later lookup asks again.
                let g = glyphs[key]
                wanted = g?.kind == GhosttyGlyph.pending
                if wanted, let g, !isAwaited(g) {
                    glyphs[key] = nil
                    wanted = false
                }
                if !wanted { helperDropped += 1 }
            case .cluster(let key):
                let g = clusters[key]
                wanted = g?.kind == GhosttyGlyph.pending
                if wanted, let g, !isAwaited(g) {
                    clusters[key] = nil
                    wanted = false
                }
                if !wanted { helperDropped += 1 }
            case .prime:
                break
            }
            unlock()
            guard wanted else { continue }

            let bitmap: GhosttyGlyphRasterizer.Bitmap
            switch r {
            case .ascii(let cp, let style): bitmap = Self.draw(cp, style: style, cells: 1, with: helperRasterizer)
            case .codepoint(_, let cp, let style, let cells): bitmap = Self.draw(cp, style: style, cells: cells, with: helperRasterizer)
            case .cluster(let key):
                bitmap = helperRasterizer.draw(cluster: key.codepoints, style: Int(key.style), cells: Int(key.cells))
            case .prime(let text): bitmap = helperRasterizer.draw(text: text, face: helperRasterizer.fallbackFace(0), cells: 2)
            }

            lock()
            helperDrawn += 1
            switch r {
            case .ascii(let cp, let style):
                // A frame may have drawn it meanwhile.
                if ascii[style * 128 + Int(cp)].kind == GhosttyGlyph.unknown {
                    let g = store(bitmap)
                    ascii[style * 128 + Int(cp)] = g
                }
            case .codepoint(let key, _, _, _):
                // Only where it is still waited for: not over a glyph a frame drew meanwhile,
                // and not into pages that were wiped since.
                if glyphs[key]?.kind == GhosttyGlyph.pending {
                    glyphs[key] = store(bitmap)
                    arrivals += 1
                    unannounced = true
                }
            case .cluster(let key):
                if clusters[key]?.kind == GhosttyGlyph.pending {
                    clusters[key] = store(bitmap)
                    arrivals += 1
                    unannounced = true
                }
            case .prime:
                break
            }
            // If storing wiped full pages, `unlock` tells the panes.
            unlock()

            // Tell the panes now and then, so glyphs show while a long batch is still drawing.
            let now = CACurrentMediaTime()
            if unannounced, now - announced > 0.008 {
                unannounced = false
                announced = now
                GhosttyRenderThread.shared.glyphsReady()
            }
        }
        if unannounced { GhosttyRenderThread.shared.glyphsReady() }
    }
}
