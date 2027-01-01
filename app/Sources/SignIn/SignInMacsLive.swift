import Foundation
import Network

// #3585: frame 0x36 over the wire. It goes on port 8772 alone, on a connection whose own 0x18 lists `signin_passkey`, and but for the word
// `confirmed` only while the key that this connection showed is confirmed. All of that is asked in one place, SignInConnection.send.

/// #3585: why nothing can be asked of a Mac, before a request went out. Neither changes what is saved of the Mac.
enum SignInUnready: Error, Equatable {
    /// 8772 answers under its key, and its `ops` lack the word: Prosper 2.215.0 and older.
    case macTooOld
    /// No person has compared its key yet, or it has none.
    case notPaired

    var trouble: SignInTrouble { self == .macTooOld ? .macTooOld : .keyOnlySeen }
}

/// #3585: one connection to port 8772 that may carry a 0x36.
@MainActor final class SignInConnection: SignInLink {
    private let conn: NWConnection
    /// Of the key this very connection showed.
    private let hash: String
    private let known: @MainActor (String) -> SignInMacKey
    /// The whole of what it is for ends here; nil: each request has its own limit alone.
    private let end: ContinuousClock.Instant?
    private var rest = Data(), isClosed = false, isBusy = false
    /// Settable for tests.
    static var nap: (Duration) async throws -> Void = { try await Task.sleep(for: $0, clock: .continuous) }

    /// nil: no 0x36 goes on this connection. `info`: the 0x18 that came on it.
    init?(_ link: ProsperTransport.MacLink, _ info: MachineInfo, end: ContinuousClock.Instant? = nil, known: @escaping @MainActor (String) -> SignInMacKey) {
        guard let key = link.key, MachineInfo.supports(info.proto), info.ops.contains(.signIn) else { return nil }
        (conn, hash, self.known, self.end) = (link.conn, key.hash, known, end)
    }

    var key: SignInMacKey { known(hash) }

    /// Up to the send there is no `await`: what the store says now is what it says when the bytes go.
    func send(_ request: SignInRequest) async throws -> (type: UInt8, payload: Data) {
        guard !isClosed, !isBusy, rest.isEmpty else { throw TransportError.notConnected }
        let payload = request.payload
        guard payload.count <= SignInWire.maxSize else { throw SignInRefusal(.tooLarge) }
        let key = key
        switch (request, key) {
        case (.confirmed(let word), _): guard SignInConfirmation(key) == word else { throw SignInRefusal(.unreadable) }
        case (_, .confirmed(hash)): break
        case (_, .unreadable): throw SignInRefusal(.unreadable)
        default: throw SignInRefusal(.off, why: "other_key")
        }
        let conn = conn
        conn.send(content: FrameCodec.encode(SignInWire.type, payload), completion: .contentProcessed { _ in })
        isBusy = true
        let limit = end.map { min(request.limit, ContinuousClock.now.duration(to: $0)) } ?? request.limit
        let alarm = Task { try await Self.nap(limit); conn.cancel() }
        defer { alarm.cancel(); isBusy = false }
        do {
            var buf = Data()
            let (type, reply) = try await withTaskCancellationHandler {
                try await FrameCodec.read(from: conn, &buf, max: SignInWire.maxSize)
            } onCancel: { conn.cancel() }
            rest = buf
            return (type, reply)
        } catch {   // a reply that comes late must not pass for that of the next request
            close()
            throw error
        }
    }

    /// Says what the phone knows of this key. nil: it knows nothing for sure, and nothing was said.
    func confirm() async throws -> SignInConfirmed? {
        guard let word = SignInConfirmation(key) else { return nil }
        let reply = try await send(.confirmed(word))
        return try SignInWire.confirmed(reply.type, reply.payload)
    }

    func close() {
        isClosed = true
        conn.cancel()
    }
}

/// #3585: the saved Macs, as a sign-in needs them.
@MainActor final class SavedSignInMacs: SignInMacs {
    private let store: MachineStore

    init(store: MachineStore) { self.store = store }

    /// The way to one address. Settable for tests.
    static var transport: (String, UUID) -> ProsperTransport = { ProsperTransport(host: $0, mac: .mac($1)) }

