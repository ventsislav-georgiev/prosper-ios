import AVFoundation
import XCTest
@testable import Prosper

/// #3698: Prosper's own Bulgarian voice behind the speaker, with a made-up engine, player and Apple voice. Never any sound:
/// the player is the test's own, or an engine that renders into memory. The real model needs VOICE_FILES (TEST_RUNNER_…).
@MainActor
final class ProsperVoiceTests: XCTestCase {
    private final class Apple: VoiceSound {
        var onEnded: ((Int) -> Void)?
        var onInterrupted: (() -> Void)?
        var voices: Set<VoiceText.Language> = [.english, .bulgarian]
        var note: (String) -> Void = { _ in }
        private(set) var id: Int?
        func hasVoice(_ language: VoiceText.Language) -> Bool { voices.contains(language) }
        func takeSession() throws { note("take") }
        /// The phone keeps the session while a player has it.
        var isBusy: () -> Bool = { false }
        func giveSessionBack() { note(isBusy() ? "give too early" : "give") }
        func say(_ sentence: String, _ language: VoiceText.Language, id: Int) {
            self.id = id
            note((language == .bulgarian ? "bg " : "en ") + sentence)
        }
        func stopAtWord() -> Bool { note("apple word"); return id != nil }
        func stopNow() { note("apple stop"); id = nil }
        func end() { if let id { self.id = nil; onEnded?(id) } }
    }

    /// The real tape, moved by the test.
    private final class Player: VoicePlayer {
        let tape = VoiceTape()
        var note: (String) -> Void = { _ in }
        var refuses = false
        private(set) var isOn = false
        private var pieces: [VoicePiece] = []
        private(set) var heard: [Float] = []
        var begun: Int { tape.begun }
        var moved: Int { tape.moved }
        var isOver: Bool { tape.isOver }
        func play(_ piece: VoicePiece) throws {
            if refuses { throw Broken() }
            isOn = true
            pieces.append(piece)
            tape.add(piece)
        }
        func endAtWord() -> Bool { tape.end(atWord: true) }
        func stop() {
            if !tape.isOver { note("own stop") }
            tape.clear()
            isOn = false
            pieces = []
        }
        /// Each sentence is noted as it begins.
        func pass(_ count: Int) {
            for _ in 0..<(count / 100) where !tape.isOver {
                var out = [Float](repeating: 9, count: 100)
                let before = tape.begun
                tape.render(&out, out.count)
                for piece in pieces[before..<tape.begun] { note("own \(Int((piece.samples[0] * 100).rounded()))") }
                heard += out
            }
        }
    }

    private struct Broken: Error {}

    /// The engine: a sentence's sounds are its number in letters, and so is its audio (0.01, 0.02 …).
    private final class Engine: @unchecked Sendable {
        private let lock = NSLock()
        private var _asked: [String] = [], _opens = 0, _held = false, _holdsOpen = false
        private var _bad: [Int: [Float]?] = [:], _brokenOpen = false, _brokenText = false
        private(set) weak var token: Token?
        final class Token: Sendable {}

        var asked: [String] { lock.withLock { _asked } }
        var opens: Int { lock.withLock { _opens } }
        /// A sentence asked for isn't made until this is off.
        var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
        var holdsOpen: Bool { get { lock.withLock { _holdsOpen } } set { lock.withLock { _holdsOpen = newValue } } }
        var brokenOpen: Bool { get { lock.withLock { _brokenOpen } } set { lock.withLock { _brokenOpen = newValue } } }
        var brokenText: Bool { get { lock.withLock { _brokenText } } set { lock.withLock { _brokenText = newValue } } }
        /// What a sentence becomes instead; nil throws.
        func spoil(_ n: Int, _ audio: [Float]?) { lock.withLock { _bad[n] = .some(audio) } }
        var isLoaded: Bool { lock.withLock { token != nil } }

        private static let letters = Array("abcdefgh")

        func open() async throws -> BulgarianSpeech {
            lock.withLock { _opens += 1 }
            while holdsOpen { try await Task.sleep(for: .milliseconds(5)) }
            if brokenOpen { throw Broken() }
            let token = Token()
            lock.withLock { self.token = token }
            return BulgarianSpeech(sentences: { [self] text in
                _ = token
                if brokenText { throw Broken() }
                // Marked, as the real one gives them.
                return VoiceText.sentences(text).enumerated().map { .init(text: $1.replacingOccurrences(of: "добре", with: "добре\u{300}"), sounds: $1.contains("Ω") ? "." : String(Self.letters[$0])) }
                    + (text.contains("»") ? [.init(text: "».", sounds: ".")] : [])
            }, make: { [self] sounds, speed in
                _ = token
                lock.withLock { _asked.append("\(sounds) \(speed)") }
                while held { try? await Task.sleep(for: .milliseconds(5)) }   // as the real one: it can't be called off
                let n = Self.letters.firstIndex(of: sounds.first!)! + 1
                if let bad = lock.withLock({ _bad[n] }) { if let bad { return VoicePiece(samples: bad) } else { throw Broken() } }
                return VoicePiece(samples: [Float](repeating: Float(n) / 100, count: 2400), wordEnds: [1000, 2400])
            })
        }
    }

