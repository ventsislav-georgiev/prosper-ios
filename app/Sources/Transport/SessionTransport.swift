import Foundation

/// A dch session as presented to the UI (PLAN §11). `name` is the real dch
/// session name (shared with standalone dch); `alias` is the optional display
/// label from dch's alias sidecar.
struct DchSession: Identifiable, Hashable {
    var name: String
    var alias: String?
    /// dch's agent state for the session — `working`, `idle`, `blocked` or `done`,
    /// resolved server-side from the session's rendered screen. Empty/nil when the
    /// Mac runs an older Prosper (no state in the list response).
    var state: String? = nil
    /// Live subagents on the session's Claude Code agent panel, as dch counts them.
    /// 0 when there are none, or the Mac's dch is too old to say.
    var agents: Int = 0
    /// #2155: the session's agent, "claude" or "codex" (the Mac list row's `agent`); nil = shell, unknown, or an older Mac.
    var agent: String? = nil
    /// #2197: older hosts send no `agent`; a non-empty `claude_session_id` then means Claude (the Mac's AgentKind.of).
    var claudeSessionId: String? = nil
    /// #2197: claude or codex, not a shell.
    var isAgent: Bool { agent == "claude" || agent == "codex" || !(claudeSessionId ?? "").isEmpty }
    var meta: SessionMeta? = nil     // PRs and tasks; nil draws the row as before
    /// #2081: running shells, once the Mac's list sends a `shells` count; nil until then, so none show.
    var shells: Int? = nil
    /// #2137: open questions, once the Mac's list sends a `questions` count (0 included); nil = unknown, never 0.
    var questions: Int? = nil
    /// #2157: pending schedules, once the Mac's list sends a `schedules` count (0 included); nil = unknown, never 0.
    var schedules: Int? = nil
    /// #1502: the session's own title, sent only when it differs from the alias; nil from an older Mac. Searched by the Sidekicks split, never shown.
    var harness: String? = nil
    /// The Mac's cap on it, in UTF-8 bytes (DchListRow.maxHarnessBytes); a longer one is outside data and dropped.
    static let maxHarnessBytes = 3 * 8191
    /// #2442: dch's group for the row (the list's `group`): .some(nil) is Ungrouped; nil is an older dch
    /// that sends no key, so the phone matches the patterns itself. `groupManual`: a Mac move's group, nil = Automatic.
    var group: String?? = nil
    var groupManual: String? = nil
    /// #1532: the Mac row's model label and effort, only where they differ from the Mac's Default, and the last
    /// activity (epoch seconds, whole minutes); nil from an older Mac or its fork-list fallback, so nothing shows.
    var model: String? = nil
    var effort: String? = nil
    var activity: Int? = nil
    static let maxModelBytes = 128
    static let efforts: Set<String> = ["low", "medium", "high", "xhigh", "max"]
    /// #1532: outside text: printable ASCII up to `maxModelBytes`, trimmed; anything else, or nothing left, is nil.
    static func model(_ v: Any?) -> String? {
        guard let s = v as? String, s.utf8.count <= maxModelBytes, s.utf8.allSatisfy({ (0x20...0x7E).contains($0) }) else { return nil }
        let t = s.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? nil : t
    }
    /// #3297: a session a program started as a block (a page, a tool); nil for an ordinary one or an older Mac.
    var block: Block? = nil
    struct Block: Hashable {
        /// Its own title, else its type.
        var title: String
        /// The session it belongs to: its title in the list, else the name sent; nil when none was.
        var beside: String?
        /// The Mac's own cap (DchListRow.Block.maxText); in scalars, so stacked marks count too.
        static let maxText = 120
        /// Outside text: one plain line, cut at the cap; nil for another type or when nothing of it would be seen.
        static func text(_ v: Any?) -> String? {
            guard let s = v as? String else { return nil }
            let t = SessionMeta.plain(String(s.unicodeScalars.prefix(maxText))).trimmingCharacters(in: .whitespaces)
            return t.unicodeScalars.contains { !$0.properties.isDefaultIgnorableCodePoint && !$0.properties.isWhitespace } ? t : nil
        }
    }
    var id: String { name }
    var title: String { alias ?? block?.title ?? name }
    /// #3297: the list's order: a block's title is its program's and may change, and its row must not jump.
    var orderTitle: String { alias ?? name }
}

