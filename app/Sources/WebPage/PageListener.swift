import Foundation
import Network
import os

/// #3517: the clock. Settable for tests, so that none waits.
struct PageTime: Sendable {
    var nap: @Sendable (_ seconds: Double) async throws -> Void = { try await Task.sleep(for: .seconds($0), clock: .continuous) }
    /// Runs on while the phone sleeps.
    var now: @Sendable () -> ContinuousClock.Instant = { .now }

    /// `cut` has to make `work` end; it is called when that is not over in time.
    func within<T>(_ seconds: Double, _ cut: @escaping @Sendable () -> Void, _ work: () async throws -> T) async rethrows -> T {
        let alarm = Task { try await nap(seconds); cut() }
        defer { alarm.cancel() }
        return try await work()
    }
}

/// #3517: the page's port on this phone, on 127.0.0.1 and ::1 alone, and every connection to it carried to the Mac over a connection of
/// its own (`dial`, so with the same choice of the port and the same key check as all others). One is made for each opening.
@MainActor final class PageListener {
    enum Bound: Equatable { case ready, taken, unavailable }

    /// A port taken on either address is taken: "localhost" may be tried as ::1 first, and another
    /// app would get the answer. With no ::1 at all, nobody can hold it and "localhost" falls back
    /// to 127.0.0.1, so the wait goes on, unless the address names [::1] itself.
    static func verdict(v4: Bound, v6: Bound, host: String) -> Bound {
        if v4 == .taken || v6 == .taken { return .taken }
        return v4 == .ready && (v6 == .ready || host != "[::1]") ? .ready : .unavailable
    }

    /// What the Mac carries for one block.
    static let most = 16
    /// How many more may wait for a place, and how long; also how many may be silent at once.
    static let mostWaiting = 32, longestWait = 15.0
    /// For the first head of a connection, and for a refused one to read its answer.
    nonisolated static let headTime = 10.0
    /// A piece that nobody takes.
    nonisolated static let stuckAfter = 60.0

    /// Why a connection was not carried; nil: one was.
    var onTrouble: (PageTrouble?) -> Void = { _ in }
    /// The system took a socket that was ready.
    var onLost: () -> Void = {}

    private final class Peer: @unchecked Sendable {   // its fields on main only
        let nw: NWConnection
        var link: NWConnection?
        /// It has shown the cookie.
        var isKnown = false
        private(set) var isCut = false
        /// #3695: a request went up and nothing of its answer came yet.
        let asks = OSAllocatedUnfairLock(initialState: false)

        init(_ nw: NWConnection) { self.nw = nw }

        /// A reset, never an end: half an answer must not look whole.
        func cut() {
            isCut = true
            nw.forceCancel()
            link?.cancel()
        }
    }

    private let address: PageAddress, cookie: String, request: Data, time: PageTime
    private let dial: () async throws -> NWConnection
    private(set) var listeners: [NWListener] = [], bound: [Bound?] = [nil, nil]
    private var started: CheckedContinuation<Bound, Never>?
    private enum Phase { case starting, open, refusing, closed }
    private var phase = Phase.starting
    private var peers: [Peer] = []
    private var knocks = 0
    private var carried = 0, line: [(id: UUID, turn: CheckedContinuation<Bool, Never>)] = []

    init(_ address: PageAddress, block: String, session: String, cookie: String, time: PageTime, dial: @escaping () async throws -> NWConnection) throws {
        (self.address, self.cookie, self.time, self.dial) = (address, cookie, time, dial)
        request = try PageWire.request("carry", session, ["block": block, "port": Int(address.port)])
    }

    deinit { listeners.forEach { $0.cancel() } }

    // MARK: The port

    /// Ends when the port is ours on both addresses. With no ::1 on this phone at all nobody can hold it, and only a page of [::1] needs it.
    func start() async throws {
        let all = await withCheckedContinuation { done in
            started = done
            for (i, host) in (["127.0.0.1", "::1"] as [NWEndpoint.Host]).enumerated() {
                let p = NWParameters.tcp
                // Off, the second of our own two is "in use" on a real iPhone and on macOS; the simulator does not mind. On, the port is still
                // ours alone: one that another app holds is refused, and so is another app once we have it.
                p.allowLocalEndpointReuse = true
                p.requiredInterfaceType = .loopback
                p.requiredLocalEndpoint = .hostPort(host: host, port: NWEndpoint.Port(rawValue: address.port)!)
                guard let l = try? NWListener(using: p) else { return settle(i, .unavailable) }
                l.newConnectionHandler = { [weak self] c in MainActor.assumeIsolated { if let self { self.accept(c) } else { c.forceCancel() } } }
                l.stateUpdateHandler = { [weak self] s in MainActor.assumeIsolated { self?.changed(s, i) } }
                listeners.append(l)
            }
            listeners.forEach { $0.start(queue: .main) }
        }
        guard all == .ready, phase == .starting else {
            await close()
            throw all == .taken ? PageTrouble.portTaken : .noPort
        }
        phase = .open
    }

