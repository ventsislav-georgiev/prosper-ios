import Combine
@testable import Prosper
import XCTest

/// #3332: voice mode's states over a fake mic, voice, follow and Mac.
@MainActor
final class VoiceModeRig {
    final class Sound: VoiceSound {
        var onEnded: ((Int) -> Void)?
        var onInterrupted: (() -> Void)?
        var voices: Set<VoiceText.Language> = [.english, .bulgarian]
        var said: [String] = []
        var last = 0
        var talks = false
        var note: (String) -> Void = { _ in }
        func hasVoice(_ language: VoiceText.Language) -> Bool { voices.contains(language) }
        func takeSession() throws { note("sound on") }
        func giveSessionBack() { note("sound off") }
        func say(_ sentence: String, _ language: VoiceText.Language, id: Int) { said.append(sentence); last = id; talks = true }
        func stopAtWord() -> Bool { let was = talks; talks = false; return was }
        func stopNow() { talks = false }
        var keeps: [Bool] = []   // #3698
        func keep(_ on: Bool) { keeps.append(on) }
        func end() { talks = false; onEnded?(last) }
    }

    private static var all: [VoiceModeRig] = []   // a terminal or a timer can outlive its test
    var log: [String] = []
    var state: Dictation.State?
    var ending: VoicePause.Ending?
    let changed = PassthroughSubject<Void, Never>()
    let sound = Sound()
    var expected: [String] = []
    var sent: [(id: String, text: String)] = []
    var answers: [CheckedContinuation<TellResult, Never>] = []
    var follows: [AsyncStream<VoiceEvent>.Continuation] = []
    var stopped = 0
    var clock = Date(timeIntervalSince1970: 1000)
    var awake: [Bool] = []
    var kept: [Bool] = []
    var times: [String] = []
    let defaults = UserDefaults(suiteName: "voice-tests")!
    private(set) var voice: VoiceMode!
    static let ops: Set<SessionVerb> = [.ctlTell, .ctl, .xray]
    /// #3333: each interrupt asked for, as the transport does it: `still` first, at `connect`, then the Mac's answer.
    static let stopOps = ops.union([.ctlInterrupt])
    var asked = 0, requests = 0
    var connecting: [CheckedContinuation<Void, Never>] = []
    var slow = false
    var stops: [CheckedContinuation<InterruptResult, Never>] = []
    var moments: [CheckedContinuation<Void, Never>] = []

    init(_ session: DchSession = DchSession(name: "s", state: "idle", agent: "claude"), ops: Set<SessionVerb> = VoiceModeRig.ops, fresh: Bool = true, ear own: VoiceEar? = nil,
         sound other: VoiceSound? = nil) {
        defer { Self.all.append(self) }
        if fresh { defaults.removePersistentDomain(forName: "voice-tests") }
        sound.note = { [unowned self] in log.append($0) }
        let ear = VoiceEar(start: { [unowned self] id, mode in
            log.append("mic \(mode.rawValue)")
            if state?.id != id || state?.isRunning != true {
                ending = nil
                state = Dictation.State(id: id, phase: .listening, heartbeat: clock)
            }
        }, end: { [unowned self] _ in log.append("mic end") }, cancel: { [unowned self] _ in log.append("mic cancel") },
        state: { [unowned self] in state }, ending: { [unowned self] in ending }, changed: changed.eraseToAnyPublisher(),
        keep: { [unowned self] in kept.append($0) })
        voice = VoiceMode(session: session, ops: ops, parts: .init(ear: own ?? ear, speaker: VoiceSpeaker(sound: other ?? sound), follow: { [unowned self] in
            log.append("follow")
            let (events, c) = AsyncStream<VoiceEvent>.makeStream()
            follows.append(c)
            return VoiceTail(events: events, expect: { [unowned self] in expected.append($0); log.append("expect") }, stop: { [unowned self] in stopped += 1 })
        }, tell: { [unowned self] id, text in
            log.append("tell")
            sent.append((id, text))
            return await withCheckedContinuation { answers.append($0) }
        }, interrupt: { [unowned self] still in
            asked += 1
            if slow { await withCheckedContinuation { connecting.append($0) } }
            guard still() else { return .dropped }
            requests += 1
            log.append("interrupt")
            return await withCheckedContinuation { stops.append($0) }
        }, moment: { [unowned self] in await withCheckedContinuation { moments.append($0) } }, defaults: defaults, now: { [unowned self] in clock }, keepAwake: { [unowned self] in awake.append($0) },
        felt: { [unowned self] in log.append("felt") }, log: { [unowned self] in times.append($0) }))
    }

    func settle() async { for _ in 0..<20 { await Task.yield() }; try? await Task.sleep(nanoseconds: 5_000_000) }
    func on(_ e: VoiceEvent...) async { e.forEach { follows.last!.yield($0) }; await settle() }
    func hear(_ words: String) { state?.tail = words; changed.send() }
    func end(_ words: String, _ why: VoicePause.Ending? = .pause, phase: Dictation.State.Phase = .ended, note: String? = nil) async {
        ending = why
        state?.phase = phase
        state?.tail = ""
        state?.phrases = words.isEmpty ? [] : [words]
        state?.note = note
        changed.send()
        await settle()
    }
    /// A tapped message, up to the Mac's answer.
    func say(_ words: String) async { voice.toggle(); await end(words) }
    func told(_ r: TellResult = .told(again: false, stored: true, why: nil)) async { answers.removeFirst().resume(returning: r); await settle() }
    var id: String { sent.last!.id }
    func stopped(_ r: InterruptResult) async {
        guard !stops.isEmpty else { return XCTFail("no interrupt was asked for") }   // not a crash: the other tests go on
        stops.removeFirst().resume(returning: r)
        await settle()
    }
    func connect() async { connecting.removeFirst().resume(); await settle() }
    func moment() async { moments.removeFirst().resume(); await settle() }
    /// A working session with a message told and not read yet.
    static func waiting(_ words: String = "run the tests", ops: Set<SessionVerb> = stopOps) async -> VoiceModeRig {
        let r = VoiceModeRig(DchSession(name: "s", state: "working", agent: "claude"), ops: ops)
        await r.say(words); await r.told()
        r.voice.stopSpeaking(); r.sound.said = []
        return r
    }
    func later(_ s: TimeInterval) { clock += s; voice.tick() }
}

@MainActor
final class VoiceModeTests: XCTestCase {
    private func answer(_ t: String, _ o: Int = 1, cut: Bool = false) -> VoiceAnswer { VoiceAnswer(text: t, offset: o, cut: cut) }

    func testAMessageFromThePressToTheTurnsEnd() async {
        let r = VoiceModeRig(), v = r.voice!
        XCTAssertEqual(v.phase, .idle)
        v.press()
        XCTAssertEqual(v.phase, .listening)
        XCTAssertEqual(v.status, "Listening…")
        XCTAssertTrue(v.open)
        XCTAssertEqual(r.log, ["follow", "felt", "mic hold"], "the follow opens with the mic")
        v.release()
        XCTAssertEqual(r.log.last, "mic tap")
        r.hear("run the")
        XCTAssertEqual(v.words, "run the")
        r.clock += 2
        r.state?.phase = .transcribing; r.changed.send()
        XCTAssertEqual(v.phase, .finishing)
        XCTAssertEqual(r.log.last, "felt")
        await r.end("run the tests")
        XCTAssertEqual(v.phase, .sending)
        XCTAssertEqual(v.words, "run the tests")
        XCTAssertEqual(Array(r.log.suffix(2)), ["expect", "tell"])
        XCTAssertEqual(r.sent.map(\.text), ["run the tests"])
        XCTAssertEqual(r.expected, [r.id])
        XCTAssertNil(VoiceMessage.problem(r.sent[0].text)); XCTAssertEqual(r.id.count, 32)
        XCTAssertEqual(r.sound.said, [], "nothing is said before the Mac's answer")
        r.clock += 1
        await r.told()
        XCTAssertEqual(v.phase, .delivered)
        XCTAssertEqual(v.status, "Delivered.")
        XCTAssertEqual(r.sound.said, ["Delivered."])
        await r.on(.arrived(id: r.id))
        XCTAssertEqual(v.phase, .reading)
        XCTAssertEqual(v.status, "Read, answering…")
        r.clock += 1
        await r.on(.reply(answer("On it.\n\nNow I'll run them.")), .answered(id: r.id, offset: 1))
        XCTAssertEqual(v.phase, .working)
        XCTAssertEqual(v.answer, "On it.")
        r.sound.end()   // "Delivered." is cut at its word, then the reply
        XCTAssertEqual(r.sound.said, ["Delivered.", "On it."])
        XCTAssertTrue(v.speaking)
        r.sound.end()
        await r.settle()
        XCTAssertFalse(v.speaking)
        await r.on(.response(answer("All pass.\n\nDetails.", 9)), .ended(id: r.id, offset: 9))
        XCTAssertEqual(v.phase, .done)
        XCTAssertEqual(r.sound.said.last, "All pass.")
        XCTAssertEqual(v.answer, "All pass.")
        XCTAssertFalse(v.playable)
        XCTAssertEqual(r.times, ["voice message: listening over 2.00, text 2.00, told 3.00, arrived 3.00, reply 4.00, voice 4.00"], "one line, times only")
    }

