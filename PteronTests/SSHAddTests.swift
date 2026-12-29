import CryptoKit
import Foundation
import RexKit
@testable import RexSSH
import SwiftUI
import Testing
@testable import Pteron

/// Connect with SSH: the addresses, the pages and what each asks of a computer, and the computer
/// in the app afterwards. The computer is `Desk`, which answers as the test says.
@MainActor
struct SSHAddTests {
    private static let key = HostKey(blob: Data([1])), other = HostKey(blob: Data([2]))
    private static let place = SSHPlace(host: "studio.local", user: "alex")

    // MARK: Addresses

    @Test func readsAnAddressAsItIsTyped() throws {
        func read(_ s: String) -> [String?]? { SSHAddress(s).map { [$0.host, "\($0.port)", $0.user] } }
        #expect(read(" Studio.local ") == ["studio.local", "22", nil])
        #expect(read("studio:2222") == ["studio", "2222", nil])
        #expect(read("alex@10.0.0.7") == ["10.0.0.7", "22", "alex"])
        #expect(read("ssh://alex@studio.local:2222/") == ["studio.local", "2222", "alex"])
        #expect(read("ssh://a%40b@studio") == ["studio", "22", "a@b"])
        #expect(read("fd00::7") == ["fd00::7", "22", nil])
        #expect(read("[FD00::7]:2222") == ["fd00::7", "2222", nil])
        for bad in ["", "ssh://", "studio local", "studio:", "studio:0", "studio:70000", "studio:ssh", "-oProxyCommand=x", "a..b", "@studio",
                    "https://studio.local", "ssh://alex:secret@studio.local", "studio/x", "[studio]:22", "$(x)"] {
            #expect(SSHAddress(bad) == nil, "\(bad)")
        }
    }

