import RexKit
import UIKit

/// The early picture: on a slow connection a pane shows its newest screen, as one still image, while
/// the long history behind it still arrives (docs/terminal.md, Start).
///
/// A snapshot's first part, through READY, holds the screen. Where the rest is slow to come, the first
/// part is drawn off the main thread (`SnapshotPicture`) and laid over the pane that is in use. It is
/// only a picture: the terminal under it, its restore and its scrollback are as without one, and nothing
/// done at it reaches a program (`TerminalStream.screenCovered`, `TerminalHost.refusesUnseen`). In the
/// turn the stream's fence comes down the pane is live again, and the image goes with the first frame
/// drawn after that.
@MainActor
final class EarlyPicture {
    /// The longest READY part that is copied and decoded for a picture (133 KB is the most seen).
    static let limit = 1 << 20
    /// How long the image waits for the frame that takes its place.
    static let longestSwap: TimeInterval = 1

    /// Whether the link to the pane's computer is slow: at once if it is, never, and no timer, if it is not.
    /// Nil while nobody knows: what comes after READY decides (`HistoryPace`).
    var linkIsSlow: () -> Bool? = { nil }
    /// The picture on its way is made because the link is slow, and not because its history is late.
    fileprivate var goesByLink = false
    /// The app's one picture (`TerminalHostPool`).
    var turn = EarlyPictureTurn()

    /// READY came for the snapshot arriving now. The filter may say it twice.
    var readyCame = false
    /// Until its one try is used up: the snapshot's bytes up to READY, and which one it is
    /// (`TerminalStream.snapshotSerial`).
    var ready: (count: Int, serial: Int)?
    fileprivate var pace: HistoryPace?
    var work: DispatchWorkItem? { didSet { oldValue?.cancel() } }
    var job: SnapshotPicture.Job?
    /// The picture on show.
    fileprivate(set) var view: EarlyPictureView?
    /// The image of a picture that is over, until the live screen is drawn under it.
    fileprivate(set) var leaving: EarlyPictureView?
    /// The pane's touches, as long as UIKit keeps them. One that is down belongs to the screen it
    /// began on: a picture laid over it would let it open or select what is no longer seen.
    let touches = NSHashTable<UITouch>.weakObjects()
    var touchIsDown: Bool { touches.allObjects.contains { $0.phase != .ended && $0.phase != .cancelled } }
    /// "Loading history…", waiting to show.
    var chip: DispatchWorkItem? { didSet { oldValue?.cancel() } }
    /// It is being made, shows, or is on its way out.
    fileprivate var isOut: Bool { job != nil || view != nil || leaving != nil }

    // Tests put their own here.
    var chipDelay: TimeInterval = 2.5
    var now: () -> TimeInterval = { CACurrentMediaTime() }
    var later: (TimeInterval, DispatchWorkItem) -> Void = { DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1) }
    var afterFrame: (GhosttyTerminalView, @escaping @MainActor () -> Void) -> Void = { $0.afterNextFrame($1) }
    var make: (SnapshotPicture.Request, SnapshotPicture.Job, @escaping @MainActor (SnapshotPicture.Picture?) -> Void) -> Void = {
        SnapshotPicture.make($0, $1, done: $2)
    }

    /// Where a picture `size` large goes in a pane that shows `height` points above what covers
    /// its bottom: at the top, as the terminal, if it fits; else its last row at the bottom, as far
    /// as the cursor's row stays in view (after `clear` everything below it is blank).
    static func origin(of size: CGSize, cursorRow: Int, rowHeight: CGFloat, height: CGFloat) -> CGPoint {
        CGPoint(x: 0, y: min(0, max(height - size.height, -CGFloat(cursorRow) * rowHeight)))
    }

    deinit { job?.cancel() }
}

/// The app's one early picture: an image can take 48 MB.
@MainActor
final class EarlyPictureTurn {
    private weak var holder: TerminalHost?

    /// `host` makes one: another pane's goes, on show or on its way. Where that was over, that pane may be
    /// waiting to look at its next snapshot, and goes on.
    func take(_ host: TerminalHost) {
        if let holder, holder !== host, holder.early.isOut { holder.dropPicture() }
        holder = host
    }
}

/// Whether the history behind a snapshot's screen is slow to come, by what came of it since READY.
///
/// Counted as unpacked (a colored transcript on 3G brings 384 KB a second, from 85), over all the time since
/// READY: a quiet moment after a fast start is not slow, nor is a fast link that the panes of a split share.
struct HistoryPace {
    /// The first look after READY: before that a new connection is still speeding up.
    static let first: TimeInterval = 0.5
    static let again: TimeInterval = 0.25
    /// A look that comes this much too late says nothing about the link: the main thread was busy, and
    /// what has come may still wait for it.
    static let late: TimeInterval = 0.1
    /// Less than this in a second is slow.
    static let slowBytes = 512 << 10

