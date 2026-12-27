import RexKit
import SwiftUI
import UIKit

/// How an answer is drawn: the theme's colors and the text size. A new one makes the text anew.
struct AnswerStyle: Equatable {
    var theme: TermTheme
    var size: DynamicTypeSize
}

/// An answer's text as TextKit draws it. Made off the main thread.
enum AnswerLayout {
    /// On a line break that is only there to keep paragraphs short: no one wrote it, and it is not copied.
    static let breakKey = NSAttributedString.Key("pteron.answer.break")
    /// On code: which of a block's lines it is (`Edge`).
    static let codeKey = NSAttributedString.Key("pteron.answer.code")
    /// On code too: the color behind it.
    static let fillKey = NSAttributedString.Key("pteron.answer.fill")
    /// TextKit lays a paragraph out whole. One this long is several screens, and a longer one is cut
    /// into pieces so that scrolling to it stays smooth.
    static let longest = 2000
    static let codePadding: CGFloat = 7

    struct Edge: OptionSet {
        let rawValue: Int
        static let first = Edge(rawValue: 1)
        static let last = Edge(rawValue: 2)
    }

    /// Not changed once it is made, so it may cross to the main thread.
    struct Made: @unchecked Sendable {
        let text: NSAttributedString
    }

    /// Nil once the task that waits for it was cancelled, which also stops the work.
    static func made(_ answer: AnswerText, _ style: AnswerStyle) async -> Made? {
        let work = Task.detached(priority: .userInitiated) { make(answer, style) }
        let made = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        return Task.isCancelled ? nil : made
    }

