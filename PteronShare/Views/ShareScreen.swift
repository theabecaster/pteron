import GlanceModel
import GlanceUI
import SwiftUI

/// The share sheet's screen: what is shared, a message to go with it, and the agents to pick from.
/// Nothing is picked beforehand, so nothing goes to an agent the person didn't choose.
struct ShareScreen: View {
    @Bindable var model: ShareModel
    /// Where the agents' marks are.
    var symbols = Bundle.main
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let colors = GlanceColors.pick(model.palette, system: scheme)
        NavigationStack {
            Group {
                if let text = model.addedText { added(text, colors) } else { list(colors).disabled(model.isAdding) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(colors.canvas.ignoresSafeArea())
            .navigationTitle(Brand.appName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if model.addedText == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        button("Cancel", on: !model.isAdding, colors) { model.cancel() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        button("Add", on: model.canAdd, colors) { model.add() }
                    }
                }
            }
        }
        .foregroundStyle(colors.fg)
        .tint(colors.accent)
        // A dark theme can be the one chosen for Light Mode.
        .environment(\.colorScheme, colors.scheme)
    }

    /// The screen's text color would hide that a button is off.
    private func button(_ title: String, on: Bool, _ colors: GlanceColors, _ run: @escaping () -> Void) -> some View {
        Button(action: run) { Text(title).foregroundStyle(on ? colors.fg : colors.fg.opacity(0.35)) }.disabled(!on)
    }

    private func list(_ colors: GlanceColors) -> some View {
        List {
            if model.hint == nil {
                Section {
                    item(colors)
                    if !failed {
                        TextField("Add a message", text: $model.message, prompt: Text("Add a message").foregroundStyle(colors.secondary),
                                  axis: .vertical)
                            .lineLimit(1...4)
                        if model.messageTooLong { Text("That message is too long.").font(.caption).foregroundStyle(colors.secondary) }
                        if let trouble = model.trouble { Label(trouble, systemImage: "exclamationmark.triangle").font(.subheadline) }
                    }
                }
                .modifier(Rows(colors: colors))
            }
            if !failed {
                Section {
                    if let hint = model.hint ?? (model.picksInApp ? "Choose where it goes in \(Brand.appName)." : nil) {
                        Text(hint).foregroundStyle(colors.secondary)
                    } else {
                        ForEach(model.targets?.rows ?? []) { row($0, colors) }
                    }
                } header: {
                    Text("Send To").foregroundStyle(colors.secondary)
                } footer: {
                    if let age = model.age { Text(age).foregroundStyle(colors.secondary) }
                }
                .modifier(Rows(colors: colors))
            }
        }
        .scrollContentBackground(.hidden)
    }

    private var failed: Bool { if case .failed = model.phase { true } else { false } }

    @ViewBuilder private func item(_ colors: GlanceColors) -> some View {
        if case .failed(let why) = model.phase {
            Label(why, systemImage: "exclamationmark.triangle")
        } else if let what = model.what {
            HStack(spacing: 12) {
                Image(systemName: what.symbol).foregroundStyle(colors.accent).frame(width: 24).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(what.title).lineLimit(3).truncationMode(.middle)
                    if let detail = what.detail, !detail.isEmpty {
                        Text(detail).font(.caption).lineLimit(3).foregroundStyle(colors.secondary)
                    }
                }
            }
            .accessibilityElement(children: .combine)
        } else {
            HStack(spacing: 12) {
                ProgressView().frame(width: 24)
                Text("Getting it ready…").foregroundStyle(colors.secondary)
            }
        }
    }

    private func row(_ row: ShareTargets.Row, _ colors: GlanceColors) -> some View {
        let picked = row == model.selected
        return Button {
            model.selected = row
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(AgentGlyph.tint(kind: row.kind, colors).opacity(0.9))
                    AgentGlyph.image(kind: row.kind, symbol: row.symbol, bundle: symbols)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(colors.bg)
                }
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    let place = model.place(row)
                    if !place.isEmpty { Text(place).font(.caption).lineLimit(3).foregroundStyle(colors.secondary) }
                }
                Spacer(minLength: 0)
                if picked { Image(systemName: "checkmark").foregroundStyle(colors.accent).accessibilityHidden(true) }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(picked ? [.isButton, .isSelected] : .isButton)
    }

    private func added(_ text: String, _ colors: GlanceColors) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundStyle(colors.accent).accessibilityHidden(true)
            Text(text).multilineTextAlignment(.center)
        }
        .padding(24)
    }

    /// Row cards tinted from the theme, as in the app's Settings.
    private struct Rows: ViewModifier {
        let colors: GlanceColors

        func body(content: Content) -> some View {
            content
                .listRowBackground(colors.fg.opacity(colors.palette.isDark ? 0.06 : 0.05))
                .listRowSeparatorTint(colors.fg.opacity(0.12))
        }
    }
}
