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

    /// #3326: with it on, a tap selects a word iOS can't spell and the next letter replaces it.
    @MainActor func testTheFormsFieldsHaveSpellCheckingOff() throws {
        let window = try show(MyWordForm(original: dobby))
        defer { window.isHidden = true }
        let word: UITextField = try field(window), heard: UITextView = try field(window)
        for f in [word, heard] as [any UITextInputTraits] {
            XCTAssertEqual(f.spellCheckingType, .no)
            XCTAssertEqual(f.autocorrectionType, .no)
            XCTAssertEqual(f.autocapitalizationType, UITextAutocapitalizationType.none)
            XCTAssertEqual(f.smartQuotesType, .no)
            XCTAssertEqual(f.smartDashesType, .no)
        }
        XCTAssertEqual(word.accessibilityLabel, "Word")
        XCTAssertEqual(heard.accessibilityLabel, "Heard As")
        let mirrored = try show(MyWordForm(original: dobby).environment(\.layoutDirection, .rightToLeft))
        defer { mirrored.isHidden = true }
        let right: (UITextField, UITextView) = (try field(mirrored), try field(mirrored))
        XCTAssertEqual([word.textAlignment, heard.textAlignment, right.0.textAlignment, right.1.textAlignment], [.left, .left, .right, .right])
    }

    /// Typed into both fields, then Save: the entry has it. A return in Word ends the editing.
    @MainActor func testTypingReachesTheEntry() throws {
        MyWords.put(dobby)
        let window = try show(MyWordForm(original: dobby))
        defer { window.isHidden = true }
        let word: UITextField = try field(window), heard: UITextView = try field(window)
        XCTAssertTrue(word.becomeFirstResponder())
        word.insertText("s")
        settle()
        XCTAssertEqual(word.text, "Dobbys")
        XCTAssertEqual(word.delegate?.textFieldShouldReturn?(word), false)
        XCTAssertFalse(word.isFirstResponder)
        XCTAssertTrue(heard.becomeFirstResponder())
        heard.insertText(", dobi\nrobby")
        settle()
        try save(window)
        XCTAssertEqual(MyWords.load(), [.init(word: "Dobbys", heard: ["Adobe", "Доби", "dobi", "robby"])])
        XCTAssertNil(window.rootViewController?.presentedViewController)
    }

    /// Letters an input method is still composing stay marked, in both fields.
    @MainActor func testMarkedTextIsLeftAlone() throws {
        let window = try show(MyWordForm(original: nil))
        defer { window.isHidden = true }
        let word: UITextField = try field(window), heard: UITextView = try field(window)
        for f in [word, heard] as [UIView & UITextInput] {
            XCTAssertTrue(f.becomeFirstResponder())
            f.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0))
            settle()
            XCTAssertNotNil(f.markedTextRange)
            f.setMarkedText("かん", selectedRange: NSRange(location: 2, length: 0))
            settle()
            XCTAssertNotNil(f.markedTextRange)
            f.unmarkText()
            settle()
            XCTAssertEqual(f.textRange(from: f.beginningOfDocument, to: f.endOfDocument).flatMap(f.text), "かん")
        }
    }

    /// A taken word: Save says why, saves nothing and leaves the form open. An empty one: it's off.
    @MainActor func testSaveSaysWhyItDoesNot() throws {
        MyWords.put(dobby)
        let window = try show(MyWordForm(original: .init(word: "dobby")))
        defer { window.isHidden = true }
        try save(window)
        let alert = try XCTUnwrap(window.rootViewController?.presentedViewController as? UIAlertController)
        XCTAssertEqual(alert.title, "This word is already in the list.")
        XCTAssertEqual(MyWords.load(), [dobby])
        let word: UITextField = try field(window)
        XCTAssertEqual(word.text, "dobby")
        let empty = try show(MyWordForm(original: nil))
        defer { empty.isHidden = true }
        XCTAssertFalse(try saveItem(empty).isEnabled)
    }

    /// Heard As wraps and its row grows, as it's typed too, at the largest text size.
    @MainActor func testHeardAsGrowsWithItsText() throws {
        let window = try show(MyWordForm(original: dobby), size: .accessibility5)
        defer { window.isHidden = true }
        let word: UITextField = try field(window), heard: UITextView = try field(window)
        XCTAssertGreaterThan(try XCTUnwrap(word.font).pointSize, 50)
        XCTAssertEqual(heard.font, word.font)
        let line = heard.bounds.height
        XCTAssertTrue(heard.becomeFirstResponder())
        heard.insertText(", a dobby, the dobby, my dobby")
        settle()
        XCTAssertGreaterThan(heard.bounds.height, line * 2.5)
        XCTAssertEqual(heard.bounds.height, heard.contentSize.height, accuracy: 1)
        XCTAssertLessThanOrEqual(heard.convert(heard.bounds, to: nil).maxX, window.bounds.maxX)
        XCTAssertEqual(word.bounds.width, heard.bounds.width, accuracy: 1)
    }

    /// A long Heard As opens whole, in a row no taller than it needs.
    @MainActor func testALongHeardAsFillsItsRow() throws {
        let long = MyWords.Entry(word: "Dobby", heard: ["Adobe", "Доби", "a dobby", "the dobby", "my dobby", "our dobby"])
        for size in [DynamicTypeSize.large, .accessibility5] {
            let window = try show(MyWordForm(original: long), size: size)
            defer { window.isHidden = true }
            let heard: UITextView = try field(window)
            XCTAssertEqual(heard.bounds.height, heard.contentSize.height, accuracy: 1)
            XCTAssertGreaterThan(heard.bounds.height, try XCTUnwrap(heard.font).lineHeight * 1.9)
            let row = try XCTUnwrap(sequence(first: heard as UIView, next: \.superview).first { $0 is UICollectionViewCell })
            XCTAssertLessThan(row.bounds.height, heard.bounds.height + (size == .large ? 40 : 120))
        }
    }

    /// At the normal size both stay beside their labels, and the same fields, however long the text gets.
    @MainActor func testTheFieldsStayWhileTheTextGrows() throws {
        let window = try show(MyWordForm(original: dobby))
        defer { window.isHidden = true }
        let word: UITextField = try field(window), heard: UITextView = try field(window)
        for f in [word, heard] as [UIView & UITextInput] {
            let left = f.convert(f.bounds, to: nil).minX, line = f.bounds.height
            XCTAssertTrue(f.becomeFirstResponder())
            f.insertText(", a dobby, the dobby, my dobby, our dobby, one dobby")
            settle()
            XCTAssertTrue(f.isFirstResponder)
            XCTAssertNotNil(f.window)
            XCTAssertEqual(f.convert(f.bounds, to: nil).minX, left, accuracy: 1)
            XCTAssertEqual(f.bounds.height > line * 1.5, f === heard)
            XCTAssertEqual(f.convert(f.bounds, to: nil).maxX, window.bounds.maxX - 36, accuracy: 5, "to the row's end, 32 or 40 by the phone")
        }
    }

    /// A text set from outside is shown in both fields, over what was typed.
    @MainActor func testATextFromOutsideIsShown() throws {
        final class Texts: ObservableObject { @Published var word = "Dobby"; @Published var heard = "" }
        struct Fields: View {
            @ObservedObject var texts: Texts
            var body: some View {
                Form {
                    WordField(name: "Word", prompt: "Required", text: $texts.word)
                    HeardField(name: "Heard As", prompt: "Optional", text: $texts.heard)
                }
            }
        }
        let texts = Texts()
        let window = try show(Fields(texts: texts))
        defer { window.isHidden = true }
        let word: UITextField = try field(window), heard: HeardField.Field = try field(window)
        XCTAssertFalse(heard.prompt.isHidden)
        heard.becomeFirstResponder()
        heard.insertText("typed")
        XCTAssertEqual(texts.heard, "typed")
        XCTAssertTrue(heard.prompt.isHidden)
        texts.word = "Robby"
        texts.heard = "rob, bee"
        settle()
        XCTAssertEqual(word.text, "Robby")
        XCTAssertEqual(heard.text, "rob, bee")
        texts.heard = ""
        settle()
        XCTAssertFalse(heard.prompt.isHidden)
        // Not over letters still being composed, and the caret stays where the typing is.
        for f in [word, heard] as [UIView & UITextInput] {
            f.becomeFirstResponder()
            f.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0))
            texts.word = "Dobby"
            texts.heard = "bee"
            settle()
            XCTAssertNotNil(f.markedTextRange)
            f.unmarkText()
            texts.word = "Robby"
            texts.heard = "robby"
            settle()
            f.selectedTextRange = f.position(from: f.beginningOfDocument, offset: 2).flatMap { f.textRange(from: $0, to: $0) }
            f.insertText("x")
            settle()
            XCTAssertEqual(f.offset(from: f.beginningOfDocument, to: try XCTUnwrap(f.selectedTextRange).start), 3)
            XCTAssertEqual(f === word ? texts.word : texts.heard, f === word ? "Roxbby" : "roxbby")
        }
    }


    /// The field of its type under `window`: Word is the one text field, Heard As the one text view.
    @MainActor private func field<F: UIView>(_ window: UIWindow) throws -> F {
        func all(_ v: UIView) -> [F] { [v as? F].compactMap { $0 } + v.subviews.flatMap(all) }
        let found = all(window)
        XCTAssertEqual(found.count, 1)
        return try XCTUnwrap(found.first)
    }

    @MainActor private func saveItem(_ window: UIWindow) throws -> UIBarButtonItem {
        func all(_ c: UIViewController) -> [UIViewController] { [c] + c.children.flatMap(all) }
        let items = all(try XCTUnwrap(window.rootViewController)).map(\.navigationItem)
            .flatMap { ($0.rightBarButtonItems ?? []) + $0.trailingItemGroups.flatMap(\.barButtonItems) }
        return try XCTUnwrap(items.first)
    }

    @MainActor private func save(_ window: UIWindow) throws {
        let item = try saveItem(window)
        XCTAssertTrue(item.isEnabled)
        XCTAssertTrue(UIApplication.shared.sendAction(try XCTUnwrap(item.action), to: item.target, from: item, for: nil))
        settle()
    }

    @MainActor private func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.6)) }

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
        let long = MyWords.Entry(word: "Dobby", heard: ["Adobe", "Доби", "a dobby", "the dobby"])
        try shot("form", MyWordForm(original: dobby))
        try shot("form-new", MyWordForm(original: nil))
        try shot("form-dark", MyWordForm(original: long), dark: true)
        try shot("form-largest", MyWordForm(original: long), size: .accessibility5)
        try shot("form-largest-dark", MyWordForm(original: long), dark: true, size: .accessibility5)
        try shot("form-new-largest", MyWordForm(original: nil), size: .accessibility5)
        try shot("form-rtl", MyWordForm(original: dobby).environment(\.layoutDirection, .rightToLeft))
        try shot("form-taken", MyWordForm(original: .init(word: "Photoshop", heard: ["Adobe"])), dark: true)
    }

    @MainActor private func show<V: View>(_ view: V, dark: Bool = false, size: DynamicTypeSize = .large) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        window.rootViewController = UIHostingController(rootView: NavigationStack { view }.dynamicTypeSize(size))
        window.makeKeyAndVisible()
        settle()
        return window
    }

    @MainActor private func shot<V: View>(_ name: String, _ view: V, dark: Bool = false, size: DynamicTypeSize = .large) throws {
        let window = try show(view, dark: dark, size: size)
        defer { window.isHidden = true }
        var drawn = false
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            drawn = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        XCTAssertTrue(drawn, name)
        guard let out = ProcessInfo.processInfo.environment["MYWORDS_SHOTS"] else { return }
        try XCTUnwrap(image.pngData()).write(to: URL(fileURLWithPath: out).appendingPathComponent("\(name).png"))
    }
}
