import Foundation
import OSLog

/// #3331: a session's words to be read aloud. `cut`: only their start and end, with a line holding "…" between.
struct VoiceAnswer: Equatable {
    var text: String
    var offset: Int
    var cut = false
}

/// #3331: what the X-ray follow says about the voice messages it was told to expect. A text comes once,
/// however many messages it answers and however often the stream opens again.
enum VoiceEvent: Equatable {
    /// What the session works on: its newest prompt that is neither automatic nor told by voice. nil: none now.
    case title(String?)
    /// The message with this id is in the session's transcript.
    case arrived(id: String)
    /// The session's first text after a message, or the summary of its thinking where that was all it said (#3500).
    case reply(VoiceAnswer)
    /// The message's reply is the text at `offset`, given as `reply` or `response` before this.
    case answered(id: String, offset: Int)
    /// The turn's last text, unless it was given already.
    case response(VoiceAnswer)
    /// The message's turn is over; its last text is the one at `offset`.
    case ended(id: String, offset: Int)
}

/// #3331: the chapters of `dch --xray <n> --json --follow`, a line at a time, as `VoiceEvent`s. It keeps no chapter:
/// only the newest title, and marks of what was given.
struct VoiceReader {
    /// A snapshot is one line of up to 4 MiB; a line past this is skipped.
    var lineCap = 8 << 20
    private var line = Data()
    private var skipping = false
    private var newest: (anchor: String, offset: Int, title: String)?
    private var shown: String?
    private var given = Set<String>()
    private var unended: [(id: String, file: String, offset: Int)] = []   // replied to, the end of the turn not seen

    /// The stream is opened again: its first bytes start a line. What was given stays given.
    mutating func reopened() {
        line = Data()
        skipping = false
    }

    mutating func feed(_ chunk: Data, mine: Set<String>) -> [VoiceEvent] {
        var out: [VoiceEvent] = []
        var rest = chunk[...]
        while let end = rest.firstIndex(of: UInt8(ascii: "\n")) {
            take(rest[..<end])
            if !skipping { out += apply(line, mine) }
            reopened()
            rest = rest[(end + 1)...]
        }
        take(rest)
        return out
    }

    private mutating func take(_ part: Data) {
        if line.count + part.count > lineCap { line = Data(); skipping = true } else { line.append(part) }
    }

