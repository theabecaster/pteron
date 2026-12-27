import GlanceModel
import SwiftUI
import UIKit

/// Settings → Appearance: the font of the panes, picked in the system's own picker. While it is
/// another font than Pteron's, a second row goes back.
struct FontRows: View {
    @Environment(AppModel.self) private var model
    @Environment(Prefs.self) private var prefs
    let theme: TermTheme
    @State private var picking = false

    static let useOwn = "Use \(Brand.appName)'s Font"
    static let notFixedWidth = "That font isn't fixed-width. Choose another."
    static let notFound = "That font isn't available. Choose another."

    /// What the row says.
    static func value(_ choice: FontChoice?, missing: Bool) -> String {
        guard let choice else { return "Meslo" }
        return missing ? "Not Installed" : choice.family
    }

    var body: some View {
        Button { picking = true } label: {
            LabeledContent {
                Text(Self.value(prefs.terminalFont, missing: model.fonts.missing))
            } label: {
                Text("Font").foregroundStyle(theme.fg)
            }
        }
        .sheet(isPresented: $picking) {
            FontPicker { picked in
                picking = false
                if let picked { choose(picked) }
            }
            .ignoresSafeArea()
        }
        if prefs.terminalFont != nil {
            Button(Self.useOwn) { model.fonts.useOwn() }
        }
    }

    private func choose(_ choice: FontChoice) {
        let fonts = model.fonts
        Task {
            let problem: String
            switch await fonts.choose(choice) {
            case .notFixedWidth: problem = Self.notFixedWidth
            case .missing: problem = Self.notFound
            case .ready, nil: return
            }
            Notice.shared.show(problem)
            AccessibilityNotification.Announcement(problem).post()
        }
    }
}

/// The system's font picker: families of fixed-width fonts.
private struct FontPicker: UIViewControllerRepresentable {
    /// The picker is over, with the family picked or nil.
    let done: @MainActor (FontChoice?) -> Void

    func makeUIViewController(context: Context) -> UIFontPickerViewController {
        let configuration = UIFontPickerViewController.Configuration()
        configuration.includeFaces = false
        configuration.filteredTraits = .traitMonoSpace
        let picker = UIFontPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIFontPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    final class Coordinator: NSObject, UIFontPickerViewControllerDelegate {
        private let done: @MainActor (FontChoice?) -> Void
        init(done: @escaping @MainActor (FontChoice?) -> Void) { self.done = done }

        func fontPickerViewControllerDidCancel(_ picker: UIFontPickerViewController) { done(nil) }

        func fontPickerViewControllerDidPickFont(_ picker: UIFontPickerViewController) {
            done(picker.selectedFontDescriptor.map { FontChoice($0) })
        }
    }
}
