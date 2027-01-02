import XCTest
import Network
@testable import Prosper

/// #775: the session list pushed over the Mac's 0x2e watch stream: the gate, the frames, the
/// silence that counts as dead, the refusals that fall back to the poll, and the socket closed
/// with the task. A loopback Mac only.
@MainActor
final class SessionWatchTests: XCTestCase {
    private var saved: (UserDefaults, TimeInterval, String?)!
    private var defaults: UserDefaults!
    private let a = DchSession(name: "a", state: "idle"), b = DchSession(name: "b", state: "working")

    override func setUp() async throws {
        saved = (SidekickSync.defaults, SessionWatch.reopen, UserDefaults.standard.string(forKey: UpdateMode.key))
        defaults = UserDefaults(suiteName: "session-watch-tests")!
        defaults.removePersistentDomain(forName: "session-watch-tests")
        SidekickSync.defaults = defaults
        SessionWatch.reopen = 0.05
    }

    override func tearDown() async throws {
        SidekickSync.offer([], over: SidekickSpy())
        (SidekickSync.defaults, SessionWatch.reopen) = (saved.0, saved.1)
        UserDefaults.standard.set(saved.2, forKey: UpdateMode.key)
        defaults.removePersistentDomain(forName: "session-watch-tests")
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 5, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { XCTFail("timed out waiting for: \(what)"); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private static let listA = #"[{"name":"a","state":"idle"}]"#
    private static let listAB = #"[{"name":"a","state":"idle"},{"name":"b","state":"working"}]"#
    private static let listB = #"[{"name":"b","state":"working"}]"#

    /// The stream run as the list's task does, each list it applies collected.
    private func run(_ t: SessionTransport, _ lists: Box<[[DchSession]]>) -> Task<Bool, Never> {
        Task { await SessionWatch.run(t, device: "phone-1") { lists.v.append($0) } }
    }

    // MARK: The gate

    /// Only Real-time on a Mac listing "watch": Battery saver, Low Power Mode and a Mac without
    /// it keep the poll.
    func testOnlyRealTimeOnAMacListingWatchOpensTheStream() {
        XCTAssertEqual(SessionVerb.offered(["watch", "sidekick"]), [.watch, .sidekick])
        XCTAssertTrue(SessionWatch.wanted([.watch], .live))
        XCTAssertFalse(SessionWatch.wanted([.watch], .saver), "Battery saver polls")
        XCTAssertFalse(SessionWatch.wanted([.watch], UpdateMode.resolve(stored: "live", lowPower: true)), "Low Power Mode polls")
        XCTAssertFalse(SessionWatch.wanted(SessionVerb.offered(["sidekick", "history", "library"]), .live), "no watch, no stream")
        XCTAssertFalse(SessionWatch.wanted([], .live), "an older Mac lists no ops")
    }

    /// A transport without the stream (the demo, the test stubs) refuses it: the poll runs.
    func testATransportWithoutTheStreamFallsBackToThePoll() async {
        let refused = await SessionWatch.run(SidekickSpy(), device: nil) { _ in XCTFail("no list") }
        XCTAssertTrue(refused)
    }

    // MARK: The stream

    func testASnapshotThenAChangeUpdatesTheList() async throws {
        let mac = try await WatchMac { _, c in
            send(c, 0x11, Self.listA)
            send(c, 0x14, #"{"sidekick":{"pattern":"-qa","updated":0}}"#)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { send(c, 0x11, Self.listAB) }
        }
        defer { mac.listener.cancel() }
        let lists = Box<[[DchSession]]>([])
        let task = run(try await mac.transport(), lists)
        try await waitUntil("the change") { lists.v.count == 2 }
        XCTAssertEqual(lists.v, [[a], [a, b]])
        XCTAssertEqual(mac.requests.v.first?.0, 0x2e)
        let sent = mac.requests.v.first.flatMap { (try? JSONSerialization.jsonObject(with: $0.1)) as? NSDictionary }
        XCTAssertEqual(sent, ["device_id": "phone-1"])
        task.cancel()
        _ = await task.value
    }

    /// The Mac's pattern lands with its own stamp; an older one leaves the phone's, and the
    /// phone's newer one goes to the Mac over 0x2d.
    func testTheSidekickFrameIsAdopted() async throws {
        defaults.set("-mine", forKey: DchSession.sidekickKey)
        defaults.set(100, forKey: SidekickSync.updatedKey)
        let mac = try await WatchMac { _, c in
            send(c, 0x11, Self.listA)
            send(c, 0x14, #"{"sidekick":{"pattern":" -mac ","updated":200}}"#)
        }
        defer { mac.listener.cancel() }
        let task = run(try await mac.transport(), Box([]))
        try await waitUntil("adopted") { SidekickSync.local().pattern == " -mac " }
        XCTAssertEqual(SidekickSync.local(), SidekickValue(pattern: " -mac ", updated: 200))
        task.cancel()
        _ = await task.value

        XCTAssertEqual(ProsperTransport.decodeWatchOk(Data("{}".utf8)), .heartbeat)
        XCTAssertEqual(ProsperTransport.decodeWatchOk(Data(#"{"sidekick":"x"}"#.utf8)), .heartbeat, "unreadable: no pattern")
        XCTAssertEqual(ProsperTransport.decodeWatchOk(Data(#"{"sidekick":{"pattern":"x","updated":true}}"#.utf8)), .heartbeat)

        let spy = SidekickSpy()
        SidekickSync.offer([.sidekick, .watch], over: spy)
        SidekickSync.pushed(SidekickValue(pattern: "-old", updated: 150))
        try await waitUntil("ours sent") { !SidekickSync.running && spy.sent.count == 1 }
        XCTAssertEqual(spy.sent, [SidekickValue(pattern: " -mac ", updated: 200)])
        XCTAssertEqual(SidekickSync.local().pattern, " -mac ", "the older one is not taken")
    }

    /// #1769: `groups` wins over `sidekick` and is stored; without it (an older Mac), the sidekick as before.
    func testTheGroupsFrameWinsAndIsStored() async throws {
        let mac = try await WatchMac { _, c in
            send(c, 0x11, Self.listA)
            send(c, 0x14, #"{"sidekick":{"pattern":"-qa","updated":1},"groups":{"groups":[{"id":"g7","name":"Reviewers","pattern":"-rev"}],"updated":1}}"#)
        }
        defer { mac.listener.cancel() }
        let task = run(try await mac.transport(), Box([]))
        try await waitUntil("stored") { defaults.data(forKey: SidekickSync.groupsKey) != nil }
        XCTAssertEqual(DchSession.groups(defaults.data(forKey: SidekickSync.groupsKey), sidekick: "-qa"),
                       [SessionGroup(id: "g7", name: "Reviewers", pattern: "-rev")])
        XCTAssertEqual(SidekickSync.local().updated, 0, "the sidekick is ignored")
        task.cancel()
        _ = await task.value

        XCTAssertEqual(ProsperTransport.decodeWatchOk(Data(#"{"groups":{"groups":[],"updated":0}}"#.utf8)), .groups([]))
        XCTAssertEqual(ProsperTransport.decodeWatchOk(Data(#"{"sidekick":{"pattern":"-qa","updated":5}}"#.utf8)),
                       .sidekick(SidekickValue(pattern: "-qa", updated: 5)), "no groups: the sidekick")
        XCTAssertEqual(ProsperTransport.decodeWatchOk(Data(#"{"sidekick":{"pattern":"-qa","updated":5},"groups":7}"#.utf8)),
                       .sidekick(SidekickValue(pattern: "-qa", updated: 5)), "unreadable groups: the sidekick")
    }

    /// In Real-time a Mac listing "watch" sends its pattern on the stream: connect sends no 0x2d.
    /// Battery saver, or no stream, keeps it.
    func testTheStreamReplacesTheConnectSync() async throws {
        UserDefaults.standard.set("live", forKey: UpdateMode.key)
        let spy = SidekickSpy()
        SidekickSync.offer([.sidekick, .watch], over: spy)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(spy.sent.count, 0)
        UserDefaults.standard.set("saver", forKey: UpdateMode.key)
        SidekickSync.offer([.sidekick, .watch], over: spy)
        try await waitUntil("Battery saver syncs") { !SidekickSync.running && spy.sent.count == 1 }
        UserDefaults.standard.set("live", forKey: UpdateMode.key)
        SidekickSync.offer([.sidekick], over: spy)
        try await waitUntil("a refused stream syncs") { !SidekickSync.running && spy.sent.count == 2 }
    }

    /// Heartbeats keep a stream that sends no list alive past the silence limit; silence past
    /// it is a dead stream, opened again, and the new one's list lands.
    func testHeartbeatsKeepItAliveAndSilenceReopensIt() async throws {
        let mac = try await WatchMac { n, c in
            send(c, 0x11, n == 0 ? Self.listA : Self.listB)
            guard n == 0 else { return }
            for i in 1...6 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.15 * Double(i)) { send(c, 0x14, "{}") } }
        }
        defer { mac.listener.cancel() }
        let t = try await mac.transport()
        XCTAssertEqual(t.watchSilence, 60, "the shipped limit")
        t.watchSilence = 0.4
        let lists = Box<[[DchSession]]>([])
        let task = run(t, lists)
        try await Task.sleep(nanoseconds: 850_000_000)
        XCTAssertEqual(mac.requests.v.count, 1, "the heartbeats kept it alive")
        try await waitUntil("reopened after the silence") { lists.v.count == 2 }
        XCTAssertEqual(mac.requests.v.count, 2)
        XCTAssertEqual(lists.v, [[a], [b]])
        task.cancel()
        _ = await task.value
    }

    func testSilenceThrows() async throws {
        let mac = try await WatchMac { _, _ in }
        defer { mac.listener.cancel() }
        let t = try await mac.transport()
        t.watchSilence = 0.3
        let start = Date()
        do {
            for try await _ in t.watch(device: nil) { XCTFail("nothing was sent") }
            XCTFail("silence is no clean close")
        } catch let e as TransportError {
            guard case .hostUnreachable = e else { return XCTFail("wrong case: \(e)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        XCTAssertEqual(mac.requests.v.first?.1, Data("{}".utf8), "no device id: the Mac takes the address")
    }

    /// Error 0x13 (Agent Island off): back to the poll, never a reconnect loop.
    func testAnErrorFallsBackToThePoll() async throws {
        let mac = try await WatchMac { _, c in
            send(c, 0x13, #"{"message":"watch needs Agent Island listing Remote Terminal's sessions"}"#)
        }
        defer { mac.listener.cancel() }
        let lists = Box<[[DchSession]]>([])
        let refused = await run(try await mac.transport(), lists).value
        XCTAssertTrue(refused)
        XCTAssertEqual(lists.v, [])
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(mac.requests.v.count, 1, "not opened again")
    }

    /// #827: dch serve's gate refusal ends the stream for good (the poll shows it and waits for a
    /// refresh); "busy", the connection limit, is opened again on the usual backoff.
    func testAGateRefusalIsNotReopenedAndBusyIs() async throws {
        let accepted = Box(0)
        let gate = try await refusingServer(#"{"code":"tagged_peer","message":"Tagged devices can't connect."}"#, accepted: accepted)
        defer { gate.cancel() }
        let lists = Box<[[DchSession]]>([])
        let refused = await run(ProsperTransport(host: "127.0.0.1", port: gate.port!.rawValue), lists).value
        XCTAssertTrue(refused)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(accepted.v, 1, "not opened again")

        let busyCount = Box(0)
        let busy = try await refusingServer(#"{"code":"busy","message":"Too many connections."}"#, accepted: busyCount)
        defer { busy.cancel() }
        let task = run(ProsperTransport(host: "127.0.0.1", port: busy.port!.rawValue), lists)
        try await waitUntil("busy opened again") { busyCount.v >= 2 }
        task.cancel()
        let stopped = await task.value
        XCTAssertFalse(stopped, "busy is no refusal: only the cancel ended it")
    }

    /// The Mac closing the stream between frames (its island stopped): back to the poll too.
    /// One cut mid-frame is a dead stream, opened again.
    func testACleanCloseFallsBackToThePoll() async throws {
        let mac = try await WatchMac { n, c in
            if n == 0 {
                c.send(content: FrameCodec.encode(0x11, Data(Self.listA.utf8)).prefix(8), contentContext: .finalMessage,
                       isComplete: true, completion: .idempotent)
                return
            }
            send(c, 0x11, Self.listB)
            c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
        }
        defer { mac.listener.cancel() }
        let lists = Box<[[DchSession]]>([])
        let refused = await run(try await mac.transport(), lists).value
        XCTAssertTrue(refused)
        XCTAssertEqual(lists.v, [[b]], "the cut frame never applied")
        XCTAssertEqual(mac.requests.v.count, 2, "the cut one opened again, the clean close not")
    }

    /// #3626: the stream, as the poll: a wrong key is dialled again at once, and the next stream goes where that led.
    func testOnlyAKeyErrorIsDialledAgainAtOnce() async throws {
        for (error, dials) in [(.wrongKey("m"), true), (.noSecureAnswer, false), (.hostUnreachable("x"), false), (.notConnected, false)] as [(TransportError, Bool)] {
            let old = ShutMac(error), new = ShutMac(.hostUnreachable("x")), mac = Box(old), redials = Box(0)
            let task = Task { await SessionWatch.run(mac.v, device: nil, redial: { redials.v += 1; mac.v = new }) { _ in } }
            try await waitUntil("opened again") { old.opens + new.opens >= 2 }
            task.cancel()
            _ = await task.value
            XCTAssertEqual(redials.v, dials ? 1 : 0, "\(error)")
            XCTAssertEqual(old.opens == 1, dials, "\(error): the stream after it")
        }
    }

    /// #3626: with the card up no stream opens; the Mac is dialled once a backoff, and a good answer opens the stream at once.
    func testTheStreamWaitsForAMacThatIsDown() async throws {
        let backoff = SessionPoll.failureBackoff
        SessionPoll.failureBackoff = 0.5
        defer { SessionPoll.failureBackoff = backoff }
        let mac = ShutMac(.hostUnreachable("x")), down = Box(true), dials = Box<[Date]>([]), start = Date(), opened = Box<Date?>(nil)
        mac.onOpen = { if opened.v == nil { opened.v = Date() } }
        let task = Task {
            await SessionWatch.run(mac, device: nil, down: { down.v ? .hostUnreachable("x") : nil }, redial: {
                XCTAssertEqual(mac.opens, 0, "no stream while down")
                dials.v.append(Date())
                if dials.v.count == 3 { down.v = false }
            }) { _ in }
        }
        try await waitUntil("a stream") { opened.v != nil }
        task.cancel()
        _ = await task.value
        XCTAssertEqual(dials.v.count, 3)
        for (from, to) in zip([start] + dials.v, dials.v) { XCTAssertGreaterThanOrEqual(to.timeIntervalSince(from), 0.45, "a backoff apart") }
        XCTAssertLessThan(try XCTUnwrap(opened.v).timeIntervalSince(try XCTUnwrap(dials.v.last)), 0.4, "at once")
    }

    /// The list's task ending (background, a sheet, a pushed session) closes the socket: the
    /// Mac's cap of 4 streams per device never fills with dead ones.
    func testEndingTheTaskClosesTheSocket() async throws {
        let mac = try await WatchMac { _, c in send(c, 0x11, Self.listA) }
        defer { mac.listener.cancel() }
        let lists = Box<[[DchSession]]>([])
        let task = run(try await mac.transport(), lists)
        try await waitUntil("the snapshot") { lists.v.count == 1 }
        XCTAssertEqual(mac.closed.v, 0)
        task.cancel()
        let refused = await task.value
        XCTAssertFalse(refused, "cancelled is no refusal")
        try await waitUntil("the Mac sees the close") { mac.closed.v == 1 }
        XCTAssertEqual(mac.requests.v.count, 1)
    }
}

/// Every stream ends with `error`.
private final class ShutMac: SessionTransport {
    let error: TransportError
    var opens = 0, onOpen: () -> Void = {}
    init(_ error: TransportError) { self.error = error }
    func watch(device: String?) -> AsyncThrowingStream<WatchEvent, Error> {
        opens += 1
        onOpen()
        return AsyncThrowingStream { $0.finish(throwing: error) }
    }
    func listSessions() async throws -> [DchSession] { throw error }
    func attach(name: String, cols: Int, rows: Int) async throws -> TerminalStream { throw error }
    func create(name: String?, command: [String], cols: Int, rows: Int, group: String?) async throws -> TerminalStream { throw error }
    func kill(name: String) async throws {}
    func rename(name: String, alias: String?) async throws {}
}

private func send(_ c: NWConnection, _ type: UInt8, _ json: String) {
    c.send(content: FrameCodec.encode(type, Data(json.utf8)), completion: .idempotent)
}

/// A loopback Mac: each connection's first frame is recorded, then `serve` scripts that
/// connection, by its index. `closed` counts the connections whose phone end went away.
@MainActor
private final class WatchMac {
    let listener: NWListener
    let requests = Box<[(UInt8, Data)]>([])
    let closed = Box(0)

    init(_ serve: @escaping (Int, NWConnection) -> Void) async throws {
        let requests = requests, closed = closed
        listener = try loopbackServer { c in
            let buf = Box(Data())
            func read() {
                c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, err in
                    if let d { buf.v.append(d) }
                    if let frame = try? FrameCodec.pop(&buf.v) {
                        requests.v.append(frame)
                        serve(requests.v.count - 1, c)
                    }
                    if done || err != nil { closed.v += 1 } else { read() }
                }
            }
            read()
        }
        let end = Date().addingTimeInterval(3)
        while (listener.port?.rawValue ?? 0) == 0 {
            if Date() > end { throw XCTSkip("loopback listener never came up") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func transport() async throws -> ProsperTransport {
        ProsperTransport(host: "127.0.0.1", port: listener.port!.rawValue)
    }
}

/// A Mac that records each 0x2d and answers with what it was sent; no stream.
private final class SidekickSpy: SessionTransport {
    var sent: [SidekickValue] = []
    func sidekickSync(_ mine: SidekickValue) async throws -> SidekickValue { sent.append(mine); return mine }
    func listSessions() async throws -> [DchSession] { [] }
    func attach(name: String, cols: Int, rows: Int) async throws -> TerminalStream { throw TransportError.notConnected }
    func create(name: String?, command: [String], cols: Int, rows: Int, group: String?) async throws -> TerminalStream {
        throw TransportError.notConnected
    }
    func kill(name: String) async throws {}
    func rename(name: String, alias: String?) async throws {}
}
