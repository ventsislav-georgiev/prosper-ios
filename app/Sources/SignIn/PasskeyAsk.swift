import Foundation

// #3581: the rules of the Mac's ProsperWebBlock/PasskeyAsk.swift at f429e7581, for the question as it comes in a frame 0x36.
// Left out, as the phone has no such input: the frame of the page, `timeout`, the size of a message that is not decoded yet.

/// #3581: a value of a sign-in. Whatever writes it out (a text, a debugger, `dump`) sees sizes, never what it holds.
protocol PasskeyPrivate: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var sizes: KeyValuePairs<String, Int> { get }
}

extension PasskeyPrivate {
    var description: String { "\(Self.self)(" + sizes.map { "\($0.key): \($0.value)" }.joined(separator: ", ") + ")" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: sizes.map { (label: $0.key, value: $0.value as Any) }, displayStyle: .struct) }
}

/// #3581: how long a question may stay open here. By the clock that runs on while the phone sleeps and that nobody can set. Make it
/// once, when a `q` is new, and keep it: the Mac sends the same question again with every `wait`.
struct PasskeyEnd: Equatable, Codable, Sendable {
    static let longest = 180.0

    let arrived, ends: ContinuousClock.Instant

    /// `until`: the Mac's end, in seconds since 1970. It only makes the end sooner. One that is already past is not believed: then one
    /// of the two clocks is wrong, and the Mac says `gone` when it is over.
    init(until: Int?, arrived: ContinuousClock.Instant = .now, date: Date = Date()) {
        let left = until.map { Double($0) - date.timeIntervalSince1970 } ?? Self.longest
        self.arrived = arrived
        ends = arrived + .seconds(left > 0 ? min(left, Self.longest) : Self.longest)
    }

    /// nil: over. Also when `now` is before the arrival: the phone was restarted, and its clock began anew.
    func secondsLeft(at now: ContinuousClock.Instant = .now) -> Double? {
        now >= arrived && now < ends ? (ends - now) / .seconds(1) : nil
    }
}

/// #3581: the Mac's question for a passkey that has passed every check. The initializer is the only way to one. Pure: it opens nothing
/// and keeps nothing. The phone does not trust the Mac: a question for a site the person did not name goes nowhere.
///
/// Not checked here, for the caller: that it came from port 8772 of a Mac whose key is confirmed, and for a request this phone opened.
struct PasskeyAsk: Equatable, Sendable, PasskeyPrivate {
    enum Refusal: String, Error, Sendable, CaseIterable {
        /// Not "q-" and a UUID.
        case q
        /// Not "https://", or no origin at all.
        case scheme
        /// Not a DNS name in lower case: an IP address, one label, a port, a path, a dot at the end, a letter outside ASCII, nothing.
        case host
        /// A good name, but none of the target.
        case hostNotListed
        /// Of the target, but our extension does not run there (`passkeyHosts`).
        case hostNotKnown
        /// Badly written, or neither the host nor a parent of it.
        case rpId
        /// A right parent, but not the one that belongs to this host.
        case rpIdNotPaired
        case challenge, keyIds, uv
        case noTimeLeft
    }

    /// The question as it came; nothing of it is good yet. nil: missing, of another type, or longer than it may be.
    struct Sent: Equatable, Codable, Sendable, PasskeyPrivate {
        var q, origin, rpId, uv: String?
        var challenge: Data?, allow: [Data]?
        var until: Int?

        init(_ value: Any?) {
            let fields = value as? [String: Any] ?? [:]
            (q, origin, rpId) = (fields["q"] as? String, fields["origin"] as? String, fields["rpId"] as? String)
            uv = fields["uv"] as? String
            until = PasskeyAsk.whole(fields["until"])
            challenge = PasskeyAsk.bytes(fields["challenge"], most: PasskeyAsk.challengeSizes.upperBound)
            if let list = fields["allow"] as? [Any], list.count <= PasskeyAsk.maxKeyIds {
                let ids = list.compactMap { PasskeyAsk.bytes($0, most: PasskeyAsk.keyIdSizes.upperBound) }
                allow = ids.count == list.count ? ids : nil
            }
        }

        var sizes: KeyValuePairs<String, Int> {
            ["origin": origin?.utf8.count ?? 0, "rpId": rpId?.utf8.count ?? 0, "challenge": challenge?.count ?? 0, "allow": allow?.count ?? 0]
        }
    }

    /// The hosts that may ask for a passkey, each with the one rpId it asks with. The manifest of the Safari extension names the same
    /// hosts. To add one: here and there. iOS has no public list of suffixes like "co.uk"; with fixed pairs none is needed.
    static let passkeyHosts = ["accounts.google.com": "google.com", "webauthn.io": "webauthn.io"]

    static let challengeSizes = 16...1024, maxKeyIds = 64, keyIdSizes = 1...1023