    private mutating func apply(_ line: Data, _ mine: Set<String>) -> [VoiceEvent] {
        guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return [] }
        if o["reset"] != nil { newest = nil; return [] }   // a snapshot follows at once
        var out: [VoiceEvent] = []
        if let s = o["snapshot"] as? [String: Any] {
            newest = nil
            for c in s["chapters"] as? [[String: Any]] ?? [] { out += chapter(c, mine) }
        } else if let c = o["chapter"] as? [String: Any] {
            out = chapter(c, mine)
        } else { return [] }
        if newest?.title != shown {
            shown = newest?.title
            out.insert(.title(shown), at: 0)
        }
        return out
    }

    private mutating func chapter(_ c: [String: Any], _ mine: Set<String>) -> [VoiceEvent] {
        guard let anchor = c["anchor"] as? String else { return [] }
        guard let tell = c["tell"] as? [String: Any] else {
            guard c["auto"] as? Bool != true, c["kind"] as? String != "compact",
                  let title = c["title"] as? String, !title.isEmpty else { return [] }
            let offset = c["offset"] as? Int ?? 0
            if newest.map({ $0.anchor == anchor || $0.offset < offset }) ?? true {
                newest = (anchor, offset, String(title.prefix(60)))
            }
            return []
        }
        guard let id = tell["id"] as? String, mine.contains(id) else { return [] }
        // An offset is a place in one transcript; the anchor's part before ":" names which.
        let file = String(anchor.prefix { $0 != ":" })
        var out: [VoiceEvent] = given.insert("arrived \(id)").inserted ? [.arrived(id: id)] : []
        // #3500: what it said only in its thinking, before its first tool call (dch 1.319.0). A real reply after it is another text.
        let reply = text("reply", of: c, file, id, VoiceEvent.reply, VoiceEvent.answered)
        // #3579: beside a reply, a summary not given yet is old news: never read.
        if (c["reply"] as? String)?.isEmpty == false, let old = c["reply_summary_offset"] as? Int { given.insert("text \(file):\(old)") }
        let replied = text("reply_summary", of: c, file, id, VoiceEvent.reply, VoiceEvent.answered) + reply
        for case .answered(let id, let offset) in replied { unended.append((id, file, offset)) }
        out += replied + text("response", of: c, file, id, VoiceEvent.response, VoiceEvent.ended)
        // Of several messages in one turn dch can give only the last one the response: the others end with it.
        if let end = c["response_offset"] as? Int {
            for m in unended where m.file == file && m.offset <= end && given.insert("response \(m.id) \(file):\(end)").inserted {
                out.append(.ended(id: m.id, offset: end))
            }
            unended.removeAll { $0.file == file && $0.offset <= end }
        }
        return out
    }

    private mutating func text(_ key: String, of c: [String: Any], _ file: String, _ id: String,
                               _ say: (VoiceAnswer) -> VoiceEvent, _ mark: (String, Int) -> VoiceEvent) -> [VoiceEvent] {
        guard let offset = c[key + "_offset"] as? Int else { return [] }
        var out: [VoiceEvent] = []
        // dch may leave an old text out of a big snapshot and keep its offset.
        if let text = c[key] as? String, !text.isEmpty, given.insert("text \(file):\(offset)").inserted {
            out.append(say(VoiceAnswer(text: text, offset: offset, cut: c[key + "_cut"] as? Bool ?? false)))
        }
        if given.insert("\(key) \(id) \(file):\(offset)").inserted { out.append(mark(id, offset)) }
        return out
    }
}

/// #3331: the X-ray follow of voice mode, on a connection of its own, open from `init` to `stop()`. It opens again
/// when it dies; `events` is for one reader and ends with `stop()`, and leaving its loop stops the follow too.
final class VoiceFollow {
    let events: AsyncStream<VoiceEvent>
    private let mine = Ids()
    private let cont: AsyncStream<VoiceEvent>.Continuation
    private let task: Task<Void, Never>

    /// `over` is asked at each opening, so a Mac found at another address is followed there. `waits`: before each
    /// new opening, the last one repeated; from the first again once a stream lived for `steady` seconds.
    init(name: String, waits: [TimeInterval] = [1, 2, 4], steady: TimeInterval = 10,
         over transport: @escaping () -> SessionTransport) {
        let (events, cont) = AsyncStream<VoiceEvent>.makeStream()
        let mine = mine
        let task = Task.detached {
            var reader = VoiceReader()
            var deaths = 0
            while !Task.isCancelled {
                reader.reopened()
                let opened = ContinuousClock.now
                do {
                    for try await chunk in transport().ctlStream(argv: ["--xray", name, "--json", "--follow"]) {
                        for e in reader.feed(chunk, mine: mine.all) { cont.yield(e) }
                    }
                } catch {
                    Self.log.error("voice follow ended: \(error, privacy: .public)")
                }
                if ContinuousClock.now - opened >= .seconds(steady) { deaths = 0 }
                try? await Task.sleep(for: .seconds(waits[min(deaths, waits.count - 1)]))
                deaths += 1
            }
        }
        cont.onTermination = { _ in task.cancel() }
        (self.events, self.cont, self.task) = (events, cont, task)
    }

    deinit { stop() }

    /// Watch for the message `id`. Call it before the message is sent: a chapter read earlier is not looked at again.
    func expect(_ id: String) { mine.add(id) }

    func stop() {
        cont.finish()
        task.cancel()
    }

    private static let log = Logger(subsystem: "eu.illegible.prosper", category: "voice")

    private final class Ids: @unchecked Sendable {
        private let lock = NSLock()
        private var ids = Set<String>()
        var all: Set<String> { lock.withLock { ids } }
        func add(_ id: String) { lock.withLock { _ = ids.insert(id) } }
    }
}
