import SwiftUI

/// #2084: the New session form (an alert before): the name, a Group picker while the host lists
/// `create_group`, and a create's error inline, the form staying open (the Mac's #2063).
struct NewSessionForm: View {
    let host: String
    let transport: SessionTransport
    let sessions: [String]              // the listed names, for the agent's taken check
    let groups: [SessionGroup]?         // the list's groups; nil hides the picker
    @State var group: String?           // the chosen group's name; nil is Automatic
    /// The session to open once the form has gone.
    let done: (DchSession) -> Void
    @State private var name = ""
    @State private var error: String?
    @State private var busy = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name (optional)", text: $name)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } footer: {
                    // The error lives here (#2110): under the buttons it sat behind the keyboard;
                    // in the name footer it stays visible and moves nothing.
                    if let error { Text(error).foregroundStyle(.red) }
                    else { Text("Opens a fresh dch session on \(host).") }
                }
                if let groups {
                    Picker("Group", selection: $group) {
                        Text(Self.automatic(name, groups)).tag(String?.none)
                        ForEach(Self.choices(groups), id: \.id) { Text($0.name).tag(Optional($0.name)) }
                    }
                }
                Section {
                    Button("Create") { Task { await create(agent: false) } }
                    Button("Create agent session") { Task { await create(agent: true) } }
                        .disabled(AgentCommand.taken(name, in: sessions) != nil)
                }
                .disabled(busy)
            }
            .navigationTitle("New session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                if busy { ToolbarItem(placement: .topBarTrailing) { ProgressView() } }
            }
        }
        // Full height, no .medium detent (#2084): the keyboard raised a medium sheet to large, and
        // after a session opened from the form and back, a later sheet was drawn raised while its
        // touch geometry stayed at medium (QA's AX frames: the inset medium card), so Create and
        // the Group row sat under the keyboard for touches and did nothing; Cancel, above it, did.
    }

    /// Without a group, Create opens the name and its attach creates it (as before); with one, or
    /// for the agent, a 0x02 create runs first and its error stays here.
    private func create(agent: Bool) async {
        if agent, transport is DemoTransport { return finish(DchSession(name: "claude", alias: "claude (sample)")) }
        if agent, let taken = AgentCommand.taken(name, in: sessions) {
            error = "A session named \(taken) already exists, so the agent command would not run."
            return
        }
        let typed = name.trimmingCharacters(in: .whitespaces)
        let name = typed.isEmpty ? "ses-\(String(Int(Date().timeIntervalSince1970), radix: 36))" : typed
        guard agent || group != nil else { return finish(DchSession(name: name, alias: nil)) }
        busy = true
        defer { busy = false }
        do {
            let group = group
            finish(DchSession(name: try await withDeadline(seconds: 8) { [transport] in
                try await Self.spawn(agent: agent, name: name, group: group, on: transport)
            }, alias: nil))
        } catch {
            guard !isCancellation(error) else { return }
            self.error = error.localizedDescription
        }
    }

    /// The one 0x02 create behind a grouped Create or Create agent session: the Settings agent
    /// command (or none: dch's `$SHELL`) and the chosen group in the same frame.
    static func spawn(agent: Bool, name: String, group: String?, on transport: SessionTransport) async throws -> String {
        let command = agent ? AgentCommand.argv(UserDefaults.standard.string(forKey: AgentCommand.key) ?? "") : []
        return try await AgentCommand.spawn(name: name, command: command, group: group, on: transport)
    }

    private func finish(_ s: DchSession) {
        done(s)
        dismiss()
    }

    /// The groups offered: not the off Sidekicks group (its fixed id with a blank pattern), nor a
    /// name dch would read as a flag (the Mac's AgentIsland.passable).
    static func choices(_ groups: [SessionGroup]) -> [SessionGroup] {
        groups.filter {
            !($0.id == "sidekicks" && $0.pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                && !$0.name.hasPrefix("-")
        }
    }

    /// Automatic's line: the group `name` lands in by the list's own split, none for a blank name.
    static func automatic(_ name: String, _ groups: [SessionGroup]) -> String {
        let typed = name.trimmingCharacters(in: .whitespaces)
        let hit = typed.isEmpty ? nil : DchSession.grouped([DchSession(name: typed, alias: nil)], groups).sections.first?.group.name
        return hit.map { "Automatic (\($0))" } ?? "Automatic"
    }

    /// The group the form opens on: the list's shown group tab when it is a choice, else Automatic.
    static func preselected(_ g: (primary: [DchSession], sections: [DchSession.Section]), tab: String?) -> String? {
        DchSession.shown(g, tab: tab).map { g.sections[$0].group }.flatMap { choices([$0]).first?.name }
    }
}
