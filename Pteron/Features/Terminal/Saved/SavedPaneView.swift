import UIKit
import UIKit.UIGestureRecognizerSubclass

/// A pane's text as it was, to scroll, select and copy: a terminal of its own that no program is
/// behind. It has no delegate, so nothing typed, tapped or reported has anywhere to go, and it is
/// `locked`, so it never takes the keyboard. Links and prompts in it do nothing.
///
/// It draws as the live pane does, so the two can change places without a pixel moving.
final class SavedPaneView: UIView, @preconcurrency UIEditMenuInteractionDelegate {
    let term: GhosttyTerminalView
    private(set) var selectionUI: TerminalSelectionController!
    /// The last finger on it was lifted, after whatever that ended has been done.
    var onLift: (() -> Void)?
    /// A finger is on it: reading must not end under it.
    var inUse: Bool { touches.count > 0 }

    private let touches = FingerCount()
    private let theme: TermTheme
    private var menuTarget: CGRect?
    private lazy var editMenu = UIEditMenuInteraction(delegate: self)

    init(face: TerminalFace?, fontSize: CGFloat, theme: TermTheme) {
        self.theme = theme
        // It shows for seconds and draws when it is scrolled: two drawables do.
        term = GhosttyTerminalView(frame: .zero, face: face, fontSize: fontSize, drawables: 2)
        super.init(frame: .zero)
        clipsToBounds = true
        backgroundColor = theme.uiBG
        term.locked = true
        term.apply(theme: theme)
        addSubview(term)
        setupSelection()
        touches.onLift = { [weak self] in self?.onLift?() }
        addGestureRecognizer(touches)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Shows `text` (`GhosttyCore.savedText`), written for a grid of `cols` by `rows`, in a grid
    /// of `fitting`. `drawn` runs on the main thread once a frame with it is on its way to the screen.
    func show(text: String, cols: Int, rows: Int, fitting: (cols: Int, rows: Int), drawn: @escaping @MainActor () -> Void) {
        term.setGrid(cols: cols, rows: rows, force: true)
        // The cursor marks where a program would type: here is none.
        term.feed(text: text + "\u{1b}[?25l")
        fit(cols: fitting.cols, rows: fitting.rows)
        term.whenParsed { [weak self] in self?.term.afterNextFrame(drawn) }
    }

    /// Another grid: the text reflows, as a terminal's does.
    func fit(cols: Int, rows: Int) {
        term.setGrid(cols: cols, rows: rows, force: false)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // As the live pane is laid out (`TerminalHost.positionTerm`).
        let cell = term.cellSize
        let frame = CGRect(x: 0, y: 0, width: ceil(CGFloat(term.cols) * cell.width) + 0.5,
                           height: ceil(CGFloat(term.rows) * cell.height) + 0.5)
        if term.frame != frame { term.frame = frame }
    }

    // MARK: Selection (docs/selection.md)

    private func setupSelection() {
        // The view decides its taps itself (`tapped`).
        term.tapGate = { false }
        let direct = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        let press = term.selectionPress
        press.addTarget(self, action: #selector(longPressed(_:)))
        press.minimumPressDuration = 0.45
        press.allowedTouchTypes = direct
        term.scrollPanRecognizer.allowedTouchTypes = direct

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        tap.require(toFail: press)
        addGestureRecognizer(tap)

        let pointer = UIPanGestureRecognizer(target: self, action: #selector(pointerDragged(_:)))
        pointer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        pointer.maximumNumberOfTouches = 1
        term.addGestureRecognizer(pointer)

        term.addInteraction(editMenu)
        let ui = TerminalSelectionController(term: term)
        ui.install(in: self, above: term)
        ui.apply(tint: theme.uiCursor, rim: theme.uiBG)
        ui.playShimmer = { [weak self] in self?.shimmer($0) }
        ui.presentMenu = { [weak self] in self?.presentMenu(at: $0) }
        ui.dismissMenu = { [weak self] in self?.editMenu.dismissMenu() }
        selectionUI = ui
    }

    @objc private func longPressed(_ g: UILongPressGestureRecognizer) {
        let p = g.location(in: term)
        switch g.state {
        case .began: selectionUI.pressBegan(at: p)
        case .changed: selectionUI.pressMoved(to: p)
        case .ended: selectionUI.pressEnded(at: p)
        default: selectionUI.pressCancelled()
        }
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) { tap(at: g.location(in: term)) }

    /// A second and a third tap select the word and the line; a single one puts a selection away.
    func tap(at p: CGPoint) {
        let (onHandle, count) = selectionUI.countTap(at: p)
        if onHandle { return }
        if count >= 2 { return selectionUI.selectTap(at: p, line: count >= 3) }
        editMenu.dismissMenu()
        clearSelection()
    }

    /// A mouse or trackpad drag selects, and copies as the button comes up.
    @objc private func pointerDragged(_ g: UIPanGestureRecognizer) {
        let p = g.location(in: term)
        switch g.state {
        case .began:
            editMenu.dismissMenu()
            selectionUI.selectionCleared()
            let t = g.translation(in: term)
            term.beginSelection(at: CGPoint(x: p.x - t.x, y: p.y - t.y), word: false)
            term.extendSelection(to: p, autoscroll: false)
        case .changed:
            term.extendSelection(to: p, autoscroll: true)
        case .ended:
            term.endSelectionDrag()
            guard term.hasActiveSelection, let text = term.selectedText, !text.isEmpty else { return clearSelection() }
            UIPasteboard.general.string = text
            shimmer(term.selectionRects)
        default:
            term.endSelectionDrag()
            clearSelection()
        }
    }

    private func shimmer(_ rects: [CGRect]) { SelectionShimmer.play(on: term.layer, rects: rects, dark: theme.isDark) }

    private func clearSelection() {
        term.clearSelectedRange()
        selectionUI.selectionCleared()
    }

    // MARK: Edit menu

    private func presentMenu(at rect: CGRect) {
        menuTarget = rect
        if selectionUI.menuVisible {
            editMenu.reloadVisibleMenu()
            editMenu.updateVisibleMenuPosition(animated: false)
        } else {
            let configuration = UIEditMenuConfiguration(identifier: nil, sourcePoint: CGPoint(x: rect.midX, y: rect.minY))
            configuration.preferredArrowDirection = .down
            editMenu.presentEditMenu(with: configuration)
        }
    }

    /// Copy, with a selection, and Select All: nothing that needs a program or a computer.
    func menu() -> UIMenu {
        var items: [UIMenuElement] = []
        if term.hasActiveSelection {
            items.append(UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                guard let self else { return }
                if let s = self.term.selectedText, !s.isEmpty { UIPasteboard.general.string = s }
                self.clearSelection()
            })
        }
        items.append(UIAction(title: "Select All", image: UIImage(systemName: "character.textbox")) { [weak self] _ in
            self?.selectionUI.selectAll(showsMenu: false)
            // Once this menu has gone: Copy for what is selected now.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.selectionUI.showMenu() }
        })
        return UIMenu(children: items)
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? { menu() }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, willPresentMenuFor configuration: UIEditMenuConfiguration,
                             animator: any UIEditMenuInteractionAnimating) { selectionUI.menuVisible = true }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, willDismissMenuFor configuration: UIEditMenuConfiguration,
                             animator: any UIEditMenuInteractionAnimating) { selectionUI.menuVisible = false }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration) -> CGRect {
        menuTarget ?? .null
    }
}

/// Counts the fingers on a view and its subviews. It never recognizes anything, so it takes no
/// touch from the recognizers beside it, and none of them ends it.
final class FingerCount: UIGestureRecognizer {
    private(set) var count = 0
    var onLift: (() -> Void)?

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { count += touches.count }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lifted(touches.count) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lifted(touches.count) }
    override func reset() { count = 0 }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }

    private func lifted(_ n: Int) {
        guard count > 0 else { return }
        count = max(0, count - n)
        guard count == 0 else { return }
        state = .failed
        // After the recognizers that end with this touch: a selection is copied first.
        DispatchQueue.main.async { [weak self] in
            if let self, self.count == 0 { self.onLift?() }
        }
    }
}