/// Terminal byte streams for one attached session. Output is delivered in
/// arrival order, losslessly (PLAN §14.2 — the whole value prop). `input` and
/// `resize` flow back to the pty.
protocol TerminalStream: AnyObject {
    /// Async sequence of raw output bytes, in order, never dropped.
    var output: AsyncStream<ArraySlice<UInt8>> { get }
    /// True once the remote process exited (server sent the exit frame). Lets the
    /// reconnect loop tell a clean `exit` apart from a dropped link.
    var exited: Bool { get }
    /// The server's own words when it refused the attach (error 0x13, e.g. dch serve's
    /// "no session named …"), or #1553's detach line. Set before `output` finishes; no
    /// automatic retry, only the user's.
    var refusal: String? { get }
    /// Send keystrokes / pasted bytes to the pty. Returns false when the stream is
    /// already closed and did NOT take the bytes — the caller still owns them. True
    /// means handed to the transport; if the transport later finds they never reached
    /// the socket it hands them back through `onUnsent`.
    @discardableResult func send(_ bytes: ArraySlice<UInt8>) -> Bool
    /// Notify the pty of a new terminal size.
    func resize(cols: Int, rows: Int)
    /// Force the remote program to repaint (after a soft-keyboard relayout),
    /// without reattaching the socket.
    func requestRedraw()
    /// Ask the server for dch's own rendered screen (its VT mirror) and deliver it
    /// to `onScreen`. Unlike `requestRedraw` this needs nothing from the remote
    /// program: whatever dch has is authoritative, so the client can repaint from
    /// it even when the TUI refuses to redraw. Never fires when the session's
    /// master has no mirror (older dch).
    func requestSnapshot()
    /// Put an image on the CLIPBOARD OF THE MACHINE running the session, so the
    /// ctrl-V we send next pastes it. Claude Code reads its own machine's
    /// clipboard, and Universal Clipboard doesn't reliably carry phone images
    /// there, so the bytes travel with the request.
    /// Same contract as `send`.
    @discardableResult func putClipboard(_ image: Data) -> Bool
    /// Frames the transport accepted but could not hand to the socket (the send
    /// failed before reaching the kernel), in send order. Called before `output`
    /// finishes, on any thread. `mayHaveArrived` (#1007): the send never reported either
    /// way, so the host may already have it.
    var onUnsent: ((Outbound, _ mayHaveArrived: Bool) -> Void)? { get set }
    /// Sink for `requestSnapshot` replies — a full screen in ANSI, ready to feed.
    var onScreen: ((ArraySlice<UInt8>) -> Void)? { get set }
    /// Detach this client (session keeps running).
    func close()
}

extension TerminalStream {
    var refusal: String? { nil }   // a Prosper Mac never refuses an attach
}

/// One user-originated write, queued by `SessionConnection` while no stream can take it.
enum Outbound: Equatable {
    case bytes([UInt8])
    case clipboard(Data)
}

