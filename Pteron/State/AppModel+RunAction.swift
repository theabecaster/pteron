import Foundation
import GlanceModel
import RexKit

/// Running a Rex action that a control, a widget or a shortcut names (docs/glance.md, Run Rex
/// Action): the card for its link, and the list such an action is chosen from.
extension AppModel {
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
        if let card = lastAction, card.sent, card.link.id == link.id {
            card.reopened()
            runAction = card
            return
        }
        let card = RunActionModel(link: link, parts: actionParts(link))
        lastAction = card
        runAction = card
    }

    private func actionParts(_ link: ActionLink) -> RunActionModel.Parts {
        let find: @MainActor () -> ServerConnection? = { [weak self] in self?.servers.first { $0.id.uuidString == link.server } }
        return RunActionModel.Parts(
            computer: { find().map { .init(name: $0.config.name, connected: $0.control.state == .connected) } },
            reach: { [weak self] in
                guard let server = find() else { return }
                self?.startNow(server.id)
                server.opened()
            },
            look: {
                guard let server = find() else { return .lost }
                let answer: RunActionModel.Look? = await Poll.answer(within: .seconds(8)) {
                    do {
                        let (actions, hash) = try await server.keymap.readActions()
                        return .found(.init(action: actions.first { $0.name == link.name }, hash: hash))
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
            tell: { Notice.shared.show([$0.text, $0.detail].compactMap { $0 }.joined(separator: " "), style: $0.ran ? .neutral : .error) },
            closed: { [weak self] in
                guard let self, self.runAction?.link == link else { return }
                self.runAction = nil
            })
    }

    /// The app left the front: what waited is not asked later, when nobody expects it.
    func leftAction() {
        actionHeld?.cancel()
        actionHeld = nil
        runAction?.left()
    }

    /// A sheet, a cover, an alert or a question is up, or still on its way off the screen.
    var screenTaken: Bool {
        coverShown || goTo != nil || ScreenInspector.keyWindow?.rootViewController?.presentedViewController != nil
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
