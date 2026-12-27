import CoreText
import RexKit
import UIKit

/// One file's diff: every line wrapped, with its number and its mark, and a selection of lines.
/// A tap selects a line, or clears the selection when it was the only one. Touch and hold, then
/// drag, selects a range, with a tick per line, and the diff scrolls while the finger rests near an
/// edge. The selection stays on lines that can take a comment, inside one hunk (`ParsedDiff.rows`).
@MainActor
final class DiffTable: UIView {
    let table = UITableView(frame: .zero, style: .plain)
    /// What the table shows. Nil until the first layout is ready.
    private(set) var layout: DiffLayout?
    private(set) var selection: ClosedRange<Int>?
    /// The user changed the selection. During a drag it is called once, at the end.
    var onSelect: ((ClosedRange<Int>?) -> Void)?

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

    private struct Drag {
        var anchor: Int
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

    /// Shows another diff from its top, with nothing selected.
    func show(_ diff: ParsedDiff) {
        endDrag()
        self.diff = diff
        selection = nil
        layout = nil
        table.reloadData()
        table.contentOffset.y = -table.adjustedContentInset.top
        makeLayout()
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
        let inset = table.adjustedContentInset
        let top = table.contentOffset.y + inset.top
        var place: (line: Int, part: CGFloat)?
        if let layout, top > 0, let line = layout.line(at: top) {
            place = (line, (top - layout.tops[line]) / layout.height(of: line))
        }
        layout = new
        faces = DiffFaces(new.fontSize)
        table.reloadData()
        guard let place else { return }
        table.layoutIfNeeded()
        let y = new.tops[place.line] + place.part * new.height(of: place.line) - inset.top
        table.contentOffset.y = max(-inset.top, min(y, new.height + inset.bottom - table.bounds.height))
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
            guard let layout, let line = layout.line(at: press.location(in: table).y),
                  let rows = diff.rows(from: line, to: line) else {
                cancelPress()
                return
            }
            drag = Drag(anchor: line, before: selection)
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
        guard let drag, let target = layout?.line(at: y), let rows = diff.rows(from: drag.anchor, to: target),
              rows != selection else { return }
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
            cell.show(path.row, of: layout, faces: faces, style: style, selected: isSelected(path.row))
            cell.selectTo = { [weak self] in self?.extendSelection(to: path.row) ?? false }
        }
        return cell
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

/// A diff's colors, made once from the terminal's theme.
struct DiffStyle {
    let background: UIColor
    let text: UIColor
    let quiet: UIColor
    let added: UIColor
    let removed: UIColor
    let selected: UIColor

    @MainActor init(_ theme: TermTheme) {
        background = theme.uiBG
        text = theme.uiFG
        quiet = theme.chrome.uiSecondary
        added = UIColor(theme.chrome.done)
        removed = UIColor(theme.chrome.error)
        selected = theme.uiSelection
    }

    func tint(_ kind: DiffLine.Kind) -> UIColor? {
        switch kind {
        case .added: added
        case .removed: removed
        case .hunk, .context, .noNewline: nil
        }
    }
}

/// The two text sizes of a diff, made once for all its cells.
private struct DiffFaces {
    let code: CFDictionary
    let number: CFDictionary
    let numberAdvance: CGFloat

    init(_ fontSize: CGFloat) {
        let small = RexFont.ui(DiffLayout.numberSize(fontSize))
        code = DiffLayout.attributes(RexFont.ui(fontSize))
        number = DiffLayout.attributes(small)
        numberAdvance = DiffLayout.advance(small)
    }
}

/// One line of the diff. A very long line is taller than the screen, so it is drawn in strips and
/// only the strips on screen exist: one bitmap for all of it would be many megabytes.
private final class DiffCell: UITableViewCell {
    static let id = "line"
    private static let stripRows = 16