/// Pluggable transport so SSH and the Prosper-hosted dch-server both fit behind
/// one surface (PLAN §11). The app is written against this; the concrete
/// transport is chosen at connect time.
protocol SessionTransport: AnyObject {
    func listSessions() async throws -> [DchSession]
    /// Attach (or create) a session and return its live byte stream.
    func attach(name: String, cols: Int, rows: Int) async throws -> TerminalStream
    /// Start a new session running `command` (default name when nil; dch's `$SHELL` when empty)
    /// in config group `group` (nil = by pattern; #2084, only with `.createGroup`).
    func create(name: String?, command: [String], cols: Int, rows: Int, group: String?) async throws -> TerminalStream
    func kill(name: String) async throws
    /// Set (or clear, when nil/empty) a session's display alias.
    func rename(name: String, alias: String?) async throws
    /// #590: the ended sessions dch recorded, newest first, at most 50.
    func history() async throws -> [DchHistoryRow]
    /// #590: bring a recorded session back (`nil` = every one dch can take). Returns the
    /// names it runs under: a live name comes back as a free `<name>-N`. #668: `noMessage`
    /// relaunches without typing the resume message (dch 1.27.0, `.reviveNoMessage`).
    func revive(name: String?, noMessage: Bool) async throws -> (names: [String], message: String?)
    /// #590: restart live sessions' agents (`nil` = all). Every name must be live, or none runs.
    func restart(names: [String]?) async throws -> [String]
    /// #590: stop live sessions; dch records them, so `revive` can bring them back.
    func stop(names: [String]) async throws -> [String]
    /// #614: the Mac's snippets and quicklinks, or `unchanged` when `etag` is still theirs.
    func library(etag: String?) async throws -> LibraryReply
    /// #634: pin (or unpin) a History record; a pinned one survives Clear unpinned.
    func pin(name: String, pin: Bool) async throws -> [String]
    /// #634: remove one unpinned History record; the Mac refuses a pinned one.
    func forget(name: String) async throws -> [String]
    /// #634: Clear unpinned, over every History dir.
    func forgetAll() async throws -> HistoryCleared
    /// #621: the Mac's clipboard history, newest first, paged on with `before`; only [] is the end.
    func clipboardList(limit: Int, before: String?, since: String?) async throws -> [ClipboardRow]
    /// #621: one item's bytes, refused past `max`, and the sha256 the Mac gave for them.
    /// #712: `maxSide`, an image's long side at most that, once the Mac lists clipboard_max_side.
    func clipboardItem(id: String, max: Int, maxSide: Int?) async throws -> (sha256: String, data: Data)
    /// #621: phone text into the Mac's clipboard history, never its pasteboard.
    func addClipboardHistory(_ items: [ClipboardText]) async throws -> ClipboardSent
    /// #621: one phone image into the Mac's clipboard history, on a connection of its own.
    func clipboardUpload(_ item: ClipboardUpload) async throws -> ClipboardSent
    /// #646: the Mac's local models (one, or none when it isn't on disk).
    func models() async throws -> [LocalModel]
    /// #646: one reply from the Mac's local model, chunk by chunk, on a connection of its own.
    /// Ending the stream's consumer closes the connection, which stops the generation.
    func chat(_ messages: [ChatMessage]) -> AsyncThrowingStream<String, Error>
    /// #615: the Mac's palette commands, while its Run commands from iPhone toggle is on.
    func commands() async throws -> [MacCommand]
    /// #615: one command run on the Mac, `argument` for one that takes text.
    func runCommand(id: String, argument: String?) async throws -> CommandResult
    /// #730: the phone's own snippets, replacing the Mac's copy of them; the Mac echoes the hash.
    func putPhoneSnippets(_ body: Data) async throws -> (count: Int, hash: String)
    /// #761: this side's sidekick pattern out, the Mac's winner of the two back.
    func sidekickSync(_ mine: SidekickValue) async throws -> SidekickValue
    /// #1769: the Mac's session groups, read only; the phone never writes them.
    func groupsSync() async throws -> [SessionGroup]
    /// #775: the Mac's 0x2e watch stream, on a connection of its own, as `device`. Finishes when
    /// the Mac closes it cleanly; throws `.server` on its error 0x13 (`.refused` with a code, #827),
    /// anything else when it died.
    /// Ending the consumer closes the connection.
    func watch(device: String?) -> AsyncThrowingStream<WatchEvent, Error>

    /// #2083: one dch verb on a dch serve host (its `ctl` op): its stdout and exit status.
    func ctl(argv: [String]) async throws -> (stdout: Data, exit: Int)
    /// #2097: the same op as stdout chunks as they come, for a verb that runs until stopped
    /// (`--xray <n> --follow`). Finishes on exit 0, throws on any other; ending the consumer
    /// sends 0x34 and closes the connection.
    func ctlStream(argv: [String]) -> AsyncThrowingStream<Data, Error>
    /// #3331: a voice message to session `name`, once per `id` (`VoiceMessage.newId()`). The same id and text
    /// may be sent again: a session that has it is not told twice.
    func tell(name: String, id: String, text: String) async -> TellResult
    /// #3333: one Escape to the working Claude of session `name`, by dch's own checked verb. `still` is asked once,
    /// right before the request goes; on false nothing goes. Never sent twice in here: a second Escape can do harm.
    func interrupt(name: String, still: @escaping @MainActor () -> Bool) async -> InterruptResult
}

