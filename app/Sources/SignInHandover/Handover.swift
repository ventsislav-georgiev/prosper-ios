import Foundation

// #3582: what the app and its Safari extension tell each other about one question for a passkey. Nothing of it goes into a log.

/// #3582: the end of a question by two clocks. PasskeyEnd counts from the start of the phone: after a restart a stored one could count
/// again. So the date of the arrival is kept as well, and it is over when either clock says so.
struct HandoverEnd: Equatable, Codable, Sendable {
    let end: PasskeyEnd
    let arrived: Date

    /// Also when the date is before the arrival.
    func isOver(at now: ContinuousClock.Instant, date: Date) -> Bool {
        let passed = date.timeIntervalSince(arrived)
        return end.secondsLeft(at: now) == nil || passed < 0 || passed >= (end.ends - end.arrived) / .seconds(1)
    }
}

/// #3582: one item in the shared group. Each says itself which question it is for and when it is over.
struct HandoverItem: Codable, PasskeyPrivate {
    struct Question: Codable, PasskeyPrivate {
        /// base64url, as the script needs them.
        let rpId, challenge: String, keyIds: [String]
        /// The Mac's name, for the panel.
        let mac: String

        var sizes: KeyValuePairs<String, Int> { ["challenge": challenge.utf8.count, "keyIds": keyIds.count] }
    }

    enum Kind: String {
        /// From the app: the question, "the Mac has the answer", and the app's Check.
        case question, sent, check
        /// From the extension: it took the question, it used up the one call without a tap, Safari gave an error, and the answer. `checked`: it
        /// ran on the page of Check (#3636).
        case ran, called, failed, answer, checked
    }

    let q, host: String
    let end: HandoverEnd
    var question: Question?
    /// base64url, by the names of `HandoverHandler.answerKeys`.
    var answer: [String: String]?

    /// The one page that may have it.
    var page: String { "https://\(host)/robots.txt" }
    var sizes: KeyValuePairs<String, Int> { ["host": host.utf8.count, "question": question == nil ? 0 : 1, "answer": answer?.count ?? 0] }
}

/// #3582: the items. The app writes the question; the extension only adds. Its items have the question's `q` in their name, so a late
/// answer to an older question never takes the place of the new one.
struct HandoverStore {
    var box: HandoverBox = KeychainBox.shared
    var now: () -> ContinuousClock.Instant = { .now }
    var date: () -> Date = { Date() }

    static func key(_ kind: HandoverItem.Kind, _ q: String) -> String { "\(kind.rawValue)-\(q)" }
    static let check = HandoverItem.Kind.check.rawValue, checked = HandoverItem.Kind.checked.rawValue

    /// #3586: the one the app asks now. Its `q` stands in the key: whoever erases an old one that is over never takes away the new one that the
    /// app wrote meanwhile.
    static func question(in items: [String: HandoverItem]) -> HandoverItem? {
        items.first { $0.key == key(.question, $0.value.q) }?.value
    }

    /// What still counts. Erases what is over, or is none of ours: nobody else does, and the items stay when the app is removed.
    func live() -> HandoverRead<[String: HandoverItem]> {
        switch box.all() {
        case .refused: return .refused
        case .nothing: return .nothing
        case .found(let all):
            var live: [String: HandoverItem] = [:]
            for (key, data) in all {
                if let item = try? JSONDecoder().decode(HandoverItem.self, from: data), !item.end.isOver(at: now(), date: date()) {
                    live[key] = item
                } else {
                    _ = box.remove(key)
                }
            }
            return .found(live)
        }
    }

    /// False when the place is taken, and when the keychain refuses.
    func add(_ key: String, _ item: HandoverItem) -> Bool {
        (try? JSONEncoder().encode(item)).map { box.add(key, $0) } ?? false
    }

