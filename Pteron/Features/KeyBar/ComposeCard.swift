import RexKit
import UIKit

/// Compose (docs/terminal.md, Compose): a card above the key bar's keys with a plain iOS text
/// field, for writing a whole message with autocorrect, capitals, selection and dictation, and
/// sending it to the pane at once. The key bar shows it while compose is open for its pane, as tall
/// as the text it opens with needs (`height(width:category:)`), and keeps that height while the
/// person types, so typing never resizes the panes; longer text scrolls inside it.
/// A grab handle across the top closes it with a drag down, + opens the attach menu and ↑ sends.
@MainActor
final class ComposeCard: UIView, UITextViewDelegate, UIGestureRecognizerDelegate {
    let field = ComposeField()
    private let glass = UIVisualEffectView()
    private let handle = UIView()
    private let grab = ComposeHandle()
    private let placeholderLabel = UILabel()
    private let attachButton = UIButton(type: .custom)
    private let sendButton = UIButton(type: .custom)
    /// The draft's files between + and ↑: what they are and how far, then ✕. In the one-row card
    /// a paperclip with their number, and the same as a menu.
    private let filesButton = UIButton(type: .custom)
    private let removeButton = UIButton(type: .custom)
    private let pan = UIPanGestureRecognizer()
    /// Where the finger touched down on the card, for the handle's drag.
    private var dragStart: CGPoint?
    private var theme: TermTheme = ThemeStore.fallback

    /// ↑ (or ⌘Return on a hardware keyboard) with text in the field.
    var onSend: (() -> Void)?
    /// The handle dragged down, or activated with VoiceOver.
    var onClose: (() -> Void)?
    /// The field's text changed.
    var onChange: ((String) -> Void)?
    /// A key typed while the key bar's ctrl, option or cmd is on goes to the bar, which sends it
    /// to the pane, not into the message. True when the bar took it.
    var takesModifiedKey: ((String) -> Bool)?
    /// The attach menu, built each time it opens (the same menu as the attach key's).
    var attachMenu: (() -> UIMenu)?
    /// The draft's files; nil without any. ↑ is off until they are ready.
    var capsule: DraftCapsule? { didSet { if capsule != oldValue { showCapsule() } } }
    var onFilesTap: ((DraftCapsule.Tap) -> Void)?
    var onFileRemove: ((UUID) -> Void)?
    /// The attach key's reason to show +, which the key bar sets, and Compose's own: Recent Messages.
    var attachAvailable = false { didSet { if attachAvailable != oldValue { showAttach() } } }
    var hasMessages = false { didSet { if hasMessages != oldValue { showAttach() } } }
    /// "Message Claude Code ~/pteron" (`ComposePlaceholder`).
    var placeholder = ComposePlaceholder.plain {
        didSet {
            placeholderLabel.text = placeholder
            field.accessibilityLabel = placeholder
        }
    }
    /// Over the text of a message that may be in the pane already (`ComposeDraft.maybeTyped`).
    private let note = UILabel()
    var maybeTyped = false {
        didSet {
            guard maybeTyped != oldValue else { return }
            note.isHidden = !maybeTyped
            field.textContainerInset.top = maybeTyped ? 3 : 8
            showCapsule()
        }
    }
    /// Why nothing can be sent yet, for VoiceOver; ↑ is off until it is nil.
    var waiting: String? {
        didSet {
            guard waiting != oldValue else { return }
            sendButton.accessibilityValue = waiting
            refreshSend()
        }
    }
    /// Under a short window the card is one row: + , the field, ↑.
    private var compact = false

    /// The card's least height, and its height for an empty message. Taller only for text above
    /// the system's default size, by what its lines need.
    static func height(compact: Bool, category: UIContentSizeCategory = .large) -> CGFloat {
        let base: CGFloat = compact ? 52 : 112
        guard category > .large else { return base }
        let line = font(compact: compact, category: category).lineHeight
        // Compact: one line. Else the default card's line and two thirds.
        return max(base, (compact ? line + 28 : 78 + line * 1.67).rounded(.up))
    }

