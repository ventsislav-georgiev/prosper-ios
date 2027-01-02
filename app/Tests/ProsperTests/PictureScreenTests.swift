import SwiftUI
import UIKit
import XCTest
@testable import Prosper

/// #3720: the screen around the pictures of a page, over a made-up Mac (PageFakes). MARK is typed text.
@MainActor final class PictureScreenTests: XCTestCase {
    private let clock = PageClock(), center = NotificationCenter(), id = UUID(), saved = SavedMacs.read
    private var site: PageSite!, mac: PageMac!, open: OpenPicture!, window: UIWindow!
    private var isActive = true, lists = 0, closed = 0
    /// What the list gives; nil: it fails. `holds`: not yet.
    private var listed: [PageBlock]? = [], holds = false

    override func setUp() async throws {
        let key = try FakeKey()
        site = try PageSite()
        mac = try PageMac(site, tls: key.options())
        mac.ops.v = #"["web_blocks","web_look"]"#
        try await until("the fake") { self.mac.number != 0 }
        var row = Machine(name: "Studio", addresses: ["127.0.0.1"])
        row.id = id
        row.confirmed(key.hash)
        let data = try JSONEncoder().encode([row])
        SavedMacs.read = { data }
        window = UIWindow(windowScene: UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!)
        window.rootViewController = UIViewController()
        window.isHidden = false
        listed = [block()]
        open = make()
    }

    override func tearDown() async throws {
        open?.close()
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        window.isHidden = true
        window.rootViewController = nil
        SavedMacs.read = saved
        for one in [site.listener, mac.listener] { one.cancel() }
    }

