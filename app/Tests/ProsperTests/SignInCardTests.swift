import SwiftUI
import XCTest
@testable import Prosper

/// #3584: draws a screen in a window of an iPhone's width and looks at it as VoiceOver does.
@MainActor
final class SignInStage {
    static let studio = SignInNames(mac: "Studio", target: "work-vault", session: "api")
    static let largest = UIContentSizeCategory.accessibilityExtraExtraExtraLarge
    private let window: UIWindow
    let host: UIHostingController<AnyView>

    /// The largest text needs more than one screen: the window is then high enough for all of it.
    init(_ view: some View, text: UIContentSizeCategory = .large, dark: Bool = false) {
        Self.automation(true)
        host = UIHostingController(rootView: AnyView(view))
        window = UIWindow(windowScene: UIApplication.shared.connectedScenes.first as! UIWindowScene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: text == .large ? 874 : 2600)
        window.traitOverrides.preferredContentSizeCategory = text
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        window.rootViewController = host
        window.makeKeyAndVisible()
        Self.spin(0.5)
    }

    func close() {
        window.isHidden = true
        Self.automation(false)
    }

    static func spin(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private static func automation(_ on: Bool) {
        guard let symbol = dlsym(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW), "_AXSSetAutomationEnabled") else { return XCTFail("no accessibility") }
        unsafeBitCast(symbol, to: (@convention(c) (Bool) -> Void).self)(on)
    }

    /// What VoiceOver can stop at.
    var elements: [NSObject] {
        var found: [NSObject] = []
        func walk(_ object: NSObject, _ depth: Int) {
            if object.isAccessibilityElement { if !found.contains(where: { $0 === object }) { found.append(object) }; return }
            guard depth < 50 else { return }
            var children = (object.accessibilityElements as? [NSObject]) ?? []
            let count = object.accessibilityElementCount()
            if count > 0, count != NSNotFound { children += (0..<count).compactMap { object.accessibilityElement(at: $0) as? NSObject } }
            if let view = object as? UIView { children += view.subviews }
            children.forEach { walk($0, depth + 1) }
        }
        walk(host.view, 0)
        return found
    }
    var labels: [String] { elements.compactMap(\.accessibilityLabel) }
    var buttons: [NSObject] { elements.filter { $0.accessibilityTraits.contains(.button) } }

    func tap(_ label: String, line: UInt = #line) {
        guard let button = buttons.first(where: { $0.accessibilityLabel == label }) else { return XCTFail("no button \(label) in \(labels)", line: line) }
        _ = button.accessibilityActivate()
        Self.spin(0.3)
    }

    func hosts(_ text: String) -> [UILabel] {
        func all(_ view: UIView) -> [UILabel] { ((view as? UILabel).map { [$0] } ?? []) + view.subviews.flatMap(all) }
        return all(host.view).filter { $0.attributedText?.string == text }
    }

    /// PNGs in the folder TEST_RUNNER_SIGNIN_SHOTS names, for a person to look at.
    static func shots(_ screens: [(String, AnyView)]) throws {
        guard let dir = ProcessInfo.processInfo.environment["SIGNIN_SHOTS"] else { throw XCTSkip("no folder") }
        for (name, view) in screens {
            for (size, text) in [("normal", UIContentSizeCategory.large), ("largest", largest)] {
                for dark in [false, true] {
                    let stage = SignInStage(view, text: text, dark: dark)
                    defer { stage.close() }
                    let image = UIGraphicsImageRenderer(bounds: stage.host.view.bounds).image { _ in
                        stage.host.view.drawHierarchy(in: stage.host.view.bounds, afterScreenUpdates: true)
                    }
                    try image.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(size)-\(dark ? "dark" : "light").png"))
                }
            }
        }
    }
}