    @Test func anAccountIsSavedAsOneAddressAndReadBack() throws {
        for place in [Self.place, SSHPlace(host: "fd00::7", port: 2222, user: "alex"), SSHPlace(host: "studio", user: #"DESK\a@b:c"#)] {
            let saved = ServerConfig(name: "x", url: place.url)
            #expect(saved.ssh == place, "\(place.url)")
            #expect(saved.address?.absoluteString == place.url)
            // An app that knows no SSH calls it an address that won't work, and keeps it.
            #expect(ServerConfig.url(from: place.url) == nil)
        }
        #expect(Self.place.url == "ssh://alex@studio.local")
        #expect(ServerConfig.place(Self.place.url) == "alex@studio.local")
        #expect(ServerConfig.place("https://studio-rex.tail1234.ts.net") == "studio-rex.tail1234.ts.net")
        #expect(Self.place.name == "studio")
        #expect(ServerConfig(name: "x", url: "https://studio-rex.tail1234.ts.net").ssh == nil)
    }

    /// The same computer at both addresses, and two accounts of one computer, are different entries.
    @Test func addressesDontMixUp() throws {
        let tailnet = ServerConfig(name: "Tailnet", url: "https://studio.tail1234.ts.net")
        let ssh = ServerConfig(name: "SSH", url: "ssh://alex@studio.tail1234.ts.net")
        func find(_ url: String) throws -> String? { PairingCode.existing(try #require(URL(string: url)), in: [tailnet, ssh])?.name }
        #expect(try find("https://studio.tail1234.ts.net") == "Tailnet")
        #expect(try find("ssh://alex@studio.tail1234.ts.net") == "SSH")
        #expect(try find("ssh://sam@studio.tail1234.ts.net") == nil)
        // A push names a Rex server: an SSH address is no such name, the reported one is.
        let push = PushRoute(server: "https://studio.tail1234.ts.net", sessionID: "s")
        #expect(push.matches(id: "x", serverURL: tailnet.url, hostName: nil))
        #expect(!push.matches(id: "x", serverURL: ssh.url, hostName: nil))
        #expect(push.matches(id: "x", serverURL: ssh.url, hostName: "studio.tail1234.ts.net."))
        #expect(TailscaleApp.isTailnetAddress(ssh.url) && !TailscaleApp.isTailnetAddress(Self.place.url))
    }

    // MARK: The pages

    /// A computer over SSH, as `SSHModel.Steps` asks it.
    @MainActor private final class Desk {
        var log: [String] = []
        /// What the next sign-ins with the key throw, then none.
        var keyAnswers: [any Error] = []
        var passwordAnswer: (any Error)?
        var canWrite = true
        var identityAnswer: (any Error)?
        var passwords: [OneTimePassword] = []
        var trusted: HostKey?
        var done: [(SSHPlace, ServerIdentity?)] = []

        func model(_ start: SSHModel.Start = .init(address: "studio.local", user: "alex"), saved: Bool = false,
                   network: NetworkSnapshot = .unknown) -> SSHModel {
            SSHModel(start, steps: .init(
                signIn: { [self] _ in
                    log.append("key")
                    if !keyAnswers.isEmpty { throw keyAnswers.removeFirst() }
                },
                addKey: { [self] _, password in
                    log.append("password")
                    passwords.append(password)
                    _ = password.take()
                    if let passwordAnswer { throw passwordAnswer }
                    return canWrite
                },
                identity: { [self] _ in
                    log.append("rex")
                    if let identityAnswer { throw identityAnswer }
                    return ServerIdentity(account: "alex")
                },
                startRex: { [self] _ in
                    log.append("start")
                    identityAnswer = nil
                    return true
                },
                trust: { [self] key, _ in trusted = key; log.append("trust") },
                trusted: { [self] _ in trusted }, command: { "the command for \($0.host)" }),
                network: { network }, isSaved: { _ in saved }, onDone: { [self] in done.append(($0, $1)) })
        }
    }

    @Test func fromAnAddressToTheComputersCard() async {
        let desk = Desk()
        desk.keyAnswers = [SSHFailure.hostKeyUnknown(Self.key), SSHSession.Refused(takesPasswords: true)]
        let model = desk.model()
        model.proceed()
        #expect(model.step == .working(.connecting))
        await model.task?.value
        #expect(model.step == .identify(Self.key, trusted: nil))
        #expect(desk.trusted == nil && desk.log == ["key"])
        model.trust()
        await model.task?.value
        #expect(desk.trusted == Self.key)
        #expect(model.step == .password(refused: false))
        model.signIn(password: "correct horse")
        await model.task?.value
        // The key is added with the password and proven by a sign-in of its own.
        #expect(desk.log == ["key", "trust", "key", "password", "key", "rex"])
        #expect(model.step == .done)
        #expect(desk.done.map(\.0) == [Self.place] && desk.done.first?.1?.account == "alex")
    }

    /// One tap offers it once; nothing here keeps it, and no text or dump of the model shows it.
    @Test func thePasswordIsGoneOnceItWasUsed() async {
        let desk = Desk()
        desk.keyAnswers = [SSHSession.Refused(takesPasswords: true)]
        desk.passwordAnswer = SSHSession.Refused(takesPasswords: true)
        let model = desk.model()
        model.proceed()
        await model.task?.value
        model.signIn(password: "correct horse")
        await model.task?.value
        #expect(model.step == .password(refused: true))
        #expect(desk.passwords.count == 1 && desk.passwords[0].isSpent)
        var dumped = ""
        dump(model, to: &dumped)
        dump(desk.passwords, to: &dumped)
        #expect(!dumped.contains("correct horse"))
        // Nothing happens again by itself, and an empty field sends nothing.
        model.signIn(password: "")
        #expect(desk.log == ["key", "password"] && model.step == .password(refused: true))
        // A cut sign-in asks again only from the start: the key first, then a password typed anew.
        desk.passwordAnswer = SSHFailure.signInCut
        model.signIn(password: "again")
        await model.task?.value
        #expect(model.step == .problem(ConnectionProblem(kind: .signInCut, detail: ConnectionFailure(SSHFailure.signInCut).detail)))
        desk.keyAnswers = [SSHSession.Refused(takesPasswords: true)]
        model.tryAgain()
        await model.task?.value
        #expect(model.step == .password(refused: false))
        #expect(desk.log == ["key", "password", "password", "key"])
    }

    @Test func whereNoPasswordHelpsTheKeysCommandShows() async {
        let desk = Desk()
        desk.keyAnswers = [SSHSession.Refused(takesPasswords: false), SSHSession.Refused(takesPasswords: true)]
        let model = desk.model()
        model.proceed()
        await model.task?.value
        #expect(model.step == .key(.noPasswords) && model.command == "the command for studio.local")
        // Not there yet: the page stays, whatever else the computer takes.
        model.tryAgain()
        await model.task?.value
        #expect(model.step == .key(.notAccepted))
        model.tryAgain()
        await model.task?.value
        #expect(model.step == .done && !desk.log.contains("password"))
    }

    @Test func aKeyThatCantBeWrittenOrIsNotTakenLeadsToItsCommand() async {
        for (canWrite, reason) in [(false, SSHModel.KeyReason.notWritten), (true, .refusedThere)] {
            let desk = Desk()
            desk.canWrite = canWrite
            desk.keyAnswers = [SSHSession.Refused(takesPasswords: true), SSHSession.Refused(takesPasswords: true)]
            let model = desk.model()
            model.proceed()
            await model.task?.value
            model.signIn(password: "x")
            await model.task?.value
            #expect(model.step == .key(reason))
            // Refused again, a key that is there still is: the page doesn't go back to adding it.
            desk.keyAnswers = [SSHSession.Refused(takesPasswords: true)]
            model.tryAgain()
            await model.task?.value
            #expect(model.step == .key(canWrite ? .refusedThere : .notAccepted))
            #expect(desk.done.isEmpty)
        }
        let desk = Desk()
        desk.keyAnswers = [SSHSession.Refused(takesPasswords: true)]
        let model = desk.model()
        model.proceed()
        await model.task?.value
        model.useKey()
        #expect(model.step == .key(.asked))
    }

    /// A changed identity: nothing goes on until the new one is trusted, and leaving trusts nothing.
    @Test func aChangedIdentityIsLookedAtFirst() async {
        let desk = Desk()
        desk.trusted = Self.key
        desk.keyAnswers = [SSHFailure.hostKeyChanged(Self.other)]
        let again = ServerConfig(name: "Studio", url: Self.place.url)
        let model = desk.model(.init(again: again))
        #expect(model.step == .working(.connecting) && model.name == "Studio")
        await model.task?.value
        #expect(model.step == .identify(Self.other, trusted: Self.key))
        model.tryAgain()
        model.signIn(password: "x")
        #expect(desk.log == ["key"] && desk.trusted == Self.key)
        model.trust()
        await model.task?.value
        #expect(desk.trusted == Self.other && model.step == .done && desk.log == ["key", "trust", "key", "rex"])
    }

    /// Rex is started only by the tap that says so.
    @Test func startRexIsTheTapsOwn() async {
        let desk = Desk()
        desk.identityAnswer = SSHFailure.rexStopped
        let model = desk.model()
        model.proceed()
        await model.task?.value
        guard case .problem(let problem) = model.step else { Issue.record("\(model.step)"); return }
        #expect(problem.kind == .rexStopped && !desk.log.contains("start"))
        #expect(PairingProblem.ssh(problem, name: "studio", url: Self.place.url).actions == [.startRex, .tryAgain])
        #expect(PairingProblem.ssh(ConnectionProblem(kind: .rexClosed, detail: ""), name: "studio", url: "").actions == [.tryAgain])
        model.startRex()
        #expect(model.step == .working(.startingRex))
        await model.task?.value
        #expect(model.step == .done && desk.log == ["key", "rex", "start", "rex"])

        let offline = Desk()
        let started = offline.model(.init(again: ServerConfig(name: "Studio", url: Self.place.url), startsRex: true))
        await started.task?.value
        #expect(offline.log == ["start", "rex"] && started.step == .done)
    }

    @Test func leavingDropsTheAnswer() async {
        let desk = Desk()
        let model = desk.model()
        model.proceed()
        let task = model.task
        model.back()
        await task?.value
        #expect(model.step == .form && desk.done.isEmpty)
        // Cancel stops what runs in the tap itself.
        model.proceed()
        let last = model.task
        model.cancel()
        #expect(last?.isCancelled == true)
        await last?.value
        #expect(desk.done.isEmpty)
    }

    @Test func theFormTakesWhatCanBeUsedAndOpensASavedComputer() {
        let desk = Desk()
        let model = desk.model(.init(address: "sam@studio.local:2222"))
        #expect(model.typed == SSHPlace(host: "studio.local", port: 2222, user: "sam"))
        model.user = "alex"
        #expect(model.typed?.user == "alex")
        model.user = "a b"
        #expect(model.typed == nil)
        model.proceed()
        #expect(model.step == .form)
        let saved = desk.model(saved: true)
        saved.proceed()
        #expect(saved.step == .done && desk.log.isEmpty)
    }

    /// No page offers to add a computer that nobody signed in to, and none names what can't be done.
    @Test func everyProblemHasWordsAndAWayOn() {
        for kind in ConnectionProblem.Kind.allCases {
            let p = PairingProblem.ssh(ConnectionProblem(kind: kind, detail: "d"), name: "studio", url: Self.place.url)
            #expect(p.actions.contains(.tryAgain) && !p.actions.contains(.addAnyway) && !p.actions.contains(.getTailscale), "\(kind)")
            #expect(!p.message.isEmpty)
        }
        // The card names the settings, from what the connection really says and in the demo.
        let refused = ConnectionProblem.classify(ConnectionFailure(SSHFailure.forwardingRefused), network: NetworkSnapshot(reachable: true, onPrivateNetwork: false))
        for problem in [refused, .simulated(.forwardingRefused)] {
            let p = PairingProblem.ssh(problem, name: "studio", url: Self.place.url)
            #expect(p.message.hasSuffix("These settings on studio decide it:"))
            #expect(p.detail == "sshd_config: AllowTcpForwarding, AllowStreamLocalForwarding, PermitOpen")
        }
        #expect(OfflineCopy.of(.notAnswering, server: "studio", address: Self.place.url).message == "It may be asleep, or SSH is off there.")
        #expect(SSHCards.passwordNote("studio").contains("~/.ssh/authorized_keys") && SSHCards.passwordNote("studio").contains("doesn't keep the password"))
        let there = SSHCards.keyNote(.refusedThere, name: "studio", user: "alex", address: "studio.local")
        #expect(there.contains("on the computer at studio.local as alex"))
        #expect(there.contains("has the key") && there.contains("look at its entry in ~/.ssh/authorized_keys") && !there.contains("adds"))
        // The removal names this device's own line, and none when it has no key.
        let stays = ServersPage.keyStays(on: "studio", lineEnd: "App-0a1b2c3d")
        #expect(stays.contains("~/.ssh/authorized_keys") && stays.contains("the line that ends in App-0a1b2c3d "))
        #expect(!ServersPage.keyStays(on: "studio", lineEnd: nil).contains("line"))
    }

    /// The page with the command names the one computer it is for, and says that others are safe.
    @Test func theKeysPageSaysOnWhichComputer() {
        for reason in [SSHModel.KeyReason.asked, .noPasswords, .notWritten, .notAccepted] {
            let note = SSHCards.keyNote(reason, name: "studio", user: "alex", address: "studio.local")
            #expect(note.contains("Run this on the computer at studio.local, signed in there as alex."), "\(reason)")
            #expect(note.contains("On any other computer it adds nothing."), "\(reason)")
        }
    }

    // MARK: A name that nobody answers to

    @Test func aNameNobodyAnswersToSaysSoAndOffersTheIPAddress() async throws {
        for (net, code) in [(false, URLError.Code.timedOut), (true, .timedOut), (false, .cannotFindHost)] {
            let desk = Desk()
            desk.keyAnswers = [SSHSession.NotReached(URLError(code))]
            let model = desk.model(network: NetworkSnapshot(reachable: true, onPrivateNetwork: net))
            model.proceed()
            await model.task?.value
            guard case .problem(let problem) = model.step else { Issue.record("\(model.step)"); return }
            #expect(problem.kind == .hostNotFound)
            let page = PairingProblem.ssh(problem, name: model.name, url: Self.place.url, typed: model.typedName)
            #expect(page.title == "Can't find studio.local")
            #expect(page.message.contains("IP address") && page.message.contains("Local Network"))
            #expect(page.actions == [.tryAgain])
        }
        // No name on the local network, so nothing about its permission.
        let far = PairingProblem.ssh(ConnectionProblem(kind: .hostNotFound, detail: ""), name: "x", url: "ssh://a@x.example", typed: "x.example")
        #expect(!far.message.contains("Local Network"))
    }

    /// An IP address, a computer that answered, one that is saved and a phone with no network keep their words.
    @Test func otherFailuresKeepTheirWords() async {
        let off = NetworkSnapshot(reachable: true, onPrivateNetwork: false)
        let refused = URLError(.cannotConnectToHost, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNREFUSED))])
        let saved = SSHModel.Start(again: ServerConfig(name: "Studio", url: Self.place.url))
        let named = SSHModel.Start(address: "studio.local", user: "alex")
        for (start, error, net, kind) in [
            (.init(address: "10.0.0.139", user: "alex"), URLError(.timedOut), off, .offPrivateNetwork),
            (.init(address: "fd00::7", user: "alex"), URLError(.timedOut), off, .offPrivateNetwork),
            (.init(address: "studio.tail1234.ts.net", user: "alex"), URLError(.timedOut), off, .offPrivateNetwork),
            (saved, URLError(.timedOut), off, .offPrivateNetwork), (named, refused, off, .notAnswering),
            (named, URLError(.timedOut), NetworkSnapshot(reachable: false, onPrivateNetwork: false), .noInternet),
        ] as [(SSHModel.Start, URLError, NetworkSnapshot, ConnectionProblem.Kind)] {
            let desk = Desk()
            desk.keyAnswers = [SSHSession.NotReached(error)]
            let model = desk.model(start, network: net)
            model.proceed()
            await model.task?.value
            guard case .problem(let problem) = model.step else { Issue.record("\(model.step)"); continue }
            #expect(problem.kind == kind, "\(start.address)")
        }
    }

