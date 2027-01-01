import RexKit
import SwiftUI
import UIKit

/// Holds the root's keyboard room while the palette is open, so opening and closing it resize
/// no pane: the field taking the keyboard from a terminal takes the key bar's 44 pt with it, and
/// opening with the keyboard down raises it. Each new value waits aside and is applied when
/// the hold ends: at the first keyboard change after the keyboard was handed back (or 300 ms),
/// or at once when the root changes width, which resizes the panes anyway. A channel that can be
/// measured again (`remeasure`) is, instead of taking the value kept aside: that value may be a
/// report from the hand-back, before the key bar was back above the keys.
@MainActor
final class PadHold {
    /// The root's keyboard pad, the part of it Compose's card takes, and under `-simulateDuo` the
    /// simulated keyboard's height.
    enum Channel: Hashable { case pad, card, sim }

    /// The hold ended: views that kept a value read the live one again.
    static let ended = Notification.Name("GoToPadHold.ended")
    static let releaseWait: TimeInterval = 0.3
    /// Keyboard changes this close after the first one count as the same change.
    static let settle: TimeInterval = 0.06

    private(set) var active = false
    private var releasing = false
    private var stored: [Channel: CGFloat] = [:]
    private var end: DispatchWorkItem?
    /// Writes a channel's value; set by the view that owns it.
    var apply: [Channel: (CGFloat) -> Void] = [:]
    /// Measures a channel afresh and writes it, in place of the value kept aside; set by the view
    /// that measures it (`KeyboardInsetReader`).
    var remeasure: [Channel: () -> Void] = [:]

    func begin() {
        end?.cancel()
        end = nil
        active = true
        releasing = false
    }

    /// A new value for a channel. True when the hold keeps it aside.
    func offer(_ c: Channel, _ v: CGFloat) -> Bool {
        guard active else { return false }
        stored[c] = v
        if releasing { schedule(after: Self.settle) }
        return true
    }

    /// The keyboard was handed back: end at its first change, or after `releaseWait`.
    func release() {
        guard active, !releasing else { return }
        releasing = true
        schedule(after: Self.releaseWait)
    }

    /// The root changed width: end now.
    func endNow() {
        guard active else { return }
        finish()
    }

    private func schedule(after delay: TimeInterval) {
        end?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.finish() }
        end = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func finish() {
        end?.cancel()
        end = nil
        active = false
        releasing = false
        let values = stored
        stored = [:]
        for (c, v) in values where remeasure[c] == nil { apply[c]?(v) }
        for measure in remeasure.values { measure() }
        NotificationCenter.default.post(name: Self.ended, object: self)
    }
}

/// Opens, runs and closes the palette, and keeps what outlives one opening: the Lua and block
/// actions this phone ran (a question one of them asks shows here), the questions waiting
/// their turn, the keyboard to hand back and the hold on the root's keyboard room.
///
/// Closed it costs nothing: no observation, no index, no view.
@MainActor
final class GoToCenter {
    /// Nil once the window is gone: the end of a run may still be on its way then.
    private(set) weak var appWindow: WindowModel?
    /// It owns the window, and outlives it.
    unowned let model: AppModel
    /// The panes' hosts, for the keyboard and for actions on the target pane.
    var pool: TerminalHostPool { model.pool }
    let padHold = PadHold()
    /// Where the tab's title bar ends on screen (global), while it shows: the panel opens 8 pt
    /// below it. Written by the title bar's layout, read only at open.
    var titleBarBottom: CGFloat?
    private(set) var origins = PaletteOrigins()
    private var queue = PromptQueue()
    /// Who held the target pane's keyboard at open, to give it back.
    private var record: (record: KeyboardRecord, key: TerminalHostPool.Key)?
    /// The "Running …" notice: its job, its run, when it first showed.
    private var running: (job: Notice.JobID?, run: Int, title: String, since: Date)?
    private var runningTask: Task<Void, Never>?
    private var promptTimer: Task<Void, Never>?
    /// The question whose answer is on its way (`PalettePrompt.id`).
    private var replying: String?
    /// The question that waits behind its notice and the palette's row.
    private(set) var outside = OutsideQuestion()
    private var noticeTask: Task<Void, Never>?
    private var heldNotice: Notice.PlainID?
    /// The app is in the background; `leaving` declines what is open there after `awayTime`.
    private var away = false
    private var leaving: Task<Void, Never>?
    var awayTime: Duration = .seconds(15)
    /// Taps and keys this soon after a question or its notice appears do nothing: they were
    /// meant for what was there before.
    var settles: TimeInterval = 0.7
    /// What the screen is like now; tests say so themselves. A sheet, a cover or an alert is over the app's screen.
    lazy var sheetUp: @MainActor () -> Bool = { [weak self] in ScreenInspector.modalPresented(over: self?.appWindow?.uiWindow) }
    /// A field of the app has the keyboard: Compose, find, a name being changed.
    var fieldHasKeyboard: @MainActor () -> Bool = {
        switch KeyboardFocusPolicy.holder(UIResponder.rexCurrentFirstResponder(), own: nil) {
        case .textInput, .composeField, .findField, .appField: true
        case .nobody, .terminal, .other: false
        }
    }

