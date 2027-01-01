import Foundation
import GhosttyVt
import QuartzCore

/// Pure scroll arithmetic, in device pixels and rows.
enum GhosttyScrollMath {
    /// Where a pixel position in the scrollable area puts the viewport.
    struct Resolved: Equatable {
        /// First visible row (`GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW` space).
        var row: Int
        /// How far that row is scrolled off the top, `0 ..< cellHeight`.
        var fraction: Int
        /// Overscroll (rubber band): negative past the top, positive past the bottom.
        var bounce: Int
        /// At or past the last position: the viewport follows the active area.
        var bottom: Bool
    }

    /// `px` is the distance from the top of the oldest row to the top of the view.
    static func resolve(px: Int, maxRow: Int, cellHeight: Int) -> Resolved {
        let cell = max(1, cellHeight), last = max(0, maxRow)
        if px <= 0 { return Resolved(row: 0, fraction: 0, bounce: px, bottom: last == 0) }
        let end = last * cell
        if px >= end { return Resolved(row: last, fraction: 0, bounce: px - end, bottom: true) }
        return Resolved(row: px / cell, fraction: px % cell, bounce: 0, bottom: false)
    }

    /// The row the viewport can scroll down to: the top of the active area.
    static func maxRow(total: Int, len: Int) -> Int { max(0, total - len) }

    /// Content height for a scroll view `viewHeight` pixels tall, so that its largest offset is
    /// exactly the last row position.
    static func contentHeight(total: Int, len: Int, cellHeight: Int, viewHeight: Int) -> Int {
        maxRow(total: total, len: len) * max(1, cellHeight) + max(0, viewHeight)
    }

    /// The viewport's position in pixels.
    static func position(offset: Int, fraction: Int, cellHeight: Int) -> Int {
        offset * max(1, cellHeight) + fraction
    }

    /// How far the grid is drawn shifted up while the bottom `cover` pixels of the view are
    /// covered (the keyboard) and the viewport follows the active area: far enough that the last
    /// row with content sits above the cover, and no further. `contentRows` counts the screen's
    /// rows from the top through the last one with content or the cursor.
    static func pin(cover: Int, rows: Int, contentRows: Int, cellHeight: Int) -> Int {
        let blank = max(0, rows - contentRows)
        return min(max(cover - blank * max(1, cellHeight), 0), max(cover, 0))
    }

    /// The pin when the cursor rests on `cursorRow` (`GhosttyScrollState`, "The cursor"): the
    /// shift above that keeps the last row with content above the cover, unless the cursor's row
    /// would then be off the top or in the top third of the rows that show. Then the cursor's row
    /// wins: it shows a third of the way down, so the lines typed above it in a wrapped prompt
    /// show too, and the rows below it stay covered until the user scrolls. Nil: no cursor counts
    /// (none at rest, a hidden one, the alternate screen), and the pin is the content's.
    static func pin(cover: Int, rows: Int, contentRows: Int, cursorRow: Int?, cellHeight: Int) -> Int {
        let end = pin(cover: cover, rows: rows, contentRows: contentRows, cellHeight: cellHeight)
        guard let cursorRow, cover > 0 else { return end }
        let cell = max(1, cellHeight)
        // Whole rows above the cover. With none, nothing can show the cursor's row.
        let showing = rows - (cover + cell - 1) / cell
        guard showing > 0 else { return end }
        let above = (showing - 1) / 3
        return min(end, max(0, (cursorRow - above) * cell))
    }

    /// Whether a shift at the bottom sticks to the pin, so that it follows the screen. At the pin
    /// (within a pixel), or past it while the pin is the content's end (`end`, the content's pin):
    /// only blank rows show there. Past a pin the cursor set, the covered rows below the cursor
    /// show: the user is reading them, and the view holds.
    static func follows(shift: Int, pin: Int, end: Int) -> Bool {
        shift >= pin - 1 && (shift <= pin + 1 || end <= pin + 1)
    }

