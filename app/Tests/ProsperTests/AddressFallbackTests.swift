import SwiftUI
import XCTest
import Network
@testable import Prosper

/// Walking a machine's several addresses (PLAN §3). The money case is the SILENT one: a
/// stale LAN address or a sleeping Mac never refuses the connection, so without a
/// per-address deadline the first entry swallows the whole attempt and the rest are
/// never tried — which is exactly the bug these pin.
/// Probe counter shared with a concurrent probe closure.
private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

final class AddressFallbackTests: XCTestCase {

    /// A refused first address falls through to the second.
    func testFallsBackPastAFailingAddress() async throws {
        let (value, addr) = try await connectFirst(["dead", "live"], timeout: 1) { host in
            guard host == "live" else { throw TransportError.hostUnreachable(host) }
            return host
        }
        XCTAssertEqual(value, "live")
        XCTAssertEqual(addr, "live")
    }

    /// A SILENT first address costs its own timeout and no more — the rest of the list
    /// still gets tried.
    func testSilentAddressTimesOutAndTheNextOneWins() async throws {
        let started = CFAbsoluteTimeGetCurrent()
        let (_, addr) = try await connectFirst(["black-hole", "live"], timeout: 0.2) { host in
            if host == "black-hole" { try await Task.sleep(nanoseconds: 5_000_000_000) }
            return host
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - started
        XCTAssertEqual(addr, "live")
        XCTAssertLessThan(elapsed, 2, "the hung address must not swallow the attempt (took \(elapsed)s)")
        XCTAssertGreaterThan(elapsed, 0.15, "it should have waited out its deadline first")
    }

    /// A working first address wins immediately; nothing further is dialed.
    func testFirstWorkingAddressWinsAndStopsTheWalk() async throws {
        var tried: [String] = []
        let (_, addr) = try await connectFirst(["a", "b", "c"], timeout: 1) { host in
            tried.append(host)
            return host
        }
        XCTAssertEqual(addr, "a")
        XCTAssertEqual(tried, ["a"], "later addresses must not be probed once one answers")
    }

    /// Every address failing throws the LAST error — hostUnreachable is what promotes
    /// the Wake card, so it must survive the walk.
    func testAllFailingThrowsTheLastError() async {
        do {
            _ = try await connectFirst(["a", "b"], timeout: 1, interfaces: { [] }) { host -> String in
                throw TransportError.hostUnreachable(host)
            }
            XCTFail("expected a throw")
        } catch let e as TransportError {
            guard case .hostUnreachable(let host) = e else { return XCTFail("wrong case: \(e)") }
            XCTAssertEqual(host, "b")
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }

    /// An empty list throws instead of hanging or returning junk.
    func testEmptyListThrows() async {
        do {
            _ = try await connectFirst([], timeout: 1) { $0 }
            XCTFail("expected a throw")
        } catch {}
    }

    /// Blank entries (a stray line in the address editor) are skipped, not dialed.
    func testBlankAddressesAreSkipped() async throws {
        var tried: [String] = []
        let (_, addr) = try await connectFirst(["", "   ", "live"], timeout: 1) { host in
            tried.append(host)
            return host
        }
        XCTAssertEqual(addr, "live")
        XCTAssertEqual(tried, ["live"])
    }

    /// `onTry` reports each address as it is dialed, in order — that is what the loading
    /// row shows, so a stuck walk is visible instead of one anonymous spinner.
    @MainActor
    func testOnTryReportsEachAddressInOrder() async throws {
        var shown: [String] = []
        let (_, addr) = try await connectFirst(["a", "b", "c"], timeout: 1,
                                              onTry: { shown.append($0) }) { host in
            guard host == "c" else { throw TransportError.hostUnreachable(host) }
            return host
        }
        XCTAssertEqual(addr, "c")
        XCTAssertEqual(shown, ["a", "b", "c"])
    }

    /// Leaving the screen cancels the walk: the remaining addresses must not be dialed,
    /// and the error must read as a cancellation so the UI can swallow it instead of
    /// printing "Swift.CancellationError" at the user.
    func testCancellationStopsTheWalkAndIsRecognisable() async {
        let dialed = LockedCount()
        let task = Task {
            try await connectFirst(["a", "b", "c"], timeout: 5) { host -> String in
                dialed.bump()
                try await Task.sleep(nanoseconds: 2_000_000_000)
                throw TransportError.hostUnreachable(host)
            }
        }
        // Let the first probe get going, then walk away mid-dial.
        try? await Task.sleep(nanoseconds: 200_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected a throw")
        } catch {
            XCTAssertTrue(isCancellation(error), "surfaced \(error) instead of a cancellation")
        }
        XCTAssertEqual(dialed.value, 1, "cancelled walk kept dialing the rest of the list")
    }

    /// A real failure is NOT a cancellation — the Wake card and the error text depend on
    /// telling those apart.
    func testRealFailuresAreNotMistakenForCancellation() {
        XCTAssertFalse(isCancellation(TransportError.hostUnreachable("mac")))
        XCTAssertTrue(isCancellation(CancellationError()))
        XCTAssertTrue(isCancellation(URLError(.cancelled)))
        XCTAssertFalse(isCancellation(URLError(.timedOut)))
    }

    /// The shipped deadline is the 5s the connect UI is built around.
    func testDefaultTimeoutIsFiveSeconds() {
        XCTAssertEqual(addressAttemptTimeout, 5)
    }

    /// withDeadline hands back the value when the work beats the clock, and cancels the
    /// loser — a leaked sleeper would keep the task group alive.
    func testWithDeadlinePassesFastWorkThrough() async throws {
        let v = try await withDeadline(seconds: 1) { 42 }
        XCTAssertEqual(v, 42)
    }

    func testWithDeadlineThrowsUnreachableOnTimeout() async {
        do {
            _ = try await withDeadline(seconds: 0.05) {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                return 0
            }
            XCTFail("expected a timeout")
        } catch let e as TransportError {
            guard case .hostUnreachable = e else { return XCTFail("wrong case: \(e)") }
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }
}

/// #801: a host that doesn't answer reads as one line naming it by its label, never with the
/// transport's reason; a host that accepts and closes with no frame is the same as a timeout.
final class UnreachableLineTests: XCTestCase {
    private let studio = "Can't reach Studio. Check Tailscale, and that Prosper or dch serve is running on it."

    private func mac(_ accept: @escaping (NWConnection) -> Void) async throws -> (ProsperTransport, NWListener) {
        let listener = try loopbackServer(accept)
        let end = Date().addingTimeInterval(3)
        while (listener.port?.rawValue ?? 0) == 0 {
            if Date() > end { throw XCTSkip("loopback listener never came up") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return (ProsperTransport(host: "127.0.0.1", port: listener.port!.rawValue), listener)
    }

    func testATimeoutNamesTheLabelNotTheReason() async throws {
        let (t, listener) = try await mac { _ in }   // accepts, never answers
        defer { listener.cancel() }
        do {
            _ = try await connectFirst(["127.0.0.1"], timeout: 0.3) { _ in try await t.listSessions() }
            XCTFail("nothing answered")
        } catch {
            guard case TransportError.hostUnreachable = error else { return XCTFail("wrong error: \(error)") }
            XCTAssertEqual(TransportError.message(error, host: "Studio"), studio)
            XCTAssertFalse(error.localizedDescription.contains("timed out"))
        }
    }

    func testAHostThatClosesWithNoFrameIsUnreachable() async throws {
        let (t, listener) = try await mac { $0.cancel() }   // a refused peer: accept, then close
        defer { listener.cancel() }
        do {
            _ = try await t.listSessions()
            XCTFail("nothing answered")
        } catch {
            guard case TransportError.hostUnreachable = error else { return XCTFail("raw error: \(error)") }
            XCTAssertEqual(TransportError.message(error, host: "Studio"), studio)
        }
    }

    func testAResetIsUnreachableAndOtherErrorsAreNot() {
        XCTAssertTrue(ProsperTransport.droppedBeforeReply(NWError.posix(.ECONNRESET)))
        XCTAssertTrue(ProsperTransport.droppedBeforeReply(TransportError.protocolError(FrameCodec.closedEarly)))
        XCTAssertFalse(ProsperTransport.droppedBeforeReply(TransportError.protocolError("frame too large")))
        XCTAssertFalse(ProsperTransport.droppedBeforeReply(TransportError.server("off")))
        XCTAssertEqual(TransportError.message(TransportError.server("off"), host: "Studio"), "off")
    }
}

/// #889: the options every connection to the Mac uses, read off the value; no socket.
final class TCPOptionsTests: XCTestCase {
    func testTCPOptionsKeepaliveDropTimeAndNoDelay() {
        let tcp = ProsperTransport.tcpOptions()
        XCTAssertTrue(tcp.enableKeepalive)
        XCTAssertEqual(tcp.keepaliveIdle, 15)
        XCTAssertEqual(tcp.keepaliveInterval, 5)
        XCTAssertEqual(tcp.keepaliveCount, 3)
        XCTAssertEqual(tcp.connectionDropTime, 15)
        XCTAssertTrue(tcp.noDelay)
    }
}

/// #827: a loopback dch serve gate: on accept, before reading a byte, one error 0x13 `json`
/// and FIN; then it reads until the phone's EOF and closes, as the server does. `accepted`
/// counts the connections.
func refusingServer(_ json: String, accepted: Box<Int>) async throws -> NWListener {
    let listener = try loopbackServer { c in
        accepted.v += 1
        c.send(content: FrameCodec.encode(0x13, Data(json.utf8)), contentContext: .finalMessage, isComplete: true,
               completion: .idempotent)
        func drain() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { _, _, done, err in
                if done || err != nil { c.cancel() } else { drain() }
            }
        }
        drain()
    }
    let end = Date().addingTimeInterval(3)
    while (listener.port?.rawValue ?? 0) == 0 {
        if Date() > end { throw XCTSkip("loopback listener never came up") }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    return listener
}

/// #827: dch serve's gate refusal (error 0x13 with a "code") reads as refused, not offline: its
/// message as written, the address walk stopped, never the unreachable line.
@MainActor
final class GateRefusalTests: XCTestCase {
    private let notOwner = #"{"code":"not_owner","message":"This Mac belongs to another tailnet user."}"#

    func testListSessionsThrowsTheRefusalWithItsCodeAndMessage() async throws {
        let accepted = Box(0)
        let listener = try await refusingServer(notOwner, accepted: accepted)
        defer { listener.cancel() }
        do {
            _ = try await ProsperTransport(host: "127.0.0.1", port: listener.port!.rawValue).listSessions()
            XCTFail("refused")
        } catch {
            guard case TransportError.refused(let code, let message) = error else { return XCTFail("wrong error: \(error)") }
            XCTAssertEqual(code, "not_owner")
            XCTAssertEqual(message, "This Mac belongs to another tailnet user.")
            XCTAssertEqual(TransportError.message(error, host: "Studio"), message, "as written, never the unreachable line")
            XCTAssertTrue((error as? TransportError)?.isRefusal == true)
        }
    }

    /// The first address refusing ends the walk: the second is the same host and is never dialed.
    func testARefusalStopsTheAddressWalk() async throws {
        let accepted = Box(0)
        let listener = try await refusingServer(notOwner, accepted: accepted)
        defer { listener.cancel() }
        let t = ProsperTransport(host: "127.0.0.1", port: listener.port!.rawValue)
        let probes = Box<[String]>([])
        do {
            _ = try await connectFirst(["first", "second"], timeout: 2) { addr -> [DchSession] in
                probes.v.append(addr)
                guard addr == "first" else { return [] }
                return try await t.listSessions()
            }
            XCTFail("refused")
        } catch {
            guard case TransportError.refused(let code, _) = error else { return XCTFail("wrong error: \(error)") }
            XCTAssertEqual(code, "not_owner")
        }
        XCTAssertEqual(probes.v, ["first"], "no attempt on the second address")
        XCTAssertEqual(accepted.v, 1)
    }

    /// An unknown code is still a refusal; "busy" (the connection limit) is not: the walk goes on.
    func testBusyIsNoStopAndAnUnknownCodeIs() async throws {
        XCTAssertTrue(TransportError.refused(code: "something_new", message: "no").isRefusal)
        XCTAssertFalse(TransportError.refused(code: "busy", message: "later").isRefusal)
        XCTAssertFalse(TransportError.server("off").isRefusal)
        let accepted = Box(0)
        let listener = try await refusingServer(#"{"code":"busy","message":"Too many connections.","retry_after":2}"#,
                                                accepted: accepted)
        defer { listener.cancel() }
        let t = ProsperTransport(host: "127.0.0.1", port: listener.port!.rawValue)
        let probes = Box<[String]>([]), first = Box<Error?>(nil)
        let (_, addr) = try await connectFirst(["first", "second"], timeout: 2) { addr -> [DchSession] in
            probes.v.append(addr)
            guard addr == "first" else { return [] }
            do { return try await t.listSessions() } catch { first.v = error; throw error }
        }
        XCTAssertEqual(addr, "second")
        XCTAssertEqual(probes.v, ["first", "second"])
        guard case TransportError.refused("busy", "Too many connections.")? = first.v else {
            return XCTFail("wrong error: \(String(describing: first.v))")
        }
    }

    /// #827 QA: the session list's refresh turned away "busy" tries again after the poll's failure
    /// backoff (it stuck on "Host busy"); a gate refusal, an unreachable host and a cancel hold.
    func testOnlyABusyRefreshRetries() async throws {
        let accepted = Box(0)
        let listener = try await refusingServer(#"{"code":"busy","message":"Host busy"}"#, accepted: accepted)
        defer { listener.cancel() }
        do {
            _ = try await ProsperTransport(host: "127.0.0.1", port: listener.port!.rawValue).listSessions()
            XCTFail("busy")
        } catch {
            XCTAssertEqual(SessionListView.retryWait(error), SessionPoll.failureBackoff)
            XCTAssertEqual(TransportError.message(error, host: "Studio"), "Host busy", "shown meanwhile")
        }
        XCTAssertNil(SessionListView.retryWait(TransportError.refused(code: "not_owner", message: "no")))
        XCTAssertNil(SessionListView.retryWait(TransportError.hostUnreachable("timed out")))
        XCTAssertNil(SessionListView.retryWait(TransportError.server("Host busy")))
        XCTAssertNil(SessionListView.retryWait(CancellationError()))
    }

    /// #827: the keyboard's Commands panel shows a gate refusal as written, never "Mac not reachable".
    func testTheKeyboardsReachShowsARefusalAsWritten() async throws {
        let accepted = Box(0)
        let listener = try await refusingServer(notOwner, accepted: accepted)
        defer { listener.cancel() }
        let port = listener.port!.rawValue
        do {
            _ = try await CommandsSession.reach(["127.0.0.1"]) { ProsperTransport(host: $0, port: port) }()
            XCTFail("refused")
        } catch {
            XCTAssertEqual(CommandsSession.copy(error.localizedDescription), "This Mac belongs to another tailnet user.")
        }
        XCTAssertEqual(accepted.v, 1)
    }

    /// A 0x13 without "code" is the Mac's own error, as before #827: `.server`, its message.
    func testAnErrorWithoutACodeIsStillServer() async throws {
        let accepted = Box(0)
        let listener = try await refusingServer(#"{"message":"history is off"}"#, accepted: accepted)
        defer { listener.cancel() }
        let t = ProsperTransport(host: "127.0.0.1", port: listener.port!.rawValue)
        for op in [{ _ = try await t.history() }, { _ = try await t.listSessions() }] as [() async throws -> Void] {
            do { try await op(); XCTFail("an error") } catch {
                guard case TransportError.server(let m) = error else { return XCTFail("wrong error: \(error)") }
                XCTAssertEqual(m, "history is off")
            }
        }
    }
}

/// #2944: `connect` refuses a connection that does not go through Tailscale. No simulator has a tunnel, so
/// loopback, allowed there for the fakes, is refused here (`allowsLoopback` off).
@MainActor
final class TailnetRuleTests: XCTestCase {
    override func setUp() async throws { ProsperTransport.allowsLoopback = false }
    override func tearDown() async throws { ProsperTransport.allowsLoopback = true }

    /// A loopback Mac: `reply` answers whatever it is sent, on a connection it can also drop.
    private final class Mac {
        let listener: NWListener
        let wire = Wire(), accepted = Box(0), ended = Box(0), open = Box<NWConnection?>(nil)
        var transport: ProsperTransport {
            let t = ProsperTransport(host: "127.0.0.1", port: listener.port!.rawValue)
            t.watchSilence = 2   // a request that does go through ends
            t.replyDeadline = 2
            return t
        }

        init(_ reply: Data) throws {
            let wire = wire, accepted = accepted, ended = ended, open = open
            listener = try loopbackServer { c in
                accepted.v += 1
                open.v = c
                var answered = false
                func read() {
                    c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, err in
                        if let d {
                            wire.bytes.append(d)
                            if !answered { c.send(content: reply, completion: .idempotent) }
                            answered = true
                        }
                        if done || err != nil { ended.v += 1 } else { read() }
                    }
                }
                read()
            }
        }
    }

    private func until(_ what: String, _ ok: () -> Bool) async throws {
        let end = Date().addingTimeInterval(5)
        while !ok() {
            if Date() > end { return XCTFail("timed out waiting for: \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func mac(_ type: UInt8 = 0x11, _ payload: String = "[]") async throws -> Mac {
        let mac = try Mac(FrameCodec.encode(type, Data(payload.utf8)))
        try await until("listening") { (mac.listener.port?.rawValue ?? 0) != 0 }
        return mac
    }

    func testEveryRequestIsRefusedAndSendsNothing() async throws {
        let mac = try await mac()
        defer { mac.listener.cancel() }
        let clip = ClipboardUpload(id: UUID(), date: Date(), data: Data("secret".utf8), kind: "text", live: true)
        let requests: [(String, (ProsperTransport) async throws -> Void)] = [
            ("list", { _ = try await $0.listSessions() }),
            ("kill", { try await $0.kill(name: "a") }),
            ("attach", { _ = try await $0.attach(name: "a", cols: 80, rows: 24) }),
            ("create", { _ = try await $0.create(name: "a", command: ["ls"], cols: 80, rows: 24, group: nil) }),
            ("clip push", { _ = try await $0.clipboardUpload(clip) }),
            ("clip pull", { _ = try await $0.clipboardItem(id: "a", max: 9, maxSide: nil) }),
            ("handshake", { _ = try await $0.machineInfo() }),
            ("ctl", { _ = try await $0.ctl(argv: ["ls"]) }),
            ("ctl stream", { for try await _ in $0.ctlStream(argv: ["ls"]) {} }),
            ("chat", { for try await _ in $0.chat([]) {} }),
            ("watch", { for try await _ in $0.watch(device: "d") {} }),
        ]
        for (name, request) in requests {
            do {
                try await request(mac.transport)
                XCTFail("\(name) went through")
            } catch {
                guard case TransportError.notTailscale(.ownOutside) = error else { XCTFail("\(name): \(error)"); continue }
            }
        }
        try await until("each closed by connect") { mac.ended.v == requests.count }
        XCTAssertEqual(mac.ended.v, requests.count)
        XCTAssertEqual(mac.accepted.v, requests.count)
        XCTAssertEqual(mac.wire.bytes, Data(), "not one byte")
    }

    /// The simulator's exception needs loopback on both sides.
    func testOnlyBothSidesOnLoopbackAreLoopback() {
        func end(_ s: String) -> NWEndpoint {
            .hostPort(host: s.contains(":") ? .ipv6(IPv6Address(s)!) : .ipv4(IPv4Address(s)!), port: 1)
        }
        for (own, peer, want) in [("127.0.0.1", "127.0.0.1", true), ("127.0.0.1", "127.9.9.9", true), ("::1", "::1", true),
                                  ("::ffff:127.0.0.1", "::1", true), ("127.0.0.1", "192.168.1.5", false), ("192.168.1.5", "127.0.0.1", false),
                                  ("::1", "::2", false), ("fe80::1", "::1", false), ("128.0.0.1", "128.0.0.1", false)] {
            let path = TailnetPath(local: end(own), remote: end(peer), interfaces: [])
            XCTAssertEqual(path.isLoopback, want, "\(own) \(peer)")
            ProsperTransport.allowsLoopback = true
            XCTAssertEqual(ProsperTransport.refusal(path), want ? nil : .ownOutside, "\(own) \(peer)")
            ProsperTransport.allowsLoopback = false
            XCTAssertEqual(ProsperTransport.refusal(path), .ownOutside, "\(own) \(peer), with the exception off")
        }
        XCTAssertFalse(TailnetPath(local: nil, remote: nil, interfaces: []).isLoopback)
        XCTAssertFalse(TailnetPath(local: end("::1"), remote: nil, interfaces: []).isLoopback)
    }

    func testTheWalkGoesOnToAGoodAddress() async throws {
        let bad = try await mac(), good = try await mac()
        defer { bad.listener.cancel(); good.listener.cancel() }
        let (_, addr) = try await connectFirst(["bad", "good"]) { addr -> [DchSession] in
            await MainActor.run { ProsperTransport.allowsLoopback = addr == "good" }
            return try await (addr == "good" ? good : bad).transport.listSessions()
        }
        XCTAssertEqual(addr, "good")
        XCTAssertEqual(bad.accepted.v, 1)
        XCTAssertEqual(bad.wire.bytes, Data())
    }

    /// No answer from a later address does not hide it; any other answer does.
    func testWhichErrorIsShownWhenNoAddressWorks() async {
        let off = TransportError.notTailscale(.ownOutside), silent = TransportError.hostUnreachable("timed out")
        for (errors, want) in [([off, silent], off), ([silent, off], off), ([off, silent, silent], off), ([silent], silent),
                               ([off, .server("off")], .server("off")), ([off, .notTailscale(.peerOutside)], .notTailscale(.peerOutside))] {
            let left = Box(errors)
            do {
                _ = try await connectFirst(errors.map { _ in "a" }, interfaces: { Self.on }) { _ -> Int in throw left.v.removeFirst() }
                XCTFail("no address works")
            } catch { XCTAssertEqual("\(error)", "\(want)") }
            XCTAssertEqual(left.v.count, 0, "every address was tried")
        }
    }

    // MARK: #3275: Tailscale off, so no address answers

    private nonisolated static let wifi: TailnetPath.Interfaces = [("lo0", [127, 0, 0, 1]), ("en0", [192, 168, 1, 5])]
    private nonisolated static let on = wifi + [("utun4", [100, 64, 0, 1])]

    func testOffIsNoTunnelWithATailscaleAddress() {
        let six: [UInt8] = [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0] + [UInt8](repeating: 1, count: 10)
        for (list, off, why) in [
            ([], false, "not read"), (Self.wifi, true, "Wi-Fi alone"), (Self.on, false, "IPv4"), (Self.wifi + [("utun4", six)], false, "IPv6"),
            (Self.wifi + [("pdp_ip0", [100, 64, 0, 1])], true, "a carrier's address in the same range"),
            (Self.wifi + [("utun2", [10, 8, 0, 2])], true, "another VPN"),
            (Self.on + [("utun2", [10, 8, 0, 2])], false, "Tailscale beside another VPN"),
        ] as [(TailnetPath.Interfaces, Bool, String)] {
            XCTAssertEqual(TailnetPath.isOff(list), off, why)
        }
    }

    /// Every request goes through `connect`. Nothing listens on port 1.
    func testAConnectionThatFailsSaysTailscaleIsOff() async {
        let t = ProsperTransport(host: "127.0.0.1", port: 1)
        XCTAssertEqual(t.interfaces().map(\.name), TailnetPath.interfaces().map(\.name), "the device's own, unless a test says otherwise")
        for (list, loopback, off) in [(Self.wifi, false, true), (Self.on, false, false), ([], false, false), (Self.wifi, true, false)]
            as [(TailnetPath.Interfaces, Bool, Bool)] {
            t.interfaces = { list }
            ProsperTransport.allowsLoopback = loopback
            do {
                _ = try await t.connect(timeout: 0.3)
                XCTFail("nothing listens")
            } catch {
                XCTAssertEqual("\(error)", "\(off ? TransportError.notTailscale(.ownOutside) : .hostUnreachable("timed out"))", "\(list) \(loopback)")
            }
        }
    }

    /// The walk's own deadline ends an address before `connect` does.
    func testAWalkNoAddressAnsweredSaysTailscaleIsOff() async {
        for (list, off) in [(Self.wifi, true), (Self.on, false), ([], false)] as [(TailnetPath.Interfaces, Bool)] {
            do {
                _ = try await connectFirst(["a", "b"], timeout: 0.05, interfaces: { list }) { _ in try await Task.sleep(nanoseconds: 2_000_000_000) }
                XCTFail("nothing answers")
            } catch {
                XCTAssertEqual(TransportError.message(error, host: "Studio").contains("Turn on Tailscale on this device."), off, "\(list)")
                XCTAssertEqual((error as? TransportError).map { SessionListView.offersWake($0, server: nil) }, !off, "\(list)")
            }
        }
        // Unless a test says otherwise the list is the device's own, here this computer's, with or without Tailscale.
        let off = TailnetPath.isOff(TailnetPath.interfaces())
        do {
            _ = try await connectFirst(["a"]) { _ -> Int in throw TransportError.hostUnreachable("x") }
            XCTFail("an error")
        } catch { XCTAssertEqual("\(error)", "\(off ? TransportError.notTailscale(.ownOutside) : .hostUnreachable("x"))", "the default list") }
        // What the Mac itself said stays.
        do {
            _ = try await connectFirst(["a"], interfaces: { Self.wifi }) { _ -> Int in throw TransportError.server("off") }
            XCTFail("an error")
        } catch { XCTAssertEqual("\(error)", #"server("off")"#) }
    }

    /// Tailscale switched on: the list's poll dials again by itself, and lists.
    func testThePollRecoversOnceTailscaleIsOn() async {
        let list = Box(Self.wifi), down = Box<TransportError?>(nil), dials = Box(0), waits = Box<[TimeInterval]>([])
        func refresh() async {   // as SessionListView's: `unreachable` is set for `isDown` alone
            dials.v += 1
            let interfaces = list.v
            do {
                _ = try await connectFirst(["a"], interfaces: { interfaces }) { _ in
                    if TailnetPath.isOff(interfaces) { throw TransportError.hostUnreachable("timed out") }
                }
                down.v = nil
            } catch { down.v = (error as? TransportError).flatMap { $0.isDown ? $0 : nil } }
        }
        await refresh()
        guard case .notTailscale(.ownOutside)? = down.v else { return XCTFail("\(String(describing: down.v))") }
        await Task { @MainActor in
            await SessionPoll.run(DownMac(error: .notConnected), mode: .live, first: SessionPoll.failureBackoff, shown: { [] }, ready: { true },
                                  apply: { _ in }, refused: { XCTFail("\($0)") }, down: { down.v != nil }, redial: refresh, sleep: { wait in
                waits.v.append(wait)
                if waits.v.count == 2 { list.v = Self.on }
                if down.v == nil || waits.v.count > 5 { withUnsafeCurrentTask { $0?.cancel() } }
            })
        }.value
        XCTAssertNil(down.v)
        XCTAssertEqual(dials.v, 3, "the first, one still off, one on")
        XCTAssertEqual(waits.v.prefix(2), [SessionPoll.failureBackoff, SessionPoll.failureBackoff])
    }

    /// Tailscale off in the middle of a session: it goes on trying, and what was typed meanwhile arrives
    /// once Tailscale is back.
    func testASessionKeepsTryingAndKeepsWhatWasTyped() async throws {
        let mac = try await mac(0x10, "$ ")
        defer { mac.listener.cancel() }
        ProsperTransport.allowsLoopback = true
        let conn = SessionConnection(transport: mac.transport, session: DchSession(name: "t", alias: nil))
        defer { conn.close() }
        let shown = Box(0)
        conn.onBytes = { _ in shown.v += 1 }
        conn.start(cols: 80, rows: 24)
        try await until("live") { shown.v == 1 && conn.state == .connected }

        ProsperTransport.allowsLoopback = false
        mac.open.v?.cancel()
        try await until("dropped") { conn.state != .connected }
        let before = mac.wire.bytes
        conn.send(Array("ls".utf8)[...])
        try await until("two refused attempts") { mac.accepted.v >= 3 }
        if case .failed(let why) = conn.state { XCTFail("gave up: \(why)") }
        XCTAssertEqual(conn.queuedByteCount, 2)
        XCTAssertEqual(mac.wire.bytes, before, "nothing sent on a refused connection")

        ProsperTransport.allowsLoopback = true
        try await until("typed text arrives") { mac.wire.input == [Array("ls".utf8)] }
        XCTAssertEqual(conn.state, .connected)
    }

    /// The list's stream opens again by itself too.
    func testTheWatchComesBack() async throws {
        let mac = try await mac()
        defer { mac.listener.cancel() }
        SessionWatch.reopen = 0.05
        defer { SessionWatch.reopen = 1 }
        let lists = Box(0)
        let run = Task { await SessionWatch.run(mac.transport, device: "d") { _ in lists.v += 1 } }
        try await until("two refused attempts") { mac.accepted.v >= 2 }
        XCTAssertEqual(mac.wire.bytes, Data())
        ProsperTransport.allowsLoopback = true
        try await until("a list") { lists.v == 1 }
        run.cancel()
        let polls = await run.value
        XCTAssertFalse(polls, "not handed to the poll as a refusal")
    }

    func testWhatIsShown() async throws {
        let phone = "Can't reach Studio. Turn on Tailscale on this device. If it is on, use the Tailscale address of Studio."
        let address = "Can't reach Studio. Its address is not a Tailscale address, so Prosper does not connect to it."
        for (why, line, short) in [(.ownUnreadable, phone, "Turn on Tailscale"), (.ownOutside, phone, "Turn on Tailscale"),
                                   (.notOnTunnel, phone, "Turn on Tailscale"), (.peerUnreadable, address, "Not a Tailscale address"),
                                   (.peerOutside, address, "Not a Tailscale address")] as [(TailnetPath.Refusal, String, String)] {
            let e = TransportError.notTailscale(why)
            XCTAssertEqual(TransportError.message(e, host: "Studio"), line)
            XCTAssertEqual(e.localizedDescription, line.replacingOccurrences(of: "Studio", with: "this host"))
            XCTAssertEqual(why.short, short)
            XCTAssertFalse(e.isRefusal)
            XCTAssertTrue(e.isDown, "the list's poll dials again")
            XCTAssertNil(SessionListView.retryWait(e))
            for server in [nil, "prosper", "dch"] { XCTAssertFalse(SessionListView.offersWake(e, server: server), "waking changes nothing") }
        }
        let silent = TransportError.hostUnreachable("timed out")
        XCTAssertTrue(silent.isDown)
        XCTAssertTrue(SessionListView.offersWake(silent, server: nil))
        XCTAssertTrue(SessionListView.offersWake(silent, server: "prosper"))
        XCTAssertFalse(SessionListView.offersWake(silent, server: "dch"), "a dch host has no wake")
        for e in [TransportError.server("no"), .refused(code: "denied", message: "no"), .protocolError("x"), .notConnected] {
            XCTAssertFalse(e.isDown, "\(e)")
            XCTAssertFalse(SessionListView.offersWake(e, server: nil), "\(e)")
        }

        let mac = try await mac()
        defer { mac.listener.cancel() }
        let port = mac.listener.port!.rawValue
        do {
            _ = try await CommandsSession.reach(["127.0.0.1"]) { ProsperTransport(host: $0, port: port) }()
            XCTFail("refused")
        } catch { XCTAssertEqual(error.localizedDescription, "Turn on Tailscale", "the keyboard's line") }
    }

    /// The session list as a person sees it: the Wake card for a Mac that says nothing, the plain line alone
    /// when Tailscale is off.
    func testTheListShowsNoWakeCard() async throws {
        // SwiftUI builds its accessibility nodes only for an assistive client (as in ContextBarTests).
        let sym = try XCTUnwrap(dlsym(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW), "_AXSSetAutomationEnabled"))
        let automation = unsafeBitCast(sym, to: (@convention(c) (Bool) -> Void).self)
        automation(true)
        defer { automation(false) }
        func labels(_ o: NSObject, _ depth: Int = 0) -> [String] {
            guard depth < 60 else { return [] }
            var kids = (o.accessibilityElements as? [NSObject]) ?? []
            let n = o.accessibilityElementCount()
            if n > 0, n != NSNotFound { kids += (0..<n).compactMap { o.accessibilityElement(at: $0) as? NSObject } }
            if let v = o as? UIView { kids += v.subviews }
            return [o.accessibilityLabel].compactMap { $0 } + kids.flatMap { labels($0, depth + 1) }
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let suite = "tailnet-rule-tests", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let wake = "Connect once while the Mac is awake to enable remote wake."
        for (error, card) in [(TransportError.hostUnreachable("timed out"), true), (.notTailscale(.ownOutside), false), (.notTailscale(.peerOutside), false)] {
            // No address: the list asks the transport it was given, so nothing is dialled.
            let mac = Machine(name: "Studio", addresses: []), store = MachineStore(defaults: defaults)
            store.machines = [mac]
            let window = UIWindow(windowScene: scene)
            defer { window.isHidden = true }
            window.rootViewController = UIHostingController(rootView: NavigationStack {
                SessionListView(transport: DownMac(error: error), title: "Studio", machine: mac, store: store,
                                account: AccountStore(stored: .some(nil), channelDefaults: defaults))
            })
            window.makeKeyAndVisible()
            let line = TransportError.message(error, host: "Studio")
            try await until("the line for \(error)") { labels(window).contains { $0.contains(line) } }
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(labels(window).contains(wake), card, "\(error)")
        }
    }

    private final class DownMac: SessionTransport {
        let error: TransportError
        init(error: TransportError) { self.error = error }
        func listSessions() async throws -> [DchSession] { throw error }
        func attach(name: String, cols: Int, rows: Int) async throws -> TerminalStream { throw error }
        func create(name: String?, command: [String], cols: Int, rows: Int, group: String?) async throws -> TerminalStream { throw error }
        func kill(name: String) async throws {}
        func rename(name: String, alias: String?) async throws {}
    }

    /// One place opens connections to a Mac, private to the transport, and the rule's `open` alone calls it.
    func testNothingGoesRoundTheRule() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var opens: [String] = [], dials: [String] = [], hidden: [String] = [], checks: Set<String> = []
        for dir in ["Sources", "Keyboard", "KeyboardBulgarian", "Share", "Widgets", "SafariExtension"] {
            for case let url as URL in try XCTUnwrap(FileManager.default.enumerator(at: app.appendingPathComponent(dir), includingPropertiesForKeys: nil))
            where url.pathExtension == "swift" {
                let source = try String(contentsOf: url, encoding: .utf8)
                func count(_ s: String) -> [String] { Array(repeating: url.lastPathComponent, count: source.components(separatedBy: s).count - 1) }
                opens += count("NWConnection(") + count("NWConnectionGroup(") + count("NWConnection.init")
                dials += count("dialBeforeRule(")
                hidden += count("private func dialBeforeRule(")
                checks.formUnion(count("keyCheck"))
            }
        }
        XCTAssertEqual(opens, ["ProsperTransport.swift"])
        XCTAssertEqual(dials, ["ProsperTransport.swift", "ProsperTransport.swift"], "its own line and the rule's `open`")
        XCTAssertEqual(hidden, ["ProsperTransport.swift"], "nobody outside can call it")
        XCTAssertEqual(checks, ["ProsperTransport.swift"], "it decides which key is taken: set by tests alone")
    }
}

/// #2944: which connections count as Tailscale's.
@MainActor
final class TailnetPathTests: XCTestCase {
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

    /// In the simulator alone (`allowsLoopback`): the fake Macs of these tests and of QA.
    func testAnOrdinaryConnectionStillReachesLoopback() async throws {
        let got = Box(Data())
        let reply = FrameCodec.encode(0x18, Data(#"{"device_id":"d"}"#.utf8))
        let l = try loopbackServer { c in
            func read() {
                c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, err in
                    got.v.append(d ?? Data())
                    if d != nil { c.send(content: reply, completion: .idempotent) }
                    if !done, err == nil { read() }
                }
            }
            read()
        }
        defer { l.cancel() }
        let end = Date().addingTimeInterval(5)
        while (l.port?.rawValue ?? 0) == 0, Date() < end { try await Task.sleep(nanoseconds: 10_000_000) }
        let t = ProsperTransport(host: "127.0.0.1", port: l.port!.rawValue)
        let conn = try await t.connect()
        XCTAssertEqual(conn.parameters.prohibitedInterfaceTypes ?? [], [])
        conn.cancel()
        let answer = try await t.machineInfo()
        XCTAssertEqual(answer?.deviceId, "d")
        XCTAssertEqual(got.v, FrameCodec.encode(0x08, ProsperTransport.machineInfoRequest))
    }
}
