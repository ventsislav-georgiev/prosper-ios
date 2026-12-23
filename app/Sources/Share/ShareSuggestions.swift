import Foundation
import Intents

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
        INSendMessageIntent(recipients: nil, outgoingMessageType: .outgoingMessageText, content: nil,
                            speakableGroupName: INSpeakableString(spokenPhrase: title),
                            conversationIdentifier: id(t), serviceName: nil, sender: nil, attachments: nil)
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
}