    /// Where to put the viewport so a find match shows (`GhosttyScrollState.Request.reveal`), or
    /// nil when it already does. `top` and `bottom` are the match's first and last screen rows;
    /// `viewTop` the first row the viewport shows (`maxRow` while it follows the active area),
    /// `len` its rows. The bottom `cover + findInset` pixels are hidden less the shift `bounce`
    /// the grid is drawn with; the top `bounce` pixels are off screen. A match that doesn't show
    /// gets its first row a third of the way down, or the bottom position (`maxRow`) when that is
    /// as far as the viewport goes.
    static func reveal(top: Int, bottom: Int, viewTop: Int, len: Int, cellHeight: Int, cover: Int, findInset: Int,
                       bounce: Int, maxRow: Int) -> Int? {
        let cell = max(1, cellHeight)
        let hidden = max(0, cover + findInset)
        // Row k of the viewport is drawn from `k * cell - bounce`; it shows if it is whole
        // between the top edge and the hidden band.
        let first = bounce > 0 ? (bounce + cell - 1) / cell : 0
        let lastEdge = len * cell + bounce - hidden
        let last = lastEdge / cell - 1
        let visible = max(1, last - first + 1)
        if top >= viewTop + first, bottom <= viewTop + last { return nil }
        return min(max(0, top - visible / 3), max(0, maxRow))
    }
}

/// The scroll position of one terminal, shared by the main thread (which owns the gesture) and
/// the render thread (which owns the terminal's viewport).
///
/// The main thread never takes the terminal lock to scroll. It leaves a request here and wakes
/// the renderer. `prepareFrame` applies it in the same critical section as the render state
/// update, so the row the viewport is on and the sub-row pixel offset always change together.
///
/// Two coordinate systems meet here. The render thread knows the truth: the viewport's pixel
/// position in the terminal's row space. The main thread has a scroll view offset, which goes
/// stale whenever the terminal moves by itself (output while following the bottom, rows pruned
/// from the top while scrolled up, a resize, a snapshot restore, someone else calling
/// `ghostty_terminal_scroll_viewport`). `rebase` is the running sum of those moves: truth =
/// main's offset + rebase. Each position request says which rebase it was computed with, so it
/// is read correctly even if the terminal moved after it was sent.
///
/// The cover. The view may be taller than what shows of it: the keyboard covers its bottom
/// `cover` pixels and the grid keeps its rows. The scroll view then has that much more room to
/// scroll past the last row position, and a position in that room draws the grid shifted up by
/// the difference (`bounce`, the same shift a rubber band at the bottom uses). While the
/// viewport follows the active area and the user has not scrolled the covered rows back into
/// view, the render thread holds that shift at the pin (`GhosttyScrollMath.pin`), so the row the
/// program writes on stays above the keyboard as the screen fills: the view sticks to the
/// bottom (`following`). A user scroll that leaves the pin leaves it, and output never brings it
/// back: new rows take the shift down by as much, so what the user reads holds still, and once
/// the covered rows are used up the viewport goes on into the scrollback (`holdReadingPlace`).
/// It sticks again at the pin (a scroll back there, or a release within a row of it, which the
/// scroll view takes to the pin), on input or the jump to the bottom (`.bottom`), when the
/// keyboard shows over a view at the bottom, and when the rows that were read are gone: a new
/// terminal, a reset, a cleared history, another screen (`startAnew`). Those moves count in
/// `rebase` like any other move the terminal makes by itself.
///
/// The cursor. A program can draw below the row it is typed on: an agent's prompt box sits above
/// its status lines and a list of running subagents. When those rows don't fit above the cover,
/// the pin keeps the cursor's row in view instead, a third of the way down, and the rows below it
/// stay covered until the user scrolls to them (`GhosttyScrollMath.pin(cover:rows:contentRows:cursorRow:cellHeight:)`).
/// Only a cursor at rest counts: one that is shown and on the same row in two frames in a row
/// (`noteCursor`), so the places a redraw passes through on its way, hidden or not, never move
/// the view. A row the cursor moved to asks for one more frame, which confirms it. A hidden
/// cursor keeps the row it rested on for `hiddenCursorHold`, the moment a redraw hides it, and so
/// does a shown one that keeps moving; after that the content's pin applies, as it does on the
/// alternate screen. The row counts only if rows with content were below it when the cursor last
/// showed there: a shell's prompt rests on its last row, and while output streams its cursor
/// rests nowhere, so for a shell the pin is the content's, as before.
///
/// `@unchecked Sendable`: `lock` guards the block marked so. The render-side block is only
/// touched inside `GhosttyCore.lockFrame` (terminal and render state locks held), which only one
/// thread runs at a time.
final class GhosttyScrollState: @unchecked Sendable {
    enum Request: Equatable {
        /// A scroll view offset in pixels, and the rebase the sender had applied.
        case position(px: Int, rebaseSeen: Int)
        /// As `position`, where the scroll ended: no finger and no momentum holds the shift any more,
        /// so a view that follows goes to its pin. `following`: it follows from here whatever the
        /// shift is (a rubber band that was cut short).
        case rest(px: Int, rebaseSeen: Int, following: Bool)
        /// Rows, negative up.
        case lines(Int)
        /// Viewport heights, negative up.
        case pages(Int)
        /// Shell prompts (OSC 133), negative back.
        case prompts(Int)
        /// Bring these screen rows (a find match) into view, if they aren't
        /// (`GhosttyScrollMath.reveal`).
        case reveal(top: Int, bottom: Int)
        case top
        case bottom
    }