    /// As the Mac writes it, for `answer` and `refuse`.
    let q: String
    /// In lower case. The origin that must stand in the answer is "https://" + host.
    let host: String
    let rpId: String
    let challenge: Data
    /// Empty: the person chooses among all passkeys of this rpId.
    let keyIds: [Data]
    let end: PasskeyEnd

    var sizes: KeyValuePairs<String, Int> {
        ["host": host.utf8.count, "rpId": rpId.utf8.count, "challenge": challenge.count, "keyIds": keyIds.count]
    }

    /// `target`: the one this phone sent with `open`. `end`: of this `q`, from its first arrival. `known` is another table in tests only.
    init(_ sent: Sent, for target: SignInTarget, end: PasskeyEnd, at now: ContinuousClock.Instant = .now,
         known: [String: String] = passkeyHosts) throws(Refusal) {
        guard let q = Self.question(sent.q) else { throw .q }
        guard let origin = sent.origin, origin.hasPrefix(Self.scheme) else { throw .scheme }
        guard let host = Self.host(of: origin) else { throw .host }
        guard target.asking.contains(host) else { throw .hostNotListed }
        guard let pair = known[host] else { throw .hostNotKnown }
        guard let text = sent.rpId, let rpId = Self.name(text), host == rpId || host.hasSuffix("." + rpId) else { throw .rpId }
        guard rpId == pair else { throw .rpIdNotPaired }
        guard let challenge = sent.challenge, Self.challengeSizes.contains(challenge.count) else { throw .challenge }
        // The Mac always sends the list. Without one it is not known which keys the site takes.
        guard let sentIds = sent.allow, sentIds.count <= Self.maxKeyIds, sentIds.allSatisfy({ Self.keyIdSizes.contains($0.count) }) else {
            throw .keyIds
        }
        var keyIds: [Data] = []
        for id in sentIds where !keyIds.contains(id) { keyIds.append(id) }   // the standard lets a page name one twice
        guard sent.uv == "required" else { throw .uv }
        guard end.secondsLeft(at: now) != nil else { throw .noTimeLeft }
        (self.q, self.host, self.rpId, self.challenge, self.keyIds, self.end) = (q, host, rpId, challenge, keyIds, end)
    }

    private static let scheme = "https://"

    /// The host of an origin that is written exactly as a browser writes one, without a port. Also for the card that says which other
    /// site a page asks for.
    static func host(of origin: String) -> String? {
        guard origin.hasPrefix(scheme) else { return nil }
        let host = String(origin.dropFirst(scheme.count))
        return name(host) == host ? host : nil
    }

    /// "q-" and a UUID, in lower case as the Mac writes it.
    static func question(_ text: String?) -> String? {
        guard let text, text.hasPrefix("q-"), let id = UUID(uuidString: String(text.dropFirst(2))) else { return nil }
        return "q-" + id.uuidString.lowercased()
    }

    /// A DNS name of at least two labels, in lower case. ASCII is asked for before the lower case: a Kelvin sign turns into a
    /// plain k there.
    static func name(_ text: String) -> String? {
        guard text.utf8.count <= 253, text.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
        let name = text.lowercased()
        let labels = name.utf8.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        let dash = UInt8(ascii: "-")
        guard labels.count >= 2, labels.allSatisfy({ label in
            (1...63).contains(label.count) && label.first != dash && label.last != dash && label.allSatisfy { isLetterOrDigit($0) || $0 == dash }
        }), let url = URL(string: "https://\(name)/"), isInternet(url) else { return nil }
        return name
    }

    /// The Mac's WebAddress, `.internet` alone: a name with a dot, no user or password, and nothing a parser reads as an IP address.
    /// The URL standard reads a host as IPv4 when its last label is a number (decimal, or hex after 0x).
    static func isInternet(_ url: URL) -> Bool {
        guard url.user(percentEncoded: true) == nil, url.password(percentEncoded: true) == nil, let host = url.host(percentEncoded: true)?.lowercased(),
              host.utf8.allSatisfy({ isLetterOrDigit($0) || [UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_")].contains($0) }) else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 1, !labels.contains(""), let last = labels.last, last != "localhost", last != "local" else { return false }
        return !last.allSatisfy(\.isNumber) && !(last.hasPrefix("0x") && last.dropFirst(2).allSatisfy(\.isHexDigit))
    }

    /// base64url without padding; nil for anything else, and for what is over `most` bytes before any of it is decoded.
    static func bytes(_ value: Any?, most: Int = .max) -> Data? {
        guard let text = value as? String, text.utf8.count % 4 != 1, text.utf8.count / 4 * 3 <= most, text.utf8.allSatisfy({
            isLetterOrDigit($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_")
        }) else { return nil }
        let plain = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: plain + String(repeating: "=", count: (4 - plain.utf8.count % 4) % 4))
    }

    /// base64url without padding.
    static func text(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func isLetterOrDigit(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"): true
        default: false
        }
    }

    /// A number and a truth value are both NSNumber, and `as? Bool` takes 0 and 1.
    static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    static func whole(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, bool(value) == nil else { return nil }
        return Int(exactly: number.doubleValue)
    }
}