    /// In a cancelled task it stops halfway.
    static func make(_ answer: AnswerText, _ style: AnswerStyle) -> Made {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(style.size))
        func font(_ text: UIFont.TextStyle, _ size: CGFloat, bold: Bool = false, italic: Bool = false, code: Bool = false) -> UIFont {
            var base = code ? UIFont.monospacedSystemFont(ofSize: size, weight: bold ? .semibold : .regular)
                : UIFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular)
            if italic, let d = base.fontDescriptor.withSymbolicTraits(base.fontDescriptor.symbolicTraits.union(.traitItalic)) {
                base = UIFont(descriptor: d, size: size)
            }
            return UIFontMetrics(forTextStyle: text).scaledFont(for: base, compatibleWith: traits)
        }
        var fonts: [String: UIFont] = [:]
        let out = NSMutableAttributedString()
        let step = UIFontMetrics(forTextStyle: .body).scaledValue(for: 20, compatibleWith: traits)
        for (i, block) in answer.blocks.enumerated() {
            guard !Task.isCancelled else { return Made(text: out) }
            let start = out.length
            var size: CGFloat = 17, bold = false, color = style.theme.uiFG
            if block.quoted { color = style.theme.chrome.uiSecondary }
            switch block.kind {
            case .heading(let level): (size, bold) = (level == 1 ? 22 : level == 2 ? 20 : 17, true)
            case .code: size = 14
            case .row(let header): (size, bold) = (15, header)
            case .rule: color = style.theme.chrome.uiTertiary
            case .paragraph: break
            }
            let isCode = block.kind == .code
            var before: CGFloat = switch block.kind {
            case .heading: 20
            case .code: 10 + codePadding
            case .row(let header): header ? 12 : 4
            default: block.depth > 0 ? 6 : 12
            }
            if i == 0 { before = 0 }
            let after: CGFloat = isCode ? codePadding : 0
            let paragraph = NSMutableParagraphStyle()
            // Deep lists stay readable on a narrow screen.
            let lists = CGFloat(min(block.depth, 5)) * step + (block.quoted ? step * 0.7 : 0)
            let code: CGFloat = isCode ? 8 : 0
            paragraph.headIndent = lists + code
            paragraph.firstLineHeadIndent = (block.marker == nil || isCode ? lists : max(0, lists - step)) + code
            paragraph.tailIndent = -code
            paragraph.tabStops = [NSTextTab(textAlignment: .left, location: lists)]
            paragraph.defaultTabInterval = step * 2
            paragraph.lineSpacing = isCode ? 0 : 3
            // Whole points, so the fills of two lines of code meet with no seam.
            if isCode { paragraph.minimumLineHeight = ceil(font(.body, size, code: true).lineHeight + 1) }
            paragraph.paragraphSpacingBefore = before
            paragraph.paragraphSpacing = after
            if let marker = block.marker, !isCode {
                out.append(NSAttributedString(string: marker + "\t", attributes: [.font: font(.body, size),
                                                                                 .foregroundColor: style.theme.chrome.uiSecondary]))
            }
            for run in block.runs {
                let mono = isCode || run.code
                let key = "\(size) \(bold || run.bold) \(run.italic) \(mono)"
                let face = fonts[key] ?? font(.body, mono && !isCode ? size - 1.5 : size, bold: bold || run.bold, italic: run.italic, code: mono)
                fonts[key] = face
                var attributes: [NSAttributedString.Key: Any] = [.font: face, .foregroundColor: color]
                if run.struck { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                if let link = run.link { attributes[.link] = link }
                // A line of code is a paragraph of its own; a new line in prose stays in its paragraph.
                out.append(NSAttributedString(string: isCode ? run.text : run.text.replacingOccurrences(of: "\n", with: "\u{2028}"),
                                              attributes: attributes))
            }
            if i < answer.blocks.count - 1 { out.append(NSAttributedString(string: "\n", attributes: [.font: font(.body, size)])) }
            let range = NSRange(location: start, length: out.length - start)
            out.addAttribute(.paragraphStyle, value: paragraph, range: range)
            if case .heading(let level) = block.kind { out.addAttribute(.accessibilityTextHeadingLevel, value: level, range: range) }
            if isCode {
                out.addAttribute(fillKey, value: style.theme.uiWash.withAlphaComponent(style.theme.isDark ? 0.10 : 0.07), range: range)
                mark(out, range, paragraph)
            }
        }
        shorten(out)
        return Made(text: out)
    }

    /// The lines of a block of code: the room above belongs to the first, the room below to the last.
    private static func mark(_ out: NSMutableAttributedString, _ range: NSRange, _ style: NSParagraphStyle) {
        let text = out.string as NSString
        var at = range.location
        while at < range.upperBound {
            let line = NSIntersectionRange(text.paragraphRange(for: NSRange(location: at, length: 0)), range)
            var edge: Edge = []
            if at == range.location { edge.insert(.first) }
            if line.upperBound >= range.upperBound { edge.insert(.last) }
            let own = style.mutableCopy() as! NSMutableParagraphStyle
            if !edge.contains(.first) { own.paragraphSpacingBefore = 0 }
            if !edge.contains(.last) { own.paragraphSpacing = 0 }
            out.addAttributes([codeKey: edge.rawValue, .paragraphStyle: own], range: line)
            at = max(line.upperBound, at + 1)
        }
    }

    /// Cuts paragraphs longer than `longest`, between words where it can.
    private static func shorten(_ out: NSMutableAttributedString) {
        let text = out.string as NSString
        var cuts: [(at: Int, first: Bool)] = []
        var at = 0
        while at < text.length, !Task.isCancelled {
            let whole = text.paragraphRange(for: NSRange(location: at, length: 0))
            var from = whole.location
            while whole.upperBound - from > longest, !Task.isCancelled {
                let window = NSRange(location: from + longest / 2, length: longest / 2)
                let gap = text.rangeOfCharacter(from: .whitespaces, options: .backwards, range: window)
                var cut = gap.location != NSNotFound ? gap.upperBound : text.rangeOfComposedCharacterSequence(at: window.upperBound).location
                // One character that is longer than a piece is cut too, though never within a surrogate pair.
                if cut <= from { cut = window.upperBound - (UTF16.isTrailSurrogate(text.character(at: window.upperBound)) ? 1 : 0) }
                cuts.append((cut, from == whole.location))
                from = cut
            }
            at = max(whole.upperBound, at + 1)
        }
        // From the end, so the places before stay right.
        for cut in cuts.reversed() where !Task.isCancelled {
            let whole = (out.string as NSString).paragraphRange(for: NSRange(location: cut.at, length: 0))
            guard let style = out.attribute(.paragraphStyle, at: cut.at, effectiveRange: nil) as? NSParagraphStyle else { continue }
            let rest = NSRange(location: cut.at, length: whole.upperBound - cut.at), head = NSRange(location: whole.location, length: cut.at - whole.location)
            let next = style.mutableCopy() as! NSMutableParagraphStyle
            next.paragraphSpacingBefore = 0
            next.firstLineHeadIndent = style.headIndent
            out.addAttribute(.paragraphStyle, value: next, range: rest)
            let before = style.mutableCopy() as! NSMutableParagraphStyle
            before.paragraphSpacing = 0
            out.addAttribute(.paragraphStyle, value: before, range: head)
            var attributes = out.attributes(at: cut.at - 1, effectiveRange: nil)
            if let raw = attributes[codeKey] as? Int {
                let edge = Edge(rawValue: raw)
                out.addAttribute(codeKey, value: edge.subtracting(.first).rawValue, range: rest)
                out.addAttribute(codeKey, value: edge.subtracting(.last).rawValue, range: head)
                attributes[codeKey] = edge.subtracting(.last).rawValue
            }
            attributes[.link] = nil
            attributes[breakKey] = true
            attributes[.paragraphStyle] = before
            out.insert(NSAttributedString(string: "\n", attributes: attributes), at: cut.at)
        }
    }

    /// The text of a range as it was written.
    static func plain(_ text: NSAttributedString, _ range: NSRange) -> String {
        var out = ""
        text.enumerateAttribute(breakKey, in: range) { made, part, _ in
            if made == nil { out += (text.string as NSString).substring(with: part) }
        }
        return out.replacingOccurrences(of: "\u{2028}", with: "\n")
    }
}

