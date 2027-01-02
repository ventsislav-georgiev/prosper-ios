import Foundation
import OSLog
import SwiftUI

// The emergency channel (#2773): the phone messages a session on a Mac through the Prosper
// server's relay, so it works with the tailnet down. The phone posts sends and reads one
// feed per Mac with both directions; a send's fate comes only from its receipts.
// No timers or polling: the outbox and the feed run on open, foreground, a tapped channel
// alert and a manual retry.

// MARK: - Wire

/// One enrolled Mac from `GET /channel/macs`. `mac_id` is the Mac's info-frame device id.
struct ChannelMac: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var enabled: Bool
    var lastPull: Double?

    init(id: String, name: String, enabled: Bool = true, lastPull: Double? = nil) {
        self.id = id; self.name = name; self.enabled = enabled; self.lastPull = lastPull
    }

    init?(_ o: [String: Any]) {
        guard let id = o["mac_id"] as? String, !id.isEmpty else { return nil }
        self.init(id: id, name: (o["name"] as? String) ?? "Mac", enabled: (o["enabled"] as? Bool) ?? true,
                  lastPull: Channel.number(o["last_pull"]))
    }
}

/// The relay's envelope, both directions. Only what the phone reads; the body stays the
/// exact string the origin serialised. An element missing id, seq, dir or kind is dropped.
struct ChannelEnvelope: Codable, Equatable, Identifiable {
    var id: String
    var seq: Int
    var dir: String          // "up" (Mac to phone) or "down" (phone to Mac)
    var kind: String
    var clientId: String?
    var createdAt: Double?
    var bodyJSON: String?

    init(id: String, seq: Int, dir: String, kind: String, clientId: String? = nil,
         createdAt: Double? = nil, bodyJSON: String? = nil) {
        self.id = id; self.seq = seq; self.dir = dir; self.kind = kind
        self.clientId = clientId; self.createdAt = createdAt; self.bodyJSON = bodyJSON
    }

    init?(_ o: [String: Any]) {
        guard let id = o["id"] as? String, let seq = Channel.int(o["seq"]),
              let dir = o["dir"] as? String, let kind = o["kind"] as? String else { return nil }
        self.init(id: id, seq: seq, dir: dir, kind: kind, clientId: o["client_id"] as? String,
                  createdAt: Channel.number(o["created_at"]), bodyJSON: o["body_json"] as? String)
    }

    var content: ChannelContent { ChannelContent(kind: kind, bodyJSON: bodyJSON) }
}

struct ChannelSession: Equatable, Hashable {
    var name: String
    var title: String?
    var state: String?

