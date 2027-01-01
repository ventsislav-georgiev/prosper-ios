import Foundation
import XCTest
@testable import Prosper

// #3581: the rows of the Mac's PasskeyAskTests at f429e7581, but for the page's frame, `timeout` and the undecoded message; then those of
// the phone.

/// #3581: made-up bytes and hosts for the sign-in tests.
enum PasskeySample {
    static let host = "login.shop.example", q = "q-00000000-0000-4000-8000-000000000001"
    static let known = [host: "shop.example", "other.test": "other.test"]
    /// The time of every check: a whole run takes longer than a question stays open.
    static let arrived = ContinuousClock.now
    static let end = PasskeyEnd(until: nil, arrived: arrived)

    static func bytes(_ count: Int, _ first: UInt8 = 1) -> Data { Data((0..<count).map { first &+ UInt8(truncatingIfNeeded: $0) }) }

    static func text(_ data: Data) -> String {
        data.base64EncodedString().replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }

    static func raw(_ name: String = "work-vault") -> SignInTarget.Raw {
        .init(name: name, start: "https://shop.example/ui/", sites: ["shop.example", "login.shop.example"], signin: ["other.test"], parts: ["cdn.example"])
    }

    /// `change`: fields to set over a good question; nil takes the field away.
    static func question(_ change: [String: Any?] = [:], host: String = host) -> [String: Any] {
        var out: [String: Any] = ["q": q, "origin": "https://" + host, "rpId": "shop.example", "challenge": text(bytes(32)), "allow": [text(bytes(20))],
                                  "uv": "required", "until": 4_000_000_000]
        for (key, value) in change { out[key] = value }
        return out
    }

    static func ask(_ change: [String: Any?] = [:], host: String = host, known: [String: String] = known) throws -> PasskeyAsk {
        try PasskeyAsk(.init(question(change, host: host)), for: SignInTarget(raw(), for: "work-vault"), end: end, at: arrived, known: known)
    }
}

/// #3581: which questions of the Mac the person may be asked.
final class PasskeyAskTests: XCTestCase {
    private typealias S = PasskeySample

    /// `sites`: more sites of the target. `known`: nil is the real table.
    private func refusal(_ change: [String: Any?] = [:], host: String = S.host, sites: [String] = [], known: [String: String]? = S.known,
                         end: PasskeyEnd = S.end, at now: ContinuousClock.Instant = S.arrived) throws -> PasskeyAsk.Refusal? {
        var raw = S.raw()
        raw.sites += sites
        let sent = PasskeyAsk.Sent(S.question(change, host: host)), target = try SignInTarget(raw, for: raw.name)
        do throws(PasskeyAsk.Refusal) {
            _ = try PasskeyAsk(sent, for: target, end: end, at: now, known: known ?? PasskeyAsk.passkeyHosts)
            return nil
        } catch { return error }
    }

    func testAGoodQuestionKeepsWhatWasAsked() throws {
        let ask = try S.ask(["unknown": ["a": 1], "op": "get"])
        XCTAssertEqual(ask.q, S.q)
        XCTAssertEqual(ask.host, S.host)
        XCTAssertEqual(ask.rpId, "shop.example")
        XCTAssertEqual(ask.challenge, S.bytes(32))
        XCTAssertEqual(ask.keyIds, [S.bytes(20)])
        XCTAssertEqual(ask.end.secondsLeft(at: S.arrived), 180)
    }

