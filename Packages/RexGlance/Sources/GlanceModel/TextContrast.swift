import Foundation

/// How strong the quiet text of a theme is: the foreground's opacity for secondary and tertiary
/// text, from the theme's own colors. Text at a fixed share of the foreground is readable in one
/// theme and too faint in the next, so the share is worked out for each: tertiary text reaches
/// `minimum`, secondary stands a step above it, and with Increase Contrast both go up. The steps
/// are parts of the way from `minimum` to the foreground's own contrast, so the order
/// foreground, secondary, tertiary holds in every theme.
public struct TextContrast: Equatable, Sendable {
    public var secondary: Double
    public var tertiary: Double

    /// The least contrast of text a person must read (WCAG AA).
    public static let minimum = 4.5

    /// - Parameters:
    ///   - bg: the theme's background, hex.
    ///   - fg: its foreground, hex.
    ///   - increased: the system's Increase Contrast is on.
    public init(bg: String, fg: String, dark: Bool, increased: Bool = false) {
        let text = GlancePalette.rgb(fg)
        // The hardest ground text sits on: a selected row over the background, or, with strong
        // colors, the background itself. The sidebar and the canvas are darker in a dark theme and
        // lighter in a light one.
        let plain = GlancePalette.rgb(bg)
        let grounds = [Self.over(text, plain, GlancePalette.Mix.rowSelected(dark: dark)), plain]
        func least(_ opacity: Double) -> Double {
            grounds.map { Self.ratio(Self.over(text, $0, opacity), $0) }.min() ?? 1
        }
        let full = least(1)
        func opacity(_ step: Double, atLeast lowest: Double) -> Double {
            // A foreground that is itself under the minimum is all there is.
            guard full > Self.minimum else { return 1 }
            let target = Self.minimum * pow(full / Self.minimum, step)
            var lo = lowest, hi = 1.0
            if least(lo) >= target { return lo }
            for _ in 0..<12 {
                let mid = (lo + hi) / 2
                if least(mid) >= target { hi = mid } else { lo = mid }
            }
            return hi
        }
        secondary = opacity(increased ? 0.8 : 0.25, atLeast: 0.55)
        tertiary = opacity(increased ? 0.6 : 0, atLeast: 0.35)
    }

    public typealias RGB = (r: Double, g: Double, b: Double)

    /// `top` at `alpha` over an opaque color, as the screen blends it.
    public static func over(_ top: RGB, _ under: RGB, _ alpha: Double) -> RGB {
        (under.r + (top.r - under.r) * alpha, under.g + (top.g - under.g) * alpha, under.b + (top.b - under.b) * alpha)
    }

    /// The WCAG 2 contrast ratio of two opaque colors, 1 to 21.
    public static func ratio(_ a: RGB, _ b: RGB) -> Double {
        let x = luminance(a), y = luminance(b)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    private static func luminance(_ c: RGB) -> Double {
        func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
    }
}
