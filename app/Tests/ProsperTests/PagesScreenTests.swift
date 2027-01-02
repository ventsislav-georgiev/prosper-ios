import Network
import SwiftTerm
import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import Prosper

/// #3660: the globe, the list and the page screen, over a made-up Mac (PageFakes). MARK is the page's key.
@MainActor final class PagesScreenTests: XCTestCase {
    private let clock = PageClock(), center = NotificationCenter()
    private var site: PageSite!, mac: PageMac!, port: UInt16 = 0
    private var model: PagesModel!
    private var window: UIWindow!
    private var said: [String] = [], opened: [URL] = [], covers: [Bool] = [], made: [OpenPage] = []
    private var isActive = true, hasKeys = false

    override func setUp() async throws {
        site = try PageSite()
        mac = try PageMac(site)
        try await until("the fakes") { self.site.number != 0 && self.mac.number != 0 }
        port = PageSocket.free()
        mac.page.v = port
        mac.address.v = "http://127.0.0.1:\(port)/secret?key=MARK"
        html("<title>Review</title><p>here<br><input id=i value=''>", at: "/secret")
        mac.blocks.v = rows(row("b1"))
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
        model = make()
    }

    override func tearDown() async throws {
        model.end()
        made.forEach { $0.close() }
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        window.isHidden = true
        window.rootViewController = nil
        let end = Date().addingTimeInterval(8)
        while !PageSocket(port, reuse: true).isBound, Date() < end {
            clock.advance(5)
            await MacPage.kept?.close()
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        site.listener.cancel()
        mac.listener.cancel()
    }

    private var scene: UIWindowScene { UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first! }

    private func until(_ what: String, _ seconds: Double = 8, line: UInt = #line, _ ok: () async -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while await !ok() {
            if Date() > end { XCTFail("timed out waiting for: \(what)", line: line); throw CancellationError() }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
    private func rest(_ seconds: Double = 0.3) async throws { try await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    private func html(_ text: String, at path: String) { site.answers.v[path] = { _, c in PageSite.say(text, "text/html", on: c) } }
    private func row(_ id: String, _ title: String = "Review", at address: String? = nil, way: String = "page", state: String = "page", mine: Bool = false) -> [String: Any] {
        ["block": id, "title": title, "address": address ?? "http://127.0.0.1:\(port)", "way": way, "state": state, "strict": false, "mine": mine, "taken": false]
    }
    private func rows(_ all: [String: Any]...) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: all), as: UTF8.self) }
    private var transport: ProsperTransport { ProsperTransport(host: "127.0.0.1", port: mac.number) }

    private func make() -> PagesModel {
        let t = transport
        let m = PagesModel(mac: "Studio", list: { try await t.pages(of: "s") }) { [unowned self] in page($0) }
        m.say = { [unowned self] in said.append($0) }
        m.onCover = { [unowned self] in covers.append($0) }
        return m
    }
    private func page(_ block: PageBlock) -> OpenPage {
        let background = PageBackground(hold: { _ in 30 }, release: {})
        let p = OpenPage(block, mac: "Studio", page: MacPage(block, session: "s", transport: transport, time: clock.time, background: background), center: center,
                         isActive: { [unowned self] in isActive }, hasKeys: { [unowned self] in hasKeys }, openURL: { [unowned self] in opened.append($0) })
        made.append(p)
        return p
    }

    /// The globe is pressed, the page comes and is put in the window.
    @discardableResult private func shown() async throws -> OpenPage {
        model.pressed()
        try await until("the page") { model.open != nil }
        return try await loaded(model.open!)
    }
    @discardableResult private func loaded(_ one: OpenPage) async throws -> OpenPage {
        try await until("the web view") { one.page.webView != nil || one.page.state == .failed }
        let view = try XCTUnwrap(one.page.webView, one.trouble ?? "")
        if view.window == nil {
            view.frame = window.bounds
            window.rootViewController!.view.addSubview(view)
        }
        try await until("it loaded") { view.url != nil && !view.isLoading && one.title == "Review" }
        return one
    }
    private func inactive() { isActive = false; center.post(name: UIApplication.willResignActiveNotification, object: nil) }
    private func back() { center.post(name: UIApplication.didEnterBackgroundNotification, object: nil) }
    private func front() { isActive = true; center.post(name: UIApplication.didBecomeActiveNotification, object: nil) }
    /// Gone for longer than the page stays.
    private func away(_ one: OpenPage) async throws {
        inactive()
        back()
        try await rest(0.1)
        clock.advance(MacPage.stay + 0.5)
        try await until("the end") { one.page.webView == nil && PageSocket(port).isBound }
    }
    /// The part of the web view that has the keys once a person tapped it.
    private func focus(_ one: OpenPage) throws {
        func all(_ v: UIView) -> [UIView] { [v] + v.subviews.flatMap(all) }
        window.makeKey()
        let content = try XCTUnwrap(all(one.page.webView!).first { $0 is UIKeyInput })
        XCTAssertTrue(content.becomeFirstResponder())
    }
    private func keyboard() { center.post(name: UIResponder.keyboardWillShowNotification, object: nil) }