    /// The computer was reached, and then it took too long: it was found.
    @Test func aTimeoutOnceItWasReachedIsNoMissingName() async {
        for atPassword in [true, false] {
            let desk = Desk()
            let model = desk.model(network: NetworkSnapshot(reachable: true, onPrivateNetwork: false))
            if atPassword { desk.keyAnswers = [SSHSession.Refused(takesPasswords: true)] }
            desk.passwordAnswer = URLError(.timedOut)
            desk.identityAnswer = URLError(.timedOut)
            model.proceed()
            await model.task?.value
            if atPassword {
                model.signIn(password: "x")
                await model.task?.value
            }
            guard case .problem(let problem) = model.step else { Issue.record("\(model.step)"); continue }
            #expect(problem.kind == .offPrivateNetwork)
        }
    }

    @Test func aMissingPermissionSaysWhereToTurnItOn() {
        let failure = ConnectionFailure(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, message: "",
                                        underlyingDomain: ConnectionFailure.localNetworkDomain, underlyingCode: 1)
        let problem = ConnectionProblem.classify(failure, network: NetworkSnapshot(reachable: true, onPrivateNetwork: false))
        #expect(problem.kind == .localNetworkOff && problem.kind.isDecisive)
        let page = PairingProblem.ssh(problem, name: "studio", url: Self.place.url, typed: "studio.local")
        #expect(page.message.contains("Settings → Privacy & Security → Local Network") && page.actions == [.tryAgain])
        #expect(OfflineAction.secondary(for: .localNetworkOff) == .openSettings)
    }

