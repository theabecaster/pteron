import CryptoKit
import Foundation
import Observation
import Synchronization
import Testing
@testable import Pteron

/// Pairing: one tap answers one commitment, nothing is stored before the person says yes, and what the setup
/// shows holds nothing that came from a computer.
@MainActor
struct RootSetupTests {
    private func reach(_ setup: RootSetup, _ w: RootWorld, _ condition: (RootSetup.Phase) -> Bool) async {
        #expect(await eventually { condition(setup.phase) }, "\(setup.phase)")
        w.now += .seconds(1)
    }

    /// To the digits, with Face ID passed.
    private func digits(_ w: RootWorld, _ setup: RootSetup) async throws -> String {
        w.computer.startPairing()
        w.keys.answers = [.success(())]
        setup.start()
        await reach(setup, w) { if case .digits = $0 { true } else { false } }
        guard case .digits(let code) = setup.phase else { throw RootSignFailure.cancelled }
        return code
    }

    private func isAbout(_ p: RootSetup.Phase) -> Bool { if case .about = p { true } else { false } }

    @Test func aWholePairingApprovesAfterwards() async throws {
        let w = RootWorld(), setup = w.setup()
        #expect(setup.phase == .about(problem: nil))
        let code = try await digits(w, setup)
        #expect(code.count == 9 && w.computer.isConfirmed && w.center.pairings[w.id] == nil)
        w.computer.type(code)
        await reach(setup, w) { $0 == .question(code) }
        #expect(w.center.pairings[w.id] == nil, "nothing is stored before the person's yes")
        setup.yes()
        #expect(setup.phase == .paired(problem: nil))
        // The name the computer gave, which the digits vouch for.
        #expect(w.center.name(w.id, own: "Home") == "studio" && w.center.pairings[w.id]?.owner == RootFixture.owner)

        let look = await w.look()
        w.keys.answers = [.success(())]
        look.approve()
        await look.work?.value
        #expect(look.phase == .ended(.running))
    }

    /// Neither key nor random number exists before the computer has committed itself.
    @Test func theKeysAreMadeAfterTheCommitment() async throws {
        let w = RootWorld(), setup = w.setup()
        var asked = 0
        w.computer.onMessage = { message in
            guard case .pair = message else { return }
            asked += 1
            #expect(setup.phase == .waiting && w.keys.made == 0 && w.computer.heard.allSatisfy { $0.bytes == RootMessage.pair.bytes })
            if asked == 5 { w.computer.startPairing() }
        }
        setup.start()
        await reach(setup, w) { if case .confirming = $0 { true } else { false } }
        #expect(w.keys.made == 1 && asked == 5)
    }

    /// Hazard 9: a carrier that breaks off and starts again gets nothing without a tap.
    @Test func oneTapAnswersOneCommitment() async throws {
        let w = RootWorld(), setup = w.setup()
        w.computer.startPairing()
        w.computer.codes = ["", "timed_out"]
        setup.start()
        await reach(setup, w, isAbout)
        #expect(setup.phase == .about(problem: RootSetupCopy.broke, another: true))
        let heard = w.computer.heard.count
        w.computer.startPairing()
        await w.quiet()
        #expect(w.computer.heard.count == heard && w.keys.made == 1)
        // A tap: another try, with other keys.
        _ = try await digits(w, setup)
        #expect(w.keys.made == 2)
        let replies = w.computer.heard.compactMap { if case .reply(let r) = $0 { r } else { nil } }
        #expect(Set(replies).count == 2)
    }

    @Test func anOfferThatWasntCommittedToIsRefused() async throws {
        let w = RootWorld(), setup = w.setup(), other = RootStandIn()
        w.computer.startPairing()
        other.startPairing()
        w.computer.forges = { message, answer in if case .reply = message { other.offer ?? Data() } else { answer } }
        setup.start()
        await reach(setup, w, isAbout)
        #expect(setup.phase == .about(problem: RootSetupCopy.other, another: true) && w.keys.proofs.isEmpty)
    }

