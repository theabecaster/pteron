import Testing
@testable import RexKit

struct InterruptKeyTests {
    /// What libghostty-vt's encoder writes for Ctrl-C (`GhosttyInputKeyTests`), and the key bar: plain, with
    /// Caps Lock (69), with Num Lock (133), on Dvorak, on a Russian layout, pressed, held and let go.
    @Test func everyFormTheAppWritesIsRead() {
        for press in ["\u{3}", "\u{3}\u{3}", "\u{1b}[99;5u", "\u{1b}[99;69u", "\u{1b}[99;133u", "\u{1b}[99;197u", "\u{1b}[99;5:1u", "\u{1b}[99;5:2u",
                      "\u{1b}[99;69:2u", "\u{1b}[99::105;5u", "\u{1b}[99::105;5:2u", "\u{1b}[1089::99;5u", "\u{1b}[27;5;99~", "\u{1b}[27;5;67~",
                      "\u{1b}[99;5u\u{1b}[99;5:3u", "\u{1b}[99;5:3u\u{1b}[99;5u", "\u{1b}[99;5u\u{3}"] {
            #expect(InterruptKey(press.utf8) == .press, "\(press.debugDescription)")
        }
        for release in ["\u{1b}[99;5:3u", "\u{1b}[99;69:3u", "\u{1b}[99::105;5:3u", "\u{1b}[1089::99;5:3u", "\u{1b}[99;5:3u\u{1b}[99;5:3u"] {
            #expect(InterruptKey(release.utf8) == .release, "\(release.debugDescription)")
        }
    }

    @Test func nothingElseIs() {
        for other in [
            "", "c", "\u{1b}", "\r", "\u{4}", "\u{1b}[A", "\u{1b}[1;5A", "\u{1b}[1;5:3A", "\u{1b}[27u", "\u{1b}[99u", "\u{1b}[99;1:3u",
            // Ctrl-Shift-C, Alt-Ctrl-C in both forms, Super, Hyper and Meta with Ctrl-C, and other letters with Ctrl.
            "\u{1b}[99;6u", "\u{1b}[99:67;6u", "\u{1b}[27;6;67~", "\u{1b}\u{3}", "\u{1b}[99;7u", "\u{1b}[27;7;99~", "\u{1b}[99;13u", "\u{1b}[99;21u",
            "\u{1b}[99;37u", "\u{1b}[106;5u", "\u{1b}[13;5u", "\u{1b}[27;5;106~",
            // On Dvorak the key in C's place types j, and Ctrl-J is a new line. An unnamed foreign letter may be any key.
            "\u{1b}[106::99;5u", "\u{1b}[1089;5u",
            // A paste, bracketed or not, and Ctrl-C beside anything else.
            "\u{1b}[200~\u{1b}[99;5u\u{1b}[201~", "\u{1b}[200~\u{3}\u{1b}[201~", "ls\u{3}", "\u{3}ls", "\u{1b}[99;5uy", "y\u{1b}[99;5u", "\u{3}\r",
            "\u{1b}[99;5u\r", "\u{1b}[99;5u\u{1b}[13u",
            // Cut short, or no form of anything.
            "\u{1b}[", "\u{1b}[99;5", "\u{1b}[99;5:3", "\u{1b}[;u", "\u{1b}[99;u", "\u{1b}[99;0u", "\u{1b}[99;5:4u", "\u{1b}[99;5:u", "\u{1b}[99;5:3:1u",
            "\u{1b}[99;5;99u", "\u{1b}[99:;5u", "\u{1b}[99::;5u", "\u{1b}[99999999999999999999;5u", "\u{1b}[99;5~", "[99;5u",
        ] {
            #expect(InterruptKey(other.utf8) == nil, "\(other.debugDescription)")
        }
    }
}