    /// What the last frame left on screen.
    struct Snapshot: Equatable, Sendable {
        var total = 0
        var offset = 0
        var len = 0
        /// The viewport follows the active area.
        var active = true
        var fraction = 0
        var bounce = 0
        var cellHeight = 1
        /// True position in pixels: `offset * cellHeight + fraction`.
        var position = 0
        var rebase = 0
        /// The newest request this frame had applied.
        var appliedSequence = 0
        /// The program gets one-finger drags (mouse tracking or alternate screen).
        var programScroll = false
        /// The program is on the alternate screen.
        var alternateScreen = false
        /// At the bottom, the grid's shift stays at the pin as the screen fills (see "The cover").
        var following = true
        /// The shift that keeps the last row with content above the cover, as of the last frame at
        /// the bottom.
        var pin = 0
        /// The pixels covered at the view's bottom (keyboard and find bar) that `bounce` was
        /// decided against. A frame that takes a new cover decides its shift in `finishFrame`; until
        /// then its snapshot still names the cover before, so the main thread never reads the old
        /// shift against the new cover (`GhosttyScroller.refresh`).
        var covered = 0

        var maxRow: Int { GhosttyScrollMath.maxRow(total: total, len: len) }
    }

    /// Main-thread updates are at most this frequent. Output that only grows the content can
    /// arrive 120 times a second; nothing visible needs the scroll view resized that often.
    static let publishInterval: CFTimeInterval = 1.0 / 30

    /// How long a hidden cursor keeps the row it rested on for the pin. A redraw hides the cursor
    /// for the moment it draws and shows it again at the end of its frame; a program that hides it
    /// for good stops counting after this.
    static let hiddenCursorHold: CFTimeInterval = 0.5

    // MARK: Guarded by `lock`

    private let lock = GhosttyLock()
    private var pending: Request?
    private var sequence = 0
    private var coverWanted = 0
    /// The cover the render side has taken over.
    private var coverTaken = 0
    /// Pixels the find bar covers at the view's bottom, apart from the keyboard's cover.
    private var findInsetWanted = 0
    private var findInsetTaken = 0
    /// The grid was resized or reset since the last frame.
    private var gridChangedWanted = false
    /// The terminal is another one, or was reset, since the last frame.
    private var startsAnewWanted = false
    private var latest = Snapshot()
    private var sent = Snapshot()
    private var publishScheduled = false
    private var lastPublish: CFTimeInterval = 0
    private var publishHandler: (@MainActor @Sendable (Snapshot) -> Void)?

    // MARK: Render side (inside `lockFrame` only)