    func testTapAndHoldAround035() {
        for (held, wants) in [(0.0, "mic tap"), (0.34, "mic tap"), (0.35, "mic end"), (2, "mic end")] {
            let r = VoiceModeRig()
            r.voice.press(); r.clock += held; r.voice.release()
            XCTAssertEqual(r.log.last, wants, "\(held)")
            r.voice.release()
            XCTAssertEqual(r.log.filter { $0.hasPrefix("mic") }.count, 2, "one release counts")
        }
    }

    func testAReleaseAfterTheEndStartsNothing() async {
        let r = VoiceModeRig()
        r.voice.press()
        r.state?.phase = .off; r.state?.note = "Microphone access is off"   // its news is on the way
        r.voice.release()
        XCTAssertEqual(r.log.filter { $0.hasPrefix("mic") }, ["mic hold"])
        r.changed.send()
        XCTAssertEqual(r.voice.status, "Microphone access is off")
        XCTAssertEqual(r.voice.phase, .idle)
    }

    func testTwoQuickPressesSendWhatWasSaidOnce() async {
        let r = VoiceModeRig()
        r.voice.press(); r.voice.release()
        r.voice.press()
        XCTAssertEqual(r.log.filter { $0.hasPrefix("mic") }, ["mic hold", "mic tap", "mic end"])
        r.voice.release()
        XCTAssertEqual(r.log.last, "mic end")
        r.state?.phase = .finishing; r.changed.send()
        r.voice.press(); r.voice.release()
        XCTAssertEqual(r.log.filter { $0.hasPrefix("mic") }.count, 3, "the text on its way is left alone")
        await r.end("", .asked)
        XCTAssertEqual(r.voice.status, VoiceLine.heardNothing)
        XCTAssertEqual(r.sent.count, 0)
        XCTAssertEqual(r.follows.count, 1)
        // A second finger while held is nothing.
        r.voice.press(); r.voice.press()
        XCTAssertEqual(r.log.last, "mic hold")
        // While it is sent, a press waits.
        r.voice.release(); await r.end("go on")
        r.voice.press()
        XCTAssertEqual(r.voice.phase, .sending)
        XCTAssertEqual(r.log.last, "tell")
    }

    func testOnlyAPauseOrTheirOwnEndSends() async {
        let cases: [(String, VoicePause.Ending?, Dictation.State.Phase, String?, Bool, String?)] = [
            ("go", .pause, .ended, nil, true, nil), ("go", .asked, .ended, nil, true, nil),
            ("go", .tooLong, .ended, nil, false, "Send"), ("go", nil, .ended, nil, false, "Send"),
            ("go", .pause, .off, "A call", false, "Send"), ("", .noSpeech, .ended, nil, false, nil),
            ("  ", .pause, .ended, nil, false, nil), ("", nil, .off, "The mic is off", false, nil),
        ]
        for (words, why, phase, note, sends, button) in cases {
            let r = VoiceModeRig()
            r.voice.toggle()
            await r.end(words, why, phase: phase, note: note)
            let name = "\(words) \(String(describing: why)) \(phase)"
            XCTAssertEqual(r.sent.count, sends ? 1 : 0, name)
            XCTAssertEqual(r.voice.sendTitle, button, name)
            XCTAssertEqual(r.voice.phase, sends ? .sending : button == nil ? .idle : .failed, name)
            if button != nil { XCTAssertEqual(r.voice.words, "go", "kept: \(name)") }
            if why == .tooLong { XCTAssertEqual(r.voice.status, "That was over 3 minutes. Nothing was sent.") }
            if phase == .off, button != nil { XCTAssertEqual(r.voice.status, "A call. Nothing was sent."); XCTAssertEqual(r.sound.said, []) }
            guard button != nil else { continue }
            r.voice.sendAgain()
            await r.settle()
            XCTAssertEqual(r.sent.map(\.text), ["go"], name)
        }
    }

    func testAnotherDictationTakesTheMic() async {
        let r = VoiceModeRig()
        r.voice.toggle()
        r.state = Dictation.State(id: UUID(), phase: .ended, heartbeat: r.clock, phrases: ["someone else's"])
        r.ending = .pause
        r.changed.send()
        await r.settle()
        XCTAssertEqual(r.voice.phase, .idle)
        XCTAssertEqual(r.sent.count, 0)
    }

    func testThePhonesOwnLines() {
        func d(_ l: VoiceText.Language, _ s: String?, _ t: String? = nil, _ q: Int = 0) -> String { VoiceLine.delivered(l, state: s, title: t, questions: q).shown }
        XCTAssertEqual(d(.english, "idle"), "Delivered.")
        XCTAssertEqual(d(.bulgarian, nil), "Доставено.")
        XCTAssertEqual(d(.english, "working", "Fix the flaky build.", 2), "Delivered. It is working on Fix the flaky build. It answers when this step ends.")
        XCTAssertEqual(d(.english, "working"), "Delivered. It is working. It answers when this step ends.")
        XCTAssertEqual(d(.bulgarian, "working", "Fix the flaky build"), "Доставено. Работи по Fix the flaky build. Ще отговори, когато стъпката свърши.")
        XCTAssertEqual(d(.english, "blocked", "x", 2), "Delivered. It is waiting for you on the screen. Voice cannot answer that.")
        XCTAssertEqual(d(.bulgarian, "blocked"), "Доставено. Чака те на екрана. С глас не може да се отговори на това.")
        XCTAssertEqual(d(.english, "idle", nil, 2), "Delivered. It also has 2 open questions; name one to answer it.")
        XCTAssertEqual(d(.english, "done", nil, 1), "Delivered. It also has 1 open question; name it to answer it.")
        XCTAssertEqual(d(.bulgarian, "idle", nil, 2), "Доставено. Има и 2 отворени въпроса; назови въпроса, за да отговориш.")
        XCTAssertEqual(d(.bulgarian, "idle", nil, 1), "Доставено. Има и 1 отворен въпрос; назови го, за да отговориш.")
        // The English voice is never given Cyrillic; the card shows it.
        let mixed = VoiceLine.delivered(.english, state: "working", title: "Оправи теста", questions: 0)
        XCTAssertTrue(mixed.shown.contains("on Оправи теста."))
        XCTAssertEqual(mixed.said, "Delivered. It is working. It answers when this step ends.")
        XCTAssertTrue(VoiceLine.delivered(.english, state: "working", title: "Read https://example.com/a/b", questions: 0).said.contains("Read a link."))
        XCTAssertEqual(VoiceLine.noAnswer(.bulgarian), "Още няма отговор. Не знам дали е прочела съобщението.")
        XCTAssertEqual(VoiceLine.finished(.bulgarian), "Приключи без отговор.")
        XCTAssertEqual(VoiceLine.unknown(.bulgarian), "Не знам дали пристигна.")
    }

    func testTheLineIsInTheirLanguageAndNamesTheWork() async {
        let r = VoiceModeRig(DchSession(name: "s", state: "working", agent: "claude"))
        r.voice.toggle()
        await r.on(.title("Fix the build"))
        await r.end("пусни тестовете")
        await r.told()
        XCTAssertEqual(r.sound.said, ["Доставено."])
        XCTAssertEqual(r.voice.status, "Доставено. Работи по Fix the build. Ще отговори, когато стъпката свърши.")
        await r.on(.arrived(id: r.id), .reply(answer("Пускам ги.")), .answered(id: r.id, offset: 1))
        r.sound.end()
        XCTAssertEqual(r.sound.said, ["Доставено.", "Пускам ги."], "the reply comes in place of the rest of the line")
    }

    func testQuestionsAreNamedOncePerOpening() async {
        let r = VoiceModeRig()
        r.voice.questions = 2
        await r.say("one"); await r.told()
        XCTAssertTrue(r.voice.status.contains("2 open questions"))
        await r.say("two"); await r.told()
        XCTAssertEqual(r.voice.status, "Delivered.")
        r.voice.close()
        await r.say("three"); await r.told()
        XCTAssertTrue(r.voice.status.contains("2 open questions"))
    }

