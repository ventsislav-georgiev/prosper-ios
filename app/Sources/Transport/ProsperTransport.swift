import Foundation
import Network
import CryptoKit
import OSLog

/// Talks to Prosper's `DchSessionServer` over the length-prefixed binary frame
/// protocol (see the server's `DchFrame`). One TCP connection per operation:
/// list/kill are request→response; attach/create return a live `ProsperStream`.
///
/// Trust: Tailscale is the boundary. No tokens — the server binds to its Tailscale
/// address and re-checks the peer is on the tailnet, and `connect` refuses what does not
/// go through Tailscale: a Mac's LAN address does not work (#2944).
final class ProsperTransport: SessionTransport {
    let host: String
    private let port: UInt16
    /// #2945: the same frames inside TLS, for a Mac whose key is known.
    private let securePort: UInt16
    private let mac: KeyOwner
    /// #761: how long a 0x2d reply may take. Settable for tests.
    var sidekickDeadline: TimeInterval = 5
    /// #775: how long the watch stream may say nothing before it is dead; the Mac sends at least
    /// a heartbeat every 25 s. Settable for tests.
    var watchSilence: TimeInterval = 60
    /// #1017: a deadline on every one-shot reply that has none of its own; none in the app (a
    /// restart may take 4 h). Settable for tests, so a reply that never comes fails, not hangs.
    var replyDeadline: TimeInterval?
    /// #3275: this device's addresses, read when a connection fails. Settable for tests.
    var interfaces: () -> TailnetPath.Interfaces = TailnetPath.interfaces

    init(host: String, port: UInt16 = 8771, securePort: UInt16 = 8772, mac: KeyOwner) {
        self.host = host
        self.port = port
        self.securePort = securePort
        self.mac = mac
    }

    /// #2945: this one for what no person asked for: it sends nothing to a Mac whose key was forgotten.
    var byItself: ProsperTransport {
        guard case .mac(let id, _) = mac else { return self }
        let t = ProsperTransport(host: host, port: port, securePort: securePort, mac: .mac(id, byItself: true))
        t.sidekickDeadline = sidekickDeadline
        t.watchSilence = watchSilence
        t.replyDeadline = replyDeadline
        t.interfaces = interfaces
        t.tellTimes = tellTimes
        return t
    }

    // Mirror of the server's DchFrame type bytes.
    enum F {
        static let attach: UInt8 = 0x01, create: UInt8 = 0x02, list: UInt8 = 0x03
        static let kill: UInt8 = 0x04, resize: UInt8 = 0x05, rename: UInt8 = 0x06
        static let machineInfo: UInt8 = 0x08, snapshot: UInt8 = 0x09, putClipboard: UInt8 = 0x0a
        static let history: UInt8 = 0x0b, revive: UInt8 = 0x0c, restart: UInt8 = 0x0d, stop: UInt8 = 0x0e
        static let library: UInt8 = 0x0f
        static let data: UInt8 = 0x10
        static let listResp: UInt8 = 0x11, exit: UInt8 = 0x12, error: UInt8 = 0x13, ok: UInt8 = 0x14
        static let machineInfoResp: UInt8 = 0x18, snapshotResp: UInt8 = 0x19, historyResp: UInt8 = 0x1b
        static let libraryResp: UInt8 = 0x1c
        static let pin: UInt8 = 0x24, forget: UInt8 = 0x25, forgetAll: UInt8 = 0x26   // #634
        // #646: the Mac's local-model chat.
        static let models: UInt8 = 0x1e, chat: UInt8 = 0x1f, chatDelta: UInt8 = 0x20, chatDone: UInt8 = 0x21
        static let modelsResp: UInt8 = 0x27
        // #615: the Mac's palette commands.
        static let commands: UInt8 = 0x28, runCommand: UInt8 = 0x29, commandsResp: UInt8 = 0x2a, commandResult: UInt8 = 0x2b
        static let putPhoneSnippets: UInt8 = 0x2c   // #730: the phone's own snippets to the Mac
        static let sidekickSync: UInt8 = 0x2d   // #761
        static let watch: UInt8 = 0x2e   // #775
        static let groupsSync: UInt8 = 0x2f   // #1769
        // #2083: dch serve's ctl op (remote frames 1.1): request, stdout, stderr, exit, cancel.
        static let ctl: UInt8 = 0x30, ctlOut: UInt8 = 0x31, ctlErr: UInt8 = 0x32, ctlExit: UInt8 = 0x33, ctlCancel: UInt8 = 0x34
        static let ctlIn: UInt8 = 0x38   // #3331: a ctl's stdin
        // #621: clipboard history sync.
        static let clipboardList: UInt8 = 0x15, clipboardItem: UInt8 = 0x16
        static let addClipboardHistory: UInt8 = 0x22, clipboardUpload: UInt8 = 0x23
        static let clipboardItemResp: UInt8 = 0x1a, clipboardResp: UInt8 = 0x1d
    }

    /// One-shot identity handshake (PLAN §2a). Sends `0x08`, reads the `0x18` reply
    /// `{device_id, hostname, wakeId?}`. Bounded by `timeout` — a legacy Mac hits the
    /// server's `default: break` and never answers, so we return `nil` rather than
    /// block the connect path. wakeId may be absent (wake feature off / not configured).
    func machineInfo(timeout: TimeInterval = 2) async throws -> MachineInfo? {
        let link = try await link()
        defer { link.conn.cancel() }
        return await hello(link, timeout: timeout)
    }

