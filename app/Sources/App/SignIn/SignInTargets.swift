import SwiftUI

/// #3584: the targets of this phone, in one file in the app's own folder: the keyboards, the widget, the share sheet and the Safari
/// extension do not see it. In the phone's backup, and not readable while the phone is locked.
struct SignInTargetStore: Sendable {
    enum Failure: Error { case unreadable, damaged, taken }

    /// Not readable while the phone is locked.
    static let writing: Data.WritingOptions = [.atomic, .completeFileProtection]

    var file = URL.applicationSupportDirectory.appendingPathComponent("SignInTargets.json")

    /// A file that cannot be read is an error and never an empty list: a save after that would take the targets away.
    func load() throws -> [SignInTarget.Raw] {
        let data: Data
        do { data = try Data(contentsOf: file) } catch CocoaError.fileReadNoSuchFile { return [] } catch { throw Failure.unreadable }
        do { return try JSONDecoder().decode([SignInTarget.Raw].self, from: data) } catch { throw Failure.damaged }
    }

    /// Checked again each time: the rules can grow with an update. nil: this phone has none of that name.
    func target(_ name: String) throws -> SignInTarget? {
        try load().first { $0.name == name }.map { try SignInTarget($0, for: name) }
    }

    /// Only a checked target. `old`: the name it had before the edit.
    func save(_ target: SignInTarget, replacing old: String? = nil) throws {
        var all = try load()
        guard !all.contains(where: { $0.name == target.raw.name && $0.name != old }) else { throw Failure.taken }
        if let at = all.firstIndex(where: { $0.name == old }) { all[at] = target.raw } else { all.append(target.raw) }
        try write(all)
    }

    func delete(_ name: String) throws { try write(load().filter { $0.name != name }) }

    /// Only after the person said so: the way out of a damaged file.
    func deleteAll() throws { try write([]) }

    private func write(_ all: [SignInTarget.Raw]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(all).write(to: file, options: Self.writing)
    }
}

/// #3584: a target while the person makes or changes it. Nothing of it is good before `checked`.
struct SignInTargetDraft: Equatable, PasskeyPrivate {
    /// "Signs in with: Google". The hosts of Google's page are a first draft, as those of OpenAI are (#3257 finishes both).
    static let google = (signin: "accounts.google.com", parts: "www.gstatic.com")
    static let openAI = SignInTarget.Raw(name: "openai-admin", start: "https://admin.openai.com/", sites: ["admin.openai.com"],
                                         signin: ["auth.openai.com", google.signin],
                                         parts: ["auth-cdn.oaistatic.com", "openaiapi-site.azureedge.net", "api.openai.com", "challenges.cloudflare.com", google.parts])

    /// The name an agent asked for. Nothing else ever comes from it, and it cannot be changed.
    let asked: String?
    var name: String, start = ""
    /// One host on a line.
    var sites = "", signin = Self.google.signin, parts = Self.google.parts

    var sizes: KeyValuePairs<String, Int> { ["start": start.utf8.count] }

    init(asked: String? = nil) { (self.asked, name) = (asked, asked ?? "") }

    init(_ raw: SignInTarget.Raw) {
        (asked, name, start) = (nil, raw.name, raw.start)
        (sites, signin, parts) = (raw.sites.joined(separator: "\n"), raw.signin.joined(separator: "\n"), raw.parts.joined(separator: "\n"))
    }