    func testRefusalsAndTheUnknown() async {
        let cases: [(TellResult, String, String?)] = [
            (.refused(.unreachable, stored: false), "Not sent. Your Mac could not be reached.", "Send Again"),
            (.refused(.server("busy"), stored: false), "Not sent. busy", "Send Again"),
            (.refused(.text(.tooLong), stored: false), "Not sent. The message is too long.", nil),
            (.refused(.badId, stored: false), "Not sent.", nil),
            (.refused(.oldMac, stored: false), "Not delivered. Update Prosper on your Mac to use voice.", nil),
            (.refused(.notClaude, stored: true), "Not delivered. Voice works with Claude sessions for now. It is saved in the ledger.", nil),
            (.refused(.noInbox, stored: false), "Not delivered. The session takes no messages now.", "Send Again"),
            (.refused(.notTold("no_agent"), stored: false), "Not delivered.", "Send Again"),
            (.refused(.idTaken, stored: false), "Not delivered.", "Send Again"),
            (.refused(.otherSession, stored: false), "Not delivered.", nil), (.refused(.usage, stored: false), "Not delivered.", nil),
            (.unknown, "I don't know if it arrived.", "Send Again"),
        ]
        for (result, line, button) in cases {
            let r = VoiceModeRig()
            await r.say("go"); await r.told(result)
            XCTAssertEqual(r.voice.phase, .failed, line)
            XCTAssertEqual(r.voice.status, line)
            XCTAssertEqual(r.voice.sendTitle, button, line)
            XCTAssertEqual(r.voice.words, "go")
            r.sound.end(); r.sound.end()
            XCTAssertFalse(r.sound.said.joined().contains("busy"), "the server's words are not said")
            r.voice.sendAgain(); await r.settle()
            guard button != nil else { XCTAssertEqual(r.sent.count, 1, line); continue }
            XCTAssertEqual(r.sent.count, 2, line)
            XCTAssertEqual(r.sent[0].id == r.sent[1].id, result != .refused(.idTaken, stored: false), line)
            XCTAssertEqual(r.expected.last, r.id)
            await r.told(.told(again: true, stored: true, why: nil))
            XCTAssertEqual(r.voice.phase, .delivered)
        }
    }

    func testAnUnknownThatArrivesIsNoError() async {
        let r = VoiceModeRig()
        await r.say("go"); await r.told(.unknown)
        await r.on(.arrived(id: r.id))
        XCTAssertEqual(r.voice.phase, .reading)
        XCTAssertNil(r.voice.sendTitle)
        // In the transcript before the Mac's answer was lost.
        await r.say("more"); await r.on(.arrived(id: r.id))
        XCTAssertEqual(r.voice.phase, .reading)
        await r.told(.unknown)
        XCTAssertEqual(r.voice.phase, .reading)
    }

    /// #3367: the message is in the transcript while the Mac's answer to the tell is out: the mic is free, and that
    /// answer changes nothing on the card, whichever it is and however far the message got.
    func testALateAnswerToTheTellIsNoNews() async {
        let late: [TellResult] = [.told(again: false, stored: true, why: nil), .refused(.unreachable, stored: false), .refused(.notTold("no_agent"), stored: true), .unknown]
        for result in late {
            for upTo in 0...3 {
                let r = VoiceModeRig(), name = "\(result) \(upTo)"
                r.voice.questions = 2
                await r.say("go")
                XCTAssertEqual(r.voice.phase, .sending)
                await r.on(.arrived(id: r.id))
                XCTAssertEqual(r.voice.phase, .reading, name)
                if upTo == 1 || upTo == 2 { await r.on(.reply(answer("Yes.")), .answered(id: r.id, offset: 1)) }
                if upTo == 2 { await r.on(.ended(id: r.id, offset: 1)) }
                if upTo == 3 { await r.on(.ended(id: r.id, offset: 1)) }   // no text
                r.sound.end(); await r.settle()
                let v = r.voice!, was = (v.phase, v.status, v.answer), said = r.sound.said
                XCTAssertEqual(was.0, [.reading, .working, .done, .done][upTo], name)
                XCTAssertEqual(said, [[], ["Yes."], ["Yes."], ["It finished without a spoken answer."]][upTo], name)
                r.clock += 3
                await r.told(result)
                XCTAssertEqual(v.phase, was.0, name)
                XCTAssertEqual(v.status, was.1, name)
                XCTAssertEqual(v.answer, was.2, name)
                XCTAssertNil(v.sendTitle, name)
                r.sound.end()
                // Only read so far: "Delivered" is still worth hearing for one who doesn't look.
                var told = false
                if case .told = result { told = upTo == 0 }
                XCTAssertEqual(r.sound.said, told ? ["Delivered.", "It also has 2 open questions; name one to answer it."] : said, name)
            }
        }
    }

    func testASecondMessageWhileTheFirstsTellIsOut() async {
        for result in [TellResult.told(again: false, stored: true, why: nil), .refused(.unreachable, stored: false), .unknown] {
            let r = VoiceModeRig(), name = "\(result)"
            await r.say("one")
            let first = r.id
            await r.on(.arrived(id: first), .reply(answer("Yes.")), .answered(id: first, offset: 1), .ended(id: first, offset: 1))
            r.sound.end(); await r.settle()
            r.voice.press()
            XCTAssertEqual(r.voice.phase, .listening, name)
            r.voice.release(); await r.end("two")
            XCTAssertEqual(r.sent.map(\.text), ["one", "two"], name)
            XCTAssertEqual(r.answers.count, 2)
            await r.told(result)   // the first's
            XCTAssertEqual(r.voice.phase, .sending, name)
            XCTAssertEqual(r.voice.status, "Sending…", name)
            XCTAssertEqual(r.voice.words, "two")
            XCTAssertNil(r.voice.sendTitle, name)
            XCTAssertEqual(r.sound.said, ["Yes."], name)
            await r.told()
            XCTAssertEqual(r.voice.phase, .delivered, name)
            XCTAssertEqual(r.sound.said, ["Yes.", "Delivered."], name)
        }
    }

    /// The first is only read when the second goes: its late "told" is not said over the second.
    func testALateToldOfAnEarlierMessageIsNotSaid() async {
        let r = VoiceModeRig()
        await r.say("one"); await r.on(.arrived(id: r.id))
        await r.say("two")
        await r.told()
        XCTAssertEqual(r.voice.phase, .sending)
        XCTAssertEqual(r.sound.said, [])
        await r.told()
        XCTAssertEqual(r.sound.said, ["Delivered."])
    }

    /// The line waits for the Mac's answer, and there is one, also when that comes while the mic is on or never.
    func testTheLogLineKeepsALateTold() async {
        let r = VoiceModeRig()
        await r.say("go"); r.clock += 1
        await r.on(.arrived(id: r.id), .reply(answer("Yes.")), .answered(id: r.id, offset: 1))
        XCTAssertEqual(r.times, [])
        r.clock += 2
        await r.on(.ended(id: r.id, offset: 1)); r.clock += 1
        await r.told()
        let line = "voice message: listening over 0.00, text 0.00, told 4.00, arrived 1.00, reply 1.00, voice 1.00"
        XCTAssertEqual(r.times, [line])
        r.voice.close()
        XCTAssertEqual(r.times, [line])

        await r.say("go"); r.clock += 1
        await r.on(.arrived(id: r.id), .reply(answer("Yes.")), .answered(id: r.id, offset: 1))
        r.sound.end(); r.clock += 3
        r.voice.toggle(); await r.told()
        XCTAssertEqual(r.times.count, 1)
        await r.end("", .noSpeech)
        r.voice.close()
        XCTAssertEqual(r.times, [line, line])

        await r.say("go"); r.clock += 1
        await r.on(.arrived(id: r.id), .reply(answer("Yes.")), .answered(id: r.id, offset: 1))
        r.voice.close(); await r.told()
        XCTAssertEqual(r.times.count, 3)
        XCTAssertTrue(r.times[2].contains("told -, arrived 1.00"), r.times[2])
    }

    /// The list said the turn is over, then the transcript, then the Mac answers the tell.
    func testAnEndWithoutTextIsSaidOnce() async {
        let r = VoiceModeRig()
        await r.say("go"); await r.on(.arrived(id: r.id))
        r.voice.session.state = "working"; r.voice.session.state = "idle"
        r.later(5)
        XCTAssertEqual(r.voice.phase, .done)
        XCTAssertEqual(r.sound.said, ["It finished without a spoken answer."])
        r.sound.end()
        await r.on(.ended(id: r.id, offset: 1)); r.sound.end()
        await r.told(); r.sound.end()
        r.later(100)
        XCTAssertEqual(r.voice.phase, .done)
        XCTAssertEqual(r.voice.status, "It finished without a spoken answer.")
        XCTAssertEqual(r.sound.said.count, 1)
    }