    /// How long a run waits before its notice shows, and how long the notice stays at most.
    static let runningDelay: Duration = .milliseconds(1500)
    static let runningCap: TimeInterval = 6

    init(appWindow: WindowModel) {
        self.appWindow = appWindow
        model = appWindow.app
        appWindow.app.questions.join(self)
    }

    // MARK: Opening and closing

    /// Opens the palette in `scope` on `target` (nil with no tab on screen). Open already, it
    /// switches scope and keeps the text. Never while the tent board shows.
    func open(_ scope: GoToScope, target: GoToTarget?, prompt: PalettePrompt? = nil) {
        guard let appWindow, !appWindow.boardShown else { return }
        // The palette lists every computer: none waits its turn once it is asked for.
        model.readEverythingNow()
        if let s = appWindow.goTo {
            if let prompt { s.showPrompt(prompt, draft: draft(of: prompt)) } else if s.prompt == nil { s.switchScope(scope) }
            return
        }
        let window = appWindow.uiWindow
        // Before the field takes the keyboard: find's field, if it has it, keeps its fit hold.
        FitHoldDeferral.set(true, in: window)
        padHold.begin()
        record = nil
        if let t = target, let b = t.blockID {
            let key = TerminalHostPool.Key(server: t.serverID, session: t.sessionID, block: b)
            if let host = pool.host(for: key) { record = (KeyboardRecord.capture(host), key) }
        }
        let s = GoToModel(scope: scope, target: target, center: self, anchor: target == nil ? nil : titleBarBottom)
        appWindow.goTo = s
        s.start()
        if let prompt { s.showPrompt(prompt, draft: draft(of: prompt)) }
    }

    private func draft(of p: PalettePrompt) -> OutsideQuestion.Draft? { outside.held?.id == p.id ? outside.draft : nil }

    /// A palette key with the palette open: the same scope closes it, another switches to it.
    /// A question on screen is closed only by its own buttons and Esc.
    func keyPressed(_ scope: GoToScope) {
        guard let s = appWindow?.goTo, s.prompt == nil else { return }
        if s.scope == scope { close() } else { s.switchScope(scope) }
    }

    /// Where the keyboard goes as the palette closes.
    enum HandBack {
        /// To whatever held it at open (the pick stays in that pane).
        case stay
        /// Owed to this pane, which is about to show.
        case other(TerminalHostPool.Key)
    }

    /// Closes the palette. Every way it closes comes here: one place ends the hold.
    func close(_ hand: HandBack = .stay) {
        guard let appWindow, let s = appWindow.goTo else { return }
        s.finish()
        var owed: (key: TerminalHostPool.Key, quiet: Bool)?
        switch hand {
        case .stay:
            // The terminal takes the keyboard from the field directly: no second frame change.
            if let r = record { host(r.key)?.retakeKeyboard(r.record) }
        case .other(let key):
            if let r = record, r.key != key, let quiet = Self.owedQuiet(r.record) {
                owed = (key, quiet)
            } else if let r = record {
                host(r.key)?.retakeKeyboard(r.record)
            }
        }
        let window = s.field?.window ?? appWindow.uiWindow
        if let f = s.field, f.isFirstResponder { _ = f.resignFirstResponder() }
        s.field?.letGo()
        // Its time runs from here: letting the keyboard go can take long on a slow phone.
        if let owed { appWindow.owedKeyboard.owe(owed.key, quiet: owed.quiet) }
        record = nil
        appWindow.goTo = nil
        returnCard()
        // After the hand-back: a find field that has the keyboard again keeps its hold.
        FitHoldDeferral.set(false, in: window)
        // An owed keyboard ends the hold once a pane takes it, or it runs out.
        if owed == nil { padHold.release() }
    }

