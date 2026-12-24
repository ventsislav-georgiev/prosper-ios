import SwiftUI
import XCTest
@testable import Prosper

/// The emergency channel's phone side (#2773): outbox, feed cursors, status lines,
/// sign-out, not_a_phone, routing and the channel alert. A stub stands in for the server.
@MainActor
final class ChannelTests: XCTestCase {

    /// Scripted answers by path; every request is kept.
    final class Stub {
        var requests: [URLRequest] = []
        var answers: [String: [(Data, Int)]] = [:]
        var offline = false

        func on(_ path: String, _ code: Int, _ json: String) { answers[path, default: []].append((Data(json.utf8), code)) }

        func send(_ req: URLRequest) async throws -> (Data, Int) {
            requests.append(req)
            if offline { throw URLError(.notConnectedToInternet) }
            let path = req.url!.path
            guard var queue = answers[path], !queue.isEmpty else { return (Data("{}".utf8), 200) }
            let a = queue.removeFirst()
            answers[path] = queue.isEmpty ? [(a.0, a.1)] : queue   // the last answer repeats
            return a
        }

        var posts: [[String: Any]] {
            requests.filter { $0.httpMethod == "POST" }.compactMap {
                (try? JSONSerialization.jsonObject(with: $0.httpBody ?? Data())) as? [String: Any]
            }
        }
        var feeds: [URLComponents] {
            requests.filter { $0.url!.path == "/channel/feed" }.compactMap { URLComponents(url: $0.url!, resolvingAgainstBaseURL: false) }
        }
    }

    private var defaults: UserDefaults!
    private var stub: Stub!
    private let mac = String(repeating: "a", count: 64)

    override func setUp() {
        defaults = UserDefaults(suiteName: "ChannelTests-\(UUID().uuidString)")
        stub = Stub()
    }

    private func model(turnOn: @escaping () async -> Bool = { true }) -> ChannelModel {
        let stub = stub!
        return ChannelModel(defaults: defaults, client: {
            var c = ChannelClient(base: URL(string: "https://relay.invalid")!, session: "bearer-x")
            c.send = { try await stub.send($0) }
            return c
        }, turnOn: turnOn)
    }

    private func macs(lastPull: Int = 1000) -> String {
        #"{"server_now":1300,"macs":[{"mac_id":"\#(mac)","name":"studio","enabled":true,"last_pull":\#(lastPull)}]}"#
    }