    // MARK: The globe and the list

    func testThePagesAreAskedOnceAndOnlyWithTheWord() async throws {
        mac.ops.v = #"["web_look"]"#
        await model.appeared()
        XCTAssertEqual(model.blocks, [])
        XCTAssertEqual(mac.asked.v, [])
        XCTAssertEqual(said, [], "no globe is no error")
        mac.ops.v = #"["web_blocks","web_carry"]"#
        mac.blocks.v = rows(row("b1"), row("b2"))
        await model.appeared()
        XCTAssertEqual(model.blocks.map(\.id), ["b1", "b2"])
        try await rest()
        XCTAssertEqual(mac.asked.v, ["list"])
        mac.refuses.v = ["list": "off"]
        await model.appeared()
        XCTAssertEqual(model.blocks.count, 2)
        XCTAssertEqual(said, [])
    }

    func testOnePageOpensAtOnceSeveralAreAList() async throws {
        let one = try await shown()
        XCTAssertFalse(model.isListShown)
        XCTAssertEqual(covers, [true])
        one.done()
        XCTAssertNil(model.open)
        model.pageGone()
        XCTAssertEqual(covers, [true, false])

        mac.blocks.v = rows(row("b1"), row("b2", "Other"))
        model.pressed()
        try await until("the list") { model.isListShown }
        XCTAssertNil(model.open)
        model.pick(model.blocks[1])
        XCTAssertFalse(model.isListShown)
        XCTAssertNil(model.open, "two at once over the terminal")
        model.listGone()
        XCTAssertEqual(model.open?.block.id, "b2")
        XCTAssertEqual(covers, [true, false, true], "the keyboard came between the list and the page")
        model.open?.close()
        model.pageGone()

        mac.blocks.v = rows(row("b1", way: "picture"))
        model.pressed()
        try await until("the list with the reason") { model.isListShown }
        model.isListShown = false
        model.listGone()
        XCTAssertNil(model.open)
        XCTAssertEqual(covers, [true, false, true, false, true, false])
        XCTAssertEqual(said, [])
    }

    func testAPressWithoutAPageSaysWhy() async throws {
        mac.blocks.v = "[]"
        model.pressed()
        XCTAssertTrue(model.isAsking)
        try await until("the line") { said.count == 1 }
        XCTAssertFalse(model.isAsking)
        mac.refuses.v = ["list": "off"]
        model.pressed()
        try await until("the line") { said.count == 2 }
        XCTAssertEqual(said, ["This page was closed on Studio.", "The browser pane is off on Studio. Turn it on in Settings > General > Agent control."])
        XCTAssertEqual(covers, [])
    }

    /// The Mac may take its time; by then the person is somewhere else, or the terminal is gone.
    func testALateAnswerOpensNothing() async throws {
        model.isFree = { false }
        model.pressed()
        try await until("the answer") { !model.isAsking }
        XCTAssertNil(model.open)
        model.isFree = { true }
        model.pressed()
        model.end()
        try await rest(0.5)
        XCTAssertNil(model.open)
        XCTAssertEqual(made.count, 0)
        XCTAssertEqual(said, [])
    }

    func testARowSaysWhatItIsAndWhyItCannotBeOpened() throws {
        func block(_ way: String, _ state: String, title: String = "Review", mine: Bool = false) -> PageBlock { PageBlock(row("b", title, at: "http://127.0.0.1:49321", way: way, state: state, mine: mine))! }
        XCTAssertEqual(PageText.spoken(block("page", "page"), mac: "Studio"), "Review, page from Studio, opened by Claude")
        XCTAssertEqual(PageText.spoken(block("none", "crashed", title: "", mine: true), mac: "Studio"), "127.0.0.1:49321, page from Studio, opened by you, The page did not load on Studio. Reload it there.")
        let why = [("page", "page"), ("picture", "page"), ("none", "page"), ("none", "loading"), ("none", "failed"), ("none", "unloaded")].map { PageText.why(block($0.0, $0.1), mac: "Studio") }
        XCTAssertEqual(why, [nil, "This page can only be seen on Studio for now.", "This page can only be seen on Studio for now.", "The page is still loading on Studio.",
                             "The page did not load on Studio. Reload it there.", "The page did not load on Studio. Reload it there."])
        XCTAssertEqual(PageSpot(URL(string: "https://shop.example/a?b"))?.text, "shop.example")
    }

