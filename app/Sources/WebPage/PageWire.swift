import Foundation
import Network

// #3517: frame 0x39 and 0x3a, as docs/protocol/remote-frames.md of Prosper has them ("0x39 web"): the pages in a session's browser
// blocks, the address of one, and connections carried to its port on the Mac.

/// #3517: why the Mac did not do it: the `code` of its 0x13.
enum PageRefusal: String, Sendable, CaseIterable {
    case off
    case notYou = "not_you"
    case noBlock = "no_block"
    case noPage = "no_page"
    case notHere = "not_here"
    case moved, full
    case noAnswer = "no_answer"
    case busy
    case badRequest = "bad_request"
    case version
    case tooLarge = "too_large"
    /// No code, or one this version does not know. Never on the wire.
    case other = ""
    /// What came is no reply to what was asked. Never on the wire.
    case unreadable = " "
}

/// #3517: why there is no page, or why a connection of it was not carried. Nothing of an address is in it.
enum PageTrouble: Error {
    case mac(PageRefusal)
    /// Its `ops` lack the words.
    case macTooOld
    /// #3720: a picture is asked only from a Mac whose key a person confirmed.
    case notConfirmed
    /// The Mac was not reached, or the link went: what TransportError.message takes.
    case link(any Error)
    /// What `open` gave is not a page that may be loaded here.
    case badAddress
    /// Another app holds the page's port on this phone; or the phone gives no port.
    case portTaken, noPort
    /// The web view could not get its rules.
    case setUp
    /// The system took the port away while the page was open.
    case portLost
    /// The system ended the page.
    case pageStopped
}

/// #3517: one row of `list`.
struct PageBlock: Equatable, Identifiable, Sendable {
    enum Way: String, Sendable { case page, picture, none }
    enum State: String, Sendable { case loading, page, failed, crashed, unloaded }

    let id, title: String
    /// Scheme, host and port alone.
    let address: String
    /// `page` can be opened here, and `picture` with `hasPictures`.
    let way: Way
    let state: State
    var isStrict = false, isMine = false, isTaken = false
    /// #3720: the Mac that listed it gives pictures to this phone. From its `ops`, never from the row.
    var hasPictures = false

    var spot: PageSpot? { PageSpot(URL(string: address)) }

    /// nil: a row this version cannot read. A word it does not know is a page that cannot be opened.
    init?(_ row: [String: Any]) {
        guard let id = row["block"] as? String else { return nil }
        self.id = id
        title = DchSession.Block.text(row["title"]) ?? ""
        address = DchSession.Block.text(row["address"]) ?? ""
        way = (row["way"] as? String).flatMap(Way.init) ?? .none
        state = (row["state"] as? String).flatMap(State.init) ?? .failed
        (isStrict, isMine, isTaken) = (row["strict"] as? Bool ?? false, row["mine"] as? Bool ?? false, row["taken"] as? Bool ?? false)
    }
}

/// #3660: where a page is, as far as it is shown and compared: never a path.
struct PageSpot: Equatable, Sendable {
    let scheme, host: String, port: UInt16

    init?(_ url: URL?) {
        guard let parts = url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: true) }), let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.encodedHost?.lowercased(), !host.isEmpty, let port = UInt16(exactly: parts.port ?? (scheme == "http" ? 80 : 443)) else { return nil }
        (self.scheme, self.host, self.port) = (scheme, host, port)
    }

    /// On the Mac it means the Mac, here it would mean the phone.
    var isLocal: Bool { ["127.0.0.1", "localhost", "[::1]"].contains(host) }
    var text: String { port == (scheme == "http" ? 80 : 443) ? host : "\(host):\(port)" }
}

/// #3517: the address `open` gave, checked: http, this device by one of its three names, no user part. It can hold a key, so it
/// never writes itself out.
struct PageAddress: Equatable, Sendable, PasskeyPrivate {
    let url: URL
    /// As in the address: 127.0.0.1, localhost or [::1].
    let host: String
    let port: UInt16
    /// Without the brackets, as URL and a cookie's domain have it.
    var name: String { host == "[::1]" ? "::1" : host }
    var sizes: KeyValuePairs<String, Int> { ["url": url.absoluteString.utf8.count] }

