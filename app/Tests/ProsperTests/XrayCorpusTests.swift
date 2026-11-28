import XCTest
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
        let one = [XrayItem(title: "a", detail: "")]
        XCTAssertEqual(XrayTab.shown(meta: nil, lists: [.refs: one, .prompts: one, .tasks: one]), [.prompts, .tasks, .refs],
                       "no Search without xray")
        XCTAssertEqual(XrayTab.shown(meta: nil, lists: [.prompts: []], xray: true), [.search], "Search even with nothing else")
        XCTAssertEqual(XrayTab.shown(meta: nil, lists: [.refs: one], xray: true), [.refs, .search])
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
