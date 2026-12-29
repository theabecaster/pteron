import CryptoKit
import Foundation
import Testing
@testable import Pteron

/// `Root/fixtures`: what each side's code made, read by the other side's tests. Byte for byte those of the
/// root program.
struct RootFixture {
    let all: [String: String]

    init(_ name: String) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        all = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: root.appendingPathComponent("Root/fixtures/\(name).json")))
    }

    subscript(_ key: String) -> Data {
        guard let hex = all[key] else { return Data() }
        return Data(stride(from: 0, to: hex.count, by: 2).map { at in
            let start = hex.index(hex.startIndex, offsetBy: at)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16) ?? 0
        })
    }

    static let owner = RootOwner(computer: Data(0..<16), uid: 1000, account: "sam")
}

struct RootWireTests {
    static let both = ["swift", "rust"]

    /// Opens as the phone does.
    private func open(_ f: RootFixture, _ name: String, _ kind: RootWire.Kind, about: Data, owner: RootOwner = RootFixture.owner) throws -> Data {
        let key = try P256.KeyAgreement.PrivateKey(rawRepresentation: f["read_private"])
        let sealed = f[name]
        #expect(RootWire.sealedSizes.contains(sealed.count))
        var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: RootWire.suite, info: RootWire.info(kind, owner),
                                           encapsulatedKey: sealed.prefix(RootWire.publicKeySize),
                                           authenticatedBy: P256.KeyAgreement.PublicKey(x963Representation: f["computer_key"]))
        return try RootWire.unpadded(recipient.open(sealed.dropFirst(RootWire.publicKeySize), authenticating: about))
    }

    @Test(arguments: both) func aSealedRequestIsReadToTheLastByte(_ name: String) throws {
        let f = try RootFixture(name)
        let message = try open(f, "sealed_request", .request, about: f["question"])
        #expect(message == f["asked"])
        let asked = try RootAsked(message), request = asked.request
        #expect(asked.seconds == 75)
        #expect(request.bytes == f["request"] && request.identity == f["identity"])
        #expect(request.owner == RootFixture.owner && request.version == RootVersion(major: 1, minor: 2, patch: 3))
        #expect(request.id == Data(32..<64))
        #expect(request.file == "/usr/bin/apt-get" && request.line == "apt-get install -y ripgrep")
        #expect(RootWire.approval(request.identity) == f["signed_approval"])
    }

    @Test(arguments: both) func wordsAreReadForWhatTheyWereSealedFor(_ name: String) throws {
        let f = try RootFixture(name)
        #expect(try RootWord(open(f, "sealed_started", .word, about: f["identity"]), .word) == .started)
        #expect(try RootWord(open(f, "sealed_not_run", .word, about: f["identity"]), .word) == .notRun)
        #expect(try RootWord(open(f, "sealed_paired", .paired, about: f["exchange"]), .paired) == .paired)
        #expect(throws: RootWireError.word) { try RootWord(f["word_paired"], .word) }
        #expect(throws: RootWireError.word) { try RootWord(f["word_started"], .paired) }
        #expect(throws: RootWireError.word) { try RootWord(Data([1, 4]), .word) }
        #expect(throws: RootWireError.unknown) { try RootWord(Data([2, 1]), .word) }
        #expect(throws: RootWireError.length) { try RootWord(Data([1, 1, 0]), .word) }
    }

    @Test(arguments: both) func aSealOpensOnlyForWhatItWasMadeFor(_ name: String) throws {
        let f = try RootFixture(name), o = RootFixture.owner
        #expect(throws: (any Error).self) { try open(f, "sealed_started", .request, about: f["identity"]) }
        #expect(throws: (any Error).self) { try open(f, "sealed_started", .word, about: f["question"]) }
        #expect(throws: (any Error).self) { try open(f, "sealed_request", .word, about: f["question"]) }
        for other in [RootOwner(computer: Data(1..<17), uid: o.uid, account: o.account), RootOwner(computer: o.computer, uid: 1001, account: o.account),
                      RootOwner(computer: o.computer, uid: o.uid, account: "sama")] {
            #expect(throws: (any Error).self) { try open(f, "sealed_request", .request, about: f["question"], owner: other) }
        }
        #expect(RootWire.info(.request, o) == f["info_request"] && RootWire.info(.word, o) == f["info_word"] && RootWire.info(.paired, o) == f["info_paired"])
    }

    @Test(arguments: both) func aPairingComesOutTheSameOnBothSides(_ name: String) throws {
        let f = try RootFixture(name), offer = try RootOffer(f["offer"])
        #expect(offer.name == "studio" && offer.owner == RootFixture.owner && offer.key == f["computer_key"])
        #expect(offer.commitment == f["commitment"])
        let reply = RootMessage.reply(approve: f["approve_key"], read: f["read_key"], random: f["reply"].suffix(32))
        #expect(reply == f["reply"])
        let exchange = offer.exchange(reply)
        #expect(exchange == f["exchange"] && RootWire.code(exchange) == f.all["code"])
        #expect(RootWire.pairing(exchange) == f["signed_pairing"])
        #expect(RootWire.code(Data(count: 32)) == "0000 0000")
    }

    @Test(arguments: both) func whatThePhoneSendsIsWhatTheComputerReads(_ name: String) throws {
        let f = try RootFixture(name)
        #expect(RootMessage.ask(about: f["question"]).bytes == f["phone_ask"])
        #expect(RootMessage.deny(identity: f["identity"]).bytes == f["phone_deny"])
        #expect(RootMessage.approve(identity: f["identity"], signature: f["phone_approve"].suffix(64)).bytes == f["phone_approve"])
        #expect(RootMessage.pair.bytes == f["phone_pair"] && RootMessage.isPaired.bytes == f["phone_is_paired"])
        #expect(RootMessage.reply(f["reply"]).bytes == f["phone_reply"])
        #expect(RootMessage.confirm(signature: f["phone_confirm"].suffix(64)).bytes == f["phone_confirm"])
        // The signatures in there are over the bytes this app signs.
        let key = try P256.Signing.PublicKey(x963Representation: f["approve_key"])
        let approval = try P256.Signing.ECDSASignature(rawRepresentation: f["phone_approve"].suffix(64))
        #expect(key.isValidSignature(approval, for: RootWire.approval(f["identity"])))
        let confirmation = try P256.Signing.ECDSASignature(rawRepresentation: f["phone_confirm"].suffix(64))
        #expect(key.isValidSignature(confirmation, for: RootWire.pairing(f["exchange"])))
    }

    @Test func whatEveryReaderMustRefuseIsRefused() throws {
        let f = try RootFixture("refused")
        #expect(f.all.count == 24)
        for name in f.all.keys.sorted() {
            #expect(throws: RootWireError.self, "\(name)") { try RootAsked(f[name]) }
        }
    }

    /// A byte more, a byte less, or cut anywhere: nothing is read, and nothing crashes.
    @Test func nothingShortOrLongIsRead() throws {
        let f = try RootFixture("rust")
        for (name, read) in [("asked", { _ = try RootAsked($0) }), ("offer", { _ = try RootOffer($0) })] as [(String, (Data) throws -> Void)] {
            for count in 0..<f[name].count { #expect(throws: RootWireError.self) { try read(f[name].prefix(count)) } }
            #expect(throws: RootWireError.self) { try read(f[name] + [0]) }
        }
        var other = f["asked"]
        other[2 + 1 + 6 + 1] = 2
        #expect(throws: RootWireError.unknown) { try RootAsked(other) }
    }

    @Test func thePaddingIsExact() throws {
        let f = try RootFixture("rust"), padded = f["padded_asked"]
        #expect(try RootWire.unpadded(padded) == f["asked"])
        #expect(throws: RootWireError.padding) { try RootWire.unpadded(padded + Data(count: 1024)) }
        #expect(throws: RootWireError.padding) { try RootWire.unpadded(padded.dropLast()) }
        #expect(throws: RootWireError.padding) { try RootWire.unpadded(padded.dropLast() + [1]) }
        #expect(throws: RootWireError.length) { try RootWire.unpadded(Data([255, 255, 255, 255]) + Data(count: 1020)) }
    }

    @Test func theCarriedFormIsTheOneExactForm() {
        for count in 0..<40 {
            let data = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 * 73 + 250) }), text = RootMessage.written(data)
            #expect(RootMessage.read(text) == data && !text.contains("="))
        }
        #expect(RootMessage.read("AQE=") == nil && RootMessage.read("+/+/") == nil && RootMessage.read("AQ E") == nil)
        // The last letter holds bits that no byte takes.
        #expect(RootMessage.read("AQF") == nil && RootMessage.read("A") == nil && RootMessage.read("AQE\n") == nil)
    }
}