    func connect(to key: String) async throws -> any SignInLink {
        do { return try await open(key) } catch SignInUnready.macTooOld { throw SignInRefusal(.version) }
    }

    /// One request on a connection of its own, `confirmed` said before it. Throws SignInUnready, a SignInRefusal of the Mac, or why it was
    /// not reached (`TransportError.message`).
    func ask<T>(_ request: SignInRequest, of id: UUID, _ read: (UInt8, Data) throws -> T) async throws -> T {
        guard let hash = store.machines.first(where: { $0.id == id })?.key?.hash else { throw SignInUnready.notPaired }
        switch store.known(hash) {
        case .confirmed: break
        case .unreadable: throw SignInRefusal(.unreadable)
        case .notConfirmed, .noRecord: throw SignInUnready.notPaired
        }
        let link = try await open(hash)
        defer { link.close() }
        let reply = try await link.send(request)
        return try read(reply.type, reply.payload)
    }

    func list(of id: UUID) async throws -> SignInList { try await ask(.list, of: id) { try SignInWire.list($0, $1) } }

    /// To whichever saved Mac has this key confirmed: two entries can be the same Mac.
    private func open(_ hash: String) async throws -> SignInConnection {
        switch store.known(hash) {
        case .confirmed: break
        case .unreadable: throw SignInRefusal(.unreadable)
        case .notConfirmed, .noRecord: throw SignInRefusal(.off, why: "other_key")
        }
        let macs = store.machines.filter { $0.key == MacKey(hash: hash, state: .confirmed) }
        let link = try await Self.reach(macs, hash, end: nil, known: store.known)
        store.listsSignIn(hash)
        do {
            guard try await link.confirm() != nil else { throw SignInRefusal(.unreadable) }
        } catch let refusal as SignInRefusal where refusal.code != .unreadable && refusal.why != "other_key" {
            // The Mac does not take the word now. What it says to the request itself counts.
        } catch {
            link.close()
            throw error
        }
        return link
    }

    /// The first address that answers under this key. `end`: the addresses share the time up to it.
    static func reach(_ macs: [Machine], _ hash: String, end: ContinuousClock.Instant?, known: @escaping @MainActor (String) -> SignInMacKey) async throws -> SignInConnection {
        // Each has this key, so the id of any of them leads to it.
        let ways = macs.flatMap { $0.addresses.isEmpty ? [$0.name] : $0.addresses }, id = macs.first?.id ?? UUID()
        var left = ways.count
        // Each step below ends by itself, well before this timeout: then no connection is left that nobody closes.
        let found = try await connectFirst(ways, timeout: 60) { @MainActor address -> Result<SignInConnection, any Error> in
            func time(_ most: TimeInterval, _ share: Int = 1) -> TimeInterval {
                end.map { max(0.05, min(most, ContinuousClock.now.duration(to: $0) / .seconds(1) / Double(share))) } ?? most
            }
            let dial = time(addressAttemptTimeout, left)
            left -= 1
            let t = transport(address, id), link = try await t.link(timeout: dial)
            guard link.key?.hash == hash else {   // forgotten or changed while it was dialed
                link.conn.cancel()
                return .failure(SignInRefusal(.off, why: "other_key"))
            }
            guard let info = await t.hello(link, timeout: time(2)) else {
                link.conn.cancel()
                throw TransportError.hostUnreachable("no handshake")
            }
            if let open = SignInConnection(link, info, end: end, known: known) { return .success(open) }
            link.conn.cancel()
            // A newer protocol is no old Mac.
            return .failure(MachineInfo.supports(info.proto) ? SignInUnready.macTooOld : SignInRefusal(.other))
        }
        return try found.0.get()
    }
}

extension MachineStore {
    /// #3585: how a Mac goes.
    enum Leaving { case forgetKey, remove }