    /// VoiceOver says that the main button can't be used yet, here and on the Beacon's password card.
    @Test func anEmptyFieldDisablesTheMainButton() async throws {
        try #require(Hosted.setAccessibility(on: true), "the simulator's accessibility runtime")
        defer { _ = Hosted.setAccessibility(on: false) }
        let theme = ThemeStore.fallback, desk = Desk()
        desk.keyAnswers = [SSHSession.Refused(takesPasswords: true)]
        let empty = desk.model(.init()), typed = desk.model(), password = desk.model()
        password.proceed()
        await password.task?.value
        let beacon = PasswordCard(name: "studio", account: nil, wrong: false, onComputer: false, sending: false, theme: theme,
                                  onContinue: { _ in }, onTypeThere: {}, onNotNow: {})
        let pages: [(AnyView, String, Bool)] = [(AnyView(SSHCards(model: empty, theme: theme) {}), "Continue", false),
                                                (AnyView(SSHCards(model: typed, theme: theme) {}), "Continue", true),
                                                (AnyView(SSHCards(model: password, theme: theme) {}), "Sign In", false),
                                                (AnyView(beacon), "Continue", false)]
        for (page, title, usable) in pages {
            let window = Hosted.window(page)
            defer { window.isHidden = true }
            let button = try await Hosted.eventually {
                Hosted.accessibilityElements(in: window).first { $0.accessibilityLabel == title && $0.accessibilityTraits.contains(.button) }
            }
            #expect(button.accessibilityTraits.contains(.notEnabled) != usable, "\(title) \(usable)")
        }
    }

