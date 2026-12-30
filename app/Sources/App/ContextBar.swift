import SwiftUI

/// #2081: one count the session screen's context bar draws: a glyph and a number. #2134: each is a
/// button opening its drawer on its tab; nil `n` is data missing; zero or missing is disabled.
struct ContextCount: Hashable {
    let n: Int?
    let spoken: String   // "2 agents"
    let group: XrayGroup
    let tab: XrayTab
    var enabled: Bool { (n ?? 0) > 0 }
    /// #2140: the number drawn; none at zero or missing (the glyph alone, disabled).
    /// #2147: "99+" draws one font step smaller so the plus clears the pill's end.
    var compact: Bool { text?.count == 3 }
    var text: String? { enabled ? n.map { $0 > 99 ? "99+" : "\($0)" } : nil }
}

extension DchSession {
    /// #2134: open PRs, open questions, pending schedules, subagents, shells (#2147: the operator's priority), always all five.
    func contextCounts(questions: Int? = nil, schedules: Int? = nil) -> [ContextCount] {
        let counts: [(XrayGroup, XrayTab, Int?)] = [(.inbox, .prs, meta?.openCount), (.inbox, .questions, questions), (.inbox, .schedules, schedules),
                                                   (.agents, .agents, agents), (.agents, .shells, shells)]
        return counts.compactMap { group, tab, n in
            guard let b = tab.bar else { return nil }
            let spoken = n.map { $0 == 0 ? "No \(b.many)" : "\(SessionMeta.count($0)) \($0 == 1 ? b.one : b.many)" }
                ?? b.many.prefix(1).uppercased() + b.many.dropFirst() + " unavailable"
            return ContextCount(n: n, spoken: spoken, group: group, tab: tab)
        }
    }

    /// #2098: the model and effort when they differ from the Mac's default ("opus · high"); nil when neither.
    var contextModelText: String? {
        let parts = [model, effort.map { model == nil ? "\($0) effort" : $0 }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// #2134: what VoiceOver reads for the model text.
    var contextModelSpoken: String? {
        let mine = [model.map { "model \($0)" }, effort.map { "\($0) effort" }].compactMap { $0 }
        return mine.isEmpty ? nil : mine.joined(separator: ", ")
    }

    /// #2081: the list's current row for this session; this one when the list no longer has it.
    func live(in list: [DchSession]) -> DchSession {
        list.first { $0.name == name } ?? self
    }
}

/// #2098: the X-ray button's frame in the bar, read by the layout test.
struct XrayFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { let n = nextValue(); if n != .zero { value = n } }   // #3332: a UIKit view gives .zero
}

/// #2098: the model text's frame in the bar, read by the layout test.
struct ModelFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { let n = nextValue(); if n != .zero { value = n } }   // #3332: a UIKit view gives .zero
}

/// #3332: the voice button's frame in the bar, read by the layout test.
struct VoiceFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { let n = nextValue(); if n != .zero { value = n } }   // #3332: a UIKit view gives .zero
}

/// #2140: the five count slots' frames in the bar, read by the layout test.
struct SlotFramesKey: PreferenceKey {
    static var defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

/// #2081: the second header row under the session's nav bar. #2134: a button per count, grouped as the
/// drawers they open ([subagents shells] [PRs questions schedules]), the model text, and 🩻 at the
/// right edge for the X-ray drawer.
struct ContextBar: View {
    let session: DchSession
    var questions: Int? = nil
    var schedules: Int? = nil
    /// #3332: voice mode; nil: no button.
    var voice: VoiceMode? = nil
    let open: (XrayGroup, XrayTab?) -> Void

    var body: some View {
        let counts = session.contextCounts(questions: questions, schedules: schedules)
        GeometryReader { g in
        // #2140: five slots of one width, live or not, evenly spaced; they shrink to fit (floor 44).
        // #3332: with voice's button at most 44, so the model text keeps some room; the floor is 36, met only at 320 pt.
        let voice = voice?.hasButton == true ? voice : nil
        let right = voice == nil ? Self.xrayWidth : 2 * Self.xrayWidth + Self.gap
        let slot = min(voice == nil ? Self.slotMax : 44, max(voice == nil ? 44 : 36, (g.size.width - 16 - right - 4 - 4 * Self.gap) / 5))
        HStack(spacing: 0) {
            HStack(spacing: Self.gap) { ForEach(counts, id: \.self) { button($0, slot: slot) } }
            // #2098: the buttons are fixed-size, so this and the Spacer are the only flexible views;
            // the text takes what the buttons leave and truncates first.
            if let m = session.contextModelText {
                let label = { (t: String) in
                    Text(verbatim: t).truncationMode(.tail)
                        .padding(.leading, 8)
                        .accessibilityLabel(session.contextModelSpoken ?? m)
                        .background(GeometryReader { g in
                            Color.clear.preference(key: ModelFrameKey.self, value: g.frame(in: .named("contextBar")))
                        })
                }
                let text = label(m)
                // Whole, else the model alone (#3332), else cut while 28 pt are left, else gone rather than a lone "…".
                ViewThatFits(in: .horizontal) {
                    text
                    if let model = session.model { label(model) }
                    text.frame(minWidth: 0, idealWidth: 28, alignment: .leading)
                    Color.clear.frame(width: 0)
                }
            }
            Spacer(minLength: 4)
            Button { Self.tap(); open(.xray, nil) } label: { Text(verbatim: "🩻") }
            .buttonStyle(Pill(ink: .secondary, width: Self.xrayWidth))
            .accessibilityLabel("X-ray")
            .background(GeometryReader { g in
                Color.clear.preference(key: XrayFrameKey.self, value: g.frame(in: .named("contextBar")))
            })
            if let voice {
                VoiceKey(voice: voice)
                    .background(GeometryReader { g in
                        Color.clear.preference(key: VoiceFrameKey.self, value: g.frame(in: .named("contextBar")))
                    })
                    .padding(.leading, Self.gap)
            }
        }
        .padding(.horizontal, 8)
        .frame(width: g.size.width, height: g.size.height)
        }
        .coordinateSpace(name: "contextBar")
        .font(.footnote.monospacedDigit())
        .dynamicTypeSize(...DynamicTypeSize.large)   // #3347: a glyph and its count fit their slot at no larger one
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: Self.height)
        // #2115: accessibility is set before the background: `.bar` runs up under the nav bar, and an
        // element taken after it spanned the nav bar (0,0,402,148) and covered the back button.
        .accessibilityElement(children: .contain)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    static let height: CGFloat = 40   // #2134: touch-sized
    private static let gap: CGFloat = 6, xrayWidth: CGFloat = 44
    /// Glyph + two digits in a capsule (~34 pt) with 6 pt padding; below ~318 pt the slot shrinks to 44. Wider would crowd the model text.
    private static let slotMax: CGFloat = 46