    private func until(_ what: String, _ seconds: Double = 8, line: UInt = #line, _ ok: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !ok() {
            if Date() > end { XCTFail("timed out waiting for: \(what)", line: line); throw CancellationError() }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }
    /// As `until`, for an assertion that follows and says it better.
    private func wait(_ ok: () -> Bool) async throws { for _ in 0..<300 where !ok() { try await Task.sleep(nanoseconds: 5_000_000) } }
    private func rest(_ seconds: Double = 0.15) async throws { try await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    private func fields(_ id: String = "b1", _ title: String = "Shop", at address: String = "https://shop.example", taken: Bool = false) -> [String: Any] {
        ["block": id, "title": title, "address": address, "way": "picture", "state": "page", "taken": taken]
    }
    private func block(_ title: String = "Shop", at address: String = "https://shop.example", taken: Bool = false) -> PageBlock { PageBlock(fields("b1", title, at: address, taken: taken))! }
    private var transport: ProsperTransport { ProsperTransport(host: "127.0.0.1", port: 1, securePort: mac.number, mac: .mac(id)) }

    private func make(_ block: PageBlock? = nil) -> OpenPicture {
        let block = block ?? self.block()
        let one = OpenPicture(block, mac: "Studio", page: MacPicture(block, session: "s", transport: transport, time: clock.time, rand: { 0.999 }), center: center,
                              isActive: { [unowned self] in isActive }, time: clock.time) { [unowned self] in
            lists += 1
            while holds { try await Task.sleep(nanoseconds: 5_000_000) }
            guard let listed else { throw TransportError.hostUnreachable("x") }
            return listed
        }
        one.onClosed = { [unowned self] in closed += 1 }
        return one
    }

    /// 400 x 200 dots at scale 2: 200 x 100 points.
    private func payload(_ n: Int, page: Int = 1, width: Int = 400, height: Int = 200, scale: Int = 2, _ draw: ((CGContext) -> Void)? = nil) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let file = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).pngData { c in
            UIColor.white.setFill()
            c.fill(CGRect(x: 0, y: 0, width: width, height: height))
            draw?(c.cgContext)
        }
        func big(_ n: Int) -> [UInt8] { withUnsafeBytes(of: UInt32(n).bigEndian) { Array($0) } }
        return Data([1] + big(n) + [2] + [width, height, scale << 16, 0, 0, page].flatMap(big)) + file
    }

    @discardableResult private func shown(_ n: Int = 1) async throws -> OpenPicture {
        mac.picture.v = payload(n)
        open.start()
        try await until("the picture") { self.open.shown != nil && self.mac.looks.v.count == 1 && self.lists == 1 }
        try await rest(0.05)
        return open
    }
    /// A tap in the middle, and its answer once the Mac has it.
    private func tap(_ reply: String?) async throws {
        open.resized(CGSize(width: 400, height: 600))
        open.down(at: CGPoint(x: 200, y: 300), n: open.shown!.number)
        open.tapped()
        try await until("the tap") { self.mac.acts.v.count == 1 }
        if let reply { try await answer(reply) }
    }
    private func answer(_ reply: String) async throws {
        mac.acts.v.removeFirst()(0x14, Data(reply.utf8))
        try await until("the answer") { !self.open.page.isActing }
        try await rest(0.02)
    }
    private func done(_ field: String, _ mark: Int = 5, taken: Bool = true) -> String { #"{"v":1,"act":"done","taken":\#(taken),"field":"\#(field)","mark":\#(mark)}"# }
    private let none = #"{"v":1,"act":"done","taken":true,"field":"none"}"#
    private var acts: [[String: Any]] { mac.requests.v.filter { $0["do"] as? String == "act" } }
    private func inactive() { isActive = false; center.post(name: UIApplication.willResignActiveNotification, object: nil) }
    private func back() { center.post(name: UIApplication.didEnterBackgroundNotification, object: nil) }
    private func front() { isActive = true; center.post(name: UIApplication.didBecomeActiveNotification, object: nil) }

    // MARK: The place of the picture

    /// 1000 x 500 dots, 2 for each point of the page, in a room of 500 x 500: whole at half a point for a dot.
    private func place(_ factor: Double = 1) -> PicturePlace {
        var p = PicturePlace()
        p.resize(to: CGSize(width: 500, height: 500))
        p.take(page: 1, dots: CGSize(width: 1000, height: 500), scale: 2)
        p.pinch(factor, at: CGPoint(x: 250, y: 250))
        return p
    }

    func testAFingerMovesThePictureAndWhatIsLeftOverThePage() {
        // By the finger, enlargement: how far the picture goes, and how far the page does, in its points.
        let table: [(finger: CGVector, factor: Double, picture: CGVector, page: CGVector)] = [
            (CGVector(dx: 30, dy: -50), 1, .zero, CGVector(dx: -30, dy: 50)),
            (CGVector(dx: 100, dy: -60), 4, CGVector(dx: 100, dy: -60), .zero),
            (CGVector(dx: 0, dy: -300), 4, CGVector(dx: 0, dy: -250), CGVector(dx: 0, dy: 12.5)),
            (CGVector(dx: 900, dy: 10), 4, CGVector(dx: 750, dy: 10), CGVector(dx: -37.5, dy: 0)),
            (CGVector(dx: 40, dy: 40), 2, CGVector(dx: 40, dy: 0), CGVector(dx: 0, dy: -20)),
        ]
        for (finger, factor, picture, page) in table {
            var p = place(factor)
            XCTAssertEqual(p.drag(finger), page, "page \(finger) \(factor)")
            XCTAssertEqual(p.move, picture, "picture \(finger) \(factor)")
        }
        var p = place(4)
        _ = p.drag(CGVector(dx: 0, dy: -250))
        XCTAssertEqual(p.drag(CGVector(dx: 0, dy: -40)), CGVector(dx: 0, dy: 10), "at the edge all of it")
        XCTAssertEqual(p.drag(CGVector(dx: 0, dy: 40)), .zero, "and back it moves the picture again")
    }

    func testAPinchEnlargesUpToTwoPointsForADot() {
        var p = place()
        XCTAssertEqual(p.rect, CGRect(x: 0, y: 125, width: 500, height: 250))
        let at = CGPoint(x: 100, y: 200), under = p.page(at)
        XCTAssertEqual(under, CGPoint(x: 100, y: 75))
        p.pinch(3, at: at)
        XCTAssertEqual(p.perDot, 1.5)
        XCTAssertEqual(p.page(at).x, under.x, accuracy: 0.001)
        XCTAssertEqual(p.page(at).y, under.y, accuracy: 0.001)
        p.pinch(10, at: at)
        XCTAssertEqual(p.perDot, 2)
        p.pinch(0.01, at: at)
        XCTAssertTrue(p.isWhole)
        XCTAssertEqual(p.rect, CGRect(x: 0, y: 125, width: 500, height: 250))
    }

    func testThePlaceStaysForTheNextPictureAndNotForAnotherPage() {
        var p = place(3)
        _ = p.drag(CGVector(dx: 20, dy: 20))
        let before = p
        p.take(page: 1, dots: CGSize(width: 1000, height: 500), scale: 2)
        XCTAssertEqual(p, before)
        for (page, dots, scale) in [(UInt32(2), CGSize(width: 1000, height: 500), 2.0), (1, CGSize(width: 1000, height: 400), 2), (1, CGSize(width: 1000, height: 500), 1)] {
            p = before
            p.take(page: page, dots: dots, scale: scale)
            XCTAssertTrue(p.isWhole, "\(page) \(dots) \(scale)")
            XCTAssertEqual(p.move, .zero)
        }
    }

    /// Coming back from the home screen, or a turn of the phone, can leave the picture no height for one layout.
    func testAMomentWithoutRoomDoesNotZoomIn() {
        for (empty, next) in [(CGSize(width: 400, height: 0), CGSize(width: 400, height: 240)), (.zero, CGSize(width: 400, height: 700)),
                              (CGSize(width: 800, height: 0), CGSize(width: 400, height: 700))] {
            var p = PicturePlace()
            p.resize(to: CGSize(width: 400, height: 700))
            p.take(page: 1, dots: CGSize(width: 1200, height: 2000), scale: 3)
            let wide = p.rect.width
            p.resize(to: empty)
            p.resize(to: next)
            XCTAssertEqual(p.rect.width, wide, accuracy: 0.001, "\(empty) \(next)")
            p.resize(to: CGSize(width: 400, height: 700))
            XCTAssertTrue(p.isWhole, "\(empty) \(next)")
        }
    }

    func testTheKeyboardDoesNotMakeThePictureSmallerNorHideWhatWasTapped() {
        var p = PicturePlace()
        p.resize(to: CGSize(width: 800, height: 300))
        p.take(page: 1, dots: CGSize(width: 1000, height: 600), scale: 2)
        XCTAssertEqual(p.perDot, 0.5)
        p.resize(to: CGSize(width: 800, height: 100), spot: CGPoint(x: 250, y: 290))
        XCTAssertEqual(p.perDot, 0.5)
        let y = p.rect.minY + 290 * 2 * 0.5
        XCTAssertTrue((0...100).contains(y), "\(y)")
        p.resize(to: CGSize(width: 800, height: 300))
        XCTAssertTrue(p.isWhole)
        XCTAssertEqual(p.move, .zero)
        p.resize(to: CGSize(width: 300, height: 800))   // the phone is turned
        XCTAssertTrue(p.isWhole)
        XCTAssertEqual(p.perDot, 0.3)
    }

    // MARK: The texts

    func testTheWords() {
        let all: [(PageAnswer.Word, Bool, String?)] = [
            (.done, true, nil),
            (.inUseThere, false, "You are using this page on Studio. Try again in a moment."),
            (.stale, true, "Claude just changed this page. It is yours now: look again and tap."),
            (.stale, false, "The page changed. Look again and tap."),
            (.later, false, "This opens a menu on Studio. Choose it there for now."),
            (.busy, false, "The page is busy. Try again in a moment."),
            (.unanswered, false, "Studio did not answer. It may have been done: look before you try again."),
        ]
        for (word, taken, text) in all { XCTAssertEqual(PageText.word(word, isTaken: taken, mac: "Studio"), text) }
        XCTAssertEqual(PageText.picture(.mac(.off), mac: "Studio", isShown: false), "Pictures of pages are off on Studio.")
        XCTAssertEqual(PageText.picture(.notConfirmed, mac: "Studio", isShown: false), "Scan the code of Studio first, so that this iPhone knows it is your Mac. \(PairText.place)")
        XCTAssertEqual(PageText.picture(.mac(.noBlock), mac: "Studio", isShown: true), "This page was closed on Studio.")
    }

    /// `taken` of the very answer: a person who had the page already is not told that Claude changed it.
    func testAWordIsToldOnceAndGoes() async throws {
        open = make(block(taken: true))
        try await shown()
        try await tap(#"{"v":1,"act":"stale"}"#)
        XCTAssertEqual(open.said, "The page changed. Look again and tap.")
        try await tap(#"{"v":1,"act":"stale","taken":true}"#)
        XCTAssertEqual(open.said, "Claude just changed this page. It is yours now: look again and tap.")
        try await tap(nil)
        XCTAssertNil(open.said, "at the next act")
        try await answer(#"{"v":1,"act":"later"}"#)
        XCTAssertEqual(open.said, "This opens a menu on Studio. Choose it there for now.")
        open.place.pinch(3, at: CGPoint(x: 200, y: 300))
        open.dragged(CGVector(dx: 5, dy: 0), at: .zero)
        XCTAssertNotNil(open.said, "only the picture moved")
        clock.advance(OpenPicture.wordTime - 1)
        try await rest()
        XCTAssertNotNil(open.said)
        clock.advance(1)
        try await wait { self.open.said == nil }
        XCTAssertNil(open.said)
    }

    func testAPageThatIsGoneForAMomentIsNoTrouble() async throws {
        try await shown()
        mac.refuses.v = ["look": "no_page"]
        mac.looks.v.removeFirst()(0x13, Data(#"{"message":"m","code":"no_page"}"#.utf8))
        try await until("the trouble") { self.open.page.trouble != nil }
        try await rest()
        XCTAssertNil(open.trouble)
        XCTAssertNotNil(open.shown)
        clock.advance(OpenPicture.flash)
        try await wait { self.open.trouble != nil }
        XCTAssertEqual(open.trouble, "The page did not load on Studio. Reload it there.")
        XCTAssertNotNil(open.shown)
        mac.refuses.v = [:]
        mac.picture.v = payload(2)
        open.remedied()
        try await until("the next picture") { self.open.shown?.number == 2 }
        XCTAssertNil(open.trouble)
    }

    // MARK: From the list

    private func model(_ blocks: [[String: Any]]) -> PagesModel {
        mac.blocks.v = String(decoding: try! JSONSerialization.data(withJSONObject: blocks), as: UTF8.self)
        return PagesModel(mac: "Studio", session: "s", transport: transport)
    }

    func testAPictureOpensFromTheGlobeTheListAndALink() async throws {
        mac.picture.v = payload(1)
        var m = model([fields()])
        m.pressed()
        try await until("from the globe") { m.shown != nil }
        let one = try XCTUnwrap(m.shown as? OpenPicture)
        try await wait { one.shown != nil }
        XCTAssertNotNil(one.shown)
        one.done()
        XCTAssertNil(m.shown)
        XCTAssertEqual(one.page.state, .closed)
        m = model([fields(), fields("b2", "Admin", at: "https://127.0.0.1:9443")])
        m.pressed()
        try await until("the list") { m.isListShown }
        XCTAssertEqual(m.blocks.map { PageText.why($0, mac: "Studio") }, [nil, nil])
        m.pick(m.blocks[0])
        m.listGone()
        XCTAssertEqual(m.shown?.block.id, "b1")
        m.end()
        XCTAssertNil(m.shown)
        m.pageGone()
        XCTAssertTrue(m.tapped(URL(string: "https://localhost:9443/a?b")!))
        try await until("by the link") { m.shown != nil }
        XCTAssertEqual(m.shown?.block.id, "b2")
        m.end()
        for o in mac.requests.v { XCTAssertTrue(Set(o.keys).isSubset(of: ["v", "do", "session", "block", "after"]), "\(o)") }
    }

    /// The row says nothing of it: only what the Mac lists for this phone counts.
    func testWithoutTheWordTheRowSaysWhy() async throws {
        mac.ops.v = #"["web_blocks","web_carry"]"#
        var row = fields()
        row["hasPictures"] = true
        let m = model([row])
        m.pressed()
        try await until("the list") { m.isListShown || m.shown != nil }
        XCTAssertNil(m.shown)
        XCTAssertEqual(PageText.why(m.blocks[0], mac: "Studio"), "This page can only be seen on Studio for now.")
    }

    func testAMacOnlySeenIsToldToBeScanned() async throws {
        var row = Machine(name: "Studio", addresses: ["127.0.0.1"])
        row.id = id
        row.learned(SavedMacs.find(id)!.key!.hash)
        let data = try JSONEncoder().encode([row])
        SavedMacs.read = { data }
        let m = model([fields()])
        m.pressed()
        try await until("the screen") { m.shown != nil }
        let one = try XCTUnwrap(m.shown as? OpenPicture)
        try await wait { one.page.state == .failed }
        XCTAssertEqual(one.trouble?.hasPrefix("Scan the code of Studio first"), true, one.trouble ?? "")
        XCTAssertFalse(mac.asked.v.contains("look"))
        m.end()
    }

    func testOnePageAtATimeOfEitherKind() async throws {
        func page() -> OpenPage {
            OpenPage(block(), mac: "Studio", page: MacPage(block(), session: "s", transport: transport, time: clock.time, background: PageBackground(hold: { _ in 30 }, release: {})),
                     center: center, isActive: { true }, hasKeys: { false }, openURL: { _ in })
        }
        let first = page()
        first.start()
        XCTAssertNotEqual(first.page.state, .closed)
        open.start()
        XCTAssertEqual(first.page.state, .closed)
        XCTAssertEqual(open.page.state, .opening)
        let second = page()
        second.start()
        XCTAssertEqual(open.page.state, .closed)
        XCTAssertEqual(closed, 1)
        second.close()
    }

    // MARK: The head

    func testASiteIsNamedOnlyAsLongAsItsPageIsThere() async throws {
        mac.picture.v = payload(1)
        open.start()
        XCTAssertEqual([open.title, open.site], ["Shop", "shop.example · Page from Studio"])
        try await until("the picture") { self.open.shown != nil && self.mac.looks.v.count == 1 }
        try await wait { self.open.title == "Shop" }
        XCTAssertEqual([open.title, open.site], ["Shop", "shop.example · Page from Studio"])
        mac.show(payload(2))
        try await until("the next") { self.open.shown?.number == 2 }
        try await rest()
        XCTAssertEqual(lists, 1, "asked for each picture")

        (holds, listed) = (true, [block("Pay", at: "https://pay.example/MARK")])
        mac.show(payload(3, page: 2))
        try await until("another page") { self.open.shown?.number == 3 }
        XCTAssertEqual([open.title, open.site], ["Page", "Page from Studio"])
        holds = false
        try await wait { self.open.title == "Pay" }
        XCTAssertEqual([open.title, open.site], ["Pay", "pay.example · Page from Studio"])
        for (n, rows) in [(4, nil), (5, [])] as [(Int, [PageBlock]?)] {
            listed = rows
            mac.show(payload(n, page: n))
            try await until("its list") { self.lists == n - 1 }
            try await rest()
            XCTAssertEqual([open.title, open.site], ["Page", "Page from Studio"], "\(n)")
        }
    }

    /// A list that answers late is of the page before.
    func testALateListNamesNothing() async throws {
        try await shown()
        (holds, listed) = (true, [block("Old")])
        mac.show(payload(2, page: 2))
        try await until("asked") { self.lists == 2 }
        mac.show(payload(3, page: 3))
        try await until("asked again") { self.lists == 3 }
        listed = nil
        holds = false
        try await rest(0.3)
        XCTAssertEqual(open.title, "Page")
    }

    // MARK: Fingers

    private final class Touch: UITouch {
        let at: CGPoint
        init(_ at: CGPoint) { self.at = at; super.init() }
        override func location(in view: UIView?) -> CGPoint { at }
    }
    private final class Pan: UIPanGestureRecognizer {
        var way = CGPoint.zero, now = State.changed
        override var state: State { get { now } set { now = newValue } }
        override func translation(in view: UIView?) -> CGPoint { way }
        override func setTranslation(_ t: CGPoint, in view: UIView?) { way = t }
        override func location(in view: UIView?) -> CGPoint { CGPoint(x: 200, y: 300) }
    }
    private final class Pinch: UIPinchGestureRecognizer {
        var factor = 1.0, now = State.changed
        override var state: State { get { now } set { now = newValue } }
        override var scale: CGFloat { get { factor } set { factor = newValue } }
        override func location(in view: UIView?) -> CGPoint { CGPoint(x: 200, y: 300) }
    }
    private final class Tap: UITapGestureRecognizer {
        override var state: State { get { .ended } set {} }
    }
    private func view() -> PictureView {
        let view = PictureView(open)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 600)
        view.layoutIfNeeded()
        return view
    }

    /// The picture is 400 x 200 in the middle of 400 x 600: 2 points for each of the page.
    func testATapNamesThePictureAndThePlaceWhereTheFingerWentDown() async throws {
        try await shown(7)
        let view = view()
        XCTAssertEqual(view.image.frame, CGRect(x: 0, y: 200, width: 400, height: 200))
        view.touchesBegan([Touch(CGPoint(x: 300, y: 250))], with: nil)
        mac.show(payload(8))
        try await until("the next picture") { self.open.shown?.number == 8 }
        view.tapped(Tap())
        try await until("the tap") { self.acts.count == 1 }
        XCTAssertEqual(acts[0]["n"] as? Int, 7)
        XCTAssertEqual(acts[0]["tap"] as? [String: Double], ["x": 150, "y": 25])
        try await answer(none)
        view.touchesBegan([Touch(CGPoint(x: 300, y: 100))], with: nil)
        view.tapped(Tap())
        try await rest()
        XCTAssertEqual(acts.count, 1, "beside the picture")
    }

    func testAFingerScrollsAndAPinchEnlarges() async throws {
        try await shown()
        let view = view(), pan = Pan(), pinch = Pinch()
        pinch.factor = 1.5
        view.pinched(pinch)
        view.layoutIfNeeded()
        XCTAssertEqual(view.image.frame, CGRect(x: -100, y: 150, width: 600, height: 300))
        XCTAssertEqual(pinch.factor, 1, "taken twice")
        pan.way = CGPoint(x: -40, y: 0)
        view.panned(pan)
        view.layoutIfNeeded()
        XCTAssertEqual(view.image.frame.minX, -140)
        XCTAssertEqual(pan.way, .zero, "taken twice")
        try await rest()
        XCTAssertEqual(acts.count, 0, "nothing of it is the Mac's")
        pan.way = CGPoint(x: -90, y: -30)
        view.panned(pan)
        try await until("the scroll") { self.acts.count == 1 }
        XCTAssertEqual(acts[0]["scroll"] as? [String: Double], ["x": 133.333, "y": 50, "dx": 10, "dy": 10].merging((acts[0]["scroll"] as? [String: Double])?.filter { $0.key == "x" } ?? [:]) { $1 })
        mac.show(payload(2))
        try await until("the next picture") { self.open.shown?.number == 2 }
        view.layoutIfNeeded()
        XCTAssertEqual(view.image.frame, CGRect(x: -200, y: 150, width: 600, height: 300), "the place did not stay")
        pan.now = .ended
        pan.way = CGPoint(x: 0, y: -30)
        view.panned(pan)
        XCTAssertEqual(pan.way.y, -30)
        XCTAssertEqual(view.gestureRecognizers?.compactMap { ($0 as? UIPanGestureRecognizer)?.maximumNumberOfTouches }, [1])
        XCTAssertEqual(view.gestureRecognizers?.count, 3)
    }

    // MARK: Text

    /// The bar as it is drawn: whatever happens, a text of a password field is never in a field that shows it.
    private func field() -> PictureField {
        let field = PictureField(open)
        window.rootViewController!.view.addSubview(field)
        return field
    }
    private func write(_ text: String, in field: PictureField) {
        field.text = text
        field.sendActions(for: .editingChanged)
    }

    func testATextStaysUntilItIsSent() async throws {
        try await shown()
        try await tap(done("text"))
        XCTAssertEqual(open.kind, .text)
        let field = field()
        write("MARK", in: field)
        XCTAssertEqual(open.text, "MARK")
        open.press(.tab)
        XCTAssertFalse(open.canType)
        XCTAssertFalse(field.textFieldShouldReturn(field))
        XCTAssertEqual(open.text, "MARK")
        try await until("the key") { self.mac.acts.v.count == 1 }
        try await rest()
        XCTAssertEqual(acts.count, 2, "sent before the answer")
        try await answer(done("text", 6))
        XCTAssertEqual(field.text, "MARK", "the next field is of the same kind")
        XCTAssertFalse(field.textFieldShouldReturn(field))
        XCTAssertEqual([open.text, field.text], ["", ""])
        try await until("the text") { self.acts.count == 3 }
        XCTAssertEqual(acts[2]["text"] as? String, "MARK")
        XCTAssertEqual(acts[2]["mark"] as? Int, 6)
        try await answer(done("text", 6))
        try await rest()
        XCTAssertFalse(field.textFieldShouldReturn(field))
        try await rest()
        XCTAssertEqual(acts.count, 3, "Return went to the page too")
    }

    func testWhatStandsInTheBarIsThrownAway() async throws {
        let ends: [(String, () async throws -> Void)] = [
            ("none", { [self] in open.press(.tab); try await until("") { self.mac.acts.v.count == 1 }; try await answer(none) }),
            ("stale", { [self] in open.press(.enter); try await until("") { self.mac.acts.v.count == 1 }; try await answer(#"{"v":1,"act":"stale"}"#) }),
            ("another kind", { [self] in open.press(.tab); try await until("") { self.mac.acts.v.count == 1 }; try await answer(done("text", 9)) }),
            ("no answer", { [self] in
                open.press(.tab)
                try await until("") { self.mac.acts.v.count == 1 }
                clock.advance(MacPicture.actTime)
                try await until("the end") { !self.open.page.isActing }
            }),
            ("another page", { [self] in mac.show(payload(50, page: 9)); try await until("") { self.open.shown?.number == 50 } }),
            ("the back", { [self] in inactive(); back(); front() }),
            ("closed", { [self] in open.close() }),
        ]
        for (name, end) in ends {
            open.close()
            (mac.acts.v, mac.looks.v, mac.picture.v, lists) = ([], [], payload(1), 0)
            open = make()
            try await shown()
            try await tap(done("password"))
            let field = field()
            XCTAssertTrue(field.isSecureTextEntry)
            write("MARK", in: field)
            var clear: [String] = []
            let watch = open.$kind.sink { [unowned self] in if $0 != .password, !open.text.isEmpty { clear.append("\(String(describing: $0))") } }
            try await end()
            XCTAssertEqual(open.text, "", name)
            XCTAssertEqual(field.text, "", name)
            XCTAssertEqual(clear, [], "\(name): in the clear")
            XCTAssertEqual(open.kind, name == "another kind" ? .text : nil, name)
            watch.cancel()
            field.removeFromSuperview()
        }
        for act in acts { XCTAssertNil(act["text"]) }
    }

    func testNothingInIOSHelpsWithAText() async throws {
        try await shown()
        try await tap(done("text"))
        let field = field()
        for (kind, mark, keys) in [("text", 6, UIKeyboardType.default), ("password", 7, .default), ("email", 8, .emailAddress), ("number", 9, .numbersAndPunctuation)] {
            try await tap(done(kind, mark))
            XCTAssertEqual(field.autocorrectionType, .no, kind)
            XCTAssertEqual(field.spellCheckingType, .no, kind)
            XCTAssertEqual(field.autocapitalizationType, UITextAutocapitalizationType.none, kind)
            XCTAssertEqual(field.smartQuotesType, .no, kind)
            XCTAssertEqual(field.smartDashesType, .no, kind)
            XCTAssertEqual(field.smartInsertDeleteType, .no, kind)
            XCTAssertEqual(field.inlinePredictionType, .no, kind)
            if #available(iOS 18, *) {
                XCTAssertEqual(field.writingToolsBehavior, UIWritingToolsBehavior.none, kind)
                XCTAssertEqual(field.mathExpressionCompletionType, .no, kind)
            }
            if #available(iOS 27, *) { XCTAssertEqual(field.grammarCheckingType, .no, kind) }
            XCTAssertNil(field.textContentType, kind)
            XCTAssertNil(field.undoManager, kind)
            XCTAssertEqual(field.isSecureTextEntry, kind == "password", kind)
            XCTAssertEqual(field.keyboardType, keys, kind)
            XCTAssertEqual(field.accessibilityLabel, kind.prefix(1).uppercased() + kind.dropFirst())
        }
    }

    // MARK: Who has the page

    private func taken() async throws {
        open = make(block(taken: true))
        try await shown()
        XCTAssertTrue(open.hasPage)
    }

    func testDoneAsksOnlyWhoHasThePage() async throws {
        try await shown()
        open.done()
        XCTAssertFalse(open.isAsking)
        XCTAssertEqual(closed, 1)
        (lists, closed, mac.looks.v) = (0, 0, [])
        try await taken()
        open.done()
        XCTAssertTrue(open.isAsking)
        XCTAssertEqual(closed, 0)
        open.answered(.cancel)
        XCTAssertFalse(open.isAsking)
        XCTAssertEqual(closed, 0)
        open.done()
        open.answered(.keep)
        XCTAssertEqual(closed, 1)
        try await rest()
        XCTAssertEqual(acts.count, 0, "given back unasked")
    }

    func testGiveBackClosesWithTheAnswer() async throws {
        try await taken()
        open.done()
        open.answered(.give)
        try await until("the give") { self.mac.acts.v.count == 1 }
        XCTAssertEqual(acts[0]["give"] as? Bool, true)
        try await rest()
        XCTAssertEqual(closed, 0, "closed before the Mac had it")
        try await answer(#"{"v":1,"act":"done","taken":false}"#)
        try await wait { self.closed == 1 }
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(acts.count, 1)
    }

    func testGiveBackWaitsForWhatRunsAndNotForEver() async throws {
        try await taken()
        open.resized(CGSize(width: 400, height: 600))
        open.dragged(CGVector(dx: 0, dy: -10), at: .zero)
        try await until("the scroll") { self.mac.acts.v.count == 1 }
        open.done()
        open.answered(.give)
        try await rest()
        XCTAssertEqual(closed, 0)
        mac.acts.v.removeFirst()(0x14, Data(#"{"v":1,"act":"done","taken":true}"#.utf8))   // the give follows at once
        try await wait { self.acts.count == 2 }
        XCTAssertEqual(acts.last?["give"] as? Bool, true)
        try await rest()
        XCTAssertEqual(closed, 0)
        clock.advance(OpenPicture.giveTime)
        try await wait { self.closed == 1 }
        XCTAssertEqual(closed, 1)
    }

    func testASecondDoneWaitsNoLonger() async throws {
        try await taken()
        open.done()
        open.answered(.give)
        open.done()
        XCTAssertFalse(open.isAsking)
        XCTAssertEqual(closed, 1)
    }

    func testEachTapInAFieldBringsTheKeyboard() async throws {
        try await shown()
        try await tap(done("text"))
        window.makeKey()
        let field = field()
        XCTAssertTrue(field.isFirstResponder)
        field.resignFirstResponder()
        try await tap(done("text", 6))
        XCTAssertTrue(field.isFirstResponder)
    }

    /// Not left to its removal from the screen: in the back that leaves a password's keyboard standing with no field.
    func testTheKeyboardGoesWithTheField() async throws {
        for (name, leave) in [("the back", { [self] in inactive(); back() }), ("closed", { [self] in open.close() })] {
            open.close()
            (mac.acts.v, mac.looks.v, mac.picture.v, lists) = ([], [], payload(1), 0)
            open = make()
            try await shown()
            try await tap(done("password"))
            window.makeKey()
            let field = field()
            XCTAssertTrue(field.isFirstResponder, name)
            leave()
            XCTAssertFalse(field.isFirstResponder, name)
            field.removeFromSuperview()
            if name == "the back" { front() }
        }
    }

    func testTheLineGivesItBackAndThePageStays() async throws {
        try await taken()
        open.give()
        try await until("the give") { self.mac.acts.v.count == 1 }
        try await answer(#"{"v":1,"act":"done","taken":false}"#)
        XCTAssertFalse(open.hasPage)
        XCTAssertEqual(closed, 0)
    }

    // MARK: The app comes and goes

    private func all(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(all) }
    private func host() {
        window.rootViewController = UIHostingController(rootView: PictureScreen(open: open))
        window.makeKeyAndVisible()
    }

    func testThePictureAndTheTextAreCoveredAndGo() async throws {
        open = make(block(taken: true))
        host()
        try await shown()
        try await tap(done("text"))
        try await until("the bar with the keys") { self.all(self.window).contains { $0 is PictureField && $0.isFirstResponder } }
        let view = try XCTUnwrap(all(window).lazy.compactMap { $0 as? PictureView }.first), field = try XCTUnwrap(all(window).lazy.compactMap { $0 as? PictureField }.first)
        write("MARK", in: field)
        open.done()
        XCTAssertTrue(open.isAsking)
        XCTAssertNotNil(view.image.image)
        inactive()
        let cover = try XCTUnwrap(PageCover.window)
        XCTAssertFalse(cover.isHidden)
        XCTAssertEqual(cover.frame, window.screen.bounds)
        XCTAssertGreaterThan(cover.windowLevel, window.windowLevel)
        XCTAssertFalse(open.isAsking)
        back()
        // At once, and not with the next drawing: iOS takes its picture now.
        XCTAssertNil(view.image.image)
        XCTAssertEqual(field.text, "")
        XCTAssertNil(open.shown)
        XCTAssertEqual(open.page.state, .away)
        mac.picture.v = payload(3)
        try await rest()
        XCTAssertNil(open.shown)
        front()
        try await wait { self.open.shown?.number == 3 }
        XCTAssertEqual(open.shown?.number, 3)
        XCTAssertNil(PageCover.window)
        open.close()
        front()
        open.remedied()
        XCTAssertEqual(open.page.state, .closed, "opened a closed one")
    }

    func testAPictureAskedForOpensOnlyInFront() async throws {
        isActive = false
        open.start()
        try await rest()
        XCTAssertEqual(open.page.state, .closed)
        XCTAssertNotNil(PageCover.window)
        front()
        XCTAssertEqual(open.page.state, .opening)
    }

    /// SwiftUI makes its elements only for somebody who reads them.
    private func automation(_ on: Bool) throws {
        let symbol = try XCTUnwrap(dlsym(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW), "_AXSSetAutomationEnabled"))
        unsafeBitCast(symbol, to: (@convention(c) (Bool) -> Void).self)(on)
    }
    private func nodes(_ object: NSObject, _ depth: Int = 0) -> [NSObject] {
        guard depth < 120, (object as? UIView)?.isHidden != true else { return [] }
        var kids = (object.accessibilityElements as? [NSObject]) ?? []
        let count = object.accessibilityElementCount()
        if count > 0, count != NSNotFound { kids += (0..<count).compactMap { object.accessibilityElement(at: $0) as? NSObject } }
        if let view = object as? UIView { kids += view.subviews }
        return [object] + kids.flatMap { nodes($0, depth + 1) }
    }
    private func labels() -> Set<String> { Set(nodes(window).compactMap(\.accessibilityLabel)) }

    func testWhatIsOnTheScreen() async throws {
        try automation(true)
        defer { try? automation(false) }
        open = make(block(taken: true))
        host()
        try await shown()
        try await tap(#"{"v":1,"act":"stale"}"#)
        try await rest(0.5)
        for text in ["Picture of the page Shop. VoiceOver cannot read this page here yet.", "You have this page. Claude waits.", "Give Back to Claude", "The page changed. Look again and tap.", "Done"] {
            XCTAssertTrue(labels().contains(text), "\(text) not in \(labels())")
        }
        XCTAssertTrue(labels().contains { $0.contains("shop.example · Page from Studio") })
        XCTAssertFalse(labels().contains("Send"))
        try await tap(done("password"))
        try await rest(0.5)
        XCTAssertLessThan(all(window).first { $0 is PictureField }?.frame.height ?? 999, 60)
        for name in ["Return", "Tab", "Escape", "Delete", "Left", "Up", "Down", "Right", "Password", "Send"] { XCTAssertTrue(labels().contains(name), "\(name) not in \(labels())") }
        let key = nodes(window).last { $0.accessibilityLabel == "Escape" && $0.accessibilityTraits.contains(.button) }
        _ = key?.accessibilityActivate()
        try await until("the key") { self.mac.acts.v.count == 1 }
        XCTAssertEqual(acts.last?["key"] as? String, "escape")
        try await answer(none)
        let view = try XCTUnwrap(all(window).lazy.compactMap { $0 as? PictureView }.first), count = acts.count
        XCTAssertTrue(view.accessibilityActivate())
        try await rest()
        XCTAssertEqual(acts.count, count)
        open.done()
        try await until("the question") { self.window.rootViewController?.presentedViewController is UIAlertController }
        let alert = window.rootViewController?.presentedViewController as? UIAlertController
        XCTAssertEqual(alert?.title, "Give the page back to Claude?")
        XCTAssertEqual(alert?.actions.map(\.title), ["Give Back", "Keep It", "Cancel"])
    }

    func testNothingHereKeepsAPictureOrAText() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/App/PictureScreen.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        for word in ["Logger", "os_log", "NSLog", "print(", "UserDefaults", "AppStorage", "SceneStorage", "NSUserActivity", "userActivity", "FileManager", ".write(", "URLSession", "NSCache", "UIPasteboard", "restoration"] {
            XCTAssertFalse(text.contains(word), word)
        }
    }

    // MARK: Pictures

    /// In the folder TEST_RUNNER_PAGE_SHOTS names, for a person to look at.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PAGE_SHOTS"] else { throw XCTSkip("no folder") }
        func draw(_ c: CGContext) {
            func say(_ text: String, _ size: Double, _ x: Double, _ y: Double, _ color: UIColor = .black) {
                (text as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [.font: UIFont.systemFont(ofSize: size), .foregroundColor: color])
            }
            UIColor(red: 0.13, green: 0.35, blue: 0.6, alpha: 1).setFill()
            c.fill(CGRect(x: 0, y: 0, width: 1280, height: 90))
            say("Made-up shop", 40, 40, 20, .white)
            for n in 0..<3 {
                UIColor(white: 0.9, alpha: 1).setFill()
                c.fill(CGRect(x: 40 + n * 410, y: 140, width: 380, height: 300))
                say("Thing \(n + 1)", 30, Double(60 + n * 410), 460)
            }
            UIColor.gray.setStroke()
            c.stroke(CGRect(x: 40, y: 600, width: 700, height: 60))
            say("Your name", 26, 60, 612, .gray)
        }
        func picture(_ name: String) async throws {
            for (kind, size, text, dark) in [("light", CGSize(width: 402, height: 874), UIContentSizeCategory.large, false), ("dark", CGSize(width: 402, height: 874), .large, true),
                                             ("largest", CGSize(width: 402, height: 874), .accessibilityExtraExtraExtraLarge, false), ("narrow", CGSize(width: 320, height: 568), .large, false),
                                             ("landscape", CGSize(width: 874, height: 402), .large, false)] {
                let stage = UIWindow(windowScene: window.windowScene!)
                stage.frame = CGRect(origin: .zero, size: size)
                stage.traitOverrides.preferredContentSizeCategory = text
                if kind == "landscape" { stage.traitOverrides.verticalSizeClass = .compact }
                stage.overrideUserInterfaceStyle = dark ? .dark : .light
                stage.rootViewController = UIHostingController(rootView: PictureScreen(open: open))
                stage.isHidden = false
                try await rest(1)
                let image = UIGraphicsImageRenderer(bounds: stage.bounds).image { _ in stage.drawHierarchy(in: stage.bounds, afterScreenUpdates: true) }
                try image.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(kind).png"))
                stage.isHidden = true
                stage.rootViewController = nil
            }
        }
        mac.picture.v = payload(1, width: 1280, height: 800, scale: 1, draw)
        open.start()
        try await until("the picture") { self.open.shown != nil && self.mac.looks.v.count == 1 }
        try await picture("whole")
        open.place.pinch(4, at: CGPoint(x: 100, y: 200))
        try await picture("enlarged")
        open.place.pinch(0.01, at: .zero)
        try await tap(done("text"))
        open.text = "A made-up name"
        try await picture("text")
        try await tap(done("password"))
        open.text = "made-up"
        try await picture("password")
        try await tap(#"{"v":1,"act":"stale","taken":true}"#)
        try await picture("taken")
        mac.refuses.v = ["look": "no_answer"]
        mac.looks.v.removeFirst()(0x13, Data(#"{"message":"m","code":"no_answer"}"#.utf8))
        try await until("the trouble") { self.open.trouble != nil }
        try await picture("trouble")
        mac.refuses.v = ["look": "off"]
        open.remedied()
        try await until("the end") { self.open.page.state == .failed }
        try await picture("failed")
    }
}