    private let apple = Apple(), player = Player(), engine = Engine()
    private let center = NotificationCenter()
    private let defaults = UserDefaults(suiteName: "prosper-voice-tests")!
    private var files = true, memory: UInt64 = 0
    private var log: [String] = [], ends: [String] = []
    private lazy var voice = ProsperVoice(apple: apple, player: player, defaults: defaults, center: center, onPhone: { [unowned self] in files },
                                          freeMemory: { [unowned self] in memory }, open: { [engine] in try await engine.open() })
    private lazy var speaker = VoiceSpeaker(sound: voice)
    private let three = "Едно добре. Две добре. Три добре."

    override func setUp() {
        super.setUp()
        defaults.removePersistentDomain(forName: "prosper-voice-tests")
        apple.note = { [unowned self] in log.append($0) }
        player.note = { [unowned self] in log.append($0) }
        apple.isBusy = { [unowned self] in player.isOn }
        // No test passes only because a wait ran out.
        voice.patience = 60
        speaker.wordTimeout = 60
    }

    private func speak(_ name: String, _ text: String, _ language: VoiceText.Language = .bulgarian, replacing: Bool = false) {
        speaker.speak(text, language, replacing: replacing) { self.ends.append("\(name) \($0)") }
    }

    /// `plays`: the phone plays meanwhile, 20 times as fast as it would. Apple's sentences end at once with `appleToo`.
    private func until(_ what: String, plays: Bool = false, appleToo: Bool = false, line: UInt = #line, _ ok: () -> Bool) async throws {
        for _ in 0..<500 where !ok() {
            if plays { player.pass(4800) }
            if appleToo { apple.end() }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(ok(), "\(what): \(log) \(ends)", line: line)
    }

    private func toTheEnd(_ name: String, line: UInt = #line) async throws {
        try await until("\(name) ended", plays: true, appleToo: true, line: line) { ends.contains { $0.hasPrefix("\(name) ") } }
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(200)) }

    private func card() async throws {
        speaker.keep(true)
        try await until("loaded") { engine.isLoaded }
        try await Task.sleep(for: .milliseconds(20))
    }

    // MARK: An answer

    func testAnAnswerIsSaidWholeEachSentenceMadeWhileTheOneBeforePlays() async throws {
        try await card()
        speak("a", three)
        try await until("the first is made") { engine.asked.count == 1 }
        try await settle()
        XCTAssertEqual(engine.asked, ["a 1.0"], "the second waits until the first plays")
        player.pass(100)
        try await until("the second is made while the first plays") { engine.asked.count == 2 }
        try await settle()
        XCTAssertEqual(engine.asked.count, 2, "one ahead, no more")
        XCTAssertEqual(log, ["take", "own 1"])
        try await toTheEnd("a")
        XCTAssertEqual(log, ["take", "own 1", "own 2", "own 3", "give"], "no word of Apple's voice")
        XCTAssertEqual(ends, ["a finished"])
        // 2400 samples each, and the author's pause between two: 0.65 s. None after the last.
        let pause = [Float](repeating: 0, count: 15_600), sound = { (v: Float) in [Float](repeating: v, count: 2400) }
        XCTAssertEqual(player.heard, sound(0.01) + pause + sound(0.02) + pause + sound(0.03), "nothing between two sentences but the pause")
    }

    func testTheFourSpeeds() async throws {
        try await card()
        for (speed, pace) in [(VoiceChoice.Speed.slower, "0.85"), (.normal, "1.0"), (.faster, "1.2"), (.fastest, "1.4")] {
            defaults.set(speed.rawValue, forKey: VoiceChoice.speedKey)
            speak(pace, "Едно добре.")
            try await toTheEnd(pace)
            XCTAssertEqual(engine.asked.last, "a \(pace)")
        }
        let before = player.heard.count
        speak("two", "Едно добре! Две добре.")
        try await toTheEnd("two")
        XCTAssertEqual(player.heard.count - before, 2400 * 2 + 13_714, accuracy: 100, "0.8 s after a !, 1.4 times shorter")
    }