    /// #2134: one warm generator, as the keyboard toolbar's (`ShortcutBar.tap`).
    @MainActor private static let haptics = UIImpactFeedbackGenerator(style: .light)

    @MainActor private static func tap() {
        haptics.impactOccurred(intensity: 0.7)
        haptics.prepare()
    }

    /// #2140, #2154: a 30 pt toolbar-style key filling a `width` slot (surface, 1 pt border, radius 8), live with the ink at 12%
    /// (22% pressed, scaled to 0.94); disabled, the key with a 50% border and the label centred. The hit area is the slot and the full bar height, never drawn.
    private struct Pill: ButtonStyle {
        let ink: Color
        let width: CGFloat
        @Environment(\.isEnabled) private var enabled

        func makeBody(configuration c: Configuration) -> some View {
            Self.key(c.label, ink, width, enabled: enabled, pressed: c.isPressed)
        }

        static func key(_ label: some View, _ ink: Color, _ width: CGFloat, enabled: Bool, pressed: Bool) -> some View {
            label
                .fixedSize()
                .frame(width: width, height: 30)
                .background {
                    // #2154: the toolbar's key: its surface, 1 pt border and radius; a live slot adds an ink tint.
                    let key = RoundedRectangle(cornerRadius: TerminalKeyboard.Style.radius, style: .continuous)
                    let bar = TerminalKeyboard.Style.bar
                    key.fill(Color(bar.surface))
                        .overlay(key.fill(ink.opacity(enabled ? pressed ? 0.22 : 0.12 : 0)))
                        .overlay(key.strokeBorder(Color(bar.border).opacity(enabled ? 1 : 0.5), lineWidth: 1))
                }
                .scaleEffect(pressed ? 0.94 : 1)
                .animation(.easeOut(duration: pressed ? 0.05 : 0.13), value: pressed)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
        }
    }

    /// #3332: voice mode's button: listens from the press on, red meanwhile; dimmed where voice can't work, and a
    /// press then says why. Its own view, so the words heard never redraw the bar.
    private struct VoiceKey: View {
        @ObservedObject var voice: VoiceMode
        @State private var down = false

        var body: some View {
            let on = voice.reason == nil, listens = voice.phase == .listening
            Pill.key(Image(systemName: "mic").imageScale(.medium)
                        .foregroundStyle(listens ? Color.red : Color(TerminalKeyboard.Style.bar.icon).opacity(on ? 1 : 0.35)),
                     listens ? .red : .secondary, ContextBar.xrayWidth, enabled: on, pressed: down)
                .overlay(VoiceTouch(voice: voice, down: $down))
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits([.isButton, .startsMediaSession])
                .accessibilityLabel("Talk to the session")
                .accessibilityValue(listens ? "Listening" : voice.reason ?? "")
                .accessibilityHint("Double tap to start, and again to send")
                .accessibilityAction { voice.toggle() }
        }
    }