    private let began: TimeInterval
    private let count: Int
    private(set) var next: TimeInterval

    /// READY at `now`, as byte `count`.
    init(at now: TimeInterval, count: Int) {
        began = now
        self.count = count
        next = now + Self.first
    }

    /// The pane is seen from `now` on: a look that was due before isn't late.
    mutating func seen(at now: TimeInterval) { next = max(next, now) }

    /// The look that was due at `next`, with `total` bytes here.
    mutating func isSlow(at now: TimeInterval, total: Int) -> Bool {
        let late = now - next > Self.late
        next = now + Self.again
        return !late && Double(total - count) < Double(Self.slowBytes) * (now - began)
    }
}

/// The picture over its pane: opaque over all of it, so neither the loader nor an old screen shows or
/// is touched beside a small one.
final class EarlyPictureView: UIView {
    /// The pane's width the picture was made for.
    let paneWidth: CGFloat
    /// The pane had a screen as the picture came: the person can go back to it. What the terminal gets
    /// under the picture is none they saw.
    let coversScreen: Bool
    /// A touch on it ended: a tap (true) or a drag.
    var onTouch: ((Bool) -> Void)?
    /// Where the finger came down; nil once it moved too far for a tap.
    private var down: CGPoint?
    private let picture: SnapshotPicture.Picture
    let imageView: UIImageView

    init(_ picture: SnapshotPicture.Picture, paneWidth: CGFloat, coversScreen: Bool, background: UIColor) {
        self.picture = picture
        self.paneWidth = paneWidth
        self.coversScreen = coversScreen
        imageView = UIImageView(image: picture.image)
        super.init(frame: .zero)
        backgroundColor = background
        isOpaque = true
        clipsToBounds = true
        imageView.contentMode = .scaleToFill
        addSubview(imageView)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Fills `bounds`, of whose bottom `covered` points lie below the screen.
    func place(in bounds: CGRect, covered: CGFloat) {
        frame = bounds
        imageView.frame = CGRect(origin: EarlyPicture.origin(of: picture.size, cursorRow: picture.cursorRow, rowHeight: picture.rowHeight,
                                                             height: bounds.height - covered), size: picture.size)
    }

    // The touches are its own: none goes on to the pane.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { down = touches.first?.location(in: self) }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let from = down, let to = touches.first?.location(in: self), hypot(to.x - from.x, to.y - from.y) > 10 else { return }
        down = nil
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { down = nil }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        let tap = down != nil
        down = nil
        onTouch?(tap)
    }
}

extension TerminalHost {
    /// The snapshot arriving now is past its READY record. There is one try for each.
    func snapshotReady() {
        guard !early.readyCame else { return }
        early.readyCame = true
        early.ready = (snapshot.count, stream.snapshotSerial)
        LinkMarks.mark("ready", stream.blockID)  // PERF
        early.pace = HistoryPace(at: early.now(), count: snapshot.count)
        lookForPicture(slow: false)
    }

    /// Makes the picture if the link is slow, else looks again later, while the pane is in use
    /// (`pictureFollowsUse`). `slow`: the pane's own answer, where nobody knows.
    private func lookForPicture(slow own: Bool) {
        early.work = nil
        let slow = early.linkIsSlow()
        guard slow != false, isInUse, let next = early.pace?.next else { return }
        if slow ?? own {
            early.goesByLink = slow == true
            return makePicture()
        }
        lookForPicture(after: next - early.now())
    }

