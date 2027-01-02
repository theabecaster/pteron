import UIKit
import GhosttyVt
import RexKit

/// The terminal view: libghostty-vt for terminal state, drawn by our Metal renderer.
/// `TerminalHost` lays it out, zooms it and makes it first responder.
///
/// This file is the output side: feeding, snapshot restore, grid, font, theme, cursor and the
/// drawable's lifetime. Input, scrolling and selection live in the `+Input`, `+Scroll` and
/// `+Selection` extension files.
final class GhosttyTerminalView: UIView {
    /// Hosts the CAMetalLayer. The scroll surface (`GhosttyScroller`) lies over it.
    final class MetalView: UIView {
        override class var layerClass: AnyClass { CAMetalLayer.self }
        // swiftlint:disable:next force_cast
        var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    }

    /// Held weakly. Setting it reports the current grid once.
    weak var engineDelegate: (any TerminalEngineDelegate)? {
        didSet { engineDelegate?.engineGridChanged(cols: cols, rows: rows) }
    }

    // MARK: State shared with the phase 2 extensions

    let core: GhosttyCore
    let renderer: GhosttyRenderer
    let metalView = MetalView()
    private(set) var atlas: GhosttyGlyphAtlas
    private(set) var fontSize: CGFloat
    /// The font; nil for Meslo.
    private(set) var face: TerminalFace?
    private(set) var cols: Int
    private(set) var rows: Int
    private(set) var theme: TermTheme?
    private(set) var displayScale: CGFloat
    /// The pane's cell size on the server, as its program is told it (`TerminalStream.cellPixels`):
    /// SGR-Pixels reports (mode 1016) are made in it. Nil while unknown. The host sets it with
    /// every size the stream says.
    var paneCellPixels: CellPixels?