    /// The terminal of a pane the palette was opened on, to act on it: nil when its window doesn't have
    /// the pane any more (`WindowModel.mayAct`).
    private func host(_ key: TerminalHostPool.Key) -> TerminalHost? {
        appWindow?.mayAct(onBlock: key.block) == true ? pool.host(for: key) : nil
    }

    /// The same for the palette's target, for what the person picked: a notice says why nothing happens.
    private func host(of target: GoToTarget?) -> TerminalHost? {
        guard let t = target, let b = t.blockID, let host = pool.host(for: .init(server: t.serverID, session: t.sessionID, block: b)) else { return nil }
        guard !host.underSaved else {
            Notice.shared.show(Messages.stillReconnecting, style: .neutral, in: appWindow)
            return nil
        }
        return PanePlace(b, in: appWindow).takes() ? host : nil
    }

    /// What is picked for a pane runs a turn later: refused now, by the screen the person picked it at.
    private func refuses(_ action: AppAction, on target: GoToTarget?) -> Bool {
        guard let t = target, let b = t.blockID else { return false }
        return pool.host(for: .init(server: t.serverID, session: t.sessionID, block: b))?.refuses(action) == true
    }

    /// Whether a pane given the keyboard from `record` takes it quietly; nil when none was up.
    static func owedQuiet(_ record: KeyboardRecord) -> Bool? {
        switch record {
        case .shown, .ownFindField(accessory: true): false
        case .quiet, .ownFindField(accessory: false): true
        case .none: nil
        }
    }

    /// The pane the palette's target tab would show: as `WindowScreen` picks it.
    static func activeBlock(_ w: WindowInfo, focused: [String: String]) -> String? {
        if let f = focused[w.id], w.allBlocks.contains(where: { $0.id == f }) { return f }
        if let z = w.zoomedBlockID { return z }
        return w.focusedBlockID ?? w.orderedBlockIDs.first
    }

    /// The tab on screen as a target, for a question that opens the palette by itself.
    func currentTarget() -> GoToTarget? {
        guard let appWindow, appWindow.saved == nil, let cur = appWindow.current else { return nil }
        return GoToTarget(serverID: cur.server.id, sessionID: cur.view.sessionID, windowID: cur.window.id,
                          blockID: Self.activeBlock(cur.window, focused: model.focusedPane))
    }

    // MARK: Running a row