    func testTwoAnswersAndAnEnglishOneGoInOrder() async throws {
        try await card()
        speak("a", "Едно добре.")
        speak("b", "One. Two.", .english)
        speak("c", "Две добре.")
        try await toTheEnd("c")
        XCTAssertEqual(log, ["take", "own 1", "en One.", "en Two.", "own 1", "give"])
        XCTAssertEqual(ends, ["a finished", "b finished", "c finished"])
        speak("d", "… —")
        XCTAssertEqual(ends.last, "d empty")
    }

    // MARK: When it is used

    func testNotWithoutItsFiles() async throws {
        files = false
        speaker.keep(true)
        speak("a", three)
        try await toTheEnd("a")
        XCTAssertEqual(log, ["take", "bg Едно добре.", "bg Две добре.", "bg Три добре.", "give"])
        XCTAssertEqual(engine.opens, 0)
        files = true   // downloaded while the card is open
        speak("b", "Едно добре.")
        try await toTheEnd("b")
        XCTAssertEqual(log.suffix(3), ["take", "own 1", "give"])
    }

    func testAnAppleVoicePickedByHandIsUsed() async throws {
        let picked = try XCTUnwrap(VoiceChoice.automatic(.bulgarian), "a simulator has one")
        try await card()
        defaults.set(picked.identifier, forKey: VoiceChoice.key(.bulgarian))
        speak("a", "Едно добре.")
        try await toTheEnd("a")
        XCTAssertEqual(log, ["take", "bg Едно добре.", "give"])
        XCTAssertFalse(engine.isLoaded, "not needed any more")
        defaults.set("gone", forKey: VoiceChoice.key(.bulgarian))   // no longer on the phone: Automatic
        speak("b", "Едно добре.")
        try await toTheEnd("b")
        XCTAssertEqual(log.suffix(3), ["take", "own 1", "give"])
    }

    func testNotWithoutACard() async throws {
        speak("a", "Едно добре.")
        try await toTheEnd("a")
        XCTAssertEqual(log, ["take", "bg Едно добре.", "give"])
        XCTAssertEqual(engine.opens, 0, "nobody would let it go")
    }

    func testItIsAVoiceOfItsOwn() {
        apple.voices = []
        XCTAssertTrue(voice.hasVoice(.bulgarian))
        XCTAssertFalse(voice.hasVoice(.english))
        files = false
        XCTAssertFalse(voice.hasVoice(.bulgarian))
    }

    // MARK: Loaded while the card is open

    func testLoadedFromTheCardsOpeningToItsClosing() async throws {
        XCTAssertEqual(engine.opens, 0)
        try await card()
        XCTAssertEqual(engine.opens, 1, "before any answer")
        speaker.keep(false)
        try await until("let go") { !engine.isLoaded }
        try await card()
        XCTAssertEqual(engine.opens, 2)
    }

    func testClosedWhileItLoads() async throws {
        engine.holdsOpen = true
        speaker.keep(true)
        speak("a", three)
        try await until("it loads") { engine.opens == 1 }
        speaker.stop()
        speaker.keep(false)
        engine.holdsOpen = false
        try await settle()
        XCTAssertFalse(engine.isLoaded, "let go as soon as it is loaded")
        XCTAssertEqual(log, ["take", "give"])
        XCTAssertEqual(ends, ["a stopped"])
        XCTAssertEqual(engine.asked, [])
        engine.holdsOpen = true
        speaker.keep(true)
        speaker.keep(false)
        speaker.keep(true)   // open again before it was loaded: the same load counts
        engine.holdsOpen = false
        try await until("loaded") { engine.isLoaded }
        try await settle()
        XCTAssertEqual(engine.opens, 2)
        XCTAssertTrue(engine.isLoaded)
    }

    func testAMemoryWarningLetsItGoAndAppleSaysTheRest() async throws {
        try await card()
        speak("a", "Едно добре. Две добре. Три добре. Четири добре.")
        try await until("the first is made") { engine.asked.count == 1 }
        player.pass(100)
        try await until("the second is made") { engine.asked.count == 2 }
        try await settle()
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        try await toTheEnd("a")
        XCTAssertEqual(log, ["take", "own 1", "own 2", "bg Три добре.", "bg Четири добре.", "give"], "what was made is said, the rest by Apple's")
        XCTAssertEqual(ends, ["a finished"])
        XCTAssertFalse(engine.isLoaded)
        speak("b", "Едно добре.")
        try await toTheEnd("b")
        XCTAssertEqual(log.suffix(3), ["take", "bg Едно добре.", "give"])
        XCTAssertEqual(engine.opens, 1, "not again with this card")
        speaker.keep(false)
        try await card()
        speak("c", "Едно добре.")
        try await toTheEnd("c")
        XCTAssertEqual(log.suffix(3), ["take", "own 1", "give"], "the next card has it again")
    }

