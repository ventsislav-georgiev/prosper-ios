import Foundation

// #3581: the words of frame 0x36, as the Mac's ProsperWebBlock/WebSignInFrame.swift at f429e7581 reads and writes them
// (docs/protocol/remote-frames.md, "0x36 signIn"). Bytes in, bytes out: no socket, no store.

/// #3581: what a screen says. Only the keys; the texts stand with the screens.
enum SignInText: String, Sendable, CaseIterable {
    // How a sign-in stands.
    case waiting, onItsWay, question, sent, signedIn, refused, timedOut, noPasskey, notASite, failed, over, person
    // What the Mac refuses.
    case off, otherKey, otherDevice, busy, updateMac, targetNever, targetRefused, answerRefused, general
    // What the phone refuses.
    case notInTarget, hostNotKnown, questionDoesNotFit, answerDoesNotFit
    /// `end` left something open.
    case endFailed
}

/// #3581: how a sign-in stands. A word this version does not know is an end.
enum SignInState: String, Sendable, CaseIterable {
    case waiting, page, question, sent
    case signedIn = "signed_in"
    case refused
    case timedOut = "timed_out"
    case noPasskey = "no_passkey"
    case notASite = "not_a_site"
    case failed, gone
    /// Never on the wire.
    case unknown = ""

    init(word: String) { self = Self(rawValue: word) ?? .unknown }

    /// Nothing comes after it.
    var isOver: Bool {
        switch self {
        case .waiting, .page, .question, .sent, .signedIn: false
        case .refused, .timedOut, .noPasskey, .notASite, .failed, .gone, .unknown: true
        }
    }

    var text: SignInText {
        switch self {
        case .waiting: .waiting
        case .page: .onItsWay
        case .question: .question
        case .sent: .sent
        case .signedIn: .signedIn
        case .refused: .refused
        case .timedOut: .timedOut
        case .noPasskey: .noPasskey
        case .notASite: .notASite
        case .failed: .failed
        case .gone, .unknown: .over
        }
    }
}

/// #3581: why a request was not done.
struct SignInRefusal: Error, Equatable, Sendable {
    enum Code: String, Sendable, CaseIterable {
        case off, gone
        case otherDevice = "other_device"
        case busy
        case tooLarge = "too_large"
        case badRequest = "bad_request"
        case version
        /// A refusal with no code, or with one this version does not know. Never on the wire.
        case other = ""
        /// What came is no reply to what was asked. Never on the wire.
        case unreadable = " "
    }

    let code: Code
    /// One word more, when the Mac sent one and it is a word.
    var why: String?

    init(_ code: Code, why: String? = nil) { (self.code, self.why) = (code, why) }

    var text: SignInText {
        switch code {
        case .off: why == "other_key" ? .otherKey : .off
        case .gone: .over
        case .otherDevice: .otherDevice
        case .busy: .busy
        case .version: .updateMac
        case .badRequest:
            switch why {
            case SignInTarget.Refusal.never.rawValue?: .targetNever
            case let why? where SignInTarget.Refusal(rawValue: why) != nil: .targetRefused
            case let why? where PasskeyAnswer.Refusal(rawValue: why) != nil: .answerRefused
            default: .general
            }
        case .tooLarge, .other, .unreadable: .general
        }
    }
}

extension PasskeyAsk.Refusal {
    var text: SignInText {
        switch self {
        case .hostNotListed: .notInTarget
        case .hostNotKnown: .hostNotKnown
        case .noTimeLeft: .timedOut
        case .q, .scheme, .host, .rpId, .rpIdNotPaired, .challenge, .keyIds, .uv: .questionDoesNotFit
        }
    }
}

extension PasskeyAnswer.Refusal {
    var text: SignInText { self == .late ? .timedOut : .answerDoesNotFit }
}

/// #3581: what this phone knows of the key of a Mac. "No record" and "could not be read" must never pass for "not confirmed".
enum SignInMacKey: Sendable, PasskeyPrivate {
    /// The hash the person confirmed: the `tls` of the 0x18.
    case confirmed(String)
    /// A record was read, and it says that the person has not confirmed this Mac, or took it back.
    case notConfirmed
    case noRecord, unreadable

    var sizes: KeyValuePairs<String, Int> { if case .confirmed(let hash) = self { ["hash": hash.utf8.count] } else { ["hash": 0] } }
}

/// #3581: what `confirmed` says. "" turns the switch on the Mac off and ends every login, so it comes from `.notConfirmed` alone. nil:
/// say nothing at all. A hash that is not one counts as not readable.
struct SignInConfirmation: Equatable, Sendable, PasskeyPrivate {
    let key: String
    var sizes: KeyValuePairs<String, Int> { ["key": key.utf8.count] }

    init?(_ known: SignInMacKey) {
        switch known {
        case .confirmed(let hash):
            // SHA-256 as base64url without padding, in the one way to write it.
            guard let bytes = PasskeyAsk.bytes(hash), bytes.count == 32, PasskeyAsk.text(bytes) == hash else { return nil }
            key = hash
        case .notConfirmed: key = ""
        case .noRecord, .unreadable: return nil
        }
    }
}