    // MARK: In the app

    private func app(_ keychain: PushGatewayTests.KeychainRecorder) -> AppModel {
        let name = "SSHAddTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return AppModel(prefs: Prefs(defaults: defaults), connect: false, ssh: SSHAccess(keychain: keychain.calls))
    }

    /// The same running server found another way is not added twice.
    @Test func theSameServerIsNotAddedTwice() throws {
        let app = app(.init())
        #expect(app.addServer(ServerConfig(name: "Studio", url: "https://studio-rex.tail1234.ts.net")))
        #expect(app.addServer(ServerConfig(name: "Attic", url: "ssh://alex@attic.local")))
        app.servers[0].capabilities.status(instance: "one", hostID: "h")
        app.servers[1].capabilities.status(instance: "two", hostID: "h")
        let ssh = try #require(URL(string: Self.place.url)), web = try #require(URL(string: "https://x-rex.tail1234.ts.net"))
        #expect(app.sameServer(ServerIdentity(instance: "one"), at: ssh)?.name == "Studio")
        #expect(app.sameServer(ServerIdentity(instance: "two"), at: web)?.name == "Attic")
        // Two https addresses of one server stay the person's own choice, as before.
        #expect(app.sameServer(ServerIdentity(instance: "one"), at: web) == nil)
        #expect(app.sameServer(ServerIdentity(instance: "three"), at: ssh) == nil)
        #expect(app.sameServer(ServerIdentity(), at: ssh) == nil)
        // The card says so, and Open leads to it.
        var opened: [String] = [], added = 0
        let pairing = PairingModel(servers: { app.prefs.servers }, probe: { _ in .reachable(nil) }, onExisting: { opened.append($0.name) },
                                   onAdd: { _ in added += 1 }, same: { app.sameServer($0, at: $1) })
        pairing.found(ssh, ServerIdentity(instance: "one"))
        #expect(pairing.step == .already(app.prefs.servers[0]))
        pairing.add()
        #expect(added == 0)
        pairing.open(app.prefs.servers[0])
        #expect(opened == ["Studio"] && pairing.isFinished)
    }