    private var position = 0
    private var fraction = 0
    private var bounce = 0
    private var rebase = 0
    private var cellHeight = 0
    private var appliedSequence = 0
    private var overscanGeneration = -1
    /// Pixels of the view's bottom that the keyboard covers, as of this frame.
    private var cover = 0
    /// Pixels the find bar covers below that, as of this frame. The pin and the clamps count
    /// both (`covered`); what decides "reading" (the `.lines` path) counts the keyboard only.
    private var findInset = 0
    private var covered: Int { cover + findInset }
    /// The cover changed and `finishFrame` has not seen it yet.
    private var coverChanged = false
    /// The shift the view sticks to at the bottom (last frame's): the content's pin, or less to
    /// keep the cursor's row in view.
    private var pin = 0
    /// The shift that keeps the last row with content above the cover (last frame's). Past it only
    /// blank rows show.
    private var end = 0
    /// The cursor's row as last seen shown, and the row it rests on (seen there twice in a row),
    /// in screen rows; -1 for none (`noteCursor`).
    private var cursorSeen = -1
    private var cursorRest = -1
    private var cursorSeenAt: CFTimeInterval = 0
    /// When the cursor was last seen shown on the row it rests on.
    private var cursorRestAt: CFTimeInterval = 0
    /// The next frame is a new terminal's first: its cursor rests where its program left it, or that
    /// frame would not know of a prompt above other rows.
    private var cursorIsNew = false
    /// The row of this frame's cursor if it is shown, else -1.
    private var cursorShown = -1
    /// Rows with content were below the cursor the last time it showed on the row it rests on.
    /// Only then does that row count: a shell's prompt rests on its last row, and once output
    /// streams its cursor rests nowhere, so the row its prompt rested on never holds the view.
    private var restAboveContent = false
    /// The cursor moved to a row this frame and the next frame decides whether it rests there.
    /// The renderer asks for that frame.
    private(set) var wantsAnotherFrame = false
    /// The cover the shift was last decided against (`Snapshot.covered`).
    private var shiftCover = 0
    private var following = true
    private var frameActive = true
    private var frameRows = 0
    /// Last frame's screen was the alternate one.
    private var frameAlternate = false
    /// The scrollback's newest row while the user reads the covered rows below it. The engine drops
    /// a reference when its row is erased, so a history that was cleared and filled up again within
    /// one frame is known for a new one (`watchHistory`).
    private var historyEnd: GhosttyTrackedGridRef?
    /// This frame's request was a position from the scroll view: its shift is the user's.
    private var positioned = false
    /// This frame's request set the shift at the bottom (a position there, or lines through the
    /// covered rows). Whether the shift follows the screen again is decided against this
    /// frame's pin, in `finishFrame`: the last frame's is stale when the cover changed in this
    /// one, and a shift read against it stopped following for good.
    private var shiftedAtBottom = false
    private var frameSnapshot = Snapshot()
    /// Pixels the grid is drawn shifted up this frame: sub-row offset plus rubber band.
    private(set) var renderFraction = 0
    private(set) var renderBounce = 0
    /// True if this frame's request moved the viewport to another row.
    private(set) var movedViewport = false
    /// True if this frame applied a `.reveal`.
    private(set) var appliedReveal = false
    /// Scroll calls made so far (tests and tuning).
    private(set) var viewportCalls = 0

    deinit { ghostty_tracked_grid_ref_free(historyEnd) }

    // MARK: Any thread

    /// Leaves a request for the next frame and returns its sequence number. Position requests
    /// replace each other; line and page requests add up. Doesn't ask for a frame: use
    /// `GhosttyCore.scrollViewport`.
    @discardableResult
    func request(_ r: Request) -> Int {
        lock.lock()
        switch (pending, r) {
        case (.lines(let a), .lines(let b)): pending = .lines(a + b)
        case (.pages(let a), .pages(let b)): pending = .pages(a + b)
        case (.prompts(let a), .prompts(let b)): pending = .prompts(a + b)
        // UIKit says too that the band it was made to end has ended.
        case (.rest(_, _, true), .rest(let px, let seen, _)): pending = .rest(px: px, rebaseSeen: seen, following: true)
        default: pending = r
        }
        sequence &+= 1
        let s = sequence
        lock.unlock()
        return s
    }

