import XCTest
import Network
@testable import Prosper

/// #2083: the ctl client (0x30 → 0x31… 0x33), the `xray` gate and the drawer's four list tabs.
final class XrayListsTests: XCTestCase {
    private var listeners: [NWListener] = []

    override func tearDown() {
        listeners.forEach { $0.cancel() }
        listeners = []
        super.tearDown()
    }

    /// A host that answers the first 0x30 with `reply` and records every frame it gets.
    private func host(_ reply: [(UInt8, Data)]) async throws -> (ProsperTransport, Box<[(UInt8, Data)]>) {
        let got = Box<[(UInt8, Data)]>([])
        let listener = try loopbackServer { c in
            let buf = Box(Data())
            func read() {
                c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, err in
                    if let d { buf.v.append(d) }
                    while let f = try? FrameCodec.pop(&buf.v) {
                        got.v.append(f)
                        if f.0 == 0x30 { for (t, p) in reply { c.send(content: FrameCodec.encode(t, p), completion: .idempotent) } }
                    }
                    if done || err != nil { c.cancel() } else { read() }
                }
            }
            read()
        }
        listeners.append(listener)
        let end = Date().addingTimeInterval(3)
        while (listener.port?.rawValue ?? 0) == 0 {
            if Date() > end { throw XCTSkip("loopback listener never came up") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let t = ProsperTransport(host: "127.0.0.1", port: listener.port!.rawValue)
        t.replyDeadline = 5
        return (t, got)
    }

    func testCtlCollectsStdoutUntilTheExit() async throws {
        let (t, got) = try await host([(0x31, Data("a\n".utf8)), (0x32, Data("warn".utf8)),
                                       (0x31, Data("b\n".utf8)), (0x33, Data(#"{"exit":3}"#.utf8))])
        let r = try await t.ctl(argv: ["--xray", "api", "--tasks", "--json"])
        XCTAssertEqual(String(decoding: r.stdout, as: UTF8.self), "a\nb\n", "stderr dropped")
        XCTAssertEqual(r.exit, 3)
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(got.v.first?.1)) as? [String: Any])
        XCTAssertEqual(got.v.first?.0, 0x30)
        XCTAssertEqual(sent["argv"] as? [String], ["--xray", "api", "--tasks", "--json"])
    }

    func testCtlRefusalThrowsItsCode() async throws {
        let (t, _) = try await host([(0x13, Data(#"{"code":"busy","message":"a ctl is already running on this connection"}"#.utf8))])
        do {
            _ = try await t.ctl(argv: ["--xray", "api", "--memory", "--json"])
            XCTFail("a 0x13 throws")
        } catch TransportError.refused(let code, _) {
            XCTAssertEqual(code, "busy")
        }
    }

    func testCtlPastTheCapCancels() async throws {
        let (t, got) = try await host(Array(repeating: (UInt8(0x31), Data(repeating: 0x41, count: 10)), count: 3))
        t.ctlCap = 16
        do {
            _ = try await t.ctl(argv: ["--xray", "api", "--memory", "--json"])
            XCTFail("over the cap throws")
        } catch TransportError.protocolError(let m) {
            XCTAssertEqual(m, ProsperTransport.ctlTooLong)
        }
        let end = Date().addingTimeInterval(3)
        while !got.v.contains(where: { $0.0 == 0x34 }), Date() < end { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(got.v.contains { $0.0 == 0x34 }, "a 0x34 went out")
    }

    func testOpsTokens() {
        XCTAssertEqual(SessionVerb.offered(["ctl", "ctl-cancel", "xray", "create"]), [.ctl, .xray, .create])
    }

    // MARK: - The gate

    private final class Fake: SessionTransport {
        var asked: [[String]] = []
        var replies: [String: (Data, Int)] = [:]
        func listSessions() async throws -> [DchSession] { [] }
        func attach(name: String, cols: Int, rows: Int) async throws -> TerminalStream { throw TransportError.notConnected }
        func create(name: String?, command: [String], cols: Int, rows: Int, group: String?) async throws -> TerminalStream { throw TransportError.notConnected }
        func kill(name: String) async throws {}
        func rename(name: String, alias: String?) async throws {}
        func ctl(argv: [String]) async throws -> (stdout: Data, exit: Int) {
            await MainActor.run { asked.append(argv) }
            guard let r = replies[argv[2]] else { throw TransportError.server("no") }
            return r
        }
    }

    @MainActor
    func testNoXrayTokenNoReads() async {
        let f = Fake()
        var got: [XrayTab: [XrayItem]] = [:]
        await XrayLists.load(name: "api", ops: [.ctl, .create], over: f) { got[$0] = $1 }
        await XrayLists.load(name: "api", ops: [.xray], over: f) { got[$0] = $1 }
        XCTAssertEqual(f.asked, [], "no xray and ctl, nothing sent")
        XCTAssertEqual(got, [:])

        f.replies["--tasks"] = (Data(#"{"task":{"title":"Fix it","status":"active"}}"#.utf8), 0)
        f.replies["--memory"] = (Data(#"{"memory":{"title":"Notes"}}"#.utf8), 1)   // a non-zero exit: no rows
        await XrayLists.load(name: "api", ops: [.ctl, .xray], over: f) { got[$0] = $1 }
        XCTAssertEqual(Set(f.asked), [["--xray", "api", "--json"], ["--xray", "api", "--tasks", "--json"], ["--xray", "api", "--questions", "--json"],
                                      ["--xray", "api", "--memory", "--json"], ["--xray", "api", "--schedules", "--json"]])
        XCTAssertEqual(got[.tasks], [XrayItem(title: "Fix it", detail: "active")])
        XCTAssertEqual(XrayTab.shown(meta: nil, lists: got), [.tasks], "failed and empty reads show no tab")
    }

    // MARK: - Decoding (shapes from dch's README, "X-ray queries")

    private func lines(_ l: [String]) -> Data { Data(l.joined(separator: "\n").utf8) }

    func testDecodeTasks() {
        let d = lines([
            #"{"schema":1,"block":"tasks","session":"api","session_id":"x","source":"claude","title":null,"partial":false}"#,
            #"{"task":{"id":"12","title":"Fix the login test","status":"active","label":"in_progress","active":"Fixing","note":"see CI","created":null,"updated":null,"chapter":"f1a2:4096","created_chapter":"f1a2:0","blocked_by":["9"],"url":null,"group":null}}"#,
            #"{"task":{"id":"13","title":"Bell\u0007 and\nbreak‮","status":"pending"}}"#,
            "not json {",
            #"{"task":{"id":"14","status":"done"}}"#,
            #"{"task":"flat"}"#,
            #"{"done":true,"count":3,"dropped":0}"#,
        ])
        XCTAssertEqual(XrayLists.decode(.tasks, d), [
            XrayItem(title: "Fix the login test", detail: "in_progress · see CI"),
            XrayItem(title: "Bell and break", detail: "pending"),
        ])
    }

    func testDecodeQuestions() {
        let d = lines([
            #"{"schema":1,"session":"api","session_id":"x","source":"command","title":"dch questions","partial":false}"#,
            #"{"question":{"id":"OQ-3","title":"Ship the flag on?","status":"pending","label":"OPEN","note":"asked in review","url":null}}"#,
            #"{"question":{"id":"OQ-4","title":42}}"#,
            #"{"done":true,"count":1,"dropped":0}"#,
        ])
        XCTAssertEqual(XrayLists.decode(.questions, d), [XrayItem(title: "Ship the flag on?", detail: "OQ-3 · OPEN")])
    }

    func testDecodeMemory() {
        let d = lines([
            #"{"schema":1,"block":"memory","source":"claude","title":null,"partial":false}"#,
            #"{"memory":{"id":"fast","title":"Fast delivery","note":"test fast while building","kind":"feedback","scope":null,"updated":"2026-11-20T10:00:00Z","path":"/m/fast.md","session":null,"chapter":null,"body":"..."}}"#,
            #"{"memory":{"id":"/r/CLAUDE.md","title":"/r/CLAUDE.md","note":null,"kind":"instructions","scope":"project","path":"/r/CLAUDE.md","body":null}}"#,
            #"{"memory":{"#,
            #"{"done":true,"count":2,"dropped":0}"#,
        ])
        XCTAssertEqual(XrayLists.decode(.memory, d), [
            XrayItem(title: "Fast delivery", detail: "feedback · test fast while building"),
            XrayItem(title: "/r/CLAUDE.md", detail: "instructions · /r/CLAUDE.md"),
        ])
    }

    func testDecodeSchedules() {
        let long = String(repeating: "x", count: 500)
        let d = lines([
            #"{"schema":1,"block":"schedules","session":"api","session_id":"x","source":"claude","live":true,"title":null,"partial":false}"#,
            #"{"schedule":{"id":"3f9a12bc","kind":"cron","status":"pending","recurring":true,"cron":"*/10 * * * *","human":"every 10 minutes","durable":false,"prompt":"check CI on #812","reason":null}}"#,
            #"{"schedule":{"id":"wakeup","kind":"wakeup","status":"fired","cron":null,"human":"in 20m","prompt":null}}"#,
            #"{"schedule":{"id":"h1","kind":"heartbeat","status":"fired","prompt":"\#(long)"}}"#,
            #"{"done":true,"count":3,"dropped":0}"#,
        ])
        let rows = XrayLists.decode(.schedules, d)
        XCTAssertEqual(Array(rows.prefix(2)), [
            XrayItem(title: "check CI on #812", detail: "every 10 minutes · pending"),
            XrayItem(title: "in 20m", detail: "in 20m · fired"),
        ])
        XCTAssertEqual(rows.last?.title.count, 200, "text capped")
        XCTAssertEqual(rows.last?.detail, "fired")
    }

    // MARK: - Tabs

    func testTabsOnlyWithContentInOrder() {
        let one = [XrayItem(title: "a", detail: "")]
        XCTAssertEqual(XrayTab.shown(meta: nil, lists: [:]), [])
        XCTAssertEqual(XrayTab.shown(meta: nil, lists: [.schedules: one, .tasks: one, .memory: [], .questions: one]),
                       [.tasks, .questions, .schedules])
        let prs = SessionMeta(open: [.init(url: nil, repo: "o/r", num: 1, title: "")])
        XCTAssertEqual(XrayTab.shown(meta: prs, lists: [.memory: one, .schedules: one]), [.prs, .memory, .schedules])
        XCTAssertEqual(XrayTab.shown(meta: SessionMeta(merged: 2), lists: [:]), [.prs], "merged only still shows PRs")
    }
}
