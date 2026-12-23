import SwiftUI

/// The notice over the pane whose program asked to open a link (`LinkCenter`). Nothing, and no
/// layer over the terminal, while there is none.
struct LinkNoticeSlot: View {
    let serverID: UUID
    let blockID: String
    @Environment(AppModel.self) private var model: AppModel?
    @Environment(Prefs.self) private var prefs
    @Environment(\.colorScheme) private var scheme

    private var item: LinkCenter.Item? {
        guard let item = model?.links.shown, item.place.blockID == blockID, item.place.serverID == serverID else { return nil }
        return item
    }

    var body: some View {
        ZStack {
            if let item, let links = model?.links {
                LinkNotice(host: item.link.shown, theme: prefs.theme(for: scheme),
                           onOpen: { links.tapped(item.id) }, onDismiss: { links.dismiss(item.id) })
                    .id(item.id)
                    .onAppear { links.appeared(item.id) }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.25), value: item?.id)
    }
}

/// The capsule: the link's host and Open, drawn as `NoticeBanner` draws a notice with a button.
struct LinkNotice: View {
    let host: String
    let theme: TermTheme
    let onOpen: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            // Cut at its start: the end of a host is the site it belongs to.
            Text(host)
                .font(.footnote)
                .lineLimit(1)
                .truncationMode(.head)
                .foregroundStyle(theme.fg)
                .accessibilityLabel("Link to \(host)")
            Button(action: onOpen) {
                Text("Open")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(theme.accent)
                    .fixedSize()
                    .frame(minHeight: 44)
                    .padding(.horizontal, 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -9)
            .padding(.horizontal, -14)
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(Capsule().fill(theme.chrome.sidebar))
        .overlay(Capsule().stroke(theme.chrome.divider, lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
        .contentShape(Capsule())
        .onTapGesture(perform: onDismiss)
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .frame(maxWidth: 520, minHeight: 44)
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape, onDismiss)
    }
}
