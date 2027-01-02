import CryptoKit
import SwiftUI
import XCTest
@testable import Prosper

/// #3586: one item in memory in place of the app's own keychain group.
final class SignInMemoryRecord: SignInRecordBox {
    var items: [String: Data] = [:], isLocked = false, takes = true
    func read(_ key: String) -> HandoverRead<Data> { isLocked ? .refused : items[key].map { .found($0) } ?? .nothing }
    func replace(_ key: String, _ data: Data) -> Bool {
        guard takes, !isLocked else { return false }
        items[key] = data
        return true
    }
    func remove(_ key: String?) -> Bool {
        guard !isLocked else { return false }
        if let key { items[key] = nil } else { items = [:] }
        return true
    }
}

/// #3586: a made-up world: Macs that answer when the test says so, a clock that only the test moves, and an iOS that counts.
@MainActor final class SignInWorld: SignInAsking {
    final class Call {
        let word: String, mac: UUID?, fields: [String: Any]
        private var reply: CheckedContinuation<(type: UInt8, payload: Data), any Error>?
        init(_ request: SignInRequest, _ mac: UUID?, _ reply: CheckedContinuation<(type: UInt8, payload: Data), any Error>) {
            fields = (try? JSONSerialization.jsonObject(with: request.payload)) as? [String: Any] ?? [:]
            (word, self.mac, self.reply) = (fields["do"] as? String ?? "", mac, reply)
        }
        var isOpen: Bool { reply != nil }
        private func give(_ result: Result<(type: UInt8, payload: Data), any Error>) {
            reply?.resume(with: result)
            reply = nil
        }
        func say(_ fields: [String: Any]) { give(.success((0x14, try! JSONSerialization.data(withJSONObject: fields.merging(["v": 1]) { $1 })))) }
        func refuse(_ code: String, why: String? = nil) {
            var fields = ["message": "no", "code": code]
            fields["why"] = why
            give(.success((0x13, try! JSONSerialization.data(withJSONObject: fields))))
        }
        func fail(_ error: any Error = TransportError.hostUnreachable("x")) { give(.failure(error)) }
        func list(_ requests: [[String: Any]] = [], logins: [[String: Any]] = []) { say(["on": true, "requests": requests, "logins": logins]) }
        func state(_ state: String, n: Int, _ more: [String: Any] = [:]) { say(["id": fields["id"] as? String ?? "", "n": n, "state": state].merging(more) { $1 }) }
    }
    final class Link: SignInLink {
        unowned let world: SignInWorld
        let mac: String
        init(_ world: SignInWorld, _ mac: String) { (self.world, self.mac) = (world, mac) }
        var key: SignInMacKey { .confirmed(mac) }
        func send(_ request: SignInRequest) async throws -> (type: UInt8, payload: Data) { try await world.call(request, nil) }
        func close() {}
    }

    static let keys = ["A", "E"].map { String(repeating: $0, count: 43) }
    let suite = "sign-in-model-tests-\(UUID().uuidString)", defaults: UserDefaults
    let center = NotificationCenter(), box = HandoverMemoryBox(), own = SignInMemoryRecord()
    let studio = UUID(), attic = UUID()
    let store: MachineStore, live: LiveStatus
    let targets = SignInTargetStore(file: URL.temporaryDirectory.appendingPathComponent("sign-in-targets-\(UUID().uuidString).json"))
    private(set) var model: SignInModel!

    var calls: [Call] = [], opened: [URL] = []
    var isBehind = false, began = 0, ended: [Int] = [], expire: (() -> Void)?
    var told = 0, takenBack = 0, holdsTell = false
    private var tells: [CheckedContinuation<Void, Never>] = [], naps: [CheckedContinuation<Void, Never>] = []
    var now = PasskeySample.arrived, date = Date(timeIntervalSince1970: 1_800_000_000)
    var target: (String) throws -> SignInTarget? = { try SignInTarget(PasskeySample.raw($0), for: $0) }

    init() {
        defaults = UserDefaults(suiteName: suite)!
        store = MachineStore(defaults: defaults)
        live = LiveStatus(defaults: defaults, client: { nil })
        SavedMacs.read = { [defaults] in SavedMacs.data(inExtension: false, app: defaults) }
        store.machines = [mac(studio, "Studio", 0), mac(attic, "Attic", 1)]
        make()
    }

    func mac(_ id: UUID, _ name: String, _ key: Int, _ state: MacKey.State = .confirmed) -> Machine {
        Machine(id: id, name: name, addresses: ["mac.invalid"], serverDeviceId: "dev-\(key)", keys: MacKeys(key: MacKey(hash: Self.keys[key], state: state)))
    }

    /// iOS starts the app.
    func make(known: [String: String] = PasskeySample.known) {
        calls = []
        let shared = HandoverStore(box: box, now: { [unowned self] in now }, date: { [unowned self] in date })
        model = SignInModel(store: store, parts: SignInParts(
            macs: self, handover: shared, records: SignInRecordStore(box: own), check: shared, marks: defaults, targets: targets, target: { [unowned self] in try target($0) },
            openSafari: { [unowned self] in opened.append($0) }, isBehind: { [unowned self] in isBehind },
            begin: { [unowned self] in (began, expire) = (began + 1, $0); return UIBackgroundTaskIdentifier(rawValue: began) },
            end: { [unowned self] in ended.append($0.rawValue) },
            tell: { [unowned self] in
                told += 1
                if holdsTell { await withCheckedContinuation { tells.append($0) } }
            },
            takeBack: { [unowned self] in takenBack += 1 }, now: { [unowned self] in now }, date: { [unowned self] in date },
            nap: { [weak self] _ in await withCheckedContinuation { self?.naps.append($0) } }, known: known, center: center))
    }

    func start() async {
        model.start(live)
        await turns()
    }

    func connect(to key: String) async throws -> any SignInLink { Link(self, key) }
    func ask<T>(_ request: SignInRequest, of id: UUID, _ read: (UInt8, Data) throws -> T) async throws -> T {
        let reply = try await call(request, id)
        return try read(reply.type, reply.payload)
    }
    fileprivate func call(_ request: SignInRequest, _ mac: UUID?) async throws -> (type: UInt8, payload: Data) {
        try await withCheckedThrowingContinuation { calls.append(Call(request, mac, $0)) }
    }

    func turns() async { for _ in 0..<80 { await Task.yield() } }
    func wake() async {
        let due = naps
        naps = []
        due.forEach { $0.resume() }
        await turns()
    }
    func tellsDone() async {
        tells.forEach { $0.resume() }
        tells = []
        await turns()
    }

    func words(_ mac: UUID? = nil) -> [String] { calls.filter { mac == nil || $0.mac == mac }.map(\.word) }
    func count(_ word: String) -> Int { calls.filter { $0.word == word }.count }
    func open(_ word: String, _ mac: UUID? = nil, line: UInt = #line) throws -> Call {
        try XCTUnwrap(calls.last { $0.isOpen && $0.word == word && (mac == nil || $0.mac == mac) }, "no \(word) is open", line: line)
    }

    func behind() async {
        isBehind = true
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        await turns()
    }
    func front() async {
        isBehind = false
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await turns()
    }

