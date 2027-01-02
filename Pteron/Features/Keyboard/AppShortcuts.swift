import GlanceModel
import SwiftUI
import UIKit

/// One app-wide shortcut from the keymap: a key and the `RexCommand` it runs.
struct AppShortcut: Identifiable {
    /// The chord's spelling (`cmd+/`).
    let id: String
    let title: String
    let key: KeyEquivalent
    let modifiers: EventModifiers
    let command: RexCommand
}

/// The keymap's app commands as menu shortcuts.
///
/// A pane's terminal sees its keys first (`TerminalHost.handleKey`), so these run only when no
/// terminal has the keyboard: with no tab open, after the keyboard was put away, or while something
/// else is first responder. Without them every shortcut would stop working whenever the terminal
/// isn't first responder, since the terminal's host is the only responder that knows the keymap.
enum AppShortcuts {
    /// The shortcuts for a keymap: for each key with ⌘ or ⌃, the first binding the app can
    /// perform, when that is an app command. Keys bound to something a pane does (send a key, copy,
    /// scroll) need a pane and stay with the terminal.
    static func list(_ bindings: [KeyBinding], panes: PaneSupport = .none) -> [AppShortcut] {
        var decided = Set<KeyChord>()
        var taken = Set<String>()
        var out: [AppShortcut] = []
        for b in bindings where !decided.contains(b.chord) {
            guard !b.chord.mods.isDisjoint(with: [.cmd, .ctrl]) else { continue }
            guard let action = AppAction.resolve(b.action, b.args, panes: panes) else { continue }
            decided.insert(b.chord)
            guard case .command(let command) = action, let key = keyEquivalent(b.chord) else { continue }
            // Two spellings of one key (`cmd+1` and `cmd+[Digit1]`): the first one wins.
            let id = "\(key.character)|\(b.chord.mods.rawValue)"
            guard taken.insert(id).inserted else { continue }
            out.append(AppShortcut(id: b.chord.spelling, title: KeyActions.title(b), key: key,
                                   modifiers: modifiers(b.chord.mods), command: command))
        }
        return out
    }

    /// Whether the shortcut is on ⌘,, the key of the system's own Settings item.
    static func isSettingsKey(_ s: AppShortcut) -> Bool { s.key == "," && s.modifiers == .command }

    /// The item that takes the place of the system's Settings item, which opens the Settings app:
    /// what the keymap has on ⌘,, or Settings without a key when ⌘, is not an app command.
    @MainActor
    static func settingsItem(_ list: [AppShortcut], action: Selector) -> UICommand {
        guard let s = list.first(where: isSettingsKey) else { return UICommand(title: "Settings…", action: action) }
        return UIKeyCommand(title: s.title, action: action, input: ",", modifierFlags: .command)
    }

    static func keyEquivalent(_ c: KeyChord) -> KeyEquivalent? {
        var k = c.key
        if c.isPhysical {
            guard let name = KeyInput.name(forCode: String(k.dropFirst().dropLast())) else { return nil }
            k = name
        }
        switch k {
        case "enter": return .return
        case "tab": return .tab
        case "escape": return .escape
        case "space": return .space
        case "backspace": return .delete
        case "delete": return .deleteForward
        case "left": return .leftArrow
        case "right": return .rightArrow
        case "up": return .upArrow
        case "down": return .downArrow
        case "home": return .home
        case "end": return .end
        case "pageup": return .pageUp
        case "pagedown": return .pageDown
        default: return k.count == 1 ? KeyEquivalent(Character(k)) : nil
        }
    }

    static func modifiers(_ m: KeyMods) -> EventModifiers {
        var e: EventModifiers = []
        if m.contains(.shift) { e.insert(.shift) }
        if m.contains(.ctrl) { e.insert(.control) }
        if m.contains(.alt) { e.insert(.option) }
        if m.contains(.cmd) { e.insert(.command) }
        return e
    }
}

/// The app's menu: the keymap's app commands. The one on ⌘, is not here: SwiftUI on iOS 27 leaves
/// the system's Settings item in place whatever `CommandGroup(replacing: .appSettings)` holds,
/// and drops a second item with its key, so `AppDelegate.buildMenu` puts that one in.
struct AppShortcutCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandMenu(Brand.appName) {
            ForEach(Self.list(model).filter { !AppShortcuts.isSettingsKey($0) }) { s in
                Button(s.title) { Self.run(s.command, model) }
                    .keyboardShortcut(s.key, modifiers: s.modifiers)
            }
        }
    }

    /// The shortcuts of the server on screen, else the first server's, else the built-in defaults.
    static func list(_ model: AppModel) -> [AppShortcut] {
        let keymap = (model.front.current?.server ?? model.servers.first)?.keymap
        // With no computer the window's own part is known all the same.
        var panes = keymap?.panes ?? .none
        panes.windows = model.front.offersNewWindow
        return AppShortcuts.list(keymap?.bindings() ?? KeyDefaults.resolved, panes: panes)
    }

    static func run(_ command: RexCommand, _ model: AppModel) {
        // No key acts on what the lock's cover or the launch's splash hides, in the window whose key it is.
        guard !model.lock.hides else { return }
        model.windowList.followKeyboard()
        guard !model.front.underSplash else { return }
        // The palette's own keys reach it first, from its field too: the same key closes it,
        // another palette key switches its scope. Every other menu key waits until it closes.
        if model.front.goTo != nil {
            if case .goTo(let scope) = command { model.front.palette.keyPressed(scope) }
            return
        }
        // Under the setup guide no key acts on the panes it covers.
        guard model.front.guide == nil else { return }
        let holder = KeyboardFocusPolicy.holder(UIResponder.rexCurrentFirstResponder(), own: nil)
        guard KeyboardFocusPolicy.runsAppShortcut(holder: holder, sheetUp: KeyboardFocusPolicy.sheetUp(in: model.front.uiWindow)) else { return }
        model.front.perform(command)
    }
}
