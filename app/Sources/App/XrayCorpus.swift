import SwiftUI
import OSLog

/// #2096: the drawer's Prompts, Refs and Search tabs and their detail views, over the host's ctl op.
/// Shapes from dch's README, "X-ray queries": `--xray <n> --json` (chapters, refs), `--chapter`,
/// `--ref` (NDJSON) and `--search`. Every host string is untrusted: plain, capped, drawn verbatim.
enum XrayCorpus {
    static let maxEntryText = 4000
    private static let log = Logger(subsystem: "eu.illegible.prosper", category: "xray")

    /// One ctl read: its stdout on exit 0, else nil (logged).
    static func read(_ t: SessionTransport, _ argv: [String]) async -> Data? {
        do {
            let r = try await t.ctl(argv: argv)
            if r.exit == 0 { return r.stdout }
            log.error("xray \(argv.dropFirst(2).first ?? "", privacy: .public) exit \(r.exit)")
        } catch {
            log.error("xray \(argv.dropFirst(2).first ?? "", privacy: .public) failed: \(error, privacy: .public)")
        }
        return nil
    }

    /// The three reads a tap or a submit makes; nil when the read or its decode failed.
    static func loadChapter(name: String, anchor: String, over t: SessionTransport) async -> [Entry]? {
        await read(t, ["--xray", name, "--chapter", anchor, "--json"]).flatMap(chapter)
    }
    static func loadRef(name: String, ref: String, over t: SessionTransport) async -> (definitions: [XrayItem], mentions: [XrayItem])? {
        await read(t, ["--xray", name, "--ref", ref, "--json"]).map(self.ref)
    }
    static func runSearch(name: String, query q: String, over t: SessionTransport) async -> [XrayItem]? {
        await read(t, ["--xray", name, "--search", q, "--json"]).flatMap(search)
    }

