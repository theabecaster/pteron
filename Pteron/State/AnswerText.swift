import Foundation
import RexKit

/// An agent's answer, ready to be drawn. Agents write Markdown. The system reads it, and this keeps of
/// it what can be shown as text: nothing in an answer is ever loaded, and a link is only an address
/// until it is tapped. Pure, and made off the main thread.
struct AnswerText: Equatable, Sendable {
    /// Bytes. Beacon sends 64 KiB at most.
    static let limit = 256 << 10
    /// Beyond this many differently styled pieces the text is shown plain.
    static let mostRuns = 10_000

    struct Run: Equatable, Sendable {
        var text: String
        var bold = false
        var italic = false
        var code = false
        var struck = false
        /// A web address the app may open, once it was tapped and shown.
        var link: URL?
    }

    struct Block: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case paragraph, code, rule
            case heading(Int)
            /// The cells of a table's row, with a bar between two.
            case row(header: Bool)
        }

        var kind: Kind
        /// The bullet or the number of the list item it begins.
        var marker: String?
        /// How many lists it is in.
        var depth = 0
        var quoted = false
        var runs: [Run]

        var text: String { runs.map(\.text).joined() }
    }

    /// The answer as the agent wrote it, for Copy.
    let raw: String
    let blocks: [Block]

    init(_ text: String) {
        raw = Self.clean(text)
        let read = Self.read(raw)
        blocks = read.isEmpty ? Self.plain(raw) : read
    }

    /// Without what a terminal would act on, and what makes text read as something else than it is: the
    /// marks that turn its direction around.
    static func clean(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var afterReturn = false
        for c in text.unicodeScalars {
            defer { afterReturn = c == "\r" }
            switch c {
            case "\n": if !afterReturn { out.append(c) }
            case "\r", "\u{2028}", "\u{2029}": out.append("\n")
            case "\t": out.append(c)
            case "\u{202A}"..."\u{202E}", "\u{2066}"..."\u{2069}": break
            default: if c.properties.generalCategory != .control { out.append(c) }
            }
        }
        return String(out)
    }

    private static func plain(_ text: String) -> [Block] {
        text.split(separator: "\n").filter { !$0.allSatisfy(\.isWhitespace) }.map { Block(kind: .paragraph, runs: [Run(text: String($0))]) }
    }

    private static func read(_ text: String) -> [Block] {
        let options = AttributedString.MarkdownParsingOptions(allowsExtendedAttributes: false, interpretedSyntax: .full,
                                                              failurePolicy: .returnPartiallyParsedIfPossible)
        guard let parsed = try? AttributedString(markdown: text, options: options) else { return [] }
        var blocks: [Block] = []
        /// The block, or the table row, the last run was in.
        var last: Int?
        var column = 0
        var item: Int?
        var count = 0
        for piece in parsed.runs {
            count += 1
            guard count <= mostRuns else { return [] }
            let intent = piece.presentationIntent?.components ?? []
            let row = intent.first { if case .tableRow = $0.kind { true } else if case .tableHeaderRow = $0.kind { true } else { false } }
            let id = row?.identity ?? intent.first?.identity
            let run = Self.run(piece, String(parsed[piece.range].characters))
            if blocks.isEmpty || id != last || id == nil {
                last = id
                column = 0
                var block = Self.block(intent, header: row.map { if case .tableHeaderRow = $0.kind { true } else { false } })
                if let i = intent.firstIndex(where: { if case .listItem = $0.kind { true } else { false } }), intent[i].identity != item {
                    item = intent[i].identity
                    if case .listItem(let n) = intent[i].kind, i + 1 < intent.count {
                        block.marker = if case .orderedList = intent[i + 1].kind { "\(n)." } else { "•" }
                    }
                }
                blocks.append(block)
            }
            if row != nil, case .tableCell(let n)? = intent.first?.kind {
                if n > column { blocks[blocks.count - 1].runs.append(Run(text: String(repeating: " | ", count: n - column))) }
                column = n
            }
            blocks[blocks.count - 1].runs.append(run)
        }
        for i in blocks.indices {
            // A block of code or HTML ends with its last line's own newline.
            while let end = blocks[i].runs.last, end.text.hasSuffix("\n") {
                blocks[i].runs[blocks[i].runs.count - 1].text.removeLast()
                if blocks[i].runs.last?.text.isEmpty == true { blocks[i].runs.removeLast() }
            }
        }
        return blocks.filter { !$0.runs.isEmpty || $0.marker != nil }
    }

    private static func block(_ intent: [PresentationIntent.IntentType], header: Bool?) -> Block {
        var block = Block(kind: header.map { .row(header: $0) } ?? .paragraph, runs: [])
        for part in intent {
            switch part.kind {
            case .header(let level): block.kind = .heading(level)
            case .codeBlock: block.kind = .code
            case .thematicBreak: block.kind = .rule
            case .orderedList, .unorderedList: block.depth += 1
            case .blockQuote: block.quoted = true
            default: break
            }
        }
        return block
    }

    private static func run(_ piece: AttributedString.Runs.Run, _ text: String) -> Run {
        let inline = piece.inlinePresentationIntent ?? []
        var run = Run(text: text, bold: inline.contains(.stronglyEmphasized), italic: inline.contains(.emphasized),
                      code: inline.contains(.code), struck: inline.contains(.strikethrough), link: piece.link.flatMap(Self.address))
        // Where the agent began a new line it stays one, as it does in the terminal.
        if inline.contains(.softBreak) || inline.contains(.lineBreak) { run.text = "\n" }
        if let image = piece.imageURL {
            run.text = text.isEmpty ? "Image" : "Image: \(text)"
            run.link = run.link ?? Self.address(image)
        }
        return run
    }

    private static func address(_ url: URL) -> URL? { (try? OpenLink(args: ["url": url.absoluteString]))?.url }
}
