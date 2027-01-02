import AVFoundation
import XCTest
@testable import Prosper

/// #3743: a route of made-up outputs, and the news that it is no longer the phone's.
final class FakeRoute: AVAudioSessionRouteDescription, @unchecked Sendable {
    private final class Port: AVAudioSessionPortDescription, @unchecked Sendable {
        private let type: AVAudioSession.Port
        init(_ type: AVAudioSession.Port) { self.type = type; super.init() }
        override var portType: AVAudioSession.Port { type }
    }

    private let ports: [AVAudioSessionPortDescription]
    init(_ types: [AVAudioSession.Port]) { ports = types.map(Port.init); super.init() }
    override var outputs: [AVAudioSessionPortDescription] { ports }

    static func post(_ center: NotificationCenter, _ reason: AVAudioSession.RouteChangeReason = .oldDeviceUnavailable, from old: [AVAudioSession.Port] = [.headphones]) {
        center.post(name: AVAudioSession.routeChangeNotification, object: nil,
                    userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue, AVAudioSessionRouteChangePreviousRouteKey: FakeRoute(old)])
    }
}

/// #3743: another voice without the phone's audio session, and with every language.
@MainActor
final class NoSession: VoiceSound {
    private let voice: VoiceSound
    var note: (String) -> Void = { _ in }
    init(_ voice: VoiceSound) { self.voice = voice }
    var onEnded: ((Int) -> Void)? { get { voice.onEnded } set { voice.onEnded = newValue } }
    var onInterrupted: (() -> Void)? { get { voice.onInterrupted } set { voice.onInterrupted = newValue } }
    func hasVoice(_ language: VoiceText.Language) -> Bool { true }
    func takeSession() throws { note("take") }
    func giveSessionBack() { note("give") }
    func say(_ sentence: String, _ language: VoiceText.Language, id: Int) {
        note((language == .bulgarian ? "bg " : "en ") + sentence)
        voice.say(sentence, language, id: id)
    }
    func stopAtWord() -> Bool { voice.stopAtWord() }
    func stopNow() { note("stop"); voice.stopNow() }
}

/// #3330: an answer made into text for the ear, and the speaker on a silent voice (`FakeVoice`).
@MainActor
final class VoiceSpeechTests: XCTestCase {

    private func ear(_ text: String) -> String? { VoiceText.spoken(text)?.text }

    // MARK: Text for the ear

    func testAnEnglishAnswer() {
        let answer = """
        ## Result

        The **login test** fails because `makeSession()` returns _nil_ — fixed in \
        `app/Sources/Login/Session.swift`:

        ```swift
        let s = makeSession() // e.g. nil. Always.
        ```

        - Added a check ✅
        - [x] Ran the suite: 41 passed, 0 failed.
        * See [the pull request](https://example.com/demo/app/pull/12)

        | Test | Time |
        |------|-----:|
        | login | 1.4 s |

        > Committed as 3f9a1bc.
        Logs: https://example.com/logs/77?x=1.
        """
        XCTAssertEqual(VoiceText.spoken(answer), .init(text: """
        Result.
        The login test fails because makeSession returns nil — fixed in Session.swift:
        Added a check.
        Ran the suite: 41 passed, 0 failed.
        See the pull request.
        Committed as. Logs: a link.
        There is code on the screen.
        There is a table on the screen.
        """, language: .english))
    }

    func testABulgarianAnswerWithLatinNames() {
        let answer = """
        ### Готово

        Оправих `SessionStore.swift` в **Demo**, т.е. тестът вече минава 🎉

        1. Качих промяната: https://example.com/demo/pull/7
        2. Пуснах `xcodebuild test`

        ```
        a very long block of Latin code that must not make this an English text at all
        ```
        Име | Време
        --- | ---
        вход | 1.4 с
        """
        XCTAssertEqual(VoiceText.spoken(answer), .init(text: """
        Готово.
        Оправих SessionStore.swift в Demo, т.е. тестът вече минава.
        1. Качих промяната: линк.
        2. Пуснах xcodebuild test.
        На екрана има код.
        На екрана има таблица.
        """, language: .bulgarian))
    }

