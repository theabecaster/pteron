import Foundation
import SwiftUI
import Testing
@testable import Pteron

/// Draws the session pickers' rows (the session chip's popover and the palette) in every agent
/// state, light and dark, at the default text size and the largest, with a long name in a
/// narrow width, and checks that a state never moves the name: the badge's slot is always
/// there. The pictures go to the test host's temporary folder, under `session-state-renders`:
/// `xcrun simctl get_app_container <sim> dev.abrahamgonzalez.rexduo data` + `/tmp/session-state-renders`.
@MainActor
@Suite struct SessionStateRenderTests {
    private static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("session-state-renders", isDirectory: true)
    private static let scale: CGFloat = 3
    private static let longName = "a-very-long-session-name-for-the-agents-of-the-api"

    private static let states: [(String, SessionState)] = [
        ("idle", SessionState()),
        ("working", SessionState(top: "working")),
        ("permission", SessionState(top: "blocked", waiting: 1, why: "permission")),
        ("question", SessionState(top: "blocked", waiting: 1, why: "question")),
        ("password", SessionState(top: "blocked", waiting: 1, why: "auth")),
        ("two waiting", SessionState(top: "blocked", waiting: 2)),
        ("error", SessionState(top: "error")),
        ("done", SessionState(top: "done")),
    ]

    private static let themes: [(String, TermTheme, ColorScheme)] = [
        ("light", ThemeStore.theme(Prefs.defaultLightTheme), .light),
        ("dark", ThemeStore.theme(Prefs.defaultDarkTheme), .dark),
    ]

    private static let sizes: [(String, DynamicTypeSize)] = [("default", .large), ("ax5", .accessibility5)]

    private let model: AppModel

    init() throws {
        let suite = "session-state-renders-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        model = AppModel(prefs: Prefs(defaults: defaults), connect: false)
    }

    // MARK: Rows

    private func popoverRow(_ name: String, _ state: SessionState, current: Bool = false, dim: Bool = false,
                            theme: TermTheme, size: DynamicTypeSize) -> SessionRowLabel {
        let s = SessionPopover.Session(session: "s1", machine: UUID(), name: name, current: current, state: state,
                                       dim: dim, open: nil, menu: [])
        return SessionRowLabel(session: s, theme: theme, lines: size.isAccessibilitySize ? 2 : 1)
    }

    private func paletteRow(_ name: String, _ state: SessionState, subtitle: String? = nil, theme: TermTheme) -> GoToRowView {
        let words = [subtitle ?? "2 tabs", state.words].compactMap { $0 }.joined(separator: " · ")
        let row = GoToModel.Row(id: .session(UUID(), "s1"), title: name, subtitle: subtitle ?? words, symbol: "rectangle.stack",
                                badge: .session(state: state.top), kind: "Session")
        return GoToRowView(row: row, selected: false, theme: theme)
    }

    private func framed(_ view: some View, width: CGFloat, theme: TermTheme, scheme: ColorScheme,
                        size: DynamicTypeSize) -> some View {
        view
            .frame(width: width)
            .foregroundStyle(theme.fg)
            .background(theme.chrome.sidebar)
            .environment(\.colorScheme, scheme)
            .environment(\.dynamicTypeSize, size)
            .environment(model).environment(model.front)
    }

    private func image(_ view: some View) throws -> CGImage {
        let renderer = ImageRenderer(content: view)
        renderer.scale = Self.scale
        return try #require(renderer.cgImage)
    }

