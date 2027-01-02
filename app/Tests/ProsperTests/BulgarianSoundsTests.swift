import CryptoKit
import XCTest
@testable import Prosper

/// #3697. BulgarianSoundsAnswers.json is what the author's Python and his stress model say on a Mac for the same answers,
/// with our steps in Python before them: `asked` holds the model's questions (a hash) and the vowel it chose for each word.
final class BulgarianSoundsTests: XCTestCase {
    private struct Answer: Decodable {
        struct Asked: Decodable { let sum: String; let best: [Int] }
        struct Said: Decodable { let text: String, sounds: String }
        let answer: String, asked: [Asked?], said: [Said]
    }

    private static func answers() throws -> [Answer] {
        let url = try XCTUnwrap(Bundle(for: BulgarianSoundsTests.self).url(forResource: "BulgarianSoundsAnswers", withExtension: "json"))
        return try JSONDecoder().decode([Answer].self, from: Data(contentsOf: url))
    }

    private static func key(_ q: BulgarianSounds.Question) -> String {
        func list<T>(_ x: [T]) -> String { x.map { "\($0)" }.joined(separator: ",") }
        let all = [list(q.ids), list(q.tokWord), list(q.chars), list(q.vpos), list(q.vmask.map { $0 ? 1 : 0 }),
                   list(q.cap.map { Int($0) }), "\(q.words)", "\(q.letters)", "\(q.vowels)"].joined(separator: "|")
        return String(SHA256.hash(data: Data(all.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16))
    }

    private static func logits(_ best: [Int], _ q: BulgarianSounds.Question) -> [Float] {
        best.flatMap { b in (0..<q.vowels).map { $0 == b ? 5 : -5 } }
    }

    private struct Unknown: Error {}

    private static func stored(_ all: [Answer]) -> BulgarianSounds.Model {
        let known = Dictionary(all.flatMap(\.asked).compactMap { $0 }.map { ($0.sum, $0.best) }) { a, _ in a }
        return { q in
            guard let best = known[key(q)] else { throw Unknown() }
            return logits(best, q)
        }
    }

    // Two models that only show what a rule did: one stresses the first vowel of every word, the other the last one.
    private static let first = BulgarianSounds { q in logits(Array(repeating: 0, count: q.words), q) }
    private static let last = BulgarianSounds { q in
        logits((0..<q.words).map { w in q.vmask[(w * q.vowels)..<((w + 1) * q.vowels)].filter { $0 }.count - 1 }, q)
    }

    private func say(_ text: String, _ voice: BulgarianSounds = last) async throws -> String {
        try await voice.sentences(text).map(\.sounds).joined(separator: " ")
    }

    private func check(_ text: String, _ sounds: String, _ name: String, line: UInt = #line) async throws {
        try await check(text, sounds, Self.last, name, line: line)
    }

    private func check(_ text: String, _ sounds: String, _ voice: BulgarianSounds, _ name: String, line: UInt = #line) async throws {
        let said = try await say(text, voice)
        XCTAssertTrue(said.contains(sounds), "\(name): \(said)", line: line)
    }

    // MARK: As on the Mac

    func testEveryAnswerSoundsAsOnTheMac() async throws {
        let all = try Self.answers()
        XCTAssertGreaterThanOrEqual(all.count, 200)
        let voice = BulgarianSounds(model: Self.stored(all))
        for (i, a) in all.enumerated() {
            let said = try? await voice.sentences(a.answer)
            XCTAssertEqual(said, a.said.map { BulgarianSounds.Sentence(text: $0.text, sounds: $0.sounds) }, "answer \(i): \(a.answer)")
        }
    }

    // MARK: What the author's rules cannot read

    func testNumbersFilesAndSigns() async throws {
        try await check("Виж #12.", "nˈɔmɛr dvanˈajsɛt", "an issue")
        try await check("Виж номер #12.", "vˈiʃ nˈɔmɛr dvanˈajsɛt", "номер is said once")
        try await check("Качих 1.4.2 днес.", "ɛdnˈɔ tˈɔʧka ʧˈɛtiri tˈɔʧka dvˈɛ", "a version")
        try await check("На 01.03.2026 г. почна.", "mˈart", "a date is no version")
        try await check("Виж main.swift сега.", "mˈɛjn tˈɔʧka suˈift", "a file")
        try await check("Тежи 5 MB сега.", "mɛɡabajtˈa", "a size")
        try await check("От тук -> там.", "tˈuk kɤm tˈam", "an arrow")
        try await check("Чака ~5 реда.", "ˈɔkɔɫɔ pˈɛt", "about")
        try await check("Тук/там е.", "tˈuk tˈam", "a slash")
        try await check("Кара 90 км/ч сега.", "kiɫɔmˈɛtra f ʧˈas", "a speed keeps its slash")
    }

    func testEnglishWords() async throws {
        try await check("Виж build-ът.", "bˈiɫdɤt", "a Bulgarian ending")
        try await check("Виж deploy-а.", "dipɫˈɔja", "an ending after й")
        try await check("Виж SQL.", "ˈɛs kʲˈu ˈɛɫ", "capitals are spelled")
        try await check("Виж RAM.", "ɹˈæm", "capitals read as a word")
        try await check("Виж GitHub.", "ɡˈitxɤp", "our list")
        try await check("Виж the window.", "ðə wˈɪndoʊ", "the dictionary")
        try await check("Виж typescript.", "tajpskrˈipt", "the author's table")
        try await check("Виж windowTable.", "wˈɪndoʊ tˈeɪbəl", "parts of a name")
        try await check("Виж github's.", "ɡˈitxɤps", "'s")
        try await check("Виж xyzzy.", "ksizzi", "an unknown word goes by letters")
        try await check("Виж café.", "kəfˈeɪ", "a letter with an accent")
        try await check("Виж iOS и macOS.", "ˌajɔuˈɛs i mˌakɔuˈɛs", "#3698: as picked by ear")
    }

    /// #3698: "update" is the thing, with its stress in front; update-нах is what somebody does.
    func testUpdateIsANounAndAVerb() async throws {
        for end in ["на", "нах", "нахме", "наха", "нат", "ната", "не", "ва", "вам", "ваме"] {
            let said = try await say("Сега Update-\(end) това.")
            XCTAssertTrue(said.contains("ɤbdˈɛjt"), "\(end): \(said)")
        }
        for noun in ["update", "update-а", "update-ът", "update-и", "update-ите"] { try await check("Виж \(noun).", "ˈɤbdɛjt", noun) }
    }

    // MARK: Marks by the use of a word

    func testTheseAndDoYouHaveMakeRabotiANoun() async throws {
        let noun = "rˈabɔti", verb = "rabɔtˈi"
        try await check("Тези две работи са готови.", noun, "тези")
        try await check("Тези 3 работи са готови.", noun, "тези with digits")
        try await check("Имаш ли 2 работи?", noun, "имаш ли")
        try await check("Имаш ли три опита?", "ˈɔpita", "имаш ли with опита")
        try await check("От тези 3 работи само първият.", verb, "от тези stays a verb")
        try await check("Тези два работи ли ги спря?", verb, "два is no number of работи")
        try await check("Знаеш ли 2 работи ли?", verb, "ли after another verb")
        try await check("Тези два работят.", "rabɔtʲˈat", "работят")
        try await check("Сървър 3 работи.", verb, "a label")
    }

    func testTheOtherMarks() async throws {
        try await check("Остават ми две работи.", "rˈabɔti", "counted")
        try await check("Сървър 4 работи.", "rabˈɔti", "a label and its number")
        try await check("След два опита спря.", "ˈɔpita", "след")
        try await check("Чаках пет часа.", "ʧˈasa", "a length")
        try await check("Вече е пет часа.", "ʧasˈa", Self.first, "a time")
        try await check("Вървя 22 часа.", "dvˈa ʧˈasa", "two in a length")
        try await check("Добави два реда.", "dˈɔbavi", Self.first, "a report has no mark")
        try await check("Виж файла и добави ключа.", "dɔbavˈi", Self.first, "a request after a request")
        try await check("Агентът качи файла.", "kˈaʧi", "a fact")
        try await check("Виж логина.", "ɫˈɔɡina", "the word list")
    }

    /// The same words are a request or a report by the sentence before them.
    func testTheWholeAnswerIsRead() async throws {
        let request = "dɔbavˈi"
        try await check("Добави нов екран.", request, Self.first, "alone")
        let told = try await say("Помощникът свърши. Добави нов екран.", Self.first)
        XCTAssertFalse(told.contains(request), "after a report: \(told)")
    }

    // MARK: The model and the actor

    func testSentencesKeepTheirEndAndShortOnesJoin() async throws {
        let said = try await Self.last.sentences("Не. Готово е. Сега чакам да мине проверката!")
        XCTAssertEqual(said.map { String($0.text.suffix(1)) }, ["!"])
        let two = try await Self.last.sentences("Проверката мина без грешки. Сега чакам да мине другата?")
        XCTAssertEqual(two.map { String($0.text.suffix(1)) }, [".", "?"])
    }

    func testNothingToSay() async throws {
        for text in ["", " \n", "🎉"] {
            let said = try await Self.last.sentences(text)
            XCTAssertTrue(said.allSatisfy { $0.sounds.isEmpty }, "\(said)")
        }
    }

    func testWrongLogitsAreRefused() async throws {
        for wrong in [[], [Float](repeating: .nan, count: 2)] as [[Float]] {
            do {
                _ = try await BulgarianSounds { _ in wrong }.sentences("Готово")
                XCTFail("said \(wrong)")
            } catch BulgarianSounds.Failure.logits {} catch { XCTFail("\(error)") }
        }
    }

    func testAFailedModelLeavesTheNextAnswerWhole() async throws {
        let calls = Calls()
        let voice = BulgarianSounds { q in
            if await calls.next() == 1 { throw Unknown() }
            return Self.logits(Array(repeating: 0, count: q.words), q)
        }
        do { _ = try await voice.sentences("Готово е."); XCTFail("no error") } catch is Unknown {}
        try await check("Готово е.", "ɡˈɔtɔvɔ", voice, "after an error")
    }

    private actor Calls { var n = 0; func next() -> Int { n += 1; return n } }

    /// The actor lets a second answer in while the first waits for the model.
    func testTwoAnswersAtOnce() async throws {
        let voice = BulgarianSounds { q in
            try await Task.sleep(for: .milliseconds(30))
            return Self.logits(Array(repeating: 0, count: q.words), q)
        }
        async let a = voice.sentences("Сървърът спря. Логовете чакат проверка.")
        async let b = voice.sentences("Файлът липсва от вчера.")
        let (one, two) = try await (a, b)
        XCTAssertEqual(one.map(\.sounds).joined(separator: " "), "sˈɤrvɤrɤt sprʲˈa. ɫˈɔɡɔvɛtɛ ʧˈakat prˈɔvɛrka.")
        XCTAssertEqual(two.map(\.sounds).joined(separator: " "), "fˈajɫɤt lˈipsva ɔt fʧˈɛra.")
    }

    /// A closure written in main-actor code, as the app's will be.
    @MainActor func testTheModelRunsOffTheMainThreadAndInTime() async throws {
        let voice = BulgarianSounds { q in
            XCTAssertFalse(Thread.isMainThread)
            return Self.logits(Array(repeating: 0, count: q.words), q)
        }
        var text = "Поправих #3501 и качих версия 1.4.2 в TestFlight в 14:05. Остават две работи: screenshot за магазина и deploy-а. "
        while text.count < 600 { text += text }
        text = String(text.prefix(600))
        var times: [Double] = []
        for _ in 0..<5 {
            let start = Date()
            _ = try await voice.sentences(text)
            times.append(Date().timeIntervalSince(start) * 1000)
        }
        print("#3697 600 characters, ms: first \(Int(times[0])), then \(times.dropFirst().map { Int($0) })")
        XCTAssertLessThan(times[0], 5000)
    }

    /// The main thread stands still here, so an answer that needs it never comes.
    func testAnAnswerNeedsNoMainThread() {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            _ = try? await BulgarianSounds { q in Self.logits(Array(repeating: 0, count: q.words), q) }.sentences("Готово е.")
            done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 20), .success)
    }

    func testTheLicencesAreInTheApp() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "LICENSE-BulgarianSounds", withExtension: "txt"))
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("Mony Dochev") && text.contains("Carnegie Mellon University"))
    }
}