    func testEachMark() {
        let rows: [(String, String?)] = [
            // Code.
            ("Before.\n```\nx\n```\nAfter.", "Before.\nAfter.\nThere is code on the screen."),
            ("Before.\n~~~~\nx\n~~~\ny\n~~~~\nAfter.", "Before.\nAfter.\nThere is code on the screen."),
            ("Before.\n````\n```\nx\n```\n````\nAfter.", "Before.\nAfter.\nThere is code on the screen."),
            ("Cut:\n```swift\nlet a = 1", "Cut:\nThere is code on the screen."),
            ("> Quoted.\n> ```\n> x\n> ```\n> On.", "Quoted.\nOn.\nThere is code on the screen."),
            ("Two.\n```\na\n```\n```\nb\n```", "Two.\nThere is code on the screen."),
            ("Run ```make``` now", "Run make now."), ("```make``` now", "make now."),
            ("Before.\n```\nx\n```swift\ny\n```\nAfter.", "Before.\nAfter.\nThere is code on the screen."),
            ("Before.\r\n```\r\nx\r\n```\r\nAfter.", "Before.\nAfter.\nThere is code on the screen."),
            // Tables.
            ("Cut.\n| a | b |", "Cut.\nThere is a table on the screen."),
            ("Before\n| a | b |\nafter", "Before.\nafter.\nThere is a table on the screen."),
            ("Use a | b here", "Use a | b here."), ("Use a | b\n---\nText", "Use a | b.\nText."),
            // Links and images.
            ("See [docs](https://example.com/a_(b)) now", "See docs now."),
            ("[https://example.com/x](https://example.com/x)", "a link."),
            ("At (https://example.com/x), or <https://example.com/y>!", "At (a link), or a link!"),
            ("Open www.example.com/a.", "Open a link."),
            ("Shot: ![the screen](shot.png) done", "Shot: done."),
            // Marks.
            ("# One #\nTwo", "One.\nTwo."),
            ("One\ntwo\n\nthree", "One two.\nthree."),
            ("+ a\n  more\n• b;\n- c?", "a more.\nb;\nc?"),
            ("Title\n---\nText\n\n***\n\nEnd\n====", "Title.\nText.\nEnd."),
            ("***Very*** ~~old~~ *new* __init__", "Very old new init."),
            ("snake_case_name and *.swift, 2 * 3 * 4", "snake_case_name and *.swift, 2 * 3 * 4."),
            ("**Never closed", "Never closed."),
            ("He said \"stop.\"", "He said \"stop.\""),
            // Paths.
            ("In ~/work/demo/main.swift:12 and ./a/b/", "In main.swift:12 and b."),
            ("Added the `.gitignore` file", "Added the .gitignore file."),
            ("Either src/main.swift or a/b", "Either src/main.swift or a/b."),
            ("In app/Sources/main.swift.", "In main.swift."), ("On iOS/macOS/Linux.", "On iOS/macOS/Linux."),
            ("On 12/30/2026", "On 12/30/2026."),
            // Hashes and UUIDs.
            ("Commit 3f9a1bc7d2e4f5a6b7c8d9e0f1a2b3c4d5e6f7a8, then more", "Commit, then more."),
            ("Session 0F8FAD5B-D9CB-469F-A165-70867728950E (3f9a1bc) ended", "Session ended."),
            ("The defaced facade has 1234567 rows", "The defaced facade has 1234567 rows."),
            // Emoji, control and hidden characters.
            ("👩‍💻 Done 🇧🇬 1️⃣ ✔️ ✓ 👍🏽", "Done 1."),
            ("\u{1B}[31mRed\u{1B}[0m\u{7} zero\u{200B}width\u{E0B0}\u{E000} and\u{A0}20\u{B0}", "Red zerowidth and 20°."),
            // Nothing to say.
            ("", nil), (" \n\n", nil), ("🎉👍", nil), ("3f9a1bc", nil), ("---", nil), ("…", nil), ("![shot](a.png)", nil),
            ("```\nonly code\n```", "There is code on the screen."),
        ]
        for (text, said) in rows { XCTAssertEqual(ear(text), said, text) }
    }