    /// The image's pixels left of `trailing` points from its right edge.
    private func leftPart(_ image: CGImage, trailing: CGFloat) throws -> Data {
        let keep = image.width - Int(trailing * Self.scale)
        let cropped = try #require(image.cropping(to: CGRect(x: 0, y: 0, width: keep, height: image.height)))
        // Drawn into a known format, so equal pixels give equal bytes.
        let space = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(data: nil, width: keep, height: image.height, bitsPerComponent: 8, bytesPerRow: keep * 4,
                                         space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: keep, height: image.height))
        let data = try #require(ctx.data)
        return Data(bytes: data, count: keep * 4 * image.height)
    }

    // MARK: Pictures

    private func sheet(_ cells: [(String, AnyView)]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                VStack(alignment: .leading, spacing: 3) {
                    cell.1
                    Text(cell.0).font(.system(size: 10, design: .monospaced)).foregroundStyle(.gray)
                        .dynamicTypeSize(.large)
                }
            }
        }
        .padding(14)
        .background(Color(white: 0.5))
    }

    private func save(_ view: some View, _ name: String) throws {
        let renderer = ImageRenderer(content: view)
        renderer.scale = Self.scale
        let image = try #require(renderer.uiImage, "\(name)")
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        try #require(image.pngData()).write(to: Self.folder.appendingPathComponent(name + ".png"))
    }

    @Test func popoverRowsInEveryState() throws {
        for (themeName, theme, scheme) in Self.themes {
            for (sizeName, size) in Self.sizes {
                let width: CGFloat = size.isAccessibilitySize ? 380 : 260
                var cells: [(String, AnyView)] = []
                for (name, state) in Self.states {
                    cells.append((name, AnyView(framed(popoverRow("pteron", state, theme: theme, size: size), width: width,
                                                       theme: theme, scheme: scheme, size: size))))
                }
                cells.append(("current, permission", AnyView(framed(popoverRow("pteron", Self.states[2].1, current: true, theme: theme, size: size),
                                                                    width: width, theme: theme, scheme: scheme, size: size))))
                cells.append(("offline (no state)", AnyView(framed(popoverRow("pteron", SessionState(), dim: true, theme: theme, size: size),
                                                                   width: width, theme: theme, scheme: scheme, size: size))))
                for (name, state) in [Self.states[0], Self.states[2], Self.states[1]] {
                    cells.append(("long, narrow, \(name)", AnyView(framed(popoverRow(Self.longName, state, theme: theme, size: size),
                                                                          width: 170, theme: theme, scheme: scheme, size: size))))
                }
                try save(sheet(cells), "popover-\(themeName)-\(sizeName)")
            }
        }
    }

    @Test func paletteRowsInEveryState() throws {
        for (themeName, theme, scheme) in Self.themes {
            for (sizeName, size) in Self.sizes {
                let width: CGFloat = size.isAccessibilitySize ? 420 : 360
                var cells: [(String, AnyView)] = []
                for (name, state) in Self.states {
                    cells.append((name, AnyView(framed(paletteRow("pteron", state, theme: theme), width: width,
                                                       theme: theme, scheme: scheme, size: size))))
                }
                for (name, state) in [Self.states[0], Self.states[2], Self.states[1]] {
                    cells.append(("long, narrow, \(name)", AnyView(framed(paletteRow(Self.longName, state, theme: theme),
                                                                          width: 240, theme: theme, scheme: scheme, size: size))))
                }
                try save(sheet(cells), "palette-\(themeName)-\(sizeName)")
            }
        }
    }

    // MARK: No jumps

    /// A long name in a narrow popover row: every state leaves the name exactly where idle has
    /// it, at both sizes.
    @Test func aStateNeverMovesThePopoversName() throws {
        let (_, theme, scheme) = Self.themes[1]
        for (_, size) in Self.sizes {
            // The slot and the row's trailing inset are right of what is compared.
            let trailing = StripStyle.stateSlot + StripStyle.rowInset - StripStyle.highlightInset + 1
            func left(_ state: SessionState) throws -> (Data, Int) {
                let img = try image(framed(popoverRow(Self.longName, state, theme: theme, size: size), width: 170,
                                           theme: theme, scheme: scheme, size: size))
                return (try leftPart(img, trailing: trailing), img.height)
            }
            let idle = try left(SessionState())
            for (name, state) in Self.states.dropFirst() {
                let other = try left(state)
                #expect(other.1 == idle.1, "\(name) at \(size): the row's height changed")
                #expect(other.0 == idle.0, "\(name) at \(size): the name moved")
            }
        }
    }

    /// The same for a palette row: with the subtitle held, the badge changes nothing left of
    /// its slot.
    @Test func aBadgeNeverMovesThePalettesTitle() throws {
        let (_, theme, scheme) = Self.themes[0]
        for (_, size) in Self.sizes {
            let trailing = GoToBadge.slot + 14 + 1
            func left(_ state: SessionState) throws -> (Data, Int) {
                let img = try image(framed(paletteRow(Self.longName, state, subtitle: "2 tabs", theme: theme), width: 240,
                                           theme: theme, scheme: scheme, size: size))
                return (try leftPart(img, trailing: trailing), img.height)
            }
            let idle = try left(SessionState())
            for (name, state) in Self.states.dropFirst() {
                let other = try left(state)
                #expect(other.1 == idle.1, "\(name) at \(size): the row's height changed")
                #expect(other.0 == idle.0, "\(name) at \(size): the title moved")
            }
        }
    }
}
