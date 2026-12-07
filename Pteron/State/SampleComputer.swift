import Foundation
import GlanceModel
@_spi(Sample) import RexKit

/// The sample computer: a made-up computer that runs inside the app (`SampleRex`), for trying
/// the app with no computer of one's own and no Tailscale (docs/architecture.md, The sample
/// computer).
///
/// It is never saved as a computer: `Prefs.sampleComputer` says whether it is in the app, and
/// `AppModel.rebuildServers` adds this config after the saved ones. It gets no push, no Beacon,
/// no connection log, no route or network news and no remembered tab.
enum SampleComputer {
    /// Its config id: the same on every launch, so the widgets, the watch and its links name
    /// the same computer across launches.
    static let id = UUID(uuidString: "5A3B1E00-C0DE-4E00-8000-000000000001")!
    static let name = "Sample Computer"
    static let config = ServerConfig(id: id, name: name, url: SampleRex.address)

    /// The sample's pairing code, for the review notes' QR code. Not an https address, so no
    /// real computer's code or address can be it (`PairingCode.address` takes only https).
    static let code = "rexduo://sample"

    /// Whether scanned or typed text is the sample's code: the code itself, any case, spaces
    /// around it allowed.
    static func isCode(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == code
    }

    static func isSample(_ id: UUID?) -> Bool { id == Self.id }

    /// The session labels the sample starts with, for its card in the pairing sheet.
    /// `SampleComputerTests` checks them against a fresh `SampleRex`.
    static let sessions = ["web-app", "api", "notes"]

    /// What the pairing sheet's card says about it, as a scanned computer's identity would.
    static var identity: ServerIdentity {
        ServerIdentity(sessionCount: sessions.count, sessions: sessions)
    }

    /// The line under its name where a real computer shows its address.
    static let place = "Runs inside \(Brand.appName)"

    /// What a tapped `localhost` link in a sample pane says: the sample serves no pages.
    static let noPages = "\(name) has no pages to open. On your own computer, they open here."
}
