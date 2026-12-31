import RexKit
import UIKit

/// The early picture: on a slow connection a pane shows its newest screen, as one still image, while
/// the long history behind it still arrives (docs/terminal.md, Start).
///
/// A snapshot's first part, through READY, holds the screen. From there on the pane looks every
/// `delay` how much of the rest has come. Once it is little, the link is slow: the first part is drawn
/// off the main thread (`SnapshotPicture`) and laid over the pane. It is only a picture: the terminal
/// under it, its restore and its scrollback are as without one, and nothing typed while it shows is
/// kept or sent (`TerminalStream.screenCovered`). It goes in the turn the stream's fence comes down:
/// the live screen is drawn under it by then, since the engine's catch-up hold ends as the picture
/// comes and the fence waits for a quiet stream.
///
/// On a good link all of it is one timer, cancelled at the snapshot's end.
@MainActor
final class EarlyPicture {
    /// How long after READY the pane looks at what has come since, and how long after that look again.
    static let delay: TimeInterval = 0.25
    /// More than this since READY or the last look: the link is fast, and the rest will be here soon.
    /// Counted as unpacked, so 1 MB/s. 3G brings half of that.
    static let fastBytes = 256 << 10
    /// A look that comes this much too late says nothing about the link: the main thread was busy, and
    /// what has come may still wait for it.
    static let late: TimeInterval = 0.1
    /// The longest READY part that is copied and decoded for a picture (133 KB is the most seen).
    static let limit = 1 << 20

    /// The snapshot arriving now is past READY: its bytes up to there, and which one it is
    /// (`TerminalStream.snapshotSerial`). There is one try for each.
    var ready: (count: Int, serial: Int)?
    var work: DispatchWorkItem?
    var job: SnapshotPicture.Job?
    /// The picture on show.
    fileprivate(set) var view: EarlyPictureView?
    /// The pane's touches, as long as UIKit keeps them. One that is down belongs to the screen it
    /// began on: a picture laid over it would let it open or select what is no longer seen.
    let touches = NSHashTable<UITouch>.weakObjects()
    var touchIsDown: Bool { touches.allObjects.contains { $0.phase != .ended && $0.phase != .cancelled } }
    /// "Loading history…", waiting to show.
    var chip: DispatchWorkItem?

    // Tests shorten these and put a maker of their own here.
    var delay = EarlyPicture.delay
    var chipDelay: TimeInterval = 2.5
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

/// The picture over its pane: opaque over all of it, so neither the loader nor an old screen shows or
/// is touched beside a small one.
final class EarlyPictureView: UIView {
    /// The pane's width the picture was made for.
    let paneWidth: CGFloat
    /// A touch on it ended: a tap (true) or a drag.
    var onTouch: ((Bool) -> Void)?
    /// Where the finger came down; nil once it moved too far for a tap.
    private var down: CGPoint?
    private let picture: SnapshotPicture.Picture
    let imageView: UIImageView

    init(_ picture: SnapshotPicture.Picture, paneWidth: CGFloat, background: UIColor) {
        self.picture = picture
        self.paneWidth = paneWidth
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
    /// The snapshot arriving now is past its READY record.
    func snapshotReady() {
        early.ready = (snapshot.count, stream.snapshotSerial)
        lookLater()
    }

    /// Makes the picture `early.delay` from now, or looks again after as long if the link is fast.
    private func lookLater() {
        let count = snapshot.count, due = CACurrentMediaTime() + early.delay
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let late = CACurrentMediaTime() - due > EarlyPicture.late
            if late || self.snapshot.count - count > EarlyPicture.fastBytes { self.lookLater() } else { self.makePicture() }
        }
        early.work = work
        DispatchQueue.main.asyncAfter(deadline: .now() + early.delay, execute: work)
    }

    /// The snapshot is here whole: no picture is made any more. One on show stays until the live
    /// screen is there.
    func snapshotArrived() {
        early.work?.cancel()
        early.work = nil
        early.ready = nil
        early.job?.cancel()
        early.job = nil
    }

    /// A picture lies over the pane, laid out. Every end of one makes this false in the same turn.
    var showsPicture: Bool { early.view != nil }

    /// Asked before the picture is made, and again before it shows. The tab's saved text forbids none: it
    /// goes for the picture (`SavedTabs`).
    private var mayCover: Bool {
        guard let ready = early.ready, early.view == nil, ready.count <= EarlyPicture.limit, ready.serial == stream.snapshotSerial,
              stream.isLive, stream.isFenced else { return false }
        guard window != nil, bounds.width > 20, bounds.height > 20, !isParked, !isWarm, !covered, !appLocked, !isAway,
              UIApplication.shared.applicationState != .background else { return false }
        // VoiceOver can't read a picture, and nobody's reading is covered.
        return !voiceOver() && !isScrolledBack && !(term.builtScroller?.userMoving ?? false) && !selecting && !term.hasActiveSelection && !findOpen
            && !early.touchIsDown
    }

    private func makePicture() {
        early.work = nil
        guard mayCover, let ready = early.ready else { return }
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
            guard let picture, self.mayCover, self.bounds.width == width else { return }
            self.show(picture)
        }
    }

    private func show(_ picture: SnapshotPicture.Picture) {
        let view = EarlyPictureView(picture, paneWidth: bounds.width, background: theme.uiBG)
        view.onTouch = { [weak self] tap in
            guard let self else { return }
            let active = self.isActive
            self.onFocus?()
            // With no screen to uncover the picture stays, and a tap on the active pane brings the
            // keyboard and its key bar as on a live one: Compose is there. No key goes anywhere.
            if !self.uncoverOldScreen(), tap, active { self.showKeyboard() }
        }
        early.view = view
        composeWaits()
        insertSubview(view, belowSubview: statusLabel)
        layoutPicture()
        letGoOfKeys()
        // The keys typed so far were typed at another screen, and none is typed at this one.
        stream.screenCovered()
        // The live screen is drawn from here on, unseen, so that it is there when the picture goes: no
        // frame is kept, for the catch-up or for an app that was away.
        if away.caughtUp(inBackground: false) { endAway() }
        term.setCatchingUp(true, hold: false)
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
    func dropPicture() {
        snapshotArrived()
        guard let view = early.view else { return }
        early.view = nil
        composeWaits()
        early.chip?.cancel()
        early.chip = nil
        view.removeFromSuperview()
        letGoOfKeys()
        if statusChipText == Self.loadingHistory { hideStatus() }
        if !statusLabel.isHidden { layoutStatus() }
        if stream.isFenced, hasScreen { scheduleFenceStatus() }
    }

    /// A key held down across the picture's coming or going, on a keyboard or the key bar, would go
    /// on into another screen than the one it was pressed at.
    private func letGoOfKeys() {
        stopKeyRepeats()
        term.forgetKeysDown()
        keyBar.letGo()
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

    /// Something the user asked for reads the screen under the picture: an old one is shown again.
    /// False on a pane that has none yet: the picture stays, and there is nothing to read.
    func uncoverOldScreen() -> Bool {
        guard early.view != nil else { return true }
        guard hasScreen else { return false }
        dropPicture()
        return true
    }

    func layoutPicture() {
        guard let view = early.view else { return }
        // Another width is another picture.
        guard view.paneWidth == bounds.width else { return dropPicture() }
        view.place(in: bounds, covered: sheetCover)
    }
}