    /// #3785: as drawn: no line breaks, direction or invisible characters, one space between words.
    static func clean(_ s: String) -> String {
        var kept = String.UnicodeScalarView()
        kept.append(contentsOf: SessionMeta.plain(s).unicodeScalars.filter {
            $0.properties.generalCategory != .format && !$0.properties.isDefaultIgnorableCodePoint
        })
        return String(kept).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// A sign drawn like the "·" that parts a line: U+00B7, its twin U+0387 (the same once composed), and the like.
    private static func dotted(_ s: String) -> Bool {
        s.precomposedStringWithCanonicalMapping.unicodeScalars.contains { "\u{B7}\u{1427}\u{2027}\u{2219}\u{22C5}\u{2E31}\u{FF65}".unicodeScalars.contains($0) }
    }

    /// A name as it is; one that could pass for another (a dot, a quote, a space at an end, a sign nobody sees) in quotes,
    /// with the code in the place of each such sign.
    private static func drawn(_ name: String) -> String {
        guard clean(name) != name || dotted(name) || name.contains(where: { "“”".contains($0) }) else { return name }
        return "“" + name.unicodeScalars.map {
            clean("a\($0)a") == "a\($0)a" ? String($0) : "<U+" + String($0.value, radix: 16, uppercase: true) + ">"
        }.joined() + "”"
    }

    /// #3751, #3785: how the screen names a session: its title in `list`, else the `title` that came with it. The
    /// name when there is none, another listed session reads the same by title or name, or it holds the "·" that
    /// parts a line. What goes to the Mac is always the name.
    static func label(of name: String, title: String? = nil, in list: [ChannelSession]) -> String {
        let listed = list.first { $0.name == name }
        let shown = clean((listed.map(\.title) ?? title) ?? "")
        let key = { (s: String) in clean(s).folding(options: [.caseInsensitive, .widthInsensitive], locale: nil) }
        let mine = key(shown)
        guard !shown.isEmpty, !dotted(shown),
              !list.contains(where: { $0.name != name && (key($0.name) == mine || key($0.title ?? "") == mine) })
        else { return drawn(name) }
        return shown
    }

    /// One line in the picker menu and in the feed's list, which also marks the default.
    func line(defaultName: String? = nil, in list: [ChannelSession]) -> String {
        [Self.label(of: name, in: list), state, name == defaultName ? "default" : nil].compactMap { $0 }.joined(separator: " · ")
    }

    init(name: String, title: String? = nil, state: String? = nil) {
        self.name = name; self.title = title; self.state = state
    }

    init?(_ any: Any?) {
        guard let o = any as? [String: Any], let name = o["name"] as? String, !name.isEmpty else { return nil }
        self.init(name: name, title: o["title"] as? String, state: o["state"] as? String)
    }

    static func list(_ any: Any?) -> [ChannelSession] { ((any as? [Any]) ?? []).compactMap { ChannelSession($0) } }
}

/// A body, read leniently: a wrong type reads as missing, an unknown kind is `.unknown`.
enum ChannelContent: Equatable {
    struct Receipt: Equatable {
        var forId: String?
        var status: String
        var via: String?
        var reason: String?
        var detail: String?
        var session: ChannelSession?
        var sessions: [ChannelSession]
    }
    struct Reply: Equatable {
        var to: String?
        var session: ChannelSession?
        var text: String
        var unprompted: Bool
    }
    struct Option: Equatable { var digit: String; var label: String; var detail: String? }
    struct Prompt: Equatable {
        var forId: String?
        var session: ChannelSession?
        var question: String?
        var context: [String]
        var options: [Option]
        var lines: [String]
        var hidden: Bool
    }

    case send(text: String, session: String?, setDefault: Bool)
    case listRequest
    case receipt(Receipt)
    case reply(Reply)
    case prompt(Prompt)
    case sessions(defaultName: String?, [ChannelSession])
    case unknown

    init(kind: String, bodyJSON: String?) {
        let o = bodyJSON.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String: Any] ?? [:]
        let strings = { (k: String) in ((o[k] as? [Any]) ?? []).compactMap { $0 as? String } }
        switch kind {
        case "send":
            self = .send(text: (o["text"] as? String) ?? "", session: o["session"] as? String,
                         setDefault: (o["set_default"] as? Bool) ?? false)
        case "list_request":
            self = .listRequest
        case "receipt":
            guard let status = o["status"] as? String else { self = .unknown; return }
            self = .receipt(.init(forId: o["for"] as? String, status: status, via: o["via"] as? String,
                                  reason: o["reason"] as? String, detail: o["detail"] as? String,
                                  session: ChannelSession(o["session"]), sessions: ChannelSession.list(o["sessions"])))
        case "reply":
            self = .reply(.init(to: o["to"] as? String, session: ChannelSession(o["session"]),
                                text: (o["text"] as? String) ?? "", unprompted: (o["unprompted"] as? Bool) ?? false))
        case "prompt":
            let options: [Option] = ((o["options"] as? [Any]) ?? []).compactMap {
                guard let x = $0 as? [String: Any], let label = x["label"] as? String else { return nil }
                let digit = (x["digit"] as? String) ?? Channel.int(x["digit"]).map(String.init) ?? ""
                return Option(digit: digit, label: label, detail: x["detail"] as? String)
            }
            self = .prompt(.init(forId: o["for"] as? String, session: ChannelSession(o["session"]),
                                 question: o["question"] as? String, context: strings("context"),
                                 options: options, lines: strings("lines"), hidden: (o["hidden"] as? Bool) ?? false))
        case "sessions":
            self = .sessions(defaultName: o["default"] as? String, ChannelSession.list(o["sessions"]))
        default:
            self = .unknown
        }
    }
}

struct ChannelFeedPage: Equatable {
    var serverNow: Double?
    var lastPull: Double?
    var messages: [ChannelEnvelope]
    /// 400 invalid_query: the phone asked wrongly; nothing to merge.
    var invalidQuery = false

    init(invalidQuery: Bool) { messages = []; self.invalidQuery = invalidQuery }

