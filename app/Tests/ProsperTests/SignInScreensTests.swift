import CryptoKit
import SwiftTerm
import SwiftUI
import XCTest
@testable import Prosper

/// #3636: the sign-in on the screen: Home and what is open over it, the window of the card, Settings. Made-up sites, Macs and keys.
@MainActor final class SignInScreensTests: XCTestCase {
    private typealias S = PasskeySample
    private static let one = "si-" + String(repeating: "a", count: 26), two = "si-" + String(repeating: "b", count: 25) + "7"
    private let saved = (read: SavedMacs.read, transport: SavedSignInMacs.transport, access: CodeScanner.access, make: CodeScanner.make, tell: SignInCardSheet.tellVoiceOver)
    private var world: SignInWorld!
    private var window: UIWindow!
    /// Of the app under the tests, or what a test before left.
    private var others: [UIWindow] = []

    override func setUp() async throws {
        world = SignInWorld()
        others = scene.windows
        SavedSignInMacs.transport = { ProsperTransport(host: "127.0.0.1", port: 1, securePort: 1, mac: .mac($1)) }   // nothing listens there
        automation(true)
    }

    override func tearDown() async throws {
        world.model.closed()
        if world.model.isUnderWay { world.model.refuse(); world.model.closed() }
        try await until("no card is left") { card == nil }
        window?.rootViewController?.dismiss(animated: false)
        window?.isHidden = true
        window?.rootViewController = nil
        automation(false)
        others = []
        (SavedMacs.read, SavedSignInMacs.transport, CodeScanner.access, CodeScanner.make, SignInCardSheet.tellVoiceOver) = saved
        world.defaults.removePersistentDomain(forName: world.suite)
        try? FileManager.default.removeItem(at: world.targets.file)
    }

