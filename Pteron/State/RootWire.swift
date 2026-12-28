import CryptoKit
import Foundation

/// The messages between this phone and the root program of a computer (docs/root-commands.md). Both ends
/// must agree on every byte, so nothing here is lenient: `Root/fixtures` holds what either side's code made,
/// and each side's tests read the other's.
enum RootWire {
    static let suite = HPKE.Ciphersuite.P256_SHA256_AES_GCM_256
    static let version: UInt8 = 1
    static let longestRequest = 8000
    static let longestWait = 90
    static let publicKeySize = 65
    /// One and eight steps of padding, with the encapsulated key and the tag around them.
    static let sealedSizes = (publicKeySize + step + 16)...(publicKeySize + 8 * step + 16)
    private static let step = 1024

    /// What a sealed message is for. Part of the seal, so one kind can't be taken for another.
    enum Kind: UInt8 {
        case request = 1, word, paired
    }

    enum Domain: String {
        case request = "pteron-root-request-v1\n"
        case approve = "pteron-root-approve-v1\n"
        case paired = "pteron-root-paired-v1\n"
        case commit = "pteron-root-commit-v1\n"
        case pair = "pteron-root-pair-v1\n"
        case seal = "pteron-root-seal-v1\n"

        var bytes: Data { Data(rawValue.utf8) }

        func hash(_ data: Data) -> Data { Data(SHA256.hash(data: bytes + data)) }
    }

    /// The bytes that are signed.
    static func approval(_ identity: Data) -> Data { Domain.approve.bytes + identity }
    static func pairing(_ exchange: Data) -> Data { Domain.paired.bytes + exchange }

    /// What a message is sealed for, from what this phone stored when it was paired and never from anything
    /// that came with the message.
    static func info(_ kind: Kind, _ owner: RootOwner) -> Data {
        var out = Domain.seal.bytes
        out.append(contentsOf: [version, kind.rawValue, 1])
        out += owner.computer
        out += number(owner.uid)
        out += text(owner.account)
        return out
    }

    static func number(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
    static func text(_ value: String) -> Data { sized(Data(value.utf8)) }
    static func sized(_ value: Data) -> Data { number(UInt32(value.count)) + value }

    /// Without the length in front and the zeros behind, which must be exactly as many as belong there.
    static func unpadded(_ padded: Data) throws(RootWireError) -> Data {
        var reader = RootReader(padded)
        let message = try reader.sized(8 * step)
        guard padded.count == (message.count + 4 + step - 1) / step * step, reader.rest.allSatisfy({ $0 == 0 }) else { throw .padding }
        return message
    }

    /// The eight digits both ends work out from a whole pairing, as they are shown.
    static func code(_ exchange: Data) -> String {
        let number = exchange.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 100_000_000
        let digits = String(repeating: "0", count: 8 - String(number).count) + String(number)
        return digits.prefix(4) + " " + digits.suffix(4)
    }
}

enum RootWireError: Error, Equatable {
    /// A length past the end, or more behind the end.
    case length
    /// Something other than visible ASCII, or nothing.
    case text
    /// A protocol or surroundings this app doesn't know.
    case unknown
    case padding, seconds, file, key, word
}

/// Who a message is from and about: one account of one computer.
struct RootOwner: Codable, Equatable, Sendable {
    let computer: Data
    let uid: UInt32
    let account: String
}

/// Reads front to back. A length is checked before anything is taken by it.
struct RootReader {
    private(set) var rest: Data

    init(_ data: Data) { rest = Data(data) }

    mutating func take(_ count: Int) throws(RootWireError) -> Data {
        guard count >= 0, count <= rest.count else { throw .length }
        let taken = Data(rest.prefix(count))
        rest = Data(rest.dropFirst(count))
        return taken
    }

    mutating func byte() throws(RootWireError) -> UInt8 { try take(1)[0] }
    mutating func short() throws(RootWireError) -> UInt16 { try take(2).reduce(0) { $0 << 8 | UInt16($1) } }
    mutating func number() throws(RootWireError) -> UInt32 { try take(4).reduce(0) { $0 << 8 | UInt32($1) } }

    mutating func sized(_ most: Int) throws(RootWireError) -> Data {
        let count = Int(try number())
        guard count <= most else { throw .length }
        return try take(count)
    }

    /// Visible ASCII only: no space, no line end, nothing that looks like something else.
    mutating func text(_ most: Int = RootWire.longestRequest) throws(RootWireError) -> String {
        let bytes = try sized(most)
        guard !bytes.isEmpty, bytes.allSatisfy({ (0x21...0x7e).contains($0) }) else { throw .text }
        return String(decoding: bytes, as: UTF8.self)
    }

    mutating func version() throws(RootWireError) {
        guard try byte() == RootWire.version else { throw .unknown }
    }

    func end() throws(RootWireError) {
        guard rest.isEmpty else { throw .length }
    }
}

/// The program at the computer, by its three numbers.
struct RootVersion: Equatable, Comparable, Sendable {
    var major: UInt16
    var minor: UInt16
    var patch: UInt16

    /// Older ones are asked nothing more: "too old" is said instead of the command.
    static let oldest = RootVersion(major: 1, minor: 0, patch: 0)