    /// Unknown keys are ignored and a malformed element is dropped, never the page.
    init?(data: Data) {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        serverNow = Channel.number(o["server_now"])
        lastPull = Channel.number(o["last_pull"])
        messages = ((o["messages"] as? [Any]) ?? []).compactMap { ($0 as? [String: Any]).flatMap(ChannelEnvelope.init) }
    }
}

// MARK: - Local state (per mac_id, in app defaults)

/// A send not yet accepted by the relay, kept with its client_id so every retry is the
/// same row on the server. `failure` is a refusal that won't heal by itself: it waits for
/// a manual retry.
struct ChannelOutboxItem: Codable, Equatable, Identifiable {
    var clientId: String
    var kind: String
    var bodyJSON: String
    var failure: String?
    var id: String { clientId }
}

struct ChannelState: Codable, Equatable {
    var afterUp = 0
    var afterDown = 0
    var serverNow: Double?
    /// #3750: this phone's clock when `serverNow` came, so the ages go on without asking the server again.
    var serverNowAt: Date?
    var lastPull: Double?
    var messages: [ChannelEnvelope] = []
    var outbox: [ChannelOutboxItem] = []

    static let keep = 500

    /// Adds a feed page: by id, cursors to the highest seq per direction, and an outbox
    /// entry the relay already holds (its answer was lost) leaves the outbox.
    mutating func merge(_ page: ChannelFeedPage) {
        if let n = page.serverNow { heard(n) }
        if let p = page.lastPull { lastPull = p }
        add(page.messages)
    }

    mutating func heard(_ now: Double, at: Date = Date()) {
        serverNow = now
        serverNowAt = at
    }

    /// The same state with the server's clock moved on to `date`.
    func moved(to date: Date) -> ChannelState {
        var s = self
        if let n = serverNow, let at = serverNowAt { s.serverNow = n + max(0, date.timeIntervalSince(at)) }
        return s
    }

    mutating func add(_ envelopes: [ChannelEnvelope]) {
        var byId = Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for e in envelopes {
            byId[e.id] = e
            if e.dir == "up" { afterUp = max(afterUp, e.seq) } else if e.dir == "down" { afterDown = max(afterDown, e.seq) }
        }
        messages = Array(byId.values.sorted(by: Channel.order).suffix(Self.keep))
        let held = Set(envelopes.filter { $0.dir == "down" }.compactMap(\.clientId))
        outbox.removeAll { held.contains($0.clientId) }
    }
}

enum ChannelStore {
    static let prefix = "channel.state."
    static let selectedKey = "channel.selected"
    /// The last `GET /channel/macs` answer, so an offline open still names the Macs.
    static let macsKey = "channel.macs"

    static func loadMacs(defaults: UserDefaults) -> [ChannelMac] {
        defaults.data(forKey: macsKey).flatMap { try? JSONDecoder().decode([ChannelMac].self, from: $0) } ?? []
    }

    static func load(_ macId: String, defaults: UserDefaults) -> ChannelState {
        defaults.data(forKey: prefix + macId).flatMap { try? JSONDecoder().decode(ChannelState.self, from: $0) } ?? .init()
    }

    static func save(_ state: ChannelState, macId: String, defaults: UserDefaults) {
        defaults.set(try? JSONEncoder().encode(state), forKey: prefix + macId)
    }

    /// Sign-out (failure row 9): every Mac's outbox, cursors and messages, and the pick.
    static func clearAll(defaults: UserDefaults = .standard) {
        for k in defaults.dictionaryRepresentation().keys where k.hasPrefix(prefix) { defaults.removeObject(forKey: k) }
        defaults.removeObject(forKey: selectedKey)
        defaults.removeObject(forKey: macsKey)
    }
}

// MARK: - Client

enum ChannelPost: Equatable {
    case sent(ChannelEnvelope?)
    case notAPhone
    case later(String)      // offline, 5xx, rate limited: stays queued
    case refused(String)    // a 4xx that won't change by retrying
}

/// Why `GET /channel/macs` gave no list.
enum ChannelMacsFailure: Error, Equatable {
    case unavailable    // 404: the relay route isn't deployed
    case unreachable    // offline, signed out or any other answer
}