    func testAReplyBeforeToldIsSaidAndDeliveredIsNot() async {
        let r = VoiceModeRig()
        await r.say("go")
        await r.on(.arrived(id: r.id), .reply(answer("Yes.")), .answered(id: r.id, offset: 1))
        XCTAssertEqual(r.sound.said, ["Yes."])
        XCTAssertEqual(r.voice.phase, .working)
        await r.told()
        XCTAssertEqual(r.voice.phase, .working)
        r.sound.end()
        XCTAssertEqual(r.sound.said, ["Yes."])
    }

    func testReplyAndResponseOnceEach() async {
        let r = VoiceModeRig()
        await r.say("go"); await r.told()
        r.sound.end()
        await r.on(.arrived(id: r.id), .reply(answer("First.")), .answered(id: r.id, offset: 1), .response(answer("Last.", 5)), .ended(id: r.id, offset: 5))
        XCTAssertEqual(r.sound.said, ["Delivered.", "First."], "the end waits for the reply")
        r.sound.end()
        XCTAssertEqual(r.sound.said, ["Delivered.", "First.", "Last."])
        XCTAssertEqual(r.voice.phase, .done)
        r.sound.end()
        // The same words at the end are not said again; a new message's are.
        await r.say("again"); await r.told(); r.sound.end()
        await r.on(.arrived(id: r.id), .reply(answer("Done.", 7)), .answered(id: r.id, offset: 7), .response(answer("Done.", 8)), .ended(id: r.id, offset: 8))
        r.sound.end()
        XCTAssertEqual(r.sound.said.filter { $0 == "Done." }.count, 1)
        await r.say("once more"); await r.told(); r.sound.end()
        await r.on(.arrived(id: r.id), .reply(answer("Done.", 11)), .answered(id: r.id, offset: 11))
        XCTAssertEqual(r.sound.said.filter { $0 == "Done." }.count, 2)
    }

    func testOneReplyForTwoMessages() async {
        let r = VoiceModeRig()
        await r.say("one"); await r.told()
        let first = r.id
        await r.say("two"); await r.told()
        r.sound.end()
        await r.on(.arrived(id: first), .arrived(id: r.id), .reply(answer("Both.")), .answered(id: first, offset: 1), .answered(id: r.id, offset: 1),
                   .ended(id: first, offset: 1), .ended(id: r.id, offset: 1))
        XCTAssertEqual(r.sound.said.filter { $0 == "Both." }.count, 1)
        XCTAssertEqual(r.voice.phase, .done)
        XCTAssertEqual(r.times.count, 2)
        r.later(200)
        XCTAssertFalse(r.sound.said.contains { $0.contains("No answer") })
    }

    func testACutResponseIsSaidToItsLastSentence() async {
        let r = VoiceModeRig()
        await r.say("go"); await r.told(); r.sound.end()
        await r.on(.arrived(id: r.id), .response(answer("It works. The rest of this is lo\n…\nthe very end", 3, cut: true)), .ended(id: r.id, offset: 3))
        XCTAssertEqual(r.voice.answer, "It works.")
    }

    func testAnAnswerWaitsWhileTheMicIsOn() async {
        let r = VoiceModeRig()
        await r.say("one"); await r.told()
        let first = r.id
        r.voice.toggle()
        await r.on(.arrived(id: first), .reply(answer("Ready.")), .answered(id: first, offset: 1))
        XCTAssertEqual(r.sound.said, ["Delivered."])
        XCTAssertEqual(r.voice.phase, .listening)
        await r.end("", .noSpeech)
        XCTAssertEqual(r.sound.said, ["Delivered.", "Ready."])
        XCTAssertEqual(r.voice.phase, .working)
        r.voice.toggle()
        await r.on(.response(answer("All done.", 4)), .ended(id: first, offset: 4))
        XCTAssertEqual(r.sound.said.last, "Ready.")
        r.voice.stopListening()
        XCTAssertEqual(r.sound.said.last, "All done.", "a dropped recording lets it out too")
    }

    func testAPressWhileSpeakingStopsTheVoiceFirst() async {
        let r = VoiceModeRig()
        await r.say("go"); await r.told()
        await r.on(.arrived(id: r.id), .reply(answer("One. Two.")), .answered(id: r.id, offset: 1))
        r.log = []
        r.voice.press()
        XCTAssertEqual(r.log, ["sound off", "felt", "mic hold"])
        r.voice.play()
        XCTAssertEqual(r.sound.said, ["Delivered."], "nothing is said while the mic is on")
        r.voice.release(); await r.end("", .asked)
        XCTAssertEqual(r.sound.said, ["Delivered."], "a stopped reply is not taken up by itself")
        XCTAssertTrue(r.voice.playable)
        r.voice.play()
        XCTAssertEqual(r.sound.said.last, "One.")
        XCTAssertFalse(r.voice.playable)
        r.voice.stopSpeaking()
        XCTAssertTrue(r.voice.playable)
        r.voice.play(); r.sound.end(); r.sound.end(); await r.settle()
        XCTAssertFalse(r.voice.playable, "heard to its end")
    }

    func testACallAndAMissingVoiceKeepTheText() async {
        let r = VoiceModeRig()
        await r.say("go"); await r.told(); r.sound.end()
        await r.on(.arrived(id: r.id), .reply(answer("One.")), .answered(id: r.id, offset: 1))
        r.sound.onInterrupted?()
        XCTAssertEqual(r.voice.answer, "One.")
        XCTAssertTrue(r.voice.playable)
        r.sound.voices = [.english]
        await r.on(.response(answer("Готово е.", 2)), .ended(id: r.id, offset: 2))
        XCTAssertEqual(r.voice.answer, "Готово е.")
        XCTAssertFalse(r.sound.said.contains("Готово е."))
        XCTAssertEqual(r.voice.status, VoiceLine.noVoice)
    }

    /// #3743: from iOS's news to the card.
    func testHeadphonesTakenAwayLeaveTheAnswerToPlay() async throws {
        let center = NotificationCenter()
        let sound = NoSession(LiveVoice(center: center) { VoiceSpeechTests.FakeSynthesizer() })
        var said: [String] = []
        sound.note = { said.append($0) }
        let r = VoiceModeRig(sound: sound)
        func lose() async throws { FakeRoute.post(center); try await Task.sleep(nanoseconds: 50_000_000) }
        r.voice.press(); r.hear("go")
        let log = r.log
        try await lose()
        XCTAssertEqual(r.voice.phase, .listening, "the mic's own end is the dictation's")
        XCTAssertEqual(r.log, log)
        XCTAssertEqual(said, [])
        r.voice.release(); await r.end("go"); await r.told()
        await r.on(.arrived(id: r.id), .reply(answer("One. Two.")), .answered(id: r.id, offset: 1))
        try await lose()
        XCTAssertFalse(r.voice.speaking)
        XCTAssertEqual(r.voice.answer, "One. Two.")
        XCTAssertTrue(r.voice.playable)
        said = []
        FakeRoute.post(center, .newDeviceAvailable, from: [.builtInSpeaker])
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(said, [], "nor when they are back")
        r.voice.play()
        XCTAssertEqual(said, ["take", "en One."])
        XCTAssertFalse(r.voice.playable)
        try await lose()
        XCTAssertTrue(r.voice.playable)
        said = []
        await r.on(.response(answer("Three.", 2)), .ended(id: r.id, offset: 2))
        XCTAssertEqual(said, ["take", "en Three."], "the next answer is read, as after a call")
        r.voice.close()
    }

    func testMuteIsRememberedAndShowsTheText() async {
        let r = VoiceModeRig()
        await r.say("go"); await r.told()
        r.voice.muted = true
        XCTAssertFalse(r.sound.talks)
        await r.on(.arrived(id: r.id), .reply(answer("One.")), .answered(id: r.id, offset: 1))
        XCTAssertEqual(r.sound.said, ["Delivered."])
        XCTAssertEqual(r.voice.answer, "One.")
        let again = VoiceModeRig(fresh: false)
        XCTAssertTrue(again.voice.muted)
        await again.say("go"); await again.told()
        XCTAssertEqual(again.sound.said, [])
        again.voice.muted = false
        XCTAssertFalse(VoiceModeRig(fresh: false).voice.muted)
    }

    func testNoAnswerAfterAMinuteOnce() async {
        let r = VoiceModeRig()
        await r.say("go"); await r.told(); r.sound.end()
        r.later(59)
        XCTAssertEqual(r.sound.said.count, 1)
        r.voice.session.state = "working"
        r.later(2)
        XCTAssertEqual(r.sound.said.count, 1, "it works")
        r.voice.session.state = "idle"
        r.later(4)
        XCTAssertEqual(r.sound.said.count, 1, "it only just stopped")
        r.later(1)
        XCTAssertEqual(r.sound.said.last, "No answer yet.")
        XCTAssertEqual(r.voice.status, "No answer yet. I don't know if it read the message.")
        r.sound.end(); r.sound.end()
        r.later(100)
        XCTAssertEqual(r.sound.said.count, 3, "once")
        await r.on(.arrived(id: r.id))
        XCTAssertEqual(r.voice.phase, .reading)
    }