/// #590: the demo and the test stubs have no dch behind them. Their machine lists no
/// `ops`, so no control calls these.
extension SessionTransport {
    func history() async throws -> [DchHistoryRow] { throw TransportError.server("Not supported here.") }
    func revive(name: String?, noMessage: Bool) async throws -> (names: [String], message: String?) { throw TransportError.server("Not supported here.") }
    func restart(names: [String]?) async throws -> [String] { throw TransportError.server("Not supported here.") }
    func stop(names: [String]) async throws -> [String] { throw TransportError.server("Not supported here.") }
    func library(etag: String?) async throws -> LibraryReply { throw TransportError.server("Not supported here.") }
    func pin(name: String, pin: Bool) async throws -> [String] { throw TransportError.server("Not supported here.") }
    func forget(name: String) async throws -> [String] { throw TransportError.server("Not supported here.") }
    func forgetAll() async throws -> HistoryCleared { throw TransportError.server("Not supported here.") }
    func clipboardList(limit: Int, before: String?, since: String?) async throws -> [ClipboardRow] {
        throw TransportError.server("Not supported here.")
    }
    func clipboardItem(id: String, max: Int, maxSide: Int?) async throws -> (sha256: String, data: Data) {
        throw TransportError.server("Not supported here.")
    }
    func addClipboardHistory(_ items: [ClipboardText]) async throws -> ClipboardSent { throw TransportError.server("Not supported here.") }
    func clipboardUpload(_ item: ClipboardUpload) async throws -> ClipboardSent { throw TransportError.server("Not supported here.") }
    func models() async throws -> [LocalModel] { throw TransportError.server("Not supported here.") }
    func chat(_ messages: [ChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish(throwing: TransportError.server("Not supported here.")) }
    }
    func commands() async throws -> [MacCommand] { throw TransportError.server("Not supported here.") }
    func runCommand(id: String, argument: String?) async throws -> CommandResult { throw TransportError.server("Not supported here.") }
    func putPhoneSnippets(_ body: Data) async throws -> (count: Int, hash: String) { throw TransportError.server("Not supported here.") }
    func sidekickSync(_ mine: SidekickValue) async throws -> SidekickValue { throw TransportError.server("Not supported here.") }
    func groupsSync() async throws -> [SessionGroup] { throw TransportError.server("Not supported here.") }
    func ctl(argv: [String]) async throws -> (stdout: Data, exit: Int) { throw TransportError.server("Not supported here.") }
    func ctlStream(argv: [String]) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { $0.finish(throwing: TransportError.server("Not supported here.")) }
    }
    func tell(name: String, id: String, text: String) async -> TellResult { .refused(.oldMac, stored: false) }
    func interrupt(name: String, still: @escaping @MainActor () -> Bool) async -> InterruptResult { .refused(.other) }
    func watch(device: String?) -> AsyncThrowingStream<WatchEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: TransportError.server("Not supported here.")) }
    }
}

extension SessionTransport {
    func create(name: String?, command: [String], cols: Int, rows: Int) async throws -> TerminalStream {
        try await create(name: name, command: command, cols: cols, rows: rows, group: nil)
    }
}

/// #590: a verb the Mac's server answers beyond the base frames. machineInfo lists them in
/// `ops`; an older Mac sends no `ops`, and every control needing one stays hidden.
enum SessionVerb: String {
    case history, revive, restart, stop, library
    case pin, forget   // #634: "forget" covers forget 0x25 and forgetAll 0x26
    case clipboard     // #621: clipboard history sync, 0x15/0x16/0x22/0x23; only while the Mac's toggle is on
    case chat          // #646: local-model chat, 0x1e/0x1f; only while the Mac's model is on disk
    case commands      // #615: palette commands, 0x28/0x29; only while the Mac's toggle is on
    case reviveNoMessage = "revive_no_message"   // #668: revive's "no_message"; only while the Mac's dch is 1.27.0+
    case clipboardMaxSide = "clipboard_max_side"   // #712: clipboardItem's "max_side"; only together with clipboard
    case snippetsPut = "snippets_put"   // #730: putPhoneSnippets 0x2c, the phone's own snippets to the Mac
    case sidekick      // #761: sidekickSync 0x2d; an older Mac never answers it
    case groups        // #1769: groupsSync 0x2f and `groups` on the watch stream; without it, sidekick as before
    case watch         // #775: the 0x2e list stream; only while the Mac's Agent Island lists its sessions
    // #779: base frames a Prosper host serves unlisted; another host only when it lists them.
    case create        // 0x02
    case pasteImage = "paste_image"   // 0x0a, the image onto the host's clipboard
    case ctl, xray     // #2083: dch serve's 0x30 ctl op, and its --xray forms; never assumed of Prosper
    case createGroup = "create_group"   // #2084: create's "group"; dch lists it only with create
    case ctlTell = "ctl-tell"   // #3331: ctl's --tell, a voice message; only while the Mac's dch knows it
    case ctlInterrupt = "ctl-interrupt"   // #3333: ctl's --interrupt, one checked Escape; dch 1.316.0+
    case signIn = "signin_passkey"   // #3585: signIn 0x36; counts only from a connection to port 8772

