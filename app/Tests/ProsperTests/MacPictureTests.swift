import Network
import UIKit
import UniformTypeIdentifiers
import XCTest
import zlib
@testable import Prosper

/// #3521: a page as pictures, from a made-up Mac on a port with a key: the frames, what goes out and when, and what is kept. MARK is typed text.
@MainActor final class MacPictureTests: XCTestCase {
    private let clock = PageClock(), id = UUID(), saved = SavedMacs.read
    private var site: PageSite!, mac: PageMac!, plain: PageMac!, page: MacPicture!

    override func setUp() async throws {
        let key = try FakeKey()
        (site, plain) = (try PageSite(), nil)
        mac = try PageMac(site, tls: key.options())
        plain = try PageMac(site)
        for one in [mac!, plain!] { one.ops.v = #"["web_blocks","web_look"]"# }
        try await until("the fakes") { self.mac.number != 0 && self.plain.number != 0 }
        know(key)
        page = make()
    }

    override func tearDown() async throws {
        page?.close()
        SavedMacs.read = saved
        for one in [site.listener, mac.listener, plain.listener] { one.cancel() }
    }

    private func know(_ key: FakeKey?) {
        var row = Machine(name: "Mac", addresses: ["127.0.0.1"])
        row.id = id
        if let key { row.confirmed(key.hash) }
        let data = try! JSONEncoder().encode([row])
        SavedMacs.read = { data }
    }

    private func make(_ row: [String: Any] = [:]) -> MacPicture {
        MacPicture(PageBlock(row.merging(["block": "b1", "address": "https://shop.example", "way": "picture"]) { $1 })!, session: "s",
                   transport: ProsperTransport(host: "127.0.0.1", port: plain.number, securePort: mac.number, mac: .mac(id)), time: clock.time, rand: { 0.999 })
    }

    private func until(_ what: String, _ seconds: Double = 8, _ ok: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !ok() {
            if Date() > end { XCTFail("timed out waiting for: \(what)"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// As `until`, for an assertion that follows and says it better.
    private func wait(_ ok: () -> Bool) async throws {
        for _ in 0..<400 where !ok() { try await Task.sleep(nanoseconds: 5_000_000) }
    }

    /// Time for what should not come.
    private func quiet() async throws { try await Task.sleep(nanoseconds: 150_000_000) }

    private static func big(_ number: Int) -> [UInt8] { withUnsafeBytes(of: UInt32(truncatingIfNeeded: number).bigEndian) { Array($0) } }

    private static func file(_ width: Int, _ height: Int, jpeg: Bool = false) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let made = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let draw = { (c: UIGraphicsImageRendererContext) in UIColor.red.setFill(); c.fill(CGRect(x: 0, y: 0, width: width, height: height)) }
        return jpeg ? made.jpegData(withCompressionQuality: 0.8, actions: draw) : made.pngData(actions: draw)
    }
    private nonisolated static let small = MainActor.assumeIsolated { file(20, 10) }

    /// 20 x 10 dots at scale 2: 10 x 5 points.
    private func payload(_ n: Int, page: Int = 1, version: UInt8 = 1, form: UInt8 = 2, width: Int = 20, height: Int = 10, scale: Int = 2 << 16, x: Int = 0, y: Int = 0,
                         _ file: Data = small) -> Data {
        Data([version] + Self.big(n) + [form] + [width, height, scale, x, y, page].flatMap(Self.big)) + file
    }

    private func shown(_ n: Int = 1) async throws {
        mac.picture.v = payload(n)
        page.open()
        try await until("the picture") { self.page.picture?.number == UInt32(n) && self.mac.looks.v.count == 1 }
    }

    /// Taps, and the Mac says that a field has the focus.
    private func focused(_ mark: Int = 5, _ kind: String = "text") async throws {
        try await shown()
        mac.answers.v = [#"{"v":1,"act":"done","taken":true,"field":"\#(kind)","mark":\#(mark)}"#]
        XCTAssertTrue(page.tap(at: CGPoint(x: 1, y: 1), n: 1))
        try await until("the field") { self.page.field?.mark == mark }
    }

    private var acts: [[String: Any]] { mac.requests.v.filter { $0["do"] as? String == "act" } }
    private func answer(_ text: String) { mac.acts.v.removeFirst()(0x14, Data(text.utf8)) }
    private func refuse(_ code: String) -> Data { Data(#"{"message":"m","code":"\#(code)"}"#.utf8) }
    private func hangUp(_ code: String = "no_answer") { mac.looks.v.removeFirst()(0x13, refuse(code)) }

    private func isMac(_ code: PageRefusal, _ trouble: PageTrouble?) -> Bool { if case .mac(code)? = trouble { true } else { false } }

    // MARK: The frames

    /// The head is the example of remote-frames.md.
    func testTheHeadOfTheDocumentIsRead() throws {
        let head = Data([0x01, 0, 0, 0, 7, 0x02, 0, 0, 0x06, 0x20, 0, 0, 0x03, 0xd4, 0, 0x01, 0x40, 0, 0, 0, 0, 0, 0xff, 0xff, 0xff, 0xfe, 0, 0, 0, 3])
        let one = try XCTUnwrap(PagePicture(head + Self.file(1_568, 980)))
        XCTAssertEqual([Int(one.number), one.width, one.height, Int(one.page)], [7, 1_568, 980, 3])
        XCTAssertEqual(one.scale, 1.25)
        XCTAssertEqual(one.scroll, CGPoint(x: 0, y: -2))
        XCTAssertEqual(one.image()?.width, 1_568)
    }

    func testAJPEGIsReadAndDecoded() throws {
        let one = try XCTUnwrap(PagePicture(payload(1, form: 1, Self.file(20, 10, jpeg: true))))
        let image = try XCTUnwrap(one.image()), data = try XCTUnwrap(image.dataProvider?.data as Data?)
        XCTAssertEqual([image.width, image.height], [20, 10])
        XCTAssertGreaterThan(data[2], 200, "red")
        XCTAssertLessThan(data[1], 60, "green")
    }

    func testAWrongHeadIsNoPicture() {
        XCTAssertNotNil(PagePicture(payload(1)))
        XCTAssertNil(PagePicture(payload(1, version: 2)), "version")
        XCTAssertNil(PagePicture(payload(0)), "number")
        for form: UInt8 in [0, 3] { XCTAssertNil(PagePicture(payload(1, form: form)), "form \(form)") }
        XCTAssertNil(PagePicture(payload(1, scale: 0)), "scale")
        XCTAssertNil(PagePicture(payload(1, width: 0)), "no width")
        XCTAssertNil(PagePicture(payload(1, height: 0)), "no height")
        for n in [0, 29, 30] { XCTAssertNil(PagePicture(payload(1).prefix(n)), "\(n) bytes") }
    }

    func testAPictureIsNoLargerThanItMayBe() {
        XCTAssertNotNil(PagePicture(payload(1, width: 1_568, height: 10, Self.file(1_568, 10))))
        XCTAssertNil(PagePicture(payload(1, width: 1_569, height: 10, Self.file(1_569, 10))), "width")
        XCTAssertNil(PagePicture(payload(1, width: 10, height: 1_569, Self.file(10, 1_569))), "height")
    }

    func testAPictureHasNoMoreBytesThanItMayHave() {
        func file(_ size: Int) -> Data {   // filled up with a piece that no reader knows, before the end
            let rest = size - Self.small.count - 12, piece = Data("prSp".utf8) + Data(count: rest)
            let sum = piece.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count)) }
            return Self.small.prefix(Self.small.count - 12) + Self.big(rest) + piece + Self.big(Int(sum)) + Self.small.suffix(12)
        }
        XCTAssertEqual(file(PagePicture.most).count, 4_194_304)
        XCTAssertNotNil(PagePicture(payload(1, file(PagePicture.most))))
        XCTAssertNil(PagePicture(payload(1, file(PagePicture.most + 1))))
    }

    func testTheFileIsWhatTheHeadSays() throws {
        let made = NSMutableData(), out = try XCTUnwrap(CGImageDestinationCreateWithData(made, UTType.gif.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(out, try XCTUnwrap(UIImage(data: Self.small)?.cgImage), nil)
        XCTAssertTrue(CGImageDestinationFinalize(out))
        let gif = made as Data
        XCTAssertNil(PagePicture(payload(1, width: 21)), "width")
        XCTAssertNil(PagePicture(payload(1, height: 11)), "height")
        XCTAssertNil(PagePicture(payload(1, form: 1)), "a PNG as JPEG")
        XCTAssertNil(PagePicture(payload(1, Self.file(20, 10, jpeg: true))), "a JPEG as PNG")
        XCTAssertNil(PagePicture(payload(1, gif + Self.small.suffix(12))), "a GIF with the end of a PNG")
    }

    func testHalfAFileIsNoPicture() throws {
        for jpeg in [false, true] {
            let file = Self.file(600, 400, jpeg: jpeg), form: UInt8 = jpeg ? 1 : 2
            XCTAssertNil(PagePicture(payload(1, form: form, width: 600, height: 400, file.prefix(file.count / 2))), "JPEG: \(jpeg)")
            XCTAssertNotNil(PagePicture(payload(1, form: form, width: 600, height: 400, file)), "JPEG: \(jpeg)")
        }
    }

    private func same(_ frame: Data, _ text: String, line: UInt = #line) throws {
        XCTAssertEqual(frame.first, 0x39, line: line)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: frame.dropFirst(5)) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary, line: line)
    }

    /// The first and the third are the bytes of the golden samples 54 and 57.
    func testTheRequestsAreAsTheSamplesHaveThem() throws {
        try same(PictureWire.look("golden", "w-0", after: 0), #"{"v":1,"do":"look","session":"golden","block":"w-0"}"#)
        try same(PictureWire.look("golden", "w-0", after: .max), #"{"v":1,"do":"look","session":"golden","block":"w-0","after":4294967295}"#)
        func act(_ act: PageAct) throws -> Data { try PictureWire.act("golden", "w-0", n: 1, act) }
        func text(_ more: String) -> String { #"{"v":1,"do":"act","session":"golden","block":"w-0","n":1,\#(more)}"# }
        try same(act(.tap(CGPoint(x: 1, y: 1))), text(#""tap":{"x":1,"y":1}"#))
        try same(act(.scroll(CGPoint(x: 1, y: 2), by: CGVector(dx: -3, dy: 4.5))), text(#""scroll":{"x":1,"y":2,"dx":-3,"dy":4.5}"#))
        try same(act(.text("a\"b", mark: 7)), text(#""text":"a\"b","mark":7"#))
        try same(act(.give), text(#""give":true"#))
        for key in ["enter", "tab", "escape", "backspace", "left", "right", "up", "down"] {
            try same(act(.key(XCTUnwrap(PageAct.Key(rawValue: key)), mark: 7)), text(#""key":"\#(key)","mark":7"#))
        }
    }

    func testAnAnswerIsReadAsItSays() {
        func read(_ fields: [String: Any]) -> PageAnswer { PageAnswer(fields) }
        for word in ["done", "stale", "in_use_there", "later", "busy"] { XCTAssertEqual(read(["act": word]).word.rawValue, word) }
        XCTAssertEqual(read(["act": "new"]).word, .unanswered)
        XCTAssertEqual(read(["act": "stale", "taken": true]).taken, true)   // golden sample 57
        XCTAssertNil(read(["act": "later", "taken": true]).taken)
        for kind in ["text", "password", "email", "number"] {
            let field = read(["act": "done", "field": kind, "mark": 3]).field
            XCTAssertEqual([field?.kind.rawValue, field?.mark.map(String.init)], [kind, "3"])
        }
        XCTAssertNil(read(["act": "done", "field": "none", "mark": 3]).field)
        XCTAssertNil(read(["act": "stale", "field": "text", "mark": 3]).field, "stale")
        XCTAssertNil(read(["act": "done", "field": "text"]).field, "no mark")
    }

    func testTypedTextAndThePictureWriteOnlyTheirSize() throws {
        var out = ""
        let act = PageAct.text("MARK", mark: 5)
        print(act, String(reflecting: act), to: &out)
        dump(act, to: &out)
        XCTAssertFalse(out.contains("MARK"), out)
        XCTAssertTrue(out.contains("text: 4"), out)
        let one = try XCTUnwrap(PagePicture(payload(1)))
        XCTAssertEqual("\(one)", "PagePicture(bytes: \(Self.small.count))")
    }

    // MARK: Who is asked

    func testAMacWithoutTheWordIsSentNothing() async throws {
        // The second: a protocol this version does not know.
        for ops in [#"["web_blocks","web_carry"]"#, #"["web_look"],"proto":"2.0""#] {
            mac.ops.v = ops
            page.open()
            try await until("the end, or a question") { self.page.state == .failed || !self.mac.asked.v.isEmpty }
            guard case .macTooOld? = page.trouble else { return XCTFail("\(ops) \(String(describing: page.trouble))") }
            XCTAssertEqual(mac.asked.v, [])
            try await wait { self.mac.gone.v == self.mac.accepted.v }
            XCTAssertEqual(mac.gone.v, mac.accepted.v, "left open")
        }
    }

    /// Port 8771 may say what it likes.
    func testWithoutAKeyNothingIsAsked() async throws {
        know(nil)
        page.open()
        try await until("the end, or a question") { self.page.state == .failed || !(self.mac.asked.v + self.plain.asked.v).isEmpty }
        guard case .macTooOld? = page.trouble else { return XCTFail("\(String(describing: page.trouble))") }
        XCTAssertEqual([plain.accepted.v, plain.asked.v.count, mac.accepted.v], [1, 0, 0])
    }

    /// #3720. By the key: another entry of the same Mac counts, and another key that is confirmed does not.
    func testOnlyAMacWhoseKeyAPersonConfirmedIsAsked() async throws {
        let key = try XCTUnwrap(SavedMacs.find(id)?.key?.hash)
        func save(_ others: [Machine]) {
            var mine = Machine(name: "Mac", addresses: ["127.0.0.1"])
            mine.id = id
            mine.learned(key)
            let data = try! JSONEncoder().encode([mine] + others)
            SavedMacs.read = { data }
        }
        var other = Machine(name: "Other", addresses: ["127.0.0.2"])
        other.confirmed(try FakeKey().hash)
        save([other])
        page.open()
        try await until("the end, or a question") { self.page.state == .failed || !self.mac.asked.v.isEmpty }
        if case .notConfirmed? = page.trouble {} else { XCTFail("\(String(describing: page.trouble))") }
        XCTAssertEqual(mac.asked.v, [])
        other.confirmed(key)
        save([other])
        mac.picture.v = payload(1)
        page.open()
        try await wait { self.page.picture != nil }
        XCTAssertNotNil(page.picture, "the same Mac, confirmed in its other entry")
    }

    func testAWrongKeyGetsNothing() async throws {
        know(try FakeKey())
        page.open()
        try await until("the trouble") { self.page.trouble != nil }
        guard case .link(TransportError.wrongKey)? = page.trouble else { return XCTFail("\(String(describing: page.trouble))") }
        XCTAssertEqual([mac.asked.v.count, plain.accepted.v], [0, 0])
    }

    // MARK: Pictures

    func testOneLookWaitsAndTheNextComesAfterEachReply() async throws {
        mac.picture.v = payload(7, y: -4)
        page.open()
        XCTAssertEqual(page.state, .opening)
        try await wait { self.page.picture != nil && self.mac.looks.v.count == 1 }
        XCTAssertEqual(page.picture?.size, CGSize(width: 10, height: 5))
        XCTAssertEqual(page.picture?.scroll, CGPoint(x: 0, y: -4))
        XCTAssertEqual([page.picture?.scale, page.picture.map { Double($0.image.width) }], [2, 20])
        try await quiet()
        XCTAssertEqual(mac.requests.v.map { $0["after"] as? Int }, [nil, 7])
        mac.show(payload(3))
        try await until("the next") { self.page.picture?.number == 3 && self.mac.looks.v.count == 1 }
        clock.advance(20)
        mac.looks.v.removeFirst()(0x14, Data(#"{"v":1,"same":true}"#.utf8))
        try await wait { self.mac.looks.v.count == 1 }
        XCTAssertEqual(mac.looks.v.count, 1, "the look after `same`")
        XCTAssertEqual(mac.requests.v.map { $0["after"] as? Int }, [nil, 7, 3, 3])
        XCTAssertEqual(mac.requests.v.map { $0["block"] as? String }, ["b1", "b1", "b1", "b1"])
        XCTAssertEqual([mac.accepted.v, mac.gone.v], [1, 0])
    }

    func testASameThatComesAtOnceIsNotAskedAfterAtOnce() async throws {
        try await shown()
        mac.looks.v.removeFirst()(0x14, Data(#"{"v":1,"same":true}"#.utf8))
        try await quiet()
        XCTAssertEqual(mac.looks.v.count, 0)
        clock.advance(1)
        try await until("the look") { self.mac.looks.v.count == 1 }
    }

    func testAPictureThatCannotBeReadIsNotShown() async throws {
        let empty = Self.small.prefix(33) + Self.small.suffix(12)   // a head and an end
        for bad in [payload(2, version: 2), payload(2, empty), Data(count: PictureWire.longest + 1)] {
            try await shown()
            mac.show(bad)
            try await wait { self.page.trouble != nil }
            XCTAssertTrue(isMac(.unreadable, page.trouble), "\(String(describing: page.trouble))")
            XCTAssertNil(page.picture)
            XCTAssertEqual(page.state, .failed)
            XCTAssertEqual(clock.naps, 0)
            page.close()
            (mac.looks.v, page) = ([], make())
        }
    }

    func testAReplyToNothingEndsIt() async throws {
        for bad in [#"{"v":1,"act":"done","taken":true}"#, #"{"v":1}"#] {
            try await shown()
            mac.looks.v.removeFirst()(0x14, Data(bad.utf8))
            try await wait { self.page.state == .failed }
            XCTAssertEqual(page.state, .failed, bad)
            XCTAssertTrue(isMac(.unreadable, page.trouble), bad)
            XCTAssertFalse(page.isTaken)
        }
    }

    // MARK: The link

    func testTheLinkGoneThePictureStaysAndTheMacIsAskedAnew() async throws {
        try await shown()
        mac.picture.v = nil
        let before = mac.accepted.v
        hangUp()
        try await until("the trouble") { self.page.trouble != nil }
        XCTAssertTrue(isMac(.noAnswer, page.trouble))
        XCTAssertEqual(page.picture?.number, 1)
        XCTAssertEqual(page.state, .shown)
        try await until("the look") { self.mac.looks.v.count == 1 }
        XCTAssertEqual(mac.accepted.v, before + 1)
        XCTAssertNil(mac.requests.v.last?["after"])
        XCTAssertNotNil(page.trouble, "no picture yet")
        mac.show(payload(2))
        try await until("the newest") { self.page.picture?.number == 2 }
        XCTAssertNil(page.trouble)
    }

    func testTheWaitsGrowAndEnd() async throws {
        mac.refuses.v = ["look": "no_page"]
        page.open()
        // 0, 0.15 and 0.4 s are real here; then 1, 2 and 5 s by the clock.
        try await wait { self.waits.count == 4 && self.clock.naps == 1 }
        XCTAssertEqual(waits, [0, 0.15, 0.4, 1])
        clock.advance(0.9)
        try await quiet()
        XCTAssertEqual(mac.asked.v.count, 4)
        for n in 5...13 {
            clock.advance(5)
            try await until("number \(n)") { self.mac.gone.v == n && self.waits.count == min(n, 12) && (self.clock.naps == 1 || n == 13) }
        }
        try await wait { self.page.state == .failed }
        XCTAssertEqual(page.state, .failed)
        XCTAssertTrue(isMac(.noPage, page.trouble))
        XCTAssertEqual(waits, [0, 0.15, 0.4, 1, 2, 5, 5, 5, 5, 5, 5, 5])
        XCTAssertEqual(clock.naps, 0)
        mac.refuses.v = [:]
        try await shown()
    }

    /// The waits between two connections; `rand` gives all but all of each.
    private var waits: [Double] { clock.asked.filter { $0 < MacPicture.actTime }.map { ($0 * 100).rounded() / 100 } }

    /// But not with the 0 s of a first try: each connection may give a picture and end.
    func testAfterAPictureTheWaitsBeginAnew() async throws {
        mac.refuses.v = ["look": "no_page"]
        page.open()
        try await until("a wait") { self.waits.count == 4 && self.clock.naps == 1 }
        mac.refuses.v = [:]
        mac.picture.v = payload(1)
        clock.advance(1)
        try await until("the picture") { self.mac.looks.v.count == 1 }
        hangUp()
        try await wait { self.mac.looks.v.count == 1 }
        XCTAssertEqual(waits, [0, 0.15, 0.4, 1, 0.15])
    }

    func testARefusalIsNotAskedAgain() async throws {
        for code in [PageRefusal.off, .notYou, .noBlock, .badRequest, .version] {
            try await shown()
            hangUp(code.rawValue)
            try await wait { self.page.state == .failed }
            XCTAssertEqual(page.state, .failed, code.rawValue)
            XCTAssertTrue(isMac(code, page.trouble), code.rawValue)
            XCTAssertNil(page.picture, code.rawValue)
            XCTAssertEqual(clock.naps, 0, code.rawValue)
        }
    }

    func testAMacThatSaysNothingIsLeft() async throws {
        try await shown()
        clock.advance(MacPicture.lookTime)
        try await wait { self.mac.accepted.v == 2 }
        XCTAssertEqual([mac.gone.v, mac.accepted.v], [1, 2])
    }

    func testThePersonNeedNotWaitForTheNextTry() async throws {
        mac.refuses.v = ["look": "no_page"]
        page.open()
        try await until("a wait") { self.waits.count == 4 && self.clock.naps == 1 }
        (mac.refuses.v, mac.picture.v) = ([:], payload(1))
        page.open()
        try await wait { self.page.picture != nil }
        XCTAssertNotNil(page.picture)
        XCTAssertNil(page.trouble)
    }

    // MARK: The life

    func testLeaveDropsAllAndComeBackAsksAnew() async throws {
        try await focused()
        XCTAssertTrue(page.press(.tab))
        try await until("the key") { self.mac.acts.v.count == 1 && self.clock.naps == 2 }
        page.leave()
        XCTAssertFalse(page.isActing)
        XCTAssertEqual(page.word, .unanswered)
        XCTAssertNil(page.picture)
        XCTAssertNil(page.field)
        XCTAssertEqual(page.state, .away)
        try await wait { self.mac.gone.v == 1 && self.clock.naps == 0 }
        XCTAssertEqual([mac.gone.v, clock.naps], [1, 0])
        try await quiet()
        XCTAssertEqual(mac.accepted.v, 1)
        mac.looks.v = []
        page.comeBack()
        try await until("the picture") { self.page.picture != nil && self.mac.looks.v.count == 1 }
        XCTAssertEqual(mac.accepted.v, 2)
        XCTAssertEqual(mac.requests.v.filter { $0["do"] as? String == "look" }.map { $0["after"] as? Int }, [nil, 1, nil, 1])
    }

    func testCloseEndsAll() async throws {
        try await focused()
        page.close()
        XCTAssertNil(page.picture)
        XCTAssertNil(page.field)
        XCTAssertEqual(page.state, .closed)
        try await wait { self.mac.gone.v == 1 && self.clock.naps == 0 }
        XCTAssertEqual([mac.gone.v, clock.naps], [1, 0])
        page.comeBack()
        page.leave()
        XCTAssertEqual(page.state, .closed)
        try await quiet()
        XCTAssertEqual(mac.accepted.v, 1)
        XCTAssertFalse(page.give())
    }

    func testLeftWhileItDialsNothingIsAsked() async throws {
        page.open()
        page.leave()
        page.comeBack()
        page.leave()
        try await quiet()
        XCTAssertEqual(mac.asked.v, [])
        XCTAssertEqual([mac.gone.v, clock.naps], [mac.accepted.v, 0])
        XCTAssertEqual(page.state, .away)
    }

    func testLeftWhileItWaitsNothingIsAskedAgain() async throws {
        mac.refuses.v = ["look": "no_page"]
        page.open()
        try await until("a wait") { self.waits.count == 4 && self.clock.naps == 1 }
        page.leave()
        let before = mac.accepted.v
        try await wait { self.clock.naps == 0 }
        XCTAssertEqual(clock.naps, 0)
        clock.advance(10)
        try await quiet()
        XCTAssertEqual(mac.accepted.v, before)
        XCTAssertEqual(page.state, .away)
    }

    func testAPictureThatComesAsItIsLeftIsNotShown() async throws {
        mac.picture.v = payload(1, width: 1_568, height: 1_568, Self.file(1_568, 1_568))
        page.open()
        // The first thing that changes is the field, right before the picture is decoded.
        var isLeft = false
        let watch = page.objectWillChange.sink { [unowned self] in if !isLeft { isLeft = true; DispatchQueue.main.async { self.page.leave() } } }
        try await until("the picture on its way") { isLeft }
        try await quiet()
        withExtendedLifetime(watch) {}
        XCTAssertNil(page.picture)
        XCTAssertEqual(page.state, .away)
    }

    func testAForgottenOneEnds() async throws {
        try await shown()
        page.tap(at: .zero, n: 1)
        try await until("the act") { self.mac.acts.v.count == 1 && self.clock.naps == 2 }
        page = nil
        try await wait { self.mac.gone.v == 1 && self.clock.naps == 0 }
        XCTAssertEqual([mac.gone.v, clock.naps], [1, 0])
    }

    func testAForgottenOneDoesNotTryAgain() async throws {
        mac.refuses.v = ["look": "no_page"]
        page.open()
        try await until("a wait") { self.waits.count == 4 && self.clock.naps == 1 }
        page = nil
        try await wait { self.clock.naps == 0 }
        XCTAssertEqual(clock.naps, 0)
    }

    // MARK: Acts

    func testATapNamesThePictureTheFingerSaw() async throws {
        try await shown()
        mac.show(payload(2))
        try await until("the next") { self.page.picture?.number == 2 }
        XCTAssertFalse(page.tap(at: CGPoint(x: 10.5, y: 1), n: 1), "beside the page")
        XCTAssertFalse(page.tap(at: CGPoint(x: 1, y: 1), n: 0), "no picture")
        XCTAssertTrue(page.tap(at: CGPoint(x: 4, y: 2.5), n: 1))
        XCTAssertTrue(page.isActing)
        try await until("the act") { self.acts.count == 1 }
        XCTAssertEqual(acts[0]["n"] as? Int, 1)
        XCTAssertEqual(acts[0]["tap"] as? [String: Double], ["x": 4, "y": 2.5])
        XCTAssertFalse(page.tap(at: CGPoint(x: 1, y: 1), n: 2), "one at a time")
        answer(#"{"v":1,"act":"done","taken":true,"field":"password","mark":9}"#)
        try await until("the answer") { !self.page.isActing }
        XCTAssertEqual(page.field, PageField(kind: .password, mark: 9))
        XCTAssertTrue(page.isTaken)
        XCTAssertNil(page.word)
        XCTAssertEqual(acts.count, 1)
    }

    func testEachWordIsToldAndNothingIsSentAgain() async throws {
        try await shown()
        for (reply, word, taken) in [(#""stale""#, PageAnswer.Word.stale, false), (#""in_use_there""#, .inUseThere, false), (#""later""#, .later, false),
                                     (#""busy""#, .busy, false), (#""stale","taken":true"#, .stale, true)] {
            let before = acts.count
            mac.answers.v = [#"{"v":1,"act":\#(reply)}"#]
            XCTAssertTrue(page.tap(at: .zero, n: 1))
            XCTAssertNil(page.word, "the one before")
            try await until(reply) { !self.page.isActing }
            XCTAssertEqual(page.word, word, reply)
            XCTAssertEqual(page.isTaken, taken, reply)
            XCTAssertEqual(page.isStaleTaken, taken, reply)
            XCTAssertEqual(acts.count, before + 1)
        }
        mac.answers.v = [#"{"v":1,"act":"done","taken":false}"#]
        XCTAssertTrue(page.give())
        try await until("given") { !self.page.isTaken }
        XCTAssertEqual(acts.last?["give"] as? Bool, true)
        XCTAssertEqual(mac.accepted.v, 1)
        XCTAssertEqual(mac.looks.v.count, 1, "the look waits all the while")
    }

    func testARowThatIsTakenSaysSo() {
        XCTAssertTrue(make(["taken": true]).isTaken)
        XCTAssertFalse(make().isTaken)
    }

    /// The Mac's 0x13 `busy` closes nothing.
    func testARefusedSecondActLeavesTheConnection() async throws {
        try await shown()
        page.tap(at: .zero, n: 1)
        try await until("the act") { self.mac.acts.v.count == 1 }
        mac.acts.v.removeFirst()(0x13, refuse("busy"))
        try await until("the word") { self.page.word != nil || self.page.trouble != nil }
        XCTAssertEqual(page.word, .busy)
        XCTAssertNil(page.trouble)
        XCTAssertEqual([mac.accepted.v, mac.gone.v], [1, 0])
    }

    func testWhatIsScrolledDuringAnActGoesAsOneAfterIt() async throws {
        try await shown()
        XCTAssertTrue(page.scroll(by: CGVector(dx: 0, dy: 1), at: CGPoint(x: 2, y: 2)))
        try await until("the act") { self.mac.acts.v.count == 1 }
        for _ in 0..<3 { XCTAssertTrue(page.scroll(by: CGVector(dx: -2, dy: 5), at: CGPoint(x: 99, y: -3))) }
        try await quiet()
        XCTAssertEqual(acts.count, 1)
        answer(#"{"v":1,"act":"stale"}"#)
        try await wait { self.acts.count == 2 }
        XCTAssertEqual(acts.count, 2)
        guard acts.count == 2 else { return }
        XCTAssertEqual(acts[1]["scroll"] as? [String: Double], ["x": 9, "y": 0, "dx": -6, "dy": 15])
        XCTAssertEqual(page.word, .stale, "what follows by itself does not hide it")
        answer(#"{"v":1,"act":"done","taken":false}"#)
        try await until("the answer") { !self.page.isActing }
        try await quiet()
        XCTAssertEqual(acts.count, 2)
        XCTAssertNil(page.trouble)
    }

    func testAScrollIsNoFartherThanTheMacTakes() async throws {
        try await shown()
        XCTAssertFalse(page.scroll(by: .zero, at: .zero), "nothing to scroll")
        page.scroll(by: CGVector(dx: 30_000, dy: 0), at: .zero)
        page.scroll(by: CGVector(dx: 9_000, dy: -9_000), at: .zero)
        page.scroll(by: CGVector(dx: 9_000, dy: -9_000), at: .zero)
        try await until("the act") { self.mac.acts.v.count == 1 }
        answer(#"{"v":1,"act":"done","taken":false}"#)
        try await wait { self.acts.count == 2 }
        XCTAssertEqual(acts.count, 2)
        guard acts.count == 2 else { return }
        XCTAssertEqual((acts[0]["scroll"] as? [String: Double])?["dx"], 10_000)
        XCTAssertEqual(acts[1]["scroll"] as? [String: Double], ["x": 0, "y": 0, "dx": 10_000, "dy": -10_000])
        XCTAssertFalse(page.scroll(by: CGVector(dx: Double.nan, dy: 0), at: .zero))
        XCTAssertFalse(page.scroll(by: CGVector(dx: 1, dy: 0), at: CGPoint(x: 0, y: Double.infinity)))
    }

    func testAnActWithoutAReplyIsToldAndNotSentAgain() async throws {
        try await focused()
        page.type("MARK")
        page.scroll(by: CGVector(dx: 0, dy: 5), at: .zero)
        try await until("the act") { self.mac.acts.v.count == 1 }
        mac.looks.v = []
        mac.picture.v = payload(2)
        clock.advance(MacPicture.actTime)
        try await wait { self.page.word == .unanswered }
        XCTAssertEqual(page.word, .unanswered)
        XCTAssertFalse(page.isActing)
        XCTAssertNil(page.field)
        XCTAssertFalse(page.type("MARK"))
        try await until("the newest picture") { self.page.picture?.number == 2 }
        try await quiet()
        XCTAssertEqual(acts.count, 2)
        XCTAssertEqual(mac.accepted.v, 2)
        XCTAssertEqual(page.word, .unanswered)
    }

    /// A place outside a page that got smaller: the Mac closes, and the page is still there.
    func testAnActThatIsRefusedDoesNotEndThePage() async throws {
        try await shown()
        page.tap(at: .zero, n: 1)
        try await until("the act") { self.mac.acts.v.count == 1 }
        (mac.looks.v, mac.picture.v) = ([], payload(2))
        mac.acts.v.removeFirst()(0x13, refuse("bad_request"))
        try await wait { self.page.picture?.number == 2 }
        XCTAssertEqual(page.picture?.number, 2)
        XCTAssertEqual(page.word, .unanswered)
        XCTAssertEqual(acts.count, 1)
    }

    // MARK: Where text goes (T1)

    func testTextGoesWithTheMarkOfTheNewestAnswer() async throws {
        try await shown()
        XCTAssertFalse(page.type("MARK"), "no field yet")
        XCTAssertFalse(page.press(.enter), "no field yet")
        try await focused(5)
        for n in 1...2 {   // a text does not end the mark
            mac.answers.v = [#"{"v":1,"act":"done","taken":true}"#]
            XCTAssertTrue(page.type("MARK"))
            try await until("the answer") { !self.page.isActing }
            XCTAssertEqual(acts.last?["text"] as? String, "MARK")
            XCTAssertEqual(acts.last?["mark"] as? Int, 5)
            XCTAssertEqual(acts.count, n + 1)
        }
        XCTAssertFalse(page.type(""))
        XCTAssertFalse(page.type(String(repeating: "é", count: 8_193)))
        XCTAssertEqual(acts.count, 3)
    }

    func testAfterTabOrEnterNothingIsTypedBeforeTheAnswer() async throws {
        try await focused(5)
        for (key, mark) in [(PageAct.Key.tab, 5), (.enter, 6)] {
            XCTAssertTrue(page.press(key))
            XCTAssertEqual(page.field, PageField(kind: .text, mark: nil))
            XCTAssertFalse(page.type("MARK"))
            try await until("the key") { self.mac.acts.v.count == 1 }
            XCTAssertEqual(acts.last?["key"] as? String, key.rawValue)
            XCTAssertEqual(acts.last?["mark"] as? Int, mark)
            answer(#"{"v":1,"act":"done","taken":true,"field":"text","mark":\#(mark + 1)}"#)
            try await until("the next mark") { self.page.field?.mark == mark + 1 }
        }
        mac.answers.v = [#"{"v":1,"act":"done","taken":true}"#]
        XCTAssertTrue(page.type("MARK"))
        try await until("the text") { self.acts.last?["text"] != nil }
        XCTAssertEqual(acts.last?["mark"] as? Int, 7)
        XCTAssertEqual(acts.filter { $0["text"] != nil }.count, 1)
    }

    /// The mark is gone even where the Mac forgets to say what has the focus.
    func testATapEndsTheMark() async throws {
        try await focused(5)
        page.tap(at: .zero, n: 1)
        XCTAssertNil(page.field?.mark)
        try await until("the act") { self.mac.acts.v.count == 1 }
        answer(#"{"v":1,"act":"later"}"#)
        try await until("the answer") { !self.page.isActing }
        XCTAssertNil(page.field)
        XCTAssertFalse(page.type("MARK"))
    }

    func testAfterNoneOrStaleNothingIsTyped() async throws {
        for (reply, types) in [(#""done","taken":true,"field":"none""#, false), (#""stale""#, false), (#""stale""#, true), (#""new""#, true)] {
            try await focused(5)
            let before = acts.count
            mac.answers.v = [#"{"v":1,"act":\#(reply)}"#]
            XCTAssertTrue(types ? page.type("a") : page.press(.tab))
            try await until("the answer") { !self.page.isActing }
            XCTAssertNil(page.field, reply)
            XCTAssertFalse(page.type("MARK"), reply)
            XCTAssertEqual(acts.count, before + 1)
            page.close()
            (mac.looks.v, page) = ([], make())
        }
    }

    func testAnotherPageEndsTheMark() async throws {
        try await focused(5)
        mac.show(payload(2))
        try await until("the next picture") { self.page.picture?.number == 2 }
        XCTAssertEqual(page.field?.mark, 5, "the same page")
        try await until("the look") { self.mac.looks.v.count == 1 }
        mac.show(payload(3, page: 2))
        try await until("the next page") { self.page.picture?.number == 3 }
        XCTAssertNil(page.field)
        XCTAssertFalse(page.type("MARK"))
        XCTAssertEqual(acts.count, 1)
    }

    /// A scroll that was meant for the page before.
    func testAnotherPageEndsWhatWasScrolled() async throws {
        try await shown()
        page.tap(at: .zero, n: 1)
        page.scroll(by: CGVector(dx: 0, dy: 5), at: .zero)
        try await until("the act") { self.mac.acts.v.count == 1 }
        mac.show(payload(2, page: 2))
        try await until("the next page") { self.page.picture?.number == 2 }
        answer(#"{"v":1,"act":"done","taken":true,"field":"none"}"#)
        try await quiet()
        XCTAssertEqual(acts.count, 1)
    }

    func testTheLinkGoneEndsTheMark() async throws {
        try await focused(5)
        hangUp()
        try await until("the trouble") { self.page.trouble != nil }
        XCTAssertNil(page.field)
        try await until("the picture") { self.page.trouble == nil }
        XCTAssertFalse(page.type("MARK"))
    }

    // MARK: What is kept

    /// By the source: nothing here writes, logs, or gives the system something to cache.
    func testNothingHereKeepsAPictureOrAText() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/WebPage")
        for name in ["PictureWire.swift", "MacPicture.swift"] {
            let text = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
            for word in ["Logger", "os_log", "NSLog", "print(", "UserDefaults", "FileManager", ".write(", "UIImage", "URLSession", "URLCache", "URLRequest", "NSCache", "UIPasteboard"] {
                XCTAssertFalse(text.contains(word), "\(name): \(word)")
            }
        }
    }
}