    func testATextWithoutLettersTakesTheFallback() {
        XCTAssertEqual(VoiceText.spoken("```\nlet a\n```", fallback: .bulgarian), .init(text: "На екрана има код.", language: .bulgarian))
        XCTAssertEqual(VoiceText.spoken("42", fallback: .bulgarian)?.language, .bulgarian)
        XCTAssertEqual(VoiceText.spoken("Done", fallback: .bulgarian)?.language, .english)
    }

    func testTheLimitCutsAtASentenceEnd() throws {
        let sentence = "This one is forty characters long, yes.."   // 40 with its two dots
        XCTAssertEqual(sentence.count, 40)
        let line = String(sentence.dropLast()) + " "                 // 40 with its space
        let whole = String(String(repeating: line, count: 15).dropLast())
        XCTAssertEqual(whole.count, 599)
        XCTAssertEqual(ear(whole), whole, "within the limit: all of it, no closing line")
        XCTAssertEqual(ear(whole + " More."), whole + "\nThe rest is on the screen.")
        XCTAssertEqual(ear(whole + " More.\n```\nx\n```"), whole + "\nThere is code on the screen.\nThe rest is on the screen.")

        XCTAssertEqual(ear(whole.dropLast(40) + " A last one that runs well over what is said of a text."),
                       whole.dropLast(40) + "\nThe rest is on the screen.", "at a sentence, not at the last word that fits")

        let words = String(repeating: "дума ", count: 200)
        let said = try XCTUnwrap(ear(words))
        XCTAssertEqual(said, String(repeating: "дума ", count: 120).dropLast() + "\nОстаналото е на екрана.", "one endless sentence: at a word")
        XCTAssertEqual(ear(String(repeating: "x", count: 700)), String(repeating: "x", count: 600) + "\nThe rest is on the screen.")
    }

    // MARK: Language

    func testLanguage() {
        let rows: [(String, VoiceText.Language)] = [
            ("All tests pass.", .english), ("Всички тестове минават.", .bulgarian),
            ("абв defghij", .bulgarian),      // 3 of 10
            ("абв defghijk", .english),       // 3 of 11
            ("Пуснах xcodebuild test", .bulgarian), ("The word да means yes", .english),
            ("да 1234567890 !!!!!!!!", .bulgarian), ("", .english), ("123", .english),
        ]
        for (text, language) in rows { XCTAssertEqual(VoiceText.language(of: text), language, text) }
        XCTAssertEqual(VoiceText.language(of: "123", fallback: .bulgarian), .bulgarian)
    }

    // MARK: The first paragraph

    func testFirstParagraph() {
        let rows: [(String, Bool, String)] = [
            ("One. Two\nthree\n\nFour.", false, "One. Two\nthree"),
            ("One.\r\n\r\nTwo.", false, "One."),
            ("Only one, no end", false, "Only one, no end"),
            ("\n\nOne.\n\nTwo.", false, "\n\nOne."),
            ("## Title\n\nOne.\n\nTwo.", false, "## Title\n\nOne."),
            ("**Title**\n\nOne.\n\nTwo.", false, "**Title**\n\nOne."),
            ("```\na\n\nb\n```\n\nOne.\n\nTwo.", false, "```\na\n\nb\n```\n\nOne."),
            ("| a |\n|---|\n\nOne.\n\nTwo.", false, "| a |\n|---|\n\nOne."),
            ("One:\n```\na\n\nb\n```\nstill.\n\nTwo.", false, "One:\n```\na\n\nb\n```\nstill."),
            // Whole: a line with only "…" is the writer's own.
            ("One.\n…\nTwo.", false, "One.\n…\nTwo."),
            // Cut: the head, "…", the tail.
            ("One. Two\n\nThree fo\n…\ntail. End.", true, "One. Two"),
            ("One.\n\n…\ntail.", true, "One."),
            ("One is done. Two is **do\n…\nne. End.", true, "One is done."),
            ("Uses main.swift. Now at version 1.\n…\n4 of it.", true, "Uses main.swift."),
            ("Готово, т.е. минава. Остава да пус\n…\nна.", true, "Готово, т.е. минава."),
            ("- One\n- Two\n- Thr\n…\nee", true, "- One\n- Two"),
            ("- One\n- Two. Thr\n…\nee", true, "- One\n- Two."),
            ("no sentence ends in he\n…\nre", true, "no sentence ends in"),
            ("One. Two is cut", true, "One."),
        ]
        for (text, cut, first) in rows { XCTAssertEqual(VoiceText.firstParagraph(text, cut: cut), first, text) }
    }