    // MARK: Apple's voice takes over

    func testTooLittleMemory() async throws {
        memory = ProsperVoice.memoryNeeded - 1
        speaker.keep(true)
        speak("a", "Едно добре.")
        try await toTheEnd("a")
        XCTAssertEqual(log, ["take", "bg Едно добре.", "give"])
        XCTAssertEqual(engine.opens, 0)
        memory += 1
        try await card()
    }

    func testItCannotBeLoaded() async throws {
        engine.brokenOpen = true
        speaker.keep(true)
        speak("a", three)
        try await toTheEnd("a")
        XCTAssertEqual(log, ["take", "bg Едно добре.", "bg Две добре.", "bg Три добре.", "give"])
        XCTAssertEqual(ends, ["a finished"], "no error")
        speak("b", "Едно добре.")
        try await toTheEnd("b")
        XCTAssertEqual(engine.opens, 1, "not tried for each answer")
    }

    func testAnAnswerThatCannotBeRead() async throws {
        engine.brokenText = true
        try await card()
        speak("a", "Едно добре. Две добре.")
        try await toTheEnd("a")
        XCTAssertEqual(log, ["take", "bg Едно добре.", "bg Две добре.", "give"])
    }

    func testASentenceThatCannotBeMade() async throws {
        try await card()
        for (name, bad) in [("throws", nil), ("empty", []), ("not a number", [0.1, .nan])] as [(String, [Float]?)] {
            log = []
            engine.spoil(2, bad)
            speak(name, three)
            try await toTheEnd(name)
            XCTAssertEqual(log, ["take", "own 1", "bg Две добре.", "bg Три добре.", "give"], "\(name): none twice, none left out, no marks")
        }
        XCTAssertEqual(ends, ["throws finished", "empty finished", "not a number finished"])
    }

    func testASentenceWithoutSounds() async throws {
        try await card()
        speak("a", "Едно добре. Ω добре. Три добре.")
        try await toTheEnd("a")
        XCTAssertEqual(log, ["take", "own 1", "bg Ω добре.", "bg Три добре.", "give"])
        log = []
        speak("b", "«Едно добре.»")
        try await toTheEnd("b")
        XCTAssertEqual(log, ["take", "own 1", "give"], "a mark left over is nothing to say")
    }

    func testTheSoundCannotStart() async throws {
        try await card()
        player.refuses = true
        speak("a", "Едно добре. Две добре.")
        try await toTheEnd("a")
        XCTAssertEqual(log, ["take", "bg Едно добре.", "bg Две добре.", "give"])
    }

    func testTheFilesAreDeletedWhileItSpeaks() async throws {
        try await card()
        speak("a", three)
        try await until("the first is made") { engine.asked.count == 1 }
        files = false
        try await toTheEnd("a")
        XCTAssertEqual(log, ["take", "own 1", "bg Две добре.", "bg Три добре.", "give"])
        speak("b", "Едно добре.")
        XCTAssertEqual(log.last, "bg Едно добре.")
        try await until("let go") { !engine.isLoaded }
    }

    func testAFirstSoundThatTakesTooLong() async throws {
        XCTAssertEqual(ProsperVoice(apple: Apple(), player: Player(), onPhone: { false }).patience, 3)
        try await card()
        voice.patience = 0.3
        engine.held = true
        speak("a", "Едно добре. Две добре.")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(log, ["take"], "not yet")
        try await until("Apple's voice takes over") { log.last == "bg Едно добре." }
        engine.held = false   // now it is made, too late
        try await settle()
        try await toTheEnd("a")
        XCTAssertEqual(log, ["take", "bg Едно добре.", "bg Две добре.", "give"], "not said twice")
        speak("b", "Едно добре.")
        try await toTheEnd("b")
        XCTAssertEqual(log.suffix(3), ["take", "bg Едно добре.", "give"], "too slow for this card")
    }

    func testASlowLoadIsNotWaitedForButServesTheNextAnswer() async throws {
        engine.holdsOpen = true
        speaker.keep(true)
        voice.patience = 0.2
        speak("a", "Едно добре.")
        try await toTheEnd("a")
        XCTAssertEqual(log, ["take", "bg Едно добре.", "give"])
        engine.holdsOpen = false
        try await until("loaded") { engine.isLoaded }
        voice.patience = 60
        try await settle()
        speak("b", "Едно добре.")
        try await toTheEnd("b")
        XCTAssertEqual(log.suffix(3), ["take", "own 1", "give"])
        XCTAssertEqual(engine.opens, 1)
    }