/// #3581: one request. The same one gives the same bytes each time, so it can be sent again on a new connection.
enum SignInRequest: Sendable, PasskeyPrivate {
    /// How long the whole Mac asks nothing more: for any target, and what stands in line is refused as well.
    enum Quiet: String, Sendable, CaseIterable {
        case short = "15m", day
    }
    /// Why the phone does not answer a question. Nothing goes quiet.
    enum Cannot: String, Sendable, CaseIterable {
        case noPasskey = "no_passkey", notASite = "not_a_site"
    }

    case list
    case open(id: String, SignInTarget)
    /// `seen`: the last `n`. nil: answer at once.
    case wait(id: String, seen: Int?)
    /// Only a checked answer, with the `q` it was checked with.
    case answer(id: String, PasskeyAnswer)
    case refuse(id: String, Quiet)
    case cannot(id: String, q: String, Cannot)
    case end(login: String), endAll
    /// Only the Mac turns it on.
    case switchOff
    case confirmed(SignInConfirmation)

    /// The payload of the 0x36.
    var payload: Data {
        var fields: [String: Any] = ["v": SignInWire.version]
        switch self {
        case .list: fields["do"] = "list"
        case .open(let id, let target):
            let raw = target.raw
            fields.merge(["do": "open", "id": id, "target": ["name": raw.name, "start": raw.start, "sites": raw.sites, "signin": raw.signin,
                                                             "parts": raw.parts, "strict": raw.strict] as [String: Any]]) { $1 }
        case .wait(let id, let seen):
            fields.merge(["do": "wait", "id": id]) { $1 }
            fields["seen"] = seen
        case .answer(let id, let answer):
            let raw = answer.raw
            fields.merge(["do": "answer", "id": id, "q": answer.q, "key": PasskeyAsk.text(raw.keyId), "clientDataJSON": PasskeyAsk.text(raw.clientDataJSON),
                          "authenticatorData": PasskeyAsk.text(raw.authenticatorData), "signature": PasskeyAsk.text(raw.signature)]) { $1 }
            fields["userHandle"] = raw.userHandle.map(PasskeyAsk.text)
        case .refuse(let id, let quiet): fields.merge(["do": "refuse", "id": id, "quiet": quiet.rawValue]) { $1 }
        case .cannot(let id, let q, let why): fields.merge(["do": "refuse", "id": id, "q": q, "why": why.rawValue]) { $1 }
        case .end(let login): fields.merge(["do": "end", "login": login]) { $1 }
        case .endAll: fields.merge(["do": "end", "all": true]) { $1 }
        case .switchOff: fields.merge(["do": "switch", "on": false]) { $1 }
        case .confirmed(let word): fields.merge(["do": "confirmed", "key": word.key]) { $1 }
        }
        // Texts, whole numbers and truth values only: this cannot fail.
        return try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// How long to wait for the reply. A Mac that does not know the frame says nothing; `wait` itself may take 20 s.
    var limit: Duration { if case .wait = self { .seconds(25) } else { .seconds(10) } }

    /// Not even the word of the request: it is the payload that must not be written out.
    var sizes: KeyValuePairs<String, Int> { ["payload": payload.count] }
}

/// #3581: how one request stands.
struct SignInStatus: Equatable, Sendable, PasskeyPrivate {
    let id: String
    /// Grows with each change; the `seen` of the next `wait`.
    let n: Int
    let state: SignInState
    /// In seconds since 1970, by the Mac's clock.
    let until: Int?
    /// The page wants a person at the Mac.
    let person: Bool
    /// Not checked yet (PasskeyAsk). Only with the state `question`, and only in the reply to `wait`: the other replies can say
    /// `question` without one.
    let question: PasskeyAsk.Sent?

    var text: SignInText { person && !state.isOver && state != .signedIn ? .person : state.text }
    var sizes: KeyValuePairs<String, Int> { ["n": n, "question": question == nil ? 0 : 1] }
}

/// #3581: what the Mac has open, and what is signed in there.
struct SignInList: Equatable, Sendable, PasskeyPrivate {
    struct Request: Equatable, Identifiable, Sendable, PasskeyPrivate {
        let id, target, session: String, asked: Int, state: SignInState, until: Int?
        var sizes: KeyValuePairs<String, Int> { ["asked": asked] }
    }
    /// One whose state is an end could not be closed on the Mac. It has no way to the network, and `end` tries again.
    struct Login: Equatable, Identifiable, Sendable, PasskeyPrivate {
        let id, target, session: String, state: SignInState, since: Int, until: Int?
        var sizes: KeyValuePairs<String, Int> { ["since": since] }
    }

