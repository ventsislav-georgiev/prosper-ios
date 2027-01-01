import Foundation
import UniformTypeIdentifiers
import os

/// #2493: a clip a keyboard keeps goes to the Mac at once, live (#718), no hop to the app.
/// Phone to Mac only, the one clip: the Mac to phone pull and any backlog stay the app's
/// (`ClipboardSync`). The same gates as the app's sync: the Mac the app's last handshake saw
/// listing "clipboard" (`mac`, written by `ClipboardSync.offer`), Sync with Mac (`key`), Full
/// Access (the caller's), and concealed or transient clips, which never reach the store.
/// One upload over the CommandPanel's path (#735): the Mac's addresses in order, a
/// `ProsperTransport` each, the upload itself the probe. No polling, no timer, no background
/// task. A failure is only logged; the app's next sync sends it.
///
/// Here, in Sources/Keys, as the keyboards build it: what both sides share, the State and
/// its `sent`, lives here too, so a clip sent from either is never sent again by the other.
@MainActor
enum ClipboardPush {
    /// "Sync with Mac", in the App Group. On by default: the Mac's own toggle is the opt-in.
    static let key = "clipboard.syncWithMac"
    /// The Mac to push to, while its last handshake listed "clipboard": a `Mac`.
    static let macKey = "clipboard.mac"
    /// #718: a clip copied this recently goes up live; older never takes the Mac's pasteboard.
    static let liveAge: TimeInterval = 600
    /// ponytail: an image over this isn't moved; the store keeps it at 1024 px anyway.
    static let imageMax = 16 << 20

    struct Mac: Codable, Equatable {
        var id: String
        var addresses: [String]
    }

    /// What a Mac was sent and seen up to, per saved machine.
    struct State: Codable, Equatable {
        var since: String?
        var sent: [UUID] = []
        /// The rows past `since` a cut run already took or skipped, so the next skips them.
        var pulled: [String] = []
    }

    private static let log = Logger(subsystem: "eu.illegible.prosper", category: "clipboard")

    static func on(_ defaults: UserDefaults?) -> Bool {
        defaults?.object(forKey: key) as? Bool ?? true
    }

    static func state(_ machine: String, _ defaults: UserDefaults?) -> State {
        defaults?.data(forKey: "clipboard.sync." + machine).flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
    }

    /// Re-read before write: the app and a keyboard both write the State. `sent` another process
    /// added meanwhile is kept, unless in `gone` (the writer pruned it); the rest is `state`'s.
    /// ponytail: no lock; a write landing between this read and write loses its `sent`, and that
    /// clip goes once more, which the Mac skips by id.
    static func save(_ state: inout State, _ machine: String, _ defaults: UserDefaults?, gone: Set<UUID> = []) {
        let sent = Set(state.sent)
        state.sent += Self.state(machine, defaults).sent.filter { !sent.contains($0) && !gone.contains($0) }
        defaults?.set(try? JSONEncoder().encode(state), forKey: "clipboard.sync." + machine)
    }

    /// Taken, or skipped for good: a known id or the same content (duplicate), too old, not
    /// takeable. A failed write or no room goes again next time.
    static func done(_ sent: ClipboardSent) -> [UUID] {
        (sent.added + sent.skipped.filter { !["write_failed", "no_space"].contains($0.value) }.keys).compactMap(UUID.init(uuidString:))
    }

    /// `clip` as an upload: text, or its image's file up to `imageMax`; nil for neither.
    static func upload(_ clip: ClipboardHistory.Clip, history: ClipboardHistory, live: Bool) -> ClipboardUpload? {
        if let text = clip.text {
            return ClipboardUpload(id: clip.id, date: clip.date, data: Data(text.utf8), kind: "text", live: live)
        }
        guard let name = clip.image, let data = try? Data(contentsOf: history.url(name)), data.count <= imageMax else { return nil }
        let mime = UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType
        return ClipboardUpload(id: clip.id, date: clip.date, data: data, mime: mime, live: live)
    }

    /// The upload to the first of the Mac's addresses that takes it. #2945: its key is looked up by its id, and a Mac
    /// removed from the list gets nothing. Settable for tests.
    static var send: (Mac, ClipboardUpload) async throws -> ClipboardSent = { mac, item in
        guard let id = UUID(uuidString: mac.id) else { throw TransportError.macRemoved }
        return try await connectFirst(mac.addresses) { try await ProsperTransport(host: $0, mac: .mac(id, byItself: true)).clipboardUpload(item) }.0
    }

    /// The keyboard kept `clip` (`ClipboardHistory.kept`): up to the Mac, if every gate is open.
    static func kept(_ clip: ClipboardHistory.Clip, history: ClipboardHistory, fullAccess: Bool,
                     defaults: UserDefaults? = KeyboardSettings.store(), now: Date = Date()) async {
        guard fullAccess, clip.source == nil, on(defaults),
              let mac = defaults?.data(forKey: macKey).flatMap({ try? JSONDecoder().decode(Mac.self, from: $0) }),
              !state(mac.id, defaults).sent.contains(clip.id),
              let item = upload(clip, history: history, live: now.timeIntervalSince(clip.date) <= liveAge) else { return }
        do {
            let ids = done(try await send(mac, item))
            guard !ids.isEmpty else { return }
            var s = state(mac.id, defaults)
            s.sent += ids
            save(&s, mac.id, defaults)
        } catch {
            log.error("clipboard push: \(error.localizedDescription, privacy: .public)")   // the app's next sync sends it
        }
    }
}

extension ClipboardPush.State {
    /// A state saved before a field was added reads, keeping what it had.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        since = try c.decodeIfPresent(String.self, forKey: .since)
        sent = try c.decodeIfPresent([UUID].self, forKey: .sent) ?? []
        pulled = try c.decodeIfPresent([String].self, forKey: .pulled) ?? []
    }
}
