import GlanceModel
import SwiftUI

/// The widgets' colors, from a snapshot's palette: the theme's own, and the chrome derived from
/// them exactly as the app derives its chrome (`TermTheme.Chrome`), with the same SwiftUI mix,
/// which works in a perceptual space, so a widget and the app show the same canvas.
public struct GlanceColors: Sendable {
    public let palette: GlancePalette

    public init(_ palette: GlancePalette) {
        self.palette = palette
    }

    /// The palette for the system's mode: the theme chosen in the app for that mode.
    public static func pick(_ palette: GlanceSnapshot.Palette, system: ColorScheme) -> GlanceColors {
        GlanceColors(system == .light ? palette.light : palette.dark)
    }

    /// The theme's own appearance. The widget sets it on its content, so the system's secondary
    /// styles match the canvas even when a dark theme serves Light Mode.
    public var scheme: ColorScheme { palette.isDark ? .dark : .light }

    public var bg: Color { Color(glanceHex: palette.bg) }
    public var fg: Color { Color(glanceHex: palette.fg) }
    public var accent: Color { Color(glanceHex: palette.accent) }

    private var toward: Color { palette.isDark ? .black : .white }
    /// The widget's background.
    public var canvas: Color { bg.mix(with: toward, by: GlancePalette.Mix.canvas(dark: palette.isDark)) }
    /// The tiles.
    public var sidebar: Color { bg.mix(with: toward, by: GlancePalette.Mix.sidebar(dark: palette.isDark)) }
    public var secondary: Color { fg.opacity(palette.textContrast.secondary) }
    public var tertiary: Color { fg.opacity(palette.textContrast.tertiary) }

    public var blocked: Color { Color(glanceHex: palette.ansi(3)) }
    public var error: Color { Color(glanceHex: palette.ansi(1)) }
    public var working: Color { Color(glanceHex: palette.ansi(4)) }
    public var done: Color { Color(glanceHex: palette.ansi(2)) }

    /// The color of a state, as on the agent board.
    public func state(_ urgency: GlanceDigest.Urgency) -> Color {
        switch urgency {
        case .waiting: blocked
        case .error: error
        case .working: working
        case .done: done
        case .quiet, .offline: secondary
        }
    }
}

/// The watch app draws a dark theme's colors on grounds of its own.
public extension GlanceColors {
    /// A row's platter: the sidebar's opacity over black.
    static let watchPlatter = 0.9

    /// What the watch draws text on: black, a row's platter and the top of the brand's ground.
    var watchGrounds: [TextContrast.RGB] {
        let side = sidebar.resolve(in: EnvironmentValues()), black: TextContrast.RGB = (0, 0, 0)
        let platter = TextContrast.over((Double(side.red), Double(side.green), Double(side.blue)), black, Self.watchPlatter)
        return [black, platter, GlancePalette.rgb(GlanceGlide.deepHex)]
    }

    /// The foreground's opacity for the watch's secondary text: 72%, or the least above it that
    /// reads on every one of its grounds.
    var watchSecondary: Double {
        let grounds = watchGrounds, text = GlancePalette.rgb(palette.fg)
        return stride(from: 0.72, to: 1, by: 0.02).first { opacity in
            grounds.allSatisfy { TextContrast.ratio(TextContrast.over(text, $0, opacity), $0) >= TextContrast.minimum }
        } ?? 1
    }
}

public extension Color {
    /// `#rgb` or `#rrggbb` in sRGB.
    init(glanceHex hex: String) {
        let c = GlancePalette.rgb(hex)
        self.init(.sRGB, red: c.r, green: c.g, blue: c.b, opacity: 1)
    }
}
