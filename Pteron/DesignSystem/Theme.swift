import GlanceModel
import os
import SwiftUI
import UIKit

struct TermTheme: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var appearance: String
    var background: String
    var foreground: String
    var cursor: String
    var selectionBackground: String
    var ansi: [String]
    /// The interface's colors in a theme the user added (`ThemeImport`). Nil for Rex's own themes,
    /// whose terminal colors serve the interface too.
    var interface: Interface?

    /// What the interface draws with where a file's own colors may not be readable. The terminal
    /// always keeps the file's.
    struct Interface: Codable, Equatable {
        var text: String
        var accent: String
        /// What a selected row and a status chip lean toward from the background.
        var wash: String
        /// The states' and the agents' colors: ANSI 0 to 5, as `GlancePalette.ansi` holds them.
        var ansi: [String]
    }

    /// How the id of a theme the user added starts.
    static let ownPrefix = "own-"
    var isOwn: Bool { id.hasPrefix(Self.ownPrefix) }

    var interfaceText: String { interface?.text ?? foreground }
    var interfaceAccent: String { interface?.accent ?? cursor }
    var interfaceANSI: [String] { interface?.ansi ?? ansi }

    var isDark: Bool { appearance != "light" }
    var bg: Color { Color(hex: background) }
    var fg: Color { Color(hex: interfaceText) }
    var accent: Color { Color(hex: interfaceAccent) }
    var uiBG: UIColor { UIColor(hex: background) }
    var uiFG: UIColor { UIColor(hex: interfaceText) }
    var uiCursor: UIColor { UIColor(hex: interfaceAccent) }
    var uiWash: UIColor { UIColor(hex: interface?.wash ?? foreground) }
    var uiSelection: UIColor { UIColor(hex: selectionBackground).withAlphaComponent(0.55) }

    /// A color of the terminal. The interface takes `chrome`'s and `agentColor`.
    func ansiColor(_ i: Int) -> Color { Color(hex: ansi[safe: i] ?? foreground) }
    /// An agent's color in the interface, by its place among the ANSI colors.
    func agentColor(_ i: Int) -> Color { Color(hex: interfaceANSI[safe: i] ?? interfaceText) }

    /// Text a little under full strength: in a theme the user added, never so far that it can't be read.
    func text(_ opacity: Double) -> Color {
        fg.opacity(interface == nil ? opacity : max(opacity, QuietColors.of(self).strength))
    }

    /// What is written on a fill in the accent or a state's color.
    var onTint: Color { interface == nil ? .white : bg }
    /// The tint of a button whose words the system draws in white. The states' colors of a theme the
    /// user added may be too light for that, so its buttons keep the system's.
    func systemTint(_ color: Color) -> Color? { interface == nil ? color : nil }

    /// Chrome colors derived from the terminal theme, the way Rex's "blend theme" interface style does.
    var chrome: Chrome { Chrome(theme: self) }

    struct Chrome {
        let theme: TermTheme
        var sidebar: Color { theme.bg.mix(with: theme.isDark ? .black : .white, by: theme.isDark ? 0.18 : 0.04) }
        var canvas: Color { theme.bg.mix(with: theme.isDark ? .black : .white, by: theme.isDark ? 0.28 : 0.08) }
        var rowSelected: Color { Color(uiColor: theme.uiWash).opacity(GlancePalette.Mix.rowSelected(dark: theme.isDark)) }
        /// Quiet text, readable in every theme (`TextContrast`).
        var secondary: Color { Color(uiColor: uiSecondary) }
        /// The quietest text and the glyphs beside it.
        var tertiary: Color { Color(uiColor: uiTertiary) }
        /// Shapes that are no text and tell nothing on their own: grips, page dots, a dashed
        /// edge. Fainter than any text, so they stay in the background.
        var mark: Color { Color(uiColor: QuietColors.of(theme).mark) }
        var uiSecondary: UIColor { QuietColors.of(theme).secondary }
        var uiTertiary: UIColor { QuietColors.of(theme).tertiary }
        /// The fill of a pill whose words are in `color`. In a theme the user added it leans away from
        /// the words instead, so they read there as they do beside it.
        func pill(_ color: Color, _ opacity: Double) -> Color {
            (theme.interface == nil ? color : theme.isDark ? .black : .white).opacity(opacity)
        }
        var divider: Color { theme.fg.opacity(0.10) }
        var activeBorder: Color { theme.accent }
        var working: Color { theme.agentColor(4) }
        var blocked: Color { theme.agentColor(3) }
        var done: Color { theme.agentColor(2) }
        var error: Color { theme.agentColor(1) }
    }
}

