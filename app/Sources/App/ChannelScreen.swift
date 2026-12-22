import SwiftUI

/// The emergency channel's screen (#2773): one Mac's messages through the Prosper server,
/// a composer with a session picker, and the outbox. Opened from Home or a channel alert.
struct ChannelScreen: View {
    let macId: String?
    @StateObject private var model = ChannelModel()
    @ObservedObject private var live = LiveStatus.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var draft = ""
    @State private var picked: String?   // nil: `@name ` in the text, else the Mac's default

    var body: some View {
        ScrollViewReader { proxy in
            List {
                header
                if model.needsNotifications { notificationsCard }
                ForEach(model.rows) { row in
                    rowView(row)
                        .swipeActions {
                            if case .send(let id, _, _, _, true) = row {
                                Button("Delete", role: .destructive) { model.discard(id) }
                            }
                        }
                }
                Color.clear.frame(height: 1).id("end").listRowBackground(Color.clear)
            }
            .refreshable { await model.sync(manual: true) }
            .onChange(of: model.rows.count) { proxy.scrollTo("end", anchor: .bottom) }
        }
        .safeAreaInset(edge: .bottom) { composer }
        .navigationTitle(model.macName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { Task { await model.sync(manual: true) } } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Retry and refresh")
            }
        }
        .task { await model.open(macId: macId) }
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
                    ForEach(model.macs) { Text($0.name).tag($0.id) }
                }
            }
            if model.macId == nil {
                Text("No Mac has the channel on. Turn it on in Prosper's Settings on the Mac.")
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
                if let session { Text("@\(session)").font(.caption).foregroundStyle(.secondary) }
                Text(text).padding(10)
                    .background(Color.accentColor.opacity(queued ? 0.08 : 0.18), in: RoundedRectangle(cornerRadius: 14))
                Text(status).font(.caption).foregroundStyle(queued ? .orange : .secondary)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        case .reply(_, let reply, let time):
            VStack(alignment: .leading, spacing: 4) {
                Text([reply.session?.label, time].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                Text(reply.text).textSelection(.enabled).padding(10)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
            }
        case .prompt(_, let p):
            VStack(alignment: .leading, spacing: 6) {
                Label("\(p.session?.label ?? "A session") is asking", systemImage: "questionmark.bubble")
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
        case .note(_, let text):
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var composer: some View {
        let list = ChannelRow.sessions(model.state)
        let tooLong = draft.utf8.count > Channel.maxTextBytes
        return VStack(alignment: .leading, spacing: 6) {
            if tooLong { Text("This message is too long (8000 bytes at most).").font(.footnote).foregroundStyle(.red) }
            HStack(alignment: .bottom, spacing: 8) {
                Menu {
                    Button("Default session" + (list.defaultName.map { " (\($0))" } ?? "")) { picked = nil }
                    ForEach(list.sessions, id: \.name) { s in
                        Button("\(s.label)" + (s.state.map { " · \($0)" } ?? "")) { picked = s.name }
                    }
                    Divider()
                    if let picked {
                        Button("Make \(picked) the default") {
                            Task { await model.send("Set as default", picked: picked, setDefault: true) }
                        }
                    }
                    Button("Refresh session list") { Task { await model.requestList() } }
                } label: {
                    Label(picked.map { "@\($0)" } ?? "Default", systemImage: "person.crop.circle")
                        .font(.callout).lineLimit(1)
                }
                .disabled(model.macId == nil)
                TextField("Message", text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
                Button {
                    let text = draft
                    draft = ""
                    Task { await model.send(text, picked: picked) }
                } label: { Image(systemName: "arrow.up.circle.fill").font(.title) }
                    .accessibilityLabel("Send")
                    .disabled(model.macId == nil || tooLong || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }
}
