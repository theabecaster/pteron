// Writes or checks root.json, the messages the Rust tests read too, with a writer of its own
// and CryptoKit, so an error in one language doesn't hide in the other.
//
//   swift fixtures.swift write   makes new test keys and signatures (used nowhere else)
//   swift fixtures.swift check   builds every message again and checks each signature
import CryptoKit
import Foundation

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

let request = Data([
    .u8([1]), .u16(1), .u16(2), .u16(3), .u16(1), .raw(computer), .u32(1000), .text("sam"), .raw(id),
    .text("/usr/bin/systemctl"), .list(["reboot", "--", "é"]), .text("/srv/app"), .sized(Data("yes\n".utf8)),
    .u8([2]), .list(["/srv/app"]),
])
let identity = hash("pteron-root-request-v1\n", request)
let words: [(String, Data)] = [
    ("waiting", Data([.u8([1, 1]), .raw(question), .u16(75)])), ("started", Data([1, 2] as [UInt8])), ("exited", Data([1, 3, 100] as [UInt8])),
    ("killed", Data([1, 4, 15] as [UInt8])), ("cancelled", Data([1, 5] as [UInt8])), ("refused", Data([1, 6] as [UInt8])),
]
func info(_ kind: UInt8) -> Data {
    Data([.raw(Data("pteron-root-seal-v1\n".utf8)), .u8([1, kind, 1]), .raw(computer), .u32(1000), .text("sam")])
}
func padded(_ message: Data) -> Data {
    let sized = Part.sized(message).data
    return sized + Data(count: (1024 - sized.count % 1024) % 1024)
}

func messages(computerKey: Data, approveKey: Data, readKey: Data) -> [String: String] {
    let offer = Data([
        .u8([1]), .raw(computer), .text("Studio"), .u32(1000), .text("sam"), .raw(computerKey), .raw(Data(repeating: 7, count: 32)),
    ])
    let reply = Data([.u8([1]), .raw(approveKey), .raw(readKey), .raw(Data(repeating: 9, count: 32))])
    let exchange = hash("pteron-root-pair-v1\n", Data([.sized(offer), .sized(reply)]))
    let digits = exchange.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 100_000_000
    var all = [
        "computer_key": computerKey.hex, "approve_key": approveKey.hex, "read_key": readKey.hex,
        "request": request.hex, "identity": identity.hex, "info_request": info(1).hex, "info_word": info(2).hex,
        "padded_request": padded(request).hex, "offer": offer.hex, "reply": reply.hex,
        "commitment": hash("pteron-root-commit-v1\n", offer).hex,
        "code": String(format: "%04d %04d", Int(digits / 10_000), Int(digits % 10_000)),
        "signed_approval": (Data("pteron-root-approve-v1\n".utf8) + identity).hex,
        "signed_pairing": (Data("pteron-root-paired-v1\n".utf8) + exchange).hex,
    ]
    for (name, word) in words { all["word_" + name] = word.hex }
    return all
}

let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("root.json")
if CommandLine.arguments.last == "write" {
    let approve = P256.Signing.PrivateKey()
    let other = { P256.KeyAgreement.PrivateKey().publicKey.x963Representation }
    var all = messages(computerKey: other(), approveKey: approve.publicKey.x963Representation, readKey: other())
    all["approval"] = try approve.signature(for: Data(hex: all["signed_approval"]!)).rawRepresentation.hex
    all["confirmation"] = try approve.signature(for: Data(hex: all["signed_pairing"]!)).rawRepresentation.hex
    try (JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted, .sortedKeys]) + Data("\n".utf8)).write(to: file)
} else {
    let kept = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: String]
    var made = messages(computerKey: Data(hex: kept["computer_key"]!), approveKey: Data(hex: kept["approve_key"]!), readKey: Data(hex: kept["read_key"]!))
    let key = try P256.Signing.PublicKey(x963Representation: Data(hex: kept["approve_key"]!))
    for (name, signed) in [("approval", "signed_approval"), ("confirmation", "signed_pairing")] {
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: Data(hex: kept[name]!))
        guard key.isValidSignature(signature, for: Data(hex: made[signed]!)) else { fatalError("\(name) is not valid") }
        made[name] = kept[name]
    }
    guard made == kept else { fatalError("root.json differs from what this file makes") }
    print("root.json: \(kept.count) values agree")
}