    /// The verbs in a machineInfo `ops` value; unknown names and a missing key give none.
    /// clipboard_max_side without clipboard is none either.
    static func offered(_ ops: Any?) -> Set<SessionVerb> {
        var verbs = Set((ops as? [String] ?? []).compactMap(SessionVerb.init(rawValue:)))
        if !verbs.contains(.clipboard) { verbs.remove(.clipboardMaxSide) }
        return verbs
    }

    /// #779: whether `self` may be sent to a host: always to Prosper, or a host that names no
    /// `server` (an older Prosper), else only when its `ops` list it.
    func allowed(server: String?, ops: Set<SessionVerb>) -> Bool {
        server == nil || server == "prosper" || ops.contains(self)
    }
}

/// #3331: whether a session can be talked to: `block` is nil, or why not. The words for it are the screen's.
enum VoiceBlock: Equatable {
    case otherHost   // "host:name": another host's session, whose Claude this Mac can't reach
    case codex
    case notAgent    // a shell, or an agent this Mac doesn't name
    case oldMac      // its Prosper or dch lacks `ctl-tell`, `ctl` or `xray`

    static func block(_ s: DchSession, ops: Set<SessionVerb>) -> VoiceBlock? {
        if s.name.contains(":") { return .otherHost }
        if s.agent == "codex" { return .codex }
        guard s.isAgent else { return .notAgent }
        return ops.isSuperset(of: [.ctlTell, .ctl, .xray]) ? nil : .oldMac
    }
}

/// #3331: what became of a `tell`. It never carries the message's text.
enum TellResult: Equatable {
    /// The session has the message; `again`: it had it before this request. `stored` false: `why` is the
    /// Mac's code: "no_command", "failed", "refused" or "id_taken". Told is told: under a new id it would be told twice.
    case told(again: Bool, stored: Bool, why: String?)
    /// The session was not told. `stored`: the Mac kept the text all the same (a Codex session's, say).
    case refused(TellRefusal, stored: Bool)
    /// The link went after the message did, or no answer came in time: it may have arrived. Never "failed".
    case unknown
}

enum TellRefusal: Equatable {
    case text(VoiceMessage.Problem), badId   // checked here, nothing was sent
    case unreachable                         // no connection: nothing was sent
    case server(String)                      // error 0x13, the server's words
    case usage                               // dch's exit 2
    case oldMac                              // dch's exit 6
    case notClaude, noInbox, idTaken         // dch's exit 3; idTaken: by another text
    case notTold(String)                     // the same with another code: "no_agent", "no_session", "failed"
    case otherSession                        // the answer is about another session
}

/// #3331: a voice message's text and id, as dch's --tell takes them.
enum VoiceMessage {
    enum Problem: Equatable { case empty, tooLong, control }

    static let maxBytes = 12_000

    static func problem(_ text: String) -> Problem? {
        if text.allSatisfy(\.isWhitespace) { return .empty }
        if text.utf8.count > maxBytes { return .tooLong }
        let bad = text.unicodeScalars.contains { $0.properties.generalCategory == .control && $0 != "\n" && $0 != "\t" }
        return bad ? .control : nil
    }