    /// Every list that is out says the same.
    func lists(_ requests: [[String: Any]] = [], logins: [[String: Any]] = []) async {
        for call in calls where call.isOpen && call.word == "list" { call.list(requests, logins: logins) }
        await turns()
    }
    func row(_ id: UUID) -> SignInModel.Mac? { model.macs.first { $0.id == id } }
}

private typealias World = SignInWorld

/// #3586: the sign-in as the app runs it, without screens. Made-up sites, Macs and keys.
@MainActor final class SignInModelTests: XCTestCase {
    private typealias S = PasskeySample
    private static let one = "si-" + String(repeating: "a", count: 26), two = "si-" + String(repeating: "b", count: 25) + "7"
    private let read = SavedMacs.read
    private var worlds: [World] = []

    override func tearDown() async throws {
        SavedMacs.read = read
        worlds.forEach { $0.defaults.removePersistentDomain(forName: $0.suite) }
        worlds = []
    }

    private func world() -> World {
        let world = World()
        worlds.append(world)
        return world
    }

    private func push(_ id: String = one, mac: String = "dev-0") -> [AnyHashable: Any] {
        ["aps": ["alert": ["title": "Studio", "body": "A sign-in is asked for"]], "mac_id": mac, "kind": "signin", "id": id]
    }
    private func request(_ id: String = one, _ state: String = "waiting", target: String = "work-vault", asked: Int = 1000) -> [String: Any] {
        ["id": id, "kind": "passkey", "target": target, "session": "api", "asked": asked, "state": state]
    }
    private func login(_ id: String = "lo-1", target: String = "work-vault", session: String = "api", since: Int = 2000, _ state: String = "signed_in") -> [String: Any] {
        ["id": id, "target": target, "session": session, "since": since, "state": state]
    }
    private func tap(_ world: World, _ info: [AnyHashable: Any]) async {
        world.live.tapped(LivePush(userInfo: info))
        await world.turns()
    }
    private func target() throws -> SignInTarget { try SignInTarget(S.raw(), for: "work-vault") }
    private func asks(_ world: World) -> SignInModel.Asked? { if case .request(let asked)? = world.model.card?.what { asked } else { nil } }

    /// In front, with one request in the list of Studio.
    private func listed() async throws -> (World, SignInList.Request) {
        let world = world()
        await world.start()
        try world.open("list", world.studio).list([request()])
        try world.open("list", world.attic).list()
        await world.turns()
        return (world, try XCTUnwrap(world.row(world.studio)?.requests.first))
    }

    /// As far as the question; then `shown` is card 2.
    private func asked(_ world: World, _ request: SignInList.Request, _ change: [String: Any?] = [:], host: String = S.host) async throws {
        world.model.open(request, of: world.studio)
        await world.turns()
        try world.open("open").state("page", n: 2)
        await world.turns()
        try world.open("wait").state("question", n: 3, ["question": S.question(change, host: host)])
        await world.turns()
    }

    /// As far as `signed_in`, in front.
    private func signedIn(_ world: World, _ request: SignInList.Request) async throws {
        world.model.open(request, of: world.studio)
        await world.turns()
        try world.open("open").state("signed_in", n: 5)
        await world.turns()
        XCTAssertEqual(world.model.shown?.step, .signedIn)
    }

    // MARK: the push

    func testColdStartByPush() async throws {
        let world = world()
        world.live.tapped(LivePush(userInfo: push()))   // before Home is there
        XCTAssertNil(world.live.target, "no session list opens")
        await world.start()
        XCTAssertEqual(world.words(world.studio), ["list"], "one list for the start and the tap")
        XCTAssertEqual(world.model.card, .init(mac: world.studio, what: .asking))
        XCTAssertNil(world.live.tappedSignIn)
        try world.open("list", world.studio).list([request(target: "other-name")])
        await world.turns()
        XCTAssertEqual(asks(world)?.request.target, "other-name", "the word of the list")
        XCTAssertEqual(asks(world)?.target, .found(try SignInTarget(S.raw("other-name"), for: "other-name")))
        XCTAssertEqual(world.words(world.studio), ["list"], "nothing opens by itself")
        XCTAssertNil(world.model.shown)
    }

    func testPushForAnUnknownMac() async throws {
        let world = world()
        world.store.machines[1].keys?.key?.state = .seen
        await world.start()
        await world.lists()
        for id in ["dev-9", "dev-1"] {   // not saved; saved, and its key only seen
            await tap(world, push(mac: id))
            XCTAssertEqual(world.model.card, .init(mac: nil, what: .unknownMac), id)
        }
        XCTAssertEqual(world.words(), ["list"])
    }

    func testIdOfAWrongForm() async throws {
        let good = push()
        XCTAssertEqual(SignInPush(userInfo: good)?.id, Self.one)
        XCTAssertNotNil(SignInPush(userInfo: push(Self.two)))
        let wrong: [(String, Any?)] = [("id", nil), ("id", 7), ("id", ""), ("id", "si-"), ("id", Self.one + "a"), ("id", String(Self.one.dropLast())),
                                       ("id", "lo-" + String(repeating: "a", count: 26)), ("id", "si-" + String(repeating: "A", count: 26)),
                                       ("id", "si-" + String(repeating: "a", count: 25) + "-"), ("id", "si-" + String(repeating: "a", count: 24) + "\u{E9}"),
                                       ("mac_id", nil), ("mac_id", ""), ("mac_id", 1), ("mac_id", String(repeating: "x", count: 129))]
        let world = world()
        await world.start()
        await world.lists()
        for (key, value) in wrong {
            var info = good
            info[key] = value
            XCTAssertEqual(LivePush(userInfo: info), .signIn(nil), "\(key) \(value ?? "-")")
            XCTAssertFalse(world.live.presented(LivePush(userInfo: info)))
            await tap(world, info)
        }
        XCTAssertNil(world.live.target)
        XCTAssertNil(world.model.card)
        XCTAssertEqual(world.calls.count, 2)
        // The other pushes go where they went.
        XCTAssertEqual(LivePush(userInfo: ["mac_id": "dev-0", "session": "fix"]), .session(LiveTarget(macId: "dev-0", session: "fix")))
        world.live.tapped(LivePush(userInfo: ["mac_id": "dev-0", "session": "fix"]))
        XCTAssertEqual(world.live.target, LiveTarget(macId: "dev-0", session: "fix"))
    }

    func testOverBeforeTheTap() async throws {
        let (world, _) = try await listed()
        await tap(world, push(Self.two))
        for state in ["refused", "signed_in"] {
            await world.lists([request(), request(Self.two, state)])
            XCTAssertEqual(world.model.card, .init(mac: world.studio, what: .over), state)
            XCTAssertEqual(world.row(world.studio)?.requests.map(\.id), [Self.one], "the other one is a row, and no card")
            await tap(world, push(Self.two))
        }
        world.model.done()
        XCTAssertNil(world.model.card)
        await world.lists([request(Self.two)])
        XCTAssertNil(world.model.card, "the card was closed while the Mac was asked")
    }