/// The channel routes with the account Bearer. `send` returns the body and status;
/// tests substitute it, as PushTokens' does.
struct ChannelClient {
    var base = serverBaseURL
    let session: String
    var send: (URLRequest) async throws -> (Data, Int) = { req in
        let (data, resp) = try await URLSession.shared.data(for: req)
        return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// The Mac list, or why there is none: 404 means the relay route is not deployed yet.
    func macs() async -> Result<(serverNow: Double?, macs: [ChannelMac]), ChannelMacsFailure> {
        guard let (data, code) = try? await send(request("/channel/macs")) else { return .failure(.unreachable) }
        if code == 404 { return .failure(.unavailable) }
        guard code == 200, let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .failure(.unreachable)
        }
        return .success((Channel.number(o["server_now"]), ((o["macs"] as? [Any]) ?? []).compactMap { ($0 as? [String: Any]).flatMap(ChannelMac.init) }))
    }

    func feed(macId: String, afterUp: Int, afterDown: Int, limit: Int) async -> ChannelFeedPage? {
        let req = request("/channel/feed", query: ["mac_id": macId, "after_up": "\(afterUp)",
                                                   "after_down": "\(afterDown)", "limit": "\(limit)"])
        guard let (data, code) = try? await send(req) else { return nil }
        if code == 400 {   // invalid_query: a phone bug, logged and shown, never retried in a loop
            Logger(subsystem: "eu.illegible.prosper", category: "channel")
                .error("channel feed 400: \(String(decoding: data.prefix(200), as: UTF8.self), privacy: .public)")
            return ChannelFeedPage(invalidQuery: true)
        }
        guard code == 200 else { return nil }
        return ChannelFeedPage(data: data)
    }

    func post(_ item: ChannelOutboxItem, macId: String) async -> ChannelPost {
        var req = request("/channel/send")
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "mac_id": macId, "kind": item.kind, "client_id": item.clientId, "body_json": item.bodyJSON,
        ], options: .sortedKeys)
        guard let (data, code) = try? await send(req) else { return .later("offline") }
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        switch code {
        case 200, 201:
            return .sent(o.flatMap { ($0["message"] as? [String: Any]).flatMap(ChannelEnvelope.init) ?? ChannelEnvelope($0) })
        case 0, 429, 500...:
            return .later(code == 429 ? "too many messages, try again soon" : "server unavailable")
        default:
            let error = o?["error"] as? String
            if code == 403, error == "not_a_phone" { return .notAPhone }
            return .refused(Channel.refusal(code: code, error: error))
        }
    }

    private func request(_ path: String, query: [String: String] = [:]) -> URLRequest {
        var u = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { u.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var req = URLRequest(url: u.url!)
        req.timeoutInterval = 15
        req.setValue("Bearer \(session)", forHTTPHeaderField: "Authorization")
        return req
    }
}

// MARK: - Text and status lines

enum Channel {
    static let maxTextBytes = 8000
    /// #3750: how often a quiet Mac asks the server, in seconds: ChannelClient.idleInterval in Prosper for Mac.
    /// After traffic it asks every few seconds for 2 minutes, so a message may go sooner than the line says.
    static let macChecksEvery = 300.0

