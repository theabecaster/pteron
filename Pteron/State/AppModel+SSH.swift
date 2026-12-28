import CryptoKit
import Foundation
import GlanceModel
import RexKit
import RexSSH
import UIKit

/// Computers reached over SSH (docs/architecture.md, SSH).
extension AppModel {
    /// The connection to a computer, over SSH or to its https address.
    func makeControl(_ config: ServerConfig, client: ClientInfo, governor: ReconnectGovernor? = nil) -> RexControl {
        guard let place = config.ssh else { return RexControl(address: config.url, client: client, governor: governor) }
        return RexControl(address: config.url, client: client, transport: transport(place), governor: governor)
    }

    private func transport(_ place: SSHPlace) -> SSHTransport {
        SSHTransport(place: place, key: { [key = ssh.key] in try key.read() }, memory: ssh.memory)
    }

    /// Forgets the computers over SSH that aren't saved: one that was removed, or that was looked at
    /// and never added. Not one that a window is still setting up. What can't be forgotten now (the Keychain is closed) goes the next time.
    func forgetUnsavedSSH() {
        try? ssh.memory.keepOnly(prefs.servers.compactMap(\.ssh) + ssh.setups.compactMap(\.place))
    }

    /// The saved computer that is the same running server as the one that answered at `url`, when
    /// one of the two is reached over SSH. Two connections would fight over the panes' size.
    func sameServer(_ identity: ServerIdentity, at url: URL) -> ServerConfig? {
        guard let instance = identity.instance else { return nil }
        let overSSH = SSHAddress.isSSH(url.absoluteString)
        return servers.first { !$0.isSample && $0.capabilities.instance == instance && (overSSH || $0.config.ssh != nil) }?.config
    }

    /// How long a sign-in may take, on cellular too.
    nonisolated private static let signInLimit = 20.0

    /// What Connect with SSH asks of a computer.
    var sshSteps: SSHModel.Steps {
        #if DEBUG
        if let simulated = SSHModel.Steps.simulated { return simulated }
        #endif
        let key = ssh.key, memory = ssh.memory
        @MainActor func session(_ place: SSHPlace, _ credential: SSHCredential) async throws -> SSHSession {
            let watch = PauseWatch()
            defer { watch.stop() }
            return try await SSHSession.open(place, credential, memory: memory, within: Self.signInLimit, pause: watch.pause)
        }
        return SSHModel.Steps(
            signIn: { place in
                try await session(place, .key { try key.readOrMake() }).close()
            },
            addKey: { place, password in
                // Before the password goes out: without a key it would be for nothing.
                let mine = try key.readOrMake()
                let link = try await session(place, .password(password))
                defer { link.close() }
                return try await link.add(mine, for: Brand.appName)
            },
            identity: { [weak self] place in
                guard let self else { return nil }
                let transport = self.transport(place)
                // The person's tap, so an earlier refusal doesn't count.
                transport.personAsks()
                return try await ServerPreview.read(RexControl(address: place.url, client: self.previewClient, transport: transport),
                                                    timeout: Self.signInLimit)
            },
            startRex: { place in
                let link = try await session(place, .key { try key.read() })
                defer { link.close() }
                return try await link.startRex()
            },
            trust: { try memory.trust($0, host: $1.host, port: $1.port) },
            trusted: { memory.trustedKey(host: $0.host, port: $0.port) },
            command: { place in
                // Never one that would run on any computer. The page comes after the trust.
                guard let computer = memory.trustedKey(host: place.host, port: place.port), !computer.blob.isEmpty else {
                    throw CocoaError(.fileNoSuchFile)
                }
                return try key.readOrMake().command(for: Brand.appName, on: computer, at: place.host)
            })
    }
}

/// Tells an attempt when the app is held up: a system alert, as iOS's question about the local
/// network, leaves the app inactive until it is answered. Apple doesn't promise that for this one.
/// Without it nothing is tried again, and the page with Try Again shows.
@MainActor
private final class PauseWatch {
    let pause = AppPause()
    private var observers: [any NSObjectProtocol] = []

    init() {
        if UIApplication.shared.applicationState != .active { pause.begin() }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: nil) { [pause] _ in pause.begin() },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [pause] _ in pause.end() },
        ]
    }

    func stop() { for o in observers { NotificationCenter.default.removeObserver(o) } }
}

#if DEBUG
extension SSHModel.Steps {
    /// `-simulateSSH <page>` (testing): a made-up computer that leads Connect with SSH to that page:
    /// `form`, `identify`, `changed`, `password`, `refused`, `key`, `readOnly`, `refusedThere`, `card`, or a
    /// `ConnectionProblem.Kind`. Nothing is sent and nothing is kept.
    @MainActor static var simulated: SSHModel.Steps? {
        guard let page = UserDefaults.standard.string(forKey: "simulateSSH") else { return nil }
        let shown = HostKey(blob: Data("shown".utf8)), before = HostKey(blob: Data("before".utf8))
        @MainActor final class Desk { var trusted = false }
        let desk = Desk()
        return SSHModel.Steps(
            signIn: { _ in
                if !desk.trusted, page == "identify" { throw SSHFailure.hostKeyUnknown(shown) }
                if !desk.trusted, page == "changed" { throw SSHFailure.hostKeyChanged(shown) }
                if page != "card", ConnectionProblem.Kind(rawValue: page) == nil {
                    throw SSHSession.Refused(takesPasswords: page != "key")
                }
            },
            addKey: { _, _ in
                if page == "readOnly" { return false }
                if page == "refusedThere" { return true }
                throw SSHSession.Refused(takesPasswords: true)
            },
            identity: { _ in
                if let kind = ConnectionProblem.Kind(rawValue: page) { throw SimulatedProblem(kind: kind) }
                return AppModel.simulatedIdentity
            },
            startRex: { _ in true }, trust: { _, _ in desk.trusted = true }, trusted: { _ in page == "changed" ? before : nil },
            command: { SSHKey(try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 1, count: 32))).command(for: Brand.appName, on: shown, at: $0.host) })
    }
}

extension SSHModel {
    /// Goes to the page `-simulateSSH` names, as the person's taps would. `form` stays at the first one.
    func playSimulated() async {
        guard let page = UserDefaults.standard.string(forKey: "simulateSSH"), page != "form" else { return }
        proceed()
        await task?.value
        guard ["refused", "readOnly", "refusedThere"].contains(page) else { return }
        signIn(password: "made up")
        await task?.value
    }
}

struct SimulatedProblem: Error { var kind: ConnectionProblem.Kind }
#endif