    /// A reply on port 8771 is no proof of the Mac, so nothing in it is believed.
    init?(_ reply: [String: Any]) {
        guard let text = reply["address"] as? String, let parts = URLComponents(string: text, encodingInvalidCharacters: false),
              parts.scheme == "http", let host = parts.encodedHost, ["127.0.0.1", "localhost", "[::1]"].contains(host),
              parts.user == nil, parts.password == nil, let port = UInt16(exactly: parts.port ?? 80), port > 0,
              PasskeyAsk.whole(reply["port"]) == Int(port), let url = parts.url else { return nil }
        (self.url, self.host, self.port) = (url, host, port)
    }

    /// Whether `other` is at the same port of the same name.
    func serves(_ other: URL) -> Bool {
        other.scheme == "http" && other.host == name && (other.port ?? 80) == Int(port) && other.user == nil && other.password == nil
    }
}

enum PageWire {
    static let type: UInt8 = 0x39, end: UInt8 = 0x3a
    static let version = 1
    /// Of a request, of a reply, and of a 0x10 on a carried connection.
    static let piece = 64 << 10
    /// For one reply.
    static let limit = 10.0

    static func request(_ word: String, _ session: String, _ more: [String: Any] = [:]) throws -> Data {
        let fields = more.merging(["v": version, "do": word, "session": session]) { $1 }
        let payload = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
        guard payload.count <= piece else { throw PageTrouble.mac(.tooLarge) }
        return FrameCodec.encode(type, payload)
    }

    /// The fields of a 0x14; a 0x13 throws its code.
    static func reply(_ frame: (type: UInt8, payload: Data)) throws -> [String: Any] {
        typealias F = ProsperTransport.F
        let fields = (try? JSONSerialization.jsonObject(with: frame.payload)) as? [String: Any]
        if frame.type == F.error {
            let code = (fields?["code"] as? String).flatMap(PageRefusal.init) ?? .other
            throw PageTrouble.mac(code == .unreadable ? .other : code)
        }
        guard frame.type == F.ok, let fields, PasskeyAsk.whole(fields["v"]) == version else { throw PageTrouble.mac(.unreadable) }
        return fields
    }
}

extension ProsperTransport {
    /// #3517: the browser blocks of a session.
    func pages(of session: String) async throws -> [PageBlock] {
        let (reply, words) = try await askPage(PageWire.request("list", session), needs: [.blocks])
        guard let rows = reply["blocks"] as? [[String: Any]] else { throw PageTrouble.mac(.unreadable) }
        return rows.compactMap(PageBlock.init).map { row in
            var block = row
            block.hasPictures = words.contains(.look)
            return block
        }
    }

    /// #3517: the whole address of one. Only from a Mac that carries too: without that it is of no use here.
    func page(_ block: String, of session: String) async throws -> PageAddress {
        let reply = try await askPage(PageWire.request("open", session, ["block": block]), needs: [.blocks, .carry]).reply
        guard let address = PageAddress(reply) else { throw PageTrouble.badAddress }
        return address
    }

    /// On a connection of its own, after the 0x18 that came on it: a Mac without the words would not answer at all.
    private func askPage(_ request: Data, needs: Set<MachineInfo.PageWord>) async throws -> (reply: [String: Any], words: Set<MachineInfo.PageWord>) {
        let link = try await link(), conn = link.conn
        defer { conn.cancel() }
        guard let info = await hello(link) else { throw TransportError.hostUnreachable("no handshake") }
        guard MachineInfo.supports(info.proto), info.pages.isSuperset(of: needs) else { throw PageTrouble.macTooOld }
        conn.send(content: request, completion: .contentProcessed { _ in })
        return try await withDeadline(seconds: replyDeadline ?? PageWire.limit) {
            var buf = Data()
            return (try PageWire.reply(try await withTaskCancellationHandler {
                try await FrameCodec.read(from: conn, &buf, max: PageWire.piece)
            } onCancel: { conn.cancel() }), info.pages)
        }
    }
}
