import XCTest
@_spi(Sample) @testable import RexKit

/// The sample's wire contract. Each fixture is a message the app reads, in the shape Rex sends
/// it (docs/rex-protocol.md, the decoders, the app's `FakeRexServer`). The decoders must accept
/// the fixture, and the sample's own message must have every field the fixture has, of the same
/// kind.
@MainActor
final class SampleWireTests: XCTestCase {
    private var h: SampleHarness!

    override func setUp() async throws { h = SampleHarness() }
    override func tearDown() async throws {
        await h.close()
        h = nil
    }

    // MARK: Fixtures

    static let welcome = """
    {"type":"welcome","protocol":"rex.control.v1","api_revision":24,"api_server_revision":24,"features":[],
     "limits":{"max_message_bytes":1048576},"client":{"id":"client:1","reconnect_token":"t"}}
    """
    static let bootstrap = """
    {"client_id":"client:1","server_status":{"instance_id":"i","host_id":"host:1","session_count":1},
     "attach_all":{"sessions":[{"session_id":"session:1","label":"web-app"}]}}
    """
    static let view = """
    {"view":{"session_id":"session:1","label":"web-app","revision":3,"active_window_id":"window:2",
     "windows":[{"window_id":"window:2","label":"dev","focused_block_id":"block:3",
      "layers":[{"kind":"tiled","layer_id":"layer:1","bounds":[0,0,1,1],
       "blocks":[{"block_id":"block:3","label":"zsh","creator_name":"com.superlogical.terminal",
                  "flavor":"com.superlogical.terminal.shell","host_id":"host:1"},
                 {"block_id":"block:4","label":"node","creator_name":"com.superlogical.terminal",
                  "flavor":"com.superlogical.terminal.shell","host_id":"host:1"}],
       "layout":{"rect":[0,0,1,1],"split":{"split_id":"split:5","direction":"horizontal","ratio":0.5,
                 "before":{"rect":[0,0,0.5,1],"block_id":"block:3"},
                 "after":{"rect":[0.5,0,0.5,1],"block_id":"block:4"}}}}]}]}}
    """
    static let creators = """
    {"creators":[{"name":"com.superlogical.terminal","host_id":"host:1",
      "flavors":[{"flavor":"com.superlogical.terminal.shell"}],
      "api":{"methods":{"size":{},"format":{},"write":{},"resize":{},"title":{},"process":{},"program_status":{},"input_mode":{}},
             "events":{"title_changed":{},"process_changed":{},"program_status_changed":{}}}}]}
    """
    static let hosts = #"{"hosts":[{"id":"host:1","label":"mac","endpoints":[]}]}"#
    static let versionFixture = #"{"version":"1.0.0","platform":"macos"}"#
    static let whoami = #"{"account":"someone","principal":{"kind":"peer"}}"#
    static let status = #"{"instance_id":"i","host_id":"host:1","session_count":3}"#
    static let clients = #"{"clients":[{"client_id":"client:1","info":{"name":"test"},"connection_state":"connected"}]}"#
    static let size = #"{"columns":80,"rows":24}"#
    static let format = #"{"content":"\u001b[H\u001b[2J$ "}"#
    static let title = #"{"title":"~"}"#
    static let process = #"{"foreground":{"name":"zsh","pid":4242}}"#
    static let programStatus = #"{"records":[{"id":"agent","state":"blocked","app":"agent","msg":"Run it?","kind":"permission"}]}"#
    static let inputMode = #"{"echo":false,"canonical":false}"#
    static let dataConnect = #"{"ticket":"AAAAAAAAAAAAAAAAAAAAAA"}"#
    static let viewChanged = """
    {"type":"session_event","payload":{"session_id":"session:1","event":{"type":"session_view_changed","payload":{"revision":4}}}}
    """
    static let statusChanged = """
    {"type":"session_event","payload":{"session_id":"session:1","event":{"type":"block_event","payload":
     {"block_id":"block:3","name":"program_status_changed","payload":{"id":"agent","record":
      {"id":"agent","state":"working","app":"agent","msg":"Working"}}}}}}
    """
    static let ownerChanged = """
    {"type":"session_event","payload":{"session_id":"session:1","event":{"type":"block_owner_changed","payload":
     {"block_id":"block:3","owner":"client:1","previous":null,"reason":"take"}}}}
    """
    static let sessionCreated = #"{"type":"session_created","payload":{"session":{"session_id":"session:9","label":"new"}}}"#

