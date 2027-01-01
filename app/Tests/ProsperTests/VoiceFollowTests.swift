import XCTest
@testable import Prosper

/// #3331: the chapters of the X-ray follow. The lines have the shape of dch's own (snapshot, chapter, ref and reset
/// lines of dch 1.304.0; `tell` and `reply` as dch 1.315.0 documents them), with made-up texts.
final class VoiceFollowTests: XCTestCase {
    private let a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

    private func chapter(_ at: Int, _ title: String, _ more: [String: Any] = [:], file: String = "f3a41c") -> [String: Any] {
        ["anchor": "\(file):\(at)", "offset": at, "i": 1, "at": 1_794_304_860, "title": title, "kind": "prompt",
         "partial": false, "error": false].merging(more) { $1 }
    }

    private func told(_ id: String) -> [String: Any] { ["peer": "operator (dch tell)", "tell": ["id": id, "kind": "voice"]] }

    private func says(_ key: String, _ text: String, _ at: Int) -> [String: Any] { [key: text, key + "_offset": at] }

    private func json(_ o: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: o) + Data("\n".utf8) }

    private func snapshot(_ chapters: [[String: Any]], refs: [[String: Any]] = []) -> Data {
        json(["schema": 1, "snapshot": ["schema": 1, "session": "api", "corpus": "claude", "complete": true, "why": NSNull(),
                                        "chapters": chapters, "refs": refs]])
    }

    private func delta(_ c: [String: Any]) -> Data { json(["schema": 1, "chapter": c]) }
    private var reset: Data { json(["schema": 1, "reset": ["why": "rotated"]]) }

    // MARK: - The reader

    func testTheTitleIsTheNewestPromptOfTheirs() {
        var r = VoiceReader()
        let long = String(repeating: "é", count: 70)
        XCTAssertEqual(r.feed(snapshot([chapter(0, "Old"), chapter(10, long), chapter(20, "Task done", ["auto": true]),
                                        chapter(30, "Compacted", ["kind": "compact"]), chapter(40, "Hello there", told(b))]), mine: [a]),
                       [.title(String(repeating: "é", count: 60))])
        XCTAssertEqual(r.feed(delta(chapter(0, "Old", ["error": true])), mine: [a]), [], "an old chapter again is not the newest")
        XCTAssertEqual(r.feed(delta(chapter(50, "")), mine: [a]), [])
        XCTAssertEqual(r.feed(delta(chapter(60, "Fix the build")), mine: [a]), [.title("Fix the build")])
        XCTAssertEqual(r.feed(delta(chapter(60, "Fix the build")), mine: [a]), [], "the same again")
        XCTAssertEqual(r.feed(delta(chapter(60, "Fix the tests")), mine: [a]), [.title("Fix the tests")], "a known anchor replaces")
    }

    func testAMessageFromItsChapterToTheTurnsEnd() {
        var r = VoiceReader()
        let mine: Set<String> = [a]
        XCTAssertEqual(r.feed(snapshot([chapter(0, "Work")]), mine: mine), [.title("Work")])
        XCTAssertEqual(r.feed(delta(chapter(10, "How far", told(a))), mine: mine), [.arrived(id: a)])
        let reply = told(a).merging(says("reply", "Half way.", 20)) { $1 }
        XCTAssertEqual(r.feed(delta(chapter(10, "How far", reply)), mine: mine),
                       [.reply(VoiceAnswer(text: "Half way.", offset: 20)), .answered(id: a, offset: 20)])
        XCTAssertEqual(r.feed(delta(chapter(10, "How far", reply.merging(["tools": "Bash 1"]) { $1 })), mine: mine), [])
        let end = reply.merging(says("response", "All\n…\ndone.", 30)) { $1 }.merging(["response_cut": true, "response_cut_chars": 9]) { $1 }
        XCTAssertEqual(r.feed(delta(chapter(10, "How far", end)), mine: mine),
                       [.response(VoiceAnswer(text: "All\n…\ndone.", offset: 30, cut: true)), .ended(id: a, offset: 30)])
        XCTAssertEqual(r.feed(delta(chapter(10, "How far", end)), mine: mine), [])
    }

    func testAReplyThatIsAlsoTheResponseComesOnce() {
        var r = VoiceReader()
        let both = told(a).merging(says("reply", "Yes.", 20)) { $1 }.merging(["reply_cut": true]) { $1 }
            .merging(says("response", "Yes.", 20)) { $1 }
        XCTAssertEqual(r.feed(delta(chapter(10, "Ready?", both)), mine: [a]),
                       [.arrived(id: a), .reply(VoiceAnswer(text: "Yes.", offset: 20, cut: true)), .answered(id: a, offset: 20),
                        .ended(id: a, offset: 20)])
    }

    func testOneReplyForTwoMessages() {
        var r = VoiceReader()
        let one = chapter(10, "First", told(a).merging(says("reply", "Both are fine.", 30)) { $1 })
        let two = chapter(20, "Second", told(b).merging(says("reply", "Both are fine.", 30)) { $1 })
        XCTAssertEqual(r.feed(delta(one) + delta(two), mine: [a, b]),
                       [.arrived(id: a), .reply(VoiceAnswer(text: "Both are fine.", offset: 30)), .answered(id: a, offset: 30),
                        .arrived(id: b), .answered(id: b, offset: 30)])
    }

    /// #3500: the session answered only in its thinking, which the terminal shows as a summary.
    func testASummaryIsReadAndALaterReplyToo() {
        var r = VoiceReader()
        let mine: Set<String> = [a, b]
        let one = told(a).merging(says("reply_summary", "Looking at the cable.", 20)) { $1 }.merging(["reply_summary_cut": true]) { $1 }
        XCTAssertEqual(r.feed(delta(chapter(10, "Which cable?", one)), mine: mine),
                       [.arrived(id: a), .reply(VoiceAnswer(text: "Looking at the cable.", offset: 20, cut: true)), .answered(id: a, offset: 20)])
        let two = told(b).merging(says("reply_summary", "Looking at the cable.", 20)) { $1 }
        XCTAssertEqual(r.feed(delta(chapter(15, "And when?", two)), mine: mine), [.arrived(id: b), .answered(id: b, offset: 20)], "one summary for both")
        let later = one.merging(says("reply", "It is the Belkin.", 30)) { $1 }
        XCTAssertEqual(r.feed(delta(chapter(10, "Which cable?", later)), mine: mine),
                       [.reply(VoiceAnswer(text: "It is the Belkin.", offset: 30)), .answered(id: a, offset: 30)])
        let end = later.merging(says("response", "All done.", 40)) { $1 }
        XCTAssertEqual(r.feed(delta(chapter(10, "Which cable?", end)), mine: mine),
                       [.response(VoiceAnswer(text: "All done.", offset: 40)), .ended(id: a, offset: 40), .ended(id: b, offset: 40)])
    }

    /// #3579: both there at the first look: the summary is old news.
    func testASummaryBesideAReplyIsNotRead() {
        let both = told(a).merging(says("reply_summary", "Looking at the cable.", 20)) { $1 }.merging(says("reply", "It is the Belkin.", 30)) { $1 }
        let reply: [VoiceEvent] = [.reply(VoiceAnswer(text: "It is the Belkin.", offset: 30)), .answered(id: a, offset: 30)]
        var r = VoiceReader()
        XCTAssertEqual(r.feed(delta(chapter(10, "Which cable?", both)), mine: [a]), [.arrived(id: a), .answered(id: a, offset: 20)] + reply)
        r.reopened()
        XCTAssertEqual(r.feed(snapshot([chapter(10, "Which cable?", both)]), mine: [a]), [], "nor later")
        // The follow was lost after the arrival, and opens again on both.
        var lost = VoiceReader()
        XCTAssertEqual(lost.feed(delta(chapter(10, "Which cable?", told(a))), mine: [a]), [.arrived(id: a)])
        lost.reopened()
        XCTAssertEqual(lost.feed(snapshot([chapter(10, "Which cable?", both)]), mine: [a]), [.answered(id: a, offset: 20)] + reply)
        // A reply whose text dch left out for size can't be read: the summary is.
        var cut = VoiceReader()
        let left = told(a).merging(says("reply_summary", "Looking at the cable.", 20)) { $1 }.merging(["reply_offset": 30]) { $1 }
        XCTAssertEqual(cut.feed(delta(chapter(10, "Which cable?", left)), mine: [a]),
                       [.arrived(id: a), .reply(VoiceAnswer(text: "Looking at the cable.", offset: 20)), .answered(id: a, offset: 20), .answered(id: a, offset: 30)])
    }

    func testAMessageThatIsNotOursIsNothing() {
        var r = VoiceReader()
        let c = chapter(10, "Someone else's", told(b).merging(says("reply", "Not for you.", 20)) { $1 })
        XCTAssertEqual(r.feed(snapshot([c]) + delta(c), mine: [a]), [])
    }

    func testATextLeftOutForSizeKeepsItsOffset() {
        var r = VoiceReader()
        let c = chapter(10, "Old one", told(a).merging(["reply_offset": 20, "response_offset": 30]) { $1 })
        XCTAssertEqual(r.feed(delta(c), mine: [a]), [.arrived(id: a), .answered(id: a, offset: 20), .ended(id: a, offset: 30)])
        let whole = chapter(10, "Old one", told(a).merging(says("reply", "Here.", 20)) { $1 })
        XCTAssertEqual(r.feed(delta(whole), mine: [a]), [.reply(VoiceAnswer(text: "Here.", offset: 20))])
    }

    func testResetDropsTheTitleAndNothingGivenComesAgain() {
        var r = VoiceReader()
        let c = chapter(10, "How far", told(a).merging(says("reply", "Half way.", 20)) { $1 })
        XCTAssertEqual(r.feed(snapshot([chapter(500, "Work"), c]), mine: [a]).count, 4)
        XCTAssertEqual(r.feed(reset, mine: [a]), [], "the title stays until the snapshot that follows")
        XCTAssertEqual(r.feed(delta(chapter(5, "New work")), mine: [a]), [.title("New work")], "the offsets start over")
        XCTAssertEqual(r.feed(reset + snapshot([chapter(500, "Work"), c]), mine: [a]), [.title("Work")])
        XCTAssertEqual(r.feed(reset + snapshot([]), mine: [a]), [.title(nil)], "a cleared session works on nothing known")
        // Another transcript's text at the same offset is another text.
        let other = chapter(10, "How far", told(a).merging(says("reply", "Done.", 20)) { $1 }, file: "f77")
        XCTAssertEqual(r.feed(snapshot([other]), mine: [a]), [.reply(VoiceAnswer(text: "Done.", offset: 20)), .answered(id: a, offset: 20)])
    }

    func testASnapshotOfMoreThanAMebibyteAndSplitLines() {
        var r = VoiceReader()
        let filler = String(repeating: "x", count: 1000)
        let old = (0..<2500).map { chapter($0, "Step", says("response", filler, 100_000 + $0)) }
        let big = snapshot(old + [chapter(9000, "Work"), chapter(9001, "Здравей", told(a).merging(says("reply", "Да, готово.", 9002)) { $1 })])
        XCTAssertGreaterThan(big.count, 2 << 20)
        let all = big + json(["schema": 1, "ref": ["key": "issue:#12"]]) + delta(chapter(9100, "Next"))
        var got: [VoiceEvent] = [], at = 0
        while at < all.count {   // pieces that end inside characters and lines
            let next = min(at + 32_749, all.count)
            got += r.feed(all.subdata(in: at..<next), mine: [a])
            at = next
        }
        let want: [VoiceEvent] = [.title("Work"), .arrived(id: a), .reply(VoiceAnswer(text: "Да, готово.", offset: 9002)),
                                  .answered(id: a, offset: 9002), .title("Next")]
        XCTAssertEqual(got, want)
        var bytewise = VoiceReader()
        got = []
        for byte in snapshot([chapter(0, "Здравей")]) + delta(chapter(1, "Next")) { got += bytewise.feed(Data([byte]), mine: []) }
        XCTAssertEqual(got, [.title("Здравей"), .title("Next")])
    }

    func testALineOverTheCapIsSkippedWhole() {
        var r = VoiceReader()
        XCTAssertGreaterThan(r.lineCap, 4 << 20, "dch's snapshot is up to 4 MiB")
        r.lineCap = 400
        let long = delta(chapter(0, "Too long", ["response": String(repeating: "x", count: 500)]))
        XCTAssertEqual(r.feed(long.prefix(450), mine: []) + r.feed(long.dropFirst(450) + delta(chapter(1, "Next")), mine: []), [.title("Next")])
        var tail = VoiceReader()
        tail.lineCap = 400
        XCTAssertEqual(tail.feed(long.prefix(450), mine: []) + tail.feed(delta(chapter(2, "The same line still")), mine: []), [])
    }

    func testASnapshotAfterALostLinkStartsTheTitleOver() {
        var r = VoiceReader()
        XCTAssertEqual(r.feed(snapshot([chapter(500, "Work")]), mine: []), [.title("Work")])
        r.reopened()   // cleared meanwhile: no reset line says so
        XCTAssertEqual(r.feed(snapshot([chapter(5, "New work")], refs: []), mine: []), [.title("New work")])
    }

    // MARK: - dch's own lines

    func testDchsOwnLines() {
        let paris = "The capital of France is Paris. It is also the country's largest city and its center for government, culture, and commerce."
        let six = "Три плюс три е шест. Всички три паузи приключиха успешно.\n\nAll three sleep commands ran and finished with no output. Done.\n\n"
            + "I didn't reply to the Bulgarian message through SendMessage, because it gave no session address to reply to. "
            + "The answer is that three plus three is six."
        let want: [VoiceEvent] = [
            .title("Answer with one word: ready?"),
            .arrived(id: "A1"), .reply(VoiceAnswer(text: paris, offset: 253_882)), .answered(id: "A1", offset: 253_882),
            .ended(id: "A1", offset: 253_882),
            .title("Run these Bash commands one after the other, each in its own"),
            .arrived(id: "B1"), .reply(VoiceAnswer(text: "Три плюс три е шест.\n\nNow I'll run the third sleep.", offset: 282_635)),
            .answered(id: "B1", offset: 282_635), .response(VoiceAnswer(text: six, offset: 290_121)), .ended(id: "B1", offset: 290_121),
            .title("Write about 400 words of plain prose about mountains. No too"),
            .arrived(id: "C1"), .arrived(id: "C2"),
            .reply(VoiceAnswer(text: "Four plus four is eight. Nine minus two is seven.", offset: 317_037)), .answered(id: "C1", offset: 317_037),
            .answered(id: "C2", offset: 317_037), .ended(id: "C2", offset: 317_037), .ended(id: "C1", offset: 317_037),
        ]
        let mine: Set<String> = ["A1", "B1", "C1", "C2"]
        var r = VoiceReader()
        XCTAssertEqual(r.feed(Data(dchFollow.utf8), mine: mine), want)
        r.reopened()
        // The same stream from its start: the titles go through their turns, nothing said comes again.
        let again = r.feed(Data(dchFollow.utf8), mine: mine).filter { if case .title = $0 { return false } else { return true } }
        XCTAssertEqual(again, [])
    }

    func testAnEndBeforeAReplyOrInAnotherTranscriptIsNotTheMessages() {
        var r = VoiceReader()
        let mine: Set<String> = [a, b]
        _ = r.feed(delta(chapter(10, "First", told(a).merging(says("reply", "One moment.", 50)) { $1 })), mine: mine)
        let early = chapter(5, "Before", told(b).merging(["response_offset": 40]) { $1 })
        XCTAssertEqual(r.feed(delta(early), mine: mine), [.arrived(id: b), .ended(id: b, offset: 40)])
        let other = chapter(5, "Elsewhere", told(b).merging(["response_offset": 90]) { $1 }, file: "f77")
        XCTAssertEqual(r.feed(delta(other), mine: mine), [.ended(id: b, offset: 90)])
        let end = chapter(20, "Second", told(b).merging(["response_offset": 60]) { $1 })
        XCTAssertEqual(r.feed(delta(end), mine: mine), [.ended(id: b, offset: 60), .ended(id: a, offset: 60)])
    }

    // MARK: - The follow

    /// Each `ctlStream` it is asked for, held open until the test ends it.
    private final class Fake: SessionTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var conts: [AsyncThrowingStream<Data, Error>.Continuation] = []
        private var asked: [(argv: [String], at: Date)] = []
        private var ended = 0
        var opened: [(argv: [String], at: Date)] { lock.withLock { asked } }
        var over: Int { lock.withLock { ended } }
        func stream(_ i: Int) -> AsyncThrowingStream<Data, Error>.Continuation { lock.withLock { conts[i] } }

        func ctlStream(argv: [String]) -> AsyncThrowingStream<Data, Error> {
            AsyncThrowingStream { c in
                c.onTermination = { _ in self.lock.withLock { self.ended += 1 } }
                lock.withLock { conts.append(c); asked.append((argv, Date())) }
            }
        }
        func listSessions() async throws -> [DchSession] { [] }
        func attach(name: String, cols: Int, rows: Int) async throws -> TerminalStream { throw TransportError.notConnected }
        func create(name: String?, command: [String], cols: Int, rows: Int, group: String?) async throws -> TerminalStream { throw TransportError.notConnected }
        func kill(name: String) async throws {}
        func rename(name: String, alias: String?) async throws {}
    }

    private func until(_ what: String, _ done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(4)
        while !done() {
            if Date() > end { return XCTFail("never: \(what)") }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    @MainActor
    func testItOpensAgainWithoutRepeatingAndStopsWhenTold() async throws {
        let f = Fake(), got = Box<[VoiceEvent]>([]), over = Box(false)
        let v = VoiceFollow(name: "api", waits: [0.05, 0.1, 0.2], over: { f })
        v.expect(a)
        Task { @MainActor in for await e in v.events { got.v.append(e) }; over.v = true }
        try await until("opened") { f.opened.count == 1 }
        XCTAssertEqual(f.opened[0].argv, ["--xray", "api", "--json", "--follow"])
        let work = chapter(0, "Work")
        f.stream(0).yield(snapshot([work, chapter(10, "How far", told(a))]))
        let first: [VoiceEvent] = [.title("Work"), .arrived(id: a)]
        try await until("the first events") { got.v == first }
        f.stream(0).yield(Data(#"{"schema":1,"chap"#.utf8))   // cut inside a line
        f.stream(0).finish(throwing: TransportError.notConnected)
        try await until("opened again") { f.opened.count == 2 }
        f.stream(1).yield(snapshot([work, chapter(10, "How far", told(a).merging(says("reply", "Half way.", 20)) { $1 })]))
        try await until("the reply") { got.v.count >= 4 }
        XCTAssertEqual(got.v, first + [.reply(VoiceAnswer(text: "Half way.", offset: 20)), .answered(id: a, offset: 20)])
        f.stream(1).finish()   // a clean end is an end too
        try await until("a third time") { f.opened.count == 3 }
        v.stop()
        try await until("the reader's end") { over.v && f.over == 3 }
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(f.opened.count, 3, "stopped is stopped")
    }

    func testTheWaitsGrowAndStartOverAfterALongLife() async throws {
        let f = Fake()
        let v = VoiceFollow(name: "api", waits: [0.05, 0.3, 0.6], steady: 0.5, over: { f })
        defer { v.stop() }
        for i in 0..<4 {
            try await until("opening \(i)") { f.opened.count == i + 1 }
            f.stream(i).finish()
        }
        try await until("opening 4") { f.opened.count == 5 }
        let gaps = zip(f.opened, f.opened.dropFirst()).map { $1.at.timeIntervalSince($0.at) }
        XCTAssertGreaterThan(gaps[1], 0.29); XCTAssertGreaterThan(gaps[2], 0.59)
        XCTAssertGreaterThan(gaps[3], 0.59, "the last wait again")
        try await Task.sleep(nanoseconds: 600_000_000)
        let died = Date()
        f.stream(4).finish()
        try await until("opening 5") { f.opened.count == 6 }
        XCTAssertLessThan(f.opened[5].at.timeIntervalSince(died), 0.55, "it lived long: the short wait")
    }

    func testLettingGoStopsIt() async throws {
        let f = Fake()
        var v: VoiceFollow? = VoiceFollow(name: "api", waits: [0.02], over: { f })
        try await until("opened") { f.opened.count == 1 }
        let events = v!.events
        let reading = Task { for await _ in events {} }   // a reader still in its loop
        v = nil
        try await until("closed") { f.over == 1 }
        reading.cancel()
    }

    func testLeavingTheLoopStopsIt() async throws {
        let f = Fake()
        let v = VoiceFollow(name: "api", waits: [0.02], over: { f })
        defer { v.stop() }
        let reading = Task { for await _ in v.events {} }
        try await until("opened") { f.opened.count == 1 }
        reading.cancel()
        try await until("closed") { f.over == 1 }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(f.opened.count, 1)
    }

    func testAMessageExpectedLaterIsSeen() async throws {
        let f = Fake()
        let v = VoiceFollow(name: "api", waits: [0.02], over: { f })
        defer { v.stop() }
        try await until("opened") { f.opened.count == 1 }
        f.stream(0).yield(snapshot([chapter(0, "Work")]))
        var events = v.events.makeAsyncIterator()
        let title = await events.next()
        XCTAssertEqual(title, .title("Work"))
        v.expect(a)
        f.stream(0).yield(delta(chapter(10, "How far", told(a))))
        let next = await events.next()
        XCTAssertEqual(next, .arrived(id: a))
    }
}

/// #3331: a whole `dch --xray <n> --follow --json` of a made-up session, as dch 1.315.0 wrote it.
private let dchFollow = #"""
{"schema":1,"snapshot":{"schema":1,"session":"real4","session_id":"74f18a62-cd9c-4a8f-814b-9b8d2e64a263","live":true,"corpus":"claude","reason":null,"available":true,"mentions_only":false,"lines":null,"complete":true,"why":null,"project":"-private-tmp-pscap-claude-work","project_label":"/private/tmp/pscap/claude/work","other_projects":0,"chapters":[{"anchor":"f58e7f656:469","offset":469,"i":1,"at":null,"title":"","kind":"prompt","partial":true,"error":false},{"anchor":"f58e7f656:834","offset":834,"i":2,"at":1798629811,"title":"Answer with one word: ready?","kind":"prompt","partial":false,"error":false,"response":"Ready","response_offset":148629}],"chapters_evicted":false,"refs":[],"dropped_keys":0}}
{"schema":1,"chapter":{"anchor":"f58e7f656:246597","offset":246597,"i":3,"at":1798629817,"title":"what is the capital of France?","kind":"prompt","partial":false,"error":false,"peer":"operator (dch tell)","tell":{"id":"A1","kind":"voice"}}}
{"schema":1,"chapter":{"anchor":"f58e7f656:246597","offset":246597,"i":3,"at":1798629817,"title":"what is the capital of France?","kind":"prompt","partial":false,"error":false,"peer":"operator (dch tell)","tell":{"id":"A1","kind":"voice"},"response":"The capital of France is Paris. It is also the country's largest city and its center for government, culture, and commerce.","reply":"The capital of France is Paris. It is also the country's largest city and its center for government, culture, and commerce.","response_offset":253882,"reply_offset":253882}}
{"schema":1,"chapter":{"anchor":"f58e7f656:256262","offset":256262,"i":4,"at":1798629822,"title":"Run these Bash commands one after the other, each in its own call and with one sentence of text before each: sleep 4, sl","kind":"prompt","partial":false,"error":false}}
{"schema":1,"chapter":{"anchor":"f58e7f656:256262","offset":256262,"i":4,"at":1798629822,"title":"Run these Bash commands one after the other, each in its own call and with one sentence of text before each: sleep 4, sl","kind":"prompt","partial":false,"error":false,"tools":"Bash 1"}}
{"schema":1,"chapter":{"anchor":"f58e7f656:256262","offset":256262,"i":4,"at":1798629822,"title":"Run these Bash commands one after the other, each in its own call and with one sentence of text before each: sleep 4, sl","kind":"prompt","partial":false,"error":false,"tools":"Bash 2"}}
{"schema":1,"chapter":{"anchor":"f58e7f656:271618","offset":271618,"i":5,"at":1798629831,"title":"колко е три плюс три?","kind":"prompt","partial":false,"error":false,"peer":"operator (dch tell)","tell":{"id":"B1","kind":"voice"}}}
{"schema":1,"chapter":{"anchor":"f58e7f656:271618","offset":271618,"i":5,"at":1798629831,"title":"колко е три плюс три?","kind":"prompt","partial":false,"error":false,"peer":"operator (dch tell)","tell":{"id":"B1","kind":"voice"},"reply":"Три плюс три е шест.\n\nNow I'll run the third sleep.","reply_offset":282635,"tools":"Bash 1"}}
{"schema":1,"chapter":{"anchor":"f58e7f656:256262","offset":256262,"i":4,"at":1798629822,"title":"Run these Bash commands one after the other, each in its own call and with one sentence of text before each: sleep 4, sl","kind":"prompt","partial":false,"error":false,"response":"Три плюс три е шест. Всички три паузи приключиха успешно.\n\nAll three sleep commands ran and finished with no output. Done.\n\nI didn't reply to the Bulgarian message through SendMessage, because it gave no session address to reply to. The answer is that three plus three is six.","response_offset":290121,"response_from":"f58e7f656:271618","tools":"Bash 2"}}
{"schema":1,"chapter":{"anchor":"f58e7f656:271618","offset":271618,"i":5,"at":1798629831,"title":"колко е три плюс три?","kind":"prompt","partial":false,"error":false,"peer":"operator (dch tell)","tell":{"id":"B1","kind":"voice"},"response":"Три плюс три е шест. Всички три паузи приключиха успешно.\n\nAll three sleep commands ran and finished with no output. Done.\n\nI didn't reply to the Bulgarian message through SendMessage, because it gave no session address to reply to. The answer is that three plus three is six.","reply":"Три плюс три е шест.\n\nNow I'll run the third sleep.","response_offset":290121,"reply_offset":282635,"tools":"Bash 1"}}
{"schema":1,"chapter":{"anchor":"f58e7f656:292701","offset":292701,"i":6,"at":1798629844,"title":"Write about 400 words of plain prose about mountains. No tools.","kind":"prompt","partial":false,"error":false}}
{"schema":1,"chapter":{"anchor":"f58e7f656:292701","offset":292701,"i":6,"at":1798629844,"title":"Write about 400 words of plain prose about mountains. No tools.","kind":"prompt","partial":false,"error":false,"response":"Mountains are among the oldest and most visible features of the planet. Most form where tectonic plates push against each other, squeezing and folding rock until it rises thousands of meters above the surrounding land. Others are born from volcanic activity, when molten material builds up over time into cones and ridges. Some are the remains of ancient ranges that wind and water have worn down over millions of years, leaving only the hardest rock standing. Each kind carries the history of the forces that made it.\n\nMountains shape the world far beyond their own slopes. They act as barriers to weather, forcing moist air upward until it cools and drops its rain or snow on one side while leaving the other side dry. This is why deserts often lie in the rain shadow of a range. The snow that collects on their peaks melts through the warmer months and feeds rivers that supply water to farms, cities, and ecosystems far below. Many of the world's great rivers begin as meltwater high in the mountains, carrying minerals \n…\n\nPeople have always been drawn to mountains, for practical and spiritual reasons alike. Mountain passes once served as the routes for trade and migration, and high valleys offered grazing land and protection. Many cultures regard certain peaks as sacred, and their stories often explain the origins of the land and its people. Today, mountains attract climbers, hikers, skiers, and researchers, who come to test their limits or study the processes that shaped the world.\n\nMountains also remind us of time. A rock on a summit may have formed deep underground and been lifted and exposed over geological ages. Fossils of sea creatures are sometimes found near the highest peaks, evidence that these places were once beneath the ocean. Standing on a ridge, one can see the landscape as the result of slow, enormous forces that continue today. Earthquakes and landslides are reminders that mountains are not finished. They are still rising, eroding, and changing, as they have for as long as the earth has had a surface to lift.","response_cut":true,"response_cut_chars":627,"response_offset":299666}}
{"schema":1,"chapter":{"anchor":"f58e7f656:304365","offset":304365,"i":7,"at":1798629850,"title":"how much is four plus four?","kind":"prompt","partial":false,"error":false,"peer":"operator (dch tell)","tell":{"id":"C1","kind":"voice"}}}
{"schema":1,"chapter":{"anchor":"f58e7f656:306808","offset":306808,"i":8,"at":1798629850,"title":"and how much is nine minus two?","kind":"prompt","partial":false,"error":false,"peer":"operator (dch tell)","tell":{"id":"C2","kind":"voice"}}}
{"schema":1,"chapter":{"anchor":"f58e7f656:304365","offset":304365,"i":7,"at":1798629850,"title":"how much is four plus four?","kind":"prompt","partial":false,"error":false,"peer":"operator (dch tell)","tell":{"id":"C1","kind":"voice"},"reply":"Four plus four is eight. Nine minus two is seven.","reply_offset":317037}}
{"schema":1,"chapter":{"anchor":"f58e7f656:306808","offset":306808,"i":8,"at":1798629850,"title":"and how much is nine minus two?","kind":"prompt","partial":false,"error":false,"peer":"operator (dch tell)","tell":{"id":"C2","kind":"voice"},"response":"Four plus four is eight. Nine minus two is seven.","reply":"Four plus four is eight. Nine minus two is seven.","response_offset":317037,"reply_offset":317037}}

"""#
