import Foundation
import UIKit

/// Where the app offers a new window: only where two can lie side by side. That is a device that
/// shows several, and a window laid out as the open screen (`Arrangement.inline`), never the device's
/// model. On the Duo's outer screen and in a narrow window another would cover this one, so no menu,
/// palette row or key offers it there. A window that already exists stays.
enum NewWindow {
    static let title = "New Window"
    static let moveTitle = "Move Tab to New Window"
    static let symbol = "macwindow.badge.plus"

    static func offered(severalWindows: Bool, inline: Bool) -> Bool { severalWindows && inline }
}

#if DEBUG
/// `-secondWindow zz-<label>` (testing): a second window opens on that session's first tab. Any other
/// label is refused, and the launch is a test launch either way: no window picks a real tab.
/// `-secondWindowTimes <n>`: closes it and opens it again, that many in all.
@MainActor
enum SecondWindow {
    nonisolated static var argument: String? { UserDefaults.standard.string(forKey: "secondWindow") }

    nonisolated static func label(_ argument: String?) -> String? {
        argument.flatMap { $0.hasPrefix("zz-") ? $0 : nil }
    }

    static func tab(in app: AppModel) -> Selection? {
        guard let label = label(argument) else { return nil }
        for s in app.servers {
            for e in s.sessions where e.label == label {
                if let w = s.views[e.id]?.windows.first { return Selection(serverID: s.id, sessionID: e.id, windowID: w.id) }
            }
        }
        return nil
    }

    private static var ran = false

    /// Once, from the first window, when its session is known.
    static func open(from w: WindowModel) {
        guard !ran, !w.later, tab(in: w.app) != nil, w.offersNewWindow else { return }
        ran = true
        let times = max(UserDefaults.standard.integer(forKey: "secondWindowTimes"), 1), list = w.app.windowList
        Task {
            for n in 1...times {
                try? await Task.sleep(for: .seconds(1))
                list.open(moving: nil, from: w)
                for _ in 0..<100 where !list.several { try? await Task.sleep(for: .milliseconds(100)) }
                try? await Task.sleep(for: .seconds(2))
                NSLog("SECOND_WINDOW %d windows=%d panes=%d", n, list.all.count, GhosttyRenderThread.shared.paneCount)
                guard n < times, let scene = list.all.last?.uiWindow?.windowScene else { continue }
                UIApplication.shared.requestSceneSessionDestruction(scene.session, options: nil)
                for _ in 0..<100 where list.several { try? await Task.sleep(for: .milliseconds(100)) }
            }
        }
    }
}
#endif