struct RootCommandTests {
    private func request(_ line: String, file: String? = nil) throws -> RootRequest {
        let words = line.split(separator: " ").map(String.init)
        return try RootRequest(RootFixture.request(words, file: file ?? "/usr/bin/\(words[0])"))
    }

    @Test(arguments: [
        ("apt-get update", "Gets the newest list of packages. Installs nothing."),
        ("apt-get install -y ripgrep", "Installs or updates ripgrep."),
        ("apt-get -q install jq:arm64=1.7.1-3 fd-find -y", "Installs or updates jq for arm64 (version 1.7.1-3) and fd-find."),
        ("apt-get install -y --no-install-recommends g++", "Installs or updates g++. Leaves out what they only recommend."),
        ("apt-get remove -y libc6:i386", "Removes libc6 for i386, and what needs it."),
        ("apt-get install -y a1 b1 c1 d1 e1 f1", "Installs or updates 6 packages."),
        ("apt-get upgrade -y", "Updates the installed packages."),
        ("apt-get remove -y nginx", "Removes nginx, and what needs it."),
        ("apt-get remove nginx curl -y", "Removes nginx and curl, and what needs them."),
        ("apt-get autoremove -y", "Removes packages that came with others and aren't needed any more."),
        ("dnf install -y ripgrep", "Installs or updates what dnf finds under the name ripgrep."),
        ("dnf upgrade -y a b c", "Updates what dnf finds under the names a, b and c."),
        ("pacman -S --noconfirm a b c d e f", "Installs or updates what pacman finds under 6 names."),
        ("pacman -Syu --noconfirm", "Updates the installed packages."),
        ("pacman --noconfirm nano -Rs", "Removes what pacman finds under the name nano, and what only it needed."),
        ("systemctl restart nginx.service", "Stops the service nginx and starts it again."),
        ("systemctl enable --now a.timer b.timer", "From now on, starts the timers a and b when the computer starts. Also starts them now."),
        ("systemctl disable docker.socket", "No longer starts docker.socket when the computer starts."),
        ("systemctl reload a.service b.service", "Has the services a and b read their settings again."),
    ]) func aCommandInPlainWords(_ line: String, _ sentence: String) throws {
        #expect(RootCommand.sentence(try request(line)) == sentence)
    }