    static func number(_ any: Any?) -> Double? {
        // JSON true/false arrive as NSNumber too, and `is Bool` matches 0 and 1: check the CF type.
        if let n = any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.doubleValue }
        return nil
    }

    /// #2898: a whole number an Int holds; 1e300 or 1.5 reads as absent (`Int(_:)` traps on the first).
    static func int(_ any: Any?) -> Int? { number(any).flatMap(Int.init(exactly:)) }

    /// Relay clock first, then the up/down seq: a stable order for one Mac.
    static func order(_ a: ChannelEnvelope, _ b: ChannelEnvelope) -> Bool {
        if (a.createdAt ?? 0) != (b.createdAt ?? 0) { return (a.createdAt ?? 0) < (b.createdAt ?? 0) }
        if a.dir != b.dir { return a.dir == "down" }
        return a.seq < b.seq
    }

    /// The target of a send: the picker's session, else a leading `@name ` or
    /// `@"name with spaces" ` (removed from the text, as the Mac would), else none (the
    /// Mac's default session).
    static func route(_ raw: String, picked: String?) -> (text: String, session: String?) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let picked, !picked.isEmpty { return (text, picked) }
        guard text.hasPrefix("@") else { return (text, nil) }
        var rest = text.dropFirst()
        let name: Substring
        if rest.hasPrefix("\"") {
            rest = rest.dropFirst()
            guard let close = rest.firstIndex(of: "\"") else { return (text, nil) }
            name = rest[..<close]
            rest = rest[rest.index(after: close)...]
            guard rest.first?.isWhitespace == true else { return (text, nil) }
        } else {
            guard let space = rest.firstIndex(where: \.isWhitespace) else { return (text, nil) }
            name = rest[..<space]
            rest = rest[space...]
        }
        let body = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 128, !body.isEmpty else { return (text, nil) }
        return (body, String(name))
    }

    static func refusal(code: Int, error: String?) -> String {
        switch (code, error) {
        case (401, _): return "signed out on the server; sign in again"
        case (403, _): return "this Mac isn't on your account"
        case (409, _):
            return "the channel is off on this Mac. Turn on Prosper Remote messages in Settings > Account on the Mac, then refresh"
        case (413, _), (_, "text_too_long"): return "the message is too long"
        default: return "refused (\(error ?? String(code)))"
        }
    }

    static func ago(_ seconds: Double) -> String {
        let s = Int(min(max(0, seconds), 1e15))   // #2898: any Double
        if s < 60 { return "just now" }
        if s < 3600 { return "\(s / 60) min ago" }
        if s < 86400 { return "\(s / 3600) h ago" }
        return "\(s / 86400) d ago"
    }

    static func time(_ unix: Double?) -> String {
        guard let unix else { return "" }
        let d = Date(timeIntervalSince1970: unix)
        return Calendar.current.isDateInToday(d) ? d.formatted(date: .omitted, time: .shortened)
            : d.formatted(date: .abbreviated, time: .shortened)
    }

    /// Failure row 1: when the Mac asks next, against the server clock (#3750); over a minute late it may be
    /// asleep or offline, so then when it last pulled.
    static func waiting(lastPull: Double?, serverNow: Double?) -> String {
        guard let lastPull else { return "waiting for the Mac (it hasn't checked in yet)" }
        let age = max(0, (serverNow ?? lastPull) - lastPull), left = macChecksEvery - age
        guard serverNow != nil, left >= -60 else { return "waiting for the Mac (last checked in \(ago(age)))" }
        return "waiting for the Mac, which checks every \(Int(macChecksEvery / 60)) min: next in "
            + (left < 60 ? "under a minute" : "about \(Int((left / 60).rounded())) min")
    }

    /// #3751: who gets the next message, on the picker's button.
    static func target(picked: String?, defaultName: String?, in list: [ChannelSession]) -> String {
        if let picked { return "@" + ChannelSession.label(of: picked, in: list) }
        return defaultName.map { "Default: " + ChannelSession.label(of: $0, in: list) } ?? "Default"
    }

    static func defaultChoice(_ defaultName: String?, in list: [ChannelSession]) -> String {
        "Default session" + (defaultName.map { " (\(ChannelSession.label(of: $0, in: list)))" } ?? "")
    }

    /// One send's line, from its newest receipt (a later receipt wins) and any reply to it.
    static func status(for sendId: String, in state: ChannelState) -> String {
        var receipt: (ChannelEnvelope, ChannelContent.Receipt)?
        var replied = false
        for e in state.messages where e.dir == "up" {
            switch e.content {
            case .receipt(let r) where r.forId == sendId:
                if receipt == nil || e.seq > receipt!.0.seq { receipt = (e, r) }
            case .reply(let r) where r.to == sendId:
                replied = true
            default: break
            }
        }
        guard let (e, r) = receipt else { return waiting(lastPull: state.lastPull, serverNow: state.serverNow) }
        let to = r.session.map { " to " + ChannelSession.label(of: $0.name, title: $0.title, in: ChannelRow.sessions(state).sessions) } ?? ""
        switch r.status {
        case "delivered", "delivered_unconfirmed":
            if r.via == "set_default" { return "default session set\(to)" }
            let word = r.status == "delivered" ? "delivered" : "delivered (unconfirmed)"
            return "\(word)\(to) \(time(e.createdAt))" + (replied ? "" : ", no reply yet")
        case "not_delivered" where r.reason == "mac_signed_out":
            return "not delivered: the Mac signed out or turned the channel off"
        case "not_delivered":
            let phrases = [
                "empty_text": "the message was empty",
                "busy": "the session stayed busy",
                "unknown_kind": "the Mac didn't understand the message",
                "say_failed": "typing into the session failed",
                "interrupt_failed": "couldn't interrupt the session",
                "prompt_dismiss_failed": "couldn't clear the question the session was waiting on",
                "prosper_restarted": "Prosper restarted before delivering it",
                "delivery_unavailable": "delivery isn't available on this Mac yet",
                "unverified": "the Mac couldn't verify it",
            ]
            let why = r.reason.map { phrases[$0] ?? $0 }
            return "not delivered: " + [why, r.detail].compactMap { $0 }.joined(separator: ", ")
        case "no_such_session":
            let names = r.sessions.map { ChannelSession.label(of: $0.name, in: r.sessions) }.joined(separator: ", ")
            return (r.reason == "ambiguous" ? "more than one session matches" : "no such session")
                + (names.isEmpty ? "" : ". Sessions: \(names)")
        default:
            return r.status
        }
    }
}