    /// The phone's sound stops moving: what was begun isn't said again.
    func testTheSoundStandsStill() async throws {
        try await card()
        speak("a", three)
        try await until("the first is made") { engine.asked.count == 1 }
        try await settle()
        player.pass(100)
        try await until("the second is made") { engine.asked.count == 2 }
        voice.patience = 0.2
        try await until("Apple's voice takes over") { log.last == "bg Две добре." }
        XCTAssertEqual(log, ["take", "own 1", "own stop", "bg Две добре."])
    }

    func testAPlayingVoiceIsNoSilence() async throws {
        try await card()
        voice.patience = 0.3
        speak("a", three)
        try await until("the first is made") { engine.asked.count == 1 }
        for _ in 0..<80 { player.pass(100); try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(log, ["take", "own 1"])
        XCTAssertFalse(player.isOver)
        try await toTheEnd("a")
        XCTAssertEqual(log, ["take", "own 1", "own 2", "own 3", "give"])
    }

    func testNoVoiceForTheRest() async throws {
        apple.voices = [.english]
        engine.spoil(2, nil)
        try await card()
        speak("a", "Едно добре. Две добре.")
        try await toTheEnd("a")
        XCTAssertEqual(ends, ["a interrupted"], "not heard to its end, so the card offers Play")
        XCTAssertEqual(log, ["take", "own 1", "apple stop", "give"])
        XCTAssertFalse(speaker.speaking)
    }

    // MARK: Ways out

    func testStoppedWhileASentenceIsMade() async throws {
        try await card()
        engine.held = true
        speak("a", three)
        try await until("it is being made") { engine.asked.count == 1 }
        speaker.stop()
        XCTAssertEqual(log, ["take", "give"], "the session is back before stop returns: the mic is next")
        XCTAssertEqual(ends, ["a stopped"])
        engine.held = false
        try await settle()
        player.pass(10_000)
        XCTAssertEqual(log, ["take", "give"], "what was made late is not said")
        XCTAssertEqual(ends, ["a stopped"])
    }

    func testStoppedWhileItPlays() async throws {
        try await card()
        speak("a", three)
        try await until("the first is made") { engine.asked.count == 1 }
        try await settle()
        player.pass(100)
        speaker.stop()
        XCTAssertEqual(log, ["take", "own 1", "own stop", "give"])
        try await settle()
        player.pass(10_000)
        XCTAssertEqual(log.count, 4)
        XCTAssertEqual(ends, ["a stopped"])
    }

    func testStoppedBetweenTwoSentences() async throws {
        try await card()
        speak("a", three)
        try await until("the first is made") { engine.asked.count == 1 }
        engine.held = true
        try await settle()
        player.pass(100)
        try await until("the second is being made") { engine.asked.count == 2 }
        player.pass(30_000)
        XCTAssertTrue(player.isOver)
        speaker.stop()
        engine.held = false
        try await settle()
        player.pass(10_000)
        XCTAssertEqual(log, ["take", "own 1", "give"])
        XCTAssertEqual(ends, ["a stopped"])
    }

    func testStoppedWhileApplesVoiceSaysTheRest() async throws {
        engine.brokenText = true
        try await card()
        speak("a", three)
        try await until("Apple's voice has it") { log.last == "bg Едно добре." }
        let old = apple.id!
        speaker.stop()
        apple.onEnded?(old)   // late
        XCTAssertEqual(log, ["take", "bg Едно добре.", "apple stop", "give"])
        XCTAssertEqual(ends, ["a stopped"])
        speak("b", three)
        try await until("Apple's voice has the next") { log.count == 6 }
        apple.onEnded?(old)   // later still
        XCTAssertEqual(log.suffix(2), ["take", "bg Едно добре."], "not the end of this one")
    }

    func testASecondAnswerWhileTheFirstIsMade() async throws {
        try await card()
        engine.held = true
        speak("a", three)
        try await until("it is being made") { engine.asked.count == 1 }
        speak("b", "Две добре.", replacing: true)
        XCTAssertEqual(ends, ["a replaced"])
        engine.held = false
        try await toTheEnd("b")
        try await settle()
        XCTAssertEqual(log, ["take", "own 1", "give"], "the second alone")
        XCTAssertEqual(player.heard.count, 2400, "once")
        XCTAssertEqual(ends, ["a replaced", "b finished"])
    }

    func testAReplaceWaitsForTheWord() async throws {
        try await card()
        speak("a", three)
        try await until("the first is made") { engine.asked.count == 1 }
        try await settle()
        player.pass(500)
        speak("b", "Две добре.", replacing: true)
        try await settle()
        XCTAssertEqual(log, ["take", "own 1"], "the word goes on")
        try await toTheEnd("b")
        XCTAssertEqual(ends, ["a replaced", "b finished"])
        XCTAssertEqual(log, ["take", "own 1", "own 1", "give"], "no other sentence of the first, and none by Apple's voice")
        XCTAssertEqual(player.heard[999], 0.01)
        XCTAssertEqual(player.heard[1180], 0.005, accuracy: 0.0001, "then it fades")
        XCTAssertEqual(player.heard[1359], 0)
    }

    func testAReplaceOfApplesRest() async throws {
        engine.brokenText = true
        try await card()
        speak("a", three)
        try await until("Apple's voice has it") { log.last == "bg Едно добре." }
        speak("b", "Две добре.", replacing: true)
        XCTAssertEqual(log.last, "apple word")
        apple.end()
        XCTAssertFalse(log.contains("bg Две добре."), "not the first one's next sentence, and the second isn't begun yet")
        try await toTheEnd("b")
        XCTAssertEqual(log, ["take", "bg Едно добре.", "apple word", "bg Две добре.", "give"])
        XCTAssertEqual(ends, ["a replaced", "b finished"])
    }

    func testACallStopsIt() async throws {
        try await card()
        speak("a", three)
        try await until("the first is made") { engine.asked.count == 1 }
        try await settle()
        player.pass(100)
        apple.onInterrupted?()
        XCTAssertEqual(log, ["take", "own 1", "own stop", "give"])
        XCTAssertEqual(ends, ["a interrupted"])
        try await settle()
        XCTAssertFalse(speaker.speaking, "nothing starts again by itself")
    }

    /// #3743: the news comes to Apple's voice, which has the audio session for both.
    func testHeadphonesTakenAwayStopIt() async throws {
        let sound = NoSession(LiveVoice(center: center, defaults: defaults) { VoiceSpeechTests.FakeSynthesizer() })
        sound.note = { [unowned self] in log.append($0) }
        voice = ProsperVoice(apple: sound, player: player, defaults: defaults, center: center, onPhone: { true }, freeMemory: { 0 },
                             open: { [engine] in try await engine.open() })
        voice.patience = 60
        speaker = VoiceSpeaker(sound: voice)
        try await card()
        speak("a", three)
        speak("b", "Две добре.")
        try await until("the first is made") { engine.asked.count == 1 }
        try await settle()
        player.pass(100)
        FakeRoute.post(center, .newDeviceAvailable, from: [.builtInSpeaker])
        FakeRoute.post(center, .categoryChange)
        FakeRoute.post(center, from: [.builtInSpeaker])
        try await settle()
        XCTAssertEqual(log, ["take", "own 1"])
        FakeRoute.post(center)
        FakeRoute.post(center)
        try await until("it stopped") { !speaker.speaking }
        XCTAssertEqual(log, ["take", "own 1", "own stop", "give"])
        XCTAssertEqual(ends, ["a interrupted", "b interrupted"])
        FakeRoute.post(center, .newDeviceAvailable, from: [.builtInSpeaker])
        try await settle()
        XCTAssertFalse(speaker.speaking, "nothing starts again by itself")
        XCTAssertEqual(log.count, 4, "and Apple's voice does not take over")
        speak("c", three)
        try await toTheEnd("c")
        XCTAssertEqual(log.suffix(5), ["take", "own 1", "own 2", "own 3", "give"], "from its first word")
    }

    // MARK: The tape

    private func read(_ tape: VoiceTape, _ count: Int) -> [Float] {
        var out = [Float](repeating: 9, count: count)
        tape.render(&out, count)
        return out
    }

    func testAStopFadesIn15Milliseconds() {
        let tape = VoiceTape()
        XCTAssertFalse(tape.end(atWord: false), "nothing there")
        tape.add(VoicePiece(samples: [Float](repeating: 1, count: 5000), pause: 100))
        XCTAssertFalse(tape.end(atWord: false), "not begun")
        XCTAssertEqual(read(tape, 1000).last, 1)
        XCTAssertTrue(tape.end(atWord: false))
        let out = read(tape, 1000)
        XCTAssertLessThan(out[0], 1)
        XCTAssertEqual(out[179], 0.5, accuracy: 0.001)
        XCTAssertEqual(out[359], 0)
        XCTAssertEqual(out[360...].max(), 0)
        XCTAssertTrue(tape.isOver)
        XCTAssertEqual(tape.moved, 1360)
    }

    func testAPauseHasNothingToFade() {
        let tape = VoiceTape()
        tape.add(VoicePiece(samples: [1, 1], wordEnds: [2], pause: 100))
        tape.add(VoicePiece(samples: [0.5, 0.5]))
        XCTAssertEqual(read(tape, 10), [1, 1] + [Float](repeating: 0, count: 8))
        XCTAssertFalse(tape.end(atWord: true))
        XCTAssertEqual(tape.begun, 1)
        XCTAssertEqual(read(tape, 100), [Float](repeating: 0, count: 92) + [0.5, 0.5] + [Float](repeating: 0, count: 6))
        XCTAssertEqual(tape.begun, 2)
        XCTAssertTrue(tape.isOver)
    }

    func testAStopComesBeforeTheEndOfAWord() {
        let tape = VoiceTape()
        tape.add(VoicePiece(samples: [Float](repeating: 1, count: 5000), wordEnds: [3000]))
        _ = read(tape, 10)
        XCTAssertTrue(tape.end(atWord: true))
        XCTAssertEqual(read(tape, 100).last, 1)
        XCTAssertTrue(tape.end(atWord: false))
        XCTAssertTrue(tape.end(atWord: true), "a later word does not put it off")
        _ = read(tape, 400)
        XCTAssertTrue(tape.isOver)
    }

    // MARK: The player, its engine rendering into memory

    private func engines(_ made: @escaping (AVAudioEngine) -> Void) -> () -> AVAudioEngine {
        {
            let engine = AVAudioEngine()
            try! engine.enableManualRenderingMode(.offline, format: AVAudioFormat(standardFormatWithSampleRate: VoiceEngine.rate, channels: 1)!, maximumFrameCount: 4096)
            made(engine)
            return engine
        }
    }

    private func render(_ engine: AVAudioEngine, _ count: AVAudioFrameCount) throws -> [Float] {
        let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: count)!
        XCTAssertEqual(try engine.renderOffline(count, to: buffer), .success)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }

    func testThePlayerGoesOnWhenTheRouteChanges() async throws {
        var made: [AVAudioEngine] = []
        let center = NotificationCenter()
        let player = SpeakerPlayer(center: center, make: engines { made.append($0) })
        try player.play(VoicePiece(samples: (0..<4000).map { Float($0) / 4000 }))
        XCTAssertEqual(made.count, 1)
        let first = try render(made[0], 1000)
        XCTAssertEqual(first[999], 999 / 4000, accuracy: 0.001)
        center.post(name: .AVAudioEngineConfigurationChange, object: made[0])
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(made.count, 1, "it still runs")
        made[0].stop()
        center.post(name: .AVAudioEngineConfigurationChange, object: AVAudioEngine())
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(made.count, 1, "another's")
        center.post(name: .AVAudioEngineConfigurationChange, object: made[0])
        try await until("a new engine") { made.count == 2 }
        let next = try render(made[1], 1000)
        XCTAssertEqual(next[0], 1000 / 4000, accuracy: 0.001, "on from the same place")
        XCTAssertFalse(player.isOver)
        _ = try render(made[1], 3000)
        XCTAssertFalse(player.isOver, "given out, not heard yet")
        try await until("heard") { player.isOver }
        player.stop()
        XCTAssertFalse(made[1].isRunning)
        XCTAssertEqual(player.begun, 0)
        center.post(name: .AVAudioEngineConfigurationChange, object: made[1])
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(made.count, 2, "nothing starts after a stop")
    }

