import CoreGraphics
import RexKit

/// The pane a tab treats as active, the one typing goes to: the pane picked on the phone, else
/// the zoomed one, else the server's focus, else the first tiled pane (the front float's first
/// with none). Never one in a floating window that isn't drawn (minimized on the Mac, say), so a
/// hidden pane never takes the keyboard. In a narrow window the float sheet shows exactly while
/// the active pane is a float's (`FloatSheet`), so a hidden sheet's float is never active either.
enum ActivePane {
    static func of(_ w: WindowInfo, phone: String?) -> String? {
        if let f = phone, w.allBlocks.contains(where: { $0.id == f }), !w.isHidden(f) { return f }
        if let z = w.zoomedBlockID, !w.isHidden(z) { return z }
        if let f = w.focusedBlockID, !w.isHidden(f) { return f }
        // Focus in a hidden float, with the tiled layer zoomed behind it (revision 21).
        if let t = w.tiledZoomedBlockID { return t }
        return w.tiledPageIDs.first ?? w.floatPageIDs.first
    }
}

/// How a tab with floating windows is shown, decided once per body and read by everything that
/// depends on it: the canvas, the floats, the page dots, the Waiting pill and Zoom. Book mode's
/// sidebar question (`bookFits`) stays about the tiled splits, floats or not.
///
/// Only a tab with a floating window on screen has one. Every other tab, a tab whose floats are
/// all minimized included, runs the screen's own split-or-page logic over its tiled panes,
/// unchanged, so it looks exactly as it did before floats were drawn.
enum TabPresentation: Equatable {
    /// What the tiled layer shows under the floats.
    enum TiledLook: Equatable {
        /// No tiled pane: the floats sit on the terminal's background.
        case empty
        /// One tiled pane, drawn as a single pane is.
        case single(String)
        /// The tiled splits as the Mac lays them out.
        case splits
    }

    /// The tiled layer, with the floating windows above it, front last. Wide windows only.
    case floating(tiled: TiledLook, floats: [FloatLayout.Frame])
    /// One pane at a time with page dots: the tiled panes, then the floats' panes, front first.
    /// Zoomed tabs only.
    case pages(ids: [String], current: String)
    /// Narrow windows: the tiled panes as a narrow tab without floats shows them, and one float
    /// at a time in a sheet over them while a float's pane is active (`FloatSheet`).
    case floatSheet(FloatSheet.Layout)

    struct Input {
        var window: WindowInfo
        /// A narrow window (folded Duo, iPhone portrait): the float sheet, never floating windows.
        var narrow: Bool
        /// Zoomed, on the server or on the phone: the shown pane alone, as in any tab. On the
        /// server from revision 21, a floating layer's zoom only (`WindowInfo.zoomCoveringWindow`).
        var zoomed: Bool
        /// From revision 21, the tiled layer's zoomed pane: drawn alone in the tiled layer's
        /// place, behind the floating windows (`WindowInfo.tiledZoomUnderFloats`).
        var tiledZoom: String? = nil
        /// The pane the screen treats as active (`WindowScreen.activeBlock`).
        var active: String?
        /// The panes' area with the keyboard down.
        var canvas: CGSize
        var fontSize: Double
        var crease: FloatLayout.Crease?
        /// A layer raised on the phone that the server hasn't put in front yet.
        var front: String?
        /// Narrow: the tiled pane shown last, which stays shown under the sheet.
        var tiledShown: String? = nil
    }

    /// Nil when no floating window is on screen: the caller then runs its own logic.
    static func decide(_ i: Input) -> TabPresentation? {
        let w = i.window
        let floats = w.visibleFloating
        guard !floats.isEmpty else { return nil }
        let ids = w.pageBlockIDs
        let current = i.active.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first ?? ""
        let pages = TabPresentation.pages(ids: ids, current: current)
        if i.zoomed { return pages }
        if i.narrow { return .floatSheet(FloatSheet.layout(i)) }
        let leaves = w.layout?.leaves ?? []
        let tiled: TiledLook
        if let z = i.tiledZoom, leaves.contains(where: { $0.id == z }) {
            // The tiled layer's zoom: its pane alone, the floats over it.
            tiled = .single(z)
        } else {
            switch leaves.count {
            case 0: tiled = .empty
            case 1: tiled = .single(leaves[0].id)
            default:
                guard SplitGeometry.legible(leaves.map(\.rect), canvas: i.canvas, fontSize: i.fontSize) else { return pages }
                tiled = .splits
            }
        }
        var frames: [FloatLayout.Frame] = []
        for layer in FloatLayout.ordered(floats, front: i.front) {
            guard let f = FloatLayout.place(layer, canvas: i.canvas, fontSize: i.fontSize, crease: i.crease) else { return pages }
            frames.append(f)
        }
        return .floating(tiled: tiled, floats: frames)
    }

    /// The panes the title bar's dots count; nil while several show at once. Under the float
    /// sheet, the tiled pages only: the sheet has its own.
    var pageIDs: [String]? {
        switch self {
        case .pages(let ids, _): return ids
        case .floatSheet(let s):
            if case .page(_, let ids) = s.tiled { return ids }
            return nil
        case .floating: return nil
        }
    }

    /// The pane the title bar's dots mark.
    var pageCurrent: String? {
        switch self {
        case .pages(_, let current): return current
        case .floatSheet(let s):
            if case .page(let current, _) = s.tiled { return current }
            return nil
        case .floating: return nil
        }
    }