    static func < (a: RootVersion, b: RootVersion) -> Bool { (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch) }
}

/// One command that waits at a computer. `bytes` is what is signed, and every other field was read from
/// exactly those.
struct RootRequest: Equatable, Sendable {
    let bytes: Data
    let version: RootVersion
    let owner: RootOwner
    let id: Data
    /// The program that is started.
    let file: String
    /// The whole argument list, with the name it is started under first.
    let arguments: [String]

    init(_ bytes: Data) throws(RootWireError) {
        guard bytes.count <= RootWire.longestRequest else { throw .length }
        var reader = RootReader(bytes)
        try reader.version()
        version = RootVersion(major: try reader.short(), minor: try reader.short(), patch: try reader.short())
        // 1: started in the folder / with no input. The sheet says so, and knows no other.
        guard try reader.short() == 1 else { throw .unknown }
        owner = RootOwner(computer: try reader.take(16), uid: try reader.number(), account: try reader.text(64))
        id = try reader.take(32)
        file = try reader.text()
        let parts = file.split(separator: "/", omittingEmptySubsequences: false)
        guard file.hasPrefix("/"), parts.dropFirst().allSatisfy({ !["", ".", ".."].contains($0) }) else { throw .file }
        let count = try reader.short()
        guard count >= 1 else { throw .length }
        var arguments: [String] = []
        for _ in 0..<count { arguments.append(try reader.text()) }
        self.arguments = arguments
        try reader.end()
        self.bytes = bytes
    }

    /// What an approval names. Every byte of the request is in it.
    var identity: Data { RootWire.Domain.request.hash(bytes) }

    /// No argument holds a space, so this can be read in one way only.
    var line: String { arguments.joined(separator: " ") }
}

/// The answer to `root_ask`: a request, and how long it still waits.
struct RootAsked: Equatable, Sendable {
    let seconds: Int
    let request: RootRequest

    init(_ message: Data) throws(RootWireError) {
        var reader = RootReader(message)
        seconds = Int(try reader.short())
        guard seconds <= RootWire.longestWait else { throw .seconds }
        request = try RootRequest(reader.rest)
    }
}

/// What the computer says about an approval or a pairing. Two bytes, and which one is allowed depends on
/// what the message was sealed for.
enum RootWord: UInt8 {
    case started = 1, notRun, paired

    init(_ message: Data, _ kind: RootWire.Kind) throws(RootWireError) {
        var reader = RootReader(message)
        try reader.version()
        guard let word = RootWord(rawValue: try reader.byte()), (word == .paired ? .paired : .word) == kind else { throw .word }
        try reader.end()
        self = word
    }
}

/// What a computer says about itself when it is paired.
struct RootOffer: Equatable, Sendable {
    let bytes: Data
    let owner: RootOwner
    let name: String
    let key: Data

    init(_ bytes: Data) throws(RootWireError) {
        var reader = RootReader(bytes)
        try reader.version()
        let computer = try reader.take(16)
        name = try reader.text(64)
        owner = RootOwner(computer: computer, uid: try reader.number(), account: try reader.text(64))
        key = try reader.take(RootWire.publicKeySize)
        guard (try? P256.KeyAgreement.PublicKey(x963Representation: key)) != nil else { throw .key }
        _ = try reader.take(32)
        try reader.end()
        self.bytes = bytes
    }

    /// The computer says this before it has seen anything of the phone, so it can't pick what suits it later.
    var commitment: Data { RootWire.Domain.commit.hash(bytes) }

    /// The whole pairing, both sides of it.
    func exchange(_ reply: Data) -> Data { RootWire.Domain.pair.hash(RootWire.sized(bytes) + RootWire.sized(reply)) }
}

/// What the phone sends. Beacon carries it and looks at the number alone.
enum RootMessage {
    /// `about`: 16 random bytes, new each time.
    case ask(about: Data)
    case approve(identity: Data, signature: Data)
    case deny(identity: Data)
    case pair
    case reply(Data)
    case confirm(signature: Data)
    case isPaired

    static func reply(approve: Data, read: Data, random: Data) -> Data { Data([RootWire.version]) + approve + read + random }

    var bytes: Data {
        let (number, body): (UInt8, Data) = switch self {
        case .ask(let about): (1, about)
        case .approve(let identity, let signature): (2, identity + signature)
        case .deny(let identity): (3, identity)
        case .pair: (4, Data())
        case .reply(let reply): (5, reply)
        case .confirm(let signature): (6, signature)
        case .isPaired: (7, Data())
        }
        return Data([RootWire.version, number]) + body
    }

    /// The action of Beacon's that takes it.
    var action: String {
        switch self {
        case .ask: "root_ask"
        case .approve, .deny: "root_answer"
        case .pair, .reply, .confirm, .isPaired: "root_pair"
        }
    }

    /// Base64url without padding, in its one exact form.
    static func written(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func read(_ text: String) -> Data? {
        guard text.utf8.allSatisfy({ $0 != UInt8(ascii: "+") && $0 != UInt8(ascii: "/") && $0 != UInt8(ascii: "=") }) else { return nil }
        let plain = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let data = Data(base64Encoded: plain + String(repeating: "=", count: (4 - plain.count % 4) % 4)), written(data) == text else { return nil }
        return data
    }
}
