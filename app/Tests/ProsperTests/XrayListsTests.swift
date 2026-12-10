import XCTest
import Network
import SwiftUI
@testable import Prosper

/// #2083: the ctl client (0x30 → 0x31… 0x33), the `xray` gate and the drawer's four list tabs.
final class XrayListsTests: XCTestCase {
    func testShownSchedulesPendingOnly() {
        // #2179: Schedules keeps pending rows only; Questions keep answered ones.
        let p = XrayItem(title: "p", detail: "", open: true), f = XrayItem(title: "f", detail: "", open: false)
        XCTAssertEqual(XrayItem.shown(.schedules, [f, p, f]).map(\.title), ["p"])
        XCTAssertEqual(XrayItem.shown(.schedules, [f, f]), [])
        XCTAssertEqual(XrayItem.shown(.questions, [f, p]).map(\.title), ["f", "p"])
    }

    /// #2242: Questions: open (headerless when alone), then "Answered" folded; each keeps its order.
    func testQuestionGroupsDropped() {
        let d1 = Date(timeIntervalSince1970: 100), d2 = Date(timeIntervalSince1970: 200)
        func q(_ t: String, _ st: String, _ d: Date? = nil) -> XrayItem { XrayItem(title: t, detail: "", open: st == "pending", status: st, sortDate: d) }
        let g = XrayItem.groups(.questions, [q("o", "pending"), q("n", "done"), q("old", "done", d1), q("new", "completed", d2), q("x", "dropped"), q("y", "deleted")])
        XCTAssertEqual(g.map(\.title), ["Open", "Answered", "Dropped"])
        XCTAssertEqual(g.map { $0.items.map(\.title) }, [["o"], ["new", "old", "n"], ["x", "y"]], "newest first, undated last")
        XCTAssertEqual(g.map(\.folds), [false, true, false], "Dropped doesn't fold")
        XCTAssertEqual(XrayItem.groups(.questions, [q("o", "pending"), q("n", "done")]).map(\.title), ["Open", "Answered"], "no Dropped when none")
        XCTAssertEqual(XrayItem.groups(.questions, [q("x", "dropped")]).map(\.title), ["Dropped"], "a lone Dropped keeps its header")
    }

    func testQuestionGroups() {
        let a = XrayItem(title: "a", detail: "", open: false, status: "done"), b = XrayItem(title: "b", detail: ""),
            c = XrayItem(title: "c", detail: "", open: false, status: "done"), d = XrayItem(title: "d", detail: "")
        let g = XrayItem.groups(.questions, [a, b, c, d])
        XCTAssertEqual(g.map(\.title), ["Open", "Answered"])
        XCTAssertEqual(g.map(\.count), [2, 2])
        XCTAssertEqual(g.map(\.defaultOpen), [true, false])
        XCTAssertEqual(g.map(\.folds), [false, true], "Answered is the disclosure; Open is a plain header")
        XCTAssertEqual(g.map { $0.items.map(\.title) }, [["b", "d"], ["a", "c"]])
        let lone = XrayItem.groups(.questions, [b, d])
        XCTAssertEqual(lone, [XrayItem.Group(title: nil, count: 2, defaultOpen: true, folds: false, items: [b, d])], "lone open group: the tab's count, no header")
        let answered = XrayItem.groups(.questions, [a, c])
        XCTAssertEqual(answered.map(\.title), ["Answered"], "0 open: the answered group's count isn't the tab's, so it keeps its header")
        XCTAssertEqual(answered.first?.defaultOpen, false)
        XCTAssertEqual(XrayItem.groups(.questions, []), [])
    }

    /// #2242 (#2240): Tasks by status: In progress open, Pending/Done/Dropped folded, in that order; unknown words are Pending.
    func testTaskGroups() {
        func t(_ title: String, _ status: String?) -> XrayItem { XrayItem(title: title, detail: "", status: status) }
        let rows = [t("d1", "done"), t("p1", "pending"), t("a1", "active"), t("x1", "dropped"), t("p2", "PARKED"),
                    t("a2", "in_progress"), t("d2", "completed"), t("x2", "deleted"), t("p3", nil)]
        let g = XrayItem.groups(.tasks, rows)
        XCTAssertEqual(g.map(\.title), ["In progress", "Pending", "Done", "Dropped"])
        XCTAssertEqual(g.map(\.count), [2, 3, 2, 2])
        XCTAssertEqual(g.map(\.defaultOpen), [true, false, false, false])
        XCTAssertEqual(g.map(\.folds), [true, true, true, true])
        XCTAssertEqual(g.map { $0.items.map(\.title) }, [["a1", "a2"], ["p1", "p2", "p3"], ["d1", "d2"], ["x1", "x2"]])
        // A lone group holds the tab's count: no header, always open, whichever status.
        for s in ["pending", "done", "active"] {
            let lone = XrayItem.groups(.tasks, [t("a", s), t("b", s)])
            XCTAssertEqual(lone.map(\.title), [nil]); XCTAssertEqual(lone.first?.defaultOpen, true); XCTAssertEqual(lone.first?.folds, false)
        }
        XCTAssertEqual(XrayItem.groups(.tasks, [t("a", "active"), t("b", "done")]).map(\.title), ["In progress", "Done"], "empty groups go")
        // Other tabs: one headerless group; Schedules keeps pending rows only.
        let m = XrayItem(title: "m", detail: "")
        XCTAssertEqual(XrayItem.groups(.memory, [m]).map(\.title), [nil])
        XCTAssertEqual(XrayItem.groups(.schedules, [XrayItem(title: "f", detail: "", open: false)]), [])
    }

    /// #2253: a row matches on its title or detail, case-insensitive substring; blank filters match all.
    func testFilterMatch() {
        let r = XrayItem(title: "Fix the Login bug", detail: "needs REVIEW")
        XCTAssertTrue(XrayItem.matches(r, "login"))
        XCTAssertTrue(XrayItem.matches(r, "review"))
        XCTAssertTrue(XrayItem.matches(r, "  BUG "))
        XCTAssertFalse(XrayItem.matches(r, "deploy"))
        XCTAssertTrue(XrayItem.matches(r, ""))
        XCTAssertTrue(XrayItem.matches(r, "   "))
        XCTAssertNil(XrayItem.filterText(" \n"))
    }

    /// #2253: while filtering, groups keep only matches, empty ones go, folded ones are open; a lone headerless group stays.
    func testFilteredGroups() {
        func t(_ title: String, _ status: String) -> XrayItem { XrayItem(title: title, detail: "", status: status) }
        let g = XrayItem.groups(.tasks, [t("api a", "active"), t("ui b", "pending"), t("api c", "done"), t("ui d", "dropped")])
        XCTAssertEqual(XrayItem.filtered(g, ""), g, "no filter: as given")
        let f = XrayItem.filtered(g, "API")
        XCTAssertEqual(f.map(\.title), ["In progress", "Done"], "groups without a match are hidden")
        XCTAssertEqual(f.map(\.count), [1, 1])
        XCTAssertEqual(f.map(\.defaultOpen), [true, true], "Done is folded by default, open while it matches")
        XCTAssertEqual(f.map(\.folds), [true, true], "still a disclosure: a tap can shut it")
        XCTAssertEqual(XrayItem.filtered(g, "zzz"), [])
        let lone = XrayItem.filtered(XrayItem.groups(.memory, [XrayItem(title: "x", detail: "y"), XrayItem(title: "z", detail: "")]), "Y")
        XCTAssertEqual(lone, [XrayItem.Group(title: nil, count: 1, defaultOpen: true, folds: false, items: [XrayItem(title: "x", detail: "y")])])
    }

    /// #2253: "<shown> of <total>" while a filter is typed; nil without one.
    func testFilterFooter() {
        XCTAssertEqual(XrayItem.filterFooter("a", shown: 3, total: 40), "3 of 40")
        XCTAssertEqual(XrayItem.filterFooter("a", shown: 0, total: 40), "0 of 40")
        XCTAssertNil(XrayItem.filterFooter("a", shown: 0, total: 0))
        XCTAssertEqual(XrayDrawer.prEmpty(meta: nil), "Pull requests unavailable")
        var m = SessionMeta(); m.knownEmpty = true
        XCTAssertEqual(XrayDrawer.prEmpty(meta: m), "No open pull requests")
        XCTAssertNil(XrayItem.filterFooter("", shown: 40, total: 40))
        XCTAssertNil(XrayItem.filterFooter("  ", shown: 40, total: 40))
    }

    /// #2253: the filter tabs, and "No matches" in place of the rows' notes or the empty text; spinners and failures stay.
    func testFilterTabsAndNote() {
        XCTAssertEqual(XrayTab.allCases.filter(\.filters), [.agents, .shells, .tasks, .questions, .memory, .schedules])
        let none = XrayDrawer.ListNote.text("No matches")
        XCTAssertEqual(XrayDrawer.filterNote(tab: .tasks, note: .none, filtering: true, rows: true, matches: false), none)
        XCTAssertEqual(XrayDrawer.filterNote(tab: .tasks, note: .updating, filtering: true, rows: true, matches: false), none)
        XCTAssertEqual(XrayDrawer.filterNote(tab: .tasks, note: .text("No tasks"), filtering: true, rows: false, matches: false), .text("No tasks"))   // #2257: empty tab keeps its note
        XCTAssertEqual(XrayDrawer.filterNote(tab: .tasks, note: .loading, filtering: true, rows: false, matches: false), .loading)
        XCTAssertEqual(XrayDrawer.filterNote(tab: .tasks, note: .text("Tasks unavailable"), filtering: true, rows: false, matches: false), .text("Tasks unavailable"))
        XCTAssertEqual(XrayDrawer.filterNote(tab: .tasks, note: .text("No tasks"), filtering: false, rows: false, matches: false), .text("No tasks"))
        XCTAssertEqual(XrayDrawer.filterNote(tab: .tasks, note: .cut, filtering: true, rows: true, matches: true), .cut)
    }