    @Test func aNameTypedWithTheAddressIsTheComputers() throws {
        let url = try #require(URL(string: Self.place.url))
        for (typed, name) in [(" Office Mac ", "Office Mac"), (" ", "studio"), ("", "studio")] {
            var added: [String] = []
            let pairing = PairingModel(servers: { [] }, probe: { _ in .reachable(nil) }, onExisting: { _ in }, onAdd: { added.append($0.name) })
            pairing.found(url, nil, name: typed)
            #expect(pairing.name == name)
            pairing.add()
            #expect(added == [name])
        }
    }

    /// The same server is saved in another window while its card shows here.
    @Test func theSameServerIsLookedForAgainWhenItIsAdded() throws {
        var saved: ServerConfig?, added = 0
        let pairing = PairingModel(servers: { [] }, probe: { _ in .reachable(nil) }, onExisting: { _ in }, onAdd: { _ in added += 1 },
                                   same: { identity, _ in identity.instance == "one" ? saved : nil })
        let url = try #require(URL(string: Self.place.url))
        pairing.found(url, ServerIdentity(instance: "one"))
        #expect(pairing.step == .found(url, ServerIdentity(instance: "one")))
        let other = ServerConfig(name: "Studio", url: "https://studio-rex.tail1234.ts.net")
        saved = other
        pairing.add()
        #expect(pairing.step == .already(other) && added == 0)
    }

