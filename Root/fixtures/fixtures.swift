// The other half of the shared fixtures: every message built with a writer of its own and
// sealed, opened, signed and checked with CryptoKit, as the app does it, so that an error in
// one language doesn't hide in the other.
//
//   swift fixtures.swift write   makes swift.json, with new test keys (used nowhere else)
//   swift fixtures.swift check   builds every message of rust.json and swift.json again, checks
//                                each signature and opens each sealed message
import CryptoKit
import Foundation

struct Wrong: Error, CustomStringConvertible { var description: String }

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
    init(hex: String) {
        self.init()
        var rest = Substring(hex)
        while rest.count >= 2 { append(UInt8(rest.prefix(2), radix: 16)!); rest = rest.dropFirst(2) }
    }
    init(_ parts: [Part]) {
        self.init()
        for part in parts { append(part.data) }
    }
}

/// One value of a message, as its bytes.
enum Part {
    case raw(Data), u8([UInt8]), u16(UInt16), u32(UInt32), sized(Data), text(String), list([String])

    var data: Data {
        switch self {
        case .raw(let data): data
        case .u8(let bytes): Data(bytes)
        case .u16(let value): Data([UInt8(value >> 8), UInt8(value & 255)])
        case .u32(let value): Data((0..<4).map { UInt8(value >> (24 - 8 * $0) & 255) })
        case .sized(let data): Part.u32(UInt32(data.count)).data + data
        case .text(let string): Part.sized(Data(string.utf8)).data
        case .list(let texts): Part.u16(UInt16(texts.count)).data + Data(texts.map(Part.text))
        }
    }
}

func hash(_ domain: String, _ data: Data) -> Data { Data(SHA256.hash(data: Data(domain.utf8) + data)) }
let computer = Data(0..<16), id = Data(32..<64), question = Data(64..<80)
let suite = HPKE.Ciphersuite.P256_SHA256_AES_GCM_256

func info(_ kind: UInt8) -> Data {
    Data([.raw(Data("pteron-root-seal-v1\n".utf8)), .u8([1, kind, 1]), .raw(computer), .u32(1000), .text("sam")])
}
func padded(_ message: Data) -> Data {
    let sized = Part.sized(message).data
    return sized + Data(count: (1024 - sized.count % 1024) % 1024)
}
/// The message without its padding, if it was padded as `padded` does it.
func unpadded(_ data: Data) throws -> Data {
    let data = Data(data)
    guard data.count >= 4 else { throw Wrong(description: "too short") }
    let count = data.prefix(4).reduce(0) { $0 << 8 | Int($1) }
    guard count <= data.count - 4 else { throw Wrong(description: "a length past the end") }
    let message = data.dropFirst(4).prefix(count)
    guard padded(message) == data else { throw Wrong(description: "other padding") }
    return Data(message)
}

/// The three keys: the computer's, and the two that a phone has in its Secure Enclave.
struct Keys {
    let computer, read: P256.KeyAgreement.PrivateKey
    let approve: P256.Signing.PrivateKey
}

func messages(_ keys: Keys) -> [String: String] {
    let computerKey = keys.computer.publicKey.x963Representation
    let approveKey = keys.approve.publicKey.x963Representation, readKey = keys.read.publicKey.x963Representation
    let request = Data([
        .u8([1]), .u16(1), .u16(2), .u16(3), .u16(1), .raw(computer), .u32(1000), .text("sam"), .raw(id),
        .text("/usr/bin/apt-get"), .list(["apt-get", "install", "-y", "ripgrep"]),
    ])
    let identity = hash("pteron-root-request-v1\n", request)
    let asked = Part.u16(75).data + request
    let offer = Data([
        .u8([1]), .raw(computer), .text("studio"), .u32(1000), .text("sam"), .raw(computerKey), .raw(Data(repeating: 7, count: 32)),
    ])
    let reply = Data([.u8([1]), .raw(approveKey), .raw(readKey), .raw(Data(repeating: 9, count: 32))])
    let exchange = hash("pteron-root-pair-v1\n", Data([.sized(offer), .sized(reply)]))
    let digits = exchange.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 100_000_000
    let all: [String: Data] = [
        "computer_key": computerKey, "approve_key": approveKey, "read_key": readKey,
        "request": request, "identity": identity, "asked": asked, "padded_asked": padded(asked),
        "word_started": Data([1, 1] as [UInt8]), "word_not_run": Data([1, 2] as [UInt8]), "word_paired": Data([1, 3] as [UInt8]),
        "info_request": info(1), "info_word": info(2), "info_paired": info(3), "question": question,
        "signed_approval": Data("pteron-root-approve-v1\n".utf8) + identity,
        "offer": offer, "commitment": hash("pteron-root-commit-v1\n", offer), "reply": reply, "exchange": exchange,
        "signed_pairing": Data("pteron-root-paired-v1\n".utf8) + exchange,
        "phone_ask": Data([1, 1]) + question, "phone_deny": Data([1, 3]) + identity, "phone_pair": Data([1, 4]),
        "phone_reply": Data([1, 5]) + reply, "phone_is_paired": Data([1, 7]),
    ]
    var texts = all.mapValues(\.hex)
    texts["code"] = String(format: "%04d %04d", Int(digits / 10_000), Int(digits % 10_000))
    return texts
}

