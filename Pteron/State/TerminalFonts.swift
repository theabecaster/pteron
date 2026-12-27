import CoreText
import Foundation
import Observation

/// The font the panes are drawn in: the one the person picked, while iOS has it, else Pteron's own.
/// A font that is gone is still the choice, so it is back when the font is.
@MainActor
@Observable
final class TerminalFonts {
    /// Nil: Pteron's own font.
    private(set) var face: TerminalFace?
    /// The launch still looks for the chosen font. Panes ask for no size meanwhile, so the program
    /// is resized once and not twice. It ends at `launchWait`, whatever the look finds.
    private(set) var waiting = false
    /// iOS doesn't have the chosen font.
    private(set) var missing = false

    typealias Look = @Sendable (FontChoice) async -> TerminalFace.Found

    static let launchWait = Duration.milliseconds(500)

    @ObservationIgnored private let prefs: Prefs
    @ObservationIgnored private let look: Look
    /// Count the person's picks and the looks for the saved choice: only the newest answer of each
    /// is used. Apart, because fonts may come or go while a pick is being looked at.
    @ObservationIgnored private var picks = 0
    @ObservationIgnored private var looks = 0
    /// Counts how often fonts came or went: what a pick found before that may be gone.
    @ObservationIgnored private var changes = 0

    init(prefs: Prefs, wait: Duration = launchWait,
         look: @escaping Look = { choice in await Task.detached(priority: .userInitiated) { TerminalFace.find(choice) }.value }) {
        self.prefs = prefs
        self.look = look
        // It lives as long as the app: the observer is never taken away.
        let changed = Notification.Name(kCTFontManagerRegisteredFontsChangedNotification as String)
        NotificationCenter.default.addObserver(forName: changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.changes += 1
                self?.lookAgain()
            }
        }
        guard prefs.terminalFont != nil else { return }
        waiting = true
        lookAgain()
        Task { [weak self] in
            try? await Task.sleep(for: wait)
            if self?.waiting == true { self?.waiting = false }
        }
    }

    /// Takes a font the person picked. Unless it is ready nothing changes, and the answer says why.
    /// Nil: another choice was made meanwhile.
    func choose(_ choice: FontChoice) async -> TerminalFace.Found? {
        guard choice.family != FontChoice.pteron else {
            useOwn()
            return nil
        }
        picks += 1
        let turn = picks
        var found: TerminalFace.Found, seen: Int
        repeat {
            seen = changes
            found = await look(choice)
            guard turn == picks else { return nil }
        } while seen != changes
        if case .ready = found {
            prefs.terminalFont = choice
            show(found)
        }
        return found
    }

    /// Back to Pteron's own font.
    func useOwn() {
        picks += 1
        prefs.terminalFont = nil
        face = nil
        missing = false
        waiting = false
    }

    /// The launch, or fonts came or went.
    private func lookAgain() {
        guard let choice = prefs.terminalFont else { return }
        looks += 1
        let turn = looks
        Task { [weak self, look] in
            let found = await look(choice)
            // Another font may be the choice by now.
            guard let self, turn == self.looks, self.prefs.terminalFont == choice else { return }
            self.show(found)
        }
    }

    private func show(_ found: TerminalFace.Found) {
        if case .ready(let new) = found {
            if face != new { face = new }
            missing = false
        } else {
            face = nil
            missing = true
        }
        waiting = false
    }
}
