import Foundation
import RexKit

/// Hands a server's questions (`rex.ui`) to the windows. A server has one hook for them
/// (`PromptHook`) and the app may have several windows, so each question goes to exactly one: the
/// window whose run asked it, else the one used last (`AppModel.front`). How one ended, a dropped
/// connection and the app going away are every window's to hear.
@MainActor
final class Questions {
    private struct Member {
        weak var center: GoToCenter?
    }

    private unowned let app: AppModel
    private var members: [Member] = []
    private var centers: [GoToCenter] { members.compactMap(\.center) }

    init(app: AppModel) { self.app = app }

    /// A window's palette was made.
    func join(_ center: GoToCenter) {
        members.removeAll { $0.center == nil }
        members.append(Member(center: center))
    }

    func attach(_ s: ServerConnection) {
        s.prompts.onPrompt = { [weak self, weak s] r in
            guard let self, let s else { return false }
            return self.give(r, from: s)
        }
        s.prompts.onPromptEnded = { [weak self, weak s] id, reason in
            guard let self, let s else { return }
            let id = PalettePrompt.id(id, server: s.id, serial: s.connectionSerial)
            for c in self.centers { c.promptGone(id, reason: reason) }
        }
        s.prompts.onConnected = { [weak self, weak s] _ in
            if let self, let s { self.connectionLost(s) }
        }
        s.prompts.onDropped = { [weak self, weak s] in
            if let self, let s { self.connectionLost(s) }
        }
    }

    /// True when a window took it.
    private func give(_ r: PromptRequest, from s: ServerConnection) -> Bool {
        guard s.capabilities.supports(RexAPI.prompts) else { return false }
        let now = Date()
        let owners = centers.compactMap { c in c.origins.owner(of: r, server: s.id, now: now).map { (center: c, run: $0) } }
        // Two windows ran the same action: the run that left last.
        if let own = owners.max(by: { ($0.run.sent?.at ?? .distantPast) < ($1.run.sent?.at ?? .distantPast) }) {
            return own.center.take(r, of: own.run, from: s)
        }
        return app.front.palette.take(r, of: nil, from: s)
    }

    private func connectionLost(_ s: ServerConnection) {
        for c in centers { c.connectionLost(s) }
    }

    /// Lets go of the question that waits on `s`, in whichever window (`GoToCenter.clearTheWay`).
    func clearTheWay(_ s: ServerConnection) async {
        for c in centers { await c.letHeldGo(s) }
    }

    /// A window closed: what it was asked goes unanswered, as when its palette is closed.
    func windowClosed(_ w: WindowModel) {
        for c in centers where c.belongs(to: w) { c.windowClosed() }
    }

    func enteredBackground() {
        for c in centers { c.enteredBackground() }
    }

    func becameActive() {
        for c in centers { c.becameActive() }
    }
}