let sealed = [
    ("sealed_request", "info_request", "question", "asked"),
    ("sealed_started", "info_word", "identity", "word_started"),
    ("sealed_not_run", "info_word", "identity", "word_not_run"),
    ("sealed_paired", "info_paired", "exchange", "word_paired"),
]

func seal(_ message: Data, info: Data, about: Data, _ keys: Keys) throws -> Data {
    var sender = try HPKE.Sender(recipientKey: keys.read.publicKey, ciphersuite: suite, info: info, authenticatedBy: keys.computer)
    return try sender.encapsulatedKey + sender.seal(padded(message), authenticating: about)
}
func open(_ bytes: Data, info: Data, about: Data, _ keys: Keys) throws -> Data {
    var recipient = try HPKE.Recipient(
        privateKey: keys.read, ciphersuite: suite, info: info, encapsulatedKey: bytes.prefix(65), authenticatedBy: keys.computer.publicKey)
    return try unpadded(recipient.open(bytes.dropFirst(65), authenticating: about))
}

func check(_ file: URL) throws {
    let kept = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: String]
    func get(_ name: String) throws -> Data {
        guard let hex = kept[name] else { throw Wrong(description: "no \(name)") }
        return Data(hex: hex)
    }
    let keys = try Keys(
        computer: .init(rawRepresentation: get("computer_private")), read: .init(rawRepresentation: get("read_private")),
        approve: .init(rawRepresentation: get("approve_private")))
    let made = messages(keys)
    for (name, value) in made where kept[name] != value { throw Wrong(description: "\(name) differs") }

    for (name, front, signed) in [
        ("phone_approve", Data([1, 2]) + Data(hex: made["identity"]!), "signed_approval"), ("phone_confirm", Data([1, 6]), "signed_pairing"),
    ] {
        let message = try get(name)
        guard message.starts(with: front), message.count == front.count + 64 else { throw Wrong(description: "\(name) has another form") }
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: message.dropFirst(front.count))
        guard keys.approve.publicKey.isValidSignature(signature, for: try get(signed)) else { throw Wrong(description: "\(name) is not valid") }
    }
    for (name, _, _, inside) in sealed {
        for (other, info, about, _) in sealed {
            let opened = try? open(get(name), info: get(info), about: get(about), keys)
            let same = sealed.contains { $0.0 == name && $0.1 == info }
            guard (opened != nil) == same else { throw Wrong(description: "\(name) offered as \(other)") }
            if same, opened != (try get(inside)) { throw Wrong(description: "\(name) says something else") }
        }
        var bent = try get(name)
        bent[bent.count - 20] ^= 1
        let (_, info, about, _) = sealed.first { $0.0 == name }!
        guard (try? open(bent, info: get(info), about: get(about), keys)) == nil else { throw Wrong(description: "\(name) opens when changed") }
    }
    print("\(file.lastPathComponent): \(kept.count) values agree")
}

let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
if CommandLine.arguments.last == "write" {
    let keys = Keys(computer: .init(), read: .init(), approve: .init())
    var all = messages(keys)
    func get(_ name: String) -> Data { Data(hex: all[name]!) }
    let approval = try keys.approve.signature(for: get("signed_approval")).rawRepresentation
    let confirmation = try keys.approve.signature(for: get("signed_pairing")).rawRepresentation
    for (name, info, about, inside) in sealed {
        all[name] = try seal(get(inside), info: get(info), about: get(about), keys).hex
    }
    all["phone_approve"] = (Data([1, 2]) + get("identity") + approval).hex
    all["phone_confirm"] = (Data([1, 6]) + confirmation).hex
    all["computer_private"] = keys.computer.rawRepresentation.hex
    all["approve_private"] = keys.approve.rawRepresentation.hex
    all["read_private"] = keys.read.rawRepresentation.hex
    let data = try JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted, .sortedKeys])
    try (data + Data("\n".utf8)).write(to: folder.appendingPathComponent("swift.json"))
} else {
    for name in ["rust.json", "swift.json"] { try check(folder.appendingPathComponent(name)) }
}
