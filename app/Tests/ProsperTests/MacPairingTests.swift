import CoreImage
import Network
import SwiftUI
import XCTest
@testable import Prosper

/// A window with one view, looked at as VoiceOver does.
@MainActor
private final class Screen {
    let window: UIWindow
    /// `height`: a list makes only the rows that fit.
    init(_ view: some View, height: CGFloat? = nil) throws {
        Self.automation(true)
        window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        if let height { window.frame.size.height = height }
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
    }
    func close() {
        window.rootViewController?.dismiss(animated: false)
        window.isHidden = true
        window.rootViewController = nil
        Self.automation(false)
    }
    private static func automation(_ on: Bool) {
        guard let sym = dlsym(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW), "_AXSSetAutomationEnabled") else { return }
        unsafeBitCast(sym, to: (@convention(c) (Bool) -> Void).self)(on)
    }
    private func nodes(_ o: NSObject, _ depth: Int = 0) -> [NSObject] {
        guard depth < 60, (o as? UIView)?.isHidden != true else { return [] }   // a list keeps the cells of rows that went
        var kids = (o.accessibilityElements as? [NSObject]) ?? []
        let n = o.accessibilityElementCount()
        if n > 0, n != NSNotFound { kids += (0..<n).compactMap { o.accessibilityElement(at: $0) as? NSObject } }
        if let v = o as? UIView { kids += v.subviews }
        return [o] + kids.flatMap { nodes($0, depth + 1) }
    }
    var labels: [String] { nodes(window).compactMap(\.accessibilityLabel) }
    var fields: [UITextField] { nodes(window).compactMap { $0 as? UITextField } }
    func has(_ text: String) -> Bool { labels.contains { $0.contains(text) } }
    /// The last one: the screen on top.
    func button(_ label: String) -> NSObject? { nodes(window).last { $0.accessibilityLabel == label && $0.accessibilityTraits.contains(.button) } }
    func tap(_ label: String, line: UInt = #line) {
        guard let b = button(label) else { return XCTFail("no button \(label) in \(labels)", line: line) }
        _ = b.accessibilityActivate()
    }
}

@MainActor
final class FakeCodes: CodeSource {
    let preview = UIView()
    var onStatus: ((String?) -> Void)?
    var onCode: ((String) -> Void)?
    var starts = 0, stops = 0
    func start() { starts += 1 }
    func stop() { stops += 1 }
}

/// #3598: the Mac's pairing code, scanned or typed. Made-up Macs, keys and addresses.
@MainActor
final class MacPairingTests: XCTestCase {
    private let suite = "mac-pairing-tests-\(UUID().uuidString)"
    private var defaults: UserDefaults!
    private var store: MachineStore!
    private var ports: [Port] = []
    private let id = UUID()
    private let savedRead = SavedMacs.read, savedAccess = CodeScanner.access, savedAsk = CodeScanner.ask, savedMake = CodeScanner.make, savedTransport = SavedSignInMacs.transport

