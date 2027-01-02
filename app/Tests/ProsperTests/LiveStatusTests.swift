import XCTest
@testable import Prosper
#if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
import ActivityKit
#endif

/// Live status by push (contract v1): the content-state the Worker pushes, the token
/// requests the phone sends it, the install id, and where a tapped alert lands.
final class LiveStatusTests: XCTestCase {

    private func decode(_ json: String) throws -> SessionsStatus {
        try JSONDecoder().decode(SessionsStatus.self, from: Data(json.utf8))
    }

    // MARK: content-state

    func testDecodesTheFullContractExample() throws {
        let s = try decode(#"{"v":1,"online":true,"counts":{"blocked":1,"working":2,"idle":3,"done":0},"sessions":[{"name":"a","alias":"Fix it","state":"blocked","agents":2}],"more":0}"#)
        XCTAssertEqual(s, SessionsStatus(v: 1, online: true,
                                         counts: .init(blocked: 1, working: 2, idle: 3, done: 0),
                                         sessions: [.init(name: "a", alias: "Fix it", state: .blocked, agents: 2)],
                                         more: 0))
        XCTAssertEqual(s.sessions[0].title, "Fix it")
    }

    /// No alias, no agents, missing counts: still a card, never a failed update.
    func testDecodesAMinimalState() throws {
        let s = try decode(#"{"v":1,"online":false,"counts":{},"sessions":[{"name":"b","state":"working"}],"more":4}"#)
        XCTAssertFalse(s.online)
        XCTAssertEqual(s.counts, .init())
        XCTAssertEqual(s.sessions, [.init(name: "b", alias: nil, state: .working, agents: nil)])
        XCTAssertEqual(s.sessions[0].title, "b")
        XCTAssertEqual(s.more, 4)
    }

    func testUnknownStateReadsAsIdle() throws {
        let s = try decode(#"{"v":1,"online":true,"counts":{"idle":1},"sessions":[{"name":"c","state":"compacting"}],"more":0}"#)
        XCTAssertEqual(s.sessions[0].state, .idle)
    }

    /// A newer Worker adds keys and bumps `v`; this build keeps reading what it knows.
    func testUnknownKeysAndANewerVersionDecode() throws {
        let s = try decode(#"{"v":2,"online":true,"extra":{"x":1},"counts":{"working":1,"paused":5},"sessions":[{"name":"d","state":"working","agents":1,"color":"red"}],"more":0,"since":123}"#)
        XCTAssertEqual(s.v, 2)
        XCTAssertEqual(s.counts.working, 1)
        XCTAssertEqual(s.sessions[0].agents, 1)
    }

    /// A wrong type reads as missing instead of failing the push: the card keeps updating.
    func testWrongTypesReadAsMissing() throws {
        let s = try decode(#"{"v":"1","online":"yes","counts":{"blocked":"2","working":1},"sessions":[{"name":"e","alias":7,"state":3,"agents":"2"}],"more":"2"}"#)
        XCTAssertEqual(s, SessionsStatus(counts: .init(working: 1),
                                         sessions: [.init(name: "e", alias: nil, state: .idle, agents: nil)]))
        XCTAssertEqual(try decode(#"{"counts":{"idle":1},"sessions":[{"state":"idle"}]}"#).sessions, [], "no name, no rows")
    }

    /// What ActivityKit encodes for a local activity decodes back to the same state.
    func testRoundTrips() throws {
        let s = SessionsStatus(counts: .init(blocked: 1), sessions: [.init(name: "a", alias: nil, state: .blocked, agents: nil)])
        XCTAssertEqual(try JSONDecoder().decode(SessionsStatus.self, from: JSONEncoder().encode(s)), s)
    }

    // MARK: card text

    private let busy = SessionsStatus(
        counts: .init(blocked: 1, working: 2, idle: 3, done: 0),
        sessions: (1...6).map { .init(name: "s\($0)", alias: nil, state: $0 == 1 ? .blocked : .working, agents: nil) },
        more: 4)

    func testLiveCardShowsCountsAndTopSessions() {
        let card = SessionsCard(status: busy, isStale: false)
        XCTAssertEqual(card.headline, "1 needs input · 2 working · 3 idle")
        XCTAssertEqual(card.lead, .blocked)
        XCTAssertEqual(card.compactText, "1")
        let top = card.rows(limit: 3)
        XCTAssertEqual(top.sessions.map(\.name), ["s1", "s2", "s3"])
        XCTAssertEqual(top.more, 7, "3 pushed but not shown + 4 the Worker left out")
        XCTAssertEqual(SessionsCard.detail(.init(name: "x", alias: nil, state: .working, agents: 2)), "Working · +2 agents")
        XCTAssertEqual(card.compactLabel, "1 session needs input")
        XCTAssertEqual(SessionsStatus.Session(name: "x", alias: "", state: .idle).title, "x", "an empty alias is no alias")
    }

    /// With nothing blocked, the island leads with working, then idle.
    func testLeadFallsToWorkingThenIdle() {
        let working = SessionsCard(status: SessionsStatus(counts: .init(working: 2, idle: 3)), isStale: false)
        XCTAssertEqual(working.lead, .working)
        XCTAssertEqual(working.compactText, "2")
        XCTAssertEqual(working.compactLabel, "2 sessions working")
        let idle = SessionsCard(status: SessionsStatus(counts: .init(idle: 3, done: 1)), isStale: false)
        XCTAssertEqual(idle.lead, .idle)
        XCTAssertEqual(idle.compactText, "3")
        XCTAssertEqual(SessionsCard(status: SessionsStatus(counts: .init(blocked: 3)), isStale: false).compactLabel,
                       "3 sessions need input")
    }

    func testNegativeMoreCountsAsNone() {
        let s = SessionsStatus(sessions: [.init(name: "a", alias: nil, state: .idle)], more: -3)
        XCTAssertEqual(SessionsCard(status: s, isStale: false).rows(limit: 3).more, 0)
    }

    /// Past the stale date: no session state at all, only "status unavailable".
    func testStaleCardShowsNoStates() {
        let card = SessionsCard(status: busy, isStale: true)
        XCTAssertEqual(card.headline, "status unavailable")
        XCTAssertNil(card.lead)
        XCTAssertTrue(card.rows(limit: 3).sessions.isEmpty)
        XCTAssertEqual(card.rows(limit: 3).more, 0)
        XCTAssertEqual(card.compactText, "–")
        XCTAssertEqual(card.compactLabel, "status unavailable")
        XCTAssertEqual(card.symbol, "questionmark.circle")
    }

    func testOfflineCardSaysSoAndShowsNoStates() {
        var s = busy
        s.online = false
        let card = SessionsCard(status: s, isStale: false)
        XCTAssertEqual(card.headline, "Mac offline")
        XCTAssertEqual(card.compactText, "offline")
        XCTAssertTrue(card.rows(limit: 3).sessions.isEmpty)
    }

    /// The Worker's last push before it ends the card: offline, nothing listed, all zero.
    func testFinalOfflinePayload() throws {
        let s = try decode(#"{"v":1,"online":false,"counts":{"blocked":0,"working":0,"idle":0,"done":0},"sessions":[],"more":0}"#)
        XCTAssertEqual(s, SessionsStatus(online: false))
        let card = SessionsCard(status: s, isStale: false)
        XCTAssertEqual(card.headline, "Mac offline")
        XCTAssertEqual(card.compactText, "offline")
        XCTAssertNil(card.lead)
        XCTAssertTrue(card.rows(limit: 3).sessions.isEmpty)
        XCTAssertEqual(card.rows(limit: 3).more, 0)
    }

    func testEmptyCard() {
        XCTAssertEqual(SessionsCard(status: SessionsStatus(), isStale: false).headline, "no sessions")
    }

    // MARK: token requests

    private final class Recorder: @unchecked Sendable {
        var requests: [URLRequest] = []
        var codes: [Int] = []
        func send(_ r: URLRequest) async throws -> Int {
            requests.append(r)
            return codes.isEmpty ? 204 : codes.removeFirst()
        }
        func body(_ i: Int = 0) -> [String: String] {
            (try? JSONSerialization.jsonObject(with: requests[i].httpBody ?? Data())) as? [String: String] ?? [:]
        }
    }

    private let tok = String(repeating: "0a", count: 16)

    private func client(_ rec: Recorder, env: String = "sandbox") -> PushTokens {
        var c = PushTokens(base: URL(string: "https://worker.test")!, session: "bearer-1", deviceId: "dev-12345678", env: env)
        c.send = rec.send
        c.retryDelays = [0, 0, 0]
        c.mode = .live
        return c
    }

    func testAlertTokenBody() async {
        let rec = Recorder()
        let ok = await client(rec).post(.alert, token: tok)
        XCTAssertTrue(ok)
        let r = rec.requests[0]
        XCTAssertEqual(r.httpMethod, "POST")
        XCTAssertEqual(r.url?.absoluteString, "https://worker.test/push/tokens")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Bearer bearer-1")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(rec.body(), ["device_id": "dev-12345678", "kind": "alert", "token": tok, "env": "sandbox", "mode": "live"])
    }

    func testPushToStartTokenBody() async {
        let rec = Recorder()
        await client(rec, env: "production").post(.laStart, token: tok)
        XCTAssertEqual(rec.body(), ["device_id": "dev-12345678", "kind": "la_start", "token": tok, "env": "production", "mode": "live"])
    }

    func testActivityUpdateTokenBody() async {
        let rec = Recorder()
        await client(rec).post(.laUpdate, token: tok, activityId: "act-1", macId: "mac-hex")
        XCTAssertEqual(rec.body(), ["device_id": "dev-12345678", "kind": "la_update", "token": tok, "env": "sandbox", "mode": "live",
                                    "activity_id": "act-1", "mac_id": "mac-hex"])
    }

    /// The Worker refuses activity_id or mac_id on alert and la_start: the keys are left
    /// out entirely, even when a caller passes them.
    func testAlertAndPushToStartCarryNoActivityKeys() async {
        let rec = Recorder()
        let c = client(rec)
        await c.post(.alert, token: tok, activityId: "act-1", macId: "mac-hex")
        await c.post(.laStart, token: tok, activityId: "act-1", macId: "mac-hex")
        for i in 0..<2 {
            XCTAssertNil(rec.body(i)["activity_id"])
            XCTAssertNil(rec.body(i)["mac_id"])
        }
    }

    /// What the Worker would answer 400 to never leaves the phone.
    func testInvalidValuesAreNotSent() async {
        let rec = Recorder()
        let c = client(rec)
        let refused = [
            await c.post(.alert, token: "abcd"),                       // too short
            await c.post(.alert, token: String(repeating: "AB", count: 16)),  // uppercase
            await c.post(.alert, token: String(repeating: "a", count: 513)),
            await c.post(.laUpdate, token: tok, activityId: "act-1"),  // no mac_id
            await c.post(.laUpdate, token: tok, macId: "m"),            // no activity_id
            await c.post(.laUpdate, token: tok, activityId: "act-1", macId: ""),
            await c.post(.laUpdate, token: tok, activityId: "has space", macId: "m"),
            await c.delete(.laUpdate, activityId: ""),
        ]
        XCTAssertEqual(refused, Array(repeating: false, count: refused.count))
        XCTAssertTrue(rec.requests.isEmpty)
        XCTAssertTrue(PushTokens.isValidActivityId(UUID().uuidString))
        XCTAssertTrue(PushTokens.isValidActivityId("a.b_c:d-1"))
        XCTAssertFalse(PushTokens.isValidActivityId(String(repeating: "a", count: 129)))
    }

    /// The Worker already dropped the row: fine, nothing to retry.
    func testDeleteOf404IsNotRetried() async {
        let rec = Recorder()
        rec.codes = [404]
        await client(rec).delete(.laUpdate, activityId: "act-1")
        XCTAssertEqual(rec.requests.count, 1)
    }

    func testDeleteBodies() async {
        let rec = Recorder()
        let c = client(rec)
        await c.delete()
        await c.delete(.laUpdate, activityId: "act-1")
        XCTAssertEqual(rec.requests.map(\.httpMethod), ["DELETE", "DELETE"])
        XCTAssertEqual(rec.body(0), ["device_id": "dev-12345678"], "no kind: every token of this device")
        XCTAssertEqual(rec.body(1), ["device_id": "dev-12345678", "kind": "la_update", "activity_id": "act-1"])
    }

    /// #3738: "why" as given, and only for one card's DELETE; without a reason the body is as before.
    func testDeleteSaysWhyOnlyForOneCard() async {
        let rec = Recorder()
        let c = client(rec)
        await c.delete(.laUpdate, activityId: "act-1", why: .ended)
        await c.delete(.laUpdate, activityId: "act-1", why: .dismissed)
        await c.delete(.laUpdate, activityId: "act-1")
        await c.delete(.laUpdate, why: .ended)
        await c.delete(.alert, activityId: "act-1", why: .ended)
        await c.delete(activityId: "act-1", why: .ended)
        let card = ["device_id": "dev-12345678", "kind": "la_update", "activity_id": "act-1"]
        XCTAssertEqual(rec.body(0), card.merging(["why": "ended"]) { $1 })
        XCTAssertEqual(rec.body(1), card.merging(["why": "dismissed"]) { $1 })
        XCTAssertEqual(String(decoding: rec.requests[2].httpBody ?? Data(), as: UTF8.self),
                       #"{"activity_id":"act-1","device_id":"dev-12345678","kind":"la_update"}"#, "no reason: byte for byte as before")
        XCTAssertNil(rec.body(3)["why"], "no activity id")
        XCTAssertNil(rec.body(4)["why"], "another kind")
        XCTAssertNil(rec.body(5)["why"], "no kind")
    }

    /// Sign-out waits on the DELETE, so a dead connection must give up in seconds.
    func testRequestsTimeOutQuickly() async {
        let rec = Recorder()
        let c = client(rec)
        await c.post(.alert, token: tok)
        await c.delete()
        XCTAssertEqual(rec.requests.map(\.timeoutInterval), [10, 10])
        XCTAssertEqual(rec.requests.map(\.httpMethod), ["POST", "DELETE"])
        XCTAssertEqual(rec.requests.map { $0.url?.path }, ["/push/tokens", "/push/tokens"])
    }

    /// A rotated-away card is stale; alert and la_start never are.
    func testStaleActivities() {
        var cache = PushTokenCache()
        cache.remember(.init(kind: .alert, token: tok))
        cache.remember(.init(kind: .laStart, token: tok))
        cache.remember(.init(kind: .laUpdate, token: tok, activityId: "act-1", macId: "mac-a"))
        cache.remember(.init(kind: .laUpdate, token: tok, activityId: "act-2", macId: "mac-a"))
        XCTAssertEqual(cache.stale(live: ["act-2"]), ["act-1"])
        XCTAssertEqual(cache.stale(live: ["act-1", "act-2"]), [])
        XCTAssertEqual(Set(cache.stale(live: [])), ["act-1", "act-2"])
    }

    /// What a foreground re-posts: the last token per key, each once, with its own body;
    /// nothing once cleared (turnOff and sign-out), and not an ended activity's.
    func testForegroundRepostSet() async {
        var cache = PushTokenCache()
        let older = String(repeating: "11", count: 16)
        cache.remember(.init(kind: .alert, token: older))
        cache.remember(.init(kind: .alert, token: tok))              // rotation replaces
        cache.remember(.init(kind: .laStart, token: tok))
        cache.remember(.init(kind: .laUpdate, token: tok, activityId: "act-1", macId: "mac-a"))
        cache.remember(.init(kind: .laUpdate, token: tok, activityId: "act-2", macId: "mac-b"))
        cache.forget(activityId: "act-2")                            // ended

        let rec = Recorder()
        await cache.repost(client(rec))
        let bodies = rec.requests.indices.map { rec.body($0) }.sorted { ($0["kind"] ?? "") < ($1["kind"] ?? "") }
        XCTAssertEqual(rec.requests.map(\.httpMethod), ["POST", "POST", "POST"])
        XCTAssertEqual(bodies, [
            ["device_id": "dev-12345678", "kind": "alert", "token": tok, "env": "sandbox", "mode": "live"],
            ["device_id": "dev-12345678", "kind": "la_start", "token": tok, "env": "sandbox", "mode": "live"],
            ["device_id": "dev-12345678", "kind": "la_update", "token": tok, "env": "sandbox", "mode": "live",
             "activity_id": "act-1", "mac_id": "mac-a"],
        ])

        cache.clear()
        let after = Recorder()
        await cache.repost(client(after))
        XCTAssertTrue(after.requests.isEmpty)
    }

    /// A 5xx is retried, a 4xx is an answer.
    func testRetriesServerErrorsOnly() async {
        let rec = Recorder()
        rec.codes = [503, 204]
        let retried = await client(rec).post(.alert, token: tok)
        XCTAssertTrue(retried)
        XCTAssertEqual(rec.requests.count, 2)

        let rec2 = Recorder()
        rec2.codes = [403]
        let refused = await client(rec2).post(.laUpdate, token: tok, activityId: "x", macId: "m")
        XCTAssertFalse(refused)
        XCTAssertEqual(rec2.requests.count, 1)
    }

    // MARK: the switch and the tokens

    /// A send that can hold one request until released, to have a repost in flight. `rows`
    /// is the fake Worker's table, changed when a request commits, after any hold.
    private final class Gate: @unchecked Sendable {
        var requests: [URLRequest] = []
        var rows: Set<String> = []
        var holdNext = false
        var status = 204   // the Worker's answer
        private var held: CheckedContinuation<Void, Never>?
        var holding: Bool { held != nil }
        func send(_ r: URLRequest) async throws -> Int {
            requests.append(r)
            if holdNext {
                holdNext = false
                await withCheckedContinuation { held = $0 }
            }
            let b = (try? JSONSerialization.jsonObject(with: r.httpBody ?? Data())) as? [String: String] ?? [:]
            if r.httpMethod == "POST" { rows.insert(b["kind"]! + (b["activity_id"] ?? "")) }
            else if b["kind"] == nil { rows = [] }
            return status
        }
        func release() { held?.resume(); held = nil }
        func waitHeld() async {
            for _ in 0..<500 where !holding { try? await Task.sleep(nanoseconds: 2_000_000) }
        }
        var methods: [String?] { requests.map(\.httpMethod) }
        var deletes: [[String: String]] {
            requests.filter { $0.httpMethod == "DELETE" }.map {
                (try? JSONSerialization.jsonObject(with: $0.httpBody ?? Data())) as? [String: String] ?? [:]
            }
        }
    }

    @MainActor
    private func liveStatus(_ gate: Gate, on: Bool = true, notifications: Bool = true,
                            defaults: UserDefaults? = nil, live: Set<String> = []) -> LiveStatus {
        let d = defaults ?? UserDefaults(suiteName: "LiveStatusTests-\(UUID())")!
        d.set(on, forKey: LiveStatus.enabledKey)
        let ls = LiveStatus(defaults: d, client: {
            var c = PushTokens(base: URL(string: "https://worker.test")!, session: "b", deviceId: "dev-12345678", env: "sandbox")
            c.send = gate.send
            c.retryDelays = [0]
            return c
        }, notificationsAllowed: { notifications }, requestAuthorization: { true })
        ls.modeNow = { .live }
        ls.modeDebounce = .milliseconds(10)
        ls.liveActivities = { live }
        return ls
    }

    private func suite() -> UserDefaults { UserDefaults(suiteName: "LiveStatusTests-\(UUID())")! }

    /// #1504: a card dismissed while the app was killed: the next cold launch reads the stored
    /// token, DELETEs it once and stores an empty cache; a second check sends nothing more.
    @MainActor
    func testColdLaunchDeletesADismissedCardOnce() async {
        let d = suite(), gate = Gate()
        await liveStatus(gate, defaults: d, live: ["act-1"]).post(.laUpdate, token: tok, activityId: "act-1", macId: "mac-a")
        let ls = liveStatus(gate, defaults: d)
        XCTAssertEqual(ls.cache.entries.count, 1, "read back at init")
        await ls.launch()?.value
        XCTAssertEqual(gate.methods, ["POST", "DELETE"], "launch alone sends it")
        XCTAssertTrue(ls.cache.entries.isEmpty)
        XCTAssertTrue(liveStatus(gate, defaults: d).cache.entries.isEmpty, "the stored cache is empty too")
        await ls.dropStale()
        await ls.foreground()
        XCTAssertEqual(gate.methods, ["POST", "DELETE"], "a second check sends nothing")
    }

    /// #1504: a stored card still up is kept and sends nothing at launch.
    @MainActor
    func testColdLaunchKeepsACardStillUp() async {
        let d = suite(), gate = Gate()
        await liveStatus(gate, defaults: d).post(.laUpdate, token: tok, activityId: "act-1", macId: "mac-a")
        let ls = liveStatus(gate, defaults: d, live: ["act-1"])
        await ls.launch()?.value
        XCTAssertEqual(gate.methods, ["POST"])
        XCTAssertEqual(liveStatus(gate, defaults: d).cache.entries.values.compactMap(\.activityId), ["act-1"])
    }

    /// #1504: unreadable stored data is an empty cache, never a crash.
    @MainActor
    func testCorruptStoredCacheLoadsEmpty() {
        let d = suite(), gate = Gate()
        for bad in [Data("not json".utf8), Data(#"[{"kind":"nope","token":"x"}]"#.utf8), Data(#"{"a":1}"#.utf8)] {
            d.set(bad, forKey: LiveStatus.cacheKey)
            XCTAssertTrue(liveStatus(gate, defaults: d).cache.entries.isEmpty)
        }
        d.set("a string", forKey: LiveStatus.cacheKey)
        XCTAssertTrue(liveStatus(gate, defaults: d).cache.entries.isEmpty)
    }

    /// #1504: the la_update entries survive a relaunch as they were; alert and la_start aren't stored.
    @MainActor
    func testCacheRoundTripsThroughDefaults() async {
        let d = suite(), gate = Gate()
        let ls = liveStatus(gate, defaults: d)
        await ls.post(.alert, token: tok)
        await ls.post(.laStart, token: tok)
        await ls.post(.laUpdate, token: tok, activityId: "act-1", macId: "mac-a")
        await ls.post(.laUpdate, token: tok, activityId: "act-2", macId: "mac-b")
        let rotated = String(repeating: "11", count: 16)
        await ls.post(.laUpdate, token: rotated, activityId: "act-2", macId: "mac-b")
        await ls.ended("act-1", why: .ended)
        XCTAssertEqual(Array(liveStatus(gate, defaults: d).cache.entries.values),
                       [.init(kind: .laUpdate, token: rotated, activityId: "act-2", macId: "mac-b")])
        await ls.turnOff()
        XCTAssertTrue(liveStatus(gate, defaults: d).cache.entries.isEmpty, "cleared with the switch")
    }

    @MainActor
    func testNoPostAndNothingCachedWithTheSwitchOff() async {
        let gate = Gate()
        let ls = liveStatus(gate, on: false)
        await ls.post(.alert, token: tok)
        XCTAssertTrue(gate.requests.isEmpty)
        XCTAssertTrue(ls.cache.entries.isEmpty)
    }

    /// The switch goes off mid-repost: its DELETE is the last request, no POST after it.
    @MainActor
    func testRepostStopsWhenTheSwitchGoesOff() async {
        let gate = Gate()
        let ls = liveStatus(gate)
        await ls.post(.alert, token: tok)
        await ls.post(.laStart, token: tok)
        gate.holdNext = true
        let fg = Task { await ls.foreground() }
        await gate.waitHeld()
        let off = Task { await ls.turnOff() }
        gate.release()
        await fg.value
        await off.value
        XCTAssertEqual(gate.methods, ["POST", "POST", "POST", "DELETE"])
    }

    /// A POST on the wire at switch-off commits before the DELETE, never after it (#577).
    @MainActor
    func testTurnOffWaitsOutAPostInFlight() async {
        await assertPostInFlightIsDeleted { await $0.turnOff() }
    }

    /// Sign-out goes the same way (#577).
    @MainActor
    func testSignOutWaitsOutAPostInFlight() async {
        await assertPostInFlightIsDeleted { await $0.signOut(session: "b", email: "a@b.test") }
    }

    @MainActor
    private func assertPostInFlightIsDeleted(_ off: @escaping @MainActor (LiveStatus) async -> Void,
                                             line: UInt = #line) async {
        let gate = Gate()
        let ls = liveStatus(gate)
        gate.holdNext = true
        let post = Task { await ls.post(.laUpdate, token: tok, activityId: "act-1", macId: "mac-a") }
        await gate.waitHeld()
        let done = Task { await off(ls) }
        // Without the wait the DELETE goes out now; give it the chance.
        for _ in 0..<100 where !gate.methods.contains("DELETE") { try? await Task.sleep(nanoseconds: 2_000_000) }
        gate.release()
        await post.value
        await done.value
        XCTAssertEqual(gate.methods, ["POST", "DELETE"], line: line)
        XCTAssertEqual(gate.rows, [], "no row outlives the switch", line: line)
    }

    /// The switch back on while turnOff's DELETE is in flight (#572): the old state is
    /// already gone, and what the new turnOn posted is posted again after the DELETE.
    @MainActor
    func testTurnOnDuringTurnOffKeepsItsTokens() async {
        let gate = Gate()
        let ls = liveStatus(gate)
        await ls.post(.laUpdate, token: tok, activityId: "act-1", macId: "mac-a")
        gate.holdNext = true
        let off = Task { await ls.turnOff() }
        await gate.waitHeld()
        XCTAssertTrue(ls.cache.entries.isEmpty, "cleared before the DELETE")
        let on = await ls.turnOn()
        XCTAssertTrue(on)
        await ls.post(.alert, token: tok)
        gate.release()
        await off.value
        XCTAssertTrue(ls.enabled)
        XCTAssertEqual(gate.methods, ["POST", "DELETE", "POST", "POST"])
        XCTAssertEqual(ls.cache.entries.values.map(\.kind), [.alert])
    }

    /// A foreground while a repost is in flight adds nothing.
    @MainActor
    func testOneRepostAtATime() async {
        let gate = Gate()
        let ls = liveStatus(gate)
        await ls.post(.alert, token: tok)
        await ls.post(.laStart, token: tok)
        gate.holdNext = true
        let fg = Task { await ls.foreground() }
        await gate.waitHeld()
        await ls.foreground()
        gate.release()
        await fg.value
        XCTAssertEqual(gate.methods, ["POST", "POST", "POST", "POST"])
    }

    /// #764: a foreground within `repostEvery` of a full repost sends nothing; past it, all again.
    @MainActor
    func testRepostAtMostEachInterval() async {
        let gate = Gate()
        let ls = liveStatus(gate)
        var clock = Date(timeIntervalSince1970: 1_000_000)
        ls.now = { clock }
        await ls.post(.alert, token: tok)
        await ls.foreground()
        clock += 60
        await ls.foreground()
        XCTAssertEqual(gate.methods, ["POST", "POST"], "the second foreground posts nothing")
        clock += LiveStatus.repostEvery
        await ls.foreground()
        XCTAssertEqual(gate.methods, ["POST", "POST", "POST"])
    }

    /// A post that didn't go up isn't held back by the interval: the next foreground heals it.
    @MainActor
    func testAFailedPostRepostsAtTheNextForeground() async {
        let gate = Gate()
        let ls = liveStatus(gate)
        ls.now = { Date(timeIntervalSince1970: 1_000_000) }
        await ls.post(.alert, token: tok)
        await ls.foreground()
        gate.status = 503
        await ls.post(.laStart, token: tok)
        gate.status = 200
        await ls.foreground()
        XCTAssertEqual(gate.methods.count, 5, "post, repost, the failed post, then both again")
    }

    /// #764: every POST carries the effective mode; a DELETE none.
    func testTokenBodyCarriesTheMode() async {
        let rec = Recorder()
        var c = client(rec)
        c.mode = .saver
        await c.post(.alert, token: tok)
        await c.delete()
        XCTAssertEqual(rec.body(0)["mode"], "saver")
        XCTAssertNil(rec.body(1)["mode"])
    }

    /// #764: Low Power Mode wins over the setting; an unknown or absent setting is Real-time.
    func testEffectiveMode() {
        XCTAssertEqual(UpdateMode.resolve(stored: nil, lowPower: false), .live)
        XCTAssertEqual(UpdateMode.resolve(stored: "saver", lowPower: false), .saver)
        XCTAssertEqual(UpdateMode.resolve(stored: "bogus", lowPower: false), .live)
        XCTAssertEqual(UpdateMode.resolve(stored: "live", lowPower: true), .saver)
        XCTAssertEqual(UpdateMode.allCases.map(\.rawValue), ["live", "saver"], "the wire values")
        XCTAssertEqual(UpdateMode.allCases.map(\.title), ["Real-time", "Battery saver"])
    }

    /// #764: a mode change, flipped twice within the debounce, re-registers every token once
    /// with the new mode, inside the repost interval; another with the mode already sent, nothing.
    @MainActor
    func testAModeChangeReregistersOnce() async {
        let gate = Gate()
        let ls = liveStatus(gate)
        await ls.post(.alert, token: tok)
        await ls.post(.laStart, token: tok)
        await ls.foreground()   // the mode sent: live
        XCTAssertEqual(gate.requests.count, 4)
        ls.modeNow = { .saver }
        ls.modeChanged()
        ls.modeChanged()
        await ls.modeChange?.value
        XCTAssertEqual(gate.requests.count, 6, "both tokens once more")
        let modes = gate.requests.suffix(2).map {
            ((try? JSONSerialization.jsonObject(with: $0.httpBody ?? Data())) as? [String: String])?["mode"]
        }
        XCTAssertEqual(modes, ["saver", "saver"])
        ls.modeChanged()   // still saver: already sent
        await ls.modeChange?.value
        XCTAssertEqual(gate.requests.count, 6)
    }

    /// #764: no token yet, or the switch off: a mode change sends nothing.
    @MainActor
    func testAModeChangeWithoutATokenSendsNothing() async {
        let gate = Gate()
        let ls = liveStatus(gate)
        ls.modeNow = { .saver }
        ls.modeChanged()
        await ls.modeChange?.value
        let off = liveStatus(gate, on: false)
        off.modeNow = { .saver }
        off.modeChanged()
        await off.modeChange?.value
        XCTAssertTrue(gate.requests.isEmpty)
    }

    /// #3738: a card found gone, and the delete of everything, give no reason.
    @MainActor
    func testStaleCardsAndTheSwitchSayNoWhy() async {
        let gate = Gate()
        let ls = liveStatus(gate)
        await ls.post(.laUpdate, token: tok, activityId: "act-1", macId: "mac-a")
        await ls.dropStale()
        await ls.turnOff()
        XCTAssertEqual(gate.deletes, [["device_id": "dev-12345678", "kind": "la_update", "activity_id": "act-1"],
                                      ["device_id": "dev-12345678"]])
    }

    /// #3738: the app opened just after a card ended finds it before its state is heard: iOS still knows that it ended.
    @MainActor
    func testACardFoundEndedSaysSo() async {
        let gate = Gate()
        let ls = liveStatus(gate)
        ls.endedActivities = { ["act-1", "act-3"] }
        await ls.post(.laUpdate, token: tok, activityId: "act-1", macId: "mac-a")
        await ls.post(.laUpdate, token: tok, activityId: "act-2", macId: "mac-b")
        await ls.dropStale()
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: gate.deletes.map { ($0["activity_id"], $0["why"]) }), ["act-1": "ended", "act-2": nil])
    }

    /// #3738: `ended` takes the token back once, with the reason, and forgets the card.
    @MainActor
    func testEndedSendsOneDeleteWithTheReason() async {
        let gate = Gate()
        let ls = liveStatus(gate)
        await ls.post(.laUpdate, token: tok, activityId: "act-1", macId: "mac-a")
        await ls.ended("act-1", why: .dismissed)
        XCTAssertEqual(gate.deletes, [["device_id": "dev-12345678", "kind": "la_update", "activity_id": "act-1",
                                       "why": "dismissed"]])
        XCTAssertTrue(ls.cache.entries.isEmpty)
    }

    #if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
    /// #3738: the first end or dismissal decides, so an end followed by its own dismissal is
    /// one "ended"; a card still up sends nothing.
    @MainActor
    func testTheFirstEndOrDismissalSaysWhy() async {
        let rows: [([ActivityState], [String])] = [
            ([.active, .stale, .ended, .dismissed], ["ended"]),
            ([.active, .dismissed], ["dismissed"]),
            ([.active, .stale], []),
        ]
        for (states, why) in rows {
            let gate = Gate()
            let ls = liveStatus(gate)
            await ls.post(.laUpdate, token: tok, activityId: "act-1", macId: "mac-a")
            await ls.follow(AsyncStream { c in
                states.forEach { c.yield($0) }
                c.finish()
            }, of: "act-1")
            XCTAssertEqual(gate.deletes.map { $0["why"] }, why, "\(states)")
            XCTAssertEqual(ls.cache.entries.isEmpty, !why.isEmpty, "\(states)")
        }
    }
    #endif

    /// An ended card's token is taken back and never reposted.
    @MainActor
    func testEndedActivityIsNotReposted() async {
        let gate = Gate()
        let ls = liveStatus(gate)
        await ls.post(.laUpdate, token: tok, activityId: "act-1", macId: "mac-a")
        await ls.ended("act-1", why: .ended)
        await ls.foreground()
        XCTAssertEqual(gate.methods, ["POST", "DELETE"])
    }

    /// #1503: the Worker retries an END, so one can arrive late or twice. A second `ended`
    /// for the same card finds nothing to forget, sends at most one more DELETE (the Worker
    /// answers 404, an answer and not an error) and leaves the other cards alone.
    @MainActor
    func testEndedTwiceIsHarmless() async {
        let gate = Gate()
        let ls = liveStatus(gate)
        await ls.post(.laUpdate, token: tok, activityId: "act-1", macId: "mac-a")
        await ls.post(.laUpdate, token: tok, activityId: "act-2", macId: "mac-a")
        await ls.ended("act-1", why: .ended)
        gate.status = 404
        await ls.ended("act-1", why: .ended)
        XCTAssertEqual(gate.methods, ["POST", "POST", "DELETE", "DELETE"])
        XCTAssertEqual(ls.cache.entries.values.compactMap(\.activityId), ["act-2"])
    }

    /// #1503: an END for a card this app never tracked leaves the cache alone (one DELETE, which the Worker answers 404).
    @MainActor
    func testEndedForAnUnknownCardChangesNothing() async {
        let gate = Gate()
        let ls = liveStatus(gate)
        await ls.post(.laUpdate, token: tok, activityId: "act-1", macId: "mac-a")
        await ls.ended("never-seen", why: .ended)
        XCTAssertEqual(gate.methods, ["POST", "DELETE"])
        XCTAssertEqual(ls.cache.entries.count, 1)
        await ls.ended("bad id!", why: .ended)
        XCTAssertEqual(gate.methods, ["POST", "DELETE"], "an invalid id sends nothing")
    }

    /// Notifications turned off in the Settings app: the switch follows and the Worker
    /// forgets this device.
    @MainActor
    func testNotificationsOffInSettingsTurnsTheSwitchOff() async {
        let gate = Gate()
        let ls = liveStatus(gate, notifications: false)
        await ls.post(.alert, token: tok)
        await ls.foreground()
        XCTAssertFalse(ls.enabled)
        XCTAssertEqual(gate.methods, ["POST", "DELETE"])
    }

    func testEnvChoice() {
        XCTAssertEqual(PushEnv.name(debug: true), "sandbox")
        XCTAssertEqual(PushEnv.name(debug: false), "production")
        XCTAssertEqual(PushEnv.current, "sandbox", "tests run a Debug build")
    }

    func testTokenHex() {
        XCTAssertEqual(Data([0x00, 0x0f, 0xab]).hex, "000fab")
    }

    // MARK: install id

    func testInstallIdFormatStabilityAndScope() {
        var store: [String: String] = [:]
        let get = { (email: String) in
            InstallID.get(email: email, load: { store[$0] }, save: { store[$1] = $0 })
        }
        let a = get("me@example.com")
        XCTAssertTrue(InstallID.isValid(a))
        XCTAssertEqual(get(" ME@example.com"), a, "same account, same id")
        XCTAssertNotEqual(get("other@example.com"), a, "another account gets its own")
        XCTAssertEqual(store.count, 2)

        store[InstallID.key(email: "me@example.com")] = "bad id!"
        XCTAssertNotEqual(get("me@example.com"), "bad id!", "a corrupt id is replaced")
    }

    func testInstallIdValidation() {
        XCTAssertTrue(InstallID.isValid(UUID().uuidString))
        XCTAssertTrue(InstallID.isValid("abcd-123"))
        XCTAssertFalse(InstallID.isValid("short"))
        XCTAssertFalse(InstallID.isValid(String(repeating: "a", count: 65)))
        XCTAssertFalse(InstallID.isValid("has space1"))
        XCTAssertFalse(InstallID.isValid("ümlaut-123"))
    }

    // MARK: tap routing

    private let machines = [
        Machine(name: "Studio", addresses: ["studio"], serverDeviceId: "aa11"),
        Machine(name: "Laptop", addresses: ["laptop"], serverDeviceId: "bb22"),
    ]

    func testAlertMatchesSavedMachine() {
        let t = LiveTarget(userInfo: ["mac_id": "bb22", "session": "fix", "aps": ["alert": "x"]])
        XCTAssertEqual(t.machine(in: machines)?.name, "Laptop")
        XCTAssertEqual(t.session, "fix")
    }

    func testAlertForUnknownMacGoesHome() {
        XCTAssertNil(LiveTarget(userInfo: ["mac_id": "cc33", "session": "fix"]).machine(in: machines))
    }

    func testGarbageUserInfoGoesHome() {
        for info: [AnyHashable: Any] in [[:], ["mac_id": 5], ["mac_id": ""], ["session": "fix"], ["mac_id": ["aa11"]]] {
            let t = LiveTarget(userInfo: info)
            XCTAssertNil(t.machine(in: machines), "\(info)")
            XCTAssertNil(t.session, "no session without a Mac")
        }
    }

    /// Several sessions blocked at once arrive as one alert: it opens the Mac's list.
    func testAggregateAlertTargetsTheMacsList() {
        let t = LiveTarget(userInfo: ["mac_id": "aa11", "session": "fix", "more": 2])
        XCTAssertEqual(t.machine(in: machines)?.name, "Studio")
        XCTAssertNil(t.session)
    }

    /// `more: 0`, or a `more` that isn't a positive integer, is a single alert as before.
    func testSingleAlertKeepsItsSession() {
        for more: Any? in [0, nil, "2", -1, 1.5] {
            var info: [AnyHashable: Any] = ["mac_id": "aa11", "session": "fix"]
            info["more"] = more
            XCTAssertEqual(LiveTarget(userInfo: info).session, "fix", "\(String(describing: more))")
        }
    }

    /// In front, inside the named session: its single alert is quiet, an aggregate still
    /// banners, and anything else banners.
    func testForegroundBannerDecision() {
        let onScreen = LiveTarget(macId: "aa11", session: "fix")
        XCTAssertFalse(LiveTarget(userInfo: ["mac_id": "aa11", "session": "fix", "more": 0]).banners(over: onScreen))
        XCTAssertTrue(LiveTarget(userInfo: ["mac_id": "aa11", "session": "fix", "more": 3]).banners(over: onScreen))
        XCTAssertTrue(LiveTarget(userInfo: ["mac_id": "aa11", "session": "other", "more": 0]).banners(over: onScreen))
        XCTAssertTrue(LiveTarget(userInfo: ["mac_id": "bb22", "session": "fix"]).banners(over: onScreen))
        XCTAssertTrue(LiveTarget(userInfo: ["mac_id": "aa11", "session": "fix"]).banners(over: nil))
    }

    /// Each tap is its own route, so a second alert for the session an earlier one opened
    /// still navigates after the user moved to another by hand; the screen is replaced,
    /// never stacked.
    func testEveryTapIsANewRoute() {
        let t = LiveTarget(userInfo: ["mac_id": "aa11", "session": "fix"])
        guard case .sessions(.machine(let id), "fix", let tap1?)? = t.route(in: machines),
              case .sessions(.machine(id), "fix", let tap2?)? = t.route(in: machines) else {
            return XCTFail("a route to that Mac's session")
        }
        XCTAssertEqual(id, machines[0].id)
        XCTAssertNotEqual(tap1, tap2)
        XCTAssertNil(LiveTarget(userInfo: ["mac_id": "cc33", "session": "fix"]).route(in: machines), "home")
        XCTAssertFalse(t.banners(over: LiveTarget(macId: "aa11", session: "fix")), "already on screen: stays put")
    }

    func testCardURLRoundTrips() {
        let url = LiveTarget.url(macId: "aa11")
        XCTAssertEqual(url.absoluteString, "prosper://sessions?mac=aa11")
        XCTAssertEqual(LiveTarget(url: url), LiveTarget(macId: "aa11"))
        XCTAssertEqual(LiveTarget(url: URL(string: "prosper://sessions")!), LiveTarget(macId: nil))
        XCTAssertNil(LiveTarget(url: URL(string: "prosper://help")!))
        XCTAssertNil(LiveTarget(url: URL(string: "https://sessions")!))
    }
}

/// The card shows the name the user gave the Mac, by the push's `mac_id` (#628).
final class MacNamesTests: XCTestCase {
    private let suite = "MacNamesTests"
    private var saved: (() -> UserDefaults?)!

    override func setUp() {
        saved = MacNames.defaults
        UserDefaults().removePersistentDomain(forName: suite)
        let d = UserDefaults(suiteName: suite)
        MacNames.defaults = { d }
    }

    override func tearDown() {
        MacNames.defaults = saved
        UserDefaults().removePersistentDomain(forName: suite)
    }

    func testMirrorKeepsOnlyMacsWithADeviceId() {
        MacNames.save([("dev-1", "primary"), (nil, "Studio"), ("dev-1", "later")])
        XCTAssertEqual(MacNames.defaults()?.dictionary(forKey: MacNames.key) as? [String: String], ["dev-1": "primary"])
    }

    func testNameIsTheSavedOneElseThePushs() {
        MacNames.save([("dev-1", "primary"), ("dev-2", "")])
        XCTAssertEqual(MacNames.name(macId: "dev-1", fallback: "host.local"), "primary")
        XCTAssertEqual(MacNames.name(macId: "dev-2", fallback: "host.local"), "host.local")
        XCTAssertEqual(MacNames.name(macId: "dev-9", fallback: "host.local"), "host.local")
    }

    /// #1078: a rename redraws the running cards; an unchanged list (any machines publish) doesn't.
    @MainActor
    func testRenameRedrawsTheCards() {
        let ls = LiveStatus(defaults: UserDefaults(suiteName: suite)!, client: { nil })
        var redraws = 0
        ls.redrawCards = { redraws += 1 }
        ls.saveNames([("dev-1", "primary")])
        XCTAssertEqual(redraws, 1)
        ls.saveNames([("dev-1", "primary")])
        XCTAssertEqual(redraws, 1)
        ls.saveNames([("dev-1", "Studio")])
        XCTAssertEqual(redraws, 2)
        XCTAssertEqual(MacNames.name(macId: "dev-1", fallback: "host.local"), "Studio")
    }
}