    func testATurnThatEndsWithoutText() async {
        let r = VoiceModeRig()
        await r.say("go"); await r.told(); r.sound.end()
        await r.on(.arrived(id: r.id))
        r.later(30)
        XCTAssertEqual(r.voice.phase, .reading, "the list may be behind")
        r.voice.session.state = "working"
        r.voice.session.state = "blocked"
        r.later(90)
        XCTAssertEqual(r.voice.phase, .reading, "a prompt is no end")
        r.voice.session.state = "idle"
        r.later(5)
        XCTAssertEqual(r.voice.phase, .done)
        XCTAssertEqual(r.voice.status, "It finished without a spoken answer.")
        XCTAssertEqual(r.sound.said.last, "It finished without a spoken answer.")
        // An end whose text dch left out.
        await r.say("more"); await r.told(); r.sound.end()
        await r.on(.arrived(id: r.id), .answered(id: r.id, offset: 40), .ended(id: r.id, offset: 40))
        XCTAssertEqual(r.voice.status, "It finished without a spoken answer.")
        // Over before the Mac said "told".
        await r.say("quick"); await r.on(.arrived(id: r.id), .ended(id: r.id, offset: 50))
        XCTAssertEqual(r.voice.phase, .done)
        let before = r.sound.said.count - 1
        await r.told(); r.sound.end()
        XCTAssertEqual(Array(r.sound.said.dropFirst(before)), ["It finished without a spoken answer."])
        XCTAssertEqual(r.voice.status, "It finished without a spoken answer.")
        // Seen at work, then resting: no minute more.
        await r.say("short"); await r.told(); r.sound.end()
        await r.on(.arrived(id: r.id))
        r.voice.session.state = "working"; r.voice.session.state = "idle"
        r.later(4); XCTAssertEqual(r.voice.phase, .reading)
        r.later(1); XCTAssertEqual(r.voice.phase, .done)
        // While the mic is on it is only shown.
        await r.say("next"); await r.told(); r.sound.end()
        r.voice.toggle()
        await r.on(.arrived(id: r.id), .ended(id: r.id, offset: 60))
        XCTAssertEqual(r.sound.said.last, "Delivered.")
        await r.end("", .noSpeech)
        XCTAssertTrue(r.voice.status.hasSuffix("It finished without a spoken answer."))
        // Never seen at work: after a minute.
        await r.say("last"); await r.told(); r.sound.end()
        await r.on(.arrived(id: r.id))
        r.later(59); XCTAssertEqual(r.voice.phase, .reading)
        r.later(1); XCTAssertEqual(r.voice.phase, .done)
    }

    // MARK: #3579: the end of a turn without a last text

    /// A session at work that read a message and answered it with `first`.
    private func answered(_ first: String = "It is the Belkin.") async -> VoiceModeRig {
        let r = VoiceModeRig(DchSession(name: "s", state: "working", agent: "claude"))
        await r.say("go"); await r.told(); r.sound.end()
        await r.on(.arrived(id: r.id), .reply(answer(first, 3)), .answered(id: r.id, offset: 3))
        r.sound.end(); r.sound.said = []
        return r
    }

    func testAnAnsweredMessageEndsQuietlyWithTheSession() async {
        for end in ["idle", "done"] {
            let r = await answered()
            r.later(300); XCTAssertEqual(r.voice.phase, .working, "it works")
            r.voice.session.state = end
            r.later(4); XCTAssertEqual(r.voice.phase, .working, "a short rest between two steps")
            r.voice.session.state = "working"; r.later(4)
            r.voice.session.state = end
            r.later(4); XCTAssertEqual(r.voice.phase, .working, "each rest counts from its start")
            r.later(1)
            XCTAssertEqual(r.voice.phase, .done, end)
            XCTAssertEqual(r.voice.status, "")
            XCTAssertEqual(r.voice.answer, "It is the Belkin.")
            XCTAssertEqual(r.sound.said, [], "quietly")
            XCTAssertEqual(r.awake.last, false)
            // What comes later is shown and read, and ends the same way, or by its own end.
            await r.on(.reply(answer("No, the Anker.", 8)), .answered(id: r.id, offset: 8))
            XCTAssertEqual(r.voice.answer, "No, the Anker.")
            XCTAssertEqual(r.sound.said, ["No, the Anker."])
            XCTAssertEqual(r.voice.phase, .working)
            r.later(4); XCTAssertEqual(r.voice.phase, .working, "just after an answer")
            r.later(1); XCTAssertEqual(r.voice.phase, .done)
            r.sound.end()
            await r.on(.response(answer("All done.", 9)), .ended(id: r.id, offset: 9))
            XCTAssertEqual(r.sound.said, ["No, the Anker.", "All done."])
            XCTAssertEqual(r.voice.phase, .done)
        }
    }

    func testAPromptIsNoRest() async {
        let r = await answered()
        r.voice.session.state = "blocked"
        r.later(90); XCTAssertEqual(r.voice.phase, .working)
        r.voice.session.state = "idle"
        r.later(4); XCTAssertEqual(r.voice.phase, .working, "the rest starts after the prompt")
        r.later(1); XCTAssertEqual(r.voice.phase, .done)
    }

    func testAnAnswerWhereTheListMayBeBehind() async {
        // Never seen at work: the row may be an old one.
        let r = VoiceModeRig()
        await r.say("go"); await r.told(); r.sound.end()
        await r.on(.arrived(id: r.id), .reply(answer("Yes.")), .answered(id: r.id, offset: 1)); r.sound.end()
        r.later(59); XCTAssertEqual(r.voice.phase, .working)
        r.later(1); XCTAssertEqual(r.voice.phase, .done)
        // An older Mac names no state: only the transcript tells.
        let old = VoiceModeRig(DchSession(name: "s", agent: "claude"))
        await old.say("go"); await old.told(); old.sound.end()
        await old.on(.arrived(id: old.id), .reply(answer("Yes.")), .answered(id: old.id, offset: 1)); old.sound.end()
        old.later(200); XCTAssertEqual(old.voice.phase, .working)
        // Back after a while: the list gets its time.
        let back = await answered()
        back.voice.session.state = "idle"
        back.voice.background(); back.clock += 100; back.voice.foreground()
        back.later(9); XCTAssertEqual(back.voice.phase, .working)
        back.later(1); XCTAssertEqual(back.voice.phase, .done)
    }

    func testAnAnswerWithNothingToSayIsShown() async {
        let r = VoiceModeRig()
        await r.say("go"); await r.told(); r.sound.end()
        await r.on(.arrived(id: r.id), .reply(answer("👍")), .answered(id: r.id, offset: 1), .ended(id: r.id, offset: 1))
        XCTAssertEqual(r.voice.answer, "👍")
        XCTAssertEqual(r.sound.said, ["Delivered."])
        XCTAssertEqual(r.voice.status, "")
        XCTAssertFalse(r.voice.playable)
    }

    func testClosingSendsNothingAndSaysNothingMore() async {
        let r = VoiceModeRig()
        r.voice.press()
        r.voice.close()
        XCTAssertEqual(r.log.last, "mic cancel")
        XCTAssertFalse(r.voice.open)
        await r.end("go", .pause)
        XCTAssertEqual(r.sent.count, 0)
        XCTAssertEqual(r.stopped, 1)
        XCTAssertEqual(r.awake, [true, false])
        XCTAssertEqual(r.kept, [true, false])
        // Closed while it is sent, and while it speaks.
        await r.say("go")
        r.voice.close()
        await r.told()
        XCTAssertEqual(r.sound.said, [])
        XCTAssertFalse(r.voice.open)
        await r.say("go"); await r.told()
        XCTAssertTrue(r.sound.talks)
        r.voice.close()
        XCTAssertFalse(r.sound.talks)
        await r.on(.reply(answer("Late.")))
        XCTAssertNil(r.voice.answer)
        XCTAssertEqual(r.awake.last, false)
        XCTAssertEqual(r.times.count, 2, "a line for each message all the same")
        XCTAssertFalse(r.times.joined().contains("go"))
    }