    /// 32 lower-case hex characters: with its dashes a UUID is over dch's 32.
    static func newId() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }

    static func isId(_ id: String) -> Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// dch's one-line answer and exit status, read for the message `id` to `name`. `why`: the server's, when it
    /// ended the request itself (its clock, a cut transfer); dch may have told the session before that.
    static func result(stdout: Data, exit: Int, why: String?, name: String, id: String) -> TellResult {
        if why != nil { return .unknown }
        if exit == 2 { return .refused(.usage, stored: false) }
        if exit == 6 { return .refused(.oldMac, stored: false) }
        guard exit == 0 || exit == 3 else { return .unknown }
        guard let o = (try? JSONSerialization.jsonObject(with: stdout)) as? [String: Any], o["id"] as? String == id,
              let told = o["told"] as? [String: Any], let session = told["session"] as? String else { return .unknown }
        let stored = o["stored"] as? Bool ?? false
        if session != name { return .refused(.otherSession, stored: stored) }
        switch (exit, told["ok"] as? Bool) {
        case (0, true): return .told(again: told["again"] as? Bool ?? false, stored: stored, why: o["why"] as? String)
        case (3, false):
            switch told["why"] as? String ?? "" {
            case "not_claude": return .refused(.notClaude, stored: stored)
            case "no_inbox": return .refused(.noInbox, stored: stored)
            case "id_taken": return .refused(.idTaken, stored: stored)
            case let code: return .refused(.notTold(code), stored: stored)
            }
        default: return .unknown   // the exit and the line disagree
        }
    }
}

/// #3333: what became of an `interrupt`.
enum InterruptResult: Equatable {
    /// The Escape was written. Not yet: the turn is over.
    case ok
    /// Nothing was typed.
    case refused(InterruptRefusal)
    /// `still` said no: nothing was sent.
    case dropped
    /// The link went after the request did, no answer came in time, or it can't be read: it may be done.
    case unknown

    /// dch's one-line answer and exit status for session `name`. `why`: as in `VoiceMessage.result`.
    static func read(stdout: Data, exit: Int, why: String?, name: String) -> InterruptResult {
        if why != nil { return .unknown }
        if exit == 2 || exit == 6 { return .refused(.other) }   // usage; a dch without the verb
        guard let o = (try? JSONSerialization.jsonObject(with: stdout)) as? [String: Any], o["session"] as? String == name else { return .unknown }
        switch (exit, o["ok"] as? Bool) {
        case (0, true): return .ok
        case (3, false):
            switch o["why"] as? String ?? "" {
            case "not_working": return .refused(.notWorking)
            case "prompt": return .refused(.prompt)
            case "busy", "no_screen": return .refused(.notNow)
            case "old_master": return .refused(.oldSession)
            default: return .refused(.other)
            }
        default: return .unknown   // the exit and the line disagree
        }
    }
}

enum InterruptRefusal: Equatable {
    case notWorking, prompt
    case notNow       // "busy", "no_screen": it can be asked again a moment later
    case oldSession   // "old_master": the session's own dch is older than the verb
    case other        // any other code, no connection, or the server's refusal
}

/// #761: a sidekick pattern as typed (only matching trims it) and its last edit, ms since
/// epoch; 0 = never edited.
struct SidekickValue: Equatable {
    var pattern: String
    var updated: Int64
}

/// #1769: one of the Mac's session groups; their order is the match order.
struct SessionGroup: Equatable, Codable {
    var id: String
    var name: String
    var pattern: String
    /// #2442: the "#rrggbb" the Mac shows it in; nil from an older Mac.
    var color: String? = nil

    /// #2442: Settings › Groups' footer.
    static let footer = "Sessions go under the group dch gives them: one you moved them to on your Mac, else the first group whose pattern matches their name or alias. Edited on your Mac."