    private func automation(_ on: Bool) {
        guard let symbol = dlsym(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW), "_AXSSetAutomationEnabled") else { return XCTFail("no accessibility") }
        unsafeBitCast(symbol, to: (@convention(c) (Bool) -> Void).self)(on)
    }

    // MARK: what is on the screen

    private struct Late: Error {}
    private func until(_ what: String, line: UInt = #line, _ ok: () -> Bool) async throws {
        let end = Date().addingTimeInterval(8)
        while !ok() {
            guard Date() < end else {
                XCTFail("not seen: \(what). Card: \(Set(card.map(labels) ?? [])). Below: \(Set(window.map(labels) ?? []))", line: line)
                throw Late()
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
    private func rest(_ seconds: Double = 0.7) async throws { try await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    private var scene: UIWindowScene { UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first! }
    /// The window of the card.
    private var card: UIWindow? { scene.windows.first { $0.windowLevel == .init(0.5) && !$0.isHidden && !others.contains($0) } }
    private var sheet: UIViewController? { card?.rootViewController?.presentedViewController }

    private func nodes(_ object: NSObject, _ depth: Int = 0) -> [NSObject] {
        guard depth < 60, (object as? UIView)?.isHidden != true else { return [] }
        var kids = (object.accessibilityElements as? [NSObject]) ?? []
        let count = object.accessibilityElementCount()
        if count > 0, count != NSNotFound { kids += (0..<count).compactMap { object.accessibilityElement(at: $0) as? NSObject } }
        if let view = object as? UIView { kids += view.subviews }
        return [object] + kids.flatMap { nodes($0, depth + 1) }
    }
    private func labels(_ window: UIWindow) -> [String] { nodes(window).compactMap(\.accessibilityLabel) }
    private func has(_ text: String, _ window: UIWindow?) -> Bool { window.map { labels($0).contains { $0.contains(text) } } ?? false }
    private func says(_ text: String) -> Bool { has(text, card) }
    private func button(_ label: String, _ window: UIWindow?) -> NSObject? {
        window.flatMap { nodes($0).last { $0.accessibilityLabel == label && $0.accessibilityTraits.contains(.button) } }
    }
    /// As a finger or VoiceOver would, once it is there.
    private func tap(_ label: String, _ window: UIWindow?, times: Int = 1, line: UInt = #line) async throws {
        try await until("button \(label)", line: line) { button(label, window) != nil }
        let found = button(label, window)
        for _ in 0..<times { _ = found?.accessibilityActivate() }
        await world.turns()
    }
    /// On the card, and only when it has come to rest: a tap while it moves is lost.
    private func press(_ label: String, times: Int = 1, line: UInt = #line) async throws {
        try await until("the card stands still", line: line) { sheet.map { !$0.isBeingPresented && !$0.isBeingDismissed } ?? false }
        try await until("button \(label)", line: line) { button(label, card) != nil }
        world.now += SignInCardSheet.settles   // #3683: a person who has read it
        try await tap(label, card, times: times, line: line)
    }
    private func noCard(line: UInt = #line) async throws { try await until("no card", line: line) { card == nil } }

    private func show(_ view: some View, width: CGFloat? = nil) {
        window = UIWindow(windowScene: scene)
        if let width { window.frame.size.width = width }
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
    }
    /// Home over the made-up world. `requests`: what Studio lists at the start.
    private func home(_ route: Route? = nil, _ requests: [[String: Any]] = [], logins: [[String: Any]] = []) async throws {
        await world.start()
        show(HomeView(store: world.store, route: route, signIn: world.model))
        try world.open("list", world.studio).list(requests, logins: logins)
        try world.open("list", world.attic).list()
        await world.turns()
        try await rest()
    }

    private func request(_ id: String = one, target: String = "work-vault", asked: Int = 1000) -> [String: Any] {
        ["id": id, "kind": "passkey", "target": target, "session": "api", "asked": asked, "state": "waiting"]
    }
    private func login(_ id: String = "lo-7") -> [String: Any] { ["id": id, "target": "work-vault", "session": "api", "since": 2000, "state": "signed_in"] }
    private func push(_ id: String = one, mac: String = "dev-0") async {
        world.live.tapped(LivePush(userInfo: ["aps": ["alert": "x"], "mac_id": mac, "kind": "signin", "id": id]))
        await world.turns()
    }
    /// The list that is asked at the end of a sign-in.
    private func lists(_ requests: [[String: Any]], logins: [[String: Any]]) async throws {
        try await until("the list is asked") { world.calls.contains { $0.isOpen && $0.word == "list" } }
        await world.lists(requests, logins: logins)
    }
    /// From the tap on the push to card 1.
    private func card1(line: UInt = #line) async throws {
        await push()
        try world.open("list", world.studio, line: line).list([request()])
        try await until("card 1", line: line) { says("Sign in to work-vault?") }
    }
    /// "Open" was tapped; then the question is there.
    private func question(_ change: [String: Any?] = [:]) async throws {
        try world.open("open").state("page", n: 2)
        await world.turns()
        try world.open("wait").state("question", n: 3, ["question": S.question(change)])
        await world.turns()
    }
    private let open = "Open work-vault, shop.example, for an agent on Studio"
    private let signIn = "Sign in with your passkey for login.shop.example. Opens Safari."

    // MARK: over whatever is open

    /// Card 1 comes, can be used and goes, and below nothing has moved.
    private func comesAndGoes(_ place: String, line: UInt = #line) async throws {
        func below() -> [UIViewController] {
            var all: [UIViewController] = [], next = window.rootViewController
            while let one = next { all.append(one); next = one.presentedViewController }
            return all
        }
        // The bar says another number of pages while the keyboard goes or comes.
        func words() -> Set<String> { Set(labels(window).filter { !$0.hasPrefix("Vertical scroll bar") && !$0.hasPrefix("A Sign-in Waits") }) }
        let before = below(), first = words()
        try await card1(line: line)
        try await until("\(place): the card stands", line: line) { button(open, card) != nil && sheet?.isBeingPresented == false }
        XCTAssertTrue(card?.isKeyWindow == true, place, line: line)
        XCTAssertEqual(card?.accessibilityViewIsModal, true, place, line: line)
        XCTAssertEqual(below(), before, place, line: line)
        try await press("Close", line: line)
        try await noCard(line: line)
        XCTAssertNil(world.model.card, place, line: line)
        XCTAssertEqual(below(), before, "\(place): what was open is open", line: line)
        XCTAssertEqual(words(), first, place, line: line)
        XCTAssertTrue(window.isKeyWindow, place, line: line)
        XCTAssertEqual(world.count("open"), 0, line: line)
    }

    func testTheCardOverHomeAndSettings() async throws {
        try await home()
        try await comesAndGoes("Home")
        window.isHidden = true
        show(HomeView(store: world.store, route: .settings, signIn: world.model))
        try await until("Settings") { has("Settings", window) && button("Sign-ins", window) != nil || has("Account", window) }
        try await rest()
        try await comesAndGoes("Settings")
    }

    /// Edit with the keyboard up, then the pairing sheet over Edit, then an alert over that.
    func testTheCardOverSheetsTheKeyboardAndAnAlert() async throws {
        try await home(.connect)
        try await tap("Edit", window)
        try await until("Edit") { button("Save", window) != nil }
        try await rest()
        let field = try XCTUnwrap(nodes(window).compactMap { $0 as? UITextField }.first)
        field.becomeFirstResponder()
        field.insertText(" 2")
        try await rest()
        XCTAssertTrue(field.isFirstResponder)
        try await comesAndGoes("Edit with the keyboard")
        XCTAssertTrue(field.isFirstResponder, "the keyboard is back")
        XCTAssertTrue(field.text?.hasSuffix(" 2") == true, "nothing typed is lost")
        field.resignFirstResponder()

        let top = try XCTUnwrap(window.rootViewController?.presentedViewController)
        let pair = UIHostingController(rootView: PairSheet(PairModel(store: self.world.store, id: self.world.studio, start: .type)))
        top.present(pair, animated: false)
        try await rest()
        try await comesAndGoes("Pair")
        pair.present(UIAlertController(title: "An alert", message: nil, preferredStyle: .alert), animated: false)
        try await rest()
        try await comesAndGoes("an alert")
        pair.dismiss(animated: false)
        pair.dismiss(animated: false)
    }

    private func terminal() throws -> TerminalView { try XCTUnwrap(nodes(window).lazy.compactMap { $0 as? TerminalView }.first) }

    func testTheTerminalStaysAsItWas() async throws {
        await world.start()
        try world.open("list", world.studio).list()
        show(HStack {
            NavigationStack { TerminalScreen(transport: DemoTransport(), session: DchSession(name: "demo", alias: "Demo session")) }
        }.background { SignInPlace(model: world.model) })
        try await rest(2)
        let view = try terminal()
        view.feed(text: (1...200).map { "line \($0)\r\n" }.joined())
        try await rest()
        for isTyping in [false, true] {
            _ = isTyping ? view.becomeFirstResponder() : view.resignFirstResponder()
            try await rest()
            view.contentOffset.y = (view.contentSize.height - view.bounds.height) / 2
            try await rest(0.3)
            let place = view.contentOffset, size = (view.getTerminal().cols, view.getTerminal().rows)
            try await card1()
            try await press("Close")
            try await noCard()
            try await rest()
            XCTAssertTrue(try terminal() === view, "the same session")
            XCTAssertEqual(view.isFirstResponder, isTyping)
            XCTAssertEqual(view.contentOffset.y, place.y, accuracy: 1, "typing \(isTyping)")
            XCTAssertEqual(view.getTerminal().cols, size.0)
            XCTAssertEqual(view.getTerminal().rows, size.1)
        }
    }

    /// Voice mode's card is open and listens: it stays so, with the keyboard down and up.
    func testTheVoiceCardStaysAsItWas() async throws {
        let hardware = TerminalKeyboard.hardwareKeyboardConnected
        TerminalKeyboard.hardwareKeyboardConnected = { false }
        defer { TerminalKeyboard.hardwareKeyboardConnected = hardware }
        await world.start()
        try world.open("list", world.studio).list()
        let rig = VoiceModeRig(), over = SignInOver(world.model)
        over.scene = scene
        let host = TerminalHostVC(conn: SessionConnection(transport: SpyTransport(), session: rig.voice.session), handle: TermHandle(voice: rig.voice))
        window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await rest()
        rig.voice.toggle()
        rig.hear("look why the login test fails")
        await rig.settle()
        let voice = try XCTUnwrap(host.voiceCard)
        for isTyping in [false, true] {
            let view = try terminal()
            _ = isTyping ? view.becomeFirstResponder() : view.resignFirstResponder()
            try await rest()
            let frame = voice.frame, log = rig.log
            XCTAssertEqual(voice.statusLabel.text, "Listening…")
            try await card1()
            try await press("Close")
            try await noCard()
            try await rest()
            XCTAssertTrue(host.voiceCard === voice, "typing \(isTyping)")
            XCTAssertTrue(rig.voice.open)
            XCTAssertEqual(voice.frame, frame, "typing \(isTyping)")
            XCTAssertEqual(voice.statusLabel.text, "Listening…")
            XCTAssertEqual(voice.wordsLabel.text, "look why the login test fails")
            XCTAssertEqual(rig.log, log, "the microphone was not touched")
            XCTAssertEqual(view.isFirstResponder, isTyping)
        }
        rig.voice.close()
    }

    /// The Mac answers before the sheet is drawn: the card has what it said, not "Asking".
    func testTheAnswerThatCameBeforeTheSheet() async throws {
        await world.start()
        await push()
        let sheet = SignInCardSheet(model: world.model)
        try world.open("list", world.studio).list([request()])
        await world.turns()
        show(sheet)
        try await until("card 1") { has("Sign in to work-vault?", window) }
        XCTAssertFalse(has("Asking Studio", window))
    }

    /// One goes and the next comes at the same moment.
    func testACardWhileTheLastOneGoes() async throws {
        try await home(nil, [request()])
        world.model.choose(try XCTUnwrap(world.row(world.studio)?.requests.first), of: world.studio)
        try await until("card 1") { says("Sign in to work-vault?") && sheet?.isBeingPresented == false }
        world.model.done()
        try await until("it goes") { sheet?.isBeingDismissed == true }
        await push(mac: "dev-none")
        try await until("the next") { says("whose key you have not confirmed") }
        try await rest()
        XCTAssertTrue(says("whose key you have not confirmed"))
        XCTAssertNotNil(world.model.card)
    }

    // MARK: closed, and the way back

    func testASwipeLeavesTheSignInAndHomeHasTheWayBack() async throws {
        try await home()
        try await card1()
        try await press(open)
        try await until("waiting") { says("The agent is on its way") }
        try await until("it stands") { sheet?.isBeingPresented == false }
        sheet?.dismiss(animated: true)   // what iOS does after a swipe
        try await noCard()
        XCTAssertTrue(world.model.isUnderWay)
        XCTAssertEqual(world.count("refuse"), 0)
        try await until("the row") { button("Sign-in Under Way: work-vault on Studio", window) != nil }
        try await question()
        try await until("the question brings it back") { button(signIn, card) != nil }
        XCTAssertEqual(world.opened, [], "and no more than that")
        XCTAssertEqual(world.count("answer"), 0)
        try await press("Close")
        try await noCard()
        try await until("the row says more") { button("Your Passkey Is Needed: work-vault on Studio", window) != nil }
        try await rest()
        XCTAssertNil(card, "closed on the question, only a tap brings it back")
        try await tap("Your Passkey Is Needed: work-vault on Studio", window)
        try await until("card 2") { button(signIn, card) != nil }

        try await press("Close")
        try await noCard()
        world.model.refuse()
        try await until("over, and nobody looked") { world.model.shown == nil }
        XCTAssertEqual(world.model.waiting, [], "the list of before still has it")
        XCTAssertNil(card)
        try await until("the row went") { !has("work-vault on Studio", window) }
    }

    func testOneRowInHomeWhileARequestWaits() async throws {
        try await home()
        XCTAssertFalse(has("Sign-in", window), "\(labels(window))")
        world.model.refresh(world.studio)
        await world.turns()
        try world.open("list", world.studio).list([request(), request(Self.two, target: "billing")])
        let row = "A Sign-in Waits: work-vault on Studio"
        try await until("the row") { button(row, window) != nil }
        XCTAssertEqual(Set(labels(window).filter { $0.hasPrefix("A Sign-in Waits:") }), [row], "one, not two")
        XCTAssertNil(card, "it waits for a tap")
        try await tap(row, window)
        try await press("Refuse the sign-in to work-vault")
        try world.open("refuse").state("refused", n: 2)
        try await until("15 minutes") { says("No sign-in questions from Studio for 15 minutes.") }
        try world.open("list", world.studio).list()
        try await press("Done")
        try await noCard()
        try await until("no row") { !has("Sign-in Waits", window) }
    }

    func testARequestThatIsOverGoesFromHome() async throws {
        try await home(nil, [request()])
        try await until("the row") { has("A Sign-in Waits", window) }
        let asked = world.count("list")
        world.isBehind = true
        await world.wake()
        XCTAssertEqual(world.count("list"), asked, "nothing is asked behind")
        world.isBehind = false
        await world.wake()
        try await until("asked again") { world.count("list") == asked + 1 }
        try world.open("list", world.studio).list()
        try await until("no row") { !has("A Sign-in Waits", window) }
    }

    // MARK: the buttons and the texts

    func testTwoTapsAreOneAndNothingOpensByItself() async throws {
        try await home()
        try await card1()
        try await rest()
        XCTAssertEqual(world.count("open"), 0)
        try await press(open, times: 2)
        XCTAssertEqual(world.count("open"), 1)
        try await question()
        try await until("card 2") { button(signIn, card) != nil }
        try await rest()
        XCTAssertEqual(world.opened, [], "Safari waits for the tap")
        try await press(signIn, times: 2)
        XCTAssertEqual(world.opened.map(\.absoluteString), ["https://login.shop.example/robots.txt"])
    }

    /// Another question of the Mac is there, and the card still shows the one before: the tap was for that one.
    func testATapOnAQuestionThatWentOpensNothing() async throws {
        try await home()
        try await card1()
        try await press(open)
        try await question()
        try await until("card 2") { button(signIn, card) != nil && sheet?.isBeingPresented == false }
        let old = try XCTUnwrap(button(signIn, card)), next = "q-00000000-0000-4000-8000-000000000002"
        try world.open("wait").state("question", n: 4, ["question": S.question(["q": next, "rpId": "other.test"], host: "other.test")])
        for _ in 0..<80 where world.model.question?.q != next { await Task.yield() }
        XCTAssertEqual(world.model.question?.q, next)
        world.now += SignInCardSheet.settles
        _ = old.accessibilityActivate()
        XCTAssertEqual(world.opened, [])
        try await until("the new one") { says("other.test") }
    }

    /// #3683: a finger that went for Stop comes down when the question is there. VoiceOver's press goes the same way, and counts after the time.
    func testNoTapCountsRightAfterTheButtonsChanged() async throws {
        try await home(nil, [request()])
        func standing(_ label: String) async throws {
            try await until("\(label) stands") { button(label, card) != nil && sheet?.isBeingPresented == false }
        }
        let row = try XCTUnwrap(world.row(world.studio)?.requests.first)
        world.model.choose(row, of: world.studio)
        try await standing(open)
        world.now += .milliseconds(499)
        try await tap(open, card)
        XCTAssertEqual(world.count("open"), 0, "the sheet has just come")
        world.now += .milliseconds(1)
        try await tap(open, card)
        XCTAssertEqual(world.count("open"), 1)
        world.now += .seconds(5)
        try await question()
        try await standing(signIn)
        XCTAssertEqual(button(signIn, card)?.accessibilityTraits.contains(.notEnabled), false, "it looks as always")
        world.now += .milliseconds(499)
        try await tap(signIn, card)
        XCTAssertEqual(world.opened, [], "meant for Stop")
        world.now += .milliseconds(1)
        try await tap(signIn, card)
        XCTAssertEqual(world.opened.count, 1)
    }

    /// #3683: Stop and Refuse wait for nothing.
    func testStopCountsAtOnce() async throws {
        try await home()
        try await card1()
        try await press(open)
        try await until("waiting") { says("The agent is on its way") }
        try await tap("Stop", card)
        XCTAssertEqual(world.count("refuse"), 1)
    }

    /// #3683: signed in while nobody looked: a row in Home, and its card.
    func testSignedInWhileClosedHasARowInHome() async throws {
        try await home()
        try await card1()
        try await press(open)
        try await press("Close")
        try await noCard()
        try world.open("open").state("signed_in", n: 2)
        try await lists([request(Self.two, target: "billing")], logins: [login()])
        let row = "Signed In: work-vault on Studio"
        try await until("the row") { button(row, window) != nil }
        try await until("beside the next") { button("A Sign-in Waits: billing on Studio", window) != nil }
        XCTAssertNil(card, "it waits for a tap")
        try await tap(row, window)
        try await until("its card") { says("Signed in") && button("End Sign-in", card) != nil }
        try await press("Done")
        try await noCard()
        try await until("seen") { button(row, window) == nil }
    }

    /// #3683: the clock of the row runs while Home is there, and its Mac is asked.
    func testTheRowInHomeGoesByItself() async throws {
        try await home()
        try await card1()
        try await press(open)
        try await press("Close")
        try await noCard()
        try world.open("open").state("signed_in", n: 2)
        try await lists([], logins: [login()])
        let row = "Signed In: work-vault on Studio"
        try await until("the row") { button(row, window) != nil }
        world.store.machines[0].keys?.key?.state = .seen
        try await until("no row of a Mac that is not trusted now") { !has("Signed In", window) }
        world.store.update(world.studio) { $0.confirmed(SignInWorld.keys[0]) }
        try await until("the row again") { button(row, window) != nil }
        let asked = world.count("list")
        try await rest()
        await world.wake()
        try await until("asked again") { world.count("list") == asked + 1 }
        try world.open("list", world.studio).list()
        try await until("no row") { button(row, window) == nil }
    }

    /// #3683: who saw it in Settings needs no row in Home.
    func testTheRowInSettingsIsSeenToo() async throws {
        try await home()
        try await card1()
        try await press(open)
        try await press("Close")
        try await noCard()
        try world.open("open").state("signed_in", n: 2)
        try await lists([], logins: [login()])
        try await until("the login is known") { world.model.unseen.first?.login == "lo-7" }
        window.isHidden = true
        show(NavigationStack { SignInsPage(model: world.model) })
        window.frame.size.height = 3000
        try await until("seen") { world.model.unseen.isEmpty }
        XCTAssertTrue(has("End the sign-in to work-vault", window))
    }

    /// VoiceOver starts anew on each card, and not because another list came.
    func testVoiceOverIsToldOfEachCard() async throws {
        var told = 0
        SignInCardSheet.tellVoiceOver = { told += 1 }
        try await home()
        try await card1()
        try await rest(0.3)
        let first = told
        world.model.refresh(world.attic)
        await world.turns()
        try await rest(0.3)
        XCTAssertEqual(told, first)
        try await press(open)
        try await until("waiting") { says("The agent is on its way") }
        XCTAssertEqual(told, first + 1)
        try await question()
        try await until("card 2") { button(signIn, card) != nil }
        XCTAssertEqual(told, first + 2)
    }

    func testAnErrorOfTheTargetIsNotAMissingOne() async throws {
        world.target = { _ in throw SignInTargetStore.Failure.unreadable }
        try await home(nil, [request()])
        try await tap("A Sign-in Waits: work-vault on Studio", window)
        try await until("the error") { says("Your targets could not be read. Nothing in them was changed.") }
        XCTAssertFalse(says("has no target"))
        XCTAssertNil(button("Make Target", card))
        world.target = { _ in throw SignInTarget.Refusal.never }
        try await press("Try Again")
        try await until("the rules") { says("Prosper never lets an agent into this site") }
        try await until("Edit") { button("Edit", card) != nil }
        XCTAssertNil(button("Make Target", card))
    }

    /// Only the name comes from the agent; after Save it is card 1, and nothing was opened.
    func testMakeTarget() async throws {
        let targets = world.targets
        world.target = { try targets.target($0) }
        try await home(nil, [request(target: "openai-admin")])
        try await tap("A Sign-in Waits: openai-admin on Studio", window)
        try await until("no target") { says("Your iPhone has no target \"openai-admin\"") }
        XCTAssertEqual(sheet?.isModalInPresentation, false)
        try await press("Make Target")
        try await until("the form") { button("Add OpenAI Admin, admin.openai.com", card) != nil }
        XCTAssertEqual(sheet?.isModalInPresentation, true, "a swipe would lose what was typed")
        try await rest()
        try await press("Add OpenAI Admin, admin.openai.com")
        try await until("card 1") { says("Sign in to openai-admin?") && says("admin.openai.com") }
        XCTAssertEqual(try targets.load().map(\.name), ["openai-admin"])
        XCTAssertEqual(world.count("open"), 0)
    }

    /// The form is of the request it was opened for.
    func testAnotherPushClosesTheForm() async throws {
        world.target = { _ in nil }
        try await home(nil, [request(), request(Self.two, target: "billing")])
        try await tap("A Sign-in Waits: work-vault on Studio", window)
        try await press("Make Target")
        try await until("the form") { says("Start address") }
        XCTAssertNil(button("Add OpenAI Admin, admin.openai.com", card), "the agent asked for another name")
        try await rest()
        await push(Self.two)
        try world.open("list", world.studio).list([request(), request(Self.two, target: "billing")])
        try await until("the other") { says("Your iPhone has no target \"billing\"") }
        try await until("no form") { !says("Start address") }
    }

    func testANewSignInForgetsTheEndThatFailed() async throws {
        try await home(nil, [request(), request(Self.two, target: "billing")])
        try await tap("A Sign-in Waits: work-vault on Studio", window)
        try await press(open)
        try world.open("open").state("signed_in", n: 2)
        try await until("signed in") { says("Signed in") }
        try await lists([request(Self.two, target: "billing")], logins: [login()])
        try await press("End Sign-in")
        try world.open("end").say(["ended": 0, "left": 1])
        try await until("it did not go") { world.model.endProblem != nil }
        world.model.choose(try XCTUnwrap(world.row(world.studio)?.requests.first), of: world.studio)
        try await press("Open billing, shop.example, for an agent on Studio")
        XCTAssertNil(world.model.endProblem)
    }

    /// The Mac does not take the target: Edit, and then card 1 once more.
    func testEditAfterTheMacRefusedTheTarget() async throws {
        let targets = world.targets
        try targets.save(SignInTarget(S.raw(), for: "work-vault"))
        world.target = { try targets.target($0) }
        try await home(nil, [request()])
        try await tap("A Sign-in Waits: work-vault on Studio", window)
        try await press(open)
        try world.open("open").refuse("bad_request", why: SignInTarget.Refusal.host.rawValue)
        try await until("refused") { says("Studio did not take this target. Check its hosts.") }
        try await press("Edit")
        try await until("the form") { says("Edit Target") }
        try await rest()
        try await press("Save")
        try await until("card 1") { says("Sign in to work-vault?") }
    }

    func testAnotherSignInComesFirst() async throws {
        try await home(nil, [request(), request(Self.two, target: "billing")])
        try await tap("A Sign-in Waits: work-vault on Studio", window)
        try await press(open)
        try await until("waiting") { says("The agent is on its way") }
        await push(Self.two)
        try world.open("list", world.studio).list([request(), request(Self.two, target: "billing")])
        try await press("Open billing, shop.example, for an agent on Studio")
        try await until("busy") { says("Another sign-in comes first. This one is next.") }
        XCTAssertEqual(world.count("open"), 1)
        try await press("Done")
        XCTAssertFalse(world.model.isAway, "only the one over it was closed")
        try await until("the first again") { says("The agent is on its way") }
        XCTAssertNotNil(card)
    }

    private func face(_ step: SignInShown.Step, _ text: SignInShown.Text) -> [String] {
        let made = world.model.face
        XCTAssertEqual(world.model.shown?.step, step)
        XCTAssertEqual(world.model.shown?.text, text)
        return (made?.card.lines.map(\.string) ?? []) + (made?.card.choices.map(\.word) ?? [])
    }

    /// The four texts of the phone's own side, each with a way on and a way out, and each button with its call.
    func testTheFourExtraTexts() async throws {
        try await home(nil, [request()])
        try await tap("A Sign-in Waits: work-vault on Studio", window)
        try await press(open)
        try world.open("open").fail()
        await world.turns()
        XCTAssertEqual(face(.waiting, .noReply), ["Studio did not answer. Trying again.", "Stop"])
        await world.wake()
        try await question()
        world.box.refusesAdd = true
        try await press(signIn)
        XCTAssertEqual(face(.question, .notStored), ["iPhone could not store the question. Nothing was opened.", "Try Again", "Refuse"])
        XCTAssertEqual(world.opened, [])
        world.box.refusesAdd = false
        try await until("Try Again stands") { button("Try Again", card) != nil }
        world.now += .milliseconds(499)
        try await tap("Try Again", card)
        XCTAssertEqual(world.opened, [], "#3683: it has just come")
        try await press("Try Again")
        XCTAssertEqual(world.opened.count, 1, "the question is still open")
        XCTAssertEqual(world.model.face?.card, .inSafari)
        await world.front()
        let path = SignInSettings.canOpen ? [] : [SignInsScreen.settingsPath], more = SignInSettings.canOpen ? ["Open Settings"] : []
        XCTAssertEqual(face(.question, .noExtension), ["The extension did not run. Allow it for accounts.google.com, and make Safari the default browser. In a Private tab it needs its own permission."]
                       + path + more + ["Try Again", "Refuse"])
        XCTAssertTrue(SignInCard.extensionDidNotRun(SignInNames(mac: "Studio"), canOpenSettings: false).lines.map(\.string).contains(SignInsScreen.settingsPath), "before iOS 26.2")
        try await press("Try Again")
        XCTAssertEqual(world.opened.count, 2)
        _ = HandoverHandler(store: shared).reply(to: ["kind": "ask", "page": "https://login.shop.example/robots.txt"])
        await world.front()
        XCTAssertEqual(face(.question, .noAnswer), ["No answer from your passkey.", "Try Again", "I Have No Passkey Here", "Refuse"])
        try await press("I Have No Passkey Here")
        XCTAssertEqual(face(.over, .of(.noPasskey)), ["No passkey was used. Nothing was signed.", "Done"])
        XCTAssertEqual(world.calls.last { $0.word == "refuse" }?.fields["why"] as? String, "no_passkey")
        try await press("Done")
        try await noCard()
    }

    private var shared: HandoverStore { HandoverStore(box: world.box, now: { [world] in world!.now }, date: { [world] in world!.date }) }

    func testStopAndRefuse() async throws {
        try await home(nil, [request()])
        try await tap("A Sign-in Waits: work-vault on Studio", window)
        try await press("Refuse, and no sign-in questions from Studio today")
        XCTAssertEqual(try world.open("refuse").fields["quiet"] as? String, "day")
        try world.open("refuse").fail()
        try await until("not sent") { button("Try Again", card) != nil }
        try await press("Try Again")
        try await until("card 1 again") { says("Sign in to work-vault?") }
        try await press(open)
        try await press("Stop")
        XCTAssertEqual(try world.open("refuse").fields["quiet"] as? String, "15m")
        try await until("over") { says("This sign-in was refused.") }
    }

    // MARK: a Mac that is not known

    func testAPushOfAMacThatIsNotPaired() async throws {
        world.store.machines[0].keys?.key?.state = .seen
        await world.start()
        show(HomeView(store: world.store, signIn: world.model))
        await push()
        try await until("what to do") { says("This sign-in is from a Mac whose key you have not confirmed on this iPhone. Scan the code on that Mac first. Settings, General, Remote Terminal, Pair iPhone.") }
        XCTAssertEqual(world.words(world.studio), [])
        CodeScanner.access = { .denied }
        try await press("Scan Code")
        try await until("the scanner") { says(PairText.denied) }
        world.store.update(world.studio) { $0.confirmed(SignInWorld.keys[0]) }   // what the scanner does
        try await until("it is asked now") { world.words(world.studio) == ["list"] }
        XCTAssertEqual(world.model.card, .init(mac: world.studio, what: .asking))
        XCTAssertEqual(world.count("open"), 0)
    }

    /// The code is scanned from the card, and the card goes on where it was.
    func testAMacWithANewKeyIsAskedAfterTheScan() async throws {
        let codes = FakeCodes()
        (CodeScanner.access, CodeScanner.make) = ({ .ready }, { codes })
        try await home()
        await push()
        try world.open("list", world.studio).refuse("off", why: "other_key")
        try await until("its text") { says("Studio has a new key. Scan its code again.") }
        try await press("Scan Code")
        try await until("the camera") { codes.onCode != nil }
        let asked = world.words(world.studio).count
        codes.onCode?("PROSPER-MAC:1:\(SignInWorld.keys[0]):100.64.0.7:Studio")
        try await until("paired") { says(PairText.done("Studio")) }
        XCTAssertEqual(world.words(world.studio).count, asked)
        try await rest()
        try await tap("Close", card)
        try await until("asked again") { world.words(world.studio).count == asked + 1 }
        try world.open("list", world.studio).list([request()])
        try await until("card 1") { says("Sign in to work-vault?") }
    }

    // MARK: Settings

    /// Every Mac of today: no row in Home, and Settings says why.
    func testAMacThatIsTooOldOrOff() async throws {
        await world.start()
        show(HomeView(store: world.store, signIn: world.model))
        try world.open("list", world.studio).fail(SignInUnready.macTooOld)
        try world.open("list", world.attic).refuse("off")
        await world.turns()
        try await rest()
        XCTAssertFalse(has("Sign-in", window), "\(labels(window))")
        XCTAssertNil(card)
        let old = "Prosper on Studio is too old for sign-ins. Everything else works. Update Prosper on the Mac."
        let off = "Attic does not take sign-ins from this iPhone. On the Mac: Settings, General, Agent control, Sign in from iPhone."
        XCTAssertEqual(world.model.settingsNote, "Sign in to a site on your Mac with the passkey of this iPhone.\n\(old)\n\(off)")
        window.isHidden = true
        show(NavigationStack { SignInsPage(model: world.model) })
        try await until("both") { has(old, window) && has(off, window) }
        XCTAssertFalse(has("End all", window))
        XCTAssertFalse(has("could not read", window))
        XCTAssertFalse(has("Turn off sign-ins", window))
        XCTAssertFalse(world.model.setup.isOnAtMac)
    }

    /// Step 1 was done on this very page.
    func testAMacThatIsPairedHereIsAsked() async throws {
        world.store.machines[0].keys?.key?.state = .seen
        await world.start()
        show(NavigationStack { SignInsPage(model: world.model) })
        try await until("First use") { has("First use", window) }
        XCTAssertEqual(world.words(world.studio), [])
        world.store.update(world.studio) { $0.confirmed(SignInWorld.keys[0]) }
        try await until("asked") { world.words(world.studio) == ["list"] }
    }

    /// The rows and their buttons; the list is asked again when the screen comes up.
    func testTheListOfSignIns() async throws {
        try await home(nil, [request()], logins: [login("lo-1"), login("lo-2")])
        window.isHidden = true
        show(NavigationStack { SignInsPage(model: world.model) }.background { SignInPlace(model: world.model) }, width: 402)
        window.frame.size.height = 3000   // every row is there, also the note under the last one
        try await until("asked again") { world.words(world.studio) == ["list", "list"] }
        try world.open("list", world.studio).list([request()], logins: [login("lo-1")])
        let end = "End the sign-in to work-vault of api on Studio"
        try await until("one row") { Set(nodes(window).filter { $0.accessibilityLabel == end }.map(\.accessibilityFrame.minY)).count == 1 }
        try await tap(end, window)
        XCTAssertEqual(try world.open("end").fields["login"] as? String, "lo-1")
        try world.open("end").fail()
        try await until("it failed, and the row stays") { has("Studio", window) && world.row(world.studio)?.problem != nil && button("End the sign-in to work-vault of api on Studio", window) != nil }
        let why = try XCTUnwrap(world.model.note(try XCTUnwrap(world.row(world.studio)))).text
        try await until("why") { has(why, window) }
        try await tap("End all sign-ins on Studio", window)
        XCTAssertEqual(try world.open("end").fields["all"] as? Bool, true)
        try world.open("end").say(["ended": 1, "left": 0])
        try await until("empty") { has("Nothing is signed in.", window) }
        try await tap("A Sign-in Waits: work-vault on Studio", window)
        try await until("card 1") { says("Sign in to work-vault?") }
    }

    func testTheSettingsRowLeadsThere() async throws {
        show(NavigationStack {
            SettingsView(account: AccountStore(stored: .some(nil), channelDefaults: world.defaults), machines: world.store, signIn: world.model)
        })
        window.frame.size.height = 6000
        try await tap("Sign-ins", window)
        try await until("First use") { has("First use", window) && has("Targets", window) }
    }

    /// The mark of step 3: only the page of the extension sets it, and it stays.
    func testCheckIsDoneWhenItWorked() async throws {
        await world.start()
        show(NavigationStack { SignInsPage(model: world.model) })
        try await tap("Check", window)
        XCTAssertEqual(world.opened.map(\.absoluteString), ["https://accounts.google.com/robots.txt"])
        await world.behind()
        await world.front()
        XCTAssertFalse(world.model.isChecked, "the page did not say so")
        XCTAssertNotNil(button("Check", window))
        world.model.check()
        await world.behind()
        XCTAssertEqual(HandoverHandler(store: shared).reply(to: ["kind": "ask", "page": "https://webauthn.io/robots.txt"]).count, 0)
        XCTAssertEqual(HandoverHandler(store: shared).reply(to: ["kind": "ask", "page": "https://accounts.google.com/robots.txt"])["check"] as? Bool, true)
        await world.front()
        XCTAssertTrue(world.model.isChecked)
        try await until("the tick") { button("Check", window) == nil }
        world.make()
        XCTAssertTrue(world.model.isChecked, "after a restart")
    }

    func testCheckWaitsForASignIn() async throws {
        try await home(nil, [request()])
        try await tap("A Sign-in Waits: work-vault on Studio", window)
        try await press(open)
        try await press("Close")
        try await noCard()
        XCTAssertEqual(world.model.waiting, [], "it does not wait any more")
        world.model.check()
        try await until("its card") { says("The agent is on its way") }
        XCTAssertEqual(world.opened, [])
    }

    // MARK: from the push to the end

    func testFromThePushToSignedInAndEnd() async throws {
        try await home(.settings)
        try await card1()
        try await press(open)
        try await until("waiting") { says("Stay here. Your passkey is needed soon.") }
        try await question()
        try await press(signIn)
        await world.behind()
        let signer = P256.Signing.PrivateKey(), handler = HandoverHandler(store: shared), page = "https://login.shop.example/robots.txt"
        XCTAssertEqual(handler.reply(to: ["kind": "ask", "page": page])["mac"] as? String, "Studio")
        let client = Data(#"{"type":"webauthn.get","challenge":"\#(S.text(S.bytes(32)))","origin":"https://login.shop.example","crossOrigin":false}"#.utf8)
        let data = Data(SHA256.hash(data: Data("shop.example".utf8))) + [0x1D, 0, 0, 0, 0]
        let signature = try signer.signature(for: data + Data(SHA256.hash(data: client))).derRepresentation
        XCTAssertEqual(handler.reply(to: ["kind": "answer", "page": page, "q": S.q, "keyId": S.text(S.bytes(20)), "clientDataJSON": S.text(client),
                                          "authenticatorData": S.text(data), "signature": S.text(signature), "userHandle": ""])["taken"] as? Bool, true)
        await world.front()
        try await until("on its way") { says("Studio has the answer of your passkey.") }
        try world.open("answer").state("signed_in", n: 5)
        try await until("signed in") { says("Signed in") && says("work-vault on Studio.") }
        XCTAssertNil(button("End Sign-in", card), "which login it is nobody knows yet")
        try await lists([], logins: [login()])
        try await press("End Sign-in")
        try world.open("end").fail()
        try await press("Try Again")
        XCTAssertEqual(try world.open("end").fields["login"] as? String, "lo-7", "not card 1 once more")
        try world.open("end").say(["ended": 0, "left": 1])
        try await until("it did not go") { says("Studio could not close it. It has no way to the network. Try again.") }
        try await press("Try Again")
        XCTAssertEqual(try world.open("end").fields["login"] as? String, "lo-7")
        try world.open("end").say(["ended": 1, "left": 0])
        try await noCard()
        XCTAssertNil(world.model.shown)
    }

    // MARK: pictures

    /// In the folder TEST_RUNNER_SIGNIN_SHOTS names, for a person to look at.
    func testShots() async throws {
        guard let dir = ProcessInfo.processInfo.environment["SIGNIN_SHOTS"] else { throw XCTSkip("no folder") }
        var row = request(asked: Int(Date().timeIntervalSince1970) - 120)
        row["session"] = "api"
        await world.start()
        try world.open("list", world.studio).list([row], logins: [login()])
        try world.open("list", world.attic).fail(SignInUnready.macTooOld)
        await world.turns()
        let asked = try XCTUnwrap(world.row(world.studio)?.requests.first), model = world.model!
        world.defaults.set(try JSONEncoder().encode([SignInModel.Unseen(mac: world.studio, target: "billing", session: "api", asked: 1, login: "lo-7", until: .distantFuture)]), forKey: SignInModel.unseenKey)
        let done = SignInModel(store: world.store, parts: .init(macs: world, marks: world.defaults))
        done.start(LiveStatus(defaults: world.defaults, client: { nil }))
        var screens: [(String, () -> Void, () -> AnyView)] = [
            ("home", {}, { AnyView(HomeView(store: self.world.store, signIn: SignInModel(store: self.world.store, parts: .init(macs: self.world)))) }),
            ("home-row", {}, { AnyView(NavigationStack { List { SignInHomeRow(model: model); Label("Remote Terminal", systemImage: "terminal"); Label("Settings", systemImage: "gearshape") }.navigationTitle("Prosper") }) }),
            ("home-signed-in", {}, { AnyView(NavigationStack { List { SignInHomeRow(model: done); Label("Remote Terminal", systemImage: "terminal"); Label("Settings", systemImage: "gearshape") }.navigationTitle("Prosper") }) }),
            ("sign-ins", {}, { AnyView(NavigationStack { SignInsPage(model: model) }) }),
            ("settings-row", {}, { AnyView(NavigationStack { List { Section { NavigationLink("Sign-ins") { EmptyView() } } footer: { Text(verbatim: model.settingsNote) } }.navigationTitle("Settings") }) }),
            ("card-1", { model.choose(asked, of: self.world.studio) }, { AnyView(SignInCardSheet(model: model)) }),
        ]
        screens.append(("card-old-settings", {}, { AnyView(SignInCardView(card: .extensionDidNotRun(SignInNames(mac: "Studio"), canOpenSettings: false)) { _ in }) }))
        for (name, card) in [("card-unknown-mac", SignInCard.unknownMac), ("card-asking", .asking(SignInNames(mac: "Studio"))), ("card-in-safari", .inSafari),
                             ("card-target-refused", .targetRefused(.host)), ("card-targets-damaged", .targetsNotRead(.damaged))] {
            screens.append((name, {}, { AnyView(NavigationStack { SignInCardView(card: card) { _ in } }) }))
        }
        for (name, before, view) in screens {
            before()
            for (kind, size, text, dark) in [("light", CGSize(width: 402, height: 874), UIContentSizeCategory.large, false), ("dark", CGSize(width: 402, height: 874), .large, true),
                                             ("largest", CGSize(width: 402, height: 2600), .accessibilityExtraExtraExtraLarge, false), ("narrow", CGSize(width: 320, height: 568), .large, false), ("largest-phone", CGSize(width: 402, height: 874), .accessibilityExtraExtraExtraLarge, false),
                                             ("narrow-largest", CGSize(width: 320, height: 2600), .accessibilityExtraExtraExtraLarge, true), ("landscape", CGSize(width: 874, height: 402), .large, false)] {
                let stage = UIWindow(windowScene: scene)
                stage.frame = CGRect(origin: .zero, size: size)
                stage.traitOverrides.preferredContentSizeCategory = text
                stage.overrideUserInterfaceStyle = dark ? .dark : .light
                stage.rootViewController = UIHostingController(rootView: view())
                stage.isHidden = false
                try await rest(0.5)
                let image = UIGraphicsImageRenderer(bounds: stage.bounds).image { _ in stage.drawHierarchy(in: stage.bounds, afterScreenUpdates: true) }
                try image.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(kind).png"))
                stage.isHidden = true
            }
        }
        world.model.closed()
        try await noCard()
        // The sheet over Edit, as it is on the phone: both windows in one picture.
        show(HomeView(store: world.store, route: .connect, signIn: world.model))
        try await tap("Edit", window)
        try await rest()
        world.model.choose(asked, of: world.studio)
        try await until("the sheet") { says("Sign in to work-vault?") && sheet?.isBeingPresented == false }
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            for one in [window, card] { one?.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        }
        try image.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("over-edit.png"))
    }
}