/// The selection in the answer's text view, for the sheet's Reply.
@MainActor
final class AnswerSelection {
    fileprivate(set) weak var view: AnswerUITextView?

    var text: String? {
        guard let view, view.selectedRange.length > 0 else { return nil }
        return AnswerLayout.plain(view.attributedText, view.selectedRange)
    }
}

/// An answer that can be scrolled, selected and copied, and nothing else. A link does nothing by itself:
/// a tap hands it to `onLink`, and touching and holding it shows its address, never its page.
struct AnswerTextView: UIViewRepresentable {
    let text: AnswerLayout.Made
    let style: AnswerStyle
    let selection: AnswerSelection
    let onLink: (URL) -> Void
    /// Nil where nobody can be answered.
    let onReply: ((String) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> AnswerUITextView {
        let view = AnswerUITextView(usingTextLayoutManager: true)
        view.isEditable = false
        view.isSelectable = true
        view.dataDetectorTypes = []
        view.textDragInteraction?.isEnabled = false
        view.backgroundColor = .clear
        view.alwaysBounceVertical = true
        view.textContainerInset = UIEdgeInsets(top: 12, left: 11, bottom: 24, right: 11)
        view.delegate = context.coordinator
        view.textLayoutManager?.delegate = context.coordinator.fragments
        selection.view = view
        return view
    }

    func updateUIView(_ view: AnswerUITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onLink = onLink
        coordinator.onReply = onReply
        view.tintColor = style.theme.uiCursor
        view.linkTextAttributes = [.foregroundColor: style.theme.uiCursor, .underlineStyle: NSUnderlineStyle.single.rawValue]
        if coordinator.shown !== text.text {
            coordinator.shown = text.text
            view.attributedText = text.text
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        fileprivate let fragments = AnswerFragments()
        var onLink: (URL) -> Void = { _ in }
        var onReply: ((String) -> Void)?
        var shown: NSAttributedString?

        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            guard case .link(let url) = textItem.content else { return nil }
            return UIAction { [weak self] _ in self?.onLink(url) }
        }

        func textView(_ textView: UITextView, menuConfigurationFor textItem: UITextItem, defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
            guard case .link(let url) = textItem.content else { return nil }
            return UITextItem.MenuConfiguration(preview: nil, menu: UIMenu(title: AnswerLink(url).address, children: [
                UIAction(title: "Open…", image: UIImage(systemName: "safari")) { [weak self] _ in self?.onLink(url) },
                UIAction(title: "Copy Link", image: UIImage(systemName: "link")) { _ in UIPasteboard.general.string = url.absoluteString },
            ]))
        }

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard let onReply, range.length > 0, let text = textView.attributedText else { return nil }
            let reply = UIAction(title: "Reply", image: UIImage(systemName: "arrowshape.turn.up.left")) { _ in
                onReply(AnswerLayout.plain(text, range))
            }
            return UIMenu(children: [reply] + suggestedActions)
        }
    }
}