    func testAResponseCutAt1024BytesIsSaidToItsLastFullSentence() {
        let sentence = "Тестът за вход вече минава в новата среда. "
        var head = String(repeating: sentence, count: 40)
        while head.utf8.count > 1024 { head.removeLast() }
        let said = VoiceText.spoken(VoiceText.firstParagraph(head + "\n…\n" + sentence, cut: true))
        XCTAssertEqual(said?.language, .bulgarian)
        XCTAssertEqual(said?.text, String(String(repeating: sentence, count: head.count / sentence.count).dropLast()))
    }

    // MARK: Sentences

    func testSentences() {
        let rows: [(String, [String])] = [
            ("One. Two! Three? Four", ["One.", "Two!", "Three?", "Four"]),
            ("Version 1.4 is out. It has main.swift v2.0.1.", ["Version 1.4 is out.", "It has main.swift v2.0.1."]),
            ("Use a cache, e.g. Redis, i.e. memory. Done.", ["Use a cache, e.g. Redis, i.e. memory.", "Done."]),
            ("Tests, docs etc. are in. Tests, docs etc. Next one.", ["Tests, docs etc. are in.", "Tests, docs etc.", "Next one."]),
            ("See no. 5 and fig. 2. The answer is no. Go on.", ["See no. 5 and fig. 2.", "The answer is no.", "Go on."]),
            ("Ask J. Doe. I think so.", ["Ask J. Doe.", "I think so."]),
            ("So did I. Then it ran.", ["So did I.", "Then it ran."]),
            ("Напр. Demo, т.е. този. Има и др. файлове. Чете стр. 5 от 2026 г. Край.",
             ["Напр. Demo, т.е. този.", "Има и др. файлове.", "Чете стр. 5 от 2026 г.", "Край."]),
            ("На 5. март минава. Общо 41. Край.", ["На 5. март минава.", "Общо 41.", "Край."]),
            ("1. Fix it\n2. Run it", ["1. Fix it", "2. Run it"]),
            ("Wait... what? Well… Yes.", ["Wait... what?", "Well…", "Yes."]),
            ("He said \"stop.\" Then (it ran.) Good.", ["He said \"stop.\"", "Then (it ran.)", "Good."]),
            ("Really?! Yes. Docs etc? yes.", ["Really?!", "Yes.", "Docs etc?", "yes."]),
            ("A line etc.\nand another", ["A line etc.", "and another"]),
            ("… — \n\n!", []), ("", []),
        ]
        for (text, sentences) in rows { XCTAssertEqual(VoiceText.sentences(text), sentences, text) }
    }

    // MARK: The speaker

    private final class FakeVoice: VoiceSound {
        var onEnded: ((Int) -> Void)?
        var onInterrupted: (() -> Void)?
        var voices: Set<VoiceText.Language> = [.english, .bulgarian]
        var refusesSession = false, isIdle = false
        var log: [String] = []
        var id = 0

        func hasVoice(_ language: VoiceText.Language) -> Bool { voices.contains(language) }
        func takeSession() throws {
            if refusesSession { throw NSError(domain: "FakeVoice", code: 1) }
            log.append("take")
        }
        func giveSessionBack() { log.append("give") }
        func say(_ sentence: String, _ language: VoiceText.Language, id: Int) {
            self.id = id
            log.append((language == .bulgarian ? "bg " : "en ") + sentence)
        }
        func stopAtWord() -> Bool { log.append("word"); return !isIdle }
        func stopNow() { log.append("stop") }
        /// The sentence being said is over.
        func end() { onEnded?(id) }
    }

    private let voice = FakeVoice()
    private lazy var speaker = VoiceSpeaker(sound: voice)
    private var ends: [String] = []