    /// D7's table, word for word.
    func testTheTexts() {
        let table: [(PageTrouble, String)] = [
            (.mac(.off), "The browser pane is off on Studio. Turn it on in Settings > General > Agent control."),
            (.mac(.notYou), "Studio could not check this iPhone. Look at Tailscale on both, then try again."),
            (.mac(.noBlock), "This page was closed on Studio."),
            (.mac(.noPage), "The page did not load on Studio. Reload it there."),
            (.mac(.moved), "The page on Studio went to another address."),
            (.mac(.noAnswer), "Nothing answers at port 49321 on Studio. Is the server still running?"),
            (.mac(.full), "Too many connections to this page. Close it on your other device, or try again."),
            (.portTaken, "Port 49321 is in use on this iPhone, so the page cannot open. Close the other app, then try again."),
            (.link(TransportError.hostUnreachable("x")), "No connection to Studio. The page stays; what you send now does not arrive."),
            (.macTooOld, "This needs a newer Prosper on Studio."),
            (.mac(.notHere), "This page can only be seen on Studio for now."),
        ]
        for (trouble, text) in table { XCTAssertEqual(PageText.line(trouble, mac: "Studio", port: 49321, isShown: true), text) }
        XCTAssertEqual(PageText.line(.link(TransportError.hostUnreachable("x")), mac: "Studio", port: 1), TransportError.unreachable("Studio"), "no page stays there")
        XCTAssertEqual(PageText.line(.link(TransportError.noSecureAnswer), mac: "Studio", port: 1, isShown: true), TransportError.message(TransportError.noSecureAnswer, host: "Studio"))
        for one in PageRefusal.allCases { XCTAssertFalse(PageText.line(.mac(one), mac: "Studio", port: 1).isEmpty) }
    }

    // MARK: A tapped link

    func testALinkToTheMacItselfOpensItsPage() async throws {
        mac.blocks.v = rows(row("b0", at: "http://127.0.0.1:1"), row("b1"), row("b2", at: "http://localhost:2", way: "none", state: "crashed"), row("b3", at: "http://localhost:3"), row("b4", at: "http://localhost:3"), row("b5", at: "http://127.0.0.1:2"), row("b6", at: "http://shop.example:\(port)"))
        XCTAssertFalse(model.tapped(URL(string: "https://example.com:\(port)/a")!))
        XCTAssertFalse(model.tapped(URL(string: "http://localhost.example.com/")!))
        try await rest(0.1)
        XCTAssertEqual(mac.asked.v, [])
        XCTAssertTrue(model.tapped(URL(string: "http://127.0.0.1:\(port)/other?x=TAPPED")!))
        try await until("the page") { model.open != nil }
        XCTAssertEqual(model.open?.block.id, "b1")
        try await loaded(model.open!)
        model.open?.close()
        model.pageGone()
        for url in ["http://127.0.0.1:\(port + 1)/", "https://127.0.0.1:\(port)/"] {
            said = []
            XCTAssertTrue(model.tapped(URL(string: url)!))
            try await until("the line") { !said.isEmpty }
            XCTAssertEqual(said, ["This page is on Studio. Open it in the browser pane there first."], url)
        }
        // The same Mac by another of its names; the page's own name goes first.
        XCTAssertTrue(model.tapped(URL(string: "http://LOCALHOST:\(port)/")!))
        try await until("by another name") { model.open != nil }
        XCTAssertEqual(model.open?.block.id, "b1")
        model.open?.close()
        model.pageGone()
        XCTAssertTrue(model.tapped(URL(string: "http://localhost:2")!))
        try await until("why") { said.count == 2 }
        XCTAssertEqual(said[1], "The page did not load on Studio. Reload it there.")
        XCTAssertTrue(model.tapped(URL(string: "http://localhost:3/")!))
        try await until("the list") { model.isListShown }
        XCTAssertNil(model.open)
        mac.ops.v = "[]"
        model.isListShown = false
        model.listGone()
        XCTAssertTrue(model.tapped(URL(string: "http://localhost:3/")!))
        try await until("too old") { said.count == 3 }
        XCTAssertEqual(said[2], "This needs a newer Prosper on Studio.")
        // Nothing here named a host, and no port but the Mac's own in a `carry`.
        for o in mac.requests.v {
            XCTAssertEqual(Set(o.keys).subtracting(["v", "do", "session", "block"]), o["do"] as? String == "carry" ? ["port"] : [])
            XCTAssertFalse("\(o)".contains("TAPPED"))
        }
    }