// MARK: - Rows

enum ChannelRow: Identifiable, Equatable {
    case send(id: String, text: String, session: String?, status: String, queued: Bool)
    case reply(id: String, ChannelContent.Reply, from: String?, time: String)
    case prompt(id: String, ChannelContent.Prompt, from: String?)
    case sessions(id: String, defaultName: String?, [ChannelSession], time: String)
    case note(id: String, String)

    var id: String {
        switch self {
        case .send(let id, _, _, _, _), .reply(let id, _, _, _), .prompt(let id, _, _), .sessions(let id, _, _, _), .note(let id, _):
            return id
        }
    }

    /// The feed in order, then the outbox ("not sent yet"). Receipts fold into their send;
    /// one with no send on the phone shows as a note. Only the newest session list shows.
    /// Unknown kinds show nothing.
    static func rows(_ state: ChannelState) -> [ChannelRow] {
        let sendIds = Set(state.messages.filter { $0.dir == "down" }.map(\.id))
        let newestList = state.messages.lastIndex { $0.dir == "up" && $0.kind == "sessions" }
        let known = sessions(state)
        let label = { (name: String?) in name.map { ChannelSession.label(of: $0, in: known.sessions) } }
        let from = { (s: ChannelSession?) in s.map { ChannelSession.label(of: $0.name, title: $0.title, in: known.sessions) } }
        var rows: [ChannelRow] = []
        for (i, e) in state.messages.enumerated() {
            switch e.content {
            case .send(let text, let session, _) where e.dir == "down":
                rows.append(.send(id: e.id, text: text, session: label(session), status: Channel.status(for: e.id, in: state), queued: false))
            case .listRequest where e.dir == "down":
                // The Mac answers with the list itself, no receipt.
                rows.append(.send(id: e.id, text: "Asked for the session list", session: nil,
                                  status: newestList.map { $0 > i } == true ? "answered" : Channel.status(for: e.id, in: state), queued: false))
            case .reply(let r) where e.dir == "up":
                rows.append(.reply(id: e.id, r, from: from(r.session), time: Channel.time(e.createdAt)))
            case .prompt(let p) where e.dir == "up":
                rows.append(.prompt(id: e.id, p, from: from(p.session)))
            case .sessions(_, let list) where i == newestList:
                rows.append(.sessions(id: e.id, defaultName: known.defaultName, list, time: Channel.time(e.createdAt)))
            case .receipt(let r) where e.dir == "up" && !(r.forId.map(sendIds.contains) ?? false):
                rows.append(.note(id: e.id, "Receipt: \(r.status)" + (from(r.session).map { " (\($0))" } ?? "")))
            default: break
            }
        }
        for item in state.outbox {
            let content = ChannelContent(kind: item.kind, bodyJSON: item.bodyJSON)
            let status = item.failure.map { "not sent: \($0)" } ?? "not sent yet"
            if case .send(let text, let session, _) = content {
                rows.append(.send(id: item.clientId, text: text, session: label(session), status: status, queued: true))
            } else {
                rows.append(.send(id: item.clientId, text: "Asked for the session list", session: nil, status: status, queued: true))
            }
        }
        return rows
    }

    /// The newest `sessions` list (latest wins), for the picker. #3751: the Mac answers "Make … the default" with a
    /// receipt and no new list, so a newer such receipt names the default; an empty name is a Mac with none.
    static func sessions(_ state: ChannelState) -> (defaultName: String?, sessions: [ChannelSession]) {
        var chosen: String?, inline: [ChannelSession]?
        for e in state.messages.reversed() where e.dir == "up" {
            switch e.content {
            case .sessions(let d, let list):
                return (chosen ?? d.flatMap { $0.isEmpty ? nil : $0 }, inline ?? list)
            case .receipt(let r) where r.status == "no_such_session" && !r.sessions.isEmpty:
                if inline == nil { inline = r.sessions }
            case .receipt(let r) where r.status == "delivered" && r.via == "set_default":
                if chosen == nil { chosen = r.session?.name }
            default: break
            }
        }
        return (chosen, inline ?? [])
    }
}

