import SwiftUI

/// The emergency channel's screen (#2773): one Mac's messages through the Prosper server,
/// a composer with a session picker, and the outbox. Opened from Home or a channel alert.
struct ChannelScreen: View {
    let macId: String?
    @StateObject var model = ChannelModel()   // tests pass their own
    var tick = Duration.seconds(15)           // the waiting line's pace (#3750)
    @State private var opened = false         // the first answer is there or failed: until then the stored state is old
    @ObservedObject private var live = LiveStatus.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var draft = ""
    @State var picked: String?   // nil: `@name ` in the text, else the Mac's default
    @State private var now = Date()

    var body: some View {
        ScrollViewReader { proxy in
            List {
                header
                if model.needsNotifications { notificationsCard }
                ForEach(model.rows(at: now)) { row in
                    rowView(row)
                        .swipeActions {
                            if case .send(let id, _, _, _, true) = row {
                                Button("Delete", role: .destructive) { model.discard(id) }
                            }
                        }
                }
            }
            .refreshable { await model.sync(manual: true) }
            // Ids, not the count: a new session list takes the old one's place. And a refusal,
            // whose text makes its row taller.
            .onChange(of: model.rows.map(\.id) + model.state.outbox.compactMap(\.failure)) {
                if let last = model.rows.last?.id { proxy.scrollTo(last, anchor: .bottom) }
            }
        }
        .safeAreaInset(edge: .bottom) { if model.macId != nil { composer } }
        .navigationTitle(model.macName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { Task { await model.sync(manual: true) } } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Retry and refresh")
            }
        }
        .task { await model.open(macId: macId); opened = true }
        .task {
            while !Task.isCancelled {
                now = Date()
                // Not scenePhase: this task keeps the one it was started with (#3750).
                if opened, UIApplication.shared.applicationState == .active { await model.refreshIfDue() }
                try? await Task.sleep(for: tick)
            }
        }
        .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await model.sync() } } }
        .onReceive(live.$channelPing.compactMap { $0 }) { ping in
            if ping.macId == model.macId { Task { await model.refresh() } }
        }
    }

    @ViewBuilder private var header: some View {
        Section {
            if model.macs.count > 1 {
                Picker("Mac", selection: Binding(get: { model.macId ?? "" },
                                                 set: { model.select($0); Task { await model.sync() } })) {
                    ForEach(model.macs) { Text(model.name($0)).tag($0.id) }
                }
            }
            if model.macId == nil {
                Text(model.emptyText)
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("Reaches a session on \(model.macName) through the Prosper server, with or without Tailscale. "
                     + "Start with @name, or pick a session below; otherwise it goes to the Mac's default session.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let notice = model.notice { Text(notice).font(.footnote).foregroundStyle(.orange) }
        }
    }

    private var notificationsCard: some View {
        Section {
            Label("Notifications must be on", systemImage: "bell.badge").font(.headline)
            Text("The channel only takes messages from a phone that can hear back: turn on notifications to send.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Turn on notifications") { Task { await model.turnOnNotifications() } }
        }
    }

    @ViewBuilder private func rowView(_ row: ChannelRow) -> some View {
        switch row {
        case .send(_, let text, let session, let status, let queued):
            VStack(alignment: .trailing, spacing: 4) {
                if let session { Text("@\(session)").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.trailing) }
                Text(text).padding(10)
                    .background(Color.accentColor.opacity(queued ? 0.08 : 0.18), in: RoundedRectangle(cornerRadius: 14))
                Text(status).font(.caption).foregroundStyle(queued ? .orange : .secondary)
                    .multilineTextAlignment(.trailing)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        case .reply(_, let reply, let from, let time):
            VStack(alignment: .leading, spacing: 4) {
                Text([from, time].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                Text(reply.text).textSelection(.enabled).padding(10)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
            }
        case .prompt(_, let p, let from):
            VStack(alignment: .leading, spacing: 6) {
                Label("\(from ?? "A session") is asking", systemImage: "questionmark.bubble")
                    .font(.subheadline.weight(.semibold))
                if p.hidden {
                    Text("The question is hidden on the Mac.").font(.callout).foregroundStyle(.secondary)
                } else {
                    ForEach(Array(p.context.enumerated()), id: \.offset) { Text($0.element).font(.caption).foregroundStyle(.secondary) }
                    if let q = p.question { Text(q) }
                    ForEach(Array(p.options.enumerated()), id: \.offset) { _, o in
                        Text("\(o.digit). \(o.label)" + (o.detail.map { " — \($0)" } ?? "")).font(.callout)
                    }
                    ForEach(Array(p.lines.enumerated()), id: \.offset) { Text($0.element).font(.caption.monospaced()) }
                }
                Text("Answer by sending a message.").font(.caption).foregroundStyle(.secondary)
            }
        case .sessions(_, let defaultName, let sessions, let time):
            // #3785: named against the newest list (a later receipt can bring one) and this card's own.
            let newest = ChannelRow.sessions(model.state).sessions
            let known = newest + sessions.filter { s in !newest.contains { $0.name == s.name } }
            VStack(alignment: .leading, spacing: 0) {
                Text(["Sessions", time].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                if sessions.isEmpty { Text("No sessions on this Mac.").font(.callout).padding(.top, 4) }
                ForEach(sessions, id: \.name) { s in
                    Button { picked = s.name } label: {
                        Text(s.line(defaultName: defaultName, in: known)).font(.callout).multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)   // several buttons in one row: each takes its own tap
                }
            }
        case .note(_, let text):
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var composer: some View {
        let list = ChannelRow.sessions(model.state)
        let tooLong = draft.utf8.count > Channel.maxTextBytes
        // The largest text leaves a name no room beside the field: then it goes above.
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .bottom, spacing: 8))
        return VStack(alignment: .leading, spacing: 6) {
            if tooLong { Text("This message is too long (8000 bytes at most).").font(.footnote).foregroundStyle(.red) }
            layout {
                Menu { ChannelTargets(model: model, picked: $picked) } label: {
                    Label(Channel.target(picked: picked, defaultName: list.defaultName, in: list.sessions),
                          systemImage: "person.crop.circle")
                        .font(.callout).lineLimit(1).truncationMode(.middle)
                        .frame(minHeight: 36)
                }
                HStack(alignment: .bottom, spacing: 8) {
                    TextField("Message", text: $draft, axis: .vertical)
                        .lineLimit(1...6)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
                    Button {
                        let text = draft
                        draft = ""
                        Task { await model.send(text, picked: picked) }
                    } label: { Image(systemName: "arrow.up.circle.fill").font(.title).frame(minHeight: 36) }
                        .accessibilityLabel("Send")
                        .disabled(tooLong || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

/// The picker's menu: who gets the next message, and the Mac's default.
struct ChannelTargets: View {
    @ObservedObject var model: ChannelModel
    @Binding var picked: String?

    var body: some View {
        let list = ChannelRow.sessions(model.state)
        Button(Channel.defaultChoice(list.defaultName, in: list.sessions)) { picked = nil }
        ForEach(list.sessions, id: \.name) { s in
            Button(s.line(in: list.sessions)) { picked = s.name }
        }
        Divider()
        if let picked {
            Button("Make \(ChannelSession.label(of: picked, in: list.sessions)) the default") {
                Task { await model.send("Set as default", picked: picked, setDefault: true) }
            }
        }
        Button("Refresh session list") { Task { await model.requestList() } }
    }
}
