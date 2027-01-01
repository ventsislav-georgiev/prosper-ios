import CryptoKit
import Foundation
import XCTest
@testable import Prosper

/// #3583: a made-up world: a clock that only the test moves, Macs that answer when the test says so, and two keychains that can say no.
@MainActor private final class World: SignInMacs {
    final class Link: SignInLink {
        unowned let world: World
        let mac: String
        init(_ world: World, _ mac: String) { (self.world, self.mac) = (world, mac) }

        var key: SignInMacKey { world.key ?? .confirmed(mac) }

        func send(_ request: SignInRequest) async throws -> (type: UInt8, payload: Data) {
            let fields = try JSONSerialization.jsonObject(with: request.payload) as? [String: Any] ?? [:]
            return try await withCheckedThrowingContinuation {
                let one = Asked(link: self, word: fields["do"] as? String ?? "", fields: fields, payload: request.payload, reply: $0)
                world.sent.append(one)
                world.open.append(one)
            }
        }
        func close() {
            for one in world.open where one.link === self { one.fail() }
        }
    }

    final class Asked {
        let link: Link, word: String, fields: [String: Any], payload: Data
        private var reply: CheckedContinuation<(type: UInt8, payload: Data), any Error>?
        init(link: Link, word: String, fields: [String: Any], payload: Data, reply: CheckedContinuation<(type: UInt8, payload: Data), any Error>) {
            (self.link, self.word, self.fields, self.payload, self.reply) = (link, word, fields, payload, reply)
        }
        @MainActor private func done() { link.world.open.removeAll { $0 === self } }
        @MainActor func fail() {
            done()
            reply?.resume(throwing: URLError(.networkConnectionLost))
            reply = nil
        }
        @MainActor func say(_ state: String, n: Int, _ more: [String: Any] = [:]) { send(0x14, ["v": 1, "id": "si-1", "n": n, "state": state].merging(more) { $1 }) }
        @MainActor func refuse(_ code: String, why: String? = nil) {
            var fields = ["message": "no", "code": code]
            fields["why"] = why
            send(0x13, fields)
        }
        @MainActor private func send(_ type: UInt8, _ fields: [String: Any]) {
            done()
            reply?.resume(returning: (type, try! JSONSerialization.data(withJSONObject: fields)))
            reply = nil
        }
    }

    final class Shared: SignInHandover {
        var ask: PasskeyAsk?, mac: String?, left = SignInRead<SignInHanded>.nothing
        var takes = true, erases = true, isLocked = false, log: (String) -> Void = { _ in }
        func write(_ ask: PasskeyAsk, end: SignInEnd, mac: String) -> Bool {
            guard takes else { return false }
            (self.ask, self.mac, left) = (ask, mac, .nothing)
            log("question")
            return true
        }
        var reads = 0
        func read() -> SignInRead<SignInHanded> {
            reads += 1
            return isLocked ? .refused : left
        }
        func erase() {
            log("erase")
            if erases { (ask, left) = (nil, .nothing) }
        }
        var told: [String] = []
        func sent(_ ask: PasskeyAsk, end: SignInEnd) { told.append(ask.q) }
        var isEmpty: Bool { if case .nothing = left { ask == nil } else { false } }
    }

    final class Own: SignInRecords {
        /// As bytes, as in a keychain.
        var bytes: Data?, takes = true, isLocked = false, log: (String) -> Void = { _ in }
        func write(_ record: SignInRecord) -> Bool {
            guard takes else { return false }
            bytes = try! JSONEncoder().encode(record)
            log(record.answer == nil ? "record" : "record with answer")
            return true
        }
        func read() -> SignInRead<SignInRecord> {
            if isLocked { return .refused }
            return bytes.flatMap { try? JSONDecoder().decode(SignInRecord.self, from: $0) }.map { .found($0) } ?? .nothing
        }
        func erase() { bytes = nil }
    }

    static let mac = String(repeating: "A", count: 43), other = String(repeating: "E", count: 43)

    let shared = Shared(), own = Own()
    var sent: [Asked] = [], open: [Asked] = [], opened: [URL] = [], log: [String] = []
    /// nil: every connection is the one that was asked for, and confirmed.
    var key: SignInMacKey?
    var isReachable = true
    /// While set, `connect` stands until `connects` is called.
    var holdsConnect = false
    private var held: [CheckedContinuation<Void, Never>] = []
    var now = ContinuousClock.now, date = Date(timeIntervalSince1970: 1_800_000_000)
    private var naps: [(ends: ContinuousClock.Instant, wake: CheckedContinuation<Void, Never>)] = []
    private(set) var flow: SignInFlow!

    init() {
        shared.log = { [unowned self] in log.append($0) }
        own.log = { [unowned self] in log.append($0) }
        start()
    }

    func connect(to key: String) async throws -> any SignInLink {
        if holdsConnect { await withCheckedContinuation { held.append($0) } }
        guard isReachable else { throw URLError(.cannotConnectToHost) }
        return Link(self, key)
    }

    func connects() async {
        holdsConnect = false
        held.forEach { $0.resume() }
        held = []
        await turns()
    }