    /// #2945: the handshake on `link`, which stays open unless nothing answers. The reply says what was proved (`MachineInfo.key`).
    func hello(_ link: MacLink, timeout: TimeInterval = 2) async -> MachineInfo? {
        let conn = link.conn
        conn.send(content: FrameCodec.encode(F.machineInfo, Self.machineInfoRequest), completion: .contentProcessed { _ in })
        // Race the read against a timeout; legacy Macs simply never reply.
        let reply: (UInt8, Data)? = try? await withThrowingTaskGroup(of: (UInt8, Data)?.self) { group in
            // Cancellable: the group waits for this read too, and one that is never answered would hold it for good.
            group.addTask { try await withTaskCancellationHandler { try await FrameCodec.readOne(from: conn) } onCancel: { conn.cancel() } }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            let first = try await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let (type, payload) = reply, type == F.machineInfoResp else { return nil }
        var info = Self.decodeMachineInfo(payload)
        info?.key = link.key
        return info
    }

    /// #2945: whether port 8772 here answers a handshake under the key with this hash. Only a whole answer counts.
    func proves(_ hash: String, timeout: TimeInterval = 5) async -> Bool {
        await (try? shows({ $0 == hash }, timeout: timeout)) != nil
    }

    /// #3598: the hash of the key port 8772 here shows, when `accepts` takes it and the Mac answers a handshake under it.
    /// One it does not take is sent nothing and not told of: `wrongKey`.
    func shows(_ accepts: @escaping @Sendable (String) -> Bool, timeout: TimeInterval = 5) async throws -> String {
        let check = KeyCheck(accepts: accepts), conn = try await open(check, timeout: timeout)
        defer { conn.cancel() }
        guard let hash = check.proved, await hello(MacLink(conn: conn, key: MacKey(hash: hash, state: .seen))) != nil else {
            throw TransportError.noSecureAnswer
        }
        return hash
    }

    /// #779: the phone's protocol, so a server can refuse a newer client (Q1); Prosper ignores it.
    static let machineInfoRequest = Data(#"{"proto":"1.0"}"#.utf8)

    static func decodeMachineInfo(_ payload: Data) -> MachineInfo? {
        guard let o = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let deviceId = o["device_id"] as? String else { return nil }
        func text(_ key: String) -> String? { (o[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let proto = text("proto")
        if let proto, MachineInfo.major(proto) == nil {
            Logger(subsystem: "eu.illegible.prosper", category: "transport")
                .error("0x18 proto \(proto, privacy: .public) is unreadable; taken as 1.0")
        }
        return MachineInfo(deviceId: deviceId,
                           hostname: text("hostname"),
                           wakeId: o["wakeId"] as? String,
                           ops: SessionVerb.offered(o["ops"]),
                           server: text("server"), os: text("os"), name: text("name"), proto: proto,
                           tls: MacKey.hash(o["tls"]),
                           pages: Set((o["ops"] as? [String] ?? []).compactMap(MachineInfo.PageWord.init)))
    }

    func listSessions() async throws -> [DchSession] {
        try Self.decodeList(try Self.expect(try await oneShot(send: F.list, payload: Data()), F.listResp))
    }

    /// The list reply's rows. A payload that isn't a JSON array throws, so the screen keeps
    /// its rows and shows the error instead of reading it as "no sessions".
    static func decodeList(_ payload: Data) throws -> [DchSession] {
        guard let arr = (try? JSONSerialization.jsonObject(with: payload)) as? [[String: Any]] else {
            throw TransportError.protocolError("unreadable session list")
        }
        let rows: [DchSession] = arr.compactMap { o in
            guard let name = o["name"] as? String else { return nil }
            var r = DchSession(name: name, alias: o["alias"] as? String, state: o["state"] as? String,
                               agents: o["agents"] as? Int ?? 0, meta: SessionMeta(json: o["meta"]),
                               harness: (o["harness"] as? String).flatMap { !$0.isEmpty && $0 != o["alias"] as? String && $0.utf8.count <= DchSession.maxHarnessBytes ? $0 : nil })
            // #1532: an effort only with a model; an activity only above 0 (no bools, no fractions).
            r.model = DchSession.model(o["model"])
            r.effort = (o["effort"] as? String).flatMap { r.model != nil && DchSession.efforts.contains($0) ? $0 : nil }
            r.activity = SessionMeta.count(o["activity"]).flatMap { $0 > 0 ? $0 : nil }
            r.agent = (o["agent"] as? String).flatMap { $0 == "claude" || $0 == "codex" ? $0 : nil }   // #2155
            r.claudeSessionId = (o["claude_session_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }   // #2197
            r.shells = SessionMeta.count(o["shells"])   // #2081: a whole count >= 0, else nil
            r.questions = SessionMeta.count(o["questions"])   // #2137: same
            r.schedules = SessionMeta.count(o["schedules"])   // #2157: same
            // #2442: a present key (null included) is dch's placement; "" or a non-string is Ungrouped.
            func group(_ key: String) -> String? { (o[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            if o.keys.contains("group") { r.group = .some(group("group")) }
            r.groupManual = group("group_manual")
            // #3297: no type, no block; `beside` as sent until every row is read.
            if let b = o["block"] as? [String: Any], let type = DchSession.Block.text(b["type"]) {
                r.block = .init(title: DchSession.Block.text(b["title"]) ?? type, beside: b["beside"] as? String)
            }
            return r
        }
        return rows.map { row in
            guard let name = row.block?.beside else { return row }
            var row = row
            row.block?.beside = DchSession.Block.text(rows.first { $0.name == name }?.title) ?? DchSession.Block.text(name)
            return row
        }
    }

    func kill(name: String) async throws {
        _ = try await oneShot(send: F.kill, payload: json(["name": name]))
    }

    func rename(name: String, alias: String?) async throws {
        _ = try await verb(F.rename, json(["name": name, "alias": alias ?? ""]))
    }

    func history() async throws -> [DchHistoryRow] {
        try Self.decodeHistory(try await verb(F.history, Data(), reply: F.historyResp))
    }

    /// #668: "no_message" goes only as true; without it the frame is the plain revive's.
    /// #925: an ok may carry a "message" (a note, not an error); empty counts as none.
    func revive(name: String?, noMessage: Bool = false) async throws -> (names: [String], message: String?) {
        var o: [String: Any] = name.map { ["name": $0] } ?? ["all": true]
        if noMessage { o["no_message"] = true }
        return try Self.decodeRevive(try await verb(F.revive, json(o), action: "resume"))
    }

    func restart(names: [String]?) async throws -> [String] {
        try Self.decodeNames(try await verb(F.restart, json(names.map { ["names": $0] as [String: Any] } ?? ["all": true]), action: "restart"))
    }

    func stop(names: [String]) async throws -> [String] {
        try Self.decodeNames(try await verb(F.stop, json(["names": names]), action: "stop"))
    }

    func pin(name: String, pin: Bool) async throws -> [String] {
        try Self.passable(name)
        return try Self.decodeNames(try await verb(F.pin, json(["name": name, "pin": pin])))
    }

    func forget(name: String) async throws -> [String] {
        try Self.passable(name)
        return try Self.decodeNames(try await verb(F.forget, json(["name": name])))
    }

    func forgetAll() async throws -> HistoryCleared {
        try Self.decodeCleared(try await verb(F.forgetAll, json([:])))
    }

    /// #634: dch would read a dash-led name as a flag; refused here, nothing sent.
    static func passable(_ name: String) throws {
        if name.hasPrefix("-") { throw TransportError.server("a session name starting with - can't be passed to dch") }
    }

    /// #634: forgetAll's ok `{cleared, skipped, failed}`.
    static func decodeCleared(_ payload: Data) throws -> HistoryCleared {
        guard let o = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let cleared = o["cleared"] as? Int else { throw TransportError.protocolError("unreadable reply") }
        return HistoryCleared(cleared: cleared, skipped: o["skipped"] as? Int ?? 0, failed: o["failed"] as? Int ?? 0)
    }

    func library(etag: String?) async throws -> LibraryReply {
        try Self.decodeLibrary(try await verb(F.library, Self.libraryRequest(etag), reply: F.libraryResp))
    }

    /// #614: empty without an etag, else `{"etag":…}`.
    static func libraryRequest(_ etag: String?) -> Data {
        etag.flatMap { try? JSONSerialization.data(withJSONObject: ["etag": $0]) } ?? Data()
    }

    /// #614: each file as the Mac stored it, re-serialised; a null or missing one is nil.
    static func decodeLibrary(_ payload: Data) throws -> LibraryReply {
        guard let o = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let etag = o["etag"] as? String else { throw TransportError.protocolError("unreadable library") }
        func file(_ key: String) -> Data? {
            (o[key] as? [String: Any]).flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        }
        return LibraryReply(etag: etag, unchanged: o["unchanged"] as? Bool ?? false,
                            snippets: file("snippets"), quicklinks: file("quicklinks"),
                            errors: o["errors"] as? [String: String] ?? [:])
    }

    /// #590: one verb, one reply. No read deadline: the Mac queues relaunches, so a restart may
    /// take up to 4 h (#2814), and it never drops an idle link, so the connection waits as long
    /// as it takes (keepalive still ends a dead one). Error 0x13 throws its message as written.
    /// `action`: see `oneShot`.
    private func verb(_ type: UInt8, _ payload: Data, reply: UInt8 = F.ok, action: String? = nil) async throws -> Data {
        try Self.expect(try await oneShot(send: type, payload: payload, action: action), reply)
    }

    /// `frame`'s payload when it is a `type`; error 0x13 throws its message as written.
    private static func expect(_ frame: (UInt8, Data), _ type: UInt8) throws -> Data {
        let (t, p) = frame
        if t == type { return p }
        if t == F.error { throw decodeError(p) }
        throw TransportError.protocolError("unexpected reply 0x\(String(t, radix: 16))")
    }

    /// #2083: how much stdout one ctl may hold. Settable for tests.
    var ctlCap = 1 << 20

    /// #2083: one dch verb on a dch serve host, on a connection of its own (one request per
    /// connection): 0x30 {"argv"}, then 0x31 stdout and 0x32 stderr (dropped) frames, then 0x33
    /// {"exit"}. A 0x13 throws as `decodeError` reads it. Past `ctlCap` a 0x34 cancels it and it
    /// throws. Cancelling the task closes the connection, which ends the verb on the host too.
    func ctl(argv: [String]) async throws -> (stdout: Data, exit: Int) {
        let conn = try await connect()
        defer { conn.cancel() }
        conn.send(content: FrameCodec.encode(F.ctl, json(["argv": argv])), completion: .contentProcessed { _ in })
        let r = try await ctlReply(conn)
        return (r.stdout, r.exit)
    }

    /// A ctl's answer, read to its 0x33. `why` is there when the server ended the verb itself.
    private func ctlReply(_ conn: NWConnection) async throws -> (stdout: Data, exit: Int, why: String?) {
        var buf = Data(), out = Data()
        while true {
            let (t, p) = try await withTaskCancellationHandler { try await FrameCodec.read(from: conn, &buf) } onCancel: { conn.cancel() }
            switch t {
            case F.ctlOut:
                out.append(p)
                if out.count > ctlCap {
                    try? await Self.send(conn, FrameCodec.encode(F.ctlCancel, Data()))
                    throw TransportError.protocolError(Self.ctlTooLong)
                }
            case F.ctlErr: continue
            case F.ctlExit:
                let o = (try? JSONSerialization.jsonObject(with: p)) as? [String: Any]
                guard let code = o?["exit"] as? Int else {
                    throw TransportError.protocolError("unreadable ctl exit")
                }
                return (out, code, o?["why"] as? String)
            default: _ = try Self.expect((t, p), F.ctlExit)   // a 0x13 or a stray frame: throws
            }
        }
    }

    static let ctlTooLong = "ctl output too long"

    /// #3331: how long each step of a `tell` may take. Settable for tests.
    struct TellTimes {
        var connect: TimeInterval = 6     // one connection
        var window: TimeInterval = 10     // connections again and again, for one sending
        var pause: TimeInterval = 0.5     // between two of them
        var answer: TimeInterval = 12     // from the sending to dch's answer; its store command may take 5 s
    }
    var tellTimes = TellTimes()

    /// #3331: dch's --tell over ctl: 0x30 with "stdin": N, then the N bytes in one 0x38 (its limit is 64 KiB, a
    /// message's 12000 bytes), so the text is in no argv; it is in no log or error either. A message that may
    /// have gone is sent once more under the same id, and dch says `again` for one it had. Whatever that second
    /// sending ends with, only `told` is certain: the first may have told the session.
    func tell(name: String, id: String, text: String) async -> TellResult {
        if let problem = VoiceMessage.problem(text) { return .refused(.text(problem), stored: false) }
        guard VoiceMessage.isId(id) else { return .refused(.badId, stored: false) }
        let body = Data(text.utf8)
        let head = json(["argv": ["--tell", name, "--id", id, "--kind", "voice", "-", "--json"], "stdin": body.count])
        guard let first = await tellLink(head) else { return .refused(.unreachable, stored: false) }
        let result = await tellOnce(first, body, name: name, id: id)
        guard result == .unknown, let second = await tellLink(head) else { return result }
        let again = await tellOnce(second, body, name: name, id: id)
        if case .told = again { return again }
        return .unknown
    }

    /// A connection that took `head`, tried for `tellTimes.window`; nil: none did, so no byte of the text went.
    private func tellLink(_ head: Data) async -> NWConnection? {
        let end = Date().addingTimeInterval(tellTimes.window)
        while !Task.isCancelled {
            if let conn = try? await connect(timeout: max(0.05, min(tellTimes.connect, end.timeIntervalSinceNow))) {
                if (try? await Self.send(conn, FrameCodec.encode(F.ctl, head))) != nil { return conn }
                conn.cancel()
            }
            if Date().addingTimeInterval(tellTimes.pause) >= end { return nil }
            try? await Task.sleep(nanoseconds: UInt64(tellTimes.pause * 1_000_000_000))
        }
        return nil
    }

    private func tellOnce(_ conn: NWConnection, _ body: Data, name: String, id: String) async -> TellResult {
        defer { conn.cancel() }
        do {
            let r = try await withDeadline(seconds: tellTimes.answer) {
                // A refused 0x30 is answered at once and closed: this can fail with its 0x13 there to read.
                try? await Self.send(conn, FrameCodec.encode(F.ctlIn, body))
                return try await self.ctlReply(conn)
            }
            return VoiceMessage.result(stdout: r.stdout, exit: r.exit, why: r.why, name: name, id: id)
        } catch TransportError.server(let message) {
            return .refused(.server(message), stored: false)
        } catch TransportError.refused(_, let message) {
            return .refused(.server(message), stored: false)
        } catch {
            return .unknown
        }
    }

    /// #3333: dch's --interrupt over ctl, once: only the connecting may fail with nothing done.
    func interrupt(name: String, still: @escaping @MainActor () -> Bool) async -> InterruptResult {
        guard let conn = try? await connect(timeout: tellTimes.connect) else { return .refused(.other) }
        defer { conn.cancel() }
        guard await still() else { return .dropped }
        let request = json(["argv": ["--interrupt", name, "--json"]])
        do {
            let r = try await withDeadline(seconds: tellTimes.answer) {
                try? await Self.send(conn, FrameCodec.encode(F.ctl, request))
                return try await self.ctlReply(conn)
            }
            return InterruptResult.read(stdout: r.stdout, exit: r.exit, why: r.why, name: name)
        } catch TransportError.server, TransportError.refused {   // a 0x13: the server ran nothing
            return .refused(.other)
        } catch {
            return .unknown
        }
    }

    /// #2097: `ctl` without the buffer: each 0x31's bytes yielded as they land, stderr dropped,
    /// 0x33 ends it (exit 0 finishes, any other throws), a 0x13 throws. Its own connection, no
    /// cap: the consumer holds what it keeps. Ending the consumer sends 0x34, then closes.
    func ctlStream(argv: [String]) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { cont in
            let task = Task {
                do {
                    let conn = try await connect()
                    defer { conn.cancel() }
                    try Task.checkCancellation()
                    conn.send(content: FrameCodec.encode(F.ctl, json(["argv": argv])), completion: .contentProcessed { _ in })
                    var buf = Data()
                    let cancel = FrameCodec.encode(F.ctlCancel, Data())
                    while true {
                        if Task.isCancelled { try? await Self.send(conn, cancel); return }
                        let (t, p) = try await withTaskCancellationHandler { try await FrameCodec.read(from: conn, &buf) } onCancel: {
                            conn.send(content: cancel, completion: .contentProcessed { _ in conn.cancel() })
                        }
                        switch t {
                        case F.ctlOut: cont.yield(p)
                        case F.ctlErr: continue
                        case F.ctlExit:
                            let code = ((try? JSONSerialization.jsonObject(with: p)) as? [String: Any])?["exit"] as? Int
                            if code != 0 { throw TransportError.protocolError("ctl exit \(code.map(String.init) ?? "unreadable")") }
                            cont.finish()
                            return
                        default: _ = try Self.expect((t, p), F.ctlExit)
                        }
                    }
                } catch { cont.finish(throwing: error) }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Clipboard history (#621)

    func clipboardList(limit: Int, before: String?, since: String?) async throws -> [ClipboardRow] {
        var o: [String: Any] = ["limit": limit]
        if let before { o["before"] = before }
        if let since { o["since"] = since }
        return try Self.decodeClipboardRows(try await verb(F.clipboardList, json(o), reply: F.clipboardResp))
    }

    /// A row missing its id, date or kind is left out.
    static func decodeClipboardRows(_ payload: Data) throws -> [ClipboardRow] {
        guard let arr = (try? JSONSerialization.jsonObject(with: payload)) as? [[String: Any]] else {
            throw TransportError.protocolError("unreadable clipboard list")
        }
        return arr.compactMap { o in
            guard let id = o["id"] as? String, let date = o["date"] as? String, let kind = o["kind"] as? String else { return nil }
            return ClipboardRow(id: id, date: date, kind: kind, source: o["source"] as? String ?? "Mac",
                                text: o["text"] as? String, size: o["size"] as? Int ?? 0)
        }
    }

    /// The 0x1a header, then 0x10 frames to its `size`, then ok. Over `max` is refused before
    /// any byte is held. ponytail: no `offset` resume; a dropped pull starts over next sync.
    func clipboardItem(id: String, max: Int, maxSide: Int?) async throws -> (sha256: String, data: Data) {
        let conn = try await connect()
        defer { conn.cancel() }
        conn.send(content: FrameCodec.encode(F.clipboardItem, Self.clipboardItemRequest(id: id, maxSide: maxSide)),
                  completion: .contentProcessed { _ in })
        var buf = Data()
        let header = try Self.expect(try await FrameCodec.read(from: conn, &buf), F.clipboardItemResp)
        guard let o = (try? JSONSerialization.jsonObject(with: header)) as? [String: Any],
              let size = o["size"] as? Int, let sha = o["sha256"] as? String else {
            throw TransportError.protocolError("unreadable clipboard item")
        }
        guard (0...max).contains(size) else { throw TransportError.protocolError(Self.itemTooLarge) }
        var data = Data(capacity: size)
        while true {
            let frame = try await FrameCodec.read(from: conn, &buf)
            if frame.0 == F.data {
                data.append(frame.1)
                guard data.count <= size else { throw TransportError.protocolError("clipboard item too long") }
                continue
            }
            _ = try Self.expect(frame, F.ok)
            guard data.count == size else { throw TransportError.protocolError("clipboard item short") }
            return (sha, data)
        }
    }

    /// #712: a header over `max`, refused before any byte is held; the sync skips that row.
    static let itemTooLarge = "clipboard item too large"

    /// #712: `{"id"}`, with `"max_side"` only when given; without it the bytes are #621's.
    static func clipboardItemRequest(id: String, maxSide: Int?) -> Data {
        var o: [String: Any] = ["id": id]
        if let maxSide { o["max_side"] = maxSide }
        return (try? JSONSerialization.data(withJSONObject: o)) ?? Data()
    }

    func addClipboardHistory(_ items: [ClipboardText]) async throws -> ClipboardSent {
        let wire = items.map { ["id": $0.id.uuidString, "date": ClipboardRow.wire($0.date), "kind": "text", "text": $0.text] }
        return try Self.decodeSent(try await verb(F.addClipboardHistory, json(["items": wire])))
    }

    static func decodeSent(_ payload: Data) throws -> ClipboardSent {
        guard let o = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else {
            throw TransportError.protocolError("unreadable reply")
        }
        var sent = ClipboardSent(added: o["added"] as? [String] ?? [])
        for s in o["skipped"] as? [[String: Any]] ?? [] {
            if let id = s["id"] as? String { sent.skipped[id] = s["reason"] as? String ?? "" }
        }
        return sent
    }

    /// A Mac answers a duplicate, no_space or "off" right after the header: this long for that
    /// before the bytes go.
    static var earlyWait: TimeInterval = 0.5
    static let uploadChunk = 1 << 20

    /// Its own connection, as the Mac wants (one upload per connection, never an attached one):
    /// the header, then the bytes in 0x10 frames of at most `uploadChunk`, then one reply, read
    /// as it lands. Bytes stop once it has: the Mac drops data frames after its reply.
    func clipboardUpload(_ item: ClipboardUpload) async throws -> ClipboardSent {
        let conn = try await connect()
        defer { conn.cancel() }
        let landed = Landed()
        let reply = Task { () throws -> (UInt8, Data) in
            defer { landed.set() }
            return try await FrameCodec.readOne(from: conn)
        }
        try await Self.send(conn, FrameCodec.encode(F.clipboardUpload, json(Self.uploadHeader(item))))
        let early = Date().addingTimeInterval(Self.earlyWait)
        while !landed.done, Date() < early { try await Task.sleep(nanoseconds: 20_000_000) }
        let bytes = item.data
        var at = bytes.startIndex
        while at < bytes.endIndex, !landed.done {
            let next = min(at + Self.uploadChunk, bytes.endIndex)
            try await Self.send(conn, FrameCodec.encode(F.data, bytes.subdata(in: at..<next)))
            at = next
        }
        return try Self.decodeSent(try Self.expect(try await reply.value, F.ok))
    }

    /// History only unless `live` (#718), a JSON bool as the Mac checks it.
    static func uploadHeader(_ item: ClipboardUpload) -> [String: Any] {
        var o: [String: Any] = ["id": item.id.uuidString, "date": ClipboardRow.wire(item.date), "kind": item.kind,
                                "source": "iPhone", "size": item.data.count,
                                "sha256": SHA256.hash(data: item.data).map { String(format: "%02x", $0) }.joined()]
        if let mime = item.mime { o["mime"] = mime }
        if item.live { o["live"] = true }
        return o
    }

    /// `frame` handed to the socket, waited on: an upload's bytes never pile up in NWConnection.
    private static func send(_ conn: NWConnection, _ frame: Data) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            conn.send(content: frame, completion: .contentProcessed { e in
                if let e { c.resume(throwing: e) } else { c.resume() }
            })
        }
    }

    // MARK: - Chat (#646)

    /// The Mac's models, `[]` when none is on disk. An empty request, as the Mac wants.
    func models() async throws -> [LocalModel] {
        try Self.decodeModels(try await verb(F.models, Data(), reply: F.modelsResp))
    }

    /// A row missing its id or name is left out; no `loaded` reads as not resident.
    static func decodeModels(_ payload: Data) throws -> [LocalModel] {
        guard let arr = (try? JSONSerialization.jsonObject(with: payload)) as? [[String: Any]] else {
            throw TransportError.protocolError("unreadable models")
        }
        return arr.compactMap { o in
            guard let id = o["id"] as? String, let name = o["name"] as? String else { return nil }
            return LocalModel(id: id, name: name, loaded: o["loaded"] as? Bool ?? false)
        }
    }

    /// Its own connection, never an attached one: the 0x1f request, then each 0x20's text as it
    /// lands, then chatDone ends the stream or error 0x13 throws its message. No read deadline:
    /// a cold model loads for 30 s or more before the first delta. The consumer going away
    /// closes the connection, and that is the Mac's Stop.
    func chat(_ messages: [ChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { cont in
            let task = Task {
                do {
                    let conn = try await connect()
                    defer { conn.cancel() }
                    try await withTaskCancellationHandler {
                        conn.send(content: FrameCodec.encode(F.chat, Self.chatRequest(messages)), completion: .contentProcessed { _ in })
                        var buf = Data()
                        while true {
                            let frame = try await FrameCodec.read(from: conn, &buf)
                            if frame.0 != F.chatDelta { _ = try Self.expect(frame, F.chatDone); return }
                            if let text = ((try? JSONSerialization.jsonObject(with: frame.1)) as? [String: Any])?["text"] as? String {
                                cont.yield(text)
                            }
                        }
                    } onCancel: { conn.cancel() }
                    cont.finish()
                } catch { cont.finish(throwing: error) }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    /// `{"messages":[…]}` only: a null model or max_tokens is "malformed" to the Mac.
    static func chatRequest(_ messages: [ChatMessage]) -> Data {
        let o = ["messages": messages.map { ["role": $0.role.rawValue, "content": $0.content] }]
        return (try? JSONSerialization.data(withJSONObject: o)) ?? Data()
    }

    // MARK: - Commands (#615)

    /// The Mac's commands in its order, `[]` right at its launch. An empty request, as the Mac wants.
    func commands() async throws -> [MacCommand] {
        try Self.decodeCommands(try await verb(F.commands, Data(), reply: F.commandsResp))
    }

    /// A row missing its id, title or ext, or not an object, is left out.
    static func decodeCommands(_ payload: Data) throws -> [MacCommand] {
        guard let arr = (try? JSONSerialization.jsonObject(with: payload)) as? [Any] else {
            throw TransportError.protocolError("unreadable commands")
        }
        return arr.compactMap { row in
            guard let o = row as? [String: Any], let id = o["id"] as? String, let title = o["title"] as? String, let ext = o["ext"] as? String else { return nil }
            return MacCommand(id: id, title: title, subtitle: o["subtitle"] as? String, ext: ext,
                              argument: o["argument"] as? String, icon: o["icon"] as? String)
        }
    }

    func runCommand(id: String, argument: String?) async throws -> CommandResult {
        try Self.decodeResult(try await verb(F.runCommand, Self.runRequest(id: id, argument: argument), reply: F.commandResult))
    }

    /// `{"id"}`, with `argument` only when there is one: a null is "malformed" to the Mac.
    static func runRequest(id: String, argument: String?) -> Data {
        var o = ["id": id]
        if let argument, !argument.isEmpty { o["argument"] = argument }
        return (try? JSONSerialization.data(withJSONObject: o)) ?? Data()
    }

    static func decodeResult(_ payload: Data) throws -> CommandResult {
        guard let o = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let text = o["text"] as? String else { throw TransportError.protocolError("unreadable result") }
        return CommandResult(text: text, detail: o["detail"] as? String)
    }

    // MARK: - Phone snippets (#730)

    /// `body` as `SnippetPush.request` built it; ok's `{count, hash}`.
    func putPhoneSnippets(_ body: Data) async throws -> (count: Int, hash: String) {
        try Self.decodePut(try await verb(F.putPhoneSnippets, body))
    }

    static func decodePut(_ payload: Data) throws -> (count: Int, hash: String) {
        guard let o = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let count = o["count"] as? Int, let hash = o["hash"] as? String else { throw TransportError.protocolError("unreadable reply") }
        return (count, hash)
    }

    // MARK: - Sidekick pattern (#761)

    /// ok carries the winner; error 0x13 throws (malformed, or ours over the Mac's cap). The
    /// read is bounded, so a Mac that never answers can't hold the next sync behind it.
    func sidekickSync(_ mine: SidekickValue) async throws -> SidekickValue {
        let frame = try await oneShot(send: F.sidekickSync, payload: json(["pattern": mine.pattern, "updated": mine.updated]),
                                      deadline: sidekickDeadline)
        return try Self.decodeSidekick(try Self.expect(frame, F.ok))
    }

    /// `{pattern, updated}`; a bool `updated` is no number.
    static func decodeSidekick(_ payload: Data) throws -> SidekickValue {
        guard let o = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let pattern = o["pattern"] as? String,
              let n = o["updated"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else {
            throw TransportError.protocolError("unreadable sidekick reply")
        }
        return SidekickValue(pattern: pattern, updated: n.int64Value)
    }

    /// #1769: `{}` out; ok `{"groups":[{id,name,pattern,color}],"updated"}` back, error 0x13 throws.
    func groupsSync() async throws -> [SessionGroup] {
        let frame = try await oneShot(send: F.groupsSync, payload: json([:]), deadline: sidekickDeadline)
        return try Self.decodeGroups(try Self.expect(frame, F.ok))
    }

    /// Leniently: a malformed group, or one past the Mac's limits, is dropped; no `groups` array throws.
    static func decodeGroups(_ payload: Data) throws -> [SessionGroup] {
        guard let o = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let list = o["groups"] as? [Any] else { throw TransportError.protocolError("unreadable groups reply") }
        let groups: [SessionGroup] = list.compactMap {
            guard let g = $0 as? [String: Any], let id = g["id"] as? String, let name = g["name"] as? String,
                  let pattern = g["pattern"] as? String,
                  (1...64).contains(id.utf8.count), id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }),
                  (1...32).contains(name.utf8.count), pattern.utf8.count <= 512 else { return nil }
            return SessionGroup(id: id, name: name, pattern: pattern, color: g["color"] as? String)   // #2442
        }
        return Array(groups.prefix(8))
    }

    // MARK: - Watch stream (#775)

    /// 0x2e `{"device_id"}` (`{}` without one: the Mac takes the tailnet address), then each frame
    /// as it lands. A Mac's clean close between frames finishes the stream; one cut short, silence
    /// past `watchSilence` or a dropped socket throws, as does error 0x13 with its message. An
    /// unreadable sidekick frame reads as a heartbeat.
    func watch(device: String?) -> AsyncThrowingStream<WatchEvent, Error> {
        let silence = watchSilence
        return AsyncThrowingStream { cont in
            let task = Task {
                do {
                    let conn = try await connect()
                    defer { conn.cancel() }
                    try Task.checkCancellation()
                    conn.send(content: FrameCodec.encode(F.watch, json(device.map { ["device_id": $0] } ?? [:])),
                              completion: .contentProcessed { _ in })
                    var buf = Data()
                    while true {
                        while let (t, p) = try FrameCodec.pop(&buf) {
                            switch t {
                            case F.listResp: cont.yield(.list(try Self.decodeList(p)))
                            case F.ok: cont.yield(Self.decodeWatchOk(p))
                            case F.error: throw Self.decodeError(p)
                            default: break
                            }
                        }
                        // Cancelling the connection ends the receive, which ignores task cancellation.
                        let chunk = try await withDeadline(seconds: silence) {
                            try await withTaskCancellationHandler { try await FrameCodec.receive(conn) } onCancel: { conn.cancel() }
                        }
                        if chunk.isEmpty {
                            guard buf.isEmpty else { throw TransportError.protocolError("closed before a full frame") }
                            break
                        }
                        buf.append(chunk)
                    }
                    cont.finish()
                } catch { cont.finish(throwing: error) }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    static func decodeWatchOk(_ payload: Data) -> WatchEvent {
        let o = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
        // #1769: groups win over the sidekick; an older Mac sends none.
        if let g = o?["groups"] as? [String: Any], let d = try? JSONSerialization.data(withJSONObject: g),
           let groups = try? decodeGroups(d) { return .groups(groups) }
        guard let s = o?["sidekick"] as? [String: Any], let d = try? JSONSerialization.data(withJSONObject: s),
              let v = try? decodeSidekick(d) else { return .heartbeat }
        return .sidekick(v)
    }

    static func decodeNames(_ payload: Data) throws -> [String] {
        guard let o = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let names = o["names"] as? [String] else { throw TransportError.protocolError("unreadable reply") }
        return names
    }

    static func decodeRevive(_ payload: Data) throws -> (names: [String], message: String?) {
        let note = ((try? JSONSerialization.jsonObject(with: payload)) as? [String: Any])?["message"] as? String
        return (try decodeNames(payload), note?.isEmpty == false ? note : nil)
    }

    /// #827: error 0x13 as thrown: with a "code" (dch serve's gate) a refusal, else the Mac's own error.
    static func decodeError(_ payload: Data) -> TransportError {
        let code = ((try? JSONSerialization.jsonObject(with: payload)) as? [String: Any])?["code"] as? String
        return code.map { .refused(code: $0, message: decodeMessage(payload)) } ?? .server(decodeMessage(payload))
    }

    /// #634: dch's own pinned refusal (until Mac #633) carries a -f hint the phone can't use;
    /// it reads as the Mac's own words instead.
    static func decodeMessage(_ payload: Data) -> String {
        (((try? JSONSerialization.jsonObject(with: payload)) as? [String: Any])?["message"] as? String)?
            .replacingOccurrences(of: "pinned (-f forgets it anyway)", with: "pinned, unpin it first")
            ?? "The host refused the request."
    }

    /// #1553: an exit frame's `"why":"detach"` (dch -d on the host). Only that exact value
    /// counts; a missing, unknown or unreadable one is a plain exit.
    static func isDetach(_ payload: Data) -> Bool {
        (((try? JSONSerialization.jsonObject(with: payload)) as? [String: Any])?["why"] as? String) == "detach"
    }

    static func decodeHistory(_ payload: Data) throws -> [DchHistoryRow] {
        guard let arr = (try? JSONSerialization.jsonObject(with: payload)) as? [[String: Any]] else {
            throw TransportError.protocolError("unreadable history")
        }
        // #2898: `Duration` traps writing out a huge one: past a century, or below 0, reads as absent.
        func runtime(_ v: Any?) -> Int { (v as? Int).flatMap { (0...3_153_600_000).contains($0) ? $0 : nil } ?? 0 }
        return arr.compactMap { o in
            (o["name"] as? String).map {
                DchHistoryRow(name: $0, alias: (o["alias"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                              agentName: (o["agent_name"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                              end: o["end"] as? String ?? "", lastSeen: o["last_seen"] as? Int ?? 0,
                              started: o["started"] as? Int ?? 0, runtime: runtime(o["runtime"]),
                              cwd: o["cwd"] as? String, command: o["command"] as? [String],
                              takes: o["takes"] as? Bool ?? false, pinned: o["pinned"] as? Bool ?? false)
            }
        }
    }

    func attach(name: String, cols: Int, rows: Int) async throws -> TerminalStream {
        try await openStream(F.attach, json(["name": name, "cols": cols, "rows": rows]))
    }

    func create(name: String?, command: [String], cols: Int, rows: Int, group: String?) async throws -> TerminalStream {
        var o: [String: Any] = ["command": command, "cols": cols, "rows": rows]
        if let name { o["name"] = name }
        if let group { o["group"] = group }   // #2084: only when chosen; a 0x13 no_group is then the last frame
        return try await openStream(F.create, json(o))
    }

    // MARK: - Helpers

    private func json(_ o: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: o)) ?? Data()
    }

    /// TCP options for every connection to the Mac.
    static func tcpOptions() -> NWProtocolTCP.Options {
        // A half-open link (roam, Mac asleep) otherwise stays `.ready` for minutes while
        // every keystroke sent into it is accepted by the stack and lost. Keepalive
        // notices an idle dead link in ~30s, the drop time a dead one with unacked
        // keystrokes in ~15s; either ends the stream, and SessionConnection queues
        // what's typed next and reattaches.
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        tcp.connectionDropTime = 15
        // Frames are small and interactive; with Nagle on, a key typed while the one
        // before is unacknowledged waits a round trip.
        tcp.noDelay = true
        return tcp
    }

    /// #2945: a connection and what it proved: nil for port 8771, else port 8772 with the key it showed (`hash`)
    /// and whether a person confirmed that key (`state`). Its `ops` are `hello`'s.
    struct MacLink {
        let conn: NWConnection
        let key: MacKey?
    }

    func connect(timeout: TimeInterval = 6) async throws -> NWConnection { try await link(timeout: timeout).conn }

    /// #2945: every connection to a Mac. The key is looked up now, not when this transport was made: an open
    /// session keeps its transport for hours. A Mac with a key is never dialed on 8771.
    func link(timeout: TimeInterval = 6) async throws -> MacLink {
        let end = Date().addingTimeInterval(timeout)
        var key = try mac.key()
        while true {
            let conn = try await open(key.map { KeyCheck(hash: $0.hash) }, timeout: max(0.05, end.timeIntervalSinceNow))
            // Learned, forgotten or removed while it was dialed: this connection is not the right one any more.
            let now: MacKey?
            do { now = try mac.key() } catch { conn.cancel(); throw error }
            if now?.hash == key?.hash { return MacLink(conn: conn, key: now) }
            conn.cancel()
            key = now
        }
    }

    /// #2944: one that does not go through Tailscale is closed here, before any caller can send on it.
    private func open(_ check: KeyCheck?, timeout: TimeInterval) async throws -> NWConnection {
        let conn: NWConnection
        do { conn = try await connectUnguardedForSignInTrial(timeout: timeout, check: check) } catch {
            throw TailnetPath.unreached(error, host: host, interfaces: interfaces)
        }
        guard let refusal = Self.refusal(TailnetPath(conn)) else { return conn }
        conn.cancel()
        Self.log.error("\(self.host, privacy: .public): refused: \(refusal.rawValue, privacy: .public)")
        throw TransportError.notTailscale(refusal)
    }

    /// Why `path` may not be used. In the simulator alone, both sides on loopback may.
    static func refusal(_ path: TailnetPath) -> TailnetPath.Refusal? {
        #if targetEnvironment(simulator)
        if allowsLoopback, path.isLoopback { return nil }
        #endif
        return path.refusal
    }

    #if targetEnvironment(simulator)
    /// #2944: the fake Macs of the tests and QA are on this computer's loopback. Not in a device's build.
    /// Off only in the tests of the rule.
    static var allowsLoopback = true
    #endif

    /// #2944: without the Tailscale rule. For the Sign-in Trial's check alone, which shows what the rule says
    /// of a connection; anything else calls `connect`. `onWaiting` is told why it is not ready yet.
    /// #2945: with a `check`, port 8772 under the key it takes.
    func connectUnguardedForSignInTrial(timeout: TimeInterval, check: KeyCheck? = nil, onWaiting: ((NWError, NWPath?) -> Void)? = nil) async throws -> NWConnection {
        let conn = NWConnection(host: NWEndpoint.Host(host),
                                port: NWEndpoint.Port(rawValue: check == nil ? port : securePort)!,
                                using: NWParameters(tls: check?.options(), tcp: Self.tcpOptions()))
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let lock = NSLock()
            var resumed = false
            /// Returns true if this call won the race and resumed the continuation.
            @discardableResult
            func finish(_ result: Result<Void, Error>) -> Bool {
                lock.lock(); defer { lock.unlock() }
                guard !resumed else { return false }
                resumed = true
                switch result {
                case .success:        cont.resume()
                case .failure(let e): cont.resume(throwing: e)
                }
                return true
            }
            conn.stateUpdateHandler = { [weak conn] state in
                // #2945: a refusal comes as `.waiting`, which for TLS no wait resolves.
                switch state {
                case .waiting(let e), .failed(let e):
                    guard let why = check?.failure(e, at: self.host) else { break }
                    if finish(.failure(why)) { Self.log.error("\(self.host, privacy: .public): port 8772: \(e, privacy: .public)") }
                    conn?.cancel()
                    return
                case .ready:
                    // #3598: ready without the check having said so (a resumed connection, a later system): nothing goes on it.
                    guard let check, check.verdict != .right else { break }
                    if finish(.failure(TransportError.wrongKey(self.host))) { Self.log.error("\(self.host, privacy: .public): port 8772: not checked") }
                    conn?.cancel()
                    return
                default: break
                }
                switch state {
                case .ready:         finish(.success(()))
                case .failed(let e): finish(.failure(TransportError.hostUnreachable("\(e)")))
                                     Self.log.error("\(self.host, privacy: .public): connect failed: \(e, privacy: .public)")
                case .cancelled:     finish(.failure(TransportError.notConnected))
                case .waiting(let e): onWaiting?(e, conn?.currentPath)   // no route to an unreachable host: the timeout below resolves it
                default: break
                }
            }
            // Serial: ProsperStream's receive and send completions must not race.
            conn.start(queue: DispatchQueue(label: "prosper.conn"))
            // NWConnection waits indefinitely for a path to an unreachable host; bound it
            // so listSessions surfaces hostUnreachable instead of spinning forever.
            // Only cancel if the connect is still pending — cancelling after .ready
            // would tear down the live connection (~6s reconnect loop regression).
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if finish(.failure(TransportError.hostUnreachable("timed out"))) {
                    Self.log.error("\(self.host, privacy: .public): connect timed out")
                    conn.cancel()
                }
            }
        }
        return conn
    }

    /// Connect, send one request frame, read exactly one response frame, close. With a
    /// `deadline` the read is raced against it; cancelling the connection ends the receive,
    /// which ignores task cancellation on its own. #2814: `action` names a verb the Mac carries on
    /// with when the link drops: any drop after the send is then `replyLost`, not a failure.
    private func oneShot(send type: UInt8, payload: Data, deadline: TimeInterval? = nil,
                         action: String? = nil) async throws -> (UInt8, Data) {
        let conn = try await connect()
        defer { conn.cancel() }
        conn.send(content: FrameCodec.encode(type, payload), completion: .contentProcessed { _ in })
        // #801: cancellable always, so connectFirst's per-address deadline ends a host that
        // accepts and never answers instead of waiting on it.
        let read = { try await withTaskCancellationHandler { try await FrameCodec.readOne(from: conn) } onCancel: { conn.cancel() } }
        do {
            guard let deadline = deadline ?? replyDeadline else { return try await read() }
            return try await withDeadline(seconds: deadline, read)
        } catch {
            if action != nil, Task.isCancelled { throw CancellationError() }   // our own close, not a drop
            Self.log.error("\(self.host, privacy: .public): no reply: \(error, privacy: .public)")
            throw Self.unanswered(error, action: action)
        }
    }

    /// What a read that ended with `error` after the send throws. #2814: for an `action`, any end
    /// of the link is `replyLost`: also an abort (the phone was suspended), a keepalive timeout, a
    /// network that went away.
    static func unanswered(_ error: Error, action: String?) -> Error {
        let dropped = droppedBeforeReply(error)
        if let action, dropped || error is NWError { return TransportError.replyLost(action: action) }
        // #801: a host refusing this peer accepts, then closes with no frame — on the wire
        // the same as a dropped link, so it reads as unreachable, not as a raw NWError.
        return dropped ? TransportError.hostUnreachable("closed with no reply") : error
    }

    /// A reset, or an EOF before the reply frame was whole.
    static func droppedBeforeReply(_ error: Error) -> Bool {
        if let e = error as? NWError, e == .posix(.ECONNRESET) || KeyCheck.isClosed(e) { return true }
        if case .protocolError(let m)? = error as? TransportError { return m == FrameCodec.closedEarly }
        return false
    }

    private static let log = Logger(subsystem: "eu.illegible.prosper", category: "transport")

    private func openStream(_ type: UInt8, _ payload: Data) async throws -> TerminalStream {
        let conn = try await connect()
        conn.send(content: FrameCodec.encode(type, payload), completion: .contentProcessed { _ in })
        return ProsperStream(conn: conn)
    }
}

/// #2945: the key check of one connection to port 8772: TLS 1.3 alone, and the key's hash in place of name, dates and
/// issuer. TLS itself proves that the other side holds the key. Nothing is sent before `.ready`.
class KeyCheck: @unchecked Sendable {
    enum Verdict { case none, right, wrong }
    private let accepts: @Sendable (String) -> Bool
    private let lock = NSLock()
    private var said = Verdict.none, right: String?
    var verdict: Verdict { lock.withLock { said } }
    /// #3598: the whole hash of the key it took; nil for one it did not take.
    var proved: String? { lock.withLock { right } }

    init(accepts: @escaping @Sendable (String) -> Bool) { self.accepts = accepts }
    convenience init(hash: String) { self.init { $0 == hash } }

    /// All but the check itself: two with a verify block never compare as equal, so a test reads these.
    static func rules() -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options(), sec = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv13)
        // A resumed connection shows no certificate, so there would be nothing to check. No early data either, which
        // needs a resumed one.
        sec_protocol_options_set_tls_resumption_enabled(sec, false)
        sec_protocol_options_set_tls_tickets_enabled(sec, false)
        sec_protocol_options_set_peer_authentication_required(sec, true)
        return options
    }

    func options() -> NWProtocolTLS.Options {
        let options = Self.rules(), sec = options.securityProtocolOptions
        sec_protocol_options_set_verify_block(sec, { [self] _, trust, done in
            let leaf = (SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate])?.first
            let right = judge(leaf.flatMap(SecCertificateCopyKey))
            done(right)
        }, DispatchQueue(label: "prosper.key"))
        return options
    }

    func judge(_ key: SecKey?) -> Bool {
        let taken = key.flatMap(MacKey.hash(of:)).flatMap { accepts($0) ? $0 : nil }
        lock.withLock { right = taken; said = taken == nil ? .wrong : .right }
        return taken != nil
    }

    /// What an attempt that stopped with `e` means; nil: it may still get there, as on 8771.
    func failure(_ e: NWError, at address: String) -> TransportError? {
        let verdict = verdict
        if verdict == .wrong { return .wrongKey(address) }
        if e == .posix(.ECONNREFUSED) { return .noSecureAnswer }
        // The Mac turns a device away before the handshake, and a link can drop in it: as on 8771, no answer.
        if e == .posix(.ECONNRESET) || Self.isClosed(e) { return .hostUnreachable("closed in the TLS handshake") }
        guard case .tls = e else { return nil }
        // The right certificate without its key is somebody else's, too.
        return verdict == .right ? .wrongKey(address) : .noSecureAnswer
    }

    static func isClosed(_ e: NWError) -> Bool {
        guard case .tls(let status) = e else { return false }
        return [errSSLClosedGraceful, errSSLClosedAbort, errSSLClosedNoNotify].contains(status)
    }
}

/// Length-prefixed frame codec shared by the request/response and stream paths.
enum FrameCodec {
    static func encode(_ type: UInt8, _ payload: Data) -> Data {
        var out = Data(capacity: 5 + payload.count)
        out.append(type)
        var len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    static let closedEarly = "closed before a full frame"
    static let maxFrame = 8 << 20   // 8 MB — keeps a rogue tailnet peer from OOM-ing us

    /// Read frames off `conn` until one whole frame is assembled, return it.
    static func readOne(from conn: NWConnection) async throws -> (UInt8, Data) {
        var buf = Data()
        return try await read(from: conn, &buf)
    }

    /// The next frame, `buf` keeping what came past it: a reply of several frames (#621).
    static func read(from conn: NWConnection, _ buf: inout Data, max: Int = maxFrame) async throws -> (UInt8, Data) {
        while true {
            if let frame = try pop(&buf, max: max) { return frame }
            let chunk = try await receive(conn)
            if chunk.isEmpty { throw TransportError.protocolError(closedEarly) }
            buf.append(chunk)
        }
    }

    /// Pop one complete frame from `buf` if present (consumes it). Throws on oversized frames, on the header alone.
    static func pop(_ buf: inout Data, max: Int = maxFrame) throws -> (UInt8, Data)? {
        guard buf.count >= 5 else { return nil }
        let type = buf[buf.startIndex]
        let len = buf.withUnsafeBytes { raw -> Int in
            let b = raw.baseAddress!.advanced(by: 1).assumingMemoryBound(to: UInt8.self)
            return (Int(b[0]) << 24) | (Int(b[1]) << 16) | (Int(b[2]) << 8) | Int(b[3])
        }
        guard len <= max else { throw TransportError.protocolError("frame too large") }
        guard buf.count >= 5 + len else { return nil }
        let start = buf.index(buf.startIndex, offsetBy: 5)
        let payload = buf.subdata(in: start..<buf.index(start, offsetBy: len))
        buf.removeSubrange(buf.startIndex..<buf.index(start, offsetBy: len))
        return (type, payload)
    }

    static func receive(_ conn: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, isComplete, error in
                if let error { cont.resume(throwing: error); return }
                if let data, !data.isEmpty { cont.resume(returning: data); return }
                cont.resume(returning: Data())   // EOF
            }
        }
    }
}

/// #621: set once an upload's reply has landed, read by the task streaming its bytes.
private final class Landed: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var done: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// A live attached session. Output is an `AsyncStream` of raw byte slices; input
/// and resize are sent as frames. Reconnecting is `SessionConnection`'s job.
final class ProsperStream: TerminalStream {
    let output: AsyncStream<ArraySlice<UInt8>>
    private let conn: NWConnection
    private var cont: AsyncStream<ArraySlice<UInt8>>.Continuation!
    private var buf = Data()
    private(set) var exited = false
    private(set) var refusal: String?
    static let detachedLine = "Detached on the Mac."
    /// Pump state (connection queue only). A 0x13 before any server 0x10/0x19 answers the
    /// attach and is terminal; a later one answers a control frame and stays pending:
    /// the next 0x10/0x19 clears it, a FIN or error while it's pending makes it the refusal.
    private var live = false
    private var heldError: String?

    // `send` runs on main, completions and the pump on the connection's queue.
    private let lock = NSLock()
    private var closed = false
    /// Accepted writes whose completion hasn't reported yet, by send order.
    private var pending: [Int: Outbound] = [:]
    private var seq = 0
    private var finished = false

    /// Set by the terminal view; called on the network queue's callback thread.
    var onScreen: ((ArraySlice<UInt8>) -> Void)?
    var onUnsent: ((Outbound, Bool) -> Void)?

    private enum F {
        static let resize: UInt8 = 0x05, redraw: UInt8 = 0x07, snapshot: UInt8 = 0x09
        static let putClipboard: UInt8 = 0x0a
        static let data: UInt8 = 0x10, exit: UInt8 = 0x12, error: UInt8 = 0x13, snapshotResp: UInt8 = 0x19
    }

    init(conn: NWConnection) {
        self.conn = conn
        var c: AsyncStream<ArraySlice<UInt8>>.Continuation!
        output = AsyncStream { c = $0 }
        cont = c
        cont.onTermination = { [weak self] _ in self?.close() }
        pump()
    }

    private func pump() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buf.append(data)
                frameLoop: while true {
                    let frame: (UInt8, Data)?
                    do { frame = try FrameCodec.pop(&self.buf) }
                    catch { self.close(); return }   // oversized frame — kill the stream
                    guard let (type, payload) = frame else { break frameLoop }
                    switch type {
                    case F.data:
                        self.live = true; self.heldError = nil
                        self.cont.yield(ArraySlice([UInt8](payload)))
                    case F.snapshotResp:
                        self.live = true; self.heldError = nil
                        // Empty = the session's master has no VT mirror; nothing to paint.
                        if !payload.isEmpty { self.onScreen?(ArraySlice([UInt8](payload))) }
                    case F.exit:
                        // #1553: a detach on the host leaves the session running: the `.failed` line, whose tap reattaches.
                        if ProsperTransport.isDetach(payload) { self.refusal = Self.detachedLine } else { self.exited = true }
                        self.close(); return
                    case F.error where !self.live:
                        self.refusal = ProsperTransport.decodeMessage(payload); self.close(); return
                    case F.error: self.heldError = ProsperTransport.decodeMessage(payload)
                    default: break
                    }
                }
            }
            if isComplete || error != nil { self.refusal = self.heldError; self.close(); return }
            if !self.isClosed { self.pump() }
        }
    }

    private var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }

    func send(_ bytes: ArraySlice<UInt8>) -> Bool {
        deliver(.bytes(Array(bytes)), FrameCodec.encode(F.data, Data(bytes)))
    }

    func putClipboard(_ image: Data) -> Bool {
        deliver(.clipboard(image), FrameCodec.encode(F.putClipboard, image))
    }

    /// A user write: refused outright once closed, and handed back through `onUnsent`
    /// when NWConnection reports the frame was not processed. `.contentProcessed`
    /// fires once the whole frame is in the TCP stack, so an error means it never got
    /// there in full — and the server drops a truncated trailing frame with the dead
    /// connection, so re-sending the WHOLE frame can't duplicate input. Frames that
    /// reported success but died in the kernel buffer are not retried: without an
    /// app-level ack they may have arrived, and a doubled keystroke in a shell is
    /// worse than a lost one.
    private func deliver(_ out: Outbound, _ frame: Data) -> Bool {
        lock.lock()
        if closed { lock.unlock(); return false }
        seq += 1
        let id = seq
        pending[id] = out
        lock.unlock()
        conn.send(content: frame, completion: .contentProcessed { [self] error in
            if error != nil { close() }   // a failed send means the link is gone; refuse the rest
            settle(id, unsent: error != nil)
        })
        return true
    }

    /// Output finishes only after every accepted write has reported, so all
    /// `onUnsent` hand-backs land before SessionConnection sees the stream end. A
    /// write the close failsafe already handed back is not handed back twice.
    private func settle(_ id: Int, unsent: Bool) {
        lock.lock()
        let out = pending.removeValue(forKey: id)
        let done = closed && pending.isEmpty
        lock.unlock()
        if unsent, let out { onUnsent?(out, false) }
        if done { finish() }
    }

    private func finish() {
        lock.lock()
        let first = !finished
        finished = true
        lock.unlock()
        if first { cont.finish() }
    }

    func resize(cols: Int, rows: Int) {
        let p = (try? JSONSerialization.data(withJSONObject: ["cols": cols, "rows": rows])) ?? Data()
        conn.send(content: FrameCodec.encode(F.resize, p), completion: .contentProcessed { _ in })
    }

    func requestRedraw() {
        conn.send(content: FrameCodec.encode(F.redraw, Data()), completion: .contentProcessed { _ in })
    }

    func requestSnapshot() {
        conn.send(content: FrameCodec.encode(F.snapshot, Data()), completion: .contentProcessed { _ in })
    }

    func close() {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        let idle = pending.isEmpty
        lock.unlock()
        conn.cancel()   // pending sends complete with ECANCELED → onUnsent → settle
        if idle { finish() }
        // Failsafe: never let a completion that doesn't fire park the reconnect loop.
        // What it still holds never reported reaching the stack, so it goes back first,
        // in order, before output ends: handed back after the next stream took input it
        // would be dropped as late (#230), and a lost paste closer wedges bash/vim (#251).
        // #1007: these may have arrived (a stuck completion, or a success racing this
        // moment), so they go back marked; SessionConnection won't resend one that runs a line.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [self] in
            lock.lock()
            let unsent = pending.sorted { $0.key < $1.key }.map(\.value)
            pending.removeAll()
            lock.unlock()
            unsent.forEach { onUnsent?($0, true) }
            finish()
        }
    }
}

// MARK: - Tailscale rule

/// #2944: whether a connection that is ready goes through Tailscale, from what the connection itself
/// uses: its own address, the interface that holds it, and the other side's address. What cannot be
/// read is refused. `ProsperTransport.connect` asks this of every connection.
struct TailnetPath {
    enum Refusal: String, CaseIterable {
        case ownUnreadable = "this device's own address cannot be read"
        case ownOutside = "this device's own address is not a Tailscale address"
        case notOnTunnel = "this device's own address is not on a tunnel (utun)"
        case peerUnreadable = "the other side's address cannot be read"
        case peerOutside = "the other side's address is not a Tailscale address"

        /// The other side's address is the reason, not this device.
        var isPeers: Bool { self == .peerUnreadable || self == .peerOutside }
        /// For one line in a keyboard's panel.
        var short: String { isPeers ? "Not a Tailscale address" : "Turn on Tailscale" }
    }

    let own: NWEndpoint?
    let peer: NWEndpoint?
    /// Every interface that holds the own address.
    let interfaces: [String]
    /// nil: goes through Tailscale.
    let refusal: Refusal?

    typealias Interfaces = [(name: String, address: [UInt8])]

    init(local: NWEndpoint?, remote: NWEndpoint?, interfaces list: Interfaces) {
        own = local
        peer = remote
        let ownBytes = local.flatMap(Self.bytes), peerBytes = remote.flatMap(Self.bytes)
        let holders = list.filter { Self.unmapped($0.address) == ownBytes }.map(\.name)
        interfaces = holders
        refusal = Self.judge(own: ownBytes, on: holders, peer: peerBytes)
    }

    private static func judge(own: [UInt8]?, on holders: [String], peer: [UInt8]?) -> Refusal? {
        guard let own else { return .ownUnreadable }
        guard isTailscale(own) else { return .ownOutside }
        // Every holder: when Wi-Fi holds the tunnel's address too, the address no longer tells which one is used.
        guard !holders.isEmpty, holders.allSatisfy({ $0.hasPrefix("utun") }) else { return .notOnTunnel }
        guard let peer else { return .peerUnreadable }
        return isTailscale(peer) ? nil : .peerOutside
    }

    /// #3275: what to throw for `error`, which an attempt to reach `host` ended with. With Tailscale off every
    /// address says nothing, as a Mac asleep does, so `hostUnreachable` is then `notTailscale`.
    static func unreached(_ error: Error, host: String, interfaces: () -> Interfaces) -> Error {
        // #2945: with Tailscale off a Tailscale address is anyone's, so what answered there says nothing of the Mac.
        switch error {
        case TransportError.hostUnreachable, TransportError.noSecureAnswer, TransportError.wrongKey: break
        default: return error
        }
        #if targetEnvironment(simulator)
        if ProsperTransport.allowsLoopback, ["127.0.0.1", "::1", "localhost"].contains(host) { return error }
        #endif
        return isOff(interfaces()) ? TransportError.notTailscale(.ownOutside) : error
    }

    /// #3275: no tunnel holds a Tailscale address. An empty list could not be read, and says nothing.
    static func isOff(_ list: Interfaces) -> Bool {
        !list.isEmpty && !list.contains { $0.name.hasPrefix("utun") && isTailscale($0.address) }
    }

    /// Of a connection that is `.ready`, before anything is sent on it.
    init(_ conn: NWConnection) {
        let path = conn.currentPath
        self.init(local: path?.localEndpoint, remote: path?.remoteEndpoint, interfaces: Self.interfaces())
    }

    #if targetEnvironment(simulator)
    /// Both sides are 127.0.0.0/8 or ::1.
    var isLoopback: Bool {
        [own, peer].allSatisfy { end in
            guard let b = end.flatMap(Self.bytes) else { return false }
            return b.count == 4 ? b[0] == 127 : b == [UInt8](repeating: 0, count: 15) + [1]
        }
    }
    #endif

    /// 100.64.0.0/10 or fd7a:115c:a1e0::/48.
    private static func isTailscale(_ b: [UInt8]) -> Bool {
        b.count == 4 ? b[0] == 100 && b[1] & 0xc0 == 64 : b.starts(with: [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0])
    }

    /// The address without its scope; nil for a name or anything else that is no address.
    private static func bytes(_ endpoint: NWEndpoint) -> [UInt8]? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let a): return [UInt8](a.rawValue)
        case .ipv6(let a): return unmapped([UInt8](a.rawValue))
        default: return nil
        }
    }

    /// ::ffff:a.b.c.d is the IPv4 address in it.
    private static func unmapped(_ b: [UInt8]) -> [UInt8] {
        b.count == 16 && b.starts(with: [UInt8](repeating: 0, count: 10) + [0xff, 0xff]) ? Array(b[12...]) : b
    }

    /// Every address of this device with its interface's name; none when they cannot be read.
    static func interfaces() -> Interfaces {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }
        return sequence(first: head) { $0.pointee.ifa_next }.compactMap { entry in
            guard let address = entry.pointee.ifa_addr else { return nil }
            let name = String(cString: entry.pointee.ifa_name)
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                return (name, address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) } })
            case AF_INET6:
                return (name, address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) } })
            default: return nil
            }
        }
    }
}
