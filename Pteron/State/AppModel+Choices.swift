import Foundation

/// Deny and Allow Once on a notification (docs/agent-choices.md, From the notification).
extension AppModel {
    /// Answers the request `ask` with its one `role` decision, only if Beacon's own text of it is `shown`, the
    /// notification's body (`ChoiceNotice`). `mayLeave` is asked as the last thing before the answer leaves.
    ///
    /// It starts nothing: with the app in front and the computer's connection up, that connection; otherwise
    /// one short connection of its own (`OneShotHelper`).
    func answerChoice(_ ask: PushAction.Ask, _ role: AgentChoice.Decision.Role, shown: String, mayLeave: @escaping @MainActor () -> Bool) async -> ChoiceEnd {
        guard actions.enabled(), !actions.refuses(), let server = servers.first(where: { $0.id.uuidString == ask.computer }), !server.isSample else { return .unreached }
        let id = server.id
        var short: OneShotHelper?
        defer { short?.close() }
        if !(mayConnect && !inBackground && server.control.state == .connected) {
            short = shortHelper(server)
            guard let short, await short.connect() else { return .unreached }
        }
        let read = ChoiceRead(await push.choices(id, .ask(ask.id), over: short), for: .ask(ask.id))
        let end: ChoiceEnd
        switch ChoiceNotice(role, shown: shown, read: read) {
        case .sheet(let known): end = known
        case .answer(let choice, let decision):
            end = await choiceAnswers.answer(.decision(decision), to: choice, on: id, mayLeave: { [actions] in !actions.refuses() && mayLeave() }) { [push] in
                await push.answerChoice(id, choice: $0, action: $1, answer: $2, over: short, mayLeave: $3)
            }
        }
        // Over the connection that brought the answer.
        return await end.checked {
            if let short { return await short.stillWaits(ask) }
            return await ChoiceEnd.stillWaits(server.control, session: server.session(holding: ask.block) ?? ask.session, block: ask.block)
        }
    }

    /// Nil: no socket is opened to a computer that has stopped answering, or, for one on the tailnet, while the
    /// tunnel looks down.
    func shortHelper(_ server: ServerConnection) -> OneShotHelper? {
        guard !server.control.dormant, !(reconnect.breakerOpen && server.control.sharesTailnet) else { return nil }
        return OneShotHelper(server.id, control: makeControl(server.config, client: ServerConnection.client(deviceID: push.deviceID)))
    }
}