    private static func object(_ d: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] }
    private static func str(_ o: [String: Any], _ k: String) -> String? {
        (o[k] as? String).map { SessionMeta.plain(stripEscapes($0)) }.flatMap { $0.isEmpty ? nil : $0 }
    }
    private static func time(_ o: [String: Any]) -> String? {
        (o["at"] as? Double).map { Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .shortened) }
    }

    /// `--xray <n> --json`: the chapters newest first (keyed by anchor) and the refs (keyed by
    /// their `--ref` argument: a term by its key, any other shape by its text, README "Refs").
    static func decode(_ d: Data) -> (chapters: [XrayItem], refs: [XrayItem], complete: Bool)? {
        guard let o = object(d) else { return nil }
        let answered = answers((o["chapters"] as? [Any]) ?? [])   // #2537
        let chapters = ((o["chapters"] as? [Any]) ?? []).reversed().compactMap { c -> XrayItem? in
            guard let c = c as? [String: Any], let anchor = c["anchor"] as? String,
                  let title = (c["auto"] as? Bool == true ? str(c, "summary") : nil) ?? str(c, "title") else { return nil }
            return XrayItem(title: title, detail: [time(c), str(c, "tools") ?? str(c, "kind")].compactMap { $0 }.joined(separator: " · "),
                            key: anchor, answered: answered[anchor])
        }
        let refs = ((o["refs"] as? [Any]) ?? []).compactMap { ($0 as? [String: Any]).flatMap(refItem) }
        return (Array(chapters.prefix(XrayLists.maxRows)), Array(refs.prefix(XrayLists.maxRows)), o["complete"] as? Bool != false)   // #2187: no key: whole
    }

    /// One ref of the corpus or of a `--refs` read, keyed by its `--ref` argument: a term by its
    /// key, any other shape by its text. Only an https url opens. (The light rows have no title.)
    private static func refItem(_ r: [String: Any]) -> XrayItem? {
        guard let shape = r["shape"] as? String, let text = r["text"] as? String,
              let arg = shape == "term" ? r["key"] as? String : text, (1...256).contains(arg.utf8.count),
              SessionMeta.plain(arg) == arg, let title = str(r, "text") else { return nil }
        let n = (r["count"] as? Int).map { SessionMeta.words($0, "mention") }
        let url = shape == "url" && text.hasPrefix("https://") ? URL(string: text) : nil
        return XrayItem(title: title, detail: [shape, str(r, "title"), n].compactMap { $0 }.joined(separator: " · "),
                        key: arg, url: url)
    }

    /// #2158: dch 1.223.0's light reads, `--prompts` / `--refs --json --limit N` JSON lines, newest
    /// first: a header, one `{"prompt":{…}}` or `{"ref":{…}}` per line, a `{"done":true}` footer.
    /// nil without the header or the footer (a cut-off read); a line of any other shape is skipped.
    static func lightPrompts(_ d: Data) -> [XrayItem]? {
        var raw: [[String: Any]] = []   // #2537: every row read, for the holder lookup
        let rows = light(d, block: "prompts", row: "prompt") { p in
            raw.append(p)
            guard let anchor = p["anchor"] as? String, let text = str(p, "text") else { return nil }
            let title = SessionMeta.isTrue(p["cut"]) && !text.hasSuffix("…") ? text + "…" : text
            return XrayItem(title: title, detail: [time(p), str(p, "kind")].compactMap { $0 }.joined(separator: " · "), key: anchor)
        }
        // #2537: dch may add `response_from` to these rows; the rows come newest first, answers wants oldest first. None carry it today: no change.
        let answered = answers(raw.reversed().map { $0 as Any })
        return answered.isEmpty ? rows : rows?.map { var i = $0; i.answered = i.key.flatMap { answered[$0] }; return i }
    }
    static func lightRefs(_ d: Data) -> [XrayItem]? { light(d, block: "refs", row: "ref", refItem) }

    /// #2187: a one-shot list read's header says `partial: true` (dch #783: capped, rows may be missing).
    /// No header or no key (an older dch): whole.
    static func partial(_ d: Data) -> Bool {
        for line in d.split(separator: UInt8(ascii: "\n")) {
            if let o = object(Data(line)), o["block"] != nil { return o["partial"] as? Bool == true }
        }
        return false
    }

    /// #2259: a one-shot list answer carries dch's header line (`block` or `schema`); exit-0 output
    /// without one (garbage, cut short) is no answer, so it fails instead of showing an empty whole list.
    static func hasHeader(_ d: Data) -> Bool {
        d.split(separator: UInt8(ascii: "\n")).contains { object(Data($0)).map { $0["block"] != nil || $0["schema"] != nil } ?? false }
    }

    /// #2268 (dch 1.243.0): a failed tasks_command never makes dch exit non-zero: it answers its built-in list (or
    /// none) with a "tasks_command:" warn on the header, or the command's rows cut short with it on the done line.
    /// That warn (nil: none), and whether the header's `source` is the command (its rows are the cut-short ones).
    static func commandWarn(_ d: Data) -> (why: String, command: Bool)? {
        var header: [String: Any]?, done: [String: Any]?
        for line in d.split(separator: UInt8(ascii: "\n")) {
            guard let o = object(Data(line)) else { continue }
            if header == nil, o["block"] != nil { header = o } else if o["done"] != nil { done = o }
        }
        return commandWarn(header: header, done: done)
    }

    static func commandWarn(header: [String: Any]?, done: [String: Any]?) -> (why: String, command: Bool)? {
        guard let w = [header?["warn"], done?["warn"]].lazy.compactMap({ $0 as? String }).first(where: { $0.hasPrefix("tasks_command:") })
        else { return nil }
        return (SessionMeta.plain(w), header?["source"] as? String == "command")
    }

    /// #2262: a questions header's `stale: true` (a failed run's kept answer): nil when not stale,
    /// `.some(nil)` with no usable `age`, else `.some(now - age)`. A fresh cache hit (`cached`, no `stale`) is nil.
    static func stale(_ d: Data, now: Date = Date()) -> Date?? {
        for line in d.split(separator: UInt8(ascii: "\n")) {
            guard let o = object(Data(line)), o["block"] != nil else { continue }
            // #2381 (dch #856): a "refreshing" answer shows its age as stale does; each key is read on its own
            guard o["stale"] as? Bool == true || SessionMeta.isTrue(o["refreshing"]) else { return nil }
            guard let age = (o["age"] as? NSNumber)?.doubleValue, age >= 0 else { return .some(nil) }
            return .some(now.addingTimeInterval(-age))
        }
        return nil
    }

    /// #2381 (dch #856): a questions header's `refreshing: true` (a kept answer being rewritten). A real JSON true only;
    /// a string, a number, false or no key reads false.
    static func refreshing(_ d: Data) -> Bool {
        for line in d.split(separator: UInt8(ascii: "\n")) {
            if let o = object(Data(line)), o["block"] != nil { return SessionMeta.isTrue(o["refreshing"]) }
        }
        return false
    }

    private static func light(_ d: Data, block: String, row: String, _ item: ([String: Any]) -> XrayItem?) -> [XrayItem]? {
        var header = false, footer = false, out: [XrayItem] = []
        for line in d.split(separator: UInt8(ascii: "\n")) {
            guard let o = object(Data(line)) else { continue }
            if o["block"] as? String == block { header = true }
            else if o["done"] as? Bool == true { footer = true }
            else if out.count < XrayLists.maxRows, let r = o[row] as? [String: Any], let i = item(r) { out.append(i) }
        }
        return header && footer ? out : nil
    }

    /// #2537 (parity with the Mac's #2527): a prompt sent while the agent was busy is folded into the running turn;
    /// dch's `response_from` is the anchor of the chapter whose response holds the answer.
    struct Answered: Hashable {
        /// The holder's anchor as dch sent it (anchor-checked).
        let from: String
        /// Whether the holder is among the chapters read (so it can be named and opened).
        var holderRead = false
        /// The holder's title, cut to `titleCut` characters, when it is among the chapters read.
        var holderTitle: String? = nil
        /// The shared response: the chapter's own copy, else the one dch dropped, taken from a read holder.
        var response: String? = nil

        /// `Answered together with "<holder title>"` (the phone's rows show no numbers, so the title is what the person
        /// finds in the list), or the later-prompt line when the holder is not among the chapters read.
        var line: String {
            guard holderRead else { return XrayCorpus.answeredLater }
            return holderTitle.map { "Answered together with \"\($0)\"" } ?? "Answered together with another prompt"
        }
        /// The holder's anchor, to open it; nil when it was not read (plain text then).
        var holder: String? { holderRead ? from : nil }
    }
    static let answeredLater = "Answered together with a later prompt"
    static let maxResponse = 16_384
    static let titleCut = 40

    /// A holder's title for the answered line: the plain text, cut to `titleCut` characters with an ellipsis.
    static func cutTitle(_ t: String) -> String? {
        let p = SessionMeta.plain(t).trimmingCharacters(in: .whitespaces)
        if p.isEmpty { return nil }
        return p.count > titleCut ? String(p.prefix(titleCut)).trimmingCharacters(in: .whitespaces) + "…" : p
    }

    /// #2540: the answered facts of the prompts row with this chapter anchor, when that row was already read; nil
    /// otherwise (no read is made to find out). For a view that opens the chapter from somewhere else than the list.
    static func answered(forChapter anchor: String?, in rows: [XrayItem]) -> Answered? {
        guard let anchor else { return nil }
        return rows.first { $0.key == anchor }?.answered
    }

    /// dch's anchor shape (the Mac's DchCtl.anchorOK): 1...128 bytes of letters, digits and `: _ . -`.
    static func anchorOK(_ a: String) -> Bool {
        (1...128).contains(a.utf8.count) && a.utf8.allSatisfy { b in
            (0x30...0x39).contains(b) || (0x41...0x5a).contains(b) || (0x61...0x7a).contains(b) || [0x3a, 0x5f, 0x2e, 0x2d].contains(b)
        }
    }

    /// #2537 (the Mac's XrayChapters.shared): the chapters of `--xray <n> --json` (oldest first, as dch sends them),
    /// keyed by anchor, for those with a valid `response_from`. The holder is looked for only among the last
    /// `XrayLists.maxRows` chapters (the ones the list reads); a holder not there, or the chapter itself, leaves
    /// `holderRead` false. A repeated anchor: the last one, as the Mac.
    static func answers(_ list: [Any]) -> [String: Answered] {
        let rows = list.suffix(XrayLists.maxRows).compactMap { $0 as? [String: Any] }
        var at: [String: Int] = [:]
        for (k, c) in rows.enumerated() { if let a = c["anchor"] as? String { at[a] = k } }
        // A full read's row: its summary when auto, else its title; a light row: its text.
        func title(_ c: [String: Any]) -> String? {
            (c["auto"] as? Bool == true ? str(c, "summary") : nil) ?? str(c, "title") ?? str(c, "text")
        }
        func response(_ c: [String: Any]) -> String? { (c["response"] as? String).map { block($0, cap: maxResponse) }.flatMap { $0.isEmpty ? nil : $0 } }
        var out: [String: Answered] = [:]
        for (k, c) in rows.enumerated() {
            guard let anchor = c["anchor"] as? String, let from = c["response_from"] as? String, anchorOK(from) else { continue }
            var a = Answered(from: from, response: response(c))
            if let h = at[from], h != k {
                a.holderRead = true
                a.holderTitle = title(rows[h]).flatMap(cutTitle)
                if a.response == nil { a.response = response(rows[h]) }
            }
            out[anchor] = a
        }
        return out
    }

    /// #2537: a folded prompt's own read ends at the later prompt, so its assistant entries are mid-turn text, never
    /// the answer: they go, and the shared response shows in their place.
    static func shown(_ entries: [Entry], _ a: Answered?) -> [Entry] { a == nil ? entries : entries.filter { !$0.reply } }

    /// One entry of a chapter: who said it, its text (multi-line, capped) and whether it is code.
    struct Entry: Hashable {
        let who: String
        let text: String
        let mono: Bool
        /// #2537: the assistant's own text (role "assistant").
        var reply = false
    }

    /// `--chapter <anchor> --json`: its `entries`; one with no text or role is skipped.
    static func chapter(_ d: Data) -> [Entry]? {
        guard let o = object(d), let entries = o["entries"] as? [Any] else { return nil }
        return entries.prefix(XrayLists.maxRows).compactMap { e in
            guard let e = e as? [String: Any], let role = e["role"] as? String, let raw = e["text"] as? String else { return nil }
            let tool = str(e, "tool")
            let who = switch role {
            case "user": "You"
            case "assistant": "Reply"
            case "tool": tool ?? "Command"
            case "output": "Output" + (tool.map { " · \($0)" } ?? "") + (e["error"] as? Bool == true ? " · error" : "")
            default: SessionMeta.plain(role)
            }
            let text = block(raw)
            return text.isEmpty ? nil : Entry(who: who, text: text, mono: role == "tool" || role == "output", reply: role == "assistant")
        }
    }

    /// `--ref <ref> --json` NDJSON: the definitions and the mentions; every other line is skipped.
    static func ref(_ d: Data) -> (definitions: [XrayItem], mentions: [XrayItem]) {
        var defs: [XrayItem] = [], mentions: [XrayItem] = []
        for line in d.split(separator: UInt8(ascii: "\n")) where defs.count + mentions.count < XrayLists.maxRows {
            guard let o = object(Data(line)) else { continue }
            if let m = o["mention"] as? [String: Any], let s = str(m, "sentence") ?? str(m, "line") {
                let turn = (m["turn"] as? Int).map { "p\($0)" }
                mentions.append(XrayItem(title: s, detail: [str(m, "who"), turn, time(m)].compactMap { $0 }.joined(separator: " · "),
                                         key: m["chapter"] as? String))
            } else if let f = o["definition"] as? [String: Any], let t = str(f, "title") {
                defs.append(XrayItem(title: t, detail: [str(f, "passage"), time(f)].compactMap { $0 }.joined(separator: " · ")))
            }
        }
        return (defs, mentions)
    }

    /// `--search <text> --json`: its hits, keyed by chapter; a hit with no snippet is skipped.
    static func search(_ d: Data) -> [XrayItem]? {
        guard let o = object(d), let hits = o["hits"] as? [Any] else { return nil }
        return hits.prefix(XrayLists.maxRows).compactMap { h in
            guard let h = h as? [String: Any], let s = str(h, "snippet") else { return nil }
            let who = h["answer"] as? Bool == true ? "likely answer" : str(h, "tool") ?? str(h, "who")
            return XrayItem(title: s, detail: [who, str(h, "turn_title"), time(h)].compactMap { $0 }.joined(separator: " · "),
                            key: h["chapter"] as? String)
        }
    }

    /// The search text as sent: control and bidi characters dropped, trimmed, at most 200
    /// characters and dch's 200 bytes; nil when under dch's 2 bytes.
    static func query(_ s: String) -> String? {
        var q = SessionMeta.plain(s.filter { !$0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } })
            .trimmingCharacters(in: .whitespaces)
        while q.utf8.count > 200 { q.removeLast() }
        q = q.trimmingCharacters(in: .whitespaces)
        return q.utf8.count >= 2 ? q : nil
    }

    /// #2109: drops whole ANSI escape sequences (CSI, OSC, two-byte), not just the ESC byte.
    static func stripEscapes(_ s: String) -> String {
        s.replacingOccurrences(
            of: "(?:\u{1B}\\[|\u{9B})[\u{20}-\u{3F}]*[\u{40}-\u{7E}]|\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)|\u{1B}[\u{40}-\u{5F}]",
            with: "", options: .regularExpression)
    }

    /// Multi-line host text: line breaks kept, other control and bidi characters dropped, capped.
    static func block(_ raw: String, cap: Int = maxEntryText) -> String {
        // #2109: whole ANSI escape sequences go first, so the cap counts visible text.
        let s = stripEscapes(raw)
        let bidi = Set("\u{200E}\u{200F}\u{061C}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}".unicodeScalars)
        var out = String.UnicodeScalarView()
        for u in s.prefix(cap).unicodeScalars where !bidi.contains(u) {
            if "\n\u{2028}\u{2029}".unicodeScalars.contains(u) { out.append("\n") }
            else if u == "\t" { out.append(" ") }
            else if u.value >= 0x20, !(0x7F...0x9F).contains(u.value) { out.append(u) }
        }
        let t = String(out).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.count > cap ? t + "\n…" : t
    }
}

