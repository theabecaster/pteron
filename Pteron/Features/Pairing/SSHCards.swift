import GlanceModel
import RexSSH
import SwiftUI
import UIKit

/// The pages of Connect with SSH (`SSHModel`), each a card of the pairing sheet. The computer's own
/// card and the Beacon offer after them are the sheet's.
struct SSHCards: View {
    @Bindable var model: SSHModel
    let theme: TermTheme
    let close: () -> Void
    /// Only here until Sign In, which hands it on and empties the field.
    @State private var password = ""
    @State private var confirmsIdentity = false
    @FocusState private var focus: Field?
    private enum Field { case address, user, password }

    var body: some View {
        switch model.step {
        case .form: form
        case .working(let work):
            PairingCard(theme: theme, glyph: .spinner, title: Self.title(work), message: model.place?.shown ?? "", monospacedMessage: true) {
                SecondaryButton(title: "Cancel", theme: theme, action: back)
            }
        case .identify(let key, let trusted): identify(key, trusted: trusted)
        case .password(let refused): passwordPage(refused: refused)
        case .key(let reason): keyPage(reason)
        case .problem(let problem): problemPage(.ssh(problem, name: model.name, url: model.place?.url ?? "", typed: model.typedName))
        case .done: EmptyView()
        }
    }

    /// For a computer that is in the app there are no fields to go back to.
    private func back() {
        password = ""
        if model.again == nil { model.back() } else { close() }
    }

    private static func title(_ work: SSHModel.Work) -> String {
        switch work {
        case .connecting: "Connecting…"
        case .signingIn: "Signing In…"
        case .startingRex: "Starting Rex…"
        }
    }

    // MARK: Pages

    static let formNote = "On a Mac, first turn on Remote Login: System Settings → General → Sharing. "
        + "This \(DeviceWord.current) must be able to reach the computer: the same Wi-Fi, a VPN or a public address. "
        + "Windows computers need Tailscale."

    private var form: some View {
        PairingCard(theme: theme, glyph: .symbol("terminal"), title: "Connect with SSH", message: Self.formNote) {
            PrimaryButton(title: "Continue", busy: false, theme: theme, action: proceed)
                .disabled(model.typed == nil)
            SecondaryButton(title: "Cancel", theme: theme, action: close)
        } header: {
            VStack(spacing: 10) {
                field("Address", text: $model.address, prompt: "studio.local", is: .address)
                    .keyboardType(.URL)
                    .submitLabel(.next)
                    .onSubmit { focus = .user }
                field("User Name", text: $model.user, prompt: "Your user name on that computer", is: .user)
                    .textContentType(.username)
                    .submitLabel(.continue)
                    .onSubmit(proceed)
            }
            .padding(.top, 8)
            .padding(.bottom, 14)
        }
        .onAppear { if model.address.isEmpty { focus = .address } }
    }

    private func proceed() {
        guard model.typed != nil else { return }
        Haptic.tap()
        focus = nil
        model.proceed()
    }

    /// Prints the fingerprint of each of the computer's keys, in any of its shells.
    static let checkCommand = "cat /etc/ssh/ssh_host_*_key.pub | ssh-keygen -lf -"