    /// Zoom shows one pane of several on screen.
    var canZoom: Bool {
        switch self {
        case .floating: return true
        case .pages: return false
        case .floatSheet(let s): return s.shown != nil || s.tiled == .splits
        }
    }

    /// Where the float sheet stands, for `covered`.
    struct Sheet {
        var detent: FloatSheet.Detent = .large
        var keyboardUp = false
        var mediumAllowed = true
    }

    /// The panes of `visible` that show less than half: under the floating windows in front of
    /// them or under the float sheet, or below the screen at the sheet's Medium.
    func covered(in w: WindowInfo, canvas: CGSize, sheet: Sheet = .init()) -> Set<String> {
        let leaves = w.layout?.leaves ?? []
        switch self {
        case .pages:
            return []
        case .floating(let tiled, let floats):
            let area = CGRect(x: 0, y: 0, width: 1, height: 1)
            var out: Set<String> = []
            func check(_ id: String, _ r: CGRect, under front: some Sequence<FloatLayout.Frame>) {
                if Self.shownPart(r, in: area, under: front.map(\.rect)) < 0.5 { out.insert(id) }
            }
            switch tiled {
            case .empty: break
            case .single(let id): check(id, area, under: floats)
            case .splits: for l in leaves { check(l.id, l.rect, under: floats) }
            }
            for (i, f) in floats.enumerated() {
                for l in f.leaves { check(l.id, l.rect, under: floats.dropFirst(i + 1)) }
            }
            return out
        case .floatSheet(let s):
            guard let shown = s.shown else { return [] }
            // Not measured yet: nothing is known to show.
            guard canvas.width > 0, canvas.height > 0 else { return visible(in: w) }
            let area = CGRect(origin: .zero, size: canvas)
            let g = FloatSheet.Geometry(canvas: canvas, live: canvas, keyboardUp: sheet.keyboardUp, mediumAllowed: sheet.mediumAllowed)
            let top = g.top(FloatSheet.detent(sheet.detent, keyboardUp: sheet.keyboardUp, mediumAllowed: sheet.mediumAllowed))
            let over = CGRect(x: g.content.minX, y: top, width: g.content.width, height: canvas.height - top)
            let content = CGRect(x: g.content.minX, y: top + FloatSheet.Geometry.grabber, width: g.content.width, height: g.content.height)
            func place(_ r: CGRect, _ a: CGRect) -> CGRect {
                CGRect(x: a.minX + r.minX * a.width, y: a.minY + r.minY * a.height, width: r.width * a.width, height: r.height * a.height)
            }
            var out: Set<String> = []
            switch s.tiled {
            case .empty: break
            case .page(let id, _): if Self.shownPart(area, in: area, under: [over]) < 0.5 { out.insert(id) }
            case .splits: for l in leaves where Self.shownPart(place(l.rect, area), in: area, under: [over]) < 0.5 { out.insert(l.id) }
            }
            if let page = shown.page {
                if Self.shownPart(content, in: area, under: []) < 0.5 { out.insert(page) }
            } else {
                for l in shown.leaves where Self.shownPart(place(l.rect, content), in: area, under: []) < 0.5 { out.insert(l.id) }
            }
            return out
        }
    }

    /// The part of `r`, 0 to 1, inside `area` and under none of `covers`, which may overlap.
    static func shownPart(_ r: CGRect, in area: CGRect, under covers: [CGRect]) -> CGFloat {
        guard r.width > 0, r.height > 0 else { return 0 }
        let seen = r.intersection(area)
        guard !seen.isNull else { return 0 }
        let over = covers.map { $0.intersection(seen) }.filter { !$0.isNull && !$0.isEmpty }
        let xs = Set(over.flatMap { [$0.minX, $0.maxX] } + [seen.minX, seen.maxX]).sorted()
        let ys = Set(over.flatMap { [$0.minY, $0.maxY] } + [seen.minY, seen.maxY]).sorted()
        var shown: CGFloat = 0
        for (x0, x1) in zip(xs, xs.dropFirst()) {
            for (y0, y1) in zip(ys, ys.dropFirst()) where !over.contains(where: { $0.contains(CGPoint(x: (x0 + x1) / 2, y: (y0 + y1) / 2)) }) {
                shown += (x1 - x0) * (y1 - y0)
            }
        }
        return shown / (r.width * r.height)
    }

    /// The panes on screen: the page shown, or the tiled panes drawn and every float's panes.
    func visible(in w: WindowInfo) -> Set<String> {
        switch self {
        case .pages(_, let current):
            return [current]
        case .floatSheet(let s):
            var out: Set<String>
            switch s.tiled {
            case .empty: out = []
            case .splits: out = Set(w.layout?.leaves.map(\.id) ?? [])
            case .page(let id, _): out = [id]
            }
            if let shown = s.shown { out.formUnion(shown.page.map { [$0] } ?? shown.ids) }
            return out
        case .floating(let tiled, let floats):
            var out = Set(floats.flatMap { $0.leaves.map(\.id) })
            switch tiled {
            case .empty: break
            case .single(let id): out.insert(id)
            case .splits: out.formUnion(w.layout?.leaves.map(\.id) ?? [])
            }
            return out
        }
    }
}