    /// Runs the row `id`: goes there, or runs the command. A dimmed row does nothing.
    func run(_ id: GoToItemID) {
        guard let appWindow, let s = appWindow.goTo else { return }
        // Move Tab to Session…: the session picked takes the target tab.
        if case .moveTab(let srv, let from) = s.scope {
            guard case .session(srv, let dest) = id, let t = s.target, let server = model.server(srv) else { return }
            close()
            guard appWindow.mayAct(onTab: t.windowID) else { return Notice.shared.show(TabElsewhere.text, style: .neutral, in: appWindow) }
            model.moveTab(server, session: from, window: t.windowID, to: dest)
            return
        }
        guard let run = s.runs[id] ?? s.typedRuns[id] ?? GoToRun.place(for: id, in: model) else {
            // A session that closed since the copy.
            remember(nil, removing: id)
            close()
            Notice.shared.show("That tab closed.")
            return
        }
        switch run {
        case .none:
            return
        case .place(let sel, let block):
            guard let server = model.server(sel.serverID), let v = server.views[sel.sessionID],
                  let w = v.window(sel.windowID), block.map({ w.block($0) != nil }) ?? true else {
                remember(nil, removing: id)
                close()
                Notice.shared.show(block == nil ? "That tab closed." : Messages.paneClosed)
                return
            }
            remember(id)
            let dest = TerminalHostPool.Key(server: server.id, session: sel.sessionID,
                                            block: block ?? Self.activeBlock(w, focused: model.focusedPane) ?? "")
            close(dest == record?.key ? .stay : .other(dest))
            if let block {
                appWindow.openPane(server, session: sel.sessionID, window: sel.windowID, block: block)
            } else {
                appWindow.openRequest = OpenRequest(selection: sel)
            }
        case .command(.moveTabToSession) where s.target != nil:
            // The palette turns into the session chooser in place, with an empty field.
            remember(id)
            guard let t = s.target, let server = model.server(t.serverID),
                  !server.moveDestinations(from: t.sessionID).isEmpty else { return }
            s.switchScope(.moveTab(server: t.serverID, from: t.sessionID))
            s.clear()
        case .command(let c):
            remember(id)
            close()
            appWindow.perform(c)
        case .files, .changes:
            remember(id)
            let target = s.target
            close()
            if case .files(let c) = run, refuses(.files(c), on: target) { return }
            // Once the field has let go of the keyboard and the pane has it back: the browser
            // then records who holds it, as it does from the attach menu.
            DispatchQueue.main.async { [weak self] in
                guard let host = self?.host(of: target) else { return }
                if case .files(let c) = run { host.files?.run(c) } else { host.changes?.open() }
            }
        case .pane(let action):
            remember(id)
            let target = s.target
            close()
            guard !refuses(action.action, on: target) else { return }
            // Once the pane has the keyboard back, as a key in it would run.
            DispatchQueue.main.async { [weak self] in
                guard let host = self?.host(of: target) else { return }
                host.performFromPalette(action.action)
            }
        case .port(let serverID, let rowID):
            guard let server = model.server(serverID), let row = model.ports.row(server, id: rowID) else {
                remember(nil, removing: id)
                close()
                Notice.shared.show("Nothing listens on that port now.", style: .neutral)
                return
            }
            remember(id)
            close()
            // Once the pane has the keyboard back, so the page gives it back to the pane when it closes.
            DispatchQueue.main.async { [weak self] in self?.model.ports.open(server, row) }
        case .address(let serverID, let rowID, let address):
            guard let server = model.server(serverID), let row = model.ports.row(server, id: rowID) else {
                close()
                Notice.shared.show(PortAddress.nothing(address), style: .neutral)
                return
            }
            close()
            DispatchQueue.main.async { [weak self] in self?.model.ports.open(server, row, as: address) }
        case .heldQuestion(let id):
            guard outside.held?.id == id else {
                close()
                Notice.shared.show(OutsideQuestion.over, style: .neutral)
                return
            }
            // The palette turns into the question in place.
            openHeld(id)
        case .server(let serverID, let name, let args, let title, let onTarget):
            remember(id)
            let target = s.target
            close()
            runServer(serverID, name: name, args: args, title: title, target: onTarget ? target : nil)
        }
    }

    private func remember(_ id: GoToItemID?, removing gone: GoToItemID? = nil) {
        var list = model.prefs.goToRecents
        if let gone { list = GoToRecents.remove(gone, from: list) }
        if let id { list = GoToRecents.record(id, at: Date(), in: list) }
        if list != model.prefs.goToRecents { model.prefs.goToRecents = list }
    }

    /// A Lua or block action: on the target pane, through its input queue (so it follows the
    /// keys typed before it); with no pane, on the server alone.
    func runServer(_ serverID: UUID, name: String, args: JSONObject?, title: String, target: GoToTarget?) {
        guard let server = model.server(serverID) else { return }
        if let t = target, let b = t.blockID {
            guard pool.host(for: TerminalHostPool.Key(server: serverID, session: t.sessionID, block: b)) != nil else {
                Notice.shared.show(Messages.paneClosed)
                return
            }
            guard let host = host(of: t) else { return }
            let id = origins.started(server: serverID, block: b, action: name, title: title)
            showRunning(id, title: title)
            host.runFromPalette(name, args: args, title: title, run: run(id, on: server),
                                skipped: { n in if n > 0 { Notice.shared.show("Ran \(title). Some steps run only in the Rex app.", style: .neutral) } })
            origins.noteTyped(id, typedCount)
            return
        }
        Task {
            switch await runAlone(name, args: args, title: title, on: server, showing: true) {
            case .ran(let queued): performQueued(queued, title: title)
            case .notSent: Notice.shared.show(Messages.didNotRun(title, computer: server.config.name))
            case .failed(let why): Notice.shared.show(why)
            // Nobody knows whether it ran.
            case .unknown: break
            }
        }
    }

