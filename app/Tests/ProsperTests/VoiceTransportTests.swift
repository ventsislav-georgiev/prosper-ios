import XCTest
import Network
@testable import Prosper

/// #3331: `tell` over the wire, its text and id checks, and what a session says about voice.
final class VoiceTransportTests: XCTestCase {
    private var listeners: [NWListener] = []
    private let id = "0123456789abcdef0123456789abcdef"

    override func tearDown() {
        listeners.forEach { $0.cancel() }
        listeners = []
        super.tearDown()
    }

    /// What a fake Mac does with one connection.
    private enum Act {
        case say([(UInt8, String)])       // these frames, once the text is there
        case refuse(String)               // a 0x13 and the end, on the 0x30 alone
        case drop                         // the end, once the text is there
        case hang
        case now([(UInt8, String)]), dropNow   // the same on the 0x30 alone, for a verb without a text
    }

    /// A Mac that does `acts` in turn, one a connection (the last one again after that). `got`: the frames of each.
    private func mac(_ acts: Act...) async throws -> (ProsperTransport, Box<[[(UInt8, Data)]]>, NWListener) {
        let got = Box<[[(UInt8, Data)]]>([])
        let listener = try loopbackServer { c in
            let n = got.v.count
            got.v.append([])
            let act = acts[min(n, acts.count - 1)], buf = Box(Data())
            func read() {
                c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, err in
                    if let d { buf.v.append(d) }
                    while let f = try? FrameCodec.pop(&buf.v) {
                        got.v[n].append(f)
                        switch (f.0, act) {
                        case (0x30, .refuse(let why)):
                            c.send(content: FrameCodec.encode(0x13, Data(why.utf8)), isComplete: true, completion: .idempotent)
                        case (0x38, .say(let frames)):
                            for (t, p) in frames { c.send(content: FrameCodec.encode(t, Data(p.utf8)), completion: .idempotent) }
                        case (0x38, .drop): c.cancel(); return
                        case (0x30, .now(let frames)):
                            for (t, p) in frames { c.send(content: FrameCodec.encode(t, Data(p.utf8)), completion: .idempotent) }
                        case (0x30, .dropNow): c.cancel(); return
                        default: break
                        }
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
        t.tellTimes = .init(connect: 0.3, window: 1, pause: 0.05, answer: 5)
        return (t, got, listener)
    }

    private func line(_ told: String, id: String? = nil, stored: String = #""stored":true"#) -> String {
        #"{"id":"\#(id ?? self.id)","kind":"voice",\#(stored),"told":{\#(told)}}"# + "\n"
    }

    private func answer(_ exit: Int, _ told: String, id: String? = nil, stored: String = #""stored":true"#) -> Act {
        .say([(0x31, line(told, id: id, stored: stored)), (0x33, #"{"exit":\#(exit)}"#)])
    }

    private let ok = #""session":"api","via":"native","ok":true"#
    private func no(_ why: String) -> String { #""session":"api","via":"native","ok":false,"why":"\#(why)""# }

    // MARK: - The request

    func testTheTextGoesInItsOwnFrameAndNeverInArgv() async throws {
        let (t, got, _) = try await mac(answer(0, ok))
        let text = "Ship it after lunch.\n\tДобре."
        let r = await t.tell(name: "api", id: id, text: text)
        XCTAssertEqual(r, .told(again: false, stored: true, why: nil))
        XCTAssertEqual(got.v.count, 1)
        XCTAssertEqual(got.v[0].map(\.0), [0x30, 0x38])
        let head = try XCTUnwrap(JSONSerialization.jsonObject(with: got.v[0][0].1) as? NSDictionary)
        XCTAssertEqual(head, ["argv": ["--tell", "api", "--id", id, "--kind", "voice", "-", "--json"], "stdin": text.utf8.count])
        XCTAssertEqual(got.v[0][1].1, Data(text.utf8))
    }

    func testTheLongestTextIsOneFrame() async throws {
        let (t, got, _) = try await mac(answer(0, ok))
        let text = String(repeating: "я", count: VoiceMessage.maxBytes / 2)
        let r = await t.tell(name: "api", id: id, text: text)
        XCTAssertEqual(r, .told(again: false, stored: true, why: nil))
        XCTAssertEqual(got.v[0].map(\.0), [0x30, 0x38])
        XCTAssertEqual(got.v[0][1].1.count, 12_000)
        XCTAssertLessThan(VoiceMessage.maxBytes, 64 << 10, "a 0x38 holds 64 KiB")
    }

    func testABadTextOrIdSendsNothing() async throws {
        let (t, got, _) = try await mac(answer(0, ok))
        for (text, problem) in [("", VoiceMessage.Problem.empty), (" \n\t", .empty), ("a\u{1B}b", .control), ("a\r\nb", .control),
                                ("a\u{0}", .control), ("a\u{7F}", .control), ("a\u{85}b", .control),
                                (String(repeating: "x", count: 12_001), .tooLong), (String(repeating: "я", count: 6_001), .tooLong)] {
            let r = await t.tell(name: "api", id: id, text: text)
            XCTAssertEqual(r, .refused(.text(problem), stored: false))
        }
        for bad in ["", String(id.dropLast()), id + "0", id.uppercased(), "0123456-89abcdef0123456789abcdef", UUID().uuidString.lowercased()] {
            let r = await t.tell(name: "api", id: bad, text: "Hello")
            XCTAssertEqual(r, .refused(.badId, stored: false))
        }
        XCTAssertEqual(got.v.count, 0, "no connection was made")
        XCTAssertTrue(VoiceMessage.isId(VoiceMessage.newId()))
        XCTAssertNotEqual(VoiceMessage.newId(), VoiceMessage.newId())
    }

    // MARK: - dch's answers

    func testEachAnswerOfDch() async throws {
        let notStored = #""stored":false,"why":"no_command""#
        for (act, want) in [
            (answer(0, ok + #","again":true"#), TellResult.told(again: true, stored: true, why: nil)),
            (answer(0, ok, stored: notStored), .told(again: false, stored: false, why: "no_command")),
            (answer(0, ok, stored: #""stored":false,"why":"id_taken","detail":"x""#), .told(again: false, stored: false, why: "id_taken")),
            (answer(3, no("not_claude")), .refused(.notClaude, stored: true)),
            (answer(3, no("no_inbox"), stored: notStored), .refused(.noInbox, stored: false)),
            (answer(3, no("id_taken")), .refused(.idTaken, stored: true)),
            (answer(3, no("no_session")), .refused(.notTold("no_session"), stored: true)),
            (.say([(0x32, "dch: bad usage"), (0x33, #"{"exit":2}"#)]), .refused(.usage, stored: false)),
            (.say([(0x33, #"{"exit":6}"#)]), .refused(.oldMac, stored: false)),
            (answer(0, #""session":"web","ok":true"#), .refused(.otherSession, stored: true)),
            (answer(3, #""session":"web","ok":false,"why":"no_inbox""#), .refused(.otherSession, stored: true)),
        ] {
            let (t, got, _) = try await mac(act)
            let r = await t.tell(name: "api", id: id, text: "Hello")
            XCTAssertEqual(r, want)
            XCTAssertEqual(got.v.count, 1, "\(want): a sure answer is not asked for again")
        }
    }

    /// Three lines as dch 1.315.0 wrote them: told, told before, and the id taken by another text.
    func testDchsOwnAnswers() {
        let lines = #"""
            {"id":"C1","kind":"voice","stored":true,"told":{"session":"real4","via":"native","ok":true}}
            {"id":"C2","kind":"voice","stored":true,"told":{"session":"real4","via":"native","ok":true,"again":true}}
            {"id":"C2","kind":"voice","stored":true,"told":{"session":"real4","via":"native","ok":false,"why":"id_taken"}}
            """#.split(separator: "\n").map { Data(($0 + "\n").utf8) }
        XCTAssertEqual(VoiceMessage.result(stdout: lines[0], exit: 0, why: nil, name: "real4", id: "C1"), .told(again: false, stored: true, why: nil))
        XCTAssertEqual(VoiceMessage.result(stdout: lines[1], exit: 0, why: nil, name: "real4", id: "C2"), .told(again: true, stored: true, why: nil))
        XCTAssertEqual(VoiceMessage.result(stdout: lines[2], exit: 3, why: nil, name: "real4", id: "C2"), .refused(.idTaken, stored: true))
    }

    func testAnUnsureAnswerIsAskedOnceMoreAndIsNeverAFailure() async throws {
        for act in [
            .say([(0x33, #"{"exit":7}"#)]), answer(7, ok), answer(1, ok), answer(143, ok), answer(1, #""session":"web","ok":true"#),
            .say([(0x33, #"{"exit":0}"#)]), .say([(0x31, "not json"), (0x33, #"{"exit":0}"#)]),
            .say([(0x33, #"{"exit":2,"why":"timeout"}"#)]),
            .say([(0x31, line(ok)), (0x33, #"{"exit":2,"why":"cancel"}"#)]),
            answer(0, no("no_inbox")), answer(3, ok),
            answer(0, ok, id: "ffffffffffffffffffffffffffffffff"),
        ] as [Act] {
            let (t, got, _) = try await mac(act)
            let r = await t.tell(name: "api", id: id, text: "Hello")
            XCTAssertEqual(r, .unknown, "\(act)")
            XCTAssertEqual(got.v.count, 2, "\(act)")
        }
    }

    func testARefusedRequestRanNothing() async throws {
        for why in [#"{"message":"ctl does not run --tell"}"#, #"{"code":"denied","message":"ctl does not run --tell"}"#] {
            let (t, got, _) = try await mac(.refuse(why))
            let r = await t.tell(name: "api", id: id, text: "Hello")
            XCTAssertEqual(r, .refused(.server("ctl does not run --tell"), stored: false))
            XCTAssertEqual(got.v.count, 1)
        }
    }

    // MARK: - A lost link

    func testLostBeforeTheTextTriesAgainWithTheSameId() async throws {
        let (t, _, first) = try await mac(answer(0, ok))
        let port = first.port!
        first.cancel()   // the Mac is away
        try await Task.sleep(nanoseconds: 200_000_000)
        t.tellTimes = .init(connect: 0.2, window: 5, pause: 0.05, answer: 5)
        let sent = Task { await t.tell(name: "api", id: self.id, text: "Hello") }
        try await Task.sleep(nanoseconds: 500_000_000)
        let ids = Box<[String]>([])
        let p = NWParameters.tcp
        p.allowLocalEndpointReuse = true
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        let back = try NWListener(using: p)
        listeners.append(back)
        let reply = line(ok), held = Box<[NWConnection]>([])
        back.newConnectionHandler = { c in
            held.v.append(c)
            c.start(queue: .main)
            let buf = Box(Data())
            func read() {
                c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, err in
                    if let d { buf.v.append(d) }
                    while let f = try? FrameCodec.pop(&buf.v) {
                        if f.0 == 0x30, let o = (try? JSONSerialization.jsonObject(with: f.1)) as? [String: Any],
                           let argv = o["argv"] as? [String] { ids.v.append(argv[3]) }
                        if f.0 == 0x38 {
                            c.send(content: FrameCodec.encode(0x31, Data(reply.utf8)), completion: .idempotent)
                            c.send(content: FrameCodec.encode(0x33, Data(#"{"exit":0}"#.utf8)), completion: .idempotent)
                        }
                    }
                    if done || err != nil { c.cancel() } else { read() }
                }
            }
            read()
        }
        back.start(queue: .main)
        let r = await sent.value
        XCTAssertEqual(r, .told(again: false, stored: true, why: nil))
        XCTAssertEqual(ids.v, [id])
        held.v.forEach { $0.cancel() }
    }

    func testNoConnectionInTheWindowSentNothing() async throws {
        let (t, _, l) = try await mac(answer(0, ok))
        l.cancel()
        try await Task.sleep(nanoseconds: 200_000_000)
        let from = Date()
        let r = await t.tell(name: "api", id: id, text: "Hello")
        XCTAssertEqual(r, .refused(.unreachable, stored: false))
        let took = Date().timeIntervalSince(from)
        XCTAssertGreaterThan(took, 0.6, "it tried again")
        XCTAssertLessThan(took, 4)
    }

    func testLostAfterTheTextSendsTheSameOnceMore() async throws {
        let (t, got, _) = try await mac(.drop, answer(0, ok + #","again":true"#))
        let r = await t.tell(name: "api", id: id, text: "Hello")
        XCTAssertEqual(r, .told(again: true, stored: true, why: nil))
        XCTAssertEqual(got.v.count, 2)
        XCTAssertEqual(got.v[0].map(\.0), [0x30, 0x38])
        XCTAssertEqual(got.v[0].map(\.1), got.v[1].map(\.1), "the same id and text")
    }

    /// The first sending may have told the session, so nothing the second one meets makes it "not told".
    func testAfterALostTextOnlyToldIsCertain() async throws {
        for second in [.drop, .refuse(#"{"message":"no"}"#), answer(3, no("no_inbox")), .say([(0x33, #"{"exit":6}"#)]),
                       answer(0, #""session":"web","ok":true"#)] as [Act] {
            let (t, got, _) = try await mac(.drop, second)
            let r = await t.tell(name: "api", id: id, text: "Hello")
            XCTAssertEqual(r, .unknown, "\(second)")
            XCTAssertEqual(got.v.count, 2, "\(second): once more, not again and again")
        }
    }

    func testTheMacGoneAfterTheTextIsNotKnown() async throws {
        let (t, got, l) = try await mac(.hang)
        t.tellTimes.answer = 0.4
        let sent = Task { await t.tell(name: "api", id: self.id, text: "Hello") }
        let end = Date().addingTimeInterval(3)
        while (got.v.first?.count ?? 0) < 2, Date() < end { try await Task.sleep(nanoseconds: 10_000_000) }
        l.cancel()
        let r = await sent.value
        XCTAssertEqual(r, .unknown)
        XCTAssertEqual(got.v.count, 1)
    }

    func testTheDeadline() async throws {
        XCTAssertEqual(ProsperTransport(host: "127.0.0.1").tellTimes.answer, 12)
        XCTAssertEqual(ProsperTransport(host: "127.0.0.1").tellTimes.window, 10)
        let (t, got, _) = try await mac(.hang)
        t.tellTimes.answer = 0.3
        let from = Date()
        let r = await t.tell(name: "api", id: id, text: "Hello")
        XCTAssertEqual(r, .unknown)
        XCTAssertEqual(got.v.count, 2, "asked once more")
        XCTAssertLessThan(Date().timeIntervalSince(from), 4)
    }

    func testCancelledItStopsAndSendsNoMore() async throws {
        let (t, got, _) = try await mac(.hang)
        let sent = Task { await t.tell(name: "api", id: self.id, text: "Hello") }
        let end = Date().addingTimeInterval(3)
        while (got.v.first?.count ?? 0) < 2, Date() < end { try await Task.sleep(nanoseconds: 10_000_000) }
        let from = Date()
        sent.cancel()
        let r = await sent.value
        XCTAssertEqual(r, .unknown)
        XCTAssertLessThan(Date().timeIntervalSince(from), 2, "the answer's deadline is 5 s here")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(got.v.count, 1)
    }

    // MARK: - The interrupt (#3333)

    private func stop(_ exit: Int, _ line: String) -> Act { .now([(0x31, line + "\n"), (0x33, #"{"exit":\#(exit)}"#)]) }
    private func not(_ why: String) -> String { #"{"session":"api","ok":false,"why":"\#(why)"}"# }

    func testTheInterruptsRequestAndEachAnswer() async throws {
        let ok = #"{"session":"api","ok":true}"#
        for (act, want) in [
            (stop(0, ok), InterruptResult.ok),
            (stop(3, not("not_working")), .refused(.notWorking)), (stop(3, not("prompt")), .refused(.prompt)),
            (stop(3, not("busy")), .refused(.notNow)), (stop(3, not("no_screen")), .refused(.notNow)),
            (stop(3, not("old_master")), .refused(.oldSession)),
            (stop(3, not("not_foreground")), .refused(.other)), (stop(3, not("no_agent")), .refused(.other)),
            (stop(3, not("not_claude")), .refused(.other)), (stop(3, not("no_session")), .refused(.other)),
            (stop(3, not("failed")), .refused(.other)), (stop(3, not("a new one")), .refused(.other)),
            (.now([(0x32, "dch: bad usage"), (0x33, #"{"exit":2}"#)]), .refused(.other)), (.now([(0x33, #"{"exit":6}"#)]), .refused(.other)),
            (.refuse(#"{"message":"ctl does not run --interrupt"}"#), .refused(.other)),
            (.refuse(#"{"code":"denied","message":"no"}"#), .refused(.other)),
            // It may be done: the exit and the line disagree, another session, no line, the server ended it, the link went.
            (stop(3, ok), .unknown), (stop(0, not("busy")), .unknown), (stop(1, ok), .unknown),
            (stop(0, #"{"session":"web","ok":true}"#), .unknown), (stop(3, #"{"session":"web","ok":false,"why":"busy"}"#), .unknown),
            (stop(0, #"{"ok":true}"#), .unknown), (stop(0, "not json"), .unknown), (.now([(0x33, #"{"exit":0}"#)]), .unknown),
            (.now([(0x31, not("busy")), (0x33, #"{"exit":3,"why":"timeout"}"#)]), .unknown),
            (.now([(0x33, #"{"exit":2,"why":"timeout"}"#)]), .unknown), (.dropNow, .unknown),
        ] as [(Act, InterruptResult)] {
            let (t, got, _) = try await mac(act)
            let r = await t.interrupt(name: "api") { true }
            XCTAssertEqual(r, want, "\(act)")
            XCTAssertEqual(got.v.count, 1, "\(act): asked once, whatever comes")
            XCTAssertEqual(got.v.first?.map(\.0), [0x30])
            let o = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(got.v.first?.first?.1)) as? [String: Any])
            XCTAssertEqual(o["argv"] as? [String], ["--interrupt", "api", "--json"])
            XCTAssertEqual(o.count, 1)
        }
    }

    func testAnInterruptNotWantedAnyMoreIsNotSent() async throws {
        let (t, got, l) = try await mac(stop(0, #"{"session":"api","ok":true}"#))
        let r = await t.interrupt(name: "api") { false }
        XCTAssertEqual(r, .dropped)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(got.v.flatMap { $0 }.count, 0)
        // No connection: nothing was sent, and it does not ask.
        l.cancel()
        try await Task.sleep(nanoseconds: 200_000_000)
        let asked = Box(false)
        let away = await t.interrupt(name: "api") { asked.v = true; return true }
        XCTAssertEqual(away, .refused(.other))
        XCTAssertFalse(asked.v)
    }

    func testAnInterruptWithNoAnswerIsNotKnown() async throws {
        let (t, got, _) = try await mac(.hang)
        t.tellTimes.answer = 0.3
        let r = await t.interrupt(name: "api") { true }
        XCTAssertEqual(r, .unknown)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(got.v.count, 1)
    }

    // MARK: - Whether voice works here

    func testWhyASessionHasNoVoice() {
        let all: Set<SessionVerb> = SessionVerb.offered(["ctl-tell", "ctl", "xray"])
        XCTAssertEqual(all, [.ctlTell, .ctl, .xray])
        XCTAssertEqual(SessionVerb.offered(["ctl-interrupt"]), [.ctlInterrupt])
        let claude = DchSession(name: "api", agent: "claude")
        XCTAssertNil(VoiceBlock.block(claude, ops: all))
        XCTAssertNil(VoiceBlock.block(DchSession(name: "api", claudeSessionId: "s1"), ops: all), "an older list names no agent")
        XCTAssertEqual(VoiceBlock.block(DchSession(name: "box:api", agent: "claude"), ops: all), .otherHost)
        XCTAssertEqual(VoiceBlock.block(DchSession(name: "api", agent: "codex"), ops: all), .codex)
        XCTAssertEqual(VoiceBlock.block(DchSession(name: "api"), ops: all), .notAgent)
        for gone in all { XCTAssertEqual(VoiceBlock.block(claude, ops: all.subtracting([gone])), .oldMac, gone.rawValue) }
    }
}
