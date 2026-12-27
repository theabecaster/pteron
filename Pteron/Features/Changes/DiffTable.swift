import CoreText
import RexKit
import UIKit

/// One file's diff: every line wrapped, with its number and its mark, and a selection of lines.
/// A tap selects a line, or clears the selection when it was the only one. Touch and hold, then
/// drag, selects a range, with a tick per line, and the diff scrolls while the finger rests near an
/// edge. The selection stays on lines that can take a comment, inside one hunk (`ParsedDiff.rows`).
/// Comments show under their last line, in room that is part of that line's row.
@MainActor
final class DiffTable: UIView {
    let table = UITableView(frame: .zero, style: .plain)
    /// What the table shows. Nil until the first layout is ready.
    private(set) var layout: DiffLayout?
    private(set) var selection: ClosedRange<Int>?
    /// The user changed the selection. During a drag it is called once, at the end.
    var onSelect: ((ClosedRange<Int>?) -> Void)?
    /// A comment was tapped.
    var onNote: ((UUID) -> Void)?

    private(set) var diff = ParsedDiff(lines: [])
    private var faces: DiffFaces?
    private var style: DiffStyle
    private var fontSize: CGFloat
    private let feedback: SelectionFeedback
    private let press = UILongPressGestureRecognizer()
    private var drag: Drag?
    private var link: CADisplayLink?

    /// The layout being made: for which width and size. A newer one takes its place.
    private var pending: (width: CGFloat, fontSize: CGFloat)?
    private var work: Task<Void, Never>?
    /// The comments by the line they show under.
    private var notes: [Int: [DiffNote]] = [:]
    /// Where the diff that was just given starts, once its layout is there.
    private var start: DiffPlace?
    private var lastHeight: CGFloat = 0

    private struct Drag {
        var anchor: Int
        /// The line under the finger, so a frame in which it stays costs nothing.
        var target: Int
        /// The selection to go back to when the system takes the touch away.
        var before: ClosedRange<Int>?
    }

