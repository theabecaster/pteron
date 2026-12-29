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
            let made = shortHelper(server)
            short = made
            guard await made.connect() else { return .unreached }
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

    /// One connection for one tap on a notification. Also to a computer that had stopped answering, or while the
    /// tunnel looked down: that is from before the phone slept, and the notification came from that computer
    /// since. It has a governor of its own, so how it ends moves neither the breaker nor the computer's timer.
    func shortHelper(_ server: ServerConnection) -> OneShotHelper {
        OneShotHelper(server.id, control: makeControl(server.config, client: ServerConnection.client(deviceID: push.deviceID)))
    }
}