    private func json(_ s: String) throws -> JSONObject { try XCTUnwrap(JSONCodec.decode(s), "fixture is not JSON") }

    // MARK: Decoders accept the fixtures

    func testDecodersAcceptFixtures() throws {
        let v = SessionView(try json(Self.view).obj("view")!)
        XCTAssertEqual(v.revision, 3)
        XCTAssertEqual(v.windows.first?.layout?.leaves.map(\.id), ["block:3", "block:4"])
        XCTAssertTrue(v.windows.first?.allBlocks.allSatisfy(\.isTerminal) == true)

        let catalog = CreatorCatalog(try json(Self.creators))
        XCTAssertEqual(catalog.method("format", creator: "com.superlogical.terminal", host: "host:1"), .present)
        XCTAssertEqual(catalog.method("blob_read", creator: "com.superlogical.terminal", host: "host:1"), .absent)

        let id = ServerIdentity(status: try json(Self.status), version: try json(Self.versionFixture), whoami: try json(Self.whoami),
                                sessions: nil, clients: try json(Self.clients))
        XCTAssertEqual(id.platform, .mac)
        XCTAssertEqual(id.hasHelper, false)

        let rec = try json(Self.programStatus).arr("records")[0]
        XCTAssertEqual(ProgramStatus(rec).waitingFor, "permission")
        let owner = try json(Self.ownerChanged).obj("payload")!.obj("event")!.obj("payload")!
        XCTAssertEqual(BlockOwnerChange(owner)?.reason, .take)
    }

    // MARK: The sample matches the fixtures