    // Input: stored state for GhosttyTerminalView+Input.swift and GhosttyInputText.swift, which
    // hold the first-responder overrides and the UIKeyInput / UITextInput conformance.
    /// Asked before any of this view's pans begins (scroll, wheel or arrow drag).
    var panGate: ((UIPanGestureRecognizer) -> Bool)?
    /// Asked before the view's own single tap (a mouse click for the program) fires.
    var tapGate: (() -> Bool)?
    /// Sees each hardware key press before it is encoded; true means a key binding ran and the
    /// key must not reach the program.
    var keyHook: ((UIKey) -> Bool)?
    /// Called when the view becomes (true) or stops being (false) first responder.
    var keyboardFocusHook: ((Bool) -> Void)?
    /// One-shot ctrl / alt for the next key typed on the system keyboard (the key bar sets
    /// them). Cleared after use, with `.terminalEngineControlModifierReset` /
    /// `.terminalEngineMetaModifierReset` posted (object: this view).
    var controlModifier = false
    var metaModifier = false
    /// The key bar's ⌘ is on: the next key typed on the system keyboard is not typed. It goes to
    /// `commandKeyHook` (the key bar, which runs it through the keymap) as the text it would have
    /// typed, DEL for Delete. The key bar clears the flag.
    var commandModifier = false
    var commandKeyHook: ((String) -> Void)?
    /// The system's Paste action reached this view (`paste(_:)`): the host pastes the clipboard as
    /// its Paste key does. Nil: the view can't paste.
    var pasteHook: (() -> Void)?
    var keyboardAppearance: UIKeyboardAppearance = .dark
    /// What the keyboard may do to typed text, as it reads it now (`TypingAids`), and what the
    /// pane's program asks for. The first follows the second only as the keyboard comes up
    /// (`wantTypingAids`).
    var typingAids = TypingAids.raw
    /// Compose is open for this pane (`TerminalHost.composeSlot`): its field takes the keyboard
    /// whenever this view does, so this view brings it up with the field's aids.
    var composeOpen = false
    var wantedTypingAids = TypingAids.raw
    let inputState = GhosttyInputState()
    weak var inputDelegate: (any UITextInputDelegate)?
    var markedTextStyle: [NSAttributedString.Key: Any]?
    private(set) lazy var tokenizer: any UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)
    private var storedInputView: UIView?
    private var storedInputAccessoryView: UIView?
    override var inputView: UIView? {
        get { storedInputView }
        set { storedInputView = newValue }
    }
    override var inputAccessoryView: UIView? {
        get { storedInputAccessoryView }
        set {
            storedInputAccessoryView = newValue
            inputAccessoryHook?()
        }
    }
    /// Called after `inputAccessoryView` is set.
    var inputAccessoryHook: (() -> Void)?
    // END input

    // Selection: stored state for GhosttyTerminalView+Selection.swift.
    var selectionState = GhosttySelectionState()
    /// The fixed end of the drag under way.
    lazy var selectionAnchor = GhosttySelectionAnchor(core: core)
    /// The long press the host retargets. No target of its own.
    lazy var selectionPress: UILongPressGestureRecognizer = {
        let press = UILongPressGestureRecognizer()
        addGestureRecognizer(press)
        return press
    }()
    // END selection

    // Scroll: stored state for GhosttyTerminalView+Scroll.swift. Created on first use
    // (`didMoveToSuperview`, or any scroll member).
    lazy var scroller = GhosttyScroller(view: self)
    /// The scroller once it is built: stopping a coast must not build it early, which would put
    /// its surface above views added before it.
    weak var builtScroller: GhosttyScroller?

    /// Called when the program enters (true) or leaves (false) the alternate screen.
    var alternateScreenHook: ((Bool) -> Void)?
    /// Called once for a drag that goes into the scrollback while the keyboard covers the view.
    var readingHook: (() -> Void)?
    /// Called with where the view is in the scrollback: when the render thread's news arrives
    /// (at most 30 times a second) and on every scroll step.
    var scrollPlaceHook: ((GhosttyScrollPlace) -> Void)?
    // END scroll

    // Taps: links and prompt clicks (GhosttyTap.swift).
    let taps = GhosttyTapState()
    // END taps

    // Find: stored state for GhosttyTerminalView+Find.swift.
    /// Called on the main thread with the newest result after a search pass published one.
    var findHook: ((FindResult) -> Void)?
    /// A hop to the main thread for `findHook` is queued.
    let findUpdatePending = GhosttyFlag()
    // END find

    private var registered = false
    /// Counts `setGrid` calls; a restore remembers the count it was queued at.
    private var gridEpoch = 0
    /// Whether the pane is the front pane, as the host last said, and what the program was last
    /// told about it (`setProgramFocus`, `sayFocus`).
    var programFocus = ProgramFocus()
    /// The pane's saved text lies over it (`TerminalHost.setUnderSaved`): the program is told nothing of
    /// its focus until that has gone.
    var focusUntold = false
    private var restoreEpoch = -1
    private var inForeground = true
    /// The app is active: not under Control Center, the app switcher or a call.
    private var appActive = true
    /// The stream may be behind the program (`setCatchingUp`).
    private var catchingUp = false
    /// Something opaque lies over the pane (the agent board): nothing is drawn and no key is
    /// taken, as for a pane off screen. Parsing goes on, so the screen is current when the cover
    /// goes. False unless the host says otherwise.
    var covered = false {
        didSet { if covered != oldValue { updateVisibility() } }
    }
    /// The app is locked (`AppLock`), or the pane's saved text shows: no key, text or paste is taken.
    /// Drawing goes on, so the pane is there at once when what lies over it goes.
    var locked = false
    /// A message of Compose is being saved before it goes (`TerminalHost.sendCompose`), for some
    /// milliseconds: a key taken now would overtake it. The keyboard stays.
    var saving = false {
        didSet { if saving { stopKeyRepeat() } }
    }
    /// The launch's splash hides the pane (`TerminalHost.setUnderSplash`). The keyboard stays here too.
    var underSplash = false
    /// Hears of a hardware key that went down meanwhile, and of other text (nil).
    var unseenKeyHook: ((UIKey?) -> Void)?
    /// Nothing typed or pasted is this pane's.
    var takesNothing: Bool { covered || locked || saving || underSplash }

    /// Drawables per pane's layer. Benchmark builds take `-drawables 2` to compare.
    nonisolated static let drawableCount: Int = {
        #if DEBUG || BENCH
        let n = UserDefaults.standard.integer(forKey: "drawables")
        if n == 2 || n == 3 { return n }
        #endif
        return 3
    }()

    init(frame: CGRect, face: TerminalFace? = nil, fontSize: CGFloat, cols: Int = 80, rows: Int = 24,
         drawables: Int = GhosttyTerminalView.drawableCount) {
        self.fontSize = fontSize
        self.face = face
        self.cols = cols
        self.rows = rows
        displayScale = UIScreen.main.scale
        atlas = GhosttyGlyphAtlas.shared(face: face, pointSize: fontSize, scale: displayScale)
        core = GhosttyCore(cols: cols, rows: rows)
        renderer = GhosttyRenderer(core: core, atlas: atlas)
        super.init(frame: frame)

        isOpaque = true
        metalView.isUserInteractionEnabled = false
        // A frame is never scaled to the layer. Between a change of the view's size and the
        // first frame drawn for it, the layer still shows the last one: anchored top-left at its
        // own pixels it keeps its scale, where the default stretched it to the new bounds (a
        // pane back from the background showed its text several times too large).
        metalView.contentMode = .topLeft
        let layer = metalView.metalLayer
        layer.device = GhosttyMetal.systemDevice
        layer.pixelFormat = GhosttyMetal.pixelFormat
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.contentsScale = displayScale
        layer.maximumDrawableCount = drawables
        // `nextDrawable` runs on the render thread every pane shares. With the timeout it comes
        // back with nil after a second when no drawable is free; without it, it never would.
        // The renderer then leaves the pane alone for a while (`GhosttyRenderer.drawableRetryAt`).
        layer.allowsNextDrawableTimeout = true
        addSubview(metalView)

        let renderer = renderer
        core.onDirty = { [weak renderer] in
            guard let renderer else { return }
            renderer.needsFrame.store(true, ordering: .relaxed)
            // Off screen or in the background nothing is drawn: don't start the display link for
            // every chunk of output. `setVisible(true)` asks for the frame that was skipped.
            if renderer.isVisible.load(ordering: .relaxed) { GhosttyRenderThread.shared.wake() }
        }
        renderer.setLayer(layer)
        // A program that turns focus reports on while its pane is in front is told so
        // (`ProgramFocus.Moment.asked`).
        core.input.setFocusAskedHandler { [weak self] in
            DispatchQueue.main.async { self?.sayFocus(.asked) }
        }
        core.resize(cols: cols, rows: rows, cellWidthPx: atlas.metrics.cellWidth, cellHeightPx: atlas.metrics.cellHeight)
        // No shortcut row above an iPad's keyboard (undo, redo, paste): they would edit the
        // keyboard's shadow line, not the program's, and the key bar has paste. With a hardware
        // keyboard the same groups would fill its floating bar. An iPhone shows none anyway.
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []

        NotificationCenter.default.addObserver(self, selector: #selector(appDidBackground),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appWillForeground),
                                               name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appWillResignActive),
                                               name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
        // Predicted echo's underline at full alpha with Increase Contrast.
        renderer.setIncreaseContrast(UIAccessibility.isDarkerSystemColorsEnabled)
        NotificationCenter.default.addObserver(self, selector: #selector(contrastChanged),
                                               name: UIAccessibility.darkerSystemColorsStatusDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(inputModeChanged),
                                               name: UITextInputMode.currentInputModeDidChangeNotification, object: nil)
        // The window moved to a display of another scale: the view stays in it, so
        // `didMoveToWindow` doesn't run.
        registerForTraitChanges([UITraitDisplayScale.self]) { (view: GhosttyTerminalView, _) in
            if view.window != nil, !view.changingTraits { view.follow(scale: view.traitCollection.displayScale) }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func contrastChanged() { renderer.setIncreaseContrast(UIAccessibility.isDarkerSystemColorsEnabled) }

    /// The keyboard changed its input mode (a language, dictation): what was read of it is old.
    @objc private func inputModeChanged() { inputState.modeLanguage = nil }

    /// The one teardown: the host keeps a pane's view while the pane may come back on screen
    /// (`TerminalHostPool`) and lets go of it when the pane is closed.
    ///
    /// What can outlive the view, and for how long:
    /// - The render thread holds the renderer (and through it the core) until its `remove`
    ///   block has run. A pass that is drawing this pane right now finishes its frame; after
    ///   `retire` no other pass asks the layer for a drawable.
    /// - Blocks on the feed queue hold the core until they have run: bytes still to parse and a
    ///   restore under way finish, then the core frees its terminal there.
    /// - The compression steps and the hold timer hold the core weakly and stop by themselves.
    /// Nothing holds the view: the core's handlers capture the renderer or the scroller weakly.
    deinit {
        renderer.retire()
        if registered { GhosttyRenderThread.shared.remove(renderer) }
    }

    // MARK: Output

    /// The hot path for live output. The buffer is only valid during the call; the core copies
    /// it once and parses on its own queue.
    func feed(buffer: UnsafeBufferPointer<UInt8>) {
        core.feed(UnsafeRawBufferPointer(buffer))
    }

    /// Calls `done` on the main thread once everything fed so far has been parsed.
    func whenParsed(_ done: @escaping @MainActor () -> Void) {
        core.enqueue { DispatchQueue.main.async { done() } }
    }

    /// Calls `done` once on the main thread when a frame begun after this call has been handed to
    /// the GPU (`GhosttyRenderer.afterNextFrame`).
    func afterNextFrame(_ done: @escaping @MainActor () -> Void) {
        renderer.afterNextFrame { DispatchQueue.main.async { done() } }
    }

    /// The pane's stream is catching up (true) or current again: the cursor is hollow
    /// meanwhile, and `hold` keeps the screen on show until then (`GhosttyCore.setCatchUpHold`).
    /// `shown`: called on the main thread when the current screen is on the display (true). Where the display doesn't say
    /// so, it is told (false) once the frame must have been there, and may still hear true after that.
    func setCatchingUp(_ on: Bool, hold: Bool, shown: (@MainActor (Bool) -> Void)? = nil) {
        catchingUp = on
        // A flick's coast was for the screen before: it never resumes on the one caught up to.
        if on { builtScroller?.stopCoast() }
        // The hold of an app that is away keeps its frame until the host ends it. Any other ends before the
        // renderer is told, so the frame it draws for `shown` is never one of the screen held.
        if !(on && hold), !awayHold { core.setCatchUpHold(false) }
        var onDisplay: (@Sendable (Bool) -> Void)?
        if let shown { onDisplay = { really in DispatchQueue.main.async { shown(really) } } }
        renderer.setFenced(on, shown: onDisplay)
        if on, hold, !awayHold { core.setCatchUpHold(true) }
    }

    /// The app leaves the front with this screen on show: it stays on show, as it was drawn,
    /// until `endAwayHold()`, with no time limit (`AwayFrame`). Output, a restore and a resize
    /// are parsed meanwhile as always.
    func holdWhileAway() {
        guard !awayHold else { return }
        awayHold = true
        core.setCatchUpHold(true, limited: false)
    }

    /// The return has caught up, or had nothing to catch up: the screen follows the terminal
    /// again, drawn as one frame.
    func endAwayHold() {
        guard awayHold else { return }
        awayHold = false
        core.setCatchUpHold(false)
    }

    /// The app's away hold is on (`holdWhileAway`).
    private(set) var awayHold = false

    func feed(text: String) {
        var t = text
        t.withUTF8 { core.feed(UnsafeRawBufferPointer($0)) }
    }

    /// The pane's next frame is marked as it comes to the display (`LinkMarks`): the first in a window, or of a restored screen.
    func marksNextFrame(of pane: String, as name: StaticString = "frame") {
        #if DEBUG || BENCH
        renderer.marksNext.withLock { $0 = (name, pane) }
        #endif
    }

    /// Restores a `GHOSTSNP` snapshot. False if `bytes` is none; else `done` runs once on the
    /// main thread: true when the restored terminal is in place, false when decoding failed. `pane` names it in the
    /// benchmark's mark.
    func restoreSnapshot(_ bytes: [UInt8], of pane: String = "", done: @escaping @MainActor (Bool) -> Void) -> Bool {
        restoreSnapshot(bytes, of: pane, trailing: nil, done: done)
    }

    /// Like `restoreSnapshot(_:done:)`, for bytes that go on after the snapshot (a capture of
    /// a stream): once the snapshot is restored, `trailing` gets the bytes behind it and what it
    /// returns is parsed before anything fed later (`GhosttyCore.restore`).
    func restoreSnapshot(_ bytes: [UInt8], of pane: String = "", trailing: (@Sendable (ArraySlice<UInt8>) -> [UInt8])?,
                         done: @escaping @MainActor (Bool) -> Void) -> Bool {
        guard GhosttyCore.isSnapshot(bytes) else { return false }
        builtScroller?.stopCoast()
        restoreEpoch = gridEpoch
        core.restore(snapshot: bytes, trailing: trailing) { [weak self, core] used in
            if used != nil {
                PerfProbe.active?.ghosttyRestored(core)  // PERF: the restored terminal is in place
                LinkMarks.mark("restored", pane)  // PERF
                DispatchQueue.main.async { [weak self] in
                    self?.terminalRestored()
                    if self?.window != nil { self?.marksNextFrame(of: pane, as: "seen") }  // PERF
                    done(true)
                }
            } else {
                DispatchQueue.main.async { done(false) }
            }
        }
        return true
    }

    /// A snapshot replaced the terminal.
    private func terminalRestored() {
        // The selection went with the old terminal: forget it here too, so the host's next
        // question (`hasActiveSelection`, `selectionRects`) is answered "none" without a lock.
        // A drag still under way stays a drag, with nothing to extend. Not if the user has
        // already selected on the new terminal.
        if !core.hasSelection {
            selectionState.active = false
            selectionState.fromGesture = false
            selectionState.moved = false
            selectionState.autoscrollRequest = nil
        }
        // The restored terminal has the snapshot's grid.
        adoptCoreGrid()
        // And the snapshot's screen. Said now, from the terminal as parsed: the first frame may
        // be a hold away, and the grid that fits depends on the screen (`alternateScreenHook`).
        scroller.screenRestored(alternate: core.input.modes.alternateScreen)
    }

    /// Takes over the grid a snapshot restore gave the terminal, unless a later `setGrid` is
    /// already queued behind it (then that one wins and the two agree again).
    private func adoptCoreGrid() {
        guard gridEpoch == restoreEpoch else { return }
        let g = core.gridSize
        guard g.cols != cols || g.rows != rows else { return }
        cols = g.cols
        rows = g.rows
        engineDelegate?.engineGridChanged(cols: cols, rows: rows)
    }

    // MARK: Geometry

    /// One cell in points at the current font.
    var cellSize: CGSize { atlas.metrics.cellSizePoints }

    /// Sizes the local grid. Never resets modes the program set. Reports through the delegate.
    func setGrid(cols: Int, rows: Int, force: Bool) {
        let c = max(1, cols), r = max(1, rows)
        guard force || c != self.cols || r != self.rows else { return }
        self.cols = c
        self.rows = r
        gridEpoch &+= 1
        core.resize(cols: c, rows: r, cellWidthPx: atlas.metrics.cellWidth, cellHeightPx: atlas.metrics.cellHeight)
        engineDelegate?.engineGridChanged(cols: c, rows: r)
    }

    /// Font and size in one change: one atlas, one new cell size.
    func setFont(face: TerminalFace?, size: CGFloat) {
        guard size != fontSize || face != self.face else { return }
        fontSize = size
        self.face = face
        reloadAtlas()
    }

    private func reloadAtlas() {
        atlas = GhosttyGlyphAtlas.shared(face: face, pointSize: fontSize, scale: displayScale)
        renderer.setAtlas(atlas)
        // Same grid, new cell pixel size. Terminal modes are untouched.
        core.resize(cols: cols, rows: rows, cellWidthPx: atlas.metrics.cellWidth, cellHeightPx: atlas.metrics.cellHeight)
    }

    func apply(theme t: TermTheme) {
        theme = t
        backgroundColor = t.uiBG
        metalView.backgroundColor = t.uiBG
        keyboardAppearance = t.isDark ? .dark : .light
        core.setColors(Self.colors(t))
        // A 55% wash, as TermTheme.uiSelection is.
        let s = Self.rgb(t.selectionBackground)
        renderer.setSelectionColor(GhosttyRowBuilder.pack(UInt8((s >> 16) & 0xff), UInt8((s >> 8) & 0xff), UInt8(s & 0xff), 140))
        renderer.setFindColors(Self.findColors(t))
    }

    static func colors(_ t: TermTheme) -> GhosttyThemeColors {
        GhosttyThemeColors(foreground: rgb(t.foreground), background: rgb(t.background), cursor: rgb(t.cursor),
                           ansi: (0..<16).map { rgb(t.ansi[safe: $0] ?? t.foreground) })
    }

    /// Find's tints from the theme: ANSI yellow for every match, bright yellow for the current one.
    static func findColors(_ t: TermTheme) -> GhosttyFindHighlights.Colors {
        .theme(yellow: rgb(t.ansi[safe: 3] ?? t.foreground), brightYellow: rgb(t.ansi[safe: 11] ?? t.foreground))
    }

    static func rgb(_ hex: String) -> UInt32 {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        var v: UInt64 = 0
        Scanner(string: s).scanHexInt64(&v)
        if s.count == 3 {
            let r = (v >> 8) & 0xf, g = (v >> 4) & 0xf, b = v & 0xf
            return UInt32(r * 17) << 16 | UInt32(g * 17) << 8 | UInt32(b * 17)
        }
        return UInt32(v & 0xff_ffff)
    }

    // MARK: Drawable lifetime

    override func layoutSubviews() {
        super.layoutSubviews()
        metalView.frame = bounds
        updateDrawable()
    }

    private func updateDrawable() {
        // Off screen without drawables: a layout there (a resize from the server) makes none.
        guard !drawablesReleased else { return }
        let w = Int((bounds.width * displayScale).rounded()), h = Int((bounds.height * displayScale).rounded())
        guard w > 0, h > 0 else {
            // A layer with no area shows no drawable, so none would come back to its pool: the
            // renderer must not ask for one (it draws nothing at size zero).
            renderer.setDrawableSize(width: 0, height: 0)
            return
        }
        let size = CGSize(width: w, height: h)
        if metalView.metalLayer.drawableSize != size { metalView.metalLayer.drawableSize = size }
        renderer.setDrawableSize(width: w, height: h)
    }

    /// The pane is parked: its layer gives its drawables back (three of the pane's size in
    /// pixels) and nothing is drawn until `restoreDrawables()`.
    func releaseDrawables() {
        drawablesReleased = true
        renderer.setDrawableSize(width: 0, height: 0)
        metalView.metalLayer.drawableSize = CGSize(width: 1, height: 1)
    }

    /// The layer's drawable size in pixels, for tests.
    var metalLayerDrawableSize: CGSize { metalView.metalLayer.drawableSize }

    /// The parked pane is back: drawables at the view's size again, made as the first frame asks.
    func restoreDrawables() {
        drawablesReleased = false
        updateDrawable()
    }
    private var drawablesReleased = false

    /// The host only gives its views new traits (`TerminalHost.forgetTraits`): the pane is not on a
    /// screen, whatever window it is in.
    var changingTraits = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard !changingTraits else { return }
        if let scale = window?.screen.scale { follow(scale: scale) }
        updateVisibility()
    }

    /// Draws at the pixels of the display it is on now: the glyphs, the layer and its drawables.
    /// A cell is whole pixels, so its size in points can change, and the host fits the grid again.
    private func follow(scale: CGFloat) {
        guard scale > 0, scale != displayScale else { return }
        let cell = cellSize
        displayScale = scale
        metalView.metalLayer.contentsScale = scale
        reloadAtlas()
        updateDrawable()
        if cellSize != cell { engineDelegate?.engineCellSizeChanged() }
    }

    @objc private func appDidBackground() {
        inForeground = false
        updateVisibility()
    }

    @objc private func appWillForeground() {
        inForeground = true
        updateVisibility()
    }

    @objc private func appWillResignActive() {
        appActive = false
        builtScroller?.stopCoast()
    }

    @objc private func appDidBecomeActive() { appActive = true }

    /// A flick may go on scrolling the program (`GhosttyScroller`, Coast): the pane is drawn
    /// (in a window, in the foreground, uncovered), the app is active, and the stream is not
    /// catching up.
    var programCoastMayRun: Bool {
        window != nil && inForeground && !windowAway && appActive && !covered && !catchingUp
    }

    /// The view's window is off the screen while another of the app's is on it (`TerminalHost.setWindowAway`).
    var windowAway = false { didSet { if windowAway != oldValue { updateVisibility() } } }

    /// Whether it draws now (`updateVisibility`).
    var isDrawing: Bool { renderer.isVisible.load(ordering: .relaxed) }

    /// Draw only on screen, in the foreground and uncovered. Parsing continues either way.
    private func updateVisibility() {
        let visible = window != nil && inForeground && !windowAway && !covered
        if visible && !registered {
            registered = true
            GhosttyRenderThread.shared.add(renderer)
        }
        renderer.setVisible(visible)
        // A pane no one sees sends its program nothing.
        if !visible { builtScroller?.stopCoast() }
        // A find that missed output while hidden refreshes once.
        if visible { core.find?.visibilityChanged() }
    }
}