    func testOldPushAfterHalfAnHour() async throws {
        let (world, _) = try await listed()
        world.now += .seconds(31 * 60)
        await tap(world, push())
        XCTAssertEqual(world.model.card?.what, .asking, "the old row is not believed")
        try world.open("list", world.studio).list()
        await world.turns()
        XCTAssertEqual(world.model.card?.what, .over)
        XCTAssertEqual(world.row(world.studio)?.requests, [])
    }

    func testTwoPushes() async throws {
        let world = world()
        await world.start()
        await world.lists()
        await tap(world, push())
        await tap(world, push(Self.two, mac: "dev-1"))
        XCTAssertEqual(world.model.card, .init(mac: world.attic, what: .asking))
        try world.open("list", world.studio).list([request()])
        await world.turns()
        XCTAssertEqual(world.model.card, .init(mac: world.attic, what: .asking), "the later tap counts")
        try world.open("list", world.attic).list([request(Self.two)])
        await world.turns()
        XCTAssertEqual(asks(world)?.request.id, Self.two)
        XCTAssertEqual(asks(world)?.mac, world.attic)
    }

    func testTheAppIsInFrontAlready() async throws {
        let world = world()
        await world.start()
        // A list is out from before the request was there.
        await tap(world, push())
        XCTAssertEqual(world.words(world.studio), ["list"])
        try world.open("list", world.studio).list()
        await world.turns()
        XCTAssertEqual(world.words(world.studio), ["list", "list"])
        XCTAssertEqual(world.model.card?.what, .asking)
        try world.open("list", world.studio).list([request()])
        await world.turns()
        XCTAssertEqual(asks(world)?.request.id, Self.one)
        world.model.done()

        // Not tapped: the rows are read anew, and no card comes.
        XCTAssertTrue(world.live.presented(LivePush(userInfo: push(Self.two))), "it banners")
        await world.turns()
        try world.open("list", world.studio).list([request(Self.two)])
        await world.turns()
        XCTAssertEqual(world.row(world.studio)?.requests.map(\.id), [Self.two])
        XCTAssertNil(world.model.card)
        XCTAssertFalse(world.live.presented(LivePush(userInfo: SignInNote.request.content.userInfo)), "our own says nothing to somebody who is here")
    }

    func testThePushOfTheSignInUnderWay() async throws {
        let (world, request) = try await listed()
        world.model.open(request, of: world.studio)
        await world.turns()
        let before = world.calls.count
        await tap(world, push())
        XCTAssertNil(world.model.card)
        XCTAssertEqual(world.calls.count, before)
        XCTAssertEqual(world.model.shown?.step, .waiting)
    }

    // MARK: the list

    func testNoPushTheListFindsIt() async throws {
        let world = world()
        var twin = world.mac(UUID(), "Studio again", 0)
        twin.serverDeviceId = nil
        world.store.machines = [world.mac(UUID(), "Seen", 1, .seen)] + world.store.machines + [twin, Machine(name: "Bare", addresses: ["mac.invalid"])]
        await world.start()
        XCTAssertEqual(world.calls.map(\.mac), [world.studio, world.attic], "each confirmed Mac once")
        await world.front()
        XCTAssertEqual(world.calls.count, 2, "while one is out")
        await world.lists([request()])
        XCTAssertEqual(world.row(world.studio)?.requests.map(\.id), [Self.one])
        XCTAssertEqual(world.row(world.studio)?.signedIn.logins, [])
        XCTAssertNil(world.model.card, "a row, and no card by itself")
        world.now += .seconds(29)
        await world.front()
        XCTAssertEqual(world.calls.count, 2, "the floor")
        world.now += .seconds(1)
        await world.wake()
        XCTAssertEqual(world.calls.count, 2, "nothing goes by the clock alone")
        await world.front()
        XCTAssertEqual(world.calls.count, 4)
    }

    func testNothingIsAskedBehind() async throws {
        let world = world()
        world.isBehind = true
        await world.start()
        XCTAssertEqual(world.words(), [])
        await world.front()
        XCTAssertEqual(world.words(), ["list", "list"])
    }

    func testBehindWhileTheMacIsAsked() async throws {
        let world = world()
        await world.start()
        await world.lists([], logins: [login()])   // what was known before does not make it "over"
        await tap(world, push())
        let dead = try world.open("list", world.studio)
        await world.behind()
        dead.fail()
        await world.turns()
        XCTAssertEqual(world.model.card?.what, .asking)
        XCTAssertNil(world.row(world.studio)?.problem)
        XCTAssertEqual(world.calls.count, 3, "nothing is asked behind")
        await world.front()
        try world.open("list", world.studio).list([request()])
        await world.turns()
        XCTAssertEqual(asks(world)?.request.id, Self.one)
    }

    func testAMacThatDoesNotSayIt() async throws {
        let rows: [(any Error, SignInModel.Problem)] = [
            (SignInUnready.macTooOld, .trouble(.macTooOld)), (SignInUnready.notPaired, .trouble(.keyOnlySeen)), (SignInRefusal(.off), .text(.off)),
            (SignInRefusal(.off, why: "other_key"), .text(.otherKey)), (URLError(.timedOut), .trouble(.noAnswer)),
            (TransportError.hostUnreachable("10.0.0.9"), .way(TransportError.message(TransportError.hostUnreachable(""), host: "Studio"))),
        ]
        let (world, _) = try await listed()
        for (error, want) in rows {
            await tap(world, push())
            try world.open("list", world.studio).fail(error)
            await world.turns()
            XCTAssertEqual(world.model.card, .init(mac: world.studio, what: .problem(want)))
            XCTAssertEqual(world.row(world.studio)?.problem, want)
            XCTAssertEqual(world.row(world.studio)?.requests, [])
            XCTAssertNil(world.row(world.studio)?.signedIn.logins, "not an empty list")
        }
        world.model.tryAgain()
        await world.turns()
        XCTAssertEqual(world.model.card?.what, .asking)
        await world.lists([request()])
        XCTAssertEqual(asks(world)?.request.id, Self.one)
        XCTAssertNil(world.row(world.studio)?.problem)
    }

    func testAMacThatGoes() async throws {
        let (world, request) = try await listed()
        world.model.choose(request, of: world.studio)
        world.store.update(world.studio) { $0.forgetKey() }
        await world.turns()
        XCTAssertEqual(world.model.macs.map(\.id), [world.attic])
        XCTAssertNil(world.model.card)
        let before = world.calls.count
        world.store.leaving = [world.attic]   // it is told so at this moment, and its key is still saved
        world.now += .seconds(60)
        await world.front()
        XCTAssertEqual(world.model.macs, [])
        XCTAssertEqual(world.calls.count, before)
        world.model.open(request, of: world.studio)
        await world.turns()
        XCTAssertEqual(world.calls.count, before)
        XCTAssertEqual(world.model.card?.what, .problem(.trouble(.keyOnlySeen)))
    }

    // MARK: the target