    private static func body(_ o: [String: Any]) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: o, options: .sortedKeys), encoding: .utf8)!
    }

    private func env(_ id: String, _ seq: Int, _ dir: String, _ kind: String, at: Int = 1200, client: String? = nil, _ body: [String: Any]) -> String {
        var o: [String: Any] = ["v": 1, "id": id, "seq": seq, "dir": dir, "kind": kind, "mac_id": mac,
                                "created_at": at, "body_json": Self.body(body)]
        if let client { o["client_id"] = client }
        return Self.body(o)
    }

    private func feed(_ envs: [String], lastPull: Int = 1250) -> String {
        #"{"server_now":1300,"last_pull":\#(lastPull),"messages":[\#(envs.joined(separator: ","))]}"#
    }

    // MARK: row 2: outbox

    /// Relay down: both sends stay queued as "not sent yet"; the next open posts them in
    /// order, each with the client_id it was given at first.
    func testOutboxResendsInOrderWithTheSameClientId() async throws {
        stub.on("/channel/macs", 200, macs())
        let m = model()
        await m.open(macId: nil)
        stub.offline = true
        await m.send("first", picked: "api")
        await m.send("second", picked: "api")
        XCTAssertEqual(m.state.outbox.count, 2)
        XCTAssertEqual(m.rows.map { if case .send(_, let t, _, let s, true) = $0 { return "\(t)|\(s)" }; return "" },
                       ["first|not sent yet", "second|not sent yet"])
        let ids = m.state.outbox.map(\.clientId)
        XCTAssertEqual(stub.posts.map { $0["client_id"] as? String }, [ids[0], ids[0]],
                       "each run stops at the first failure: the second never overtakes it")

        // Persisted: a fresh model (the next launch) finds them.
        stub.offline = false
        stub.requests = []
        let reopened = model()
        await reopened.open(macId: nil)
        let sent = stub.posts
        XCTAssertEqual(sent.map { $0["client_id"] as? String }, ids)
        XCTAssertEqual(sent.map { ChannelContent(kind: "send", bodyJSON: $0["body_json"] as? String) },
                       [.send(text: "first", session: "api", setDefault: false), .send(text: "second", session: "api", setDefault: false)])
        XCTAssertEqual(sent.first?["kind"] as? String, "send")
        XCTAssertEqual(sent.first?["mac_id"] as? String, mac)
        XCTAssertEqual(stub.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer bearer-x")
        XCTAssertTrue(reopened.state.outbox.isEmpty)
    }

    /// A 5xx and a 429 keep the send queued; a 409 marks it, skips it, and the next goes.
    func testServerErrorsQueueAndARefusalIsMarked() async {
        stub.on("/channel/macs", 200, macs())
        let m = model()
        await m.open(macId: nil)
        stub.on("/channel/send", 503, "{}")
        await m.send("a", picked: nil)
        XCTAssertEqual(m.state.outbox.first?.failure, nil)
        stub.answers["/channel/send"] = [(Data("{}".utf8), 429)]
        await m.sync()
        XCTAssertEqual(m.state.outbox.count, 1)
        XCTAssertNil(m.state.outbox.first?.failure)
        stub.answers["/channel/send"] = [(Data(#"{"error":"mac_not_enrolled"}"#.utf8), 409), (Data("{}".utf8), 201)]
        await m.send("b", picked: nil)
        let off = "the channel is off on this Mac. Turn on Prosper Remote messages in Settings > Account on the Mac, then refresh"
        XCTAssertEqual(m.state.outbox.map(\.failure), [off])
        guard case .send(_, _, _, let status, true)? = m.rows.last else { return XCTFail("\(m.rows)") }
        XCTAssertEqual(status, "not sent: \(off)")
        stub.requests = []
        await m.sync()
        XCTAssertTrue(stub.posts.isEmpty, "a refused send waits for a manual retry")
        await m.sync(manual: true)
        XCTAssertEqual(stub.posts.count, 1)
        XCTAssertTrue(m.state.outbox.isEmpty)
    }

    /// The relay already holds a queued send (its answer was lost): the feed takes it out.
    func testAFeedRowWithTheClientIdLeavesTheOutbox() async {
        stub.on("/channel/macs", 200, macs())
        let m = model()
        await m.open(macId: nil)
        stub.offline = true
        await m.send("x", picked: nil)
        let id = m.state.outbox[0].clientId
        stub.offline = false
        stub.on("/channel/send", 503, "{}")
        stub.on("/channel/feed", 200, feed([env("m_1", 1, "down", "send", client: id, ["origin_ts": 1, "text": "x"])]))
        await m.sync()
        XCTAssertTrue(m.state.outbox.isEmpty)
        XCTAssertEqual(m.rows.count, 1)
    }

    /// Free-tier relay: opening the screen is one Mac list and one feed page; a send is one
    /// POST and one follow-up feed page. Nothing else, and no repeat.
    func testOpenAndSendMakeABoundedNumberOfRequests() async {
        stub.on("/channel/macs", 200, macs())
        stub.on("/channel/send", 201, "{}")
        let m = model()
        await m.open(macId: nil)
        XCTAssertEqual(stub.requests.map { $0.url!.path }, ["/channel/macs", "/channel/feed"])
        await m.send("hi", picked: nil)
        XCTAssertEqual(stub.requests.map { $0.url!.path }, ["/channel/macs", "/channel/feed", "/channel/send", "/channel/feed"])
        XCTAssertEqual(stub.feeds.last?.queryItems?.first { $0.name == "limit" }?.value, "50")
        await m.refresh()
        XCTAssertEqual(stub.requests.filter { $0.url!.path == "/channel/macs" }.count, 1, "the Mac list only on open")
    }

    // MARK: empty states

    /// Relay route not deployed: the server answers 404, so the screen says the channel isn't there yet.
    func testMacs404SaysTheChannelIsNotOnTheServer() async {
        stub.on("/channel/macs", 404, "{}")
        let m = model()
        await m.open(macId: nil)
        XCTAssertNil(m.macId)
        XCTAssertEqual(m.emptyText, "The channel isn't available on the Prosper server yet.")
        XCTAssertEqual(m.macName, "Message a Session")
        XCTAssertEqual(stub.requests.filter { $0.url!.path == "/channel/macs" }.count, 1)
    }

    /// Any other failure with nothing cached: the server couldn't be reached.
    func testMacs500WithNothingCachedSaysUnreachable() async {
        stub.on("/channel/macs", 500, "{}")
        let m = model()
        await m.open(macId: nil)
        XCTAssertNil(m.macId)
        XCTAssertEqual(m.emptyText, "Couldn't reach the Prosper server. Pull to retry.")
    }

    /// A good answer with no Macs: the account has none with the channel on.
    func testMacsEmptyListSaysNoMacHasTheChannelOn() async {
        stub.on("/channel/macs", 200, #"{"server_now":1300,"macs":[]}"#)
        let m = model()
        await m.open(macId: nil)
        XCTAssertNil(m.macId)
        XCTAssertEqual(m.emptyText, "No Mac has the channel on. Turn it on in Prosper's Settings on the Mac.")
        XCTAssertEqual(m.macName, "Message a Session")
    }

    /// A full page asks for the next one, bounded; a short page ends the fetch.
    func testPagingStopsAtAShortPageAndIsBounded() async {
        stub.on("/channel/macs", 200, macs())
        let full = (1...50).map { env("u_\($0)", $0, "up", "future", ["x": 1]) }
        stub.on("/channel/feed", 200, feed(full))
        stub.on("/channel/feed", 200, feed([env("u_51", 51, "up", "future", ["x": 1])]))
        let m = model()
        await m.open(macId: nil)
        XCTAssertEqual(stub.feeds.count, 2)
        XCTAssertEqual(stub.feeds.last?.queryItems?.first { $0.name == "after_up" }?.value, "50")
        stub.answers["/channel/feed"] = [(Data(feed(full).utf8), 200)]   // a full page of rows already seen
        stub.requests = []
        await m.refresh()
        XCTAssertEqual(stub.feeds.count, 1, "a page that moves no cursor ends the fetch")
        stub.answers["/channel/feed"] = (1...6).map { k in
            (Data(feed((1...50).map { env("p\(k)_\($0)", 51 + k * 50 + $0, "up", "future", ["x": 1]) }).utf8), 200)
        }
        stub.requests = []
        await m.refresh()
        XCTAssertEqual(stub.feeds.count, ChannelModel.maxPages)
    }

    /// 503 relay_unavailable is temporary: the send stays queued and goes again with its client_id.
    func testRelayUnavailableKeepsTheSendAndRetriesTheSameClientId() async {
        stub.on("/channel/macs", 200, macs())
        stub.on("/channel/send", 503, #"{"error":"relay_unavailable"}"#)
        let m = model()
        await m.open(macId: nil)
        await m.send("hi", picked: nil)
        XCTAssertEqual(m.state.outbox.count, 1)
        XCTAssertNil(m.state.outbox[0].failure)
        let id = m.state.outbox[0].clientId
        stub.answers["/channel/send"] = [(Data("{}".utf8), 201)]
        await m.sync()
        XCTAssertEqual(stub.posts.map { $0["client_id"] as? String }, [id, id])
        XCTAssertTrue(m.state.outbox.isEmpty)
    }

    /// 400 invalid_query on the feed: one request, a generic notice, no loop.
    func testInvalidQueryShowsAnErrorOnce() async {
        stub.on("/channel/macs", 200, macs())
        stub.on("/channel/feed", 400, #"{"error":"invalid_query"}"#)
        let m = model()
        await m.open(macId: nil)
        XCTAssertEqual(stub.feeds.count, 1)
        XCTAssertEqual(m.notice, "Couldn't load the messages. Update Prosper and try again.")
        XCTAssertEqual(m.state.afterUp, 0)
    }

    func testMacSignedOutReceiptReadsPlainly() {
        var s = ChannelState()
        s.add([ChannelEnvelope(id: "m_1", seq: 1, dir: "down", kind: "send", bodyJSON: Self.body(["text": "x"])),
               ChannelEnvelope(id: "u_1", seq: 1, dir: "up", kind: "receipt",
                               bodyJSON: Self.body(["for": "m_1", "status": "not_delivered", "reason": "mac_signed_out"]))])
        XCTAssertEqual(Channel.status(for: "m_1", in: s), "not delivered: the Mac signed out or turned the channel off")
    }

    /// Known reasons read as a phrase with `detail` after it; an unknown reason stays raw.
    func testNotDeliveredReasonsReadPlainlyWithDetail() {
        func status(_ receipt: [String: Any]) -> String? {
            var s = ChannelState()
            var body = receipt
            body["for"] = "m_1"
            body["status"] = "not_delivered"
            s.add([ChannelEnvelope(id: "m_1", seq: 1, dir: "down", kind: "send", bodyJSON: Self.body(["text": "x"])),
                   ChannelEnvelope(id: "u_1", seq: 1, dir: "up", kind: "receipt", bodyJSON: Self.body(body))])
            return Channel.status(for: "m_1", in: s)
        }
        XCTAssertEqual(status(["reason": "busy"]), "not delivered: the session stayed busy")
        XCTAssertEqual(status(["reason": "say_failed", "detail": "x"]), "not delivered: typing into the session failed, x")
        XCTAssertEqual(status(["reason": "zzz"]), "not delivered: zzz")
    }

    // MARK: not_a_phone

    func testNotAPhoneTurnsOnNotificationsThenRetriesTheSameClientId() async {
        stub.on("/channel/macs", 200, macs())
        stub.on("/channel/send", 403, #"{"error":"not_a_phone"}"#)
        var turnedOn = 0
        let m = model(turnOn: { turnedOn += 1; return true })
        await m.open(macId: nil)
        await m.send("hello", picked: nil)
        XCTAssertTrue(m.needsNotifications)
        XCTAssertEqual(m.state.outbox.count, 1)
        let id = m.state.outbox[0].clientId
        stub.answers["/channel/send"] = [(Data("{}".utf8), 201)]
        await m.turnOnNotifications()
        XCTAssertEqual(turnedOn, 1)
        XCTAssertFalse(m.needsNotifications)
        XCTAssertEqual(stub.posts.map { $0["client_id"] as? String }, [id, id])
        XCTAssertTrue(m.state.outbox.isEmpty)
    }

    func testNotificationsDeclinedKeepsTheSendAndSaysSo() async {
        stub.on("/channel/macs", 200, macs())
        stub.on("/channel/send", 403, #"{"error":"not_a_phone"}"#)
        let m = model(turnOn: { false })
        await m.open(macId: nil)
        await m.send("hello", picked: nil)
        await m.turnOnNotifications()
        XCTAssertTrue(m.needsNotifications)
        XCTAssertEqual(stub.posts.count, 1, "no retry without notifications")
        XCTAssertNotNil(m.notice)
    }

    /// A plain 403 (not this account's Mac) is a refusal, not the notifications card.
    func testForbiddenIsNotNotAPhone() async {
        stub.on("/channel/macs", 200, macs())
        stub.on("/channel/send", 403, #"{"error":"forbidden"}"#)
        let m = model()
        await m.open(macId: nil)
        await m.send("hello", picked: nil)
        XCTAssertFalse(m.needsNotifications)
        XCTAssertEqual(m.state.outbox.first?.failure, "this Mac isn't on your account")
    }

    // MARK: row 1, 3, 6

    /// A receipt that came while the phone was offline shows on the next fetch, which asks
    /// only for rows after both cursors.
    func testFeedAfterTheCursorsShowsAReceipt() async {
        stub.on("/channel/macs", 200, macs())
        stub.on("/channel/send", 201, env("m_1", 4, "down", "send", ["origin_ts": 1, "text": "hi"]))
        stub.on("/channel/feed", 200, feed([env("m_1", 4, "down", "send", ["origin_ts": 1, "text": "hi"]),
                                            env("u_1", 7, "up", "sessions", ["origin_ts": 1, "sessions": []])]))
        let m = model()
        await m.open(macId: nil)
        await m.send("hi", picked: nil)
        XCTAssertEqual(m.state.afterDown, 4)
        XCTAssertEqual(m.state.afterUp, 7)
        guard case .send(_, _, _, let waiting, false) = m.rows.first else { return XCTFail("\(m.rows)") }
        XCTAssertEqual(waiting, "waiting for the Mac (last checked in just now)")

        stub.answers["/channel/feed"] = [(Data(feed([env("u_2", 8, "up", "receipt", at: 1290,
                                                         ["origin_ts": 1, "for": "m_1", "status": "not_delivered", "reason": "interrupt_failed"])]).utf8), 200)]
        stub.requests = []
        let reopened = model()
        await reopened.open(macId: nil)
        let q = stub.feeds.last?.queryItems ?? []
        XCTAssertEqual(q.first { $0.name == "after_up" }?.value, "7")
        XCTAssertEqual(q.first { $0.name == "after_down" }?.value, "4")
        XCTAssertEqual(q.first { $0.name == "mac_id" }?.value, mac)
        XCTAssertEqual(reopened.state.afterUp, 8)
        guard case .send(_, _, _, let status, _) = reopened.rows.first else { return XCTFail() }
        XCTAssertEqual(status, "not delivered: couldn't interrupt the session")
    }

    /// Row 1: no receipt, the Mac's last pull against the server clock.
    func testWaitingShowsTheMacsLastPull() {
        XCTAssertEqual(Channel.waiting(lastPull: 1000, serverNow: 1300), "waiting for the Mac (last checked in 5 min ago)")
        XCTAssertEqual(Channel.waiting(lastPull: nil, serverNow: 1300), "waiting for the Mac (it hasn't checked in yet)")
    }

    /// Row 6: delivered, no reply: "delivered <time>, no reply yet"; a reply clears it.
    func testDeliveredWithoutAReplySaysNoReplyYet() {
        var s = ChannelState()
        let send = ChannelEnvelope(id: "m_1", seq: 1, dir: "down", kind: "send", createdAt: 1000,
                                   bodyJSON: Self.body(["origin_ts": 1, "text": "hi", "session": "api"]))
        let receipt = ChannelEnvelope(id: "u_1", seq: 1, dir: "up", kind: "receipt", createdAt: 1010,
                                      bodyJSON: Self.body(["origin_ts": 1, "for": "m_1", "status": "delivered", "via": "say"]))
        s.add([send, receipt])
        let time = Channel.time(1010)
        XCTAssertEqual(Channel.status(for: "m_1", in: s), "delivered \(time), no reply yet")
        s.add([ChannelEnvelope(id: "u_2", seq: 2, dir: "up", kind: "reply", createdAt: 1020,
                               bodyJSON: Self.body(["origin_ts": 1, "to": "m_1", "session": ["name": "api", "title": "API"], "text": "done", "unprompted": false]))])
        XCTAssertEqual(Channel.status(for: "m_1", in: s), "delivered \(time)")
        XCTAssertEqual(ChannelRow.rows(s).count, 2)
    }

    /// A later receipt wins; no_such_session lists the sessions.
    func testLaterReceiptWinsAndNoSuchSessionListsSessions() {
        var s = ChannelState()
        s.add([ChannelEnvelope(id: "m_1", seq: 1, dir: "down", kind: "send", bodyJSON: Self.body(["text": "x"])),
               ChannelEnvelope(id: "u_2", seq: 2, dir: "up", kind: "receipt",
                               bodyJSON: Self.body(["for": "m_1", "status": "no_such_session",
                                                    "sessions": [["name": "a", "title": "Alpha", "state": "idle"], ["name": "b"]]])),
               ChannelEnvelope(id: "u_1", seq: 1, dir: "up", kind: "receipt",
                               bodyJSON: Self.body(["for": "m_1", "status": "delivered"]))])
        XCTAssertEqual(Channel.status(for: "m_1", in: s), "no such session. Sessions: Alpha, b")
    }

    // MARK: lenient decode

    func testAnUnknownKindOrFieldDoesNotBreakTheFeed() throws {
        let json = feed([
            #"{"id":"u_9","seq":9,"dir":"up","kind":"future_kind","body_json":"{\"x\":1}","extra":true}"#,
            #"{"id":"u_10","seq":"ten","dir":"up","kind":"reply"}"#,
            #"{"seq":11,"dir":"up","kind":"reply"}"#,
            #"{"id":"u_11","seq":true,"dir":"up","kind":"reply"}"#,
            #"{"id":"u_12","seq":12,"dir":"up","kind":"receipt","body_json":"not json"}"#,
            env("u_13", 13, "up", "reply", ["text": "ok", "session": ["name": "api"], "unprompted": "yes", "new": [1]]),
            env("u_14", 14, "up", "prompt", ["for": "m_1", "session": ["name": "api"], "question": "Continue?",
                                             "options": [["digit": 1, "label": "Yes"], ["digit": "2", "label": "No", "detail": "stop"]],
                                             "lines": ["> 1. Yes"], "hidden": false]),
        ])
        let page = try XCTUnwrap(ChannelFeedPage(data: Data(json.utf8)))
        XCTAssertEqual(page.messages.map(\.id), ["u_9", "u_12", "u_13", "u_14"])
        XCTAssertEqual(page.messages[0].content, .unknown)
        XCTAssertEqual(page.messages[1].content, .unknown, "a receipt without a status")
        XCTAssertEqual(page.messages[2].content, .reply(.init(to: nil, session: .init(name: "api"), text: "ok", unprompted: false)))
        guard case .prompt(let p) = page.messages[3].content else { return XCTFail() }
        XCTAssertEqual(p.options, [.init(digit: "1", label: "Yes", detail: nil), .init(digit: "2", label: "No", detail: "stop")])
        var s = ChannelState()
        s.merge(page)
        XCTAssertEqual(s.afterUp, 14, "an unknown kind still moves the cursor")
        XCTAssertEqual(ChannelRow.rows(s).map(\.id), ["u_13", "u_14"], "unknown kinds and a receipt with no status show nothing")
    }

    // MARK: numbers no Int holds (#2898)

    func testAHugeOrFractionalSeqDropsTheElementNotThePage() throws {
        let json = feed(["1e300", "-1e300", "9223372036854775808", "1.5"].map { #"{"id":"u_\#($0)","seq":\#($0),"dir":"up","kind":"reply"}"# }
            + [env("u_7", 7, "up", "reply", ["text": "ok"])])
        XCTAssertEqual(try XCTUnwrap(ChannelFeedPage(data: Data(json.utf8))).messages.map(\.id), ["u_7"])
    }

    func testAHugeOptionDigitReadsAsAbsent() {
        let body = #"{"options":[{"digit":1e300,"label":"Yes"},{"digit":2,"label":"No"}]}"#
        guard case .prompt(let p) = ChannelContent(kind: "prompt", bodyJSON: body) else { return XCTFail() }
        XCTAssertEqual(p.options, [.init(digit: "", label: "Yes", detail: nil), .init(digit: "2", label: "No", detail: nil)])
    }

    func testAHugeLastPullStillReads() {
        XCTAssertEqual(Channel.waiting(lastPull: 1e300, serverNow: 1300), "waiting for the Mac (last checked in just now)")
        XCTAssertTrue(Channel.waiting(lastPull: -1e300, serverNow: 1300).hasSuffix(" d ago)"))
    }

    // MARK: the session list in the feed (#2864)

    private func sessions(_ id: String, _ seq: Int, at: Double, _ body: [String: Any]) -> ChannelEnvelope {
        ChannelEnvelope(id: id, seq: seq, dir: "up", kind: "sessions", createdAt: at, bodyJSON: Self.body(body))
    }

    /// Only the newest list shows, at its place between the messages.
    func testTheNewestSessionListShowsAtItsPlaceInTheFeed() {
        var s = ChannelState()
        s.add([sessions("u_1", 1, at: 1, ["sessions": [["name": "old"]]]),
               ChannelEnvelope(id: "m_1", seq: 1, dir: "down", kind: "list_request", createdAt: 2, bodyJSON: "{}"),
               sessions("u_2", 2, at: 3, ["default": "api", "sessions": [["name": "api", "title": "API", "state": "idle"], ["name": "web"]]]),
               ChannelEnvelope(id: "u_3", seq: 3, dir: "up", kind: "reply", createdAt: 4, bodyJSON: Self.body(["text": "ok"]))])
        XCTAssertEqual(ChannelRow.rows(s).map(\.id), ["m_1", "u_2", "u_3"])
        guard case .sessions(_, let defaultName, let list, _) = ChannelRow.rows(s)[1] else { return XCTFail("\(ChannelRow.rows(s))") }
        XCTAssertEqual(defaultName, "api")
        XCTAssertEqual(list.map { $0.line(defaultName: defaultName) }, ["API · idle · default", "web"])
        XCTAssertEqual(list.map { $0.line() }, ["API · idle", "web"], "the menu's lines")
    }

    /// The Mac sends no receipt for a list request: the list after it is the answer.
    func testAListAfterTheRequestAnswersIt() {
        func request(_ id: String, _ seq: Int, at: Double) -> ChannelEnvelope {
            ChannelEnvelope(id: id, seq: seq, dir: "down", kind: "list_request", createdAt: at, bodyJSON: "{}")
        }
        func statuses(_ s: ChannelState) -> [String] {
            ChannelRow.rows(s).compactMap { if case .send(_, _, _, let status, _) = $0 { status } else { nil } }
        }
        var s = ChannelState()
        s.add([request("m_1", 1, at: 1), sessions("u_1", 1, at: 2, ["sessions": [["name": "api"]]]), request("m_2", 2, at: 3)])
        XCTAssertEqual(statuses(s).first, "answered")
        XCTAssertTrue(statuses(s).last?.hasPrefix("waiting for the Mac") == true, "\(statuses(s))")
        s.add([sessions("u_2", 2, at: 4, ["sessions": []])])
        XCTAssertEqual(statuses(s), ["answered", "answered"])
    }

    /// An empty list is an answer too, and it replaces an older one.
    func testAnEmptySessionListStillShows() {
        var s = ChannelState()
        s.add([sessions("u_1", 1, at: 1, ["sessions": [["name": "old"]]]), sessions("u_2", 2, at: 2, ["sessions": []])])
        XCTAssertEqual(ChannelRow.rows(s), [.sessions(id: "u_2", defaultName: nil, [], time: Channel.time(2))])
    }

    // MARK: the screen (#2864)

    /// The real screen in a window, with a feed longer than the screen that ends in a session list.
    private func screen(_ style: UIUserInterfaceStyle = .light) async throws -> (ChannelModel, UIWindow, UICollectionView) {
        stub.on("/channel/macs", 200, macs())
        stub.on("/channel/send", 201, "{}")
        stub.on("/channel/feed", 200, feed((1...12).map {
            env("r_\($0)", $0, "up", "reply", at: 1200 + $0, ["session": ["name": "api"], "text": "Reply number \($0)"])
        } + [env("m_1", 1, "down", "list_request", at: 1220, [:]),
             env("u_20", 20, "up", "sessions", at: 1221, ["default": "api", "sessions": [
                ["name": "api", "title": "API", "state": "idle"], ["name": "web", "state": "working"], ["name": "docs"]]])]))
        let m = model()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = style
        window.rootViewController = UIHostingController(rootView: NavigationStack { ChannelScreen(macId: mac, model: m) })
        window.makeKeyAndVisible()
        try await settle { !m.rows.isEmpty }
        func find(_ v: UIView) -> UICollectionView? { (v as? UICollectionView) ?? v.subviews.lazy.compactMap(find).first }
        return (m, window, try XCTUnwrap(find(window)))
    }

    private func settle(_ ok: () -> Bool) async throws {
        for _ in 0..<60 where !ok() { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .milliseconds(800))
    }

    /// The gap from the last row's bottom edge to the bottom of the list's visible part.
    private func gapUnderTheLastRow(_ list: UICollectionView) throws -> CGFloat {
        let section = list.numberOfSections - 1
        let last = IndexPath(item: list.numberOfItems(inSection: section) - 1, section: section)
        let frame = try XCTUnwrap(list.layoutAttributesForItem(at: last)).frame
        return list.bounds.maxY - list.adjustedContentInset.bottom - frame.maxY
    }

    /// The last message ends its card (nothing hidden under it), and new rows scroll to the end,
    /// also a new session list that takes the old one's place and leaves the count as it was.
    func testTheLastRowEndsTheCardAndNewRowsScrollToTheEnd() async throws {
        let (m, window, list) = try await screen()
        defer { window.isHidden = true }
        XCTAssertEqual(list.numberOfItems(inSection: list.numberOfSections - 1), m.rows.count)
        XCTAssertGreaterThan(list.contentSize.height, list.bounds.height, "a feed longer than the screen")
        XCTAssertGreaterThanOrEqual(try gapUnderTheLastRow(list), -1, "opens at the end")
        let count = m.rows.count
        list.setContentOffset(CGPoint(x: 0, y: -list.adjustedContentInset.top), animated: false)
        try await settle { true }
        XCTAssertLessThan(try gapUnderTheLastRow(list), -1, "scrolled away from the end")
        stub.answers["/channel/feed"] = [(Data(feed([env("u_21", 21, "up", "sessions", at: 1230, ["sessions": [["name": "new"]]])]).utf8), 200)]
        await m.refresh()
        try await settle { true }
        XCTAssertEqual(m.rows.count, count)
        XCTAssertGreaterThanOrEqual(try gapUnderTheLastRow(list), -1, "a new list scrolls to the end")
        stub.answers["/channel/send"] = [(Data("{}".utf8), 409)]
        await m.requestList()
        try await settle { true }
        XCTAssertGreaterThanOrEqual(try gapUnderTheLastRow(list), -1, "a refusal's longer text is not cut off")
    }

    /// A session in the feed's list is its own button, and it picks that session for the composer.
    func testASessionInTheFeedPicksItForTheComposer() async throws {
        // SwiftUI builds its accessibility nodes only for an assistive client (as in ContextBarTests).
        let sym = try XCTUnwrap(dlsym(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW), "_AXSSetAutomationEnabled"))
        let automation = unsafeBitCast(sym, to: (@convention(c) (Bool) -> Void).self)
        automation(true)
        defer { automation(false) }
        let (_, window, _) = try await screen()
        defer { window.isHidden = true }
        func find(_ o: NSObject, _ label: String, _ depth: Int = 0) -> NSObject? {
            if o.isAccessibilityElement, o.accessibilityLabel == label { return o }
            guard depth < 60 else { return nil }
            var kids = (o.accessibilityElements as? [NSObject]) ?? []
            let n = o.accessibilityElementCount()
            if n > 0, n != NSNotFound { kids += (0..<n).compactMap { o.accessibilityElement(at: $0) as? NSObject } }
            if let v = o as? UIView { kids += v.subviews }
            return kids.lazy.compactMap { find($0, label, depth + 1) }.first
        }
        XCTAssertNotNil(find(window, "API · idle · default"))
        XCTAssertNil(find(window, "@web"))
        XCTAssertTrue(try XCTUnwrap(find(window, "web · working"), "its own element").accessibilityActivate())
        try await settle { find(window, "@web") != nil }
        XCTAssertNotNil(find(window, "@web"), "the composer's picked session")
    }

    /// Newest `sessions` list wins, for the picker.
    func testNewestSessionsListWins() {
        var s = ChannelState()
        s.add([ChannelEnvelope(id: "u_1", seq: 1, dir: "up", kind: "sessions", createdAt: 1, bodyJSON: Self.body(["sessions": [["name": "old"]]])),
               ChannelEnvelope(id: "u_2", seq: 2, dir: "up", kind: "sessions", createdAt: 2, bodyJSON: Self.body(["default": "api", "sessions": [["name": "api"], ["name": "web"]]]))])
        let list = ChannelRow.sessions(s)
        XCTAssertEqual(list.defaultName, "api")
        XCTAssertEqual(list.sessions.map(\.name), ["api", "web"])
    }

    /// A newer no_such_session receipt carries the list inline: the picker takes it, with
    /// the default name still from the newest `sessions` post.
    func testPickerTakesListFromNewerNoSuchSessionReceipt() {
        var s = ChannelState()
        s.add([ChannelEnvelope(id: "u_1", seq: 1, dir: "up", kind: "sessions", createdAt: 1,
                               bodyJSON: Self.body(["default": "a", "sessions": [["name": "a"], ["name": "b"]]])),
               ChannelEnvelope(id: "u_2", seq: 2, dir: "up", kind: "receipt", createdAt: 2,
                               bodyJSON: Self.body(["for": "m_1", "status": "no_such_session",
                                                    "sessions": [["name": "c"], ["name": "d"]]]))])
        let list = ChannelRow.sessions(s)
        XCTAssertEqual(list.defaultName, "a")
        XCTAssertEqual(list.sessions.map(\.name), ["c", "d"])
    }

    /// An older receipt's list loses to a newer `sessions` post.
    func testPickerPrefersNewerSessionsPostOverOlderReceipt() {
        var s = ChannelState()
        s.add([ChannelEnvelope(id: "u_1", seq: 1, dir: "up", kind: "receipt", createdAt: 1,
                               bodyJSON: Self.body(["for": "m_1", "status": "no_such_session",
                                                    "sessions": [["name": "c"], ["name": "d"]]])),
               ChannelEnvelope(id: "u_2", seq: 2, dir: "up", kind: "sessions", createdAt: 2,
                               bodyJSON: Self.body(["default": "a", "sessions": [["name": "a"], ["name": "b"]]]))])
        let list = ChannelRow.sessions(s)
        XCTAssertEqual(list.defaultName, "a")
        XCTAssertEqual(list.sessions.map(\.name), ["a", "b"])
    }

    // MARK: @name

    func testAtNameRouting() {
        XCTAssertEqual(Channel.route("@api revert the account", picked: nil).session, "api")
        XCTAssertEqual(Channel.route("@api revert the account", picked: nil).text, "revert the account")
        XCTAssertEqual(Channel.route(#"@"my api" go"#, picked: nil).session, "my api")
        XCTAssertEqual(Channel.route(#"@"my api" go"#, picked: nil).text, "go")
        XCTAssertNil(Channel.route("@api", picked: nil).session, "a name and no text is just text")
        XCTAssertNil(Channel.route(#"@"open go"#, picked: nil).session)
        XCTAssertNil(Channel.route("hi @api there", picked: nil).session)
        XCTAssertNil(Channel.route("@\(String(repeating: "n", count: 129)) x", picked: nil).session)
        XCTAssertEqual(Channel.route("@\(String(repeating: "n", count: 128)) x", picked: nil).session?.count, 128)
        let picked = Channel.route("@other hi", picked: "api")
        XCTAssertEqual(picked.session, "api", "the picker wins")
        XCTAssertEqual(picked.text, "@other hi")
    }

    func testTooLongTextIsNotQueued() async {
        stub.on("/channel/macs", 200, macs())
        let m = model()
        await m.open(macId: nil)
        await m.send(String(repeating: "é", count: 4001), picked: nil)
        XCTAssertTrue(m.state.outbox.isEmpty)
        await m.send(String(repeating: "e", count: 8000), picked: nil)
        XCTAssertEqual(stub.posts.count, 1)
    }

    // MARK: Mac pick

    /// A channel alert's mac_id beats the saved pick; offline, the saved pick and its cache stay.
    func testPickPrefersTheAlertsMacThenTheSavedOne() async {
        let other = String(repeating: "b", count: 64)
        stub.on("/channel/macs", 200, #"{"server_now":1,"macs":[{"mac_id":"\#(mac)","name":"studio","enabled":true},{"mac_id":"\#(other)","name":"laptop","enabled":true}]}"#)
        let m = model()
        await m.open(macId: other)
        XCTAssertEqual(m.macId, other)
        XCTAssertEqual(m.macName, "laptop")
        stub.offline = true
        let again = model()
        await again.open(macId: nil)
        XCTAssertEqual(again.macId, other)
        XCTAssertEqual(again.macName, "laptop", "the cached Mac list names it offline")
    }

    // MARK: row 9

    func testSignOutClearsChannelState() async {
        stub.on("/channel/macs", 200, macs())
        let m = model()
        await m.open(macId: nil)
        stub.offline = true
        await m.send("queued", picked: nil)
        defaults.set("keep", forKey: "unrelated")
        XCTAssertNotNil(defaults.data(forKey: ChannelStore.prefix + mac))
        let deleteAll = ShareSuggestions.deleteAll   // #2798: never the system's store
        ShareSuggestions.deleteAll = {}
        defer { ShareSuggestions.deleteAll = deleteAll }
        let account = AccountStore(stored: .some(nil), channelDefaults: defaults)
        await account.signOut()
        XCTAssertNil(defaults.data(forKey: ChannelStore.prefix + mac))
        XCTAssertNil(defaults.string(forKey: ChannelStore.selectedKey))
        XCTAssertNil(defaults.data(forKey: ChannelStore.macsKey))
        XCTAssertEqual(defaults.string(forKey: "unrelated"), "keep")
        XCTAssertEqual(ChannelStore.load(mac, defaults: defaults), ChannelState())
    }

    // MARK: push

    func testAChannelAlertRoutesToThatMacsChannel() {
        let info: [AnyHashable: Any] = ["mac_id": mac, "kind": "channel", "id": "u_1", "session": "api",
                                        "aps": ["alert": ["title": "studio", "body": "New reply"]]]
        let t = LiveTarget(userInfo: info)
        XCTAssertTrue(t.channel)
        XCTAssertNil(t.session)
        guard case .channel(let id, let tap)? = t.route(in: []) else { return XCTFail("\(String(describing: t.route(in: [])))") }
        XCTAssertEqual(id, mac)
        XCTAssertNotNil(tap)
        XCTAssertTrue(t.banners(over: LiveTarget(macId: mac, session: "api")))
        // The existing alert keeps its route: a Mac and session, no channel.
        let old = LiveTarget(userInfo: ["mac_id": mac, "session": "api"])
        XCTAssertFalse(old.channel)
        XCTAssertEqual(old.session, "api")
        XCTAssertNil(old.route(in: []))
        XCTAssertFalse(LiveTarget(userInfo: ["kind": "channel"]).channel, "no Mac is home")
    }

    func testAChannelAlertInTheForegroundPingsTheScreen() {
        let live = LiveStatus(defaults: defaults, client: { nil })
        live.presented(LiveTarget(userInfo: ["mac_id": mac, "session": "api"]))
        XCTAssertNil(live.channelPing)
        live.presented(LiveTarget(userInfo: ["mac_id": mac, "kind": "channel", "id": "u_1"]))
        XCTAssertEqual(live.channelPing?.macId, mac)
    }
}