    /// #2134: always drawn at the same place. #2140: live, glyph and count in the ink on its pill;
    /// at zero or with no data, the glyph alone, faint and not tappable.
    private func button(_ c: ContextCount, slot: CGFloat) -> some View {
        let bar = c.tab.bar, ink = bar?.ink ?? .secondary
        return Button { Self.tap(); open(c.group, c.tab) } label: {
            HStack(spacing: 4) {
                if let s = bar?.symbol { Image(systemName: s).imageScale(.medium) } else { RobotGlyph() }
                if let t = c.text { Text(verbatim: t).font((c.compact ? Font.caption : .footnote).monospacedDigit()).fontWeight(.semibold) }
            }
            .scaleEffect(min(1, slot / 44) * (c.compact ? 0.85 : 1))   // #3332: at 320 pt two digits stay inside their key; #3347: "99+" too
            // #2154: the key's surface follows the Toolbar theme, so the glyph does too (the system scheme can disagree).
            .foregroundStyle(c.enabled ? (c.tab == .shells ? Color(TerminalKeyboard.Style.bar.icon) : ink) : Color(TerminalKeyboard.Style.bar.icon).opacity(0.35))
        }
        .buttonStyle(Pill(ink: c.tab == .shells ? .secondary : ink, width: slot))   // shells: ink is .primary, a grey button at 15%; its glyph stays .primary
        .background(GeometryReader { g in
            Color.clear.preference(key: SlotFramesKey.self, value: [g.frame(in: .named("contextBar"))])
        })
        .disabled(!c.enabled)
        .accessibilityLabel(c.spoken)
        .accessibilityHint(bar?.hint ?? "")
    }
}

/// #2081: the session's drawer. Only tabs with data show (#2083): the open PRs, then the X-ray
/// lists read once as it opens when the host offers `xray`; a segmented picker with two or more.
/// #2097: Tasks, Memory and Schedules stay live while it is open; a question can be answered.
/// #2134: one of three drawers (`group`), opened on `initial` (else its first tab).
struct XrayDrawer: View {
    let session: DchSession
    var transport: SessionTransport?
    var ops: Set<SessionVerb> = []
    var group = XrayGroup.xray
    var initial: XrayTab? = nil
    // #2259: every reader writes through `shown`: a partial read never replaces a shown whole list.
    @State private var shown = XrayLists.Shown()
    private var lists: [XrayTab: [XrayItem]] { shown.lists }
    @State private var unavailable: Set<XrayTab> = []   // #2175: Agents/Shells whose --ls-json read failed
    private var settled: Set<XrayTab> { shown.settled }   // #2184: tabs whose list is final for this opening
    private var cut: Set<XrayTab> { shown.cut }   // #2187: tabs whose list dch says may miss rows (`partial`)
    @State private var picked: XrayTab?
    @State private var query = ""
    @State private var search = SearchState()   // #2259: a rerun keeps the shown hits under "Updating…"
    @State private var answer: XrayAnswer?
    @State private var answerLine = XrayAnswerLine()   // #2298: the Questions tab's one result line, not tied to a row
    @State private var folds: [String: Bool] = [:]   // #2242: "<tab>/<group>" opened or shut this drawer run; never stored
    @State private var filter = ""   // #2253: one for the drawer, on whichever list tab is shown; gone when it closes, never stored
    @State private var filterFolds: [String: Bool] = [:]   // #2253: taps while filtering; forgotten when the filter clears
    @State private var prNow = Date()   // #2299: the PRs tab's clock for "Status from <age> ago"
    @Environment(\.openURL) private var openURL

    private var xray: Bool { transport != nil && ops.contains(.ctl) && ops.contains(.xray) }