/// #3584: the cards of a sign-in and their texts.
@MainActor
final class SignInCardTests: XCTestCase {
    private let names = SignInStage.studio
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func target(_ change: (inout SignInTarget.Raw) -> Void = { _ in }) throws -> SignInTarget {
        var raw = PasskeySample.raw()
        change(&raw)
        return try SignInTarget(raw, for: raw.name)
    }
    private func ask(_ change: (inout SignInTarget.Raw) -> Void = { _ in }, names: SignInNames? = nil, asked: Int = 1_000_000 - 120) throws -> SignInCard {
        .ask(try target(change), names ?? self.names, asked: asked, now: now)
    }
    private func all() throws -> [(String, SignInCard)] {
        [("ask", try ask()), ("console", .ask(try SignInTarget(SignInTargetDraft.openAI, for: "openai-admin"), names, asked: 1_000_000 - 120, now: now)),
         ("no-target", .noTarget(SignInNames(mac: "Studio", target: "billing"))), ("passkey", .passkey(try PasskeySample.ask(), names)),
         ("refused-15m", .refused(.short, names)), ("refused-day", .refused(.day, names))]
            + SignInText.allCases.map { ("text-\($0.rawValue)", .says($0, names, host: "other.shop.example")) }
            + SignInTrouble.allCases.map { ("trouble-\($0)", .says($0, names)) }
    }
    private func words(_ card: SignInCard) -> [String] {
        [card.title, card.host].compactMap { $0 } + card.lines.map(\.string) + card.choices.map(\.word) + [card.note].compactMap { $0 }
    }

    // MARK: Texts, word for word

    func testCard1() throws {
        XCTAssertEqual(words(try ask()), [
            "Sign in to work-vault?", "shop.example", "Asked by an agent on Studio, 2 minutes ago. It calls its session \"api\".",
            "If you open it, the agent can read and click there as you, until you end it.", "Open", "Refuse", "Refuse, and Quiet for Today"])
        XCTAssertEqual(try ask().choices.map(\.spoken), [
            "Open work-vault, shop.example, for an agent on Studio", "Refuse the sign-in to work-vault", "Refuse, and no sign-in questions from Studio today"])
        XCTAssertEqual(try ask(names: SignInNames(mac: "Studio")).lines[0].string, "Asked by an agent on Studio, 2 minutes ago.", "no name, no sentence about it")
        for (asked, text) in [(1_000_000, "just now"), (1_000_500, "just now"), (1_000_000 - 60, "1 minute ago"), (0, "1 week ago"), (.min, nil), (.max, "just now")] as [(Int, String?)] {
            let line = try ask(asked: asked).lines[0].string
            if let text { XCTAssertTrue(line.hasPrefix("Asked by an agent on Studio, \(text)."), line) }
        }
    }

    func testAConsoleHasOneLineMore() throws {
        let more = "What it makes there, such as a key or a member, stays after you end it."
        XCTAssertFalse(words(try ask()).contains(more))
        for host in ["admin.openai.com", "platform.openai.com", "console.cloud.google.com"] {
            let card = try ask { $0.start = "https://\(host)/"; $0.sites = [host] }
            XCTAssertEqual(card.lines.last?.string, more)
            XCTAssertEqual(card.host, host)
        }
    }

    func testTheOtherCards() throws {
        XCTAssertEqual(words(.noTarget(SignInNames(mac: "Studio", target: "billing"))), [
            "Your iPhone has no target \"billing\"", "An agent on Studio asks for it. Make it only if you told the agent this name.", "Make Target", "Refuse"])
        XCTAssertEqual(words(.waiting), ["The agent is on its way to the sign-in", "Stay here. Your passkey is needed soon.", "Stop"])
        let passkey = SignInCard.passkey(try PasskeySample.ask(), names)
        XCTAssertEqual(words(passkey), ["Use your passkey for", "login.shop.example", "This signs in the page on Studio that the agent opened for work-vault.",
                                        "Sign In", "Refuse", "Safari opens for a moment, and iOS asks for Face ID."])
        XCTAssertEqual(passkey.choices.map(\.spoken), ["Sign in with your passkey for login.shop.example. Opens Safari.", "Refuse"])
        XCTAssertEqual(words(.signedIn(names)), ["Signed in", "work-vault on Studio.", "Done", "End Sign-in"])
        XCTAssertEqual(SignInCard.mayStillList(names), "Studio may still list this iPhone. Turn it off there.")
    }

