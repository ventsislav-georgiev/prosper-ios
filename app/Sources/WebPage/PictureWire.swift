import CoreGraphics
import ImageIO
import Network
import UniformTypeIdentifiers

// #3521: `look` and `act` of frame 0x39, and frame 0x3b, as docs/protocol/remote-frames.md of Prosper has them ("0x3b webPicture"): what a
// page on the Mac looks like, and what the person does on it. A picture and a typed text are in memory alone.

/// #3521: the payload of a 0x3b, checked. What is none of these is not shown.
struct PagePicture: PasskeyPrivate {
    static let head = 30, longest = 1_568, most = 4 << 20

    let number, page: UInt32
    /// In dots.
    let width, height: Int
    /// Dots for each point of the page on the Mac.
    let scale: Double
    /// How far the page is scrolled, in points.
    let scroll: CGPoint
    private let bytes: Data
    var sizes: KeyValuePairs<String, Int> { ["bytes": bytes.count] }

    /// Nothing is decoded here: the file's own head has to say the form and the size that the frame says.
    init?(_ payload: Data) {
        let all = Data(payload.prefix(Self.head))
        guard all.count == Self.head, payload.count - Self.head <= Self.most else { return nil }
        func whole(_ at: Int) -> UInt32 { all[at..<(at + 4)].reduce(0) { $0 << 8 | UInt32($1) } }
        func signed(_ at: Int) -> Double { Double(Int32(bitPattern: whole(at))) }
        let wide = whole(6), high = whole(10), dots = whole(14)
        guard all[0] == 1, whole(1) != 0, wide <= Self.longest, high <= Self.longest, dots != 0 else { return nil }
        let form: (type: UTType, end: [UInt8])
        switch all[5] {
        case 1: form = (.jpeg, [0xff, 0xd9])
        case 2: form = (.png, [0, 0, 0, 0, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82])
        default: return nil
        }
        (number, page, width, height) = (whole(1), whole(26), Int(wide), Int(high))
        (scale, scroll) = (Double(dots) / 65_536, CGPoint(x: signed(18), y: signed(22)))
        bytes = Data(payload.dropFirst(Self.head))
        // ImageIO takes half a file for a whole one, so its end is looked at too.
        guard bytes.suffix(form.end.count).elementsEqual(form.end),
              let source = Self.source(bytes), CGImageSourceGetType(source) == form.type.identifier as CFString,
              let own = CGImageSourceCopyPropertiesAtIndex(source, 0, Self.keepsNothing) as? [CFString: Any],
              own[kCGImagePropertyPixelWidth] as? Int == width, own[kCGImagePropertyPixelHeight] as? Int == height else { return nil }
    }

    private static let keepsNothing = [kCGImageSourceShouldCache: false] as CFDictionary
    private static func source(_ bytes: Data) -> CGImageSource? { CGImageSourceCreateWithData(bytes as CFData, keepsNothing) }

    /// Decoded into memory of our own, which goes with the image. nil: it cannot be.
    func image() -> CGImage? {
        guard let source = Self.source(bytes), let image = CGImageSourceCreateImageAtIndex(source, 0, Self.keepsNothing),
              let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return canvas.makeImage()
    }
}

/// #3521: one thing the person does on the page. Places are in points of the page, from the top left of the picture. It can hold a password.
enum PageAct: PasskeyPrivate {
    enum Key: String, CaseIterable, Sendable { case enter, tab, escape, backspace, left, right, up, down }

    case tap(CGPoint)
    /// How far the page goes to the right and down.
    case scroll(CGPoint, by: CGVector)
    case text(String, mark: Int)
    case key(Key, mark: Int)
    case give

    static let longestText = 16 << 10, farthest = 10_000.0

    var sizes: KeyValuePairs<String, Int> { if case .text(let text, _) = self { ["text": text.utf8.count] } else { [:] } }

    fileprivate var fields: [String: Any] {
        switch self {
        case .tap(let at): ["tap": ["x": at.x, "y": at.y]]
        case .scroll(let at, let by): ["scroll": ["x": at.x, "y": at.y, "dx": by.dx, "dy": by.dy]]
        case .text(let text, let mark): ["text": text, "mark": mark]
        case .key(let key, let mark): ["key": key.rawValue, "mark": mark]
        case .give: ["give": true]
        }
    }
}

/// #3521: the field that has the focus on the Mac: its kind, never what stands in it.
struct PageField: Equatable, Sendable {
    enum Kind: String, Sendable { case text, password, email, number }
    let kind: Kind
    /// Of the newest answer. nil: nothing can be typed until the next one.
    var mark: Int?
}

/// #3521: how an act ended.
struct PageAnswer {
    enum Word: String, Sendable {
        case done, stale, later, busy
        case inUseThere = "in_use_there"
        /// No reply came, or none that this version knows: it may have been done. Never on the wire.
        case unanswered = ""
    }

    let word: Word
    /// Whether the person has the page now; nil: it does not say.
    var taken: Bool?
    var field: PageField?

    init(_ word: Word) { self.word = word }

    init(_ fields: [String: Any]) {
        word = (fields["act"] as? String).flatMap(Word.init) ?? .unanswered
        if word == .done || word == .stale { taken = PasskeyAsk.bool(fields["taken"]) }
        if word == .done, let kind = (fields["field"] as? String).flatMap(PageField.Kind.init), let mark = PasskeyAsk.whole(fields["mark"]), mark > 0 {
            field = PageField(kind: kind, mark: mark)
        }
    }
}

enum PictureWire {
    static let type: UInt8 = 0x3b
    /// Of any frame on a connection for pictures.
    static let longest = PagePicture.head + PagePicture.most

    enum Reply { case picture(PagePicture), same, act(PageAnswer) }

    /// `after`: the number of the picture that is here; 0: none.
    static func look(_ session: String, _ block: String, after: UInt32) throws -> Data {
        try PageWire.request("look", session, ["block": block].merging(after == 0 ? [:] : ["after": after]) { $1 })
    }

    /// `n`: the number of the picture the person saw.
    static func act(_ session: String, _ block: String, n: UInt32, _ act: PageAct) throws -> Data {
        try PageWire.request("act", session, act.fields.merging(["block": block, "n": n]) { $1 })
    }

    /// A 0x13 throws its code.
    static func reply(_ frame: (type: UInt8, payload: Data)) throws -> Reply {
        if frame.type == type {
            guard let picture = PagePicture(frame.payload) else { throw PageTrouble.mac(.unreadable) }
            return .picture(picture)
        }
        let fields = try PageWire.reply(frame)
        if fields["act"] != nil { return .act(PageAnswer(fields)) }
        guard PasskeyAsk.bool(fields["same"]) == true else { throw PageTrouble.mac(.unreadable) }
        return .same
    }
}

extension ProsperTransport {
    /// #3521: a connection for `look` and `act`: to port 8772 under a key that a person confirmed, and with the word in the 0x18 that came on it.
    func pictures() async throws -> NWConnection {
        let link = try await link(), conn = link.conn
        do {
            guard let key = link.key else { throw PageTrouble.macTooOld }   // port 8771 never has the word
            guard SavedMacs.isConfirmed(key.hash) else { throw PageTrouble.notConfirmed }
            guard let info = await hello(link) else { throw TransportError.hostUnreachable("no handshake") }
            guard MachineInfo.supports(info.proto), info.pages.contains(.look) else { throw PageTrouble.macTooOld }
            return conn
        } catch {
            conn.cancel()
            throw error
        }
    }
}
