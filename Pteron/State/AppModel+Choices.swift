import Foundation

/// Deny and Allow Once on a notification (docs/agent-choices.md, From the notification).
extension AppModel {
    /// Answers the request `ask` with its one `role` decision, only if Beacon's own text of it is `shown`, the
    /// notification's body (`ChoiceNotice`). `mayLeave` is asked as the last thing before the answer leaves.
    ///
    /// It starts nothing: with the app in front and the computer's connection up, that connection; otherwise
    /// one short connection of its own (`OneShotHelper`).
    func answerChoice(_ ask: String, _ role: AgentChoice.Decision.Role, shown: String, on computer: String, mayLeave: @escaping @MainActor () -> Bool) async -> ChoiceEnd {
        guard actions.enabled(), !actions.refuses(), let server = servers.first(where: { $0.id.uuidString == computer }), !server.isSample else { return .unreached }
        let id = server.id
        var short: OneShotHelper?
        defer { short?.close() }
        if !(mayConnect && !inBackground && server.control.state == .connected) {
            // No socket is opened to a computer that has stopped answering, or while the tunnel looks down.
            guard !server.control.dormant, !reconnect.breakerOpen else { return .unreached }
            let made = OneShotHelper(id, address: server.config.url, deviceID: push.deviceID)
            short = made
            guard await made.connect() else { return .unreached }
        }
        let read = ChoiceRead(await push.choices(id, .ask(ask), over: short), for: .ask(ask))
        switch ChoiceNotice(role, shown: shown, read: read) {
        case .sheet(let end): return end
        case .answer(let choice, let decision):
            return await choiceAnswers.answer(.decision(decision), to: choice, on: id, mayLeave: { [actions] in !actions.refuses() && mayLeave() }) { [push] in
                await push.answerChoice(id, choice: $0, action: $1, answer: $2, over: short, mayLeave: $3)
            }
        }
    }
}