    /// #3743: iOS may stop the engine before it tells that the headphones are gone.
    func testNoEngineStartsBeforeTheStopThatHeadphonesBring() async throws {
        var made: [AVAudioEngine] = []
        let center = NotificationCenter()
        let player = SpeakerPlayer(center: center, make: engines { made.append($0) })
        try player.play(VoicePiece(samples: [Float](repeating: 1, count: 4000)))
        _ = try render(made[0], 1000)
        made[0].stop()
        center.post(name: .AVAudioEngineConfigurationChange, object: made[0])
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(made.count, 1, "the speaker stays silent")
        player.stop()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(made.count, 1, "and nothing starts after the stop")
    }

    func testThePlayersStopWaitsForTheFade() throws {
        var made: [AVAudioEngine] = [], out: [Float] = [], waits = 0
        let player = SpeakerPlayer(center: NotificationCenter(), make: engines { made.append($0) }) { _ in
            waits += 1
            if made.last?.isRunning == true, let more = try? self.render(made.last!, 100) { out += more }
        }
        try player.play(VoicePiece(samples: [Float](repeating: 1, count: 24_000)))
        _ = try render(made[0], 1000)
        player.stop()
        XCTAssertEqual(out.first ?? 0, 1, accuracy: 0.01)
        XCTAssertEqual(out[179], 0.5, accuracy: 0.01)
        XCTAssertEqual(out[360...].max(), 0, "silent before the engine stops")
        XCTAssertFalse(made[0].isRunning)
        let count = waits
        player.stop()
        try player.play(VoicePiece(samples: [1]))
        player.stop()
        XCTAssertEqual(waits, count, "no wait when nothing sounds")
    }