    func testAnErrorIsNotAMissingTarget() async throws {
        let (world, request) = try await listed()
        let rows: [((String) throws -> SignInTarget?, SignInModel.Target)] = [
            ({ _ in nil }, .missing), ({ _ in throw SignInTargetStore.Failure.unreadable }, .notRead(.unreadable)),
            ({ _ in throw SignInTargetStore.Failure.damaged }, .notRead(.damaged)), ({ _ in throw URLError(.unknown) }, .notRead(.unreadable)),
            ({ _ in throw SignInTarget.Refusal.never }, .refused(.never)),
        ]
        let before = world.calls.count
        for (target, want) in rows {
            world.target = target
            world.model.choose(request, of: world.studio)
            XCTAssertEqual(asks(world)?.target, want)
            world.model.done()
            world.model.open(request, of: world.studio)
            await world.turns()
            XCTAssertEqual(asks(world)?.target, want, "Open looks again")
            XCTAssertNil(world.model.shown)
        }
        XCTAssertEqual(world.calls.count, before)
        // The phone was locked; now it is read.
        world.target = { try SignInTarget(S.raw($0), for: $0) }
        await world.front()
        XCTAssertEqual(asks(world)?.target, .found(try target()))
    }

    // MARK: what goes out

    func testASecondTapIsTheSameOne() async throws {
        let (world, request) = try await listed()
        let model = world.model!
        for _ in 0..<2 {
            model.choose(request, of: world.studio)
            model.refuse(request, of: world.studio, .day)
            model.end("lo-1", of: world.studio)
            model.endAll(world.studio)
            model.switchOff(world.attic)
        }
        model.open(request, of: world.studio)
        await world.turns()
        XCTAssertEqual(world.calls.dropFirst(2).map(\.word), ["refuse", "end", "end", "switch"], "and no Open while the refusal goes")
        XCTAssertEqual(try world.open("refuse").fields["quiet"] as? String, "day")
        model.end("lo-2", of: world.studio)
        model.end("lo-1", of: world.attic)
        await world.turns()
        XCTAssertEqual(world.count("end"), 4, "another login, and another Mac")

        try world.open("refuse").state("refused", n: 2)
        await world.turns()
        XCTAssertEqual(model.card, .init(mac: world.studio, what: .refused(.day)))
        await world.lists()
        model.refuse(request, of: world.studio, .short)
        await world.turns()
        XCTAssertEqual(world.count("refuse"), 2, "after the reply it is a new one")
        model.choose(request, of: world.studio)
        try world.open("refuse").refuse("gone")
        await world.turns()
        XCTAssertEqual(model.card?.what, .over)
    }

    func testOpenTwiceAndBusy() async throws {
        let (world, request) = try await listed()
        for _ in 0..<2 {
            world.model.choose(request, of: world.studio)
            world.model.open(request, of: world.studio)
            await world.turns()
            XCTAssertNil(world.model.card)
        }
        XCTAssertEqual(world.count("open"), 1)
        XCTAssertEqual((try world.open("open").fields["target"] as? [String: Any])?["start"] as? String, "https://shop.example/ui/")
        for id in [Self.two, Self.one] {   // the other Mac may even use the same id
            var other = self.request(id)
            other["session"] = "web"
            world.model.refresh(world.attic)
            await world.turns()
            await world.lists([other])
            world.model.open(try XCTUnwrap(world.row(world.attic)?.requests.first), of: world.attic)
            await world.turns()
            XCTAssertEqual(world.model.card, .init(mac: world.attic, what: .problem(.text(.busy))))
            XCTAssertEqual(world.count("open"), 1)
        }
        // It is still the first one.
        try world.open("open").state("signed_in", n: 4)
        await world.turns()
        await world.lists([], logins: [login()])
        XCTAssertEqual(world.model.signedIn, .init(mac: world.studio, id: "lo-1"))
    }

    func testARefusalThatIsNotOne() async throws {
        let (world, request) = try await listed()
        func answers(_ want: SignInModel.Card.What?, _ reply: (World.Call) -> Void) async throws {
            world.model.choose(request, of: world.studio)
            world.model.refuse(request, of: world.studio, .short)
            await world.turns()
            if want == nil { world.model.done() }
            reply(try world.open("refuse"))
            await world.turns()
            XCTAssertEqual(world.model.card?.what, want)
            await world.lists([self.request()])
        }
        try await answers(.problem(.text(.signedIn))) { $0.state("signed_in", n: 4) }
        try await answers(.problem(.trouble(.noAnswer))) { $0.fail(URLError(.timedOut)) }
        try await answers(nil) { $0.state("refused", n: 4) }   // closed meanwhile
    }

    func testRefuseOfTheOneUnderWay() async throws {
        let (world, request) = try await listed()
        world.model.open(request, of: world.studio)
        await world.turns()
        world.model.refuse(request, of: world.studio, .day)
        world.model.refuse()
        await world.turns()
        XCTAssertEqual(world.count("refuse"), 1)
        XCTAssertEqual(try world.open("refuse").fields["quiet"] as? String, "day")
        XCTAssertEqual(world.model.shown?.text, .of(.refused))
        world.model.done()
        XCTAssertNil(world.model.shown)
    }

    func testAForeignSite() async throws {
        for (host, text) in [("else.example", SignInText.notInTarget), ("shop.example", .hostNotKnown)] {
            let (world, request) = try await listed()
            try await asked(world, request, host: host)
            XCTAssertEqual(world.model.shown?.text, .of(text))
            XCTAssertEqual(world.model.shown?.host, host)
            let no = try world.open("refuse")
            XCTAssertEqual(no.fields["why"] as? String, "not_a_site")
            XCTAssertEqual(no.fields["q"] as? String, S.q)
            XCTAssertNil(no.fields["quiet"])
            XCTAssertTrue(world.opened.isEmpty)
        }
    }

    func testCannot() async throws {
        let (world, request) = try await listed()
        try await asked(world, request)
        world.model.cannot()
        world.model.cannot()
        await world.turns()
        XCTAssertEqual(world.calls.filter { $0.word == "refuse" }.map { $0.fields["why"] as? String }, ["no_passkey"])
    }

    // MARK: the end

