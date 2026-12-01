import XCTest
import SwiftUI
@testable import Prosper

/// #2096: the Prompts, Refs and Search tabs: decoding (shapes from dch's README, "X-ray queries"),
/// the tab order and gate, the search text and the argv of each read.
final class XrayCorpusTests: XCTestCase {
    private func lines(_ l: [String]) -> Data { Data(l.joined(separator: "\n").utf8) }

    func testDecodeCorpus() throws {
        let d = Data(#"""
        {"schema":1,"session":"api","session_id":"0b1f","live":true,"corpus":"claude","reason":null,"available":true,
         "chapters":[{"anchor":"f3a41c:0","offset":0,"i":1,"at":null,"title":"Fix the flaky build","kind":"prompt","partial":false,"error":true},
           {"anchor":"f3a41c:90","offset":90,"i":2,"at":null,"title":"Bell\u0007 and\nbreak","kind":"prompt","tools":"Edit 3 (2 files, +40 -12), Bash 5"},
           {"anchor":"f3a41c:200","i":3,"title":"<task-notification>…","kind":"prompt","auto":true,"summary":"subagent a: done"},
           {"offset":300,"title":"no anchor"},
           {"anchor":"f3a41c:400","title":42}],
         "chapters_evicted":false,
         "refs":[{"key":"pull:o/r#120","shape":"pull","text":"o/r#120","count":1,"defined":false,"definitions":0,"title":null},
           {"key":"url:https://example.com/a_(b)","shape":"url","text":"https://example.com/a_(b)","count":2,"title":null},
           {"key":"url:http://plain.test/","shape":"url","text":"http://plain.test/","count":1},
           {"key":"term:shadow mode","shape":"term","text":"shadow mode","count":3,"title":"turn on shadow mode"},
           {"key":"file:/x","shape":"file"},
           {"key":"issue:#41","shape":"issue","text":"#4\u00071","count":1}],
         "dropped_keys":0}
        """#.utf8)
        let c = try XCTUnwrap(XrayCorpus.decode(d))
        XCTAssertEqual(c.chapters, [
            XrayItem(title: "subagent a: done", detail: "prompt", key: "f3a41c:200"),
            XrayItem(title: "Bell and break", detail: "Edit 3 (2 files, +40 -12), Bash 5", key: "f3a41c:90"),
            XrayItem(title: "Fix the flaky build", detail: "prompt", key: "f3a41c:0"),
        ], "newest first; one with no anchor or title skipped")
        XCTAssertEqual(c.refs, [
            XrayItem(title: "o/r#120", detail: "pull · 1 mention", key: "o/r#120"),
            XrayItem(title: "https://example.com/a_(b)", detail: "url · 2 mentions", key: "https://example.com/a_(b)",
                     url: URL(string: "https://example.com/a_(b)")),
            XrayItem(title: "http://plain.test/", detail: "url · 1 mention", key: "http://plain.test/"),
            XrayItem(title: "shadow mode", detail: "term · turn on shadow mode · 3 mentions", key: "term:shadow mode"),
        ], "only https opens; a term goes by its key; no text or a control character: skipped")
        XCTAssertNil(XrayCorpus.decode(Data("not json".utf8)))
    }

    /// #2187: a list header's `partial` and the corpus object's `complete`.
    func testPartialAndComplete() throws {
        XCTAssertTrue(XrayCorpus.partial(lines([#"{"schema":1,"block":"prompts","partial":true}"#, #"{"done":true}"#])))
        XCTAssertFalse(XrayCorpus.partial(lines([#"{"schema":1,"block":"prompts","partial":false}"#, #"{"done":true}"#])))
        XCTAssertFalse(XrayCorpus.partial(lines([#"{"schema":1,"block":"prompts"}"#, #"{"done":true}"#])), "older dch: whole")
        XCTAssertFalse(XrayCorpus.partial(Data()))
        XCTAssertFalse(try XCTUnwrap(XrayCorpus.decode(Data(#"{"complete":false,"why":"cap"}"#.utf8))).complete)
        XCTAssertTrue(try XCTUnwrap(XrayCorpus.decode(Data(#"{"complete":true}"#.utf8))).complete)
        XCTAssertTrue(try XCTUnwrap(XrayCorpus.decode(Data("{}".utf8))).complete, "no key: whole")
    }

    /// #2158: dch 1.223.0's `--prompts` / `--refs --json --limit N` light reads.
    func testDecodeLightPrompts() throws {
        let at = Date(timeIntervalSince1970: 1_764_000_000).formatted(date: .abbreviated, time: .shortened)
        let d = lines([
            #"{"schema":1,"block":"prompts","session":"api","session_id":"0b1f","source":"claude","live":true,"partial":false}"#,
            #"{"prompt":{"anchor":"f3:400","i":3,"offset":400,"at":1764000000,"kind":"prompt","text":"Newest one\u0007 here","cut":true}}"#,
            "not json",
            #"{"prompt":{"anchor":"f3:90","i":2,"offset":90,"at":null,"kind":"prompt","text":"Already cut…","cut":true}}"#,
            #"{"task":{"title":"unknown shape"}}"#,
            #"{"prompt":{"i":9,"text":"no anchor"}}"#,
            #"{"prompt":{"anchor":"f3:0","i":1,"offset":0,"at":null,"kind":"prompt","text":"Oldest"}}"#,
            #"{"done":true,"count":3,"dropped":0}"#,
        ])
        XCTAssertEqual(try XCTUnwrap(XrayCorpus.lightPrompts(d)), [
            XrayItem(title: "Newest one here…", detail: "\(at) · prompt", key: "f3:400"),
            XrayItem(title: "Already cut…", detail: "prompt", key: "f3:90"),
            XrayItem(title: "Oldest", detail: "prompt", key: "f3:0"),
        ], "newest first as sent; a cut text gets one mark; garbage and bad rows skipped")
        XCTAssertNil(XrayCorpus.lightPrompts(Data(d.dropLast(37))), "no footer: a cut-off read")
        XCTAssertNil(XrayCorpus.lightPrompts(lines([#"{"done":true,"count":0}"#])), "no header")
        XCTAssertNil(XrayCorpus.lightRefs(d), "a prompts header isn't a refs read")
        XCTAssertEqual(XrayCorpus.lightPrompts(lines([#"{"schema":1,"block":"prompts"}"#, #"{"done":true,"count":0}"#])), [])
    }

    func testDecodeLightRefs() throws {
        let d = lines([
            #"{"schema":1,"block":"refs","session":"api","session_id":"0b1f","source":"claude","live":false,"partial":false}"#,
            #"{"ref":{"key":"term:shadow mode","shape":"term","text":"shadow mode","count":3,"last_offset":900,"last_at":null}}"#,
            #"{"ref":{"key":"path:/src/a.swift","shape":"path","text":"/src/a.swift","count":1,"last_offset":500,"last_at":null}}"#,
            #"{"ref":{"key":"url:https://example.com/x","shape":"url","text":"https://example.com/x","count":2,"last_offset":100,"last_at":null}}"#,
            #"{"ref":{"key":"url:http://plain.test/","shape":"url","text":"http://plain.test/","count":1}}"#,
            ##"{"ref":{"key":"issue:#41","shape":"issue","text":"#4\u00071","count":1}}"##,
            ##"{"ref":{"key":"term:long","shape":"term","text":"long"}}"##.replacingOccurrences(of: "term:long", with: "term:" + String(repeating: "x", count: 300)),
            "{broken",
            #"{"done":true,"count":6,"dropped":0}"#,
        ])
        XCTAssertEqual(try XCTUnwrap(XrayCorpus.lightRefs(d)), [
            XrayItem(title: "shadow mode", detail: "term · 3 mentions", key: "term:shadow mode"),
            XrayItem(title: "/src/a.swift", detail: "path · 1 mention", key: "/src/a.swift"),
            XrayItem(title: "https://example.com/x", detail: "url · 2 mentions", key: "https://example.com/x",
                     url: URL(string: "https://example.com/x")),
            XrayItem(title: "http://plain.test/", detail: "url · 1 mention", key: "http://plain.test/"),
        ], "a term by its key, the rest by text; only https opens; a control character or a key past 256 bytes skipped")
        XCTAssertNil(XrayCorpus.lightRefs(Data(d.dropLast(10))), "no footer")
    }

    func testDecodeChapter() throws {
        let long = String(repeating: "y", count: 5000)
        let d = Data(#"""
        {"schema":1,"session":"api","anchor":"f1:0","title":"t","at":null,"kind":"prompt","entries":[
          {"role":"user","tool":null,"text":"Fix it‮ now","error":false,"offset":0},
          {"role":"tool","tool":"Bash","text":"git status","error":false},
          {"role":"output","tool":"Bash","text":"line 1\nline 2\u001b[0m","error":true},
          {"role":"assistant","tool":null,"text":42},
          {"role":"assistant","tool":null,"text":"\#(long)"}],"truncated":false}
        """#.utf8)
        let e = try XCTUnwrap(XrayCorpus.chapter(d))
        XCTAssertEqual(Array(e.prefix(3)), [
            .init(who: "You", text: "Fix it now", mono: false),
            .init(who: "Bash", text: "git status", mono: true),
            .init(who: "Output · Bash · error", text: "line 1\nline 2", mono: true),
        ])
        XCTAssertEqual(e.count, 4, "a bad entry skipped")
        XCTAssertEqual(e.last?.text.count, XrayCorpus.maxEntryText + 2, "capped, with a mark")
        XCTAssertNil(XrayCorpus.chapter(Data(#"{"schema":1}"#.utf8)))
    }

    func testDecodeRef() {
        let d = lines([
            #"{"schema":1,"first":{"key":"issue:#831","mode":"light","scope":"session","budget_ms":2000}}"#,
            #"{"schema":1,"definition":{"session":"newest","live":true,"at":null,"title":"New title","passage":null,"rule":"D1","offset":281,"chapter":"s28"}}"#,
            ##"{"schema":1,"mention":{"session":"newest","session_id":"m1","chapter":"s28","at":null,"line":"# #831 New title","turn":4,"sentence":"# #831 New title","span":[2,6],"who":"user"}}"##,
            #"{"schema":1,"mention":{"session":"x","chapter":null,"at":null,"line":"only the line","turn":null,"sentence":null}}"#,
            #"{"schema":1,"mention":{"session":"x","sentence":7}}"#,
            ##"{"schema":1,"mention":{"session":"q","line":"l","sentence":"QA mention \u001b[32mgreen\u001b[0m and \u001b]8;;https://example.com/x\u001b\\link text\u001b]8;;\u001b\\"}}"##,
            "{broken",
            #"{"schema":1,"done":{"partial":false}}"#,
        ])
        let r = XrayCorpus.ref(d)
        XCTAssertEqual(r.definitions, [XrayItem(title: "New title", detail: "")])
        XCTAssertEqual(r.mentions, [
            XrayItem(title: "# #831 New title", detail: "user · p4", key: "s28"),
            XrayItem(title: "only the line", detail: ""),
            XrayItem(title: "QA mention green and link text", detail: ""),
        ])
    }

    func testDecodeSearch() throws {
        let d = Data(#"""
        {"schema":1,"session":"api","session_id":"x","corpus":"claude","text":"retry","hits":[
          {"chapter":"f1:90","offset":120,"at":null,"who":"assistant","tool":null,"snippet":"we retry with backoff","answer":true},
          {"chapter":null,"offset":50,"at":null,"who":"tool","tool":"Bash","snippet":"retry=3","answer":false},
          {"chapter":"f1:0","who":"user","snippet":null,"answer":false},
          {"chapter":null,"who":"user","snippet":"hit \u001b[32mgreen\u001b[0m \u001b]8;;https://example.com/x\u001b\\link text\u001b]8;;\u001b\\","answer":false}],
         "more":false,"partial":false,"why":null,"bytes":10}
        """#.utf8)
        XCTAssertEqual(try XCTUnwrap(XrayCorpus.search(d)), [
            XrayItem(title: "we retry with backoff", detail: "likely answer", key: "f1:90"),
            XrayItem(title: "retry=3", detail: "Bash"),
            XrayItem(title: "hit green link text", detail: "user"),
        ])
        XCTAssertNil(XrayCorpus.search(Data("[]".utf8)))
    }

    func testTabOrderAndGate() {
        XCTAssertEqual(XrayTab.allCases, [.prs, .agents, .shells, .prompts, .tasks, .questions, .memory, .schedules, .refs, .search])
    }

    /// #2109: ANSI escape sequences are stripped whole, not just the ESC byte.
    func testBlockStripsEscapes() {
        XCTAssertEqual(XrayCorpus.block("QA out\u{1B}[31m red\u{202E}evil"), "QA out redevil")
        XCTAssertEqual(XrayCorpus.block("a\u{9B}1;2Hb"), "ab")
        XCTAssertEqual(XrayCorpus.block("\u{1B}]8;;https://x\u{07}link\u{1B}]8;;\u{07}"), "link")
        XCTAssertEqual(XrayCorpus.block("x\u{1B}]0;t\u{1B}\\y\u{1B}Mz"), "xyz")
        XCTAssertEqual(XrayCorpus.block("end\u{1B}"), "end")
    }

    func testQuery() {
        XCTAssertNil(XrayCorpus.query(""))
        XCTAssertNil(XrayCorpus.query("  \n "))
        XCTAssertNil(XrayCorpus.query("a"), "dch needs 2 bytes")
        XCTAssertEqual(XrayCorpus.query(" push\u{7}\u{202E} retry\n"), "push retry")
        XCTAssertEqual(XrayCorpus.query(String(repeating: "x", count: 300))?.count, 200)
        XCTAssertEqual(XrayCorpus.query(String(repeating: "é", count: 150))?.utf8.count, 200, "and dch's 200 bytes")
    }

    // MARK: - The argv of each read

    private final class Fake: SessionTransport {
        var asked: [[String]] = []
        var reply: (Data, Int) = (Data(), 0)
        func listSessions() async throws -> [DchSession] { [] }
        func attach(name: String, cols: Int, rows: Int) async throws -> TerminalStream { throw TransportError.notConnected }
        func create(name: String?, command: [String], cols: Int, rows: Int, group: String?) async throws -> TerminalStream { throw TransportError.notConnected }
        func kill(name: String) async throws {}
        func rename(name: String, alias: String?) async throws {}
        func ctl(argv: [String]) async throws -> (stdout: Data, exit: Int) {
            await MainActor.run { asked.append(argv) }
            return reply
        }
    }

    @MainActor
    func testReadsArgv() async {
        let f = Fake()
        f.reply = (Data(#"{"entries":[]}"#.utf8), 0)
        let e = await XrayCorpus.loadChapter(name: "api", anchor: "f1:0", over: f)
        XCTAssertEqual(e, [])
        _ = await XrayCorpus.loadRef(name: "api", ref: "o/r#7", over: f)
        f.reply = (Data(#"{"hits":[]}"#.utf8), 1)
        let hits = await XrayCorpus.runSearch(name: "api", query: "push retry", over: f)
        XCTAssertNil(hits, "a non-zero exit fails the search")
        XCTAssertEqual(f.asked, [["--xray", "api", "--chapter", "f1:0", "--json"],
                                 ["--xray", "api", "--ref", "o/r#7", "--json"],
                                 ["--xray", "api", "--search", "push retry", "--json"]])
    }
}

/// #2141: a detail pushed in the drawer sheet has its nav bar below the grabber from the first
/// frame, and keeps it there when the live lists update. With the root's bar hidden, the pushed
/// bar first sat at the sheet's top (over the grabber) and moved 20 pt down later.
final class XrayDrawerPushTests: XCTestCase {
    private final class Live: SessionTransport {
        var stream: AsyncThrowingStream<Data, Error>.Continuation?
        func ctlStream(argv: [String]) -> AsyncThrowingStream<Data, Error> { AsyncThrowingStream { stream = $0 } }
        func ctl(argv: [String]) async throws -> (stdout: Data, exit: Int) {
            if argv.contains("--tasks") { return (Data(#"{"schema":1,"block":"tasks"}\#n{"task":{"id":"1","title":"First","status":"active"}}"#.utf8), 0) }
            if argv.contains("--memory") { return (Data(#"{"schema":1,"block":"memory"}\#n{"memory":{"title":"Notes"}}"#.utf8), 0) }
            return (Data(), 1)
        }
        func listSessions() async throws -> [DchSession] { [] }
        func attach(name: String, cols: Int, rows: Int) async throws -> TerminalStream { throw TransportError.notConnected }
        func create(name: String?, command: [String], cols: Int, rows: Int, group: String?) async throws -> TerminalStream { throw TransportError.notConnected }
        func kill(name: String) async throws {}
        func rename(name: String, alias: String?) async throws {}
    }

    @MainActor func testPushedNavBarStaysPutWhenListsUpdate() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 420, height: 912)
        let t = Live()
        let host = UIHostingController(rootView: Color.clear.sheet(isPresented: .constant(true)) {
            XrayDrawer(session: DchSession(name: "push2141"), transport: t, ops: [.ctl, .xray], initial: .tasks)
        })
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let sym = try XCTUnwrap(dlsym(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW), "_AXSSetAutomationEnabled"))
        let automation = unsafeBitCast(sym, to: (@convention(c) (Bool) -> Void).self)
        automation(true)
        defer { automation(false) }
        func spin(_ s: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
        func until(_ ok: () -> Bool) { for _ in 0..<50 where !ok() { spin(0.1) } }
        func find(_ o: NSObject, _ label: String, _ depth: Int = 0) -> NSObject? {
            if o.accessibilityLabel?.hasPrefix(label) == true, o.isAccessibilityElement { return o }
            guard depth < 40 else { return nil }
            var kids = (o.accessibilityElements as? [NSObject]) ?? []
            let n = o.accessibilityElementCount()
            if n > 0, n != NSNotFound { kids += (0..<n).compactMap { o.accessibilityElement(at: $0) as? NSObject } }
            if let v = o as? UIView { kids += v.subviews }
            return kids.lazy.compactMap { find($0, label, depth + 1) }.first
        }
        func navs(_ vc: UIViewController) -> [UINavigationController] {
            ((vc as? UINavigationController).map { [$0] } ?? []) + vc.children.flatMap(navs) + (vc.presentedViewController.map(navs) ?? [])
        }
        until { host.presentedViewController != nil && t.stream != nil }
        let sheet = try XCTUnwrap(host.presentedViewController)
        sheet.sheetPresentationController?.animateChanges { sheet.sheetPresentationController?.selectedDetentIdentifier = .large }
        var row: NSObject?, tabs: NSObject?
        until { row = find(sheet.view, "First"); tabs = find(sheet.view, "Memory"); return row != nil && tabs != nil }
        spin(0.6)
        let nav = try XCTUnwrap(navs(sheet).first)
        let bar = nav.navigationBar
        let top = sheet.view.convert(sheet.view.bounds, to: nil).minY
        // The root's clear bar doesn't move its tabs down nor take their touches.
        let tf = try XCTUnwrap(tabs).accessibilityFrame
        XCTAssertEqual(tf.minY - top, 16, accuracy: 2, "the tabs start under the grabber: \(tf)")
        let hit = sheet.view.hitTest(sheet.view.convert(CGPoint(x: tf.minX + 20, y: tf.midY), from: nil), with: nil)
        XCTAssertNotNil(hit)
        XCTAssertFalse(hit?.isDescendant(of: bar) ?? true, "the bar doesn't take the tabs' touches")

        let rest = bar.convert(bar.bounds, to: nil).minY
        XCTAssertEqual(rest - top, 20, accuracy: 2, "the bar is below the grabber")
        XCTAssertTrue(try XCTUnwrap(row, "the task row").accessibilityActivate())
        until { nav.viewControllers.count == 2 }
        XCTAssertEqual(nav.viewControllers.count, 2, "the detail was pushed")
        var ys: [CGFloat] = []
        for _ in 0..<20 { ys.append(bar.convert(bar.bounds, to: nil).minY); spin(0.05) }
        t.stream?.yield(Data((["{\"schema\":1,\"block\":\"tasks\",\"source\":\"claude\"}", "{\"task\":{\"id\":\"1\",\"title\":\"First\"}}",
                               "{\"task\":{\"id\":\"2\",\"title\":\"Second\"}}", "{\"done\":true}"].joined(separator: "\n") + "\n").utf8))
        for _ in 0..<10 { spin(0.05); ys.append(bar.convert(bar.bounds, to: nil).minY) }
        XCTAssertFalse(bar.isHidden, "the detail shows its nav bar")
        XCTAssertEqual(Set(ys), [rest], "the bar never moved, through the push and the update: \(ys)")
        t.stream?.finish()
    }
}
