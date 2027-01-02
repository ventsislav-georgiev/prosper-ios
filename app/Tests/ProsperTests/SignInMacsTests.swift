import Network
import SwiftUI
import XCTest
@testable import Prosper

/// #3585: a made-up Mac on loopback. It answers 0x08 and 0x03, and a 0x36 as its `reply` says.
@MainActor final class SignInPort {
    let listener: NWListener
    /// What came, each with the number of its connection.
    let frames = Box<[(conn: Int, type: UInt8, payload: Data)]>([])
    let accepted = Box(0), ops = Box(#"["signin_passkey"]"#), more = Box(""), mute = Box(false)
    /// Sent right behind each reply to a 0x36.
    let behind = Box(Data())
    /// By the word of the request; nil: no answer.
    let reply = Box<(String) -> (UInt8, Data)?>({ SignInPort.yes[$0].map { (0x14, Data($0.utf8)) } })
    let heard = Box<(String) -> Void>({ _ in })
    nonisolated static let yes = ["confirmed": #"{"confirmed":"offered","v":1}"#, "list": #"{"logins":[],"on":true,"requests":[],"v":1}"#,
                                  "wait": #"{"id":"si-1","n":1,"state":"page","v":1}"#, "end": #"{"ended":1,"left":0,"v":1}"#]
    var number: UInt16 { listener.port?.rawValue ?? 0 }
    var types: [UInt8] { frames.v.map(\.type) }
    /// What each 0x36 said.
    var said: [NSDictionary] { frames.v.filter { $0.type == 0x36 }.map { (try? JSONSerialization.jsonObject(with: $0.payload) as? NSDictionary) ?? [:] } }
    var words: [String] { said.map { $0["do"] as? String ?? "?" } }
    /// The `key` of each `confirmed`.
    var keys: [String] { said.filter { $0["do"] as? String == "confirmed" }.map { $0["key"] as? String ?? "?" } }

    init(_ tls: NWProtocolTLS.Options?) throws {
        let (frames, accepted, ops, more, mute, behind, reply, heard) = (frames, accepted, ops, more, mute, behind, reply, heard)
        listener = try loopbackServer(tls: tls) { c in
            accepted.v += 1
            let n = accepted.v
            var buf = Data()
            func read() {
                c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, err in
                    if let d { buf.append(d) }
                    while let (type, payload) = try? FrameCodec.pop(&buf) {
                        frames.v.append((n, type, payload))
                        var out: (UInt8, Data)?
                        switch type {
                        case 0x08 where !mute.v: out = (0x18, Data(#"{"device_id":"d1","ops":\#(ops.v)\#(more.v)}"#.utf8))
                        case 0x03: out = (0x11, Data("[]".utf8))
                        case 0x36:
                            let word = ((try? JSONSerialization.jsonObject(with: payload)) as? [String: Any])?["do"] as? String ?? "?"
                            heard.v(word)
                            out = reply.v(word)
                        default: break
                        }
                        if let out { c.send(content: FrameCodec.encode(out.0, out.1) + (type == 0x36 ? behind.v : Data()), completion: .idempotent) }
                    }
                    if !done, err == nil { read() }
                }
            }
            read()
        }
    }
}

@MainActor final class SignInMacsTests: XCTestCase {
    private let suite = "sign-in-macs-tests-\(UUID().uuidString)", id = UUID()
    private var defaults: UserDefaults!
    private var store: MachineStore!
    private var macs: SavedSignInMacs!
    private var key: FakeKey!
    private var plain: SignInPort!, secure: SignInPort!
    private var listeners: [NWListener] = []
    /// The secure port behind each made-up address; 127.0.0.1 is `secure`.
    private var at: [String: UInt16] = [:]
    private let saved = (read: SavedMacs.read, transport: SavedSignInMacs.transport, nap: SignInConnection.nap)

    override func setUp() async throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        store = MachineStore(defaults: defaults)
        macs = SavedSignInMacs(store: store)
        let defaults = defaults!
        SavedMacs.read = { SavedMacs.data(inExtension: false, app: defaults) }
        key = try FakeKey()
        plain = try await port(nil)
        secure = try await port(key.options())
        SavedSignInMacs.transport = { [unowned self] address, id in transport(address, id) }
        save(.confirmed)
    }

    override func tearDown() async throws {
        listeners.forEach { $0.cancel() }
        (SavedMacs.read, SavedSignInMacs.transport, SignInConnection.nap) = saved
        defaults.removePersistentDomain(forName: suite)
    }

    private func transport(_ address: String = "127.0.0.1", _ id: UUID? = nil) -> ProsperTransport {
        let t = ProsperTransport(host: "127.0.0.1", port: plain.number, securePort: at[address] ?? secure.number, mac: .mac(id ?? self.id))
        t.replyDeadline = 3
        return t
    }

    private func port(_ tls: NWProtocolTLS.Options?) async throws -> SignInPort {
        let p = try SignInPort(tls)
        listeners.append(p.listener)
        try await until("listening") { p.number != 0 }
        return p
    }

    private func until(_ what: String, _ seconds: TimeInterval = 5, _ ok: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !ok() {
            if Date() > end { return XCTFail("timed out waiting for: \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func mac(_ state: MacKey.State?, _ id: UUID? = nil, addresses: [String] = ["127.0.0.1"], listed: Bool? = nil) -> Machine {
        Machine(id: id ?? self.id, name: "Studio", addresses: addresses, keys: state.map { MacKeys(key: MacKey(hash: key.hash, state: $0), signIn: listed) })
    }
    private func save(_ state: MacKey.State?, listed: Bool? = nil) { store.machines = [mac(state, listed: listed)] }

    private func error(_ body: () async throws -> Void) async -> String {
        do { try await body(); return "none" } catch { return "\(error)" }
    }
    private let otherKey = "\(SignInRefusal(.off, why: "other_key"))", unreadable = "\(SignInRefusal(.unreadable))"

    /// What stands in the list's place while it cannot be read.
    private func replaced(_ data: Data?, _ body: () async throws -> Void) async rethrows {
        let read = SavedMacs.read
        SavedMacs.read = { data }
        defer { SavedMacs.read = read }
        try await body()
    }

    // MARK: the wire

    func testConfirmedThenTheList() async throws {
        let got = try await macs.list(of: id)
        XCTAssertEqual(got, SignInList(requests: [], logins: []))
        XCTAssertEqual(secure.types, [0x08, 0x36, 0x36])
        XCTAssertEqual(secure.said, [["v": 1, "do": "confirmed", "key": key.hash], ["v": 1, "do": "list"]])
        XCTAssertEqual(Set(secure.frames.v.map(\.conn)), [1], "the `ops` are those of this very connection")
        let ended = try await macs.ask(.endAll, of: id) { try SignInWire.ended($0, $1) }
        XCTAssertEqual(ended, SignInEnded(ended: 1, left: 0))
        XCTAssertEqual(secure.words, ["confirmed", "list", "confirmed", "end"])
        XCTAssertEqual(plain.accepted.v, 0)
    }

    /// Prosper 2.215.0, and the Mac's golden sample 48: a 0x36 there gets no answer, so none is sent.
    func testAnOldMacAndANewOneAgain() async throws {
        let before = SavedMacs.read()
        for ops in ["[]", #"["watch","clipboard"]"#, "null", #""signin_passkey""#, #"["SIGNIN_PASSKEY"]"#] {
            secure.ops.v = ops
            let info = try await store.machineInfo(over: transport())
            XCTAssertNotNil(info, ops)
            let list = await error { _ = try await macs.list(of: id) }, link = await error { _ = try await macs.connect(to: key.hash) }
            XCTAssertEqual([list, link], ["macTooOld", "\(SignInRefusal(.version))"], ops)
            let sessions = try await transport().listSessions()
            XCTAssertEqual(sessions, [], ops)
        }
        XCTAssertFalse(secure.types.contains(0x36))
        XCTAssertEqual(SavedMacs.read(), before, "the key and the person's yes stay")
        let names = SignInNames(mac: "Studio", target: "work-vault")
        XCTAssertEqual(SignInCard.says(SignInUnready.macTooOld.trouble, names).lines.map(\.string), ["Prosper on Studio is too old for sign-ins. Everything else works. Update Prosper on the Mac."])
        secure.ops.v = #"["watch","signin_passkey"]"#
        _ = try await macs.list(of: id)
        XCTAssertEqual(secure.words, ["confirmed", "list"], "no new scan")
        XCTAssertEqual(plain.accepted.v, 0)
    }

    /// A newer protocol gets nothing more, and it is not the Mac that is too old.
    func testANewerProtocol() async throws {
        secure.more.v = #","proto":"2.0""#
        _ = try await store.machineInfo(over: transport())
        let got = await error { _ = try await macs.list(of: id) }
        XCTAssertEqual(got, "\(SignInRefusal(.other))")
        XCTAssertFalse(secure.types.contains(0x36))
    }

    func testNeverOn8771() async throws {
        save(nil)
        let info = try await store.machineInfo(over: transport())   // it lists the word there, too
        XCTAssertEqual(info?.ops, [.signIn])
        let n = plain.accepted.v
        let list = await error { _ = try await macs.list(of: id) }, link = await error { _ = try await macs.connect(to: key.hash) }
        XCTAssertEqual([list, link], ["notPaired", otherKey])
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(plain.types, [0x08])
        XCTAssertEqual([plain.accepted.v, secure.accepted.v], [n, 0], "not even dialed")
        // 8772 closed: no way round.
        save(.confirmed)
        secure.listener.cancel()
        try await Task.sleep(nanoseconds: 200_000_000)
        let closed = await error { _ = try await macs.list(of: id) }
        XCTAssertEqual(closed, "noSecureAnswer")
        XCTAssertEqual(plain.accepted.v, n)
    }

    /// Forgotten between the look and the connection: that one went to 8771.
    func testForgottenWhileDialed() async throws {
        let confirmed = SavedMacs.read(), reads = Box(0)
        store.update(id) { $0.forgetKey() }
        let forgotten = SavedMacs.read()
        store.machines = [mac(.confirmed)]
        SavedMacs.read = { reads.v += 1; return reads.v < 2 ? confirmed : forgotten }
        let got = await error { _ = try await macs.connect(to: key.hash) }
        XCTAssertEqual(got, otherKey)
        XCTAssertEqual(plain.types + secure.types, [])
    }

    func testAKeyOnlySeen() async throws {
        save(.seen)
        let list = await error { _ = try await macs.list(of: id) }, link = await error { _ = try await macs.connect(to: key.hash) }
        XCTAssertEqual([list, link], ["notPaired", otherKey])
        XCTAssertEqual(SignInUnready.notPaired.trouble, .keyOnlySeen)
        XCTAssertEqual(secure.accepted.v, 0)
        _ = try await store.machineInfo(over: transport())
        try await until("its word") { !secure.said.isEmpty }
        XCTAssertEqual(secure.said, [["v": 1, "do": "confirmed", "key": ""]])
        // Nor does a connection that is there already carry more than that word.
        let link2 = try await transport().link(), info = await transport().hello(link2)
        let open = try XCTUnwrap(SignInConnection(link2, try XCTUnwrap(info), known: store.known))
        defer { open.close() }
        let got = await error { _ = try await open.send(.list) }
        XCTAssertEqual(got, otherKey)
        XCTAssertEqual(secure.words, ["confirmed"])
    }

    /// An address that is dead, then one that answers. And the answer of the first is that of the Mac.
    func testTheAddresses() async throws {
        let other = try await port(try FakeKey().options())
        at["b"] = other.number
        store.machines = [mac(.confirmed, addresses: [" ", "b", "127.0.0.1"])]
        _ = try await macs.list(of: id)
        XCTAssertEqual(other.types, [], "another key is sent nothing")
        XCTAssertEqual(secure.words, ["confirmed", "list"])
        store.machines = [mac(.confirmed, addresses: ["127.0.0.1", "b"])]
        secure.ops.v = "[]"
        let n = other.accepted.v
        _ = await error { _ = try await macs.list(of: id) }
        XCTAssertEqual(other.accepted.v, n, "too old is an answer")
        secure.ops.v = #"["signin_passkey"]"#
        store.machines = [mac(.confirmed, addresses: [])]   // its name stands for the address
        _ = try await macs.list(of: id)
        // The entry that is asked about only saw the key; another one of the same Mac confirmed it.
        let twin = UUID()
        store.machines = [mac(.seen), mac(.confirmed, twin)]
        _ = try await macs.list(of: id)
        XCTAssertFalse(secure.keys.contains(""))
    }

    func testTheKeyIsLookedAtRightBeforeTheBytes() async throws {
        let any = try await macs.connect(to: key.hash), link = try XCTUnwrap(any as? SignInConnection)
        defer { link.close() }
        guard case .confirmed(key.hash) = link.key else { return XCTFail("confirmed") }
        try await replaced(nil) {
            guard case .unreadable = link.key else { return XCTFail("unreadable") }
            let got = await error { _ = try await link.send(.list) }
            XCTAssertEqual(got, unreadable)
            let list = await error { _ = try await macs.list(of: id) }, connect = await error { _ = try await macs.connect(to: key.hash) }
            XCTAssertEqual([list, connect], [unreadable, unreadable])
        }
        store.update(id) { $0.confirmed(try! FakeKey().hash) }   // paired with another Mac
        guard case .noRecord = link.key else { return XCTFail("of this key nothing is known") }
        let paired = await error { _ = try await link.send(.list) }
        store.machines = []
        guard case .noRecord = link.key else { return XCTFail("no such Mac") }
        let word = try await link.confirm()
        XCTAssertNil(word, "nothing is said")
        store.machines = [mac(.confirmed)]
        store.update(id) { $0.forgetKey() }
        guard case .notConfirmed = link.key else { return XCTFail("forgotten") }
        let forgotten = await error { _ = try await link.send(.list) }
        XCTAssertEqual([paired, forgotten], [otherKey, otherKey])
        // A word that was true a moment ago.
        let stale = await error { _ = try await link.send(.confirmed(try XCTUnwrap(SignInConfirmation(.confirmed(key.hash))))) }
        XCTAssertEqual(stale, unreadable)
        store.machines = [mac(.confirmed)]
        let back = await error { _ = try await link.send(.confirmed(try XCTUnwrap(SignInConfirmation(.notConfirmed)))) }
        XCTAssertEqual(back, unreadable)
        XCTAssertEqual(secure.words, ["confirmed"])
        _ = try await link.send(.list)
        XCTAssertEqual(secure.words, ["confirmed", "list"], "the connection itself is as it was")
    }

    /// 25 s and 10 s. After that the connection is of no use: a late reply would pass for that of the next request.
    func testTheLimits() async throws {
        let asked = Box<[Duration]>([])
        for (request, limit) in [(.wait(id: "si-1", seen: 1), .seconds(25)), (.list, .seconds(10))] as [(SignInRequest, Duration)] {
            secure.reply.v = { $0 == "confirmed" ? (0x14, Data(SignInPort.yes["confirmed"]!.utf8)) : nil }
            SignInConnection.nap = saved.nap
            let link = try await macs.connect(to: key.hash)
            SignInConnection.nap = { asked.v.append($0); try await Task.sleep(nanoseconds: 100_000_000) }
            let n = secure.said.count, start = Date()
            let got = await error { _ = try await link.send(request) }
            XCTAssertNotEqual(got, "none")
            XCTAssertLessThan(Date().timeIntervalSince(start), 2)
            XCTAssertEqual(asked.v.last, limit)
            XCTAssertEqual(secure.said.count, n + 1)
            let again = await error { _ = try await link.send(.list) }
            XCTAssertEqual(again, "notConnected")
            XCTAssertEqual(secure.said.count, n + 1)
        }
        XCTAssertEqual(asked.v.count, 2)
    }

    /// A request in time is not cut by the limit of the one before.
    func testAnAlarmIsOfOneRequest() async throws {
        let link = try await macs.connect(to: key.hash)
        defer { link.close() }
        SignInConnection.nap = { _ in try await Task.sleep(nanoseconds: 300_000_000) }
        _ = try await link.send(.list)
        try await Task.sleep(nanoseconds: 500_000_000)
        let got = await error { _ = try await link.send(.list) }
        XCTAssertEqual(got, "none")
    }

    /// Golden samples 49 to 51 and the sizes.
    func testWhatTheMacAnswers() async throws {
        func say(_ word: String, _ type: UInt8, _ payload: Data) { secure.reply.v = { $0 == word ? (type, payload) : SignInPort.yes[$0].map { (0x14, Data($0.utf8)) } } }
        say("list", 0x13, Data(#"{"message":"m","code":"off"}"#.utf8))
        let off = await error { _ = try await macs.list(of: id) }
        XCTAssertEqual(off, "\(SignInRefusal(.off))")
        let good = Data(SignInPort.yes["list"]!.utf8)
        say("list", 0x14, good + Data(repeating: 0x20, count: 65_536 - good.count))
        let most = await error { _ = try await macs.list(of: id) }
        XCTAssertEqual(most, "none")
        say("list", 0x14, good + Data(repeating: 0x20, count: 65_537 - good.count))
        let over = await error { _ = try await macs.list(of: id) }
        XCTAssertEqual(over, #"protocolError("frame too large")"#)
        say("list", 0x11, good)
        let stray = await error { _ = try await macs.list(of: id) }
        XCTAssertEqual(stray, unreadable)
        say("list", 0x14, good)
        secure.behind.v = FrameCodec.encode(0x14, good)   // a reply to a request that was not made yet
        let early = await error { _ = try await macs.list(of: id) }
        XCTAssertEqual(early, "notConnected")
        secure.behind.v = Data()
        let n = secure.said.count, link = try await macs.connect(to: key.hash)
        defer { link.close() }
        let long = await error { _ = try await link.send(.end(login: String(repeating: "a", count: 65_536))) }
        XCTAssertEqual(long, "\(SignInRefusal(.tooLarge))")
        XCTAssertEqual(secure.said.count, n + 1, "the `confirmed` alone")
    }

    /// Its answer to `confirmed`: another key ends it, and so does none that can be read. A plain `off` is for the request itself to say.
    func testWhatTheMacAnswersToConfirmed() async throws {
        let rows: [(UInt8, String, String, [String])] = [
            (0x13, #"{"message":"m","code":"off","why":"other_key"}"#, otherKey, ["confirmed"]),
            (0x14, #"{"confirmed":"maybe","v":1}"#, unreadable, ["confirmed"]),
            (0x13, #"{"message":"m","code":"off"}"#, "none", ["confirmed", "list"]), (0x14, #"{"confirmed":"on","v":1}"#, "none", ["confirmed", "list"]),
        ]
        for (type, text, want, words) in rows {
            secure.frames.v = []
            secure.reply.v = { $0 == "confirmed" ? (type, Data(text.utf8)) : (0x14, Data(SignInPort.yes["list"]!.utf8)) }
            let got = await error { _ = try await macs.list(of: id) }
            XCTAssertEqual(got, want, text)
            XCTAssertEqual(secure.words, words, text)
        }
    }

    /// An answer goes while the first connection stands in its `wait`; closing that one ends it at once.
    func testTwoConnectionsAndClose() async throws {
        secure.reply.v = { $0 == "wait" ? nil : SignInPort.yes[$0].map { (0x14, Data($0.utf8)) } }
        let first = try await macs.connect(to: key.hash), ended = Box<String?>(nil)
        let wait = Task { ended.v = await error { _ = try await first.send(.wait(id: "si-1", seen: 1)) } }
        try await until("it waits") { secure.words.last == "wait" }
        let second = await error { _ = try await first.send(.list) }
        XCTAssertEqual(second, "notConnected", "one request at a time")
        let other = try await macs.connect(to: key.hash)
        defer { other.close() }
        _ = try await other.send(.list)
        XCTAssertEqual(secure.accepted.v, 2)
        XCTAssertNil(ended.v)
        first.close()
        try await until("it ends", 1) { ended.v != nil }
        XCTAssertNotEqual(ended.v, "none")
        let after = await error { _ = try await first.send(.list) }
        XCTAssertEqual(after, "notConnected")
        // A screen that goes.
        let task = Task { ended.v = await error { _ = try await other.send(.wait(id: "si-1", seen: 1)) } }
        ended.v = nil
        try await until("it waits again") { secure.words.last == "wait" }
        task.cancel()
        try await until("it ends, too", 1) { ended.v != nil }
        wait.cancel()
    }

    // MARK: confirmed

    /// Every case of the dangerous row: "" switches the Mac off for sign-ins.
    func testWhatThePhoneKnows() async throws {
        let hash = self.key.hash, other = try FakeKey().hash
        func key(_ hash: String, _ state: String) -> String { #"{"hash":"\#(hash)","state":"\#(state)"}"# }
        func row(_ keys: String) -> String { #"{"id":"\#(UUID())","name":"Studio","addresses":[]\#(keys)}"# }
        let rows: [(String, String?, String?)] = [
            ("confirmed", "[\(row(",\"keys\":{\"key\":\(key(hash, "confirmed"))}"))]", hash), ("seen", "[\(row(",\"keys\":{\"key\":\(key(hash, "seen"))}"))]", ""),
            ("forgotten", "[\(row(",\"keys\":{\"forgotten\":\(key(hash, "confirmed"))}"))]", ""),
            ("a word of a later version", "[\(row(",\"keys\":{\"key\":\(key(hash, "trusted"))}"))]", nil), ("another key", "[\(row(",\"keys\":{\"key\":\(key(other, "seen"))}"))]", nil),
            ("no key", "[\(row(""))]", nil), ("no Mac", "[]", nil), ("no list", nil, nil), ("broken", "[{", nil), ("no state", "[\(row(",\"keys\":{\"key\":{\"hash\":\"\(hash)\"}}"))]", nil),
            ("twice, one confirmed", "[\(row(",\"keys\":{\"key\":\(key(hash, "seen"))}")),\(row(",\"keys\":{\"key\":\(key(hash, "confirmed"))}"))]", hash),
        ]
        for (name, text, want) in rows {
            await replaced(text.map { Data($0.utf8) }) { XCTAssertEqual(SignInConfirmation(store.known(hash))?.key, want, name) }
        }
    }

    /// The handshake of the app itself, each time; and nobody waits for the reply.
    func testEachHandshakeSaysIt() async throws {
        secure.reply.v = { _ in nil }
        for n in 1...2 {
            let start = Date()
            let info = try await store.machineInfo(over: transport())
            XCTAssertEqual(info?.ops, [.signIn])
            XCTAssertLessThan(Date().timeIntervalSince(start), 2)
            try await until("confirmed") { secure.keys.count == n }
        }
        XCTAssertEqual(secure.keys, [key.hash, key.hash])
        // The list cannot be read once the connection is there: nothing is said.
        let list = SavedMacs.read(), reads = Box(0)
        SavedMacs.read = { reads.v += 1; return reads.v <= 2 ? list : nil }
        _ = try await store.machineInfo(over: transport())
        try await until("it asked") { reads.v > 2 }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(secure.keys.count, 2)
        XCTAssertEqual(secure.types.last, 0x08)
    }

    /// #3636: a code is confirmed, typed or scanned, and the Mac has the hash: no list, no refresh, no restart. The phone knows then which
    /// Mac a push is from, also when Edit was open all the time.
    func testTheMacHearsItRightAfterTheCode() async throws {
        let short = try XCTUnwrap(MacKey.short(key.hash))
        for isTyped in [true, false] {
            save(.seen)
            let before = secure.keys.count, draft = store.machines[0], m = PairModel(store: store, id: id, start: isTyped ? .type : .scan)
            if isTyped {
                m.typed = short
                m.submit()
            } else {
                m.scanned("PROSPER-MAC:1:\(key.hash):100.64.0.7:Studio")
            }
            XCTAssertEqual(m.step, .done("Studio"), "nobody waits for it")
            try await until("the hash") { secure.keys.count > before }
            XCTAssertEqual(secure.keys.last, key.hash)
            try await until("who it is") { store.machines[0].serverDeviceId == "d1" }
            XCTAssertEqual(store.machines[0].keys?.signIn, true)
            store.update(id) { $0.edit(draft) }   // Save in Edit
            XCTAssertEqual(store.machines[0].serverDeviceId, "d1")
        }
        XCTAssertEqual(plain.accepted.v, 0)
    }

    /// The same for a new Mac, once it is saved.
    func testTheMacHearsItWhenANewOneIsSaved() async throws {
        try automation(true)
        defer { try? automation(false) }
        let new = Machine(name: "Desk", addresses: ["127.0.0.1"], keys: MacKeys(key: MacKey(hash: key.hash, state: .confirmed)))
        store.machines = []
        let window = try window(MachineEditor(store: store, draft: new))
        defer { window.isHidden = true; window.rootViewController = nil }
        try await until("Save") { button("Save", window) != nil }
        _ = button("Save", window)?.accessibilityActivate()
        try await until("the hash") { secure.keys == [key.hash] }
        try await until("who it is") { store.machines.first?.serverDeviceId == "d1" }
    }

    /// A Mac that is off, and a key that went while it was asked: nothing is kept of it, and nothing is said without a confirmed key.
    func testGreetOfAMacThatIsNotThere() async throws {
        save(.seen)
        await store.greet(id)
        XCTAssertEqual(secure.accepted.v, 0)
        save(.confirmed)
        at["127.0.0.1"] = 1
        await store.greet(id)
        XCTAssertNil(store.machines[0].serverDeviceId)
        at = [:]
        let list = SavedMacs.read(), other = MacKey.text(Data(repeating: 9, count: 32))
        SavedSignInMacs.transport = { [unowned self] address, id in
            SavedMacs.read = { list }   // the connection still has the old key
            store.update(id) { $0.confirmed(other) }
            return transport(address, id)
        }
        await store.greet(id)
        XCTAssertEqual(secure.types.first, 0x08)
        XCTAssertNil(store.machines[0].serverDeviceId, "it was of the key before")
    }

    /// The session list, and no other way of the app past it.
    func testTheSessionListSaysIt() async throws {
        let dir = SessionsSnapshot.dir
        SessionsSnapshot.dir = { nil }
        defer { SessionsSnapshot.dir = dir }
        store.machines = [mac(.confirmed, addresses: [])]
        let t = transport(), window = try window(NavigationStack {
            SessionListView(transport: t, title: "Studio", machine: store.machines[0], store: store, account: AccountStore(stored: .some(nil), channelDefaults: defaults))
        })
        defer { window.isHidden = true; window.rootViewController = nil }
        try await until("confirmed") { secure.keys == [key.hash] }
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        var plain: [String] = [], forgets: [String] = []
        for case let url as URL in try XCTUnwrap(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)) where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            if text.contains(".machineInfo()") { plain.append(url.lastPathComponent) }
            if text.contains(".forgetKey()") || text.contains("machines.removeAll") { forgets.append(url.lastPathComponent) }
        }
        XCTAssertEqual(plain, [], "a handshake that says nothing")
        XCTAssertEqual(forgets, ["SignInMacsLive.swift"], "`leave` is the one way out")
    }

    // MARK: forget and remove

    /// Both ways a 0x18 comes on port 8772. The mark is kept before the Mac hears the word, for that key alone, and stays.
    func testTheMarkOfAMacThatKnowsTheWord() async throws {
        let store = store!, other = UUID(), third = UUID()
        let foreign = Machine(id: third, name: "Desk", addresses: ["127.0.0.1"], keys: MacKeys(key: MacKey(hash: "other", state: .confirmed)))
        for (name, way) in [("the app's handshake", { _ = try await store.machineInfo(over: self.transport()) }), ("a request", { _ = try await self.macs.list(of: self.id) })] as [(String, () async throws -> Void)] {
            store.machines = [mac(.confirmed), mac(.seen, other), foreign]
            let first = Box<Bool?>(nil), id = id
            secure.ops.v = "[]"
            _ = await error(way)
            XCTAssertNil(store.machines[0].keys?.signIn, "\(name): the Mac is too old")
            XCTAssertTrue(secure.said.isEmpty)
            secure.ops.v = #"["signin_passkey"]"#
            secure.heard.v = { _ in MainActor.assumeIsolated { first.v = first.v ?? (store.machines.first { $0.id == id }?.keys?.signIn ?? false) } }
            try await way()
            try await until("heard") { first.v != nil }
            XCTAssertEqual(first.v, true, "\(name): before the word")
            XCTAssertEqual(MachineStore(defaults: defaults).machines.map { $0.keys?.signIn }, [true, true, nil], name)
            secure.ops.v = "[]"
            _ = await error(way)
            XCTAssertEqual(store.machines[0].keys?.signIn, true, "\(name): it may still have the word")
            secure.frames.v = []
            secure.heard.v = { _ in }
        }
        XCTAssertFalse(store.mayBeListed(nil))
    }

    func testTheMacHearsItBeforeTheKeyGoes() async throws {
        for how in [MachineStore.Leaving.forgetKey, .remove] {
            save(.confirmed)
            secure.frames.v = []
            let stood = Box<MacKey?>(nil), store = store!, id = id
            secure.heard.v = { _ in MainActor.assumeIsolated { stood.v = store.machines.first { $0.id == id }?.key } }
            secure.reply.v = { _ in (0x14, Data(#"{"confirmed":"none","v":1}"#.utf8)) }
            let untold = await store.leave(id, how)
            XCTAssertFalse(untold)
            XCTAssertEqual(stood.v, MacKey(hash: key.hash, state: .confirmed), "still saved when the Mac heard it")
            XCTAssertEqual(secure.said, [["v": 1, "do": "confirmed", "key": ""]], "once")
            XCTAssertEqual(store.leaving, [])
            switch how {
            case .forgetKey: XCTAssertEqual(store.machines.first?.keys, MacKeys(forgotten: MacKey(hash: key.hash, state: .confirmed), held: true))
            case .remove: XCTAssertEqual(store.machines, [])
            }
        }
        XCTAssertEqual(plain.accepted.v, 0)
    }

    func testAMacThatIsNotReached() async throws {
        let silent = try loopbackServer { _ in }, wrong = try await port(try FakeKey().options())
        listeners.append(silent)
        try await until("listening") { (silent.port?.rawValue ?? 0) != 0 }
        (at["silent"], at["wrong"], at["closed"]) = (silent.port!.rawValue, wrong.number, 1)
        for (address, state, listed, want) in [("closed", .confirmed, true, true), ("wrong", .confirmed, true, true), ("silent", .confirmed, true, true),
                                               ("closed", .seen, true, false), ("closed", .confirmed, nil, false)] as [(String, MacKey.State, Bool?, Bool)] {
            store.machines = [mac(state, addresses: [address, address], listed: listed)]
            let start = Date()
            let untold = await store.leave(id, .remove, within: .seconds(1))
            XCTAssertEqual(untold, want, "\(address) \(state) \(String(describing: listed))")
            XCTAssertEqual(store.machines, [], "gone all the same")
            XCTAssertLessThan(Date().timeIntervalSince(start), 2.5, address)
        }
        XCTAssertEqual(wrong.types, [])
        // The dead address leaves time for the next.
        store.machines = [mac(.confirmed, addresses: ["silent", "127.0.0.1"], listed: true)]
        secure.reply.v = { _ in (0x14, Data(#"{"confirmed":"none","v":1}"#.utf8)) }
        let untold = await store.leave(id, .remove, within: .seconds(3))
        XCTAssertFalse(untold)
        XCTAssertEqual(secure.keys, [""])
        XCTAssertEqual(MachineStore.farewell, .seconds(10))
    }

    /// Reached, but it did not say that the word is taken back.
    func testAMacThatDoesNotSayYes() async throws {
        let rows: [(String, (UInt8, String)?, Bool)] = [("no reply", nil, true), ("off", (0x13, #"{"message":"m","code":"off"}"#), true),
                                                        ("the word off: its record is not read yet", (0x14, #"{"confirmed":"off","v":1}"#), true),
                                                        ("another word", (0x14, #"{"confirmed":"offered","v":1}"#), true)]
        for (name, reply, want) in rows {
            save(.confirmed, listed: true)
            secure.frames.v = []
            secure.reply.v = { _ in reply.map { ($0.0, Data($0.1.utf8)) } }
            let start = Date()
            let untold = await store.leave(id, .forgetKey, within: .seconds(1))
            XCTAssertEqual(untold, want, name)
            XCTAssertEqual(secure.keys, [""], "\(name): once")
            XCTAssertNil(store.machines[0].key, name)
            XCTAssertLessThan(Date().timeIntervalSince(start), 2.5, name)
        }
        save(.confirmed, listed: true)
        secure.ops.v = "[]"
        let old = await store.leave(id, .forgetKey)
        XCTAssertFalse(old, "an old Mac has no such list")
        XCTAssertNil(store.machines[0].key)
    }

    /// It takes the connection and answers no handshake: nothing else is sent, and the connection is not left open.
    func testAMacWithoutAHandshake() async throws {
        secure.mute.v = true
        let start = Date()
        let got = await error { _ = try await macs.connect(to: key.hash) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertEqual(got, #"hostUnreachable("no handshake")"#)
        save(.confirmed, listed: true)
        let farewell = Date(), untold = await store.leave(id, .remove, within: .seconds(1))
        XCTAssertTrue(untold)
        XCTAssertLessThan(Date().timeIntervalSince(farewell), 2.5)
        XCTAssertEqual(secure.types, [0x08, 0x08])
    }

    /// Without a key there is nothing to say, and nothing may connect.
    func testAMacWithoutAKeyGoesAtOnce() async throws {
        save(nil)
        let untold = await store.leave(id, .remove)
        XCTAssertFalse(untold)
        XCTAssertEqual(store.machines, [])
        XCTAssertEqual(plain.accepted.v + secure.accepted.v, 0)
    }

    /// Two entries of one Mac: as long as one confirms it, the phone does.
    func testTheSameMacTwice() async throws {
        let twin = UUID()
        store.machines = [mac(.confirmed), mac(.confirmed, twin)]
        let first = await store.leave(id, .remove)
        XCTAssertFalse(first)
        XCTAssertEqual(store.machines.map(\.id), [twin])
        XCTAssertEqual(secure.accepted.v, 0)
        secure.reply.v = { _ in (0x14, Data(#"{"confirmed":"none","v":1}"#.utf8)) }
        let last = await store.leave(twin, .remove)
        XCTAssertFalse(last)
        XCTAssertEqual(secure.keys, [""])
    }

    /// While the Mac is being told.
    func testWhatHappensMeanwhile() async throws {
        secure.reply.v = { _ in nil }
        let done = Box<Bool?>(nil)
        Task { done.v = await store.leave(id, .forgetKey, within: .seconds(1.5)) }
        try await until("told") { secure.keys == [""] }
        XCTAssertNotNil(store.machines[0].key)
        let twice = await store.leave(id, .forgetKey)
        XCTAssertFalse(twice)
        XCTAssertNotNil(store.machines[0].key, "the second tap does not cut it short")
        let link = await error { _ = try await macs.connect(to: key.hash) }
        XCTAssertEqual(link, otherKey)
        XCTAssertEqual(secure.accepted.v, 1, "no new word, and no sign-in")
        let new = try FakeKey().hash
        store.update(id) { $0.confirmed(new) }   // its new code, scanned in between
        try await until("done") { done.v != nil }
        XCTAssertEqual(store.machines[0].key, MacKey(hash: new, state: .confirmed))
    }

    // MARK: what a person sees

    private func window(_ view: some View) throws -> UIWindow {
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        return window
    }
    /// SwiftUI builds its accessibility nodes only for an assistive client (as in MacKeyTests).
    private func automation(_ on: Bool) throws {
        let sym = try XCTUnwrap(dlsym(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW), "_AXSSetAutomationEnabled"))
        unsafeBitCast(sym, to: (@convention(c) (Bool) -> Void).self)(on)
    }
    private func nodes(_ o: NSObject, _ depth: Int = 0) -> [NSObject] {
        guard depth < 60 else { return [] }
        var kids = (o.accessibilityElements as? [NSObject]) ?? []
        let n = o.accessibilityElementCount()
        if n > 0, n != NSNotFound { kids += (0..<n).compactMap { o.accessibilityElement(at: $0) as? NSObject } }
        if let v = o as? UIView { kids += v.subviews }
        return [o] + kids.flatMap { nodes($0, depth + 1) }
    }
    private func button(_ label: String, _ o: NSObject) -> NSObject? {
        nodes(o).first { $0.accessibilityLabel == label && $0.accessibilityTraits.contains(.button) }
    }
    private func alert(_ window: UIWindow) -> UIAlertController? {
        var top = window.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top as? UIAlertController
    }
    private let text = "Studio may still list this iPhone. Turn it off there: Settings, General, Agent control, Sign in from iPhone."

    func testForgetOfAMacThatIsOffSaysSo() async throws {
        try automation(true)
        defer { try? automation(false) }
        at["127.0.0.1"] = 1
        save(.confirmed, listed: true)
        let window = try window(NavigationStack(path: .constant([1])) { Text("x").navigationDestination(for: Int.self) { _ in ForgetKeyPage(store: self.store, id: self.id) } })
        defer { window.isHidden = true; window.rootViewController = nil }
        try await until("the button") { button("Forget Key", window) != nil }
        let field = try XCTUnwrap(nodes(window).compactMap { $0 as? UITextField }.first)
        field.becomeFirstResponder()
        field.insertText("studio")
        try await until("on") { button("Forget Key", window)?.accessibilityTraits.contains(.notEnabled) == false }
        func bar(_ c: UIViewController?) -> UINavigationController? { c as? UINavigationController ?? c?.children.lazy.compactMap { bar($0) }.first }
        XCTAssertEqual(bar(window.rootViewController)?.topViewController?.navigationItem.hidesBackButton, false)
        store.leaving = [id]
        try await until("off while it goes") { button("Forgetting…", window)?.accessibilityTraits.contains(.notEnabled) == true }
        XCTAssertEqual(bar(window.rootViewController)?.topViewController?.navigationItem.hidesBackButton, true, "what it came to is said on this page")
        store.leaving = []
        try await until("on again") { button("Forget Key", window)?.accessibilityTraits.contains(.notEnabled) == false }
        _ = button("Forget Key", window)?.accessibilityActivate()
        try await until("the alert") { alert(window) != nil }
        XCTAssertEqual(alert(window)?.message, text)
        XCTAssertEqual(store.machines[0].keys?.held, true)
    }

    func testRemoveOfAMacThatIsOffSaysSo() async throws {
        try automation(true)
        defer { try? automation(false) }
        at["127.0.0.1"] = 1
        save(.confirmed, listed: true)
        let window = try window(NavigationStack { ConnectScreen(store: store, onConnect: { _ in }) })
        defer { window.isHidden = true; window.rootViewController = nil }
        store.leaving = [id]
        try await until("off while it goes") { button("Removing…", window)?.accessibilityTraits.contains(.notEnabled) == true }
        store.leaving = []
        try await until("the button") { button("Remove", window) != nil }
        _ = button("Remove", window)?.accessibilityActivate()
        try await until("the alert") { alert(window) != nil }
        XCTAssertEqual(alert(window)?.message, text)
        XCTAssertEqual(store.machines, [])
    }
}
