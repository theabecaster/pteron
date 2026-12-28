import Foundation

/// What a pane tells of an action it runs on the server.
struct ServerRun {
    /// Its request leaves the phone, after whatever it waited for.
    let left: @MainActor () -> Void
    /// Its `client.action` answered (true) or failed, or it never left.
    let ended: @MainActor (Bool) -> Void
}

/// Which copy of a pane that isn't a shell reaches the phone's clipboard: the one the action makes
/// that the person just ran in it. One copy for each run, from the moment its request leaves until
/// shortly after its answer. Any other is dropped, and none is kept for later. Pure, so it is tested.
struct RunCopy {
    /// How long an action that has no answer yet may take to copy.
    static let longest: TimeInterval = 10
    /// The copy and the answer come apart: how much later the copy may be.
    static let afterAnswer: TimeInterval = 1

    private var until: Date?

    mutating func left(at now: Date) { until = now.addingTimeInterval(Self.longest) }

    mutating func ended(ran: Bool, at now: Date) {
        guard until != nil else { return }
        until = ran ? now.addingTimeInterval(Self.afterAnswer) : nil
    }

    /// The person left the pane or the app: what the action copies is not for later.
    mutating func drop() { until = nil }

    /// Whether a copy that comes now is that action's.
    mutating func take(at now: Date) -> Bool {
        defer { until = nil }
        return until.map { now < $0 } ?? false
    }
}