    override func setUp() async throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        store = MachineStore(defaults: defaults)
        let defaults = defaults!
        SavedMacs.read = { SavedMacs.data(inExtension: false, app: defaults) }
        SavedSignInMacs.transport = { ProsperTransport(host: "127.0.0.1", port: 1, securePort: 1, mac: .mac($1)) }   // #3636: nothing listens there
    }

    override func tearDown() async throws {
        ports.forEach { $0.listener.cancel() }
        ports = []
        (SavedMacs.read, SavedSignInMacs.transport) = (savedRead, savedTransport)
        (CodeScanner.access, CodeScanner.ask, CodeScanner.make) = (savedAccess, savedAsk, savedMake)
        defaults.removePersistentDomain(forName: suite)
    }

    private func until(_ what: String, _ seconds: TimeInterval = 5, line: UInt = #line, _ ok: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !ok() {
            if Date() > end { return XCTFail("timed out waiting for: \(what)", line: line) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func port(_ tls: NWProtocolTLS.Options? = nil, raw: ((NWConnection) -> Void)? = nil) async throws -> Port {
        let p = try Port(tls, raw: raw)
        ports.append(p)
        try await until("listening") { (p.listener.port?.rawValue ?? 0) != 0 }
        return p
    }

    private static func hash(_ byte: UInt8) -> String { MacKey.text(Data((0..<32).map { byte &+ $0 &* 7 })) }
    private let a = MacPairingTests.hash(1), b = MacPairingTests.hash(90)
    private func qr(_ hash: String, _ address: String = "100.64.0.7", _ name: String = "Studio") -> String { "PROSPER-MAC:1:\(hash):\(address):\(name)" }
    /// The first 80 bits, by other means than the app's.
    private func characters(_ hash: String) -> String {
        let data = Data(base64Encoded: hash.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "=")!
        let bits = Array(data.prefix(10).map { byte in (0..<8).map { String(byte >> (7 - $0) & 1) }.joined() }.joined())
        let all = stride(from: 0, to: 80, by: 5).map { Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")[Int(String(bits[$0..<$0 + 5]), radix: 2)!] }
        return stride(from: 0, to: 16, by: 4).map { String(all[$0..<$0 + 4]) }.joined(separator: "-")
    }
    /// Another character at `i`.
    private func wrong(_ code: String, at i: Int = 0) -> String {
        var c = Array(code)
        c[i] = c[i] == "7" ? "8" : "7"
        return String(c)
    }

    private func save(_ key: MacKey?, _ addresses: [String] = ["100.64.0.7"], name: String = "Studio") {
        store.machines = [Machine(id: id, name: name, addresses: addresses, keys: key.map { MacKeys(key: $0) })]
    }
    private var key: MacKey? { store.machines.first { $0.id == id }?.key }
    private func question(_ m: PairModel) -> PairModel.Question? { if case .ask(let q) = m.step { q } else { nil } }

    // MARK: The QR code

    func testReadsWhatTheMacWrites() throws {
        XCTAssertEqual(try PairingCode.read(qr(a)), PairingCode(hash: a, address: "100.64.0.7", name: "Studio"))
        XCTAssertEqual(try PairingCode.read(qr(a, "100.127.255.255", "Desk: the big one")).name, "Desk: the big one")
        XCTAssertEqual(try PairingCode.read(qr(a, "100.64.0.7", "")).name, "100.64.0.7", "no name: the address")
        // As a picture, made as the Mac makes it.
        for name in ["Студио é", String(repeating: "\u{1F5A5}", count: 64)] {
            let filter = try XCTUnwrap(CIFilter(name: "CIQRCodeGenerator"))
            filter.setValue(Data(qr(a, "100.64.0.7", name).utf8), forKey: "inputMessage")
            filter.setValue("M", forKey: "inputCorrectionLevel")
            let image = try XCTUnwrap(filter.outputImage).transformed(by: CGAffineTransform(scaleX: 8, y: 8))
            let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
            let text = try XCTUnwrap((detector?.features(in: image).first as? CIQRCodeFeature)?.messageString)
            XCTAssertEqual(try PairingCode.read(text), PairingCode(hash: a, address: "100.64.0.7", name: name))
        }
    }

    func testAForeignCodeIsRefused() {
        let long = String(repeating: "a", count: 3000)
        for bad in ["", "hello", "https://example.com", "prosper://pair?\(qr(a))", "prosper-mac:1:\(a):100.64.0.7:Studio", " \(qr(a))", "PROSPER-MAC", "PROSPER-MAC:",
                    "PROSPER-MAC:1", "PROSPER-MAC:1:\(a):100.64.0.7", "PROSPER-MAC:x:\(a):100.64.0.7:S", "PROSPER-MAC:1234:\(a):100.64.0.7:S",
                    qr(String(a.dropLast())), qr(a + "A"), qr("=" + a.dropFirst()), qr(String(a.dropLast()) + "_"), qr(a, "100.64.0.7", long)] {
            XCTAssertThrowsError(try PairingCode.read(bad), bad) { XCTAssertEqual($0 as? PairingCode.Problem, .foreign, bad) }
        }
    }

    func testOnlyATailscaleAddress() {
        for bad in ["", "192.168.1.5", "100.63.0.1", "100.128.0.1", "127.0.0.1", "100.64.0", "100.64.0.256", "100.64.0.07", "100.64.0.+7", "studio.example", "100.64.0.7 ", "fd7a"] {
            XCTAssertThrowsError(try PairingCode.read(qr(a, bad)), bad)
        }
    }

    func testAnotherVersionSaysSo() {
        save(MacKey(hash: a, state: .seen))
        let m = PairModel(store: store, id: id, start: .scan)
        m.scanned("PROSPER-MAC:2:\(a):100.64.0.7:Studio")
        XCTAssertEqual(m.note, PairText.newer)
        XCTAssertEqual(m.step, .scan)
        m.scanned("PROSPER-MAC:2:anything else")
        XCTAssertEqual(m.note, PairText.newer)
        m.scanned("hello")
        XCTAssertEqual(m.note, PairText.foreign)
        XCTAssertEqual(key?.state, .seen)
    }

    func testTheNameIsCleaned() throws {
        XCTAssertEqual(try PairingCode.read(qr(a, "100.64.0.7", " Stu\u{202E}dio\n\u{7}\u{1B}[1m ")).name, "Studio [1m")
        XCTAssertEqual(try PairingCode.read(qr(a, "100.64.0.7", String(repeating: "é", count: 500))).name.count, 64)
        XCTAssertEqual(try PairingCode.read(qr(a, "100.64.0.7", "\u{202E}\n")).name, "100.64.0.7")
    }

    // MARK: Scanned for a saved Mac

    func testTheSavedKeyIsConfirmed() {
        save(MacKey(hash: a, state: .seen), ["studio.example"])
        let gave = Box<[String?]>([])
        let m = PairModel(store: store, id: id, start: .scan, paired: { gave.v.append($0) })
        m.scanned(qr(a))
        XCTAssertEqual(store.machines[0].keys, MacKeys(key: MacKey(hash: a, state: .confirmed)))
        XCTAssertEqual(store.machines[0].addresses, ["100.64.0.7", "studio.example"], "where the Mac is now")
        XCTAssertEqual(m.step, .done("Studio"))
        m.scanned(qr(b))   // the camera still runs
        XCTAssertEqual(key?.hash, a)
        XCTAssertEqual(m.step, .done("Studio"), "read once")
        XCTAssertEqual(gave.v, ["100.64.0.7"])
        XCTAssertEqual(MachineStore(defaults: defaults).machines[0].key, MacKey(hash: a, state: .confirmed))
    }

    func testAnotherKeyIsAskedFirst() throws {
        for state in [MacKey.State.seen, .confirmed] {
            save(MacKey(hash: a, state: state))
            let m = PairModel(store: store, id: id, start: .scan)
            m.scanned(qr(b))
            XCTAssertEqual(key, MacKey(hash: a, state: state), "nothing yet")
            let q = try XCTUnwrap(question(m))
            XCTAssertEqual(q.title, "This is another key")
            XCTAssertTrue(q.text[0].contains("Its key is not the one Prosper saved for “Studio”"))
            XCTAssertTrue(q.text.contains(PairText.ownScreen))
            m.use()
            XCTAssertEqual(key, MacKey(hash: b, state: .confirmed))
            m.use()
            XCTAssertEqual(m.step, .done("Studio"))
        }
    }

    /// #3585: the old key's Mac has no word of it. Said only when it was confirmed, knew the word, and no other entry has it.
    func testTheMacOfTheKeyBefore() throws {
        let was = MacKey(hash: a, state: .confirmed), twin = Machine(name: "Twin", addresses: [], keys: MacKeys(key: MacKey(hash: a, state: .confirmed)))
        let rows: [(String, MacKeys, String, [Machine], Bool)] = [
            ("listed", MacKeys(key: was, signIn: true), b, [], true), ("never listed", MacKeys(key: was), b, [], false),
            ("only seen", MacKeys(key: MacKey(hash: a, state: .seen), signIn: true), b, [], false),
            ("the same key", MacKeys(key: was, signIn: true), a, [], false), ("another entry", MacKeys(key: was, signIn: true), b, [twin], false)]
        for (name, keys, hash, more, want) in rows {
            store.machines = [Machine(id: id, name: "Studio", addresses: ["studio.example"], keys: keys)] + more
            let m = PairModel(store: store, id: id, start: .scan)
            m.scanned(qr(hash))
            XCTAssertFalse(m.isListedBefore, "\(name): nothing is kept yet, or nothing went")
            m.use()
            XCTAssertEqual(m.step, .done("Studio"), name)
            XCTAssertEqual(m.isListedBefore, want, name)
            XCTAssertEqual(store.machines[0].keys, MacKeys(key: MacKey(hash: hash, state: .confirmed), signIn: hash == a ? true : nil), "\(name): the mark goes with its key")
        }
    }

    /// Learned, replaced or removed while the question was open.
    func testAChangeBehindTheQuestion() {
        save(MacKey(hash: a, state: .seen))
        let m = PairModel(store: store, id: id, start: .scan)
        m.scanned(qr(b))
        store.update(id) { $0.keys = MacKeys(key: MacKey(hash: Self.hash(33), state: .confirmed)) }
        m.use()
        XCTAssertEqual(key?.hash, Self.hash(33))
        XCTAssertEqual(m.note, PairText.changed)
        XCTAssertEqual(m.step, .scan)
        store.machines = []
        m.scanned(qr(b))
        XCTAssertEqual(m.note, PairText.changed)
        XCTAssertTrue(store.machines.isEmpty)
    }

    func testAMacWithoutAKey() throws {
        for (address, name, asks) in [("100.64.0.7", "Else", nil), ("100.64.0.9", "studio", "The name is the one saved here, the address is not."),
                                      ("100.64.0.9", "Else", "That is neither the name nor the address saved here.")] as [(String, String, String?)] {
            save(nil)
            store.update(id) { $0.keys = MacKeys(forgotten: MacKey(hash: a, state: .seen), held: true) }
            let m = PairModel(store: store, id: id, start: .scan)
            m.scanned(qr(b, address, name))
            XCTAssertEqual(question(m)?.text.first?.hasSuffix(asks ?? "?"), asks.map { _ in true }, name)
            if asks != nil {
                XCTAssertNil(key)
                XCTAssertEqual(store.machines[0].addresses, ["100.64.0.7"])
                m.use()
            }
            XCTAssertEqual(store.machines[0].keys, MacKeys(key: MacKey(hash: b, state: .confirmed)), "nothing is held back any more")
        }
    }

    // MARK: Scanned as a new Mac

    func testANewMacIsFilledInNotSaved() {
        save(MacKey(hash: a, state: .seen))
        let new = Box<Machine?>(nil), m = PairModel(store: store, id: nil, start: .scan, added: { new.v = $0 })
        m.scanned(qr(b, "100.64.0.9", "Desk"))
        XCTAssertEqual(new.v?.name, "Desk")
        XCTAssertEqual(new.v?.addresses, ["100.64.0.9"])
        XCTAssertEqual(new.v?.key, MacKey(hash: b, state: .confirmed))
        XCTAssertEqual(m.step, .closed)
        XCTAssertEqual(store.machines.count, 1)
    }

    /// C6: a code for a saved Mac counts as that Mac, or a foreign one makes a second, confirmed "Studio".
    func testASavedMacIsNotAddedTwice() throws {
        for (saved, address, name) in [(a, "100.64.0.7", "Else"), (a, "100.64.0.9", " STUDIO "), (nil, "100.64.0.7", "Else"), (nil, "100.64.0.9", "Studio")] {
            save(saved.map { MacKey(hash: $0, state: .confirmed) })
            let m = PairModel(store: store, id: nil, start: .scan, added: { _ in XCTFail("added") })
            m.scanned(qr(b, address, name))
            let q = try XCTUnwrap(question(m), name)
            XCTAssertEqual(key?.hash, saved)
            XCTAssertEqual(q.text.contains { $0.contains("second Mac") }, address != "100.64.0.7")
            m.use()
            XCTAssertEqual(key, MacKey(hash: b, state: .confirmed))
            XCTAssertEqual(store.machines.count, 1)
        }
        // Its own key, under another name and address: that Mac, and no question.
        save(MacKey(hash: a, state: .seen))
        let m = PairModel(store: store, id: nil, start: .scan, added: { _ in XCTFail("added") })
        m.scanned(qr(a, "100.64.0.9", "Else"))
        XCTAssertEqual(key?.state, .confirmed)
        // The host's own name, under one the person gave.
        save(nil, name: "Work")
        store.update(id) { $0.hostName = "Studio" }
        XCTAssertEqual(PairModel.saved(try PairingCode.read(qr(b, "100.64.0.9")), in: store.machines)?.id, id)
    }

    // MARK: Typed

    func testTheSixteenCharacters() {
        for hash in [a, b, Self.hash(200)] {
            let code = characters(hash)
            XCTAssertEqual(MacKey.short(hash), code.replacingOccurrences(of: "-", with: ""))
            XCTAssertEqual(MacKey.typed(code), MacKey.short(hash))
        }
        for typed in ["abcd-efgh-jkmn-pqrs", " ABCD EFGH\u{a0}JKMN  PQRS\n", "ABCDEFGHJKMNPQRS", "ABCD—EFGH–JKMN‑PQRS"] { XCTAssertEqual(MacKey.typed(typed), "ABCDEFGHJKMNPQRS", typed) }
        XCTAssertEqual(MacKey.typed("oil0-OIL0-0000-0000"), "0110011000000000", "letters the code never has")
        for bad in ["", "ABCD-EFGH-JKMN-PQR", "ABCD-EFGH-JKMN-PQRST", "ABCDEFGHJKMNPQRS" + String(repeating: " ", count: 100)] { XCTAssertNil(MacKey.typed(bad), bad) }
        XCTAssertNil(MacKey.short("short"))
    }

    private func typing(_ plain: UInt16, _ secure: UInt16) -> PairModel {
        let m = PairModel(store: store, id: id, start: .type)
        m.transport = { ProsperTransport(host: $0, port: plain, securePort: secure, mac: .mac($1)) }
        return m
    }
    private func submit(_ m: PairModel, _ text: String) async throws {
        m.typed = text
        m.submit()
        try await until("an answer", 8) { !m.busy }
    }

    func testTypedForAMacWithoutAKeyKeepsTheWholeHash() async throws {
        let mac = try FakeKey(), plain = try await port(), secure = try await port(mac.options())
        save(nil, ["127.0.0.1"])
        let m = typing(plain.number, secure.number), code = characters(mac.hash)
        try await submit(m, code.lowercased().replacingOccurrences(of: "-", with: " "))
        XCTAssertEqual(key, MacKey(hash: mac.hash, state: .confirmed))
        XCTAssertEqual(m.step, .done("Studio"))
        XCTAssertEqual(secure.types, [0x08])
        XCTAssertEqual(plain.accepted.v, 0)
    }

    /// C7: nothing of the Mac's own code, no place, no byte to it.
    func testAWrongCodeSaysOnlyThat() async throws {
        let mac = try FakeKey(), plain = try await port(), secure = try await port(mac.options()), code = characters(mac.hash)
        for saved in [nil, MacKey(hash: mac.hash, state: .seen), MacKey(hash: a, state: .confirmed)] {
            for i in [0, 18] {
                save(saved, ["127.0.0.1"])
                let m = typing(plain.number, secure.number)
                try await submit(m, wrong(code, at: i))
                XCTAssertEqual(m.note, "The code does not match.")
                XCTAssertEqual(m.step, .type)
                XCTAssertEqual(key, saved)
            }
        }
        XCTAssertEqual(secure.wire.bytes, Data())
        XCTAssertEqual(plain.accepted.v, 0)
    }

    /// Proved once already, so the Mac need not answer now.
    func testTypedForTheSavedKeyNeedsNoConnection() {
        save(MacKey(hash: a, state: .seen), ["mac.invalid"])
        let m = PairModel(store: store, id: id, start: .type)
        m.transport = { _, _ in XCTFail("dialed"); return ProsperTransport(host: "mac.invalid") }
        m.typed = characters(a)
        m.submit()
        XCTAssertFalse(m.busy)
        XCTAssertEqual(key, MacKey(hash: a, state: .confirmed))
    }

    func testTypedForAnotherKeyIsAskedFirst() async throws {
        let mac = try FakeKey(), plain = try await port(), secure = try await port(mac.options())
        save(MacKey(hash: a, state: .confirmed), ["127.0.0.1"])
        let m = typing(plain.number, secure.number)
        try await submit(m, characters(mac.hash))
        let q = try XCTUnwrap(question(m))
        XCTAssertEqual(key, MacKey(hash: a, state: .confirmed))
        XCTAssertFalse(q.text.joined().contains(characters(mac.hash)))
        m.use()
        XCTAssertEqual(key, MacKey(hash: mac.hash, state: .confirmed))
    }

    func testTypedForAMacThatDoesNotAnswer() async throws {
        let mac = try FakeKey(), plain = try await port(), dead = try await port(), drops = try await port(raw: { $0.cancel() })
        let n = dead.number
        dead.listener.cancel()
        try await Task.sleep(nanoseconds: 200_000_000)
        save(nil, ["127.0.0.1"])
        for (port, note) in [(n, PairText.noSecureAnswer("Studio")), (drops.number, TransportError.unreachable("Studio"))] {
            let m = typing(plain.number, port)
            try await submit(m, characters(mac.hash))
            XCTAssertEqual(m.note, note)
            XCTAssertNil(key)
        }
        XCTAssertEqual(plain.accepted.v, 0, "never 8771")
    }

    /// The sheet closed, the address edited or another key learned while the Mac was asked; a second tap meanwhile.
    func testAChangeWhileTheMacIsAsked() async throws {
        let mac = try FakeKey(), plain = try await port(), secure = try await port(mac.options())
        secure.answers.v = false
        for (name, change, note) in [("closed", { m in m.stop() }, nil),
                                     ("edited", { _ in self.store.update(self.id) { $0.addresses = ["100.64.0.9"] } }, PairText.changed),
                                     ("learned", { _ in self.store.update(self.id) { $0.learned(self.a) } }, PairText.changed),
                                     ("removed", { _ in self.store.machines = [] }, PairText.changed)] as [(String, (PairModel) -> Void, String?)] {
            save(nil, ["127.0.0.1"])
            let m = typing(plain.number, secure.number), n = secure.types.count
            m.typed = characters(mac.hash)
            m.submit()
            m.submit()
            try await until("asked") { secure.types.count == n + 1 }
            change(m)
            secure.open.v?.send(content: FrameCodec.encode(0x18, Data(#"{"device_id":"d1"}"#.utf8)), completion: .idempotent)
            try await until("ends") { !m.busy }
            XCTAssertNotEqual(key?.hash, mac.hash, name)
            XCTAssertEqual(m.note, note, name)
            XCTAssertEqual(secure.types.count, n + 1, "\(name): asked once")
        }
    }

    // MARK: The connection

    /// F1: a check that never ran, as in a resumed connection.
    private final class SilentCheck: KeyCheck, @unchecked Sendable {
        override func judge(_ key: SecKey?) -> Bool { true }
    }

    func testReadyWithoutTheCheckIsRefused() async throws {
        let mac = try FakeKey(), secure = try await port(mac.options()), check = SilentCheck(hash: mac.hash)
        save(MacKey(hash: mac.hash, state: .confirmed), ["127.0.0.1"])
        let t = ProsperTransport(host: "127.0.0.1", port: secure.number, securePort: secure.number, mac: .mac(id))
        t.keyCheck = { _ in check }
        do {
            let conn = try await t.link(timeout: 3).conn
            conn.cancel()
            XCTFail("went through")
        } catch { XCTAssertEqual("\(error)", #"wrongKey("127.0.0.1")"#) }
        XCTAssertEqual(check.verdict, .none)
        try await until("closed") { secure.accepted.v == 1 }
        XCTAssertEqual(secure.wire.bytes, Data())
    }

    /// A fake Mac always shows a certificate and never resumes, so these show only in the options themselves.
    func testTheOptionsOfTheCheck() {
        func same(_ change: (sec_protocol_options_t) -> Void) -> Bool {
            let changed = KeyCheck.rules().securityProtocolOptions
            change(changed)
            return sec_protocol_options_are_equal(KeyCheck.rules().securityProtocolOptions, changed)
        }
        XCTAssertTrue(same { _ in }, "the comparison works")
        XCTAssertTrue(same { sec_protocol_options_set_peer_authentication_required($0, true) })
        XCTAssertFalse(same { sec_protocol_options_set_peer_authentication_required($0, false) })
        XCTAssertFalse(same { sec_protocol_options_set_tls_resumption_enabled($0, true) })
        XCTAssertFalse(same { sec_protocol_options_set_tls_tickets_enabled($0, true) })
        XCTAssertFalse(same { sec_protocol_options_set_max_tls_protocol_version($0, .TLSv12) })
    }

    // MARK: The camera

    func testWithoutACamera() {
        for (access, text) in [(CameraCapture.Access.denied, PairText.denied), (.noCamera, PairText.noCamera)] {
            CodeScanner.access = { access }
            CodeScanner.make = { XCTFail("opened"); return FakeCodes() }
            let s = CodeScanner()
            s.start { _ in }
            XCTAssertEqual(s.status, text)
            XCTAssertNil(s.source)
        }
    }

    func testTheCameraIsAskedForAndStopped() async throws {
        let camera = FakeCodes(), answer = Box<(@Sendable (Bool) -> Void)?>(nil), got = Box<[String]>([])
        CodeScanner.access = { .notAsked }
        CodeScanner.ask = { answer.v = $0 }
        CodeScanner.make = { camera }
        let refused = CodeScanner()
        refused.start { _ in }
        XCTAssertNil(refused.status)
        answer.v?(false)
        try await until("refused") { refused.status == PairText.denied }
        XCTAssertEqual(camera.starts, 0)
        let late = CodeScanner()
        late.start { _ in }
        late.stop()
        answer.v?(true)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(camera.starts, 0, "the sheet went while the system asked")
        let s = CodeScanner()
        s.start { got.v.append($0) }
        answer.v?(true)
        try await until("open") { camera.starts == 1 }
        camera.onCode?("x")
        XCTAssertEqual(got.v, ["x"])
        camera.onStatus?("The camera is paused")
        XCTAssertEqual(s.status, "The camera is paused")
        s.stop()
        XCTAssertEqual(camera.stops, 1)
    }

    /// Only the app's own scanner reads a code.
    func testALinkNeverPairs() throws {
        XCTAssertNil(Route.opening(try XCTUnwrap(URL(string: "prosper://pair?code=\(qr(a))"))))
        XCTAssertNil(Route.opening(try XCTUnwrap(URL(string: qr(a)))))
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var readers: [String] = []
        for dir in ["Sources", "Keyboard", "KeyboardBulgarian", "Share", "Widgets", "SafariExtension"] {
            for case let url as URL in try XCTUnwrap(FileManager.default.enumerator(at: app.appendingPathComponent(dir), includingPropertiesForKeys: nil)) where url.pathExtension == "swift" {
                let text = try String(contentsOf: url, encoding: .utf8)
                if text.contains("PairingCode.read(") || text.contains(".scanned(") || text.contains("PROSPER-MAC") { readers.append(url.lastPathComponent) }
                if url.lastPathComponent == "MacPairing.swift" { XCTAssertFalse(text.contains("UIPasteboard") || text.contains("onOpenURL")) }
            }
        }
        XCTAssertEqual(readers, ["MacPairing.swift"])
    }

    // MARK: The screens

    private func ready() -> FakeCodes {
        let camera = FakeCodes()
        CodeScanner.access = { .ready }
        CodeScanner.make = { camera }
        return camera
    }

    /// Machines, Scan Code from Mac, the filled-in editor, Save.
    func testANewMacFromTheMachinesScreen() async throws {
        let camera = ready(), s = try Screen(NavigationStack { ConnectScreen(store: store) { _ in } })
        defer { s.close() }
        try await until("the list") { s.button("Scan Code from Mac") != nil }
        s.tap("Scan Code from Mac")
        try await until("the camera") { camera.starts == 1 }
        XCTAssertNil(s.button("Type Code Instead"), "no Mac yet to ask")
        camera.onCode?(qr(a, "100.64.0.9", "Desk"))
        try await until("the editor") { s.has("Key: confirmed") && s.has(PairText.ownScreen) && s.button("Save") != nil }
        XCTAssertTrue(store.machines.isEmpty)
        s.tap("Save")
        try await until("saved") { store.machines.count == 1 }
        XCTAssertEqual(store.machines.first?.name, "Desk")
        XCTAssertEqual(store.machines.first?.key, MacKey(hash: a, state: .confirmed))
        XCTAssertGreaterThan(camera.stops, 0)
    }

    /// Edit, Scan Code, another key, Use; then Save keeps the code's address.
    func testFromEdit() async throws {
        let camera = ready()
        save(MacKey(hash: a, state: .seen), ["studio.example"])
        let s = try Screen(MachineEditor(store: store, draft: store.machines[0]))
        defer { s.close() }
        try await until("Edit") { s.button("Scan Code") != nil && s.button("Type Code") != nil }
        XCTAssertTrue(s.has(PairText.confirm))
        s.tap("Scan Code")
        try await until("the camera") { camera.starts == 1 }
        store.update(id) { $0.keys = MacKeys(key: MacKey(hash: a, state: .confirmed), signIn: true) }   // confirmed meanwhile
        camera.onCode?(qr(b))
        try await until("the question") { s.button("Use the Scanned Key") != nil }
        XCTAssertEqual(key?.hash, a)
        s.tap("Use the Scanned Key")
        try await until("done") { s.has(PairText.done("Studio")) && s.has(PairText.before) }
        s.tap("Close")
        try await until("Edit again") { s.has("Key: confirmed") && s.button("Scan Code") == nil && s.button("Save") != nil }
        try await Task.sleep(nanoseconds: 600_000_000)   // the sheet's way out
        s.tap("Save")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(store.machines[0].addresses, ["100.64.0.7", "studio.example"])
        XCTAssertEqual(key, MacKey(hash: b, state: .confirmed))
    }

    func testCancelKeepsTheOldKey() async throws {
        let camera = ready()
        save(MacKey(hash: a, state: .seen))
        let s = try Screen(MachineEditor(store: store, draft: store.machines[0]))
        defer { s.close() }
        try await until("Edit") { s.button("Scan Code") != nil }
        s.tap("Scan Code")
        try await until("the camera") { camera.starts == 1 }
        camera.onCode?(qr(b))
        try await until("the question") { s.button("Use the Scanned Key") != nil }
        s.tap("Cancel")   // the question's
        try await until("gone") { s.button("Use the Scanned Key") == nil }
        XCTAssertEqual(key, MacKey(hash: a, state: .seen))
    }

    /// #3646: a note goes with the first change of the text, whatever it said. Not by the same text set again.
    func testANoteGoesWithTheFirstChange() async throws {
        let mac = try FakeKey(), plain = try await port(), secure = try await port(mac.options()), code = characters(mac.hash)
        save(nil, ["127.0.0.1"])
        let m = typing(plain.number, secure.number)
        try await submit(m, wrong(code))
        XCTAssertEqual(m.note, PairText.wrong)
        m.typed = wrong(code)
        XCTAssertEqual(m.note, PairText.wrong, "nothing was changed")
        m.typed.removeLast()
        XCTAssertNil(m.note, "the first change")
        store.machines = []
        m.typed = code
        m.submit()
        XCTAssertEqual(m.note, PairText.changed)
        m.typed += " "
        XCTAssertNil(m.note, "another reason")
    }

    /// Changed while the Mac is asked: what was asked is answered.
    func testAChangeOfTheTextWhileTheMacIsAsked() async throws {
        let mac = try FakeKey(), plain = try await port(), secure = try await port(mac.options()), code = characters(mac.hash)
        secure.answers.v = false
        save(nil, ["127.0.0.1"])
        let m = typing(plain.number, secure.number)
        m.typed = code
        m.submit()
        try await until("asked") { secure.types.count == 1 }
        m.typed.removeLast()
        XCTAssertTrue(m.busy)
        secure.open.v?.send(content: FrameCodec.encode(0x18, Data(#"{"device_id":"d1"}"#.utf8)), completion: .idempotent)
        try await until("ends") { !m.busy }
        XCTAssertEqual(key, MacKey(hash: mac.hash, state: .confirmed))
        XCTAssertEqual(m.step, .done("Studio"))
    }

    /// #3646: the whole code can be read back at the largest text, on the narrowest phone too; Return still pairs.
    func testTheWholeCodeIsSeen() async throws {
        let store = store!, id = id
        for (width, text) in [(402, .large), (402, SignInStage.largest), (375, SignInStage.largest), (320, SignInStage.largest)] as [(CGFloat, UIContentSizeCategory)] {
            save(MacKey(hash: a, state: .seen))
            let s = try Screen(PairSheet(PairModel(store: store, id: id, start: .type)), height: 874), name = "\(Int(width)) \(text.rawValue)"
            defer { s.close() }
            s.window.frame.size.width = width
            s.window.traitOverrides.preferredContentSizeCategory = text
            try await until("the field") { !s.fields.isEmpty }
            try await Task.sleep(nanoseconds: 300_000_000)
            let field = try XCTUnwrap(s.fields.first)
            field.becomeFirstResponder()
            field.insertText("WWWW-WWWW-WWWW-WWWW")
            try await Task.sleep(nanoseconds: 300_000_000)
            let first = field.caretRect(for: field.beginningOfDocument), last = field.caretRect(for: field.endOfDocument)
            XCTAssertGreaterThanOrEqual(first.minX, -0.5, "\(name): its first character")
            XCTAssertLessThanOrEqual(last.maxX, field.bounds.width + 0.5, "\(name): its last one")
            if let dir = ProcessInfo.processInfo.environment["VOICE_SHOTS"] {
                let image = UIGraphicsImageRenderer(bounds: s.window.bounds).image { _ in s.window.drawHierarchy(in: s.window.bounds, afterScreenUpdates: true) }
                try image.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("type-\(Int(width))-\(text == .large ? "normal" : "largest").png"))
            }
            field.selectAll(nil)
            field.insertText(characters(a))
            XCTAssertEqual(field.accessibilityLabel, "Code", name)
            XCTAssertEqual(field.autocorrectionType, .no, name)
            try await Task.sleep(nanoseconds: 100_000_000)
            _ = field.delegate?.textFieldShouldReturn?(field)
            field.sendActions(for: .editingDidEndOnExit)
            try await until("Return pairs, \(name)") { key?.state == .confirmed }
        }
    }

    /// The camera refused, then the field: Pair is off until 16 characters are there.
    func testTypedInTheSheet() async throws {
        CodeScanner.access = { .denied }
        save(MacKey(hash: a, state: .seen))
        let store = store!, id = id
        let s = try Screen(PairSheet(PairModel(store: store, id: id, start: .scan)))
        defer { s.close() }
        try await until("why") { s.has(PairText.denied) }
        s.tap("Type Code Instead")
        try await until("the field") { !s.fields.isEmpty }
        XCTAssertEqual(s.button("Pair")?.accessibilityTraits.contains(.notEnabled), true)
        let field = try XCTUnwrap(s.fields.first)
        field.becomeFirstResponder()
        field.insertText(characters(a).lowercased())
        try await until("on") { s.button("Pair")?.accessibilityTraits.contains(.notEnabled) == false }
        s.tap("Pair")
        try await until("done") { s.has(PairText.done("Studio")) }
        XCTAssertEqual(key, MacKey(hash: a, state: .confirmed))
    }

    /// The way in from "This is not the Mac you paired", and the list asks again after it.
    func testFromTheKeyCard() async throws {
        let camera = ready(), mac = try FakeKey(), plain = try await port(), secure = try await port(mac.options())
        store.machines = [Machine(id: id, name: "Studio", addresses: [], keys: MacKeys(key: MacKey(hash: a, state: .seen)))]
        let t = ProsperTransport(host: "127.0.0.1", port: plain.number, securePort: secure.number, mac: .mac(id))
        t.replyDeadline = 3
        let dir = SessionsSnapshot.dir
        SessionsSnapshot.dir = { nil }
        defer { SessionsSnapshot.dir = dir }
        let s = try Screen(NavigationStack {
            SessionListView(transport: t, title: "Studio", machine: store.machines[0], store: store, account: AccountStore(stored: .some(nil), channelDefaults: defaults))
        })
        defer { s.close() }
        try await until("the card") { s.button("Scan Code") != nil }
        XCTAssertEqual(secure.types, [])
        s.tap("Scan Code")
        try await until("the camera") { camera.starts == 1 }
        camera.onCode?(qr(mac.hash, "100.64.0.7"))
        try await until("the question") { s.button("Use the Scanned Key") != nil }
        s.tap("Use the Scanned Key")
        try await until("done") { s.has(PairText.done("Studio")) }
        store.update(id) { $0.addresses = [] }   // the list then asks the transport above, not the code's address
        s.tap("Close")
        try await until("listed") { secure.types.contains(0x03) }
    }

    // MARK: B1's call sites

    func testTurnOnWithoutAKey() async throws {
        save(MacKey(hash: a, state: .seen))
        store.update(id) { $0.forgetKey() }
        let s = try Screen(MachineEditor(store: store, draft: store.machines[0]))
        defer { s.close() }
        try await until("held") { s.has(KeySection.held) }
        s.tap(KeySection.turnOn)
        try await until("on") { store.machines[0].keys?.held == nil }
        XCTAssertEqual(store.machines[0].keys?.forgotten?.hash, a, "still known")
        try await until("the line goes") { !s.has(KeySection.held) && s.button(KeySection.turnOn) == nil }
    }

    /// The app's own screen of a Mac says that its key is new.
    func testTheAppSaysANewKey() async throws {
        let share = ShareInbox.defaults, names = MacNames.defaults, own = defaults!
        ShareInbox.defaults = { own }
        MacNames.defaults = { own }
        defer { ShareInbox.defaults = share; MacNames.defaults = names }
        save(MacKey(hash: a, state: .seen), ["mac.invalid"])
        store.update(id) { $0.keys?.isNew = true }
        let s = try Screen(HomeView(store: store, route: .sessions(.machine(id))))
        defer { s.close() }
        try await until("the alert") { s.window.rootViewController?.presentedViewController is UIAlertController }
        XCTAssertEqual((s.window.rootViewController?.presentedViewController as? UIAlertController)?.title, NewKeyAlert.title)
    }

    func testTheHelpNamesThePort() async throws {
        let s = try Screen(HelpView(), height: 3000)
        defer { s.close() }
        try await until("the line") { s.has("allow 8772 too") }
        XCTAssertTrue(s.has(PairText.place))
    }

    // MARK: Pictures

    func testPictures() throws {
        CodeScanner.access = { .ready }
        CodeScanner.make = { let c = FakeCodes(); c.preview.backgroundColor = .darkGray; return c }
        save(MacKey(hash: a, state: .seen))
        func sheet(_ start: PairModel.Start, id: UUID?, _ text: String? = nil) -> AnyView {
            let m = PairModel(store: store, id: id, start: start)
            if let text { m.scanned(text) }
            return AnyView(PairSheet(m))
        }
        let card = TransportError.keyCard(TransportError.wrongKey("100.64.0.9"), host: "Studio")!
        var screens = [("scan", sheet(.scan, id: id)), ("scan-foreign", sheet(.scan, id: nil, "hello")), ("type", sheet(.type, id: id)),
                       ("question", sheet(.scan, id: id, qr(b))), ("question-second", sheet(.scan, id: nil, qr(b, "100.64.0.9"))),
                       ("card", AnyView(List { KeyCard(card: card, close: {}) { PairButtons { _ in } } })),
                       ("edit", AnyView(MachineEditor(store: store, draft: store.machines[0]))),
                       ("machines", AnyView(NavigationStack { ConnectScreen(store: store) { _ in } })), ("help", AnyView(HelpView()))]
        let copy = UserDefaults(suiteName: suite + "-2")!
        defer { copy.removePersistentDomain(forName: suite + "-2") }
        let other = MachineStore(defaults: copy)
        other.machines = store.machines
        let done = PairModel(store: other, id: id, start: .scan)
        done.scanned(qr(a))
        screens.append(("done", AnyView(PairSheet(done))))
        try SignInStage.shots(screens)
    }
}