    /// In place of whatever is there. But when the same question is asked again, its one call without a tap stays used.
    func write(_ item: HandoverItem) -> Bool {
        switch box.all() {
        case .refused: return false
        case .nothing: break
        case .found(let old):
            for key in old.keys where key != Self.key(.called, item.q) {
                guard box.remove(key) else { return false }
            }
        }
        return add(Self.key(.question, item.q), item)
    }

    /// After the answer was read, after Refuse, and when it is over.
    func erase() { _ = box.remove(nil) }

    /// For "Check": the page of this host, opened within three minutes, says that the extension runs there.
    func allowCheck(of host: String) -> Bool {
        _ = box.remove(Self.check)
        _ = box.remove(Self.checked)
        return add(Self.check, HandoverItem(q: Self.check, host: host, end: .init(end: .init(until: nil, arrived: now()), arrived: date())))
    }

    /// #3636: whether the extension ran on that page since. Once.
    func tookCheck(of host: String) -> Bool {
        guard case .found(let items) = live(), items[Self.checked]?.host == host else { return false }
        _ = box.remove(Self.checked)
        return true
    }
}

/// #3582: the extension's side. Each kind of message has its fixed keys. Anything else, and anything for a question that is not open,
/// gets an empty reply and changes nothing.
struct HandoverHandler {
    static let maxBytes = 64 * 1024
    static let answerKeys: Set = ["keyId", "clientDataJSON", "authenticatorData", "signature", "userHandle"]
    /// `page`: the address of the page, which background.js adds.
    private static let keys: [String: Set<String>] = [
        "ask": ["kind", "page"], "call": ["kind", "page", "q"], "failed": ["kind", "page", "q"], "state": ["kind", "page", "q"],
        "answer": answerKeys.union(["kind", "page", "q"]),
    ]

    var store = HandoverStore()

    func reply(to message: Any?) -> [String: Any] {
        // First of all, so that every call erases what is over.
        guard case .found(let items) = store.live(), let message = message as? [String: String],
              message.reduce(0, { $0 + $1.key.utf8.count + $1.value.utf8.count }) <= Self.maxBytes,
              let kind = message["kind"], Set(message.keys) == Self.keys[kind], let address = message["page"] else { return [:] }
        let page = String(address.prefix { $0 != "?" && $0 != "#" }), q = message["q"]

        if kind == "state" {
            return q.flatMap { items[HandoverStore.key(.sent, $0)] }?.page == page ? ["sent": true] : [:]
        }
        guard let item = HandoverStore.question(in: items), item.page == page, let question = item.question else {
            guard kind == "ask", let check = items[HandoverStore.check], check.page == page else { return [:] }
            _ = store.add(HandoverStore.checked, HandoverItem(q: check.q, host: check.host, end: check.end))   // there already after a reload
            return ["check": true]
        }
        guard items[HandoverStore.key(.answer, item.q)] == nil, kind == "ask" || q == item.q else { return [:] }
        func add(_ kind: HandoverItem.Kind, answer: [String: String]? = nil) -> Bool {
            store.add(HandoverStore.key(kind, item.q), HandoverItem(q: item.q, host: item.host, end: item.end, answer: answer))
        }
        switch kind {
        case "ask":
            _ = add(.ran)   // taken already after a reload
            return ["q": item.q, "origin": "https://" + item.host, "rpId": question.rpId, "challenge": question.challenge,
                    "keyIds": question.keyIds, "mac": question.mac]
        case "call":
            return ["call": add(.called)]
        case "failed":
            _ = add(.failed)
            return [:]
        default:
            let answer = message.filter { Self.answerKeys.contains($0.key) }
            guard answer.allSatisfy({ $0.key == "userHandle" || !$0.value.isEmpty }), answer.values.allSatisfy(Self.isBase64url) else { return [:] }
            return ["taken": add(.answer, answer: answer)]
        }
    }

    private static func isBase64url(_ text: String) -> Bool {
        text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x2D || $0 == 0x5F }
    }
}