    /// Another window's setup ends, or a computer is removed: what this one has trusted stays until
    /// it ends too.
    @Test func aSetupInOneWindowSurvivesTheEndOfAnother() async throws {
        let app = app(.init()), desk = Desk(), memory = app.ssh.memory
        let mine = desk.model(), other = desk.model(.init(address: "attic.local", user: "alex"))
        for setup in [mine, other] {
            app.ssh.began(setup)
            setup.proceed()
            await setup.task?.value
        }
        try memory.trust(Self.key, host: "studio.local", port: 22)
        try memory.trust(Self.key, host: "attic.local", port: 22)
        app.ssh.ended(other)
        app.forgetUnsavedSSH()
        #expect(memory.trustedKey(host: "studio.local", port: 22) == Self.key)
        #expect(memory.trustedKey(host: "attic.local", port: 22) == nil)
        app.ssh.ended(mine)
        app.forgetUnsavedSSH()
        #expect(memory.trustedKey(host: "studio.local", port: 22) == nil)
    }

    /// The window closes with the pages open: what runs there stops, and nothing is kept of it.
    @Test func aSetupEndsWithItsWindow() async throws {
        let app = app(.init()), desk = Desk(), setup = desk.model(), memory = app.ssh.memory
        let two = WindowModel(app: app, later: true)
        two.rooted = true
        app.windowList.join(two)
        app.ssh.began(setup)
        two.sshSetup = setup
        setup.proceed()
        await setup.task?.value
        try memory.trust(Self.key, host: "studio.local", port: 22)
        app.windowList.sceneGone(two)
        #expect(two.closed && app.ssh.setups.isEmpty)
        #expect(memory.trustedKey(host: "studio.local", port: 22) == nil)
    }

    @Test func removingAComputerForgetsWhatIsKeptOfIt() throws {
        let keychain = PushGatewayTests.KeychainRecorder()
        let app = app(keychain)
        let attic = SSHPlace(host: "attic.local", user: "alex")
        for place in [Self.place, attic] {
            #expect(app.addServer(ServerConfig(name: place.name, url: place.url)))
            try app.ssh.memory.trust(Self.key, host: place.host, port: place.port)
            try app.ssh.memory.offered(place, .refused)
        }
        app.prefs.servers.removeAll { $0.ssh == Self.place }
        app.rebuildServers()
        let next = SSHAccess(keychain: keychain.calls).memory
        #expect(next.trustedKey(host: "studio.local", port: 22) == nil)
        #expect(try next.signInStop(Self.place) == nil)
        #expect(next.trustedKey(host: "attic.local", port: 22) == Self.key)
        #expect(try next.signInStop(attic) == .signInRefused)
    }
}