    private func lookForPicture(after delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lookForPicture(slow: self.early.pace?.isSlow(at: self.early.now(), total: self.snapshot.count) ?? false)
        }
        early.work = work
        early.later(delay, work)
    }

    /// The one pane the person has in front of them, of all windows, seen and not only on its way to it.
    private var isInUse: Bool {
        isActive && !otherWindowInUse && window != nil && !isParked && !isWarm && !covered && !appLocked && !isAway
            && UIApplication.shared.applicationState != .background
    }

    /// The pane may have come into use, or gone out of it. Its picture goes with that. A snapshot that still
    /// arrives has its look once the pane is in use: as it is due, or in the next turn if it was already or the
    /// link is known.
    func pictureFollowsUse() {
        guard early.ready != nil || early.isOut else { return }
        if !isInUse {
            early.work = nil
            if early.isOut { dropPicture() }
        } else if early.work == nil, !early.isOut {
            let now = early.now(), slow = early.linkIsSlow()
            early.pace?.seen(at: now)
            if slow != false, let next = early.pace?.next { lookForPicture(after: slow == true ? 0 : next - now) }
        }
    }

    /// The snapshot is here whole: no picture is made any more. One on show stays until the live
    /// screen is there.
    func snapshotArrived() {
        early.work = nil
        early.ready = nil
        early.job?.cancel()
        early.job = nil
    }

    /// A picture lies over the pane, laid out. Every end of one makes this false in the same turn.
    var showsPicture: Bool { early.view != nil }

    /// The one gate for what reaches the pane's program, or its terminal on the computer: a paste, a file, a
    /// key's action, Clear. While the person sees an early picture or the tab's saved text nothing goes, nor to
    /// another screen than the one it was meant for (`GhosttyInputState.screens`), and a notice says so. (Typed
    /// bytes end in the stream's fence, `TerminalStream.screenCovered`.) What only moves panes and tabs doesn't ask.
    func refusesUnseen(since screen: Int? = nil) -> Bool {
        let unseen = underSaved || showsPicture
        guard unseen || screen ?? term.inputState.screens != term.inputState.screens else { return false }
        Notice.shared.show(unseen ? Messages.stillReconnecting : Messages.paneChanged, style: .neutral)
        return true
    }

    /// The same for an action, by whether it acts on the program.
    func refuses(_ action: AppAction, since screen: Int? = nil) -> Bool {
        let acts = if case .files(let c) = action { c != .browse } else {
            action.types(onAlternateScreen: term.core.input.modes.alternateScreen)
        }
        return acts && refusesUnseen(since: screen)
    }

    /// Asked before the picture is made, and again before it shows. A no uses up the snapshot's try. The tab's
    /// saved text forbids none: it goes for the picture (`SavedTabs`).
    private func mayCover() -> Bool {
        // VoiceOver can't read a picture, and nobody's reading is covered.
        guard let ready = early.ready, early.view == nil, ready.count <= EarlyPicture.limit, ready.serial == stream.snapshotSerial,
              stream.isLive, stream.isFenced, isInUse, !voiceOver(), !isScrolledBack, !(term.builtScroller?.userMoving ?? false),
              !selecting, !term.hasActiveSelection, !findOpen else {
            early.ready = nil
            return false
        }
        // Not laid out yet, or a finger is down: not yet.
        guard bounds.width > 20, bounds.height > 20, !early.touchIsDown else {
            lookForPicture(after: HistoryPace.again)
            return false
        }
        return true
    }

    private func makePicture() {
        guard mayCover(), let ready = early.ready else { return }
        early.turn.take(self)
        let metrics = term.atlas.metrics, width = bounds.width
        let request = SnapshotPicture.Request(bytes: snapshot.prefix(ready.count), colors: GhosttyTerminalView.colors(theme), face: face,
                                              fontSize: fontSize, scale: term.displayScale,
                                              cell: .init(width: metrics.cellWidth, height: metrics.cellHeight), width: width)
        let job = SnapshotPicture.Job()
        early.job = job
        early.make(request, job) { [weak self] picture in
            // Another job, or none: this one's snapshot, theme or font is gone.
            guard let self, self.early.job === job else { return }
            self.early.job = nil
            guard let picture, self.bounds.width == width else { return self.early.ready = nil }
            // The link turned out to be fast meanwhile: the history may be here in a moment.
            if self.early.goesByLink, self.early.linkIsSlow() != true { return self.lookForPicture(slow: false) }
            guard self.mayCover() else { return }
            self.show(picture)
        }
    }

    private func show(_ picture: SnapshotPicture.Picture) {
        removeLeaving()
        let view = EarlyPictureView(picture, paneWidth: bounds.width, coversScreen: hasScreen, background: theme.uiBG)
        view.onTouch = { [weak self] tap in
            guard let self else { return }
            self.onFocus?()
            // With no screen to uncover the picture stays, and a tap brings the keyboard and its key bar
            // as on a live pane: Compose is there. No key goes anywhere.
            if !self.uncoverOldScreen(), tap { self.showKeyboard() }
        }
        early.view = view
        composeWaits()
        insertSubview(view, belowSubview: statusLabel)
        layoutPicture()
        // It fades as the live screen comes, and that would show once the picture is gone.
        loader?.isHidden = true
        LinkMarks.mark("picture", stream.blockID)  // PERF
        letGoOfKeys()
        // The keys typed so far were typed at another screen, and none is typed at this one.
        stream.screenCovered()
        fenceStatusWork?.cancel()
        fenceStatusWork = nil
        if transientStatus == Self.reconnectingText { hideStatus() }
        if !statusLabel.isHidden { layoutStatus() }
        let chip = DispatchWorkItem { [weak self] in self?.sayLoadingHistory() }
        early.chip = chip
        DispatchQueue.main.asyncAfter(deadline: .now() + early.chipDelay, execute: chip)
        windowPanes?.screenNews()
    }

    /// The one end of a picture, on show or on its way. No other one is made for its snapshot.
    /// `live`: the pane is live again, and its image stays until that screen is drawn.
    func dropPicture(live: Bool = false) {
        snapshotArrived()
        removeLeaving()
        guard let view = early.view else { return }
        early.view = nil
        composeWaits()
        early.chip = nil
        if live, hasScreen {
            leave(view)
        } else {
            view.removeFromSuperview()
            loader?.isHidden = false
        }
        letGoOfKeys()
        if statusChipText == Self.loadingHistory { hideStatus() }
        if !statusLabel.isHidden { layoutStatus() }
        if stream.isFenced, hasScreen { scheduleFenceStatus() }
    }

    /// `view` covers the pane until a frame of the live screen is on the glass, and takes no touch
    /// meanwhile. The renderer says when a frame is handed to the GPU, not when it shows. It begins at most
    /// one in a refresh of the screen, so by the second the first has been shown.
    private func leave(_ view: EarlyPictureView) {
        view.isUserInteractionEnabled = false
        early.leaving = view
        let gone = whileLeaving(view) { $0.removeLeaving() }
        let second = whileLeaving(view) { $0.early.afterFrame($0.term, gone) }
        let first = whileLeaving(view) { $0.early.afterFrame($0.term, second) }
        // In the next turn: the engine's hold ends in this one, and a frame before that shows the old screen.
        DispatchQueue.main.async { first() }
        early.later(EarlyPicture.longestSwap, DispatchWorkItem { gone() })
    }

    /// Runs `body` if `view` is still the image on its way out. It keeps neither.
    private func whileLeaving(_ view: EarlyPictureView, _ body: @escaping @MainActor (TerminalHost) -> Void) -> @MainActor () -> Void {
        { [weak self, weak view] in if let self, let view, self.early.leaving === view { body(self) } }
    }

    private func removeLeaving() {
        guard let view = early.leaving else { return }
        view.removeFromSuperview()
        early.leaving = nil
        windowPanes?.screenNews()
    }

    /// What the person was in the middle of as the picture came or goes was meant for another screen than
    /// the one that follows: a key held down, on a keyboard or the key bar, a modifier for the next key, a
    /// composition, dictation, a drag of the space bar. Compose's field goes on.
    private func letGoOfKeys() {
        stopKeyRepeats()
        term.letGoOfTyping()
        keyBar.letGo()
    }

    /// VoiceOver was turned on or off.
    @objc func voiceOverChanged() {
        if voiceOver() { dropPicture() }
    }

    private static let loadingHistory = "Loading history…"

    /// The picture is not the live pane, and after a while the user should know why. Not over
    /// another chip: each of those says more.
    private func sayLoadingHistory() {
        early.chip = nil
        guard early.view != nil, stream.isLive, statusLabel.isHidden else { return }
        applyStatus(Self.loadingHistory)
    }

    /// Page Up and Page Down with nothing bound to them scroll the pane, so they need its screen.
    func unboundKeyDown(usage: UIKeyboardHIDUsage, flags: UIKeyModifierFlags) {
        guard usage == .keyboardPageUp || usage == .keyboardPageDown,
              flags.isDisjoint(with: [.command, .control, .alternate, .shift]) else { return }
        _ = uncoverOldScreen()
    }

    /// The actions that read or scroll the screen, rather than type or run something.
    func readsScreen(_ action: AppAction) -> Bool {
        switch action {
        case .copy, .selectAll, .pageUp, .pageDown, .promptPrevious, .promptNext: true
        default: false
        }
    }

    /// Something the user asked for reads the screen under the picture: the one that was there is shown
    /// again. False on a pane that had none: the picture stays, and there is nothing to read.
    func uncoverOldScreen() -> Bool {
        guard let view = early.view else { return true }
        guard view.coversScreen else { return false }
        dropPicture()
        return true
    }

    func layoutPicture() {
        guard let view = early.view ?? early.leaving else { return }
        // Another width is another picture.
        guard view.paneWidth == bounds.width else { return dropPicture() }
        view.place(in: bounds, covered: sheetCover)
    }
}