    /// iOS starts the app: a new flow, and only the keychains are as they were. The loops of the one before hear nothing more.
    func start() {
        (open, sent, log) = ([], [], [])
        flow = SignInFlow(macs: self, handover: shared, records: own, openSafari: { [unowned self] in opened.append($0) }, now: { [unowned self] in now },
                          date: { [unowned self] in date }, nap: { [weak self] in await self?.nap($0) }, known: PasskeySample.known)
    }

    private func nap(_ time: Duration) async {
        let ends = now + time
        await withCheckedContinuation { naps.append((ends, $0)) }
    }

    func turns() async { for _ in 0..<60 { await Task.yield() } }

    /// Time goes on in steps of half a second.
    func pass(_ seconds: Double) async {
        await turns()   // what naps now counts from now
        for _ in 0..<Int(seconds * 2) {
            (now, date) = (now + .seconds(0.5), date + 0.5)
            let due = naps.filter { $0.ends <= now }
            naps.removeAll { $0.ends <= now }
            due.forEach { $0.wake.resume() }
            await turns()
        }
    }

    /// The request that stands open.
    func asked(_ word: String, file: StaticString = #filePath, line: UInt = #line) async throws -> Asked {
        await turns()
        return try XCTUnwrap(open.last { $0.word == word }, "no \(word) is open", file: file, line: line)
    }

    var answers: [Asked] { sent.filter { $0.word == "answer" } }
}

/// #3583: the course of one sign-in. Made-up sites and keys.
@MainActor final class SignInFlowTests: XCTestCase {
    private typealias S = PasskeySample
    private static let q2 = "q-00000000-0000-4000-8000-000000000002"
    private let key = P256.Signing.PrivateKey()