    private func speak(_ name: String, _ text: String, _ language: VoiceText.Language = .english, replacing: Bool = false) {
        speaker.speak(text, language, replacing: replacing) { self.ends.append("\(name) \($0)") }
    }

    func testSentencesAndTextsGoInOrderAndTheSessionIsGivenBackOnce() {
        speak("a", "One. Two.")
        speak("b", "Три.", .bulgarian)
        XCTAssertEqual(voice.log, ["take", "en One."], "one at a time, one session")
        XCTAssertTrue(speaker.speaking)
        voice.end()
        XCTAssertEqual(ends, [])
        voice.end()
        XCTAssertEqual(ends, ["a finished"])
        XCTAssertTrue(speaker.speaking)
        voice.end()
        XCTAssertEqual(voice.log, ["take", "en One.", "en Two.", "bg Три.", "give"])
        XCTAssertEqual(ends, ["a finished", "b finished"])
        XCTAssertFalse(speaker.speaking)
        voice.end()   // twice
        speaker.stop()
        XCTAssertEqual(ends.count, 2)
        XCTAssertEqual(voice.log.last, "give")
        XCTAssertEqual(voice.log.filter { $0 == "give" }.count, 1)
    }

    func testStopEndsEveryTextOnceAndALateEndIsNotTheNextTexts() {
        speak("a", "One. Two.")
        speak("b", "Three.")
        let old = voice.id
        speaker.stop()
        XCTAssertEqual(voice.log, ["take", "en One.", "stop", "give"], "the session is back before stop returns: the mic is next")
        XCTAssertEqual(ends, ["a stopped", "b stopped"])
        XCTAssertFalse(speaker.speaking)
        speak("c", "Four. Five.")
        voice.onEnded?(old)
        XCTAssertEqual(voice.log.suffix(2), ["take", "en Four."])
        XCTAssertEqual(ends.count, 2)
    }

    func testStopWithNothingSaidLeavesTheSessionAlone() {
        speaker.stop()
        speaker.muted = true
        voice.onInterrupted?()
        XCTAssertEqual(voice.log, [], "the mic's session is not ours to give back")
    }

    func testReplaceWaitsForTheWord() {
        speak("a", "One. Two.")
        speak("b", "Three.")
        speak("c", "Four.", replacing: true)
        XCTAssertEqual(voice.log, ["take", "en One.", "word"])
        XCTAssertEqual(ends, ["a replaced", "b replaced"])
        speak("d", "Five.", replacing: true)   // again, before the word is over
        speak("e", "Six.")
        XCTAssertEqual(voice.log, ["take", "en One.", "word"])
        voice.end()
        voice.end()
        voice.end()
        XCTAssertEqual(voice.log, ["take", "en One.", "word", "en Five.", "en Six.", "give"])
        XCTAssertEqual(ends, ["a replaced", "b replaced", "c replaced", "d finished", "e finished"])
    }

    func testReplaceWithNothingBeingSaid() {
        speak("a", "One.", replacing: true)
        XCTAssertEqual(voice.log, ["take", "en One."])
        voice.isIdle = true   // the voice was done, its end still on the way
        let old = voice.id
        speak("b", "Two. Three.", replacing: true)
        voice.onEnded?(old)
        XCTAssertEqual(voice.log, ["take", "en One.", "word", "en Two."])
        XCTAssertEqual(ends, ["a replaced"])
    }

    func testReplaceCutsAWordThatNeverEnds() async throws {
        speaker.wordTimeout = 0.05
        speak("a", "One.")
        speak("b", "Two. Three.", replacing: true)
        let old = voice.id
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(voice.log, ["take", "en One.", "word", "stop", "en Two."])
        voice.onEnded?(old)
        XCTAssertEqual(voice.log.last, "en Two.")
    }

    func testTheWordsTimerSparesWhatCameAfter() async throws {
        speaker.wordTimeout = 0.05
        speak("a", "One.")
        speak("b", "Two.", replacing: true)
        voice.end()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(voice.log, ["take", "en One.", "word", "en Two."])
        speak("c", "Three.", replacing: true)
        speaker.stop()
        speak("d", "Four.")
        try await Task.sleep(nanoseconds: 300_000_000)
        voice.end()
        XCTAssertEqual(voice.log.suffix(5), ["stop", "give", "take", "en Four.", "give"])
        XCTAssertEqual(ends, ["a replaced", "b replaced", "c stopped", "d finished"])
    }

