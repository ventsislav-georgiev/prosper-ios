import Foundation

/// #3517: what one connection to the page's port sends, request by request. Each request must carry the cookie only our web view has;
/// that cookie is taken out, and all else goes on byte by byte. So no other app on this phone gets to the Mac through the port.
struct PageGate {
    struct Refused: Error {}
    static let cookieName = "prosper-page", longestHead = 16 << 10

    /// 128 bits, new for each opening.
    static func newCookie() -> String { (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined() }

    let cookie: String
    private var head = Data()
    /// Bytes of the body still to come.
    private var body = 0
    /// After a request for another protocol (a WebSocket) no further request comes here.
    private var isOpen = false

    init(cookie: String) { self.cookie = cookie }

    /// What of `chunk` may go on; empty while a head is not whole.
    mutating func take(_ chunk: Data) throws -> Data {
        var rest = chunk, out = Data()
        while !rest.isEmpty {
            if isOpen { return out + rest }
            if body > 0 {
                let part = rest.prefix(body)
                out += part
                body -= part.count
                rest = rest.dropFirst(part.count)
                continue
            }
            head += rest
            let end = head.range(of: Data("\r\n\r\n".utf8))
            guard (end?.upperBound ?? head.count) <= Self.longestHead else { throw Refused() }
            guard let end else { break }
            rest = Data(head[end.upperBound...])
            out += try passed(Data(head[..<end.lowerBound]))
            head = Data()
        }
        return out
    }

    /// The head without our cookie. One that two readers could read in two ways is refused.
    private mutating func passed(_ head: Data) throws -> Data {
        guard let text = String(data: head, encoding: .isoLatin1) else { throw Refused() }
        var lines = text.components(separatedBy: "\r\n"), hasCookie = false, lengths = Set<Int>()
        for (i, line) in lines.enumerated().reversed() {
            guard !line.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" }) else { throw Refused() }
            guard i > 0 else { break }
            guard let colon = line.firstIndex(of: ":"), line.first != " ", line.first != "\t" else { throw Refused() }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch line[..<colon].lowercased() {
            case "cookie":
                let all = value.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
                let others = all.filter { !$0.hasPrefix(Self.cookieName + "=") }
                if all.contains("\(Self.cookieName)=\(cookie)") { hasCookie = true }
                if others.isEmpty { lines.remove(at: i) } else { lines[i] = "\(line[..<colon]): " + others.joined(separator: "; ") }
            case "content-length":
                guard let n = Int(value), n >= 0 else { throw Refused() }
                lengths.insert(n)
            // No web view sends one, and its end would have to be found.
            case "transfer-encoding": throw Refused()
            case "upgrade": isOpen = true
            default: break
            }
        }
        guard hasCookie, lengths.count <= 1, let out = (lines.joined(separator: "\r\n") + "\r\n\r\n").data(using: .isoLatin1) else { throw Refused() }
        body = lengths.first ?? 0
        return out
    }

    /// No CORS header, so no page of another address can read it.
    static let refusal: Data = {
        let text = "Only the page that Prosper opened can use this address. If this is that page, close it and open it again."
        return Data(("HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\n"
            + "Content-Length: \(text.utf8.count)\r\nConnection: close\r\n\r\n\(text)").utf8)
    }()
}