    /// How a run with no pane ended.
    enum RunEnd {
        /// With the client actions it asked for.
        case ran([JSONObject])
        /// It never left this phone.
        case notSent
        /// The computer answered with an error, in the app's words. Part of it may have run.
        case failed(String)
        /// It left, and its answer was lost.
        case unknown
    }

    /// Runs a configuration file's action on `server` alone, once. A question it asks shows in the
    /// palette. `showing`: with the running notice; without, a card of its own shows the run.
    func runAlone(_ name: String, args: JSONObject? = nil, title: String, on server: ServerConnection, showing: Bool) async -> RunEnd {
        guard server.control.state == .connected else { return .notSent }
        let serial = server.connectionSerial
        await clearTheWay(server)
        let id = origins.started(server: server.id, block: nil, action: name, title: title,
                                 window: showing ? PaletteOrigins.window : PaletteOrigins.cardWindow)
        if showing { showRunning(id, title: title) }
        origins.noteTyped(id, typedCount)
        origins.left(id, serial: serial, at: Date())
        defer { runEnded(id) }
        do {
            return .ran(try await server.runAction(name: name, args: args, on: serial))
        } catch let e as RexError where e.neverSent {
            return .notSent
        } catch let e as RexError where e.code != "client" {
            return .failed(Messages.couldNot("run \(title)", e, computer: server.config.name))
        } catch {
            return .unknown
        }
    }

    /// The client actions a run with no pane asked for: the app's commands run; the rest
    /// need a pane or the Rex app.
    private func performQueued(_ queued: [JSONObject], title: String) {
        // The window they were for has closed.
        guard let appWindow, !appWindow.closed else { return }
        var skipped = 0
        for q in queued {
            guard let n = q.str("action"), case .command(let c)? = AppAction.resolve(n, q.obj("args")) else {
                skipped += 1
                continue
            }
            // Not now: the person acted when they ran the action.
            ActOrigin.$byPerson.withValue(false) { appWindow.perform(c) }
        }
        if skipped > 0 { Notice.shared.show("Ran \(title). Some steps run only in the Rex app.", style: .neutral) }
    }

    /// A key ran a Lua or block action: kept, so a question it asks shows in the palette.
    func keyRun(_ server: ServerConnection, block: String, action: String, title: String) -> ServerRun {
        let id = origins.started(server: server.id, block: block, action: action, title: title)
        // Once the key's own turn is over: the action itself counts as something run.
        Task { [weak self] in
            guard let self else { return }
            self.origins.noteTyped(id, self.typedCount)
        }
        return run(id, on: server)
    }

    /// What the pane tells of run `id` as it goes.
    private func run(_ id: Int, on server: ServerConnection) -> ServerRun {
        ServerRun(left: { [weak self, weak server] in
            if let server { self?.origins.left(id, serial: server.connectionSerial, at: Date()) }
        }, ended: { [weak self] _ in self?.runEnded(id) })
    }

    private func runEnded(_ id: Int) {
        origins.ended(id)
        if running?.run == id { hideRunning() }
    }

    // MARK: The running notice

    /// After 1.5 s without an answer, "Running Dev Layout…" on the notice job lane, for at most
    /// about 6 s. A later run's notice replaces it.
    private func showRunning(_ run: Int, title: String) {
        hideRunning()
        running = (nil, run, title, Date())
        runningTask = Task { [weak self] in
            try? await Task.sleep(for: Self.runningDelay)
            guard !Task.isCancelled else { return }
            self?.raiseRunning()
        }
    }

