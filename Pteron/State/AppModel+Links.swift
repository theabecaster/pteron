import RexKit
import UIKit

/// What `LinkCenter` asks of the app: the pane a request names, what covers the screen, and the
/// ways a link opens.
extension AppModel {
    func makeLinks() -> LinkCenter {
        let links = LinkCenter()
        links.screen = { [weak self] in
            LinkCenter.Screen(active: UIApplication.shared.applicationState != .background,
                              panes: VisiblePanes.onScreen(in: self?.front.uiWindow),
                              covered: self?.lock.hides == true || ScreenInspector.modalPresented(over: self?.front.uiWindow) || self?.front.boardShown == true || self?.front.goTo != nil || self?.front.guide != nil)
        }
        links.reaches = { [weak self] place in
            self?.server(place.serverID).flatMap { LinkCenter.place(place.blockID, on: $0) }?.reachesPorts == true
        }
        links.open = { [weak self] item, way in
            guard let self, let server = self.server(item.place.serverID) else { return }
            let place = item.place
            switch way {
            case .browser, .port:
                self.ports.open(server, session: place.sessionID, block: place.blockID, link: item.link.url)
            case .signIn(let back):
                // Where a program already listens on the computer's loopback is where it dials.
                let listed = server.ports.value(place.blockID)?.entry(back.port)?.dialHost
                let dial = listed.flatMap { OpenLink.isLoopback($0) ? $0 : nil } ?? back.dialHost
                let target = PortForward.Target(sessionID: place.sessionID, port: back.port, dialHost: dial)
                let signIn = LinkSignIn(forward: self.forward, over: self.front.uiWindow)
                Task { await signIn.start(item.link, target: target, on: server) }
            }
        }
        #if DEBUG
        links.opensByItself = UserDefaults.standard.bool(forKey: "openLinks")
        #endif
        return links
    }
}

extension LinkCenter {
    /// The pane a request names, from the app's own views; nil when none of them has it.
    static func place(_ block: String, on server: ServerConnection) -> Place? {
        guard let session = server.views.first(where: { $0.value.windowContaining(block: block) != nil })?.key,
              let info = server.blockInfo(session: session, block: block) else { return nil }
        return Place(serverID: server.id, sessionID: session, blockID: block,
                     reachesPorts: server.tunnelsAvailable && info.isTerminal && server.isLocal(info), isSample: server.isSample)
    }
}
