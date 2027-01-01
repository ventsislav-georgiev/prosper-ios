import SwiftUI

/// #2945: what the session list shows in place of the sessions when a Mac did not prove its key
/// (`TransportError.keyCard`). `actions` come before Close: the way to pair again goes there.
struct KeyCard<Actions: View>: View {
    let card: (title: String, text: [String])
    let close: () -> Void
    @ViewBuilder let actions: Actions
    @State private var showHelp = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(card.title, systemImage: "exclamationmark.shield").font(.headline)
            ForEach(card.text, id: \.self) { Text($0).font(.callout) }
            Button("What does this mean?") { showHelp = true }.font(.callout)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { actions; Button("Close", action: close) }.fixedSize()
                VStack(alignment: .leading, spacing: 10) { actions; Button("Close", action: close) }
            }
            .buttonStyle(.bordered)
        }
        .buttonStyle(.borderless)   // each its own tap, not the row's
        .padding(.vertical, 4)
        .sheet(isPresented: $showHelp) { HelpView() }
    }
}

/// #2945: said once, after Forget, when the Mac came back with another key.
struct NewKeyAlert: ViewModifier {
    @ObservedObject var store: MachineStore
    let id: UUID?

    static let title = "This Mac has a new key"
    static func text(_ label: String) -> String {
        "“\(label)” now uses another key than the one you forgot. Prosper keeps the new one. If nobody erased or replaced this Mac or made a new key on it, something else may be answering in its place: check in the Tailscale app which machine has its address."
    }

    private var mac: Machine? { store.machines.first { $0.id == id && $0.keys?.isNew == true } }

    func body(content: Content) -> some View {
        content.alert(Self.title, isPresented: Binding(get: { mac != nil }, set: { if !$0 { read() } })) {
            Button("OK") { read() }
        } message: { Text(Self.text(mac?.label ?? "")) }
    }

    private func read() {
        if let id { store.update(id) { $0.keys?.isNew = nil } }
    }
}

/// #2945: Edit's key line, and the way to its Forget page.
struct KeySection: View {
    @ObservedObject var store: MachineStore
    let id: UUID
    let pair: (PairModel.Start) -> Void   // #3598
    let forget: () -> Void

    static func line(_ m: Machine) -> String {
        switch m.key?.state {
        case .confirmed?: return "Key: confirmed"
        case .seen?: return "Key: seen, not confirmed"
        case nil:
            if m.keys?.forgotten != nil { return "Key: forgotten" }
            return m.server == "dch" ? "Key: not offered by dch" : "Key: not offered"
        }
    }
    static let held = "Clipboard sync, the keyboards' clips and Commands are off for this Mac until its key is seen again."
    static let turnOn = "Turn On Without a Key"
    static func pairs(_ m: Machine) -> Bool { m.key?.state != .confirmed && m.server != "dch" }

    var body: some View {
        if let m = store.machines.first(where: { $0.id == id }) {
            Section {
                Text(Self.line(m))
                if Self.pairs(m) { PairButtons(pair: pair) }
                if m.key != nil { Button("Forget This Mac's Key", role: .destructive, action: forget) }
                if m.keys?.held == true { Button(Self.turnOn) { store.update(id) { $0.keys?.held = nil } } }
            } footer: {
                let text = [m.keys?.held == true ? Self.held : nil, m.key?.state == .seen ? PairText.confirm : nil].compactMap { $0 }
                if !text.isEmpty { Text(text.joined(separator: "\n")) }
            }
        }
    }
}

/// #3598: the two ways to pair; no camera on the Mac.
struct PairButtons: View {
    let pair: (PairModel.Start) -> Void
    var body: some View {
        if PairText.scans { Button("Scan Code") { pair(.scan) } }
        Button("Type Code") { pair(.type) }
    }
}

/// #2945: a page of its own, never offered where a wrong key is reported: the person types the Mac's name.
struct ForgetKeyPage: View {
    @ObservedObject var store: MachineStore
    let id: UUID
    @State private var typed = ""
    @State private var untold: String?   // #3585: the Mac may not have heard it
    @Environment(\.dismiss) private var dismiss
    private var leaves: Bool { store.leaving.contains(id) }

    static func warning(_ label: String) -> String {
        "Do this only when you know why “\(label)” shows another key: it was erased or replaced, or someone made a new key on it. If you do not know, leave it: something could be posing as your Mac."
    }
    static func after(_ label: String) -> String {
        "Prosper then connects to “\(label)” without a key until it has seen one again. Until then clipboard sync, the keyboards' clips and Commands stay off for it."
    }

    /// Forgiving about case, spaces and the apostrophe the keyboard picks, not about the name.
    static func matches(_ typed: String, _ name: String) -> Bool {
        func plain(_ s: String) -> String {
            s.replacingOccurrences(of: "’", with: "'").split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        }
        return !plain(name).isEmpty && plain(typed) == plain(name)
    }

    var body: some View {
        if let m = store.machines.first(where: { $0.id == id }) {
            List {
                Section { Text(Self.warning(m.label)) } footer: { Text(Self.after(m.label)) }
                Section("Type “\(m.label)” to go on") {
                    TextField(m.label, text: $typed).autocorrectionDisabled().textInputAutocapitalization(.never)
                    Button(leaves ? "Forgetting…" : "Forget Key", role: .destructive) {
                        Task { if await store.leave(id, .forgetKey) { untold = m.label } else { dismiss() } }   // #3585
                    }
                    .disabled(leaves || !Self.matches(typed, m.label))
                }
            }
            .navigationTitle("Forget This Mac's Key")
            .navigationBarBackButtonHidden(leaves)   // what it came to is said here
            .alert("The Mac was not told", isPresented: Binding(get: { untold != nil }, set: { if !$0 { untold = nil } })) {
                Button("OK") { dismiss() }
            } message: { Text(MachineStore.untoldText(untold ?? "")) }
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