/// Gives the lines of code their fill. It holds nothing, so TextKit may ask it on any thread.
private final class AnswerFragments: NSObject, NSTextLayoutManagerDelegate {
    func textLayoutManager(_ manager: NSTextLayoutManager, textLayoutFragmentFor location: any NSTextLocation,
                           in element: NSTextElement) -> NSTextLayoutFragment {
        if let line = (element as? NSTextParagraph)?.attributedString, line.length > 0,
           let raw = line.attribute(AnswerLayout.codeKey, at: 0, effectiveRange: nil) as? Int,
           let fill = line.attribute(AnswerLayout.fillKey, at: 0, effectiveRange: nil) as? UIColor {
            return CodeFragment(element, edge: AnswerLayout.Edge(rawValue: raw), fill: fill,
                                width: manager.textContainer?.size.width ?? 0)
        }
        return NSTextLayoutFragment(textElement: element, range: element.elementRange)
    }
}

/// A line of code, over a fill that reaches from edge to edge.
private final class CodeFragment: NSTextLayoutFragment {
    private let edge: AnswerLayout.Edge
    private let fill: UIColor
    private let width: CGFloat

    init(_ element: NSTextElement, edge: AnswerLayout.Edge, fill: UIColor, width: CGFloat) {
        self.edge = edge
        self.fill = fill
        self.width = width
        super.init(textElement: element, range: element.elementRange)
    }

    required init?(coder: NSCoder) { nil }

    private var box: CGRect {
        guard let first = textLineFragments.first, let last = textLineFragments.last else { return .null }
        let top = first.typographicBounds.minY - (edge.contains(.first) ? AnswerLayout.codePadding : 0)
        let bottom = edge.contains(.last) ? last.typographicBounds.maxY + AnswerLayout.codePadding
            : max(last.typographicBounds.maxY, layoutFragmentFrame.height)
        return CGRect(x: -layoutFragmentFrame.minX, y: top, width: width, height: bottom - top)
    }

    override var renderingSurfaceBounds: CGRect { super.renderingSurfaceBounds.union(box) }

    override func draw(at point: CGPoint, in context: CGContext) {
        context.saveGState()
        context.setFillColor(fill.cgColor)
        context.fill(box.offsetBy(dx: point.x, dy: point.y))
        context.restoreGState()
        super.draw(at: point, in: context)
    }
}

/// Copies what was written, without the line breaks that only the drawing needs.
final class AnswerUITextView: UITextView {
    override func copy(_ sender: Any?) {
        guard selectedRange.length > 0 else { return }
        UIPasteboard.general.string = AnswerLayout.plain(attributedText, selectedRange)
    }
}

/// A link of an answer, as it is shown before anything opens.
struct AnswerLink: Identifiable, Equatable {
    let url: URL
    /// The host the browser will go to. Nil when that is the computer itself, which this phone's
    /// browser can't reach by this address.
    let host: String?
    var id: URL { url }

    init(_ url: URL) {
        self.url = url
        let link = try? OpenLink(args: ["url": url.absoluteString])
        host = link.flatMap { $0.isLoopback ? nil : $0.shown }
    }

    /// The whole address, or the start of one that would fill the screen.
    var address: String {
        let all = url.absoluteString
        return all.count > 400 ? all.prefix(400) + "…" : all
    }
}
