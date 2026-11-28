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

    /// #2081: what VoiceOver reads for the whole bar.
    var contextAccessibility: String {
        (contextCounts.map(\.spoken) + ["X-ray"]).joined(separator: ", ")
    }

    /// #2081: the list's current row for this session; this one when the list no longer has it.
    func live(in list: [DchSession]) -> DchSession {
        list.first { $0.name == name } ?? self
    }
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
                }
                Spacer(minLength: 8)
                HStack(spacing: 3) {
                    Text("X-ray").fontWeight(.medium)
                    Image(systemName: "chevron.down").imageScale(.small)
                }
                .foregroundStyle(.tint)
            }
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

/// #2081: the session's drawer. Only tabs with data show; for now that is the open PRs.
struct XrayDrawer: View {
    let session: DchSession
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            Group {
                if let meta = session.meta, !meta.open.isEmpty || (meta.merged ?? 0) > 0 {
                    List {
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
    }

    private func row(_ pr: SessionMeta.PR) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: pr.chip).font(.caption.monospaced().weight(.medium))
                .foregroundStyle(SessionStateStyle.blocked.tint)
            if !pr.title.isEmpty { Text(verbatim: pr.title).foregroundStyle(.primary).lineLimit(2) }
        }
    }
}
