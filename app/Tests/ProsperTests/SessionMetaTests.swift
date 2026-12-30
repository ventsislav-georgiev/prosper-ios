import XCTest
import SwiftUI
@testable import Prosper

/// The list row's PRs (the Mac's `meta`), decoded and drawn like Agent Island.
final class SessionMetaTests: XCTestCase {

    private func meta(_ json: String) -> SessionMeta? {
        SessionMeta(json: try! JSONSerialization.jsonObject(with: Data(json.utf8)))
    }

    private func pr(_ repo: String, _ num: Int?) -> SessionMeta.PR {
        .init(url: nil, repo: repo, num: num, title: "")
    }

    func testDecodeFull() {
        let m = meta(#"{"prs":{"open":[{"url":"https://github.com/o/prosper/pull/12","repo":"o/prosper","num":12,"title":"Fix it"}],"merged":4}}"#)
        XCTAssertEqual(m, SessionMeta(open: [.init(url: URL(string: "https://github.com/o/prosper/pull/12"),
                                                   repo: "o/prosper", num: 12, title: "Fix it")], merged: 4))
    }

    private func firstPR(_ fields: String) -> SessionMeta.PR? {
        meta(#"{"prs":{"open":[{"repo":"o/r","num":1,"title":"T",\#(fields)}]}}"#)?.open.first
    }

    func testStatusBadgesAll() {
        let p = firstPR(#""ci":"fail","review":"changes_requested","threads":2,"draft":true,"mergeable":"conflict","autoMerge":true"#)!
        XCTAssertEqual(p.badges, [.ci(.fail), .review(.changes_requested), .threads(2), .conflict, .draft, .autoMerge])
        XCTAssertEqual(p.statusWords, "CI failing, changes requested, 2 unresolved threads, merge conflict, draft, auto-merge on")
        XCTAssertEqual(firstPR(#""ci":"pass","review":"approved","threads":1"#)!.statusWords, "CI passing, approved, 1 unresolved thread")
    }

    /// #2269: approvals and comments sit around threads (Mac order); 0, junk and absent draw nothing.
    func testApprovalAndCommentBadges() {
        let p = firstPR(#""ci":"pass","review":"approved","approvals":2,"threads":2,"comments":1,"conflict":false"#)!
        XCTAssertEqual(p.badges, [.ci(.pass), .review(.approved), .approvals(2), .threads(2), .comments(1)])
        XCTAssertEqual(p.statusWords, "CI passing, approved, 2 approvals, 2 unresolved threads, 1 comment")
        XCTAssertEqual(firstPR(#""approvals":1"#)!.statusWords, "1 approval")
        for f in [#""approvals":0,"comments":0"#, #""approvals":-1"#, #""comments":"5""#, #""approvals":1.5"#, #""comments":true"#] {
            XCTAssertEqual(firstPR(f)?.badges, [], f)
        }
    }

    /// #2315: menu display glue: no break inside a login or owner/repo#N; the copied string stays plain.
    func testUnbroken() {
        XCTAssertEqual(SessionMeta.unbroken("qa-fake/qa2299#51"), "qa\u{2011}fake/\u{2060}qa2299\u{2060}#51")
        XCTAssertEqual(SessionMeta.unbroken("alice"), "alice")
    }

    /// #2299: the Mac relay's keys (prosper #2300) as it sends them: every status key, threads 0 (known, no badge),
    /// approvers and prs.checked.
    func testRelayStatusKeys() {
        let now: TimeInterval = 1_800_000_000
        let json = #"{"prs":{"open_total":2,"merged":3,"checked":1799999400,"open":[{"url":"https://github.com/o/r/pull/7","repo":"o/r","num":7,"title":"Add it","ci":"pending","review":"required","threads":0,"approvals":2,"approvers":["alice","bob"],"comments":4,"threads_total":3,"draft":true,"autoMerge":true,"mergeable":"conflict"},{"url":"https://github.com/o/r/pull/8","repo":"o/r","num":8,"title":"Fix it","ci":"pass","review":"approved","threads":1}]}}"#
        let m = SessionMeta(json: try! JSONSerialization.jsonObject(with: Data(json.utf8)), now: now)!
        XCTAssertEqual(m.checked, 1_799_999_400)
        XCTAssertEqual(m.openCount, 2)
        XCTAssertEqual(m.open[0].badges, [.ci(.pending), .review(.required), .approvals(2), .comments(4), .conflict, .draft, .autoMerge])
        XCTAssertEqual(m.open[0].approvers, ["alice", "bob"])
        XCTAssertEqual(m.open[0].approversText, "2 approvals: alice, bob")
        XCTAssertEqual(m.open[0].approversHeading, "2 approvals")
        XCTAssertNil(m.open[1].approversHeading)
        XCTAssertEqual(m.open[1].badges, [.ci(.pass), .review(.approved), .threads(1)])
        XCTAssertNil(m.open[1].approversText)
        XCTAssertEqual(m.statusAge(now: now)?.short, "10m")
        XCTAssertEqual(m.statusAge(now: now)?.spoken, "10 minutes ago")
    }

    /// #2299 (Mac #2229): a whole number in 0...now + 1 h only; anything else is nil and leaves the PRs alone.
    func testCheckedIsStrict() {
        let now: TimeInterval = 1_800_000_000
        func checked(_ v: String) -> Int?? {
            let json = #"{"prs":{"checked":"# + v + #","open":[{"repo":"o/r","num":1,"title":"T"}]}}"#
            return SessionMeta(json: try! JSONSerialization.jsonObject(with: Data(json.utf8)), now: now).map(\.checked)
        }
        XCTAssertEqual(checked("0"), .some(0))
        XCTAssertEqual(checked("1800003600"), .some(1_800_003_600), "an hour ahead: kept")
        for bad in ["true", "\"1799999400\"", "1799999400.5", "-1", "1800003601", "1e30", "null", "{}"] {
            XCTAssertEqual(checked(bad), .some(nil), bad)
        }
        XCTAssertNil(meta(#"{"prs":{"merged":1}}"#)?.checked, "an older Mac")
    }

    /// #2299 (Mac #2229): past 5 minutes only; minutes, hours, days floored, as the Mac's age.
    func testStatusAge() {
        let now: TimeInterval = 1_800_000_000
        func age(_ ago: Int?) -> String? { SessionMeta(checked: ago.map { Int(now) - $0 }).statusAge(now: now).map { "\($0.short)|\($0.spoken)" } }
        XCTAssertNil(age(nil))
        XCTAssertNil(age(240))
        XCTAssertNil(age(300), "exactly 5 minutes: fresh")
        XCTAssertNil(age(-60), "a little ahead")
        XCTAssertEqual(age(301), "5m|5 minutes ago")
        XCTAssertEqual(age(7200), "2h|2 hours ago")
        XCTAssertEqual(age(3600), "1h|1 hour ago")
        XCTAssertEqual(age(90_000), "1d|1 day ago")
        XCTAssertEqual([SessionMeta.PR.Badge.ci(.fail), .review(.approved), .approvals(1), .threads(1), .comments(1), .conflict, .draft, .autoMerge]
            .filter(SessionMeta.PR.fromStatus), [.ci(.fail), .review(.approved)])
    }

    /// #2299 (Mac #2289): logins re-checked; junk entries dropped, at most 20; a non-array is none.
    func testApproversAreLogins() {
        XCTAssertEqual(SessionMeta.logins(["alice", "bob-2", "", "x y", "<b>", 5, String(repeating: "a", count: 40)]), ["alice", "bob-2"])
        // #2320: each row below is red on the old [A-Za-z0-9-]-only line where noted.
        XCTAssertEqual(SessionMeta.logins(["renovate[bot]", "octo-alice"]), ["renovate[bot]", "octo-alice"], "red on old: [ and ] rejected")
        XCTAssertEqual(SessionMeta.logins(["[bot]", "-a", "a-", "a--b", "a[bot]x"]), [], "old line kept -a, a-, a--b")
        XCTAssertEqual(SessionMeta.logins((0..<25).map { "u\($0)" }).count, 20)
        XCTAssertEqual(SessionMeta.logins("alice"), [])
        XCTAssertNil(firstPR(#""approvers":["alice"]"#)?.approversText, "no approvals count: no list")
    }

    /// #2299 (Mac #2051): the row menu copies the whole repo#N, never the chip cut to 18; no number or odd repo: no item.
    func testCopyText() {
        let p = pr("alice/a-very-long-repository-name", 12)
        XCTAssertEqual(p.copyText, "alice/a-very-long-repository-name#12")
        XCTAssertEqual(p.chip(maxRepo: SessionMeta.maxRepo), "a-very-long-repos…#12")
        XCTAssertEqual(pr("r", 3).copyText, "r#3")
        XCTAssertNil(pr("o/r", nil).copyText)
        for bad in ["o/r/x", "o r", "/r", "o/..", "é/r"] { XCTAssertNil(pr(bad, 1).copyText, bad) }
    }

    func testStatusBadgesNone() {
        let p = firstPR(#""url":"https://github.com/o/r/pull/1""#)!
        XCTAssertEqual(p.badges, [])
        XCTAssertEqual(p.statusWords, "")
    }

    func testStatusBadgesJunkKeepsRow() {
        for f in [#""ci":"weird""#, #""review":"x""#, #""threads":true"#, #""threads":-1"#, #""threads":0"#, #""threads":"3""#,
                  #""draft":1"#, #""draft":"true""#, #""draft":false"#, #""autoMerge":false"#, #""autoMerge":1"#, #""mergeable":"ok""#] {
            let p = firstPR(f)
            XCTAssertEqual(p?.title, "T", f)
            XCTAssertEqual(p?.badges, [], f)
        }
    }

    /// Absent or non-object meta is nil, so the row draws as before.
    func testDecodeAbsent() {
        XCTAssertNil(SessionMeta(json: nil))
        XCTAssertNil(SessionMeta(json: "x"))
        XCTAssertNil(SessionMeta(json: [1]))
    }

    func testDecodePartial() {
        let m = meta(#"{"prs":{"open":[{"repo":"o/r","url":"https://github.com/o/r/pull/1"}]}}"#)!
        XCTAssertNil(m.merged)
        XCTAssertEqual(m.open, [.init(url: URL(string: "https://github.com/o/r/pull/1"), repo: "o/r", num: nil, title: "")])
    }

    /// Wrong types and negative numbers drop only that field (or that PR); a meta left with nothing is nil.
    func testDecodeGarbage() {
        let m = meta(#"{"tasks":{"done":"3","total":-1,"in_progress":true,"queued":1.5},"prs":{"open":[1,"x",{"url":5,"repo":"o/r","num":-7,"title":["t"]},{"num":3},{"repo":"o/q","num":3,"url":"http://github.com/o/q/pull/3"},{"repo":"o/z","url":"https://evil.example/o/z/pull/1"}],"merged":"many"}}"#)!
        XCTAssertEqual(m, SessionMeta(open: [pr("o/r", nil), pr("o/q", 3), pr("o/z", nil)]))
        XCTAssertNil(meta(#"{"tasks":[],"prs":{"open":{"url":"x"},"merged":-2}}"#))
    }

    /// #763: the phone draws no tasks; a Mac that still sends them changes nothing.
    func testTasksKeyIgnored() {
        XCTAssertEqual(meta(#"{"tasks":{"done":3,"total":7,"in_progress":1,"queued":2},"prs":{"merged":4}}"#),
                       SessionMeta(merged: 4))
        XCTAssertNil(meta(#"{"tasks":{"done":3,"total":7,"in_progress":1,"queued":2}}"#), "tasks alone draw nothing")
        XCTAssertNil(meta(#"{"tasks":"junk"}"#))
    }

    /// A meta with nothing to draw is nil, so the row gains no empty gap.
    func testNothingToShowIsNil() {
        for j in [#"{}"#, #"{"tasks":{"done":0,"total":0}}"#] {
            XCTAssertNil(meta(j), j)
        }
        XCTAssertNotNil(meta(#"{"prs":{"open":[],"merged":4}}"#))
    }

    /// #2243: `prs: {open: []}` is a known-empty list (a marker, nothing to draw); no prs key stays unknown (nil).
    func testKnownEmptyPRList() {
        for j in [#"{"prs":{"open":[]}}"#, #"{"prs":{"open":[],"merged":0}}"#] {
            let m = try! XCTUnwrap(meta(j), j)
            XCTAssertTrue(m.knownEmpty)
            XCTAssertEqual(m.openCount, 0)
            XCTAssertEqual(m.detailLines(RowDetails()), [SessionMeta.DetailLine()], "the row draws nothing")
        }
        XCTAssertNil(meta(#"{}"#)); XCTAssertNil(meta(#"{"prs":{}}"#))
        let m = try! XCTUnwrap(meta(#"{"prs":{"open":[],"merged":4}}"#))
        XCTAssertFalse(m.knownEmpty)
        XCTAssertEqual(m, SessionMeta(merged: 4))
    }

    /// A whole list row with meta keeps the row; a row without keeps meta nil.
    func testListRowMeta() {
        let rows = try! JSONSerialization.jsonObject(with: Data(#"[{"name":"a","state":"idle","meta":{"prs":{"open":[],"merged":4}},"meta_epoch":1784995200},{"name":"b","meta":7}]"#.utf8)) as! [[String: Any]]
        XCTAssertEqual(SessionMeta(json: rows[0]["meta"])?.merged, 4)
        XCTAssertNil(SessionMeta(json: rows[1]["meta"]))
    }

    func testTitleIsOnePlainLine() {
        XCTAssertEqual(SessionMeta.plain("a\nb\r\u{202E}c\u{2066}d\u{2069}"), "a b cd")
        XCTAssertEqual(SessionMeta.plain("\u{202A}\u{202B}\u{202C}\u{202D}\u{2067}\u{2068}x"), "x", "bidi overrides and isolates go")
        XCTAssertEqual(SessionMeta.plain("a\u{0}b\u{1B}c\u{7F}\u{9B}d"), "abcd", "controls, U+0000 included, go")
        XCTAssertEqual(SessionMeta.plain("line4\ttab"), "line4 tab", "a tab is a space")
        let m = meta(#"{"prs":{"open":[{"repo":"o/r","num":1,"title":"x\u0000y\n\u202Ez"}]}}"#)!
        XCTAssertEqual(m.open.first?.title, "xy z", "decoded titles are cleaned")
        XCTAssertEqual(SessionMeta.plain("👨‍👩‍👧 ok"), "👨‍👩‍👧 ok", "ZWJ is not a bidi control")
        XCTAssertEqual(SessionMeta.plain(String(repeating: "x", count: 300)).count, 200)
    }

    func testCountCap() {
        XCTAssertEqual(SessionMeta.count(99_999), "99999")
        XCTAssertEqual(SessionMeta.count(100_000), "99999+")
        XCTAssertEqual(SessionMeta.words(1_000_000, "merged pull request"), "99999+ merged pull requests")
        XCTAssertEqual(meta("{\"prs\":{\"merged\":\(Int.max)}}")?.detailLines(RowDetails()).first?.merged, Int.max, "drawn capped")
    }

    func testOpenTotal() {
        func total(_ v: String) -> Int?? { meta(#"{"prs":{"merged":1,"open_total":"# + v + "}}").map(\.openTotal) }
        XCTAssertEqual(total("120"), .some(120))
        XCTAssertEqual(total("0"), .some(0))
        XCTAssertEqual(total("-1"), .some(nil))
        XCTAssertEqual(total("\"5\""), .some(nil))
        XCTAssertEqual(meta(#"{"prs":{"merged":1}}"#)?.openTotal, nil)
        XCTAssertNotNil(meta(#"{"prs":{"open_total":3}}"#), "a total alone is something to show")
        XCTAssertEqual(SessionMeta(open: [pr("o/a", 1), pr("o/a", 2)], openTotal: 1).openCount, 2)
        XCTAssertEqual(SessionMeta(open: [pr("o/a", 1)], openTotal: 120).openCount, 120)
        XCTAssertEqual(SessionMeta(open: [pr("o/a", 1)]).openCount, 1)
        let m = SessionMeta(open: [pr("o/a", 1), pr("o/a", 2), pr("o/a", 3)], openTotal: 120)
        XCTAssertEqual(m.detailLines(RowDetails()).first?.more, 117)
        XCTAssertEqual(m.detailLines(RowDetails()).first?.open, 120)
        XCTAssertEqual(DchSession(name: "a", alias: nil, meta: m).rowAccessibility(RowDetails()), "a, 120 open pull requests")
    }

    func testChipsMoreAndMerged() {
        XCTAssertEqual(pr("o/prosper", 12).chip, "prosper#12")
        XCTAssertEqual(pr("o/prosper", nil).chip, "prosper")
        XCTAssertEqual(pr("o/averyverylongrepo", 1).chip, "averyverylongrepo#1", "full label unless cut")
        XCTAssertEqual(pr("o/averyverylongrepo", 1).chip(maxRepo: SessionMeta.maxRepo), "averyverylongrepo#1", "17 fits")
        XCTAssertEqual(pr("o/eighteencharsrepo1", 1).chip(maxRepo: SessionMeta.maxRepo), "eighteencharsrepo1#1", "18 fits")
        XCTAssertEqual(pr("o/nineteencharsrepo12", 1).chip(maxRepo: SessionMeta.maxRepo), "nineteencharsrepo…#1", "19 cut to 18")
    }

    /// #1518: the Mac's count words, singular at 1.
    func testCountWords() {
        XCTAssertEqual(SessionMeta.words(2, "agent"), "2 agents")
        XCTAssertEqual(SessionMeta.words(1, "agent"), "1 agent")
        XCTAssertEqual(SessionMeta.words(75, "merged pull request"), "75 merged pull requests")
        XCTAssertEqual(SessionMeta.words(1, "open pull request"), "1 open pull request")
    }

    /// Junk entries never hide valid PRs behind the cap, and the cap still holds.
    func testCapAfterFilter() {
        let valid = { (n: Int) in #"{"repo":"o/r","num":\#(n)}"# }
        let junk = Array(repeating: "1", count: 50) + (1...3).map(valid)
        XCTAssertEqual(meta(#"{"prs":{"open":["# + junk.joined(separator: ",") + "]}}")?.open.count, 3)
        XCTAssertEqual(meta(#"{"prs":{"open":["# + (1...60).map(valid).joined(separator: ",") + "]}}")?.open.count, 50)
    }

    func testEmptyRepoDroppedAndRepoCleaned() {
        let m = meta(#"{"prs":{"open":[{"repo":"","num":1},{"repo":"o/\u202Eab\u0000c\nd","num":2}]}}"#)!
        XCTAssertEqual(m.open.map(\.repo), ["o/abc d"])
    }

    /// A num too big for a chip is dropped like any other bad num.
    func testHugeNumIsNil() {
        XCTAssertEqual(meta(#"{"prs":{"open":[{"repo":"o/r","num":9999999}]}}"#)?.open.first?.num, 9_999_999)
        XCTAssertNil(meta("{\"prs\":{\"open\":[{\"repo\":\"o/r\",\"num\":\(Int.max)}]}}")!.open.first!.num)
    }

    // MARK: - Row details (#533)

    private let full = SessionMeta(open: [.init(url: nil, repo: "o/repo", num: 12, title: "")], merged: 75)

    private func with(_ change: (inout RowDetails) -> Void) -> RowDetails {
        var d = RowDetails(); change(&d); return d
    }

    /// #1518: the Mac's Row details defaults: State, Agents, Merged and Open PRs all on.
    func testRowDetailsDefaults() {
        XCTAssertEqual(RowDetails(), RowDetails(state: true, agents: true, openPRs: true, merged: true))
        XCTAssertEqual(RowDetails(), RowDetails(model: true, effort: true, age: true), "#1532: Model, Effort and Age on too")
    }

    private typealias Line = SessionMeta.DetailLine

    /// #1518: line 2 folds in the Mac's order: 3, 2, 1 chips with "+N" for the rest, then the
    /// open count alone, then merged alone, then nothing (the state word, outside, stays).
    func testDetailLinesFoldOrder() {
        let long = "o/" + String(repeating: "r", count: 20), cut = String(repeating: "r", count: 17) + "…#2"
        let m = SessionMeta(open: [pr("o/a", 1), pr(long, 2), pr("o/c", 3), pr("o/d", 4), pr("o/e", 5)], merged: 7)
        XCTAssertEqual(m.detailLines(RowDetails()), [
            Line(merged: 7, open: 5, chips: ["a#1", cut, "c#3"], more: 2),
            Line(merged: 7, open: 5, chips: ["a#1", cut], more: 3),
            Line(merged: 7, open: 5, chips: ["a#1"], more: 4),
            Line(merged: 7, open: 5),
            Line(merged: 7),
            Line(),
        ])
        XCTAssertEqual(SessionMeta(open: [pr("o/a", 1)]).detailLines(RowDetails()),
                       [Line(open: 1, chips: ["#1"]), Line(open: 1), Line()], "no +N when every PR has a chip")
        XCTAssertEqual(SessionMeta(merged: 4).detailLines(RowDetails()), [Line(merged: 4), Line()])
    }

    /// #1530: chips read "#N" when all open PRs share a repo, "repo#N" across several; the
    /// menu label, row action and VoiceOver text keep "repo#N" either way.
    func testChipRepoOnlyAcrossRepos() {
        let one = SessionMeta(open: [pr("o/a", 1), pr("o/a", 2)])
        XCTAssertEqual(one.detailLines(RowDetails()).first?.chips, ["#1", "#2"])
        let two = SessionMeta(open: [pr("o/a", 1), pr("o/b", 2)])
        XCTAssertEqual(two.detailLines(RowDetails()).first?.chips, ["a#1", "b#2"])
        let u = URL(string: "https://github.com/o/a/pull/1")!
        let m = SessionMeta(open: [.init(url: u, repo: "o/a", num: 1, title: ""), pr("o/a", 2)])
        let sess = DchSession(name: "x", alias: nil, meta: m)
        XCTAssertEqual(sess.rowActions(ops: [], busy: true), [.rename, .openPR(chip: "a#1", url: u)], "menu and VoiceOver action keep the repo")
        XCTAssertEqual(sess.rowAccessibility(RowDetails()), "x, 2 open pull requests")
    }

    /// #1518: a count shows only above 0; a hidden detail drops out of every fold.
    func testDetailLinesCountsAndToggles() {
        XCTAssertEqual(SessionMeta(open: [], merged: 0).detailLines(RowDetails()), [Line()], "zero merged: no group")
        XCTAssertEqual(full.detailLines(with { $0.openPRs = false }), [Line(merged: 75), Line()])
        XCTAssertEqual(full.detailLines(with { $0.merged = false }),
                       [Line(open: 1, chips: ["#12"]), Line(open: 1), Line()])
        XCTAssertEqual(full.detailLines(with { $0.openPRs = false; $0.merged = false }), [Line()])
    }

    /// #1518: each fold is narrower than the one before, so as the row narrows ViewThatFits
    /// drops the chips one by one, then the open count, then merged, never skipping back.
    @MainActor func testEachFoldIsNarrower() {
        let m = SessionMeta(open: (1...5).map { pr("o/sample-app", $0) }, merged: 135)
        let widths = m.detailLines(RowDetails()).map {
            UIHostingController(rootView: SessionRow.detailLine($0).font(.footnote)).sizeThatFits(in: CGSize(width: 1000, height: 100)).width
        }
        XCTAssertEqual(widths.count, 6)
        for i in 1..<widths.count { XCTAssertLessThan(widths[i], widths[i - 1], "fold \(i)") }
    }

    /// #1518: the Mac's state mark and words.
    func testStateMarkAndWord() {
        XCTAssertEqual(SessionStateStyle.allCases.map { SessionRow.mark($0) }, ["\u{2733}\u{FE0E}", "!", "\u{25CF}", "\u{25CF}"])
        XCTAssertEqual(SessionRow.mark(nil), "\u{25CB}", "no state: ○")
        XCTAssertEqual(SessionStateStyle.allCases.map(\.label), ["Working", "Needs input", "Idle", "Done"])
        // The Live Activity's line keeps its own "+N agents" wording.
        XCTAssertEqual(SessionStateStyle.agents(1), "+1 agent")
        XCTAssertNil(SessionStateStyle.agents(0))
    }

    /// #1518: the row's touch actions: Rename, Restart on `.restart`, Stop, then Open for each
    /// linked PR; a running verb leaves Rename and the PRs.
    func testRowActions() {
        let u = URL(string: "https://github.com/o/repo/pull/12")!
        let meta = SessionMeta(open: [.init(url: u, repo: "o/repo", num: 12, title: ""), pr("o/nolink", 3)])
        let s = DchSession(name: "a", alias: nil, meta: meta)
        XCTAssertEqual(s.rowActions(ops: [.restart, .stop], busy: false),
                       [.rename, .restart, .stop, .openPR(chip: "repo#12", url: u)])
        XCTAssertEqual(s.rowActions(ops: [], busy: false), [.rename, .stop, .openPR(chip: "repo#12", url: u)], "no restart verb")
        XCTAssertEqual(s.rowActions(ops: [.restart], busy: true), [.rename, .openPR(chip: "repo#12", url: u)])
        XCTAssertEqual(DchSession(name: "b", alias: nil).rowActions(ops: [.restart], busy: false), [.rename, .restart, .stop])
    }

    /// QA at accessibility sizes: the fixed agents chip squeezed the title to "…" and
    /// pushed the row past the screen edge.
    @MainActor func testRowFitsAtAccessibilitySizes() {
        let store = UserDefaults(suiteName: "SessionMetaTests.row")!
        store.removePersistentDomain(forName: "SessionMetaTests.row")   // the default toggles
        func size(_ s: DchSession, _ t: DynamicTypeSize, _ w: CGFloat) -> CGSize {
            UIHostingController(rootView: SessionRow(session: s).environment(\.dynamicTypeSize, t).defaultAppStorage(store))
                .sizeThatFits(in: CGSize(width: w, height: .greatestFiniteMagnitude))
        }
        let meta = SessionMeta(open: [pr("o/sample-codebase1", 370)] + (1...5).map { pr("o/r", $0) }, merged: 100_000)
        let row = DchSession(name: "sample-1", alias: "A very long alias for this row", state: "blocked", agents: 12, meta: meta)
        var lone = row; lone.agents = 0
        var short = row; short.alias = "x"
        for (t, w) in [(DynamicTypeSize.accessibility1, 300.0), (.accessibility5, 300), (.accessibility5, 200)] {
            XCTAssertLessThanOrEqual(size(row, t, w).width, w + 0.5, "\(t) at \(w): nothing pushes the row wider")   // ⅓ pt rounding
            XCTAssertGreaterThan(size(row, t, w).height, size(lone, t, w).height, "\(t): the agents chip has its own line")
            XCTAssertGreaterThan(size(row, t, w).height, size(short, t, w).height, "\(t): the title wraps, not cut to …")
        }
        XCTAssertEqual(size(row, .large, 300).height, size(lone, .large, 300).height, "below them the chip sits by the title")
    }

    /// #1532 QA: at AX-XXXL "Opus 4.7" and "xhigh" ran past the row's right edge and pushed the
    /// state mark past its left one. Laid out at a row's width, every drawn layer stays inside it.
    @MainActor func testBadgesFitAtTheLargestSize() {
        let store = UserDefaults(suiteName: "SessionMetaTests.axBadges")!
        store.removePersistentDomain(forName: "SessionMetaTests.axBadges")   // the default toggles
        let s = DchSession(name: "a", alias: "qa1532-a-rather-long-session-name", state: "idle", agents: 2,
                           model: "Opus 4.7", effort: "xhigh", activity: 60)
        for w in [330.0, 300, 200] as [CGFloat] {
            let host = UIHostingController(rootView: SessionRow(session: s).environment(\.dynamicTypeSize, .accessibility5).defaultAppStorage(store))
            let size = host.sizeThatFits(in: CGSize(width: w, height: .greatestFiniteMagnitude))
            XCTAssertLessThanOrEqual(size.width, w + 0.5, "\(w): the content fits the row")
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: w, height: size.height))
            window.rootViewController = host
            window.isHidden = false
            host.view.frame = window.bounds
            host.view.layoutIfNeeded()
            func drawn(_ l: CALayer) -> [CGRect] {
                (l.sublayers ?? []).flatMap { c in c.sublayers?.isEmpty == false ? drawn(c) : [c.convert(c.bounds, to: host.view.layer)] }
            }
            let frames = drawn(host.view.layer).filter { $0.width > 0 && $0.height > 0 }
            XCTAssertFalse(frames.isEmpty)
            XCTAssertGreaterThanOrEqual(frames.map(\.minX).min() ?? -1, -0.5, "\(w): the state mark starts inside the row")
            XCTAssertLessThanOrEqual(frames.map(\.maxX).max() ?? .infinity, w + 0.5, "\(w): no pill past the right edge")
            window.isHidden = true
        }
    }

    /// #1575: at a normal size the model and effort pills end at the row's right edge, where the age ends on line 2.
    @MainActor func testBadgesAlignWithTheAge() {
        let store = UserDefaults(suiteName: "SessionMetaTests.alignBadges")!
        store.removePersistentDomain(forName: "SessionMetaTests.alignBadges")
        let s = DchSession(name: "a", alias: "Docs", state: "idle", model: "Opus 4.7", effort: "high", activity: 60)
        let host = UIHostingController(rootView: SessionRow(session: s).environment(\.dynamicTypeSize, .large).defaultAppStorage(store))
        let size = host.sizeThatFits(in: CGSize(width: 390, height: CGFloat.greatestFiniteMagnitude))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: size.height))
        window.rootViewController = host
        window.isHidden = false
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        func drawn(_ l: CALayer) -> [CGRect] {
            (l.sublayers ?? []).flatMap { c in c.sublayers?.isEmpty == false ? drawn(c) : [c.convert(c.bounds, to: host.view.layer)] }
        }
        let frames = drawn(host.view.layer).filter { $0.width > 0 && $0.height > 0 }
        let mid = (frames.map(\.midY).min()! + frames.map(\.midY).max()!) / 2   // between line 1 and line 2
        let pills = try! XCTUnwrap(frames.filter { $0.midY < mid }.map(\.maxX).max())
        let age = try! XCTUnwrap(frames.filter { $0.midY > mid }.map(\.maxX).max())
        XCTAssertEqual(age, 390, accuracy: 1, "the age ends at the row's right edge")
        XCTAssertEqual(pills, age, accuracy: 1, "the pills end where the age ends")
        window.isHidden = true
    }

    /// #1551 QA: at AX-XXXL (and xxxLarge) the state mark's right side was cut flat: its column was narrower
    /// than the glyph. Every mark draws at least its own width, and the titles still line up.
    @MainActor func testStateMarkDrawsWholeAtEverySize() {
        let store = UserDefaults(suiteName: "SessionMetaTests.mark")!
        store.removePersistentDomain(forName: "SessionMetaTests.mark")
        let states: [String?] = SessionStateStyle.allCases.map(\.rawValue) + [nil]
        for t in [DynamicTypeSize.large, .xxxLarge, .accessibility1, .accessibility5] {
            var titleX: Set<CGFloat> = []
            // #2155: an agent's mark keeps the same column: Claude's ✻, Codex's </> fitted to ✻'s box.
            let rows: [(String?, String?)] = states.map { ($0, nil) } + [("idle", "claude"), ("working", "codex"), ("done", "codex")]
            for (st, agent) in rows {
                let mark = agent == nil ? SessionRow.mark(SessionStateStyle(st)) : SessionRow.claudeRest
                let glyph = UIHostingController(rootView: Text(verbatim: mark).font(.subheadline.bold())
                    .environment(\.dynamicTypeSize, t)).sizeThatFits(in: CGSize(width: 1000, height: 1000)).width
                let host = UIHostingController(rootView: SessionRow(session: DchSession(name: "a", alias: "Docs", state: st, agent: agent))
                    .environment(\.dynamicTypeSize, t).defaultAppStorage(store))
                let size = host.sizeThatFits(in: CGSize(width: 390, height: CGFloat.greatestFiniteMagnitude))
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: size.height))
                window.rootViewController = host
                window.isHidden = false
                host.view.frame = window.bounds
                host.view.layoutIfNeeded()
                func drawn(_ l: CALayer) -> [CGRect] {
                    (l.sublayers ?? []).flatMap { c in c.sublayers?.isEmpty == false ? drawn(c) : [c.convert(c.bounds, to: host.view.layer)] }
                }
                let frames = drawn(host.view.layer).filter { $0.width > 0 && $0.height > 0 }.sorted { $0.minX < $1.minX }
                let markFrame = try! XCTUnwrap(frames.first)
                XCTAssertGreaterThanOrEqual(markFrame.width, glyph - 0.5, "\(t) \(mark): the mark is drawn whole")
                let title = try! XCTUnwrap(frames.first { $0.minX > markFrame.minX + 0.5 })
                XCTAssertGreaterThanOrEqual(title.minX, markFrame.maxX - 0.5, "\(t) \(mark): the title clears the mark")
                // The column (the title's x less the 10 pt spacing) holds the mark; ✳'s ink runs past its advance at any size.
                XCTAssertGreaterThanOrEqual(title.minX - 10, glyph - 0.5, "\(t) \(mark): the column is as wide as the mark")
                titleX.insert((title.minX * 2).rounded() / 2)
                window.isHidden = true
            }
            XCTAssertEqual(titleX.count, 1, "\(t): the titles line up across states: \(titleX)")
            if t == .large { XCTAssertEqual(titleX, [24], "the default size keeps its 14 pt column") }
        }
    }

    /// VoiceOver reads the title and state, then only what is toggled on, in the Mac's words.
    func testRowAccessibilityFollowsToggles() {
        let s = DchSession(name: "sec-1", alias: "Docs", state: "working", agents: 4, meta: full)
        XCTAssertEqual(s.rowAccessibility(RowDetails()),
                       "Docs, Working, 4 agents, 75 merged pull requests, 1 open pull request")
        XCTAssertEqual(s.rowAccessibility(RowDetails(agents: false, openPRs: false, merged: false)), "Docs, Working",
                       "no dch name under the alias")
        XCTAssertEqual(s.rowAccessibility(with { $0.agents = false }),
                       "Docs, Working, 75 merged pull requests, 1 open pull request")
        XCTAssertEqual(DchSession(name: "a", alias: nil, agents: 1).rowAccessibility(RowDetails()), "a, 1 agent")
        var sh = DchSession(name: "a", alias: nil, agents: 1)
        XCTAssertEqual(sh.rowAccessibility(RowDetails()), "a, 1 agent")
        sh.shells = 0
        XCTAssertEqual(sh.rowAccessibility(RowDetails()), "a, 1 agent")
        sh.shells = 2
        XCTAssertEqual(sh.rowAccessibility(RowDetails()), "a, 1 agent, 2 running shells")
        XCTAssertEqual(sh.rowAccessibility(RowDetails(agents: false)), "a")
        sh.questions = 0
        XCTAssertEqual(sh.rowAccessibility(RowDetails()), "a, 1 agent, 2 running shells")
        sh.questions = 3
        XCTAssertEqual(sh.rowAccessibility(RowDetails()), "a, 1 agent, 2 running shells, 3 open questions")
        XCTAssertEqual(sh.rowAccessibility(RowDetails(agents: false)), "a")
    }

    /// #1518: each toggle hides its piece and frees its room; all off leaves the title (and
    /// the mark) on one line.
    @MainActor func testTogglesHideTheirPieces() {
        let store = UserDefaults(suiteName: "SessionMetaTests.toggles")!
        defer { store.removePersistentDomain(forName: "SessionMetaTests.toggles") }
        func height(_ s: DchSession) -> CGFloat {
            UIHostingController(rootView: SessionRow(session: s).defaultAppStorage(store))
                .sizeThatFits(in: CGSize(width: 390, height: 2000)).height
        }
        let row = DchSession(name: "a", alias: "Docs", state: "working", agents: 2, meta: full)
        let bare = DchSession(name: "a", alias: "Docs")
        let two = height(row)
        XCTAssertGreaterThan(two, height(bare), "two lines with details, one without")
        store.set(false, forKey: RowDetails.Key.state)
        // #1530: caption chips are a point shorter than the footnote state word.
        XCTAssertGreaterThan(height(row), height(bare), "the counts keep line 2")
        for k in [RowDetails.Key.openPRs, RowDetails.Key.merged] { store.set(false, forKey: k) }
        XCTAssertEqual(height(row), height(bare), "all off: the title alone")
        func ideal() -> CGFloat {
            UIHostingController(rootView: SessionRow(session: row).fixedSize().defaultAppStorage(store))
                .sizeThatFits(in: CGSize(width: 1000, height: 1000)).width
        }
        let wide = ideal()
        store.set(false, forKey: RowDetails.Key.agents)
        XCTAssertLessThan(ideal(), wide, "Agents off drops the capsule")
    }

    func testTransportListDecode() throws {
        let rows = try ProsperTransport.decodeList(Data(#"[{"name":"a","agents":2,"meta":{"prs":{"open":[{"repo":"o/r","num":5}],"merged":1}}},{"name":"b"},{"x":1}]"#.utf8))
        XCTAssertEqual(rows.map(\.name), ["a", "b"])
        XCTAssertEqual(rows[0].meta, SessionMeta(open: [pr("o/r", 5)], merged: 1))
        XCTAssertNil(rows[1].meta)
        XCTAssertEqual(try ProsperTransport.decodeList(Data("[]".utf8)), [])
    }

    /// An unreadable list is an error, not "no sessions".
    func testTransportListUnparseableThrows() {
        for bad in [#"[{"name":"a","n":1e400}]"#, #"[{"name":"\ud800"}]"#, "{}", ""] {
            XCTAssertThrowsError(try ProsperTransport.decodeList(Data(bad.utf8)), bad)
        }
    }

    // MARK: - Model, effort and age (#1532)

    /// golden/02-list (Mac #1519), every optional key set, then a row as an older Mac sends it.
    private let golden = #"[{"agents":2,"alias":"API","activity":1784995200,"cwd":"/Users/me/api","effort":"xhigh","meta":{"prs":{"open":[]}},"meta_epoch":1784995100,"model":"Opus 4.7","name":"api","state":"idle"},{"name":"old","state":"idle"}]"#

    private func row(_ keys: String) throws -> DchSession {
        try XCTUnwrap(try ProsperTransport.decodeList(Data("[{\"name\":\"a\"\(keys)}]".utf8)).first)
    }

    func testListModelEffortActivityDecode() throws {
        let rows = try ProsperTransport.decodeList(Data(golden.utf8))
        XCTAssertEqual(rows.map(\.model), ["Opus 4.7", nil])
        XCTAssertEqual(rows.map(\.effort), ["xhigh", nil])
        XCTAssertEqual(rows.map(\.activity), [1_784_995_200, nil], "a missing key is nil: nothing shows")
        // The model: printable ASCII up to 128 bytes, trimmed.
        let long = String(repeating: "m", count: 128)
        XCTAssertEqual(try row(#","model":"\#(long)""#).model, long, "128 bytes is the cap")
        XCTAssertNil(try row(#","model":"\#(long)x","effort":"high""#).model, "129 bytes: dropped")
        XCTAssertNil(try row(#","model":"\#(long)x","effort":"high""#).effort, "and its effort with it")
        XCTAssertEqual(try row(#","model":"  Sonnet 4.5 ""#).model, "Sonnet 4.5")
        for bad in [#""""#, #""   ""#, #""Opus\u00e9""#, #""Opus\n4""#, #""Opus\u0007""#, #""Op\u202eus""#, "7", "true", "null"] {
            XCTAssertNil(try row(",\"model\":\(bad)").model, bad)
        }
        // The effort: the five words, only with a model.
        for e in ["low", "medium", "high", "xhigh", "max"] { XCTAssertEqual(try row(#","model":"M","effort":"\#(e)""#).effort, e) }
        for bad in [#""ultra""#, #""High""#, #""""#, "3"] { XCTAssertNil(try row(#","model":"M","effort":"# + bad).effort, bad) }
        XCTAssertNil(try row(#","effort":"high""#).effort, "no model, no effort")
        // The activity: a positive integer.
        for bad in ["0", "-60", "1.5", "true", #""1784995200""#, "null", "[1]"] { XCTAssertNil(try row(",\"activity\":\(bad)").activity, bad) }
        XCTAssertEqual(try row(#","activity":60"#).activity, 60)
    }

    // MARK: - Blocks (#3297)

    /// The contract's 0x11 table (Mac #3188): a block row before the session it belongs to, that session, and one whose session isn't listed.
    private let blocks = #"[{"name":"api-page-1","state":"idle","block":{"type":"page","title":"Release notes","beside":"api"}},{"name":"api","alias":"API refactor","state":"working"},{"name":"zed","block":{"type":"tool","title":"","beside":"gone"}}]"#

    func testListBlockDecode() throws {
        let rows = try ProsperTransport.decodeList(Data(blocks.utf8))
        XCTAssertEqual(rows.map(\.block), [.init(title: "Release notes", beside: "API refactor"), nil, .init(title: "tool", beside: "gone")],
                       "the session's shown title when it is listed, else the name sent; an empty title is the type")
        XCTAssertEqual(rows.map(\.title), ["Release notes", "API refactor", "tool"])
        XCTAssertEqual(rows.map(\.name), ["api-page-1", "api", "zed"], "the verbs keep the real name")
        XCTAssertEqual(rows.map { $0.rowAccessibility(RowDetails()) }, ["Release notes, Idle, in API refactor", "API refactor, Working", "tool, in gone"])
        XCTAssertEqual(DchSession.ordered([DchSession(name: "b"), DchSession(name: "a", block: .init(title: "Zoo"))]).map(\.name), ["a", "b"],
                       "by alias or name, as before, not by a block's title")
        XCTAssertEqual(try row(#","alias":"Mine","block":{"type":"page","title":"T","beside":""}"#).title, "Mine", "a given name wins")
        XCTAssertEqual(SessionsSnapshot(machine: Machine(name: "m", addresses: []), sessions: rows).rows.map(\.title), ["Release notes", "API refactor", "tool"])
    }

    /// Wrong, missing or unseen: field by field, the row as an older Mac's.
    func testListBlockBadFields() throws {
        let plain = try row("")
        for bad in ["null", "7", #""page""#, "[]", "{}", #"{"title":"T","beside":"b"}"#, #"{"type":"","title":"T"}"#, #"{"type":7,"title":"T"}"#,
                    #"{"type":" \u0007\u202e\u200b","title":"T"}"#] {
            XCTAssertEqual(try row(",\"block\":\(bad)"), plain, bad)
        }
        for bad in ["null", "7", #""""#, #""  ""#, #""\u0000\n""#, #""\u200b\u2060""#] {
            XCTAssertEqual(try row(#","block":{"type":"page","title":\#(bad),"beside":"b"}"#).block, .init(title: "page", beside: "b"), bad)
            XCTAssertEqual(try row(#","block":{"type":"page","title":"T","beside":\#(bad)}"#).block, .init(title: "T"), bad)
        }
        XCTAssertEqual(try row(#","block":{"type":"page"}"#).block, .init(title: "page"))
        XCTAssertEqual(try row(#","block":{"type":"page","title":" a\u202eb\u0007\nc ","beside":"\u2066x\u001b"}"#).block, .init(title: "ab c", beside: "x"))
        let long = String(repeating: "m", count: 120)
        XCTAssertEqual(try row(#","block":{"type":"\#(long)x","beside":"\#(long)x"}"#).block, .init(title: long, beside: long), "cut at the cap")
        XCTAssertEqual(try row(#","block":{"type":"p","title":"\#(long)x"}"#).block?.title, long)
        let marks = "e" + String(repeating: "\u{301}", count: 5000)
        XCTAssertEqual(try row(#","block":{"type":"p","title":"\#(marks)"}"#).block?.title.unicodeScalars.count, 120, "stacked marks count")
        // Matched by the name as sent; the listed session's own title is outside text too.
        let odd = try ProsperTransport.decodeList(Data(#"[{"name":"b","block":{"type":"p","beside":"a\u202e"}},{"name":"a\u202e","alias":"A\u202eB"},{"name":"c","block":{"type":"p","beside":"d"}},{"name":"d","alias":"\u202e"}]"#.utf8))
        XCTAssertEqual(odd.map { $0.block?.beside }, ["AB", nil, "d", nil])
    }

    /// Line 2 names the session, in the height a row with a state has; a long title is cut at its end and
    /// the PR chips fold; at 320 pt and at the largest text nothing overlaps or leaves the row.
    /// Pictures go to the folder TEST_RUNNER_SESSION_SHOTS names.
    @MainActor func testBlockRowLayout() throws {
        let store = UserDefaults(suiteName: "SessionMetaTests.block")!
        store.removePersistentDomain(forName: "SessionMetaTests.block")
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        func draw<V: View>(_ v: V, _ w: CGFloat, _ t: DynamicTypeSize, _ dark: Bool = false, height: CGFloat? = nil) -> (png: Data, frames: [CGRect], size: CGSize) {
            let host = UIHostingController(rootView: v.environment(\.dynamicTypeSize, t).defaultAppStorage(store))
            host.safeAreaRegions = []
            let size = height.map { CGSize(width: w, height: $0) } ?? host.sizeThatFits(in: CGSize(width: w, height: .greatestFiniteMagnitude))
            let window = UIWindow(windowScene: scene)
            window.overrideUserInterfaceStyle = dark ? .dark : .light
            window.frame = CGRect(x: 0, y: 0, width: w, height: size.height)
            window.rootViewController = host
            window.isHidden = false
            defer { window.isHidden = true }
            host.view.frame = window.bounds
            host.view.layoutIfNeeded()
            let png = UIGraphicsImageRenderer(bounds: host.view.bounds).pngData { _ in host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true) }
            func drawn(_ l: CALayer) -> [CGRect] {
                (l.sublayers ?? []).flatMap { c in c.sublayers?.isEmpty == false ? drawn(c) : [c.convert(c.bounds, to: host.view.layer)] }
            }
            return (png, drawn(host.view.layer).filter { $0.width > 0 && $0.height > 0 }, size)
        }
        func png(_ s: DchSession) -> Data { draw(SessionRow(session: s), 320, .large).png }
        let words = "Release notes for the next version, with every change since the last one"
        let old = Int(Date().timeIntervalSince1970) - 7200
        let long = DchSession(name: "p", state: "idle", activity: old, block: .init(title: words, beside: "A session with quite a long name of its own"))
        let plain = DchSession(name: "p", alias: "Docs", state: "idle", activity: old)
        for w in [402.0, 320] as [CGFloat] {
            XCTAssertEqual(draw(SessionRow(session: long), w, .large).size.height, draw(SessionRow(session: plain), w, .large).size.height, "\(w): no new height")
            for t in [DynamicTypeSize.large, .accessibility5] {
                let d = draw(SessionRow(session: long), w, t)
                XCTAssertGreaterThanOrEqual(d.frames.count, 5, "\(w) \(t): mark, title, state, session, age")
                for (i, f) in d.frames.enumerated() {
                    XCTAssertTrue(f.minX >= -0.5 && f.maxX <= w + 0.5, "\(w) \(t): \(f) leaves the row")
                    for g in d.frames[(i + 1)...] { XCTAssertFalse(f.insetBy(dx: 0.5, dy: 0.5).intersects(g), "\(w) \(t): \(f) \(g)") }
                }
            }
        }
        // In a List, as the app has it: the list offers a row less height than it measured, and the words lost their second line.
        var idle = long; idle.block = .init(title: "Test report", beside: "API refactor")
        var waits = idle; waits.name = "w"; waits.alias = "My page"; waits.state = "blocked"
        let texts = draw(List { ForEach([idle, waits]) { SessionRow(session: $0) } }, 320, .accessibility5, height: 1200).frames
            .filter { $0.height > 40 && $0.width < 260 && $0.minX > 60 }
        XCTAssertEqual(texts.filter { $0.height > 90 }.count, 5, "both titles, both sessions and Needs input take two lines: \(texts)")
        var end = long; end.block?.title = words + " QQQ"
        XCTAssertEqual(png(long), png(end), "a block's title is cut at its end")
        var name = plain; name.alias = words
        var nameEnd = plain; nameEnd.alias = words + " QQQ"
        XCTAssertNotEqual(png(name), png(nameEnd), "a name is cut in its middle, as before")
        var prs = long; prs.meta = SessionMeta(open: [pr("o/r", 1), pr("o/r", 2)], merged: 3)
        XCTAssertEqual(png(prs), png(long), "the counts and chips fold for the session's name")
        var alone = long; alone.name = "alone"; alone.state = nil; alone.activity = nil
        var bare = alone; bare.block?.beside = nil
        XCTAssertGreaterThan(draw(SessionRow(session: alone), 320, .large).size.height, draw(SessionRow(session: bare), 320, .large).size.height, "line 2 for the session alone")

        guard let dir = ProcessInfo.processInfo.environment["SESSION_SHOTS"] else { return }
        var short = long; short.name = "s"; short.block = .init(title: "Test report", beside: "API refactor")
        var named = short; named.name = "n"; named.alias = "My page"; named.state = "blocked"
        var api = plain; api.name = "api"; api.alias = "API refactor"; api.state = "working"; api.agent = "claude"; api.meta = prs.meta
        let list = List { ForEach([api, short, long, named, alone]) { SessionRow(session: $0) } }
        for (n, w, t, h) in [("402-normal", 402.0, DynamicTypeSize.large, 420.0), ("402-largest", 402, .accessibility5, 1900),
                             ("320-normal", 320, .large, 420), ("320-largest", 320, .accessibility5, 1900)] {
            for dark in [true, false] {
                try draw(list, w, t, dark, height: h).png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(n)-\(dark ? "dark" : "light").png"))
            }
        }
    }

    /// A row whose keys vanish (an older Mac, the fork-list fallback) drops its badges and age:
    /// it is the bare row again, never the stale one.
    @MainActor func testVanishedKeysDropBadges() throws {
        let store = UserDefaults(suiteName: "SessionMetaTests.vanish")!
        store.removePersistentDomain(forName: "SessionMetaTests.vanish")
        let now = Date(timeIntervalSince1970: 1_784_995_500)
        let with = try row(#","state":"idle","model":"Opus 4.7","effort":"high","activity":1784995200"#)
        let without = try row(#","state":"idle""#)
        XCTAssertEqual(with.rowAccessibility(RowDetails(), now: now), "a, Opus 4.7, high effort, Idle, active 5 minutes ago")
        XCTAssertEqual(without, DchSession(name: "a", alias: nil, state: "idle"))
        XCTAssertEqual(without.badgeFolds(RowDetails()), [[]])
        XCTAssertNil(without.age(RowDetails(), now: now))
        XCTAssertEqual(without.rowAccessibility(RowDetails(), now: now), "a, Idle")
        func ideal(_ s: DchSession) -> CGFloat {
            UIHostingController(rootView: SessionRow(session: s).fixedSize().defaultAppStorage(store))
                .sizeThatFits(in: CGSize(width: 1000, height: 1000)).width
        }
        XCTAssertGreaterThan(ideal(with), ideal(without), "the badges draw, then go")
    }

    /// Line 1 folds as on the Mac: both badges, the effort alone, none; a hidden model leaves the effort.
    func testBadgeFolds() {
        let s = DchSession(name: "a", alias: nil, model: "Opus 4.7", effort: "max")
        typealias B = DchSession.Badge
        XCTAssertEqual(s.badgeFolds(RowDetails()), [[B.model("Opus 4.7"), .effort("max")], [.effort("max")], []])
        XCTAssertEqual(s.badgeFolds(with { $0.model = false }), [[B.effort("max")], []])
        XCTAssertEqual(s.badgeFolds(with { $0.effort = false }), [[B.model("Opus 4.7")], []])
        XCTAssertEqual(s.badgeFolds(with { $0.model = false; $0.effort = false }), [[]])
        XCTAssertEqual(DchSession(name: "a", alias: nil, model: "M").badgeFolds(RowDetails()), [[B.model("M")], []])
    }

    /// Each fold is narrower, and a long model is cut, so the name keeps its room.
    @MainActor func testBadgeFoldsNarrowAndModelIsCut() {
        func width(_ b: [DchSession.Badge]) -> CGFloat {
            UIHostingController(rootView: SessionRow.badges(b)).sizeThatFits(in: CGSize(width: 1000, height: 100)).width
        }
        let folds = DchSession(name: "a", alias: nil, model: "Opus 4.7", effort: "medium").badgeFolds(RowDetails())
        XCTAssertGreaterThan(width(folds[0]), width(folds[1]))
        XCTAssertGreaterThan(width(folds[1]), width(folds[2]))
        XCTAssertEqual(width([.model(String(repeating: "m", count: 128))]), width([.model(String(repeating: "m", count: 17))]),
                       "a long model is cut to 16 characters")
        XCTAssertGreaterThan(width([.model(String(repeating: "m", count: 16))]), width([.model(String(repeating: "m", count: 15))]),
                             "16 stay whole")
    }

    /// The Mac's age: whole units rounded down, at each boundary; "now" under a minute and for a future stamp.
    func testAgeFormat() {
        let cases: [(TimeInterval, String, String)] = [
            (-30, "now", "active just now"), (.nan, "now", "active just now"), (0, "now", "active just now"), (59, "now", "active just now"),
            (60, "1m", "active 1 minute ago"), (300, "5m", "active 5 minutes ago"), (3599, "59m", "active 59 minutes ago"),
            (3600, "1h", "active 1 hour ago"), (86399, "23h", "active 23 hours ago"), (86400, "1d", "active 1 day ago"),
            (365 * 86400 - 1, "364d", "active 364 days ago"), (365 * 86400, "1y", "active 1 year ago"), (1e300, "99y", "active 99 years ago")]
        for (t, short, spoken) in cases {
            XCTAssertEqual(DchSession.age(t).short, short, "\(t)")
            XCTAssertEqual(DchSession.age(t).spoken, spoken, "\(t)")
        }
        let now = Date(timeIntervalSince1970: 7200)
        let s = DchSession(name: "a", alias: nil, state: "idle", activity: 3600)
        XCTAssertEqual(s.age(RowDetails(), now: now)?.short, "1h")
        XCTAssertNil(s.age(with { $0.age = false }, now: now), "Age off")
        var working = s; working.state = "working"
        XCTAssertNil(working.age(RowDetails(), now: now), "none on a working row, as on the Mac")
    }

    /// #1532 QA: the age came from TimelineView's date, the start of the minute, so 300 s ago read "4m"
    /// for most of a minute. The row draws at the real clock: 300 s before it is "5m" at any tick.
    func testRowAgeIsFromTheRealNow() {
        let clock = Date(timeIntervalSince1970: 1_784_995_259)   // 59 s into a minute
        let s = DchSession(name: "a", alias: nil, state: "idle", activity: 1_784_995_259 - 300)
        for tick in [1_784_995_200, 1_784_995_140, 1_784_995_259] as [TimeInterval] {
            let at = SessionRow.drawDate(tick: Date(timeIntervalSince1970: tick), clock: clock)
            XCTAssertEqual(s.age(RowDetails(), now: at)?.short, "5m", "tick \(tick)")
            XCTAssertEqual(s.rowAccessibility(RowDetails(), now: at), "a, Idle, active 5 minutes ago")
        }
    }

    /// VoiceOver reads the new parts in the toggles' order, and only those toggled on.
    func testRowAccessibilityModelEffortAge() {
        let s = DchSession(name: "a", alias: "Docs", state: "blocked", agents: 1, meta: full, model: "Sonnet 4.5", effort: "low", activity: 0)
        let now = Date(timeIntervalSince1970: 172_800)
        XCTAssertEqual(s.rowAccessibility(RowDetails(), now: now),
                       "Docs, Sonnet 4.5, low effort, Needs input, 1 agent, 75 merged pull requests, 1 open pull request, active 2 days ago")
        XCTAssertEqual(s.rowAccessibility(with { $0.model = false; $0.age = false }, now: now),
                       "Docs, low effort, Needs input, 1 agent, 75 merged pull requests, 1 open pull request")
        XCTAssertEqual(s.rowAccessibility(with { $0.effort = false; $0.agents = false; $0.merged = false; $0.openPRs = false }, now: now),
                       "Docs, Sonnet 4.5, Needs input, active 2 days ago")
    }

    /// Each new toggle hides its piece: Model and Effort narrow line 1, Age takes line 2 away.
    @MainActor func testModelEffortAgeToggles() {
        let store = UserDefaults(suiteName: "SessionMetaTests.badgeToggles")!
        store.removePersistentDomain(forName: "SessionMetaTests.badgeToggles")
        defer { store.removePersistentDomain(forName: "SessionMetaTests.badgeToggles") }
        store.set(false, forKey: RowDetails.Key.state)
        let s = DchSession(name: "a", alias: "Docs", state: "idle", model: "Opus 4.7", effort: "high",
                           activity: Int(Date().timeIntervalSince1970) - 600)
        func size() -> CGSize {
            UIHostingController(rootView: SessionRow(session: s).fixedSize().defaultAppStorage(store))
                .sizeThatFits(in: CGSize(width: 1000, height: 1000))
        }
        let all = size()
        store.set(false, forKey: RowDetails.Key.effort)
        let modelOnly = size()
        XCTAssertLessThan(modelOnly.width, all.width, "Effort off")
        store.set(false, forKey: RowDetails.Key.model)
        XCTAssertLessThan(size().width, modelOnly.width, "Model off")
        store.set(false, forKey: RowDetails.Key.age)
        XCTAssertLessThan(size().height, all.height, "Age off: no line 2 left")
    }

    /// #1547: the agents chip draws the robot, not the emoji: the geometry fills its box inside the stroke inset, the chip is
    /// glyph + 3 + count + padding wide (the emoji chip is not), and no taller than the emoji chip was.
    @MainActor func testAgentsChipDrawsRobotNotEmoji() {
        let box = CGRect(x: 0, y: 0, width: 100, height: 100)
        let g = RobotGeometry.paths(in: box)
        XCTAssertFalse(g.line.isEmpty); XCTAssertFalse(g.fill.isEmpty)
        let inset = box.insetBy(dx: -box.width * RobotGeometry.strokeFraction / 2, dy: -box.height * RobotGeometry.strokeFraction / 2)
        XCTAssertTrue(inset.contains(g.line.boundingRect) && inset.contains(g.fill.boundingRect), "inside the box, stroke included")
        XCTAssertGreaterThan(g.line.boundingRect.width, 80)
        func size<V: View>(_ v: V) -> CGSize { UIHostingController(rootView: v).sizeThatFits(in: CGSize(width: 1000, height: 100)) }
        let font = Font.caption2.monospaced().weight(.medium)
        let digit = size(Text(verbatim: "3").font(font)).width
        let chip = size(SessionRow.agentsCapsule(3))
        XCTAssertEqual(chip.width, size(RobotGlyph()).width + 3 + digit, accuracy: 0.5)
        let emoji = size(Text(verbatim: "\u{1F916} 3").font(font).padding(.horizontal, 5).padding(.vertical, 1))
        XCTAssertNotEqual(chip.width, emoji.width, accuracy: 0.5)
        XCTAssertLessThanOrEqual(chip.height, emoji.height + 0.01, "the chip keeps the emoji chip's height")
    }

    /// #1547: the glyph's side follows Dynamic Type.
    @MainActor func testRobotGlyphScalesWithDynamicType() {
        func side(_ t: DynamicTypeSize) -> CGFloat {
            UIHostingController(rootView: RobotGlyph().environment(\.dynamicTypeSize, t)).sizeThatFits(in: CGSize(width: 1000, height: 1000)).width
        }
        XCTAssertEqual(side(.large), 11 * RobotGeometry.sideFactor, accuracy: 0.5)
        XCTAssertGreaterThan(side(.accessibility5), side(.large) * 1.5)
    }

    /// #1554: the glyph keeps its share of the chip's height at accessibility sizes.
    @MainActor func testRobotGlyphKeepsProportionOfChip() {
        func ratio(_ t: DynamicTypeSize) -> CGFloat {
            let big = CGSize(width: 2000, height: 2000)
            let g = UIHostingController(rootView: RobotGlyph().environment(\.dynamicTypeSize, t)).sizeThatFits(in: big).height
            let c = UIHostingController(rootView: SessionRow.agentsCapsule(2).environment(\.dynamicTypeSize, t)).sizeThatFits(in: big).height
            return g / c
        }
        // #1767: no vertical padding now, so the chip is the line; measured 0.95 at Large, 0.87 at AX5.
        XCTAssertEqual(ratio(.accessibility5), ratio(.large), accuracy: 0.1)
    }

    /// The agents glyph and count are royal purple per appearance, at least 3:1 on the system background.
    func testAgentsPurpleContrast() {
        func lum(_ c: UIColor) -> Double {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
            c.getRed(&r, green: &g, blue: &b, alpha: nil)
            func f(_ v: CGFloat) -> Double { let d = Double(v); return d <= 0.03928 ? d / 12.92 : pow((d + 0.055) / 1.055, 2.4) }
            return 0.2126 * f(r) + 0.7152 * f(g) + 0.0722 * f(b)
        }
        for (style, hex, bg) in [(UIUserInterfaceStyle.dark, 0x9D7BEA, UIColor.black), (.light, 0x7851A9, .white)] {
            let c = UIColor(SessionRow.agentsPurple).resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
            c.getRed(&r, green: &g, blue: &b, alpha: nil)
            XCTAssertEqual(Int(round(r * 255)) << 16 | Int(round(g * 255)) << 8 | Int(round(b * 255)), hex)
            let (a, d) = (lum(c), lum(bg))
            XCTAssertGreaterThanOrEqual((max(a, d) + 0.05) / (min(a, d) + 0.05), 3)
        }
    }

    /// #2155: the Mac list row's `agent` decodes to claude or codex only.
    func testAgentDecode() throws {
        let rows = try ProsperTransport.decodeList(Data(#"[{"name":"a","agent":"claude"},{"name":"b","agent":"codex"},{"name":"c","agent":"other"},{"name":"d"},{"name":"e","agent":1},{"name":"f","agent":true}]"#.utf8))
        XCTAssertEqual(rows.map(\.agent), ["claude", "codex", nil, nil, nil, nil])
    }

    func testAgentMarks() {
        typealias R = SessionRow
        func m(_ s: SessionStateStyle?, _ a: String?, _ f: Int = 0, rm: Bool = false) -> SessionRow.RowMark {
            R.mark(state: s, agent: a, frame: f, reduceMotion: rm)
        }
        let rest = SessionRow.RowMark.text("\u{273B}\u{FE0E}")
        XCTAssertEqual(m(.idle, "claude"), rest)
        XCTAssertEqual(m(.done, "claude"), rest)
        XCTAssertEqual(m(.working, "claude", 3, rm: true), rest, "Reduce Motion: ✻ still")
        XCTAssertEqual(m(.blocked, "claude"), .text("!"))
        XCTAssertEqual(m(.blocked, "codex"), .text("!"))
        for s in [SessionStateStyle.working, .idle, .done] {
            XCTAssertEqual(m(s, "codex"), .symbol("chevron.left.forwardslash.chevron.right"))
        }
        for a in [nil, "shell"] as [String?] {
            XCTAssertEqual(m(.working, a), .text("\u{2733}\u{FE0E}"))
            XCTAssertEqual(m(.blocked, a), .text("!"))
            XCTAssertEqual(m(.idle, a), .text("\u{25CF}"))
            XCTAssertEqual(m(.done, a), .text("\u{25CF}"))
            XCTAssertEqual(m(nil, a), .text("\u{25CB}"))
        }
        XCTAssertEqual(m(nil, "claude"), .text("\u{25CB}"))
    }

    func testSpinnerSequence() {
        let strip = SessionRow.spinner.map { $0.replacingOccurrences(of: "\u{FE0E}", with: "") }
        XCTAssertEqual(strip.joined(), "·✢✳✶✻✽✽✻✶✳✢·")
        XCTAssertEqual(strip.count, 12)
        for f in 0..<24 {
            XCTAssertEqual(SessionRow.mark(state: .working, agent: "claude", frame: f, reduceMotion: false), .text(SessionRow.spinner[f % 12]))
        }
        XCTAssertTrue(SessionRow.marks.contains(SessionRow.claudeRest))
        XCTAssertTrue(Set(SessionRow.spinner).isSubset(of: Set(SessionRow.marks)), "the column fits every frame")
    }
}