    /// The next frame has something of the scroll's to do: a request to move the view, or a
    /// cover or an inset to take.
    var hasPending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pending != nil || coverWanted != coverTaken || findInsetWanted != findInsetTaken
    }

    /// Someone asked to move the view (a drag, a jump, find's reveal). A cover or an inset to
    /// take is not that: nothing scrolls, the pane's layout changed.
    var hasRequest: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pending != nil
    }

    /// How many pixels of the view's bottom are covered, from the next frame on. Doesn't ask for
    /// a frame.
    func setCover(px: Int) {
        lock.lock()
        coverWanted = max(0, px)
        lock.unlock()
    }

    /// The grid was resized or reset: rows that move in the next frame were not written below
    /// the view, and `holdReadingPlace` leaves them alone. Any thread; doesn't ask for a frame.
    func gridChanged() {
        lock.lock()
        gridChangedWanted = true
        lock.unlock()
    }

    /// The terminal was replaced or reset: nothing of what the last one showed, and of where the
    /// user was in it, holds for the next frame (`startAnew`). Any thread; doesn't ask for a frame.
    func startsAnew() {
        lock.lock()
        gridChangedWanted = true
        startsAnewWanted = true
        lock.unlock()
    }

    /// How many pixels at the view's bottom the find bar covers, from the next frame on. Kept
    /// apart from the keyboard's cover. Doesn't ask for a frame.
    func setFindInset(px: Int) {
        lock.lock()
        findInsetWanted = max(0, px)
        lock.unlock()
    }

    /// The frame builder counts the screen's rows with content only while it matters.
    var needsContentRows: Bool { covered > 0 || coverChanged }

    /// The last frame's scroll state.
    var snapshot: Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    /// `handler` runs on the main thread, coalesced, when the scrollable area or the rebase changed.
    func setPublishHandler(_ handler: (@MainActor @Sendable (Snapshot) -> Void)?) {
        lock.lock()
        publishHandler = handler
        // Whoever listens now has seen nothing yet.
        sent = Snapshot()
        sent.total = -1
        lock.unlock()
    }

    // MARK: Render side

    /// Applies the pending request and requests overscan. Runs under the terminal lock and the
    /// render state lock, right before `ghostty_render_state_begin_update`, so the scroll
    /// position read here describes the same moment as the rows.
    func prepareFrame(terminal t: GhosttyTerminal, renderState: GhosttyRenderState, cellHeightPx: Int, generation: Int) {
        if generation != overscanGeneration {
            // Upstream's smooth-scroll recipe: one row below the viewport is enough to draw the
            // row that shows partly at the bottom edge while the grid is shifted up.
            var overscan = GhosttyRenderStateOverscan(above: 0, below: 1)
            ghostty_render_state_set(renderState, GHOSTTY_RENDER_STATE_OPT_OVERSCAN, &overscan)
            overscanGeneration = generation
        }
        let cell = max(1, cellHeightPx)
        let cellChanged = cell != cellHeight
        if cellChanged {
            cellHeight = cell
            fraction = 0
        }
        var (bar, active) = Self.read(t)
        if active { fraction = 0 }
        // Where the terminal is now. If that isn't where we left it, it moved by itself.
        var truth = GhosttyScrollMath.position(offset: active ? bar.maxRow : min(bar.offset, bar.maxRow),
                                               fraction: fraction, cellHeight: cell)
        let grown = truth - position
        let hadHistory = position > 0
        rebase += grown
        position = truth
        var tracking = false
        ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &tracking)
        var screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY
        ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen)
        let alternate = screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE

        lock.lock()
        let request = pending
        pending = nil
        let seq = sequence
        let wanted = coverWanted
        coverTaken = wanted
        let insetWanted = findInsetWanted
        findInsetTaken = insetWanted
        let gridChanged = gridChangedWanted
        gridChangedWanted = false
        let isNew = startsAnewWanted
        startsAnewWanted = false
        lock.unlock()
        if wanted != cover || insetWanted != findInset {
            // The keyboard shows over a view at the bottom: the prompt comes above it, whatever
            // the user left before it hid. With nothing covered there is no pin to be short of.
            if cover == 0, wanted > 0 { following = true }
            cover = wanted
            findInset = insetWanted
            coverChanged = true
            if covered == 0 {
                pin = 0
                end = 0
                following = true
            }
        }

        // The rows that were read are gone also where the program cleared its history, or changed the
        // screen. A resize moves rows; they are still there.
        let erased = historyEnd.map { !ghostty_tracked_grid_ref_has_value($0) } ?? false
        let cleared = !gridChanged && !cellChanged && active && (!frameActive || hadHistory && bar.maxRow == 0 || erased)
        if isNew || cleared {
            cursorSeen = -1
            cursorRest = -1
            restAboveContent = false
            cursorIsNew = true
        }
        if isNew || cleared || alternate != frameAlternate { startAnew() }

        movedViewport = false
        appliedReveal = false
        positioned = false
        shiftedAtBottom = false
        // New rows under a view the user scrolled off the pin: it holds still (`holdReadingPlace`).
        // Not for rows a resize, a reset, a new cell size or a change of screen moved.
        if grown > 0, active, !following, covered > 0, !gridChanged, !cellChanged, !alternate, !frameAlternate,
           bar.len == frameRows {
            if holdReadingPlace(t, grown: grown, maxRow: bar.maxRow, cell: cell) {
                (bar, active) = Self.read(t)
                movedViewport = true
            }
        }
        if let request {
            let before = (bar.offset, active)
            // What the scroll view's offset stands for: the row position plus the shift.
            let shown = position + bounce
            var keepsShift = false
            var fromScrollView = false
            switch request {
            case .position(let px, let rebaseSeen), .rest(let px, let rebaseSeen, _):
                let r = GhosttyScrollMath.resolve(px: px + rebase - rebaseSeen, maxRow: bar.maxRow, cellHeight: cell)
                if r.bottom {
                    if !active { scroll(t, GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM) }
                } else if active || r.row != bar.offset {
                    scroll(t, GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW) { $0.row = r.row }
                }
                fraction = r.fraction
                bounce = r.bounce
                fromScrollView = true
                var follows = false
                if case .rest(_, _, let following) = request { follows = following } else { positioned = true }
                // At the pin or past it the shift follows the screen again; short of it, the
                // user is looking at the covered rows, and it holds where they left it under
                // output (`holdReadingPlace`) until they come back to it, type or jump
                // (`finishFrame` decides again with this frame's pin).
                following = r.bottom && (follows || GhosttyScrollMath.follows(shift: bounce, pin: pin, end: end))
                shiftedAtBottom = r.bottom
            case .lines(let n):
                if active, cover > 0, n > 0 || bounce > 0 {
                    // At the bottom, lines go through the covered rows first, and stop at the pin
                    // on the way past it.
                    let next = min(max(bounce + n * cell, 0), cover)
                    bounce = bounce < pin && next > pin || bounce > pin && next < pin ? pin : next
                    following = GhosttyScrollMath.follows(shift: bounce, pin: pin, end: end)
                    shiftedAtBottom = true
                    keepsShift = true
                } else if n != 0 {
                    scroll(t, GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA) { $0.delta = n }
                }
            case .pages(let n):
                if n != 0 { scroll(t, GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA) { $0.delta = n * max(1, bar.len) } }
            case .prompts(let n):
                if n != 0 { scroll(t, GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA_PROMPT) { $0.delta_prompt = n } }
            case .top:
                scroll(t, GHOSTTY_TERMINAL_SCROLL_VIEWPORT_TOP)
            case .bottom:
                scroll(t, GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM)
            case .reveal(let top, let bottom):
                appliedReveal = true
                let viewTop = active ? bar.maxRow : min(bar.offset, bar.maxRow)
                if let row = GhosttyScrollMath.reveal(top: top, bottom: bottom, viewTop: viewTop, len: bar.len, cellHeight: cell,
                                                      cover: cover, findInset: findInset, bounce: bounce, maxRow: bar.maxRow) {
                    if row >= bar.maxRow {
                        if !active { scroll(t, GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM) }
                    } else {
                        scroll(t, GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW) { $0.row = row }
                    }
                } else {
                    // Already in view: nothing moves, the shift stays.
                    keepsShift = true
                }
            }
            (bar, active) = Self.read(t)
            movedViewport = movedViewport || before != (bar.offset, active)
            if active { fraction = 0 }
            truth = GhosttyScrollMath.position(offset: active ? bar.maxRow : min(bar.offset, bar.maxRow),
                                               fraction: fraction, cellHeight: cell)
            if fromScrollView {
                // The sender's offset already says this; nothing to rebase.
            } else {
                // A jump the scroll view knows nothing about: whole rows, no rubber band. One
                // that ends at the bottom follows the screen (`finishFrame` sets the shift).
                fraction = active ? 0 : fraction
                if !keepsShift {
                    bounce = 0
                    if active { following = true }
                }
                rebase += truth + bounce - shown
            }
            position = truth
            appliedSequence = seq
        }
        watchHistory(t, newestRow: active && !following && !alternate ? bar.maxRow - 1 : -1)
        renderFraction = fraction
        renderBounce = bounce
        frameActive = active
        frameRows = bar.len
        frameAlternate = alternate

        var snap = Snapshot()
        snap.total = bar.total
        snap.offset = active ? bar.maxRow : bar.offset
        snap.len = bar.len
        snap.active = active
        snap.fraction = fraction
        snap.bounce = bounce
        snap.cellHeight = cell
        snap.position = position
        snap.rebase = rebase
        snap.appliedSequence = appliedSequence
        snap.programScroll = GhosttyScrollRouting.captures(mouseTracking: tracking, alternateScreen: alternate)
        snap.alternateScreen = alternate
        snap.following = following
        snap.pin = pin
        snap.covered = shiftCover
        frameSnapshot = snap
        publish(snap)
    }

    /// The rows the user was reading are gone: the view follows the screen from here, with no shift of
    /// theirs. `finishFrame` sets the pin, as for a new cover. A rubber band past the cover is left to
    /// the scroll view.
    private func startAnew() {
        following = true
        guard bounce <= shiftCover else { return }
        rebase -= bounce
        bounce = 0
        pin = 0
        end = 0
        coverChanged = true
    }

    /// Keeps a reference to `newestRow` of the scrollback for `historyEnd`, or none below 0. The row
    /// is looked up once, when the user leaves the pin.
    private func watchHistory(_ t: GhosttyTerminal, newestRow: Int) {
        if newestRow >= 0, let historyEnd, ghostty_tracked_grid_ref_has_value(historyEnd) { return }
        ghostty_tracked_grid_ref_free(historyEnd)
        historyEnd = nil
        guard newestRow >= 0 else { return }
        var point = GhosttyPoint()
        point.tag = GHOSTTY_POINT_TAG_SCREEN
        point.value.coordinate.y = UInt32(newestRow)
        ghostty_terminal_grid_ref_track(t, point, &historyEnd)
    }

    /// The second half of a frame, once its rows are known: holds the shift at the pin while the
    /// viewport follows the screen, and keeps it inside a cover that became smaller. Runs where
    /// `prepareFrame` does (render side), before the frame builder reads `renderBounce`.
    /// `contentRows`: the screen's rows from the top through the last one with content or the
    /// cursor.
    func finishFrame(contentRows: Int) {
        guard covered > 0 || coverChanged else { return }
        let newCover = coverChanged
        coverChanged = false
        // From here the shift is decided against this frame's cover. A view in the scrollback
        // keeps its shift; the main thread puts a rubber band outside the new cover right.
        shiftCover = covered
        let coverNews = frameSnapshot.covered != covered
        if coverNews {
            frameSnapshot.covered = covered
            if !frameActive { publish(frameSnapshot) }
        }
        guard frameActive else { return }
        end = GhosttyScrollMath.pin(cover: covered, rows: frameRows, contentRows: contentRows, cellHeight: cellHeight)
        if cursorRest >= 0, cursorShown == cursorRest { restAboveContent = cursorRest < contentRows - 1 }
        let rest = frameAlternate || cursorRest < 0 || !restAboveContent ? nil : cursorRest
        pin = GhosttyScrollMath.pin(cover: covered, rows: frameRows, contentRows: contentRows, cursorRow: rest, cellHeight: cellHeight)
        var changed = coverNews
        if frameSnapshot.pin != pin {
            frameSnapshot.pin = pin
            changed = true
        }
        if shiftedAtBottom {
            // At this frame's pin or at the last one's, which the request was read with and the
            // scroll view was at: the pin moved, not the user.
            let follows = following || GhosttyScrollMath.follows(shift: bounce, pin: pin, end: end)
            if follows != following {
                following = follows
                frameSnapshot.following = follows
                changed = true
            }
        }
        // A position holds the user's shift, unless the cover changed under it: then both apply,
        // and a view that follows goes to the new pin in this frame, not the next.
        // A rubber band past the cover is the scroll view's: it brings it back, step by step, and a
        // step read after the band was taken off here as well would land above the bottom.
        let shift: Int
        if newCover && following {
            shift = pin
        } else if positioned || bounce > covered && !newCover {
            shift = bounce
        } else {
            // Below a pin the cursor set, no further than the last row with content.
            shift = following ? pin : min(bounce, end > pin + 1 ? end : covered)
        }
        if shift != bounce {
            rebase += shift - bounce
            bounce = shift
            renderBounce = shift
            frameSnapshot.bounce = shift
            frameSnapshot.rebase = rebase
            changed = true
        }
        if changed { publish(frameSnapshot) }
    }

    /// Where the cursor is this frame, shown or hidden: `row` on the screen, -1 when it isn't on
    /// it. Every frame, before `finishFrame`, so the row it rests on is known when the keyboard
    /// comes up. Render side.
    func noteCursor(row: Int, visible: Bool, now: CFTimeInterval) {
        wantsAnotherFrame = false
        cursorShown = -1
        // In the scrollback the cursor isn't on the screen the pin is for; on the alternate
        // screen it doesn't count. What rested before stays.
        guard frameActive, !frameAlternate, row >= 0 else { return }
        let isNew = cursorIsNew
        cursorIsNew = false
        if visible {
            cursorShown = row
            cursorSeenAt = now
            if isNew { cursorSeen = row }
            if row == cursorSeen {
                cursorRest = row
                cursorRestAt = now
            } else {
                cursorSeen = row
                // Only while it matters: the cover's pin is the one that reads it.
                wantsAnotherFrame = covered > 0 && row != cursorRest
                // A cursor that keeps moving, as under streaming output, rests nowhere: the row
                // it rested on before stops counting after the hold.
                if cursorRest >= 0, now - cursorRestAt > Self.hiddenCursorHold { cursorRest = -1 }
            }
        } else if cursorSeen >= 0, now - cursorSeenAt > Self.hiddenCursorHold {
            cursorSeen = -1
            cursorRest = -1
        }
    }

    /// `grown` new pixels of rows came in below a view the user left off the pin among the
    /// covered rows, and the viewport moved down with them: the shift goes down by as much, so
    /// what shows holds still, as it does in the scrollback. Past the covered rows the viewport
    /// goes into the scrollback to the place that showed. Output never takes such a view back to
    /// the pin: the user is reading. True when the viewport moved.
    private func holdReadingPlace(_ t: GhosttyTerminal, grown: Int, maxRow: Int, cell: Int) -> Bool {
        let before = position + bounce
        // What showed before the rows came in.
        let shown = before - grown
        var moved = false
        if bounce >= grown {
            bounce -= grown
        } else {
            let r = GhosttyScrollMath.resolve(px: max(0, shown), maxRow: maxRow, cellHeight: cell)
            scroll(t, GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW) { $0.row = r.row }
            let (bar, active) = Self.read(t)
            fraction = active ? 0 : r.fraction
            bounce = 0
            position = GhosttyScrollMath.position(offset: active ? bar.maxRow : min(bar.offset, bar.maxRow),
                                                  fraction: fraction, cellHeight: cell)
            moved = true
        }
        rebase += position + bounce - before
        return moved
    }

    /// The fraction can only show while a row below the viewport was captured.
    func clearRenderFraction() { renderFraction = 0 }

    private struct Bar {
        var total = 0, offset = 0, len = 0
        var maxRow: Int { GhosttyScrollMath.maxRow(total: total, len: len) }
    }

    private static func read(_ t: GhosttyTerminal) -> (Bar, Bool) {
        var raw = GhosttyTerminalScrollbar()
        ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &raw)
        var active = true
        ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_VIEWPORT_ACTIVE, &active)
        return (Bar(total: Int(raw.total), offset: Int(raw.offset), len: Int(raw.len)), active)
    }

    private func scroll(_ t: GhosttyTerminal, _ tag: GhosttyTerminalScrollViewportTag,
                        _ set: (inout GhosttyTerminalScrollViewportValue) -> Void = { _ in }) {
        var behavior = GhosttyTerminalScrollViewport()
        behavior.tag = tag
        set(&behavior.value)
        ghostty_terminal_scroll_viewport(t, behavior)
        viewportCalls &+= 1
    }

    /// Stores the frame's state and, if the main thread's picture of the scrollable area is now
    /// wrong, schedules one update for it. A position the main thread asked for itself is not
    /// news, so a fling costs the main thread nothing here.
    private func publish(_ snap: Snapshot) {
        lock.lock()
        latest = snap
        let news = snap.total != sent.total || snap.len != sent.len || snap.rebase != sent.rebase
            || snap.cellHeight != sent.cellHeight || snap.programScroll != sent.programScroll || snap.covered != sent.covered
            || snap.alternateScreen != sent.alternateScreen || snap.pin != sent.pin
        guard news, !publishScheduled, publishHandler != nil else {
            lock.unlock()
            return
        }
        publishScheduled = true
        let wait = Self.publishInterval - (CACurrentMediaTime() - lastPublish)
        lock.unlock()
        let deliver: @Sendable () -> Void = { [weak self] in
            MainActor.assumeIsolated { self?.deliver() }
        }
        if wait > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: deliver)
        } else {
            DispatchQueue.main.async(execute: deliver)
        }
    }

    @MainActor
    private func deliver() {
        lock.lock()
        publishScheduled = false
        lastPublish = CACurrentMediaTime()
        let snap = latest
        sent = snap
        let handler = publishHandler
        lock.unlock()
        handler?(snap)
    }
}

extension GhosttyCore {
    /// Scrolls the viewport on the next frame. Any thread; never waits for the terminal.
    @discardableResult
    func scrollViewport(_ request: GhosttyScrollState.Request) -> Int {
        let sequence = scroll.request(request)
        onDirty?()
        return sequence
    }

    /// Mouse tracking, alternate screen and alternate scroll (mode 1007), read together.
    func programScrollModes() -> (mouseTracking: Bool, alternateScreen: Bool, alternateScroll: Bool) {
        withTerminal { t in
            var tracking = false
            ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &tracking)
            var screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY
            ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen)
            var mode = GhosttyTerminalModeConfig(mode: ghostty_mode_new(1007, false), value: false)
            ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_MODE, &mode)
            return (tracking, screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE, mode.value)
        } ?? (false, false, false)
    }
}