/// A theme's quiet colors. They follow the system's Increase Contrast by themselves, wherever they
/// are drawn. Made once per theme: rows ask for them on every draw, and the same instance compares
/// equal, so a view that takes one isn't drawn again for it.
private struct QuietColors: Sendable {
    let secondary: UIColor
    let tertiary: UIColor
    let mark: UIColor
    /// The opacity of `secondary`.
    let strength: Double

    private struct Key: Hashable { let bg, fg, appearance: String }
    private static let made = OSAllocatedUnfairLock(initialState: [Key: QuietColors]())

    static func of(_ theme: TermTheme) -> QuietColors {
        let key = Key(bg: theme.background, fg: theme.interfaceText, appearance: theme.appearance)
        return made.withLock { all in
            if let known = all[key] { return known }
            let new = QuietColors(theme)
            all[key] = new
            return new
        }
    }

    private init(_ theme: TermTheme) {
        let normal = TextContrast(bg: theme.background, fg: theme.interfaceText, dark: theme.isDark)
        let more = TextContrast(bg: theme.background, fg: theme.interfaceText, dark: theme.isDark, increased: true)
        let fg = theme.uiFG
        func color(_ opacity: Double, _ increased: Double) -> UIColor {
            let plain = fg.withAlphaComponent(opacity), strong = fg.withAlphaComponent(increased)
            return UIColor { $0.accessibilityContrast == .high ? strong : plain }
        }
        secondary = color(normal.secondary, more.secondary)
        tertiary = color(normal.tertiary, more.tertiary)
        mark = color(0.35, 0.55)
        strength = normal.secondary
    }
}

extension TermTheme {
    /// A saved theme of the user's without the interface's colors, or with less than there is now,
    /// has them worked out again. In an extension, so the memberwise `init` stays.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(String.self, forKey: .id), name: try c.decode(String.self, forKey: .name),
                  appearance: try c.decode(String.self, forKey: .appearance),
                  background: try c.decode(String.self, forKey: .background),
                  foreground: try c.decode(String.self, forKey: .foreground), cursor: try c.decode(String.self, forKey: .cursor),
                  selectionBackground: try c.decode(String.self, forKey: .selectionBackground),
                  ansi: try c.decode([String].self, forKey: .ansi))
        if isOwn { interface = (try? c.decode(Interface.self, forKey: .interface)) ?? .readable(for: self) }
    }
}

enum ThemeStore {
    static let all: [TermTheme] = {
        guard let url = Bundle.main.url(forResource: "themes", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([TermTheme].self, from: data), !list.isEmpty else {
            return [fallback]
        }
        return list
    }()

    static let fallback = TermTheme(id: "github-dark-dimmed", name: "GitHub Dark Dimmed", appearance: "dark",
                                    background: "#22272e", foreground: "#adbac7", cursor: "#539bf5",
                                    selectionBackground: "#3d4e63",
                                    ansi: ["#545d68", "#f47067", "#57ab5a", "#c69026", "#539bf5", "#b083f0", "#39c5cf", "#909dab",
                                           "#636e7b", "#ff938a", "#6bc46d", "#daaa3f", "#6cb6ff", "#dcbdfb", "#56d4dd", "#cdd9e5"])

    static func theme(_ id: String) -> TermTheme { all.first { $0.id == id } ?? all.first ?? fallback }
}

extension View {
    /// The words of a filled button in the accent: the system's white, or `onTint` in a theme the
    /// user added.
    @ViewBuilder func onAccent(_ theme: TermTheme) -> some View {
        if theme.interface == nil { self } else { foregroundStyle(theme.onTint) }
    }
}

enum RexFont {
    static func ui(_ size: CGFloat, bold: Bool = false) -> UIFont {
        UIFont(name: bold ? "MesloLGS-NF-Bold" : "MesloLGS-NF-Regular", size: size)
            ?? UIFont.monospacedSystemFont(ofSize: size, weight: bold ? .bold : .regular)
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

extension UIColor {
    convenience init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        var v: UInt64 = 0
        Scanner(string: s).scanHexInt64(&v)
        if s.count == 3 {
            let r = (v >> 8) & 0xf, g = (v >> 4) & 0xf, b = v & 0xf
            self.init(red: CGFloat(r * 17) / 255, green: CGFloat(g * 17) / 255, blue: CGFloat(b * 17) / 255, alpha: 1)
        } else {
            self.init(red: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255,
                      blue: CGFloat(v & 0xff) / 255, alpha: 1)
        }
    }
}

extension Color {
    init(hex: String) { self.init(uiColor: UIColor(hex: hex)) }

    func mix(with other: Color, by t: CGFloat) -> Color {
        let a = UIColor(self), b = UIColor(other)
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        a.getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
        b.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
        return Color(red: r1 + (r2 - r1) * t, green: g1 + (g2 - g1) * t, blue: b1 + (b2 - b1) * t)
    }
}