    func testADemoHasNoPagesAndItsLinksGoOn() async throws {
        let demo = PagesModel(mac: "Demo", session: "s", transport: DemoTransport())
        await demo.appeared()
        XCTAssertEqual(demo.blocks, [])
        XCTAssertFalse(demo.tapped(URL(string: "http://localhost:3000")!))
    }

    // MARK: The page

    func testTheHeadNamesThePageAndNeverItsPath() async throws {
        let one = try await shown()
        XCTAssertEqual(one.title, "Review")
        XCTAssertEqual(one.address, "127.0.0.1:\(port)")
        _ = try await one.page.webView!.evaluateJavaScript("document.title = 'Second'")
        try await until("the title") { one.title == "Second" }
        // An address that only waits is not shown.
        site.answers.v["/slow"] = { _, _ in }
        _ = try await one.page.webView!.evaluateJavaScript("location.href = '/slow?WAITS'; 1")
        try await until("asked") { site.paths.contains("/slow?WAITS") }
        for text in [one.title, one.address, one.trouble ?? "", one.notice ?? ""] { for secret in ["MARK", "secret", "WAITS"] { XCTAssertFalse(text.contains(secret)) } }
    }

    /// #3736: the end of an address says whose page it is. Cut, it is the start that goes, and a long name of the Mac takes nothing of it.
    func testALongAddressKeepsItsEnd() throws {
        func drawn(_ address: String?, mac: String = "Studio") throws -> Data {
            let r = ImageRenderer(content: PageName(title: "Sign in", address: address, mac: mac).frame(width: 200))
            r.scale = 2
            return try XCTUnwrap(r.uiImage?.pngData())
        }
        let long = String(repeating: "a-long-name.", count: 8), mac = String(repeating: "Studio ", count: 8)
        XCTAssertNotEqual(try drawn("accounts.example.\(long)one.test"), try drawn("accounts.example.\(long)two.test"), "the end is seen")
        XCTAssertEqual(try drawn("accounts.example.\(long)one.test"), try drawn("other.example.\(long)one.test"), "the start is not")
        XCTAssertNotEqual(try drawn("one.test", mac: mac), try drawn("two.test", mac: mac))
        XCTAssertNotEqual(try drawn("127.0.0.1:5173", mac: mac), try drawn("127.0.0.1:5174", mac: mac))
        XCTAssertNotEqual(try drawn("one.pages.of.the.example.test", mac: mac), try drawn("two.pages.of.the.example.test", mac: mac), "an address that fits is whole")
        XCTAssertNotEqual(try drawn("one.test"), try drawn(nil))
        if let dir = ProcessInfo.processInfo.environment["PAGE_SHOTS"] {
            for (n, a, m) in [("name-long", "accounts.example.\(long)one.test", "Studio"), ("name-mac", "127.0.0.1:5173", mac), ("name", "127.0.0.1:5173", "Studio")] {
                try drawn(a, mac: m).write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(n).png"))
            }
        }
    }

    /// As the list's titles: nothing that turns the text around, and none that cannot be seen.
    func testTheHeadsTitleIsCleanedAsTheLists() async throws {
        let one = try await shown()
        _ = try await one.page.webView!.evaluateJavaScript("document.title = 'Sec\\u202Eond'")
        try await until("the title") { one.page.webView?.title?.hasPrefix("Sec") == true }
        XCTAssertEqual(one.title, "Second")
        _ = try await one.page.webView!.evaluateJavaScript("document.title = '\\u200B\\u2060'")
        try await until("the other") { one.page.webView?.title?.hasPrefix("Sec") == false }
        XCTAssertEqual(one.title, "Review")
    }

    /// A press that comes while the screen goes away.
    func testNothingOpensAClosedPage() async throws {
        let presses: [(String, (OpenPage) -> Void)] = [("reload", { $0.reload() }), ("remedied", { $0.remedied() }), ("again", { $0.again() }), ("answered", { $0.answered(.again, true) }),
                                                       ("link", { $0.answered(.link(URL(string: "https://a.example")!, host: "a.example"), true) })]
        for (name, press) in presses {
            let one = try await shown()
            one.close()
            model.pageGone()
            press(one)
            XCTAssertEqual(one.page.state, .closed, name)
            try await until("the port") { PageSocket(port).isBound }
        }
        XCTAssertEqual(opened, [])
        XCTAssertEqual(made.map(\.page.state), Array(repeating: .closed, count: presses.count))
    }

    /// The view that shows it hears of every change, WebKit's own too.
    func testAChangeInTheWebViewIsTold() async throws {
        let one = try await shown()
        try await rest()
        var told = 0
        let watch = one.objectWillChange.sink { told += 1 }
        _ = try await one.page.webView!.evaluateJavaScript("document.title = 'Second'")
        try await until("told") { told > 0 }
        watch.cancel()
    }