    func testAnOldWordsTimerSparesTheNextCutWord() async throws {
        speaker.wordTimeout = 0.05
        speak("a", "One.")
        speak("b", "Two.", replacing: true)
        voice.end()
        speaker.wordTimeout = 60
        speak("c", "Three.", replacing: true)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(voice.log, ["take", "en One.", "word", "en Two.", "word"])
    }

    func testACallStopsItAndNothingStartsAgain() {
        speak("a", "One. Two.")
        voice.onInterrupted?()
        voice.end()
        XCTAssertEqual(voice.log, ["take", "en One.", "stop", "give"])
        XCTAssertEqual(ends, ["a interrupted"])
        XCTAssertFalse(speaker.speaking)
    }

    func testMute() {
        speak("a", "One. Two.")
        speaker.muted = true
        XCTAssertEqual(voice.log, ["take", "en One.", "stop", "give"])
        speak("b", "Three.")
        XCTAssertEqual(ends, ["a muted", "b muted"])
        XCTAssertEqual(voice.log.count, 4)
        speaker.muted = false
        XCTAssertEqual(voice.log.count, 4, "nothing comes back by itself")
        speak("c", "Four.")
        XCTAssertEqual(voice.log.last, "en Four.")
    }

    func testWhatCannotBeSaidEndsAtOnceAndLeavesTheRest() {
        voice.voices = [.english]
        speak("a", "Готово.", .bulgarian)
        speak("b", "…")
        voice.refusesSession = true
        speak("c", "One.")
        XCTAssertEqual(ends, ["a noVoice", "b empty", "c noSound"])
        XCTAssertEqual(voice.log, [], "no Cyrillic with the English voice, no session taken")
        XCTAssertFalse(speaker.speaking)
        voice.refusesSession = false
        speak("d", "Delivered.")
        speak("e", "Готово.", .bulgarian, replacing: true)
        XCTAssertEqual(voice.log, ["take", "en Delivered."])
        voice.end()
        XCTAssertEqual(ends.suffix(2), ["e noVoice", "d finished"])
    }

    func testAnEndMaySpeakAgain() {
        speaker.speak("One.", .english) { _ in self.speak("b", "Two.") }
        speaker.stop()
        XCTAssertEqual(voice.log, ["take", "en One.", "stop", "give", "take", "en Two."])
        XCTAssertTrue(speaker.speaking)
        XCTAssertEqual(ends, [])
    }