    /// What the default card has above, below and between the field and its row of buttons.
    private static let chrome: CGFloat = 62
    /// How much taller than `height(compact:category:)` a text makes the card at most.
    static let growth: CGFloat = 60

    /// The card's height for the text in the field: all of it up to four lines, three where the
    /// text is large. The key bar asks when compose opens and when something is added, never while
    /// the person types. `width` is the card's.
    func height(width: CGFloat, category: UIContentSizeCategory) -> CGFloat {
        let base = Self.height(compact: compact, category: category)
        guard !compact, field.hasText, let line = field.font?.lineHeight else { return base }
        // Whole lines, whether it is scrolled to its start or to its end.
        let most = [4, 3].map { field.textContainerInset.top + $0 * line + Self.chrome }.first { $0 <= base + Self.growth } ?? base
        // A long text needs no measuring, which would lay out all of it.
        let needed = field.text.utf16.count > 2000 ? most
            : field.sizeThatFits(CGSize(width: max(width - 24, 1), height: .greatestFiniteMagnitude)).height + Self.chrome
        return max(base, min(needed, most).rounded(.up))
    }

    /// The system's text font at the person's text size, up to a size that leaves the pane and
    /// the keyboard their room.
    static func font(compact: Bool, category: UIContentSizeCategory) -> UIFont {
        UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 17), maximumPointSize: compact ? 28 : 40,
                                                      compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
    }

    /// The window's height or the text size changed.
    func fit(compact: Bool, category: UIContentSizeCategory) {
        if self.compact != compact {
            self.compact = compact
            showCapsule()
        }
        let font = Self.font(compact: compact, category: category)
        note.font = .systemFont(ofSize: compact ? 10 : 12)
        if field.font != font {
            field.font = font
            placeholderLabel.font = font
        }
        setNeedsLayout()
    }

    static let radius: CGFloat = 22
    private static let button: CGFloat = 36
    /// ✕ inside the files' capsule.
    private static let removeWidth: CGFloat = 36

    init() {
        super.init(frame: .zero)
        Glass.makeGlass(glass, cornerRadius: Self.radius)
        glass.isUserInteractionEnabled = false
        addSubview(glass)
        handle.layer.cornerRadius = 2.5
        handle.isUserInteractionEnabled = false
        addSubview(handle)
        grab.onActivate = { [weak self] in self?.onClose?() }
        addSubview(grab)
        field.backgroundColor = .clear
        // The system's text font, as any iOS text field: a message is prose, not a terminal line.
        field.font = Self.font(compact: false, category: .large)
        field.textContainerInset = UIEdgeInsets(top: 8, left: 2, bottom: 8, right: 2)
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.delegate = self
        field.accessibilityLabel = placeholder
        field.onCommandReturn = { [weak self] in self?.send() }
        addSubview(field)
        placeholderLabel.font = field.font
        placeholderLabel.lineBreakMode = .byTruncatingMiddle
        placeholderLabel.isAccessibilityElement = false
        placeholderLabel.text = placeholder
        field.addSubview(placeholderLabel)
        note.text = Messages.maybeInPane
        note.font = .systemFont(ofSize: 12)
        note.adjustsFontSizeToFitWidth = true
        note.minimumScaleFactor = 0.7
        note.isHidden = true
        addSubview(note)

        let symbol = UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
        attachButton.setImage(UIImage(systemName: "plus", withConfiguration: symbol), for: .normal)
        attachButton.showsMenuAsPrimaryAction = true
        attachButton.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in
            done(self?.attachMenu?().children ?? [])
        }])
        attachButton.accessibilityLabel = "Attach"
        addSubview(attachButton)
        sendButton.setImage(UIImage(systemName: "arrow.up", withConfiguration: symbol), for: .normal)
        sendButton.addAction(UIAction { [weak self] _ in self?.send() }, for: .touchUpInside)
        sendButton.accessibilityLabel = "Send"
        addSubview(sendButton)
        filesButton.addAction(UIAction { [weak self] _ in
            if let self, let tap = self.capsule?.tap { self.onFilesTap?(tap) }
        }, for: .touchUpInside)
        addSubview(filesButton)
        removeButton.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)),
                              for: .normal)
        removeButton.accessibilityLabel = "Remove"
        removeButton.addAction(UIAction { [weak self] _ in
            if let self, let file = self.capsule?.files.first { self.onFileRemove?(file.id) }
        }, for: .touchUpInside)
        addSubview(removeButton)
        for b in [attachButton, sendButton] { b.layer.cornerRadius = Self.button / 2 }

        pan.addTarget(self, action: #selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        addGestureRecognizer(pan)
        showCapsule()
        showAttach()
    }

    required init?(coder: NSCoder) { fatalError() }

    func apply(theme: TermTheme) {
        self.theme = theme
        let style: UIUserInterfaceStyle = theme.isDark ? .dark : .light
        overrideUserInterfaceStyle = style
        field.textColor = theme.uiFG
        field.tintColor = theme.uiCursor
        field.keyboardAppearance = theme.isDark ? .dark : .light
        placeholderLabel.textColor = theme.chrome.uiTertiary
        note.textColor = theme.uiFG.withAlphaComponent(0.7)
        handle.backgroundColor = theme.uiFG.withAlphaComponent(0.3)
        attachButton.tintColor = theme.uiFG
        attachButton.backgroundColor = theme.uiFG.withAlphaComponent(theme.isDark ? 0.14 : 0.1)
        removeButton.tintColor = theme.uiFG
        showCapsule()
    }

    private func showAttach() {
        attachButton.isHidden = !attachAvailable && !hasMessages
        attachButton.accessibilityHint = attachAvailable ? "Send photos or files, or browse the computer's files" : "Use a recent message again"
        setNeedsLayout()
    }

    #if DEBUG
    /// `-filesTest composeMenu`: opens +'s menu as a tap does.
    func openAttachMenu() { if attachButton.window != nil, !attachButton.isHidden { attachButton.performPrimaryAction() } }
    #endif

    /// The capsule as the draft's files are now.
    private func showCapsule() {
        filesButton.isHidden = capsule == nil
        removeButton.isHidden = capsule == nil || compact
        accessibilityElements = [grab] + (maybeTyped ? [note] : []) + [field, attachButton] + (capsule == nil ? [] : compact ? [filesButton] : [filesButton, removeButton])
            + [sendButton]
        defer {
            refreshSend()
            setNeedsLayout()
        }
        guard let capsule else { return }
        let removes = capsule.files.map { file in
            UIAction(title: capsule.files.count == 1 ? "Remove" : "Remove \(file.name)", image: UIImage(systemName: "xmark")) { [weak self] _ in
                self?.onFileRemove?(file.id)
            }
        }
        var style = UIButton.Configuration.plain()
        style.attributedTitle = AttributedString(compact ? "\(capsule.files.count)" : capsule.title, attributes: AttributeContainer([
            .font: UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .regular),
        ]))
        style.titleLineBreakMode = .byTruncatingMiddle
        if compact {
            style.image = UIImage(systemName: "paperclip", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .medium))
            style.imagePadding = 3
        }
        style.contentInsets = compact ? .zero : NSDirectionalEdgeInsets(top: 0, leading: 14, bottom: 0, trailing: Self.removeWidth)
        style.baseForegroundColor = capsule.tap == nil || compact ? theme.uiFG : theme.uiCursor
        style.background.backgroundColor = attachButton.backgroundColor
        style.cornerStyle = .capsule
        filesButton.configuration = style
        filesButton.accessibilityLabel = capsule.title
        // Text without a tap of its own is no button.
        filesButton.accessibilityTraits = capsule.tap == nil && !compact ? .staticText : .button
        filesButton.showsMenuAsPrimaryAction = compact
        // One file's ✕ removes it; of several, one is chosen.
        removeButton.showsMenuAsPrimaryAction = capsule.files.count > 1
        removeButton.menu = capsule.files.count > 1 ? UIMenu(children: removes) : nil
        guard compact else { return filesButton.menu = nil }
        let act = capsule.tap.map { tap in UIAction(title: capsule.title) { [weak self] _ in self?.onFilesTap?(tap) } }
        filesButton.menu = UIMenu(title: act == nil ? capsule.title : "", children: (act.map { [$0] } ?? []) + removes)
    }

    /// Puts a draft in the field, as the pane last left it.
    func show(text: String) {
        guard field.text != text else { return refreshSend() }
        field.text = text
        refreshSend()
    }

    private var canSend: Bool { waiting == nil && (capsule?.ready ?? !field.text.isEmpty) }

    private func refreshSend() {
        placeholderLabel.isHidden = !field.text.isEmpty
        sendButton.isEnabled = canSend
        sendButton.tintColor = canSend ? theme.uiBG : theme.uiFG.withAlphaComponent(0.35)
        sendButton.backgroundColor = canSend ? theme.uiCursor : theme.uiFG.withAlphaComponent(theme.isDark ? 0.14 : 0.1)
        sendButton.accessibilityTraits = canSend ? .button : [.button, .notEnabled]
    }

    private func send() {
        guard canSend else { return }
        onSend?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds
        let b = Self.button
        // The handle's strip: the card's whole width, `ComposeDrag.handleHeight` tall. It lies
        // under the field and the buttons, which take their own taps.
        grab.frame = CGRect(x: 0, y: 0, width: bounds.width, height: ComposeDrag.handleHeight)
        if compact {
            handle.frame = CGRect(x: (bounds.width - 28) / 2, y: 3, width: 28, height: 4)
            let y = (bounds.height - b) / 2
            attachButton.frame = CGRect(x: 8, y: y, width: b, height: b)
            sendButton.frame = CGRect(x: bounds.width - 8 - b, y: y, width: b, height: b)
            let lo = attachButton.isHidden ? 12 : attachButton.frame.maxX + 6
            let clip: CGFloat = capsule == nil ? 0 : 56
            filesButton.frame = CGRect(x: sendButton.frame.minX - 6 - clip, y: y, width: clip, height: b)
            let hi = capsule == nil ? sendButton.frame.minX : filesButton.frame.minX
            field.frame = CGRect(x: lo, y: 8, width: max(0, hi - 6 - lo), height: bounds.height - 12)
        } else {
            handle.frame = CGRect(x: (bounds.width - 36) / 2, y: 6, width: 36, height: 5)
            let row = bounds.height - 8 - b
            attachButton.frame = CGRect(x: 10, y: row, width: b, height: b)
            sendButton.frame = CGRect(x: bounds.width - 10 - b, y: row, width: b, height: b)
            let lo = attachButton.isHidden ? 10 : attachButton.frame.maxX + 8
            let room = max(0, sendButton.frame.minX - 8 - lo)
            filesButton.frame = CGRect(x: lo, y: row, width: min(room, filesButton.intrinsicContentSize.width.rounded(.up)), height: b)
            removeButton.frame = CGRect(x: filesButton.frame.maxX - Self.removeWidth, y: row, width: Self.removeWidth, height: b)
            let before = field.bounds.height
            field.frame = CGRect(x: 12, y: 16, width: bounds.width - 24, height: max(0, row - 18))
            // A text scrolled in the lower card shows from its start where it fits, else at the cursor.
            if field.bounds.height > before {
                field.contentOffset = .zero
                field.scrollRangeToVisible(field.selectedRange)
            }
        }
        let inset = field.textContainerInset
        let pad = field.textContainer.lineFragmentPadding
        if maybeTyped {
            // The card keeps its height: the text gives up what the line takes.
            let text = field.frame, line: CGFloat = compact ? 12 : 14, above: CGFloat = compact ? 1 : 2
            note.frame = CGRect(x: text.minX + inset.left + pad, y: text.minY - above,
                                width: max(0, text.width - 2 * (inset.left + pad)), height: line)
            field.frame = text.inset(by: UIEdgeInsets(top: line - above, left: 0, bottom: 0, right: 0))
        }
        placeholderLabel.frame = CGRect(x: inset.left + pad, y: inset.top,
                                        width: max(0, field.bounds.width - inset.left - inset.right - 2 * pad),
                                        height: field.font?.lineHeight ?? 20)
    }

    // MARK: Text

    func textViewDidChange(_ textView: UITextView) {
        refreshSend()
        onChange?(textView.text)
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        // One key typed (not a paste, not a suggestion) while a bar modifier is on.
        if range.length == 0, text.count == 1, textView.markedTextRange == nil, takesModifiedKey?(text) == true { return false }
        return true
    }

    // MARK: The handle

    /// The handle's strip on the card, where a drag down closes compose.
    var handleArea: CGRect { grab.frame }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if g === pan, pan.state == .possible { dragStart = touch.location(in: self) }
        return true
    }

    /// The handle's drag, as UIKit is about to begin it: it started in the handle's strip and
    /// goes down (`ComposeDrag.begins`). Measured from where the finger touched down, since UIKit
    /// begins a pan only after the finger has moved about 10 pt and counts its translation from
    /// there: a slow drag has none yet.
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g.view === self, let pan = g as? UIPanGestureRecognizer else { return super.gestureRecognizerShouldBegin(g) }
        let now = pan.location(in: self)
        let start = dragStart ?? CGPoint(x: now.x - pan.translation(in: self).x, y: now.y - pan.translation(in: self).y)
        return beginsDrag(from: start, to: now, velocity: pan.velocity(in: self))
    }

    /// `ComposeDrag.begins` on this card as laid out: the handle's strip, short of the buttons.
    func beginsDrag(from start: CGPoint, to now: CGPoint, velocity: CGPoint) -> Bool {
        let buttons = [attachButton, filesButton, removeButton, sendButton].filter { !$0.isHidden }.map(\.frame)
        return ComposeDrag.begins(from: start, to: now, velocity: velocity, handle: handleArea, buttons: buttons)
    }

    /// The field's own pans (its scrolling) wait for the handle's: a drag down that starts in the
    /// strip over the field's top edge is the handle's, any other is the field's once the
    /// handle's fails, which it does as soon as UIKit would begin it.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        g === pan && other is UIPanGestureRecognizer && other.view?.isDescendant(of: field) == true
    }

    @objc func panned(_ pan: UIPanGestureRecognizer) {
        let now = pan.location(in: self)
        let start = dragStart ?? CGPoint(x: now.x - pan.translation(in: self).x, y: now.y - pan.translation(in: self).y)
        let drop = max(0, now.y - start.y)
        switch pan.state {
        case .began, .changed:
            // The card follows the finger down, from where it touched down.
            if !UIAccessibility.isReduceMotionEnabled { transform = CGAffineTransform(translationX: 0, y: drop) }
        case .ended:
            dragStart = nil
            if ComposeDrag.closes(drop: drop, speed: pan.velocity(in: self).y) {
                transform = .identity
                onClose?()
            } else {
                settle()
            }
        case .cancelled, .failed:
            dragStart = nil
            settle()
        default:
            break
        }
    }

    private func settle() {
        guard transform != .identity else { return }
        UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.transform = .identity
        }
    }
}