    func testAHostIsADNSNameOfTwoLabels() {
        let long = Array(repeating: String(repeating: "a", count: 61), count: 4).joined(separator: ".")   // 247
        let label = String(repeating: "a", count: 63)
        for host in ["", ".", "example", "localhost", "a.localhost", "printer.local", "shop.example.", ".shop.example", "shop..example",
                     "192.0.2.1", "192.0.2.1.", "127.1", "2130706433", "0x7f.1", "0300.0.2.1", "192.0.2.0x1", "2001:db8::1", "[2001:db8::1]",
                     "::ffff:192.0.2.1", "shop example.test", "shop.example:443", "a@shop.example", "shop.example/a", "shop%2eexample",
                     "my_shop.example", "-a.example", "a-.example", "b\u{fc}cher.example", "\u{212a}iosk.example", "shop\u{3002}example",
                     "shop.example\0", "shop.example\n", "a\(label).example", "\(long).example"] {
            XCTAssertNil(PasskeyAsk.name(host), host)
            XCTAssertEqual(try refusal(host: host, known: [host: host]), .host, host)
        }
        for host in ["a.test", "1.shop.example", "a-b.example", "\(label).example", "\(long).test1"] {
            XCTAssertNil(try refusal(["rpId": host], host: host, sites: [host], known: [host: host]), host)
        }
    }

    func testAHostMustBeOneOfTheTargetExactly() {
        for host in ["evilshop.example", "a.login.shop.example", "login.shop.example.evil.test", "shop.test", "xn--bcher-kva.example", "cdn.example"] {
            XCTAssertEqual(try refusal(["rpId": host], host: host, known: [host: host]), .hostNotListed, host)
        }
        XCTAssertNil(try refusal(["rpId": "other.test"], host: "other.test"), "a sign-in host")
        let host = "xn--bcher-kva.example"
        XCTAssertNil(try refusal(["rpId": host], host: host, sites: [host], known: [host: host]))
    }

    func testThePasskeyHostIsTheHostOrAParentOfIt() throws {
        XCTAssertEqual(try S.ask(["rpId": S.host], known: [S.host: S.host]).rpId, S.host)
        XCTAssertEqual(try S.ask(["rpId": "SHOP.example"]).rpId, "shop.example")
        let bad: [Any?] = [nil, "", "example", ".example", "hop.example", "a.login.shop.example", "other.test", "shop.example.", ".shop.example",
                           "192.0.2.1", "https://shop.example", "shop.example:443", "\u{17f}hop.example", 7, true, NSNull(), ["shop.example"]]
        for value in bad { XCTAssertEqual(try refusal(["rpId": value]), .rpId, "\(String(describing: value))") }
        // The label border: a longer name that only ends in the same letters, also when a table would pair them.
        let evil = "evilshop.example"
        XCTAssertEqual(try refusal(host: evil, sites: [evil], known: [evil: "shop.example"]), .rpId)
    }

    func testAnEncodedParentIsAParentLikeAnyOther() {
        let host = "login.xn--bcher-kva.example"
        XCTAssertNil(try refusal(["rpId": "xn--bcher-kva.example"], host: host, sites: [host], known: [host: "xn--bcher-kva.example"]))
        XCTAssertEqual(try refusal(["rpId": "xn--kva.example"], host: host, sites: [host], known: [host: "xn--kva.example"]), .rpId)
    }

    func testAKeyIdNamedTwiceIsKeptOnce() throws {
        let ids = [S.bytes(8), S.bytes(9), S.bytes(8), S.bytes(7)].map(S.text)
        XCTAssertEqual(try S.ask(["allow": ids]).keyIds.map(\.count), [8, 9, 7], "in the order of the page")
    }

    func testSizesAtTheirLimitAndOnePast() {
        for (count, want) in [(0, .challenge), (15, .challenge), (16, nil), (1024, nil), (1025, .challenge), (1030, .challenge)] as [(Int, PasskeyAsk.Refusal?)] {
            XCTAssertEqual(try refusal(["challenge": S.text(S.bytes(count))]), want, "challenge \(count)")
        }
        for (count, want) in [(0, .keyIds), (1, nil), (1023, nil), (1024, .keyIds), (1030, .keyIds)] as [(Int, PasskeyAsk.Refusal?)] {
            XCTAssertEqual(try refusal(["allow": [S.text(S.bytes(count))]]), want, "key id \(count)")
        }
        for (count, want) in [(0, nil), (64, nil), (65, .keyIds)] as [(Int, PasskeyAsk.Refusal?)] {
            XCTAssertEqual(try refusal(["allow": (0..<count).map { S.text(S.bytes(8, UInt8($0))) }]), want, "\(count) key ids")
        }
    }