    // MARK: Small parts

    func testApplesVoiceGetsNoMarks() {
        XCTAssertEqual(ProsperVoice.plain("Но̀вият ко̀д ѝ рабо̀ти. Ѝ йо̀д, ѝскам на̀й-"), "Новият код ѝ работи. Ѝ йод, искам най-")
    }

    func testThePauseIsTheAuthors() {
        XCTAssertEqual(["Да.", "Да?", "Да!”", "Да…", "часа̀", "Да,"].map(ProsperVoice.pause), [0.65, 0.8, 0.8, 1.05, 0, 0.2])
    }

    func testWordEndsAndSpeed() {
        XCTAssertEqual(VoiceEngine.wordEnds("ab, c.", [1, 2, 3, 4, 5, 6, 7]), [6 * 256, 21 * 256])
        let l = { (frames: Float) in log1p(frames) }
        XCTAssertEqual(VoiceEngine.durations([l(4), 1, l(10), 1, l(0.5), 1, l(9), 0], speed: 2), [2, 5, 1, 0])
    }

    // MARK: The real voice, never played

    private func realFiles() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["VOICE_FILES"] else { throw XCTSkip("no VOICE_FILES") }
        return URL(fileURLWithPath: path)
    }

    /// The stress model on the phone's side chooses as it does on the Mac.
    func testTheRealStressModelReadsAsOnTheMac() async throws {
        struct Answer: Decodable { struct Said: Decodable { let text: String }; let answer: String, said: [Said] }
        let speech = try await BulgarianSpeech.open(try realFiles())
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "BulgarianSoundsAnswers", withExtension: "json"))
        let all = try JSONDecoder().decode([Answer].self, from: Data(contentsOf: url))
        XCTAssertGreaterThan(all.count, 400)
        var other: [String] = []
        for a in all {
            let said = try await speech.sentences(a.answer)
            if said.map(\.text) != a.said.map(\.text) { other.append(a.answer) }
        }
        // The Mac ran another version of ONNX Runtime: a word it was in doubt about may go the other way.
        XCTAssertLessThanOrEqual(other.count, 5, "\(other)")
    }

    func testTheRealVoiceMakesAnAnswer() async throws {
        let directory = try realFiles()
        let voice = ProsperVoice(apple: apple, player: player, defaults: defaults, center: center, directory: directory)
        speaker = VoiceSpeaker(sound: voice)
        speaker.keep(true)
        let began = Date()
        speak("a", "Update-нах приложението за iOS и тестовете минаха. Има ли още нещо за правене днес? Остават две работи, които чакат теб.")
        try await until("the first sentence begins") { player.pass(100); return log.count > 1 }
        print("VOICE #3698 first sound, loading too: \(Date().timeIntervalSince(began)) s")
        try await toTheEnd("a")
        XCTAssertEqual(log.filter { $0.hasPrefix("bg") }, [], "no word by Apple's voice")
        XCTAssertEqual(log.filter { $0.hasPrefix("own") }.count, 3)
        XCTAssertGreaterThan(player.heard.count, 5 * 24_000)
        XCTAssertLessThanOrEqual(player.heard.map(abs).max() ?? 9, 0.971)

        // The longest there can be: an answer's 600 characters with no stop in them.
        let speech = try await BulgarianSpeech.open(directory)
        let long = String(repeating: "сървърът работи добре и тестовете минават бързо, ", count: 20).prefix(598) + "."
        let said = try await speech.sentences(String(long)), before = VoiceTrial.footprint()
        XCTAssertGreaterThan(said.count, 2)
        for s in said {
            let start = Date(), made = try await speech.make(s.sounds, 1)
            print("VOICE #3698 \(made.samples.count / 24_000) s made in \(Date().timeIntervalSince(start)) s, memory \(before >> 20) to \(VoiceTrial.footprint() >> 20) MB")
        }
        XCTAssertLessThan(VoiceTrial.footprint() - before, 300 << 20, "in parts, so never much")
        let normal = try await speech.make(said[0].sounds, 1)
        let fast = try await speech.make(said[0].sounds, 1.4)
        XCTAssertEqual(Double(normal.samples.count) / Double(fast.samples.count), 1.4, accuracy: 0.15, "the model takes the speed")
        XCTAssertEqual(normal.wordEnds.count, said[0].text.split(separator: " ").count, "every word has an end")
    }
}