    init(theme: TermTheme, fontSize: CGFloat, feedback: SelectionFeedback = SystemSelectionFeedback()) {
        style = DiffStyle(theme)
        self.fontSize = fontSize
        self.feedback = feedback
        super.init(frame: .zero)
        table.dataSource = self
        table.delegate = self
        table.register(DiffCell.self, forCellReuseIdentifier: DiffCell.id)
        table.separatorStyle = .none
        table.estimatedRowHeight = 0
        table.estimatedSectionHeaderHeight = 0
        table.estimatedSectionFooterHeight = 0
        table.sectionHeaderTopPadding = 0
        table.backgroundColor = style.background
        table.frame = bounds
        table.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(table)
        press.addTarget(self, action: #selector(pressed))
        table.addGestureRecognizer(press)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: What it shows

    /// Shows another diff with nothing selected, from its top or from `place`: where the user was in
    /// this file, whose lines may have moved since.
    func show(_ diff: ParsedDiff, notes: [DiffNote] = [], at place: DiffPlace? = nil) {
        endDrag()
        self.diff = diff
        self.notes = Dictionary(grouping: notes, by: \.row)
        selection = nil
        layout = nil
        start = place
        table.reloadData()
        table.contentOffset.y = -table.adjustedContentInset.top
        makeLayout()
    }

    /// The comments changed; the code on screen stays where it is.
    func show(notes: [DiffNote]) {
        let new = Dictionary(grouping: notes, by: \.row)
        guard new != self.notes else { return }
        self.notes = new
        guard let layout else { return }
        endDrag()
        put(layout, at: place)
    }

    /// The line at the top, to come back to. Nil at the start of the diff.
    var place: DiffPlace? {
        let top = table.contentOffset.y + table.adjustedContentInset.top
        guard let layout, top > 0, let row = layout.line(at: top) else { return start }
        return DiffPlace(line: layout.lines[row], row: row, part: min(1, (top - layout.tops[row]) / max(1, layout.textHeight(of: row))))
    }

    func apply(theme: TermTheme, fontSize: CGFloat) {
        style = DiffStyle(theme)
        table.backgroundColor = style.background
        self.fontSize = fontSize
        for cell in cells { cell.style = style }
        setNeedsLayout()
    }

    func select(_ rows: ClosedRange<Int>?) {
        guard rows != selection else { return }
        selection = rows
        for cell in cells { cell.mark(selected: isSelected(cell.line)) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.height < lastHeight, drag == nil { revealSelection() }
        lastHeight = bounds.height
        let current = pending ?? layout.map { ($0.width, $0.fontSize) }
        if current?.0 != bounds.width || current?.1 != fontSize { makeLayout() }
    }

    private func makeLayout() {
        work?.cancel()
        let width = bounds.width, fontSize = fontSize, diff = diff
        guard width > 0 else { pending = nil; return }
        pending = (width, fontSize)
        work = Task { [weak self] in
            let made = Task.detached(priority: .userInitiated) { DiffLayout(diff, width: width, fontSize: fontSize) }
            let layout = await withTaskCancellationHandler { await made.value } onCancel: { made.cancel() }
            guard !Task.isCancelled, let layout else { return }
            self?.take(layout)
        }
    }

    /// Keeps the line at the top where it is: a turned phone shows the same code.
    private func take(_ new: DiffLayout) {
        pending = nil
        endDrag()  // The rows move under the finger.
        let place = place
        start = nil
        faces = DiffFaces(new.fontSize)
        put(new, at: place)
    }

    private func put(_ new: DiffLayout, at place: DiffPlace?) {
        let layout = new.with(notes: notes.mapValues { DiffNoteView.height($0, width: new.width) })
        self.layout = layout
        table.reloadData()
        guard let place, let row = place.row(in: diff) else { return }
        table.layoutIfNeeded()
        scroll(to: layout.tops[row] + place.part * layout.textHeight(of: row))
    }

    /// The diff at `y` at the top, as far as it goes.
    private func scroll(to y: CGFloat) {
        guard let layout else { return }
        let inset = table.adjustedContentInset
        table.contentOffset.y = max(-inset.top, min(y - inset.top, layout.height + inset.bottom - table.bounds.height))
    }

    /// The selected lines stay in view when the comment field and the keyboard take their room.
    private func revealSelection() {
        guard let layout, let selection else { return }
        let shown = table.bounds.inset(by: table.adjustedContentInset)
        let end = layout.tops[selection.upperBound] + layout.textHeight(of: selection.upperBound)
        if end > shown.maxY { scroll(to: end - shown.height) }
    }

    private var cells: [DiffCell] { table.visibleCells.compactMap { $0 as? DiffCell } }

    private func isSelected(_ line: Int) -> Bool { selection?.contains(line) == true }

    // MARK: Selecting

    private func choose(_ rows: ClosedRange<Int>?) {
        select(rows)
        onSelect?(rows)
    }

    @objc private func pressed() {
        switch press.state {
        case .began:
            // Not from below the last line, whose nearest line nobody pointed at.
            guard let layout, case let y = press.location(in: table).y, (0..<layout.height).contains(y), let line = layout.line(at: y),
                  let rows = diff.rows(from: line, to: line) else {
                cancelPress()
                return
            }
            drag = Drag(anchor: line, target: line, before: selection)
            select(rows)
            feedback.prepare()
            feedback.play(.start)
            let link = CADisplayLink(target: LinkTarget(self), selector: #selector(LinkTarget.tick))
            link.add(to: .main, forMode: .common)
            self.link = link
        case .changed:
            dragged(to: press.location(in: table).y)
        case .ended:
            guard drag != nil else { return }
            stopDrag()
            onSelect?(selection)
        case .cancelled, .failed:
            endDrag()
        default:
            break
        }
    }

    /// The finger is at `y` in the diff.
    private func dragged(to y: CGFloat) {
        guard let drag, let target = layout?.line(at: y), target != drag.target else { return }
        self.drag?.target = target
        guard let rows = diff.rows(from: drag.anchor, to: target), rows != selection else { return }
        select(rows)
        feedback.play(.tick)
        feedback.prepare()
    }

    private func stopDrag() {
        drag = nil
        link?.invalidate()
        link = nil
    }

    /// Ends a drag from outside, as if the system took the touch away.
    private func endDrag() {
        guard let drag else { return }
        stopDrag()
        select(drag.before)
        cancelPress()
    }

    private func cancelPress() {
        press.isEnabled = false
        press.isEnabled = true
    }

    fileprivate func tick(_ seconds: CFTimeInterval) {
        guard drag != nil, let layout else { return }
        let inset = table.adjustedContentInset
        let shown = table.bounds.inset(by: inset)
        let finger = press.location(in: table).y
        let speed = DiffScroll.speed(finger: finger, in: shown.minY...max(shown.minY, shown.maxY))
        guard speed != 0 else { return }
        let last = max(-inset.top, layout.height + inset.bottom - table.bounds.height)
        let y = min(max(table.contentOffset.y + speed * seconds, -inset.top), last)
        guard y != table.contentOffset.y else { return }
        let moved = y - table.contentOffset.y
        table.contentOffset.y = y
        dragged(to: finger + moved)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { endDrag() }
    }

    /// Keeps the display link from holding the table alive.
    @MainActor
    private final class LinkTarget: NSObject {
        weak var owner: DiffTable?
        init(_ owner: DiffTable) { self.owner = owner }
        @objc func tick(_ link: CADisplayLink) {
            if let owner { owner.tick(link.targetTimestamp - link.timestamp) } else { link.invalidate() }
        }
    }
}

/// How fast the diff scrolls under a finger that drags a selection.
enum DiffScroll {
    static let edge: CGFloat = 56
    static let fastest: CGFloat = 900

    /// Points a second, negative upward: from nothing at `edge` from the end of what is visible to
    /// `fastest` at the end and beyond.
    static func speed(finger y: CGFloat, in visible: ClosedRange<CGFloat>) -> CGFloat {
        let edge = min(edge, (visible.upperBound - visible.lowerBound) / 4)
        guard edge > 0 else { return 0 }
        let up = (visible.lowerBound + edge - y) / edge, down = (y - visible.upperBound + edge) / edge
        return up > 0 ? -min(up, 1) * fastest : down > 0 ? min(down, 1) * fastest : 0
    }
}

extension DiffTable: UITableViewDataSource, UITableViewDelegate {
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { layout?.lines.count ?? 0 }

    func tableView(_ tableView: UITableView, heightForRowAt path: IndexPath) -> CGFloat { layout?.height(of: path.row) ?? 0 }

    func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: DiffCell.id, for: path)
        if let cell = cell as? DiffCell, let layout, let faces {
            cell.show(path.row, of: layout, faces: faces, style: style, selected: isSelected(path.row), notes: notes[path.row] ?? [])
            cell.selectTo = { [weak self] in self?.extendSelection(to: path.row) ?? false }
            cell.onNote = { [weak self] in self?.onNote?($0) }
        }
        return cell
    }

    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt path: IndexPath) {
        (cell as? DiffCell)?.wake()
    }

    func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt path: IndexPath) {
        (cell as? DiffCell)?.rest()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        for cell in cells { cell.cover() }
    }