    func testTheBackgroundAndTheReturn() async {
        let r = VoiceModeRig()
        r.voice.toggle()
        r.voice.background()
        XCTAssertEqual(r.log.last, "mic cancel")
        XCTAssertEqual(r.voice.status, VoiceLine.left)
        XCTAssertEqual(r.kept, [true, false])
        XCTAssertEqual(r.awake, [true, false])
        await r.end("go", .pause)
        XCTAssertEqual(r.sent.count, 0)
        r.voice.foreground()
        XCTAssertEqual(r.kept, [true, false, true])
        XCTAssertEqual(r.awake, [true, false])

        await r.say("go"); await r.told()
        XCTAssertTrue(r.sound.talks)
        r.voice.background()
        XCTAssertTrue(r.sound.talks, "a sentence may end there")
        XCTAssertEqual(r.awake.last, false)
        r.sound.end()
        await r.on(.arrived(id: r.id), .reply(answer("Ready.")), .answered(id: r.id, offset: 1))
        XCTAssertEqual(r.sound.said, ["Delivered."], "nothing starts there")
        XCTAssertTrue(r.voice.playable)
        r.voice.foreground()
        XCTAssertEqual(r.voice.answer, "Ready.")
        r.voice.play()
        XCTAssertEqual(r.sound.said.last, "Ready.")
        r.voice.stopSpeaking()

        // Back after a while: the follow gets its time before "no answer".
        await r.say("more"); await r.told(); r.sound.end()
        r.voice.background(); r.clock += 100; r.voice.foreground()
        r.later(9); XCTAssertEqual(r.voice.status, "Delivered.")
        r.later(1); XCTAssertEqual(r.voice.status, VoiceLine.noAnswer(.english))
        // Sent, then away: what the Mac says is shown, not said there.
        await r.say("last")
        r.voice.background()
        let before = r.sound.said.count
        r.sound.end(); r.sound.end()
        await r.told()
        XCTAssertEqual(r.sound.said.count, before)
        XCTAssertEqual(r.voice.status, "Delivered.")
    }

    func testALongSendingSaysSo() async {
        let r = VoiceModeRig()
        await r.say("go")
        r.later(4); XCTAssertEqual(r.voice.status, "Sending…")
        r.later(1); XCTAssertEqual(r.voice.status, "Still sending…")
        r.later(39); XCTAssertEqual(r.voice.phase, .sending)
        XCTAssertEqual(r.sound.said, [], "no word of failure meanwhile")
        await r.told(.unknown); r.voice.sendAgain()
        XCTAssertEqual(r.voice.status, "Sending…", "counted anew")
    }

    func testAwakeForFiveMinutesAtMost() async {
        let r = VoiceModeRig()
        r.voice.session.state = "working"
        await r.say("go"); await r.told(); r.sound.end()
        XCTAssertEqual(r.awake, [true])
        r.later(299); XCTAssertEqual(r.awake, [true])
        r.later(1); XCTAssertEqual(r.awake, [true, false])
        await r.on(.arrived(id: r.id), .reply(answer("Late.")), .answered(id: r.id, offset: 1))
        XCTAssertEqual(r.awake, [true, false])
        r.later(10)
        XCTAssertTrue(r.sound.talks, "a late answer is said whole")
        r.later(300)
        XCTAssertFalse(r.sound.talks, "a voice that never ends is stopped")
        r.voice.toggle()
        XCTAssertEqual(r.awake, [true, false, true])
        await r.end("", .noSpeech)
        await r.on(.ended(id: r.id, offset: 1))
        XCTAssertEqual(r.awake.last, false, "nothing is awaited")
    }

    func testATouchTakenAwaySendsNothing() async {
        let r = VoiceModeRig()
        r.voice.press(); r.voice.pressLost()
        XCTAssertEqual(r.log.last, "mic cancel")
        await r.end("go", .asked)
        XCTAssertEqual(r.sent.count, 0)
        await r.say("go"); await r.told(.unknown)
        r.voice.press(); r.voice.sendAgain(); await r.settle()
        XCTAssertEqual(r.sent.count, 1, "not while the mic is on")
        r.voice.pressLost()
        r.voice.toggle(); r.voice.pressLost()
        XCTAssertEqual(r.log.last, "mic tap", "not held: the tap goes on")
        r.voice.stopListening()
        XCTAssertEqual(r.log.last, "mic cancel")
        XCTAssertTrue(r.voice.open)
    }

    func testWhyTheButtonIsOff() {
        let c = DchSession(name: "s", agent: "claude")
        var other = c; other.name = "mini:s"
        let cases: [(DchSession, Set<SessionVerb>, String?)] = [
            (c, VoiceModeRig.ops, nil), (other, VoiceModeRig.ops, "Voice works with sessions on this Mac for now."),
            (DchSession(name: "s", agent: "codex"), VoiceModeRig.ops, "Voice works with Claude sessions for now."),
            (c, [.ctl, .xray], "Update Prosper on your Mac to use voice."), (c, [.ctl, .xray, .create], "Update dch on this host to use voice."),
        ]
        for (s, ops, why) in cases {
            let r = VoiceModeRig(s, ops: ops)
            var shown: String?
            r.voice.onReason = { shown = $0 }
            XCTAssertEqual(r.voice.reason, why)
            XCTAssertTrue(r.voice.hasButton)
            r.voice.toggle()
            XCTAssertEqual(shown, why)
            XCTAssertEqual(r.voice.open, why == nil)
            XCTAssertEqual(r.log.isEmpty, why != nil)
        }
        let r = VoiceModeRig()
        r.voice.connected = false
        XCTAssertEqual(r.voice.reason, "Not connected.")
        XCTAssertFalse(VoiceModeRig(DchSession(name: "s")).voice.hasButton, "a shell")
        XCTAssertTrue(VoiceMode.offered)
    }

    func testTheHintShowsOnFirstUseOnly() {
        let r = VoiceModeRig()
        r.voice.toggle()
        XCTAssertTrue(r.voice.showsHint)
        r.voice.close(); r.voice.toggle()
        XCTAssertFalse(r.voice.showsHint)
    }

    func testTheFollowIsOneAndClosesWithTheCard() async {
        let r = VoiceModeRig()
        await r.say("one"); await r.told(); await r.say("two"); await r.told()
        XCTAssertEqual(r.follows.count, 1)
        r.voice.close()
        XCTAssertEqual(r.stopped, 1)
        r.voice.toggle()
        XCTAssertEqual(r.follows.count, 2)
    }

    /// #3698: from the first press to ✕, in the background too: a text being said may end there.
    func testTheVoiceIsLoadedWhileTheCardIsOpen() async {
        let r = VoiceModeRig()
        XCTAssertEqual(r.sound.keeps, [], "not before the card")
        r.voice.press()
        XCTAssertEqual(r.sound.keeps, [true])
        r.voice.background(); r.voice.foreground()
        await r.say("one"); await r.told()
        XCTAssertEqual(r.sound.keeps, [true])
        r.voice.close(); r.voice.close()
        XCTAssertEqual(r.sound.keeps, [true, false])
        r.voice.press()
        XCTAssertEqual(r.sound.keeps, [true, false, true])
    }

    // MARK: - The interrupt (#3333)

    private let hint = " Tap or say \"Interrupt\" to stop it now."

    func testTheInterruptButtonsConditions() async {
        let r = VoiceModeRig(DchSession(name: "s", state: "working", agent: "claude"), ops: VoiceModeRig.stopOps), v = r.voice!
        await r.say("run the tests")
        XCTAssertFalse(v.canInterrupt, "not told yet")
        await r.told()
        XCTAssertTrue(v.canInterrupt)
        XCTAssertEqual(v.status, "Delivered. It is working. It answers when this step ends." + hint)
        for _ in 0..<6 { r.sound.end() }
        XCTAssertEqual(r.sound.said, ["Delivered.", "It is working.", "It answers when this step ends."], "the hint is not said")
        for state in ["blocked", "idle", "done", nil] {
            v.session.state = state
            XCTAssertFalse(v.canInterrupt, state ?? "none")
            XCTAssertFalse(v.status.contains("Interrupt"))
            v.session.state = "working"
            XCTAssertTrue(v.canInterrupt)
        }
        v.press()
        XCTAssertFalse(v.canInterrupt, "it records")
        await r.end("", .noSpeech)
        XCTAssertTrue(v.canInterrupt)
        await r.on(.arrived(id: r.id))
        XCTAssertFalse(v.canInterrupt, "it is read")
        v.interrupt(); await r.settle()
        XCTAssertEqual(r.asked, 0)
        // A newer message that was not told.
        let two = await VoiceModeRig.waiting()
        await two.say("and lint"); await two.told(.unknown)
        XCTAssertFalse(two.voice.canInterrupt)
        XCTAssertEqual(two.voice.sendTitle, "Send Again")
        // Not offered: as before.
        let old = await VoiceModeRig.waiting(ops: VoiceModeRig.ops)
        XCTAssertFalse(old.voice.canInterrupt)
        XCTAssertEqual(old.voice.status, "Delivered. It is working. It answers when this step ends.")
        old.voice.interrupt(); await old.settle()
        XCTAssertEqual(old.asked, 0)
    }

