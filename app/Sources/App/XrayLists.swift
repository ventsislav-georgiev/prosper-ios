import Foundation
import SwiftUI
import OSLog

/// #2083: one row of an X-ray list: its text and a secondary detail, both plain and capped.
struct XrayItem: Hashable {
    let title: String
    let detail: String
    /// #2096: what a tap reads: a chapter's anchor (Prompts, Search) or a ref's `--ref` argument (Refs).
    var key: String? = nil
    /// #2096: an https link a Refs row can open. #2119: a Task row's too.
    var url: URL? = nil
    /// #2119: what a Tasks, Memory or Schedules row's detail view shows.
    var info: XrayInfo? = nil
    /// #2134: a question still open or a schedule still active (the bar counts these); true for the rest.
    var open = true
    /// #2242: a task's status as dch sends it (pending, active, done, dropped), for its group; nil off Tasks.
    var status: String? = nil
    /// #2242: the Tasks list's name, its header's `title` (a tasks_command's "<name> ledger"), on each task row.
    var list: String? = nil
    /// #2255: a question's `updated ?? created`, to sort "Answered" newest first; nil off Questions.
    var sortDate: Date? = nil
    /// #2259: the row's dch `id`, for list identity (an open card stays on its item across a refresh).
    var rowID: String? = nil
    /// #2298: a question's `asker` as dch sends it, to pick the session `--notify` tells; compared only.
    var asker: String? = nil
    /// #2537: a Prompts row of the full read whose prompt was folded into a running turn (dch `response_from`).
    var answered: XrayCorpus.Answered? = nil

    /// #2259: a row keeps its identity across a refresh, so an open card stays on its item (R4).
    /// `rowID ?? key`, else its position; a repeated id gets "#<offset>" appended so each is unique.
    static func ids(_ items: [XrayItem]) -> [String] {
        var seen = Set<String>()
        return items.enumerated().map { i, item in
            var id = item.rowID ?? item.key ?? "#\(i)"
            if !seen.insert(id).inserted { id += "#\(i)"; seen.insert(id) }
            return id
        }
    }

    /// #2179: Schedules lists only the pending rows (fired, deleted, expired, ended ones are dropped); other tabs as sent.
    static func shown(_ tab: XrayTab, _ items: [XrayItem]) -> [XrayItem] { tab == .schedules ? items.filter(\.open) : items }

    /// #2242: one group of a list tab. `title` nil: no header, its rows always shown. `folds`: the
    /// header is a disclosure, open at first when `defaultOpen` (Questions' "Open" header never folds).
    struct Group: Equatable {
        let title: String?
        let count: Int
        let defaultOpen: Bool
        let folds: Bool
        let items: [XrayItem]
    }

    /// #2242 (the Mac's #2227/#2230/#2232/#2240): Questions: "Open", then "Answered" (folded);
    /// Tasks: "In progress" (open), "Pending", "Done", "Dropped" (folded), by dch's status, any other
    /// word in Pending as dch's README says. Empty groups go. A lone group whose count is the tab's
    /// (open questions; all tasks) has no header. Other tabs: one headerless group.
    static func groups(_ tab: XrayTab, _ items: [XrayItem]) -> [Group] {
        let rows = shown(tab, items)
        let parts: [(String, Bool, Bool, [XrayItem])]
        let tabCount: Int
        switch tab {
        case .questions:
            let open = rows.filter(\.open)
            // #2255 (the Mac's questionGroups): Answered = done/completed, newest first, undated last in order;
            // Dropped = dropped/deleted, plain header, only when any.
            // Every closed question that is not dropped is Answered, so no status word ever loses a row.
            let dropped: Set<String> = ["dropped", "deleted"]
            let answered = rows.filter { !$0.open && !dropped.contains($0.status ?? "") }
            let dated = answered.filter { $0.sortDate != nil }.sorted { $0.sortDate! > $1.sortDate! }
            parts = [("Open", true, false, open), ("Answered", false, true, dated + answered.filter { $0.sortDate == nil }),
                     ("Dropped", false, false, rows.filter { !$0.open && dropped.contains($0.status ?? "") })]
            tabCount = open.count
        case .tasks:
            func of(_ words: Set<String>) -> [XrayItem] { rows.filter { words.contains($0.status ?? "") } }
            let known: Set<String> = ["active", "in_progress", "done", "completed", "dropped", "deleted"]
            parts = [("In progress", true, true, of(["active", "in_progress"])),
                     ("Pending", false, true, rows.filter { !known.contains($0.status ?? "") }),
                     ("Done", false, true, of(["done", "completed"])), ("Dropped", false, true, of(["dropped", "deleted"]))]
            tabCount = rows.count
        default:
            return rows.isEmpty ? [] : [Group(title: nil, count: rows.count, defaultOpen: true, folds: false, items: rows)]
        }
        let full = parts.filter { !$0.3.isEmpty }
        if full.count == 1, full[0].3.count == tabCount {
            return [Group(title: nil, count: tabCount, defaultOpen: true, folds: false, items: full[0].3)]
        }
        return full.map { Group(title: $0.0, count: $0.3.count, defaultOpen: $0.1, folds: $0.2, items: $0.3) }
    }

    /// #2253 (the Mac's OQ-222 filter): the typed filter, trimmed; nil when there is none.
    static func filterText(_ filter: String) -> String? {
        let t = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// #2253: a row matches when its title or detail holds the filter, case-insensitive; every row without one.
    static func matches(_ item: XrayItem, _ filter: String) -> Bool {
        guard let f = filterText(filter) else { return true }
        return item.title.localizedCaseInsensitiveContains(f) || item.detail.localizedCaseInsensitiveContains(f)
    }

    /// #2253: the groups while a filter is typed: only matching rows, a group without any hidden, a
    /// folding group open (a tap can still shut it), its count the matches. The headers stay as without
    /// the filter, so a lone headerless group stays headerless and always shown. No filter: as given.
    static func filtered(_ groups: [Group], _ filter: String) -> [Group] {
        guard filterText(filter) != nil else { return groups }
        return groups.compactMap { g in
            let rows = g.items.filter { matches($0, filter) }
            return rows.isEmpty ? nil : Group(title: g.title, count: rows.count, defaultOpen: true, folds: g.folds, items: rows)
        }
    }

    /// #2253: the list footer while a filter is typed, "<shown> of <total>"; nil without a filter or without rows (#2257).
    static func filterFooter(_ filter: String, shown: Int, total: Int) -> String? {
        filterText(filter) == nil || total == 0 ? nil : "\(SessionMeta.count(shown)) of \(SessionMeta.count(total))"
    }

    /// #2242 (#2227): a Tasks header title "<name> ledger" reads as a "Ledger" label and the name;
    /// any other title is the label alone; nil without one.
    static func heading(_ title: String?) -> (label: String, name: String?)? {
        guard let t = title?.trimmingCharacters(in: .whitespaces), !t.isEmpty else { return nil }
        if t.lowercased().hasSuffix(" ledger") {
            let name = t.dropLast(7).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { return ("Ledger", name) }
        }
        return (t, nil)
    }
}

/// #2119: one row's details: labelled fields (no empty ones), a full text, and the chapter it
/// was made in, to open in the transcript.
struct XrayInfo: Hashable {
    struct Field: Hashable { let label: String; let value: String }
    var fields: [Field] = []
    var body: String? = nil
    var chapter: String? = nil
    /// #2178: a question's suggested answers and the one dch recommends.
    var options: [String] = []
    var recommended: String? = nil