    /// `i`: 0 is 127.0.0.1, 1 is ::1.
    func changed(_ state: NWListener.State, _ i: Int) {
        switch state {
        case .ready: settle(i, .ready)
        case .failed(let e), .waiting(let e):
            if bound[i] == nil { return settle(i, e == .posix(.EADDRINUSE) ? .taken : .unavailable) }
            if bound[i] == .ready, phase != .closed { onLost() }
        default: break
        }
    }

    private func settle(_ i: Int, _ now: Bound) {
        bound[i] = now
        guard let v4 = bound[0], let v6 = bound[1] else { return }
        started?.resume(returning: Self.verdict(v4: v4, v6: v6, host: address.host))
        started = nil
    }

    /// Everything under way fails now. The port stays ours.
    func cutAll() {
        peers.forEach { $0.cut() }
        let all = line
        line = []
        all.forEach { $0.turn.resume(returning: false) }
    }

    /// #3695: until no connection waits for an answer, 2 s at most. Half a second at least: what a page sends on leaving comes a little
    /// after it is gone. WebKit keeps idle connections open, so those do not count.
    func answered() async {
        for _ in 0..<4 {
            try? await time.nap(0.5)
            if !peers.contains(where: { $0.asks.withLock { $0 } }) { return }
        }
    }

    /// From now on nobody is let in; the port stays ours, so nobody else gets what still comes.
    func refuse() {
        if phase != .closed { phase = .refusing }
        cutAll()
    }

    /// Until nobody came for half a second. After ten of those it ends all the same: another app must not keep the port open.
    func quiet() async {
        for _ in 0..<10 {
            let seen = knocks
            try? await time.nap(0.5)
            if knocks == seen { return }
        }
    }

    /// Ends when both sockets are gone: sooner, the next bind could find the port taken by ourselves.
    func close() async {
        phase = .closed
        cutAll()
        started?.resume(returning: .unavailable)
        started = nil
        let all = listeners
        listeners = []
        for l in all {
            await withCheckedContinuation { done in
                if case .cancelled = l.state { return done.resume() }
                l.stateUpdateHandler = { if case .cancelled = $0 { done.resume() } }
                l.cancel()
            }
        }
    }

    // MARK: One connection

    private func accept(_ nw: NWConnection) {
        knocks += 1
        let peer = Peer(nw)
        nw.start(queue: DispatchQueue(label: "prosper.page"))
        guard phase == .open else { return peer.cut() }
        // The oldest silent one goes, not the new one: silent ones must not keep the page out.
        let silent = peers.filter { !$0.isKnown }
        if silent.count >= Self.mostWaiting { silent[0].cut() }
        peers.append(peer)
        Task {
            await serve(peer)
            peers.removeAll { $0 === peer }
        }
    }

    private func serve(_ peer: Peer) async {
        let nw = peer.nw, time = time
        var gate = PageGate(cookie: cookie), first = Data()
        do {
            try await time.within(Self.headTime, { nw.forceCancel() }) {
                while first.isEmpty {
                    let chunk = try await FrameCodec.receive(nw)
                    guard !chunk.isEmpty else { throw CancellationError() }
                    first = try gate.take(chunk)
                }
            }
        } catch is PageGate.Refused {
            return await Self.forbid(nw, time)
        } catch {
            return peer.cut()
        }
        peer.isKnown = true
        peer.asks.withLock { $0 = true }
        guard await place() else { return peer.cut() }
        defer { leavePlace() }
        do {
            guard let (link, buf) = try await begin(peer, first.prefix(PageWire.piece)) else { return }
            onTrouble(nil)
            await Self.pump(nw, link, gate, first.dropFirst(PageWire.piece), buf, peer.asks, time) { [weak self] error in
                Task { @MainActor in if !peer.isCut { self?.linkGone(error) } }
            }
        } catch {
            guard !peer.isCut else { return }
            peer.cut()
            if case PageTrouble.mac = error { onTrouble(error as? PageTrouble) } else { linkGone(error) }
        }
    }

    /// Nothing that is under way will get an answer any more: better told now than after the system's own half minute.
    private func linkGone(_ error: any Error) {
        cutAll()
        onTrouble(.link(error))
    }

    /// The Mac's yes to a `carry`, and what came behind it. nil: it was cut meanwhile. The first piece goes along, which saves a round trip;
    /// the Mac throws it away when it refuses, so it can go again. It frees a place a little after we do: then `full` is asked again.
    private func begin(_ peer: Peer, _ piece: Data) async throws -> (NWConnection, Data)? {
        let end = time.now() + .seconds(Self.longestWait)
        while true {
            let link = try await dial()
            guard !peer.isCut else { link.cancel(); return nil }
            peer.link = link
            do {
                var buf = Data()
                try await time.within(PageWire.limit, { link.cancel() }) {
                    link.send(content: request + FrameCodec.encode(ProsperTransport.F.data, piece), completion: .contentProcessed { _ in })
                    _ = try PageWire.reply(try await FrameCodec.read(from: link, &buf, max: PageWire.piece))
                }
                return (link, buf)
            } catch PageTrouble.mac(.full) where time.now() < end {
                link.cancel()
                try await time.nap(0.5)
            }
        }
    }

