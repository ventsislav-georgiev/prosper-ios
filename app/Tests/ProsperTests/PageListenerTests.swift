import CryptoKit
import Network
import XCTest
@testable import Prosper

/// #3517: the frames, and the page's port on this phone: who is let in, and that bytes arrive whole or as a reset. Every port is a free one.
@MainActor final class PageListenerTests: XCTestCase {
    private let clock = PageClock(), cookie = "0123456789abcdef0123456789abcdef"
    private var site: PageSite!, mac: PageMac!, port: UInt16 = 0
    private var listener: PageListener!
    private var troubles: [PageTrouble?] = []
    private var losses = 0

    override func setUp() async throws {
        site = try PageSite()
        mac = try PageMac(site)
        try await until("the fakes") { self.site.number != 0 && self.mac.number != 0 }
        port = PageSocket.free()
        mac.page.v = port
        mac.address.v = "http://127.0.0.1:\(port)/"
    }

    override func tearDown() async throws {
        await listener?.close()
        site.listener.cancel()
        mac.listener.cancel()
    }

    private func until(_ what: String, _ seconds: Double = 8, _ ok: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !ok() {
            if Date() > end { XCTFail("timed out waiting for: \(what)"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func transport(_ port: UInt16? = nil) -> ProsperTransport { ProsperTransport(host: "127.0.0.1", port: port ?? mac.number) }

    private func address(_ text: String, _ port: Int) -> PageAddress? { PageAddress(["address": text, "host": "127.0.0.1", "port": port]) }

    private func make(_ host: String = "127.0.0.1") throws -> PageListener {
        let t = transport()
        let l = try PageListener(XCTUnwrap(address("http://\(host):\(port)/", Int(port))), block: "b1", session: "s", cookie: cookie, time: clock.time) { try await t.link().conn }
        l.onTrouble = { [unowned self] in troubles.append($0) }
        l.onLost = { [unowned self] in losses += 1 }
        return l
    }

    private func start() async throws {
        listener = try make()
        try await listener.start()
    }

    private func get(_ path: String, _ more: String = "") -> String { "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nCookie: prosper-page=\(cookie)\r\n\(more)\r\n" }

    // MARK: The frames

    func testTheListIsReadAndOnlyAskedWithItsWord() async throws {
        mac.blocks.v = #"[{"block":"b1","title":"Review\u202e","address":"http://127.0.0.1:1","way":"page","state":"page","strict":true,"mine":false,"taken":true},{"block":"b2","way":"later","state":"later"},{"title":"x"}]"#
        let rows = try await transport().pages(of: "s")
        XCTAssertEqual(rows.map(\.id), ["b1", "b2"])
        XCTAssertEqual([rows[0].title, rows[0].address], ["Review", "http://127.0.0.1:1"])
        XCTAssertEqual([rows[0].isStrict, rows[0].isMine, rows[0].isTaken], [true, false, true])
        XCTAssertEqual(rows.map(\.way), [.page, .none])
        mac.ops.v = #"["web_carry"]"#
        do { _ = try await transport().pages(of: "s"); XCTFail("asked") } catch PageTrouble.macTooOld {}
        mac.ops.v = #"["web_blocks"]"#
        do { _ = try await transport().page("b1", of: "s"); XCTFail("asked") } catch PageTrouble.macTooOld {}
        XCTAssertEqual(mac.asked.v, ["list"])
    }

    func testEachCodeOfARefusalIsTold() async throws {
        for code in PageRefusal.allCases where code != .unreadable {
            mac.refuses.v = ["open": code == .other ? "later" : code.rawValue]
            do { _ = try await transport().page("b1", of: "s"); XCTFail("opened") } catch PageTrouble.mac(let why) { XCTAssertEqual(why, code) }
        }
        XCTAssertThrowsError(try PageWire.reply((0x14, Data(#"{"v":2}"#.utf8))))
        XCTAssertThrowsError(try PageWire.request("list", String(repeating: "x", count: PageWire.piece)))
    }

    /// K5
    func testOnlyAnAddressOfThisPhonesOwnPortIsTaken() async throws {
        for text in ["http://127.0.0.1:\(port)/a?key=MARK#k", "http://localhost:\(port)", "http://[::1]:\(port)/"] { XCTAssertNotNil(address(text, Int(port)), text) }
        XCTAssertEqual(address("http://127.0.0.1/", 80)?.port, 80)
        for text in ["https://127.0.0.1:\(port)/", "prosper://127.0.0.1:\(port)/", "http://example.com:\(port)/", "http://127.0.0.2:\(port)/", "http://127.0.0.1.example.com:\(port)/",
                     "http://127.0.0.1@example.com:\(port)/", "http://a@127.0.0.1:\(port)/", "http://a:b@127.0.0.1:\(port)/", "http://:b@127.0.0.1:\(port)/", "http://127.0.0.1:1/",
                     "http://127.0.0.1/", "http:/127.0.0.1:\(port)/", "file:///etc", "", "http://127.0.0.1:\(port)/a b"] {
            XCTAssertNil(address(text, Int(port)), text)
        }
        mac.address.v = "http://example.com:\(port)/"
        do { _ = try await transport().page("b1", of: "s"); XCTFail("taken") } catch PageTrouble.badAddress {}
        let key = try XCTUnwrap(address("http://127.0.0.1:\(port)/p?key=MARK#k", Int(port)))
        XCTAssertFalse("\(key) \(String(reflecting: key)) \(PageTrouble.badAddress)".contains("MARK"))
    }

    /// The Mac's key: another one gets nothing, and port 8771 is not tried.
    func testAWrongKeyEndsIt() async throws {
        let right = try FakeKey(), id = UUID(), saved = SavedMacs.read
        defer { SavedMacs.read = saved }
        var row = Machine(name: "Mac", addresses: ["127.0.0.1"])
        row.id = id
        row.learned(right.hash)
        let data = try JSONEncoder().encode([row])
        SavedMacs.read = { data }
        for (key, isRight) in [(right, true), (try FakeKey(), false)] {
            let secure = try PageMac(site, tls: key.options())
            defer { secure.listener.cancel() }
            try await until("the secure port") { secure.number != 0 }
            (secure.page.v, secure.address.v) = (port, mac.address.v)
            let t = ProsperTransport(host: "127.0.0.1", port: mac.number, securePort: secure.number, mac: .mac(id))
            let l = try PageListener(XCTUnwrap(address(mac.address.v, Int(port))), block: "b1", session: "s", cookie: cookie, time: clock.time) { try await t.link().conn }
            l.onTrouble = { [unowned self] in troubles.append($0) }
            try await l.start()
            let c = PageClient(port)
            c.send(get("/"))
            try await until("an answer or its end") { c.text.hasSuffix("ok") || c.end != nil }
            XCTAssertEqual(c.text.hasSuffix("ok"), isRight)
            if isRight { _ = try await t.page("b1", of: "s") } else {
                XCTAssertEqual(c.end, .reset)
                guard case .link(TransportError.wrongKey)? = troubles.last! else { XCTFail("\(troubles)"); return }
                do { _ = try await t.page("b1", of: "s"); XCTFail("asked") } catch TransportError.wrongKey {}
                XCTAssertEqual(secure.asked.v, [])
            }
            await l.close()
        }
        XCTAssertEqual(mac.accepted.v, 0)
    }

    // MARK: The port (K2)

    func testThePortIsOursAlone() async throws {
        try await start()
        XCTAssertEqual(listener.listeners.map(\.parameters.allowLocalEndpointReuse), [true, true], "only a real iPhone refuses the second without it")
        for host in ["127.0.0.1", "::1"] {
            for reuse in [false, true] { XCTAssertFalse(PageSocket(port, host: host, reuse: reuse).isBound, "\(host) \(reuse)") }
        }
        let wide = PageSocket(port, host: "*", reuse: true)
        for _ in 0..<5 {
            let c = PageClient(port)
            c.send(get("/"))
            try await until("an answer") { c.text.hasSuffix("ok") }
        }
        XCTAssertEqual(wide.taken(), 0)
        await listener.close()
        XCTAssertTrue(PageSocket(port, reuse: true).isBound)
    }

    func testAPortThatIsTakenOpensNothing() async throws {
        for host in ["127.0.0.1", "::1"] {
            let other = PageSocket(port, host: host)
            XCTAssertTrue(other.isBound)
            let l = try make()
            do { try await l.start(); XCTFail("started beside \(host)") } catch PageTrouble.portTaken {}
            other.close()
            // The one it had is free again.
            XCTAssertTrue(PageSocket(port, host: host == "::1" ? "127.0.0.1" : "::1").isBound)
        }
        try await start()
    }

    func testVerdict() {
        typealias L = PageListener
        XCTAssertEqual(L.verdict(v4: .ready, v6: .ready, host: "localhost"), .ready)
        XCTAssertEqual(L.verdict(v4: .ready, v6: .taken, host: "127.0.0.1"), .taken)
        XCTAssertEqual(L.verdict(v4: .taken, v6: .unavailable, host: "localhost"), .taken)
        XCTAssertEqual(L.verdict(v4: .ready, v6: .unavailable, host: "localhost"), .ready, "no ::1 on this phone")
        XCTAssertEqual(L.verdict(v4: .ready, v6: .unavailable, host: "[::1]"), .unavailable)
        XCTAssertEqual(L.verdict(v4: .unavailable, v6: .ready, host: "localhost"), .unavailable)
    }

    func testAPageThatNeedsTheMissingAddressDoesNotOpen() async throws {
        for (host, opens) in [("[::1]", false), ("localhost", true)] {
            let l = try make(host)
            l.changed(.failed(.posix(.EADDRNOTAVAIL)), 1)
            do { try await l.start(); XCTAssertTrue(opens, host) } catch PageTrouble.noPort { XCTAssertFalse(opens, host) }
            await l.close()
        }
    }

    func testBothAddressesAreCarried() async throws {
        try await start()
        let c = PageClient(port, v6: true)
        c.send(get("/six"))
        try await until("an answer") { c.text.hasSuffix("ok") }
        XCTAssertEqual(site.paths, ["/six"])
    }

    // MARK: The cookie (K4)

    func testWithoutTheCookieNothingIsDialled() async throws {
        try await start()
        let host = "Host: 127.0.0.1:\(port)\r\nOrigin: http://evil.example\r\n"
        for (i, head) in ["GET / HTTP/1.1\r\n\(host)\r\n",
                     "GET / HTTP/1.1\r\n\(host)Cookie: prosper-page=\(cookie.uppercased())\r\n\r\n",
                     "GET / HTTP/1.1\r\n\(host)Cookie: prosper-page=\(cookie)0\r\n\r\n",
                     "GET / HTTP/1.1\r\n\(host)Cookie: prosper-page=\(cookie.dropLast())\r\n\r\n",
                     "GET / HTTP/1.1\r\n\(host)Cookie: xprosper-page=\(cookie)\r\n\r\n",
                     "GET /?prosper-page=\(cookie) HTTP/1.1\r\n\(host)X: Cookie: prosper-page=\(cookie)\r\n\r\n",
                     "POST / HTTP/1.1\r\n\(host)Content-Length: 5\r\n\r\nhello"].enumerated() {
            let c = PageClient(port)
            c.send(head)
            try await until("403") { c.end != nil }
            XCTAssertTrue(c.text.hasPrefix("HTTP/1.1 403 "), "\(i): \(c.text.prefix(60))")
            XCTAssertFalse(c.text.lowercased().contains("access-control"))
            XCTAssertEqual(c.end, .whole)
        }
        XCTAssertEqual(mac.accepted.v, 0)
        XCTAssertNotEqual(PageGate.newCookie(), PageGate.newCookie())
        XCTAssertEqual(PageGate.newCookie().count, 32)
    }

    func testTheCookieStaysHereAndTheRestGoesOn() async throws {
        try await start()
        let c = PageClient(port)
        c.send(get("/one", "X-Key: k\r\n"))
        try await until("the first") { c.text.hasSuffix("ok") }
        // The second on the same connection, in two parts, with a cookie of the page's own.
        let second = "GET /two HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\ncookie: a=1; prosper-page=\(cookie); b=2\r\nOrigin: http://127.0.0.1:\(port)\r\n\r\n"
        c.send(String(second.prefix(60)))
        try await Task.sleep(nanoseconds: 50_000_000)
        c.send(String(second.dropFirst(60)))
        try await until("the second") { self.site.paths == ["/one", "/two"] }
        XCTAssertEqual(mac.accepted.v, 1)
        XCTAssertEqual(site.requests.v[0].head, "GET /one HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nX-Key: k")
        XCTAssertEqual(site.requests.v[1].head, "GET /two HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\ncookie: a=1; b=2\r\nOrigin: http://127.0.0.1:\(port)")
        // And one without it there ends the connection.
        c.send("GET /three HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
        try await until("403") { c.end != nil }
        XCTAssertTrue(c.text.contains("HTTP/1.1 403 "))
        XCTAssertEqual(site.paths, ["/one", "/two"])
    }

    func testTheGateReadsARequestInOneWayOnly() throws {
        func gate(_ text: String) throws -> String {
            var g = PageGate(cookie: cookie)
            return String(decoding: try g.take(Data(text.utf8)), as: UTF8.self)
        }
        let c = "Cookie: prosper-page=\(cookie)\r\n"
        XCTAssertEqual(try gate("GET / HTTP/1.1\r\n\(c)Upgrade: websocket\r\n\r\n\u{1}\u{2}no head"), "GET / HTTP/1.1\r\nUpgrade: websocket\r\n\r\n\u{1}\u{2}no head")
        XCTAssertEqual(try gate("POST / HTTP/1.1\r\nContent-Length: 3\r\n\(c)\r\nabcGET / HTTP/1.1\r\n\(c)\r\n"), "POST / HTTP/1.1\r\nContent-Length: 3\r\n\r\nabcGET / HTTP/1.1\r\n\r\n")
        XCTAssertEqual(try gate("GET / HTTP/1.1\r\n\(c)"), "")
        for bad in ["GET / HTTP/1.1\r\n\(c)Transfer-Encoding: chunked\r\n\r\n", "GET / HTTP/1.1\r\n\(c)Content-Length: 1\r\nContent-Length: 2\r\n\r\n",
                    "GET / HTTP/1.1\r\n\(c)Content-Length: x\r\n\r\n", "GET / HTTP/1.1\r\n\(c)A: b\n\r\n\r\n", "GET / HTTP/1.1\r\n\(c) folded\r\n\r\n",
                    "GET / HTTP/1.1\r\n\(c)A: " + String(repeating: "x", count: PageGate.longestHead)] {
            XCTAssertThrowsError(try gate(bad), String(bad.suffix(40)))
        }
    }

    func testASilentConnectionGoesAndTheOldestMakesRoom() async throws {
        try await start()
        var silent: [PageClient] = []
        for _ in 0..<PageListener.mostWaiting { silent.append(PageClient(port)) }
        try await until("all there") { silent.allSatisfy { $0.conn.state == .ready } }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(silent.allSatisfy { $0.end == nil })
        let c = PageClient(port)
        c.send(get("/"))
        try await until("the page's own") { c.text.hasSuffix("ok") }
        XCTAssertEqual(silent.filter { $0.end != nil }.count, 1)
        clock.advance(PageListener.headTime + 1)
        try await until("the silent ones gone") { silent.allSatisfy { $0.end != nil } }
        XCTAssertNil(c.end)
    }

    // MARK: The bytes

    func testAPostOf3MiBArrivesWholeInPieces() async throws {
        try await start()
        let body = Data((0..<(3 << 20)).map { _ in UInt8.random(in: 0...255) })
        site.answers.v["/post"] = { r, c in PageSite.say(SHA256.hash(data: r.body).description, on: c) }
        let c = PageClient(port)
        c.send(Data("POST /post HTTP/1.1\r\nCookie: prosper-page=\(cookie)\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body)
        try await until("the hash", 20) { c.text.hasSuffix(SHA256.hash(data: body).description) }
        // A head that came in two parts goes on together with what came behind it: more than one piece holds.
        let head = "POST /post HTTP/1.1\r\nCookie: prosper-page=\(cookie)\r\nA: \(String(repeating: "x", count: 15_000))\r\nContent-Length: \(body.count)\r\n\r\n", before = c.got.count
        c.send(String(head.dropLast(3)))
        try await Task.sleep(nanoseconds: 100_000_000)
        c.send(Data(head.suffix(3).utf8) + body)
        try await until("the hash", 20) { c.got.count > before && c.text.hasSuffix(SHA256.hash(data: body).description) }
        XCTAssertEqual(mac.carried.v.count, 1)
        XCTAssertLessThanOrEqual(mac.carried.v[0].map(\.size).max()!, PageWire.piece)
    }

    /// One 0x10 at most before the answer: a second closes the connection at the Mac.
    func testOnePieceGoesBeforeTheAnswer() async throws {
        mac.holds.v = true
        try await start()
        let c = PageClient(port), long = String(repeating: "x", count: 15_000)
        // The head in two parts: what comes with the second is more than one piece.
        let all = Data("POST /post HTTP/1.1\r\nA: \(long)\r\nCookie: prosper-page=\(cookie)\r\nContent-Length: 200000\r\n\r\n".utf8) + Data(count: 200_000)
        c.send(all.prefix(10_000))
        try await Task.sleep(nanoseconds: 100_000_000)
        c.send(all.dropFirst(10_000))
        try await until("the carry") { !self.mac.held.v.isEmpty }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(mac.carried.v[0].map(\.type), [0x10])
        XCTAssertTrue((1...PageWire.piece).contains(mac.carried.v[0][0].size))   // one read may give less than a whole piece
        mac.held.v[0]()
        try await until("the answer") { c.text.hasSuffix("ok") }
        XCTAssertEqual(site.requests.v[0].body.count, 200_000)
    }

    func testAStreamComesPieceByPiece() async throws {
        try await start()
        let to = Box<NWConnection?>(nil)
        site.answers.v["/stream"] = { _, c in to.v = c }
        let c = PageClient(port)
        c.send(get("/stream"))
        try await until("the request") { to.v != nil }
        for i in 0..<4 {
            to.v!.send(content: Data("piece \(i);".utf8), completion: .idempotent)
            try await until("piece \(i)") { c.text.hasSuffix("piece \(i);") }
        }
        XCTAssertNil(c.end)
    }

    /// Silence ends nothing.
    func testAnAnswerMayTakeAsLongAsItLikes() async throws {
        try await start()
        let to = Box<NWConnection?>(nil)
        site.answers.v["/poll"] = { _, c in to.v = c }
        let c = PageClient(port)
        c.send(get("/poll"))
        try await until("the request") { to.v != nil }
        for _ in 0..<10 {
            clock.advance(25)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        PageSite.say("late", on: to.v!)
        try await until("the answer") { c.text.hasSuffix("late") }
    }

    /// Nothing more is read from the Mac while the page does not take what came, and after 60 s it is cut.
    func testAPageThatReadsNothingHoldsThePiecesBack() async throws {
        try await start()
        site.answers.v["/much"] = { _, c in c.send(content: Data(count: 64 << 20), completion: .idempotent) }
        let c = PageClient(port, reads: false)
        c.send(get("/much"))
        try await until("some of it") { self.mac.sent.v > 4 }
        var last = -1
        while last != mac.sent.v { last = mac.sent.v; try await Task.sleep(nanoseconds: 400_000_000) }
        XCTAssertLessThan(last, 600)   // of 1024 or more; the system's own buffers hold some MB
        clock.advance(PageListener.stuckAfter + 1)
        c.read()
        try await until("the cut") { c.end != nil }
        XCTAssertEqual(c.end, .reset)
    }

    func testAHalfCloseLeavesTheAnswer() async throws {
        try await start()
        let to = Box<NWConnection?>(nil)
        site.answers.v["/half"] = { _, c in to.v = c }
        let c = PageClient(port)
        c.send(get("/half"))
        try await until("the request") { to.v != nil }
        c.finish()
        try await until("the end at the server") { self.site.ends.v == 1 }
        XCTAssertEqual(mac.carried.v[0].map(\.type), [0x10, 0x3a])
        XCTAssertNil(c.end)
        to.v!.send(content: Data("all of it".utf8), contentContext: .finalMessage, isComplete: true, completion: .idempotent)
        try await until("the end") { c.end != nil }
        XCTAssertEqual(c.text, "all of it")
        XCTAssertEqual(c.end, .whole)
    }

    /// An answer without a length: only how the connection ends tells that it is not whole.
    func testACutAnswerIsAReset() async throws {
        try await start()
        for isMacs in [false, true] {
            let to = Box<NWConnection?>(nil)
            site.answers.v["/cut"] = { _, c in to.v = c; c.send(content: Data("HTTP/1.1 200 OK\r\n\r\nhalf".utf8), completion: .idempotent) }
            let c = PageClient(port)
            c.send(get("/cut"))
            try await until("the half") { c.text.hasSuffix("half") }
            if isMacs { mac.links.v.last!.cancel() } else { to.v!.forceCancel() }   // a plain end of the link; a reset of the server
            try await until("the cut") { c.end != nil }
            XCTAssertEqual(c.end, .reset, "the Mac's own: \(isMacs)")
        }
    }

    func testAFrameThatMustNotComeCutsIt() async throws {
        for frame in [FrameCodec.encode(0x10, Data(count: PageWire.piece + 1)), FrameCodec.encode(0x3a, Data([1])), FrameCodec.encode(0x14, Data("{}".utf8))] {
            mac.behind.v = frame
            listener = try make()
            try await listener.start()
            let c = PageClient(port)
            c.send(get("/"))
            try await until("the cut") { c.end != nil }
            XCTAssertEqual(c.end, .reset, "\(frame.first!)")
            XCTAssertEqual(c.got.count, 0)
            await listener.close()
        }
    }

    // MARK: Limits, and the link

    private func hold(_ n: Int) async throws -> (clients: [PageClient], at: Box<[NWConnection]>) {
        let at = Box<[NWConnection]>([])
        site.answers.v["/hold"] = { _, c in at.v.append(c) }
        let clients = (0..<n).map { _ in PageClient(port) }
        clients.forEach { $0.send(get("/hold")) }
        try await until("\(n) held") { at.v.count == n }
        return (clients, at)
    }

    func testThe17thWaitsForAPlace() async throws {
        try await start()
        let (_, at) = try await hold(16)
        let c = PageClient(port), late = PageClient(port)
        c.send(get("/17"))
        try await Task.sleep(nanoseconds: 100_000_000)
        late.send(get("/18"))
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(mac.carried.v.count, 16)
        XCTAssertNil(c.end)
        at.v[3].forceCancel()
        try await until("its turn") { c.text.hasSuffix("ok") }
        XCTAssertNil(late.end)
        clock.advance(PageListener.longestWait + 1)
        try await until("its end") { late.end != nil }
        XCTAssertEqual(late.end, .reset)
        XCTAssertEqual(mac.carried.v.count, 17)
    }

    /// The Mac's own count can be a little behind.
    func testAFullMacIsAskedAgain() async throws {
        try await start()
        mac.refuses.v = ["carry": "full"]
        mac.heard.v = { [mac] _ in if mac!.asked.v.count == 2 { mac!.refuses.v = [:] } }
        let c = PageClient(port)
        c.send(get("/"))
        try await until("an answer") { c.text.hasSuffix("ok") }
        XCTAssertEqual(mac.asked.v, ["carry", "carry"])
        XCTAssertEqual(site.paths, ["/"])
        mac.heard.v = { [clock] _ in clock.jump(PageListener.longestWait + 1) }
        mac.refuses.v = ["carry": "full"]
        let d = PageClient(port)
        d.send(get("/"))
        try await until("the end") { d.end != nil }
        XCTAssertEqual("\(troubles)", "\([nil, PageTrouble.mac(.full)] as [PageTrouble?])")
    }

    func testAMovedPageIsToldAndOnlyThatOneIsCut() async throws {
        try await start()
        let (held, _) = try await hold(1)
        mac.page.v = port &+ 1
        let c = PageClient(port)
        c.send(get("/"))
        try await until("the cut") { c.end != nil }
        XCTAssertEqual(c.end, .reset)
        XCTAssertEqual("\(troubles)", "\([nil, PageTrouble.mac(.moved)] as [PageTrouble?])")
        XCTAssertNil(held[0].end)
    }

    func testWhenTheLinkGoesAllFailAtOnce() async throws {
        let t = transport(), isGone = Box(false)
        listener = try PageListener(XCTUnwrap(address(mac.address.v, Int(port))), block: "b1", session: "s", cookie: cookie, time: clock.time) {
            if isGone.v { throw TransportError.hostUnreachable("timed out") }
            return try await t.link().conn
        }
        listener.onTrouble = { [unowned self] in troubles.append($0) }
        try await listener.start()
        let (held, _) = try await hold(3)
        isGone.v = true
        let c = PageClient(port)
        c.send(get("/"))
        try await until("the end of all") { c.end != nil && held.allSatisfy { $0.end != nil } }
        XCTAssertEqual(held.map(\.end), [.reset, .reset, .reset])
        guard case .link(TransportError.hostUnreachable)? = troubles.last! else { XCTFail("\(troubles)"); return }
        isGone.v = false
        let d = PageClient(port)
        d.send(get("/"))
        try await until("the next one") { d.text.hasSuffix("ok") }
        XCTAssertNil(troubles.last!)
    }

    func testALinkThatBreaksUnderAnAnswerCutsAll() async throws {
        let saved = PageListener.isLinkGone
        defer { PageListener.isLinkGone = saved }
        PageListener.isLinkGone = { _ in true }   // no test can make the system give up on a link of this Mac
        try await start()
        let (held, _) = try await hold(3)
        mac.links.v[1].forceCancel()
        try await until("the end of all") { held.allSatisfy { $0.end == .reset } }
        guard case .link? = troubles.last! else { XCTFail("\(troubles)"); return }
    }

    /// Cut while the Mac is dialled: no request goes out any more.
    func testACutWhileItDialsSendsNothing() async throws {
        let t = transport(), gate = Box<CheckedContinuation<Void, Never>?>(nil), link = Box<NWConnection?>(nil)
        listener = try PageListener(XCTUnwrap(address(mac.address.v, Int(port))), block: "b1", session: "s", cookie: cookie, time: clock.time) {
            link.v = try await t.link().conn
            await withCheckedContinuation { gate.v = $0 }
            return link.v!
        }
        try await listener.start()
        let c = PageClient(port)
        c.send(get("/"))
        try await until("the dial") { gate.v != nil }
        listener.refuse()
        gate.v!.resume()
        try await until("the link closed") { link.v!.state == .cancelled }
        XCTAssertEqual(mac.asked.v, [])
        XCTAssertEqual(c.end, .reset)
    }

    /// #3695: a request without an answer is waited for, on a connection used before too and while it is dialled; 2 s at most. An idle one is not.
    func testTheLastAnswersAreWaitedForButNotLong() async throws {
        func wait() async -> Double { let from = Date(); await listener.answered(); return Date().timeIntervalSince(from) }
        let at = Box<NWConnection?>(nil)
        site.answers.v["/late"] = { _, c in at.v = c }
        try await start()
        let c = PageClient(port)
        c.send(get("/"))
        try await until("an answer") { c.text.hasSuffix("ok") }
        let idle = await wait()
        XCTAssertTrue((0.4...0.9).contains(idle), "idle \(idle)")
        c.send(get("/late"))
        try await until("the second request") { at.v != nil }
        let never = await wait()
        XCTAssertTrue((1.9...2.9).contains(never), "never \(never)")
        Task { try await Task.sleep(nanoseconds: 700_000_000); PageSite.say("late", on: at.v!) }
        let late = await wait()
        XCTAssertTrue(c.text.hasSuffix("late"))
        XCTAssertTrue((0.9...1.6).contains(late), "late \(late)")
        mac.holds.v = true
        let d = PageClient(port)
        d.send(get("/"))
        try await until("the dial") { !mac.held.v.isEmpty }
        let dialled = await wait()
        XCTAssertTrue((1.9...2.9).contains(dialled), "dialled \(dialled)")
    }

    /// Another app that keeps knocking does not keep the port open for good.
    func testTheQuietHasAnEnd() async throws {
        try await start()
        listener.refuse()
        let knocks = Task { @MainActor in while !Task.isCancelled { _ = PageClient(port); try await Task.sleep(nanoseconds: 100_000_000) } }
        defer { knocks.cancel() }
        let from = Date()
        await listener.quiet()
        XCTAssertTrue((4.5...9).contains(Date().timeIntervalSince(from)))
    }

    func testOnlyAnErrorOfTheLinkItselfCutsAll() {
        for code in [POSIXErrorCode.ETIMEDOUT, .ENETDOWN, .ENETUNREACH, .EHOSTUNREACH, .ECONNABORTED] { XCTAssertTrue(PageListener.isLinkGone(NWError.posix(code))) }
        for code in [POSIXErrorCode.ECONNRESET, .ECANCELED, .EPIPE] { XCTAssertFalse(PageListener.isLinkGone(NWError.posix(code))) }
        XCTAssertFalse(PageListener.isLinkGone(TransportError.protocolError("")))
    }

    func testThePortIsToldLost() async throws {
        try await start()
        listener.changed(.failed(.posix(.ECONNABORTED)), 0)
        XCTAssertEqual(losses, 1)
    }

    func testARefusingPortKeepsItselfAndAnswersNobody() async throws {
        try await start()
        let (held, _) = try await hold(2)
        listener.refuse()
        let c = PageClient(port)
        c.send(get("/"))
        try await until("the end of all") { c.end != nil && held.allSatisfy { $0.end != nil } }
        XCTAssertEqual([c.end] + held.map(\.end), [.reset, .reset, .reset])
        XCTAssertEqual(site.paths, ["/hold", "/hold"])
        XCTAssertFalse(PageSocket(port).isBound)
    }
}