    func testEndGoesWithTheIdOfThatLogin() async throws {
        let (world, _) = try await listed()
        world.model.refresh(world.studio)
        await world.turns()
        await world.lists([], logins: [login("lo-1"), login("lo-2"), login("lo-3")])
        world.model.end("lo-2", of: world.studio)
        world.model.refresh(world.studio)
        await world.turns()
        let end = try world.open("end"), before = try world.open("list")
        XCTAssertEqual(end.fields["login"] as? String, "lo-2")
        XCTAssertNil(end.fields["all"])
        end.say(["ended": 1, "left": 0])
        await world.turns()
        XCTAssertEqual(world.row(world.studio)?.signedIn.logins?.map(\.id), ["lo-1", "lo-3"])
        before.list([], logins: [login("lo-1"), login("lo-2"), login("lo-3")])   // from before the End
        await world.turns()
        XCTAssertEqual(world.row(world.studio)?.signedIn.logins?.map(\.id), ["lo-1", "lo-3"])
        await world.lists([], logins: [login("lo-1"), login("lo-3")])

        world.model.end("lo-1", of: world.studio)
        await world.turns()
        try world.open("end").say(["ended": 0, "left": 1])
        await world.turns()
        XCTAssertEqual(world.row(world.studio)?.signedIn.notClosed, ["lo-1"])
        world.model.end("lo-3", of: world.studio)
        await world.turns()
        try world.open("end").fail()
        await world.turns()
        XCTAssertEqual(world.row(world.studio)?.signedIn.logins?.map(\.id), ["lo-1", "lo-3"], "the rows stay")
        XCTAssertNotNil(world.row(world.studio)?.problem)

        let lists = world.count("list")
        world.model.endAll(world.studio)
        await world.turns()
        XCTAssertEqual(try world.open("end").fields["all"] as? Bool, true)
        try world.open("end").say(["ended": 1, "left": 1])
        await world.turns()
        XCTAssertEqual(world.count("list"), lists + 1, "which one is left?")
        await world.lists([], logins: [login("lo-3", "failed")])
        XCTAssertEqual(world.row(world.studio)?.signedIn.notClosed, ["lo-3"])
        world.model.switchOff(world.studio)
        await world.turns()
        XCTAssertEqual(try world.open("switch").fields["on"] as? Bool, false)
        try world.open("switch").say(["on": false])
        await world.turns()
        XCTAssertEqual(world.row(world.studio)?.signedIn.logins, [])
        XCTAssertEqual(world.row(world.studio)?.problem, .text(.off))
    }

    func testTheLoginOfTheSignInThatEnded() async throws {
        let rows: [(String, [[String: Any]], String?)] = [
            ("one", [login("lo-7"), login("lo-8", session: "web"), login("lo-9", target: "billing"), login("lo-6", since: 999)], "lo-7"),
            ("two that could be it", [login("lo-7"), login("lo-8")], nil), ("none", [], nil), ("not closed", [login("lo-7", "failed")], nil),
        ]
        for (name, logins, want) in rows {
            let (world, request) = try await listed()
            try await signedIn(world, request)
            await world.lists([], logins: logins)
            XCTAssertEqual(world.model.signedIn?.id, want, name)
            world.model.endSignedIn()
            world.model.endSignedIn()
            await world.turns()
            XCTAssertEqual(world.calls.filter { $0.word == "end" }.map { $0.fields["login"] as? String }, want.map { [$0] } ?? [], name)
            guard want != nil else { continue }
            try world.open("end").say(["ended": 1, "left": 0])
            await world.turns()
            XCTAssertNil(world.model.signedIn)
            XCTAssertNil(world.model.shown, "its card goes")
        }
    }

    func testEndAllAndTheSwitchCloseItsCardToo() async throws {
        for isSwitch in [false, true] {
            let (world, request) = try await listed()
            try await signedIn(world, request)
            await world.lists([], logins: [login("lo-7")])
            let end = { isSwitch ? world.model.switchOff($0) : world.model.endAll($0) }
            for (mac, isOpen) in [(world.attic, true), (world.studio, false)] {   // of the other Mac it stays
                end(mac)
                await world.turns()
                try world.open(isSwitch ? "switch" : "end").say(isSwitch ? ["on": false] : ["ended": 1, "left": 0])
                await world.turns()
                XCTAssertEqual(world.model.signedIn != nil, isOpen, "\(isSwitch)")
                XCTAssertEqual(world.model.shown != nil, isOpen, "\(isSwitch)")
            }
        }
    }

    func testSignedInWhileTheAppIsBehind() async throws {
        let (world, request) = try await listed()
        world.model.open(request, of: world.studio)
        await world.turns()
        await world.behind()
        let lists = world.count("list")
        try world.open("open").state("signed_in", n: 5)
        await world.turns()
        XCTAssertEqual(world.count("list"), lists)
        await world.front()
        await world.lists([], logins: [login()])
        XCTAssertEqual(world.model.signedIn, .init(mac: world.studio, id: "lo-1"))
    }

    // MARK: iOS

    func testTheBackgroundTaskAlwaysEnds() async throws {
        let (world, request) = try await listed()
        XCTAssertEqual(world.began, 0)
        try await asked(world, request)
        XCTAssertEqual([world.began, world.ended.count], [1, 1], "waiting; not on card 2")
        world.model.signIn()
        world.model.signIn()
        XCTAssertEqual(world.opened, [URL(string: "https://login.shop.example/robots.txt")])
        XCTAssertEqual([world.began, world.ended.count], [2, 1], "Safari")
        await world.behind()
        world.expire?()
        XCTAssertEqual(world.ended, [1, 2], "iOS takes it away")
        try world.open("wait").state("sent", n: 4)   // a step while behind: no new one
        await world.turns()
        XCTAssertEqual(world.began, 2)
        await world.front()
        XCTAssertEqual([world.began, world.ended.count], [3, 2])
        world.model.refuse()
        XCTAssertEqual(world.ended, [1, 2, 3])
    }

    func testYourMacWaits() async throws {
        let (world, request) = try await listed()
        try await asked(world, request)
        XCTAssertEqual(world.told, 0, "the person is here")

        let (behind, second) = try await listed()
        behind.holdsTell = true
        behind.model.open(second, of: behind.studio)
        await behind.turns()
        try behind.open("open").state("page", n: 2)
        await behind.behind()
        try behind.open("wait").state("question", n: 3, ["question": S.question()])
        await behind.turns()
        XCTAssertEqual(behind.told, 1)
        XCTAssertEqual(behind.ended, [], "iOS still takes the notification")
        try behind.open("wait").state("question", n: 4, ["question": S.question(["q": "q-00000000-0000-4000-8000-000000000002"])])
        await behind.turns()
        XCTAssertEqual(behind.told, 1, "once")
        await behind.front()
        XCTAssertEqual(behind.takenBack, 0, "not before it is out")
        await behind.tellsDone()
        XCTAssertEqual(behind.takenBack, 1)
        XCTAssertEqual(behind.ended, [1])

        let note = SignInNote.request
        XCTAssertEqual([note.content.title, note.content.subtitle, note.content.body], ["", "", "Your Mac waits for your passkey"])
        XCTAssertEqual(note.content.userInfo as NSDictionary, ["kind": "signin"])
        XCTAssertNil(note.trigger)
    }

    func testTheNoteGoesWhenItIsOver() async throws {
        let (world, request) = try await listed()
        await world.behind()
        try await asked(world, request)
        XCTAssertEqual([world.told, world.takenBack], [1, 0])
        try world.open("wait").state("timed_out", n: 9)
        await world.turns()
        XCTAssertEqual([world.told, world.takenBack], [1, 1])
    }

    func testAStartWhileThePhoneIsLocked() async throws {
        let (world, request) = try await listed()
        try await asked(world, request)
        world.model.signIn()
        XCTAssertEqual(Array(world.own.items.keys), ["record"])
        world.own.isLocked = true
        world.make()
        await world.start()
        XCTAssertNil(world.model.shown)
        world.own.isLocked = false
        world.center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await world.turns()
        XCTAssertEqual(world.model.shown?.target, "work-vault")
        await world.lists()
        // Its end is seen too, though this run never had its row.
        let lists = world.count("list")
        try world.open("wait").state("signed_in", n: 7)
        await world.turns()
        XCTAssertEqual(world.count("list"), lists + 1)
        await world.lists([], logins: [login()])
        XCTAssertEqual(world.row(world.studio)?.signedIn.logins?.map(\.id), ["lo-1"])
        XCTAssertNil(world.model.signedIn, "nobody knows whether it is that one")
    }