    struct Suggestion: Hashable { let text: String; let recommended: Bool }

    /// #2178: the suggested answers, the recommended first. A recommendation equal to an option
    /// (trimmed) moves that option up; any other shows as its own first row.
    static func suggestions(options: [String], recommended: String?) -> [Suggestion] {
        func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let r = recommended.map(trim), !r.isEmpty else { return options.map { Suggestion(text: $0, recommended: false) } }
        let first = options.first { trim($0) == r } ?? r
        return [Suggestion(text: first, recommended: true)] + options.filter { trim($0) != r }.map { Suggestion(text: $0, recommended: false) }
    }
    var suggestions: [Suggestion] { Self.suggestions(options: options, recommended: recommended) }
}

/// #2083: the drawer's tabs, in their order. Pull requests come from the list's meta; the rest
/// are one-shot `dch --xray <name> --<kind> --json` reads over the host's ctl op.
enum XrayTab: Int, CaseIterable, Hashable {
    case prs, agents, shells, prompts, tasks, questions, memory, schedules, refs, search   // #2096: the order shown

    /// #2253: the list tabs with a filter field (PRs, Prompts, Refs and Search have none; Search has its own field).
    var filters: Bool { [.agents, .shells, .tasks, .questions, .memory, .schedules].contains(self) }

    var title: String {
        switch self {
        case .prs: "Pull requests"
        case .agents: "Agents"
        case .shells: "Shells"
        case .tasks: "Tasks"
        case .questions: "Questions"
        case .memory: "Memory"
        case .schedules: "Schedules"
        case .prompts: "Prompts"
        case .refs: "Refs"
        case .search: "Search"
        }
    }

    /// #2134: the context bar's button for this tab, as the Mac draws it: glyph (nil: the robot), ink,
    /// its count's noun (one, many; "No <many>" is the empty tab's line too) and hint. One table: a
    /// change is one edit here.
    var bar: (symbol: String?, ink: Color, one: String, many: String, hint: String)? {
        switch self {
        case .agents: (nil, SessionRow.agentsPurple, "agent", "agents", "Show subagents")
        case .shells: ("terminal", .primary, "running shell", "running shells", "Show shells")
        case .prs: ("arrow.triangle.pull", .blue, "open pull request", "open pull requests", "Show pull requests")
        case .questions: ("questionmark.bubble", .orange, "open question", "open questions", "Show questions")
        case .schedules: ("clock", .teal, "pending schedule", "pending schedules", "Show schedules")
        case .prompts, .tasks, .memory, .refs, .search: nil
        }
    }

    /// The picker's short label: five 71 pt segments cut "Pull requests" (#2102).
    var segmentTitle: String { self == .prs ? "PRs" : title }

    /// #2243: the tab's title with its count, as the Mac: "PRs 11", "Questions 16", "Agents 2", "Shells 3";
    /// "<Tab> 0" for a list known empty; the name alone when the count is unknown (nil) or the tab has none.
    static func title(_ tab: XrayTab, count: Int?) -> String {
        guard let n = count, tab.counted else { return tab.segmentTitle }
        return "\(tab.segmentTitle) \(SessionMeta.count(n))"
    }

    /// #2243: VoiceOver's reading of it: "Pull requests, 11 open", "Questions, 16 open", "Agents, 2 running", "Shells, 3".
    static func spoken(_ tab: XrayTab, count: Int?) -> String {
        guard let n = count, tab.counted else { return tab.title }
        let c = SessionMeta.count(n)
        switch tab {
        case .prs, .questions: return "\(tab.title), \(c) open"
        case .agents: return "\(tab.title), \(c) running"
        default: return "\(tab.title), \(c)"
        }
    }

    private var counted: Bool { self == .prs || self == .questions || self == .agents || self == .shells }

    /// #2530 (Mac #2520/#2525): what a tab's count slot holds. known: a number (0 is one); loading: not known yet
    /// (Reading…, or cut rows under "Updating…"), drawn as a quiet "…" in the slot (a segmented control's segment
    /// holds text only); none: no count and none coming (the name alone, as before).
    enum Count: Equatable { case known(Int), loading, none }

    /// #2530: "Questions 2", "Questions …" while loading; the name alone for none or a tab with no count.
    static func title(_ tab: XrayTab, _ c: Count) -> String {
        switch c {
        case .known(let n): title(tab, count: n)
        case .loading: tab.counted ? tab.segmentTitle + " \u{2026}" : tab.segmentTitle
        case .none: tab.segmentTitle
        }
    }

    /// #2530: VoiceOver: "Questions, 2 open"; "Questions, loading" while the loader shows.
    static func spoken(_ tab: XrayTab, _ c: Count) -> String {
        switch c {
        case .known(let n): spoken(tab, count: n)
        case .loading: tab.counted ? tab.title + ", loading" : tab.title
        case .none: tab.title
        }
    }

    /// #2243: n for a list tab from the list it draws (nil: not read yet, failed, unavailable). Questions
    /// count the open ones, Agents the live ones (state running or background; `open` on an agent row),
    /// Shells every row listed. PRs come from the session's meta, not a list.
    static func count(_ tab: XrayTab, items: [XrayItem]?) -> Int? {
        guard let items = items.map({ XrayItem.shown(tab, $0) }) else { return nil }
        switch tab {
        case .questions, .agents: return items.filter(\.open).count
        case .shells: return items.count
        default: return nil
        }
    }

    /// The read's flag and its rows' wrapper key; nil for the PRs and the #2096 corpus tabs.
    var kind: (flag: String, key: String)? {
        switch self {
        case .prs, .agents, .shells, .prompts, .refs, .search: nil
        case .tasks: ("--tasks", "task")
        case .questions: ("--questions", "question")
        case .memory: ("--memory", "memory")
        case .schedules: ("--schedules", "schedule")
        }
    }
}

/// #2134: the three drawers the context bar opens, each with its tabs in order.
enum XrayGroup: Hashable {
    case agents, inbox, xray

    var tabs: [XrayTab] {
        switch self {
        case .agents: [.agents, .shells]
        case .inbox: [.prs, .questions, .schedules]
        case .xray: [.tasks, .memory, .prompts, .search, .refs]   // the operator's priority (#2147)
        }
    }