// MARK: - Model

@MainActor
final class ChannelModel: ObservableObject {
    @Published private(set) var macs: [ChannelMac] = []
    @Published private(set) var macId: String?
    @Published private(set) var state = ChannelState()
    /// 403 not_a_phone: the relay sends only for a phone with an alert push token.
    @Published private(set) var needsNotifications = false
    @Published var notice: String?

    static let pageLimit = 50   // the relay runs on a free tier: small pages, cursors
    static let maxPages = 4

    private let defaults: UserDefaults
    private let client: () -> ChannelClient?
    private let turnOn: () async -> Bool
    private var flushing = false
    private var loading = false

    init(defaults: UserDefaults = .standard,
         client: @escaping () -> ChannelClient? = { Keychain.load().map { ChannelClient(session: $0.session) } },
         turnOn: @escaping () async -> Bool = { await LiveStatus.shared.turnOn() }) {
        self.defaults = defaults
        self.client = client
        self.turnOn = turnOn
    }

    private var feedAsked: Date?   // for the selected Mac
    /// Why the last Mac-list fetch failed; nil after a good answer.
    @Published private(set) var macsFailure: ChannelMacsFailure?

    var macName: String { macs.first { $0.id == macId }.map(name) ?? "Message a Session" }

    /// #3751: the name the user gave that Mac, as in the sessions list; the server's only without one. `mac_id` is
    /// the device id of the Mac's handshake, which MacNames is keyed by.
    func name(_ mac: ChannelMac) -> String { MacNames.name(macId: mac.id, fallback: mac.name) }

    /// The header text while no Mac is selected.
    var emptyText: String {
        switch macsFailure {
        case .unavailable: "The channel isn't available on the Prosper server yet."
        case .unreachable where macs.isEmpty: "Couldn't reach the Prosper server. Pull to retry."
        default: "No Mac has the channel on. Turn it on in Prosper's Settings on the Mac."
        }
    }
    var rows: [ChannelRow] { ChannelRow.rows(state) }
    func rows(at date: Date) -> [ChannelRow] { ChannelRow.rows(state.moved(to: date)) }

    /// The channel screen opened (or a channel alert tapped for `macId`): the Macs, then the
    /// outbox in order, then the feed. Offline, the cached state and the queued sends stay.
    func open(macId wanted: String?) async {
        let saved = defaults.string(forKey: ChannelStore.selectedKey)
        macs = ChannelStore.loadMacs(defaults: defaults)
        if let first = wanted ?? saved { select(first) }
        let answer = await client()?.macs() ?? .failure(.unreachable)
        if case .failure(let why) = answer { macsFailure = why }
        if case .success(let list) = answer {
            macsFailure = nil
            macs = list.macs
            defaults.set(try? JSONEncoder().encode(list.macs), forKey: ChannelStore.macsKey)
            if let n = list.serverNow { state.heard(n) }
            // The alert's or the saved Mac (already selected above) while the account still has it.
            let pick = macId.flatMap { id in list.macs.contains { $0.id == id } ? id : nil }
                ?? list.macs.first { $0.enabled }?.id ?? list.macs.first?.id
            if let pick, pick != macId { select(pick) }
        }
        await sync()
    }

    func select(_ id: String) {
        macId = id
        defaults.set(id, forKey: ChannelStore.selectedKey)
        state = ChannelStore.load(id, defaults: defaults)
        feedAsked = nil
        if let p = macs.first(where: { $0.id == id })?.lastPull { state.lastPull = p }
        needsNotifications = false
    }

    /// Foreground, a channel alert, pull to refresh: queued sends first, then the feed.
    /// `manual` also retries sends the relay refused.
    func sync(manual: Bool = false) async {
        await flush(manual: manual)
        await refresh()
    }