/// The handle's drag, decided from points so it is tested (docs/terminal.md, Compose).
enum ComposeDrag {
    /// The handle's strip across the card's top: generous, for a thumb.
    static let handleHeight: CGFloat = 30
    /// How far the finger goes down before letting go closes compose.
    static let closeDistance: CGFloat = 32
    /// A flick down at least this fast (points a second) closes it from any distance.
    static let closeSpeed: CGFloat = 700

    /// Whether a drag is the handle's, when UIKit is about to begin it: it started in the
    /// handle's strip, not on a button there and not in the field below it, and goes down more
    /// than sideways. The movement since the touch went down decides; the velocity only breaks a
    /// tie, when the movement is level or exactly diagonal.
    static func begins(from start: CGPoint, to now: CGPoint, velocity: CGPoint, handle: CGRect, buttons: [CGRect] = []) -> Bool {
        guard handle.contains(start), !buttons.contains(where: { $0.contains(start) }) else { return false }
        return down(CGPoint(x: now.x - start.x, y: now.y - start.y)) ?? down(velocity) ?? false
    }

    /// Down and more vertical than horizontal; nil when it can't tell (no movement, or exactly
    /// as much down as sideways).
    private static func down(_ p: CGPoint) -> Bool? {
        p.y == abs(p.x) ? nil : p.y > abs(p.x)
    }