    func testBackInFrontTheFlowHearsIt() async throws {
        let (world, request) = try await listed()
        try await asked(world, request)
        world.model.signIn()
        await world.behind()
        await world.front()
        XCTAssertEqual(world.model.shown?.text, .noExtension)
    }

    func testPrintingShowsSizesOnly() async throws {
        let (world, request) = try await listed()
        try await signedIn(world, request)
        await world.lists([], logins: [login("lo-7")])
        world.model.choose(request, of: world.studio)
        let asked = try XCTUnwrap(asks(world))
        var out = ""
        for value in [world.model.card as Any, asked, world.model.macs, world.model.signedIn as Any, world.model.shown as Any, SignInPush(userInfo: push()) as Any] {
            dump(value, to: &out)
            out += "\(value)"
        }
        for word in [Self.one, "lo-7", "work-vault", "Studio", "shop.example", "dev-0", "api", world.studio.uuidString] { XCTAssertFalse(out.contains(word), word) }
    }

    // MARK: the record

    func testTheRecordIsOneItemAndLockedIsNotNothing() throws {
        let box = SignInMemoryRecord(), store = SignInRecordStore(box: box)
        func state() -> String { switch store.read() { case .found(let it): it.id; case .nothing: "nothing"; case .refused: "refused" } }
        func record(_ id: String) throws -> SignInRecord {
            .init(mac: World.keys[0], macName: "Studio", id: id, target: S.raw(), sent: .init(S.question()), end: .init(end: S.end, arrived: Date(timeIntervalSince1970: 1_800_000_000)))
        }
        XCTAssertEqual(state(), "nothing")
        XCTAssertTrue(store.write(try record("si-1")))
        XCTAssertTrue(store.write(try record("si-2")))
        XCTAssertEqual(box.items.count, 1)
        guard case .found(let found) = store.read() else { return XCTFail() }
        XCTAssertEqual(found, try record("si-2"))
        box.takes = false
        XCTAssertFalse(store.write(try record("si-3")))
        XCTAssertEqual(state(), "si-2", "what was there stays")
        box.isLocked = true
        XCTAssertEqual(state(), "refused")
        box.isLocked = false
        store.erase()
        XCTAssertEqual(state(), "nothing")
        box.items["record"] = Data("x".utf8)
        XCTAssertEqual(state(), "nothing")
        XCTAssertTrue(box.items.isEmpty, "nobody could ever read it")
    }

