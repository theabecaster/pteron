#if DEBUG
import Foundation
import LocalAuthentication
import SwiftUI

/// `-rootDemo <state>` (testing, screenshots; docs/debug-args.md): a root command in its sheet, or a step of
/// the setup, over the tab on screen. All of it is made up here, so it runs over the sample computer
/// (`-sample web-app/filters`). Nothing is asked of a computer, nothing is signed and nothing is approved.
struct RootAtLaunch: ViewModifier {
    @Environment(WindowModel.self) private var appWindow
    @State private var opened = false
    @State private var setup: RootSetup?

    func body(content: Content) -> some View {
        let state = UserDefaults.standard.string(forKey: "rootDemo")
        // Nothing is read without the argument.
        let server = state == nil || opened ? nil : appWindow.current.flatMap { $0.server.synced ? $0.server : nil }
        content
            .onChange(of: server?.id, initial: true) { _, _ in
                guard let server, let state else { return }
                opened = true
                if let phase = RootDemo.steps[state] {
                    let made = RootSetup(id: UUID(), computer: "Studio", arch: .x86, hashes: [.x86: RootDemo.hash],
                                         center: RootCenter(pairings: RootPairings(file: nil), keys: .device) { _, _, _ in .unsent },
                                         biometry: { state == "setup-noface" ? .passcode() : .faceID }, isOff: { state == "setup-off" }, isInFront: { false })
                    made.simulate(phase)
                    setup = made
                } else {
                    appWindow.root.present(server, name: "studio", RootDemo.parts(state)) { look in RootDemo.play(state, look) }
                }
            }
            .sheet(item: $setup) { RootSetupSheet(setup: $0, theme: appWindow.app.prefs.theme) }
    }
}

extension RootSetup: Identifiable {}

@MainActor
enum RootDemo {
    /// No program's hash.
    nonisolated static let hash = String(repeating: "0123456789abcdef", count: 4)

    nonisolated static let steps: [String: RootSetup.Phase] = [
        "setup-about": .about(problem: nil), "setup-off": .about(problem: nil), "setup-noface": .about(problem: nil), "setup-problem": .about(problem: RootSetupCopy.broke, another: true), "setup-lines": .waiting,
        "setup-confirm": .confirming(isAsking: false, problem: nil), "setup-digits": .digits("4821 7730"), "setup-question": .question("4821 7730"),
        "setup-no": .refused, "setup-paired": .paired(problem: nil),
    ]

    nonisolated static let commands = [
        "install": "apt-get install -y ripgrep", "restart": "systemctl restart nginx.service", "names": "pacman -S --noconfirm ripgrep fd",
        "unexplained": "apt-get purge -y nginx",
        "long": "apt-get install -y --no-install-recommends " + (1...40).map { "libexample-part\($0)-dev" }.joined(separator: " "),
    ]
    /// How an approval or a denial ends, or why there is nothing to answer.
    nonisolated static let ends = ["sent", "running", "notrun", "unsure", "denied", "answered", "nothing", "unreached", "notours", "unread", "tooold", "changed", "unavailable"]

    private final class NoProof: RootProof { func end() {} }

    static func request(_ line: String) -> RootRequest? {
        let words = line.split(separator: " ").map(String.init)
        var bytes = Data([1, 0, 1, 0, 0, 0, 0, 0, 1]) + Data(0..<16)
        bytes += RootWire.number(1000) + RootWire.text("abe") + Data(32..<64) + RootWire.text("/usr/bin/\(words[0])")
        bytes += [UInt8(words.count >> 8), UInt8(words.count & 255)]
        for word in words { bytes += RootWire.text(word) }
        return try? RootRequest(bytes)
    }

    static func parts(_ state: String) -> RootLook.Parts {
        RootLook.Parts(
            read: {
                switch state {
                case "nothing": .nothing
                case "answered": .answered
                case "unreached": .unreached
                case "notours": .notForThisPhone
                case "unread": .unread
                case "tooold": .tooOld
                default: request(commands[state] ?? commands["install"]!).map { .asked($0, until: .now + .seconds(600)) } ?? .unread
                }
            },
            proof: { state == "faceid" ? FaceProof($0) as any RootProof : NoProof() },
            sign: { _, proof in
                // iOS's own panel, to be looked at. It signs nothing.
                if let asked = (proof as? FaceProof)?.context {
                    let passed = try? await asked.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: asked.localizedReason)
                    return passed == true ? .success(Data(count: 64)) : .failure(.cancelled)
                }
                try? await Task.sleep(for: .milliseconds(300))
                return switch state {
                case "changed": .failure(.changed)
                case "unavailable": .failure(.unavailable)
                default: .success(Data(count: 64))
                }
            },
            isInFront: { true },
            approve: { _, _, _ in
                try? await Task.sleep(for: state == "sent" ? .seconds(600) : .milliseconds(600))
                return state == "notrun" ? .notRun : state == "unsure" ? .unsure : .started
            },
            deny: { _ in .denied }, method: { "Face ID" })
    }

    /// Taps the button that leads to `state`, as soon as it takes a tap.
    static func play(_ state: String, _ look: RootLook) {
        guard ["faceid", "sent", "running", "notrun", "unsure", "denied", "changed", "unavailable"].contains(state) else { return }
        Task {
            for _ in 0..<100 where !look.takesTouches || look.request == nil { try? await Task.sleep(for: .milliseconds(100)) }
            state == "denied" ? look.deny() : look.approve()
        }
    }
}
#endif