    func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        tableView.deselectRow(at: path, animated: false)
        guard let rows = diff.rows(from: path.row, to: path.row) else { return }
        choose(rows == selection ? nil : rows)
    }

    /// VoiceOver's way to a range: a line is selected, and this one becomes its other end.
    private func extendSelection(to line: Int) -> Bool {
        guard let selection else { return false }
        let anchor = line < selection.lowerBound ? selection.upperBound : selection.lowerBound
        guard let rows = diff.rows(from: anchor, to: line), rows.contains(line) else { return false }
        choose(rows)
        return true
    }
}

/// Where the user was in a diff: the line at the top, and how much of it was scrolled past.
struct DiffPlace: Equatable {
    var line: DiffLine
    var row: Int
    var part: CGFloat

    /// The same line in `diff`, which may be a later version, else what is at its place now.
    func row(in diff: ParsedDiff) -> Int? {
        guard !diff.lines.isEmpty else { return nil }
        if diff.lines.indices.contains(row), diff.lines[row] == line { return row }
        return diff.row(like: line, near: row) ?? min(row, diff.lines.count - 1)
    }
}

/// A diff's colors, made once from the terminal's theme. Each kind of line has one flat color behind
/// its text, so only the text needs a bitmap.
struct DiffStyle {
    let background: UIColor
    let text: UIColor
    let quiet: UIColor
    let note: UIColor
    let accent: UIColor
    private let added: Fill
    private let removed: Fill
    private let plain: Fill