    func testSampleMatchesFixtures() async throws {
        let c = try await h.connect(bootstrap: false)
        let dev = try h.tab("web-app", "dev")
        let api = try h.tab("api", "auth")
        func block(_ m: String, _ tab: SampleRex.Tab, _ args: JSONObject = [:]) async throws -> JSONObject {
            try await c.blockCall("com.superlogical.terminal." + m, session: tab.sessionID, block: tab.blockIDs[0], args: args)
        }

        let welcome = SampleWire.welcome(clientID: "client:x", token: "t")
        assertShape(try json(Self.welcome), welcome, "welcome")
        assertShape(try json(Self.bootstrap), try await c.call("session.bootstrap", ["attach_all": true]), "session.bootstrap")
        // Compared on the dev tab, the one with a split.
        func devOnly(_ r: JSONObject) -> JSONObject {
            var v = r.obj("view") ?? [:]
            v["windows"] = v.arr("windows").filter { $0.str("window_id") == dev.windowID }
            return ["view": v]
        }
        let attached = try await c.call("session.attach", ["session_id": dev.sessionID])
        assertShape(try json(Self.view), devOnly(attached), "session.attach")
        let viewed = try await c.call("session.view", ["session_id": dev.sessionID])
        assertShape(try json(Self.view), devOnly(viewed), "session.view")
        assertShape(try json(Self.creators), try await c.call("block_creator.list"), "block_creator.list")
        assertShape(try json(Self.hosts), try await c.call("hosts.list"), "hosts.list")
        assertShape(try json(Self.versionFixture), try await c.call("server.version"), "server.version")
        assertShape(try json(Self.whoami), try await c.call("server.whoami"), "server.whoami")
        assertShape(try json(Self.status), try await c.call("server.status"), "server.status")
        assertShape(try json(Self.clients), try await c.call("client.list"), "client.list")
        assertShape(try json(Self.size), try await block("size", dev), "size")
        assertShape(try json(Self.format), try await block("format", dev, ["format": "vt"]), "format")
        assertShape(try json(Self.title), try await block("title", dev), "title")
        assertShape(try json(Self.process), try await block("process", dev), "process")
        assertShape(try json(Self.programStatus), try await block("program_status", api), "program_status")
        assertShape(try json(Self.inputMode), try await block("input_mode", dev), "input_mode")
        assertShape(try json(Self.dataConnect), try await c.call("data.connect", [
            "session_id": dev.sessionID, "block_id": dev.blockIDs[0], "data_ref_id": "terminal", "subprotocol": "rex.data.terminal.v1",
        ]), "data.connect")

        // The decoders read the sample's own answers as the fixtures'. Its platform is no
        // system the app knows, so it gets the plain computer glyph and no Beacon offer.
        let sampleID = ServerIdentity(status: nil, version: try await c.call("server.version"), whoami: nil, sessions: nil, clients: nil)
        XCTAssertEqual(sampleID.platform, .other)
        let v = SessionView(attached.obj("view")!)
        XCTAssertEqual(v.windows.first(where: { $0.id == dev.windowID })?.layout?.leaves.map(\.id), dev.blockIDs)
        let catalog = CreatorCatalog(try await c.call("block_creator.list"))
        for m in ["size", "format", "write", "resize", "title", "process", "program_status", "input_mode"] {
            XCTAssertEqual(catalog.method(m, creator: "com.superlogical.terminal", host: SampleWire.hostID), .present, m)
        }
        for m in ["blob_read", "ports", "list_dir", "upload_begin", "download_begin"] {
            XCTAssertEqual(catalog.method(m, creator: "com.superlogical.terminal", host: SampleWire.hostID), .absent, m)
        }
        XCTAssertEqual(catalog.event("progress_report", creator: "com.superlogical.terminal", host: SampleWire.hostID), .absent)

        // Events: a view change, an owner change, a status change, a new session.
        try await c.call("session.own_block", ["session_id": dev.sessionID, "block_ids": [dev.blockIDs[0]], "mode": "take"])
        _ = try await block("write", api, ["data": "1"])
        try await c.call("session.create", ["label": "scratch", "initial_windows": 1])
        let all = await eventually { Set(self.h.types()).isSuperset(of: ["session_view_changed", "block_owner_changed", "block_event", "session_created"]) }
        XCTAssertTrue(all, "events: \(h.types())")
        func first(_ type: String) -> JSONObject? { h.events[0].first { SampleHarness.type(of: $0.event) == type }?.event }
        assertShape(try json(Self.viewChanged), try XCTUnwrap(first("session_view_changed")), "session_view_changed")
        assertShape(try json(Self.ownerChanged), try XCTUnwrap(first("block_owner_changed")), "block_owner_changed")
        assertShape(try json(Self.statusChanged), try XCTUnwrap(first("block_event")), "program_status_changed")
        assertShape(try json(Self.sessionCreated), try XCTUnwrap(first("session_created")), "session_created")
    }

    /// Every field of `fixture` is in `actual`, of the same kind; arrays compare their first items.
    private func assertShape(_ fixture: Any, _ actual: Any, _ path: String, file: StaticString = #filePath, line: UInt = #line) {
        switch fixture {
        case let f as JSONObject:
            guard let a = actual as? JSONObject else { return XCTFail("\(path): not an object", file: file, line: line) }
            for (k, v) in f {
                guard let av = a[k] else { XCTFail("\(path).\(k) is missing", file: file, line: line); continue }
                // A null in a fixture is a field that may be null.
                if v is NSNull || av is NSNull { continue }
                assertShape(v, av, "\(path).\(k)", file: file, line: line)
            }
        case let f as [Any]:
            guard let a = actual as? [Any] else { return XCTFail("\(path): not an array", file: file, line: line) }
            if let f0 = f.first {
                guard let a0 = a.first else { return XCTFail("\(path): empty", file: file, line: line) }
                assertShape(f0, a0, "\(path)[0]", file: file, line: line)
            }
        case is String:
            XCTAssertTrue(actual is String, "\(path): not a string", file: file, line: line)
        case let n as NSNumber:
            guard let a = actual as? NSNumber else { return XCTFail("\(path): not a number", file: file, line: line) }
            let isBool = CFGetTypeID(n) == CFBooleanGetTypeID()
            XCTAssertEqual(isBool, CFGetTypeID(a) == CFBooleanGetTypeID(), "\(path): a bool and a number", file: file, line: line)
        default:
            break
        }
    }
}