    func testWhatGoesWrong() {
        for (text, expected) in [
            (.off, ["Studio does not take sign-ins from this iPhone. On the Mac: Settings, General, Agent control, Sign in from iPhone.", "Done"]),
            (.otherKey, ["Studio has a new key. Scan its code again.", "Scan Code", "Done"]),
            (.over, ["No longer needed. This sign-in is over.", "Done"]),
            (.otherDevice, ["Another iPhone or iPad opened this one.", "Done"]),
            (.busy, ["Another sign-in comes first. This one is next.", "Done"]),
            (.updateMac, ["Update Prosper on Studio.", "Done"]),
            (.timedOut, ["Time is up. The agent can ask again.", "Done"]),
            (.failed, ["The sign-in did not work. Studio closed the page and kept nothing of it.", "Done"]),
            (.person, ["The site wants one more step. Do it on Studio within 10 minutes.", "Stop"]),
            (.targetNever, ["Prosper never lets an agent into this site: it guards your account or your passwords.", "Done"]),
            (.targetRefused, ["Studio did not take this target. Check its hosts.", "Edit", "Done"]),
            (.notInTarget, ["The page asks for another site", "other.test", "It is not in work-vault, so nothing was signed.", "Done"]),
            (.hostNotKnown, ["other.test", "Prosper cannot use a passkey for this site yet.", "Done"]),
            (.questionDoesNotFit, ["Studio sent a question that does not fit. Nothing was signed.", "Done"]),
            (.answerDoesNotFit, ["The answer does not fit the question. It was not sent.", "Try Again", "Refuse"]),
            (.endFailed, ["Studio could not close it. It has no way to the network. Try again.", "Try Again", "Done"]),
        ] as [(SignInText, [String])] { XCTAssertEqual(words(.says(text, names, host: "other.test")), expected) }
        for (trouble, expected) in [
            (.macTooOld, ["Prosper on Studio is too old for sign-ins. Everything else works. Update Prosper on the Mac.", "Done"]),
            (.keyOnlySeen, ["Scan the code on Studio first. Settings, Remote Terminal, Pair iPhone.", "Scan Code", "Done"]),
            (.tryingAgain, ["Studio did not answer. Trying again.", "Done"]),
            (.noAnswer, ["Studio did not answer.", "Try Again", "Done"]),
            (.noPasskeyAnswer, ["No answer from your passkey.", "Try Again", "I Have No Passkey Here", "Refuse"]),
            (.extensionDidNotRun, ["The extension did not run. Allow it for accounts.google.com, and make Safari the default browser. In a Private tab it needs its own permission.",
                                   "Open Settings", "Try Again", "Refuse"]),
            (.notStored, ["iPhone could not store the question. Nothing was opened.", "Done"]),
        ] as [(SignInTrouble, [String])] { XCTAssertEqual(words(.says(trouble, names)), expected) }
    }

    func testAfterARefusal() {
        XCTAssertEqual(words(.refused(.short, names)), ["No sign-in questions from Studio for 15 minutes.", "Done"])
        XCTAssertEqual(words(.refused(.day, names)), ["No sign-in questions from Studio until midnight.", "Done"])
    }

    // MARK: Names and hosts

