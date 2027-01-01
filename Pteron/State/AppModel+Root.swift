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

/// The computers that asked for root while the app was locked: each has one place. What the person tapped
/// isn't taken over by a request that came by itself.
struct RootsWaiting {
    struct Place: Equatable {
        var computer: UUID
        /// The person tapped its notification. Otherwise it came while the app was in front.
        var isTapped: Bool
        /// The scene that the system brought to the front for the tap.
        var scene: String?
        var came: ContinuousClock.Instant
    }

    private var places: [Place] = []

    mutating func add(_ new: Place) {
        if !new.isTapped, places.contains(where: { $0.computer == new.computer && $0.isTapped }) { return }
        places.removeAll { $0.computer == new.computer }
        places.append(new)
    }

    /// All of them, in the order to show them, and none is left. The last tap comes first, since only one sheet
    /// can open. The others get a notice, an earlier tap too.
    mutating func take() -> [Place] {
        defer { places = [] }
        guard let last = places.lastIndex(where: \.isTapped) else { return places }
        var rest = places
        let tapped = rest.remove(at: last)
        for i in rest.indices { rest[i].isTapped = false }
        return [tapped] + rest
    }
}

extension AppModel {
    /// Opens the sheet over whatever is up after a tap, and shows a short notice otherwise. After a cold launch
    /// the computer may still have to say the name it is known by. `scene`: the one the system brought to the front
    /// for the tap.
    func open(_ route: RootRoute, scene: String? = nil, timeout: Duration = .seconds(30)) async {
        if route.isTapped { leavesLaunchTab() }
        let end = ContinuousClock.now + timeout, push = PushRoute(server: route.server, sessionID: "")
        while true {
            let all = servers.filter { push.matches(id: $0.id.uuidString, serverURL: $0.config.url, hostName: $0.hostName) }
            if let server = all.first(where: { root.pairings[$0.id] != nil }) ?? all.first {
                startNow(server.id)
                rootsWaiting.add(.init(computer: server.id, isTapped: route.isTapped, scene: scene, came: .now))
                return lock.whenOpen(.root) { [weak self] in self?.showRoots() }
            }
            guard route.isTapped, ContinuousClock.now < end else { return }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    private func showRoots() {
        for place in rootsWaiting.take() {
            guard let server = server(place.computer) else { continue }
            if place.isTapped {
                windowList.window(for: nil, asked: windowList.window(scene: place.scene)).root.open(server)
            } else if ContinuousClock.now - place.came < RootApprovals.longest {
                front.root.told(server)
            }
        }
    }
}
