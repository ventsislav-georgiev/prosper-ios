import Combine
import CryptoKit
import Network
import SwiftUI
import XCTest
@testable import Prosper

/// #2945: a made-up P-256 key in memory, and the self-signed certificate around it.
struct FakeKey {
    let key: SecKey, hash: String, identity: SecIdentity

    init() throws {
        key = try XCTUnwrap(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256] as CFDictionary, nil))
        let pub = try XCTUnwrap(SecKeyCopyPublicKey(key)), point = try XCTUnwrap(SecKeyCopyExternalRepresentation(pub, nil) as Data?)
        // Made here too, by other means than the app's.
        let b64 = SHA256.hash(data: try P256.Signing.PublicKey(x963Representation: point).x963Representation).withUnsafeBytes { Data($0).base64EncodedString() }
        hash = String(b64.dropLast()).map { $0 == "+" ? "-" : $0 == "/" ? "_" : String($0) }.joined()
        func item(_ tag: UInt8, _ c: [UInt8]) -> [UInt8] {
            let n = c.count
            return [tag] + (n < 128 ? [UInt8(n)] : n < 256 ? [0x81, UInt8(n)] : [0x82, UInt8(n >> 8), UInt8(n & 255)]) + c
        }
        let ecdsa = item(0x30, item(0x06, [0x2A, 0x86, 0x48, 0xCE, 0x3D, 4, 3, 2]))
        let alg = item(0x30, item(0x06, [0x2A, 0x86, 0x48, 0xCE, 0x3D, 2, 1]) + item(0x06, [0x2A, 0x86, 0x48, 0xCE, 0x3D, 3, 1, 7]))
        let name = item(0x30, item(0x31, item(0x30, item(0x06, [0x55, 4, 3]) + item(0x0C, Array("Fake".utf8)))))
        let dates = item(0x30, item(0x17, Array("250101000000Z".utf8)) + item(0x17, Array("491231235959Z".utf8)))
        let body = item(0x30, item(0xA0, item(0x02, [2])) + item(0x02, [1]) + ecdsa + name + dates + name + item(0x30, alg + item(0x03, [0] + point)))
        let sig = try XCTUnwrap(SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, Data(body) as CFData, nil) as Data?)
        let cert = try XCTUnwrap(SecCertificateCreateWithData(nil, Data(item(0x30, body + ecdsa + item(0x03, [0] + sig))) as CFData))
        identity = try XCTUnwrap(SecIdentityCreate(nil, cert, key))
    }

    func options(_ version: tls_protocol_version_t = .TLSv13) -> NWProtocolTLS.Options {
        let o = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(o.securityProtocolOptions, sec_identity_create(identity)!)
        sec_protocol_options_set_min_tls_protocol_version(o.securityProtocolOptions, version)
        sec_protocol_options_set_max_tls_protocol_version(o.securityProtocolOptions, version)
        return o
    }
}