/// #2096: one row of a corpus list, as the drawer's other lists draw it.
struct XrayRow: View {
    let item: XrayItem
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: item.title).lineLimit(2)
            if !item.detail.isEmpty {
                Text(verbatim: item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

/// #2096: one chapter's entries, read when pushed.
/// #2537: a prompt folded into a running turn shows `Answered together with "<title>"` (a link to that prompt when it is
/// among the chapters read) and the shared response, not its own mid-turn replies. `answered` comes with the row (full read, or
/// a light row that carries dch's `response_from`); the chapter itself is read as before, with no second read.
struct XrayChapterView: View {
    let name: String
    let anchor: String
    let title: String
    let transport: SessionTransport
    var answered: XrayCorpus.Answered? = nil
    @State private var entries: [XrayCorpus.Entry]?
    @State private var failed = false

    var body: some View {
        List {
            if failed {
                Text("Could not load this chapter.").foregroundStyle(.secondary)
            } else if let entries {
                if let a = answered {
                    Section {
                        if let h = a.holder {
                            NavigationLink(a.line) {
                                XrayChapterView(name: name, anchor: h, title: a.holderTitle ?? "Prompt", transport: transport)
                            }
                        } else {
                            Text(verbatim: a.line).foregroundStyle(.secondary)
                        }
                        if let r = a.response {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: "Response").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                Text(verbatim: r).textSelection(.enabled)
                            }
                        }
                    }
                }
                ForEach(Array(XrayCorpus.shown(entries, answered).enumerated()), id: \.offset) { _, e in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: e.who).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text(verbatim: e.text).font(e.mono ? .caption.monospaced() : .body).textSelection(.enabled)
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(Text(verbatim: title))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            entries = await XrayCorpus.loadChapter(name: name, anchor: anchor, over: transport)
            failed = entries == nil
        }
    }
}

/// #2096: one ref's definitions and mentions (default scope), read when pushed.
struct XrayRefView: View {
    let name: String
    let ref: XrayItem
    let transport: SessionTransport
    @State private var got: (definitions: [XrayItem], mentions: [XrayItem])?
    @State private var failed = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        List {
            if let url = ref.url {
                Button("Open link") { openURL(url) }
            }
            if failed {
                Text("Could not load this ref.").foregroundStyle(.secondary)
            } else if let got {
                if !got.definitions.isEmpty {
                    Section("Definitions") { ForEach(Array(got.definitions.enumerated()), id: \.offset) { XrayRow(item: $1) } }
                }
                Section("Mentions") {
                    if got.mentions.isEmpty { Text("No mentions found.").foregroundStyle(.secondary) }
                    ForEach(Array(got.mentions.enumerated()), id: \.offset) { XrayRow(item: $1) }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(Text(verbatim: ref.title))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard let key = ref.key else { failed = true; return }
            got = await XrayCorpus.loadRef(name: name, ref: key, over: transport)
            failed = got == nil
        }
    }
}

/// #2126: one field of a detail view. Side by side when the value fits whole on one line,
/// else the label above and the value below at full width, wrapping without a line limit.
struct XrayFieldRow: View {
    let field: XrayInfo.Field

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: field.label).foregroundStyle(.secondary)
                Spacer(minLength: 16)
                Text(verbatim: field.value).lineLimit(1).fixedSize().textSelection(.enabled)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: field.label).font(.subheadline).foregroundStyle(.secondary)
                Text(verbatim: field.value)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
    }
}