    struct Fill {
        var tint: UIColor?
        /// Behind the text, and behind the number: a little stronger. Then both when selected.
        var row, gutter, selectedRow, selectedGutter: UIColor
    }

    @MainActor init(_ theme: TermTheme) {
        let bg = theme.uiBG, selection = theme.uiSelection
        func fill(_ tint: UIColor?) -> Fill {
            let row = tint.map { bg.under($0.withAlphaComponent(0.13)) } ?? bg
            let gutter = tint.map { row.under($0.withAlphaComponent(0.05)) } ?? bg
            return Fill(tint: tint, row: row, gutter: gutter, selectedRow: row.under(selection), selectedGutter: gutter.under(selection))
        }
        background = bg
        text = theme.uiFG
        quiet = theme.chrome.uiSecondary
        note = bg.under(theme.uiFG.withAlphaComponent(0.10))
        accent = theme.uiCursor
        added = fill(UIColor(theme.chrome.done))
        removed = fill(UIColor(theme.chrome.error))
        plain = fill(nil)
    }

    func fill(_ kind: DiffLine.Kind) -> Fill {
        switch kind {
        case .added: added
        case .removed: removed
        case .hunk, .context, .noNewline: plain
        }
    }
}

private extension UIColor {
    /// This color with a translucent one painted over it.
    func under(_ top: UIColor) -> UIColor {
        var a = (r: CGFloat(0), g: CGFloat(0), b: CGFloat(0), a: CGFloat(0)), t = a
        getRed(&a.r, green: &a.g, blue: &a.b, alpha: &a.a)
        top.getRed(&t.r, green: &t.g, blue: &t.b, alpha: &t.a)
        func mix(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * t.a }
        return UIColor(red: mix(a.r, t.r), green: mix(a.g, t.g), blue: mix(a.b, t.b), alpha: 1)
    }
}

/// The two text sizes of a diff, made once for all its cells.
private struct DiffFaces {
    let code: DiffFace
    let number: DiffFace

    init(_ fontSize: CGFloat) {
        code = DiffFace(RexFont.ui(fontSize))
        number = DiffFace(RexFont.ui(DiffLayout.numberSize(fontSize)))
    }
}

/// A font as a diff's lines are drawn in it.
private struct DiffFace {
    private let font: CTFont
    private let attributes: CFDictionary
    /// The glyphs of printable ASCII. Nearly every line is only those, one column each, and is drawn
    /// without laying it out again.
    private let ascii: [CGGlyph]
    let advance: CGFloat

    init(_ font: UIFont) {
        self.font = font as CTFont
        attributes = DiffLayout.attributes(font)
        advance = DiffLayout.advance(font)
        let characters = (UInt16(0x20)...0x7e).map { $0 }
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        CTFontGetGlyphsForCharacters(self.font, characters, &glyphs, characters.count)
        ascii = glyphs
    }