    /// Queues the send (its client_id fixed now) and posts it.
    func send(_ raw: String, picked: String?, setDefault: Bool = false) async {
        let (text, session) = Channel.route(raw, picked: picked)
        guard !text.isEmpty, text.utf8.count <= Channel.maxTextBytes else { return }
        var body: [String: Any] = ["origin_ts": Int(Date().timeIntervalSince1970), "text": text]
        if let session { body["session"] = session }
        // #3786: the Mac then takes the session by its name only, never another one that has this name as its title.
        if picked?.isEmpty == false { body["picked"] = true }
        if setDefault { body["set_default"] = true }
        enqueue("send", body)
        await sync()
    }

    func requestList() async {
        enqueue("list_request", ["origin_ts": Int(Date().timeIntervalSince1970)])
        await sync()
    }

    private func enqueue(_ kind: String, _ body: [String: Any]) {
        guard macId != nil, let data = try? JSONSerialization.data(withJSONObject: body, options: .sortedKeys),
              let json = String(data: data, encoding: .utf8) else { return }
        state.outbox.append(.init(clientId: UUID().uuidString.lowercased(), kind: kind, bodyJSON: json))
        persist()
    }

    /// Posts the outbox in order with each item's own client_id. A send that can't go now
    /// stops the run so a later one never overtakes it; a refusal is marked and skipped.
    func flush(manual: Bool = false) async {
        guard !flushing, let macId, let client = client() else { return }
        flushing = true
        defer { flushing = false }
        var tried: Set<String> = []
        while let item = state.outbox.first(where: { !tried.contains($0.clientId) && (manual || $0.failure == nil) }) {
            tried.insert(item.clientId)
            let outcome = await client.post(item, macId: macId)
            guard macId == self.macId else { return }   // the Mac changed mid-post: its state was swapped
            switch outcome {
            case .sent(let envelope):
                state.outbox.removeAll { $0.clientId == item.clientId }
                if let envelope, envelope.dir == "down" { state.add([envelope]) }
                needsNotifications = false
                notice = nil
            case .notAPhone:
                needsNotifications = true
                persist()
                return
            case .later(let why):
                notice = "Not sent yet: \(why). It goes when you open the channel again or pull to retry."
                persist()
                return
            case .refused(let why):
                if let i = state.outbox.firstIndex(where: { $0.clientId == item.clientId }) { state.outbox[i].failure = why }
            }
            persist()
        }
    }

    /// The feed after both cursors, page by page.
    func refresh(at date: Date = Date()) async {
        guard !loading, let macId, let client = client() else { return }
        loading = true
        feedAsked = date
        defer { loading = false }
        for _ in 0..<Self.maxPages {
            guard let page = await client.feed(macId: macId, afterUp: state.afterUp, afterDown: state.afterDown,
                                               limit: Self.pageLimit), macId == self.macId else { return }
            if page.invalidQuery { notice = "Couldn't load the messages. Update Prosper and try again."; return }
            let before = (state.afterUp, state.afterDown)
            state.merge(page)
            persist()
            if page.messages.count < Self.pageLimit || (state.afterUp, state.afterDown) == before { return }
        }
    }

    /// #3750: while a send waits for the Mac and the screen is open, the feed once after each time the Mac was due,
    /// so the line doesn't call a Mac late that has asked: the server tells of a delivery, not of a pull. Any
    /// question since that time counts; a Mac that stays away is asked about again after five minutes.
    func refreshIfDue(at date: Date = Date()) async {
        let s = state.moved(to: date), answered = Set(s.messages.compactMap { e -> String? in
            if case .receipt(let r) = e.content { return r.forId }
            return nil
        })
        guard let now = s.serverNow, let pull = s.lastPull, case let late = now - pull - Channel.macChecksEvery - 20, late >= 0,
              feedAsked.map({ date.timeIntervalSince($0) > min(late, Channel.macChecksEvery) }) ?? true,
              s.messages.contains(where: { $0.dir == "down" && $0.kind == "send" && !answered.contains($0.id) }) else { return }
        await refresh(at: date)
    }

    /// "Turn on notifications", then the same sends again with the same client_ids.
    func turnOnNotifications() async {
        guard await turnOn() else {
            notice = "Notifications are off for Prosper. Allow them in the Settings app, then try again."
            return
        }
        needsNotifications = false
        await sync()
    }

    func discard(_ clientId: String) {
        state.outbox.removeAll { $0.clientId == clientId }
        persist()
    }

    private func persist() {
        guard let macId else { return }
        ChannelStore.save(state, macId: macId, defaults: defaults)
    }
}
