import SwiftUI
import UIKit

/// Where a saved tab's panes go in the tab's area. Pure.
struct SavedTabLayout: Equatable {
    struct Place: Equatable {
        var pane: SavedTab.Pane
        var frame: CGRect
    }

    /// The area and the font are the ones the text was saved with: every pane is where it was, at the
    /// grid it had. Otherwise the active one has the whole area, at the grid that fits.
    var same: Bool
    var places: [Place]

    /// `canvas`: the area with the keyboard down. `rounded`: as a wide window draws a pane alone.
    /// `bar`: what lies over the area's top; a pane it reaches starts below it.
    init(_ tab: SavedTab, canvas: CGSize, look: SavedTab.Look, rounded: Bool, bar: CGFloat) {
        same = tab.look == look && abs(tab.canvas.width - canvas.width) < 1 && abs(tab.canvas.height - canvas.height) < 1
        let panes = same ? tab.panes : tab.panes.filter { $0.block == tab.active }.map {
            var alone = $0
            alone.rect = nil
            return alone
        }
        let pad = PaneLayout.splitPadding
        let area = CGSize(width: max(canvas.width - pad * 2, 0), height: max(canvas.height - tab.reach - pad * 2, 0))
        places = panes.map { pane in
            var frame: CGRect
            if let rect = pane.rect {
                frame = PaneLayout.split(rect, in: area, reach: tab.reach).offsetBy(dx: pad, dy: pad)
            } else {
                let inset = rounded ? PaneLayout.roundedPadding : 0
                frame = CGRect(x: inset, y: inset, width: max(canvas.width - inset * 2, 0), height: max(canvas.height - inset * 2, 0))
            }
            let cut = min(max(bar - frame.minY, 0), frame.height)
            frame.origin.y += cut
            frame.size.height -= cut
            return Place(pane: pane, frame: frame)
        }
    }

    /// The corners `pane` is clipped to, and so how far its text sits inside its frame.
    static func radius(_ pane: SavedTab.Pane, rounded: Bool) -> CGFloat {
        pane.rect != nil ? PaneLayout.splitRadius : rounded ? PaneLayout.singleRadius : 0
    }

    /// The grid a pane's text shows in, in `size`. Where it was, the one it had, less the rows the bar
    /// takes, unless it never fitted there (a pane mirrored at the computer's size).
    static func grid(_ pane: SavedTab.Pane, same: Bool, size: CGSize, cell: CGSize) -> (cols: Int, rows: Int) {
        let fit = TerminalLayout.fitGrid(in: size, cell: cell)
        guard same, pane.cols <= fit.cols else { return fit }
        return (pane.cols, min(pane.rows, fit.rows))
    }
}

/// What lies over the tab when its computer is not there: its saved text (`SavedTabView`), or the offline
/// screen where there is none to read. One place for a launch and for a drop. Its own view, so only it
/// draws again when the computer's phase changes.
struct SavedTabLayer: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var appWindow
    @Environment(Prefs.self) private var prefs
    @Environment(\.verticalSizeClass) private var vSize
    let mode: WindowScreen.Mode
    @Binding var sidebarVisible: Bool

    var body: some View {
        let tabs = appWindow.savedTabs
        ZStack {
            if let saved = appWindow.saved {
                if let server = model.server(saved.tab.selection.serverID) {
                    SavedTabView(tab: saved.tab, server: server, mode: mode, sidebarVisible: $sidebarVisible)
                        .id(saved.id)
                        .transition(.identity)
                }
            } else if tabs.card, let server = appWindow.current?.server {
                OfflineScreen(server: server, overTab: true, sidebarVisible: $sidebarVisible)
                    .transition(.opacity)
            }
        }
        // Tab mode: below the strip, which stays in reach, so another computer's sessions are a tap away.
        .padding(.top, prefs.navigation == .tabs ? (vSize == .compact ? 34 : 44) : 0)
        .animation(.easeInOut(duration: 0.35), value: tabs.card)
        .onChange(of: tabs.facts, initial: true) { _, _ in tabs.look() }
    }
}