    /// Draws one row. `isGrid`: it is printable ASCII.
    func draw(_ text: String, isGrid: Bool, at point: CGPoint, in ctx: CGContext) {
        ctx.textPosition = point
        if isGrid {
            let glyphs = text.utf8.map { ascii[Int($0) - 0x20] }
            let places = glyphs.indices.map { CGPoint(x: CGFloat($0) * advance, y: 0) }
            CTFontDrawGlyphs(font, glyphs, places, glyphs.count, ctx)
        } else if let string = CFAttributedStringCreate(nil, text as CFString, attributes) {
            CTLineDraw(CTLineCreateWithAttributedString(string), ctx)
        }
    }
}

/// One line of the diff. A very long line is taller than the screen, so it is drawn in strips and
/// only the strips on screen exist: one bitmap for all of it would be many megabytes. For the same
/// reason a strip is only as wide as its text, and a cell off screen has no bitmap.
private final class DiffCell: UITableViewCell {
    static let id = "line"
    private static let stripRows = 16

    private(set) var line = 0
    private(set) var layout: DiffLayout?
    var style: DiffStyle? { didSet { restyle() } }
    /// Makes this line the other end of the selection. False when it can't be.
    var selectTo: (() -> Bool)?
    var onNote: ((UUID) -> Void)?
    private var faces: DiffFaces?
    private var rows: [String] = []
    private var strips: [Int: DiffCanvas] = [:]
    private var isMarked = false
    private var isResting = false
    private var notes: [DiffNote] = []
    private var noteView: DiffNoteView?
    /// The line's color, behind its text and not behind its comments.
    private let fill = UIView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundConfiguration = .clear()
        clipsToBounds = true
        isAccessibilityElement = true
        contentView.addSubview(fill)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ line: Int, of layout: DiffLayout, faces: DiffFaces, style: DiffStyle, selected: Bool, notes: [DiffNote]) {
        self.line = line
        self.layout = layout
        self.faces = faces
        rows = layout.rows(of: line)
        isResting = false
        isMarked = selected
        self.notes = notes
        if notes.isEmpty {
            noteView?.removeFromSuperview()
            noteView = nil
        } else {
            let view = noteView ?? DiffNoteView()
            if noteView == nil { contentView.addSubview(view) }
            noteView = view
            view.onTap = { [weak self] in self?.onNote?($0) }
        }
        accessibilityTraits = layout.lines[line].kind == .hunk ? .header : layout.lines[line].canComment ? .button : .staticText
        if selected { accessibilityTraits.insert(.selected) }
        self.style = style
        for (i, strip) in strips { fill(strip, i) }
        setNeedsLayout()
    }

    private func restyle() {
        guard let style, let layout else { return }
        let colors = style.fill(layout.lines[line].kind)
        fill.backgroundColor = isMarked ? colors.selectedRow : colors.row
        for s in strips.values { s.look = .init(style: style, isSelected: isMarked) }
        noteView?.show(notes, style: style)
    }

    func mark(selected: Bool) {
        guard selected != isMarked else { return }
        isMarked = selected
        restyle()
        if selected { accessibilityTraits.insert(.selected) } else { accessibilityTraits.remove(.selected) }
    }

    /// Off screen: the bitmaps go. The table keeps a few cells for later, and may show one again
    /// without asking for it anew (`wake`).
    func rest() {
        isResting = true
        for s in strips.values { s.layer.contents = nil }
    }

    func wake() {
        guard isResting else { return }
        isResting = false
        for s in strips.values { s.setNeedsDisplay() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        cover()
        guard let layout else { return }
        let text = layout.textHeight(of: line)
        fill.frame = CGRect(x: 0, y: 0, width: bounds.width, height: text)
        noteView?.frame = CGRect(x: 0, y: text, width: bounds.width, height: max(0, bounds.height - text))
    }

    /// Has a strip for every part of the line on screen, and none for the rest.
    func cover() {
        guard let layout, let table = superview as? UITableView else { return }
        let height = CGFloat(Self.stripRows) * layout.rowHeight
        let last = max(0, (rows.count - 1) / Self.stripRows)
        var wanted = 0...0
        if last > 0 {
            let seen = table.convert(table.bounds, to: self)
            let first = min(max(Int(seen.minY / height), 0), last)
            wanted = first...min(max(Int(seen.maxY / height), first), last)
        }
        var spare = strips.filter { !wanted.contains($0.key) }
        for i in spare.keys { strips[i] = nil }
        for i in wanted {
            let strip = strips[i] ?? {
                let s = spare.popFirst()?.value ?? DiffCanvas()
                if s.superview == nil { contentView.addSubview(s) }
                if let style { s.look = .init(style: style, isSelected: isMarked) }
                fill(s, i)
                strips[i] = s
                return s
            }()
            let top = CGFloat(i) * height, text = layout.textHeight(of: line)
            let frame = CGRect(x: 0, y: top, width: strip.content?.width ?? bounds.width, height: i == last ? max(0, text - top) : height)
            if strip.frame != frame { strip.frame = frame }
        }
        for s in spare.values { s.removeFromSuperview() }
    }

    private func fill(_ strip: DiffCanvas, _ i: Int) {
        guard let layout, let faces else { return }
        let from = min(i * Self.stripRows, rows.count)
        strip.content = .init(line: layout.lines[line], rows: rows[from..<min(from + Self.stripRows, rows.count)], isFirst: i == 0,
                              layout: layout, faces: faces)
    }

    override var accessibilityLabel: String? {
        get {
            guard let layout else { return nil }
            return ([DiffSpeech.label(layout.lines[line], showsReturns: layout.showsReturns)] + notes.map { "Comment: \($0.text)" })
                .joined(separator: ". ")
        }
        set {}
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            guard let layout, layout.lines[line].canComment else { return nil }
            return [UIAccessibilityCustomAction(name: "Select to This Line") { [weak self] _ in self?.selectTo?() ?? false }]
                + notes.enumerated().map { i, note in
                    UIAccessibilityCustomAction(name: notes.count > 1 ? "Edit Comment \(i + 1)" : "Edit Comment") { [weak self] _ in
                        self?.onNote?(note.id)
                        return true
                    }
                }
        }
        set {}
    }
}