    func testOnlyTheStartOfAnInterruptionCounts() async throws {
        let center = NotificationCenter()
        let live = LiveVoice(center: center)
        var calls = 0
        live.onInterrupted = { calls += 1 }
        func post(_ type: AVAudioSession.InterruptionType) async throws {
            center.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try await post(.ended)
        XCTAssertEqual(calls, 0)
        try await post(.began)
        XCTAssertEqual(calls, 1)
    }

    final class FakeSynthesizer: AVSpeechSynthesizer, @unchecked Sendable {
        var said: [AVSpeechUtterance] = [], stops = 0
        override func speak(_ utterance: AVSpeechUtterance) { said.append(utterance) }
        override func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool { stops += 1; return true }
    }

    // MARK: The headphones are taken away (#3743)

    func testOnlyAPrivateOutputThatWentAwayCounts() async throws {
        let center = NotificationCenter(), live = LiveVoice(center: center)
        var calls = 0
        live.onInterrupted = { calls += 1 }
        func check(_ expected: Int, _ what: String, _ post: () -> Void) async throws {
            calls = 0
            post()
            try await Task.sleep(nanoseconds: 30_000_000)
            XCTAssertEqual(calls, expected, what)
        }
        for port: AVAudioSession.Port in [.headphones, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP, .usbAudio, .carAudio] {
            try await check(1, "\(port.rawValue) went away") { FakeRoute.post(center, from: [port]) }
        }
        try await check(1, "one of two") { FakeRoute.post(center, from: [.builtInSpeaker, .headphones]) }
        for port: AVAudioSession.Port in [.builtInSpeaker, .builtInReceiver, .airPlay, .HDMI, .lineOut] {
            try await check(0, "\(port.rawValue) went away") { FakeRoute.post(center, from: [port]) }
        }
        try await check(0, "no output") { FakeRoute.post(center, from: []) }
        for reason: AVAudioSession.RouteChangeReason in [.unknown, .newDeviceAvailable, .categoryChange, .override, .wakeFromSleep,
                                                         .noSuitableRouteForCategory, .routeConfigurationChange] {
            try await check(0, "reason \(reason.rawValue)") { FakeRoute.post(center, reason) }
        }
        try await check(0, "no route named") {
            center.post(name: AVAudioSession.routeChangeNotification, object: nil,
                        userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
        }
        try await check(0, "nothing named") { center.post(name: AVAudioSession.routeChangeNotification, object: nil) }
    }

    func testHeadphonesTakenAwayStopApplesVoice() async throws {
        let center = NotificationCenter()
        var made: [FakeSynthesizer] = [], log: [String] = []
        let sound = NoSession(LiveVoice(center: center) { made.append(FakeSynthesizer()); return made.last! })
        sound.note = { log.append($0) }
        speaker = VoiceSpeaker(sound: sound)
        func settle() async throws { try await Task.sleep(nanoseconds: 50_000_000) }
        FakeRoute.post(center)
        try await settle()
        XCTAssertEqual(log, [], "nothing is read: the session is not ours to give back")
        speak("a", "One. Two.")
        speak("b", "Three.")
        FakeRoute.post(center, .newDeviceAvailable, from: [.builtInSpeaker])
        FakeRoute.post(center, .categoryChange)
        try await settle()
        XCTAssertTrue(speaker.speaking)
        XCTAssertEqual(made.map(\.stops), [0])
        await Task.detached { FakeRoute.post(center) }.value   // not on the main thread, as iOS does
        FakeRoute.post(center)   // twice in a row
        try await settle()
        XCTAssertEqual(made[0].stops, 1)
        XCTAssertEqual(log, ["take", "en One.", "stop", "give"])
        XCTAssertEqual(ends, ["a interrupted", "b interrupted"], "the texts that wait are dropped too, as for a call")
        FakeRoute.post(center, .newDeviceAvailable, from: [.builtInSpeaker])
        try await settle()
        XCTAssertFalse(speaker.speaking, "nothing starts again by itself")
        XCTAssertEqual(log.count, 4)
        speak("c", "Four.")
        XCTAssertEqual(log.suffix(2), ["take", "en Four."])
        // A text that comes between the news and the main thread is stopped too.
        speaker.stop()
        FakeRoute.post(center)
        speak("d", "Five.")
        try await settle()
        XCTAssertEqual(ends.suffix(2), ["c stopped", "d interrupted"])
    }

    func testASentenceStoppedBeforeItStartedIsStoppedAgain() async throws {
        var made: [FakeSynthesizer] = [], ended: [Int] = []
        let live = LiveVoice(center: NotificationCenter()) { made.append(FakeSynthesizer()); return made.last! }
        live.onEnded = { ended.append($0) }
        func settle() async throws { try await Task.sleep(nanoseconds: 50_000_000) }
        live.say("One.", .english, id: 1)
        live.stopNow()
        live.say("Two.", .english, id: 2)
        XCTAssertEqual(made.map(\.said.count), [1, 1], "the next sentence is not in the stopped one's queue")
        let (old, new) = (made[0], made[made.count - 1])
        XCTAssertTrue(new.delegate === live)
        live.speechSynthesizer(old, didStart: old.said[0])
        live.speechSynthesizer(new, didStart: new.said[0])
        try await settle()
        XCTAssertEqual([old.stops, new.stops], [2, 0])
        live.speechSynthesizer(old, didCancel: old.said[0])
        live.speechSynthesizer(new, didFinish: new.said[0])
        try await settle()
        XCTAssertEqual(ended, [1, 2], "cut or finished, a sentence is over")
        live.speechSynthesizer(old, didStart: old.said[0])
        try await settle()
        XCTAssertEqual(old.stops, 2, "let go once it was over")
    }
}