    func testDoneAsksOnlyWhenSomethingWasTyped() async throws {
        var one = try await shown()
        keyboard()   // of something else
        XCTAssertFalse(one.isTyped)
        one.done()
        XCTAssertNil(model.open)
        XCTAssertEqual(one.page.state, .closed)
        model.pageGone()

        one = try await shown()
        try focus(one)
        keyboard()
        one.done()
        XCTAssertEqual(one.question, .close)
        XCTAssertEqual(one.page.state, .shown)
        one.answered(.close, false)
        XCTAssertNil(one.question)
        XCTAssertEqual(one.page.state, .shown)
        one.again()
        XCTAssertEqual(one.question, .again)
        one.answered(.again, true)
        XCTAssertEqual(one.page.state, .opening)
        XCTAssertFalse(one.isTyped)
        try await loaded(one)
        one.done()
        XCTAssertNil(model.open, "nothing was typed in the new one")
    }

    /// With a real keyboard nothing comes up on the screen.
    func testARealKeyboardCountsOnceThePageHasTheKeys() async throws {
        let one = try await shown()
        hasKeys = true
        try focus(one)
        one.done()
        XCTAssertEqual(one.question, .close)
        one.answered(.close, true)
        XCTAssertNil(model.open)
        XCTAssertEqual(one.page.state, .closed)
    }

    func testALinkOutAsksOneAtATimeAndOnlyInFront() async throws {
        let one = try await shown(), a = URL(string: "https://a.example.com.evil.example/x")!, b = URL(string: "https://b.example/")!
        one.page.onLink(a, "a.example.com.evil.example")
        one.page.onLink(b, "b.example")
        XCTAssertEqual(one.question, .link(a, host: "a.example.com.evil.example"))
        XCTAssertEqual(opened, [])
        one.answered(.link(a, host: "a.example.com.evil.example"), false)
        XCTAssertEqual(opened, [])
        one.page.onLink(b, "b.example")
        one.answered(.link(b, host: "b.example"), true)
        XCTAssertEqual(opened, [b])
        one.page.onLink(a, "a")
        inactive()
        XCTAssertNil(one.question, "a question stayed while the app is not in front")
        one.page.onLink(a, "a")
        XCTAssertNil(one.question)
        front()
        one.page.onLink(a, "a")
        XCTAssertNotNil(one.question)
    }

    // MARK: The app comes and goes

    func testAShortLookAwayChangesNothingAndNoPictureShowsThePage() async throws {
        let one = try await shown(), view = one.page.webView
        XCTAssertNil(PageCover.window)
        inactive()
        let cover = try XCTUnwrap(PageCover.window)
        XCTAssertFalse(cover.isHidden)
        XCTAssertEqual(cover.frame, scene.windows.first?.screen.bounds)
        XCTAssertEqual(cover.rootViewController?.view.backgroundColor, .systemBackground)
        XCTAssertTrue(scene.windows.allSatisfy { $0 === cover || $0.isHidden || $0.windowLevel < cover.windowLevel || !($0.rootViewController?.view.window === $0 && $0 === window) })
        XCTAssertEqual(one.page.state, .shown, "not left yet")
        back()
        try await rest(0.1)
        clock.advance(5)
        front()
        XCTAssertTrue(cover.isHidden)
        XCTAssertNil(PageCover.window)
        XCTAssertTrue(one.page.webView === view)
        XCTAssertNil(one.notice)
        clock.advance(60)
        try await rest()
        XCTAssertTrue(one.page.webView === view, "it was ended in front")
    }

    func testAfterALongAbsenceItIsToldOnceWhatIsLost() async throws {
        let one = try await shown()
        try await away(one)
        XCTAssertEqual(one.page.state, .away)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertEqual(one.page.state, .away, "opened before the app was in front")
        front()
        XCTAssertEqual(one.notice, "This page was loaded again because you were away.")
        try await loaded(one)
        one.read()
        try focus(one)
        keyboard()
        try await away(one)
        front()
        XCTAssertEqual(one.notice, "This page was loaded again because you were away. What you typed and did not send may be lost.")
        try await loaded(one)
        one.read()
        XCTAssertFalse(one.isTyped)
        inactive()
        front()
        XCTAssertNil(one.notice)
    }