    /// Letting go closes compose past `closeDistance` or on a flick down.
    static func closes(drop: CGFloat, speed: CGFloat) -> Bool {
        drop > closeDistance || speed > closeSpeed
    }
}

/// The card's grab handle for VoiceOver: one button that closes compose.
@MainActor
private final class ComposeHandle: UIView {
    var onActivate: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        accessibilityLabel = "Close Compose"
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError() }

    override func accessibilityActivate() -> Bool {
        onActivate?()
        return true
    }
}

/// Compose's text field, and New Task's: a plain text view, with ⌘Return to send from a hardware
/// keyboard.
@MainActor
class ComposeField: UITextView {
    var onCommandReturn: (() -> Void)?

    override var keyCommands: [UIKeyCommand]? {
        let send = UIKeyCommand(input: "\r", modifierFlags: .command, action: #selector(commandReturn))
        send.discoverabilityTitle = "Send"
        return (super.keyCommands ?? []) + [send]
    }

    @objc private func commandReturn() { onCommandReturn?() }
}

/// What compose's empty field says: "Message", the agent or the program in the pane, and the
/// pane's folder, "Message Claude Code ~/pteron". Pure, so it is tested.
enum ComposePlaceholder {
    static let plain = "Message"

    static func text(agent: AgentKind?, program: String?, pwd: String?) -> String {
        let who = agent.map(name) ?? program.flatMap { p in
            let t = p.trimmingCharacters(in: .whitespaces)
            return t.isEmpty ? nil : t
        }
        return ([plain, who, folder(pwd)].compactMap { $0 }).joined(separator: " ")
    }

    /// An agent by the name it goes by.
    static func name(_ agent: AgentKind) -> String {
        switch agent {
        case .claude: "Claude Code"
        case .gemini: "Gemini CLI"
        default: agent.displayName
        }
    }

    /// A working directory, with the home folder as ~. Nil when unknown.
    static func folder(_ pwd: String?) -> String? {
        guard var p = pwd?.trimmingCharacters(in: .whitespaces), !p.isEmpty else { return nil }
        if p.hasPrefix("file://"), let u = URL(string: p) { p = u.path }
        if p.count > 1, p.hasSuffix("/") { p.removeLast() }
        let parts = p.split(separator: "/", omittingEmptySubsequences: true)
        if parts.count >= 2, parts[0] == "Users" || parts[0] == "home" {
            let rest = parts.dropFirst(2)
            return rest.isEmpty ? "~" : "~/" + rest.joined(separator: "/")
        }
        if parts.count >= 1, parts[0] == "root", p.hasPrefix("/root") {
            let rest = parts.dropFirst(1)
            return rest.isEmpty ? "~" : "~/" + rest.joined(separator: "/")
        }
        return p
    }
}