/// #2119: a Tasks, Memory or Schedules row's details: its title, fields and full text, with
/// its chapter in the transcript and its link.
struct XrayDetailView: View {
    let name: String
    let item: XrayItem
    let transport: SessionTransport?
    /// #2540: the chapter's answered facts when its prompts row was already read (never a read to find out).
    var answered: XrayCorpus.Answered? = nil
    @Environment(\.openURL) private var openURL

    /// #2123: the title is hidden when the body starts with it (a long schedule prompt), so the
    /// text shows once. Compared as the title was made: `plain` turns the body's newlines to spaces.
    static func showsTitle(_ item: XrayItem) -> Bool {
        guard let body = item.info?.body else { return true }
        return !SessionMeta.plain(body).hasPrefix(item.title)
    }

    var body: some View {
        List {
            if Self.showsTitle(item) { Section { Text(verbatim: item.title).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) } }
            if let fields = item.info?.fields, !fields.isEmpty {
                Section {
                    ForEach(fields, id: \.self) { f in
                        XrayFieldRow(field: f)
                    }
                }
            }
            if let body = item.info?.body {
                Section { Text(verbatim: body).font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
            }
            if let transport, let chapter = item.info?.chapter {
                NavigationLink("Open in transcript") {
                    XrayChapterView(name: name, anchor: chapter, title: item.title, transport: transport, answered: answered)
                }
            }
            if let url = item.url {
                Button("Open link") { openURL(url) }
            }
        }
        .navigationTitle(Text(verbatim: String(item.title.prefix(40))))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// #2178: the answer field of a question (row or detail view): edit, Send… (confirmed by the
/// owner's dialog), the sending spinner and the result; says why Send… is off for control characters.
struct XrayAnswerEditor: View {
    @Binding var answer: XrayAnswer?
    var cancelled: () -> Void = {}   // #2298: the drawer clears its answer line (the next action)

    var body: some View {
        if let a = answer {
            switch a.phase {
            case .editing, .confirming:
                TextField("Answer", text: Binding(get: { answer?.text ?? "" }, set: { answer?.text = $0 }), axis: .vertical)
                    .lineLimit(1...6)
                if a.hasControl {
                    Text("Remove control characters").font(.footnote).foregroundStyle(.red)
                }
                HStack {
                    Button("Cancel", role: .cancel) { answer = nil; cancelled() }
                    Spacer()
                    Button("Send…") { answer?.review() }.disabled(!a.sendable)
                }
                .buttonStyle(.borderless)
            case .sending:
                ProgressView()
            case .done(let ok, let text):
                Text(verbatim: text).foregroundStyle(ok ? Color.secondary : Color.red)
            }
        }
    }
}

/// #2178: a question's details: title, fields, text, suggested answers (the recommended first) and,
/// while open with a transport, the answer field; a suggestion fills it, Send… still asks first.
struct XrayQuestionView: View {
    let name: String
    let item: XrayItem
    let transport: SessionTransport?
    let reload: () async -> Void
    @State private var answer: XrayAnswer?
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var typeSize

    private var confirming: Binding<Bool> {
        Binding(get: { answer?.phase == .confirming },
                set: { if !$0, answer?.phase == .confirming { answer?.phase = .editing } })
    }

    private func send() {
        guard let transport, let a = answer else { return }
        answer?.phase = .sending
        Task {
            // #2298: the Mac's sessions now, for the asker check (none listed: the drawer's own session is told)
            let live = Set(((try? await transport.listSessions()) ?? []).map(\.name))
            guard let argv = a.argv(name: name, live: live) else { return }
            let r = await XrayLists.answer(argv, over: transport)
            answer?.phase = .done(ok: r.ok, text: r.text)   // #2298: the drawer's words; the card stays open, so in the card
            UIAccessibility.post(notification: .announcement, argument: r.text)
            if r.reread { await reload() }   // #2298: also after exit 5, as the Mac
        }
    }

    private func fill(_ text: String) {
        guard let qid = item.key else { return }
        switch answer?.phase {
        case .sending, .confirming: return
        default: answer = XrayAnswer(qid: qid, text: text, asker: item.asker)
        }
    }

    var body: some View {
        let info = item.info
        let canAnswer = item.open && item.key != nil && transport != nil
        List {
            Section { Text(verbatim: item.title).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
            if let fields = info?.fields, !fields.isEmpty {
                Section { ForEach(fields, id: \.self) { XrayFieldRow(field: $0) } }
            }
            if let body = info?.body {
                Section { Text(verbatim: body).font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
            }
            if let s = info?.suggestions, !s.isEmpty {
                Section("Suggested answers") {
                    ForEach(s, id: \.self) { sug in
                        // #2178: at accessibility sizes stack the caption under the text; side-by-side squeezes the option.
                        let row = (typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline))) {
                            Text(verbatim: sug.text).frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                            if sug.recommended { Text("Recommended").font(.caption.weight(.semibold)).foregroundStyle(.green) }
                        }
                        let label = sug.recommended ? "Recommended: \(sug.text)" : sug.text
                        if canAnswer {
                            Button { fill(sug.text) } label: { row }.buttonStyle(.plain).accessibilityLabel(label)
                        } else {
                            row.accessibilityElement(children: .combine).accessibilityLabel(label)
                        }
                    }
                }
            }
            if canAnswer, let qid = item.key {
                Section {
                    if answer != nil {
                        XrayAnswerEditor(answer: $answer)
                    } else {
                        Button("Answer") { answer = XrayAnswer(qid: qid, asker: item.asker) }
                    }
                }
            }
            if let url = item.url { Button("Open link") { openURL(url) } }
        }
        .navigationTitle(Text(verbatim: String(item.title.prefix(40))))
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Send this answer to \(name)?", isPresented: confirming, titleVisibility: .visible) {
            if answer?.phase == .confirming { Button("Send") { send() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: answer?.text ?? "")
        }
    }
}