    /// #2442: Settings' value: the pattern, or "Manual" for a group only a Mac move fills.
    var shownPattern: String { pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Manual" : pattern }

    /// #2442: `color` as 0xRRGGBB; nil unless it is "#" and six hex digits.
    var rgb: UInt32? {
        guard let c = color, c.utf8.count == 7, c.hasPrefix("#"), c.dropFirst().allSatisfy(\.isHexDigit) else { return nil }
        return UInt32(c.dropFirst(), radix: 16)
    }
}

/// #775: one frame of the 0x2e watch stream: the list (0x11), the Mac's sidekick pattern
/// (ok `{"sidekick"}`), its groups (ok `{"groups"}`, which win, #1769), or its 25 s heartbeat (ok `{}`).
enum WatchEvent: Equatable {
    case list([DchSession])
    case sidekick(SidekickValue)
    case groups([SessionGroup])
    case heartbeat
}

/// #614: libraryResp 0x1c. The etag is opaque: kept and sent back. A file is nil when the Mac
/// has none, or with `unchanged`; `errors` says why one didn't come ("malformed JSON", …).
struct LibraryReply: Equatable {
    var etag: String
    var unchanged = false
    var snippets: Data?
    var quicklinks: Data?
    var errors: [String: String] = [:]
}

/// #621: one row of clipboardResp 0x1d. Every textual kind is "text"; `text` is its first 2000
/// characters, whole when its UTF-8 is `size` bytes.
struct ClipboardRow: Equatable {
    var id: String
    var date: String     // as the Mac wrote it: the next sync's `since`
    var kind: String     // text, image or file
    var source = "Mac"   // or "iPhone": one a phone sent
    var text: String?
    var size = 0