    /// #2181: every group lists all its tabs, empty or not, so none blinks in or out on a background
    /// update; an empty one says so when picked. X-ray's tabs need a host that offers `xray`.
    func shown(xray: Bool) -> [XrayTab] {
        self == .xray && !xray ? [] : tabs
    }
}

enum XrayLists {
    static let maxRows = 500
    /// #2381 (dch #856): a refreshing Questions answer is read again after these delays; at most as many re-reads.
    static let refreshDelays: [TimeInterval] = [0.5, 1, 3]
    /// #2381: the wait before a re-read (a seam: tests record the delay and return at once). Throws when cancelled.
    static var refreshSleep: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1e9)) }
    private static let log = Logger(subsystem: "eu.illegible.prosper", category: "xray")

    /// #2083: each list read once, in parallel, `each` called as one lands. Nothing is sent unless
    /// the host offered `xray`; a failed read is logged and shows no tab. #2097: only `tabs`
    /// (Prompts reads the corpus, which feeds Refs too).
    static func load(name: String, ops: Set<SessionVerb>, over t: SessionTransport, tabs: Set<XrayTab> = Set(XrayTab.allCases),
                     failed: @escaping @MainActor (XrayTab) -> Void = { _ in },
                     warned: @escaping @MainActor (_ why: String, _ block: [XrayItem]?) -> Void = { _, _ in },
                     settled: @escaping @MainActor (_ tab: XrayTab, _ final: Bool, _ partial: Bool) -> Void = { _, _, _ in },
                     partialRows: (@MainActor (XrayTab, [XrayItem]) -> Void)? = nil,
                     replayed: (@MainActor (XrayTab, [XrayItem], Date?) -> Void)? = nil,
                     staleAnswer: (@MainActor (XrayTab, Date?) -> Void)? = nil,
                     rereads: Bool = true,   // #2383: false takes the first answer (the bar's counts loop)
                     each: @escaping @MainActor (XrayTab, [XrayItem]) -> Void) async {
        guard ops.contains(.ctl), ops.contains(.xray) else { return }
        let shown = await cached(name, t, tabs.contains(.prompts) ? tabs.union([.refs]) : tabs, each, partialRows, replayed)
        // #2184: a cached replay never settles a tab; its read's answer (list or failure) does.
        await read(name: name, over: t, tabs: tabs, failed: { failed($0); settled($0, true, false) }, warned: warned, staleAnswer: staleAnswer, rereads: rereads, each: { shown($0, $1, !$2); settled($0, true, $2) })
    }

    private static func read(name: String, over t: SessionTransport, tabs: Set<XrayTab>,
                             failed: @escaping @MainActor (XrayTab) -> Void = { _ in },
                             warned: @escaping @MainActor (_ why: String, _ block: [XrayItem]?) -> Void = { _, _ in },
                             staleAnswer: (@MainActor (XrayTab, Date?) -> Void)? = nil,
                             rereads: Bool,   // #2383 (QA v1196 n1): no default here; load's is the one
                             each: @escaping @MainActor (XrayTab, [XrayItem], _ partial: Bool) -> Void) async {
        await withTaskGroup(of: [(XrayTab, [XrayItem], Bool, Date??)].self) { g in
            if tabs.contains(.prompts) {
                g.addTask {   // #2096: the corpus object feeds Prompts and Refs
                    // #2158: dch 1.223.0's light reads first (the corpus runs to MBs); an older dch exits 2
                    let limit = ["--json", "--limit", String(maxRows <= 1000 ? maxRows : 50)]
                    async let p = XrayCorpus.read(t, ["--xray", name, "--prompts"] + limit)
                    async let r = XrayCorpus.read(t, ["--xray", name, "--refs"] + limit)
                    // #2187: each header's `partial` (a capped read) goes out with its list
                    if let pd = await p, let rd = await r, let p = XrayCorpus.lightPrompts(pd), let r = XrayCorpus.lightRefs(rd) {
                        return [(.prompts, p, XrayCorpus.partial(pd), nil), (.refs, r, XrayCorpus.partial(rd), nil)]
                    }
                    // #2118: a failed read delivers nothing, so the cached lists stay
                    guard let c = await XrayCorpus.read(t, ["--xray", name, "--json"]).flatMap(XrayCorpus.decode) else {
                        await failed(.prompts); await failed(.refs)   // #2181
                        return []
                    }
                    return [(.prompts, c.chapters, !c.complete, nil), (.refs, c.refs, !c.complete, nil)]   // #2187: `complete` false: cut
                }
            }
            for tab in XrayTab.allCases where tabs.contains(tab) {
                guard let kind = tab.kind else { continue }
                g.addTask {
                    var again = 0, delivered = false   // #2381: re-reads of a refreshing Questions answer so far; rows already handed over
                    while true {
                    do {
                        let r = try await t.ctl(argv: ["--xray", name, kind.flag, "--json"])
                        // #2381: once rows were delivered, a failed re-read or a cancel keeps them and ends the chain (no failed(tab))
                        guard r.exit == 0 else { log.error("xray \(kind.flag, privacy: .public) exit \(r.exit)"); if !delivered { await failed(tab) }; return [] }
                        guard XrayCorpus.hasHeader(r.stdout) else { log.error("xray \(kind.flag, privacy: .public) no header"); if !delivered { await failed(tab) }; return [] }   // #2259
                        // #2268: dch's "tasks_command:" warn is a failed read, never a list; the command's cut-short rows go as partial
                        if tab == .tasks, let w = XrayCorpus.commandWarn(r.stdout) {
                            log.error("xray --tasks tasks_command failed")
                            await warned(w.why, nil)
                            let cut = w.command ? decode(tab, r.stdout) : []
                            if cut.isEmpty { await failed(tab); return [] }
                            return [(tab, cut, true, nil)]
                        }
                        let rows = decode(tab, r.stdout), partial = XrayCorpus.partial(r.stdout)
                        let stale = tab == .questions ? XrayCorpus.stale(r.stdout) : nil
                        // #2381 (dch #856): a whole refreshing answer shows at once (its age line), then is read again after
                        // 0.5 s, 1 s, 3 s (each after the previous answer), at most 3, none after one without refreshing.
                        // The sleep throws when the drawer's task is cancelled (hide, leaving the list): no re-read.
                        if tab == .questions, rereads, !partial, again < refreshDelays.count, XrayCorpus.refreshing(r.stdout) {
                            delivered = true
                            await each(tab, rows, partial)
                            if let stale { await staleAnswer?(tab, stale) }
                            try await refreshSleep(refreshDelays[again])
                            again += 1
                            continue
                        }
                        return [(tab, rows, partial, stale)]
                    } catch {
                        log.error("xray \(kind.flag, privacy: .public) failed: \(error, privacy: .public)")
                        if !delivered { await failed(tab) }
                        return []
                    }
                    }
                }
            }
            for await got in g { for (tab, items, partial, stale) in got {
                await each(tab, items, partial)
                if let stale, !partial { await staleAnswer?(tab, stale) }   // #2262: after `each`, which clears a stop
            } }
        }
    }

    /// #2083: the rows of one read's JSON lines, `{"<key>":{…}}` each (README "X-ray queries");
    /// the header, the done line and any line that isn't a row with a title are skipped.
    static func decode(_ tab: XrayTab, _ stdout: Data) -> [XrayItem] {
        guard let key = tab.kind?.key else { return [] }
        var out: [XrayItem] = []
        for line in stdout.split(separator: UInt8(ascii: "\n")) where out.count < maxRows {
            guard let o = ((try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any])?[key] as? [String: Any],
                  let item = item(tab, o) else { continue }
            out.append(item)
        }
        // #2242: the header's `title` names the Tasks list; each row carries it.
        if tab == .tasks, let first = stdout.split(separator: UInt8(ascii: "\n")).first,
           let h = (try? JSONSerialization.jsonObject(with: Data(first))) as? [String: Any], h["schema"] != nil,
           let title = h["title"] as? String {
            for i in out.indices { out[i].list = SessionMeta.plain(title) }
        }
        return out
    }

    /// One row object as its tab shows it; nil without a title. A question's `key` is its qid (#2097).
    static func item(_ tab: XrayTab, _ o: [String: Any], now: Date = Date()) -> XrayItem? {
        func s(_ k: String) -> String? { (o[k] as? String).map(SessionMeta.plain).flatMap { $0.isEmpty ? nil : $0 } }
        let (title, detail): (String?, [String?]) = switch tab {
        case .tasks: (s("title"), [s("label") ?? s("status"), s("note")])
        case .questions: (s("title"), [s("id"), s("label") ?? s("status")])
        case .memory: (s("title"), [s("kind"), s("note") ?? s("path")])
        case .schedules: (s("prompt") ?? s("human") ?? s("id"), [s("human") ?? s("cron"), s("status")])
        case .prs, .agents, .shells, .prompts, .refs, .search: (nil, [])
        }
        guard let title else { return nil }
        // #2134: README "X-ray queries": a question is open until done or dropped; a schedule counts
        // while pending (fired, deleted, expired and ended ones are over).
        let status = o["status"] as? String
        let open = switch tab {
        case .questions: !["done", "dropped", "completed", "deleted"].contains(status ?? "")
        // #2181: a pending schedule past its `expires` is over, whatever its status says.
        case .schedules: status == "pending" && !((o["expires"] as? String).flatMap(Self.iso.date(from:)).map { $0 <= now } ?? false)
        default: true
        }
        return XrayItem(title: title, detail: detail.compactMap { $0 }.joined(separator: " · "),
                        key: tab == .questions ? o["id"] as? String : nil,
                        url: s("url").flatMap { $0.hasPrefix("https://") ? URL(string: $0) : nil },
                        info: info(tab, o, title: title), open: open, status: tab == .tasks || tab == .questions ? status : nil,
                        sortDate: tab == .questions ? (s("updated") ?? s("created")).flatMap(Self.iso.date(from:)) : nil,
                        rowID: o["id"] as? String, asker: tab == .questions ? o["asker"] as? String : nil)
    }

    /// #2134: the bar's count of open questions or pending schedules; nil when the list wasn't read.
    static func openCount(_ items: [XrayItem]?) -> Int? { items.map { $0.filter(\.open).count } }

    /// #2119: the detail view's fields, in the order shown; nil for Questions and the corpus tabs.
    static func info(_ tab: XrayTab, _ o: [String: Any], title: String) -> XrayInfo? {
        func s(_ k: String) -> String? { (o[k] as? String).map(SessionMeta.plain).flatMap { $0.isEmpty ? nil : $0 } }
        func date(_ k: String) -> String? {
            s(k).map { v in Self.iso.date(from: v).map { $0.formatted(date: .abbreviated, time: .shortened) } ?? v }
        }
        let pairs: [(String, String?)]
        var body: String?
        var options: [String] = []
        var recommended: String?
        switch tab {
        case .tasks, .questions:
            // dch 1.211.0: the whole description (up to 16 KB; "cut" when longer). The note is its
            // first line, so it shows only without a body. An older dch sends no description.
            if let d = o["description"] as? String, !d.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {   // whitespace only: no body
                let b = XrayCorpus.block(d, cap: 16_384)
                body = SessionMeta.isTrue(o["cut"]) ? b + "\n…" : b
            }
            if tab == .questions {
                // #2178: an answered question's note is its ruling.
                let answered = ["done", "dropped", "completed", "deleted"].contains(o["status"] as? String ?? "")
                pairs = [("ID", s("id")), ("Status", s("label") ?? s("status")), ("Asked by", s("asker")), ("Asked", date("created")),
                         ("Answered", answered ? date("updated") : nil),
                         (answered ? "Ruling" : "Note", answered || body == nil ? s("note") : nil)]
                options = (o["options"] as? [Any])?.compactMap { ($0 as? String).map { SessionMeta.plain($0).trimmingCharacters(in: .whitespaces) } }.filter { !$0.isEmpty } ?? []
                recommended = s("recommended")
                break
            }
            let blocked = (o["blocked_by"] as? [Any])?.compactMap { $0 as? String }.map(SessionMeta.plain).filter { !$0.isEmpty }
            pairs = [("ID", s("id")), ("Status", s("label") ?? s("status")), ("Note", body == nil ? s("note") : nil),
                     ("Blocked by", blocked.flatMap { $0.isEmpty ? nil : $0.joined(separator: ", ") }),
                     ("Created", date("created")), ("Updated", date("updated"))]
        case .memory:
            pairs = [("Kind", s("kind")), ("Scope", s("scope")), ("Note", s("note")), ("Path", s("path")), ("Updated", date("updated"))]
            body = (o["body"] as? String).map { XrayCorpus.block($0) }
        case .schedules:
            // #2252: dch's jitter_s: the seconds `next` sits after the plain cron time.
            var when = s("human") ?? s("cron")
            if let j = o["jitter_s"] as? Int, j >= 60, let w = when {
                let m = Int((Double(j) / 60).rounded())
                when = w + " · runs about " + (m >= 90 ? "\(m / 60) h" + (m % 60 > 0 ? " \(m % 60) min" : "") : "\(m) min") + " later"
            }
            pairs = [("Status", s("status")), ("Schedule", when), ("Next run", date("next")),
                     ("Last run", date("last_fired")), ("Expires", date("expires")),
                     ("Fires", (o["fires"] as? Int).map { SessionMeta.count($0) }), ("Created", date("created"))]
            // The title holds the first 200 characters: a longer prompt shows whole.
            // #2252: "cut" marks a prompt past dch's cap; it keeps its body and ends with "…".
            let cut = SessionMeta.isTrue(o["cut"])
            // #2252 QA: dch sends up to 8 KiB, so the corpus' 4000 cap would cut a whole prompt; one "…" at most.
            body = (o["prompt"] as? String).map { XrayCorpus.block($0, cap: 16_384) }.flatMap { $0 == title && !cut ? nil : $0 }
                .map { cut && !$0.hasSuffix("\n…") ? $0 + "\n…" : $0 }
        case .prs, .agents, .shells, .prompts, .refs, .search:
            return nil
        }
        return XrayInfo(fields: pairs.compactMap { l, v in v.map { XrayInfo.Field(label: l, value: $0) } },
                        body: body.flatMap { $0.isEmpty ? nil : $0 },
                        chapter: (o["chapter"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                        options: options, recommended: recommended)
    }

    static let iso = ISO8601DateFormatter()

    // MARK: - Live (#2097)

    static let followed: [XrayTab] = [.tasks, .memory, .schedules]

    /// #2097: while the drawer is open: the corpus and Questions read once, Tasks, Memory and
    /// Schedules kept live over `--xray <n> --json --follow …` (README "Tasks and Memory in the
    /// stream"). #2118: their one-shot reads run alongside, so they show before the snapshot ends
    /// and stand in when the follow is refused; once the follow delivered a tab, a late one-shot
    /// result for it is dropped. Cancelling this task ends the follow (0x34).
    /// #2184: `settled` tells when a tab's list is final for this opening: Prompts, Refs and Questions
    /// at their read's answer (list or failure); Tasks, Memory and Schedules at the follow's block (README:
    /// every requested block comes whole, header to `done`, after every snapshot, `source: "none"` when
    /// the session has no corpus), or at their one-shot answer once the follow ended, failed or was
    /// refused (a dch before the stream exits 2).
    /// #2187: dch's `partial` (#783): a block or read whose header says `partial: true` delivers its rows
    /// but doesn't settle (`settled(tab, false, true)`); a later whole block does, and a partial block
    /// after a settled one un-settles. Once the follow is over a still-partial tab is final but cut
    /// (`settled(tab, true, true)`). No `partial` key (an older dch): whole.
    /// #2259: given `partialRows`, a partial list goes there, not to `each` (see `cached`).
    /// #2259: `ended` gets the followed tabs when the follow throws or ends while not cancelled
    /// (the drawer still open): their reads are over for good.
    /// #2268: `warned` gets a Tasks read whose tasks_command failed (dch's warn): a one-shot's (`block` nil; its cut-short
    /// command rows go as partial, else it fails) or a follow block's (its cut-short command rows, [] for none; the follow
    /// re-runs the command, so it lands at once). Such a block is never delivered as a list; the same one again counts once.
    static func live(name: String, ops: Set<SessionVerb>, over t: SessionTransport,
                     failed: @escaping @MainActor (XrayTab) -> Void = { _ in },
                     warned: @escaping @MainActor (_ why: String, _ block: [XrayItem]?) -> Void = { _, _ in },
                     settled: @escaping @MainActor (_ tab: XrayTab, _ final: Bool, _ partial: Bool) -> Void = { _, _, _ in },
                     partialRows: (@MainActor (XrayTab, [XrayItem]) -> Void)? = nil,
                     replayed: (@MainActor (XrayTab, [XrayItem], Date?) -> Void)? = nil,
                     ended: @escaping @MainActor (Set<XrayTab>) -> Void = { _ in },
                     staleAnswer: (@MainActor (XrayTab, Date?) -> Void)? = nil,
                     each: @escaping @MainActor (XrayTab, [XrayItem]) -> Void) async {
        guard ops.contains(.ctl), ops.contains(.xray) else { return }
        let each = await cached(name, t, Set(XrayTab.allCases), each, partialRows, replayed)
        let s = Followed()
        async let once: Void = read(name: name, over: t, tabs: Set(followed + [.prompts, .questions]),
                                    failed: { tab in
            guard !s.tabs.contains(tab) else { return }
            failed(tab)
            if s.answered(tab, partial: false) { settled(tab, true, false) }
        }, warned: { why, block in if !s.tabs.contains(.tasks) { warned(why, block) } },
           staleAnswer: staleAnswer, rereads: true) { tab, items, partial in   // #2383: the drawer keeps the chain
            guard !s.tabs.contains(tab) else { return }
            each(tab, items, !partial)
            if s.answered(tab, partial: partial) { settled(tab, true, partial) }
        }
        var f = XrayFollow()
        var failedBlock: (why: String, rows: [XrayItem])?   // #2268: the last warned Tasks block
        do {
            for try await chunk in t.ctlStream(argv: ["--xray", name, "--json", "--follow", "--tasks", "--memory", "--schedules"]) {
                for tab in f.feed(chunk) {
                    let items = f.items(tab)
                    if tab == .tasks, let w = f.commandWarn(tab) {   // #2268
                        let cut = w.command ? items : []
                        if let b = failedBlock, b == (w.why, cut) { continue }
                        failedBlock = (w.why, cut)
                        await MainActor.run { s.tabs.insert(tab); warned(w.why, cut) }
                        continue
                    }
                    if tab == .tasks { failedBlock = nil }
                    let partial = f.isPartial(tab)
                    await MainActor.run { s.tabs.insert(tab); each(tab, items, !partial); settled(tab, !partial, partial) }
                }
            }
        } catch {
            log.error("xray follow failed: \(error, privacy: .public)")
        }
        // #2184: the follow is over: a followed tab it never delivered rests on its one-shot answer.
        let done = f
        await MainActor.run {
            s.ended = true
            for tab in followed {
                if s.tabs.contains(tab) { if done.isPartial(tab) { settled(tab, true, true) } }   // #2187: final but cut
                else if let p = s.once[tab] { settled(tab, true, p) }
            }
        }
        if !Task.isCancelled { await ended(Set(followed)) }   // #2259: the follow is over for good
        await once
    }

    /// #2118: the tabs the follow has delivered (main actor, like `each`). #2184: and the ones a
    /// one-shot read answered, and whether the follow is over.
    @MainActor private final class Followed {
        var tabs = Set<XrayTab>()
        var once: [XrayTab: Bool] = [:]   // #2187: and whether that answer was partial
        var ended = false
        nonisolated init() {}

        /// #2184: notes a one-shot answer; true when it settles the tab (the follow doesn't carry it or is over).
        func answered(_ tab: XrayTab, partial: Bool) -> Bool {
            once[tab] = partial
            return !XrayLists.followed.contains(tab) || ended
        }
    }

    /// #2259: a drawer's lists as shown. A whole list (cache, a complete read or block) replaces the
    /// shown one in one step; partial rows are held apart while a whole list shows, else shown at once,
    /// cut (#2530). A tab not final keeps its list under "Updating…".
    struct Shown: Equatable {
        private(set) var lists: [XrayTab: [XrayItem]] = [:]
        private(set) var settled = Set<XrayTab>()   // #2184: final for this opening
        private(set) var cut = Set<XrayTab>()   // #2187: the shown list may miss rows
        private var held: [XrayTab: [XrayItem]] = [:]
        private var landed: [XrayTab: Date?] = [:]   // #2259: when each shown whole list landed (nil: unknown)
        private var stopped = Set<XrayTab>()   // #2259: tabs whose reads ended for good this opening
        private(set) var why: String?   // #2268: the last failed tasks_command's warn ("Tasks unavailable" says it)

        /// #2262: the shown whole list is dch's kept older answer (a failed run), landed `landed` ago (nil: unknown).
        mutating func markStale(_ tab: XrayTab, landed: Date?) { self.landed[tab] = .some(landed); stopped.insert(tab) }

        /// #2530 (Mac #2525, operator 2026-12-10: "do it for all consistently, show cached and updating dynamically"):
        /// a partial answer with rows shows at once, cut ("Updating…", no count), on a tab that shows no whole list,
        /// its read over or not. Over a whole list it is held (R2); an empty one never replaces shown rows.
        mutating func got(_ tab: XrayTab, _ items: [XrayItem], whole: Bool, now: Date = Date()) {
            if whole { replay(tab, items, landed: now); stopped.remove(tab); if tab == .tasks { why = nil }; return }
            if lists[tab] != nil && !cut.contains(tab) { held[tab] = items; return }   // a whole list stays (R2)
            if items.isEmpty {   // no empty frame: cut rows stay; with none, "<Tab> incomplete" once it ends
                if lists[tab]?.isEmpty ?? true { held[tab] = items }
                return
            }
            lists[tab] = items; held[tab] = nil; cut.insert(tab)
        }

        /// #2259: a cached whole list, landed when it was cached; it doesn't end a stop (it is no answer).
        mutating func replay(_ tab: XrayTab, _ items: [XrayItem], landed: Date?) {
            lists[tab] = items; held[tab] = nil; cut.remove(tab); self.landed[tab] = .some(landed)
        }

        /// #2259: the tab's reads ended for good (a terminal failure, or the follow ended) while the drawer is open.
        mutating func stop(_ tab: XrayTab) { stopped.insert(tab) }

        /// #2259: a stopped tab's kept list: `.some(when it landed)` (inner nil: unknown); nil while reads go on or with no list.
        func stale(_ tab: XrayTab) -> Date?? {
            guard stopped.contains(tab), lists[tab] != nil, !cut.contains(tab) else { return nil }   // #2273 QA: cut rows get "Not all shown", no age
            return .some(landed[tab] ?? nil)
        }

        /// #2268: a Tasks read whose tasks_command failed: never shown as a list. A one-shot's (`block` nil) only notes
        /// `why`; its read settles it. A follow block lands at once: a shown whole list stays and drops "Updating…" (R3);
        /// with none, its cut-short command rows show under "Updating…" (cut once the follow ends), else "Tasks unavailable".
        mutating func tasksFailed(why: String, block rows: [XrayItem]?) {
            self.why = why
            guard let rows else { return }
            held[.tasks] = rows.isEmpty ? nil : rows
            settle(.tasks, final: true, partial: !rows.isEmpty)
            if !rows.isEmpty, cut.contains(.tasks) { settled.remove(.tasks) }
        }

        mutating func settle(_ tab: XrayTab, final: Bool, partial: Bool) {
            guard final else { settled.remove(tab); return }
            settled.insert(tab)
            let rows = held.removeValue(forKey: tab)
            guard partial, lists[tab] == nil || cut.contains(tab) else {   // a whole list stays (R3)
                // #2259: a one-shot tab (read once per opening) ending partial over it: nothing newer comes.
                if partial, !XrayLists.followed.contains(tab) { stopped.insert(tab) }
                return
            }
            if let rows { lists[tab] = rows }
            cut.insert(tab)
        }
    }

    // MARK: - Agents and Shells (#2082)

    /// #2082: while the drawer is open, the session's subagents and shells from `--ls-json`
    /// (README `--ls-json` row: `shells`, `subagents`), read at once and every `every` seconds
    /// until cancelled. Only over ctl; a failed read keeps the lists shown.
    static func sessionLists(name: String, ops: Set<SessionVerb>, over t: SessionTransport, every: TimeInterval = 5,
                             failed: @escaping @MainActor () -> Void = {},
                             settled: @escaping @MainActor () -> Void = {},
                             each: @escaping @MainActor (XrayTab, [XrayItem]) -> Void) async {
        guard ops.contains(.ctl) else { return }
        let each = await cached(name, t, [.agents, .shells], each)
        var ok = false   // #2175: `failed` only until a read succeeds; then the last good lists stay
        var told = false   // #2184: the first answer (list or failure) settles both tabs; the cache doesn't
        while !Task.isCancelled {
            if let d = await XrayCorpus.read(t, ["--ls-json"]), let got = sessionLists(d, name: name) {
                ok = true
                await each(.agents, got.agents, true)
                await each(.shells, got.shells, true)
            } else if !ok {
                await failed()
            }
            if !told, !Task.isCancelled { told = true; await settled() }
            try? await Task.sleep(nanoseconds: UInt64(every * 1e9))
        }
    }

    /// The `--ls-json` row named `name`: its subagents and shells (monitors among them, as dch
    /// orders them). nil when the output is no array; a missing or wrong-typed list is empty.
    static func sessionLists(_ d: Data, name: String, now: Date = Date()) -> (agents: [XrayItem], shells: [XrayItem])? {
        guard let rows = (try? JSONSerialization.jsonObject(with: d)) as? [Any] else { return nil }
        let row = rows.lazy.compactMap { $0 as? [String: Any] }.first { $0["name"] as? String == name }
        func list(_ k: String) -> [[String: Any]] { ((row?[k] as? [Any]) ?? []).prefix(maxRows).compactMap { $0 as? [String: Any] } }
        return (list("subagents").compactMap { agent($0, now: now) }, list("shells").compactMap { shell($0, now: now) })
    }

    private static func str(_ o: [String: Any], _ k: String) -> String? {
        (o[k] as? String).map(SessionMeta.plain).flatMap { $0.isEmpty ? nil : $0 }
    }
    private static func epoch(_ o: [String: Any], _ k: String) -> Double? { (o[k] as? NSNumber).map(\.doubleValue) }
    private static func when(_ t: Double?) -> String? {
        t.map { Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .shortened) }
    }

    /// Seconds under a minute, then the row age's units (4m, 2h, 3d).
    static func elapsed(_ seconds: Double) -> String {
        let s = max(0, seconds.isFinite ? seconds : 0)
        return s < 60 ? "\(Int(s))s" : DchSession.age(s).short
    }

    static func agent(_ o: [String: Any], now: Date) -> XrayItem? {
        guard let title = str(o, "description") ?? str(o, "type") else { return nil }
        let state = str(o, "state")
        let word = state.map { ["running": "Running", "background": "Background", "done": "Done", "failed": "Failed"][$0] ?? $0 }
        let started = epoch(o, "started"), ended = epoch(o, "ended")
        let end = state == "running" || state == "background" || ended == nil  // #2152: background is live too
             ? now.timeIntervalSince1970 : ended!
        // #2153: for a background subagent dch's ended is the end of its turn; the agent is still live.
        let pairs: [(String, String?)] = [("Type", str(o, "type")), ("State", word), ("Started", when(started)),
                                          (state == "background" ? "Turn ended" : "Ended", when(ended)), ("Agent id", str(o, "id"))]
        return XrayItem(title: title, detail: [str(o, "type"), word, started.map { elapsed(end - $0) }].compactMap { $0 }.joined(separator: " · "),
                        info: XrayInfo(fields: pairs.compactMap { l, v in v.map { XrayInfo.Field(label: l, value: $0) } }),
                        open: state == "running" || state == "background")   // #2243: `open` = live; the tab's count
    }

    static func shell(_ o: [String: Any], now: Date) -> XrayItem? {
        guard let title = str(o, "description") ?? str(o, "command") else { return nil }
        let kind = o["monitor"] as? Bool == true ? "Monitor" : o["background"] as? Bool == true ? "Background" : "Shell"
        let started = epoch(o, "started")
        let from = str(o, "agent_description")
        let pairs: [(String, String?)] = [("Kind", kind), ("Command", str(o, "command")), ("Started", when(started)),
                                          ("PID", (o["pid"] as? Int).map(String.init)), ("Output", str(o, "output")), ("From agent", from)]
        return XrayItem(title: title, detail: [kind, started.map { elapsed(now.timeIntervalSince1970 - $0) }, from.map { "from \($0)" }]
                            .compactMap { $0 }.joined(separator: " · "),
                        info: XrayInfo(fields: pairs.compactMap { l, v in v.map { XrayInfo.Field(label: l, value: $0) } }))
    }

    // MARK: - Cache (#2118)

    /// #2118: the last lists of each recent (transport, session), so a reopened drawer shows them
    /// at once. The transport is held weakly so a new one at a freed address doesn't match.
    private struct Cached {
        weak var transport: SessionTransport?
        var lists: [XrayTab: [XrayItem]]
        var landed: [XrayTab: Date] = [:]   // #2259: when each list was cached
    }
    private struct CacheKey: Hashable { let transport: ObjectIdentifier; let name: String }
    @MainActor private static var cache: [CacheKey: Cached] = [:]
    @MainActor private static var recent: [CacheKey] = []   // least recently used first
    static let cacheSessions = 20

    /// Replays `tabs`' cached lists through `each`, then returns an `each` that keeps the cache.
    /// A cancelled read (the drawer closed) neither shows nor caches its empty result.
    /// #2259: only a whole list (third argument) is cached; a partial one goes to `partial` when
    /// given (the drawer holds it apart from the shown list), else to `each` as before.
    /// #2259: the replay goes to `replayed` with the time the list was cached, when given.
    @MainActor private static func cached(_ name: String, _ t: SessionTransport, _ tabs: Set<XrayTab>,
                                          _ each: @escaping @MainActor (XrayTab, [XrayItem]) -> Void,
                                          _ partial: (@MainActor (XrayTab, [XrayItem]) -> Void)? = nil,
                                          _ replayed: (@MainActor (XrayTab, [XrayItem], Date?) -> Void)? = nil)
        -> @MainActor (XrayTab, [XrayItem], _ whole: Bool) -> Void {
        let key = CacheKey(transport: ObjectIdentifier(t), name: name)
        if let c = cache[key], c.transport === t {
            for (tab, items) in c.lists where tabs.contains(tab) {
                if let replayed { replayed(tab, items, c.landed[tab]) } else { each(tab, items) }
            }
        } else {
            cache[key] = Cached(transport: t, lists: [:])
        }
        recent.removeAll { $0 == key }
        recent.append(key)
        while recent.count > cacheSessions { cache[recent.removeFirst()] = nil }
        return { tab, items, whole in
            guard !Task.isCancelled else { return }
            guard whole else { (partial ?? each)(tab, items); return }
            cache[key]?.lists[tab] = items
            cache[key]?.landed[tab] = Date()
            each(tab, items)
        }
    }

    // MARK: - Answering (#2097)

    /// One line for what `--answer` did, in the Mac's words (XrayPanelModel.tookAnswer, #2298): its exit and JSON line,
    /// else the error (the Mac's ctl gate refusing throws: "Not answered: <message>").
    /// `reread`: the Questions list changed under it (0, and 5: answered elsewhere or gone), so read it again, as the Mac.
    static func answer(_ argv: [String], over t: SessionTransport) async -> (ok: Bool, text: String, reread: Bool) {
        do {
            let r = try await t.ctl(argv: argv)
            let o = r.stdout.split(separator: UInt8(ascii: "\n")).lazy
                .compactMap { (try? JSONSerialization.jsonObject(with: Data($0))) as? [String: Any] }.first
            func s(_ k: String) -> String? { (o?[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            let host = argv.count > 1 ? XrayAnswer.host(of: argv[1]) : nil
            switch r.exit {
            case 4, 7: return (false, "Host unreachable: not answered", false)
            case 0: return (true, told(o?["told"] as? [String: Any], notify: argv.firstIndex(of: "--notify").flatMap { argv.indices.contains($0 + 1) ? argv[$0 + 1] : nil } ?? ""), true)
            case 5: return (false, s("why") == "no_question" ? "No such question any more" : "Already answered elsewhere: not sent", true)
            case 1 where s("why") == "no_command" || host != nil:
                return (false, s("why") == "no_command" ? "Answering is off: no answer_command on \(host ?? "this Mac")"
                        : "The host's dch cannot answer (too old or --allow-answer off)", false)
            case 3: return (false, "Not answered: " + String(SessionMeta.plain(s("detail") ?? "the answer command failed").prefix(160)), false)
            case 2: return (false, "Not answered: dch refused the request", false)
            case 1: return (false, "Not answered: dch found no such session", false)
            default: return (false, "Not answered: dch did not answer", false)
            }
        } catch {
            return (false, "Not answered: " + error.localizedDescription, false)
        }
    }

    /// #2298: dch's `told {session, via, ok, why}` worded as the Mac's toldLine.
    static func told(_ t: [String: Any]?, notify: String) -> String {
        func s(_ k: String, max: Int) -> String? { (t?[k] as? String).map { String(SessionMeta.plain($0).prefix(max)) }.flatMap { $0.isEmpty ? nil : $0 } }
        let who = s("session", max: 64) ?? String(notify.prefix(64))
        if t?["ok"] as? Bool == true { return "Told \(who)" }
        let why = s("why", max: 60) ?? (t == nil ? "dch said nothing" : "no reason given")
        return "Ruled; \(who) not told (\(why)): it reads the ledger on its next heartbeat"
    }
}

/// #2298: the drawer's one answer status line, in its own slot (the Mac's answerLine and answerLineUntil): not tied to
/// a row, so the re-read moving the answered row to Answered keeps it. "Sending…" while sending; a success's line goes
/// after `life`; a failure's stays until the next action (an Answer opened, a Cancel, a send).
struct XrayAnswerLine: Equatable {
    static let life: TimeInterval = 6
    private(set) var text: String?
    private(set) var until: Date?
    private(set) var failed = false

    mutating func sending() { (text, until, failed) = ("Sending\u{2026}", nil, false) }
    mutating func took(ok: Bool, text: String, now: Date) { (self.text, until, failed) = (text, ok ? now.addingTimeInterval(Self.life) : nil, !ok) }
    /// The next action.
    mutating func clear() { (text, until, failed) = (nil, nil, false) }
    /// The 6 s line, once its time came.
    mutating func expire(now: Date) { if let u = until, now >= u { clear() } }
}

/// #2097: one question's answer as it is written, confirmed and sent. Nothing can be sent
/// before `review()` moved it to `confirming`.
struct XrayAnswer: Equatable {
    enum Phase: Equatable { case editing, confirming, sending, done(ok: Bool, text: String) }
    let qid: String
    var text = ""
    var phase = Phase.editing
    /// #2298: the question's asker (XrayItem.asker).
    var asker: String? = nil

    /// dch's rule: 1 to 4000 bytes, not only blanks (the host checks the rest again).
    var sendable: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= 4000 && !hasControl
    }

    /// #2178: the Mac and dch reject any control character but LF and tab ("bad answer").
    var hasControl: Bool {
        text.unicodeScalars.contains { ($0.value < 0x20 && $0 != "\n" && $0 != "\t") || $0.value == 0x7f || (0x80...0x9f).contains($0.value) }
    }

    mutating func review() { if phase == .editing, sendable { phase = .confirming } }

    /// The ctl argv, only while confirming. #2298: `--notify` tells a session, as the Mac's answerArgs; the Mac's
    /// ctl moves the text to stdin itself (DchCtl.secret). `live`: the session names listed on the drawer's Mac.
    func argv(name: String, live: Set<String>) -> [String]? {
        phase == .confirming ? ["--xray", name, "--answer", qid, text, "--json",
                                "--notify", Self.notifyTarget(asker: asker, drawer: name, live: Self.liveNames(live, drawer: name))] : nil
    }

    /// "host" of a remote drawer's "host:name"; nil for a local one (the Mac's XrayPanelModel.host).
    static func host(of name: String) -> String? {
        guard let i = name.firstIndex(of: ":"), i != name.startIndex else { return nil }
        return String(name[..<i])
    }

    /// The Mac's liveNames: a local drawer's local sessions, a remote one's sessions on its host, as plain names.
    static func liveNames(_ all: Set<String>, drawer: String) -> Set<String> {
        guard let h = host(of: drawer) else { return all.filter { host(of: $0) == nil } }
        return Set(all.filter { host(of: $0) == h }.map { String($0.dropFirst(h.count + 1)) })
    }

    /// The Mac's notifyTarget: the asker when it is exactly a live session's name next to the drawer, else the
    /// drawer's own session. Always a plain name: dch --notify refuses "host:name". The asker is compared only.
    static func notifyTarget(asker: String?, drawer: String, live: Set<String>) -> String {
        if let a = asker, !a.isEmpty, !a.hasPrefix("-"), live.contains(a) { return a }
        return host(of: drawer).map { String(drawer.dropFirst($0.count + 1)) } ?? drawer
    }
}

/// #2097: the follow stream's Tasks, Memory and Schedules blocks, rows kept by `id` as dch's
/// README says: a block header starts its rows over, a row line replaces its id in place or
/// adds it last, `gone` removes it. A block is shown only once its `done` line closed it.
struct XrayFollow {
    private var rows: [XrayTab: [[String: Any]]] = [:]
    private var open: XrayTab?
    private var partial = Set<XrayTab>()   // #2187: the tabs whose last block header said `partial: true`
    private var titles: [XrayTab: String] = [:]   // #2242: each block header's `title`
    private var ends: [XrayTab: (header: [String: Any], done: [String: Any]?)] = [:]   // #2268: each block's header and done line
    private var line = Data()
    private var skipping = false
    /// A first block arrived: the stream carries the lists.
    private(set) var started = false
    /// A line past this is skipped (the snapshot can be MiBs; it isn't read here).
    var lineCap = 1 << 20

    /// The tabs whose rows changed in `chunk`, with any partial line kept for the next.
    mutating func feed(_ chunk: Data) -> Set<XrayTab> {
        var changed = Set<XrayTab>()
        for b in chunk {
            if b != UInt8(ascii: "\n") {
                if !skipping { line.append(b) }
                if line.count > lineCap { line = Data(); skipping = true }
                continue
            }
            if !skipping, let tab = apply(line) { changed.insert(tab) }
            line = Data()
            skipping = false
        }
        return changed.filter { $0 != open }
    }

    /// #2187: the tab's last block was `partial: true`: rows may be missing.
    /// #2268: a block whose tasks_command failed is cut too.
    func isPartial(_ tab: XrayTab) -> Bool { partial.contains(tab) || commandWarn(tab) != nil }

    /// #2268: the tab's last block's "tasks_command:" warn (header or done line), as XrayCorpus.commandWarn.
    func commandWarn(_ tab: XrayTab) -> (why: String, command: Bool)? {
        ends[tab].flatMap { XrayCorpus.commandWarn(header: $0.header, done: $0.done) }
    }

    func items(_ tab: XrayTab) -> [XrayItem] {
        let list = tab == .tasks ? titles[tab].map(SessionMeta.plain) : nil   // #2242
        return Array((rows[tab] ?? []).lazy.compactMap { XrayLists.item(tab, $0) }.prefix(XrayLists.maxRows)).map { var i = $0; i.list = list; return i }
    }

    private mutating func apply(_ line: Data) -> XrayTab? {
        guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return nil }
        if let block = o["block"] as? String {
            open = XrayLists.followed.first { $0.kind?.key == Self.key(block) }
            if let open {
                rows[open] = []; started = true
                if o["partial"] as? Bool == true { partial.insert(open) } else { partial.remove(open) }   // #2187
                titles[open] = o["title"] as? String
                ends[open] = (o, nil)
            }
            return open
        }
        if o["done"] != nil {
            if let open { ends[open]?.done = o }
            defer { open = nil }
            return open
        }
        for tab in XrayLists.followed {
            guard let key = tab.kind?.key, let row = o[key] as? [String: Any] else { continue }
            var list = rows[tab] ?? []
            let i = (row["id"] as? String).flatMap { id in list.firstIndex { $0["id"] as? String == id } }
            if row["gone"] as? Bool == true {
                if let i { list.remove(at: i) }
            } else if let i {
                list[i] = row
            } else if list.count < 5000 {
                list.append(row)
            }
            rows[tab] = list
            return tab
        }
        return nil
    }

    /// A header's `block` to its rows' key: "tasks" → "task".
    private static func key(_ block: String) -> String { block == "memory" ? block : String(block.dropLast()) }
}