/// What VoiceOver says for a line: as much of it as the app shows, read when it is asked for.
enum DiffSpeech {
    static func label(_ line: DiffLine, showsReturns: Bool = false) -> String {
        let text = VisibleText.clean(DiffLayout.start(of: line))
        var code = text.allSatisfy(\.isWhitespace) ? "blank" : text
        if line.isCut { code += ", the rest isn't shown" }
        if showsReturns, line.hasReturn { code += ", ends with a carriage return" }
        let number = line.number.map { "line \($0)" } ?? ""
        return switch line.kind {
        case .hunk, .noNewline: text
        case .context: "Line \(line.number ?? 0), \(code)"
        case .added: "Added, \(number), \(code)"
        case .removed: "Removed, \(number), \(code)"
        }
    }
}

/// Draws one line of the diff, or a strip of it, row by row as `DiffLayout` wrapped it.
private final class DiffCanvas: UIView {
    struct Content {
        let line: DiffLine
        let rows: ArraySlice<String>
        /// The strip with the number and the mark.
        let isFirst: Bool
        let layout: DiffLayout
        let faces: DiffFaces

        /// Up to the end of its longest row; beside it is only the cell's color.
        @MainActor var width: CGFloat {
            guard layout.isGrid(line) else { return layout.width }
            let columns = rows.lazy.map(\.utf8.count).max() ?? 0
            return min(layout.width, ceil(layout.textX + CGFloat(columns) * faces.code.advance) + 2)
        }
    }

    struct Look {
        var style: DiffStyle
        var isSelected: Bool
    }