    /// What the saved list says of the key with this hash, read now. By the key and not by the entry: when two entries are the same Mac, one
    /// that only saw the key must not take back what the person said in the other.
    func known(_ hash: String) -> SignInMacKey {
        struct Row: Decodable {
            struct Key: Decodable { let hash: String, state: String }
            struct Keys: Decodable { let key: Key?, forgotten: Key? }
            let id: UUID, keys: Keys?
        }
        guard let data = SavedMacs.read(), let rows = try? JSONDecoder().decode([Row].self, from: data) else { return .unreadable }
        // Words, not MacKey.State: that one reads a word it does not know as `seen`.
        var words: [String] = []
        for row in rows {
            if let key = row.keys?.key, key.hash == hash { words.append(leaving.contains(row.id) ? "forgotten" : key.state) }
            if row.keys?.forgotten?.hash == hash { words.append("forgotten") }
        }
        if words.contains("confirmed") { return .confirmed(hash) }
        if words.isEmpty { return .noRecord }
        return words.allSatisfy { $0 == "seen" || $0 == "forgotten" } ? .notConfirmed : .unreadable
    }

    /// The handshake of the app itself, which then says `confirmed` on the same connection. Nobody waits for that.
    func machineInfo(over t: ProsperTransport) async throws -> MachineInfo? {
        let link = try await t.link()
        let info = await t.hello(link)
        guard let info, let open = SignInConnection(link, info, known: known) else {
            link.conn.cancel()
            return info
        }
        if let key = link.key { listsSignIn(key.hash) }
        Task {
            _ = try? await open.confirm()
            open.close()
        }
        return info
    }

    /// #3636: a handshake of its own right after a person confirmed a key, so that the Mac knows this iPhone before the first sign-in, and the
    /// phone knows which Mac a push is from. Nobody waits for it; a Mac that is off hears it with the next handshake.
    func greet(_ id: UUID) async {
        guard let mac = machines.first(where: { $0.id == id }), mac.key?.state == .confirmed else { return }
        let found = try? await connectFirst(mac.addresses.isEmpty ? [mac.name] : mac.addresses) { @MainActor address in
            guard let info = try await self.machineInfo(over: SavedSignInMacs.transport(address, id)) else { throw TransportError.hostUnreachable("no handshake") }
            return info
        }
        if let info = found?.0, machines.first(where: { $0.id == id })?.key == mac.key { update(id) { $0.adopt(info) } }
    }

    /// Kept with the key before the first `confirmed` goes, and not taken back by a later handshake: the Mac may still have the word.
    func listsSignIn(_ hash: String) {
        for mac in machines where mac.key?.hash == hash && mac.keys?.signIn != true { update(mac.id) { $0.keys?.signIn = true } }
    }

    /// Whether a Mac under this key may have this iPhone on its list.
    func mayBeListed(_ key: MacKey?) -> Bool {
        key?.state == .confirmed && machines.contains { $0.key == key && $0.keys?.signIn == true }
    }

    /// How long a Mac that is off holds up `leave`.
    nonisolated static let farewell: Duration = .seconds(10)

    /// The one way a key or a Mac goes. The Mac first hears, once, that this phone does not confirm it any more: afterwards nothing connects
    /// to it under that key. True: it may not have heard it, and the person has to be told (`untoldText`).
    func leave(_ id: UUID, _ how: Leaving, within limit: Duration = farewell) async -> Bool {
        guard let mac = machines.first(where: { $0.id == id }), !leaving.contains(id) else { return false }
        leaving.insert(id)   // from here on `known` says no
        let heard = await takeBack(mac, within: limit)
        switch how {
        case .forgetKey: update(id) { if $0.key?.hash == mac.key?.hash { $0.forgetKey() } }
        case .remove: machines.removeAll { $0.id == id }
        }
        leaving.remove(id)
        return !heard
    }

    /// False only for a key that was confirmed, of a Mac that knows the word: any other has no word of this phone.
    private func takeBack(_ mac: Machine, within limit: Duration) async -> Bool {
        guard let key = mac.key else { return true }
        // Another entry confirms the same Mac.
        if case .confirmed = known(key.hash) { return true }
        let listed = mayBeListed(key)
        do {
            let link = try await SavedSignInMacs.reach([mac], key.hash, end: .now + limit, known: known)
            defer { link.close() }
            if try await link.confirm() == SignInConfirmed.none { return true }
        } catch SignInUnready.macTooOld {   // it has no such list
            return true
        } catch {}
        return !listed
    }

    nonisolated static func untoldText(_ label: String) -> String {
        "\(label) may still list this iPhone. Turn it off there: Settings, General, Agent control, Sign in from iPhone."
    }
}