    private func identify(_ key: HostKey, trusted: HostKey?) -> some View {
        PairingCard(theme: theme, glyph: .symbol(trusted == nil ? "questionmark.circle" : "exclamationmark.triangle"),
                    title: trusted == nil ? "Is This Your Computer?" : "The Identity of \(model.name) Has Changed",
                    message: trusted == nil ? "\(Brand.appName) has sent it nothing yet. It shows this fingerprint:"
                        : "If you didn't reinstall it, don't connect. Another computer may be answering in its place.") {
            VStack(spacing: 12) {
                if let trusted {
                    fingerprint(trusted, "Before")
                    fingerprint(key, "Now")
                } else {
                    fingerprint(key, nil)
                }
                Text("To check it, run this on the computer. One of its lines must show the same.")
                    .font(.footnote)
                    .foregroundStyle(theme.chrome.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                CommandChip(command: Self.checkCommand, theme: theme)
            }
            .padding(.bottom, 14)
            if trusted == nil {
                PrimaryButton(title: "Trust and Continue", busy: false, theme: theme) {
                    Haptic.tap()
                    model.trust()
                }
                SecondaryButton(title: "Cancel", theme: theme, action: back)
            } else {
                PrimaryButton(title: "Cancel", busy: false, theme: theme, action: back)
                SecondaryButton(title: "Trust New Identity…", theme: theme) { confirmsIdentity = true }
                    .alert("Trust the New Identity?", isPresented: $confirmsIdentity) {
                        Button("Trust New Identity", role: .destructive) { model.trust() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Only if you know why it changed, or its fingerprint is the one that \(model.name) shows.")
                    }
            }
        }
    }

    private func fingerprint(_ key: HostKey, _ label: String?) -> some View {
        VStack(spacing: 2) {
            if let label {
                Text(label).font(.caption).foregroundStyle(theme.chrome.secondary)
            }
            Text(key.fingerprint.breakingAnywhere)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(theme.fg)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(["Fingerprint", label].compactMap { $0 }.joined(separator: " "))
        .accessibilityValue(key.fingerprint)
    }

    static func passwordNote(_ name: String) -> String {
        "\(Brand.appName) adds a key for this \(DeviceWord.current) to ~/.ssh/authorized_keys in your account on \(name), and doesn't keep the password."
    }

    private func passwordPage(refused: Bool) -> some View {
        PairingCard(theme: theme, glyph: .symbol("lock"), title: "Sign In", message: Self.passwordNote(model.name)) {
            PrimaryButton(title: "Sign In", busy: false, theme: theme, action: signIn)
                .disabled(password.isEmpty)
            SecondaryButton(title: "Use a Key Instead", theme: theme) {
                password = ""
                model.useKey()
            }
            SecondaryButton(title: "Cancel", theme: theme, action: back)
        } header: {
            VStack(spacing: 10) {
                account
                SecureField("Password", text: $password, prompt: Text("Password").foregroundStyle(theme.chrome.tertiary))
                    .focused($focus, equals: .password)
                    .submitLabel(.go)
                    .onSubmit(signIn)
                    .modifier(FieldBox(theme: theme))
                if refused {
                    Text("\(Messages.capitalized(model.name)) didn't accept that password.")
                        .font(.footnote)
                        .foregroundStyle(theme.fg)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.bottom, 14)
        }
        .onAppear { focus = .password }
        .onDisappear { password = "" }
    }

    /// The user and the computer, as `alex@studio.local`.
    private var account: some View {
        Text((model.place?.shown ?? "").breakingAnywhere)
            .accessibilityLabel(model.place?.shown ?? "")
            .font(.system(.footnote, design: .monospaced))
            .foregroundStyle(theme.chrome.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func signIn() {
        guard !password.isEmpty else { return }
        Haptic.tap()
        let typed = password
        password = ""
        model.signIn(password: typed)
    }

    /// `address`: the one that is being added. The person has several computers, and the command
    /// belongs on this one.
    static func keyNote(_ reason: SSHModel.KeyReason, name: String, user: String, address: String) -> String {
        let computer = Messages.capitalized(name), file = "~/.ssh/authorized_keys"
        let add = "Run this on the computer at \(address), signed in there as \(user). "
            + "It adds the key of this \(DeviceWord.current) to \(file). On any other computer it adds nothing."
        return switch reason {
        case .asked: add
        case .noPasswords: "\(computer) doesn't take a password. \(add)"
        case .notWritten: "\(Brand.appName) couldn't add the key on \(name). \(add)"
        case .notAccepted: "\(computer) doesn't accept the key of this \(DeviceWord.current) yet. \(add) If it says that the key is there already, look at its entry in that file."
        case .refusedThere: "\(computer) has the key of this \(DeviceWord.current) but doesn't accept it: look at its entry in \(file) there. "
            + "This command, run on the computer at \(address) as \(user), corrects the file's permissions."
        }
    }

    private func keyPage(_ reason: SSHModel.KeyReason) -> some View {
        PairingCard(theme: theme, glyph: .symbol("key"), title: "Use a Key",
                    message: Self.keyNote(reason, name: model.name, user: model.place?.user ?? "", address: model.place?.host ?? "")) {
            if let command = model.command {
                CommandChip(command: command, theme: theme)
                ShareLink(item: command) {
                    Text("Share")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(theme.accent)
                        .frame(minWidth: 200, minHeight: 44)
                        .contentShape(Rectangle())
                }
            } else {
                Text("\(Brand.appName) couldn't make a key on this \(DeviceWord.current).")
                    .font(.footnote)
                    .foregroundStyle(theme.fg)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 10)
            }
            PrimaryButton(title: "Try Again", busy: false, theme: theme) {
                Haptic.tap()
                model.tryAgain()
            }
            SecondaryButton(title: "Cancel", theme: theme, action: back)
        } header: {
            account.padding(.bottom, 10)
        }
    }

    private func problemPage(_ problem: PairingProblem) -> some View {
        PairingCard(theme: theme, glyph: .glitch(problem.symbol), title: problem.title, message: problem.message) {
            if let detail = problem.detail {
                Text(detail)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(theme.chrome.secondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 14)
            }
            if problem.actions.contains(.startRex) {
                PrimaryButton(title: "Start Rex", busy: false, theme: theme) {
                    Haptic.tap()
                    model.startRex()
                }
                SecondaryButton(title: "Try Again", theme: theme) { model.tryAgain() }
            } else {
                PrimaryButton(title: "Try Again", busy: false, theme: theme) {
                    Haptic.tap()
                    model.tryAgain()
                }
            }
            SecondaryButton(title: "Cancel", theme: theme, action: back)
        }
    }

    private func field(_ title: String, text: Binding<String>, prompt: String, is field: Field) -> some View {
        TextField(title, text: text, prompt: Text(verbatim: prompt).foregroundStyle(theme.chrome.tertiary))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .focused($focus, equals: field)
            .modifier(FieldBox(theme: theme))
            .accessibilityLabel(title)
    }

    /// A field on a card: a page's rows have their own (`settingsRows`).
    private struct FieldBox: ViewModifier {
        let theme: TermTheme
        func body(content: Content) -> some View {
            content
                .foregroundStyle(theme.fg)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(theme.fg.opacity(theme.isDark ? 0.06 : 0.05)))
        }
    }
}

extension String {
    /// For an address or a fingerprint on several lines: it may break after any character. Text
    /// breaks a long word with a hyphen, which would read as a part of it. Only to look at: the
    /// spaces of no width between the characters would be copied along.
    var breakingAnywhere: String { map(String.init).joined(separator: "\u{200B}") }
}
