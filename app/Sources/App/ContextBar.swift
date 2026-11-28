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

/// #2098: the X-ray label's frame in the bar, read by the layout test.
struct XrayFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

/// #2098: the model text's frame in the bar, read by the layout test.
struct ModelFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

/// #2081: the second header row under the session's nav bar: the counts on the left, "X-ray"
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
                HStack(spacing: 3) {
                    Text("X-ray").fontWeight(.medium)
                    Image(systemName: "chevron.down").imageScale(.small)
                }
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
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(session.contextAccessibility)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
    }
}

/// #2081: the session's drawer. Only tabs with data show (#2083): the open PRs, then the X-ray
/// lists read once as it opens when the host offers `xray`; a segmented picker with two or more.
struct XrayDrawer: View {
    let session: DchSession
    var transport: SessionTransport?
    var ops: Set<SessionVerb> = []
    @State private var lists: [XrayTab: [XrayItem]] = [:]
    @State private var picked: XrayTab?
    @Environment(\.openURL) private var openURL

    var body: some View {
        let tabs = XrayTab.shown(meta: session.meta, lists: lists)
        let tab = picked.flatMap { tabs.contains($0) ? $0 : nil } ?? tabs.first
        NavigationStack {
            Group {
                if let tab {
                    List {
                        if tabs.count > 1 {
                            Picker("X-ray", selection: Binding(get: { tab }, set: { picked = $0 })) {
                                ForEach(tabs, id: \.self) { Text($0.segmentTitle).accessibilityLabel($0.title).tag($0) }   // #2102
                            }
                            .pickerStyle(.segmented)
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets())
                        }
                        if tab == .prs { prSection } else { listSection(tab) }
                    }
                } else {
                    Text("No pull requests open in this session.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("X-ray")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        .task {
            guard let transport else { return }
            await XrayLists.load(name: session.name, ops: ops, over: transport) { lists[$0] = $1 }
        }
    }

    @ViewBuilder private var prSection: some View {
        if let meta = session.meta {
            Section("Pull requests") {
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

    private func listSection(_ tab: XrayTab) -> some View {
        Section(tab.title) {
            ForEach(Array((lists[tab] ?? []).enumerated()), id: \.offset) { _, item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.title).lineLimit(2)
                    if !item.detail.isEmpty {
                        Text(verbatim: item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
    }

    private func row(_ pr: SessionMeta.PR) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: pr.chip).font(.caption.monospaced().weight(.medium))
                .foregroundStyle(SessionStateStyle.blocked.tint)
            if !pr.title.isEmpty { Text(verbatim: pr.title).foregroundStyle(.primary).lineLimit(2) }
        }
    }
}
