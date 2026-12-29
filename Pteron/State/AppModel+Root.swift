import Foundation
import UserNotifications

/// What a notification about a root command says: which computer asks, and nothing else. It approves nothing
/// and names no request: what waits there is asked for once the person opens it.
struct RootRoute: Equatable, Sendable {
    static let category = "ROOT_REQUEST"

    var server: String
    /// The person tapped it. Otherwise it came while the app was in front.
    var isTapped: Bool

    init?(category: String, userInfo: [AnyHashable: Any], isTapped: Bool) {
        guard category == Self.category, let server = userInfo["server"] as? String,
              PushRoute.isName(server) || PushRoute.host(server) != nil else { return nil }
        self.server = server
        self.isTapped = isTapped
    }

    init?(_ content: UNNotificationContent, isTapped: Bool) {
        self.init(category: content.categoryIdentifier, userInfo: content.userInfo, isTapped: isTapped)
    }
}

extension AppModel {
    /// Opens the sheet over whatever is up after a tap, and shows a short notice otherwise. After a cold launch
    /// the computer may still have to say the name it is known by. `scene`: the one the system brought to the front
    /// for the tap.
    func open(_ route: RootRoute, scene: String? = nil, timeout: Duration = .seconds(30)) async {
        let end = ContinuousClock.now + timeout, push = PushRoute(server: route.server, sessionID: "")
        while true {
            let all = servers.filter { push.matches(id: $0.id.uuidString, serverURL: $0.config.url, hostName: $0.hostName) }
            if let server = all.first(where: { root.pairings[$0.id] != nil }) ?? all.first {
                startNow(server.id)
                let came = ContinuousClock.now
                return lock.whenOpen(.root) { [weak self, weak server] in
                    guard let self, let server else { return }
                    if route.isTapped {
                        self.windowList.window(for: nil, asked: self.windowList.window(scene: scene)).root.open(server)
                    } else if ContinuousClock.now - came < RootApprovals.longest {
                        self.front.root.told(server)
                    }
                }
            }
            guard route.isTapped, ContinuousClock.now < end else { return }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }
}
