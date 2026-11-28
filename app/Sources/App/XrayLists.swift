import Foundation
import OSLog

/// #2083: one row of an X-ray list: its text and a secondary detail, both plain and capped.
struct XrayItem: Hashable {
    let title: String
    let detail: String
}

/// #2083: the drawer's tabs, in their order. Pull requests come from the list's meta; the rest
/// are one-shot `dch --xray <name> --<kind> --json` reads over the host's ctl op.
enum XrayTab: Int, CaseIterable, Hashable {
    case prs, tasks, questions, memory, schedules

    var title: String {
        switch self {
        case .prs: "Pull requests"
        case .tasks: "Tasks"
        case .questions: "Questions"
        case .memory: "Memory"
        case .schedules: "Schedules"
        }
    }

    /// The picker's short label: five 71 pt segments cut "Pull requests" (#2102).
    var segmentTitle: String { self == .prs ? "PRs" : title }

    /// The read's flag and its rows' wrapper key; nil for the PRs.
    var kind: (flag: String, key: String)? {
        switch self {
        case .prs: nil
        case .tasks: ("--tasks", "task")
        case .questions: ("--questions", "question")
        case .memory: ("--memory", "memory")
        case .schedules: ("--schedules", "schedule")
        }
    }

    /// The tabs with content, in order: PRs when the meta has any, a list when it has a row.
    static func shown(meta: SessionMeta?, lists: [XrayTab: [XrayItem]]) -> [XrayTab] {
        allCases.filter { t in
            t == .prs ? !(meta?.open.isEmpty ?? true) || (meta?.merged ?? 0) > 0 : !(lists[t]?.isEmpty ?? true)
        }
    }
}

enum XrayLists {
    static let maxRows = 500
    private static let log = Logger(subsystem: "eu.illegible.prosper", category: "xray")

    /// #2083: each list read once, in parallel, `each` called as one lands. Nothing is sent unless
    /// the host offered `xray`; a failed read is logged and shows no tab.
    static func load(name: String, ops: Set<SessionVerb>, over t: SessionTransport,
                     each: @escaping @MainActor (XrayTab, [XrayItem]) -> Void) async {
        guard ops.contains(.ctl), ops.contains(.xray) else { return }
        await withTaskGroup(of: (XrayTab, [XrayItem]).self) { g in
            for tab in XrayTab.allCases {
                guard let kind = tab.kind else { continue }
                g.addTask {
                    do {
                        let r = try await t.ctl(argv: ["--xray", name, kind.flag, "--json"])
                        if r.exit != 0 { log.error("xray \(kind.flag, privacy: .public) exit \(r.exit)") }
                        return (tab, r.exit == 0 ? decode(tab, r.stdout) : [])
                    } catch {
                        log.error("xray \(kind.flag, privacy: .public) failed: \(error, privacy: .public)")
                        return (tab, [])
                    }
                }
            }
            for await (tab, items) in g { await each(tab, items) }
        }
    }

    /// #2083: the rows of one read's JSON lines, `{"<key>":{…}}` each (README "X-ray queries");
    /// the header, the done line and any line that isn't a row with a title are skipped.
    static func decode(_ tab: XrayTab, _ stdout: Data) -> [XrayItem] {
        guard let key = tab.kind?.key else { return [] }
        var out: [XrayItem] = []
        for line in stdout.split(separator: UInt8(ascii: "\n")) where out.count < maxRows {
            guard let o = ((try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any])?[key] as? [String: Any]
            else { continue }
            func s(_ k: String) -> String? { (o[k] as? String).map(SessionMeta.plain).flatMap { $0.isEmpty ? nil : $0 } }
            let (title, detail): (String?, [String?]) = switch tab {
            case .tasks: (s("title"), [s("label") ?? s("status"), s("note")])
            case .questions: (s("title"), [s("id"), s("label") ?? s("status")])
            case .memory: (s("title"), [s("kind"), s("note") ?? s("path")])
            case .schedules: (s("prompt") ?? s("human") ?? s("id"), [s("human") ?? s("cron"), s("status")])
            case .prs: (nil, [])
            }
            guard let title else { continue }
            out.append(XrayItem(title: title, detail: detail.compactMap { $0 }.joined(separator: " · ")))
        }
        return out
    }
}
