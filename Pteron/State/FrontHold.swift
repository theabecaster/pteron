import Foundation

/// On a slow link, keeps the reads a sync makes for everything else behind the first screen of the
/// pane on screen (docs/architecture.md, What a launch and a sync ask of the tunnel). The panes'
/// hosts say whether one of them waits for its screen; the sync waits here once, after the tabs show.
/// Whatever ends the wait only lets those reads go: none is ever dropped here.
@MainActor
final class FrontHold {
    /// What a pane on screen says of its stream.
    enum Arrival {
        /// It has no current screen on this connection, and one is on its way.
        case awaited
        /// The screen came, as a snapshot or as text, or the stream goes on where it was.
        case arrived
        /// None comes to this place: the stream failed or ended, or the pane left the screen.
        case lost
    }

    /// The longest a sync waits.
    static let limit: Duration = .seconds(3)
    /// Of that, how long a tab that was just put on screen has to bring up its pane.
    static let mounting: Duration = .milliseconds(500)

    private var awaited: Set<String> = []
    private var waiter: CheckedContinuation<Void, Never>?
    private var timer: Task<Void, Never>?
    private let sleep: @MainActor (Duration) async -> Void

    /// `sleep`: a test's own.
    init(sleep: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.sleep = sleep
    }

    var isHolding: Bool { waiter != nil }

    func note(_ block: String, _ arrival: Arrival) {
        switch arrival {
        case .awaited:
            awaited.insert(block)
        case .arrived:
            awaited.remove(block)
            if awaited.isEmpty { release() }
        case .lost:
            if awaited.remove(block) != nil { release() }
        }
    }

    /// Returns when the panes on screen have their screens, one of them won't get one, `release()` is
    /// called, or `limit` has passed. At once when none waits for a screen, unless `mounts`: a tab was
    /// put on screen in this turn, and its pane comes up in the next.
    func wait(mounts: Bool) async {
        guard waiter == nil, mounts || !awaited.isEmpty else { return }
        await withCheckedContinuation { c in
            waiter = c
            timer = Task { [weak self, sleep] in
                var left = Self.limit
                if self?.awaited.isEmpty == true {
                    await sleep(Self.mounting)
                    guard !Task.isCancelled else { return }
                    if self?.awaited.isEmpty != false { self?.release(); return }
                    left -= Self.mounting
                }
                await sleep(left)
                if !Task.isCancelled { self?.release() }
            }
        }
    }

    func release() {
        timer?.cancel()
        timer = nil
        waiter?.resume()
        waiter = nil
    }
}