    func testTheRecordInTheKeychain() throws {
        var box = KeychainBox.own, asked: [(String, [String: Any])] = [], status = errSecSuccess
        box.prefix = { "TEAM." }
        box.change = { asked.append(("change", ($0 as! [String: Any]).merging($1 as! [String: Any]) { $1 })); return status }
        box.put = { query, _ in asked.append(("put", query as! [String: Any])); return errSecSuccess }
        XCTAssertTrue(box.replace("record", Data("a".utf8)))
        XCTAssertEqual(asked.map(\.0), ["change"], "in one step")
        status = errSecItemNotFound
        XCTAssertTrue(box.replace("record", Data("a".utf8)))
        XCTAssertEqual(asked.map(\.0), ["change", "change", "put"])
        for (_, query) in asked {
            XCTAssertEqual(query[kSecAttrAccessGroup as String] as? String, "TEAM.eu.illegible.prosperios", "not the group of the extension")
            XCTAssertEqual(query[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
            XCTAssertEqual(query[kSecAttrAccount as String] as? String, "record")
        }
        status = errSecInteractionNotAllowed
        XCTAssertFalse(box.replace("record", Data("a".utf8)))
        XCTAssertEqual(asked.last?.0, "change", "locked")
        box.prefix = { nil }
        XCTAssertFalse(box.replace("record", Data("a".utf8)))
        XCTAssertEqual(asked.count, 4)
    }

    // MARK: the hook

    /// The Home of the app that runs these tests, or the one made here, takes what iOS handed over.
    func testHomeTakesThePush() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "sign-in-model-tests-home"))
        defer { defaults.removePersistentDomain(forName: "sign-in-model-tests-home") }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first), window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: HomeView(store: MachineStore(defaults: defaults)))
        window.isHidden = false
        defer { window.isHidden = true }
        LiveStatus.shared.tapped(LivePush(userInfo: push(mac: "dev-none")))
        XCTAssertNotNil(LiveStatus.shared.tappedSignIn)
        let end = Date().addingTimeInterval(5)
        while LiveStatus.shared.tappedSignIn != nil, Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertNil(LiveStatus.shared.tappedSignIn)
        // #3636: the app under the tests has a Home too and hears the same push. What came is swiped away, or it lies over the tests after this one.
        func sheets() -> [UIViewController] { scene.windows.compactMap { $0.rootViewController?.presentedViewController as? UIHostingController<SignInCardSheet> } }
        var came = false
        for _ in 0..<50 where !came || !sheets().isEmpty {
            came = came || !sheets().isEmpty
            sheets().filter { !$0.isBeingPresented && !$0.isBeingDismissed }.forEach { $0.dismiss(animated: false) }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(came, "its card")
        XCTAssertEqual(sheets(), [])
    }

    // MARK: all the real parts together

    /// A made-up Mac on loopback, the real wire, flow, handover and handler of the extension; only the keychains are in memory.
    func testFromThePushToTheEndOverTheWire() async throws {
        let world = world(), key = try FakeKey(), signer = P256.Signing.PrivateKey()
        let plain = try SignInPort(nil), port = try SignInPort(key.options()), transport = SavedSignInMacs.transport
        defer {
            SavedSignInMacs.transport = transport
            [plain, port].forEach { $0.listener.cancel() }
        }
        func until(_ what: String, _ ok: () -> Bool) async throws {
            let end = Date().addingTimeInterval(5)
            while !ok() {
                guard Date() < end else { throw URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: what]) }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        try await until("listening") { plain.number != 0 && port.number != 0 }
        world.store.machines = [Machine(id: world.studio, name: "Studio", addresses: ["127.0.0.1"], serverDeviceId: "dev-0", keys: MacKeys(key: MacKey(hash: key.hash, state: .confirmed)))]
        SavedSignInMacs.transport = { ProsperTransport(host: $0, port: plain.number, securePort: port.number, mac: .mac($1)) }
        func json(_ fields: [String: Any]) -> (UInt8, Data) { (0x14, try! JSONSerialization.data(withJSONObject: fields.merging(["v": 1]) { $1 })) }
        let id = Self.one, lists = [json(["on": true, "requests": [request()], "logins": [Any]()]), json(["on": true, "requests": [Any](), "logins": [login("lo-7")]])]
        let question = json(["id": id, "n": 3, "state": "question", "question": S.question()]), isAnswered = Box(false)
        port.reply.v = { word in
            switch word {
            case "confirmed": (0x14, Data(#"{"confirmed":"on","v":1}"#.utf8))
            case "list": lists[isAnswered.v ? 1 : 0]
            case "open": (0x14, Data(#"{"id":"\#(id)","n":2,"state":"page","v":1}"#.utf8))
            case "wait": isAnswered.v ? nil : question
            case "answer": (0x14, Data(#"{"id":"\#(id)","n":5,"state":"signed_in","v":1}"#.utf8))
            case "end": (0x14, Data(#"{"ended":1,"left":0,"v":1}"#.utf8))
            default: nil
            }
        }
        port.heard.v = { if $0 == "answer" { isAnswered.v = true } }
        let now = world.now, date = world.date, shared = HandoverStore(box: world.box, now: { now }, date: { date })
        let model = SignInModel(store: world.store, parts: SignInParts(
            macs: SavedSignInMacs(store: world.store), handover: shared, records: SignInRecordStore(box: world.own), target: { try SignInTarget(S.raw($0), for: $0) },
            openSafari: { world.opened.append($0) }, isBehind: { false }, begin: { _ in world.began += 1; return .init(rawValue: world.began) }, end: { world.ended.append($0.rawValue) },
            tell: {}, takeBack: {}, now: { now }, date: { date }, nap: { _ in try? await Task.sleep(nanoseconds: 5_000_000) }, known: S.known, center: world.center))
        world.live.tapped(LivePush(userInfo: push()))
        model.start(world.live)
        try await until("the card") { if case .request? = model.card?.what { true } else { false } }
        guard case .request(let asked)? = model.card?.what else { return }
        model.open(asked.request, of: asked.mac)
        try await until("card 2") { model.shown?.step == .question }
        model.signIn()
        XCTAssertEqual(world.opened.map(\.absoluteString), ["https://login.shop.example/robots.txt"])

        let handler = HandoverHandler(store: shared), page = "https://login.shop.example/robots.txt"
        XCTAssertEqual(handler.reply(to: ["kind": "ask", "page": page])["mac"] as? String, "Studio")
        let client = Data(#"{"type":"webauthn.get","challenge":"\#(S.text(S.bytes(32)))","origin":"https://login.shop.example","crossOrigin":false}"#.utf8)
        let data = Data(SHA256.hash(data: Data("shop.example".utf8))) + [0x1D, 0, 0, 0, 0]
        let signature = try signer.signature(for: data + Data(SHA256.hash(data: client))).derRepresentation
        let took = handler.reply(to: ["kind": "answer", "page": page, "q": S.q, "keyId": S.text(S.bytes(20)), "clientDataJSON": S.text(client),
                                      "authenticatorData": S.text(data), "signature": S.text(signature), "userHandle": ""])
        XCTAssertEqual(took["taken"] as? Bool, true)
        try await until("the login") { model.signedIn != nil }
        XCTAssertEqual(model.shown?.step, .signedIn)
        XCTAssertEqual(port.said.first { $0["do"] as? String == "answer" }?["signature"] as? String, S.text(signature))
        XCTAssertTrue(world.own.items.isEmpty)
        XCTAssertEqual(handler.reply(to: ["kind": "state", "page": page, "q": S.q])["sent"] as? Bool, true)
        model.endSignedIn()
        try await until("the end") { model.signedIn == nil }
        XCTAssertEqual(port.said.first { $0["do"] as? String == "end" }?["login"] as? String, "lo-7")
        XCTAssertEqual(world.began, world.ended.count)
        XCTAssertEqual(plain.accepted.v, 0, "never on the plain port")
    }

    /// #3636: closed while it waits: the question brings it back, once. Closed on the question: a tap alone.
    func testAClosedCardComesBackForTheQuestionOnce() async throws {
        let (world, request) = try await listed()
        world.model.open(request, of: world.studio)
        await world.turns()
        world.model.closed()
        XCTAssertTrue(world.model.isAway)
        try world.open("open").state("page", n: 2)
        await world.turns()
        XCTAssertTrue(world.model.isAway, "no question yet")
        try world.open("wait").state("question", n: 3, ["question": S.question()])
        await world.turns()
        XCTAssertFalse(world.model.isAway)
        XCTAssertEqual(world.model.shown?.step, .question)
        XCTAssertEqual(world.opened, [])
        XCTAssertEqual(Set(world.words()), ["list", "open", "wait"], "nothing was signed or refused")
        world.model.closed()
        XCTAssertTrue(world.model.isAway)
        try world.open("wait").state("question", n: 4, ["question": S.question(["q": "q-00000000-0000-4000-8000-000000000002"])])
        await world.turns()
        XCTAssertEqual(world.model.question?.q, "q-00000000-0000-4000-8000-000000000002")
        XCTAssertTrue(world.model.isAway, "the person saw the question and closed it")
        world.model.comeBack()
        XCTAssertFalse(world.model.isAway)
    }

    // MARK: #3683, signed in while the card was closed

    /// The card was closed on the way, and then it is signed in. Studio has not been asked yet what it lists.
    private func signedInAway(_ world: World, _ request: SignInList.Request) async throws {
        world.model.open(request, of: world.studio)
        await world.turns()
        world.model.closed()
        try world.open("open").state("signed_in", n: 5)
        await world.turns()
        XCTAssertNil(world.model.shown)
        XCTAssertNil(world.model.card, "no card comes by itself")
        XCTAssertEqual(world.model.unseen.map(\.target), ["work-vault"])
    }
    private func login(until: Int) -> [String: Any] { login().merging(["until": until]) { $1 } }

    func testSignedInWhileItsCardWasClosedStaysUntilItWasSeen() async throws {
        let (world, request) = try await listed()
        try await signedInAway(world, request)
        await world.lists(logins: [login()])
        XCTAssertEqual(world.model.unseen.first?.login, "lo-1")
        world.make()
        XCTAssertEqual(world.model.unseen.map(\.login), ["lo-1"], "after a restart")
        await world.start()
        await world.lists(logins: [login()])
        let one = try XCTUnwrap(world.model.unseen.first)
        world.model.look(one)
        XCTAssertEqual(world.model.card, .init(mac: world.studio, what: .signedIn(one, nil)))
        XCTAssertEqual(world.model.face?.card, .signedIn(SignInNames(mac: "Studio", target: "work-vault")))
        XCTAssertEqual(world.model.unseen, [])

        world.model.end("lo-2", of: world.studio)
        await world.turns()
        try world.open("end").say(["ended": 1, "left": 0])
        await world.turns()
        XCTAssertEqual(world.model.card?.what, .signedIn(one, nil), "the end of another")
        world.model.endSignedIn()
        await world.turns()
        XCTAssertEqual(try world.open("end").fields["login"] as? String, "lo-1")
        try world.open("end").say(["ended": 0, "left": 1])
        await world.turns()
        XCTAssertEqual(world.model.card?.what, .signedIn(one, .text(.endFailed)))
        XCTAssertEqual(world.model.face?.card.choices.map(\.action), [.end, .done])
        world.model.endSignedIn()
        await world.turns()
        try world.open("end").fail()
        await world.turns()
        guard case .signedIn(one, .way)? = world.model.card?.what else { return XCTFail("\(String(describing: world.model.face?.card))") }
        world.model.endSignedIn()
        await world.turns()
        try world.open("end").say(["ended": 1, "left": 0])
        await world.turns()
        XCTAssertNil(world.model.card)
        world.make()
        XCTAssertEqual(world.model.unseen, [], "seen is seen, also after a restart")
    }

    /// Only that one: not what the person saw end, and not what was refused.
    func testNoRowForWhatWasSeenOrCameToNothing() async throws {
        let (world, request) = try await listed()
        try await signedIn(world, request)
        XCTAssertEqual(world.model.unseen, [], "its card is there")
        world.model.done()
        world.model.open(request, of: world.studio)
        await world.turns()
        world.model.closed()
        world.model.refuse()
        await world.turns()
        XCTAssertNil(world.model.shown)
        XCTAssertEqual(world.model.unseen, [])
    }

    /// Its time, by the clock of the test: as the Mac said it, and without a word of the Mac too.
    func testTheRowGoesWhenTheSignInIsOver() async throws {
        for (isListed, life) in [(true, 100.0), (false, SignInModel.unseenLimit)] {
            for isBack in [false, true] {
                let (world, request) = try await listed(), ends = world.date + life
                try await signedInAway(world, request)
                if isListed { await world.lists(logins: [login(until: Int(ends.timeIntervalSince1970))]) } else { try world.open("list", world.studio).fail() }
                let watch = Task { await world.model.watch(world.studio) }
                await world.turns()
                for (date, want) in [(ends - 1, 1), (ends, 0)] {
                    world.date = date
                    if isBack { await world.front() } else { await world.wake() }
                    XCTAssertEqual(world.model.unseen.count, want, "listed \(isListed), back \(isBack)")
                }
                watch.cancel()
                await world.wake()
            }
        }
    }

    func testTheRowGoesWithTheLoginAndTheMac() async throws {
        typealias Way = (String, @MainActor (World) async throws -> Void)
        let ways: [Way] = [
            ("not listed any more", { world in
                world.model.refresh(world.studio)
                await world.turns()
                await world.lists(logins: [self.login("lo-2")])   // of the same target and session, and not that one
            }),
            ("seen in Settings", { world in world.model.saw("lo-1", of: world.studio) }),
            ("End All", { world in
                world.model.endAll(world.studio)
                await world.turns()
                try world.open("end").say(["ended": 1, "left": 0])
            }),
            ("turned off", { world in
                world.model.switchOff(world.studio)
                await world.turns()
                try world.open("switch").say(["on": false])
            }),
            ("the Mac was removed", { world in world.store.machines.removeAll { $0.id == world.studio } }),
        ]
        for (name, way) in ways {
            let (world, request) = try await listed()
            try await signedInAway(world, request)
            await world.lists(logins: [login()])
            world.model.refresh(world.studio)
            await world.turns()
            try world.open("list", world.studio).fail()
            await world.turns()
            world.model.saw("lo-1", of: world.attic)
            world.model.saw("lo-2", of: world.studio)
            XCTAssertEqual(world.model.unseen.map(\.login), ["lo-1"], "\(name): a Mac that does not answer says nothing")
            try await way(world)
            await world.turns()
            XCTAssertEqual(world.model.unseen, [], name)
        }
    }

    /// A list from before the end does not have the login yet.
    func testAnOldListDoesNotTakeTheRow() async throws {
        let (world, request) = try await listed()
        world.model.open(request, of: world.studio)
        await world.turns()
        world.model.closed()
        world.model.refresh(world.studio)
        await world.turns()
        let old = try world.open("list", world.studio)
        world.isBehind = true   // so the end itself asks for no list
        try world.open("open").state("signed_in", n: 5)
        await world.turns()
        old.list()
        await world.turns()
        XCTAssertEqual(world.model.unseen.count, 1)
        await world.lists(logins: [login()])
        XCTAssertEqual(world.model.unseen.map(\.login), ["lo-1"])
    }

    /// Two logins could be it: the row stays, and its card has no End.
    func testARowOfWhichNobodyKnowsTheLogin() async throws {
        let (world, request) = try await listed()
        try await signedInAway(world, request)
        await world.lists(logins: [login(), login("lo-2"), login("lo-3", session: "web")])
        let one = try XCTUnwrap(world.model.unseen.first)
        XCTAssertNil(one.login)
        world.model.look(one)
        XCTAssertEqual(world.model.face?.card.choices.map(\.action), [.done])
    }

    /// Two of the same target on the same Mac, both after a restart in the middle: a tap is for one.
    func testTwoRowsThatSayTheSame() async throws {
        let (world, _) = try await listed()
        let two = (0..<2).map { _ in SignInModel.Unseen(mac: world.studio, target: "work-vault", session: nil, asked: nil, until: world.date + 100) }
        world.defaults.set(try JSONEncoder().encode(two), forKey: SignInModel.unseenKey)
        world.make()
        XCTAssertEqual(world.model.unseen, two)
        world.model.look(two[0])
        XCTAssertEqual(world.model.unseen, [two[1]])
    }

    /// iOS ended the app while the person was in Safari: the session is not known any more, and the row comes all the same.
    func testARowAfterARestartInTheMiddle() async throws {
        let (world, request) = try await listed()
        try await asked(world, request)
        world.model.signIn()
        await world.behind()
        world.make()
        await world.start()
        XCTAssertTrue(world.model.isUnderWay, "as its record says")
        world.model.closed()
        try world.open("wait").state("signed_in", n: 5)
        await world.turns()
        XCTAssertEqual(world.model.unseen.map(\.mac), [world.studio])
        await world.front()
        await world.lists(logins: [login()])
        XCTAssertEqual(world.model.unseen.map(\.login), [nil], "the card must not end the wrong one")
    }

    /// Another sign-in is under way and closed: the row's card lies over it and ends nothing of it.
    func testTheRowBesideAnotherSignIn() async throws {
        let (world, request) = try await listed()
        try await signedInAway(world, request)
        await world.lists([self.request(Self.two, target: "billing")], logins: [login()])
        world.model.open(try XCTUnwrap(world.row(world.studio)?.requests.first), of: world.studio)
        await world.turns()
        world.model.closed()
        let one = try XCTUnwrap(world.model.unseen.first, "the new one does not take the row away")
        world.model.look(one)
        XCTAssertEqual(world.model.card?.what, .signedIn(one, nil))
        world.model.done()
        XCTAssertNil(world.model.card)
        XCTAssertTrue(world.model.isUnderWay)
        XCTAssertTrue(world.model.isAway)
        XCTAssertEqual(world.count("refuse"), 0)
    }

    func testABrokenOffListThatEndsLate() async throws {
        let world = world()
        await world.start()
        let dead = try world.open("list", world.studio)
        await world.behind()
        await world.front()
        XCTAssertEqual(world.words(world.studio), ["list", "list"])
        dead.list([request()])
        await world.turns()
        XCTAssertEqual(world.row(world.studio)?.requests, [], "it says nothing any more")
        world.model.refresh(world.studio)
        await world.turns()
        XCTAssertEqual(world.words(world.studio), ["list", "list"], "the new one is still out")
    }
}