    /// #2242 (#2227): the Tasks header's `title` reaches the rows (read and follow); "<name> ledger" reads as "Ledger" + name.
    func testTasksListTitle() {
        let d = lines([#"{"schema":1,"block":"tasks","source":"command","title":"dch ledger","partial":false}"#,
                       #"{"task":{"id":"1","title":"T","status":"PARKED"}}"#, #"{"done":true}"#])
        XCTAssertEqual(XrayLists.decode(.tasks, d).first?.list, "dch ledger")
        XCTAssertEqual(XrayLists.decode(.tasks, d).first?.status, "PARKED")
        XCTAssertNil(XrayLists.decode(.tasks, lines([#"{"schema":1,"block":"tasks","title":null}"#, #"{"task":{"title":"T"}}"#])).first?.list)
        var f = XrayFollow()
        _ = f.feed(chunk([#"{"schema":1,"block":"tasks","title":"dch ledger"}"#, #"{"task":{"id":"1","title":"T"}}"#, #"{"done":true}"#]))
        XCTAssertEqual(f.items(.tasks).first?.list, "dch ledger")
        _ = f.feed(chunk([#"{"schema":1,"block":"tasks","title":null}"#, #"{"task":{"id":"1","title":"T"}}"#, #"{"done":true}"#]))
        XCTAssertNil(f.items(.tasks).first?.list, "a later block without a title clears it")
        XCTAssertEqual(XrayItem.heading("dch ledger")?.label, "Ledger")
        XCTAssertEqual(XrayItem.heading("dch ledger")?.name, "dch")
        XCTAssertEqual(XrayItem.heading("GitHub issues")?.label, "GitHub issues")
        XCTAssertNil(XrayItem.heading("GitHub issues")?.name)
        XCTAssertNil(XrayItem.heading(" ledger")?.name)
        XCTAssertNil(XrayItem.heading(nil)); XCTAssertNil(XrayItem.heading("  "))
    }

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
        var sequence: [String: [(Data, Int)]] = [:]
        /// #2097: the follow's stdout chunks, then exit 0; nil refuses it.
        var follow: [Data]?
        var follows: [[String]] = []
        /// #2118: the follow is kept open, its chunks yielded by the test through `stream`.
        var holdFollow = false
        var stream: AsyncThrowingStream<Data, Error>.Continuation?
        /// #2118: the flags whose ctl reply waits until they are removed.
        var held: Set<String> = []
        func ctlStream(argv: [String]) -> AsyncThrowingStream<Data, Error> {
            follows.append(argv)
            let follow = follow
            return AsyncThrowingStream { c in
                if holdFollow { stream = c; return }
                guard let follow else { return c.finish(throwing: TransportError.refused(code: "busy", message: "no")) }
                follow.forEach { c.yield($0) }
                c.finish()
            }
        }
        func listSessions() async throws -> [DchSession] { [] }
        func attach(name: String, cols: Int, rows: Int) async throws -> TerminalStream { throw TransportError.notConnected }
        func create(name: String?, command: [String], cols: Int, rows: Int, group: String?) async throws -> TerminalStream { throw TransportError.notConnected }
        func kill(name: String) async throws {}
        func rename(name: String, alias: String?) async throws {}
        func ctl(argv: [String]) async throws -> (stdout: Data, exit: Int) {
            await MainActor.run { asked.append(argv) }
            let key = argv.count > 2 ? argv[2] : argv[0]   // #2082: `--ls-json` alone
            while await MainActor.run(body: { held.contains(key) }) { try await Task.sleep(nanoseconds: 10_000_000) }
            // #2381: a flag's queued replies go first, in order; the last one repeats
            if let q = await MainActor.run(body: { () -> (Data, Int)? in
                guard let n = sequence[key], !n.isEmpty else { return nil }
                return n.count > 1 ? sequence[key]!.removeFirst() : n[0]
            }) { return q }
            guard let r = replies[key] else { throw TransportError.server("no") }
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

        f.replies["--tasks"] = (Data((#"{"schema":1,"block":"tasks"}"# + "\n" + #"{"task":{"title":"Fix it","status":"active"}}"#).utf8), 0)
        f.replies["--memory"] = (Data(#"{"memory":{"title":"Notes"}}"#.utf8), 1)   // a non-zero exit: no rows
        await XrayLists.load(name: "api", ops: [.ctl, .xray], over: f) { got[$0] = $1 }
        XCTAssertEqual(Set(f.asked), [["--xray", "api", "--prompts", "--json", "--limit", "500"], ["--xray", "api", "--refs", "--json", "--limit", "500"], ["--xray", "api", "--json"], ["--xray", "api", "--tasks", "--json"], ["--xray", "api", "--questions", "--json"],
                                      ["--xray", "api", "--memory", "--json"], ["--xray", "api", "--schedules", "--json"]])
        XCTAssertEqual(bare(got[.tasks]), [XrayItem(title: "Fix it", detail: "active")])
    }

    /// #2158: the light `--prompts` / `--refs` reads first; the corpus only when either fails.
    @MainActor
    func testLightReadsThenTheCorpus() async {
        let prompts = lines([#"{"schema":1,"block":"prompts","session":"api"}"#,
                             #"{"prompt":{"anchor":"f1:0","i":1,"offset":0,"at":null,"kind":"prompt","text":"Light"}}"#,
                             #"{"done":true,"count":1,"dropped":0}"#])
        let refs = lines([#"{"schema":1,"block":"refs","session":"api"}"#,
                          #"{"ref":{"key":"pull:o/r#1","shape":"pull","text":"o/r#1","count":1}}"#, #"{"done":true,"count":1}"#])
        let corpus = (Data(#"{"chapters":[{"anchor":"c:0","title":"Corpus"}],"refs":[]}"#.utf8), 0)
        let f = Fake()
        f.replies = ["--prompts": (prompts, 0), "--refs": (refs, 0), "--json": corpus]
        var got: [XrayTab: [XrayItem]] = [:]
        await XrayLists.load(name: "light", ops: [.ctl, .xray], over: f, tabs: [.prompts]) { got[$0] = $1 }
        XCTAssertEqual(Set(f.asked), [["--xray", "light", "--prompts", "--json", "--limit", "500"],
                                      ["--xray", "light", "--refs", "--json", "--limit", "500"]], "no corpus read without a block flag")
        XCTAssertEqual(got[.prompts]?.map(\.title), ["Light"])
        XCTAssertEqual(got[.refs]?.map(\.key), ["o/r#1"])

        let g = Fake()
        g.replies = ["--prompts": (Data("usage".utf8), 2), "--refs": (refs, 0), "--json": corpus]
        got = [:]
        await XrayLists.load(name: "old", ops: [.ctl, .xray], over: g, tabs: [.prompts]) { got[$0] = $1 }
        XCTAssertTrue(g.asked.contains(["--xray", "old", "--json"]), "an older dch's exit 2: the corpus read")
        XCTAssertEqual(got[.prompts]?.map(\.title), ["Corpus"])
        XCTAssertEqual(got[.refs], [])

        let h = Fake()
        h.replies = ["--prompts": (prompts, 0), "--refs": (Data(refs.dropLast(16)), 0)]   // no footer; the corpus fails too
        got = [:]
        await XrayLists.load(name: "cut", ops: [.ctl, .xray], over: h, tabs: [.prompts]) { got[$0] = $1 }
        XCTAssertTrue(h.asked.contains(["--xray", "cut", "--json"]))
        XCTAssertNil(got[.prompts], "#2118: a failed fallback delivers nothing")
    }

    // MARK: - Decoding (shapes from dch's README, "X-ray queries")

    private func lines(_ l: [String]) -> Data { Data(l.joined(separator: "\n").utf8) }

    /// The rows without their #2119 details, for the list assertions.
    private func bare(_ items: [XrayItem]?) -> [XrayItem]? {
        items?.map { XrayItem(title: $0.title, detail: $0.detail, key: $0.key, url: $0.url) }
    }

    private func when(_ iso: String) -> String {
        ISO8601DateFormatter().date(from: iso)!.formatted(date: .abbreviated, time: .shortened)
    }

    private typealias F = XrayInfo.Field

    // #2119: rows as dch's README shows them.
    private let taskRow = #"{"task":{"id":"12","title":"Fix the login test","status":"active","label":"in_progress","active":"Fixing","note":"see CI\u202e\u0007","created":"2026-11-14T07:01:02Z","updated":"not a date","chapter":"f1a2:4096","created_chapter":"f1a2:0","blocked_by":["9","10"],"url":"https://example.com/t/12","group":null}}"#
    private let memoryRow = #"{"memory":{"id":"fast","title":"Fast delivery","note":"","kind":"feedback","scope":null,"updated":"2026-11-20T10:00:00Z","path":"/m/fast.md","session":null,"chapter":"f1a2:0","body":"Line one\n\u001b[1mbold\u001b[0m\tline"}}"#
    private let scheduleRow = #"{"schedule":{"id":"wakeup","kind":"wakeup","status":"pending","recurring":false,"cron":null,"human":"in 20m","durable":false,"prompt":"check again","reason":"waiting","created":"2026-11-27T08:05:00Z","next":"2026-11-27T08:25:00Z","last_fired":"2026-11-27T08:04:00Z","expires":null,"fires":14,"noop_streak":6,"chapter":"f1a2:8192","created_chapter":"f1a2:8192"}}"#

    /// #2259: rows keep their ids across a refresh; duplicates are made unique; no id falls back to position.
    func testRowIDs() throws {
        func row(_ id: String?) -> XrayItem { XrayItem(title: "T", detail: "", rowID: id) }
        XCTAssertEqual(XrayItem.ids([row("k1"), row("k2")]).last, XrayItem.ids([row("k0"), row("k1"), row("k2")]).last)
        XCTAssertEqual(XrayItem.ids([row("a"), row("a"), row("a")]), ["a", "a#1", "a#2"])
        XCTAssertEqual(XrayItem.ids([row(nil), XrayItem(title: "Q", detail: "", key: "q"), row(nil)]), ["#0", "q", "#2"])
        let t = try XCTUnwrap(XrayLists.decode(.tasks, lines([#"{"task":{"id":"k2","title":"T"}}"#])).first)
        XCTAssertEqual(t.rowID, "k2")
    }

    func testTaskWithoutIdHasNoIDField() throws {
        let t = try XCTUnwrap(XrayLists.decode(.tasks, lines([#"{"task":{"title":"T","status":"active"}}"#, #"{"task":{"id":"","title":"U","status":"active"}}"#])))
        XCTAssertEqual(t.count, 2)
        for i in t { XCTAssertFalse(i.info?.fields.contains { $0.label == "ID" } ?? true) }
    }

    private func checkDetails(_ task: XrayItem?, _ memory: XrayItem?, _ schedule: XrayItem?, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(task?.info, XrayInfo(fields: [F(label: "ID", value: "12"), F(label: "Status", value: "in_progress"), F(label: "Note", value: "see CI"),
                                                     F(label: "Blocked by", value: "9, 10"), F(label: "Created", value: when("2026-11-14T07:01:02Z")),
                                                     F(label: "Updated", value: "not a date")],
                                            chapter: "f1a2:4096"), file: file, line: line)
        XCTAssertEqual(task?.url, URL(string: "https://example.com/t/12"), file: file, line: line)
        XCTAssertEqual(memory?.info, XrayInfo(fields: [F(label: "Kind", value: "feedback"), F(label: "Path", value: "/m/fast.md"),
                                                       F(label: "Updated", value: when("2026-11-20T10:00:00Z"))],
                                              body: "Line one\nbold line", chapter: "f1a2:0"), "nulls and empties left out", file: file, line: line)
        XCTAssertNil(memory?.url, file: file, line: line)
        XCTAssertEqual(schedule?.info, XrayInfo(fields: [F(label: "Status", value: "pending"), F(label: "Schedule", value: "in 20m"),
                                                         F(label: "Next run", value: when("2026-11-27T08:25:00Z")),
                                                         F(label: "Last run", value: when("2026-11-27T08:04:00Z")),
                                                         F(label: "Fires", value: "14"), F(label: "Created", value: when("2026-11-27T08:05:00Z"))],
                                                chapter: "f1a2:8192"), "a prompt the title holds whole isn't repeated", file: file, line: line)
    }

    func testRowDetails() throws {
        checkDetails(XrayLists.decode(.tasks, lines([taskRow])).first, XrayLists.decode(.memory, lines([memoryRow])).first,
                     XrayLists.decode(.schedules, lines([scheduleRow])).first)
        let long = String(repeating: "y", count: 300)
        let s = XrayLists.decode(.schedules, lines([#"{"schedule":{"id":"h","prompt":"\#(long)"}}"#])).first
        XCTAssertEqual(s?.info?.body, long, "a prompt past the title's cap shows whole")
        XCTAssertFalse(XrayDetailView.showsTitle(try XCTUnwrap(s)), "long schedule: the body carries the text")
        let lines3 = (1...3).map { "line \($0) " + String(repeating: "z", count: 90) }.joined(separator: "\\n")
        let multi = try XCTUnwrap(XrayLists.decode(.schedules, lines([#"{"schedule":{"id":"m","prompt":"\#(lines3)"}}"#])).first)
        XCTAssertNotNil(multi.info?.body)
        XCTAssertFalse(XrayDetailView.showsTitle(multi), "a multi-line prompt: its title has spaces where the body has newlines")
        XCTAssertTrue(XrayDetailView.showsTitle(try XCTUnwrap(XrayLists.decode(.schedules, lines([scheduleRow])).first)), "short schedule: no body")
        XCTAssertTrue(XrayDetailView.showsTitle(try XCTUnwrap(XrayLists.decode(.memory, lines([memoryRow])).first)), "memory title is a name")
        XCTAssertNotNil(XrayLists.decode(.questions, lines([#"{"question":{"id":"OQ-3","title":"Q"}}"#])).first?.info, "#2178: questions have details")
    }

    func testScheduleCutAndJitter() throws {
        func row(_ tail: String) throws -> XrayInfo {
            try XCTUnwrap(XrayLists.decode(.schedules, lines([#"{"schedule":{"id":"j","prompt":"go","human":"Every day at 12:37 PM"\#(tail)}}"#])).first?.info)
        }
        func field(_ i: XrayInfo, _ l: String) -> String? { i.fields.first { $0.label == l }?.value }
        XCTAssertEqual(try row(#","cut":true"#).body, "go\n…", "cut keeps the body even when the title equals it")
        XCTAssertNil(try row("").body)
        let long = (1...60).map { "line \($0) " + String(repeating: "x", count: 90) }.joined(separator: "\n")
        let whole = try XCTUnwrap(XrayLists.decode(.schedules, lines([#"{"schedule":{"id":"w","prompt":"\#(long.replacingOccurrences(of: "\n", with: "\\n"))"}}"#])).first?.info?.body)
        XCTAssertEqual(whole, long, "a 5.8 K prompt under dch's 8 KiB cap shows whole, newlines kept, no …")
        let huge = String(repeating: "y", count: 20_000)
        let capped = try XCTUnwrap(XrayLists.decode(.schedules, lines([#"{"schedule":{"id":"h","prompt":"\#(huge)","cut":true}}"#])).first?.info?.body)
        XCTAssertTrue(capped.hasSuffix("y\n…"), "one … even when both caps hit")
        XCTAssertEqual(field(try row(#","jitter_s":1800"#), "Schedule"), "Every day at 12:37 PM · runs about 30 min later")
        XCTAssertEqual(field(try row(#","jitter_s":5400"#), "Schedule"), "Every day at 12:37 PM · runs about 1 h 30 min later")
        XCTAssertEqual(field(try row(#","jitter_s":30"#), "Schedule"), "Every day at 12:37 PM")
        XCTAssertEqual(field(try row(""), "Schedule"), "Every day at 12:37 PM")
        let f = try row(#","fires":3,"last_fired":"2026-11-27T08:04:00Z""#)
        XCTAssertEqual(field(f, "Fires"), "3")
        XCTAssertNotNil(field(f, "Last run"))
    }

    // dch 1.211.0: "description" follows "note"; "cut" follows it when the 16 KB cap hit.
    private func descRow(_ tail: String) -> String {
        #"{"task":{"id":"12","title":"Fix the login test","status":"active","label":"in_progress","note":"first line",\#(tail)"created":null,"updated":null,"blocked_by":[]}}"#
    }

    func testTaskDescriptionBody() throws {
        let desc = #""description":"first line\nsecond \u001b[1mbold\u001b[0m\n\nthird","#
        let multi = XrayLists.decode(.tasks, lines([descRow(desc)])).first?.info
        XCTAssertEqual(multi?.body, "first line\nsecond bold\n\nthird")
        XCTAssertEqual(multi?.fields, [F(label: "ID", value: "12"), F(label: "Status", value: "in_progress")], "no Note beside a body")
        let cut = XrayLists.decode(.tasks, lines([descRow(desc + #""cut":true,"#)])).first?.info
        XCTAssertEqual(cut?.body, "first line\nsecond bold\n\nthird\n…")
        let notCut = XrayLists.decode(.tasks, lines([descRow(desc + #""cut":"true","#)])).first?.info
        XCTAssertEqual(notCut?.body, multi?.body, "only a real true marks a cut")
        for tail in [#""description":null,"#, "", #""description":"   ","#, #""description":"\n\n","#] {
            let i = XrayLists.decode(.tasks, lines([descRow(tail)])).first?.info
            XCTAssertNil(i?.body)
            XCTAssertEqual(i?.fields, [F(label: "ID", value: "12"), F(label: "Status", value: "in_progress"), F(label: "Note", value: "first line")])
        }
        var f = XrayFollow()
        _ = f.feed(chunk([#"{"schema":1,"block":"tasks"}"#, #"{"done":true}"#]))
        XCTAssertEqual(f.feed(chunk([descRow(desc + #""cut":true,"#)])), [.tasks])
        XCTAssertEqual(f.items(.tasks).first?.info, cut, "the follow delta gives the same info")
    }

    func testFollowRowDetails() {
        var f = XrayFollow()
        _ = f.feed(chunk([#"{"schema":1,"block":"tasks"}"#, #"{"task":{"id":"12","title":"old"}}"#, #"{"done":true}"#,
                          #"{"schema":1,"block":"memory"}"#, #"{"done":true}"#, #"{"schema":1,"block":"schedules"}"#, #"{"done":true}"#]))
        XCTAssertEqual(f.feed(chunk([taskRow, memoryRow, scheduleRow])), [.tasks, .memory, .schedules])
        checkDetails(f.items(.tasks).first, f.items(.memory).first, f.items(.schedules).first)
    }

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
        XCTAssertEqual(bare(XrayLists.decode(.tasks, d)), [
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
        XCTAssertEqual(XrayLists.decode(.questions, d), [XrayItem(title: "Ship the flag on?", detail: "OQ-3 · OPEN", key: "OQ-3",
                                                                    info: XrayInfo(fields: [F(label: "ID", value: "OQ-3"), F(label: "Status", value: "OPEN"), F(label: "Note", value: "asked in review")]), status: "pending", rowID: "OQ-3")])
    }

    func testDecodeMemory() {
        let d = lines([
            #"{"schema":1,"block":"memory","source":"claude","title":null,"partial":false}"#,
            #"{"memory":{"id":"fast","title":"Fast delivery","note":"test fast while building","kind":"feedback","scope":null,"updated":"2026-11-20T10:00:00Z","path":"/m/fast.md","session":null,"chapter":null,"body":"..."}}"#,
            #"{"memory":{"id":"/r/CLAUDE.md","title":"/r/CLAUDE.md","note":null,"kind":"instructions","scope":"project","path":"/r/CLAUDE.md","body":null}}"#,
            #"{"memory":{"#,
            #"{"done":true,"count":2,"dropped":0}"#,
        ])
        XCTAssertEqual(bare(XrayLists.decode(.memory, d)), [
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
        XCTAssertEqual(bare(Array(rows.prefix(2))), [
            XrayItem(title: "check CI on #812", detail: "every 10 minutes · pending"),
            XrayItem(title: "in 20m", detail: "in 20m · fired"),
        ])
        XCTAssertEqual(rows.last?.title.count, 200, "text capped")
        XCTAssertEqual(rows.last?.detail, "fired")
    }

    // MARK: - Tabs

    /// #2134: the bar's counts: questions not done or dropped, schedules still pending; junk rows don't count.
    func testOpenQuestionsAndActiveSchedulesCount() {
        let q = XrayLists.decode(.questions, lines([
            #"{"schema":1,"session":"api","source":"command","title":"dch questions","partial":false}"#,
            #"{"question":{"id":"OQ-3","title":"Ship?","status":"pending","label":"OPEN"}}"#,
            #"{"question":{"id":"OQ-4","title":"Rename?","status":"active"}}"#,
            #"{"question":{"id":"OQ-5","title":"Old","status":"done"}}"#,
            #"{"question":{"id":"OQ-6","title":"Gone","status":"dropped"}}"#,
            #"{"question":{"id":"OQ-7","title":"No status"}}"#,
            #"{"question":{"id":"OQ-8","status":"pending"}}"#,
            #"{"question":"flat"}"#, "not json {",
            #"{"done":true,"count":6,"dropped":0}"#,
        ]))
        XCTAssertEqual(XrayLists.openCount(q), 3)
        let s = XrayLists.decode(.schedules, lines([
            #"{"schedule":{"id":"a","status":"pending","recurring":true,"human":"every 10 minutes","prompt":"check"}}"#,
            #"{"schedule":{"id":"b","status":"pending","recurring":false,"human":"in 20m"}}"#,
            #"{"schedule":{"id":"c","status":"fired","recurring":false,"prompt":"once"}}"#,
            #"{"schedule":{"id":"d","status":"expired","recurring":true,"prompt":"old"}}"#,
            #"{"schedule":{"id":"e","status":"deleted","prompt":"x"}}"#,
            #"{"schedule":{"id":"f","status":"ended","prompt":"y"}}"#,
            #"{"schedule":{"id":"g","status":7,"prompt":"z"}}"#,
            #"{"schedule":{"status":"pending"}}"#, "{",
        ]))
        XCTAssertEqual(s.count, 7, "the drawer still lists the ended ones")
        XCTAssertEqual(XrayLists.openCount(s), 2)
        XCTAssertEqual(XrayLists.openCount([]), 0)
        XCTAssertNil(XrayLists.openCount(nil), "not read: missing")
    }

    /// #2134: every drawer lists all its tabs (see testAllTabsAlwaysListed).
    func testDrawerGroupsTabs() {
        XCTAssertEqual(XrayGroup.agents.shown(xray: false), [.agents, .shells])
        XCTAssertEqual(XrayGroup.inbox.shown(xray: false), [.prs, .questions, .schedules])
        XCTAssertEqual(Set(XrayGroup.agents.tabs + XrayGroup.inbox.tabs + XrayGroup.xray.tabs), Set(XrayTab.allCases), "every tab has a drawer")
    }

    // MARK: - Agents and Shells (#2082, README `--ls-json`)

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func stamp(_ t: Double) -> String { Date(timeIntervalSince1970: t).formatted(date: .abbreviated, time: .shortened) }

    private var lsJSON: Data {
        Data(#"""
        [{"name":"other","subagents":[{"id":"x","type":"Explore","description":"Not this one","started":1799999000,"state":"running","row":0}],
          "shells":[{"id":"y","pid":1,"started":1799999000,"command":"sleep 9","output":"/t/y.output","pgid":1}]},
         {"name":"api","agents":2,
          "subagents":[
            {"id":"a1","type":"worker","description":"Fix the \u202elogin\u0007 test","started":1799999700,"state":"running","row":0},
            {"id":"a2","type":"Explore","description":"","started":1799990000,"state":"done","ended":1799993725,"row":null},
            {"id":"a3","type":"Plan","description":"Plan it","started":1799999950.5,"state":"failed","ended":1799999980.9},
            {"id":"a4","type":"","description":""},
            "junk"],
          "shells":[
            {"id":"s1","pid":4242,"started":1799999990,"command":"npm test","output":"/tmp/t/s1.output","pgid":4242},
            {"id":"s2","pid":4300,"started":1799996400,"command":"make build 2>&1","output":"/tmp/t/s2.output","pgid":4300,"agent":"a1","agent_description":"Fix the login test","description":"Build it","background":true},
            {"id":null,"pid":4400,"started":1799999880,"command":"tail -f log","pgid":4400,"monitor":true}]}]
        """#.utf8)
    }

    func testAgentsAndShellsOfTheNamedSession() throws {
        let got = try XCTUnwrap(XrayLists.sessionLists(lsJSON, name: "api", now: now))
        XCTAssertEqual(bare(got.agents), [XrayItem(title: "Fix the login test", detail: "worker · Running · 5m"),
                                          XrayItem(title: "Explore", detail: "Explore · Done · 1h"),
                                          XrayItem(title: "Plan it", detail: "Plan · Failed · 30s")],
                       "only api's rows; running: now − started, else ended − started; an empty description shows the type")
        guard got.agents.count == 3 else { return }
        XCTAssertEqual(got.agents[0].info, XrayInfo(fields: [F(label: "Type", value: "worker"), F(label: "State", value: "Running"),
                                                            F(label: "Started", value: stamp(1799999700)), F(label: "Agent id", value: "a1")]))
        XCTAssertEqual(got.agents[1].info?.fields.map(\.label), ["Type", "State", "Started", "Ended", "Agent id"])
        XCTAssertEqual(got.agents[1].info?.fields[3].value, stamp(1799993725))
        XCTAssertEqual(bare(got.shells), [XrayItem(title: "npm test", detail: "Shell · 10s"),
                                          XrayItem(title: "Build it", detail: "Background · 1h · from Fix the login test"),
                                          XrayItem(title: "tail -f log", detail: "Monitor · 2m")])
        guard got.shells.count == 3 else { return }
        XCTAssertEqual(got.shells[1].info, XrayInfo(fields: [F(label: "Kind", value: "Background"), F(label: "Command", value: "make build 2>&1"),
                                                            F(label: "Started", value: stamp(1799996400)), F(label: "PID", value: "4300"),
                                                            F(label: "Output", value: "/tmp/t/s2.output"), F(label: "From agent", value: "Fix the login test")]))
        XCTAssertEqual(got.shells[2].info?.fields.map(\.label), ["Kind", "Command", "Started", "PID"], "a monitor with a null id and no output")
        XCTAssertNil(got.shells[0].url)
        XCTAssertNil(got.shells[0].info?.chapter)
        let other = try XCTUnwrap(XrayLists.sessionLists(lsJSON, name: "other", now: now))
        XCTAssertEqual(other.agents.map(\.title), ["Not this one"])
        XCTAssertEqual(other.shells.map(\.title), ["sleep 9"])
    }

    @MainActor
    func testLsJSONFailureCallsFailedNotEach() async {
        let f = Fake()
        f.replies["--ls-json"] = (Data(), 1)
        var failed = 0, delivered = 0
        let poll = Task { await XrayLists.sessionLists(name: "api", ops: [.ctl], over: f, every: 0.02, failed: { failed += 1 }) { _, _ in delivered += 1 } }
        try? await Task.sleep(nanoseconds: 150_000_000)
        poll.cancel()
        await poll.value
        XCTAssertGreaterThan(failed, 0)
        XCTAssertEqual(delivered, 0)

        f.replies["--ls-json"] = (Data("[]".utf8), 0)
        var tabs: [XrayTab] = []
        let ok = Task { await XrayLists.sessionLists(name: "api", ops: [.ctl], over: f, every: 0.02, failed: { failed = -100 }) { t, _ in tabs.append(t) } }
        try? await Task.sleep(nanoseconds: 150_000_000)
        ok.cancel()
        await ok.value
        XCTAssertTrue(tabs.contains(.agents) && tabs.contains(.shells))
        XCTAssertGreaterThan(failed, -100)
    }

    func testEmptyText() {
        XCTAssertEqual(XrayDrawer.emptyText(tab: .shells, unavailable: true), "Running shells unavailable")
        XCTAssertEqual(XrayDrawer.emptyText(tab: .agents, unavailable: true), "Agents unavailable")
        XCTAssertEqual(XrayDrawer.emptyText(tab: .shells, unavailable: false), "No running shells")
    }

    func testBackgroundSubagentIsLiveAndTicks() throws {
        let n = now.timeIntervalSince1970
        let item = try XCTUnwrap(XrayLists.agent(["type": "worker", "state": "background", "started": n - 120, "ended": n - 60], now: now))
        XCTAssertTrue(item.detail.contains("Background"))
        XCTAssertTrue(item.detail.contains("2m"), item.detail)
        XCTAssertFalse(item.detail.contains("1m"), item.detail)
        let labels = item.info?.fields.map(\.label) ?? []
        XCTAssertTrue(labels.contains("Turn ended"), "\(labels)")
        XCTAssertFalse(labels.contains("Ended"), "\(labels)")
        let done = try XCTUnwrap(XrayLists.agent(["type": "worker", "state": "done", "started": n - 120, "ended": n - 60], now: now))
        XCTAssertTrue(done.info?.fields.map(\.label).contains("Ended") ?? false)
    }

    func testMissingOrWrongTypedListsAreEmpty() throws {
        let d = Data(#"[{"name":"api","shells":"no","subagents":[{"id":7,"type":"Explore","description":["x"],"started":"soon","state":3}]},{"name":"old"}]"#.utf8)
        let api = try XCTUnwrap(XrayLists.sessionLists(d, name: "api", now: now))
        XCTAssertEqual(api.shells, [], "a wrong-typed list is empty")
        XCTAssertEqual(bare(api.agents), [XrayItem(title: "Explore", detail: "Explore")], "wrong-typed fields drop, the row stays")
        let old = try XCTUnwrap(XrayLists.sessionLists(d, name: "old", now: now))
        XCTAssertEqual(old.agents, [], "an older master leaves the keys out")
        XCTAssertEqual(old.shells, [])
        XCTAssertEqual(XrayLists.sessionLists(d, name: "gone", now: now)?.agents, [])
        XCTAssertNil(XrayLists.sessionLists(Data("{}".utf8), name: "api"), "no array: keep what is shown")
    }

    @MainActor
    func testSessionListsRereadUntilTheDrawerCloses() async throws {
        let f = Fake()
        f.replies["--ls-json"] = (lsJSON, 0)
        var got: [XrayTab: [XrayItem]] = [:]
        await XrayLists.sessionLists(name: "api", ops: [.xray], over: f, every: 0.02) { got[$0] = $1 }
        XCTAssertEqual(f.asked, [], "no ctl, nothing sent")
        let poll = Task { await XrayLists.sessionLists(name: "polled", ops: [.ctl], over: f, every: 0.02) { got[$0] = $1 } }
        try await until { f.asked.count >= 3 }
        XCTAssertGreaterThanOrEqual(f.asked.count, 3, "read again while open")
        XCTAssertEqual(Set(f.asked), [["--ls-json"]])
        poll.cancel()
        await poll.value
        let n = f.asked.count
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(f.asked.count, n, "closing the drawer stops the re-read")

        f.replies["--ls-json"] = (lsJSON, 0)
        await withTaskGroup(of: Void.self) { g in   // one read, then closed
            g.addTask { await XrayLists.sessionLists(name: "api", ops: [.ctl], over: f, every: 60) { got[$0] = $1 } }
            try? await Task.sleep(nanoseconds: 200_000_000)
            g.cancelAll()
        }
        XCTAssertEqual(got[.agents]?.count, 3)
        got = [:]
        f.held = ["--ls-json"]
        let reopen = Task { await XrayLists.sessionLists(name: "api", ops: [.ctl], over: f) { got[$0] = $1 } }
        try await until { got[.shells] != nil }
        XCTAssertEqual(got[.shells]?.count, 3, "a reopen shows the cached lists before the read returns")
        reopen.cancel()
        f.held = []
        await reopen.value
    }

    // MARK: - Live (#2097)

    private func chunk(_ l: [String]) -> Data { Data((l.joined(separator: "\n") + "\n").utf8) }

    func testFollowAppliesDeltas() {
        var f = XrayFollow()
        let first = chunk([
            #"{"schema":1,"snapshot":{"schema":1,"session":"api","chapters":[],"refs":[]}}"#,
            #"{"schema":1,"block":"tasks","session":"api","source":"claude","title":null,"partial":false}"#,
            #"{"task":{"id":"1","title":"One","status":"active"}}"#,
            #"{"task":{"id":"2","title":"Two","status":"pending"}}"#,
        ])
        XCTAssertEqual(f.feed(first), [], "an open block shows nothing yet")
        XCTAssertTrue(f.started)
        XCTAssertEqual(f.feed(Data(#"{"done":true,"count":2}"#.utf8) + Data("\n".utf8) + Data(#"{"schema":1,"block":"mem"#.utf8)), [.tasks])
        XCTAssertEqual(f.items(.tasks).map(\.title), ["One", "Two"])
        XCTAssertEqual(f.feed(chunk([
            #"ory","source":"claude","title":null,"partial":false}"#,
            #"{"memory":{"id":"m","title":"Notes","kind":"feedback"}}"#,
            #"{"done":true,"count":1}"#,
        ])), [.memory], "a line split across chunks")
        XCTAssertEqual(bare(f.items(.memory)), [XrayItem(title: "Notes", detail: "feedback")])
        XCTAssertEqual(f.feed(chunk([
            #"{"schema":1,"task":{"id":"3","title":"Three","status":"pending"}}"#,
            #"{"task":{"id":"1","title":"One, done","status":"completed"}}"#,
            #"{"task":{"id":"2","gone":true}}"#,
            #"{"schedule":{"id":"c","kind":"cron","human":"hourly","status":"pending","prompt":"check"}}"#,
        ])), [.tasks, .schedules])
        XCTAssertEqual(f.items(.tasks).map(\.title), ["One, done", "Three"], "replaced in place, new last, gone removed")
        XCTAssertEqual(bare(f.items(.schedules)), [XrayItem(title: "check", detail: "hourly · pending")])
        XCTAssertEqual(f.feed(chunk([#"{"schema":1,"reset":{"why":"rotated"}}"#, #"{"schema":1,"block":"tasks","source":"none"}"#,
                                     #"{"done":true,"count":0}"#])), [.tasks])
        XCTAssertEqual(f.items(.tasks), [], "a block again starts its rows over")
        f.lineCap = 64
        XCTAssertEqual(f.feed(Data((String(repeating: "x", count: 200) + "\n").utf8) + chunk([#"{"task":{"id":"9","title":"Nine"}}"#])), [.tasks],
                       "a line past the cap is skipped, the next one read")
    }

    @MainActor
    func testLiveFollowsAndFallsBackWhenRefused() async {
        let f = Fake()
        f.replies["--tasks"] = (Data((#"{"schema":1,"block":"tasks"}"# + "\n" + #"{"task":{"title":"Polled"}}"#).utf8), 0)
        var got: [XrayTab: [XrayItem]] = [:]
        await XrayLists.live(name: "api", ops: [.ctl, .xray], over: f) { got[$0] = $1 }
        XCTAssertEqual(f.follows, [["--xray", "api", "--json", "--follow", "--tasks", "--memory", "--schedules"]])
        XCTAssertEqual(Set(f.asked), [["--xray", "api", "--prompts", "--json", "--limit", "500"], ["--xray", "api", "--refs", "--json", "--limit", "500"], ["--xray", "api", "--json"], ["--xray", "api", "--questions", "--json"],
                                      ["--xray", "api", "--tasks", "--json"], ["--xray", "api", "--memory", "--json"],
                                      ["--xray", "api", "--schedules", "--json"]], "refused: the one-shot reads")
        XCTAssertEqual(got[.tasks]?.map(\.title), ["Polled"])

        let g = Fake()
        g.follow = [chunk([#"{"schema":1,"block":"tasks","source":"claude"}"#, #"{"task":{"id":"1","title":"Live"}}"#, #"{"done":true}"#])]
        got = [:]
        await XrayLists.live(name: "api", ops: [.ctl, .xray], over: g) { got[$0] = $1 }
        XCTAssertEqual(Set(g.asked), Set(f.asked), "#2118: the one-shot reads run alongside, once")
        XCTAssertEqual(got[.tasks]?.map(\.title), ["Live"])
    }

    /// #2262: the questions header's stale state.
    func testCorpusStale() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func st(_ h: String) -> Date?? { XrayCorpus.stale(Data((h + "\n" + #"{"done":true}"#).utf8), now: now) }
        XCTAssertNil(st(#"{"block":"questions"}"#))
        XCTAssertNil(st(#"{"block":"questions","cached":true,"age":3}"#))
        XCTAssertEqual(st(#"{"block":"questions","cached":true,"age":300,"stale":true}"#), .some(now.addingTimeInterval(-300)))
        XCTAssertEqual(st(#"{"block":"questions","stale":true}"#), .some(nil))
    }

    @MainActor
    func testLoadStaleQuestionsLine() async {
        func run(_ header: String, _ shown: inout XrayLists.Shown) async {
            let f = Fake()
            f.replies["--questions"] = (Data((header + "\n" + #"{"question":{"id":"q1","title":"Q one"}}"#).utf8), 0)
            var s = shown
            await XrayLists.load(name: "stale", ops: [.ctl, .xray], over: f, tabs: [.questions],
                                 staleAnswer: { s.markStale($0, landed: $1) }) { s.got($0, $1, whole: true) }
            shown = s
        }
        var shown = XrayLists.Shown()
        await run(#"{"block":"questions","cached":true,"age":180,"stale":true}"#, &shown)
        XCTAssertEqual(shown.lists[.questions]?.map(\.title), ["Q one"])
        let landed = (shown.stale(.questions) ?? nil)?.flatMap { $0 }
        XCTAssertNotNil(landed)
        XCTAssertEqual(landed?.timeIntervalSinceNow ?? 0, -180, accuracy: 5)
        await run(#"{"block":"questions","cached":true,"age":3}"#, &shown)
        XCTAssertNil(shown.stale(.questions), "a fresh cache hit (or any fresh answer) clears the line")
        var fresh = XrayLists.Shown()
        await run(#"{"block":"questions","cached":true,"age":3}"#, &fresh)
        XCTAssertNil(fresh.stale(.questions))
        var unknown = XrayLists.Shown()
        await run(#"{"block":"questions","stale":true}"#, &unknown)
        XCTAssertNotNil(unknown.stale(.questions))
        XCTAssertNil(unknown.stale(.questions)!)
    }

    // MARK: #2381 (dch #856): a "refreshing" Questions answer shows at once, then is read again

    private static func qa(_ extra: String, _ rows: [String] = ["Q one"]) -> (Data, Int) {
        let h = #"{"schema":1,"block":"questions""# + (extra.isEmpty ? "" : "," + extra) + "}"
        let lines = [h] + rows.map { #"{"question":{"id":"\#($0)","title":"\#($0)"}}"# } + [#"{"done":true}"#]
        return (Data(lines.joined(separator: "\n").utf8), 0)
    }
    private static let refreshing = qa(#""cached":true,"age":300,"refreshing":true"#)

    /// Header parse: true / false / absent / malformed, beside stale alone.
    func testRefreshingParse() {
        func r(_ h: String) -> Bool { XrayCorpus.refreshing(Self.qa(h).0) }
        XCTAssertTrue(r(#""refreshing":true"#))
        XCTAssertFalse(r(#""refreshing":false"#))
        XCTAssertFalse(r(#""cached":true,"age":7"#), "absent: an exact cached answer is current")
        XCTAssertFalse(r(#""refreshing":"true""#), "a string reads false")
        XCTAssertFalse(r(#""refreshing":1"#), "a number reads false")
        XCTAssertFalse(r(#""stale":true"#), "stale alone is not refreshing")
        XCTAssertFalse(XrayCorpus.refreshing(Data("garbage".utf8)))
        let now = Date(timeIntervalSince1970: 1_000_000)
        func st(_ h: String) -> Date?? { XrayCorpus.stale(Self.qa(h).0, now: now) }
        XCTAssertEqual(st(#""cached":true,"age":300,"refreshing":true"#), .some(now.addingTimeInterval(-300)), "refreshing: its age line")
        XCTAssertEqual(st(#""refreshing":true"#), .some(nil), "no age: Updated earlier")
        XCTAssertEqual(st(#""age":"7","refreshing":true"#), .some(nil), "a bad age keeps the line")
        XCTAssertNil(st(#""cached":true,"age":300,"refreshing":false"#))
        XCTAssertNil(st(#""cached":true,"age":300,"refreshing":"yes""#), "malformed: current")
        XCTAssertNil(st(#""cached":true,"age":300"#), "exact cached: no age line")
        XCTAssertEqual(st(#""age":300,"stale":true"#), .some(now.addingTimeInterval(-300)), "stale alone as before")
    }

    /// One load of Questions; returns the delays asked of the sleep seam, the reads made and the shown state.
    @MainActor
    private func refreshLoad(_ replies: [(Data, Int)], cancelAfter: Int? = nil, rereads: Bool? = nil) async -> (delays: [TimeInterval], reads: Int, shown: XrayLists.Shown, failed: [XrayTab]) {
        let was = XrayLists.refreshSleep
        defer { XrayLists.refreshSleep = was }
        var delays: [TimeInterval] = []
        var task: Task<Void, Never>?
        XrayLists.refreshSleep = { d in
            await MainActor.run {
                delays.append(d)
                if delays.count == cancelAfter { task?.cancel() }
            }
            try Task.checkCancellation()
        }
        let f = Fake()
        f.sequence["--questions"] = replies
        var s = XrayLists.Shown()
        var failed: [XrayTab] = []
        task = Task { @MainActor in
            if let rereads {
                await XrayLists.load(name: "r", ops: [.ctl, .xray], over: f, tabs: [.questions], failed: { failed.append($0) },
                                     staleAnswer: { s.markStale($0, landed: $1) }, rereads: rereads) { s.got($0, $1, whole: true) }
            } else {   // #2383: the drawer's callers (ContextBar) pass no rereads: the default keeps the chain
                await XrayLists.load(name: "r", ops: [.ctl, .xray], over: f, tabs: [.questions], failed: { failed.append($0) },
                                     staleAnswer: { s.markStale($0, landed: $1) }) { s.got($0, $1, whole: true) }
            }
        }
        await task?.value
        return (delays, f.asked.filter { $0.contains("--questions") }.count, s, failed)
    }

    func testRefreshingShownAtOnceThenReadAgain() async {
        let fresh = Self.qa(#""cached":true,"age":0"#, ["Q one", "Q two"])
        let r = await refreshLoad([Self.refreshing, Self.qa(#""cached":true,"age":90,"refreshing":true"#, ["Q one"]), fresh])
        XCTAssertEqual(r.delays, [0.5, 1], "0.5 s then 1 s, stopping at the first answer without refreshing")
        XCTAssertEqual(r.reads, 3)
        XCTAssertEqual(r.shown.lists[.questions]?.map(\.title), ["Q one", "Q two"], "the fresh answer's rows")
        XCTAssertNil(r.shown.stale(.questions), "the fresh answer drops the age line")
        let one = await refreshLoad([Self.refreshing, Self.qa("", ["Q one"])])
        XCTAssertEqual(one.delays, [0.5])
        XCTAssertNil(one.shown.stale(.questions), "an old header answer: current")
        let cur = await refreshLoad([Self.qa(#""cached":true,"age":300"#)])
        XCTAssertEqual(cur.delays, [], "an exact cached answer is current: no re-read")
        XCTAssertEqual(cur.reads, 1)
        XCTAssertNil(cur.shown.stale(.questions), "no age line")
        let stale = await refreshLoad([Self.qa(#""cached":true,"age":300,"stale":true"#)])
        XCTAssertEqual(stale.delays, [], "stale alone: no re-read")
        XCTAssertNotNil(stale.shown.stale(.questions), "its age line as before")
    }

    /// #2383: the bar's counts loop (rereads: false) takes the first answer: one read, no sleep, rows and age line as read.
    func testCountsLoadMakesOneReadOnRefreshingAnswer() async {
        let r = await refreshLoad([Self.refreshing], rereads: false)   // refreshing for ever
        XCTAssertEqual(r.reads, 1, "exactly one --questions read")
        XCTAssertEqual(r.delays, [], "no re-read wait")
        XCTAssertEqual(r.shown.lists[.questions]?.map(\.title), ["Q one"], "the first answer's rows")
        XCTAssertNotNil(r.shown.stale(.questions), "its age line as read")
        let tab = await refreshLoad([Self.refreshing])
        XCTAssertEqual(tab.reads, 4, "the default (tab, drawer) keeps the chain")
    }

    func testRefreshingAtOnceShowsAgeLineAndCapOfThree() async {
        let r = await refreshLoad([Self.refreshing])   // refreshing for ever
        XCTAssertEqual(r.delays, [0.5, 1, 3], "the schedule")
        XCTAssertEqual(r.reads, 4, "the first read and at most 3 re-reads")
        XCTAssertEqual(r.shown.lists[.questions]?.map(\.title), ["Q one"], "shown")
        let landed = (r.shown.stale(.questions) ?? nil)?.flatMap { $0 }
        XCTAssertEqual(landed?.timeIntervalSinceNow ?? 0, -300, accuracy: 5, "refreshing: the age line")
        XCTAssertEqual(XrayLists.refreshDelays, [0.5, 1, 3])
    }

    func testRefreshingFailureAndCancelEndTheChain() async {
        let failed = await refreshLoad([Self.refreshing, (Data(), 1)])
        XCTAssertEqual(failed.delays, [0.5], "a failed re-read ends the chain")
        XCTAssertEqual(failed.shown.lists[.questions]?.map(\.title), ["Q one"], "and keeps the rows shown")
        let cut = await refreshLoad([Self.refreshing], cancelAfter: 1)
        XCTAssertEqual(cut.delays, [0.5], "a cancel (hide, leaving the list) leaves no re-read")
        XCTAssertEqual(cut.reads, 1)
        XCTAssertEqual(cut.shown.lists[.questions]?.map(\.title), ["Q one"], "the shown rows stay")
        XCTAssertEqual(cut.failed, [], "a cancel after the rows were shown does not mark Questions failed")
        XCTAssertEqual(failed.failed, [], "nor does a failed re-read")
        let partial = await refreshLoad([Self.qa(#""partial":true,"cached":true,"age":1,"refreshing":true"#)])
        XCTAssertEqual(partial.delays, [], "a partial answer is not read again")
    }

    /// Waits up to 3 s on the main actor for `ok`.
    @MainActor
    private func until(_ ok: () -> Bool) async throws {
        let end = Date().addingTimeInterval(3)
        while !ok(), Date() < end { try await Task.sleep(nanoseconds: 10_000_000) }
    }

    @MainActor
    func testOneShotFirstThenTheFollowOwnsTheTab() async throws {
        let f = Fake()
        f.holdFollow = true
        f.held = ["--memory"]
        f.replies["--tasks"] = (Data((#"{"schema":1,"block":"tasks"}"# + "\n" + #"{"task":{"title":"Polled"}}"#).utf8), 0)
        f.replies["--memory"] = (Data((#"{"schema":1,"block":"memory"}"# + "\n" + #"{"memory":{"title":"Polled notes"}}"#).utf8), 0)
        var got: [XrayTab: [XrayItem]] = [:]
        var tasks: [[String]] = []
        let live = Task { await XrayLists.live(name: "first", ops: [.ctl, .xray], over: f) { tab, items in
            got[tab] = items
            if tab == .tasks { tasks.append(items.map(\.title)) }
        } }
        try await until { got[.tasks] != nil && f.stream != nil }
        XCTAssertEqual(tasks, [["Polled"]], "the one-shot shows Tasks before the follow's block")
        f.stream?.yield(chunk([#"{"schema":1,"block":"tasks","source":"claude"}"#, #"{"task":{"id":"1","title":"Live"}}"#, #"{"done":true}"#,
                               #"{"schema":1,"block":"memory","source":"claude"}"#, #"{"memory":{"id":"m","title":"Live notes"}}"#, #"{"done":true}"#]))
        try await until { got[.memory] != nil }
        XCTAssertEqual(tasks, [["Polled"], ["Live"]], "the follow's block replaces it")
        f.held = []
        try await until { f.asked.count == 7 }   // #2158: the two light reads, then the corpus
        try await Task.sleep(nanoseconds: 100_000_000)
        f.stream?.finish()
        await live.value
        XCTAssertEqual(got[.memory]?.map(\.title), ["Live notes"], "a later one-shot result doesn't overwrite the follow's")
        XCTAssertEqual(got[.tasks]?.map(\.title), ["Live"])
    }

    @MainActor
    func testReopenShowsTheCachedListsAtOnce() async throws {
        let f = Fake()
        f.follow = [chunk([#"{"schema":1,"block":"tasks","source":"claude"}"#, #"{"task":{"id":"1","title":"Live"}}"#, #"{"done":true}"#])]
        f.replies["--questions"] = (Data((#"{"schema":1,"block":"questions"}"# + "\n" + #"{"question":{"id":"OQ-1","title":"Ship?"}}"#).utf8), 0)
        await XrayLists.live(name: "cached", ops: [.ctl, .xray], over: f) { _, _ in }
        f.holdFollow = true
        f.held = ["--json", "--tasks", "--questions", "--memory", "--schedules"]
        var got: [XrayTab: [XrayItem]] = [:]
        let live = Task { await XrayLists.live(name: "cached", ops: [.ctl, .xray], over: f) { got[$0] = $1 } }
        try await until { got[.tasks] != nil }
        XCTAssertEqual(got[.tasks]?.map(\.title), ["Live"], "replayed before any read returned")
        XCTAssertEqual(got[.questions]?.map(\.title), ["Ship?"])
        live.cancel()
        await live.value
        XCTAssertEqual(got[.tasks]?.map(\.title), ["Live"], "a closed drawer's cancelled reads don't clear it")
    }

    func testCtlStreamYieldsUntilTheExit() async throws {
        let (t, _) = try await host([(0x31, Data("a\n".utf8)), (0x32, Data("w".utf8)), (0x31, Data("b\n".utf8)), (0x33, Data(#"{"exit":0}"#.utf8))])
        var out = Data()
        for try await c in t.ctlStream(argv: ["--xray", "api", "--json", "--follow"]) { out.append(c) }
        XCTAssertEqual(String(decoding: out, as: UTF8.self), "a\nb\n")
    }

    func testClosingTheDrawerCancelsTheFollow() async throws {
        let block = chunk([#"{"schema":1,"block":"tasks","source":"claude"}"#, #"{"task":{"id":"1","title":"Live"}}"#, #"{"done":true}"#])
        let (t, got) = try await host([(0x31, block)])   // never exits
        let seen = Box(false)
        let live = Task { await XrayLists.live(name: "api", ops: [.ctl, .xray], over: t) { tab, _ in if tab == .tasks { seen.v = true } } }
        let end = Date().addingTimeInterval(3)
        while !seen.v, Date() < end { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(seen.v, "the follow's block landed")
        XCTAssertFalse(got.v.contains { $0.0 == 0x34 })
        live.cancel()
        let end2 = Date().addingTimeInterval(3)
        while !got.v.contains(where: { $0.0 == 0x34 }), Date() < end2 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(got.v.contains { $0.0 == 0x34 }, "a 0x34 went out")
        await live.value
    }

    // MARK: - Answering (#2097)

    @MainActor
    func testAnswerOnlyAfterConfirm() async {
        var a = XrayAnswer(qid: "OQ-7")
        XCTAssertNil(a.argv(name: "api", live: []), "nothing to send while editing")
        a.text = " \n "
        a.review()
        XCTAssertEqual(a.phase, .editing, "blanks are not an answer")
        a.text = "Yes, ship it."
        XCTAssertNil(a.argv(name: "api", live: []))
        a.review()
        XCTAssertEqual(a.phase, .confirming)
        let argv = a.argv(name: "api", live: [])
        XCTAssertEqual(argv, ["--xray", "api", "--answer", "OQ-7", "Yes, ship it.", "--json", "--notify", "api"])

        let f = Fake()
        f.replies["--answer"] = (Data(#"{"answered":true,"id":"OQ-7","told":{"session":"api","via":"say","ok":true}}"#.utf8), 0)
        let r = await XrayLists.answer(argv!, over: f)
        XCTAssertEqual(f.asked, [argv!])
        XCTAssertEqual(r.ok, true)
        XCTAssertEqual(r.text, "Told api")
        f.replies["--answer"] = (Data(#"{"answered":false,"id":"OQ-7","why":"not_open","detail":"answered elsewhere"}"#.utf8), 5)
        let no = await XrayLists.answer(argv!, over: f)
        XCTAssertEqual(no.ok, false)
        XCTAssertEqual(no.text, "Already answered elsewhere: not sent")
    }

    // #2298: the failure lines are the Mac's tookAnswer table, word for word.
    @MainActor
    func testAnswerFailureWording() async {
        func said(_ json: String, _ exit: Int, drawer: String = "api") async -> (ok: Bool, text: String, reread: Bool) {
            let f = Fake()
            f.replies["--answer"] = (Data(json.utf8), exit)
            return await XrayLists.answer(["--xray", drawer, "--answer", "OQ-7", "Yes", "--json", "--notify", "api"], over: f)
        }
        var r = await said(#"{"answered":false,"why":"no_question"}"#, 5)
        XCTAssertEqual(r.text, "No such question any more")
        XCTAssertFalse(r.ok)
        XCTAssertTrue(r.reread, "exit 5: the list changed under it, read it again (the Mac)")
        r = await said(#"{"answered":false,"why":"not_open"}"#, 5)
        XCTAssertEqual(r.text, "Already answered elsewhere: not sent")
        XCTAssertTrue(r.reread)
        r = await said(#"{"answered":false,"why":"command_failed","detail":"exit 9"}"#, 3)
        XCTAssertEqual(r.text, "Not answered: exit 9")
        XCTAssertFalse(r.reread, "a failed command changed nothing")
        r = await said(#"{"answered":false}"#, 3)
        XCTAssertEqual(r.text, "Not answered: the answer command failed")
        r = await said("", 2)
        XCTAssertEqual(r.text, "Not answered: dch refused the request")
        r = await said("", 1)
        XCTAssertEqual(r.text, "Not answered: dch found no such session")
        r = await said(#"{"why":"no_command"}"#, 1)
        XCTAssertEqual(r.text, "Answering is off: no answer_command on this Mac")
        r = await said(#"{"why":"no_command"}"#, 1, drawer: "mini:api")
        XCTAssertEqual(r.text, "Answering is off: no answer_command on mini")
        r = await said("", 1, drawer: "mini:api")
        XCTAssertEqual(r.text, "The host's dch cannot answer (too old or --allow-answer off)")
        r = await said("", 4)
        XCTAssertEqual(r.text, "Host unreachable: not answered")
        r = await said("", 9)
        XCTAssertEqual(r.text, "Not answered: dch did not answer")
        let f = Fake()   // no reply: ctl throws (the Mac's ctl gate refused)
        r = await XrayLists.answer(["--xray", "api", "--answer", "OQ-7", "Yes", "--json", "--notify", "api"], over: f)
        XCTAssertFalse(r.ok)
        XCTAssertTrue(r.text.hasPrefix("Not answered: "), r.text)
    }

    // #2298: the drawer's line (the Mac's answerLine): a success's goes after 6 s, a failure's stays until the next action.
    func testAnswerLineLifetime() {
        let t0 = Date(timeIntervalSince1970: 1000)
        var l = XrayAnswerLine()
        XCTAssertNil(l.text)
        l.sending()
        XCTAssertEqual(l.text, "Sending\u{2026}")
        XCTAssertNil(l.until)
        l.expire(now: t0.addingTimeInterval(100))
        XCTAssertEqual(l.text, "Sending\u{2026}", "sending never expires")
        l.took(ok: true, text: "Told api", now: t0)
        XCTAssertEqual(l.until, t0.addingTimeInterval(6))
        XCTAssertFalse(l.failed)
        l.expire(now: t0.addingTimeInterval(5.9))
        XCTAssertEqual(l.text, "Told api")
        l.expire(now: t0.addingTimeInterval(6))
        XCTAssertNil(l.text, "a success's line goes after 6 s")
        l.took(ok: false, text: "No such question any more", now: t0)
        XCTAssertNil(l.until)
        XCTAssertTrue(l.failed)
        l.expire(now: t0.addingTimeInterval(3600))
        XCTAssertEqual(l.text, "No such question any more", "a failure stays")
        l.clear()   // the next action: an Answer opened, a Cancel
        XCTAssertEqual(l, XrayAnswerLine())
        l.took(ok: false, text: "Not answered: dch did not answer", now: t0)
        l.sending()   // a new send replaces it
        XCTAssertEqual(l.text, "Sending\u{2026}")
        XCTAssertFalse(l.failed)
        l.took(ok: true, text: "Told api", now: t0)
        l.took(ok: true, text: "Told civ2", now: t0.addingTimeInterval(4))
        l.expire(now: t0.addingTimeInterval(6))
        XCTAssertEqual(l.text, "Told civ2", "an older success's expiry never clears a newer line")
    }

    // #2298: --notify's target is the Mac's notifyTarget.
    func testAnswerNotifyTarget() {
        func target(_ asker: String?, _ drawer: String, _ live: Set<String>) -> String? {
            var a = XrayAnswer(qid: "OQ-1", text: "Yes", asker: asker)
            a.review()
            guard let v = a.argv(name: drawer, live: live), v.count == 8, v[6] == "--notify" else { return nil }
            return v[7]
        }
        XCTAssertEqual(target("civ2", "api", ["api", "civ2"]), "civ2", "a live asker is told")
        XCTAssertEqual(target("civ2", "api", ["api"]), "api", "an asker not live: the drawer's session")
        XCTAssertEqual(target("", "api", ["", "api"]), "api", "no asker")
        XCTAssertEqual(target(nil, "api", ["api"]), "api")
        XCTAssertEqual(target("-x", "api", ["-x", "api"]), "api", "never a flag")
        XCTAssertEqual(target("civ2", "mini:api", ["mini:api"]), "api", "a host:name drawer gives a plain name")
        XCTAssertEqual(target("civ2", "mini:api", ["mini:api", "mini:civ2"]), "civ2", "the asker on the drawer's host")
        XCTAssertEqual(target("civ2", "mini:api", ["mini:api", "civ2", "other:civ2"]), "api", "not next to the drawer")
        XCTAssertEqual(target("civ2", "api", ["api", "mini:civ2"]), "api", "a remote row is not a local session")
        XCTAssertEqual(XrayItem(title: "Q", detail: "", asker: "civ2").asker, "civ2")
        XCTAssertEqual(XrayLists.decode(.questions, lines([#"{"question":{"id":"OQ-9","title":"T","status":"pending","asker":"civ2"}}"#]))[0].asker, "civ2")
    }

    // #2298: dch's told, worded as the Mac's toldLine.
    func testAnswerToldWording() {
        XCTAssertEqual(XrayLists.told(["session": "civ2", "ok": true], notify: "civ2"), "Told civ2")
        XCTAssertEqual(XrayLists.told(["ok": true], notify: "api"), "Told api")
        XCTAssertEqual(XrayLists.told(["session": "", "ok": true], notify: "api"), "Told api", "an empty session: the target")
        XCTAssertEqual(XrayLists.told(["session": "civ2", "ok": false, "why": "busy"], notify: "civ2"),
                       "Ruled; civ2 not told (busy): it reads the ledger on its next heartbeat")
        XCTAssertEqual(XrayLists.told(["session": "civ2", "ok": false], notify: "civ2"),
                       "Ruled; civ2 not told (no reason given): it reads the ledger on its next heartbeat")
        XCTAssertEqual(XrayLists.told(nil, notify: "api"), "Ruled; api not told (dch said nothing): it reads the ledger on its next heartbeat")
        XCTAssertEqual(XrayLists.told(["session": String(repeating: "s", count: 80), "ok": false, "why": String(repeating: "w", count: 80)], notify: "api"),
                       "Ruled; \(String(repeating: "s", count: 64)) not told (\(String(repeating: "w", count: 60))): it reads the ledger on its next heartbeat")
    }

    // MARK: #2178 question details

    func testQuestionDecodeOpenAndAnswered() throws {
        let open = #"{"question":{"id":"OQ-9","title":"Which way?","status":"pending","label":"OPEN","note":"first part","created":"2026-11-14T07:01:02Z","updated":"2026-11-15T07:01:02Z","options":["A","  B ","","C\u0007"],"recommended":"B","asker":"api"}}"#
        let done = #"{"question":{"id":"OQ-8","title":"Done one","status":"done","label":"ANSWERED","note":"Go with A","created":"2026-11-14T07:01:02Z","updated":"2026-11-15T07:01:02Z","options":["A"],"asker":"api"}}"#
        let got = XrayLists.decode(.questions, lines([open, done]))
        XCTAssertEqual(got[0].info, XrayInfo(fields: [F(label: "ID", value: "OQ-9"), F(label: "Status", value: "OPEN"), F(label: "Asked by", value: "api"),
                                                      F(label: "Asked", value: when("2026-11-14T07:01:02Z")), F(label: "Note", value: "first part")],
                                             options: ["A", "B", "C"], recommended: "B"))
        XCTAssertEqual(got[1].info, XrayInfo(fields: [F(label: "ID", value: "OQ-8"), F(label: "Status", value: "ANSWERED"), F(label: "Asked by", value: "api"),
                                                      F(label: "Asked", value: when("2026-11-14T07:01:02Z")), F(label: "Answered", value: when("2026-11-15T07:01:02Z")),
                                                      F(label: "Ruling", value: "Go with A")], options: ["A"]))
        let body = XrayLists.decode(.questions, lines([#"{"question":{"id":"OQ-1","title":"T","status":"pending","label":"OPEN","note":"n","description":"Whole body","cut":true}}"#]))
        XCTAssertEqual(body[0].info?.body, "Whole body\n…")
        XCTAssertFalse(body[0].info?.fields.contains { $0.label == "Note" } ?? true)
    }

    func testSuggestionOrder() {
        typealias S = XrayInfo.Suggestion
        XCTAssertEqual(XrayInfo.suggestions(options: ["A", "B", "C"], recommended: " B "),
                       [S(text: "B", recommended: true), S(text: "A", recommended: false), S(text: "C", recommended: false)])
        XCTAssertEqual(XrayInfo.suggestions(options: ["A", "B"], recommended: "Neither"),
                       [S(text: "Neither", recommended: true), S(text: "A", recommended: false), S(text: "B", recommended: false)])
        XCTAssertEqual(XrayInfo.suggestions(options: ["A", "B"], recommended: nil),
                       [S(text: "A", recommended: false), S(text: "B", recommended: false)])
    }

    func testSendableRefusesControlCharacters() {
        func ok(_ s: String) -> Bool { XrayAnswer(qid: "OQ-1", text: s).sendable }
        XCTAssertTrue(ok("a\nb\tc"))
        XCTAssertFalse(ok("a\rb"))
        XCTAssertFalse(ok("a\u{0085}b"))
        XCTAssertFalse(ok("a\u{7f}"))
        XCTAssertFalse(ok("a\u{1b}"))
    }

    // MARK: #2126 field rows never truncate

    @MainActor private func rowHeight(_ label: String, _ value: String) -> CGFloat {
        let host = UIHostingController(rootView: XrayFieldRow(field: .init(label: label, value: value)))
        return host.sizeThatFits(in: CGSize(width: 370, height: CGFloat.greatestFiniteMagnitude)).height
    }

    @MainActor func testLongNoteWrapsInFull() {
        XCTAssertGreaterThan(rowHeight("Note", String(repeating: "word ", count: 60)), 100)
    }

    @MainActor func testShortStatusIsOneLine() {
        XCTAssertLessThan(rowHeight("Status", "Done"), 35, "side by side, one line")
    }

    @MainActor func testDateStaysOneLine() {
        XCTAssertLessThan(rowHeight("Created", "25 Nov 2026 at 12:28"), 35, "side by side, one line")
    }

    /// #2181/#2184: not final is a spinner (Reading… or Updating… over rows); final is the rows, unavailable or empty.
    func testListNoteStates() {
        for (tab, name) in [(XrayTab.tasks, "Tasks"), (.memory, "Memory"), (.prompts, "Prompts"), (.refs, "Refs"),
                            (.questions, "Questions"), (.schedules, "Schedules"), (.agents, "Agents"), (.shells, "Shells")] {
            for u in [false, true] {
                XCTAssertEqual(XrayDrawer.listNote(tab: tab, rows: false, final: false, unavailable: u), .loading, name)
                XCTAssertEqual(XrayDrawer.listNote(tab: tab, rows: true, final: false, unavailable: u), .updating, "\(name): a cached or early list isn't complete")
                XCTAssertEqual(XrayDrawer.listNote(tab: tab, rows: true, final: true, unavailable: u), XrayDrawer.ListNote.none, name)
            }
            XCTAssertEqual(XrayDrawer.listNote(tab: tab, rows: false, final: true, unavailable: false), .text(XrayDrawer.emptyText(tab: tab, unavailable: false)!), name)
        }
        XCTAssertEqual(XrayDrawer.listNote(tab: .tasks, rows: false, final: true, unavailable: false), .text("No tasks"))
        XCTAssertEqual(XrayDrawer.listNote(tab: .schedules, rows: false, final: true, unavailable: true), .text("Schedules unavailable"))
        XCTAssertEqual(XrayDrawer.listNote(tab: .questions, rows: false, final: true, unavailable: true), .text("Questions unavailable"))
        XCTAssertEqual(XrayDrawer.listNote(tab: .agents, rows: false, final: true, unavailable: false), .text("No agents"))
        XCTAssertEqual(XrayDrawer.listNote(tab: .agents, rows: false, final: true, unavailable: true), .text("Agents unavailable"))
        XCTAssertEqual(XrayDrawer.listNote(tab: .shells, rows: false, final: true, unavailable: true), .text("Running shells unavailable"))
        XCTAssertEqual(XrayDrawer.listNote(tab: .prs, rows: false, final: true, unavailable: false), .text("No open pull requests"), "PRs: final with the row's meta")
        XCTAssertEqual(XrayDrawer.listNote(tab: .prs, rows: true, final: true, unavailable: false), XrayDrawer.ListNote.none)
    }

    /// #2187: the matrix: partial never reads "No …"; not final is a spinner, final-partial is cut.
    func testListNotePartialMatrix() {
        for tab in [XrayTab.tasks, .memory, .prompts, .refs, .questions, .schedules] {
            let n = tab.title
            XCTAssertEqual(XrayDrawer.listNote(tab: tab, rows: false, final: false, unavailable: false, partial: true), .loading, n)
            XCTAssertEqual(XrayDrawer.listNote(tab: tab, rows: true, final: false, unavailable: false, partial: true), .updating, n)
            XCTAssertEqual(XrayDrawer.listNote(tab: tab, rows: true, final: true, unavailable: false, partial: true), .cut, n)
            XCTAssertEqual(XrayDrawer.listNote(tab: tab, rows: true, final: true, unavailable: false, partial: false), XrayDrawer.ListNote.none, n)
            XCTAssertEqual(XrayDrawer.listNote(tab: tab, rows: false, final: true, unavailable: false, partial: true), .text(n + " incomplete"), n)
            XCTAssertEqual(XrayDrawer.listNote(tab: tab, rows: false, final: true, unavailable: true, partial: true), .text(n + " unavailable"), n)
        }
        XCTAssertEqual(XrayDrawer.listNote(tab: .tasks, rows: false, final: true, unavailable: false, partial: false), .text("No tasks"))
    }

    /// #2187: partial:true block delivers rows, doesn't settle; reset + partial:false settles; partial again un-settles;
    /// no key (old dch) settles; once the follow is over a partial tab is final but cut.
    @MainActor
    func testPartialBlocksSettleOnlyWhenWhole() async throws {
        let f = Fake()
        f.holdFollow = true
        var got: [XrayTab: [XrayItem]] = [:]
        var settled = Set<XrayTab>(), cut = Set<XrayTab>()
        let live = Task { await XrayLists.live(name: "part", ops: [.ctl, .xray], over: f, settled: { t, fin, p in
            if fin { settled.insert(t) } else { settled.remove(t) }
            if p { cut.insert(t) } else { cut.remove(t) }
        }) { got[$0] = $1 } }
        try await until { f.stream != nil }
        f.stream?.yield(chunk([#"{"schema":1,"block":"tasks","source":"claude","partial":true}"#, #"{"task":{"id":"1","title":"Early"}}"#, #"{"done":true}"#]))
        try await until { got[.tasks]?.map(\.title) == ["Early"] }
        XCTAssertFalse(settled.contains(.tasks), "partial:true: rows shown, not final")
        XCTAssertTrue(cut.contains(.tasks))
        f.stream?.yield(chunk([#"{"schema":1,"reset":{"why":"full"}}"#, #"{"schema":1,"block":"tasks","source":"claude","partial":false}"#,
                               #"{"task":{"id":"1","title":"Early"}}"#, #"{"task":{"id":"2","title":"Late"}}"#, #"{"done":true}"#]))
        try await until { settled.contains(.tasks) }
        XCTAssertEqual(got[.tasks]?.map(\.title), ["Early", "Late"])
        XCTAssertFalse(cut.contains(.tasks))
        f.stream?.yield(chunk([#"{"schema":1,"block":"tasks","source":"claude","partial":true}"#, #"{"task":{"id":"1","title":"Early"}}"#, #"{"done":true}"#]))
        try await until { !settled.contains(.tasks) }
        XCTAssertTrue(cut.contains(.tasks), "a partial block after a whole one un-settles")
        f.stream?.yield(chunk([#"{"schema":1,"block":"memory","source":"claude"}"#, #"{"memory":{"id":"m","title":"Mem"}}"#, #"{"done":true}"#]))
        try await until { settled.contains(.memory) }
        XCTAssertFalse(cut.contains(.memory), "no partial key (older dch): whole")
        f.stream?.finish()
        await live.value
        XCTAssertTrue(settled.contains(.tasks) && cut.contains(.tasks), "follow over: final but cut")
    }

    /// #2187: a partial one-shot Questions answer is final (nothing more comes), cut; a partial followed tab waits for the follow.
    @MainActor
    func testPartialOneShotIsFinalButCut() async throws {
        let f = Fake()
        f.holdFollow = true
        f.replies["--questions"] = (Data("{\"schema\":1,\"block\":\"questions\",\"partial\":true}\n{\"question\":{\"id\":\"OQ-1\",\"title\":\"Ship?\"}}\n".utf8), 0)
        f.replies["--tasks"] = (Data("{\"schema\":1,\"block\":\"tasks\",\"partial\":true}\n{\"task\":{\"title\":\"Polled\"}}\n".utf8), 0)
        var settled = Set<XrayTab>(), cut = Set<XrayTab>()
        let live = Task { await XrayLists.live(name: "once", ops: [.ctl, .xray], over: f, settled: { t, fin, p in
            if fin { settled.insert(t) }
            if p { cut.insert(t) }
        }) { _, _ in } }
        try await until { settled.contains(.questions) && f.stream != nil }
        XCTAssertTrue(cut.contains(.questions))
        XCTAssertFalse(settled.contains(.tasks), "a partial one-shot never settles a followed tab")
        f.stream?.finish()
        await live.value
        XCTAssertTrue(settled.contains(.tasks) && cut.contains(.tasks), "follow ended: final but cut")
    }

    /// #2259 R1-R3: a shown whole list (cache or live) stays, not final ("Updating…"), while partial rows
    /// arrive; a newer whole list replaces it in one step; a read that ends partial or fails keeps it.
    func testShownKeepsTheWholeListUntilANewerWholeOne() {
        func i(_ t: String) -> XrayItem { XrayItem(title: t, detail: "") }
        var s = XrayLists.Shown()
        XCTAssertNil(s.lists[.tasks], "R1: nothing whole yet: Reading…")
        s.got(.tasks, [i("Cached")], whole: true)   // the cache replay
        XCTAssertEqual(s.lists[.tasks], [i("Cached")])
        XCTAssertFalse(s.settled.contains(.tasks), "cache: Updating…")
        s.got(.tasks, [], whole: false); s.settle(.tasks, final: false, partial: true)   // a started (partial) block
        XCTAssertEqual(s.lists[.tasks], [i("Cached")], "R2: partial rows never replace the shown list")
        XCTAssertFalse(s.settled.contains(.tasks))
        s.got(.tasks, [i("A"), i("B")], whole: true); s.settle(.tasks, final: true, partial: false)
        XCTAssertEqual(s.lists[.tasks], [i("A"), i("B")], "R2: the whole answer swaps in one step")
        XCTAssertTrue(s.settled.contains(.tasks)); XCTAssertFalse(s.cut.contains(.tasks))
        s.got(.tasks, [i("A")], whole: false); s.settle(.tasks, final: false, partial: true)
        XCTAssertEqual(s.lists[.tasks], [i("A"), i("B")], "R2: a later partial block keeps the live whole list")
        XCTAssertFalse(s.settled.contains(.tasks), "under Updating…")
        s.settle(.tasks, final: true, partial: true)   // the follow ended still partial
        XCTAssertEqual(s.lists[.tasks], [i("A"), i("B")], "R3: ended: the list stays")
        XCTAssertTrue(s.settled.contains(.tasks), "R3: Updating… drops")
        XCTAssertFalse(s.cut.contains(.tasks), "the shown list is whole")
        s.got(.questions, [i("Q1"), i("Q2")], whole: true); s.settle(.questions, final: true, partial: false)
        s.got(.questions, [i("Q1")], whole: false); s.settle(.questions, final: false, partial: true)
        XCTAssertEqual(XrayTab.count(.questions, items: s.lists[.questions]), 2, "R4: counts follow the shown list, not the held rows")

        s.got(.memory, [i("Mem")], whole: true); s.settle(.memory, final: true, partial: false)   // a failed read (R3)
        XCTAssertEqual(s.lists[.memory], [i("Mem")])
    }

    /// #2530 (Mac #2525, operator 2026-12-10, replaces #2259's "only at the end"): with no whole list, partial rows show
    /// at once, cut, while the read runs ("Updating…", no count); at its end they stay cut ("Not all shown"), and a later
    /// whole list replaces them.
    func testShownPartialRowsLandAtOnceWithoutAWholeList() {
        func i(_ t: String) -> XrayItem { XrayItem(title: t, detail: "") }
        var s = XrayLists.Shown()
        s.got(.questions, [i("Early")], whole: false); s.settle(.questions, final: false, partial: true)
        XCTAssertEqual(s.lists[.questions]?.map(\.title), ["Early"], "#2530: the partial rows show at once")
        XCTAssertTrue(s.cut.contains(.questions), "#2530: cut")
        XCTAssertFalse(s.settled.contains(.questions))
        XCTAssertEqual(XrayDrawer.listNote(tab: .questions, rows: true, final: s.settled.contains(.questions), unavailable: false,
                                           partial: s.cut.contains(.questions)), .updating, "#2530: under Updating…")
        s.got(.questions, [i("Early"), i("More")], whole: false)
        XCTAssertEqual(s.lists[.questions]?.map(\.title), ["Early", "More"], "#2530: a newer partial answer replaces cut rows")
        s.settle(.questions, final: true, partial: true)
        XCTAssertEqual(s.lists[.questions]?.map(\.title), ["Early", "More"])
        XCTAssertTrue(s.settled.contains(.questions) && s.cut.contains(.questions))
        s.got(.questions, [i("Early"), i("Late"), i("Last")], whole: true); s.settle(.questions, final: true, partial: false)
        XCTAssertEqual(s.lists[.questions]?.count, 3); XCTAssertFalse(s.cut.contains(.questions))
        s.settle(.prompts, final: true, partial: true)
        XCTAssertNil(s.lists[.prompts]); XCTAssertTrue(s.cut.contains(.prompts), "no rows at all: \"<Tab> incomplete\"")
        s.got(.refs, [], whole: false); s.settle(.refs, final: true, partial: true)
        XCTAssertEqual(s.lists[.refs], [], "an empty partial with nothing shown: \"<Tab> incomplete\" at its end")
        XCTAssertTrue(s.cut.contains(.refs))
    }

    /// #2530 (Mac #2525 `empty`): a partial answer with no rows never replaces rows on screen (no empty frame): cut rows
    /// stay through it, while the read runs and once it ends; a whole empty answer still does.
    func testShownEmptyPartialNeverBlanksCutRows() {
        func i(_ t: String) -> XrayItem { XrayItem(title: t, detail: "") }
        for tab in [XrayTab.tasks, .memory, .schedules, .prompts, .refs, .questions] {
            var s = XrayLists.Shown()
            s.got(tab, [i("Cut")], whole: false); s.settle(tab, final: false, partial: true)
            s.got(tab, [], whole: false); s.settle(tab, final: false, partial: true)
            XCTAssertEqual(s.lists[tab]?.map(\.title), ["Cut"], "\(tab): an empty partial block keeps the cut rows")
            s.settle(tab, final: true, partial: true)
            XCTAssertEqual(s.lists[tab]?.map(\.title), ["Cut"], "\(tab): its end keeps them too")
            XCTAssertTrue(s.cut.contains(tab), "\(tab): Not all shown")
            s.got(tab, [], whole: true)
            XCTAssertEqual(s.lists[tab], [], "\(tab): a whole empty answer replaces them")
        }
    }

    /// #2530: through `live`: a followed tab with no cached list shows a partial block's rows at once, cut and not settled
    /// (Updating…), while the follow runs; a later whole block swaps in and settles.
    @MainActor
    func testLivePartialBlockLandsAtOnceWithoutACache() async throws {
        let f = Fake()
        f.holdFollow = true
        f.held = ["--json", "--tasks", "--questions", "--memory", "--schedules"]
        let s = Box(XrayLists.Shown()), w = wire(s)
        let live = Task { await XrayLists.live(name: "uncached-2530", ops: [.ctl, .xray], over: f, settled: w.settled, partialRows: w.partialRows, each: w.each) }
        try await until { f.stream != nil }
        f.stream?.yield(chunk([#"{"schema":1,"block":"tasks","source":"claude","partial":true}"#, #"{"task":{"id":"1","title":"Early"}}"#, #"{"done":true}"#]))
        try await until { s.v.lists[.tasks] != nil }
        XCTAssertEqual(s.v.lists[.tasks]?.map(\.title), ["Early"], "the partial rows show while the follow runs")
        XCTAssertTrue(s.v.cut.contains(.tasks)); XCTAssertFalse(s.v.settled.contains(.tasks))
        f.stream?.yield(chunk([#"{"schema":1,"block":"tasks","source":"claude"}"#, #"{"task":{"id":"1","title":"Early"}}"#, #"{"task":{"id":"2","title":"Late"}}"#, #"{"done":true}"#]))
        try await until { s.v.lists[.tasks]?.count == 2 }
        XCTAssertFalse(s.v.cut.contains(.tasks)); XCTAssertTrue(s.v.settled.contains(.tasks))
        live.cancel()
        await live.value
    }

    /// #2259: through `live`: a partial block over the cached list goes to `partialRows` and is never cached.
    @MainActor
    func testLiveKeepsPartialBlocksApartAndUncached() async throws {
        let f = Fake()
        f.follow = [chunk([#"{"schema":1,"block":"tasks","source":"claude"}"#, #"{"task":{"id":"1","title":"Whole"}}"#, #"{"done":true}"#])]
        await XrayLists.live(name: "apart", ops: [.ctl, .xray], over: f) { _, _ in }
        f.follow = nil
        f.holdFollow = true
        f.held = ["--json", "--tasks", "--questions", "--memory", "--schedules"]
        var s = XrayLists.Shown()
        let live = Task { await XrayLists.live(name: "apart", ops: [.ctl, .xray], over: f, settled: { s.settle($0, final: $1, partial: $2) },
                                               partialRows: { s.got($0, $1, whole: false) }) { s.got($0, $1, whole: true) } }
        try await until { f.stream != nil && s.lists[.tasks] != nil }
        f.stream?.yield(chunk([#"{"schema":1,"block":"tasks","source":"claude","partial":true}"#, #"{"done":true}"#]))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(s.lists[.tasks]?.map(\.title), ["Whole"], "the empty partial block doesn't clear the cached list")
        XCTAssertFalse(s.settled.contains(.tasks))
        live.cancel()
        await live.value
        var replay: [XrayTab: [XrayItem]] = [:]
        f.holdFollow = true
        let again = Task { await XrayLists.live(name: "apart", ops: [.ctl, .xray], over: f) { replay[$0] = $1 } }
        try await until { replay[.tasks] != nil }
        XCTAssertEqual(replay[.tasks]?.map(\.title), ["Whole"], "the partial block wasn't cached")
        again.cancel()
        await again.value
    }

    // MARK: - #2259 per tab: each phone tab named in a literal list, through its real reader

    /// The drawer's wiring of `shown` (ContextBar.swift XrayDrawer `.task`).
    @MainActor private func wire(_ s: Box<XrayLists.Shown>) -> (settled: @MainActor (XrayTab, Bool, Bool) -> Void,
                                                                partialRows: @MainActor (XrayTab, [XrayItem]) -> Void,
                                                                each: @MainActor (XrayTab, [XrayItem]) -> Void) {
        ({ s.v.settle($0, final: $1, partial: $2) }, { s.v.got($0, $1, whole: false) }, { s.v.got($0, $1, whole: true) })
    }

    /// #2259 Tasks, Memory, Schedules (`live`'s follow): a cached whole list stays under a partial block
    /// (not final: "Updating…"), a later whole block swaps in, and no partial block is cached.
    @MainActor
    func testFollowTabsKeepTheWholeListPerTab() async throws {
        let rows: [(XrayTab, String, (String) -> String)] = [
            (.tasks, "tasks", { #"{"task":{"id":"1","title":"\#($0)"}}"# }),
            (.memory, "memory", { #"{"memory":{"id":"m","title":"\#($0)"}}"# }),
            (.schedules, "schedules", { #"{"schedule":{"id":"s","prompt":"\#($0)","status":"pending"}}"# }),
        ]
        for (tab, block, row) in rows {
            let name = "follow-\(block)", t = tab.title
            func blk(_ partial: Bool, _ title: String) -> Data {
                chunk([#"{"schema":1,"block":"\#(block)","source":"claude","partial":\#(partial)}"#, row(title), #"{"done":true}"#])
            }
            let f = Fake()
            f.follow = [blk(false, "Whole")]
            await XrayLists.live(name: name, ops: [.ctl, .xray], over: f) { _, _ in }   // caches the whole list
            f.follow = nil
            f.holdFollow = true
            f.held = ["--json", "--tasks", "--questions", "--memory", "--schedules"]
            let s = Box(XrayLists.Shown()), w = wire(s)
            let live = Task { await XrayLists.live(name: name, ops: [.ctl, .xray], over: f, settled: w.settled, partialRows: w.partialRows, each: w.each) }
            try await until { f.stream != nil && s.v.lists[tab] != nil }
            XCTAssertEqual(s.v.lists[tab]?.map(\.title), ["Whole"], "\(t): the cached list shows at once")
            f.stream?.yield(blk(true, "Early"))
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(s.v.lists[tab]?.map(\.title), ["Whole"], "\(t): a partial block doesn't replace the cached list (R2)")
            XCTAssertFalse(s.v.settled.contains(tab), "\(t): Updating…, not Reading… (R1)")
            f.stream?.yield(blk(false, "Fresh"))
            try await until { s.v.lists[tab]?.first?.title == "Fresh" }
            XCTAssertEqual(s.v.lists[tab]?.map(\.title), ["Fresh"], "\(t): a whole block swaps in (R2)")
            XCTAssertTrue(s.v.settled.contains(tab), "\(t): final after the whole block")
            f.stream?.yield(blk(true, "Later"))
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(s.v.lists[tab]?.map(\.title), ["Fresh"], "\(t): a later partial block keeps the live list")
            live.cancel()
            await live.value
            var replay: [XrayTab: [XrayItem]] = [:]
            f.stream = nil
            let again = Task { await XrayLists.live(name: name, ops: [.ctl, .xray], over: f) { replay[$0] = $1 } }
            try await until { replay[tab] != nil }
            XCTAssertEqual(replay[tab]?.map(\.title), ["Fresh"], "\(t): the partial block wasn't cached")
            again.cancel()
            await again.value
        }
    }

    /// #2259 Prompts, Refs (light reads and the corpus fallback), Questions (the drawer's one-shot and
    /// the reload after Send): a `partial` one-shot answer doesn't replace a cached whole list, isn't
    /// cached, and its end drops "Updating…" (R3).
    @MainActor
    func testOneShotTabsKeepTheWholeListPerTab() async throws {
        func light(_ block: String, _ partial: Bool, _ row: String) -> Data {
            lines([#"{"schema":1,"block":"\#(block)","session":"x","partial":\#(partial)}"#, row, #"{"done":true,"count":1}"#])
        }
        func prompt(_ t: String) -> String { #"{"prompt":{"anchor":"a:\#(t)","i":1,"offset":0,"at":null,"kind":"prompt","text":"\#(t)"}}"# }
        func ref(_ t: String) -> String { #"{"ref":{"key":"\#(t)","shape":"pull","text":"\#(t)","count":1}}"# }
        func question(_ partial: Bool, _ t: String) -> (Data, Int) {
            (light("questions", partial, #"{"question":{"id":"\#(t)","title":"\#(t)"}}"#), 0)
        }
        let whole: [XrayTab: String] = [.prompts: "Whole", .refs: "Whole", .questions: "Whole"]
        for fallback in [false, true] {
            let name = fallback ? "corpus" : "light"
            let f = Fake()
            f.replies = ["--prompts": (light("prompts", false, prompt("Whole")), 0), "--refs": (light("refs", false, ref("Whole")), 0),
                         "--questions": question(false, "Whole")]
            await XrayLists.load(name: name, ops: [.ctl, .xray], over: f, tabs: [.prompts, .questions]) { _, _ in }   // caches
            if fallback {   // an older dch: the corpus read, `complete` false
                f.replies["--prompts"] = (Data("usage".utf8), 2)
                f.replies["--json"] = (Data(#"{"chapters":[{"anchor":"c:0","title":"Cut"}],"refs":[{"key":"Cut","shape":"pull","text":"Cut","count":1}],"complete":false}"#.utf8), 0)
            } else {
                f.replies["--prompts"] = (light("prompts", true, prompt("Cut")), 0)
                f.replies["--refs"] = (light("refs", true, ref("Cut")), 0)
            }
            f.replies["--questions"] = question(true, "Cut")
            for (tab, reader) in [(XrayTab.prompts, "live"), (.refs, "live"), (.questions, "live"), (.questions, "load")] {
                let s = Box(XrayLists.Shown()), w = wire(s)
                if reader == "live" {   // the drawer's open: follow refused, one-shots answer
                    await XrayLists.live(name: name, ops: [.ctl, .xray], over: f, settled: w.settled, partialRows: w.partialRows, each: w.each)
                } else {   // the Questions reload after Send
                    await XrayLists.load(name: name, ops: [.ctl, .xray], over: f, tabs: [.questions], settled: w.settled, partialRows: w.partialRows, each: w.each)
                }
                let t = "\(tab.title) (\(name), \(reader))"
                XCTAssertEqual(s.v.lists[tab]?.map(\.title), [whole[tab]!], "\(t): a partial answer doesn't replace the cached list (R2)")
                XCTAssertTrue(s.v.settled.contains(tab), "\(t): the read ended: Updating… drops (R3)")
                XCTAssertFalse(s.v.cut.contains(tab), "\(t): the shown list is whole")
                XCTAssertNotNil(s.v.stale(tab), "\(t): #2259 read once and ended partial: Updated <age> ago")
            }
            var replay: [XrayTab: [XrayItem]] = [:]
            f.held = ["--prompts", "--refs", "--json", "--questions"]
            let again = Task { await XrayLists.load(name: name, ops: [.ctl, .xray], over: f, tabs: [.prompts, .questions]) { replay[$0] = $1 } }
            try await until { replay.count == 3 }
            for tab in [XrayTab.prompts, .refs, .questions] {
                XCTAssertEqual(replay[tab]?.map(\.title), [whole[tab]!], "\(tab.title) (\(name)): the partial answer wasn't cached")
            }
            again.cancel()
            await again.value
        }
    }

    /// #2259 Agents, Shells (`sessionLists`, `--ls-json`: always whole): both lists go to the drawer as
    /// whole, settle at the first answer, and a failed poll after a good one keeps them (R3).
    @MainActor
    func testSessionTabsKeepTheirListsPerTab() async throws {
        let f = Fake()
        f.replies["--ls-json"] = (lsJSON, 0)
        let s = Box(XrayLists.Shown())
        var failed = false
        let poll = Task {   // the drawer's wiring (ContextBar.swift XrayDrawer `.task`)
            await XrayLists.sessionLists(name: "api", ops: [.ctl], over: f, every: 0.02, failed: { failed = true },
                                         settled: { for t in [XrayTab.agents, .shells] { s.v.settle(t, final: true, partial: false) } },
                                         each: { s.v.got($0, $1, whole: true) })
        }
        try await until { s.v.settled.contains(.agents) && s.v.lists[.shells] != nil }
        f.replies["--ls-json"] = (Data(), 1)
        let n = f.asked.count
        try await until { f.asked.count >= n + 3 }
        poll.cancel()
        await poll.value
        for tab in [XrayTab.agents, .shells] {
            XCTAssertEqual(s.v.lists[tab]?.count, 3, "\(tab.title): a failed poll after a good one keeps the list (R3)")
            XCTAssertTrue(s.v.settled.contains(tab), "\(tab.title): final, no Updating…")
            XCTAssertFalse(s.v.cut.contains(tab), "\(tab.title): whole")
        }
        XCTAssertFalse(failed, "Agents, Shells: no \"unavailable\" after a good read")
    }

    /// #2259 Search: re-running the shown query keeps its hits under "Updating…" until the new answer;
    /// a failed rerun keeps them (no "Search failed"); another query clears them and shows "Reading…".
    func testSearchRerunKeepsTheHits() {
        func i(_ t: String) -> XrayItem { XrayItem(title: t, detail: "") }
        var s = XrayDrawer.SearchState()
        s.start("login")
        XCTAssertNil(s.hits); XCTAssertEqual(s.note, .loading, "Search: first query: Reading…")
        s.end("login", [i("A")])
        XCTAssertEqual(s.hits, [i("A")]); XCTAssertEqual(s.note, .none)
        s.start("login")
        XCTAssertEqual(s.hits, [i("A")], "Search: a rerun keeps the shown hits")
        XCTAssertEqual(s.note, .updating, "Search: under Updating…")
        s.end("login", nil)
        XCTAssertEqual(s.hits, [i("A")], "Search: a failed rerun keeps the hits (R3)")
        XCTAssertFalse(s.failed, "Search: no \"Search failed\" over good hits")
        XCTAssertEqual(s.note, .none, "Search: Updating… drops (R3)")
        s.start("login"); s.end("login", [i("A"), i("B")])
        XCTAssertEqual(s.hits, [i("A"), i("B")], "Search: the new answer swaps in")
        s.start("logout")
        XCTAssertNil(s.hits, "Search: another query clears the old hits")
        XCTAssertEqual(s.note, .loading)
        s.end("login", [i("Stale")])
        XCTAssertNil(s.hits, "Search: an older query's answer is dropped")
        s.end("logout", nil)
        XCTAssertTrue(s.failed, "Search: a failed read with nothing shown says so")
    }

    /// #2187: a followed tab whose block header `partial` is read.
    func testFollowTracksPartialPerTab() {
        var f = XrayFollow()
        _ = f.feed(chunk([#"{"schema":1,"block":"tasks","partial":true}"#, #"{"done":true}"#, #"{"schema":1,"block":"memory","partial":false}"#, #"{"done":true}"#]))
        XCTAssertTrue(f.isPartial(.tasks))
        XCTAssertFalse(f.isPartial(.memory))
        _ = f.feed(chunk([#"{"schema":1,"block":"tasks"}"#, #"{"done":true}"#]))
        XCTAssertFalse(f.isPartial(.tasks), "a header without the key is whole")
    }

    /// #2184: a followed tab isn't final at its one-shot answer while the follow runs; its block settles it.
    @MainActor
    func testFollowedTabSettlesAtItsBlock() async throws {
        let f = Fake()
        f.holdFollow = true
        f.replies["--tasks"] = (Data((#"{"schema":1,"block":"tasks"}"# + "\n" + #"{"task":{"title":"Polled"}}"#).utf8), 0)
        f.replies["--questions"] = (Data((#"{"schema":1,"block":"questions"}"# + "\n" + #"{"question":{"id":"OQ-1","title":"Ship?"}}"#).utf8), 0)
        var got: [XrayTab: [XrayItem]] = [:]
        var settled = Set<XrayTab>()
        let live = Task { await XrayLists.live(name: "settle", ops: [.ctl, .xray], over: f, settled: { t, f, _ in if f { settled.insert(t) } else { settled.remove(t) } }) { got[$0] = $1 } }
        try await until { got[.tasks] != nil && settled.contains(.questions) && f.stream != nil }
        XCTAssertEqual(got[.tasks]?.map(\.title), ["Polled"])
        XCTAssertFalse(settled.contains(.tasks), "the one-shot answered; the follow's block is still to come")
        XCTAssertTrue(settled.contains(.questions), "Questions settles at its read")
        f.stream?.yield(chunk([#"{"schema":1,"block":"tasks","source":"claude"}"#, #"{"task":{"id":"1","title":"Live"}}"#]))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(settled.contains(.tasks), "a block without its done line doesn't settle")
        f.stream?.yield(chunk([#"{"done":true}"#]))
        try await until { settled.contains(.tasks) }
        XCTAssertEqual(got[.tasks]?.map(\.title), ["Live"])
        XCTAssertFalse(settled.contains(.memory), "its block hasn't come")
        live.cancel()
        await live.value
    }

    /// #2184: a refused or failed follow leaves the one-shot answers final, a failed one included.
    @MainActor
    func testFailedFollowSettlesAtTheOneShot() async {
        let f = Fake()   // follow nil: refused
        f.replies["--tasks"] = (Data((#"{"schema":1,"block":"tasks"}"# + "\n" + #"{"task":{"title":"Polled"}}"#).utf8), 0)
        f.replies["--memory"] = (Data(), 1)
        var settled = Set<XrayTab>()
        var failed = Set<XrayTab>()
        await XrayLists.live(name: "refused", ops: [.ctl, .xray], over: f, failed: { failed.insert($0) }, settled: { t, f, _ in if f { settled.insert(t) } else { settled.remove(t) } }) { _, _ in }
        XCTAssertEqual(settled, [.tasks, .memory, .schedules, .prompts, .refs, .questions], "every tab answered: all final")
        XCTAssertTrue(failed.contains(.memory))
    }

    /// #2184: Agents and Shells settle at the first --ls-json answer, a failed one too; the cache doesn't.
    @MainActor
    func testSessionListsSettleAtTheFirstAnswer() async throws {
        let f = Fake()
        var settles = 0
        let poll = Task { await XrayLists.sessionLists(name: "api", ops: [.ctl], over: f, every: 0.02, settled: { settles += 1 }) { _, _ in } }
        try await until { settles > 0 }
        try await Task.sleep(nanoseconds: 100_000_000)
        poll.cancel()
        await poll.value
        XCTAssertEqual(settles, 1, "once, at the first (failed) read")
    }

    /// #2181: `failed` fires for the tab whose read exited 1 only.
    @MainActor func testLoadReportsFailedTab() async {
        let f = Fake()
        f.replies["--tasks"] = (Data((#"{"schema":1,"block":"tasks"}"# + "\n" + #"{"task":{"title":"Fix it"}}"#).utf8), 0)
        f.replies["--memory"] = (Data(), 1)
        var failed: [XrayTab] = []
        await XrayLists.load(name: "api", ops: [.ctl, .xray], over: f, tabs: [.tasks, .memory], failed: { failed.append($0) }) { _, _ in }
        XCTAssertEqual(failed, [.memory])
    }

    /// #2181: every tab of a group is listed, empty or not, in order.
    func testAllTabsAlwaysListed() {
        XCTAssertEqual(XrayGroup.xray.shown(xray: true), [.tasks, .memory, .prompts, .search, .refs])
        XCTAssertEqual(XrayGroup.xray.shown(xray: false), [])
        XCTAssertEqual(XrayGroup.inbox.shown(xray: false), [.prs, .questions, .schedules])
        XCTAssertEqual(XrayGroup.agents.shown(xray: true), [.agents, .shells])
        XCTAssertEqual(XrayDrawer.emptyText(tab: .tasks, unavailable: false), "No tasks")
        XCTAssertEqual(XrayDrawer.emptyText(tab: .memory, unavailable: false), "No memory")
    }

    /// #2181: a pending schedule past `expires` is not open.
    func testExpiredScheduleNotOpen() {
        let now = XrayLists.iso.date(from: "2026-11-29T12:00:00Z")!
        func open(_ expires: String?) -> Bool? {
            var o: [String: Any] = ["prompt": "p", "status": "pending"]
            o["expires"] = expires
            return XrayLists.item(.schedules, o, now: now)?.open
        }
        XCTAssertEqual(open("2026-12-01T00:00:00Z"), true)
        XCTAssertEqual(open("2026-11-01T00:00:00Z"), false)
        XCTAssertEqual(open(nil), true)
        XCTAssertEqual(open("garbage"), true)
    }

    // MARK: - #2259 stale line (QA n1) and INFO 3

    /// #2259: the line's wording, one helper (the Mac's #2215 format): floored, minutes at least 1.
    func testStaleLineWording() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func line(_ ago: TimeInterval?) -> (String, String) {
            let l = XrayDrawer.staleLine(landed: ago.map { now.addingTimeInterval(-$0) }, now: now)
            return (l.text, l.spoken)
        }
        XCTAssertTrue(line(0) == ("Updated 1m ago", "Updated 1 minute ago"))
        XCTAssertTrue(line(59) == ("Updated 1m ago", "Updated 1 minute ago"))
        XCTAssertTrue(line(119) == ("Updated 1m ago", "Updated 1 minute ago"))
        XCTAssertTrue(line(300) == ("Updated 5m ago", "Updated 5 minutes ago"))
        XCTAssertTrue(line(61 * 60) == ("Updated 1h ago", "Updated 1 hour ago"))
        XCTAssertTrue(line(25 * 3600) == ("Updated 1d ago", "Updated 1 day ago"))
        XCTAssertTrue(line(50 * 3600) == ("Updated 2d ago", "Updated 2 days ago"))
        XCTAssertTrue(line(nil) == ("Updated earlier", "Updated earlier"))
    }

    /// #2259: a kept whole list is stale only once its reads stopped for good; a later whole answer clears it.
    func testShownStaleOnlyAfterAStop() {
        let t0 = Date(timeIntervalSince1970: 1_000), t1 = Date(timeIntervalSince1970: 2_000)
        for tab in [XrayTab.tasks, .memory, .schedules, .prompts, .refs, .questions] {
            var s = XrayLists.Shown()
            s.got(tab, [XrayItem(title: "a", detail: "")], whole: true, now: t0)
            XCTAssertNil(s.stale(tab), "\(tab): reads go on: no line")
            s.stop(tab)
            XCTAssertEqual(s.stale(tab), .some(t0), "\(tab): stopped: the list's landed time")
            s.got(tab, [XrayItem(title: "p", detail: "")], whole: false)
            XCTAssertEqual(s.stale(tab), .some(t0), "\(tab): a partial is no answer")
            s.got(tab, [XrayItem(title: "b", detail: "")], whole: true, now: t1)
            XCTAssertNil(s.stale(tab), "\(tab): a whole answer clears it")

            var r = XrayLists.Shown()
            r.replay(tab, [XrayItem(title: "c", detail: "")], landed: nil)
            r.stop(tab)
            XCTAssertEqual(r.stale(tab), .some(nil), "\(tab): no time: Updated earlier")
            r.replay(tab, [XrayItem(title: "c", detail: "")], landed: t0)
            XCTAssertEqual(r.stale(tab), .some(t0), "\(tab): a replay keeps the stop, carries the cache's time")

            var e = XrayLists.Shown()
            e.stop(tab)
            XCTAssertNil(e.stale(tab), "\(tab): no list: no line")
            XCTAssertEqual(XrayDrawer.listNote(tab: tab, rows: false, final: true, unavailable: true), .text(tab.title + " unavailable"))

            // #2273 QA: cut rows with no whole list under them never landed: "Not all shown", no age line.
            var c = XrayLists.Shown()
            c.got(tab, [XrayItem(title: "p", detail: "")], whole: false)
            c.settle(tab, final: true, partial: true)
            c.stop(tab)
            XCTAssertNil(c.stale(tab), "\(tab): cut rows: no age line")
        }
    }

    /// #2259: an exit-0 answer with no header line (garbage, cut short, empty) is a failure: the cached whole
    /// list stays, `failed` fires and the empty list isn't cached. A header and done with no rows is an empty whole list.
    @MainActor func testHeaderlessAnswerFailsPerTab() async {
        let rows: [(XrayTab, String, String)] = [(.questions, "--questions", #"{"question":{"id":"q","title":"Kept"}}"#),
                                                 (.tasks, "--tasks", #"{"task":{"id":"1","title":"Kept"}}"#),
                                                 (.memory, "--memory", #"{"memory":{"id":"m","title":"Kept"}}"#),
                                                 (.schedules, "--schedules", #"{"schedule":{"id":"s","prompt":"Kept","status":"pending"}}"#)]
        for (tab, flag, row) in rows {
            let block = String(flag.dropFirst(2)), name = "headerless-\(block)"
            let f = Fake()
            f.replies[flag] = (lines([#"{"schema":1,"block":"\#(block)"}"#, row, #"{"done":true}"#]), 0)
            await XrayLists.load(name: name, ops: [.ctl, .xray], over: f, tabs: [tab]) { _, _ in }   // caches "Kept"
            for bad in ["not json", #"{"\#(tab.kind!.key)":{"id":"1","tit"#, ""] {
                f.replies[flag] = (Data(bad.utf8), 0)
                let s = Box(XrayLists.Shown()), w = wire(s)
                var failed: [XrayTab] = []
                await XrayLists.load(name: name, ops: [.ctl, .xray], over: f, tabs: [tab], failed: { failed.append($0) },
                                     settled: w.settled, partialRows: w.partialRows, each: w.each)
                XCTAssertEqual(failed, [tab], "\(tab) \(bad): no header is a failure")
                XCTAssertEqual(s.v.lists[tab]?.map(\.title), ["Kept"], "\(tab) \(bad): the cached list stays (R2/R3)")
            }
            var replay: [XrayTab: [XrayItem]] = [:]
            await XrayLists.load(name: name, ops: [.ctl, .xray], over: f, tabs: [tab]) { t, items in if replay[t] == nil { replay[t] = items } }
            XCTAssertEqual(replay[tab]?.map(\.title), ["Kept"], "\(tab): the empty list wasn't cached")

            f.replies[flag] = (lines([#"{"schema":1,"block":"\#(block)"}"#, #"{"done":true}"#]), 0)
            let s = Box(XrayLists.Shown()), w = wire(s)
            var failed: [XrayTab] = []
            await XrayLists.load(name: name, ops: [.ctl, .xray], over: f, tabs: [tab], failed: { failed.append($0) },
                                 settled: w.settled, partialRows: w.partialRows, each: w.each)
            XCTAssertEqual(failed, [], "\(tab): a header with no rows is an answer")
            XCTAssertEqual(s.v.lists[tab], [], "\(tab): an empty whole list")
        }
    }

    /// #2259: a one-shot tab (Prompts, Refs, Questions) whose read ends partial over a kept whole list stops,
    /// with the kept list's landed time; with no whole list the partial rows show cut, no line. Followed tabs don't stop here.
    func testOneShotPartialOverAKeptListStops() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        for tab in [XrayTab.prompts, .refs, .questions, .tasks, .memory, .schedules] {
            var s = XrayLists.Shown()
            s.got(tab, [XrayItem(title: "Kept", detail: "")], whole: true, now: t0)
            s.got(tab, [XrayItem(title: "Cut", detail: "")], whole: false)
            s.settle(tab, final: true, partial: true)
            XCTAssertEqual(s.lists[tab]?.map(\.title), ["Kept"], "\(tab): the whole list stays (R3)")
            XCTAssertFalse(s.cut.contains(tab), "\(tab)")
            XCTAssertEqual(s.stale(tab), XrayLists.followed.contains(tab) ? nil : .some(t0), "\(tab): one-shot: Updated <age> ago")

            var n = XrayLists.Shown()
            n.got(tab, [XrayItem(title: "Cut", detail: "")], whole: false)
            n.settle(tab, final: true, partial: true)
            XCTAssertEqual(n.lists[tab]?.map(\.title), ["Cut"], "\(tab): no whole list: the partial rows")
            XCTAssertTrue(n.cut.contains(tab), "\(tab): Not all shown")
            XCTAssertNil(n.stale(tab), "\(tab): no line")
        }
    }

    /// #2259: a failed one-shot (Prompts, Refs, Questions) stops its tab; a followed tab's one-shot failure doesn't.
    func testFailedStopsOnlyOneShotTabs() {
        for tab in [XrayTab.tasks, .memory, .schedules, .prompts, .refs, .questions] {
            var s = XrayLists.Shown(), u = Set<XrayTab>()
            s.got(tab, [XrayItem(title: "a", detail: "")], whole: true)
            XrayDrawer.failed(tab, shown: &s, unavailable: &u)
            XCTAssertEqual(u, [tab])
            XCTAssertEqual(s.stale(tab) != nil, !XrayLists.followed.contains(tab), "\(tab)")
        }
    }

    /// #2259 INFO 3: a tab unavailable after a failure stays so through a partial block; a whole answer clears it.
    func testPartialKeepsUnavailable() {
        for tab in [XrayTab.tasks, .memory, .schedules, .prompts, .refs, .questions] {
            var s = XrayLists.Shown(), u: Set<XrayTab> = [tab]
            XrayDrawer.got(tab, [], whole: false, shown: &s, unavailable: &u)
            XrayDrawer.got(tab, [XrayItem(title: "p", detail: "")], whole: false, shown: &s, unavailable: &u)
            XCTAssertEqual(u, [tab], "\(tab): a partial is not an answer")
            XrayDrawer.got(tab, [], whole: true, shown: &s, unavailable: &u)
            XCTAssertEqual(u, [], "\(tab): a whole answer is")
        }
    }

    /// #2259: a replayed cache list carries the time it was cached.
    @MainActor func testCacheReplayCarriesItsLandedDate() async throws {
        let f = Fake()
        f.follow = [chunk([#"{"schema":1,"block":"tasks","source":"claude"}"#, #"{"task":{"id":"1","title":"Live"}}"#, #"{"done":true}"#])]
        let before = Date()
        await XrayLists.live(name: "landed", ops: [.ctl, .xray], over: f) { _, _ in }
        let after = Date()
        f.holdFollow = true
        f.held = ["--json", "--tasks", "--questions", "--memory", "--schedules"]
        var got: [XrayTab: Date?] = [:]
        var each = 0
        let live = Task { await XrayLists.live(name: "landed", ops: [.ctl, .xray], over: f, replayed: { tab, _, d in got[tab] = d }) { _, _ in each += 1 } }
        try await until { got[.tasks] != nil }
        let d = try XCTUnwrap(got[.tasks] ?? nil)
        XCTAssertTrue(d >= before && d <= after, "the cache's time, not now")
        XCTAssertEqual(each, 0, "a replay goes to `replayed`, not `each`")
        live.cancel()
        await live.value
    }

    /// #2259: a follow that throws or ends while not cancelled reports the followed tabs; a cancelled one doesn't.
    @MainActor func testFollowEndReportsItsTabs() async throws {
        let f = Fake()
        f.holdFollow = true
        var ended: [Set<XrayTab>] = []
        let live = Task { await XrayLists.live(name: "end", ops: [.ctl, .xray], over: f, ended: { ended.append($0) }) { _, _ in } }
        try await until { f.stream != nil }
        f.stream?.finish(throwing: TransportError.server("gone"))
        await live.value
        XCTAssertEqual(ended, [[.tasks, .memory, .schedules]], "thrown: over for good")

        let g = Fake()
        g.follow = []
        ended = []
        await XrayLists.live(name: "end2", ops: [.ctl, .xray], over: g, ended: { ended.append($0) }) { _, _ in }
        XCTAssertEqual(ended, [[.tasks, .memory, .schedules]], "ended: over for good")

        let h = Fake()
        h.holdFollow = true
        ended = []
        let closed = Task { await XrayLists.live(name: "end3", ops: [.ctl, .xray], over: h, ended: { ended.append($0) }) { _, _ in } }
        try await until { h.stream != nil }
        closed.cancel()
        h.stream?.finish(throwing: CancellationError())
        await closed.value
        XCTAssertEqual(ended, [], "the drawer closed: not reported")
    }

    // MARK: - #2268: a failed tasks_command (dch's "tasks_command:" warn) is a failed Tasks read

    /// dch 1.243.0's `--tasks --json` shapes: a header (its source, a warn), the rows, a done line (its warn).
    private func tasksAnswer(_ source: String, warn: String? = nil, rows: [String] = [], doneWarn: String? = nil) -> [String] {
        func w(_ s: String?) -> String { s.map { #","warn":"\#($0)""# } ?? "" }
        return [#"{"schema":1,"block":"tasks","session":"api","source":"\#(source)","title":"api","partial":false\#(w(warn))}"#] + rows
            + [#"{"done":true,"count":\#(rows.count),"dropped":0\#(w(doneWarn))}"#]
    }
    private func taskRows(_ title: String, _ n: Int) -> [String] { (1...n).map { #"{"task":{"id":"\#($0)","title":"\#(title) \#($0)","status":"pending"}}"# } }
    private let exit1 = "tasks_command: exit 1: ledger unreadable", wall = "tasks_command: stopped early after 5 s"
    /// The command failed before any row: dch's built-in list (A) or none (B), the warn on the header.
    private var builtIn: [String] { tasksAnswer("claude", warn: exit1, rows: taskRows("Claude", 2)) }
    private var failureLine: [String] { tasksAnswer("none", warn: wall) }
    /// (C) the command's rows cut short, the warn on the done line.
    private var cutShort: [String] { tasksAnswer("command", rows: taskRows("Cut", 2), doneWarn: wall) }

    /// The drawer's Tasks state as XrayDrawer wires `live` (Shown, unavailable, the note).
    @MainActor private final class TasksDrawer {
        var s = XrayLists.Shown(), u = Set<XrayTab>(), warned = 0
        var titles: [String]? { s.lists[.tasks]?.map(\.title) }
        var note: XrayDrawer.ListNote {
            XrayDrawer.listNote(tab: .tasks, rows: !(s.lists[.tasks] ?? []).isEmpty, final: s.settled.contains(.tasks),
                                unavailable: u.contains(.tasks), partial: s.cut.contains(.tasks), why: s.why)
        }
        func live(_ name: String, _ f: Fake) async {
            await XrayLists.live(name: name, ops: [.ctl, .xray], over: f,
                                 failed: { XrayDrawer.failed($0, shown: &self.s, unavailable: &self.u) },
                                 warned: { self.warned += 1; XrayDrawer.tasksFailed(why: $0, block: $1, shown: &self.s, unavailable: &self.u) },
                                 settled: { self.s.settle($0, final: $1, partial: $2) },
                                 partialRows: { XrayDrawer.got($0, $1, whole: false, shown: &self.s, unavailable: &self.u) },
                                 replayed: { self.s.replay($0, $1, landed: $2) },
                                 ended: { for t in $0 { self.s.stop(t) } },
                                 each: { XrayDrawer.got($0, $1, whole: true, shown: &self.s, unavailable: &self.u) })
        }
    }

    /// A one-shot answer with the warn on its header (dch's built-in list, or none) is never shown; with nothing
    /// shown it ends "Tasks unavailable" and the warn; a shown list stays (R3).
    @MainActor func testTasksHeaderWarnIsAFailedRead() async {
        for (name, answer) in [("hdr-builtin", builtIn), ("hdr-none", failureLine)] {
            let f = Fake()   // the follow refused: the one-shot is the only read
            f.replies["--tasks"] = (lines(answer), 0)
            let d = TasksDrawer()
            await d.live(name, f)
            XCTAssertNil(d.titles, "\(name): never dch's built-in list")
            XCTAssertEqual(d.note, .text("Tasks unavailable\n" + (name == "hdr-builtin" ? exit1 : wall)), name)
        }
        let f = Fake()
        f.replies["--tasks"] = (lines(tasksAnswer("command", rows: taskRows("Kept", 1))), 0)
        await TasksDrawer().live("hdr-kept", f)   // caches "Kept 1"
        f.replies["--tasks"] = (lines(builtIn), 0)
        let d = TasksDrawer()
        await d.live("hdr-kept", f)
        XCTAssertEqual(d.titles, ["Kept 1"], "the shown list stays (R3)")
        XCTAssertEqual(d.s.why, exit1)
    }

    /// A one-shot answer with the warn on its done line (the command's rows, cut short) is never a whole list:
    /// with nothing shown its rows show cut; over a shown list they never replace it (R2).
    @MainActor func testTasksDoneLineWarnIsAFailedRead() async {
        XCTAssertEqual(XrayCorpus.commandWarn(lines(cutShort))?.why, wall)
        XCTAssertEqual(XrayCorpus.commandWarn(lines(cutShort))?.command, true)
        let f = Fake()
        f.replies["--tasks"] = (lines(cutShort), 0)
        let d = TasksDrawer()
        await d.live("done-cut", f)
        XCTAssertEqual(d.titles, ["Cut 1", "Cut 2"])
        XCTAssertEqual(d.note, .cut, "cut, never a whole list")
        XCTAssertTrue(d.u.contains(.tasks), "no whole answer")
        var replayed: [XrayItem]?
        await XrayLists.live(name: "done-cut", ops: [.ctl, .xray], over: Fake(), replayed: { _, i, _ in replayed = i }) { _, _ in }
        XCTAssertNil(replayed, "a cut answer isn't cached")

        f.replies["--tasks"] = (lines(tasksAnswer("command", rows: taskRows("Kept", 1))), 0)
        await TasksDrawer().live("done-kept", f)
        f.replies["--tasks"] = (lines(cutShort), 0)
        let k = TasksDrawer()
        await k.live("done-kept", f)
        XCTAssertEqual(k.titles, ["Kept 1"], "R2: no partial replaces a whole list")
        XCTAssertFalse(k.s.cut.contains(.tasks))
    }

    /// A warned follow block over shown rows keeps them and drops "Updating…" (R3); a clean block replaces them.
    @MainActor func testWarnedFollowBlockKeepsTheShownRows() async throws {
        let f = Fake()
        f.holdFollow = true
        let d = TasksDrawer()
        let live = Task { await d.live("follow-kept", f) }
        try await until { f.stream != nil }
        f.stream?.yield(chunk(tasksAnswer("command", rows: taskRows("Live", 2))))
        try await until { d.titles == ["Live 1", "Live 2"] && d.note == XrayDrawer.ListNote.none }
        f.stream?.yield(chunk(tasksAnswer("command", rows: taskRows("Live", 1)).map { $0.replacingOccurrences(of: #""partial":false"#, with: #""partial":true"#) }))
        try await until { d.note == .updating }
        for block in [builtIn, cutShort] {
            f.stream?.yield(chunk(block))
            try await until { d.warned == (block == builtIn ? 1 : 2) }
            XCTAssertEqual(d.titles, ["Live 1", "Live 2"], "kept (R2/R3)")
            XCTAssertEqual(d.note, XrayDrawer.ListNote.none, "a failed block drops Updating… (R3)")
        }
        f.stream?.yield(chunk(tasksAnswer("command", rows: taskRows("Next", 1))))
        try await until { d.titles == ["Next 1"] }
        XCTAssertNil(d.s.why, "an answer clears the warn")
        live.cancel()
        f.stream?.finish()
        await live.value
    }

    /// With nothing shown a warned follow block lands at once (the follow re-runs the command: its own retry):
    /// "Tasks unavailable" and the warn, or the command's cut-short rows under "Updating…" (cut once the follow ends).
    @MainActor func testWarnedFollowBlockWithNothingShownLandsAtOnce() async throws {
        let f = Fake()
        f.holdFollow = true
        let d = TasksDrawer()
        let live = Task { await d.live("follow-none", f) }
        try await until { f.stream != nil }
        XCTAssertEqual(d.note, .loading)
        f.stream?.yield(chunk(failureLine))
        try await until { d.warned == 1 }
        XCTAssertEqual(d.note, .text("Tasks unavailable\n" + wall), "at once, no Reading… for good")
        live.cancel()
        f.stream?.finish()
        await live.value

        let g = Fake()
        g.holdFollow = true
        let c = TasksDrawer()
        let cut = Task { await c.live("follow-cut", g) }
        try await until { g.stream != nil }
        g.stream?.yield(chunk(cutShort))
        try await until { c.warned == 1 }
        XCTAssertEqual(c.titles, ["Cut 1", "Cut 2"])
        XCTAssertEqual(c.note, .updating, "the command's cut rows, more to come")
        g.stream?.finish()
        await cut.value
        XCTAssertEqual(c.note, .cut, "the follow over: final but cut")
    }

    /// The follow repeats a block on each state: the same warned block counts once; a different one counts again.
    @MainActor func testRepeatedWarnedFollowBlockCountsOnce() async throws {
        let f = Fake()
        f.holdFollow = true
        let d = TasksDrawer()
        let live = Task { await d.live("follow-repeat", f) }
        try await until { f.stream != nil }
        let barrier = [#"{"schema":1,"block":"memory","source":"claude"}"#, #"{"memory":{"id":"m","title":"Mem"}}"#, #"{"done":true}"#]
        f.stream?.yield(chunk(builtIn))
        try await until { d.warned == 1 }
        f.stream?.yield(chunk(builtIn + barrier))   // each block its own chunk, as dch sends them per state
        try await until { d.s.settled.contains(.memory) }
        XCTAssertEqual(d.warned, 1, "the same block again counts once")
        f.stream?.yield(chunk(failureLine + barrier))
        try await until { d.warned == 2 }
        XCTAssertEqual(d.s.why, wall)
        live.cancel()
        f.stream?.finish()
        await live.value
    }

    /// A clean answer (no warn, or a warn without the "tasks_command:" prefix) is still a whole list, one-shot or block.
    @MainActor func testCleanTasksAnswerStillShown() async throws {
        let clean = tasksAnswer("claude", rows: taskRows("Claude", 1))
        let slow = tasksAnswer("command", rows: taskRows("Cmd", 1), doneWarn: "tasks_command was slow")
        XCTAssertNil(XrayCorpus.commandWarn(lines(clean)))
        XCTAssertNil(XrayCorpus.commandWarn(lines(slow)))
        for (name, answer, title) in [("clean-once", clean, "Claude 1"), ("slow-once", slow, "Cmd 1")] {
            let f = Fake()
            f.replies["--tasks"] = (lines(answer), 0)
            let d = TasksDrawer()
            await d.live(name, f)
            XCTAssertEqual(d.titles, [title], name)
            XCTAssertEqual(d.note, XrayDrawer.ListNote.none, name)
            XCTAssertEqual(d.warned, 0, name)
        }
        let f = Fake()
        f.follow = [chunk(clean)]
        let d = TasksDrawer()
        await d.live("clean-follow", f)
        XCTAssertEqual(d.titles, ["Claude 1"])
        XCTAssertEqual(d.warned, 0)
    }
}
