import SwiftUI

/// #2081: one count the session screen's context bar draws: a glyph and a number.
struct ContextCount: Hashable {
    enum Glyph: Hashable { case robot, symbol(String) }
    let glyph: Glyph
    let n: Int
    let spoken: String   // "2 subagents running"
}

extension DchSession {
    /// #2081: subagents, running shells, open PRs, in that order; a zero is left out.
    var contextCounts: [ContextCount] {
        let prs = meta?.open.count ?? 0
        return [
            ContextCount(glyph: .robot, n: agents, spoken: "\(SessionMeta.words(agents, "subagent")) running"),
            ContextCount(glyph: .symbol("apple.terminal"), n: shells ?? 0, spoken: "\(SessionMeta.count(shells ?? 0)) running \(shells == 1 ? "shell" : "shells")"),
            ContextCount(glyph: .symbol("arrow.triangle.pull"), n: prs, spoken: SessionMeta.words(prs, "open pull request")),
        ].filter { $0.n > 0 }
    }

    /// #2098: the model and effort when they differ from the Mac's default ("opus · high"); nil when neither.
    var contextModelText: String? {
        let parts = [model, effort.map { model == nil ? "\($0) effort" : $0 }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// #2081: what VoiceOver reads for the whole bar. #2098: the model and effort sit before "X-ray".
    var contextAccessibility: String {
        let mine = [model.map { "model \($0)" }, effort.map { "\($0) effort" }].compactMap { $0 }
        return (contextCounts.map(\.spoken) + [mine.isEmpty ? nil : mine.joined(separator: ", ")].compactMap { $0 } + ["X-ray"]).joined(separator: ", ")
    }

    /// #2081: the list's current row for this session; this one when the list no longer has it.
    func live(in list: [DchSession]) -> DchSession {
        list.first { $0.name == name } ?? self
    }
}

/// #2098: the X-ray chevron's frame in the bar, read by the layout test.
struct XrayFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

/// #2098: the model text's frame in the bar, read by the layout test.
struct ModelFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

/// #2081: the second header row under the session's nav bar: the counts on the left, the X-ray chevron
/// at the right edge. The whole row is one button that opens the drawer.
struct ContextBar: View {
    let session: DchSession
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                ForEach(session.contextCounts, id: \.self) { c in
                    HStack(spacing: 3) {
                        switch c.glyph {
                        case .robot: RobotGlyph().foregroundStyle(SessionRow.agentsPurple)
                        case .symbol(let s): Image(systemName: s).imageScale(.small)
                        }
                        Text(verbatim: SessionMeta.count(c.n))
                    }
                    .fixedSize()
                }
                // #2098: the counts and the button are fixed-size, so this and the Spacer are the
                // only flexible views; the text takes what the counts and button leave and truncates first.
                if let m = session.contextModelText {
                    Text(verbatim: m).truncationMode(.tail)
                        .background(GeometryReader { g in
                            Color.clear.preference(key: ModelFrameKey.self, value: g.frame(in: .named("contextBar")))
                        })
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.down").imageScale(.medium).fontWeight(.semibold)
                .fixedSize()
                .foregroundStyle(.tint)
                .background(GeometryReader { g in
                    Color.clear.preference(key: XrayFrameKey.self, value: g.frame(in: .named("contextBar")))
                })
            }
            .coordinateSpace(name: "contextBar")
            .font(.footnote.monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // #2115: the element is set before the background: `.bar` runs up under the nav bar, and an
        // element taken after it spanned the nav bar (0,0,402,148) and covered the back button.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(session.contextAccessibility)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
}

/// #2081: the session's drawer. Only tabs with data show (#2083): the open PRs, then the X-ray
/// lists read once as it opens when the host offers `xray`; a segmented picker with two or more.
/// #2097: Tasks, Memory and Schedules stay live while it is open; a question can be answered.
struct XrayDrawer: View {
    let session: DchSession
    var transport: SessionTransport?
    var ops: Set<SessionVerb> = []
    @State private var lists: [XrayTab: [XrayItem]] = [:]
    @State private var picked: XrayTab?
    @State private var query = ""
    @State private var hits: [XrayItem]?
    @State private var searchFailed = false
    @State private var answer: XrayAnswer?
    @Environment(\.openURL) private var openURL

    private var xray: Bool { transport != nil && ops.contains(.ctl) && ops.contains(.xray) }

    var body: some View {
        let tabs = XrayTab.shown(meta: session.meta, lists: lists, xray: xray)
        let tab = picked.flatMap { tabs.contains($0) ? $0 : nil } ?? tabs.first
        NavigationStack {
            Group {
                if let tab {
                    List {
                        switch tab {
                        case .prs: prSection
                        case .search: searchSection
                        default: listSection(tab)
                        }
                    }
                    .modifier(TightTop())
                    .safeAreaInset(edge: .top, spacing: 0) {
                        tabBar(tabs, tab)
                            .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 4)   // 16: clears the grabber (QA R2120)
                            .background(Color(.systemGroupedBackground))
                    }
                } else {
                    Text("No pull requests open in this session.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .toolbar(.hidden, for: .navigationBar)   // root only: pushed chapter/ref views keep theirs
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .confirmationDialog("Send this answer to \(session.name)?", isPresented: confirming, titleVisibility: .visible) {
            if let argv = answer?.argv(name: session.name) {
                Button("Send") { send(argv) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: answer?.text ?? "")
        }
        .task {
            guard let transport else { return }
            async let agents: Void = XrayLists.sessionLists(name: session.name, ops: ops, over: transport) { lists[$0] = $1 }   // #2082
            await XrayLists.live(name: session.name, ops: ops, over: transport) { lists[$0] = $1 }
            await agents
        }
    }

    @ViewBuilder private var prSection: some View {
        if let meta = session.meta {
            Section {
                ForEach(Array(meta.open.enumerated()), id: \.offset) { _, pr in
                    if let url = pr.url {
                        Button { openURL(url) } label: { row(pr) }
                    } else {
                        row(pr)
                    }
                }
                if let m = meta.merged, m > 0 {
                    Text(verbatim: "+\(SessionMeta.count(m)) merged").foregroundStyle(.secondary)
                        .accessibilityLabel(SessionMeta.words(m, "merged pull request"))
                }
            }
        }
    }

    @ViewBuilder private func tabBar(_ tabs: [XrayTab], _ tab: XrayTab) -> some View {
        if tabs.count > 4 {
            capsules(tabs, tab)
        } else if tabs.count > 1 {
            Picker("X-ray tabs", selection: Binding(get: { tab }, set: { picked = $0 })) {
                ForEach(tabs, id: \.self) { Text($0.segmentTitle).accessibilityLabel($0.title).tag($0) }   // #2102
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("X-ray tabs")   // the nav title is gone
        }
    }

    /// #2096: past four tabs the segments would cut their titles: capsules wrapping onto further lines (#2133: a scroll hid Questions and Schedules).
    private func capsules(_ tabs: [XrayTab], _ tab: XrayTab) -> some View {
        FlowLayout(spacing: 6) {
            ForEach(tabs, id: \.self) { t in
                Button { picked = t } label: {
                    Text(t.segmentTitle).font(.subheadline.weight(.medium)).fixedSize()
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Capsule().fill(t == tab ? Color.accentColor : Color.secondary.opacity(0.15)))
                        .foregroundStyle(t == tab ? Color.white : Color.primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(t.title)
                .accessibilityAddTraits(t == tab ? .isSelected : [])
            }
        }
    }

    private func listSection(_ tab: XrayTab) -> some View {
        Section {
            ForEach(Array((lists[tab] ?? []).enumerated()), id: \.offset) { _, item in
                if tab == .questions {
                    question(item)
                } else if item.info != nil {   // #2119: Tasks, Memory, Schedules
                    NavigationLink {
                        XrayDetailView(name: session.name, item: item, transport: transport)
                    } label: { XrayRow(item: item) }
                } else {
                    link(tab == .refs ? .refs : .prompts, item)
                }
            }
            // The answered question left the list on its reread: its result stays here.
            if tab == .questions, let a = answer, case .done(let ok, let text) = a.phase,
               !(lists[.questions] ?? []).contains(where: { $0.key == a.qid }) {
                Text(verbatim: "\(a.qid): \(text)").foregroundStyle(ok ? Color.secondary : Color.red)
            }
        }
    }

    /// #2097: a question row; Answer opens a field under it, Send asks before anything goes out,
    /// and the result stays under the row.
    @ViewBuilder private func question(_ item: XrayItem) -> some View {
        XrayRow(item: item)
        if let qid = item.key, transport != nil {
            if let a = answer, a.qid == qid {
                switch a.phase {
                case .editing, .confirming:
                    TextField("Answer", text: Binding(get: { answer?.text ?? "" }, set: { answer?.text = $0 }), axis: .vertical)
                        .lineLimit(1...6)
                    HStack {
                        Button("Cancel", role: .cancel) { answer = nil }
                        Spacer()
                        Button("Send…") { answer?.review() }.disabled(!a.sendable)
                    }
                    .buttonStyle(.borderless)
                case .sending:
                    ProgressView()
                case .done(let ok, let text):
                    Text(verbatim: text).foregroundStyle(ok ? Color.secondary : Color.red)
                }
            } else {
                Button("Answer") { answer = XrayAnswer(qid: qid) }
            }
        }
    }

    /// #2097: "Send this answer to <session>?"; only its Send runs `--answer`.
    private var confirming: Binding<Bool> {
        Binding(get: { answer?.phase == .confirming },
                set: { if !$0, answer?.phase == .confirming { answer?.phase = .editing } })
    }

    private func send(_ argv: [String]) {
        guard let transport else { return }
        answer?.phase = .sending
        Task {
            let r = await XrayLists.answer(argv, over: transport)
            answer?.phase = .done(ok: r.ok, text: r.text)
            if r.ok {   // the follow has no questions: read them again
                await XrayLists.load(name: session.name, ops: ops, over: transport, tabs: [.questions]) { lists[$0] = $1 }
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
                    XrayChapterView(name: session.name, anchor: key, title: item.title, transport: transport)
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
                        hits = nil
                        searchFailed = false
                        hits = await XrayCorpus.runSearch(name: session.name, query: q, over: transport)
                        searchFailed = hits == nil
                    }
                }
            if searchFailed {
                Text("Search failed").foregroundStyle(.secondary)
            } else if let hits {
                if hits.isEmpty { Text("No matches.").foregroundStyle(.secondary) }
                ForEach(Array(hits.enumerated()), id: \.offset) { link(.prompts, $1) }
            }
        }
    }

    private func row(_ pr: SessionMeta.PR) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: pr.chip).font(.caption.monospaced().weight(.medium))
                .foregroundStyle(SessionStateStyle.blocked.tint)
            if !pr.title.isEmpty { Text(verbatim: pr.title).foregroundStyle(.primary).lineLimit(2) }
            let badges = pr.badges
            if !badges.isEmpty {
                // One line when they all fit, else two (six badges are wider than a phone); never cut, never hidden.
                ViewThatFits(in: .horizontal) {
                    Self.badgeLine(badges)
                    VStack(alignment: .leading, spacing: 4) {
                        Self.badgeLine(Array(badges.prefix(3)))
                        Self.badgeLine(Array(badges.dropFirst(3)))
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([pr.chip, pr.title, pr.statusWords].filter { !$0.isEmpty }.joined(separator: ", "))
    }

    private static func badgeLine(_ badges: [SessionMeta.PR.Badge]) -> some View {
        HStack(spacing: 6) { ForEach(badges, id: \.self) { badge($0) } }
    }

    private static func badge(_ b: SessionMeta.PR.Badge) -> some View {
        let (symbol, text, tint): (String, String, Color) = switch b {
        case .ci(.pass): ("checkmark.circle.fill", "CI", .green)
        case .ci(.fail): ("xmark.circle.fill", "CI", .red)
        case .ci(.pending): ("clock", "CI", .orange)
        case .review(.approved): ("checkmark.seal.fill", "Approved", .green)
        case .review(.changes_requested): ("exclamationmark.bubble.fill", "Changes", .red)
        case .review(.required): ("person.crop.circle.badge.questionmark", "Review", .secondary)
        case .threads(let n): ("bubble.left.and.bubble.right", SessionMeta.count(n), .secondary)
        case .conflict: ("arrow.triangle.branch", "Conflict", .red)
        case .draft: ("pencil", "Draft", .secondary)
        case .autoMerge: ("arrow.triangle.merge", "Auto-merge", .purple)
        }
        return HStack(spacing: 3) {
            Image(systemName: symbol).imageScale(.small)
            Text(verbatim: text)
        }
        .font(.caption2).lineLimit(1).fixedSize()
        .foregroundStyle(tint)
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(tint.opacity(0.12), in: Capsule())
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