    func testNamesFromTheMacAreCleaned() {
        for (name, clean) in [("Studio", "Studio"), ("a\nb\u{2028}c\t d", "a b c d"), ("a\u{202E}b\u{200B}c\u{0}", "abc"), ("api\". Approved", "api'. Approved"),
                              ("\u{201C}x\u{201D}", "'x'"), (String(repeating: "x", count: 80), String(repeating: "x", count: 64)), ("\u{439}", "\u{439}"),
                              ("a" + String(repeating: "\u{301}", count: 200), "a\u{301}\u{301}"), (" \n ", "")] {
            XCTAssertEqual(SignInNames.plain(name), clean)
            let all = SignInNames(mac: "M" + name, target: name, session: name)
            XCTAssertEqual([all.target, all.session], [clean, clean])
        }
        XCTAssertEqual(SignInNames(mac: "\n").mac, "your Mac")
        XCTAssertEqual(SignInNames(mac: "Stu\ndio").mac, "Stu dio")
        XCTAssertEqual(SignInCard.signedIn(SignInNames(mac: "**x** [y](https://other.test)", target: "t")).lines[0].string, "t on **x** [y](https://other.test).", "no Markdown")
    }

    func testAStackOfMarksStaysInsideItsLine() throws {
        func image(_ text: String) throws -> CGImage {
            let drawing = ImageRenderer(content: SignInSessionLine(text: text).frame(width: 200).padding(40).background(.white))
            return try XCTUnwrap(drawing.cgImage)
        }
        let wild = try image("\"a" + String(repeating: "\u{30D}", count: 60) + String(repeating: "\u{329}", count: 60) + "\".")
        XCTAssertEqual(wild.height, try image("\"api\".").height)
        let pixels = try XCTUnwrap(wild.dataProvider?.data as Data?)
        func isBlank(_ rows: Range<Int>) -> Bool {
            rows.allSatisfy { row in
                let line = pixels[(row * wild.bytesPerRow)..<(row * wild.bytesPerRow + wild.width * wild.bitsPerPixel / 8)]
                return line.allSatisfy { $0 == line.first }
            }
        }
        XCTAssertTrue(isBlank(0..<39))
        XCTAssertTrue(isBlank((wild.height - 39)..<wild.height))
        XCTAssertFalse(isBlank(40..<(wild.height - 40)), "the name itself is there")
        if let dir = ProcessInfo.processInfo.environment["SIGNIN_SHOTS"] {
            try UIImage(cgImage: wild).pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("marks-line.png"))
        }
    }

    func testAHostIsWholeAtTheLargestText() throws {
        let long = "a-very-long-name-for-one-sign-in-page.internationalisation.login.shop.example"
        for host in ["login.shop.example", long] {
            let card = try ask { $0.start = "https://\(host)/"; $0.sites = [host] }
            let stage = SignInStage(SignInCardView(card: card) { _ in }, text: SignInStage.largest)
            defer { stage.close() }
            let label = try XCTUnwrap(stage.hosts(host).first, "the text as it is, without a letter more")
            let style = try XCTUnwrap(label.attributedText?.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
            XCTAssertEqual([style.lineBreakMode, label.lineBreakMode], [.byCharWrapping, .byCharWrapping])
            XCTAssertEqual(style.hyphenationFactor, 0)
            XCTAssertFalse(style.usesDefaultHyphenation)
            XCTAssertEqual(style.baseWritingDirection, .leftToRight)
            XCTAssertEqual(label.numberOfLines, 0)
            XCTAssertGreaterThan(label.font.pointSize, 40)
            XCTAssertLessThanOrEqual(label.sizeThatFits(CGSize(width: label.bounds.width, height: .infinity)).height, label.bounds.height + 1, "nothing of it is cut")
            XCTAssertLessThanOrEqual(label.convert(label.bounds, to: nil).maxX, 402)
            XCTAssertTrue(stage.labels.contains(host), "a line of its own for VoiceOver too")
        }
    }

    func testAHostInASentenceGetsNoHyphen() {
        XCTAssertEqual(String(AttributedString("Allow accounts.google.com. Then\u{2026}").breaksAtDots.characters), "Allow accounts.\u{200B}google.\u{200B}com. Then\u{2026}")
    }

    // MARK: Buttons

    func testEveryCardIsWholeAtEveryText() throws {
        for (name, card) in try all() + [("long", try ask(names: SignInNames(mac: String(repeating: "Studio ", count: 9), session: "api")))] {
            for text in [UIContentSizeCategory.large, SignInStage.largest] { try check(name, card, text) }
        }
    }

    private func check(_ name: String, _ card: SignInCard, _ size: UIContentSizeCategory) throws {
        let stage = SignInStage(SignInCardView(card: card) { _ in }, text: size)
        defer { stage.close() }
        let labels = stage.labels
        let font = UIFont.preferredFont(forTextStyle: .callout, compatibleWith: UITraitCollection(preferredContentSizeCategory: size))
        for line in card.lines {
            let frame = try XCTUnwrap(stage.elements.first { $0.accessibilityLabel == line.string }, name).accessibilityFrame
            let needs = NSAttributedString(string: String(line.text.characters), attributes: [.font: font])
                .boundingRect(with: CGSize(width: 402 - 2 * frame.minX, height: .infinity), options: .usesLineFragmentOrigin, context: nil).height
            XCTAssertGreaterThanOrEqual(frame.height + 3, needs + (line.session == nil ? 0 : font.lineHeight), "\(name): cut: \(line.string)")
        }
        for text in [card.title, card.host, card.note].compactMap({ $0 }) + card.lines.map(\.string) { XCTAssertTrue(labels.contains(text), "\(name): \(text) in \(labels)") }
        XCTAssertEqual(stage.buttons.compactMap(\.accessibilityLabel), card.choices.map(\.spoken), name)
    }

    func testEachButtonSaysItsAction() throws {
        for (name, card) in try all() {
            var done: [SignInCard.Action] = []
            let stage = SignInStage(SignInCardView(card: card) { done.append($0) })
            defer { stage.close() }
            for button in stage.buttons { XCTAssertGreaterThanOrEqual(button.accessibilityFrame.height, 44, "\(name): \(button.accessibilityLabel ?? "")") }
            for choice in card.choices { stage.tap(choice.spoken) }
            XCTAssertEqual(done, card.choices.map(\.action), name)
        }
    }

    func testRefuseSendsItsQuiet() throws {
        let choices = try ask().choices
        XCTAssertEqual(choices.map(\.action), [.open, .refuse(.short), .refuse(.day)])
        for (choice, word) in zip(choices.dropFirst(), ["15m", "day"]) {
            guard case .refuse(let quiet) = choice.action else { return XCTFail(choice.word) }
            let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: SignInRequest.refuse(id: "r1", quiet).payload) as? [String: Any])
            XCTAssertEqual(sent["quiet"] as? String, word)
        }
    }

    func testOnlyCard2HasSignIn() throws {
        for (name, card) in try all() { XCTAssertEqual(card.choices.contains { $0.action == .signIn || $0.word == "Sign In" }, name == "passkey", name) }
        // A question for a host outside the target, all the way to its card.
        let sent = PasskeyAsk.Sent(PasskeySample.question(host: "evil.example"))
        XCTAssertThrowsError(try PasskeyAsk(sent, for: target(), end: PasskeySample.end, at: PasskeySample.arrived, known: PasskeySample.known)) { error in
            let card = SignInCard.says((error as! PasskeyAsk.Refusal).text, names, host: PasskeyAsk.host(of: sent.origin ?? ""))
            XCTAssertEqual(card.host, "evil.example")
            XCTAssertEqual(card.choices.map(\.action), [.done])
        }
    }

    func testPrintingACardShowsSizesOnly() throws {
        for text in [String(describing: try ask()), String(reflecting: names), "\(SignInTargetDraft(PasskeySample.raw()))"] {
            for word in ["shop", "vault", "Studio", "api"] { XCTAssertFalse(text.contains(word), text) }
        }
    }

    func testShots() throws {
        var cards = try all()
        let wild = "b" + String(repeating: "\u{30D}\u{329}", count: 40)
        cards.append(("marks", try ask(names: SignInNames(mac: "Studio", session: String(repeating: wild, count: 30)))))
        try SignInStage.shots(cards.map { ($0.0, AnyView(SignInCardView(card: $0.1) { _ in })) })
    }
}