    /// What is too long is not decoded at all, and the checks hold for a question that was stored and read again.
    func testSizesAreCheckedBeforeAndAfterTheDecoding() throws {
        XCTAssertNil(PasskeyAsk.Sent(S.question(["challenge": S.text(S.bytes(2000))])).challenge)
        XCTAssertNil(PasskeyAsk.Sent(S.question(["allow": [S.text(S.bytes(2000))]])).allow)
        XCTAssertNil(PasskeyAsk.Sent(S.question(["allow": Array(repeating: "AA", count: 65)])).allow)
        let target = try SignInTarget(S.raw(), for: "work-vault")
        var sent = PasskeyAsk.Sent(S.question())
        sent = try JSONDecoder().decode(PasskeyAsk.Sent.self, from: JSONEncoder().encode(sent))
        XCTAssertEqual(try PasskeyAsk(sent, for: target, end: S.end, at: S.arrived, known: S.known), try S.ask())
        sent.allow = Array(repeating: S.bytes(8), count: 65)
        XCTAssertThrowsError(try PasskeyAsk(sent, for: target, end: S.end, at: S.arrived, known: S.known)) { XCTAssertEqual($0 as? PasskeyAsk.Refusal, .keyIds) }
    }

    func testAWrongTypeIsARefusal() {
        for body in [NSNull(), "text", 7, true, [S.question()]] as [Any] {
            XCTAssertEqual(PasskeyAsk.Sent(body), PasskeyAsk.Sent([String: Any]()), "\(type(of: body))")
        }
        let good = S.text(S.bytes(32))
        for value in [nil, NSNull(), 7, true, [good], ["0": 1], "\(good)=", "\(good)\n", " \(good)", "+\(good.dropFirst())",
                      "/\(good.dropFirst())", "\u{e4}\(good.dropFirst())", String(repeating: "A", count: 33)] as [Any?] {
            XCTAssertEqual(try refusal(["challenge": value]), .challenge, "\(String(describing: value))")
        }
        for value in [nil, NSNull(), 7, true, good, ["0": good], [7], [NSNull()], [good, 7], [[good]], ["a b="]] as [Any?] {
            XCTAssertEqual(try refusal(["allow": value]), .keyIds, "\(String(describing: value))")
        }
    }

    // MARK: the phone's own rows

    func testAnOriginIsWrittenAsABrowserWritesIt() {
        for origin in [nil, NSNull(), 7, "", S.host, "http://\(S.host)", "HTTPS://\(S.host)", "https:/\(S.host)", " https://\(S.host)", "wss://\(S.host)"] as [Any?] {
            XCTAssertEqual(try refusal(["origin": origin]), .scheme, "\(String(describing: origin))")
        }
        for origin in ["https://", "https://\(S.host):443", "https://\(S.host):8443", "https://\(S.host)/", "https://\(S.host)/a", "https://\(S.host)?a",
                       "https://LOGIN.shop.example", "https://\(S.host).", "https://me@\(S.host)", "https://192.0.2.1"] {
            XCTAssertEqual(try refusal(["origin": origin]), .host, origin)
            XCTAssertNil(PasskeyAsk.host(of: origin), origin)
        }
        XCTAssertEqual(PasskeyAsk.host(of: "https://else.test"), "else.test", "for the card, whoever asks")
        XCTAssertNil(PasskeyAsk.host(of: "http://else.test"))
    }

