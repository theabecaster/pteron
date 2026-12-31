/// Ctrl-C, in every form in which the app's key encoder and its key bar write it: the control
/// character, and what programs ask for instead of it, which Claude Code and Codex do (the Kitty
/// keyboard protocol and xterm's modifyOtherKeys).
///
/// `init` takes bytes that are such events from the first to the last, however many. Anything else is
/// no interrupt: another key or modifier, and text or a paste that only contains one.
enum InterruptKey {
    /// The key went down or repeats, once at least.
    case press
    /// The key came up, and nothing else.
    case release

    init?(_ bytes: some Collection<UInt8>) {
        var rest = Array(bytes)[...], pressed = false
        guard !rest.isEmpty else { return nil }
        while let first = rest.first {
            if first == 0x03 {
                rest.removeFirst()
                pressed = true
                continue
            }
            // CSI, digits with `:` and `;` between them, and one last byte.
            guard rest.starts(with: [0x1b, 0x5b]),
                  let end = rest.dropFirst(2).firstIndex(where: { !(0x30...0x3b).contains($0) }) else { return nil }
            let fields = rest[..<end].dropFirst(2).split(separator: 0x3b, omittingEmptySubsequences: false).map { field in
                field.split(separator: 0x3a, omittingEmptySubsequences: false).map { Int(String(decoding: $0, as: UTF8.self)) }
            }
            switch rest[end] {
            // modifyOtherKeys: `27 ; 5 ; character ~`, a capital with Caps Lock. It has no releases.
            case 0x7e where fields == [[27], [5], [99]] || fields == [[27], [5], [67]]:
                pressed = true
            // Kitty: `key ; modifiers : event u`.
            case 0x75 where fields.count == 2 && Self.isC(fields[0]) && Self.isControl(fields[1].first):
                switch fields[1].dropFirst() {
                case [], [1], [2]: pressed = true
                case [3]: break
                default: return nil
                }
            default: return nil
            }
            rest = rest[(end + 1)...]
        }
        self = pressed ? .press : .release
    }

    /// The C key: `99`, or `99::place` when it sits in another key's place, as on Dvorak. A layout that
    /// isn't Latin has its own character on it and names the C behind that: `1089::99`.
    private static func isC(_ key: [Int?]) -> Bool {
        if key == [99] { return true }
        guard key.count == 3, let own = key[0], key[1] == nil, let place = key[2] else { return false }
        return own == 99 || own > 0x7f && place == 99
    }

    /// Ctrl and no other modifier. Caps Lock (64) and Num Lock (128) are none.
    private static func isControl(_ modifiers: Int??) -> Bool {
        guard case let value?? = modifiers, value > 0 else { return false }
        return (value - 1) & ~(64 | 128) == 4
    }
}