    /// Told at rest or at a prompt: once it works, the text says so beside the button.
    func testTheLineFollowsTheStateWhileTheButtonShows() async {
        for state in ["idle", "blocked"] {
            let r = VoiceModeRig(DchSession(name: "s", state: state, agent: "claude"), ops: VoiceModeRig.stopOps)
            await r.say("run the tests"); await r.told()
            XCTAssertFalse(r.voice.canInterrupt)
            r.voice.session.state = "working"
            XCTAssertEqual(r.voice.status, "Delivered. It is working. It answers when this step ends." + hint, state)
        }
    }

    func testNoAnswerAndThenWorkKeepsItsLine() async {
        let r = VoiceModeRig(ops: VoiceModeRig.stopOps)
        await r.say("run the tests"); await r.told(); r.sound.end()
        r.later(61)
        XCTAssertEqual(r.voice.status, VoiceLine.noAnswer(.english))
        r.voice.session.state = "working"
        XCTAssertEqual(r.voice.status, VoiceLine.noAnswer(.english) + hint)
        XCTAssertTrue(r.sound.talks)
        r.voice.interrupt()
        XCTAssertFalse(r.sound.talks, "what it said is no longer so")
    }

    func testAPressIsOneRequest() async {
        let r = await VoiceModeRig.waiting(), v = r.voice!
        r.clock += 2
        v.interrupt()
        XCTAssertFalse(v.canInterrupt, "it goes at the press")
        XCTAssertEqual(v.status, "Interrupting…")
        v.interrupt(); await r.settle()
        XCTAssertEqual(r.requests, 1)
        r.clock += 1
        await r.stopped(.ok)
        XCTAssertEqual(v.status, "Stopped. It answers now.")
        XCTAssertEqual(r.sound.said, ["Stopped."])
        XCTAssertFalse(v.canInterrupt, "a second Escape can do harm")
        v.interrupt(); await r.settle()
        await r.on(.arrived(id: r.id), .reply(answer("Two fail.")), .answered(id: r.id, offset: 1))
        XCTAssertEqual(v.answer, "Two fail.")
        XCTAssertEqual(r.requests, 1)
        XCTAssertEqual(r.sent.count, 1)
        r.sound.end(); r.sound.end(); v.close()
        XCTAssertEqual(r.times.count, 1)
        XCTAssertTrue(r.times[0].contains("told 0.00, interrupt 2.00, arrived 3.00"), r.times[0])
    }

    func testWhatItSaysAfterEachAnswer() async {
        typealias L = VoiceLine
        // The result, its line, whether the button is there again.
        let cases: [(InterruptResult, (VoiceText.Language) -> String?, Bool)] = [
            (.ok, L.stopped, false), (.unknown, L.unknownStop, false), (.refused(.oldSession), L.oldSession, false),
            (.refused(.prompt), L.atPrompt, false), (.refused(.other), L.notStopped, true), (.refused(.notWorking), { _ in nil }, true),
        ]
        for (words, l) in [("run the tests", VoiceText.Language.english), ("пусни тестовете", .bulgarian)] {
            for (result, line, back) in cases {
                let r = await VoiceModeRig.waiting(words), v = r.voice!
                let before = v.status
                v.interrupt(); await r.settle()
                await r.stopped(result)
                XCTAssertEqual(v.canInterrupt, back, "\(result)")
                XCTAssertEqual(v.status, line(l).map { $0 + (back ? " " + L.howToStop(l) : "") } ?? before, "\(result)")
                XCTAssertEqual(r.sound.said.first, line(l).map { $0.components(separatedBy: ". ").count > 1 ? $0.components(separatedBy: ". ")[0] + "." : $0 }, "\(result)")
                XCTAssertEqual(r.requests, 1, "\(result): never again by itself")
                if back {
                    v.interrupt(); await r.settle()
                    XCTAssertEqual(r.requests, 2)
                }
            }
        }
        XCTAssertEqual([L.stopped(.bulgarian), L.unknownStop(.english), L.unknownStop(.bulgarian)], ["Спряно. Сега ще отговори.", "I don't know if it stopped.", "Не знам дали спря."])
        XCTAssertEqual(L.delivered(.english, state: "blocked", title: nil, questions: 0).shown, "Delivered. It is waiting for you on the screen. Voice cannot answer that.")
    }

    /// The button waits for the state to change after a prompt.
    func testAfterAPromptTheButtonIsBackWithTheWork() async {
        let r = await VoiceModeRig.waiting(), v = r.voice!
        v.interrupt(); await r.settle(); await r.stopped(.refused(.prompt))
        v.session.state = "blocked"
        XCTAssertEqual(v.status, VoiceLine.atPrompt(.english))
        v.session.state = "working"
        XCTAssertTrue(v.canInterrupt)
        XCTAssertEqual(v.status, "Delivered. It is working. It answers when this step ends." + hint)
        // The prompt opens while the phone connects: nothing goes, and it says so.
        r.slow = true; r.sound.said = []
        v.interrupt(); await r.settle()
        v.session.state = "blocked"
        await r.connect()
        XCTAssertEqual(r.requests, 1)
        XCTAssertEqual(v.status, VoiceLine.atPrompt(.english))
        XCTAssertEqual(r.sound.said, ["It is waiting for you on the screen."])
    }

    func testBusyIsAskedOnceMore() async {
        for second in [InterruptResult.ok, .refused(.notNow), .unknown] {
            let r = await VoiceModeRig.waiting(), v = r.voice!
            v.interrupt(); await r.settle()
            await r.stopped(.refused(.notNow))
            XCTAssertEqual(r.requests, 1, "a moment later")
            XCTAssertEqual(v.status, "Interrupting…")
            XCTAssertEqual(r.sound.said, [])
            await r.moment()
            XCTAssertEqual(r.requests, 2)
            await r.stopped(second)
            XCTAssertEqual(r.moments.count, 0)
            XCTAssertEqual(r.requests, 2, "\(second)")
            XCTAssertEqual(v.canInterrupt, second == .refused(.notNow))
            XCTAssertTrue(v.status.hasPrefix(second == .ok ? "Stopped." : second == .unknown ? "I don't know if it stopped." : "I could not interrupt it."))
        }
    }

    /// What was not sent yet is dropped: while it connects, before the second try, and the one that follows the word.
    func testAnInterruptNotSentYetIsDropped() async {
        let ways: [(String, (VoiceModeRig) async -> Void)] = [
            ("closed", { $0.voice.close() }),
            ("closed and open again", { $0.voice.close(); $0.voice.toggle() }),
            ("away and back", { $0.voice.background(); $0.voice.foreground() }),
            ("recording", { $0.voice.toggle() }),
            ("a recording that heard nothing", { $0.voice.toggle(); await $0.end("", .noSpeech) }),
            ("read", { await $0.on(.arrived(id: $0.id)) }),
            ("at rest", { $0.voice.session.state = "idle" }),
        ]
        for (name, way) in ways {
            let r = await VoiceModeRig.waiting()
            r.slow = true
            r.voice.interrupt(); await r.settle()
            await way(r); await r.connect()
            XCTAssertEqual(r.requests, 0, name)
            XCTAssertEqual(r.sound.said, [], name)

            let two = await VoiceModeRig.waiting()
            two.voice.interrupt(); await two.settle(); await two.stopped(.refused(.notNow))
            await way(two); await two.moment()
            XCTAssertEqual(two.requests, 1, name)
            XCTAssertEqual(two.sound.said, [], name)

            guard name != "recording", !name.hasPrefix("a recording") else { continue }   // no press while it sends
            let auto = VoiceModeRig(DchSession(name: "s", state: "working", agent: "claude"), ops: VoiceModeRig.stopOps)
            await auto.say("interrupt")
            await way(auto); await auto.told()
            XCTAssertEqual(auto.asked, 0, name)
        }
        // Dropped, not done: the button is there again.
        let r = await VoiceModeRig.waiting()
        r.slow = true
        r.voice.interrupt(); await r.settle()
        r.voice.background(); r.voice.foreground(); await r.connect()
        XCTAssertTrue(r.voice.canInterrupt)
    }

    /// Already on its way: the answer counts, and is said only where it is still news.
    func testTheAnswerComesLate() async {
        let read = await VoiceModeRig.waiting()
        read.voice.interrupt(); await read.settle()
        await read.on(.arrived(id: read.id)); await read.stopped(.ok)
        XCTAssertEqual(read.voice.status, "Read, answering…")
        XCTAssertEqual(read.sound.said, [], "the transcript leads")

        let away = await VoiceModeRig.waiting()
        away.voice.interrupt(); await away.settle()
        away.voice.background(); await away.stopped(.unknown); away.voice.foreground()
        XCTAssertEqual(away.voice.status, "I don't know if it stopped.")
        XCTAssertEqual(away.sound.said, [])
        XCTAssertFalse(away.voice.canInterrupt)

        let next = await VoiceModeRig.waiting()
        next.voice.interrupt(); await next.settle()
        await next.say("and lint"); await next.stopped(.ok)
        XCTAssertEqual(next.voice.status, "Sending…")
        XCTAssertEqual(next.sound.said, [])

        let closed = await VoiceModeRig.waiting()
        closed.voice.interrupt(); await closed.settle()
        closed.voice.close(); await closed.stopped(.ok)
        XCTAssertEqual(closed.sound.said, [])
        XCTAssertFalse(closed.voice.open)
    }