    /// The Mac's answer came after the app was left: nothing is opened until it is in front.
    func testAPageAskedForOpensOnlyInFront() async throws {
        isActive = false
        model.pressed()
        try await until("the page") { model.open != nil }
        let one = model.open!
        try await rest()
        XCTAssertEqual(one.page.state, .closed)
        XCTAssertNotNil(PageCover.window)
        XCTAssertTrue(PageSocket(port).isBound)
        front()
        XCTAssertEqual(one.page.state, .opening)
        inactive()   // a look at Control Center while it opens
        front()
        XCTAssertEqual(one.page.state, .opening)
        XCTAssertNil(one.notice)
        try await loaded(one)
        XCTAssertNil(one.notice)
    }

    /// MacPage.kept holds one port.
    func testAPageIsClosedBeforeAnotherOpens() async throws {
        let first = try await shown(), other = make()
        other.pressed()
        try await until("the second") { other.open != nil }
        XCTAssertEqual(first.page.state, .closed)
        XCTAssertNil(model.open)
        try await loaded(other.open!)
        other.end()
        XCTAssertNil(other.open)
        XCTAssertEqual(made.map(\.page.state), [.closed, .closed])
    }

    // MARK: Troubles

    func testAPageThatNeverCameIsLoadedAnew() async throws {
        mac.refuses.v = ["carry": "no_answer"]
        model.pressed()
        try await until("the reason") { model.open?.trouble != nil }
        let one = model.open!, view = one.page.webView
        XCTAssertEqual(one.trouble, "Nothing answers at port \(port) on Studio. Is the server still running?")
        XCTAssertEqual(one.remedy, "Reload")
        try await until("it gave up") { view?.isLoading == false }
        mac.refuses.v = [:]
        one.remedied()
        try await until("another") { one.page.webView !== view && one.page.webView != nil }
        try await loaded(one)
        XCTAssertNil(one.trouble)
        let count = site.paths.count, same = one.page.webView
        one.reload()
        try await until("reloaded") { site.paths.count > count }
        XCTAssertTrue(one.page.webView === same)
    }

    func testAMovedPageIsOpenedAtItsNewAddress() async throws {
        let one = try await shown(), old = port
        try focus(one)
        keyboard()
        let before = one.page.webView
        mac.links.v.forEach { $0.cancel() }
        port = PageSocket.free()
        mac.page.v = port
        mac.address.v = "http://127.0.0.1:\(port)/secret?key=MARK"
        _ = try await one.page.webView!.evaluateJavaScript("fetch('/x').catch(() => 0); 1")
        try await until("the reason") { one.trouble != nil }
        XCTAssertEqual(one.trouble, "The page on Studio went to another address.")
        XCTAssertEqual(one.remedy, "Open It")
        one.remedied()
        XCTAssertEqual(one.question, .again)
        one.answered(.again, true)
        try await until("the old one gone") { one.page.webView !== before }
        try await loaded(one)
        XCTAssertNotEqual(port, old)
        XCTAssertEqual(one.address, "127.0.0.1:\(port)")
    }

    func testAPageThatCannotOpenSaysWhyAndTriesAgain() async throws {
        let taken = PageSocket(port)
        model.pressed()
        try await until("the reason") { model.open?.page.state == .failed }
        let one = model.open!
        XCTAssertEqual(one.trouble, "Port \(port) is in use on this iPhone, so the page cannot open. Close the other app, then try again.")
        XCTAssertEqual(one.remedy, "Try Again")
        taken.close()
        one.remedied()
        try await loaded(one)
        mac.links.v.forEach { $0.cancel() }
        mac.refuses.v = ["carry": "no_block"]
        _ = try await one.page.webView!.evaluateJavaScript("fetch('/x').catch(() => 0); 1")
        try await until("the reason") { one.trouble != nil }
        XCTAssertEqual(one.trouble, "This page was closed on Studio.")
        XCTAssertNil(one.remedy)
    }

    // MARK: On the screen

    private func nodes(_ object: NSObject, _ depth: Int = 0) -> [NSObject] {
        guard depth < 120, (object as? UIView)?.isHidden != true, !(object is WKWebView) else { return [] }
        var kids = (object.accessibilityElements as? [NSObject]) ?? []
        let count = object.accessibilityElementCount()
        if count > 0, count != NSNotFound { kids += (0..<count).compactMap { object.accessibilityElement(at: $0) as? NSObject } }
        if let view = object as? UIView { kids += view.subviews }
        return [object] + kids.flatMap { nodes($0, depth + 1) }
    }
    private func labels() -> [String] { nodes(window).compactMap(\.accessibilityLabel) }
    private func tap(_ label: String, line: UInt = #line) async throws {
        func find() -> NSObject? { nodes(window).last { $0.accessibilityLabel == label && $0.accessibilityTraits.contains(.button) } }
        do { try await until("button \(label)", line: line) { find() != nil } } catch { XCTFail("\(Set(labels()))", line: line); throw error }
        try await rest(0.7)   // what comes or goes has come to rest
        _ = find()?.accessibilityActivate()
    }

