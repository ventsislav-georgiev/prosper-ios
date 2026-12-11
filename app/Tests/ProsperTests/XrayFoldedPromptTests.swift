import XCTest
@testable import Prosper

/// #2537 (parity with the Mac's #2527): a prompt sent while the agent was busy is folded into the running turn;
/// dch marks its chapter with `response_from`, the anchor of the chapter whose response holds the answer.
final class XrayFoldedPromptTests: XCTestCase {
    private func chapters(_ rows: [String]) -> Data {
        Data(#"{"schema":1,"session":"api","complete":true,"chapters":[\#(rows.joined(separator: ","))],"refs":[]}"#.utf8)
    }
    private func list(_ rows: [String]) -> [Any] {
        (try? JSONSerialization.jsonObject(with: chapters(rows)) as? [String: Any])?["chapters"] as? [Any] ?? []
    }
    private let first = #"{"anchor":"c1:0","i":1,"title":"Fix the login test","response_from":"c1:120","response":"mid"}"#
    private let second = #"{"anchor":"c1:120","i":2,"title":"And rerun the suite","response":"Done: login fixed"}"#

    func testWithoutResponseFromNothingIsFolded() {
        let a = XrayCorpus.answers(list([#"{"anchor":"c1:0","i":1,"title":"t","response":"r"}"#, second]))
        XCTAssertTrue(a.isEmpty, "a chapter answering for itself has no answered line")
        let d = XrayCorpus.decode(chapters([second]))
        XCTAssertTrue(d?.chapters.first?.answered == nil)
    }

    func testResponseFromDecodesToItsHolderRead() {
        let a = XrayCorpus.answers(list([first, second]))
        XCTAssertEqual(a["c1:0"]?.holderTitle, "And rerun the suite", "the holder is named by its title")
        XCTAssertEqual(a["c1:0"]?.line, #"Answered together with "And rerun the suite""#)
        XCTAssertEqual(a["c1:0"]?.holder, "c1:120", "a read holder can be opened")
        XCTAssertTrue(a["c1:120"] == nil, "the holder answers for itself")
        let d = XrayCorpus.decode(chapters([first, second]))
        XCTAssertEqual(d?.chapters.map(\.title), ["And rerun the suite", "Fix the login test"], "newest first, as before")
        XCTAssertEqual(d?.chapters.last?.answered?.line, #"Answered together with "And rerun the suite""#, "the row carries it")
        XCTAssertTrue(d?.chapters.first?.answered == nil)
    }

    func testOwnCopyStaysAndADroppedCopyComesFromTheHolder() {
        let own = XrayCorpus.answers(list([first, second]))
        XCTAssertEqual(own["c1:0"]?.response, "mid", "dch kept its own copy: it stays")
        let dropped = XrayCorpus.answers(list([#"{"anchor":"c1:0","i":1,"title":"t","response_from":"c1:120"}"#, second]))
        XCTAssertEqual(dropped["c1:0"]?.response, "Done: login fixed", "a dropped copy is the holder's")
        let empty = XrayCorpus.answers(list([#"{"anchor":"c1:0","i":1,"title":"t","response_from":"c1:120","response":""}"#, second]))
        XCTAssertEqual(empty["c1:0"]?.response, "Done: login fixed", "an empty copy is no copy")
    }

    func testAHolderNotReadIsALaterPrompt() {
        let a = XrayCorpus.answers(list([first]))   // the holder is not among the chapters read
        XCTAssertEqual(a["c1:0"]?.line, "Answered together with a later prompt")
        XCTAssertTrue(a["c1:0"]?.holderRead == false && a["c1:0"]?.holder == nil, "nothing to open")
        XCTAssertEqual(a["c1:0"]?.response, "mid")
        let dropped = XrayCorpus.answers(list([#"{"anchor":"c1:0","i":1,"title":"t","response_from":"zz:9"}"#]))
        XCTAssertTrue(dropped["c1:0"]?.response == nil, "no holder, no copy")
        let me = XrayCorpus.answers(list([#"{"anchor":"c1:0","i":1,"title":"t","response_from":"c1:0"}"#]))
        XCTAssertEqual(me["c1:0"]?.line, "Answered together with a later prompt", "a chapter is not its own holder")
    }

    func testABadAnchorIsIgnored() {
        for bad in ["", "a b", "c1:0\\n", "c1/0", String(repeating: "a", count: 129), "c1:0\\u0007"] {
            let a = XrayCorpus.answers(list([#"{"anchor":"c1:0","i":1,"title":"t","response_from":"\#(bad)"}"#, second]))
            XCTAssertTrue(a.isEmpty, "response_from \(bad.debugDescription) is not an anchor")
        }
        let notString = XrayCorpus.answers(list([#"{"anchor":"c1:0","i":1,"title":"t","response_from":7}"#]))
        XCTAssertTrue(notString.isEmpty)
        XCTAssertTrue(XrayCorpus.anchorOK(String(repeating: "a", count: 128)))
        XCTAssertTrue(XrayCorpus.anchorOK("f3a41c:90_x.y-Z"))
    }

    func testALongHolderTitleIsCutAndNoNumberIsShown() {
        let long = String(repeating: "abcdefghij", count: 5)   // 50 characters
        let rows = [first, #"{"anchor":"c1:120","i":2,"title":"\#(long)"}"#]
        let a = XrayCorpus.answers(list(rows))["c1:0"]
        XCTAssertEqual(a?.holderTitle, String(long.prefix(40)) + "…", "cut to 40 characters, then an ellipsis")
        XCTAssertEqual(a?.line, "Answered together with \"\(long.prefix(40))…\"")
        XCTAssertEqual(a?.holder, "c1:120", "the link to the holder's chapter stays")
        XCTAssertFalse(a?.line.contains("#") ?? true, "the phone's rows have no numbers")
        let exact = String(repeating: "x", count: 40)
        let e = XrayCorpus.answers(list([first, #"{"anchor":"c1:120","i":2,"title":"\#(exact)"}"#]))["c1:0"]
        XCTAssertEqual(e?.holderTitle, exact, "40 characters fit whole")
    }

    func testTheHolderTitleIsTheAutoSummaryOrTheLightText() {
        let auto = XrayCorpus.answers(list([first, #"{"anchor":"c1:120","i":2,"title":"raw","auto":true,"summary":"Summed up"}"#]))["c1:0"]
        XCTAssertEqual(auto?.line, #"Answered together with "Summed up""#, "the title the list shows")
        let blank = XrayCorpus.answers(list([first, #"{"anchor":"c1:120","i":2,"response":"r"}"#]))["c1:0"]
        XCTAssertEqual(blank?.holder, "c1:120", "a read holder without a title is still a link")
        XCTAssertEqual(blank?.line, "Answered together with another prompt")
    }

    func testTheRefCardOpensWithAnsweredWhenItsChapterWasRead() {
        let rows = XrayCorpus.lightPrompts(light([
            #"{"anchor":"c1:120","i":2,"text":"And rerun"}"#,
            #"{"anchor":"c1:0","i":1,"text":"Fix it","response_from":"c1:120"}"#])) ?? []
        let a = XrayCorpus.answered(forChapter: "c1:0", in: rows)
        XCTAssertEqual(a?.line, #"Answered together with "And rerun""#, "the ref's chapter is a folded row already read")
        XCTAssertEqual(a?.holder, "c1:120")
        XCTAssertTrue(XrayCorpus.answered(forChapter: "c1:120", in: rows) == nil, "a holder answers for itself")
        XCTAssertTrue(XrayCorpus.answered(forChapter: "zz:9", in: rows) == nil, "not among the rows read: as before, no read")
        XCTAssertTrue(XrayCorpus.answered(forChapter: nil, in: rows) == nil)
        XCTAssertTrue(XrayCorpus.answered(forChapter: "c1:0", in: []) == nil)
    }


    func testTheShownLineAndEntries() {
        let entries = [XrayCorpus.Entry(who: "You", text: "q", mono: false),
                       XrayCorpus.Entry(who: "Reply", text: "mid-turn", mono: false, reply: true),
                       XrayCorpus.Entry(who: "Bash", text: "ls", mono: true)]
        XCTAssertEqual(XrayCorpus.shown(entries, nil).map(\.text), ["q", "mid-turn", "ls"], "a chapter that answers for itself is as read")
        let folded = XrayCorpus.answers(list([first, second]))["c1:0"]
        XCTAssertEqual(XrayCorpus.shown(entries, folded).map(\.text), ["q", "ls"], "a folded prompt never shows mid-turn text")
        XCTAssertFalse(XrayCorpus.shown(entries, folded).contains { $0.reply })
        let parsed = XrayCorpus.chapter(Data(#"{"entries":[{"role":"user","text":"q"},{"role":"assistant","text":"a"},{"role":"tool","text":"t"}]}"#.utf8))
        XCTAssertEqual(parsed?.map(\.reply), [false, true, false], "the chapter read marks the assistant's text")
    }

    private func light(_ rows: [String]) -> Data {
        Data((["{\"block\":\"prompts\"}"] + rows.map { #"{"prompt":\#($0)}"# } + ["{\"done\":true}"]).joined(separator: "\n").utf8)
    }

    func testALightRowWithResponseFromGetsAnAnswered() {
        // newest first, as dch sends them
        let rows = XrayCorpus.lightPrompts(light([
            #"{"anchor":"c1:120","i":2,"text":"And rerun"}"#,
            #"{"anchor":"c1:0","i":1,"text":"Fix it","response_from":"c1:120"}"#]))
        XCTAssertEqual(rows?.map(\.key), ["c1:120", "c1:0"])
        XCTAssertEqual(rows?.last?.answered?.line, #"Answered together with "And rerun""#, "the holder is among the rows read")
        XCTAssertEqual(rows?.last?.answered?.holder, "c1:120")
        XCTAssertTrue(rows?.first?.answered == nil)
        let later = XrayCorpus.lightPrompts(light([#"{"anchor":"c1:0","i":1,"text":"Fix it","response_from":"c9:9"}"#]))
        XCTAssertEqual(later?.first?.answered?.line, "Answered together with a later prompt")
        XCTAssertTrue(later?.first?.answered?.holder == nil)
    }

    func testALightRowWithoutResponseFromOrWithABadOneGetsNone() {
        let rows = XrayCorpus.lightPrompts(light([
            #"{"anchor":"c1:120","i":2,"text":"And rerun"}"#,
            #"{"anchor":"c1:0","i":1,"text":"Fix it"}"#,
            #"{"anchor":"c1:5","i":3,"text":"Bad","response_from":"c1 120"}"#]))
        XCTAssertEqual(rows?.count, 3)
        XCTAssertTrue(rows?.allSatisfy { $0.answered == nil } == true, "no field, or a bad anchor: as before")
    }

    func testOpeningAChapterIsOneReadOnly() async {
        let f = Fake()
        f.reply = (Data(#"{"entries":[]}"#.utf8), 0)
        _ = await XrayCorpus.loadChapter(name: "api", anchor: "c1:0", over: f)
        let asked = await f.askedNow()
        XCTAssertEqual(asked, [["--xray", "api", "--chapter", "c1:0", "--json"]], "no corpus read on the open path")
    }

    private final class Fake: SessionTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [[String]] = []
        var reply: (Data, Int) = (Data(), 0)
        func askedNow() async -> [[String]] { lock.lock(); defer { lock.unlock() }; return asked }
        func listSessions() async throws -> [DchSession] { [] }
        func attach(name: String, cols: Int, rows: Int) async throws -> TerminalStream { throw TransportError.notConnected }
        func create(name: String?, command: [String], cols: Int, rows: Int, group: String?) async throws -> TerminalStream { throw TransportError.notConnected }
        func kill(name: String) async throws {}
        func rename(name: String, alias: String?) async throws {}
        func ctl(argv: [String]) async throws -> (stdout: Data, exit: Int) {
            lock.lock(); asked.append(argv); lock.unlock()
            return reply
        }
    }
}