    /// Without a sentence nothing can be approved, so each row of the root program's list has one
    /// (Root/src/list.rs), with every option and form of a name that it takes.
    @Test func whateverTheRootProgramTakesHasASentence() throws {
        let versioned = ["ab", "g++", "libc6:amd64", "jq=1:1.7~rc1+b2", "jq:arm64=1.7-3", "a.b-c+"], plain = ["ab", "g++", "foo-1.2-3.fc45.x86_64", "a_b~1^2"]
        let rows: [(String, [String], [String])] = [
            ("apt-get update", ["-q", "-qq"], []), ("apt-get install", ["-y", "-q", "-qq", "--no-install-recommends"], versioned),
            ("apt-get upgrade", ["-y", "-q", "-qq", "--no-install-recommends"], []), ("apt-get remove", ["-y", "-q", "-qq"], ["ab", "libc6:amd64", "a.b"]),
            ("apt-get autoremove", ["-y", "-q", "-qq"], []),
            ("dnf install", ["-y", "-q"], plain), ("dnf remove", ["-y", "-q"], plain), ("dnf upgrade", ["-y", "-q"], plain),
            ("dnf upgrade", ["-y", "-q"], []), ("dnf autoremove", ["-y", "-q"], []),
            ("pacman -S", ["--noconfirm", "--needed"], ["ab", "a_b.c+"]), ("pacman -Syu", ["--noconfirm", "--needed"], ["ab"]),
            ("pacman -Syu", ["--noconfirm", "--needed"], []), ("pacman -R", ["--noconfirm"], ["ab"]), ("pacman -Rs", ["--noconfirm"], ["ab"]),
        ] + ["start", "stop", "restart", "reload", "enable", "disable"].map {
            ("systemctl \($0)", $0.hasSuffix("able") ? ["--now"] : [], ["a.service", "a:b-c_d.socket", "systemd-resolved.service", "x.y.timer"])
        }
        for (start, options, names) in rows {
            for used in [[], options] + options.map({ [$0] }) {
                for some in names.isEmpty ? [[]] : names.map({ [$0] }) + [names, Array(repeating: names[0], count: 9)] {
                    let line = ([start] + used + some).joined(separator: " ")
                    #expect(RootCommand.sentence(try request(line)) != nil, "\(line)")
                }
            }
        }
    }

    /// Whatever isn't understood to the last word gets no sentence: a wrong one is worse than none.
    @Test(arguments: [
        "apt-get install", "apt-get purge -y a1", "apt-get install -y -o=x a1", "apt-get install -y nginx-", "apt-get remove -y nginx+",
        "apt-get update --no-install-recommends", "apt-get install -y =", "apt-get install -y a1,", "dnf downgrade -y a", "dnf install -y --nogpgcheck a", "pacman -S -R a", "pacman --noconfirm",
        "systemctl mask a.service", "systemctl start --now a.service", "systemctl start a.mount", "systemctl start .service", "systemctl stop", "bash -c x",
    ]) func whatIsNotUnderstoodGetsNoSentence(_ line: String) throws {
        #expect(RootCommand.sentence(try request(line)) == nil)
    }

    @Test func anotherProgramUnderThatNameGetsNoSentence() throws {
        #expect(RootCommand.sentence(try request("apt-get update", file: "/usr/local/bin/apt-get")) == nil)
        #expect(RootCommand.sentence(try request("dnf upgrade -y", file: "/usr/bin/dnf5")) != nil)
    }
}

extension RootFixture {
    /// The bytes of a request, as the root program writes them.
    static func request(_ arguments: [String], file: String = "/usr/bin/apt-get", owner: RootOwner = owner, id: Data = Data(32..<64),
                        version: [UInt8] = [0, 1, 0, 2, 0, 3]) -> Data {
        var out = Data([1]) + version + [0, 1] + owner.computer
        out += RootWire.number(owner.uid) + RootWire.text(owner.account) + id + RootWire.text(file)
        out += [UInt8(arguments.count >> 8), UInt8(arguments.count & 255)]
        for a in arguments { out += RootWire.text(a) }
        return out
    }
}