    /// The site and the name come from the address. One that is refused changes nothing.
    mutating func paste(_ text: String) throws(SignInTarget.Refusal) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let host = SignInTarget.host(ofStart: text) else { throw .start }
        _ = try SignInTarget(.init(name: "a", start: text, sites: [host], signin: [], parts: []), for: "a")
        let before = SignInTarget.host(ofStart: start)
        sites = ([host] + Self.hosts(sites).filter { $0 != host && $0 != before }).joined(separator: "\n")
        if asked == nil, name.isEmpty || name == before.map(Self.name) { name = Self.name(host) }
        start = text
    }

    func checked() throws(SignInTarget.Refusal) -> SignInTarget {
        let raw = SignInTarget.Raw(name: name, start: start, sites: Self.hosts(sites), signin: Self.hosts(signin), parts: Self.hosts(parts))
        return try SignInTarget(raw, for: asked ?? name)
    }

    /// "admin.shop.example" gives "admin-shop".
    private static func name(_ host: String) -> String { String(host.split(separator: ".").dropLast().joined(separator: "-").prefix(64)) }
    private static func hosts(_ text: String) -> [String] { text.split { $0.isWhitespace || $0 == "," }.map(String.init) }
}

/// #3584: the rows of Settings, Sign-ins for the targets. A tap changes one, a swipe deletes it.
struct SignInTargetSection: View {
    let store: SignInTargetStore
    /// nil: not read yet.
    @State private var targets: [SignInTarget.Raw]?
    @State private var failure: SignInTargetStore.Failure?
    @State private var asksToDelete = false

    var body: some View {
        Section {
            if let failure {
                Text("Your targets could not be read. Nothing in them was changed.").font(.footnote).foregroundStyle(.red)
                Button("Try Again", action: load)
                if failure == .damaged {
                    Button("Delete All Targets", role: .destructive) { asksToDelete = true }
                        .confirmationDialog("Delete all targets?", isPresented: $asksToDelete, titleVisibility: .visible) {
                            Button("Delete All Targets", role: .destructive) { change { try store.deleteAll() } }
                        }
                }
            } else if let targets {
                ForEach(targets, id: \.name) { raw in
                    NavigationLink { SignInTargetForm(store: store, original: raw) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: SignInNames.plain(raw.name))
                            if (try? SignInTarget(raw, for: raw.name)) != nil {
                                SignInHost(host: SignInTarget.host(ofStart: raw.start) ?? "", style: .subheadline)
                            } else {
                                Text("Prosper does not take this target any more. Check its hosts.").font(.footnote).foregroundStyle(.red)
                            }
                        }
                    }
                }
                .onDelete { rows in change { for row in rows { try store.delete(targets[row].name) } } }
                NavigationLink("Add Target") { SignInTargetForm(store: store) }
            }
        } header: {
            Text("Targets")
        } footer: {
            Text("A target is a site that an agent may ask you to sign in to. The agent asks for it by its name.")
        }
        .onAppear(perform: load)   // and back from the form
    }

    private func load() {
        do { (targets, failure) = (try store.load(), nil) } catch { failure = error as? SignInTargetStore.Failure ?? .unreadable }
    }

    private func change(_ edit: () throws -> Void) {
        try? edit()
        load()   // what the file has now, also when the edit failed
    }
}

/// #3584: the system's paste button, 44 points high. SwiftUI's PasteButton has 34 and keeps them.
struct SignInPaste: UIViewRepresentable {
    let paste: @MainActor (String) -> Void

    final class Target: UIResponder {
        var paste: @MainActor (String) -> Void = { _ in }
        override func paste(itemProviders: [NSItemProvider]) {
            _ = itemProviders.first { $0.canLoadObject(ofClass: String.self) }?.loadObject(ofClass: String.self) { [weak self] text, _ in
                Task { @MainActor in self?.paste(text ?? "") }
            }
        }
    }

    func makeCoordinator() -> Target {
        let target = Target()
        target.pasteConfiguration = UIPasteConfiguration(forAccepting: NSString.self)
        return target
    }

    func makeUIView(context: Context) -> UIPasteControl {
        let button = UIPasteControl()
        button.target = context.coordinator
        return button
    }

    func updateUIView(_ button: UIPasteControl, context: Context) { context.coordinator.paste = paste }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIPasteControl, context: Context) -> CGSize? {
        let size = uiView.intrinsicContentSize
        return CGSize(width: size.width, height: max(44, size.height))
    }
}