    func testTheWordStopsTheStepAMessageWaitsFor() async {
        for (word, l) in [("Interrupt.", VoiceText.Language.english), (" INTERRUPT! ", .english), ("„Прекъсни!“", .bulgarian)] {
            let r = await VoiceModeRig.waiting()
            await r.say(word)
            XCTAssertEqual(r.sent.count, 1, "\(word) is no message")
            XCTAssertEqual(r.requests, 1)
            XCTAssertEqual(r.voice.words, "run the tests")
            await r.stopped(.ok)
            XCTAssertEqual(r.voice.status, VoiceLine.stopped(l))
            // Said again: a second Escape can do harm, so it only says what became of the first.
            r.voice.stopSpeaking(); r.sound.said = []
            await r.say(word)
            XCTAssertEqual(r.requests, 1)
            XCTAssertEqual(r.sent.count, 1)
            XCTAssertEqual(r.sound.said, [l == .english ? "Stopped." : "Спряно."])
        }
        // The message that waits is not the newest.
        let r = await VoiceModeRig.waiting()
        await r.say("and lint"); await r.told(.refused(.noInbox, stored: false))
        await r.say("interrupt")
        XCTAssertEqual(r.requests, 1)
        await r.stopped(.ok)
        XCTAssertTrue(r.voice.status.hasPrefix("Stopped. It answers now. Not delivered."), r.voice.status)
        // Said while the button's own request is out: that one is it.
        let out = await VoiceModeRig.waiting()
        out.voice.interrupt(); await out.settle()
        await out.say("interrupt")
        XCTAssertEqual(out.requests, 1)
        // While it waits for its second try: that one goes, though the recording took it back.
        await out.stopped(.refused(.notNow)); await out.moment()
        XCTAssertEqual(out.requests, 2)
    }

    func testTheWordAloneIsToldAndThenStops() async {
        for (word, l) in [("interrupt", VoiceText.Language.english), ("прекъсни", .bulgarian)] {
            let r = VoiceModeRig(DchSession(name: "s", state: "working", agent: "claude"), ops: VoiceModeRig.stopOps)
            await r.say(word)
            XCTAssertEqual(r.sent.map(\.text), [word])
            XCTAssertEqual(r.asked, 0, "told first")
            await r.told()
            XCTAssertEqual(r.requests, 1)
            XCTAssertEqual(r.sound.said, [], "not: it answers when this step ends")
            await r.stopped(.ok)
            XCTAssertEqual(r.voice.status, VoiceLine.stopped(l))
        }
        // Not told, or not known: no interrupt. Sent again and told: it follows.
        for result in [TellResult.unknown, .refused(.noInbox, stored: false), .refused(.idTaken, stored: false)] {
            let r = VoiceModeRig(DchSession(name: "s", state: "working", agent: "claude"), ops: VoiceModeRig.stopOps)
            await r.say("interrupt"); await r.told(result)
            XCTAssertEqual(r.asked, 0)
            XCTAssertEqual(r.voice.sendTitle, "Send Again")
            r.voice.sendAgain(); await r.settle()
            XCTAssertEqual(r.sent.count, 2)
            XCTAssertEqual(r.sent[0].id == r.sent[1].id, result != .refused(.idTaken, stored: false))
            await r.told()
            XCTAssertEqual(r.requests, 1)
        }
        // A long message with the word in it is a message.
        let r = VoiceModeRig(DchSession(name: "s", state: "working", agent: "claude"), ops: VoiceModeRig.stopOps)
        await r.say("interrupt the build"); await r.told()
        XCTAssertEqual(r.sent.count, 1); XCTAssertEqual(r.asked, 0)
        XCTAssertTrue(r.voice.canInterrupt)
    }

    func testTheWordWhereNothingCanStop() async {
        for (state, word, line, first) in [
            ("idle", "interrupt", "Nothing is running.", "Nothing is running."), ("done", "interrupt", "Nothing is running.", "Nothing is running."),
            ("idle", "прекъсни", "Нищо не работи в момента.", "Нищо не работи в момента."),
            ("blocked", "interrupt", "It is waiting for you on the screen. Voice cannot answer that.", "It is waiting for you on the screen."),
            ("blocked", "прекъсни", "Чака те на екрана. С глас не може да се отговори на това.", "Чака те на екрана."),
        ] {
            let r = VoiceModeRig(DchSession(name: "s", state: state, agent: "claude"), ops: VoiceModeRig.stopOps)
            await r.say(word)
            XCTAssertEqual(r.voice.status, line)
            XCTAssertEqual(r.sound.said, [first])
            XCTAssertEqual(r.sent.count, 0); XCTAssertEqual(r.asked, 0)
            XCTAssertNil(r.voice.sendTitle)
            r.voice.session.state = "working"
            XCTAssertFalse(r.voice.status.contains(line), "true only in that state")
            // The Send Again of a word that was not told, and the session is elsewhere by now.
            await r.say(word); await r.told(.unknown)
            r.voice.stopSpeaking(); r.sound.said = []
            r.voice.session.state = state
            r.voice.sendAgain(); await r.settle()
            XCTAssertEqual(r.sent.count, 1)
            XCTAssertEqual(r.voice.status, line)
            XCTAssertNil(r.voice.sendTitle)
        }
        // Beside a message told at the prompt the line is there once.
        let r = VoiceModeRig(DchSession(name: "s", state: "blocked", agent: "claude"), ops: VoiceModeRig.stopOps)
        await r.say("go"); await r.told(); await r.say("interrupt")
        XCTAssertEqual(r.voice.status, "Delivered. It is waiting for you on the screen. Voice cannot answer that.")
    }

    /// A call cut the word: theirs to send, and then only the interrupt goes where a message waits.
    func testTheWordACallCutIsTheirsToSend() async {
        let r = await VoiceModeRig.waiting()
        r.voice.toggle(); await r.end("interrupt", nil, phase: .off)
        XCTAssertEqual(r.asked, 0)
        XCTAssertEqual(r.voice.sendTitle, "Send")
        r.voice.sendAgain(); await r.settle()
        XCTAssertEqual(r.requests, 1)
        XCTAssertEqual(r.sent.count, 1)
        await r.stopped(.ok)
        XCTAssertEqual(r.voice.status, "Stopped. It answers now.")
    }

    func testWhereItIsNotOfferedTheWordIsAMessage() async {
        for state in ["working", "idle", "blocked"] {
            let r = VoiceModeRig(DchSession(name: "s", state: state, agent: "claude"))
            await r.say("interrupt"); await r.told()
            XCTAssertEqual(r.sent.map(\.text), ["interrupt"])
            XCTAssertEqual(r.asked, 0)
            XCTAssertTrue(r.voice.status.hasPrefix("Delivered."))
        }
        // Offered, but an older Mac names no state.
        let r = VoiceModeRig(DchSession(name: "s", agent: "claude"), ops: VoiceModeRig.stopOps)
        await r.say("interrupt")
        r.voice.session.state = "working"   // on the word itself, perhaps
        await r.told()
        XCTAssertEqual(r.sent.count, 1); XCTAssertEqual(r.asked, 0)
    }

    #if DEBUG
    func testTypedTextInTheMicsPlace() async throws {
        let ear = VoiceEar.typed(["one", "two"])
        for (words, tap) in [("one", false), ("two", true), ("two", false)] {
            let id = UUID()
            ear.start(id, .hold)
            XCTAssertEqual(ear.state()?.tail, words)
            if tap {
                ear.start(id, .tap)
                try await Task.sleep(nanoseconds: 1_700_000_000)
                XCTAssertEqual(ear.ending(), .pause)
            } else { ear.end(id); XCTAssertEqual(ear.ending(), .asked) }
            XCTAssertEqual(ear.state()?.phrases, [words])
            XCTAssertEqual(ear.state()?.phase, .ended)
        }
        let id = UUID()
        ear.start(id, .hold); ear.cancel(id)
        XCTAssertEqual(ear.state()?.phrases, [])

        // A press goes the whole way with them.
        let r = VoiceModeRig(ear: .typed(["one", "two"]))
        r.voice.press(); r.clock += 1; r.voice.release()
        await r.settle()
        XCTAssertEqual(r.sent.map(\.text), ["one"])
        await r.told()
        XCTAssertEqual(r.sound.said, ["Delivered."])
        r.voice.toggle()
        try await Task.sleep(nanoseconds: 1_700_000_000)
        XCTAssertEqual(r.sent.map(\.text), ["one", "two"])
    }
    #endif
}