    /// The one whose turn it is first.
    let requests: [Request], logins: [Login]
    var sizes: KeyValuePairs<String, Int> { ["requests": requests.count, "logins": logins.count] }
}

/// #3581: what `end` came to.
struct SignInEnded: Equatable, Sendable {
    /// `left`: could not be closed, and stand in the list still.
    let ended, left: Int
    var text: SignInText { left > 0 ? .endFailed : .over }
}

enum SignInConfirmed: String, Sendable, CaseIterable {
    /// The person has to turn it on at the Mac.
    case offered
    /// This phone is the one that was let in.
    case on
    case none
}

/// #3581: reading the replies. Each takes the frame that came: 0x14 is a yes, 0x13 a refusal, anything else no reply.
enum SignInWire {
    static let type: UInt8 = 0x36, yes: UInt8 = 0x14, no: UInt8 = 0x13
    static let version = 1
    /// The word in the `ops` of the 0x18 that came on this very connection to 8772. Without it no 0x36 is sent.
    static let op = "signin_passkey"
    /// Of a payload, either way, looked at before anything of it is read.
    static let maxSize = 64 << 10

    /// To `open`, `wait`, `answer`, `refuse`. `id`: of the request it was asked for.
    static func status(_ type: UInt8, _ payload: Data, of id: String) throws(SignInRefusal) -> SignInStatus {
        let fields = try fields(type, payload)
        guard fields["id"] as? String == id, let n = PasskeyAsk.whole(fields["n"]), let word = fields["state"] as? String else { throw SignInRefusal(.unreadable) }
        let state = SignInState(word: word)
        return SignInStatus(id: id, n: n, state: state, until: PasskeyAsk.whole(fields["until"]), person: PasskeyAsk.bool(fields["person"]) == true,
                            question: state == .question ? fields["question"].map(PasskeyAsk.Sent.init) : nil)
    }

    /// One row that cannot be read, or an id that stands twice, makes the whole list unreadable: a login that is there must not be
    /// missing without a word. A request of another `kind` is for a later version and is left out.
    static func list(_ type: UInt8, _ payload: Data) throws(SignInRefusal) -> SignInList {
        let fields = try fields(type, payload)
        guard let requests = fields["requests"] as? [[String: Any]], let logins = fields["logins"] as? [[String: Any]] else { throw SignInRefusal(.unreadable) }
        var list: (requests: [SignInList.Request], logins: [SignInList.Login]) = ([], [])
        for row in requests {
            guard let kind = row["kind"] as? String else { throw SignInRefusal(.unreadable) }
            guard kind == "passkey" else { continue }
            guard let (id, target, session, state) = names(row), let asked = PasskeyAsk.whole(row["asked"]) else { throw SignInRefusal(.unreadable) }
            list.requests.append(.init(id: id, target: target, session: session, asked: asked, state: state, until: PasskeyAsk.whole(row["until"])))
        }
        for row in logins {
            guard let (id, target, session, state) = names(row), let since = PasskeyAsk.whole(row["since"]) else { throw SignInRefusal(.unreadable) }
            list.logins.append(.init(id: id, target: target, session: session, state: state, since: since, until: PasskeyAsk.whole(row["until"])))
        }
        guard Set(list.requests.map(\.id)).count == list.requests.count, Set(list.logins.map(\.id)).count == list.logins.count else { throw SignInRefusal(.unreadable) }
        return SignInList(requests: list.requests, logins: list.logins)
    }

    static func ended(_ type: UInt8, _ payload: Data) throws(SignInRefusal) -> SignInEnded {
        let fields = try fields(type, payload)
        guard let ended = PasskeyAsk.whole(fields["ended"]), let left = PasskeyAsk.whole(fields["left"]), ended >= 0, left >= 0 else { throw SignInRefusal(.unreadable) }
        return SignInEnded(ended: ended, left: left)
    }

    static func switchedOff(_ type: UInt8, _ payload: Data) throws(SignInRefusal) {
        guard PasskeyAsk.bool(try fields(type, payload)["on"]) == false else { throw SignInRefusal(.unreadable) }
    }

    static func confirmed(_ type: UInt8, _ payload: Data) throws(SignInRefusal) -> SignInConfirmed {
        guard let word = (try fields(type, payload)["confirmed"] as? String).flatMap(SignInConfirmed.init) else { throw SignInRefusal(.unreadable) }
        return word
    }

    private static func fields(_ type: UInt8, _ payload: Data) throws(SignInRefusal) -> [String: Any] {
        guard type == yes || type == no, payload.count <= maxSize,
              let fields = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else { throw SignInRefusal(.unreadable) }
        guard type == yes else {
            let why = (fields["why"] as? String).flatMap { SignInTarget.isName($0) ? $0 : nil }
            let code = (fields["code"] as? String).flatMap(SignInRefusal.Code.init) ?? .other
            throw SignInRefusal(code == .unreadable ? .other : code, why: why)
        }
        guard PasskeyAsk.whole(fields["v"]) == version else { throw SignInRefusal(.unreadable) }
        return fields
    }

    /// The ids and the target's name hold only plain letters. A session can have any name: what would change how a line reads goes.
    private static func names(_ row: [String: Any]) -> (id: String, target: String, session: String, SignInState)? {
        guard let id = row["id"] as? String, SignInTarget.isName(id), let target = row["target"] as? String, SignInTarget.isName(target),
              let session = row["session"] as? String, let state = row["state"] as? String else { return nil }
        let plain = session.unicodeScalars.filter { ![.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) }
        return (id, target, String(String(String.UnicodeScalarView(plain)).prefix(64)), SignInState(word: state))
    }
}