    var content: Content? { didSet { setNeedsDisplay() } }
    var look: Look? { didSet { setNeedsDisplay() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        contentMode = .redraw
        isUserInteractionEnabled = false
        layer.contentsFormat = .RGBA8Uint
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ rect: CGRect) {
        guard let content, let look, let ctx = UIGraphicsGetCurrentContext() else { return }
        let shown = content.line, layout = content.layout, faces = content.faces, style = look.style
        let colors = style.fill(shown.kind)
        (look.isSelected ? colors.selectedRow : colors.row).setFill()
        ctx.fill(bounds)
        if colors.tint != nil {
            (look.isSelected ? colors.selectedGutter : colors.gutter).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: layout.gutter, height: bounds.height))
        }

        let baseline = DiffLayout.padding(shown) + layout.ascent
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        if content.isFirst, let number = shown.number {
            let text = String(number)
            (colors.tint ?? style.quiet).setFill()
            faces.number.draw(text, isGrid: true, at: CGPoint(x: layout.gutter - 5 - faces.number.advance * CGFloat(text.count), y: baseline), in: ctx)
        }
        if content.isFirst, let tint = colors.tint {
            tint.setFill()
            faces.code.draw(shown.kind == .added ? "+" : "−", isGrid: false, at: CGPoint(x: layout.markX, y: baseline), in: ctx)
        }
        (shown.kind == .hunk || shown.kind == .noNewline ? style.quiet : style.text).setFill()
        let isGrid = layout.isGrid(shown)
        for (r, row) in content.rows.enumerated() {
            faces.code.draw(row, isGrid: isGrid, at: CGPoint(x: layout.textX, y: baseline + CGFloat(r) * layout.rowHeight), in: ctx)
        }
    }
}

/// A comment as the diff shows it.
struct DiffNote: Equatable {
    var id: UUID
    /// The line it shows under.
    var row: Int
    var text: String
}

/// The comments under one line.
private final class DiffNoteView: UIView {
    private static let side: CGFloat = 12, gap: CGFloat = 6, inner: CGFloat = 10
    /// A longer comment shows its start; all of it is in the field a tap opens.
    private static let mostLines = 8
    private static var font: UIFont { .preferredFont(forTextStyle: .subheadline) }

    var onTap: ((UUID) -> Void)?
    private var cards: [UIButton] = []

    static func height(_ notes: [DiffNote], width: CGFloat) -> CGFloat {
        notes.reduce(gap) { $0 + cardHeight($1.text, width: width) + gap }
    }

    private static func cardHeight(_ text: String, width: CGFloat) -> CGFloat {
        let room = CGSize(width: max(40, width - 2 * side - 2 * inner), height: font.lineHeight * CGFloat(mostLines))
        let needed = (text as NSString).boundingRect(with: room, options: [.usesLineFragmentOrigin], attributes: [.font: font], context: nil)
        return ceil(min(needed.height, room.height)) + 2 * inner
    }

    func show(_ notes: [DiffNote], style: DiffStyle) {
        backgroundColor = style.background
        for card in cards { card.removeFromSuperview() }
        cards = notes.map { note in
            let card = UIButton(frame: CGRect(x: 0, y: 0, width: 100, height: 100)), label = UILabel()
            card.backgroundColor = style.note
            card.layer.cornerRadius = 8
            card.addAction(UIAction { [weak self] _ in self?.onTap?(note.id) }, for: .touchUpInside)
            label.text = note.text
            label.font = Self.font
            label.textColor = style.text
            label.numberOfLines = Self.mostLines
            label.frame = card.bounds.insetBy(dx: Self.inner, dy: Self.inner)
            label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            card.addSubview(label)
            addSubview(card)
            return card
        }
        texts = notes.map(\.text)
        setNeedsLayout()
    }
    private var texts: [String] = []

    override func layoutSubviews() {
        super.layoutSubviews()
        var y = Self.gap
        for (card, text) in zip(cards, texts) {
            let height = Self.cardHeight(text, width: bounds.width)
            card.frame = CGRect(x: Self.side, y: y, width: max(0, bounds.width - 2 * Self.side), height: height)
            y += height + Self.gap
        }
    }
}
