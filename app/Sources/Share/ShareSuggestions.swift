import Foundation
import Intents
import UIKit

/// The sessions iOS may suggest in the share sheet's top row (#2798): each one opened or
/// shared to is donated as a conversation, and a tap on one opens Share › Prosper on it
/// (`ShareViewController`). iOS picks which to show, and where. An ended session's go.
enum ShareSuggestions {
    /// Settable for tests: the system's store.
    static var donate: (INInteraction) -> Void = { $0.donate(completion: nil) }
    static var delete: (_ group: String) -> Void = { INInteraction.delete(with: $0, completion: nil) }
    static var deleteAll: () -> Void = { INInteraction.deleteAll(completion: nil) }

    /// The conversations donated and not deleted since: the store can't be read back.
    private static let donatedKey = "share.donated"
    private static var donated: [String] {
        get { ShareInbox.defaults()?.stringArray(forKey: donatedKey) ?? [] }
        set { ShareInbox.defaults()?.set(newValue, forKey: donatedKey) }
    }

    /// "<Mac's UUID>/<session>": the UUID's length is fixed, so any name reads back whole.
    static func id(_ t: ShareTarget) -> String { "\(t.machine.uuidString)/\(t.session)" }

    static func target(_ id: String?) -> ShareTarget? {
        // By bytes: a name that starts with a combining mark joins the "/" into one Character.
        guard let b = id?.utf8, b.count > 37, b.dropFirst(36).first == UInt8(ascii: "/"),
              let machine = UUID(uuidString: String(decoding: b.prefix(36), as: UTF8.self)) else { return nil }
        return ShareTarget(machine: machine, session: String(decoding: b.dropFirst(37), as: UTF8.self))
    }

    static func intent(_ t: ShareTarget, title: String) -> INSendMessageIntent {
        let intent = INSendMessageIntent(recipients: nil, outgoingMessageType: .outgoingMessageText, content: nil,
                                         speakableGroupName: INSpeakableString(spokenPhrase: title),
                                         conversationIdentifier: id(t), serviceName: nil, sender: nil, attachments: nil)
        // Without one the share sheet shows an empty grey circle (#3321).
        intent.setImage(INImage(imageData: picture(id(t), title: title)), forParameterNamed: \.speakableGroupName)
        return intent
    }

    /// A session opened or shared to. Its interactions share a group, so each use counts and
    /// one delete takes them all.
    static func used(_ t: ShareTarget, title: String) {
        let interaction = INInteraction(intent: intent(t, title: title), response: nil)
        interaction.direction = .outgoing
        interaction.groupIdentifier = id(t)
        if !donated.contains(id(t)) { donated.append(id(t)) }
        donate(interaction)
    }

    /// `machine` listed `sessions`: its others have ended. Only for a list that succeeded.
    static func listed(_ sessions: [DchSession], on machine: UUID) {
        drop { $0.machine == machine && !sessions.map(\.name).contains($0.session) }
    }

    /// The saved Macs: a removed one's sessions go.
    static func saved(_ machines: [Machine]) {
        drop { t in !machines.contains { $0.id == t.machine } }
    }

    /// Signed out.
    static func clear() {
        donated = []
        deleteAll()
    }

    private static func drop(_ gone: (ShareTarget) -> Bool) {
        let ids = donated.filter { target($0).map(gone) ?? true }
        guard !ids.isEmpty else { return }
        donated.removeAll(where: ids.contains)
        ids.forEach(delete)
    }

    // MARK: - Picture (#3321)

    /// White letters read on each (4.5:1 or more).
    static let colors: [UInt32] = [0xC62828, 0xB84A00, 0x8A6100, 0x2E7D32, 0x00796B, 0x1769C2, 0x4350BD, 0x7E2FA8, 0xB01E62]

    /// The conversation's own colour, by its id: a rename keeps it, and the app and the extension
    /// agree. FNV-1a, since Swift's Hasher changes with each launch (#3321).
    static func color(_ id: String) -> UInt32 {
        let hash = id.utf8.reduce(UInt32(0x811C_9DC5)) { ($0 ^ UInt32($1)) &* 0x0100_0193 }
        return colors[Int(hash % UInt32(colors.count))]
    }

    /// "api-server" is AS, "demo" is D; a word that starts with an emoji is that emoji alone.
    /// Empty when the title has no letter, digit or emoji (#3321).
    static func initials(_ title: String) -> String {
        func isEmoji(_ c: Character) -> Bool {
            guard let p = c.unicodeScalars.first?.properties else { return false }
            return p.isEmojiPresentation || p.isEmoji && c.unicodeScalars.count > 1   // "1" is an emoji scalar too
        }
        let firsts = title.split { $0.isWhitespace || "-_./:".contains($0) }
            .compactMap { $0.first { $0.isLetter || $0.isNumber || isEmoji($0) } }.prefix(2)
        if let emoji = firsts.first(where: isEmoji) { return String(emoji) }
        return firsts.map { $0.uppercased().prefix(1) }.joined()
    }

    /// A square PNG; iOS cuts the circle, so the letters keep inside it. Safe on any thread (#3321).
    static func picture(_ id: String, title: String) -> Data {
        let side: CGFloat = 180, rgb = color(id), letters = initials(title)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { c in
            UIColor(red: CGFloat(rgb >> 16 & 255) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                    blue: CGFloat(rgb & 255) / 255, alpha: 1).setFill()
            c.fill(CGRect(x: 0, y: 0, width: side, height: side))
            func font(_ size: CGFloat) -> UIFont {
                let f = UIFont.systemFont(ofSize: size, weight: .semibold)
                return f.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: size) } ?? f
            }
            guard !letters.isEmpty else {
                if let symbol = UIImage(systemName: "terminal", withConfiguration: UIImage.SymbolConfiguration(font: font(72)))?
                    .withTintColor(.white, renderingMode: .alwaysOriginal) {
                    symbol.draw(at: CGPoint(x: (side - symbol.size.width) / 2, y: (side - symbol.size.height) / 2))
                }
                return
            }
            func width(_ f: UIFont) -> CGFloat { (letters as NSString).size(withAttributes: [.font: f]).width }
            var f = font(80)
            f = font(80 * min(1, 128 / width(f)))   // "WW" is wider than the circle
            // By the capitals' height: the line's own middle sits lower.
            (letters as NSString).draw(at: CGPoint(x: (side - width(f)) / 2, y: (side + f.capHeight) / 2 - f.ascender),
                                       withAttributes: [.font: f, .foregroundColor: UIColor.white])
        }
    }
}