    private func signed(challenge: Data = S.bytes(32), host: String = S.host) throws -> PasskeyAnswer.Raw {
        let client = Data(#"{"type":"webauthn.get","challenge":"\#(S.text(challenge))","origin":"https://\#(host)","crossOrigin":false}"#.utf8)
        let authenticator = Data(SHA256.hash(data: Data("shop.example".utf8))) + [0x1D, 0, 0, 0, 0]
        let signature = try key.signature(for: authenticator + Data(SHA256.hash(data: client)))
        return .init(keyId: S.bytes(20), clientDataJSON: client, authenticatorData: authenticator, signature: signature.derRepresentation, userHandle: nil)
    }

    private func target() throws -> SignInTarget { try SignInTarget(S.raw(), for: "work-vault") }

    private func ask(_ world: World, n: Int = 3, _ change: [String: Any?] = [:], host: String = S.host) async throws {
        try await world.asked("wait").say("question", n: n, ["question": S.question(change, host: host)])
        await world.turns()
    }

    /// As far as card 2.
    private func asked(_ world: World) async throws {
        XCTAssertTrue(world.flow.open("si-1", try target(), mac: World.mac, macName: "Studio"))
        try await world.asked("open").say("page", n: 2)
        try await ask(world)
        XCTAssertEqual(world.flow.shown?.step, .question)
    }

    /// As far as Safari.
    private func inSafari() async throws -> World {
        let world = World()
        try await asked(world)
        world.flow.signIn()
        XCTAssertEqual(world.flow.shown?.step, .safari)
        return world
    }

    private func answered(_ world: World, q: String = S.q) throws { world.shared.left = .found(.answer(q: q, try signed())) }

    private func nothingStored(_ world: World, line: UInt = #line) {
        XCTAssertNil(world.own.bytes, "own record", line: line)
        XCTAssertTrue(world.shared.isEmpty, "shared item", line: line)
    }

    private func shows(_ world: World, _ step: SignInShown.Step, _ text: SignInShown.Text, line: UInt = #line) {
        XCTAssertEqual(world.flow.shown?.step, step, line: line)
        XCTAssertEqual(world.flow.shown?.text, text, line: line)
    }

    // MARK: the plain way

    func testFromOpenToSignedInWhileTheAppIsBehind() async throws {
        let world = World()
        XCTAssertTrue(world.flow.open("si-1", try target(), mac: World.mac, macName: "Studio"))
        shows(world, .waiting, .of(.waiting))
        try await world.asked("open").say("page", n: 2)
        let first = try await world.asked("wait")
        XCTAssertNil(first.fields["seen"])
        shows(world, .waiting, .of(.onItsWay))
        try await ask(world)
        shows(world, .question, .of(.question))
        XCTAssertEqual(world.flow.shown?.host, S.host)
        XCTAssertEqual(world.flow.shown?.target, "work-vault")
        XCTAssertEqual(world.flow.shown?.mac, "Studio")
        XCTAssertTrue(world.opened.isEmpty)
        nothingStored(world)

        world.log = []
        world.flow.signIn()
        XCTAssertEqual(world.log, ["record", "question"])
        XCTAssertEqual(world.opened, [URL(string: "https://login.shop.example/robots.txt")])
        XCTAssertEqual(world.shared.ask?.q, S.q)
        XCTAssertEqual(world.shared.mac, "Studio")
        world.flow.signIn()   // a second tap
        XCTAssertEqual(world.opened.count, 1)

        world.log = []
        try answered(world)
        await world.pass(0.5)
        XCTAssertEqual(world.log, ["record with answer", "erase"])
        XCTAssertTrue(world.shared.isEmpty)
        shows(world, .sending, .of(.sent))
        let answer = try await world.asked("answer"), wait = try await world.asked("wait")
        XCTAssertFalse(answer.link === wait.link)
        XCTAssertEqual(wait.fields["seen"] as? Int, 3)
        XCTAssertEqual(answer.fields["q"] as? String, S.q)
        XCTAssertNotNil(world.own.bytes)
        XCTAssertTrue(world.shared.told.isEmpty)
        answer.say("sent", n: 4)
        await world.turns()
        nothingStored(world)
        XCTAssertEqual(world.shared.told, [S.q])
        shows(world, .waiting, .of(.sent))
        try await world.asked("wait").say("sent", n: 5, ["person": true])
        await world.turns()
        shows(world, .waiting, .of(.person))
        try await world.asked("wait").say("signed_in", n: 6)
        await world.pass(5)
        shows(world, .signedIn, .of(.signedIn))
        XCTAssertEqual(world.answers.count, 1)
        XCTAssertTrue(world.open.isEmpty)
    }

    func testEveryEndOfTheMacErasesAndStops() async throws {
        for (word, text) in [("refused", SignInText.refused), ("timed_out", .timedOut), ("failed", .failed), ("gone", .over), ("new_word", .over)] {
            let world = try await inSafari()
            try await world.asked("wait").say(word, n: 4)
            await world.turns()
            shows(world, .over, .of(text))
            nothingStored(world)
            try answered(world)
            await world.pass(3)
            world.flow.returned()
            await world.turns()
            XCTAssertTrue(world.answers.isEmpty, word)
            nothingStored(world)
        }
    }

    func testWhatTheMacRefusesAndWhatIsTriedAgain() async throws {
        for (code, why, text) in [("gone", nil, SignInText.over), ("off", nil, .off), ("off", "other_key", .otherKey), ("other_device", nil, .otherDevice),
                                  ("version", nil, .updateMac), ("bad_request", "never", .targetNever)] as [(String, String?, SignInText)] {
            let world = World()
            _ = world.flow.open("si-1", try target(), mac: World.mac, macName: "Studio")
            try await world.asked("open").refuse(code, why: why)
            await world.pass(3)
            shows(world, .over, .of(text))
            XCTAssertEqual(world.sent.count, 1)
        }
        let world = World()
        world.isReachable = false
        _ = world.flow.open("si-1", try target(), mac: World.mac, macName: "Studio")
        await world.turns()
        shows(world, .waiting, .noReply)
        world.isReachable = true
        await world.pass(2)
        let first = try await world.asked("open")
        first.refuse("busy")
        await world.turns()
        shows(world, .waiting, .of(.busy))
        await world.pass(2)
        let second = try await world.asked("open")
        XCTAssertEqual(second.payload, first.payload)
        second.say("page", n: 2)
        try await world.asked("wait").say("page", n: 3)
        let lost = try await world.asked("wait")
        XCTAssertEqual(lost.fields["seen"] as? Int, 3)
        lost.fail()
        await world.pass(2)
        let again = try await world.asked("wait")
        XCTAssertNil(again.fields["seen"], "at once, and not after 20 s")
        XCTAssertFalse(again.link === lost.link)
    }

    // MARK: asleep, and ended by iOS

    func testAsleepThenBack() async throws {
        let world = try await inSafari()
        let dead = try await world.asked("wait")
        try answered(world)
        (world.now, world.date) = (world.now + .seconds(60), world.date + 60)
        world.flow.returned()
        shows(world, .sending, .of(.sent))
        let answer = try await world.asked("answer")
        answer.say("signed_in", n: 5)
        await world.pass(3)
        shows(world, .signedIn, .of(.signedIn))
        XCTAssertFalse(world.open.contains { $0 === dead })
        XCTAssertEqual(world.answers.count, 1)
    }

    /// The connections of before the sleep are given up at once.
    func testAReturnGivesUpTheOldConnections() async throws {
        let world = try await inSafari()
        try answered(world)
        await world.pass(0.5)
        let wait = try await world.asked("wait"), first = try await world.asked("answer")
        world.flow.returned()
        XCTAssertFalse(world.open.contains { $0 === first || $0 === wait })
        await world.pass(2)
        XCTAssertEqual(world.answers.map(\.payload), [first.payload, first.payload])
        XCTAssertNotNil(world.open.first { $0.word == "wait" })
    }

    func testALockedPhoneIsNoMissingAnswer() async throws {
        let world = try await inSafari()
        try answered(world)
        world.shared.isLocked = true
        await world.pass(5)
        world.flow.returned()
        await world.turns()
        shows(world, .safari, .of(.question))
        XCTAssertTrue(world.answers.isEmpty)
        world.shared.isLocked = false
        world.flow.returned()
        _ = try await world.asked("answer")
        shows(world, .sending, .of(.sent))
    }

    func testEndedByIOSBeforeTheAnswerIsRead() async throws {
        let world = try await inSafari()
        try answered(world)
        world.start()
        world.own.isLocked = true
        world.flow.returned()
        await world.turns()
        XCTAssertNil(world.flow.shown)
        XCTAssertNotNil(world.own.bytes)
        XCTAssertFalse(world.shared.isEmpty, "a locked record is no missing one")
        world.own.isLocked = false
        world.flow.returned()
        XCTAssertEqual(world.log, ["record with answer", "erase"])
        let answer = try await world.asked("answer")
        XCTAssertEqual(answer.link.mac, World.mac)
        XCTAssertEqual(answer.fields["id"] as? String, "si-1")
        XCTAssertEqual(world.flow.shown?.mac, "Studio")
        XCTAssertTrue(world.sent.allSatisfy { $0.word != "open" })
        answer.say("sent", n: 4)
        await world.turns()
        nothingStored(world)
        try await world.asked("wait").say("signed_in", n: 5)
        await world.turns()
        shows(world, .signedIn, .of(.signedIn))
    }

    /// Between the record and the erase, too: the shared item is there still and is not taken a second time.
    func testEndedByIOSAfterTheAnswerIsRead() async throws {
        let world = try await inSafari()
        try answered(world)
        world.shared.erases = false
        await world.pass(0.5)
        let first = try await world.asked("answer").payload
        world.start()
        world.shared.erases = true
        world.flow.returned()
        shows(world, .sending, .of(.sent))
        XCTAssertEqual(world.log, ["erase"])
        XCTAssertTrue(world.shared.isEmpty)
        let again = try await world.asked("answer")
        XCTAssertEqual(again.payload, first)
        XCTAssertEqual(world.answers.count, 1)
    }

    func testEndedByIOSWithNoAnswerYet() async throws {
        let world = try await inSafari()
        world.start()
        world.flow.returned()
        shows(world, .question, .noExtension)
        XCTAssertEqual(world.flow.shown?.host, S.host)
        // The same question again is not a new one: its end stays.
        try await ask(world)
        await world.pass(179)
        XCTAssertEqual(world.flow.shown?.step, .question)
        await world.pass(1)
        shows(world, .over, .of(.timedOut))
        nothingStored(world)
    }

    /// A start with nothing of a sign-in, but for what an erase has left.
    func testAStartErasesWhatIsLeft() async throws {
        let world = World()
        try answered(world)
        world.flow.returned()
        await world.turns()
        nothingStored(world)
        XCTAssertNil(world.flow.shown)
        XCTAssertTrue(world.sent.isEmpty)
    }

    // MARK: its end

    func testOwnEndPassesInSafari() async throws {
        let world = try await inSafari()
        await world.pass(100)
        try await ask(world, n: 4)   // the same question: no new 180 s
        await world.pass(79.5)
        XCTAssertEqual(world.flow.shown?.step, .safari)
        world.shared.isLocked = true
        try answered(world)
        await world.pass(0.5)
        shows(world, .over, .of(.timedOut))
        XCTAssertNil(world.own.bytes)
        XCTAssertTrue(world.shared.isEmpty)
        world.shared.isLocked = false
        try answered(world)
        await world.pass(2)
        XCTAssertTrue(world.answers.isEmpty)
    }

    /// The answer comes in time, but the app sleeps until after the end. Also when iOS has ended the app.
    func testAnAnswerAfterTheEndIsErasedAndNotSent() async throws {
        for isNew in [false, true] {
            let world = try await inSafari()
            try answered(world)
            if isNew { world.start() }
            (world.now, world.date) = (world.now + .seconds(180), world.date + 180)
            world.flow.returned()
            await world.pass(3)
            nothingStored(world)
            XCTAssertTrue(world.answers.isEmpty)
            XCTAssertEqual(world.flow.shown?.text, isNew ? nil : .of(.timedOut))
        }
    }

    /// The clock of PasskeyEnd begins anew with the phone: the stored end seems to count again, and the date says that it is over. The other
    /// way round too, and a date before the arrival is over.
    func testEitherClockEndsIt() async throws {
        for (uptime, passed, isOver) in [(10.0, 600.0, true), (10, 180, true), (10, 179, false), (200, 10, true), (-5, 10, true), (10, -1, true), (10, 10, false)] {
            for hasAnswer in [false, true] {   // in the own record already
                let world = try await inSafari()
                let (now, date) = (world.now, world.date)
                try answered(world)
                if hasAnswer { await world.pass(0.5) }
                world.start()
                (world.now, world.date) = (now + .seconds(uptime), date + passed)
                world.flow.returned()
                await world.turns()
                XCTAssertEqual(world.answers.count, isOver ? 0 : 1, "\(uptime) \(passed) \(hasAnswer)")
                XCTAssertEqual(world.own.bytes == nil, isOver, "\(uptime) \(passed) \(hasAnswer)")
                XCTAssertTrue(world.shared.isEmpty)
                XCTAssertEqual(world.flow.shown == nil, isOver, "\(uptime) \(passed) \(hasAnswer)")
            }
        }
        // While the app runs: only the date is over.
        let world = try await inSafari()
        world.date += 600
        try answered(world)
        await world.pass(0.5)
        shows(world, .over, .of(.timedOut))
        XCTAssertTrue(world.answers.isEmpty)
    }

    /// Sign In is refused after the end even when no look came before it.
    func testSignInAfterTheEnd() async throws {
        let world = World()
        try await asked(world)
        world.now += .seconds(180)
        world.flow.signIn()
        shows(world, .over, .of(.timedOut))
        XCTAssertTrue(world.opened.isEmpty)
        nothingStored(world)
    }

    func testTheMacsSoonerEndCounts() async throws {
        let world = World()
        _ = world.flow.open("si-1", try target(), mac: World.mac, macName: "Studio")
        try await world.asked("open").say("page", n: 2)
        try await ask(world, ["until": 1_800_000_030])
        await world.pass(29)
        XCTAssertEqual(world.flow.shown?.step, .question)
        await world.pass(1)
        shows(world, .over, .of(.timedOut))
    }

    // MARK: the answer

    func testReplyLostTheSameBytesAgain() async throws {
        let world = try await inSafari()
        try answered(world)
        await world.pass(0.5)
        let first = try await world.asked("answer")
        first.fail()
        await world.turns()
        shows(world, .sending, .noReply)
        XCTAssertNotNil(world.own.bytes)
        await world.pass(2)
        let second = try await world.asked("answer")
        XCTAssertEqual(second.payload, first.payload)
        XCTAssertFalse(second.link === first.link)
        second.say("sent", n: 4)
        await world.pass(5)
        XCTAssertEqual(world.answers.count, 2)
        nothingStored(world)
        // A late `wait` still brings the question that has its answer.
        try await ask(world, n: 3)
        shows(world, .waiting, .of(.sent))
    }

    /// The Mac has it, and `wait` says so before the answer is sent again.
    func testReplyLostAndTheWaitSaysSo() async throws {
        let world = try await inSafari()
        try answered(world)
        await world.pass(0.5)
        try await world.asked("answer").fail()
        try await world.asked("wait").say("sent", n: 4)
        await world.pass(5)
        shows(world, .waiting, .of(.sent))
        XCTAssertEqual(world.answers.count, 1)
        XCTAssertEqual(world.shared.told, [S.q])
        nothingStored(world)
    }

    func testGoneAfterResend() async throws {
        let world = try await inSafari()
        try answered(world)
        await world.pass(0.5)
        try await world.asked("answer").fail()
        await world.pass(2)
        try await world.asked("answer").refuse("gone")
        await world.pass(3)
        XCTAssertEqual(world.answers.count, 2)
        nothingStored(world)
        shows(world, .waiting, .of(.onItsWay))
        try await world.asked("wait").refuse("gone")
        await world.turns()
        shows(world, .over, .of(.over))
    }

    func testTheEndPassesWhileItIsSentAgain() async throws {
        let world = try await inSafari()
        try answered(world)
        await world.pass(0.5)
        world.isReachable = false
        try await world.asked("answer").fail()
        await world.pass(179)
        XCTAssertNotNil(world.own.bytes)
        await world.pass(1)
        nothingStored(world)
        XCTAssertEqual(world.flow.shown?.step, .waiting)
        world.isReachable = true
        await world.pass(5)
        XCTAssertEqual(world.answers.count, 1)
    }

    /// The time runs out while the app still connects.
    func testTheEndPassesWhileItConnects() async throws {
        let world = try await inSafari()
        world.holdsConnect = true
        try answered(world)
        await world.pass(0.5)
        XCTAssertEqual(world.flow.shown?.step, .sending)
        world.now += .seconds(180)
        await world.connects()
        XCTAssertTrue(world.answers.isEmpty)
    }

    func testAnAnswerTheMacRefuses() async throws {
        let world = try await inSafari()
        try answered(world)
        await world.pass(0.5)
        try await world.asked("answer").refuse("bad_request", why: "challenge")
        await world.pass(3)
        shows(world, .over, .of(.answerRefused))
        XCTAssertEqual(world.answers.count, 1)
        nothingStored(world)
    }

    func testAnAnswerThatDoesNotFitIsNotSent() async throws {
        let world = try await inSafari()
        world.shared.left = .found(.answer(q: S.q, try signed(challenge: S.bytes(32, 2))))
        world.shared.erases = false
        await world.pass(0.5)
        let reads = world.shared.reads
        await world.pass(2)
        XCTAssertEqual(world.shared.reads, reads, "what did not fit is not read again")
        shows(world, .question, .of(.answerDoesNotFit))
        XCTAssertTrue(world.answers.isEmpty)
        XCTAssertNil(world.own.bytes)
        world.shared.erases = true
        world.flow.signIn()
        XCTAssertEqual(world.opened.count, 2)
        try answered(world)
        await world.pass(0.5)
        _ = try await world.asked("answer")
    }

    func testAClosedSheetLeavesRoomForTheAnswer() async throws {
        let world = try await inSafari()
        world.shared.left = .found(.ran)
        await world.pass(1)
        shows(world, .safari, .of(.question))
        world.shared.left = .found(.noAnswer)
        await world.pass(0.5)
        shows(world, .question, .noAnswer)
        XCTAssertNotNil(world.own.bytes)
        XCTAssertNotNil(world.shared.ask)
        try answered(world)   // by the button in Safari
        await world.pass(0.5)
        _ = try await world.asked("answer")
        shows(world, .sending, .of(.sent))
    }

    func testBackFromSafariWithNothing() async throws {
        let world = try await inSafari()
        world.flow.returned()
        shows(world, .question, .noExtension)
        world.flow.signIn()
        XCTAssertEqual(world.opened.count, 2)
        world.shared.left = .found(.ran)
        world.flow.returned()
        shows(world, .question, .noAnswer)
        // The answer is there when the person taps once more: Safari stays closed.
        try answered(world)
        world.flow.signIn()
        XCTAssertEqual(world.opened.count, 2)
        _ = try await world.asked("answer")
    }

    // MARK: the page

    func testANewQuestionWhileTheOldOneIsInSafari() async throws {
        let world = try await inSafari()
        try await ask(world, n: 4, ["q": Self.q2])
        shows(world, .question, .of(.question))
        nothingStored(world)
        try answered(world)   // the old one, late
        await world.pass(1)
        XCTAssertTrue(world.answers.isEmpty)
        world.flow.signIn()
        XCTAssertEqual(world.shared.ask?.q, Self.q2)
        try answered(world)
        await world.pass(1)
        XCTAssertTrue(world.answers.isEmpty, "the answer names the old question")
        try answered(world, q: Self.q2)
        await world.pass(0.5)
        let answer = try await world.asked("answer")
        XCTAssertEqual(answer.fields["q"] as? String, Self.q2)
    }

    func testANewQuestionWhileTheOldAnswerIsSent() async throws {
        let world = try await inSafari()
        try answered(world)
        await world.pass(0.5)
        let old = try await world.asked("answer")
        try await ask(world, n: 5, ["q": Self.q2])
        shows(world, .question, .of(.question))
        nothingStored(world)
        old.say("sent", n: 4)
        await world.pass(3)
        shows(world, .question, .of(.question))
        XCTAssertEqual(world.answers.count, 1)
    }

    /// The question is withdrawn while the answer waits for a connection.
    func testThePageStopsAsking() async throws {
        let world = try await inSafari()
        world.holdsConnect = true
        try answered(world)
        await world.pass(0.5)
        try await world.asked("wait").say("page", n: 4)
        await world.turns()
        shows(world, .waiting, .of(.onItsWay))
        nothingStored(world)
        await world.connects()
        XCTAssertTrue(world.answers.isEmpty)
        XCTAssertTrue(world.shared.told.isEmpty)
        try await ask(world, n: 5, ["q": Self.q2])
        shows(world, .question, .of(.question))
    }

    func testAQuestionThatIsNotAllowed() async throws {
        for (change, host, text, why, shownHost) in [
            ([:], "evil.example", SignInText.notInTarget, "not_a_site", "evil.example"), ([:], "shop.example", .hostNotKnown, "not_a_site", "shop.example"),
            (["uv": "preferred"], S.host, .questionDoesNotFit, nil, S.host), (["q": "x"], S.host, .questionDoesNotFit, nil, S.host),
        ] as [([String: Any?], String, SignInText, String?, String)] {
            let world = World()
            _ = world.flow.open("si-1", try target(), mac: World.mac, macName: "Studio")
            try await world.asked("open").say("question", n: 2)   // a bare word is no question
            await world.turns()
            shows(world, .waiting, .of(.onItsWay))
            try await ask(world, change, host: host)
            shows(world, .over, .of(text))
            XCTAssertEqual(world.flow.shown?.host, shownHost)
            let no = try await world.asked("refuse")
            XCTAssertEqual(no.fields["why"] as? String, why)
            XCTAssertEqual(no.fields["q"] as? String, why == nil ? nil : S.q)
            world.flow.signIn()
            XCTAssertTrue(world.opened.isEmpty)
        }
        let world = World()
        _ = world.flow.open("si-1", try target(), mac: World.mac, macName: "Studio")
        try await world.asked("open").say("page", n: 2)
        try await world.asked("wait").say("question", n: 3)
        await world.turns()
        shows(world, .over, .of(.questionDoesNotFit))
    }

    // MARK: the keychain says no

    func testKeychainRefusesTheQuestion() async throws {
        for isOwn in [true, false] {
            let world = World()
            try await asked(world)
            if isOwn { world.own.takes = false } else { world.shared.takes = false }
            world.flow.signIn()
            shows(world, .question, .notStored)
            XCTAssertTrue(world.opened.isEmpty)
            nothingStored(world)
            (world.own.takes, world.shared.takes) = (true, true)
            world.flow.signIn()
            XCTAssertEqual(world.opened.count, 1)
        }
    }

    func testKeychainRefusesTheAnswerInTheRecord() async throws {
        let world = try await inSafari()
        world.own.takes = false
        try answered(world)
        await world.pass(3)
        XCTAssertTrue(world.answers.isEmpty)
        XCTAssertFalse(world.shared.isEmpty, "it stays where it is")
        world.own.takes = true
        await world.pass(0.5)
        XCTAssertEqual(world.answers.count, 1)
    }

    func testKeychainRefusesTheErase() async throws {
        let world = try await inSafari()
        world.shared.erases = false
        try answered(world)
        await world.pass(3)
        XCTAssertEqual(world.answers.count, 1)
        try await world.asked("answer").say("sent", n: 4)
        await world.pass(3)
        world.flow.returned()
        await world.pass(3)
        XCTAssertEqual(world.answers.count, 1)
        XCTAssertFalse(world.shared.isEmpty)
        // The next return of the app erases it, while the sign-in still runs, and so does the next start.
        world.shared.erases = true
        world.flow.returned()
        nothingStored(world)
        try answered(world)
        world.start()
        world.flow.returned()
        await world.turns()
        nothingStored(world)
        XCTAssertTrue(world.answers.isEmpty)
    }

    /// The extension gives the question and takes an answer as long as the item is there. So after each end of a question it is not read
    /// again, and every return erases it until that works.
    func testAnEndWhoseEraseFailed() async throws {
        let ends: [(String, (World) async throws -> Void)] = [
            ("refuse", { $0.flow.refuse(.short) }), ("no passkey", { $0.flow.hasNoPasskey() }), ("own end", { await $0.pass(180) }),
            ("the Mac's end", { try await $0.asked("wait").say("timed_out", n: 4) }), ("withdrawn", { try await $0.asked("wait").say("page", n: 4) }),
            ("a new question", { try await self.ask($0, n: 4, ["q": Self.q2]) }),
        ]
        for (name, end) in ends {
            let world = try await inSafari()
            world.shared.erases = false
            try await end(world)
            await world.turns()
            let reads = world.shared.reads
            try answered(world)
            await world.pass(3)
            world.flow.returned()
            await world.pass(3)
            XCTAssertEqual(world.shared.reads, reads, name)
            XCTAssertFalse(world.shared.isEmpty, name)
            world.shared.erases = true
            world.flow.returned()
            XCTAssertTrue(world.shared.isEmpty, name)
            await world.pass(3)
            XCTAssertTrue(world.answers.isEmpty, name)
        }
    }

    /// The shared item could not be erased when the answer was read: the next return does it while the answer still goes.
    func testAReturnErasesTheAnswerThatWasRead() async throws {
        let world = try await inSafari()
        world.shared.erases = false
        try answered(world)
        await world.pass(0.5)
        world.shared.erases = true
        world.flow.returned()
        XCTAssertTrue(world.shared.isEmpty)
        XCTAssertNotNil(world.own.bytes)
    }

    /// An own record that could not be erased does not bring back what was refused.
    func testARefusedSignInDoesNotComeBack() async throws {
        let world = try await inSafari()
        let bytes = world.own.bytes
        world.flow.refuse(.short)
        (world.own.bytes, world.shared.left) = (bytes, .found(.answer(q: S.q, try signed())))
        world.flow.returned()
        await world.pass(1)
        shows(world, .over, .of(.refused))
        nothingStored(world)
        XCTAssertTrue(world.answers.isEmpty)
    }

    // MARK: whose key

    func testTwoMacsAtOnce() async throws {
        let world = try await inSafari()
        XCTAssertFalse(world.flow.open("si-2", try target(), mac: World.other, macName: "Laptop"))
        XCTAssertEqual(world.flow.shown?.mac, "Studio")
        try answered(world)
        await world.pass(0.5)
        let answer = try await world.asked("answer")
        XCTAssertEqual(answer.link.mac, World.mac)
        answer.say("signed_in", n: 5)
        await world.turns()
        XCTAssertTrue(world.flow.open("si-2", try target(), mac: World.other, macName: "Laptop"))
        let open = try await world.asked("open")
        XCTAssertEqual(open.link.mac, World.other)
        XCTAssertEqual(open.fields["id"] as? String, "si-2")
        XCTAssertTrue(world.sent.allSatisfy { $0.link.mac == World.mac || $0.fields["id"] as? String == "si-2" })
    }

    func testTheKeyIsNoLongerConfirmedInTheMiddle() async throws {
        for key in [SignInMacKey.notConfirmed, .confirmed(World.other)] {
            let world = try await inSafari()
            world.key = key
            try answered(world)
            await world.pass(3)
            shows(world, .over, .of(.otherKey))
            XCTAssertTrue(world.answers.isEmpty)
            nothingStored(world)
            // Neither does a "no" go there.
            let count = world.sent.count
            _ = world.flow.open("si-1", try target(), mac: World.mac, macName: "Studio")
            world.flow.refuse(.short)
            await world.pass(3)
            XCTAssertEqual(world.sent.count, count)
        }
        // Not known for a moment: nothing goes, and nothing is lost.
        let world = try await inSafari()
        world.key = .unreadable
        try answered(world)
        await world.pass(3)
        XCTAssertTrue(world.answers.isEmpty)
        XCTAssertNotNil(world.own.bytes)
        world.key = nil
        await world.pass(2)
        XCTAssertEqual(world.answers.count, 1)
    }

    /// A question that came over a connection whose key lost its yes meanwhile is not shown.
    func testTheKeyIsLookedAtAgainWithTheReply() async throws {
        let world = World()
        _ = world.flow.open("si-1", try target(), mac: World.mac, macName: "Studio")
        try await world.asked("open").say("page", n: 2)
        let wait = try await world.asked("wait")
        world.key = .notConfirmed
        var steps: [SignInShown.Step?] = []
        let watching = world.flow.$shown.sink { steps.append($0?.step) }
        wait.say("question", n: 3, ["question": S.question()])
        await world.turns()
        watching.cancel()
        shows(world, .over, .of(.otherKey))
        XCTAssertFalse(steps.contains(.question))
    }

    // MARK: the person says no

    func testRefuseWhileTheAnswerIsUnderWay() async throws {
        let world = try await inSafari()
        try answered(world)
        await world.pass(0.5)
        let answer = try await world.asked("answer")
        world.flow.refuse(.day)
        shows(world, .over, .of(.refused))
        nothingStored(world)
        XCTAssertFalse(world.open.contains { $0 === answer })
        let no = try await world.asked("refuse")
        XCTAssertEqual(no.fields["quiet"] as? String, "day")
        no.say("refused", n: 6)
        await world.pass(5)
        XCTAssertEqual(world.answers.count, 1)
        XCTAssertEqual(world.sent.filter { $0.word == "refuse" }.count, 1)
        shows(world, .over, .of(.refused))
        XCTAssertTrue(world.open.isEmpty)
    }

    func testRefuseWhileTheAnswerStillConnects() async throws {
        let world = try await inSafari()
        world.holdsConnect = true
        try answered(world)
        await world.pass(0.5)
        world.flow.refuse(.short)
        await world.connects()
        XCTAssertTrue(world.answers.isEmpty)
        _ = try await world.asked("refuse")
    }

    func testRefuseThatComesTooLate() async throws {
        let world = try await inSafari()
        world.flow.refuse(.short)
        try await world.asked("refuse").say("signed_in", n: 6)
        await world.turns()
        shows(world, .signedIn, .of(.signedIn))
    }

    /// It is tried a few times, and a new sign-in does not wait for it.
    func testRefuseWithNoWayToTheMac() async throws {
        let world = try await inSafari()
        world.isReachable = false
        world.flow.refuse(.short)
        await world.pass(3)
        XCTAssertTrue(world.flow.open("si-1", try target(), mac: World.mac, macName: "Studio"))
        world.isReachable = true
        await world.pass(1)
        try await world.asked("refuse").say("signed_in", n: 6)
        await world.turns()
        XCTAssertEqual(world.flow.shown?.step, .waiting, "the reply belongs to the one before")

        let far = try await inSafari()
        far.isReachable = false
        far.flow.refuse(.short)
        await far.pass(20)
        far.isReachable = true
        await far.pass(5)
        XCTAssertTrue(far.sent.allSatisfy { $0.word != "refuse" })
    }

    func testNoPasskeyHere() async throws {
        let world = try await inSafari()
        world.flow.hasNoPasskey()
        shows(world, .over, .of(.noPasskey))
        nothingStored(world)
        let no = try await world.asked("refuse")
        XCTAssertEqual(no.fields["why"] as? String, "no_passkey")
        XCTAssertEqual(no.fields["q"] as? String, S.q)
        world.flow.hasNoPasskey()
        world.flow.refuse(.short)
        await world.turns()
        XCTAssertEqual(world.sent.filter { $0.word == "refuse" }.count, 1)
    }

    /// The app still connects when the person says no: the Mac opens no page any more.
    func testStopBeforeTheMacHasOurOpen() async throws {
        let world = World()
        world.holdsConnect = true
        _ = world.flow.open("si-1", try target(), mac: World.mac, macName: "Studio")
        await world.turns()
        world.flow.refuse(.short)
        await world.connects()
        XCTAssertEqual(world.sent.map(\.word), ["refuse"])
    }

    /// The reply is there already, but not read yet, when the person says no.
    func testAReplyThatCrossesARefuse() async throws {
        let world = World()
        try await asked(world)
        try await world.asked("wait").say("question", n: 4, ["question": S.question(["q": Self.q2])])
        world.flow.refuse(.short)
        await world.turns()
        shows(world, .over, .of(.refused))

        let wait = try await inSafari()
        try await wait.asked("wait").refuse("off")
        wait.flow.refuse(.short)
        await wait.turns()
        shows(wait, .over, .of(.refused))

        let sending = try await inSafari()
        try answered(sending)
        await sending.pass(0.5)
        try await sending.asked("answer").refuse("off")
        sending.flow.refuse(.short)
        await sending.turns()
        shows(sending, .over, .of(.refused))
    }

    func testNoPasskeyIsNotSaidOnceThereIsAnAnswer() async throws {
        let world = try await inSafari()
        try answered(world)
        await world.pass(0.5)
        world.flow.hasNoPasskey()
        await world.turns()
        shows(world, .sending, .of(.sent))
        XCTAssertTrue(world.sent.allSatisfy { $0.word != "refuse" })
    }


    // MARK: nothing is written out

    func testPrintingShowsSizesOnly() async throws {
        let world = try await inSafari()
        try answered(world)
        await world.pass(0.5)
        guard case .found(let record) = world.own.read(), let shown = world.flow.shown else { return XCTFail("nothing there") }
        for value in [record, shown] as [Any] {
            var text = "\(value) " + String(reflecting: value)
            dump(value, to: &text)
            for secret in ["si-1", S.q, "shop", "work-vault", "Studio", World.mac] { XCTAssertFalse(text.contains(secret), secret) }
        }
    }
}
