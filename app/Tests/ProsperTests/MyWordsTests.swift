import Speech
import SwiftUI
import XCTest
@testable import Prosper

/// My Words (#3317): what `MyWords.apply` replaces and what it leaves, the list's bounds and
/// storage, the sessions offered, and that the live words, the final text, Clean Up Dictation and
/// Apple's engine all go by it.
final class MyWordsTests: XCTestCase {
    private let suite = "MyWordsTests-\(UUID())"
    private var defaults: UserDefaults!
    private let shared = KeyboardSettings.store

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)
        KeyboardSettings.store = { [defaults] in defaults }
    }

    override func tearDown() {
        KeyboardSettings.store = shared
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private let dobby = MyWords.Entry(word: "Dobby", heard: ["Adobe", "Доби"])
    private func apply(_ entries: MyWords.Entry..., to text: String) -> String { MyWords.apply(entries, to: text) }

    // MARK: The text

    func testAHeardAsTextBecomesTheWordInAnyCase() {
        XCTAssertEqual(apply(dobby, to: "ask Adobe, then ADOBE and adobe"), "ask Dobby, then Dobby and Dobby")
        XCTAssertEqual(apply(dobby, to: "Кажи на Доби, после на ДОБИ и доби."), "Кажи на Dobby, после на Dobby и Dobby.")
        XCTAssertEqual(apply(.init(word: "Доби", heard: ["Dobby"]), to: "Hi dobby"), "Hi Доби", "and the other way")
    }

    func testPunctuationAndBlanksAroundItStay() {
        XCTAssertEqual(apply(dobby, to: "(Adobe) “adobe”,  Adobe's\n\tadobe-like… Adobe?!"), "(Dobby) “Dobby”,  Dobby's\n\tDobby-like… Dobby?!")
        XCTAssertEqual(apply(dobby, to: "👍Adobe👨‍👩‍👧 🇧🇬 adobe"), "👍Dobby👨‍👩‍👧 🇧🇬 Dobby")
    }

    func testOnlyWholeWords() {
        for text in ["Adobes", "myAdobe", "Adobe2", "2adobe", "Добида", "удоби", "Доби\u{306}"] {
            XCTAssertEqual(apply(dobby, to: text), text)
        }
        XCTAssertEqual(apply(.init(word: "Go", heard: ["c++", "c"]), to: "c++, c and cc"), "Go, Go and cc", "punctuation in it is itself")
    }

    func testATwoWordTextMatchesOverAnyBlanks() {
        let e = MyWords.Entry(word: "Tailscale", heard: ["tail scale"])
        XCTAssertEqual(apply(e, to: "tail scale, Tail  scale, tail\nscale, tail\u{A0}scale"), "Tailscale, Tailscale, Tailscale, Tailscale")
        XCTAssertEqual(apply(e, to: "tail, scale; detail scale"), "tail, scale; detail scale")
    }

    func testTheLongestGoesFirstWhateverTheOrder() {
        let short = MyWords.Entry(word: "Tail", heard: ["tale"]), long = MyWords.Entry(word: "Tailscale", heard: ["tale scale"])
        XCTAssertEqual(apply(short, long, to: "tale scale and tale"), "Tailscale and Tail")
        XCTAssertEqual(apply(long, short, to: "tale scale and tale"), "Tailscale and Tail")
    }

    /// Each entry's heard-as text is the next one's word: each goes one step only.
    func testAReplacementIsNeverReplaced() {
        let robby = MyWords.Entry(word: "Robby", heard: ["Dobby"])
        XCTAssertEqual(apply(dobby, robby, to: "Adobe and Dobby"), "Dobby and Robby")
        XCTAssertEqual(apply(robby, dobby, to: "Adobe and Dobby"), "Dobby and Robby")
        XCTAssertEqual(apply(.init(word: "A", heard: ["B"]), .init(word: "B", heard: ["A"]), to: "A B"), "B A")
    }

    func testTheWordGoesInAsWritten() {
        XCTAssertEqual(apply(.init(word: #"$1\0 a"#, heard: ["x"]), to: "x."), #"$1\0 a."#)
    }

    /// A capital says how it's spelled; without one, a capital may be a sentence's start.
    func testAWordWithACapitalGetsTheUsersSpelling() {
        XCTAssertEqual(apply(.init(word: "iPhone"), .init(word: "notes"), to: "Iphone. Notes on the IPHONE"), "iPhone. Notes on the iPhone")
        XCTAssertEqual(apply(.init(word: "xcodegen", heard: ["Xcodegen"]), to: "Xcodegen"), "xcodegen", "unless asked for")
    }

    func testAnEmptyListOrNoMatchChangesNothing() {
        let text = " \u{FEFF}Adobe\r\n Добй и\u{306}  e\u{301} 👨‍👩‍👧\u{0} "
        for entries in [[], [MyWords.Entry(word: "plain")], [.init(word: "Zed", heard: ["zet", "", " "])]] {
            XCTAssertEqual(Array(MyWords.apply(entries, to: text).utf8), Array(text.utf8))
        }
        XCTAssertEqual(apply(dobby, to: ""), "")
    }

    // MARK: The list

    func testTheFormsTextsAreTidied() {
        XCTAssertEqual(MyWords.entry("  Big \n Dobby\u{1B} ", heard: " Adobe,, adobe ,\ntail   scale\n, Big Dobby"),
                       .init(word: "Big Dobby", heard: ["Adobe", "tail scale"]))
        XCTAssertEqual(Array(MyWords.entry("и\u{306}").word.unicodeScalars), ["й"])
        XCTAssertEqual(MyWords.entry("👨‍👩‍👧").word, "👨‍👩‍👧")
    }

    func testBounds() {
        let long = String(repeating: "a", count: MyWords.maxLength)
        func problem(_ e: MyWords.Entry, old: String? = nil) -> String? { MyWords.problem(e, replacing: old, in: [dobby]) }
        XCTAssertEqual(problem(MyWords.entry(" \n")), "")
        XCTAssertNil(problem(.init(word: long, heard: [long + "b"].map { String($0.dropFirst()) })))
        XCTAssertNotNil(problem(.init(word: long + "a")))
        XCTAssertNotNil(problem(.init(word: "x", heard: [long + "a"])))
        XCTAssertNil(problem(.init(word: "x", heard: (0..<MyWords.maxHeard).map { "h\($0)" })))
        XCTAssertNotNil(problem(.init(word: "x", heard: (0...MyWords.maxHeard).map { "h\($0)" })))
        XCTAssertEqual(problem(.init(word: "dobby")), "This word is already in the list.")
        XCTAssertNil(problem(.init(word: "DOBBY", heard: ["adobe"]), old: "Dobby"), "itself")
        XCTAssertEqual(problem(.init(word: "Photoshop", heard: ["ADOBE"])), "“ADOBE” is already used for another word.")
        let full = (0..<MyWords.maxWords).map { MyWords.Entry(word: "w\($0)") }
        XCTAssertNotNil(MyWords.problem(.init(word: "x"), in: full))
        XCTAssertNil(MyWords.problem(.init(word: "x"), replacing: "w1", in: full), "an edit of a full list")
    }

    func testAddEditAndDelete() {
        XCTAssertEqual(MyWords.load(), [])
        XCTAssertTrue(MyWords.put(.init(word: "zed")))
        XCTAssertTrue(MyWords.put(dobby))
        XCTAssertEqual(MyWords.load(), [dobby, .init(word: "zed")], "A–Z")
        XCTAssertFalse(MyWords.put(.init(word: "ZED")))
        XCTAssertFalse(MyWords.put(.init(word: "")))
        XCTAssertTrue(MyWords.put(.init(word: "Zed", heard: ["set"]), replacing: "zed"))
        XCTAssertEqual(MyWords.load(), [dobby, .init(word: "Zed", heard: ["set"])])
        MyWords.delete("Dobby")
        MyWords.delete("Dobby")
        XCTAssertEqual(MyWords.load(), [.init(word: "Zed", heard: ["set"])])
    }

    func testAnUnreadableListIsEmptyAndStaysAsItIs() {
        for bad in [Data("{".utf8) as Any, Data(#"[{"word":1}]"#.utf8), "text", 7] {
            defaults.set(bad, forKey: MyWords.key)
            XCTAssertEqual(MyWords.load(), [])
            XCTAssertEqual(MyWords.applied(to: "Adobe"), "Adobe")
            MyWords.delete("Dobby")
            XCTAssertEqual(defaults.object(forKey: MyWords.key) as? NSObject, bad as? NSObject)
        }
        XCTAssertEqual(MyWords.load(nil), [])
    }

    func testSessionOffers() {
        XCTAssertEqual(MyWords.offers(["dobby", "Quorbit", " quorbit ", "", String(repeating: "x", count: 41), "api"], in: [dobby]), ["Quorbit", "api"])
        XCTAssertEqual(MyWords.offers(["Dobby"], in: [dobby]), [])
        XCTAssertEqual(MyWords.offers([], in: []), [])
        XCTAssertEqual(MyWords.offers(["x"], in: (0..<MyWords.maxWords).map { .init(word: "w\($0)") }), [], "full")
    }

    // MARK: Who goes by it

    private func state(_ phase: Dictation.State.Phase = .listening) -> Dictation.State {
        .init(id: UUID(), phase: phase, heartbeat: Date())
    }

    /// Dobby is Robby's heard-as text too, so a second pass anywhere would show.
    private func chain() {
        MyWords.put(dobby)
        MyWords.put(.init(word: "Robby", heard: ["Dobby"]))
        MyWords.put(.init(word: "Tailscale", heard: ["tail scale"]))
    }

    func testAppleAloneTypesAndShowsTheWords() {
        chain()
        var s = state(), held = ""
        s.heard(" ask Adobe", final: false, preview: false, held: &held)
        XCTAssertEqual(s.tail, "ask Dobby")
        s.heard("Ask Adobe.", final: true, preview: false, held: &held)
        XCTAssertEqual(s.phrases, ["Ask Dobby."])
        XCTAssertEqual(s.tail, "")
        s.heard(" ", final: true, preview: false, held: &held)
        XCTAssertEqual(s.phrases, ["Ask Dobby."])
        XCTAssertEqual(held, "")
    }

    /// With a speech model Apple's words are a preview; if the model fails they go in as shown.
    func testApplesPreviewShowsTheWordsOnce() {
        chain()
        var s = state(), held = ""
        s.heard("Adobe uses tail", final: true, preview: true, held: &held)
        XCTAssertEqual(s.tail, "Dobby uses tail")
        s.heard("scale", final: false, preview: true, held: &held)
        XCTAssertEqual(s.tail, "Dobby uses Tailscale")
        XCTAssertEqual(s.phrases, [])
        s.settle(nil)
        XCTAssertEqual(s.phrases, ["Dobby uses Tailscale"])
    }

    func testTheSpeechModelsPreviewAndFinalTextHaveTheWords() {
        chain()
        var s = state()
        s.preview("Кажи на Доби")
        XCTAssertEqual(s.tail, "Кажи на Dobby")
        s.settle(" Кажи на Доби. ")
        XCTAssertEqual(s.phrases, ["Кажи на Dobby."])
    }

    func testCleanUpKeepsTheWordsInTheText() {
        let text = "ask Dobby about notes"
        let plain = Rewrite.Command.dictation.instructions(for: text)
        XCTAssertFalse(plain.contains("own words"))
        for word in ["Dobby", "notes", "Quorbit"] { MyWords.put(.init(word: word)) }
        XCTAssertTrue(Rewrite.Command.dictation.instructions(for: text).contains("keep them exactly as written: Dobby, notes."))
        XCTAssertEqual(Rewrite.Command.dictation.instructions(for: "ask about it"), plain, "none of them there")
        XCTAssertFalse(Rewrite.Command.fix.instructions(for: text).contains("Dobby"))
    }

    func testAppleGetsTheWordsAndNothingForAnEmptyList() throws {
        guard #available(iOS 26, *) else { throw XCTSkip("iOS 26") }
        XCTAssertNil(MyWords.context([]))
        XCTAssertEqual(MyWords.context([dobby, .init(word: "zed")])?.contextualStrings, [.general: ["Dobby", "zed"]])
    }

    // MARK: The screens

    /// Drawn whole; the pictures go to `MYWORDS_SHOTS` when it's set.
    @MainActor func testTheScreensDraw() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let real = SessionsSnapshot.dir
        SessionsSnapshot.dir = { dir }
        defer { SessionsSnapshot.dir = real; try? FileManager.default.removeItem(at: dir) }
        try shot("empty", MyWordsList())
        chain()
        MyWords.put(.init(word: "xcodegen"))
        let rows = ["Dobby", "api refactor", "Quorbit"].map { SessionsSnapshot.Row(name: $0, title: $0, state: nil) }
        try JSONEncoder().encode(SessionsSnapshot(machine: UUID(), mac: "Mac", rows: rows)).write(to: dir.appendingPathComponent("sessions.json"))
        try shot("list", MyWordsList())
        try shot("list-dark", MyWordsList(), dark: true)
        try shot("list-largest", MyWordsList(), size: .accessibility5)
        try shot("form", MyWordForm(original: dobby))
        try shot("form-largest", MyWordForm(original: dobby), size: .accessibility5)
        try shot("form-taken", MyWordForm(original: .init(word: "Photoshop", heard: ["Adobe"])), dark: true)
    }

    @MainActor private func shot<V: View>(_ name: String, _ view: V, dark: Bool = false, size: DynamicTypeSize = .large) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        window.rootViewController = UIHostingController(rootView: NavigationStack { view }.dynamicTypeSize(size))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        var drawn = false
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            drawn = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        XCTAssertTrue(drawn, name)
        guard let out = ProcessInfo.processInfo.environment["MYWORDS_SHOTS"] else { return }
        try XCTUnwrap(image.pngData()).write(to: URL(fileURLWithPath: out).appendingPathComponent("\(name).png"))
    }
}