/// #3584: a new target, or one to change. Save is off while SignInTarget refuses it.
struct SignInTargetForm: View {
    let store: SignInTargetStore
    private let original: String?
    @Environment(\.dismiss) private var dismiss
    @State private var draft: SignInTargetDraft
    @State private var refusedPaste: SignInTarget.Refusal?
    @State private var saveFailed: String?

    /// `asked`: the name an agent asked for, when the phone has no such target.
    init(store: SignInTargetStore, asked: String? = nil, original: SignInTarget.Raw? = nil, draft: SignInTargetDraft? = nil) {
        (self.store, self.original) = (store, original?.name)
        _draft = State(initialValue: draft ?? original.map(SignInTargetDraft.init) ?? SignInTargetDraft(asked: asked))
    }

    /// Not when an agent asked for another name, and only once.
    private var offersOpenAI: Bool {
        let name = SignInTargetDraft.openAI.name
        return original == nil && [nil, name].contains(draft.asked) && (try? store.load().contains { $0.name == name }) == false
    }

    var body: some View {
        let checked = Result { try draft.checked() }
        Form {
            if offersOpenAI {
                Section {
                    Button { save(Result { try SignInTarget(SignInTargetDraft.openAI, for: SignInTargetDraft.openAI.name) }) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("OpenAI Admin")
                            SignInHost(host: "admin.openai.com", style: .subheadline)
                        }
                    }
                    .accessibilityLabel("Add OpenAI Admin, admin.openai.com")
                } footer: {
                    Text("Ready to use. Signs in with Google.")
                }
            }
            Section {
                // The system's own button: iOS asks nothing, and the clipboard is read on the tap alone.
                SignInPaste { text in
                    do throws(SignInTarget.Refusal) { try draft.paste(text); refusedPaste = nil } catch { refusedPaste = error }
                }
                if !draft.start.isEmpty { SignInHost(host: draft.start, style: .body) }
                if let refusedPaste { Text(refusedPaste.text).font(.footnote).foregroundStyle(.red) }
            } header: {
                Text("Start address")
            } footer: {
                Text("Copy the address of the site's first page, then paste it here.")
            }
            if !draft.start.isEmpty {
                Section {
                    LabeledContent("Name") {
                        if let asked = draft.asked {
                            Text(verbatim: SignInNames.plain(asked))
                        } else {
                            TextField("Required", text: $draft.name).textInputAutocapitalization(.never).autocorrectionDisabled()
                        }
                    }
                    if draft.signin.contains(SignInTargetDraft.google.signin) { LabeledContent("Signs in with", value: "Google") }
                    DisclosureGroup("More hosts") {
                        hosts("Sites the agent may use", $draft.sites)
                        hosts("Sites that sign you in", $draft.signin)
                        hosts("Sites that send parts of a page", $draft.parts)
                    }
                } footer: {
                    if let saveFailed { Text(saveFailed).foregroundStyle(.red) }
                    else if case .failure(let error) = checked { Text((error as? SignInTarget.Refusal)?.text ?? "").foregroundStyle(.red) }
                    else { Text("The agent asks for the target by this name.") }
                }
            }
        }
        .onChange(of: draft) { saveFailed = nil }
        .navigationTitle(original == nil ? "Add Target" : "Edit Target")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save(checked) }.disabled((try? checked.get()) == nil)
            }
        }
    }

    private func hosts(_ title: String, _ text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("None", text: text, axis: .vertical)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.asciiCapable)
                .accessibilityLabel(title)
        }
    }

    private func save(_ target: Result<SignInTarget, Error>) {
        do { try store.save(target.get(), replacing: original); dismiss() }
        catch SignInTargetStore.Failure.taken { saveFailed = "Another target has this name." }
        catch { saveFailed = "The target could not be saved." }
    }
}
