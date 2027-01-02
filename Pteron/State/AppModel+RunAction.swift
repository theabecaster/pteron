import Foundation
import GlanceModel
import RexKit

/// Running a Rex action that a control, a widget or a shortcut names (docs/glance.md, Run Rex
/// Action): the card for its link, and the list such an action is chosen from.
extension WindowModel {
    /// How long a link waits for the screen to be free.
    static let actionHolds: TimeInterval = 60

    /// Shows the card for an action's link. Runs nothing.
    func openAction(_ link: ActionLink, clock: OpenWaiting.Clock = .system) {
        actionHeld?.cancel()
        actionHeld = nil
        if let card = runAction {
            // One run at a time on screen, and a second tap on the control is not a second card.
            if card.isRunning || card.link == link && card.again() { return }
            card.close()
        }
        // What a tapped notification puts away too. New Task keeps its message.
        showSettings = false
        agentsShown = false
        portsShown = nil
        closeNewTask()
        if let palette = goTo, palette.prompt == nil { self.palette.close() }
        guard actionCovered() else { return showCard(link) }
        actionHeld = Task { [weak self] in
            let began = clock.now()
            var told = false
            while true {
                await clock.sleep(0.1)
                guard !Task.isCancelled, let self else { return }
                guard self.actionCovered() else { return self.showCard(link) }
                let waited = clock.now() - began
                if waited > Self.actionHolds { return }
                if waited > 1, !told {
                    told = true
                    Notice.shared.show(Messages.actionWaits(link.title), style: .neutral)
                }
            }
        }
    }

    private func showCard(_ link: ActionLink) {
        actionHeld = nil
        // Its run goes on: that card, not one that would run it a second time.
        app.actionCards.removeAll { !$0.sent }
        if let card = app.actionCards.first(where: { $0.link.id == link.id }) {
            // It shows in one window.
            for w in app.windows where w !== self && w.runAction === card { w.runAction = nil }
            card.reopened(actionParts(link))
            runAction = card
            return
        }
        let card = RunActionModel(link: link, parts: actionParts(link))
        app.actionCards.append(card)
        runAction = card
    }

    private func actionParts(_ link: ActionLink) -> RunActionModel.Parts {
        // The sample computer's actions are never listed, so a link to one is nobody's.
        let find: @MainActor () -> ServerConnection? = { [weak self] in
            self?.app.servers.first { $0.id.uuidString == link.server && !$0.isSample }
        }
        return RunActionModel.Parts(
            computer: { find().map { .init(name: $0.config.name, connected: $0.control.state == .connected) } },
            reach: { [weak self] in
                guard let server = find() else { return }
                self?.app.startNow(server.id)
                server.opened(.user)
            },
            look: {
                guard let server = find() else { return .lost }
                let answer: RunActionModel.Look? = await Poll.answer(within: .seconds(8)) {
                    do {
                        let (action, version) = try await server.keymap.readAction(link.name)
                        return .found(.init(action: action, version: version))
                    } catch let e as RexError where !e.neverSent && e.code != "client" {
                        return .refused(Messages.couldNot("run \(link.title)", e, computer: server.config.name))
                    } catch {
                        return .lost
                    }
                }
                return answer ?? .lost
            },
            run: { [weak self] title in
                guard let self, let server = find() else { return .notSent }
                return await self.palette.runAlone(link.name, title: title, on: server, showing: false)
            },
            tell: { [weak self] in
                guard let self else { return }
                self.app.actionNews.append($0)
                if self.app.appActive() { self.app.returnedToAction() }
            },
            closed: { [weak self] in
                guard let self, self.runAction?.link == link else { return }
                self.runAction = nil
            },
            active: { [weak self] in self.map { $0.app.appActive() && !$0.app.lock.hides } ?? false })
    }

    /// The app left the front: what waited is not asked later, when nobody expects it. With Require
    /// Face ID on, a card that was up asks anew once the app is open, unless something else was
    /// opened meanwhile.
    func leftAction() {
        actionHeld?.cancel()
        actionHeld = nil
        guard let card = runAction else { return }
        let asked = card.asks, opened = openRequest
        card.left()
        guard asked, runAction == nil, app.lock.hides else { return }
        app.lock.whenOpen(.link) { [weak self] in
            if let self, self.openRequest == opened { self.openAction(card.link) }
        }
    }

    /// A sheet, a cover, an alert or a question is up, or still on its way off the screen.
    var screenTaken: Bool {
        coverShown || goTo != nil || uiWindow?.rootViewController?.presentedViewController != nil
    }
}

extension AppModel {
    /// The app is active again. Under the lock's cover nothing was seen, so it waits for the unlock.
    func returnedToAction() {
        lock.whenOpen(.outcome) { [weak self] in
            for w in self?.windows ?? [] { w.runAction?.returned() }
            self?.tellActionNews()
        }
    }

    private func tellActionNews() {
        guard !actionNews.isEmpty else { return }
        Notice.shared.show(actionNews.map(\.words).joined(separator: " "),
                           style: actionNews.allSatisfy(\.ran) ? .neutral : .error)
        actionNews = []
    }

    func connectActionList() {
        actionList.computers = { [weak self] in
            (self?.servers ?? []).filter { !$0.isSample }.map { s in
                .init(id: s.id.uuidString, name: s.config.name, actions: s.keymap.isCurrent
                    ? s.keymap.luaActions.filter { !$0.needsArguments }.map { (name: $0.name, title: $0.title) } : nil)
            }
        }
        actionList.palette = { [weak self] in self.map { GlanceSource.palette($0.prefs) } ?? .standard }
    }
}