/// A port of a made-up Mac on loopback: answers 0x08, 0x03 and 0x01, and keeps what it was sent.
final class Port {
    let listener: NWListener
    let wire = Wire(), accepted = Box(0), open = Box<NWConnection?>(nil)
    let info = Box(#"{"device_id":"d1"}"#), answers = Box(true)
    var number: UInt16 { listener.port!.rawValue }
    var types: [UInt8] {
        var b = wire.bytes, out: [UInt8] = []
        while let (type, _) = try? FrameCodec.pop(&b) { out.append(type) }
        return out
    }

    init(_ tls: NWProtocolTLS.Options? = nil, raw: ((NWConnection) -> Void)? = nil) throws {
        let wire = wire, accepted = accepted, open = open, info = info, answers = answers
        listener = try loopbackServer(tls: tls) { c in
            accepted.v += 1
            open.v = c
            if let raw { return raw(c) }
            var buf = Data()
            func read() {
                c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, err in
                    if let d { wire.bytes.append(d); buf.append(d) }
                    while answers.v, let (type, _) = try? FrameCodec.pop(&buf) {
                        let reply: (UInt8, String)? = [0x08: (0x18, info.v), 0x03: (0x11, "[]"), 0x01: (0x10, "$ "),
                                                       0x2d: (0x14, #"{"pattern":"x","updated":1}"#)][type]
                        if let reply { c.send(content: FrameCodec.encode(reply.0, Data(reply.1.utf8)), completion: .idempotent) }
                    }
                    if !done, err == nil { read() }
                }
            }
            read()
        }
    }
}

/// #2945: the phone keeps a Mac's key and talks to that Mac on port 8772 alone.
@MainActor
final class MacKeyTests: XCTestCase {
    /// One for each test: what a test before left running can still write its own list.
    private let suite = "mac-key-tests-\(UUID().uuidString)"
    private var defaults: UserDefaults!
    private var store: MachineStore!
    private var ports: [Port] = []
    private let id = UUID()
    private let savedRead = SavedMacs.read
    private let savedTransport = SavedSignInMacs.transport

    override func setUp() async throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        store = MachineStore(defaults: defaults)
        let defaults = defaults!
        SavedMacs.read = { SavedMacs.data(inExtension: false, app: defaults) }
        SavedSignInMacs.transport = { ProsperTransport(host: $0, port: 1, securePort: 1, mac: .mac($1)) }   // #3585: nothing listens there
    }

    override func tearDown() async throws {
        ports.forEach { $0.listener.cancel() }
        ports = []
        SavedMacs.read = savedRead
        SavedSignInMacs.transport = savedTransport
        ProsperTransport.allowsLoopback = true
        defaults.removePersistentDomain(forName: suite)
    }

    private func until(_ what: String, _ seconds: TimeInterval = 5, _ ok: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !ok() {
            if Date() > end { return XCTFail("timed out waiting for: \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func port(_ tls: NWProtocolTLS.Options? = nil, raw: ((NWConnection) -> Void)? = nil) async throws -> Port {
        let p = try Port(tls, raw: raw)
        ports.append(p)
        try await until("listening") { (p.listener.port?.rawValue ?? 0) != 0 }
        return p
    }

    /// A port nothing listens on any more.
    private func closedPort() async throws -> UInt16 {
        let p = try await port(), n = p.number
        p.listener.cancel()
        try await Task.sleep(nanoseconds: 200_000_000)
        return n
    }

    private func save(_ key: MacKey?) {
        store.machines = [Machine(id: id, name: "Studio", addresses: ["127.0.0.1"], keys: key.map { MacKeys(key: $0) })]
    }

    private func transport(_ plain: UInt16, _ secure: UInt16) -> ProsperTransport {
        let t = ProsperTransport(host: "127.0.0.1", port: plain, securePort: secure, mac: .mac(id))
        t.replyDeadline = 3
        t.watchSilence = 3
        return t
    }

    private func fails(_ what: String, within seconds: TimeInterval = 2.5, _ body: () async throws -> Void) async -> String {
        let start = Date()
        do { try await body(); XCTFail("\(what): went through"); return "" } catch {
            XCTAssertLessThan(Date().timeIntervalSince(start), seconds, what)
            return "\(error)"
        }
    }

    // MARK: The check

    func testTheRightKeyWorksAndTheConnectionSaysWhatItProved() async throws {
        let key = try FakeKey(), plain = try await port(), secure = try await port(key.options())
        secure.info.v = #"{"device_id":"d1","ops":["watch"]}"#
        let t = transport(plain.number, secure.number)
        for state in [MacKey.State.seen, .confirmed] {
            save(MacKey(hash: key.hash, state: state))
            _ = try await t.listSessions()
            let link = try await t.link()
            XCTAssertEqual(link.key, MacKey(hash: key.hash, state: state))
            let info = await t.hello(link)
            XCTAssertEqual(info?.key, link.key)
            XCTAssertEqual(info?.ops, [.watch])
            link.conn.cancel()
        }
        XCTAssertEqual(secure.types, [0x03, 0x08, 0x03, 0x08])
        XCTAssertEqual(plain.accepted.v, 0)
        save(nil)
        let info = try await t.machineInfo()
        XCTAssertNotNil(info)
        XCTAssertNil(info?.key, "on 8771 nothing is proved")
        XCTAssertEqual(plain.accepted.v, 1)
    }

    func testAWrongKeyIsSentNothing() async throws {
        let plain = try await port(), secure = try await port(try FakeKey().options())
        save(MacKey(hash: try FakeKey().hash, state: .confirmed))
        let t = transport(plain.number, secure.number)
        let clip = ClipboardUpload(id: UUID(), date: Date(), data: Data("secret".utf8), kind: "text", live: true)
        for (name, request) in [("list", { _ = try await t.listSessions() }), ("attach", { _ = try await t.attach(name: "a", cols: 80, rows: 24) }),
                                ("clip", { _ = try await t.clipboardUpload(clip) }), ("handshake", { _ = try await t.machineInfo() }),
                                ("watch", { for try await _ in t.watch(device: "d") {} })] as [(String, () async throws -> Void)] {
            let error = await fails(name, request)
            XCTAssertEqual(error, #"wrongKey("127.0.0.1")"#, name)
        }
        XCTAssertEqual(secure.accepted.v, 5)
        XCTAssertEqual(secure.wire.bytes, Data(), "not one byte")
        XCTAssertEqual(plain.accepted.v, 0, "8771 is never the way round")
    }

    /// The closed port is also the Mac where only `dch serve` answers, on 8771.
    func testNoSecureAnswerEndsAtOnceAndNever8771() async throws {
        let key = try FakeKey(), plain = try await port()
        save(MacKey(hash: key.hash, state: .seen))
        let closed = try await closedPort()
        let old = try await port(key.options(.TLSv12))
        let garbage = try await port(raw: { $0.send(content: Data("HTTP/1.1 400 Bad Request\r\n\r\n".utf8), completion: .idempotent) })
        for (name, n) in [("closed", closed), ("TLS 1.2", old.number), ("no TLS", garbage.number)] {
            let error = await fails(name) { _ = try await transport(plain.number, n).listSessions() }
            XCTAssertEqual(error, "noSecureAnswer", name)
        }
        XCTAssertEqual(old.wire.bytes, Data())
        XCTAssertEqual(plain.accepted.v, 0)
    }

    func testADropOrSilenceInTheHandshakeIsUnreachable() async throws {
        let plain = try await port(), drops = try await port(raw: { $0.cancel() }), silent = try await port(raw: { _ in })
        save(MacKey(hash: try FakeKey().hash, state: .seen))
        let dropped = await fails("drop") { _ = try await transport(plain.number, drops.number).listSessions() }
        XCTAssertTrue(dropped.hasPrefix("hostUnreachable"), dropped)
        let silence = await fails("silence") { _ = try await transport(plain.number, silent.number).connect(timeout: 0.5) }
        XCTAssertEqual(silence, #"hostUnreachable("timed out")"#)
        XCTAssertEqual(plain.accepted.v, 0)
    }

    func testWhatAStoppedHandshakeMeans() throws {
        let key = try FakeKey(), pub = try XCTUnwrap(SecKeyCopyPublicKey(key.key))
        func check(_ judge: SecKey??) -> KeyCheck {
            let c = KeyCheck(hash: key.hash)
            if let judge { _ = c.judge(judge) }
            return c
        }
        let none = check(nil), right = check(.some(pub)), wrong = check(.some(nil))
        XCTAssertEqual([none.verdict, right.verdict, wrong.verdict], [.none, .right, .wrong])
        for (c, e, want) in [
            (wrong, .tls(-9808), #"wrongKey("a")"#), (wrong, .posix(.ECONNRESET), #"wrongKey("a")"#),
            (right, .tls(-9845), #"wrongKey("a")"#),   // the right certificate, another key
            (right, .tls(errSSLClosedAbort), "hostUnreachable"), (none, .tls(errSSLClosedNoNotify), "hostUnreachable"),
            (none, .tls(errSSLClosedGraceful), "hostUnreachable"), (none, .posix(.ECONNRESET), "hostUnreachable"),
            (none, .tls(-9836), "noSecureAnswer"), (none, .posix(.ECONNREFUSED), "noSecureAnswer"),
            (none, .posix(.ENETDOWN), "nil"), (none, .posix(.ETIMEDOUT), "nil"),
        ] as [(KeyCheck, NWError, String)] {
            let got = c.failure(e, at: "a").map { "\($0)" } ?? "nil"
            XCTAssertTrue(got.hasPrefix(want), "\(c.verdict) \(e): \(got)")
        }
        XCTAssertTrue(ProsperTransport.droppedBeforeReply(NWError.tls(errSSLClosedNoNotify)))
        XCTAssertFalse(ProsperTransport.droppedBeforeReply(NWError.tls(-9836)))
    }

    /// The hash of any other kind of key is none, and the value in 0x18 has one shape.
    func testTheHash() throws {
        let key = try FakeKey()
        XCTAssertEqual(MacKey.hash(of: try XCTUnwrap(SecKeyCopyPublicKey(key.key))), key.hash)
        XCTAssertEqual(key.hash.utf8.count, 43)
        for (type, bits) in [(kSecAttrKeyTypeECSECPrimeRandom, 384), (kSecAttrKeyTypeRSA, 2048)] {
            let other = try XCTUnwrap(SecKeyCreateRandomKey([kSecAttrKeyType: type, kSecAttrKeySizeInBits: bits] as CFDictionary, nil))
            XCTAssertNil(MacKey.hash(of: try XCTUnwrap(SecKeyCopyPublicKey(other))))
        }
        XCTAssertEqual(MacKey.hash(key.hash), key.hash)
        let a = String(repeating: "a", count: 42)
        for bad in [a, a + "aa", a + "=", a + "+", a + "/", a + "é", "", 5, nil, [key.hash]] as [Any?] { XCTAssertNil(MacKey.hash(bad), "\(String(describing: bad))") }
        for end in ["-", "_", "Z", "9"] { XCTAssertEqual(MacKey.hash(a + end), a + end) }
        XCTAssertEqual(ProsperTransport.decodeMachineInfo(Data(#"{"device_id":"d","tls":"\#(key.hash)"}"#.utf8))?.tls, key.hash)
        XCTAssertNil(ProsperTransport.decodeMachineInfo(Data(#"{"device_id":"d","tls":"short"}"#.utf8))?.tls)
    }

    /// #2944's rule holds inside TLS, and with Tailscale off nothing is said of the Mac.
    func testTheTailscaleRuleStays() async throws {
        let key = try FakeKey(), secure = try await port(key.options()), plain = try await port()
        save(MacKey(hash: key.hash, state: .seen))
        ProsperTransport.allowsLoopback = false
        let t = transport(plain.number, secure.number)
        t.interfaces = { [("utun4", [100, 64, 0, 1])] }
        let refused = await fails("not Tailscale") { _ = try await t.listSessions() }
        XCTAssertEqual(refused, "notTailscale(Prosper.TailnetPath.Refusal.ownOutside)")
        XCTAssertEqual(secure.wire.bytes, Data())
        save(MacKey(hash: try FakeKey().hash, state: .seen))
        let on = await fails("on") { _ = try await t.listSessions() }
        XCTAssertEqual(on, #"wrongKey("127.0.0.1")"#)
        t.interfaces = { [("en0", [192, 168, 1, 5])] }
        for n in [secure.number, try await closedPort()] {
            let t = transport(plain.number, n)
            t.interfaces = { [("en0", [192, 168, 1, 5])] }
            let off = await fails("off") { _ = try await t.listSessions() }
            XCTAssertEqual(off, "notTailscale(Prosper.TailnetPath.Refusal.ownOutside)")
        }
    }

    // MARK: The lookup at each connect

    func testAnOpenSessionGoesOnInTLSAndKeepsWhatWasTyped() async throws {
        let key = try FakeKey(), plain = try await port(), secure = try await port(key.options())
        save(nil)
        let conn = SessionConnection(transport: transport(plain.number, secure.number), session: DchSession(name: "t", alias: nil))
        defer { conn.close() }
        let shown = Box(0)
        conn.onBytes = { _ in shown.v += 1 }
        conn.start(cols: 80, rows: 24)
        try await until("live on 8771") { shown.v == 1 && conn.state == .connected }
        store.update(id) { $0.learned(key.hash) }
        // The first retry comes at once, so typed in the same moment.
        func typeOnDrop(_ text: String, _ typed: Box<Bool>) -> AnyCancellable {
            conn.$state.sink { state in
                guard state != .connected, !typed.v else { return }
                typed.v = true
                conn.send(Array(text.utf8)[...])
            }
        }
        let first = Box(false), one = typeOnDrop("ls", first)
        defer { one.cancel() }
        plain.open.v?.cancel()
        try await until("dropped") { first.v }
        try await until("typed text arrives on 8772") { secure.wire.input == [Array("ls".utf8)] }
        XCTAssertEqual(plain.accepted.v, 1)
        // And a drop of the TLS link itself.
        let n = secure.accepted.v, typed = Box(false)
        let two = typeOnDrop("pwd", typed)
        defer { two.cancel() }
        secure.open.v?.cancel()
        try await until("dropped again") { typed.v }
        try await until("typed text arrives again") { secure.wire.input == [Array("ls".utf8), Array("pwd".utf8)] }
        XCTAssertEqual(secure.accepted.v, n + 1)
        XCTAssertEqual(plain.accepted.v, 1)
    }

    /// The Mac got a key, lost it or was removed while the connection was being made.
    func testAChangeWhileDialing() async throws {
        let key = try FakeKey(), plain = try await port(), secure = try await port(key.options())
        save(nil)
        let before = SavedMacs.read()
        save(MacKey(hash: key.hash, state: .seen))
        let after = SavedMacs.read(), reads = Box(0)
        func change(_ a: Data?, _ b: Data?) { reads.v = 0; SavedMacs.read = { reads.v += 1; return reads.v == 1 ? a : b } }
        let t = transport(plain.number, secure.number)
        change(before, after)
        let link = try await t.link()
        XCTAssertEqual(link.key?.hash, key.hash)
        link.conn.cancel()
        XCTAssertEqual([plain.accepted.v, secure.accepted.v], [1, 1])
        change(after, before)
        let back = try await t.link()
        XCTAssertNil(back.key)
        back.conn.cancel()
        change(before, nil)
        let gone = await fails("removed") { _ = try await t.listSessions() }
        XCTAssertEqual(gone, "macRemoved")
        XCTAssertEqual(plain.wire.bytes, Data())
    }

    func testARemovedMacGetsNothing() async throws {
        let plain = try await port()
        save(nil)
        let mac = store.machines[0], t = transport(plain.number, plain.number)
        _ = await store.leave(mac.id, .remove)
        let list = await fails("list") { _ = try await t.listSessions() }
        XCTAssertEqual(list, "macRemoved")
        XCTAssertEqual(plain.accepted.v, 0)
        // The keyboards, by the id alone: a name that is never found, should the guard fail.
        let clip = ClipboardUpload(id: UUID(), date: Date(), data: Data("secret".utf8), kind: "text", live: true)
        for id in [mac.id.uuidString, "no id"] {
            let push = await fails("push") { _ = try await ClipboardPush.send(.init(id: id, addresses: ["mac.invalid"]), clip) }
            XCTAssertEqual(push, "macRemoved")
        }
        let run = await fails("Commands") { _ = try await CommandsSession.reach(Machine(id: mac.id, name: "Studio", addresses: ["mac.invalid"]))() }
        XCTAssertEqual(run, #"server("This Mac is no longer saved in Prosper. Open Prosper.")"#)
    }

    /// The app reads its own list, an extension the App Group's.
    func testWhichListIsRead() throws {
        save(nil)
        let shared = try XCTUnwrap(UserDefaults(suiteName: suite + "-shared"))
        defer { shared.removePersistentDomain(forName: suite + "-shared") }
        shared.set(Data("x".utf8), forKey: "share.machines")
        XCTAssertEqual(SavedMacs.data(inExtension: true, app: defaults, shared: shared), Data("x".utf8))
        XCTAssertEqual(SavedMacs.data(inExtension: false, app: defaults, shared: shared), defaults.data(forKey: "machines.v1"))
        XCTAssertEqual(SavedMacs.group, ShareInbox.group)
        XCTAssertEqual(SavedMacs.group, KeyboardSettings.suiteName)
        let real = ShareInbox.defaults
        defer { ShareInbox.defaults = real }
        ShareInbox.defaults = { shared }
        save(MacKey(hash: "h", state: .confirmed))
        ShareInbox.save(machines: store.machines)
        SavedMacs.read = { SavedMacs.data(inExtension: true, shared: shared) }
        XCTAssertEqual(SavedMacs.find(id)?.key, MacKey(hash: "h", state: .confirmed), "the key travels with the Mac")
        ShareInbox.save(machines: [])
    }

    // MARK: Learning

    private func learn(_ t: ProsperTransport) async throws -> Bool {
        let info = try await t.machineInfo()
        return await store.learn(try XCTUnwrap(info), over: t, for: id)
    }

    func testAKeyIsLearnedOnceItIsProved() async throws {
        let key = try FakeKey(), plain = try await port(), secure = try await port(key.options())
        plain.info.v = #"{"device_id":"d1","tls":"\#(key.hash)"}"#
        save(nil)
        let t = transport(plain.number, secure.number)
        let learned = try await learn(t)
        XCTAssertTrue(learned)
        XCTAssertEqual(store.machines[0].keys, MacKeys(key: MacKey(hash: key.hash, state: .seen)))
        XCTAssertEqual(MachineStore(defaults: defaults).machines[0].key?.hash, key.hash, "saved")
        // Whatever 0x18 says later: no `tls`, or another one.
        for info in [#"{"device_id":"d1"}"#, #"{"device_id":"d1","tls":"\#(try FakeKey().hash)"}"#] {
            secure.info.v = info
            let again = try await learn(t)
            XCTAssertFalse(again)
        }
        _ = try await t.listSessions()
        XCTAssertEqual(store.machines[0].key?.hash, key.hash)
        XCTAssertEqual(plain.accepted.v, 1, "the first handshake alone")
    }

    func testAKeyThatIsNotProvedChangesNothing() async throws {
        let key = try FakeKey(), other = try FakeKey(), plain = try await port()
        let secure = try await port(other.options()), mute = try await port(key.options()), silent = try await port(raw: { _ in })
        mute.answers.v = false
        save(nil)
        let closed = try await closedPort()
        for (name, tls, n) in [("closed", key.hash, closed), ("another key", key.hash, secure.number), ("no answer inside", key.hash, mute.number),
                               ("malformed", "abc", secure.number), ("blocked", key.hash, silent.number)] {
            plain.info.v = #"{"device_id":"d1","tls":"\#(tls)"}"#
            let t = transport(plain.number, n)
            let learned = Box<Bool?>(nil)
            Task { learned.v = try? await learn(t) }
            try await until("\(name): ends", 8) { learned.v != nil }
            XCTAssertEqual(learned.v, false, name)
            XCTAssertNil(store.machines[0].keys, name)
            _ = try await t.listSessions()   // on 8771, as before
        }
        XCTAssertEqual(secure.accepted.v, 1, "a malformed hash is not even dialed")
        XCTAssertEqual(secure.wire.bytes, Data())
    }

    /// Edited, or learned by another task, while port 8772 was asked.
    func testAnEditWhileLearning() async throws {
        let key = try FakeKey(), plain = try await port(), secure = try await port(key.options())
        plain.info.v = #"{"device_id":"d1","tls":"\#(key.hash)"}"#
        secure.answers.v = false
        save(nil)
        let t = transport(plain.number, secure.number), task = Task { try await learn(t) }
        try await until("asked") { secure.types == [0x08] }
        store.update(id) { $0.addresses = ["100.64.0.9"] }
        secure.open.v?.send(content: FrameCodec.encode(0x18, Data(#"{"device_id":"d1"}"#.utf8)), completion: .idempotent)
        let learned = try await task.value
        XCTAssertFalse(learned)
        XCTAssertNil(store.machines[0].keys, "the new address may be another Mac")
    }

    // MARK: Several addresses

    func testOneWrongAddressDoesNotStopTheWalk() async throws {
        let key = try FakeKey(), good = try await port(key.options()), bad = try await port(try FakeKey().options()), plain = try await port()
        save(MacKey(hash: key.hash, state: .seen))
        let (_, addr) = try await connectFirst(["bad", "good"]) { a in
            try await self.transport(plain.number, a == "good" ? good.number : bad.number).listSessions()
        }
        XCTAssertEqual(addr, "good")
        XCTAssertEqual(bad.wire.bytes, Data())
        XCTAssertEqual(plain.accepted.v, 0)
    }

    func testWhichErrorIsShown() async {
        let wrong = TransportError.wrongKey("a"), shut = TransportError.noSecureAnswer, silent = TransportError.hostUnreachable("timed out")
        let off = TransportError.notTailscale(.peerOutside)
        for (errors, want) in [([wrong, silent], wrong), ([silent, wrong], wrong), ([wrong, shut], wrong), ([wrong, off], wrong), ([shut, silent], shut),
                               ([shut, wrong], wrong), ([silent, shut], shut), ([wrong, .server("off")], .server("off"))] {
            let left = Box(errors)
            let got = await fails("walk") {
                _ = try await connectFirst(errors.map { _ in "a" }, interfaces: { [("utun4", [100, 64, 0, 1])] }) { _ -> Int in throw left.v.removeFirst() }
            }
            XCTAssertEqual(got, "\(want)", "\(errors)")
        }
    }

    // MARK: What is stored

    func testAnOldListReadsAndAnUnknownStateIsTheWeaker() throws {
        let id = UUID().uuidString
        defaults.set(Data(#"[{"id":"\#(id)","name":"Studio","addresses":["a"]}]"#.utf8), forKey: "machines.v1")
        let old = MachineStore(defaults: defaults).machines
        XCTAssertEqual(old.map(\.name), ["Studio"])
        XCTAssertNil(old.first?.keys)
        defaults.set(Data(#"[{"id":"\#(id)","name":"Studio","addresses":["a"],"keys":{"key":{"hash":"h","state":"later"}}}]"#.utf8), forKey: "machines.v1")
        XCTAssertEqual(MachineStore(defaults: defaults).machines.first?.key, MacKey(hash: "h", state: .seen))
        for state in [MacKey.State.seen, .confirmed] {
            save(MacKey(hash: "h", state: state))
            XCTAssertEqual(MachineStore(defaults: defaults).machines, store.machines)
        }
    }

    func testAnEditKeepsTheKeyLearnedMeanwhile() {
        save(nil)
        var draft = store.machines[0]
        draft.name = "Desk"
        store.update(id) { $0.learned("h") }
        store.update(id) { $0.edit(draft) }
        XCTAssertEqual(store.machines[0].name, "Desk")
        XCTAssertEqual(store.machines[0].key?.hash, "h")
    }

    /// The keyboards' cache keeps no key, and a learned key is no reason to write it again.
    func testTheCommandsCacheHoldsNoKey() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        save(MacKey(hash: "h", state: .seen))
        let cache = CommandStore(dir: dir)
        cache.connected(store.machines[0])
        XCTAssertEqual(cache.load()?.machine.id, id)
        XCTAssertNil(cache.load()?.machine.keys)
        let file = dir.appendingPathComponent("commands.json"), old = Date(timeIntervalSince1970: 1)
        try? FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
        cache.connected(store.machines[0])
        XCTAssertEqual((try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date, old, "not written again")
        XCTAssertFalse(String(decoding: (try? Data(contentsOf: dir.appendingPathComponent("commands.json"))) ?? Data(), as: UTF8.self).contains("keys"))
    }

    // MARK: Forget

    func testForgetAndWhatComesBack() {
        save(MacKey(hash: "h", state: .confirmed))
        store.update(id) { $0.learned("other") }
        XCTAssertEqual(store.machines[0].key?.hash, "h", "never taken over by itself")
        store.update(id) { $0.forgetKey() }
        XCTAssertEqual(store.machines[0].keys, MacKeys(forgotten: MacKey(hash: "h", state: .confirmed), held: true))
        store.update(id) { $0.forgetKey() }
        XCTAssertEqual(store.machines[0].keys?.forgotten?.hash, "h", "twice is once")
        let forgotten = store.machines[0]
        store.update(id) { $0.learned("h") }
        XCTAssertEqual(store.machines[0].keys, MacKeys(key: MacKey(hash: "h", state: .confirmed)), "the same key is proven")
        store.machines = [forgotten]
        store.update(id) { $0.learned("other") }
        XCTAssertEqual(store.machines[0].keys, MacKeys(key: MacKey(hash: "other", state: .seen), isNew: true))
    }

    func testAfterForgetNothingGoesByItself() async throws {
        let plain = try await port()
        save(MacKey(hash: "h", state: .seen))
        store.update(id) { $0.forgetKey() }
        let t = transport(plain.number, plain.number)
        let sync = await fails("sync") { _ = try await t.byItself.listSessions() }
        XCTAssertEqual(sync, "keyForgotten")
        let clip = ClipboardUpload(id: UUID(), date: Date(), data: Data("secret".utf8), kind: "text", live: true)
        let push = await fails("push") { _ = try await ClipboardPush.send(.init(id: id.uuidString, addresses: ["mac.invalid"]), clip) }
        XCTAssertEqual(push, "keyForgotten")
        let run = await fails("Commands") { _ = try await CommandsSession.reach(Machine(id: id, name: "Studio", addresses: ["mac.invalid"]))() }
        XCTAssertEqual(run, "\(TransportError.server("This Mac's key was forgotten. Open Prosper."))")
        XCTAssertEqual(plain.accepted.v, 0)
        _ = try await t.listSessions()   // a person's own
        XCTAssertEqual(plain.accepted.v, 1)
        store.update(id) { $0.keys?.held = nil }   // Turn On Without a Key
        _ = try await t.byItself.listSessions()
        XCTAssertEqual(plain.accepted.v, 2)
    }

    /// The session list learns the key by itself, and its syncs wait for one after Forget.
    func testTheListLearnsAndHoldsItsSyncs() async throws {
        let key = try FakeKey(), plain = try await port(), secure = try await port(key.options())
        let dir = SessionsSnapshot.dir, pattern = SidekickSync.defaults
        SessionsSnapshot.dir = { nil }
        SidekickSync.defaults = defaults
        defer { SessionsSnapshot.dir = dir; SidekickSync.defaults = pattern; SidekickSync.offer([], over: DemoTransport()) }
        let history = ClipboardSync.history
        ClipboardSync.history = { nil }
        defer { ClipboardSync.offer([], over: DemoTransport(), machine: ""); ClipboardSync.history = history }
        let account = AccountStore(stored: .some(nil), channelDefaults: defaults)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        // No address: the list asks the transport it was given, and the name stands for the address.
        store.machines = [Machine(id: id, name: "127.0.0.1", addresses: [],
                                  keys: MacKeys(forgotten: MacKey(hash: key.hash, state: .confirmed), held: true))]
        let t = transport(plain.number, secure.number)
        func show() -> UIWindow {
            let window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(rootView: NavigationStack {
                SessionListView(transport: t, title: "Studio", machine: store.machines[0], store: store, account: account)
            })
            window.makeKeyAndVisible()
            return window
        }
        plain.info.v = #"{"device_id":"d1","server":"dch","ops":["sidekick","clipboard"]}"#
        let first = show()
        try await until("handshake") { plain.types.contains(0x08) && SidekickSync.mac != nil && !SidekickSync.running }
        XCTAssertFalse(plain.types.contains(0x2d), "held")
        let clips = try XCTUnwrap(ClipboardSync.mac?.transport)
        let clip = await fails("clipboard") { _ = try await clips.listSessions() }
        XCTAssertEqual(clip, "keyForgotten")
        first.isHidden = true
        first.rootViewController = nil

        plain.info.v = #"{"device_id":"d1","server":"dch","ops":["sidekick"],"tls":"\#(key.hash)"}"#
        let second = show()
        defer { second.isHidden = true; second.rootViewController = nil }
        try await until("learned") { store.machines[0].key?.state == .confirmed }
        try await until("the sync goes, in TLS") { secure.types.contains(0x2d) }
        XCTAssertFalse(plain.types.contains(0x2d))
    }

    /// The list offers the sidekick its plain transport when the ops change.
    func testTheSidekickHoldsToo() async throws {
        let pattern = SidekickSync.defaults, plain = try await port()
        SidekickSync.defaults = defaults
        defer { SidekickSync.offer([], over: DemoTransport()); SidekickSync.defaults = pattern }
        store.machines = [Machine(id: id, name: "Studio", addresses: ["127.0.0.1"], keys: MacKeys(forgotten: MacKey(hash: "h", state: .seen), held: true))]
        SidekickSync.offer([.sidekick], over: transport(plain.number, plain.number))
        let mac = try XCTUnwrap(SidekickSync.mac)
        let error = await fails("sidekick") { _ = try await mac.listSessions() }
        XCTAssertEqual(error, "keyForgotten")
        XCTAssertEqual(plain.accepted.v, 0)
    }

    func testANewKeyIsSaid() async throws {
        save(MacKey(hash: "h", state: .seen))
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        defer { window.isHidden = true; window.rootViewController = nil }
        let root = UIHostingController(rootView: Text("x").modifier(NewKeyAlert(store: store, id: id)))
        window.rootViewController = root
        window.makeKeyAndVisible()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(root.presentedViewController)
        store.update(id) { $0.keys?.isNew = true }
        try await until("the alert") { root.presentedViewController is UIAlertController }
        let alert = try XCTUnwrap(root.presentedViewController as? UIAlertController)
        XCTAssertEqual(alert.title, NewKeyAlert.title)
        XCTAssertEqual(alert.message, NewKeyAlert.text("Studio"))
    }

    // MARK: What a person sees

    func testTheWords() {
        let wrong = TransportError.wrongKey("100.64.0.9"), shut = TransportError.noSecureAnswer
        XCTAssertEqual(TransportError.message(wrong, host: "Studio"), "This is not the Mac you paired. Something answered at 100.64.0.9, but it could not prove that it is “Studio”. Nothing was sent to it. Most likely the Mac was erased or replaced, or this address now belongs to another machine. It could also be someone posing as your Mac. At the Mac: Prosper, Settings, General, Remote Terminal, Pair iPhone, then use its code here. Away from it: check in the Tailscale app which machine has this address.")
        XCTAssertEqual(TransportError.message(shut, host: "Studio"), "“Studio” did not answer securely. Prosper may not be running there, only dch, or it is an older version. This iPhone no longer connects to it without its key.")
        XCTAssertEqual(wrong.localizedDescription, TransportError.message(wrong, host: "this Mac"))
        for (e, line) in [(wrong, "This Mac's key doesn't match."), (shut, "This Mac did not answer securely."),
                          (.macRemoved, "This Mac is no longer saved in Prosper."), (.keyForgotten, "This Mac's key was forgotten.")] as [(TransportError, String)] {
            XCTAssertEqual(e.keyLine, line)
            XCTAssertFalse(e.isRefusal)
            XCTAssertFalse(SessionListView.offersWake(e, server: nil))
        }
        XCTAssertEqual(TransportError.macRemoved.localizedDescription, "This Mac is no longer saved in Prosper.")
        XCTAssertNil(TransportError.hostUnreachable("x").keyLine)
        XCTAssertTrue(wrong.isDown && shut.isDown, "the list's poll dials again")
        XCTAssertFalse(TransportError.macRemoved.isDown || TransportError.keyForgotten.isDown)

        var m = Machine(name: "Studio", addresses: ["a"])
        XCTAssertEqual(KeySection.line(m), "Key: not offered")
        m.server = "dch"
        XCTAssertEqual(KeySection.line(m), "Key: not offered by dch")
        m.server = "prosper"
        m.learned("h")
        XCTAssertEqual(KeySection.line(m), "Key: seen, not confirmed")
        m.keys?.key?.state = .confirmed
        XCTAssertEqual(KeySection.line(m), "Key: confirmed")
        m.forgetKey()
        XCTAssertEqual(KeySection.line(m), "Key: forgotten")
    }

    func testForgetNeedsTheName() {
        for (typed, name, ok) in [("Studio", "Studio", true), (" studio ", "Studio", true), ("Ana's  Mac", "Ana’s\u{a0}Mac", true),
                                  ("", "Studio", false), ("Studi", "Studio", false), ("Studio 2", "Studio", false), ("", "", false)] {
            XCTAssertEqual(ForgetKeyPage.matches(typed, name), ok, "\(typed) \(name)")
        }
    }

    func testTheShareSheetsLine() async {
        save(nil)
        let model = ShareModel(machines: store.machines)
        for (e, line) in [(.wrongKey("a"), "This Mac's key doesn't match. Open Prosper."), (.noSecureAnswer, "This Mac did not answer securely. Open Prosper."),
                          (.server("off"), "off")] as [(TransportError, String)] {
            model.list = { _ in throw e }
            await model.load()
            XCTAssertEqual(model.note, line)
        }
    }

    /// A session that gave up says why.
    func testASessionThatGaveUp() async throws {
        let plain = try await port(), secure = try await port(try FakeKey().options())
        save(MacKey(hash: try FakeKey().hash, state: .seen))
        let conn = SessionConnection(transport: transport(plain.number, secure.number), session: DchSession(name: "t", alias: nil),
                                     backoff: BackoffPolicy(base: [0], cap: 0, maxAttempts: 2))
        defer { conn.close() }
        conn.start(cols: 80, rows: 24)
        try await until("gave up") { conn.state == .failed("Couldn't reconnect to t. This Mac's key doesn't match.") }
        XCTAssertEqual(secure.accepted.v, 3)
        XCTAssertEqual(secure.wire.bytes, Data())
    }

    /// SwiftUI builds its accessibility nodes only for an assistive client (as in TailnetRuleTests).
    private func automation(_ on: Bool) throws {
        let sym = try XCTUnwrap(dlsym(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW), "_AXSSetAutomationEnabled"))
        unsafeBitCast(sym, to: (@convention(c) (Bool) -> Void).self)(on)
    }

    private func nodes(_ o: NSObject, _ depth: Int = 0) -> [NSObject] {
        guard depth < 60, (o as? UIView)?.isHidden != true else { return [] }
        var kids = (o.accessibilityElements as? [NSObject]) ?? []
        let n = o.accessibilityElementCount()
        if n > 0, n != NSNotFound { kids += (0..<n).compactMap { o.accessibilityElement(at: $0) as? NSObject } }
        if let v = o as? UIView { kids += v.subviews }
        return [o] + kids.flatMap { nodes($0, depth + 1) }
    }
    private func labels(_ o: NSObject) -> [String] { nodes(o).compactMap(\.accessibilityLabel) }
    private func button(_ label: String, _ o: NSObject) -> NSObject? {
        nodes(o).first { $0.accessibilityLabel == label && $0.accessibilityTraits.contains(.button) }
    }

    /// The Forget page: off until the name is typed. Then the key is gone.
    func testTheForgetPage() async throws {
        try automation(true)
        defer { try? automation(false) }
        save(MacKey(hash: "h", state: .seen))
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        defer { window.isHidden = true; window.rootViewController = nil }
        window.rootViewController = UIHostingController(rootView: NavigationStack { ForgetKeyPage(store: store, id: id) })
        window.makeKeyAndVisible()
        try await until("the button") { button("Forget Key", window) != nil }
        XCTAssertTrue(try XCTUnwrap(button("Forget Key", window)).accessibilityTraits.contains(.notEnabled))
        let field = try XCTUnwrap(nodes(window).compactMap { $0 as? UITextField }.first)
        field.becomeFirstResponder()
        field.insertText("studio")
        try await until("on") { button("Forget Key", window)?.accessibilityTraits.contains(.notEnabled) == false }
        XCTAssertNotNil(store.machines[0].key)
        _ = button("Forget Key", window)?.accessibilityActivate()
        try await until("forgotten") { store.machines[0].key == nil && store.machines[0].keys?.held == true }
    }

    /// Edit, opened before the key was learned, then Save.
    func testSaveInEditKeepsTheKey() async throws {
        try automation(true)
        defer { try? automation(false) }
        save(nil)
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        defer { window.isHidden = true; window.rootViewController = nil }
        window.rootViewController = UIHostingController(rootView: MachineEditor(store: store, draft: store.machines[0]))
        window.makeKeyAndVisible()
        try await until("Edit") { labels(window).contains("Key: not offered") && button("Save", window) != nil }
        store.update(id) { $0.learned("h"); $0.name = "Elsewhere" }
        try await until("the line") { labels(window).contains("Key: seen, not confirmed") && button("Forget This Mac's Key", window) != nil }
        _ = button("Save", window)?.accessibilityActivate()
        try await until("saved") { store.machines[0].name == "Studio" }
        XCTAssertEqual(store.machines[0].key?.hash, "h")
    }

    /// Every caller names its Mac.
    func testNoCallerNamesNoMac() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var found: [String] = []
        for dir in ["Sources", "Keyboard", "KeyboardBulgarian", "Share", "Widgets"] {
            for case let url as URL in try XCTUnwrap(FileManager.default.enumerator(at: app.appendingPathComponent(dir), includingPropertiesForKeys: nil))
            where url.pathExtension == "swift" {
                found += Array(repeating: url.lastPathComponent, count: try String(contentsOf: url, encoding: .utf8).components(separatedBy: ".unsaved").count - 1)
            }
        }
        XCTAssertEqual(found, [])
    }

    /// The card in the list: no wake, no Forget; Try Again only where trying helps.
    func testTheCardInTheList() async throws {
        try automation(true)
        defer { try? automation(false) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let key = try FakeKey(), plain = try await port(), bad = try await port(try FakeKey().options()), closed = try await closedPort()
        for (n, title, again) in [(bad.number, "This is not the Mac you paired", false), (closed, "“Studio” did not answer securely", true)] {
            store.machines = [Machine(id: id, name: "Studio", addresses: [], keys: MacKeys(key: MacKey(hash: key.hash, state: .seen)))]
            let window = UIWindow(windowScene: scene)
            defer { window.isHidden = true; window.rootViewController = nil }
            window.rootViewController = UIHostingController(rootView: NavigationStack {
                SessionListView(transport: transport(plain.number, n), title: "Studio", machine: store.machines[0], store: store,
                                account: AccountStore(stored: .some(nil), channelDefaults: defaults))
            })
            window.makeKeyAndVisible()
            try await until(title) { labels(window).contains { $0.contains(title) } }
            let all = labels(window)
            XCTAssertEqual(all.contains("Try Again"), again, title)
            XCTAssertTrue(all.contains("Close"), title)
            XCTAssertEqual(all.contains("Scan Code"), !again, title)   // #3598
            XCTAssertEqual(all.contains("Type Code"), !again, title)
            XCTAssertTrue(all.contains("What does this mean?"), title)
            XCTAssertFalse(all.contains { $0.contains("remote wake") || $0.contains("Forget") }, title)
        }
        XCTAssertEqual(plain.accepted.v, 0)
    }

    // MARK: #3626: an open list

    /// The list on a screen, and a page to go away to. Put back at the end of the test.
    private func openList(_ t: ProsperTransport, _ away: Away) throws -> UIWindow {
        let dir = SessionsSnapshot.dir, pattern = SidekickSync.defaults, history = ClipboardSync.history, backoff = SessionPoll.failureBackoff
        SessionsSnapshot.dir = { nil }
        SidekickSync.defaults = defaults
        ClipboardSync.history = { nil }
        SessionPoll.failureBackoff = 0.3
        try automation(true)
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        addTeardownBlock { @MainActor [self] in
            window.isHidden = true
            window.rootViewController = nil
            try? automation(false)
            SidekickSync.offer([], over: DemoTransport())
            (SessionsSnapshot.dir, SidekickSync.defaults, ClipboardSync.history, SessionPoll.failureBackoff) = (dir, pattern, history, backoff)
        }
        window.rootViewController = UIHostingController(rootView: AwayStack(away: away, list: SessionListView(
            transport: t, title: "Studio", machine: store.machines[0], store: store,
            account: AccountStore(stored: .some(nil), channelDefaults: defaults))))
        window.makeKeyAndVisible()
        return window
    }

    /// The card comes to an open list with no tap, stays while the key is wrong, and goes once it is right. Over the
    /// stream, and over the poll.
    func testAnOpenListSaysThatTheKeyIsWrong() async throws {
        let key = try FakeKey(), other = try FakeKey().hash, title = "This is not the Mac you paired"
        for ops in [#"["watch"]"#, "[]"] {
            let plain = try await port(), secure = try await port(key.options())
            secure.info.v = #"{"device_id":"d1","server":"dch","ops":\#(ops)}"#
            store.machines = [Machine(id: id, name: "Studio", addresses: [], keys: MacKeys(key: MacKey(hash: key.hash, state: .seen)))]
            let window = try openList(transport(plain.number, secure.number), Away())
            func card() -> Bool { labels(window).contains { $0.contains(title) } }
            try await until("\(ops): open") { secure.types.contains(ops == "[]" ? 0x08 : 0x2e) }
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertFalse(card(), ops)

            store.update(id) { $0.keys?.key?.hash = other }
            let sent = secure.wire.bytes
            try await until("\(ops): the card", 12) { card() }
            let dials = secure.accepted.v, end = Date().addingTimeInterval(12)   // the poll waits 5 s
            while secure.accepted.v < dials + 2, Date() < end {
                XCTAssertTrue(card(), "\(ops): it stays")
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertGreaterThanOrEqual(secure.accepted.v, dials + 2, "\(ops): still asked")
            XCTAssertEqual(secure.wire.bytes, sent, "\(ops): not one byte")

            store.update(id) { $0.keys?.key?.hash = key.hash }
            try await until("\(ops): the card goes", 12) { !card() }
            XCTAssertEqual(plain.accepted.v, 0, ops)
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    /// #3714: Prosper off on the Mac while the list is open: the card waits, and goes soon after Prosper is back. Refresh
    /// says it at once, and its card goes as soon.
    func testAnOpenListWaitsForAMacThatRestarts() async throws {
        let times = (RefusedPort.patience, RefusedPort.retry)
        defer { (RefusedPort.patience, RefusedPort.retry) = times }
        RefusedPort.retry = 0.3
        let key = try FakeKey(), title = "did not answer securely"
        for ops in [#"["watch"]"#, "[]"] {
            RefusedPort.patience = 1.5
            let plain = try await port(), secure = try await port(key.options())
            secure.info.v = #"{"device_id":"d1","server":"dch","ops":\#(ops)}"#
            // In front of the Mac's port: with Prosper off no TLS answers there, which reads as the closed port does.
            let off = Box<Date?>(nil), refused = Box<Date?>(nil), pairs = Box<[NWConnection]>([])
            let front = try await port(raw: { phone in
                guard off.v == nil else {
                    if refused.v == nil { refused.v = Date() }
                    return phone.send(content: Data("HTTP/1.1 400 Bad Request\r\n\r\n".utf8), completion: .idempotent)
                }
                let mac = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: secure.number)!, using: .tcp)
                func pipe(_ a: NWConnection, _ b: NWConnection) {
                    a.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, err in
                        if let d { b.send(content: d, completion: .idempotent) }
                        if done || err != nil { a.cancel(); b.cancel() } else { pipe(a, b) }
                    }
                }
                mac.start(queue: .main)
                pipe(phone, mac)
                pipe(mac, phone)
                pairs.v += [phone, mac]
            })
            func turn(off now: Bool) {
                (off.v, refused.v) = (now ? Date() : nil, nil)
                pairs.v.forEach { $0.forceCancel() }   // a reset: after a clean close the stream gives way to the poll
                pairs.v = []
            }
            store.machines = [Machine(id: id, name: "Studio", addresses: [], keys: MacKeys(key: MacKey(hash: key.hash, state: .seen)))]
            let window = try openList(transport(plain.number, front.number), Away())
            SessionPoll.failureBackoff = 20
            func card() -> Bool { labels(window).contains { $0.contains(title) } }
            try await until("\(ops): open") { secure.types.contains(ops == "[]" ? 0x08 : 0x2e) }
            try await Task.sleep(nanoseconds: 300_000_000)

            // Refused once, then Refresh lists before the loop asks again: the count starts anew.
            turn(off: true)
            try await until("\(ops): refused", 12) { refused.v != nil }
            turn(off: false)
            func asked(_ type: UInt8) -> Int { secure.types.filter { $0 == type }.count }
            let lists = asked(0x03), hellos = asked(0x08)
            XCTAssertEqual(button("Refresh", window)?.accessibilityActivate(), true, ops)
            try await until("\(ops): listed") { asked(0x03) > lists && asked(0x08) > hellos }
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertFalse(card(), "\(ops): a restart is not said")

            turn(off: true)
            try await until("\(ops): the card", 12) { card() }
            XCTAssertGreaterThan(Date().timeIntervalSince(try XCTUnwrap(refused.v)), 1.4, "\(ops): not before")
            turn(off: false)
            try await until("\(ops): the card goes", 3) { !card() }

            RefusedPort.patience = 600
            try await Task.sleep(nanoseconds: 300_000_000)
            turn(off: true)
            XCTAssertEqual(button("Refresh", window)?.accessibilityActivate(), true, ops)
            try await until("\(ops): said at once", 3) { card() }
            turn(off: false)
            try await until("\(ops): that card goes", 3) { !card() }
            XCTAssertEqual(plain.accepted.v, 0, ops)
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    /// Forgotten on another page: each return to the list asks once, until the key is there.
    func testComingBackAfterForgetAsksOnce() async throws {
        let key = try FakeKey(), plain = try await port(), secure = try await port(key.options()), away = Away()
        secure.info.v = #"{"device_id":"d1","server":"dch","ops":["sidekick"]}"#
        plain.info.v = secure.info.v
        store.machines = [Machine(id: id, name: "127.0.0.1", addresses: [], keys: MacKeys(key: MacKey(hash: key.hash, state: .confirmed)))]
        _ = try openList(transport(plain.number, secure.number), away)
        func asked(_ p: Port) -> Int { p.types.filter { $0 == 0x08 }.count }
        func goAndReturn(_ there: () -> Void = {}) async throws {
            away.path = [1]
            try await until("away") { away.shown }
            try await Task.sleep(nanoseconds: 700_000_000)
            there()
            away.path = []
            try await until("back") { !away.shown }
            try await Task.sleep(nanoseconds: 1_200_000_000)
        }
        try await until("open") { secure.types.contains(0x2d) }
        try await goAndReturn()
        XCTAssertEqual(asked(secure), 1, "a known key: no second handshake")
        try await goAndReturn { store.update(id) { $0.forgetKey() } }
        XCTAssertEqual(asked(plain), 1, "once, not again and again")
        XCTAssertFalse(plain.types.contains(0x2d), "held")
        let synced = secure.types.filter { $0 == 0x2d }.count
        try await goAndReturn { plain.info.v = #"{"device_id":"d1","server":"dch","ops":["sidekick"],"tls":"\#(key.hash)"}"# }
        XCTAssertEqual(asked(plain), 2, "and once for the next return")
        XCTAssertEqual(store.machines[0].keys, MacKeys(key: MacKey(hash: key.hash, state: .confirmed)))
        try await until("the sync goes") { secure.types.filter { $0 == 0x2d }.count > synced }
    }
}

/// #3626: a page over the session list, and back.
private final class Away: ObservableObject {
    @Published var path: [Int] = []
    var shown = false
}
private struct AwayStack: View {
    @ObservedObject var away: Away
    let list: SessionListView
    var body: some View {
        NavigationStack(path: $away.path) {
            list.navigationDestination(for: Int.self) { _ in Text("away").onAppear { away.shown = true }.onDisappear { away.shown = false } }
        }
        .environment(\.scenePhase, .active)   // a bare window has none, and the list asks only in front
    }
}
