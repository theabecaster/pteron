import Foundation

/// How many panes that left the screen are kept ready to come back, and for how long.
struct ParkLimits: Equatable {
    /// Panes off screen at most, parked and warm; those on screen don't count.
    var count = 6
    /// Their terminals' memory together, by the engine's own figure (`GhosttyCore.memoryBytes`).
    var bytes = 96 << 20
    /// Parked panes are let go when the app comes back after this long in the background.
    var backgroundLife: TimeInterval = 600
}

/// Which panes off screen go. Pure: the pool (`TerminalHostPool`) asks and acts.
enum ParkPolicy {
    /// The panes to let go so that the rest fit `limits`: the oldest first. `parked` is in the
    /// order the panes left the screen, oldest first, each with its terminal's memory.
    static func evictions<Key>(_ parked: [(key: Key, bytes: Int)], limits: ParkLimits) -> [Key] {
        var keep = parked.count
        var total = parked.reduce(0) { $0 + $1.bytes }
        var out: [Key] = []
        for p in parked {
            guard keep > max(limits.count, 0) || total > limits.bytes else { break }
            out.append(p.key)
            keep -= 1
            total -= p.bytes
        }
        return out
    }

    /// Whether a parked pane has nowhere to come back to: its server is on screen in none of
    /// the app's windows (`selected`; the user left it) or is gone, or its session closed. `sessions` holds the session ids of
    /// each server that is online; a server that is not online says nothing about its sessions.
    static func isStale(server: UUID, session: String, selected: Set<UUID>, servers: Set<UUID>,
                        sessions: [UUID: Set<String>]) -> Bool {
        if !servers.contains(server) { return true }
        if !selected.isEmpty, !selected.contains(server) { return true }
        if let open = sessions[server], !open.contains(session) { return true }
        return false
    }

    /// Whether the time away ends the park.
    static func expired(awayFor seconds: TimeInterval, limits: ParkLimits) -> Bool {
        seconds >= limits.backgroundLife
    }
}

/// How many panes that left the screen keep streaming, unseen, so that coming back to one is
/// not even a resume: they parse and never draw. Built for a phone: few, quiet ones only, and
/// none when the phone has reasons to save. The `first` of them, those left last, have the most
/// room. The others stay while they cost next to nothing.
enum WarmPolicy {
    /// What the limit depends on.
    struct Facts: Equatable {
        var foreground = true
        var lowPower = false
        /// `ProcessInfo.ThermalState` serious or critical.
        var hot = false
        /// A cellular network or a hotspot.
        var expensive = false
    }

    /// Warm panes at most.
    static let most = 6
    /// A warm pane that writes more than this, on average over `rateWindow`, parks.
    static let rateLimit = 64 * 1024
    static let rateWindow: CFTimeInterval = 2
    /// On a link that is slow or paid for, one beyond the first parks once it wrote more than `otherLimit` a second
    /// for `shareWindow`, and the loudest of them once they all wrote more than `othersLimit` (`WarmShare`).
    static let otherLimit = 1024, othersLimit = 2048
    static let shareWindow = 30

    static func limit(_ facts: Facts) -> Int {
        facts.foreground && !facts.lowPower && !facts.hot ? most : 0
    }

    /// How many of them, those left last, have only the limit of `rateLimit`, and come back by themselves after a loss.
    static func first(_ facts: Facts) -> Int { facts.expensive ? 1 : 2 }
}

/// The output of a warm pane, in windows of `WarmPolicy.rateWindow`: says when one passed the
/// limit. No timer: it looks at the clock when bytes arrive.
struct WarmRate {
    private var start: CFTimeInterval = 0
    private var bytes = 0

    mutating func reset(at now: CFTimeInterval) {
        start = now
        bytes = 0
    }

    /// Counts `count` bytes that arrived at `now`. True when the window that just ended held
    /// more than the limit allows.
    mutating func add(_ count: Int, at now: CFTimeInterval) -> Bool {
        if now - start >= WarmPolicy.rateWindow {
            // The window ended before these bytes: judge it, and start the next one with them.
            let over = Double(bytes) > Double(WarmPolicy.rateLimit) * (now - start)
            start = now
            bytes = count
            return over
        }
        bytes += count
        return false
    }
}

/// What the warm panes beyond the first write, each and all together, in windows of `WarmPolicy.shareWindow`. It is over
/// as soon as a window's share is used up. What a pane wrote stays counted when it parks.
struct WarmShare<Key: Hashable> {
    private var start = -CFTimeInterval.infinity
    private var all = 0
    private var bytes: [Key: Int] = [:]

    /// Counts `count` bytes of a pane that arrived at `now`. True when it, or all of them, had more than their share.
    mutating func add(_ count: Int, of key: Key, at now: CFTimeInterval) -> Bool {
        if now - start >= CFTimeInterval(WarmPolicy.shareWindow) { (start, all, bytes) = (now, 0, [:]) }
        all += count
        bytes[key, default: 0] += count
        return bytes[key, default: 0] > WarmPolicy.otherLimit * WarmPolicy.shareWindow || all > WarmPolicy.othersLimit * WarmPolicy.shareWindow
    }

    func loudest(of keys: [Key]) -> Key? { keys.max { bytes[$0, default: 0] < bytes[$1, default: 0] } }
}

/// Whether a warm pane that comes back on screen needs the catch-up fence.
enum WarmReturn {
    /// A mirror pane never: its screen is the stream's, and nothing about it changes. A
    /// fitted pane that still holds its claim, at the size that fits and that the server has,
    /// neither: it was streamed at that size the whole time. Only a claim that is about to be
    /// made (the grace ran out, another client took the pane, the pane fits another grid now)
    /// will change the screen.
    static func fences(fit: Bool, claimed: (Int, Int)?, server: (Int, Int), fits: (Int, Int)) -> Bool {
        guard fit else { return false }
        guard let claimed else { return true }
        return claimed != fits || server != fits
    }
}
