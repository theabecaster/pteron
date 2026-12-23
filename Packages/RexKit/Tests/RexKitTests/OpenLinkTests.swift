import Foundation
import Testing
@testable import RexKit

/// What a program may ask the app to open, and what the person is told of it.
struct OpenLinkTests {
    private func link(_ url: String, forward: JSONObject? = nil) throws -> OpenLink {
        var args: JSONObject = ["url": url]
        if let forward { args["forward"] = forward }
        return try OpenLink(args: args)
    }

    @Test(arguments: [
        ("https://example.com/login?x=1", "example.com"),
        ("HTTPS://Example.COM:8443/", "example.com:8443"),
        // What stands before the @ is a user name, never the site.
        ("https://accounts.google.com@evil.example/login", "evil.example"),
        ("https://user:secret@example.com/", "example.com"),
        ("https://google.com%2F@evil.example/", "evil.example"),
        // Look-alikes in another script read as what they are.
        ("https://\u{430}pple.com/", "xn--pple-43d.com"),
        ("https://xn--pple-43d.com/", "xn--pple-43d.com"),
        ("http://[2001:db8::1]:3000/", "[2001:db8::1]:3000"),
        ("https://%65vil.example/", "evil.example"),
    ])
    func theRealHostIsShown(url: String, shown: String) throws {
        #expect(try link(url).shown == shown)
    }

    @Test(arguments: ["mailto:a@b.c", "file:///etc/passwd", "javascript:alert(1)", "tel:911", "rexduo:open", "ftp://example.com", "example.com"])
    func onlyWebLinksAreTaken(url: String) {
        #expect(throws: OpenLink.Refusal.scheme) { try link(url) }
    }

    @Test(arguments: ["https://good.example\\@evil.example/", "https:///x", "https://a b.example/", "https://good.example\n.evil.example/",
                      "https://.../", "https://example.com:99999/", "https://a%20b.example/", "https://good.example\u{202e}/"])
    func aLinkThatCouldNameTwoHostsIsRefused(url: String) {
        #expect(throws: OpenLink.Refusal.malformed) { try link(url) }
    }

    @Test func lengthAndAbsence() throws {
        let long = "https://example.com/?s=" + String(repeating: "a", count: 8000)
        #expect(try link(long).shown == "example.com")
        #expect(throws: OpenLink.Refusal.tooLong) { try link(long + String(repeating: "a", count: OpenLink.longest)) }
        #expect(throws: OpenLink.Refusal.missing) { try link(" ") }
        #expect(throws: OpenLink.Refusal.missing) { try OpenLink(args: [:]) }
        #expect(throws: OpenLink.Refusal.missing) { try OpenLink(args: ["url": 5]) }
    }

    @Test func loopbackInEverySpelling() throws {
        for h in ["localhost", "LOCALHOST.", "app.localhost", "127.0.0.1", "127.1", "0x7f.1", "2130706433", "0.0.0.0", "[::1]", "[::]", "[::ffff:127.0.0.1]"] {
            #expect(try link("http://\(h):3000/").isLoopback, "\(h)")
        }
        for h in ["example.com", "localhost.example.com", "notlocalhost", "10.0.0.5", "[fd00::1]", "128.0.0.1"] {
            #expect(try !link("http://\(h)/").isLoopback, "\(h)")
        }
    }

    /// The shapes `rex open` of 1.1.0-preview.3 sends.
    @Test func theForwardOfTheRequestIsTheCallback() throws {
        let page = "https://accounts.example.com/auth?redirect_uri=http%3A%2F%2Flocalhost%3A47555%2Fcallback"
        #expect(try link(page, forward: ["port": 47555, "host": "localhost", "address": "127.0.0.1", "pid": 7]).callback
            == .init(port: 47555, host: "localhost", dialHost: "127.0.0.1"))
        #expect(try link(page, forward: ["port": 47555, "host": "::1"]).callback == .init(port: 47555, host: "::1", dialHost: "localhost"))
        #expect(try link(page, forward: ["port": 47555, "host": "localhost", "address": "::"]).callback?.dialHost == "::1")
        #expect(try link(page, forward: ["port": 47555, "host": "localhost", "address": "10.0.0.9"]).callback?.dialHost == "localhost",
                "the computer dials only itself")
        #expect(try link(page, forward: ["port": 0]).callback == nil)
        #expect(try link(page, forward: ["port": 70000]).callback == nil)
    }

    /// `rex open` of 1.0 sends the link alone.
    @Test func withoutAForwardTheLinkSaysWhereItComesBack() throws {
        #expect(try link("https://a.example/auth?state=1&redirect_uri=http%3A%2F%2Flocalhost%3A47555%2Fcb%3Fa%3D1").callback
            == .init(port: 47555, host: "localhost", dialHost: "localhost"))
        #expect(try link("https://a.example/?redirect_url=http://[::1]:8085/").callback == .init(port: 8085, host: "::1", dialHost: "localhost"))
        #expect(try link("https://a.example/?redirect_uri=http://127.0.0.1/").callback?.port == 80)
        #expect(try link("https://a.example/?redirect_uri=https://b.example:3000/").callback == nil)
        #expect(try link("https://a.example/?next=http://localhost:3000/").callback == nil)
        #expect(try link("https://a.example/").callback == nil)
    }

    @Test func aFloodGetsAFewNoticesAMinute() {
        var limiter = LinkLimiter()
        let t = Date(timeIntervalSince1970: 1000)
        let offsets: [TimeInterval] = [0, 1, 2, 3, 4, LinkLimiter.window - 1, LinkLimiter.window,
                                       // A clock set back doesn't lock links out.
                                       -3600]
        let taken = offsets.map { limiter.take(now: t.addingTimeInterval($0)) }
        #expect(taken == [true, true, true, false, false, false, true, true])
        #expect(LinkLimiter.most == 3)
    }

    @Test func repliesCarryAResultOrAnErrorNeverBoth() throws {
        let r = try #require(PerformRequest(["call_id": "7", "action": "client.url.open", "block_id": "block:1", "args": ["url": "x"] as JSONObject]))
        #expect(r.blockID == "block:1")
        let done = r.reply(.done)
        #expect(done["result"] is NSNull && done["error"] == nil && done.str("call_id") == "7")
        #expect(JSONCodec.encode(done).contains("\"result\":null"))
        let no = r.reply(.refused("Why"))
        #expect(no["result"] == nil && no.obj("error")?.str("code") == "refused" && no.obj("error")?.str("message") == "Why")
        #expect(r.reply(.unknownAction).obj("error")?.str("code") == "not_supported")
        #expect(PerformRequest(["action": "client.url.open"]) == nil)
        #expect(PerformRequest(["call_id": "8"])?.action == "")
    }
}