    /// #2141: iOS 26 puts a sheet's nav bar below the grabber only when the bar was already shown:
    /// one first shown by a push sat over the grabber until a later layout (the lists' update)
    /// moved it down. So the root keeps its bar, empty and clear, with the tabs over it. Earlier
    /// systems hide it: there an empty bar would take the tabs' touches.
    static let clearBar: Bool = { if #available(iOS 26, *) { true } else { false } }()

    var body: some View {
        let tabs = group.shown(xray: xray)
        let tab = (picked ?? initial).flatMap { tabs.contains($0) ? $0 : nil } ?? tabs.first
        NavigationStack {
            Group {
                if let tab {
                    List {
                        switch tab {
                        case .prs: prSection
                        case .search: searchSection
                        default:
                            if tab.filters { filterField }
                            listSection(tab)
                        }
                    }
                    .modifier(TightTop())
                    // #2299: the status age moves while the PRs tab shows a stamped meta (the stale lines' 30 s pace)
                    .task(id: tab == .prs && session.meta?.checked != nil) {
                        guard tab == .prs && session.meta?.checked != nil else { return }
                        while !Task.isCancelled {
                            prNow = Date()
                            try? await Task.sleep(nanoseconds: 30_000_000_000)
                        }
                    }
                    .safeAreaInset(edge: .top, spacing: 0) {
                        VStack(alignment: .leading, spacing: 4) {
                            tabBar(tabs, tab)
                            // #2298: the answer's line, pinned under the tabs: a long list never scrolls it away
                            if tab == .questions, let l = answerLine.text {
                                Text(verbatim: l).font(.footnote).foregroundStyle(answerLine.failed ? Color.red : Color.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 4)   // 16: clears the grabber (QA R2120)
                        .background(Color(.systemGroupedBackground))
                    }
                    .ignoresSafeArea(.container, edges: Self.clearBar ? .top : [])
                } else {
                    Text("Nothing in X-ray for this session yet.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .toolbar(Self.clearBar ? .visible : .hidden, for: .navigationBar)   // pushed views keep theirs
            .toolbarBackground(.hidden, for: .navigationBar)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .onChange(of: XrayItem.filterText(filter) == nil) { _, cleared in if cleared { filterFolds = [:] } }
        .confirmationDialog("Send this answer to \(session.name)?", isPresented: confirming, titleVisibility: .visible) {
            if answer?.phase == .confirming {
                Button("Send") { send() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: answer?.text ?? "")
        }
        .task {
            guard let transport else { return }
            if group == .agents {   // #2082
                await XrayLists.sessionLists(name: session.name, ops: ops, over: transport, failed: { unavailable = [.agents, .shells] },
                                                 settled: { for t in [XrayTab.agents, .shells] { shown.settle(t, final: true, partial: false) } },   // never partial
                                                 each: { unavailable = []; shown.got($0, $1, whole: true) })
            } else {
                await XrayLists.live(name: session.name, ops: ops, over: transport,
                                     failed: { Self.failed($0, shown: &shown, unavailable: &unavailable) },
                                     warned: { Self.tasksFailed(why: $0, block: $1, shown: &shown, unavailable: &unavailable) },   // #2268
                                     settled: { shown.settle($0, final: $1, partial: $2) },   // #2187: a partial block un-settles
                                     partialRows: { Self.got($0, $1, whole: false, shown: &shown, unavailable: &unavailable) },   // #2259: held
                                     replayed: { shown.replay($0, $1, landed: $2) },   // #2259: the cache's time
                                     ended: { for t in $0 { shown.stop(t) } },   // #2259: the follow is over for good
                                     staleAnswer: { shown.markStale($0, landed: $1) },   // #2262
                                     each: { Self.got($0, $1, whole: true, shown: &shown, unavailable: &unavailable) })
            }
        }
    }

    @ViewBuilder private var prSection: some View {
        if let meta = session.meta, meta.openCount > 0 || (meta.merged ?? 0) > 0 {
            Section {
                // #2299 (Mac #2229): one quiet line above the rows while the status read is old
                let age = meta.statusAge(now: prNow.timeIntervalSince1970)
                if let age, !meta.open.isEmpty {
                    Text(verbatim: "Status from \(age.short) ago").font(.footnote).foregroundStyle(.secondary)
                        .accessibilityLabel("Status from \(age.spoken)")
                }
                ForEach(Array(meta.open.enumerated()), id: \.offset) { _, pr in
                    Group {
                        if let url = pr.url {
                            Button { openURL(url) } label: { row(pr, stale: age?.spoken) }
                        } else {
                            row(pr, stale: age?.spoken)
                        }
                    }
                    .prMenu(pr)
                }
                // #2160: open_total past the listed PRs (or with none listed): say how many more there are.
                if meta.openCount > meta.open.count {
                    let more = meta.openCount - meta.open.count
                    Text(verbatim: "+\(SessionMeta.count(more)) more open").foregroundStyle(.secondary)
                        .accessibilityLabel(SessionMeta.words(more, "more open pull request"))
                }
                if let m = meta.merged, m > 0 {
                    Text(verbatim: "+\(SessionMeta.count(m)) merged").foregroundStyle(.secondary)
                        .accessibilityLabel(SessionMeta.words(m, "merged pull request"))
                }
            }
        } else {
            // #2257: a nil meta is unknown (#2184), only a known-empty one says none.
            Text(verbatim: Self.prEmpty(meta: session.meta)).foregroundStyle(.secondary)
        }
    }

    static func prEmpty(meta: SessionMeta?) -> String {
        meta?.knownEmpty == true ? "No open pull requests" : "Pull requests unavailable"
    }

    /// #2134: an empty Agents or Inbox tab still shows, with a line saying so.
    @ViewBuilder private static func placeholder(_ tab: XrayTab, unavailable: Bool = false) -> some View {
        if let t = emptyText(tab: tab, unavailable: unavailable) { Text(verbatim: t).foregroundStyle(.secondary) }
    }

    /// #2175: a failed read says "unavailable", not "No …".
    static func emptyText(tab: XrayTab, unavailable: Bool) -> String? {
        guard let b = tab.bar else {   // #2181: a kept tab can be empty
            switch tab {
            case .tasks: return "No tasks"
            case .memory: return "No memory"
            case .prompts: return "No prompts"
            case .refs: return "No refs"
            default: return nil
            }
        }
        return unavailable ? b.many.prefix(1).uppercased() + b.many.dropFirst() + " unavailable" : "No \(b.many)"
    }

    /// #2184: what a list tab shows besides its rows.
    enum ListNote: Equatable {
        case loading    // a spinner and "Reading…": nothing to show yet
        case updating   // rows shown (cache, a one-shot read) with a small spinner and "Updating…" above them
        case text(String)
        case cut        // #2187: rows shown, dch says not all of them: a footer "Not all shown"
        case none
    }

    /// #2181/#2184: a tab not final shows a spinner: "Reading…" without rows, "Updating…" over them (a
    /// cached or early list is never presented as complete). Final: its rows, "<Tab> unavailable" after
    /// a failed read (Agents and Shells keep #2175's wording), else "No …".
    /// #2187: `partial` (dch #783: rows may be missing) never reads as "No …": not final, still the
    /// spinner; final (nothing more coming) with rows, a "Not all shown" footer, without, "<Tab> incomplete".
    /// #2268: `why`, a failed tasks_command's warn, goes on a line under "Tasks unavailable".
    static func listNote(tab: XrayTab, rows: Bool, final: Bool, unavailable: Bool, partial: Bool = false, why: String? = nil) -> ListNote {
        if !final { return rows ? .updating : .loading }
        if rows { return partial ? .cut : .none }
        if unavailable { return .text(tab == .agents || tab == .shells ? emptyText(tab: tab, unavailable: true)! : tab.title + " unavailable" + (why.map { "\n" + $0 } ?? "")) }
        if partial { return .text(tab.title + " incomplete") }
        return emptyText(tab: tab, unavailable: false).map(ListNote.text) ?? .none
    }

    /// #2259: a read's rows. Only a whole answer clears "unavailable"; a partial is not an answer (QA INFO 3).
    static func got(_ tab: XrayTab, _ items: [XrayItem], whole: Bool, shown: inout XrayLists.Shown, unavailable: inout Set<XrayTab>) {
        if whole { unavailable.remove(tab) }
        shown.got(tab, items, whole: whole)
    }

    /// #2259: a failed read. A one-shot tab's read (Prompts, Refs, Questions) is over for good; a followed
    /// tab's one-shot failing isn't (its follow goes on, and `ended` stops it when that ends).
    static func failed(_ tab: XrayTab, shown: inout XrayLists.Shown, unavailable: inout Set<XrayTab>) {
        unavailable.insert(tab)
        if !XrayLists.followed.contains(tab) { shown.stop(tab) }
    }

    /// #2268: a Tasks read whose tasks_command failed (XrayLists.live `warned`): no whole answer, so unavailable.
    static func tasksFailed(why: String, block: [XrayItem]?, shown: inout XrayLists.Shown, unavailable: inout Set<XrayTab>) {
        unavailable.insert(.tasks)
        shown.tasksFailed(why: why, block: block)
    }

    /// #2259 (the Mac's #2215 line): over a kept list whose reads stopped for good, when it landed:
    /// "Updated 5m ago" (m under an hour, at least 1; h under a day; else d; floored), and its spoken form.
    static func staleLine(landed: Date?, now: Date) -> (text: String, spoken: String) {
        guard let landed else { return ("Updated earlier", "Updated earlier") }
        let s = Int(max(0, min(now.timeIntervalSince(landed), 1e15)))
        let (n, unit) = s < 3600 ? (max(1, s / 60), "minute") : s < 86400 ? (s / 3600, "hour") : (s / 86400, "day")
        return ("Updated \(n)\(unit.prefix(1)) ago", "Updated \(SessionMeta.words(n, unit)) ago")
    }

    /// #2259: Search as the lists (R1-R3): re-running the shown query keeps its hits under "Updating…"
    /// until the new answer swaps in; a failed rerun keeps them. Another query clears them ("Reading…").
    struct SearchState: Equatable {
        private(set) var hits: [XrayItem]?
        private(set) var failed = false   // only with no hits to show
        private var query: String?   // the query `hits` answer
        private var running: String?   // the query read now; an older answer is dropped

        mutating func start(_ q: String) {
            running = q
            if q != query { hits = nil; query = nil; failed = false }
        }

        mutating func end(_ q: String, _ got: [XrayItem]?) {
            guard running == q else { return }
            running = nil
            if let got { hits = got; query = q; failed = false } else if hits == nil { failed = true }
        }

        var note: ListNote { running == nil ? .none : hits == nil ? .loading : .updating }
    }

    @ViewBuilder private static func noteView(_ note: ListNote) -> some View {
        switch note {
        case .loading:
            HStack(spacing: 8) { ProgressView(); Text("Reading…") }.foregroundStyle(.secondary)
        case .updating:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Updating…") }.font(.footnote).foregroundStyle(.secondary)
        case .text(let t):
            Text(verbatim: t).foregroundStyle(.secondary)
        case .cut:
            Text("Not all shown").font(.footnote).foregroundStyle(.secondary)
        case .none:
            EmptyView()
        }
    }

    @ViewBuilder private func tabBar(_ tabs: [XrayTab], _ tab: XrayTab) -> some View {
        if tabs.count > 4 {
            capsules(tabs, tab)
        } else if tabs.count > 1 {
            Picker("X-ray tabs", selection: Binding(get: { tab }, set: { picked = $0 })) {
                ForEach(tabs, id: \.self) { Text(XrayTab.title($0, tabCount($0))).accessibilityLabel(XrayTab.spoken($0, tabCount($0))).tag($0) }   // #2102
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("X-ray tabs")   // the nav title is gone
        }
    }

    /// #2243: the count in a tab's title, from what the tab draws. #2530: a loader while it is not known yet.
    private func tabCount(_ tab: XrayTab) -> XrayTab.Count {
        if tab == .prs { return session.meta.map { XrayTab.Count.known($0.openCount) } ?? XrayTab.Count.none }
        return Self.tabCount(tab, shown: shown, final: noReads || settled.contains(tab), unavailable: noReads || unavailable.contains(tab))
    }

    /// #2184: no reads at all (no transport, no ctl, or no xray off the Agents drawer): final, unavailable.
    private var noReads: Bool { transport == nil || !ops.contains(.ctl) || (group != .agents && !xray) }

    /// #2259: a whole list on screen keeps its count while Updating...; cut/partial rows show none (narrows #2184 to partial rows).
    /// #2530 (Mac #2525): `final` and `unavailable` as listNote's. Not final, a tab whose count is not known yet (Reading…, an
    /// empty kept list, cut rows under "Updating…") is loading; a final empty whole answer is a known 0 ("No questions");
    /// cut rows that ended, an empty list said unavailable, or no list after a failure have none.
    static func tabCount(_ tab: XrayTab, shown: XrayLists.Shown, final: Bool, unavailable: Bool) -> XrayTab.Count {
        if let items = shown.lists[tab], !shown.cut.contains(tab), !items.isEmpty || final && !unavailable {
            return XrayTab.count(tab, items: items).map(XrayTab.Count.known) ?? .none
        }
        if final { return .none }
        return unavailable && shown.lists[tab] == nil ? .none : .loading
    }

    /// #2096: past four tabs the segments would cut their titles: capsules wrapping onto further lines (#2133: a scroll hid Questions and Schedules).
    private func capsules(_ tabs: [XrayTab], _ tab: XrayTab) -> some View {
        FlowLayout(spacing: 6) {
            ForEach(tabs, id: \.self) { t in
                Button { picked = t } label: {
                    Text(XrayTab.title(t, tabCount(t))).font(.subheadline.weight(.medium)).fixedSize()
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Capsule().fill(t == tab ? Color.accentColor : Color.secondary.opacity(0.15)))
                        .foregroundStyle(t == tab ? Color.white : Color.primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(XrayTab.spoken(t, tabCount(t)))
                .accessibilityAddTraits(t == tab ? .isSelected : [])
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// #2242 (#2227): Tasks named by its header ("<name> ledger") shows "Ledger" and the name over its rows.
    @ViewBuilder private func listSection(_ tab: XrayTab) -> some View {
        if tab == .tasks, let h = XrayItem.heading(lists[tab]?.first?.list) {
            Section { listRows(tab) } header: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: h.label).font(.caption).foregroundStyle(.secondary)
                    if let name = h.name { Text(verbatim: name).font(.subheadline.weight(.medium)).foregroundStyle(.primary) }
                }
                .textCase(nil)
                .accessibilityElement(children: .combine)
                .accessibilityLabel([h.label, h.name].compactMap { $0 }.joined(separator: ", "))
            }
        } else {
            Section { listRows(tab) }
        }
    }

    @ViewBuilder private func listRows(_ tab: XrayTab) -> some View {
        // #2242: grouped as the Mac's drawer: Questions open then Answered, Tasks by status (XrayItem.groups).
        let all = XrayItem.groups(tab, lists[tab] ?? [])
        // #2253: the typed filter on the list tabs that have the field: matching rows, matching groups open.
        let filter = tab.filters ? self.filter : ""
        let filtering = XrayItem.filterText(filter) != nil
        let groups = XrayItem.filtered(all, filter)
        let note = Self.listNote(tab: tab, rows: !all.isEmpty, final: noReads || settled.contains(tab),
                                 unavailable: noReads || unavailable.contains(tab), partial: cut.contains(tab),
                                 why: tab == .tasks ? shown.why : nil)
        if note == .updating { Self.noteView(note) }
        // #2259: a kept list whose reads ended for good says how old it is; none while reads go on.
        else if !all.isEmpty, let landed = shown.stale(tab) {
            TimelineView(.periodic(from: .now, by: 30)) { ctx in
                let line = Self.staleLine(landed: landed, now: ctx.date)
                Text(verbatim: line.text).font(.footnote).foregroundStyle(.secondary).accessibilityLabel(line.spoken)
            }
        }
        // #2139: no open question: the placeholder above the answered ones.
        if tab == .questions, note == .none || note == .cut, let g = all.first, g.items.first?.open == false { Self.placeholder(tab) }
        ForEach(groups, id: \.title) { g in
            let key = "\(tab.rawValue)/\(g.title ?? "")"
            let shown = !g.folds || ((filtering ? filterFolds : folds)[key] ?? g.defaultOpen)
            if let title = g.title {
                groupHeader(title, count: g.count, folds: g.folds, open: shown) { if filtering { filterFolds[key] = !shown } else { folds[key] = !shown } }
            }
            if shown {
                // Answered, Done and Dropped rows sit under their own header now: no longer dimmed.
                let ids = XrayItem.ids(g.items)
                ForEach(Array(zip(ids, g.items)), id: \.0) { _, item in
                    if tab == .questions {
                        question(item)
                    } else if item.info != nil {   // #2119: Tasks, Memory, Schedules
                        NavigationLink {
                            XrayDetailView(name: session.name, item: item, transport: transport,
                                           answered: XrayCorpus.answered(forChapter: item.info?.chapter, in: lists[.prompts] ?? []))
                        } label: { XrayRow(item: item) }
                    } else {
                        link(tab == .refs ? .refs : .prompts, item)
                    }
                }
            }
        }
        if groups.isEmpty || note == .cut {   // #2181/#2184: loading, failed, or answered empty
            Self.noteView(Self.filterNote(tab: tab, note: note, filtering: filtering, rows: !all.isEmpty, matches: !groups.isEmpty))
        }
        if let f = XrayItem.filterFooter(filter, shown: groups.reduce(0) { $0 + $1.items.count },
                                         total: XrayItem.shown(tab, lists[tab] ?? []).count) {
            Text(verbatim: f).font(.footnote).foregroundStyle(.secondary)
        }
    }

    /// #2253: what the list says under its rows while a filter is typed and nothing matches: "No matches"
    /// in place of the rows' notes or the tab's empty text; a spinner, "unavailable" or "incomplete" stays.
    static func filterNote(tab: XrayTab, note: ListNote, filtering: Bool, rows: Bool, matches: Bool) -> ListNote {
        guard filtering, !matches else { return note }
        return rows ? .text("No matches") : note
    }

    /// #2253: the filter over a list tab (the Mac's): a field with a clear button, as the Search tab's field.
    private var filterField: some View {
        Section {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Filter", text: $filter)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                if !filter.isEmpty {
                    Button { filter = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Clear filter")
                }
            }
        }
    }

    /// #2242: "<Title> <n>" over a group; a folding one is a button with a chevron and its state for VoiceOver.
    @ViewBuilder private func groupHeader(_ title: String, count: Int, folds: Bool, open: Bool, toggle: @escaping () -> Void) -> some View {
        let label = HStack(spacing: 6) {
            if folds { Image(systemName: "chevron.right").imageScale(.small).rotationEffect(.degrees(open ? 90 : 0)) }
            Text(verbatim: "\(title) \(SessionMeta.count(count))")
            Spacer(minLength: 0)
        }
        .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
        if folds {
            Button { withAnimation(.easeInOut(duration: 0.2)) { toggle() } } label: { label.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel("\(title), \(count)")
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                .accessibilityHint(open ? "Collapses the group" : "Expands the group")
        } else {
            label.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
        }
    }

    /// #2097: a question row; Answer opens a field under it, Send asks before anything goes out.
    /// #2298: the result is the drawer's answerLine (a row moves to Answered on the re-read).
    @ViewBuilder private func question(_ item: XrayItem) -> some View {
        // #2178: a tap opens the details with the suggested answers.
        NavigationLink {
            XrayQuestionView(name: session.name, item: item, transport: transport) {
                guard let transport else { return }
                await XrayLists.load(name: session.name, ops: ops, over: transport, tabs: [.questions],
                                     failed: { Self.failed($0, shown: &shown, unavailable: &unavailable) },
                                     settled: { shown.settle($0, final: $1, partial: $2) },   // #2259
                                     partialRows: { Self.got($0, $1, whole: false, shown: &shown, unavailable: &unavailable) },
                                     replayed: { shown.replay($0, $1, landed: $2) },
                                     staleAnswer: { shown.markStale($0, landed: $1) },   // #2262
                                     each: { Self.got($0, $1, whole: true, shown: &shown, unavailable: &unavailable) })
            }
        } label: { XrayRow(item: item) }
        if let qid = item.key, transport != nil {
            if let a = answer, a.qid == qid {
                XrayAnswerEditor(answer: $answer) { answerLine.clear() }
            } else if item.open {   // #2257: answered and dropped rows have nothing to answer
                Button("Answer") { answerLine.clear(); answer = XrayAnswer(qid: qid, asker: item.asker) }
            }
        }
    }

    /// #2097: "Send this answer to <session>?"; only its Send runs `--answer`.
    private var confirming: Binding<Bool> {
        Binding(get: { answer?.phase == .confirming },
                set: { if !$0, answer?.phase == .confirming { answer?.phase = .editing } })
    }

    private func send() {
        guard let transport, let a = answer else { return }
        answer?.phase = .sending
        answerLine.sending()
        Task {
            // #2298: the Mac's sessions now, for the asker check (none listed: the drawer's own session is told)
            let live = Set(((try? await transport.listSessions()) ?? []).map(\.name))
            guard let argv = a.argv(name: session.name, live: live) else { return }
            let r = await XrayLists.answer(argv, over: transport)
            // #2298: the Mac's way: a success closes the editor and its line goes after 6 s; a failure keeps the text
            answerLine.took(ok: r.ok, text: r.text, now: Date())
            UIAccessibility.post(notification: .announcement, argument: r.text)
            if r.ok { answer = nil } else { answer?.phase = .editing }
            if r.ok { Task { try? await Task.sleep(nanoseconds: UInt64(XrayAnswerLine.life * 1e9)); answerLine.expire(now: Date()) } }
            if r.reread {   // the follow has no questions: read them again (#2298: also after exit 5, as the Mac)
                await XrayLists.load(name: session.name, ops: ops, over: transport, tabs: [.questions],
                                     failed: { Self.failed($0, shown: &shown, unavailable: &unavailable) },
                                     settled: { shown.settle($0, final: $1, partial: $2) },   // #2259
                                     partialRows: { Self.got($0, $1, whole: false, shown: &shown, unavailable: &unavailable) },
                                     replayed: { shown.replay($0, $1, landed: $2) },
                                     staleAnswer: { shown.markStale($0, landed: $1) },   // #2262
                                     each: { Self.got($0, $1, whole: true, shown: &shown, unavailable: &unavailable) })
            }
        }
    }

    /// #2096: a Prompts or Search row pushes its chapter, a Refs row its mentions.
    @ViewBuilder private func link(_ kind: XrayTab, _ item: XrayItem) -> some View {
        if let transport, let key = item.key {
            NavigationLink {
                if kind == .refs {
                    XrayRefView(name: session.name, ref: item, transport: transport)
                } else {
                    XrayChapterView(name: session.name, anchor: key, title: item.title, transport: transport, answered: item.answered)
                }
            } label: { XrayRow(item: item) }
        } else {
            XrayRow(item: item)
        }
    }

    private var searchSection: some View {
        Section {
            TextField("Search this session", text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit {
                    guard let q = XrayCorpus.query(query), let transport else { return }
                    Task {
                        search.start(q)
                        search.end(q, await XrayCorpus.runSearch(name: session.name, query: q, over: transport))
                    }
                }
            Self.noteView(search.note)
            if search.failed {
                Text("Search failed").foregroundStyle(.secondary)
            } else if let hits = search.hits {
                if hits.isEmpty { Text("No matches.").foregroundStyle(.secondary) }
                ForEach(Array(zip(XrayItem.ids(hits), hits)), id: \.0) { link(.prompts, $1) }
            }
        }
    }

    /// #2299: `stale` ("10 minutes ago") dims CI and review and is the row's AX value, as the Mac's PR row.
    private func row(_ pr: SessionMeta.PR, stale: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: pr.chip).font(.caption.monospaced().weight(.medium))
                .foregroundStyle(SessionStateStyle.blocked.tint)
            if !pr.title.isEmpty { Text(verbatim: pr.title).foregroundStyle(.primary).lineLimit(2) }
            let badges = pr.badges
            if !badges.isEmpty {
                // Wrapped greedily (up to eight badges, any count or text size); never cut, never hidden.
                FlowLayout(spacing: 6) {
                    ForEach(badges, id: \.self) { b in Self.badge(b, dim: stale != nil) }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([pr.chip, pr.title, pr.statusWords].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityValue(stale.map { "Status from \($0)" } ?? "")   // #2299 (Mac #2229)
        .accessibilityHint(pr.approversText ?? "")   // #2299: the approvers, as the Mac's approvals tooltip
    }

    /// #2299 (Mac #2229): `dim` draws CI and review in the neutral ink, never green or red.
    static func badge(_ b: SessionMeta.PR.Badge, dim: Bool = false) -> some View {
        let (symbol, text, hue): (String, String, Color) = switch b {
        case .ci(.pass): ("checkmark.circle.fill", "CI", .green)
        case .ci(.fail): ("xmark.circle.fill", "CI", .red)
        case .ci(.pending): ("clock", "CI", .orange)
        case .review(.approved): ("checkmark.seal.fill", "Approved", .green)
        case .review(.changes_requested): ("exclamationmark.bubble.fill", "Changes", .red)
        case .review(.required): ("person.badge.clock", "Review", .secondary)
        case .threads(let n): ("text.bubble", SessionMeta.count(n), .secondary)
        case .approvals(let n): ("person.fill.checkmark", SessionMeta.count(n), .secondary)
        case .comments(let n): ("bubble.left", SessionMeta.count(n), .secondary)
        case .conflict: ("exclamationmark.triangle.fill", "Conflict", .red)
        case .draft: ("pencil", "Draft", .secondary)
        case .autoMerge: ("arrow.triangle.merge", "Auto-merge", .purple)
        }
        let tint = dim && SessionMeta.PR.fromStatus(b) ? Color.secondary : hue
        return BadgePill(symbol: symbol, text: text, tint: tint)
    }

    /// #2277: the icon-to-word gap and the pill's padding grow with Dynamic Type (fixed 3 pt nearly touched at AX3).
    private struct BadgePill: View {
        let symbol: String, text: String, tint: Color
        @ScaledMetric(relativeTo: .caption2) private var gap: CGFloat = 3
        @ScaledMetric(relativeTo: .caption2) private var padH: CGFloat = 6
        @ScaledMetric(relativeTo: .caption2) private var padV: CGFloat = 2

        var body: some View {
            HStack(spacing: gap) {
                Image(systemName: symbol).imageScale(.small)
                Text(verbatim: text)
            }
            .font(.caption2).lineLimit(1).fixedSize()
            .foregroundStyle(tint)
            .padding(.horizontal, padH).padding(.vertical, padV)
            .background(tint.opacity(0.12), in: Capsule())
        }
    }
}

/// The first section starts right under the pinned tabs. shortcut: iOS 16 keeps the default
/// spacing (these modifiers are iOS 17+); drop the check when the target reaches 17.
private struct TightTop: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17, *) {
            content.listSectionSpacing(.compact).contentMargins(.top, 4, for: .scrollContent)
        } else { content }
    }
}

/// #2133: leading-aligned rows of subviews that wrap at the proposed width.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    /// Frames for `sizes` wrapped at `width`; a lone oversized item still takes its own row.
    static func frames(_ sizes: [CGSize], width: CGFloat, spacing: CGFloat) -> [CGRect] {
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        return sizes.map { s in
            if x > 0, x + s.width > width { x = 0; y += rowH + spacing; rowH = 0 }
            defer { x += s.width + spacing; rowH = max(rowH, s.height) }
            return CGRect(origin: CGPoint(x: x, y: y), size: s)
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let f = Self.frames(subviews.map { $0.sizeThatFits(.unspecified) }, width: proposal.width ?? .infinity, spacing: spacing)
        return CGSize(width: f.map(\.maxX).max() ?? 0, height: f.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let f = Self.frames(subviews.map { $0.sizeThatFits(.unspecified) }, width: bounds.width, spacing: spacing)
        for (v, r) in zip(subviews, f) {
            v.place(at: CGPoint(x: bounds.minX + r.minX, y: bounds.minY + r.minY), proposal: ProposedViewSize(r.size))
        }
    }
}

private extension View {
    /// #2299 (Mac XrayCopyMenu, #2051): the PR row's long-press menu: the approvers when known (the Mac's approvals
    /// tooltip, #2289), then "Copy repo#N" (#2315). The menu is what a long-press opens, so it never opens the link; a row with
    /// neither gets no menu, as on the Mac.
    @ViewBuilder func prMenu(_ pr: SessionMeta.PR) -> some View {
        if pr.approversText != nil || pr.copyText != nil {
            contextMenu {
                // #2315: a section titled "2 approvals", one row per login, and "Copy repo#N" over the full
                // owner/repo#N, both glued: the system menu wrapped "qa-" / "alice" and "Copy qa-fake/" / "repo#N".
                if let heading = pr.approversHeading {
                    Section(heading) { ForEach(pr.approvers, id: \.self) { Text(verbatim: SessionMeta.unbroken($0)) } }
                }
                if let c = pr.copyText {
                    Button { UIPasteboard.general.string = c } label: {
                        Text(verbatim: "Copy \(SessionMeta.unbroken(pr.chip))")
                        Text(verbatim: SessionMeta.unbroken(c))
                        Image(systemName: "doc.on.doc")
                    }
                }
            }
        } else {
            self
        }
    }
}