    private func raiseRunning() {
        guard var r = running, r.job == nil, origins.runs.contains(where: { $0.id == r.run && $0.inFlight }),
              queue.shown == nil else { return }
        let left = Self.runningCap - Date().timeIntervalSince(r.since)
        guard left > 0, let job = Notice.shared.tryBeginJob(text: "Running \(r.title)…") else { return }
        r.job = job
        running = r
        runningTask?.cancel()
        runningTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(left))
            guard !Task.isCancelled else { return }
            self?.hideRunning()
        }
    }

    /// Takes the notice down; the run itself goes on.
    private func pauseRunning() {
        guard let job = running?.job else { return }
        Notice.shared.endJob(job)
        running?.job = nil
    }

    private func hideRunning() {
        runningTask?.cancel()
        runningTask = nil
        if let job = running?.job { Notice.shared.endJob(job) }
        running = nil
    }

    // MARK: Questions (`rex.ui`, revision 17)

    /// A question of a run of this window (`Questions`, which picks the window) opens, unless the
    /// person is busy with something else by now: then it waits behind a notice, as one from
    /// elsewhere does (`OutsideQuestion`). `run` is nil for a question no run of this phone asked.
    /// False declines it.
    func take(_ r: PromptRequest, of run: PaletteOrigins.Run?, from s: ServerConnection) -> Bool {
        guard !away, let appWindow, !appWindow.boardShown else { return false }
        if let run, let p = PalettePrompt(r, serverID: s.id, source: .ownRun(run.id), actionTitle: run.title) {
            let waits = queue.shown != nil || busy(since: run)
            // A pane does nothing else while it waits, and declined it asks in the pane itself,
            // where the person is.
            if waits, r.isPaneQuestion { return false }
            if waits, queue.shown == nil {
                declineHeld()
                outside.hold(p, noticeAt: Date())
                offerHeld()
            } else if queue.add(p) {
                show(p)
            }
            armPromptTimer()
            return true
        }
        let now = OutsideQuestion.Situation(isSample: s.isSample, inFront: model.appActive() && !model.lock.hides,
                                            asking: queue.shown != nil)
        guard outside.offer(r, server: s.id, title: s.keymap.title(forAction: r.action ?? ""), Date(), in: now) else { return false }
        offerHeld()
        armPromptTimer()
        return true
    }

    /// Whether opening the palette now would take the keyboard from something the person began
    /// after `run` left: typing in a pane, a field, the palette itself or a sheet. The card of an
    /// action makes room by itself (`show`).
    private func busy(since run: PaletteOrigins.Run) -> Bool {
        if let card = appWindow?.runAction, !card.aside { return false }
        if appWindow?.goTo != nil || sheetUp() || appWindow?.guide != nil { return true }
        if let typed = run.typed, typed != typedCount { return true }
        return fieldHasKeyboard()
    }

    /// How often something was typed or run in any pane on this phone.
    private var typedCount: Int { model.servers.reduce(0) { $0 + $1.control.inputActivity.typedCount } }

    private func show(_ p: PalettePrompt) {
        // The palette's field needs the keyboard, which a card over it would keep.
        if let card = appWindow?.runAction, !card.aside {
            card.stepAside { [weak self] in
                guard let self, self.queue.shown?.id == p.id else { return }
                self.show(p)
            }
            return
        }
        // The question replaces the running notice.
        pauseRunning()
        open(.anything, target: appWindow?.goTo?.target ?? currentTarget(), prompt: p)
    }

    /// The card that made room for a question comes back.
    private func returnCard() {
        if appWindow?.runAction?.aside == true { appWindow?.runAction?.aside = false }
    }

    // MARK: The held question

    /// Its notice, once it is due and nothing covers the screen: once for each question.
    private func offerHeld() {
        noticeTask?.cancel()
        guard let p = outside.held, let due = outside.noticeDue else { return }
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(due.timeIntervalSinceNow, 0)))
            while !Task.isCancelled {
                guard let self, self.outside.held?.id == p.id, self.outside.noticeDue != nil else { return }
                if !self.covered {
                    self.outside.noticeShown()
                    let computer = self.model.servers.count > 1 ? self.model.server(p.serverID)?.config.name : nil
                    let text = OutsideQuestion.notice(p, computer: computer)
                    Notice.shared.show(text, style: .neutral, action: Notice.Action(title: "Answer", settles: self.settles) { [weak self] in
                        self?.openHeld(p.id)
                    }, in: self.appWindow)
                    self.heldNotice = Notice.shared.lastPlain
                    if UIAccessibility.isVoiceOverRunning { UIAccessibility.post(notification: .announcement, argument: text) }
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Something is over the app's screen, or another notice is up: the person is reading that.
    private var covered: Bool {
        model.lock.hides || sheetUp() || appWindow?.boardShown == true || appWindow?.goTo != nil || appWindow?.guide != nil
            || Notice.shared.plainShown
    }

    /// Answer on the notice, or the palette's row: the question opens, with what was typed before.
    func openHeld(_ id: String) {
        guard let p = outside.held, p.id == id, queue.shown == nil else { return }
        withdrawNotice()
        outside.noticeShown()
        if queue.add(p) { show(p) }
        armPromptTimer()
    }

    private func withdrawNotice() {
        noticeTask?.cancel()
        noticeTask = nil
        if let n = heldNotice { Notice.shared.withdraw(n) }
        heldNotice = nil
    }

    /// Nothing is held any more.
    @discardableResult
    private func dropHeld() -> PalettePrompt? {
        guard let p = outside.drop() else { return nil }
        withdrawNotice()
        return p
    }

    private func declineHeld() {
        if let p = dropHeld() { decline(p) }
    }

    private func decline(_ p: PalettePrompt) {
        guard let s = model.server(p.serverID), s.connectionSerial == p.serial else { return }
        s.control.post("client.reply", PromptRequest.decline(callID: p.callID))
    }

    /// Before this phone runs an action on `s`: Rex asks an app that holds a question no other
    /// one, so the action's own would fail. The held one is left to the other apps, whichever
    /// window holds it, and the action waits for the server's word: sent in the same moment it
    /// still finds this app busy.
    func clearTheWay(_ s: ServerConnection) async { await model.questions.clearTheWay(s) }

    /// This window's part of it.
    func letHeldGo(_ s: ServerConnection) async {
        guard let p = outside.held, p.serverID == s.id, queue.shown?.id != p.id else { return }
        dropHeld()
        armPromptTimer()
        let turn = Turn()
        let late = Task {
            // Less than an action may hold typing back (`TerminalStream.actionHold`).
            try? await Task.sleep(for: .milliseconds(1200))
            turn.end()
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            turn.waiting = c
            Task {
                _ = try? await s.control.call("client.reply", PromptRequest.decline(callID: p.callID))
                turn.end()
            }
        }
        late.cancel()
    }

    /// One wait that the first of two ends.
    @MainActor
    private final class Turn {
        var waiting: CheckedContinuation<Void, Never>?
        func end() {
            waiting?.resume()
            waiting = nil
        }
    }

    // MARK: How a question ends

    /// A question ended on the server or ran out of time. Shown, the next one waiting shows, else
    /// the palette closes and the run's notice may come back.
    func promptGone(_ id: String, reason: String? = nil) {
        let shown = queue.shown.flatMap { $0.id == id ? $0 : nil }
        if outside.held?.id == id { dropHeld() }
        leave(id, answered: reason == nil)
        // One of the phone's own was answered on another device: the run goes on, nothing failed.
        if let shown, shown.isElsewhere, let reason {
            Notice.shared.show(OutsideQuestion.ended(shown, reason: reason), style: .neutral, in: appWindow)
        }
    }

    /// Takes a question off the screen and out of the line. `answered`: the person did, so the
    /// next one waiting may open in its place. When it ended by itself they may be typing the
    /// answer still, which must not go into another question: that one gets a notice.
    private func leave(_ id: String, answered: Bool = true) {
        let wasShown = queue.shown?.id == id
        let next = queue.remove(id, now: Date())
        armPromptTimer()
        guard wasShown else { return }
        if next != nil, !answered {
            close()
            holdNext()
        } else if let next {
            show(next)
        } else if appWindow?.goTo?.prompt?.id == id {
            close()
            resumeRunning()
        } else if appWindow?.goTo?.prompt == nil {
            // It ended before the palette was up.
            returnCard()
        }
    }

    /// The next one in line waits behind a notice.
    private func holdNext() {
        guard let next = queue.take(now: Date()) else { return }
        declineHeld()
        outside.hold(next, noticeAt: Date())
        offerHeld()
    }

    private func resumeRunning() {
        guard running != nil else { return }
        raiseRunning()
    }

    /// Closes prompts whose `timeout_ms` has passed, shown, waiting or held.
    private func armPromptTimer() {
        promptTimer?.cancel()
        let open = [queue.shown, outside.held].compactMap { $0 } + queue.waiting
        guard let first = open.map(\.deadline).min() else { return }
        promptTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(first.timeIntervalSinceNow, 0) + 0.01))
            guard !Task.isCancelled, let self else { return }
            let now = Date()
            for p in [self.queue.shown, self.outside.held].compactMap({ $0 }) + self.queue.waiting where p.deadline <= now {
                self.promptGone(p.id, reason: "timeout")
            }
            self.armPromptTimer()
        }
    }

    /// The connection dropped: its prompts are over, and Rex doesn't ask this app again.
    func connectionLost(_ s: ServerConnection) {
        if outside.held?.serverID == s.id { dropHeld() }
        let gone = queue.dropAll(server: s.id)
        guard !gone.isEmpty else { return }
        if let shown = appWindow?.goTo?.prompt, gone.contains(where: { $0.id == shown.id }) {
            close()
            holdNext()
            // An answer on its way says itself how it went.
            if replying != shown.id { Notice.shared.show(OutsideQuestion.connectionDropped, style: .neutral, in: appWindow) }
        } else if queue.shown == nil {
            returnCard()
        }
        armPromptTimer()
    }

    /// Sends the answer on the control connection, not the pane's input queue: the run's
    /// `client.action` holds that queue's one slot, and a reply never waits behind it. Rex
    /// refusing the answer (`bad_request`) leaves the question open; any other failure closes it.
    func answer(_ payload: JSONObject) {
        guard replying == nil, let p = appWindow?.goTo?.prompt, let server = model.server(p.serverID) else { return }
        replying = p.id
        let cancels = payload.obj("result")?.bool("cancelled") == true
        Task { [weak self] in
            var keep = false
            var failure: String?
            do {
                // On a later connection its `call_id` is another question's, or nobody's.
                guard server.control.state == .connected, server.connectionSerial == p.serial else {
                    throw RexError.unsent("the question's connection is gone")
                }
                _ = try await server.control.call("client.reply", payload)
                if case .ownRun(let run) = p.source { self?.origins.answered(run) }
            } catch let e as RexError where e.code == "bad_request" {
                keep = true
                failure = "Rex didn't accept that answer. Check it and answer again."
            } catch let e as RexError where e.neverSent {
                failure = "Didn't send your answer: the connection dropped."
            } catch let e as RexError where e.code == "not_found" {
                failure = OutsideQuestion.over
            } catch {
                failure = "Your answer may not have arrived."
            }
            guard let self else { return }
            self.replying = nil
            // It ended while the answer was on its way: there is nothing to answer again.
            if keep, self.appWindow?.goTo?.prompt?.id != p.id { return }
            if !keep { self.promptGone(p.id) }
            if let failure, keep || !cancels { Notice.shared.show(failure, in: self.appWindow) }
        }
    }

    /// The Cancel button; Esc and a tap outside too for the phone's own: ends it everywhere.
    func cancelPrompt() {
        guard let p = appWindow?.goTo?.prompt else { return }
        answer(PalettePrompt.cancel(p.callID))
    }

    /// Not Now: the question from elsewhere leaves the screen and stays open, there and in the
    /// palette's first row. Nothing is sent.
    func setAside(_ draft: OutsideQuestion.Draft) {
        guard let p = appWindow?.goTo?.prompt, p.isElsewhere, replying == nil else { return }
        outside.notNow(draft, now: Date())
        leave(p.id)
    }

    /// Leaves every question to the other apps: declined, not cancelled.
    private func declineAll() {
        let open = [queue.shown].compactMap { $0 } + queue.waiting
        if open.contains(where: { $0.id == outside.held?.id }) { dropHeld() } else { declineHeld() }
        for p in open where p.id != queue.shown?.id { _ = queue.remove(p.id, now: Date()) }
        if let p = queue.shown { _ = queue.remove(p.id, now: Date()) }
        for p in open { decline(p) }
        armPromptTimer()
    }

    /// The tent board came up: the palette goes, and with it the questions.
    func boardShown() {
        declineAll()
        if appWindow?.goTo != nil { close() }
    }

    // MARK: Behind other apps

    /// iOS stops the app soon, and Rex would wait for its answer to the end of the question's
    /// time. A short trip, to copy a value, keeps it.
    func enteredBackground() {
        away = true
        guard queue.shown != nil || outside.held != nil else { return }
        let time = BackgroundTask(name: "question") { [weak self] in self?.letGo() }
        leaving = Task { [weak self, awayTime] in
            defer { time.end() }
            do { try await Task.sleep(for: awayTime) } catch { return }
            self?.letGo()
            // The replies leave.
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    func becameActive() {
        away = false
        leaving?.cancel()
        leaving = nil
    }

    func belongs(to w: WindowModel) -> Bool { appWindow === w }

    /// Its window is gone.
    func windowClosed() {
        letGo()
        padHold.endNow()
    }

    private func letGo() {
        declineAll()
        if appWindow?.goTo?.prompt != nil { close() }
    }
}