    private(set) var line = 0
    private(set) var layout: DiffLayout?
    var style: DiffStyle? { didSet { for s in strips.values { s.style = style } } }
    /// Makes this line the other end of the selection. False when it can't be.
    var selectTo: (() -> Bool)?
    private var faces: DiffFaces?
    private var rows: [String] = []
    private var strips: [Int: DiffCanvas] = [:]
    private var isMarked = false

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundConfiguration = .clear()
        clipsToBounds = true
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ line: Int, of layout: DiffLayout, faces: DiffFaces, style: DiffStyle, selected: Bool) {
        self.line = line
        self.layout = layout
        self.faces = faces
        self.style = style
        rows = layout.rows(of: line)
        for (i, strip) in strips { fill(strip, i) }
        accessibilityLabel = DiffSpeech.label(layout.lines[line])
        accessibilityTraits = layout.lines[line].kind == .hunk ? .header : layout.lines[line].canComment ? .button : .staticText
        mark(selected: selected)
        setNeedsLayout()
    }

    func mark(selected: Bool) {
        isMarked = selected
        for s in strips.values { s.isSelected = selected }
        if selected { accessibilityTraits.insert(.selected) } else { accessibilityTraits.remove(.selected) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        cover()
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
                s.style = style
                s.isSelected = isMarked
                fill(s, i)
                strips[i] = s
                return s
            }()
            let top = CGFloat(i) * height
            let frame = CGRect(x: 0, y: top, width: bounds.width, height: i == last ? max(0, bounds.height - top) : height)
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

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            guard let layout, layout.lines[line].canComment else { return nil }
            return [UIAccessibilityCustomAction(name: "Select to This Line") { [weak self] _ in self?.selectTo?() ?? false }]
        }
        set {}
    }
}

/// What VoiceOver says for a line.
enum DiffSpeech {
    static func label(_ line: DiffLine) -> String {
        let text = VisibleText.clean(line.text)
        let code = text.allSatisfy(\.isWhitespace) ? "blank" : text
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
    }

    var content: Content? { didSet { setNeedsDisplay() } }
    var style: DiffStyle? { didSet { setNeedsDisplay() } }
    var isSelected = false { didSet { if isSelected != oldValue { setNeedsDisplay() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ rect: CGRect) {
        guard let content, let style, let ctx = UIGraphicsGetCurrentContext() else { return }
        let shown = content.line, layout = content.layout, faces = content.faces
        let tint = style.tint(shown.kind)
        style.background.setFill()
        ctx.fill(bounds)
        if let tint {
            tint.withAlphaComponent(0.13).setFill()
            ctx.fill(bounds)
            ctx.fill(CGRect(x: 0, y: 0, width: layout.gutter, height: bounds.height))  // The gutter twice: a little stronger.
        }
        if isSelected {
            style.selected.setFill()
            ctx.fill(bounds)
        }

        let baseline = DiffLayout.padding(shown) + layout.ascent
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        if content.isFirst, let number = shown.number {
            let text = String(number)
            let x = layout.gutter - 5 - faces.numberAdvance * CGFloat(text.count)
            put(text, faces.number, tint ?? style.quiet, CGPoint(x: x, y: baseline), ctx)
        }
        if content.isFirst, let tint { put(shown.kind == .added ? "+" : "−", faces.code, tint, CGPoint(x: layout.markX, y: baseline), ctx) }
        let color = shown.kind == .hunk || shown.kind == .noNewline ? style.quiet : style.text
        for (r, row) in content.rows.enumerated() {
            put(row, faces.code, color, CGPoint(x: layout.textX, y: baseline + CGFloat(r) * layout.rowHeight), ctx)
        }
    }

    private func put(_ text: String, _ face: CFDictionary, _ color: UIColor, _ at: CGPoint, _ ctx: CGContext) {
        guard let string = CFAttributedStringCreate(nil, text as CFString, face) else { return }
        ctx.setFillColor(color.resolvedColor(with: traitCollection).cgColor)
        ctx.textPosition = at
        CTLineDraw(CTLineCreateWithAttributedString(string), ctx)
    }
}
