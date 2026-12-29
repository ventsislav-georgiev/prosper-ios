import XCTest
import Network
import SwiftUI
@testable import Prosper

/// #2936: Settings › Sign-in Trial: the pasted address, the loopback listener over real sockets on
/// free ports, the page's state with a fake sheet, and the Tailscale check. Never port 8250 or 8771.
/// Every secret in here has MARK in it, so any text can be checked for one.
@MainActor
final class SignInTrialTests: XCTestCase {
    private var trials: [SignInTrial] = []
    private var opened: [URL] = []
    private var closed = 0
    private var ended: [@MainActor (SignInSheetEnd) -> Void] = []
    private let center = NotificationCenter()

    override func tearDown() async throws {
        trials.forEach { $0.forget() }
        trials = []
        ended = []
    }

    // MARK: Helpers

    /// A TCP socket bound to `host` ("*" for the wildcard) at `port` (0: any free one), listening.
    private func hold(_ port: UInt16 = 0, host: String = "127.0.0.1", v6: Bool = false) throws -> (fd: Int32, port: UInt16) {
        let fd = socket(v6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        var bound: Int32
        var a4 = sockaddr_in(), a6 = sockaddr_in6()
        if v6 {
            a6.sin6_len = 28; a6.sin6_family = sa_family_t(AF_INET6); a6.sin6_port = port.bigEndian
            a6.sin6_addr = host == "*" ? in6addr_any : in6addr_loopback
            bound = withUnsafePointer(to: &a6) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, 28) } }
        } else {
            a4.sin_len = 16; a4.sin_family = sa_family_t(AF_INET); a4.sin_port = port.bigEndian
            a4.sin_addr.s_addr = host == "*" ? 0 : inet_addr("127.0.0.1")
            bound = withUnsafePointer(to: &a4) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, 16) } }
        }
        bound = bound == 0 ? listen(fd, 5) : bound
        guard bound == 0 else { Darwin.close(fd); throw XCTSkip("no socket to hold the port with") }
        var len = socklen_t(16)
        if !v6 {
            _ = withUnsafeMutablePointer(to: &a4) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        }
        return (fd, v6 ? port : UInt16(bigEndian: a4.sin_port))
    }

    private func freePort() throws -> UInt16 {
        let held = try hold()
        Darwin.close(held.fd)
        return held.port
    }

    private func address(_ port: UInt16, host: String = "localhost", state: String? = "MARKstate") -> String {
        "https://sso.example.com/auth?client_id=x&nonce=MARKnonce&redirect_uri=http%3A%2F%2F\(host)%3A\(port)%2Foidc%2Fcallback"
            + (state.map { "&state=\($0)" } ?? "")
    }

    private func trial(_ port: UInt16, limit: TimeInterval = 60, limits: SignInListener.Limits = .init(), now: @escaping () -> Date = Date.init,
                       host: String = "localhost", state: String? = "MARKstate", sheet: Bool = true) -> SignInTrial {
        let t = SignInTrial(limit: limit, limits: limits, now: now, center: center) { [weak self] url, done in
            self?.opened.append(url)
            self?.ended.append(done)
            guard sheet else { return nil }
            return { self?.closed += 1 }
        }
        trials.append(t)
        t.paste(address(port, host: host, state: state))
        XCTAssertNotNil(t.address)
        return t
    }

    private func until(_ what: String, _ seconds: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line, _ ok: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !ok() {
            if Date() > end { return XCTFail("never: \(what)", file: file, line: line) }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func waiting(_ t: SignInTrial, file: StaticString = #filePath, line: UInt = #line) async throws {
        t.open()
        try await until("waiting", file: file, line: line) { t.phase == .waiting }
    }

    /// A client that is up, or nil when the port refuses it.
    private func dial(_ port: UInt16, host: String = "127.0.0.1") async -> NWConnection? {
        let c = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: .tcp)
        let up: Bool = await withCheckedContinuation { cont in
            nonisolated(unsafe) var told = false
            @Sendable func tell(_ up: Bool) { if !told { told = true; cont.resume(returning: up) } }
            c.stateUpdateHandler = { s in
                switch s {
                case .ready: tell(true)
                case .failed, .waiting, .cancelled: tell(false)
                default: break
                }
            }
            c.start(queue: .main)
        }
        if !up { c.cancel() }
        return up ? c : nil
    }

    /// Sends `pieces` with a pause between, then reads to the end; "" when dropped, nil when refused.
    private func ask(_ port: UInt16, host: String = "127.0.0.1", _ pieces: String...) async throws -> String? {
        guard let c = await dial(port, host: host) else { return nil }
        defer { c.cancel() }
        for (i, p) in pieces.enumerated() {
            if i > 0 { try await Task.sleep(nanoseconds: 60_000_000) }
            c.send(content: Data(p.utf8), completion: .idempotent)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { c.cancel() }   // a port nobody serves must not hang the test
        return await rest(c)
    }

    /// The port refuses, once the kernel has let go of it.
    private func refused(_ port: UInt16, file: StaticString = #filePath, line: UInt = #line) async throws {
        let end = Date().addingTimeInterval(3)
        while Date() < end {
            guard let reply = try await ask(port, get(good)) else { return }
            XCTAssertEqual(reply, "", "a closing port answers nothing", file: file, line: line)
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("still open", file: file, line: line)
    }

    private func rest(_ c: NWConnection) async -> String {
        var all = Data()
        while let d = try? await FrameCodec.receive(c), !d.isEmpty { all.append(d) }
        return String(decoding: all, as: UTF8.self)
    }

    private func get(_ target: String, method: String = "GET") -> String { "\(method) \(target) HTTP/1.1\r\nHost: localhost\r\n\r\n" }
    private let good = "/oidc/callback?code=MARKcode&state=MARKstate"

    private func assertClean(_ t: SignInTrial, file: StaticString = #filePath, line: UInt = #line) {
        let text = t.rows.flatMap { [$0.title, $0.value] } + [t.status, t.refusal ?? ""]
        XCTAssertFalse(text.joined(separator: "\n").contains("MARK"), "a secret is on the page", file: file, line: line)
    }

    private func value(_ t: SignInTrial, _ row: String) -> String? { t.rows.first { $0.title == row }?.value }

    // MARK: The address

    func testBothToolsAddressesParse() throws {
        let vault = try SignInAddress("  https://accounts.example.com/o/oauth2/auth?client_id=abc&code_challenge=x&nonce=n_1&redirect_uri=http%3A%2F%2Flocalhost%3A8250%2Foidc%2Fcallback&response_type=code&scope=openid&state=st_9\n")
        XCTAssertEqual([vault.host, vault.loopback, String(vault.port), vault.path],
                       ["accounts.example.com", "localhost", "8250", "/oidc/callback"])
        XCTAssertEqual(vault.url.scheme, "https")
        let aws = try SignInAddress("https://oidc.eu-west-1.example.com/authorize?response_type=code&client_id=c&redirect_uri=http%3A%2F%2F127.0.0.1%3A53682%2Foauth%2Fcallback&state=4f1b-22&code_challenge_method=S256&scopes=sso%3Aaccount%3Aaccess&code_challenge=y")
        XCTAssertEqual([aws.host, aws.loopback, String(aws.port), aws.path],
                       ["oidc.eu-west-1.example.com", "127.0.0.1", "53682", "/oauth/callback"])
        XCTAssertEqual(try SignInAddress("https://a.example/?redirect_uri=http://%5B::1%5D:1024").loopback, "[::1]")
        XCTAssertEqual(try SignInAddress("https://a.example/?redirect_uri=http://%5B::1%5D:65535").path, "/", "what a browser asks for")
    }

    func testBadAddressesAreRefusedWithoutRepeatingThem() {
        func back(_ to: String) -> String { "https://MARK.example/?state=MARK&redirect_uri=\(to)" }
        let rows: [(String, SignInAddress.Refusal)] = [
            ("", .notHTTPS), ("MARK", .notHTTPS), ("http://MARK.example/?redirect_uri=http://localhost:8250/", .notHTTPS),
            ("HTTPS://MARK.example/?redirect_uri=http://localhost:8250/", .notHTTPS), ("prosper://MARK", .notHTTPS),
            ("https:/MARK?redirect_uri=http://localhost:8250/", .notHTTPS),
            ("Open this: https://MARK.example/", .notHTTPS), (back("http://localhost:8250/") + "\nMARK", .notHTTPS),
            ("https://MARK.example/?state=MARK", .noRedirect), (back("%ff"), .noRedirect),
            (back("http://localhost:8250/a") + "&redirect_uri=http://localhost:8251/a", .noRedirect),
            (back("https://localhost:8250/MARK"), .notLocal), (back("http://MARK.example:8250/"), .notLocal),
            (back("http://localhost.MARK.example:8250/"), .notLocal), (back("http://localhost@MARK.example:8250/"), .notLocal),
            (back("http://0.0.0.0:8250/"), .notLocal), (back("urn:ietf:wg:oauth:2.0:oob"), .notLocal),
            (back("http://localhost/MARK"), .badPort), (back("http://localhost:80/"), .badPort),
            (back("http://localhost:1023/"), .badPort), (back("http://localhost:65536/"), .badPort),
            (back("http://localhost:8250/") + "&state=MARK2", .badState),
            ("https://MARK.example/?state=%ff&redirect_uri=http://localhost:8250/", .badState),
            (back("http://localhost:8250/") + "&x=" + String(repeating: "M", count: SignInAddress.limit), .tooLong),
        ]
        for (text, want) in rows {
            XCTAssertThrowsError(try SignInAddress(text), "\(want)") { XCTAssertEqual($0 as? SignInAddress.Refusal, want, String(text.prefix(90))) }
            let t = SignInTrial(center: center) { _, _ in nil }
            t.paste(text)
            XCTAssertEqual(t.refusal, want.rawValue)
            XCTAssertNil(t.address)
            XCTAssertFalse(t.canOpen)
            assertClean(t)
        }
    }

    func testOnlyThisSignInsAnswerMatches() throws {
        let a = try SignInAddress(address(9000, state: "a%2Bb%20c"))
        func match(_ line: String) -> String? { a.answer(in: Data((line + "\r\nHost: x").utf8)) }
        XCTAssertEqual(match("GET /oidc/callback?code=1&state=a%2Bb%20c HTTP/1.1"), "/oidc/callback?code=1&state=a%2Bb%20c")
        XCTAssertNotNil(match("GET /oidc/callback?state=a%2Bb+c&error=access_denied HTTP/1.1"), "the same state, form-encoded")
        for bad in ["GET /oidc/callback?state=a+b+c HTTP/1.1", "GET /oidc/callback?code=1 HTTP/1.1", "GET /oidc/callback HTTP/1.1",
                    "GET /oidc/callback?state=a%2Bb%20c&state=a%2Bb%20c HTTP/1.1", "GET /oidc/callback/?state=a%2Bb%20c HTTP/1.1",
                    "GET /x?state=a%2Bb%20c HTTP/1.1", "POST /oidc/callback?state=a%2Bb%20c HTTP/1.1", "HEAD /oidc/callback?state=a%2Bb%20c HTTP/1.1",
                    "GET /oidc/callback?state=a%2Bb%20c", "GET /oidc/callback?state=a%2Bb%20c SPDY/3", "GET  /oidc/callback?state=a%2Bb%20c HTTP/1.1",
                    "GET /oidc/callback?state=a%2Bb%20c&x=\u{1b}[2J HTTP/1.1", "GET /oidc/callback?state=a%2Bb%20c&x=1\nrm HTTP/1.1",
                    "GET /oidc/callback?state=a%2Bb%20c&x='q' HTTP/1.1", "GET /oidc/callback?state=a%2Bb%20c&x=\"q HTTP/1.1", ""] {
            XCTAssertNil(match(bad), bad)
        }
        let none = try SignInAddress(address(9000, state: nil))
        XCTAssertNotNil(none.answer(in: Data("GET /oidc/callback?code=1 HTTP/1.1".utf8)), "none in both")
        XCTAssertNil(none.answer(in: Data("GET /oidc/callback?code=1&state=x HTTP/1.1".utf8)))
    }

    func testKeyNamesAreCappedAndNeverAValue() {
        XCTAssertEqual(SignInAddress.keyNames(in: "/cb?code=MARK&state=MARK&error_description=a+b"), ["code", "state", "error_description"])
        XCTAssertEqual(SignInAddress.keyNames(in: "/cb?MARK&=MARK&%E2%80%AEx%0A%ff=1&%E2%80%AEab%0A=1"), ["(no name)", "(no name)", "(no name)", "ab"])
        XCTAssertEqual(SignInAddress.keyNames(in: "/cb?" + String(repeating: "k", count: 99) + "=1"), [String(repeating: "k", count: 40)])
        let many = SignInAddress.keyNames(in: "/cb?" + (1...15).map { "k\($0)=v" }.joined(separator: "&"))
        XCTAssertEqual(many.count, 13)
        XCTAssertEqual(many.last, "3 more")
        XCTAssertEqual(SignInAddress.keyNames(in: "/cb"), [])
    }

    // MARK: The listener

    func testTheAnswerArrivesAndTheReplyClosesTheSheet() async throws {
        let port = try freePort()
        let t = trial(port)
        XCTAssertEqual(value(t, "Received"), nil)
        t.open()
        XCTAssertEqual(opened, [], "not before the port is open")
        try await until("waiting") { t.phase == .waiting }
        XCTAssertEqual(opened.map(\.absoluteString), [address(port)])
        assertClean(t)
        let reply = try await ask(port, get(good))
        let body = "You can go back to Prosper."
        XCTAssertEqual(reply, "HTTP/1.1 302 Found\r\nLocation: prosper://signin-done\r\nCache-Control: no-store\r\n"
            + "Content-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body, "whole")
        XCTAssertEqual(t.phase, .received)
        XCTAssertEqual(value(t, "Received"), "Yes")
        XCTAssertEqual(value(t, "Received Path"), "/oidc/callback")
        XCTAssertEqual(value(t, "Received Keys"), "code, state")
        XCTAssertEqual(value(t, "Sign-in Page"), "Still open")
        XCTAssertEqual(closed, 0, "the redirect closes the sheet, not the app")
        assertClean(t)
        try await refused(port)
        ended[0](.itself)
        XCTAssertEqual(value(t, "Sign-in Page"), "Closed by itself")
        XCTAssertEqual(t.phase, .received, "the sheet's end takes nothing back")
        t.open()
        XCTAssertEqual(t.phase, .received, "used up")
    }

    func testAConnectionOpenAtTheAnswerGetsNoSecondOne() async throws {
        let port = try freePort()
        let t = trial(port)
        try await waiting(t)
        let dialed = await dial(port)
        let other = try XCTUnwrap(dialed)
        defer { other.cancel() }
        try await Task.sleep(nanoseconds: 50_000_000)
        let first = try await ask(port, get(good))
        XCTAssertTrue(first?.hasPrefix("HTTP/1.1 302") == true)
        other.send(content: Data(get(good).utf8), completion: .idempotent)
        let late = await rest(other)
        XCTAssertEqual(late, "")
    }

    func testAnErrorAnswerIsReceivedToo() async throws {
        let port = try freePort()
        let t = trial(port, host: "127.0.0.1", state: nil)
        try await waiting(t)
        _ = try await ask(port, get("/oidc/callback?error=access_denied&error_description=MARK"))
        XCTAssertEqual(t.phase, .received)
        XCTAssertEqual(value(t, "Received Keys"), "error, error_description")
        assertClean(t)
    }

    func testAnythingElseGets404AndTheWaitGoesOn() async throws {
        let port = try freePort()
        let t = trial(port)
        try await waiting(t)
        for bad in [get("/favicon.ico"), get("/oidc/callback?code=1&state=wrong"), get("/oidc/callback?code=1"), get(good, method: "POST"), "x\r\n\r\n"] {
            let reply = try await ask(port, bad)
            XCTAssertTrue(reply?.hasPrefix("HTTP/1.1 404 Not Found\r\nCache-Control: no-store\r\n") == true && reply?.hasSuffix("Not found.") == true, bad)
            XCTAssertFalse(reply?.contains("Location") == true)
            XCTAssertEqual(t.phase, .waiting)
        }
        let reply = try await ask(port, get(good))
        XCTAssertTrue(reply?.hasPrefix("HTTP/1.1 302") == true)
        XCTAssertEqual(t.phase, .received)
    }

    func testBothLoopbackAddressesReachIt() async throws {
        for host in ["127.0.0.1", "::1"] {
            let port = try freePort()
            let t = trial(port)
            try await waiting(t)
            let reply = try await ask(port, host: host, get(good))
            XCTAssertTrue(reply?.hasPrefix("HTTP/1.1 302") == true, host)
            XCTAssertEqual(t.phase, .received, host)
        }
    }

    func testARequestInPieces() async throws {
        let port = try freePort()
        let t = trial(port)
        try await waiting(t)
        let reply = try await ask(port, "GE", "T /oidc/callback?code=MARKcode&st", "ate=MARKstate HTTP/1.1\r\nHost: x\r\n\r", "\n")
        XCTAssertTrue(reply?.hasPrefix("HTTP/1.1 302") == true)
        XCTAssertEqual(t.phase, .received)
    }

    /// Silent connections neither keep the real one out nor stay.
    func testSilentConnectionsGoAndDoNotBlock() async throws {
        let port = try freePort()
        let t = trial(port, limits: .init(connection: 0.4))
        try await waiting(t)
        let dialed = await dial(port)
        let silent = try XCTUnwrap(dialed)
        let start = Date()
        let dropped = await rest(silent)
        XCTAssertEqual(dropped, "")
        XCTAssertLessThan(Date().timeIntervalSince(start), 3, "dropped at its time limit")
        XCTAssertEqual(t.phase, .waiting)
        silent.cancel()
        let dialedAgain = await dial(port)
        let again = try XCTUnwrap(dialedAgain)
        defer { again.cancel() }
        let reply = try await ask(port, get(good))
        XCTAssertTrue(reply?.hasPrefix("HTTP/1.1 302") == true, "beside a silent one")
    }

    func testTheOldestConnectionGoesOverTheLimit() async throws {
        let port = try freePort()
        let t = trial(port, limits: .init(connection: 30, connections: 2))
        try await waiting(t)
        var silent: [NWConnection] = []
        for _ in 0..<3 {
            let c = await dial(port)
            silent.append(try XCTUnwrap(c))
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        defer { silent.forEach { $0.cancel() } }
        let start = Date()
        let oldest = await rest(silent[0])
        XCTAssertEqual(oldest, "")
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "the first made room")
        silent[2].send(content: Data(get(good).utf8), completion: .idempotent)
        let newest = await rest(silent[2])
        XCTAssertTrue(newest.hasPrefix("HTTP/1.1 302"))
    }

    func testAnOversizedRequestIsRefused() async throws {
        let port = try freePort()
        let t = trial(port, limits: .init(head: 1000))
        try await waiting(t)
        let reply = try await ask(port, "GET \(good) HTTP/1.1\r\nX: " + String(repeating: "a", count: 2000))
        XCTAssertTrue(reply?.hasPrefix("HTTP/1.1 404") == true, "without waiting for its end")
        XCTAssertEqual(t.phase, .waiting)
        let ok = try await ask(port, get(good))
        XCTAssertTrue(ok?.hasPrefix("HTTP/1.1 302") == true)
    }

    // MARK: The port

    /// Held on either loopback address, by a socket with none of our options.
    func testATakenPortIsSaidAndNoSheetOpens() async throws {
        for (host, v6) in [("127.0.0.1", false), ("::1", true)] {
            let port = try freePort()
            let held = try hold(port, host: host, v6: v6)
            let t = trial(port)
            t.open()
            try await until("taken: \(host) \(v6)") { t.phase == .taken }
            XCTAssertTrue(t.status.contains(String(port)))
            assertClean(t)
            Darwin.close(held.fd)
            XCTAssertEqual(opened, [])
            try await waiting(t)   // free again: the same address opens
            XCTAssertEqual(opened.count, 1)
            t.forget()
            opened = []
        }
    }

    /// A holder of the wildcard may not count as one (macOS says taken, the simulator does not),
    /// but it never gets the answer: ours is the closer match.
    func testAWildcardHolderNeverGetsTheAnswer() async throws {
        for v6 in [false, true] {
            let port = try freePort()
            let held = try hold(port, host: "*", v6: v6)
            defer { Darwin.close(held.fd) }
            let t = trial(port)
            t.open()
            try await until("decided") { t.phase != .starting }
            if t.phase == .taken { continue }
            for host in ["127.0.0.1", "::1"] {
                let reply = try await ask(port, host: host, get("/nope"))
                XCTAssertTrue(reply?.hasPrefix("HTTP/1.1 404") == true, host)
            }
            _ = try await ask(port, get(good))
            XCTAssertEqual(t.phase, .received)
        }
    }

    func testVerdict() {
        typealias L = SignInListener
        XCTAssertEqual(L.verdict(v4: .ready, v6: .ready, host: "localhost"), .ready)
        XCTAssertEqual(L.verdict(v4: .ready, v6: .taken, host: "127.0.0.1"), .taken)
        XCTAssertEqual(L.verdict(v4: .taken, v6: .unavailable, host: "localhost"), .taken)
        XCTAssertEqual(L.verdict(v4: .ready, v6: .unavailable, host: "localhost"), .ready, "no ::1 on this phone")
        XCTAssertEqual(L.verdict(v4: .ready, v6: .unavailable, host: "[::1]"), .unavailable)
        XCTAssertEqual(L.verdict(v4: .unavailable, v6: .ready, host: "localhost"), .unavailable)
    }

    func testAListenerThatCannotStartIsSaid() async throws {
        let t = trial(try freePort())
        t.open()
        let l = try XCTUnwrap(t.listener)
        l.changed(.waiting(.posix(.ENETDOWN)), of: l.listeners[0])
        l.changed(.failed(.posix(.EADDRNOTAVAIL)), of: l.listeners[1])
        XCTAssertEqual(t.phase, .unavailable)
        XCTAssertEqual(opened, [])
        assertClean(t)
    }

    // MARK: Back from the background

    private func comeBack() { center.post(name: UIApplication.willEnterForegroundNotification, object: nil) }

    func testComingBackListensAgainOnTheSamePort() async throws {
        let port = try freePort()
        let t = trial(port)
        comeBack()
        XCTAssertEqual(t.phase, .idle)
        try await waiting(t)
        _ = try await ask(port, get("/nope"))   // a closed connection behind it on the port
        for n in 1...5 {
            let old = try XCTUnwrap(t.listener?.listeners.first)
            comeBack()
            comeBack()   // twice in a row is one
            try await until("restarted") { t.restarts == n }
            XCTAssertFalse(t.listener?.listeners.first === old, "new sockets")
            XCTAssertEqual(t.phase, .waiting)
            XCTAssertEqual(value(t, "Listener Restarts"), String(n))
        }
        XCTAssertEqual(opened.count, 1, "the sheet stays")
        let reply = try await ask(port, host: "::1", get(good))
        XCTAssertTrue(reply?.hasPrefix("HTTP/1.1 302") == true)
        XCTAssertEqual(t.phase, .received)
        XCTAssertEqual(value(t, "Listener Restarts"), "5")
        comeBack()
        XCTAssertEqual(t.phase, .received)
    }

    func testARequestUnderWaySurvivesARestart() async throws {
        let port = try freePort()
        let t = trial(port)
        try await waiting(t)
        let dialed = await dial(port)
        let c = try XCTUnwrap(dialed)
        defer { c.cancel() }
        c.send(content: Data("GET \(good) HT".utf8), completion: .idempotent)
        try await Task.sleep(nanoseconds: 80_000_000)
        comeBack()
        try await until("restarted") { t.restarts == 1 }
        c.send(content: Data("TP/1.1\r\n\r\n".utf8), completion: .idempotent)
        let reply = await rest(c)
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 302"))
    }

    func testComingBackWhileStartingOpensOneSheet() async throws {
        let t = trial(try freePort())
        t.open()
        comeBack()
        try await until("waiting") { t.phase == .waiting }
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(t.restarts, 0)
    }

    func testASocketTheSystemTookIsOpenedAgain() async throws {
        let port = try freePort()
        let t = trial(port)
        try await waiting(t)
        let l = try XCTUnwrap(t.listener)
        l.changed(.failed(.posix(.ECONNABORTED)), of: l.listeners[0])
        try await until("restarted") { t.restarts == 1 }
        let reply = try await ask(port, get(good))
        XCTAssertTrue(reply?.hasPrefix("HTTP/1.1 302") == true)
    }

    func testAPortLostWhileAwayEndsTheWait() async throws {
        let port = try freePort()
        let t = trial(port)
        try await waiting(t)
        try XCTUnwrap(t.listener).restart()
        var held: Int32?   // main is kept busy, so the old sockets close and ours cannot come first
        let end = Date().addingTimeInterval(3)
        while held == nil, Date() < end { held = (try? hold(port))?.fd }
        defer { held.map { _ = Darwin.close($0) } }
        XCTAssertNotNil(held)
        try await until("taken") { t.phase == .taken }
        XCTAssertEqual(closed, 1, "the sheet can't be answered any more")
    }

    func testClosingDuringARestartStaysClosed() async throws {
        let port = try freePort()
        let t = trial(port)
        try await waiting(t)
        let l = try XCTUnwrap(t.listener)
        comeBack()
        t.forget()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(l.listeners.count, 0)
        try await refused(port)
    }

    // MARK: Every end closes the port

    func testCancelAndTheTimeLimitCloseThePort() async throws {
        let port = try freePort()
        let t = trial(port)
        try await waiting(t)
        ended[0](.person)
        XCTAssertEqual(t.phase, .cancelled)
        assertClean(t)
        try await refused(port)

        let late = trial(port, limit: 0.3)
        try await waiting(late)
        try await until("timed out") { late.phase == .timedOut }
        XCTAssertEqual(closed, 1, "its sheet too")
        XCTAssertEqual(value(late, "Received"), "No")
        XCTAssertFalse(late.canOpen)
        assertClean(late)
        try await refused(port)
    }

    /// The timer may not have run yet when the app comes back after the limit.
    func testComingBackAfterTheLimitTimesOut() async throws {
        var now = Date()
        let t = trial(try freePort(), limit: 600, now: { now })
        try await waiting(t)
        now += 601
        comeBack()
        XCTAssertEqual(t.phase, .timedOut)
        XCTAssertEqual(closed, 1)
    }

    func testComingBackAfterTheLimitKeepsAnAnswer() async throws {
        var now = Date()
        let port = try freePort()
        let t = trial(port, limit: 600, now: { now })
        try await waiting(t)
        _ = try await ask(port, get(good))
        now += 601
        comeBack()
        XCTAssertEqual(t.phase, .received)
        XCTAssertTrue(t.hasAnswer)
    }

    /// The listener by itself, with nobody closing it: one good answer ends it, and so does letting go of it.
    func testTheListenerEndsOnItsOwn() async throws {
        for answered in [true, false] {
            let port = try freePort()
            var ready = false, answers = 0
            var l: SignInListener? = SignInListener(try SignInAddress(address(port)))
            l?.onReady = { ready = true }
            l?.onAnswer = { _ in answers += 1 }
            l?.start()
            try await until("ready") { ready }
            if answered { _ = try await ask(port, get(good)) } else { l = nil }
            try await refused(port)
            XCTAssertEqual(answers, answered ? 1 : 0)
            withExtendedLifetime(l) {}
        }
    }

    func testASheetThatCannotOpenIsSaid() async throws {
        let port = try freePort()
        let t = trial(port, sheet: false)
        t.open()
        try await until("no sheet") { t.phase == .noSheet }
        assertClean(t)
        try await refused(port)
        let other = trial(port)
        try await waiting(other)
        ended[1](.failed)
        XCTAssertEqual(other.phase, .noSheet)
    }

    func testAnEarlierSheetsLateEndIsIgnored() async throws {
        let t = trial(try freePort())
        try await waiting(t)
        ended[0](.person)
        try await waiting(t)
        ended[0](.person)
        XCTAssertEqual(t.phase, .waiting)
        ended[1](.person)
        XCTAssertEqual(t.phase, .cancelled)
    }

    func testLeavingThePageForgetsBothSecrets() async throws {
        let port = try freePort()
        let t = trial(port)
        try await waiting(t)
        t.disappeared()
        XCTAssertEqual(t.phase, .waiting, "only covered by the sheet")
        _ = try await ask(port, get(good))
        XCTAssertTrue(t.hasAnswer)
        ended[0](.itself)
        t.disappeared()
        XCTAssertFalse(t.hasAnswer)
        XCTAssertNil(t.address)
        XCTAssertEqual(t.phase, .idle)

        t.paste(address(port))
        try await waiting(t)
        _ = try await ask(port, get(good))
        XCTAssertTrue(t.hasAnswer)
        t.paste("nothing")
        XCTAssertFalse(t.hasAnswer, "a new try")
        XCTAssertNil(t.address)
        XCTAssertEqual(closed, 1, "with its sheet")
    }

    /// A tapped alert can take the page away under the sheet: SwiftUI lets go of the page's state,
    /// and that closes the port and the sheet.
    func testAPoppedPageClosesThePortAndTheSheet() async throws {
        final class Nav: ObservableObject { @Published var path = [1] }
        struct Host: View {
            @ObservedObject var nav: Nav
            let make: () -> SignInTrial
            var body: some View {
                NavigationStack(path: $nav.path) {
                    Text("Home").navigationDestination(for: Int.self) { _ in SignInTrialView(trial: make()) }
                }
            }
        }
        let port = try freePort()
        let nav = Nav()
        weak var shown: SignInTrial?
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Host(nav: nav) { [unowned self] in
            let t = self.trial(port)
            self.trials = []
            shown = t
            return t
        })
        window.isHidden = false
        defer { window.isHidden = true }
        try await until("shown") { shown != nil }
        try await Task.sleep(nanoseconds: 300_000_000)
        try await waiting(try XCTUnwrap(shown))
        nav.path = []
        try await until("let go") { shown == nil && self.closed == 1 }
        try await refused(port)
    }

    // MARK: Copy, and the link

    func testCopyIsConcealedAndTheTerminalReadsIt() async throws {
        let pb = try XCTUnwrap(UIPasteboard(name: .init("prosper.test.\(UUID())"), create: true))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SignInTrialTests-\(UUID())")
        defer { UIPasteboard.remove(withName: pb.name); try? FileManager.default.removeItem(at: dir) }
        let port = try freePort()
        let t = trial(port)
        pb.string = "before"
        t.copy(to: pb)
        XCTAssertEqual(pb.string, "before", "no answer, no copy")
        try await waiting(t)
        _ = try await ask(port, get(good))
        t.copy(to: pb)
        let whole = "http://localhost:\(port)\(good)"
        XCTAssertTrue(pb.hasStrings)
        XCTAssertEqual(pb.string, whole)
        XCTAssertTrue(pb.types.contains("org.nspasteboard.ConcealedType"))
        let history = ClipboardHistory(dir: dir)
        XCTAssertFalse(history.fresh(pb))
        history.save(pb)
        XCTAssertFalse(history.reading)
        history.record(whole, from: pb)
        XCTAssertEqual(history.clips, [])

        let transport = DeliveryTransport()
        let vc = TerminalHostVC(conn: SessionConnection(transport: transport, session: DchSession(name: "t", alias: nil)), handle: TermHandle())
        vc.view.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        vc.view.layoutIfNeeded()
        vc.startIfNeeded()
        vc.pasteboard = pb
        try await until("attached") { !transport.streams.isEmpty }
        vc.paste()
        try await until("pasted") {
            let typed = transport.streams[0].sent.flatMap { out -> [UInt8] in if case .bytes(let b) = out { return b } else { return [] } }
            return String(decoding: typed, as: UTF8.self).contains(whole)
        }
    }

    /// Each reader `HomeView.open` asks in turn: none takes the link when it comes from outside the sheet.
    func testTheDoneLinkOpensNothing() {
        let url = SignInTrial.done
        XCTAssertEqual(url.absoluteString, "prosper://signin-done")
        XCTAssertNil(Dictation.id(from: url))
        XCTAssertFalse(Shortcuts.isCamera(url))
        XCTAssertNil(Route.opening(url))
        XCTAssertNil(LiveTarget(url: url))
    }

    // MARK: Tailscale check

    private func v4(_ s: String) -> NWEndpoint { .hostPort(host: .ipv4(IPv4Address(s)!), port: 8771) }
    private func v6(_ s: String) -> NWEndpoint { .hostPort(host: .ipv6(IPv6Address(s)!), port: 8771) }
    private func raw(_ s: String) -> [UInt8] { [UInt8](IPv4Address(s)?.rawValue ?? IPv6Address(s)!.rawValue) }

    /// The verdict with `own` held by utun4 and nothing else.
    private func refusal(own: String, peer: String) -> TailnetPath.Refusal? {
        let end = { (s: String) in s.contains(":") ? self.v6(s) : self.v4(s) }
        return TailnetPath(local: end(own), remote: end(peer), interfaces: [("en0", raw("192.168.1.5")), ("utun4", raw(own))]).refusal
    }

    func testTheRangesAndTheirEdges() {
        for (address, inside) in [
            ("100.64.0.0", true), ("100.100.100.100", true), ("100.127.255.255", true),
            ("100.63.255.255", false), ("100.128.0.0", false), ("100.192.0.0", false), ("101.64.0.0", false), ("99.64.0.0", false),
            ("192.168.1.5", false), ("127.0.0.1", false), ("0.0.0.0", false),
            ("fd7a:115c:a1e0::", true), ("fd7a:115c:a1e0::1", true), ("fd7a:115c:a1e0:ffff:ffff:ffff:ffff:ffff", true),
            ("fd7a:115c:a1df:ffff:ffff:ffff:ffff:ffff", false), ("fd7a:115c:a1e1::", false), ("fe80::1", false), ("::1", false),
            ("::ffff:100.64.0.1", true), ("::ffff:192.168.1.5", false), ("::ffff:100.128.0.0", false),
            ("::100.64.0.1", false), ("64:ff9b::100.64.0.1", false),
        ] {
            XCTAssertEqual(refusal(own: address, peer: "100.64.0.9"), inside ? nil : .ownOutside, "own \(address)")
            XCTAssertEqual(refusal(own: "100.64.0.9", peer: address), inside ? nil : .peerOutside, "peer \(address)")
        }
    }

    func testTheOwnAddressMustBeOnATunnelAlone() {
        let own = "100.64.0.1", other = "100.64.0.2"
        for (list, want) in [
            ([("utun4", own)], nil), ([("lo0", other), ("utun0", own)], nil), ([("utun4", "::ffff:\(own)")], nil),
            ([("en0", own)], .notOnTunnel), ([("en0", own), ("utun4", other)], .notOnTunnel),
            ([("en0", own), ("utun4", own)], .notOnTunnel), ([("utun4", other)], .notOnTunnel), ([], .notOnTunnel),
            ([("ipsec0", own)], .notOnTunnel), ([("xutun4", own)], .notOnTunnel),
        ] as [([(String, String)], TailnetPath.Refusal?)] {
            let path = TailnetPath(local: v4(own), remote: v4(other), interfaces: list.map { ($0.0, raw($0.1)) })
            XCTAssertEqual(path.refusal, want, "\(list)")
            XCTAssertEqual(path.interfaces, list.filter { $0.1.hasSuffix(own) }.map(\.0), "\(list)")
        }
    }

    func testWhatIsNoAddressIsRefused() {
        let good = v4("100.64.0.1"), tunnel = [("utun4", raw("100.64.0.1"))]
        let named = NWEndpoint.hostPort(host: .name("100.64.0.1", nil), port: 8771)
        for end in [nil, named, .hostPort(host: .name("studio.example", nil), port: 8771), .unix(path: "/100.64.0.1"),
                    .service(name: "100.64.0.1", type: "_x._tcp", domain: "local", interface: nil)] as [NWEndpoint?] {
            XCTAssertEqual(TailnetPath(local: end, remote: good, interfaces: tunnel).refusal, .ownUnreadable)
            XCTAssertEqual(TailnetPath(local: good, remote: end, interfaces: tunnel).refusal, .peerUnreadable)
        }
    }

    /// A scope is no part of the address: neither lost bytes nor a mismatch.
    func testAScopeChangesNothing() {
        for (s, b) in [("fd7a:115c:a1e0::1%lo0", "fd7a:115c:a1e0::1"), ("::ffff:100.64.0.1%lo0", "100.64.0.1")] {
            let path = TailnetPath(local: v6(s), remote: v6(s), interfaces: [("utun4", raw(b))])
            XCTAssertNil(path.refusal, s)
            XCTAssertEqual(path.interfaces, ["utun4"])
        }
        XCTAssertEqual(TailnetPath(local: v6("fe80::1%lo0"), remote: v4("100.64.0.1"), interfaces: [("utun4", raw("fe80::1"))]).refusal, .ownOutside)
    }

    func testTheDevicesOwnAddressesAreRead() {
        let all = TailnetPath.interfaces()
        XCTAssertTrue(all.contains { $0.name == "lo0" && $0.address == [127, 0, 0, 1] }, "\(all)")
        XCTAssertTrue(all.contains { $0.name == "lo0" && $0.address == raw("::1") }, "\(all)")
    }

    /// A loopback Mac: what it was sent, and how many connections ended.
    private func mac(_ reply: Data?, _ got: Box<Data>, ended: Box<Int> = Box(0)) async throws -> NWListener {
        let l = try loopbackServer { c in
            func read() {
                c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, err in
                    got.v.append(d ?? Data())
                    if d != nil, let reply { c.send(content: reply, completion: .idempotent) }
                    if !done, err == nil { read() } else { ended.v += 1 }
                }
            }
            read()
        }
        try await until("listening") { (l.port?.rawValue ?? 0) != 0 }
        return l
    }

    private let info = FrameCodec.encode(0x18, Data(#"{"device_id":"d"}"#.utf8))
    private var ask: Data { FrameCodec.encode(0x08, ProsperTransport.machineInfoRequest) }
    /// The rule's answer for a connection through Tailscale, which no simulator has.
    private var passes: (NWConnection) -> TailnetPath {
        let path = TailnetPath(local: v4("100.64.0.1"), remote: v4("100.64.0.2"), interfaces: [("utun4", raw("100.64.0.1"))])
        return { _ in path }
    }

    func testEveryAddressIsCheckedAndARefusedOneIsSentNothing() async throws {
        ProsperTransport.allowsLoopback = false   // `connect` would refuse: the page must show the addresses all the same
        defer { ProsperTransport.allowsLoopback = true }
        let got = Box(Data()), ended = Box(0)
        let l = try await mac(info, got, ended: ended)
        defer { l.cancel() }
        let studio = Machine(name: "Studio", addresses: ["127.0.0.1", "localhost"]), other = Machine(name: "Mini", addresses: ["127.0.0.1"])
        var rows: [String] = [], checks: [PathCheck] = []
        await PathCheck.run([studio, other], port: l.port!.rawValue) { rows.append("\($0) \($1)"); checks.append($2) }
        XCTAssertEqual(rows, ["Studio 127.0.0.1", "Studio localhost", "Mini 127.0.0.1"])
        for c in checks {
            XCTAssertEqual(c.verdict, "Refused: this device's own address is not a Tailscale address")
            XCTAssertFalse(c.answered)
            XCTAssertEqual(c.details.dropLast(), ["Own address: 127.0.0.1", "On interface: lo0", "Other side: 127.0.0.1", "Path: loopback (lo0)"])
            XCTAssertTrue(c.details.last?.hasPrefix("Time: ") == true)
        }
        try await until("all closed") { ended.v == 3 }
        XCTAssertEqual(got.v, Data(), "not one byte")
    }

    func testAPassSendsTheHandshakeAndNothingElse() async throws {
        let got = Box(Data()), ended = Box(0)
        let l = try await mac(info, got, ended: ended)
        defer { l.cancel() }
        let c = await ProsperTransport(host: "127.0.0.1", port: l.port!.rawValue).checkPath(judge: passes)
        XCTAssertEqual(c.verdict, "Would connect")
        XCTAssertEqual(c.details.dropLast(), ["The Mac answered", "Own address: 100.64.0.1", "On interface: utun4", "Other side: 100.64.0.2", "Path: loopback (lo0)"])
        try await until("closed") { ended.v == 1 }
        XCTAssertEqual(got.v, ask)
    }

    /// In the simulator alone (`allowsLoopback`): the fake Macs of these tests and of QA.
    func testAnOrdinaryConnectionStillReachesLoopback() async throws {
        let got = Box(Data())
        let l = try await mac(info, got)
        defer { l.cancel() }
        let t = ProsperTransport(host: "127.0.0.1", port: l.port!.rawValue)
        let conn = try await t.connect()
        XCTAssertEqual(conn.parameters.prohibitedInterfaceTypes ?? [], [])
        conn.cancel()
        let answer = try await t.machineInfo()
        XCTAssertEqual(answer?.deviceId, "d")
        XCTAssertEqual(got.v, ask)
    }

    func testAMacThatDoesNotAnswerIsSaid() async throws {
        let closedPort = try freePort()
        let none = await ProsperTransport(host: "127.0.0.1", port: closedPort).checkPath(timeout: 0.5, judge: passes)
        XCTAssertNil(none.tailnet)
        XCTAssertTrue(none.verdict.hasPrefix("Not connected: ") && none.verdict.hasSuffix("Connection refused"), none.verdict)
        XCTAssertEqual(none.details.count, 2, "\(none.details)")
        XCTAssertTrue(none.details[0].hasPrefix("Path: ") && none.details[0] != "Path: unknown", none.details[0])

        for (reply, want) in [(nil, "No answer: timed out"), (FrameCodec.encode(0x14, Data()), "No answer: unreadable answer"),
                              (FrameCodec.encode(0x13, Data(#"{"code":"not_owner","message":"Not yours."}"#.utf8)), "No answer: Not yours.")] as [(Data?, String)] {
            let l = try await mac(reply, Box(Data()))
            let c = await ProsperTransport(host: "127.0.0.1", port: l.port!.rawValue).checkPath(timeout: 0.5, judge: passes)
            XCTAssertEqual(c.verdict, "Would connect")
            XCTAssertEqual(c.details.first, want)
            XCTAssertGreaterThan(c.seconds, 0)
            XCTAssertLessThan(c.seconds, 5, "a silent Mac is given up on")
            l.cancel()
        }
    }

    /// A listener whose queue is full takes no connection, so the check is still under way when the page goes.
    func testLeavingThePageStopsTheCheck() async throws {
        let l = try await mac(nil, Box(Data()))
        defer { l.cancel() }
        var rows = 0
        let run = Task {
            await PathCheck.run([Machine(name: "M", addresses: ["127.0.0.1", "127.0.0.1"])], port: l.port!.rawValue) { _, _, _ in rows += 1 }
        }
        run.cancel()
        await run.value
        XCTAssertEqual(rows, 0)

        let start = Date()
        let silent = Task { await ProsperTransport(host: "127.0.0.1", port: l.port!.rawValue).checkPath(timeout: 30, judge: passes) }
        try await Task.sleep(nanoseconds: 200_000_000)
        silent.cancel()
        _ = await silent.value
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "a Mac that says nothing is not waited for")
    }

    func testTheTypedAddress() {
        for s in ["192.168.1.20:9000", " 10.0.0.1:1\n", "255.255.255.255:65535"] { XCTAssertNotNil(PathCheck.testAddress(s), s) }
        XCTAssertEqual(PathCheck.testAddress("192.168.1.20:9000")?.host, "192.168.1.20")
        XCTAssertEqual(PathCheck.testAddress("192.168.1.20:9000")?.port, 9000)
        for s in ["", "192.168.1.20", "192.168.1.20:", ":9000", "192.168.1.20:0", "192.168.1.20:65536", "192.168.1.20:+80", "192.168.1.20:080",
                  "192.168.1:9000", "192.168.1.256:9000", "192.168.01.20:9000", "192.168.1.20%en0:9000", "studio:9000", "::1:9000",
                  "[::1]:9000", "1:2:3", "192.168.1.20:9000:1", "192.168.1.20 :9000", "http://192.168.1.20:9000"] {
            XCTAssertNil(PathCheck.testAddress(s), s)
        }
    }
}
