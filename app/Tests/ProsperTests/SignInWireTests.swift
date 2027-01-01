import CryptoKit
import Foundation
import XCTest
@testable import Prosper

/// #3581: the words of frame 0x36. The replies are written as the Mac's WebSignInFrame at f429e7581 writes them.
final class SignInWireTests: XCTestCase {
    private typealias S = PasskeySample
    private static let hash = S.text(S.bytes(32))

    private func json(_ fields: Any) -> Data { try! JSONSerialization.data(withJSONObject: fields) }
    private func said(_ request: SignInRequest) -> NSDictionary? { (try? JSONSerialization.jsonObject(with: request.payload)) as? NSDictionary }
    private func golden(_ hex: String) throws -> NSDictionary {
        let digits = Array(hex), bytes = stride(from: 0, to: digits.count, by: 2).compactMap { UInt8(String(digits[$0...$0 + 1]), radix: 16) }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(bytes)) as? NSDictionary)
    }
    private func refusal<T>(_ read: () throws -> T) -> SignInRefusal? {
        do { _ = try read(); return nil } catch { return error as? SignInRefusal }
    }
    private func status(_ change: [String: Any?] = [:]) throws -> SignInStatus {
        var out: [String: Any] = ["v": 1, "id": "si-1", "n": 3, "state": "page", "until": 1_800_000_300]
        for (key, value) in change { out[key] = value }
        return try SignInWire.status(0x14, json(out), of: "si-1")
    }
    private func answer() throws -> PasskeyAnswer {
        let client = #"{"type":"webauthn.get","challenge":"\#(S.text(S.bytes(32)))","origin":"https://\#(S.host)","crossOrigin":false}"#
        let data = Data(SHA256.hash(data: Data("shop.example".utf8))) + [0x1D, 0, 0, 0, 0]
        return try PasskeyAnswer(.init(keyId: S.bytes(20), clientDataJSON: Data(client.utf8), authenticatorData: data, signature: Data([0x30, 68]) + S.bytes(68),
                                       userHandle: S.bytes(16)), for: S.ask(), at: S.arrived)
    }

    // MARK: requests

    /// The payloads of the Mac's golden samples 48 and 49, and 51.
    func testTheGoldenSamples() throws {
        XCTAssertEqual(said(.list), try golden("7b2276223a312c22646f223a226c697374227d"))
        let word = try XCTUnwrap(SignInConfirmation(.confirmed(String(repeating: "A", count: 43))))
        XCTAssertEqual(said(.confirmed(word)), try golden("7b2276223a312c22646f223a22636f6e6669726d6564222c226b6579223a2241414141414141414141414141414141414141414141414141414141414141414141414141414141414141227d"))
        XCTAssertEqual(SignInWire.type, 0x36)
        XCTAssertEqual(SignInWire.maxSize, 0x10000, "sample 50 is one byte over it")
    }

    func testWhatEachRequestSays() throws {
        let target = try SignInTarget(S.raw(), for: "work-vault"), answer = try answer(), raw = answer.raw
        let rows: [(SignInRequest, [String: Any])] = [
            (.open(id: "si-1", target), ["do": "open", "id": "si-1", "target": ["name": "work-vault", "start": "https://shop.example/ui/", "sites": ["shop.example", "login.shop.example"],
                                                                              "signin": ["other.test"], "parts": ["cdn.example"], "strict": true] as [String: Any]]),
            (.wait(id: "si-1", seen: nil), ["do": "wait", "id": "si-1"]), (.wait(id: "si-1", seen: 4), ["do": "wait", "id": "si-1", "seen": 4]),
            (.answer(id: "si-1", answer), ["do": "answer", "id": "si-1", "q": S.q, "key": S.text(raw.keyId), "clientDataJSON": S.text(raw.clientDataJSON),
                                           "authenticatorData": S.text(raw.authenticatorData), "signature": S.text(raw.signature), "userHandle": S.text(S.bytes(16))]),
            (.refuse(id: "si-1", .short), ["do": "refuse", "id": "si-1", "quiet": "15m"]), (.refuse(id: "si-1", .day), ["do": "refuse", "id": "si-1", "quiet": "day"]),
            (.cannot(id: "si-1", q: S.q, .noPasskey), ["do": "refuse", "id": "si-1", "q": S.q, "why": "no_passkey"]),
            (.cannot(id: "si-1", q: S.q, .notASite), ["do": "refuse", "id": "si-1", "q": S.q, "why": "not_a_site"]),
            (.end(login: "lo-1"), ["do": "end", "login": "lo-1"]), (.endAll, ["do": "end", "all": true]), (.switchOff, ["do": "switch", "on": false]),
        ]
        for (request, want) in rows {
            XCTAssertEqual(said(request), want.merging(["v": 1]) { $1 } as NSDictionary)
            XCTAssertEqual(request.payload, request.payload)
            XCTAssertLessThanOrEqual(request.payload.count, SignInWire.maxSize)
        }
        // A truth value, not a number: the Mac refuses 1.
        XCTAssertTrue(String(decoding: SignInRequest.endAll.payload, as: UTF8.self).contains("true"))
    }

    func testHowLongARequestWaits() throws {
        XCTAssertEqual(SignInRequest.wait(id: "si-1", seen: 1).limit, .seconds(25))
        for request in [.list, .endAll, .refuse(id: "si-1", .short), .answer(id: "si-1", try answer())] as [SignInRequest] { XCTAssertEqual(request.limit, .seconds(10)) }
    }

    /// "" turns the switch on the Mac off and ends every login.
    func testOnlyAKnownNoTakesTheWordBack() {
        XCTAssertEqual(SignInConfirmation(.notConfirmed)?.key, "")
        XCTAssertEqual(SignInConfirmation(.confirmed(Self.hash))?.key, Self.hash)
        XCTAssertNil(SignInConfirmation(.unreadable))
        XCTAssertNil(SignInConfirmation(.noRecord))
        // The last character holds two bits that count for nothing: a second way to write the same 32 bytes.
        let other = String(repeating: "A", count: 42)
        XCTAssertEqual(PasskeyAsk.bytes(other + "B"), PasskeyAsk.bytes(other + "A"))
        XCTAssertNil(SignInConfirmation(.confirmed(other + "B")))
        for wrong in ["", " ", String(Self.hash.dropLast()), Self.hash + "A", String(Self.hash.dropLast()) + "=", String(Self.hash.dropLast()) + "+", String(repeating: "\u{e9}", count: 21) + "a"] {
            XCTAssertNil(SignInConfirmation(.confirmed(wrong)), wrong)
        }
    }

    // MARK: replies

    func testEveryState() throws {
        let rows: [(String, SignInState, Bool, SignInText)] = [
            ("waiting", .waiting, false, .waiting), ("page", .page, false, .onItsWay), ("question", .question, false, .question), ("sent", .sent, false, .sent),
            ("signed_in", .signedIn, false, .signedIn), ("refused", .refused, true, .refused), ("timed_out", .timedOut, true, .timedOut),
            ("no_passkey", .noPasskey, true, .noPasskey), ("not_a_site", .notASite, true, .notASite), ("failed", .failed, true, .failed), ("gone", .gone, true, .over),
            ("resting", .unknown, true, .over), ("", .unknown, true, .over), ("Page", .unknown, true, .over),
        ]
        XCTAssertEqual(Set(rows.map(\.1)), Set(SignInState.allCases))
        for (word, state, isOver, text) in rows {
            let got = try status(["state": word])
            XCTAssertEqual(got.state, state, word)
            XCTAssertEqual(got.state.isOver, isOver, word)
            XCTAssertEqual(got.text, text, word)
            XCTAssertEqual(try status(["state": word, "person": true]).text, isOver || state == .signedIn ? text : .person, word)
        }
    }

    func testAStatus() throws {
        let got = try status(["more": [1]])
        XCTAssertEqual([got.n, got.until], [3, 1_800_000_300])
        XCTAssertFalse(got.person)
        XCTAssertNil(try status(["until": nil]).until, "in line")
        for person in [1, "true", NSNull(), false] as [Any] { XCTAssertFalse(try status(["person": person]).person, "\(person)") }
        for change in [["id": nil], ["id": "si-2"], ["id": 1], ["n": nil], ["n": "3"], ["n": true], ["n": 1.5], ["state": nil], ["state": 1],
                       ["v": nil], ["v": 2], ["v": "1"], ["v": true]] as [[String: Any?]] {
            XCTAssertEqual(refusal { try self.status(change) }, SignInRefusal(.unreadable), "\(change)")
        }
    }

    func testAQuestionComesWithItsStateAlone() throws {
        let got = try status(["state": "question", "question": S.question()])
        XCTAssertEqual(got.question, PasskeyAsk.Sent(S.question()))
        XCTAssertNil(try status(["state": "question"]).question, "the reply to `open` and `answer` has none")
        for state in ["page", "sent", "signed_in", "gone", "resting"] { XCTAssertNil(try status(["state": state, "question": S.question()]).question, state) }
        // One that cannot be read is still a question, so that the phone can refuse it.
        XCTAssertNotNil(try status(["state": "question", "question": "what"]).question)
    }

    func testTheList() throws {
        let request: [String: Any] = ["id": "si-1", "kind": "passkey", "target": "work-vault", "session": "api", "asked": 1_800_000_000, "until": 1_800_001_800, "state": "waiting"]
        let login: [String: Any] = ["id": "lo-1", "target": "work-vault", "session": "api", "since": 1_800_000_000, "until": 1_800_028_800, "state": "signed_in"]
        func list(_ requests: Any?, _ logins: Any?) throws -> SignInList {
            var out: [String: Any] = ["v": 1, "on": true]
            (out["requests"], out["logins"]) = (requests, logins)
            return try SignInWire.list(0x14, self.json(out))
        }
        func with(_ row: [String: Any], _ key: String, _ value: Any?) -> [String: Any] { var row = row; row[key] = value; return row }
        let got = try list([request, with(with(request, "id", "si-2"), "until", nil)], [login])
        XCTAssertEqual(got.requests, [.init(id: "si-1", target: "work-vault", session: "api", asked: 1_800_000_000, state: .waiting, until: 1_800_001_800),
                                      .init(id: "si-2", target: "work-vault", session: "api", asked: 1_800_000_000, state: .waiting, until: nil)])
        XCTAssertEqual(got.logins, [.init(id: "lo-1", target: "work-vault", session: "api", state: .signedIn, since: 1_800_000_000, until: 1_800_028_800)])
        XCTAssertEqual(try list([Any](), [Any]()), SignInList(requests: [], logins: []))
        XCTAssertEqual(try list([with(request, "kind", "other"), request], [Any]()).requests.map(\.id), ["si-1"], "of a later version")
        XCTAssertEqual(try list([Any](), [with(login, "state", "gone")]).logins.map(\.state), [.gone], "it could not be closed, and stays in the list")
        for key in ["id", "target", "session", "state"] {
            for value in [nil, 1, NSNull()] as [Any?] {
                XCTAssertEqual(refusal { try list([with(request, key, value)], [Any]()) }?.code, .unreadable, key)
                XCTAssertEqual(refusal { try list([Any](), [login, with(login, key, value)]) }?.code, .unreadable, key)
            }
        }
        for (key, value) in [("id", "a b"), ("target", "work\nvault"), ("target", "")] { XCTAssertEqual(refusal { try list([with(request, key, value)], [Any]()) }?.code, .unreadable) }
        XCTAssertEqual(refusal { try list([with(request, "kind", nil)], [Any]()) }?.code, .unreadable)
        XCTAssertEqual(refusal { try list([with(request, "asked", nil)], [Any]()) }?.code, .unreadable)
        XCTAssertEqual(refusal { try list([Any](), [with(login, "since", nil)]) }?.code, .unreadable)
        XCTAssertEqual(refusal { try list([request, with(request, "target", "other")], [Any]()) }?.code, .unreadable, "the same id twice")
        XCTAssertEqual(refusal { try list([Any](), [login, with(login, "target", "other")]) }?.code, .unreadable, "the same id twice")
        XCTAssertNoThrow(try list([request], [with(login, "id", "si-1")]), "a request and a login may share one")
        for wrong in [(nil, [Any]()), ([Any](), nil), ([1], [Any]())] as [(Any?, Any?)] { XCTAssertEqual(refusal { try list(wrong.0, wrong.1) }?.code, .unreadable) }
        let name = "a\u{202E}pi\n\u{2028}\u{200B}" + String(repeating: "x", count: 100)
        XCTAssertEqual(try list([with(request, "session", name)], [Any]()).requests.first?.session, "api" + String(repeating: "x", count: 61))
    }

    func testTheSmallReplies() throws {
        let some = try SignInWire.ended(0x14, json(["v": 1, "ended": 1, "left": 2])), all = try SignInWire.ended(0x14, json(["v": 1, "ended": 1, "left": 0]))
        XCTAssertEqual(some, SignInEnded(ended: 1, left: 2))
        XCTAssertEqual([some.text, all.text], [.endFailed, .over])
        for wrong in [["ended": 1], ["left": 0], ["ended": "1", "left": 0], ["ended": 1, "left": -1], ["ended": -1, "left": 0]] as [[String: Any]] {
            XCTAssertEqual(refusal { try SignInWire.ended(0x14, self.json(wrong.merging(["v": 1]) { $1 })) }?.code, .unreadable, "\(wrong)")
        }
        XCTAssertNoThrow(try SignInWire.switchedOff(0x14, json(["v": 1, "on": false])))
        for on in [true, 0, "false"] as [Any] { XCTAssertEqual(refusal { try SignInWire.switchedOff(0x14, self.json(["v": 1, "on": on])) }?.code, .unreadable, "\(on)") }
        for word in SignInConfirmed.allCases { XCTAssertEqual(try SignInWire.confirmed(0x14, json(["v": 1, "confirmed": word.rawValue])), word) }
        for word in ["maybe", "", 1] as [Any] { XCTAssertEqual(refusal { try SignInWire.confirmed(0x14, self.json(["v": 1, "confirmed": word])) }?.code, .unreadable, "\(word)") }
    }

    func testEveryCode() {
        let rows: [(String?, String?, SignInRefusal.Code, SignInText)] = [
            ("off", nil, .off, .off), ("off", "other_key", .off, .otherKey), ("gone", nil, .gone, .over), ("other_device", nil, .otherDevice, .otherDevice),
            ("busy", nil, .busy, .busy), ("too_large", nil, .tooLarge, .general), ("version", nil, .version, .updateMac),
            ("bad_request", nil, .badRequest, .general), ("bad_request", "only_off", .badRequest, .general), ("bad_request", "never", .badRequest, .targetNever),
            ("bad_request", "start", .badRequest, .targetRefused), ("bad_request", "challenge", .badRequest, .answerRefused),
            (nil, nil, .other, .general), ("later", nil, .other, .general), ("", nil, .other, .general), (" ", nil, .other, .general),
        ]
        XCTAssertEqual(Set(rows.map(\.2)).union([.unreadable]), Set(SignInRefusal.Code.allCases))
        for (code, why, want, text) in rows {
            var out = ["message": "made up"]
            (out["code"], out["why"]) = (code, why)
            let got = refusal { try SignInWire.list(0x13, self.json(out)) }
            XCTAssertEqual(got, SignInRefusal(want, why: why), "\(code ?? "none")")
            XCTAssertEqual(got?.text, text, "\(code ?? "none") \(why ?? "")")
        }
        for why in [1, "two words", String(repeating: "a", count: 65)] as [Any] {
            XCTAssertEqual(refusal { try SignInWire.list(0x13, self.json(["code": "off", "why": why])) }, SignInRefusal(.off), "\(why)")
        }
        XCTAssertEqual(SignInRefusal(.unreadable).text, .general)
    }

    func testWhatIsNoReply() {
        let good = json(["v": 1, "requests": [Any](), "logins": [Any]()] as [String: Any])
        XCTAssertNil(refusal { try SignInWire.list(0x14, good) })
        XCTAssertNil(refusal { try SignInWire.list(0x14, good + Data(repeating: 0x20, count: 65_536 - good.count)) }, "at the limit")
        XCTAssertEqual(refusal { try SignInWire.list(0x14, good + Data(repeating: 0x20, count: 65_537 - good.count)) }?.code, .unreadable)
        for type in [0x10, 0x11, 0x18, 0x36] as [UInt8] { XCTAssertEqual(refusal { try SignInWire.list(type, good) }?.code, .unreadable) }
        for text in ["", "null", "[]", "{", "\"a\""] {
            for type in [0x13, 0x14] as [UInt8] { XCTAssertEqual(refusal { try SignInWire.list(type, Data(text.utf8)) }?.code, .unreadable, text) }
        }
    }

    // MARK: nothing is written out

    func testNoTextShowsWhatAValueHolds() throws {
        let sent = PasskeyAsk.Sent(S.question()), target = try SignInTarget(S.raw(), for: "work-vault"), answer = try answer()
        let status = SignInStatus(id: "si-1", n: 1, state: .question, until: 1, person: false, question: sent)
        let list = SignInList(requests: [.init(id: "si-1", target: "work-vault", session: "api", asked: 1, state: .waiting, until: nil)],
                              logins: [.init(id: "lo-1", target: "work-vault", session: "api", state: .signedIn, since: 1, until: nil)])
        let key = SignInMacKey.confirmed(Self.hash), word = try XCTUnwrap(SignInConfirmation(key))
        let requests: [SignInRequest] = [.open(id: "si-1", target), .answer(id: "si-1", answer), .cannot(id: "si-1", q: S.q, .notASite), .confirmed(word)]
        let values: [Any] = [sent, target, target.raw, answer, answer.raw, status, list, list.requests[0], list.logins[0], key, word] + requests
        XCTAssertEqual("\(sent)", "Sent(origin: 26, rpId: 12, challenge: 32, allow: 1)")
        for value in values {
            var dumped = ""
            dump(value, to: &dumped)
            dump([value], to: &dumped)
            for text in ["\(value)", String(reflecting: value), String(describing: Optional(value)), "\([value])", dumped] {
                for secret in ["shop", "example", "https", "webauthn", "work-vault", "api", "si-1", "lo-1", S.q, Self.hash, S.text(S.bytes(20)), "bytes", "0x"] {
                    XCTAssertFalse(text.contains(secret), "\(type(of: value)) shows \(secret)")
                }
            }
            XCTAssertTrue(Mirror(reflecting: value).children.allSatisfy { $0.value is Int }, "\(type(of: value))")
        }
    }
}