    /// SwiftUI makes its elements only for somebody who reads them.
    private func automation(_ on: Bool) throws {
        let symbol = try XCTUnwrap(dlsym(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW), "_AXSSetAutomationEnabled"))
        unsafeBitCast(symbol, to: (@convention(c) (Bool) -> Void).self)(on)
    }

    private var over: UIViewController? { window.rootViewController?.presentedViewController }

    /// The question as it stands there: the whole host, and what is lost.
    func testTheQuestionsOnTheScreen() async throws {
        let one = page(PageBlock(row("b1"))!), host = String(repeating: "long.", count: 30) + "example"
        window.rootViewController = UIHostingController(rootView: PageScreen(open: one))
        window.makeKeyAndVisible()
        one.start()
        try await until("the page") { one.page.webView?.isLoading == false && one.title == "Review" }
        one.page.onLink(URL(string: "https://example.com")!, host)
        try await until("the link's question") { over is UIAlertController }
        XCTAssertEqual((over as? UIAlertController)?.message, host)
        one.answered(one.question!, false)
        try await until("gone") { over == nil }
        try focus(one)
        keyboard()
        one.done()
        try await until("the question") { over is UIAlertController }
        XCTAssertEqual((over as? UIAlertController)?.title, "Close this page?")
        XCTAssertEqual((over as? UIAlertController)?.message, "What you typed and did not send will be lost.")
    }

    /// What the terminal's screen ties together: no globe without a page, the lines, the keyboard, and nothing over something else.
    func testTheTerminalAroundAPage() async throws {
        try automation(true)
        defer { try? automation(false) }
        mac.blocks.v = "[]"
        window.rootViewController = UIHostingController(rootView: NavigationStack { TerminalScreen(transport: transport, session: DchSession(name: "s", alias: "Demo"), mac: "Studio") })
        window.makeKeyAndVisible()
        try await until("asked") { mac.asked.v == ["list"] && !mac.attached.v.isEmpty }
        try await rest(1)
        XCTAssertFalse(labels().contains { $0.hasPrefix("Browser pages") })
        func all(_ c: UIViewController) -> [UIViewController] { [c] + c.children.flatMap(all) }
        let vc = try XCTUnwrap(all(window.rootViewController!).lazy.compactMap { $0 as? TerminalHostVC }.first)
        func link(_ port: UInt16) { vc.requestOpenLink(source: SwiftTerm.TerminalView(frame: .zero), link: "http://127.0.0.1:\(port)/", params: [:]) }
        func texts(_ v: UIView) -> [String] { ((v as? UILabel)?.text).map { [$0] } ?? v.subviews.flatMap(texts) }
        link(1)
        try await until("the line") { texts(vc.view).contains("This page is on Studio. Open it in the browser pane there first.") }
        mac.blocks.v = rows(row("b1"))
        let other = UIViewController()
        window.rootViewController!.present(other, animated: false)
        let lists = mac.asked.v.count
        link(port)
        try await until("asked") { mac.asked.v.count > lists }
        try await rest(0.5)
        XCTAssertTrue(PageSocket(port).isBound, "a page opened under something else")
        other.dismiss(animated: false)
        try await until("free") { over == nil }
        vc.toggleKeyboard()
        try await until("the keyboard") { vc.handle.keyboardShown }
        link(port)
        try await until("the page") { over != nil && site.paths.contains { $0.hasPrefix("/secret") } }
        XCTAssertFalse(vc.handle.keyboardShown)
        try await tap("Done")
        try await until("the terminal") { over == nil }
        try await until("its keyboard") { vc.handle.keyboardShown }
        vc.toggleKeyboard()
    }

    /// The whole way with the real screens: the globe, the list, a page, its question, and a session that ends under it.
    func testFromTheTerminalToAPageAndBack() async throws {
        mac.blocks.v = rows(row("b1"), row("b2", "Shop", at: "https://shop.example", way: "picture", mine: true))
        let gone = Box(false)
        try automation(true)
        defer { try? automation(false) }
        struct Root: View {
            let transport: SessionTransport, gone: Box<Bool>
            @State var path = [1]
            var body: some View {
                NavigationStack(path: $path) {
                    Text("home").navigationDestination(for: Int.self) { _ in TerminalScreen(transport: transport, session: DchSession(name: "s", alias: "Demo"), mac: "Studio") }
                }.onChange(of: path) { _, now in gone.v = now.isEmpty }
            }
        }
        window.rootViewController = UIHostingController(rootView: Root(transport: transport, gone: gone))
        window.makeKeyAndVisible()
        try await until("the terminal") { !mac.attached.v.isEmpty }
        try await tap("Browser pages, 2")
        try await until("the list") { labels().contains("Review, page from Studio, opened by Claude") }
        XCTAssertTrue(labels().contains("Shop, page from Studio, opened by you, This page can only be seen on Studio for now."))
        try await tap("Review, page from Studio, opened by Claude")
        try await until("the page screen") { labels().contains { $0.contains("127.0.0.1:\(port) · Page from Studio") } }
        for name in ["Back", "Forward", "Reload", "More", "Done"] { XCTAssertTrue(labels().contains(name), name) }
        try await until("the page") { site.paths.contains { $0.hasPrefix("/secret") } }
        try await rest(1)
        XCTAssertFalse(PageSocket(port).isBound, "the page over the terminal ended the terminal's screen")
        XCTAssertFalse(labels().joined().contains("MARK"))
        // The session ends: the page stays until the person is done with it.
        mac.attached.v.forEach { $0.send(content: FrameCodec.encode(0x12, Data()), completion: .idempotent) }
        try await rest(1)
        XCTAssertFalse(gone.v)
        XCTAssertFalse(PageSocket(port).isBound)
        try await tap("Done")
        try await until("the list of sessions") { gone.v }
        try await until("the port closed") { PageSocket(port).isBound }
    }

    /// In the folder TEST_RUNNER_PAGE_SHOTS names, for a person to look at.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PAGE_SHOTS"] else { throw XCTSkip("no folder") }
        html("""
            <meta name=viewport content="width=device-width"><title>Review of the made-up change</title><style>body{font:17px -apple-system;margin:16px;color-scheme:light dark}textarea{width:100%;height:90px}</style>
            <h2>Made-up review</h2><p>Three things to look at before this goes on.</p><textarea>A note</textarea><p><button>Send</button>
            """, at: "/secret")
        mac.blocks.v = rows(row("b1", "Review of the made-up change"), row("b2", "", at: "http://localhost:3000", way: "none", state: "crashed", mine: true), row("b3", "Shop", at: "https://shop.example", way: "picture"))
        await model.appeared()
        func picture(_ name: String, _ view: () -> AnyView) async throws {
            for (kind, size, text, dark) in [("light", CGSize(width: 402, height: 874), UIContentSizeCategory.large, false), ("dark", CGSize(width: 402, height: 874), .large, true),
                                             ("largest", CGSize(width: 402, height: 874), .accessibilityExtraExtraExtraLarge, false), ("narrow", CGSize(width: 320, height: 568), .large, false),
                                             ("landscape", CGSize(width: 874, height: 402), .large, false)] {
                let stage = UIWindow(windowScene: scene)
                stage.frame = CGRect(origin: .zero, size: size)
                stage.traitOverrides.preferredContentSizeCategory = text
                stage.overrideUserInterfaceStyle = dark ? .dark : .light
                stage.rootViewController = UIHostingController(rootView: view())
                stage.isHidden = false
                try await rest(1)
                let image = UIGraphicsImageRenderer(bounds: stage.bounds).image { _ in stage.drawHierarchy(in: stage.bounds, afterScreenUpdates: true) }
                try image.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(kind).png"))
                stage.isHidden = true
                stage.rootViewController = nil
            }
        }
        try await picture("list") { AnyView(PagesList(model: model)) }
        let one = page(model.blocks[0])
        one.start()
        try await until("the page") { one.page.webView?.isLoading == false && one.title.hasPrefix("Review of") }
        try await picture("page") { AnyView(PageScreen(open: one)) }
        try focusless(one)
        try await away(one)
        front()
        try await until("again") { one.page.webView?.isLoading == false && one.page.state == .shown }
        try await picture("again") { AnyView(PageScreen(open: one)) }
        mac.links.v.forEach { $0.cancel() }
        mac.refuses.v = ["carry": "moved"]
        _ = try await one.page.webView!.evaluateJavaScript("fetch('/x').catch(() => 0); 1")
        try await until("the reason") { one.trouble != nil }
        try await picture("trouble") { AnyView(PageScreen(open: one)) }
        one.close()
        try await until("closed") { PageSocket(port).isBound }
        let taken = PageSocket(port), two = page(model.blocks[0])
        two.start()
        try await until("failed") { two.page.state == .failed }
        try await picture("failed") { AnyView(PageScreen(open: two)) }
        taken.close()
    }
    private func focusless(_ one: OpenPage) throws {
        hasKeys = true
        window.rootViewController!.view.addSubview(one.page.webView!)
        try focus(one)
    }
}