    /// The real table, whole: a host that is added shows up here.
    func testOnlyThePairsOfTheTablePass() {
        let google = "accounts.google.com", demo = "webauthn.io"
        XCTAssertEqual(PasskeyAsk.passkeyHosts, [google: "google.com", demo: demo])
        var raw = S.raw()
        raw.signin = [google, demo, "evilgoogle.com"]
        func ask(_ host: String, _ rpId: String) -> PasskeyAsk.Refusal? {
            do { _ = try PasskeyAsk(.init(S.question(["rpId": rpId], host: host)), for: SignInTarget(raw, for: raw.name), end: S.end, at: S.arrived); return nil } catch { return error as? PasskeyAsk.Refusal }
        }
        XCTAssertNil(ask(google, "google.com"))
        XCTAssertNil(ask(demo, demo))
        XCTAssertEqual(ask(google, google), .rpIdNotPaired, "a right parent, but not the pair")
        XCTAssertEqual(ask(google, "com"), .rpId)
        XCTAssertEqual(ask(google, demo), .rpId)
        XCTAssertEqual(ask("evilgoogle.com", "google.com"), .hostNotKnown)
        XCTAssertEqual(ask("shop.example", "shop.example"), .hostNotKnown, "of the target, and not in the table")
    }

    func testTheNameOfAQuestion() throws {
        let bare = String(S.q.dropFirst(2))
        for q in [nil, NSNull(), 7, "", "q-", bare, "Q-\(bare)", "q-\(bare) ", "q-\(bare)0", "q-{\(bare)}", "q-" + String(repeating: "z", count: 36)] as [Any?] {
            XCTAssertEqual(try refusal(["q": q]), .q, "\(String(describing: q))")
        }
        XCTAssertEqual(try S.ask(["q": "q-ABCDEF00-0000-4000-8000-000000000001"]).q, "q-abcdef00-0000-4000-8000-000000000001")
    }

    func testOnlyAPersonWhoIsVerified() {
        for uv in [nil, NSNull(), true, "", "preferred", "discouraged", "Required"] as [Any?] { XCTAssertEqual(try refusal(["uv": uv]), .uv, "\(String(describing: uv))") }
    }

    func testHowLongTheQuestionMayStayOpen() {
        let now = 1_800_000_000, date = Date(timeIntervalSince1970: Double(now))
        // The phone's clock an hour behind makes `until` far away, and an hour ahead makes it past.
        for (until, want) in [(nil, 180), (now + 60, 60), (now + 180, 180), (now + 181, 180), (now + 3600, 180), (Int.max, 180),
                              (now, 180), (now - 1, 180), (now - 3600, 180), (0, 180), (-5, 180), (Int.min, 180)] as [(Int?, Double)] {
            let end = PasskeyEnd(until: until, arrived: S.arrived, date: date)
            XCTAssertEqual(end.secondsLeft(at: S.arrived), want, "\(String(describing: until))")
            XCTAssertEqual(try refusal(end: end, at: S.arrived + .seconds(want - 1)), nil)
            XCTAssertEqual(try refusal(end: end, at: S.arrived + .seconds(want)), .noTimeLeft)
        }
        XCTAssertNil(S.end.secondsLeft(at: S.arrived - .seconds(1)), "the phone was restarted")
        for until in [NSNull(), "1800000000", true, 1.5] as [Any] { XCTAssertNil(PasskeyAsk.Sent(S.question(["until": until])).until, "\(until)") }
        XCTAssertEqual(PasskeyAsk.Sent(S.question(["until": now])).until, now)
    }

    /// Kept over an end of the app.
    func testAnEndThatWasStoredIsTheSame() throws {
        XCTAssertEqual(try JSONDecoder().decode(PasskeyEnd.self, from: JSONEncoder().encode(S.end)), S.end)
    }

    func testWhatTheScreenSays() {
        let want: [PasskeyAsk.Refusal: SignInText] = [.hostNotListed: .notInTarget, .hostNotKnown: .hostNotKnown, .noTimeLeft: .timedOut]
        for refusal in PasskeyAsk.Refusal.allCases { XCTAssertEqual(refusal.text, want[refusal] ?? .questionDoesNotFit, refusal.rawValue) }
        for refusal in PasskeyAnswer.Refusal.allCases { XCTAssertEqual(refusal.text, refusal == .late ? .timedOut : .answerDoesNotFit, refusal.rawValue) }
    }
}