    /// ISO8601 with milliseconds, the Mac's precision; read with or without them.
    static func wire(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    static func date(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}

/// #621: a phone clip for addClipboardHistory 0x22.
struct ClipboardText: Equatable {
    var id: UUID
    var date: Date
    var text: String
}

/// #621: a phone image for clipboardUpload 0x23, history only. #718: or the newest clip, text or
/// image, `live`: the Mac also puts it on its pasteboard.
struct ClipboardUpload: Equatable {
    var id: UUID
    var date: Date
    var data: Data
    var mime: String?
    var kind = "image"
    var live = false
}

/// #621: ok's `{added, skipped}`: the ids the Mac took, and the rest by id with its reason.
struct ClipboardSent: Equatable {
    var added: [String] = []
    var skipped: [String: String] = [:]
}

/// #646: one row of modelsResp 0x27. `loaded`: resident now, so the first reply comes quickly.
struct LocalModel: Equatable {
    var id: String
    var name: String
    var loaded: Bool
}

/// #615: one row of commandsResp 0x2a. `argument`, the input's placeholder hint, means it takes
/// text; none, it runs on a tap. `icon` is an SF Symbol name; `ext` the extension's title. Codable for
/// the keyboards' copy of the list (`CommandStore`, #735).
struct MacCommand: Codable, Equatable, Identifiable {
    var id: String
    var title: String
    var subtitle: String?
    var ext: String
    var argument: String?
    var icon: String?
}

/// #615: commandResult 0x2b: `text` shown big, `detail` small ("km → m").
struct CommandResult: Equatable {
    var text: String
    var detail: String?
}

/// #646: one message of a chat 0x1f request.
struct ChatMessage: Equatable {
    enum Role: String { case user, assistant }
    var role: Role
    var content: String
}

/// #590: one ended session from historyResp 0x1b.
struct DchHistoryRow: Equatable {
    var name: String
    var alias: String?
    var agentName: String?   // #593: the agent's session name; older Macs never send it
    var end: String          // dch's raw value: "signal 9", "exit 0", "killed"
    var lastSeen: Int        // epoch seconds
    var started: Int         // epoch seconds
    var runtime: Int         // seconds
    var cwd: String?
    var command: [String]?
    var takes: Bool
    var pinned = false       // #634: "pinned": true only on a pinned row
}

/// #634: forgetAll's tally.
struct HistoryCleared: Equatable {
    var cleared: Int
    var skipped: Int
    var failed: Int
}

enum TransportError: Error, LocalizedError {
    case notConnected
    /// The host never answered, or dropped the request with no reply. The value is the reason,
    /// for the log only: the UI names the host by its label (`message(_:host:)`, #801).
    case hostUnreachable(String)
    /// #2944: something answered, but not through Tailscale. It was sent nothing.
    case notTailscale(TailnetPath.Refusal)
    /// #2945: what answered at this address on port 8772 could not prove the saved key. It was sent nothing.
    case wrongKey(String)
    /// #2945: the address answers, but not on port 8772, or not in TLS 1.3.
    case noSecureAnswer
    /// #2945: the Mac is not in the saved list any more: nothing is sent.
    case macRemoved
    /// #2945: the Mac's key was forgotten, and no person asked for this: nothing is sent.
    case keyForgotten
    case rejected(String)
    case protocolError(String)
    /// #590: the server's error 0x13 message, written to be shown as is.
    case server(String)
    /// #827: dch serve's gate turned this peer away (error 0x13 with a "code"): `message` as written.
    case refused(code: String, message: String)
    /// #2814: the request went out, then the link dropped with no reply. The Mac carries on with
    /// it, so this is not a failure. `action` is a noun: "restart", "stop", "resume".
    case replyLost(action: String)

    /// #827: a refusal no retry lifts: every code but "busy" (the connection limit), unknown ones too.
    var isRefusal: Bool {
        if case .refused(let code, _) = self { return code != "busy" }
        return false
    }

    /// #2944: the host was not reached; the next address or a later try may reach it.
    var isDown: Bool {
        switch self {
        case .hostUnreachable, .notTailscale, .wrongKey, .noSecureAnswer: return true
        default: return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .notConnected:            return "Not connected."
        case .hostUnreachable:         return Self.unreachable("this host")
        case .notTailscale(let why):   return Self.notTailscale(why, "this host")
        case .wrongKey, .noSecureAnswer: return Self.message(self, host: "this Mac")
        case .macRemoved, .keyForgotten: return keyLine
        case .rejected(let r):         return "Connection rejected: \(r)"
        case .protocolError(let m):    return "Protocol error: \(m)"
        case .server(let m):           return m
        case .refused(_, let m):       return m
        case .replyLost(let action):
            return "The connection dropped before the Mac replied. The \(action) may still be running on the Mac."
        }
    }

    /// #2814: the alert title over `error`: `failTitle`, unless the action may still be running.
    static func title(_ error: Error, failTitle: String) -> String {
        if case TransportError.replyLost = error { return "No reply from the Mac" }
        return failTitle
    }

    /// #801: one line for a host that doesn't answer, named as the session list names it.
    static func unreachable(_ label: String) -> String {
        "Can't reach \(label). Check Tailscale, and that Prosper or dch serve is running on it."
    }

    /// #2944: `hostUnreachable`'s line for a connection that does not go through Tailscale. A LAN address
    /// is refused for this device's own address, so with Tailscale on too: hence the second hint.
    static func notTailscale(_ why: TailnetPath.Refusal, _ label: String) -> String {
        why.isPeers
            ? "Can't reach \(label). Its address is not a Tailscale address, so Prosper does not connect to it."
            : "Can't reach \(label). Turn on Tailscale on this device. If it is on, use the Tailscale address of \(label)."
    }

    /// What to show for `error` on the host the user calls `label`.
    static func message(_ error: Error, host label: String) -> String {
        if case TransportError.hostUnreachable = error { return unreachable(label) }
        if case TransportError.notTailscale(let why) = error { return notTailscale(why, label) }
        if let card = keyCard(error, host: label) { return ([card.title + "."] + card.text).joined(separator: " ") }
        return error.localizedDescription
    }

    /// #2945: the session list's card for a Mac that did not prove its key, a paragraph each.
    static func keyCard(_ error: Error, host label: String) -> (title: String, text: [String])? {
        switch error {
        case TransportError.wrongKey(let address):
            return ("This is not the Mac you paired",
                    ["Something answered at \(address), but it could not prove that it is “\(label)”. Nothing was sent to it.",
                     "Most likely the Mac was erased or replaced, or this address now belongs to another machine. It could also be someone posing as your Mac.",
                     "At the Mac: Prosper, Settings, General, Remote Terminal, Pair iPhone, then use its code here. Away from it: check in the Tailscale app which machine has this address."])
        case TransportError.noSecureAnswer:
            return ("“\(label)” did not answer securely",
                    ["Prosper may not be running there, only dch, or it is an older version. This iPhone no longer connects to it without its key."])
        default: return nil
        }
    }

    /// #2945: one short line for the keyboards, the share sheet and a session's status; nil for every other error.
    var keyLine: String? {
        switch self {
        case .wrongKey:       return "This Mac's key doesn't match."
        case .noSecureAnswer: return "This Mac did not answer securely."
        case .macRemoved:     return "This Mac is no longer saved in Prosper."
        case .keyForgotten:   return "This Mac's key was forgotten."
        default:              return nil
        }
    }
}