/// A tab's saved text in the tab's place: the title line, what is wrong while its computer is out of
/// reach, and the panes, to scroll, select and copy.
struct SavedTabView: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var appWindow
    @Environment(Prefs.self) private var prefs
    @Environment(\.colorScheme) private var scheme
    @Environment(\.verticalSizeClass) private var vSize
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalBarEdge) private var barEdge
    @Environment(\.keyboardRoom) private var keyboardRoom
    @Environment(\.composeRoom) private var composeRoom
    @Environment(\.windowBottom) private var windowBottom
    let tab: SavedTab
    let server: ServerConnection
    let mode: WindowScreen.Mode
    @Binding var sidebarVisible: Bool

    /// The active pane's text is on the screen. Until then the view only keeps touches from what is
    /// under it, so that never gives way to an empty pane.
    @State private var drawn = false
    @State private var details = false
    /// How long the first frame may take before the view shows as it is.
    private static let firstFrame: Duration = .milliseconds(300)

    var body: some View {
        let theme = prefs.theme(for: scheme)
        ZStack {
            Color.clear.contentShape(Rectangle())
            content(theme).opacity(drawn ? 1 : 0)
        }
        .overlay {
            if details, server.showsOffline {
                OfflineScreen(server: server, overTab: true, onClose: { details = false }, sidebarVisible: $sidebarVisible)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: details)
        .onChange(of: server.showsOffline) { _, offline in if !offline { details = false } }
        .task {
            try? await Task.sleep(for: Self.firstFrame)
            if !Task.isCancelled { drawn = true }
        }
    }

    private func content(_ theme: TermTheme) -> some View {
        VStack(spacing: 0) {
            if prefs.navigation == .sidebar { titleLine(theme) }
            panes(theme)
            if case .wide(_?) = mode { Spacer(minLength: 0) }
        }
        .background(theme.chrome.canvas.ignoresSafeArea())
    }

    // MARK: The title line

    private var titleHeight: CGFloat { TitleLine.barHeight(typeSize, compact: vSize == .compact) }

    /// As the live tab's title bar, with nothing in it that acts on the tab.
    private func titleLine(_ theme: TermTheme) -> some View {
        HStack(spacing: 0) {
            // With a vertical bar the toggle is there.
            if barEdge == nil {
                IconButton(symbol: "sidebar.left", label: sidebarVisible ? "Hide Sidebar" : "Show Sidebar",
                           height: titleHeight) { sidebarVisible.toggle() }
            }
            HStack(spacing: TitleLine.gap) {
                Text(tab.title)
                    .font(.subheadline.weight(.semibold))
                    .truncationMode(tab.title.contains("/") ? .middle : .tail)
                lastSeen.foregroundStyle(theme.chrome.tertiary).layoutPriority(1)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
        .font(.system(size: 17))
        .foregroundStyle(theme.fg)
        .dynamicTypeSize(...TitleLine.typeLimit)
        .frame(height: titleHeight)
        .padding(.leading, barEdge == nil ? 4 : 12)
        .padding(.trailing, 12)
        .clearsWindowControls()
        .background(theme.chrome.canvas)
    }

    private var lastSeen: some View {
        TimelineView(.periodic(from: .now, by: 30)) { t in
            Text(LastSeen.text(tab.date, now: t.date)).font(.caption)
        }
    }

    // MARK: The panes

    /// Above the crease in tabletop, as the live panes are.
    private var limit: CGFloat {
        guard case .wide(let t?) = mode else { return .infinity }
        return max(t.top - (prefs.navigation == .tabs ? (vSize == .compact ? 34 : 44) : titleHeight), 1)
    }

    /// Laid out as `WindowScreen` lays out the live ones, so they are in the same place to the pixel.
    private func panes(_ theme: TermTheme) -> some View {
        let rounded = mode != .narrow, tabletop = limit < .infinity
        let bottom = PaneBottom(window: windowBottom, keyboardRoom: keyboardRoom, card: composeRoom,
                                padding: PaneLayout.bottomPadding(splits: tab.panes.contains { $0.rect != nil }, rounded: rounded),
                                tolerance: PaneBottom.tolerance(fontSize: prefs.fontSize), reaches: !tabletop)
        let offline = server.showsOffline
        return GeometryReader { geo in
            // The keyboard leaves as the view comes: the panes stand where they will without it.
            let canvas = PaneLayout.restCanvas(now: geo.size, room: keyboardRoom, card: composeRoom, home: bottom.restReach, limit: limit)
            let look = SavedTab.Look(font: model.fonts.face?.choice.regular ?? "", size: prefs.fontSize)
            let layout = SavedTabLayout(tab, canvas: canvas, look: look, rounded: rounded, bar: offline ? OfflineBar.height : 0)
            ZStack(alignment: .topLeading) {
                ForEach(layout.places, id: \.pane.block) { place in
                    pane(place, layout.same, rounded, theme)
                }
            }
            .frame(width: canvas.width, height: canvas.height, alignment: .topLeading)
            .accessibilityHidden(true)
        }
        .frame(maxHeight: limit)
        .clipped()
        .overlay(alignment: .top) {
            VStack(alignment: .trailing, spacing: 0) {
                if offline { OfflineBar(server: server, theme: theme) { details = true } }
                if prefs.navigation == .tabs { chip(theme) }
            }
        }
        .padding(.bottom, bottom.trim)
        .ignoresSafeArea([.container, .keyboard], edges: bottom.reachesEdge ? .bottom : [])
        .background(theme.bg.ignoresSafeArea(.all, edges: .bottom))
    }

    private func pane(_ place: SavedTabLayout.Place, _ same: Bool, _ rounded: Bool, _ theme: TermTheme) -> some View {
        let radius = SavedTabLayout.radius(place.pane, rounded: rounded), inset = PaneLayout.clearance(radius: radius)
        let split = place.pane.rect != nil, active = place.pane.block == tab.active
        let size = CGSize(width: max(place.frame.width - inset * 2, 0), height: max(place.frame.height - inset * 2, 0))
        return SavedPane(pane: place.pane, same: same, size: size, face: model.fonts.face, fontSize: prefs.fontSize, theme: theme,
                         tabs: appWindow.savedTabs) { if active { drawn = true } }
            // Another theme or font is another terminal.
            .id(SavedPane.Kind(theme: theme.id, face: model.fonts.face, size: prefs.fontSize))
            .padding(inset)
            .background(theme.bg)
            .clipShape(RoundedRectangle(cornerRadius: radius))
            .overlay {
                if split {
                    RoundedRectangle(cornerRadius: radius)
                        .stroke(active ? theme.chrome.activeBorder : theme.chrome.divider, lineWidth: active ? 1.5 : 1)
                }
            }
            .frame(width: place.frame.width, height: place.frame.height)
            .offset(x: place.frame.minX, y: place.frame.minY)
    }

    /// Tab mode has no title line of its own: the strip shows the live tabs.
    private func chip(_ theme: TermTheme) -> some View {
        lastSeen
            .foregroundStyle(theme.chrome.secondary)
            .dynamicTypeSize(...TitleLine.typeLimit)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(theme.chrome.canvas).overlay(Capsule().stroke(theme.chrome.divider, lineWidth: 1)))
            .padding(8)
            .allowsHitTesting(false)
    }
}

/// One saved pane in SwiftUI. It is made once; only its size changes.
private struct SavedPane: UIViewRepresentable {
    struct Kind: Hashable {
        var theme: String
        var face: TerminalFace?
        var size: Double
    }

    let pane: SavedTab.Pane
    let same: Bool
    let size: CGSize
    let face: TerminalFace?
    let fontSize: Double
    let theme: TermTheme
    let tabs: SavedTabs
    let drawn: @MainActor () -> Void

    func makeUIView(context: Context) -> SavedPaneView {
        let v = SavedPaneView(face: face, fontSize: fontSize, theme: theme)
        v.onLift = { [weak tabs] in tabs?.look() }
        tabs.readers.add(v)
        v.show(text: pane.text, cols: pane.cols, rows: pane.rows, fitting: grid(v), drawn: drawn)
        return v
    }

    func updateUIView(_ v: SavedPaneView, context: Context) {
        let g = grid(v)
        v.fit(cols: g.cols, rows: g.rows)
    }

    private func grid(_ v: SavedPaneView) -> (cols: Int, rows: Int) {
        SavedTabLayout.grid(pane, same: same, size: size, cell: v.term.cellSize)
    }
}