    /// False: none came free in time, or all was cut.
    private func place() async -> Bool {
        if carried < Self.most { carried += 1; return true }
        guard line.count < Self.mostWaiting else { return false }
        let id = UUID(), time = time
        return await withCheckedContinuation { turn in
            line.append((id, turn))
            Task { [weak self] in
                try? await time.nap(Self.longestWait)
                if let self, let i = line.firstIndex(where: { $0.id == id }) { line.remove(at: i).turn.resume(returning: false) }
            }
        }
    }

    private func leavePlace() {
        if line.isEmpty { carried -= 1 } else { line.removeFirst().turn.resume(returning: true) }
    }

    // MARK: The two ways, off the main thread

    /// Both ways until both have ended. One piece is under way each way: nothing more is read before the other side took the last.
    private nonisolated static func pump(_ nw: NWConnection, _ link: NWConnection, _ gate: PageGate, _ rest: Data, _ buf: Data, _ asks: OSAllocatedUnfairLock<Bool>,
                                         _ time: PageTime, lost: @escaping @Sendable (any Error) -> Void) async {
        let isWhole = await withTaskGroup(of: Bool.self) { group in
            for way in [{ try await up(nw, link, gate, rest, asks, time) }, { try await down(link, nw, buf, asks, time, lost) }] as [@Sendable () async throws -> Void] {
                group.addTask {
                    do { try await way(); return true } catch {
                        nw.forceCancel()
                        link.cancel()
                        return false
                    }
                }
            }
            return await group.reduce(true) { $0 && $1 }
        }
        if isWhole { link.cancel(); nw.cancel() }
    }

    private nonisolated static func up(_ nw: NWConnection, _ link: NWConnection, _ start: PageGate, _ rest: Data, _ asks: OSAllocatedUnfairLock<Bool>,
                                       _ time: PageTime) async throws {
        var gate = start, rest = rest
        while true {
            while !rest.isEmpty {
                try await put(FrameCodec.encode(ProsperTransport.F.data, rest.prefix(PageWire.piece)), on: link, time)
                rest = rest.dropFirst(PageWire.piece)
            }
            let chunk = try await FrameCodec.receive(nw)
            if chunk.isEmpty { return try await put(FrameCodec.encode(PageWire.end, Data()), on: link, time) }
            do { rest = try gate.take(chunk) } catch {
                await forbid(nw, time)
                throw error
            }
            if !rest.isEmpty { asks.withLock { $0 = true } }
        }
    }

    private nonisolated static func down(_ link: NWConnection, _ nw: NWConnection, _ start: Data, _ asks: OSAllocatedUnfairLock<Bool>, _ time: PageTime,
                                         _ lost: @Sendable (any Error) -> Void) async throws {
        var buf = start
        while true {
            let frame: (type: UInt8, payload: Data)
            // The end of the link without a 0x3a throws here too.
            do { frame = try await FrameCodec.read(from: link, &buf, max: PageWire.piece) } catch {
                if isLinkGone(error) { lost(error) }
                throw error
            }
            switch frame.type {
            case ProsperTransport.F.data:
                asks.withLock { $0 = false }   // before it goes on: the page's next request can come right after
                try await put(frame.payload, on: nw, time)
            case PageWire.end where frame.payload.isEmpty: return try await put(nil, on: nw, time)
            default: throw TransportError.protocolError("not a carried page's frame")
            }
        }
    }

    /// The link itself, and not the one connection: a reset or an end can be the page's server. Settable for tests.
    nonisolated(unsafe) static var isLinkGone: (any Error) -> Bool = {
        guard case .posix(let code)? = $0 as? NWError else { return false }
        return ![.ECONNRESET, .ECANCELED, .EPIPE].contains(code)
    }

    /// nil: no more comes, the other way goes on.
    private nonisolated static func put(_ data: Data?, on conn: NWConnection, _ time: PageTime) async throws {
        try await time.within(stuckAfter, { conn.forceCancel() }) {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
                conn.send(content: data, contentContext: data == nil ? .finalMessage : .defaultMessage, isComplete: data == nil,
                          completion: .contentProcessed { e in if let e { done.resume(throwing: e) } else { done.resume() } })
            }
        }
    }

    /// 403, then read until the other side closes: closing with bytes unread would take the answer along.
    private nonisolated static func forbid(_ nw: NWConnection, _ time: PageTime) async {
        await time.within(headTime, { nw.forceCancel() }) {
            // In two: behind an answer that went out before, text in the final message itself never leaves.
            nw.send(content: PageGate.refusal, completion: .contentProcessed { _ in })
            nw.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
            while let chunk = try? await FrameCodec.receive(nw), !chunk.isEmpty {}
        }
        nw.cancel()
    }
}