    /// While any setup is on screen no push shows, whoever sent it and whatever it calls itself.
    @Test func noNotificationComesOverTheSetup() {
        let w = RootWorld(), setup = w.setup(), other = w.setup()
        #expect(!w.center.isSettingUp)
        setup.opened()
        setup.opened()
        other.opened()
        setup.close()
        setup.close()
        #expect(w.center.isSettingUp)
        for test in [true, false] { #expect(PushPresentation.options(test: test, local: false, settingUp: w.center.isSettingUp) == []) }
        #expect(PushPresentation.options(test: false, local: true, settingUp: true) == [.list])
        other.close()
        #expect(!w.center.isSettingUp && PushPresentation.options(test: true, local: false, settingUp: false).contains(.banner))
    }

    @Test func fiveTriesInTenMinutes() async throws {
        let w = RootWorld(), setup = w.setup()
        for _ in 0..<5 {
            w.computer.codes = ["not_allowed"]
            setup.start()
            await reach(setup, w, isAbout)
            #expect(setup.phase == .about(problem: RootSetupCopy.otherPhone, another: true))
        }
        // Another screen doesn't start the count again.
        let again = w.setup(), heard = w.computer.heard.count
        again.start()
        #expect(again.phase == .about(problem: RootSetupCopy.tooMany) && w.computer.heard.count == heard)
        w.now += .seconds(600)
        again.start()
        #expect(again.phase == .waiting)
        again.close()
    }

    @Test func fiveMinutesEndIt() async throws {
        let w = RootWorld(), setup = w.setup(), start = w.now
        setup.start()
        await reach(setup, w, isAbout)
        #expect(setup.phase == .about(problem: RootSetupCopy.silent("Studio"), another: true) && w.now - start < .seconds(310) && w.now - start >= .seconds(300))
        // And again once it answered, with nobody typing.
        _ = try await digits(w, setup)
        await reach(setup, w, isAbout)
        #expect(setup.phase == .about(problem: RootSetupCopy.unheard("Studio")) && w.center.pairings[w.id] == nil)
    }

    /// The computer says once that it is paired. That word is enough, and a lost one stores nothing.
    @Test func theComputersWordComesOnce() async throws {
        let w = RootWorld(), setup = w.setup(), code = try await digits(w, setup)
        var words = 0
        w.computer.onMessage = { if case .isPaired = $0, words == 1 { w.computer.codes = ["nothing_waits"] } }
        w.computer.forges = { message, answer in
            if case .isPaired = message, !answer.isEmpty { words += 1 }
            return answer
        }
        w.computer.type(code)
        await reach(setup, w) { $0 == .question(code) }
        let heard = w.computer.heard.count
        await w.quiet()
        #expect(words == 1 && w.computer.heard.count == heard, "nothing is asked after it")
        setup.yes()
        #expect(w.center.pairings[w.id] != nil)

        let lost = RootWorld(), other = lost.setup(), digits = try await digits(lost, other)
        lost.computer.losesAnswers = true
        lost.computer.type(digits)
        var gone = false
        lost.computer.onMessage = { _ in if gone { lost.computer.codes = ["nothing_waits"] } else { gone = true } }
        let began = lost.now
        await reach(other, lost, isAbout)
        #expect(other.phase == .about(problem: RootSetupCopy.lost("Studio")) && lost.center.pairings[lost.id] == nil)
        #expect(lost.now - began < .seconds(30), "said at once, not after five minutes")
    }

    @Test func onlyWhatLeftCanGetLost() {
        #expect(RootReply(.failure(HelperFailure(code: "disconnected", message: "", neverSent: true))) == .unsent)
        for code in ["timed_out", "disconnected", ""] { #expect(RootCenter.mayBeLost(RootReply(.failure(HelperFailure(code: code, message: ""))))) }
        for reply in [RootReply.unsent, .failed("nothing_waits"), .failed("busy"), .message(Data())] { #expect(!RootCenter.mayBeLost(reply)) }
    }

    /// Beacon couldn't note this phone and passed nothing on: the attempt is over, the old pairing stays, and
    /// the next attempt has keys of its own.
    @Test func whatBeaconCouldntSaveStartsOver() async throws {
        let w = RootWorld()
        try await w.paired()
        let old = w.center.pairings[w.id], setup = w.setup()
        w.computer.onMessage = { if case .confirm = $0 { w.computer.codes = ["not_saved"] } }
        w.computer.startPairing()
        w.keys.answers = [.success(())]
        setup.start()
        await reach(setup, w, isAbout)
        #expect(setup.phase == .about(problem: RootSetupCopy.broke, another: true) && w.center.pairings[w.id] == old)
        #expect(w.computer.heard.filter { if case .confirm = $0 { true } else { false } }.count == 1)
        let made = w.keys.made
        w.computer.onMessage = nil
        w.computer.startPairing()
        _ = try await digits(w, setup)
        #expect(w.keys.made == made + 1)
        setup.close()
    }

    @Test func theOldPairingStaysUntilTheNewOneIsComplete() async throws {
        let w = RootWorld()
        try await w.paired()
        let old = try #require(w.center.pairings[w.id]), setup = w.setup()
        #expect(setup.phase == .paired(problem: nil))
        let code = try await digits(w, setup)
        #expect(w.center.pairings[w.id] == old)
        w.computer.type(code)
        await reach(setup, w) { $0 == .question(code) }
        #expect(w.center.pairings[w.id] == old)
        setup.no()
        #expect(setup.phase == .refused && w.center.pairings[w.id] == old)
        setup.start()
        setup.close()
        #expect(w.center.pairings[w.id] == old)
    }

    /// A word that only says "paired" is not enough: it must be this computer's, about this pairing.
    @Test func aFalsePairedAsksNothing() async throws {
        let w = RootWorld(), setup = w.setup(), stranger = P256.KeyAgreement.PrivateKey(), computer = w.computer
        _ = try await digits(w, setup)
        var phone: RootKeyPair?
        for case .reply(let r) in computer.heard {
            phone = RootKeyPair(approve: Data(), read: Data(), approvePublic: r.dropFirst().prefix(65), readPublic: r.dropFirst(66).prefix(65))
        }
        let read = try #require(phone)
        var forged = 0
        computer.forges = { message, answer in
            guard case .isPaired = message else { return answer }
            forged += 1
            return forged.isMultiple(of: 2) ? computer.seal([1, 3], .paired, about: Data(count: 32), to: read)
                : computer.seal([1, 3], .paired, about: Data(count: 32), to: read, from: stranger)
        }
        #expect(await eventually { forged > 2 })
        if case .question = setup.phase { Issue.record("asked") }
        setup.yes()
        #expect(w.center.pairings[w.id] == nil)
        setup.close()
    }

    @Test func aTapAsTheQuestionAppearsSaysNothing() async throws {
        let w = RootWorld(), setup = w.setup(), code = try await digits(w, setup)
        w.computer.type(code)
        #expect(await eventually { setup.phase == .question(code) })
        setup.yes()
        setup.no()
        #expect(setup.phase == .question(code) && w.center.pairings[w.id] == nil)
    }

    @Test func faceIDCanBeAskedAgainForTheSamePairing() async throws {
        let w = RootWorld(), setup = w.setup()
        w.computer.startPairing()
        w.keys.answers = [.failure(.cancelled)]
        setup.start()
        await reach(setup, w) { $0 == .confirming(isAsking: false, problem: nil) && w.keys.proofs.count == 1 }
        // Leaving takes the question down and leaves the attempt.
        setup.confirm()
        await reach(setup, w) { $0 == .confirming(isAsking: true, problem: nil) }
        setup.left()
        w.keys.answer(.success(()))
        await w.quiet()
        #expect(setup.phase == .confirming(isAsking: false, problem: nil) && !w.computer.isConfirmed)
        w.now += .seconds(1)
        w.keys.answers = [.success(())]
        setup.confirm()
        await reach(setup, w) { if case .digits = $0 { true } else { false } }
        #expect(w.keys.made == 1 && w.computer.isConfirmed)
        setup.close()
    }

    @Test func aComputerWhoseNotificationsAreOffIsNotPaired() async throws {
        let w = RootWorld(), setup = w.setup()
        w.isOff = true
        #expect(setup.notificationsAreOff)
        setup.start()
        await w.quiet()
        #expect(setup.phase == .about(problem: nil) && w.computer.heard.isEmpty)
        w.isOff = false
        setup.start()
        #expect(!setup.notificationsAreOff && setup.phase == .waiting)
        setup.close()
    }

    /// Nothing but Face ID or Touch ID can approve, so the person hears of it before anything is run at the computer.
    @Test func aPhoneWithoutFaceIDIsNotPaired() async throws {
        for (biometry, words) in [(LockMethod.passcode(), "Set up Face ID on this \(DeviceWord.current) first."), (.none, "Set up Face ID on this \(DeviceWord.current) first."),
                                  (.passcode(refused: "Face ID"), "Face ID is off for Pteron. Turn it on in iOS Settings first.")] {
            let w = RootWorld()
            w.biometry = biometry
            let setup = w.setup()
            #expect(setup.first == words)
            setup.start()
            await w.quiet()
            #expect(setup.phase == .about(problem: nil) && w.computer.heard.isEmpty && w.keys.made == 0)
            // Back from iOS Settings.
            w.biometry = .faceID
            setup.looked()
            #expect(setup.first == nil)
            // Gone again while the page was up.
            w.biometry = biometry
            setup.start()
            #expect(setup.first == words && setup.phase == .about(problem: nil))
            w.biometry = .touchID
            setup.start()
            #expect(setup.phase == .waiting)
            setup.close()
        }
    }

    @Test func forgetDeletesTheKeys() async throws {
        let folder = URL.temporaryDirectory.appending(path: "root-\(UUID().uuidString)"), file = folder.appending(path: "pairings.json")
        defer { try? FileManager.default.removeItem(at: folder) }
        let w = RootWorld(file: file)
        try await w.paired()
        let kept = try #require(w.center.pairings[w.id])
        #expect(RootPairings(file: file)[w.id] == kept)
        #expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        let setup = w.setup()
        setup.forget()
        #expect(setup.phase == .about(problem: nil) && RootPairings(file: file)[w.id] == nil)
        #expect(try !Data(contentsOf: file).contains(kept.keys.approve.base64EncodedData()))
        // A computer that was removed from the app.
        try await w.paired()
        w.center.serverRemoved(w.id)
        #expect(RootPairings(file: file)[w.id] == nil)
    }

    /// The first look, which reads the file, changes nothing that a view observes. A new pairing does.
    @Test func aNewPairingIsSeenByWhoLooked() async throws {
        let w = RootWorld(), pairing = w.computer.pair(try await w.keys.make())
        let changed = Mutex(0)
        withObservationTracking { _ = w.center.pairings[w.id] } onChange: { changed.withLock { $0 += 1 } }
        #expect(w.center.pairings[w.id] == nil && changed.withLock { $0 } == 0)
        try w.center.pairings.put(w.id, pairing)
        #expect(changed.withLock { $0 } == 1 && w.center.pairings[w.id] == pairing)
    }

    /// A file that can't be read now is not an empty one.
    @Test func nothingIsWrittenOverWhatCantBeRead() async throws {
        let folder = URL.temporaryDirectory.appending(path: "root-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "pairings.json"), w = RootWorld(file: file)
        try await w.paired()
        let kept = try Data(contentsOf: file)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        let pairings = RootPairings(file: file), other = w.computer.pair(try await w.keys.make())
        #expect(throws: (any Error).self) { try pairings.put(UUID(), other) }
        #expect(pairings[w.id] == nil)
        // The phone was unlocked: it is all there.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try Data(contentsOf: file) == kept && pairings[w.id] == w.center.pairings[w.id])
    }

    // MARK: The lines

    /// Hazard 8. The line is the root program's own, letter for letter, and a hostile status changes nothing.
    @Test func theSetupLineIsTheFixedOne() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("Root/setup.txt"), encoding: .utf8).trimmingCharacters(in: .newlines)
        for arch in RootArch.allCases {
            let hash = String(repeating: "0f", count: 32), line = RootProgram.install(arch, hash: hash)
            #expect(line == text.replacingOccurrences(of: "<sha256>", with: hash).replacingOccurrences(of: "<arch>", with: arch.rawValue))
            #expect(RootProgram.download(arch).hasSuffix("/root-v1.0.0/pteron-root-\(arch.rawValue)") && !line.contains("\n"))
        }
        #expect(RootProgram.pair == "sudo /opt/pteron-root/bin/pteron-root pair")
        // The program's own words, once its source is in this tree.
        if let source = try? String(contentsOf: root.appendingPathComponent("Root/src/setup.rs"), encoding: .utf8) {
            #expect(source.contains("\"\(RootProgram.pair)\"") && source.contains("No other iPhone was paired."))
        }
        for status in ["x86_64; rm -rf /", "X86_64", "armv7l", "", "x86_64\n"] { #expect(RootArch(rawValue: status) == nil) }
        // The computer's own name is in the titles alone.
        let w = RootWorld(), named = RootSetup(id: w.id, computer: "$(evil)", arch: .arm, hashes: [.arm: "aa"], center: w.center, isInFront: { true })
        #expect(named.lines?.install == RootProgram.install(.arm, hash: "aa") && named.lines?.download == RootProgram.download(.arm))
    }

    /// A program older than `RootVersion.oldest` is refused every command, so the one that the setup installs
    /// must not be. `Root/Cargo.toml` says which one that is; without it in this tree, the download's name does.
    @Test func theProgramThatIsInstalledIsNotTooOld() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let cargo = try? String(contentsOf: root.appendingPathComponent("Root/Cargo.toml"), encoding: .utf8)
        let line = cargo.map { $0.split(separator: "\n").first { $0.hasPrefix("version = ") }.map(String.init) ?? "" }
        let version = line.map { $0.split(separator: "\"").dropFirst().first.map(String.init) ?? "" } ?? RootProgram.version
        #expect(version == RootProgram.version)
        let parts = version.split(separator: ".").compactMap { UInt16($0) }
        try #require(parts.count == 3, "\(version)")
        #expect(RootVersion(major: parts[0], minor: parts[1], patch: parts[2]) >= RootVersion.oldest)
    }

    /// Root never takes the passcode, so no phone may read that it does, also one with no face or finger set up.
    @Test func thePasscodeIsNeverNamed() {
        #expect([.faceID, .touchID, .opticID, .none].map(LockMethod.biometryName) == ["Face ID", "Touch ID", "Optic ID", "Face ID"])
        #expect(LockMethod.biometryName() != "Passcode")
        let setup = RootSetup(id: UUID(), computer: "Studio", arch: .x86, center: RootWorld().center, isInFront: { true })
        #expect(setup.methodName == LockMethod.biometryName())
    }

    /// Both programs are published together, and a hash is a whole one.
    @Test func thePublishedHashesAreWholeOrNone() throws {
        #expect(RootProgram.hashes.isEmpty || Set(RootProgram.hashes.keys) == Set(RootArch.allCases))
        for hash in RootProgram.hashes.values { #expect(hash.count == 64 && hash.allSatisfy { "0123456789abcdef".contains($0) }) }
        // iOS shows this to everybody who turns on Require Face ID, so it names root commands from then on only.
        let why = try #require(Bundle.main.object(forInfoDictionaryKey: "NSFaceIDUsageDescription") as? String)
        #expect(why.contains("root command") == !RootProgram.hashes.isEmpty, "add: and each time you approve a root command for a computer")
        // Without one there is nothing to run, and Continue starts nothing.
        let w = RootWorld(), setup = RootSetup(id: w.id, computer: "Studio", arch: .x86, hashes: [:], center: w.center, isInFront: { true })
        setup.start()
        #expect(setup.lines == nil && setup.phase == .about(problem: nil))
    }
}
