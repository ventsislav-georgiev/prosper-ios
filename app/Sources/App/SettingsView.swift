import SwiftUI

/// What "Create agent session" runs, set in Settings. Blank means the default.
enum AgentCommand {
    static let key = "agentCommand"
    static let defaultCommand = "headroom wrap claude --chrome"

    /// The argv dch spawns for `setting`. dch execs it without a shell, on the GUI app's
    /// PATH and in its cwd `/`, and drops the session when it exits. So: the user's
    /// `$SHELL` as a login, interactive shell (PATH and aliases from the rc files), `cd`
    /// home (`builtin`, past any `cd` function from the rc files, such as zoxide's), the
    /// command `eval`ed from `$1` (passed as an argument, never quoted into the script),
    /// then `exec` a login shell so the session stays at a prompt. A Ctrl-C that
    /// kills the agent would abort that `exec`; `trap : INT` needs to be a handler, since
    /// an ignore (`trap '' INT`) doesn't stop it.
    static func argv(_ setting: String) -> [String] {
        let typed = plain(setting.trimmingCharacters(in: .whitespacesAndNewlines))
        let shell = "\"${SHELL:-/bin/zsh}\""
        return ["/bin/sh", "-c",
                "exec \(shell) -lic 'builtin cd; trap : INT; eval \"$1\"; exec \"$0\" -l' \(shell) \"$1\"",
                "sh", typed.isEmpty ? defaultCommand : typed]
    }

    /// Undo smart punctuation: the iOS keyboard (and Catalyst's substitutions) type
    /// `--` as `—`, `...` as `…` and quotes as curly ones, even with autocorrection off.
    static func plain(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{2014}", with: "--")
            .replacingOccurrences(of: "\u{2026}", with: "...")
            .replacingOccurrences(of: "[\u{201C}\u{201D}\u{201E}]", with: "\"", options: .regularExpression)
            .replacingOccurrences(of: "[\u{2018}\u{2019}]", with: "'", options: .regularExpression)
    }

    /// The session `name` would attach to, as listed: dch names ignore case, so `Demo`
    /// attaches to a running `demo` and the agent command never runs. Nil when free or blank.
    static func taken(_ name: String, in sessions: [String]) -> String? {
        let typed = name.trimmingCharacters(in: .whitespaces)
        guard !typed.isEmpty else { return nil }
        return sessions.first { $0.caseInsensitiveCompare(typed) == .orderedSame }
    }

    /// Create the agent session `name` and detach once it has drawn. dch's master exists
    /// from the first output on (17-164 ms after spawn); a client closed sooner leaves no
    /// session. Closing only detaches: the session keeps running for the attach that follows.
    static func start(_ setting: String, name: String, on transport: SessionTransport) async throws -> String {
        try await spawn(name: name, command: argv(setting), group: nil, on: transport)
    }

    /// #2084: `start`'s create for any `command` (empty: dch's `$SHELL`) in `group`; a refusal
    /// (no_group among them) throws before any session opens.
    /// #2110: with a group, dch 1.204's child re-checks it before its session draws; a group
    /// deleted in between ends the create with the child's stderr line (0x10), then serve's
    /// 0x13 no_group once it reaps the child (its loop polls every 100 ms). dch sends no
    /// "re-check passed", so a grouped create reads on for `groupGrace` past the first output.
    static func spawn(name: String, command: [String], group: String?, on transport: SessionTransport) async throws -> String {
        let stream = try await transport.create(name: name, command: command, cols: 80, rows: 24, group: group)
        for await _ in stream.output { break }
        if group != nil, stream.refusal == nil {
            let drain = Task { for await _ in stream.output {} }   // ends at the FIN after a late 0x13
            let end = ContinuousClock.now + groupGrace
            while ContinuousClock.now < end, stream.refusal == nil, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
            }
            drain.cancel()
        }
        stream.close()
        if let msg = stream.refusal { throw TransportError.server(msg) }   // 0x13: no session made
        return name
    }

    /// How long a grouped create waits past its first output for a late no_group: 5x serve's poll.
    static let groupGrace: Duration = .milliseconds(500)
}

/// Account settings (PLAN §3 / §6.3): sign in/out and the mandatory in-app Delete
/// Account (Apple 5.1.1(v)). Reachable from Home. Signing in is only needed for
/// Remote Wake and live status — everything else works signed-out. Below them, the live
/// status switch (`LiveStatus`), the Prosper keyboard's switches (`KeyboardSettings`),
/// the agent command (`AgentCommand`) and the session rows' details (`RowDetails`).
struct SettingsView: View {
    @ObservedObject var account: AccountStore
    @ObservedObject var machines: MachineStore
    @ObservedObject var signIn: SignInModel
    @ObservedObject private var live = LiveStatus.shared
    @State private var showLogin = false
    @State private var confirmDelete = false
    @State private var busy = false
    @State private var notificationsOff = false
    @State private var error: String?
    /// #973: without Full Access iOS gives the keyboard no App Group, so none of these reach it.
    static let keyboardFullAccessNote = "In other apps, the Prosper keyboard uses these only with Full Access."
    // Keyboard, in the App Group the keyboards read (`KeyboardSettings`).
    @AppStorage(KeyboardSettings.Key.autoCapitalization, store: KeyboardSettings.store())
    private var autoCapitalization = KeyboardSettings().autoCapitalization
    @AppStorage(KeyboardSettings.Key.autoCorrection, store: KeyboardSettings.store())
    private var autoCorrection = KeyboardSettings().autoCorrection
    @AppStorage(KeyboardSettings.Key.capsLock, store: KeyboardSettings.store())
    private var capsLock = KeyboardSettings().capsLock
    @AppStorage(KeyboardSettings.Key.predictiveText, store: KeyboardSettings.store())
    private var predictiveText = KeyboardSettings().predictiveText
    @AppStorage(KeyboardSettings.Key.characterPreview, store: KeyboardSettings.store())
    private var characterPreview = KeyboardSettings().characterPreview
    @AppStorage(KeyboardSettings.Key.keySize, store: KeyboardSettings.store())
    private var keySize = KeyboardSettings().keySize
    @AppStorage(KeyboardSettings.Key.numbers, store: KeyboardSettings.store())
    private var numbers = KeyboardSettings().numbers
    @AppStorage(KeyboardSettings.Key.toolbarRows, store: KeyboardSettings.store())   // #694
    private var toolbarRows = KeyboardSettings().toolbarRows
    @AppStorage(KeyboardSettings.Key.numpadHidesToolbar, store: KeyboardSettings.store())
    private var numpadHidesToolbar = KeyboardSettings().numpadHidesToolbar
    @AppStorage(KeyboardSettings.Key.numpadSlides, store: KeyboardSettings.store())
    private var numpadSlides = KeyboardSettings().numpadSlides
    @AppStorage(KeyboardSettings.Key.saveCopies, store: KeyboardSettings.store())
    private var saveCopies = KeyboardSettings().saveCopies
    @AppStorage(KeyboardSettings.Key.cleansDictation, store: KeyboardSettings.store())   // #612
    private var cleansDictation = KeyboardSettings().cleansDictation
    @AppStorage(Dictation.readyKey, store: KeyboardSettings.store())   // #2440: read on each tick
    private var micReadyMinutes = Dictation.readyMinutes(nil)
    @AppStorage(Dictation.languageKey, store: KeyboardSettings.store())   // #2441: the strip's chip too
    private var dictationLanguage = Dictation.Language.auto
    @AppStorage(ClipboardSync.key, store: KeyboardSettings.store())   // #621
    private var syncClips = true
    @AppStorage(KeyboardSettings.Key.languages, store: KeyboardSettings.store())
    private var languages = TerminalKeyboard.Layout.english.rawValue
    @AppStorage(KeyboardSettings.Key.theme, store: KeyboardSettings.store())
    private var theme = KeyboardSettings().theme
    /// "" is Match keys (#642).
    @AppStorage(KeyboardSettings.Key.toolbarTheme, store: KeyboardSettings.store())
    private var toolbarTheme = ""
    @AppStorage(KeyboardSettings.Key.accent, store: KeyboardSettings.store())
    private var accent = KeyboardSettings().accent
    /// A new preview each time the list shows again: a page under it may have changed the keys.
    @State private var previewID = UUID()
    @ObservedObject private var dictation = DictationService.shared
    @ObservedObject private var parakeet = SpeechModel.parakeet   // #2413
    @ObservedObject private var nemotron = SpeechModel.nemotron   // #2443
    @AppStorage(SpeechModel.choiceKey) private var speechModel = SpeechModel.Kind.parakeet   // #2443
    @AppStorage(AgentCommand.key) private var agentCommand = ""
    @AppStorage(DchSession.sidekickKey) private var sidekickPattern = DchSession.sidekickDefault
    @AppStorage(SidekickSync.groupsKey) private var groupsData: Data?   // #1769
    /// #761: the last listed sessions, so the caption can say a pattern is too slow on them.
    private var sidekickNames: [String] { SessionsSnapshot.read()?.rows.flatMap { [$0.name, $0.title] } ?? [] }
    @AppStorage(UpdateMode.key) private var updateMode = UpdateMode.live   // #764
    // Session list rows (`RowDetails`), on this device only.
    @AppStorage(RowDetails.Key.state) private var rowState = RowDetails().state
    @AppStorage(RowDetails.Key.agents) private var rowAgents = RowDetails().agents
    @AppStorage(RowDetails.Key.openPRs) private var rowOpenPRs = RowDetails().openPRs
    @AppStorage(RowDetails.Key.merged) private var rowMerged = RowDetails().merged
    @AppStorage(RowDetails.Key.model) private var rowModel = RowDetails().model
    @AppStorage(RowDetails.Key.effort) private var rowEffort = RowDetails().effort
    @AppStorage(RowDetails.Key.age) private var rowAge = RowDetails().age
    // #614: Sync from Mac, and the copy last synced.
    @AppStorage(MacLibrary.syncKey) private var syncFromMac = true
    @State private var library = MacLibrary.sharedRoot().flatMap(MacLibrary.load)
    @State private var syncing = false

    var body: some View {
        List {
            Section {
                if account.isSignedIn {
                    LabeledContent("Signed in", value: account.email ?? "")
                    Button("Sign out") { Task { busy = true; await account.signOut(); busy = false } }
                        .disabled(busy)
                } else {
                    Button("Sign in") { showLogin = true }
                }
            } header: {
                Text("Account")
            } footer: {
                Text("Signing in enables Remote Wake — waking a sleeping Mac from your phone — and live status. The terminal and demo don't require an account.")
            }

            // Not on the Mac: no Live Activities there, and it is the Mac being watched.
            #if !targetEnvironment(macCatalyst)
            if account.isSignedIn {
                Section {
                    Toggle("Live status and alerts", isOn: Binding(get: { live.enabled }, set: { on in
                        Task {
                            busy = true
                            defer { busy = false }
                            if !on { await live.turnOff() }
                            else { notificationsOff = !(await live.turnOn()) }
                        }
                    }))
                    .disabled(busy)
                    if notificationsOff && !live.enabled {
                        Button("Notifications are off · Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                    }
                    // Off in the Settings app: alerts still come, the card can't show.
                    if live.enabled && !live.activitiesAllowed {
                        Button("Live Activities are off · Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                    }
                } footer: {
                    Text("An alert only when a session needs you, and a live card on the Lock Screen while agents work. Needs your Mac signed in to the same account.")
                }
            }
            #endif

            if account.isSignedIn {
                Section {
                    Button("Delete Account", role: .destructive) { confirmDelete = true }
                        .disabled(busy)
                } footer: {
                    Text("Permanently deletes your account and remote-wake settings from the server. This can't be undone.")
                }
            }

            Section {
                TextField(AgentCommand.defaultCommand, text: $agentCommand)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(.body, design: .monospaced))
            } header: {
                Text("Agent command")
            } footer: {
                Text("Create agent session runs this in your login shell on the host, then leaves you at a shell when it exits. Empty uses the default.")
            }

            Section {
                // #1518: the Mac's Row details, in its order. #1532: Model, Effort and Age too.
                Toggle("Model", isOn: $rowModel)
                Toggle("Effort", isOn: $rowEffort)
                Toggle("State", isOn: $rowState)
                Toggle("Agents", isOn: $rowAgents)
                Toggle("Merged", isOn: $rowMerged)
                Toggle("Open PRs", isOn: $rowOpenPRs)
                Toggle("Age", isOn: $rowAge)
            } header: {
                Text("Row details")
            } footer: {
                // #615: where Commands comes from when the ⋯ menu has none.
                Text("Shown on each session row besides its name and state mark. Open PRs is the count and the PR chips. Model and Effort show only where they differ from the Mac's Default.\n\nThe ⋯ menu above the list runs the Mac's commands, like Calculator, conversions and Lock Screen, once the Mac has Settings › Remote Terminal › Run commands from iPhone on.")
            }

            Section {
                Picker("Updates", selection: $updateMode) {
                    ForEach(UpdateMode.allCases) { Text($0.title).tag($0) }
                }
                .onChange(of: updateMode) { LiveStatus.shared.modeChanged() }   // the Worker paces pushes by it
            } footer: {
                Text("Real-time checks the host every 5 to 30 seconds while the session list is open, more often while it changes. Battery saver checks every 15 seconds to 2 minutes. Low Power Mode uses Battery saver while it's on.")
            }

            if let groups = groupsData.flatMap({ try? JSONDecoder().decode([SessionGroup].self, from: $0) }) {
                // #1769: the Mac's groups, edited only there.
                Section {
                    ForEach(groups, id: \.id) { g in
                        // #2442: read-only: the Mac's colour, name, and pattern or "Manual".
                        LabeledContent {
                            Text(g.shownPattern).font(.system(.body, design: .monospaced))
                        } label: {
                            Label {
                                Text(g.name)
                            } icon: {
                                Circle().fill(g.rgb.map { Color(UIColor(hex: $0)) } ?? .secondary).frame(width: 12, height: 12)
                            }
                        }
                    }
                } header: {
                    Text("Groups")
                } footer: {
                    Text(SessionGroup.footer)
                }
            } else {
            Section {
                // #761: an edit goes through SidekickSync, which stamps it; an adopted Mac value doesn't.
                TextField("Sidekick pattern", text: Binding { sidekickPattern } set: { SidekickSync.edit($0) })
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(.body, design: .monospaced))
                if let caption = DchSession.sidekickCaption(sidekickPattern, names: sidekickNames) {
                    Text(caption).font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text("Sidekicks")
            } footer: {
                Text("Sessions whose name or alias matches this regular expression, ignoring case, go under a Sidekicks tab in the session list. Empty shows every session together. Kept the same on your Mac.")
            }
            }

            // Apple's Settings › General › Keyboard, in its order, for what Prosper's has.
            // Not on the Mac: no Prosper keyboard there to read them.
            #if !targetEnvironment(macCatalyst)
            Section {
                KeyboardPreview(settings: .current())
                    .id(previewID)
                    .listRowInsets(EdgeInsets())
                    .accessibilityHidden(true)
                Text(Self.keyboardFullAccessNote).font(.footnote).foregroundStyle(.secondary)
                // A page each, with swatches a menu would tint away (#642).
                Picker("Keys Theme", selection: $theme) {
                    ForEach(KeyboardSettings.Theme.allCases, id: \.self) { ThemeLabel(theme: $0, accent: accent) }
                }
                .pickerStyle(.navigationLink)
                .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }   // at the row's edge, not the swatch's (#655)
                Picker("Toolbar Theme", selection: Binding { KeyboardSettings.Theme(rawValue: toolbarTheme)?.rawValue ?? "" } set: { toolbarTheme = $0 }) {   // a stored Violet shows as Royal Purple (#1802)
                    Text("Match Keys").tag("")
                    ForEach(KeyboardSettings.Theme.allCases, id: \.self) { ThemeLabel(theme: $0, accent: accent).tag($0.rawValue) }
                }
                .pickerStyle(.navigationLink)
                .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                let accentApplies = [theme, KeyboardSettings.Theme(rawValue: toolbarTheme) ?? theme].contains { !$0.isMac }
                Picker("Accent", selection: $accent) {
                    ForEach(KeyboardSettings.Accent.allCases, id: \.self) { Text($0.rawValue.capitalized) }
                }
                .disabled(!accentApplies)
                if !accentApplies {
                    Text("Mac themes light up in their own colour.").font(.footnote).foregroundStyle(.secondary)
                }
                Toggle("Auto-Capitalization", isOn: $autoCapitalization)
                Toggle("Auto-Correction", isOn: $autoCorrection)
                Toggle("Enable Caps Lock", isOn: $capsLock)
                Toggle("Predictive Text", isOn: $predictiveText)
                Toggle("Character Preview", isOn: $characterPreview)
                NavigationLink("Keys Beside Space") { BottomRowSettings() }
                Picker("Key Size", selection: $keySize) {
                    ForEach(KeyboardSettings.KeySize.allCases, id: \.self) { Text($0.title) }
                }
                // #625; the terminal's too since #692; four taller rows in the five's height (#1501).
                Picker("Numbers", selection: $numbers) {
                    ForEach(KeyboardSettings.Numbers.allCases, id: \.self) { Text($0.rawValue.capitalized) }
                }
                Picker("Toolbar Rows", selection: $toolbarRows) {   // #694; Row too since #1501
                    ForEach(KeyboardSettings.ToolbarRows.allCases, id: \.self) { Text($0.rawValue.capitalized) }
                }
                Toggle("Hide Toolbar on the Numpad", isOn: $numpadHidesToolbar)   // Row too, by the hold menu's Numbers (#652)
                Toggle("Numpad Slide In", isOn: $numpadSlides)   // #1827
            } header: {
                Text("Keyboard")
            } footer: {
                Text("Without Full Access, Auto-Capitalization is off, Key Size is Normal and the rest on. The terminal's keyboard follows them too, from the next time it shows, but Auto-Capitalization, Auto-Correction and Predictive Text, which would change what you type into the shell. Key Size makes the rows taller in portrait. Numbers: Key swaps the digit row for a 123 key that opens a numpad, the other rows growing taller to keep the keyboard's height. In other apps, with Numbers: Row or Key alike, Toolbar Rows: Two gives the toolbar a second row, the keyboard a row taller; One keeps a single bar row. Numpad Slide In off swaps the numpad in at once. The terminal's Shortcut Keys keep their own rows. With Numbers: Row, hold the toolbar toggle and pick Numbers for the numpad. The themes and Accent apply to both keyboards: the Toolbar Theme to the toolbar's keys, the Keys Theme to the rest. The accent lights return, send and the toolbar's held keys in Dark, Light and True Black.")
            }

            // The Prosper keyboard's languages (#624), the terminal's too (#692).
            Section {
                ForEach(TerminalKeyboard.Layout.allCases, id: \.self) { language in
                    let on = KeyboardSettings.languages(languages)
                    Toggle(language == .english ? "English" : "Bulgarian", isOn: Binding(
                        get: { on.contains(language) },
                        set: { add in
                            let picked = add ? on + [language] : on.filter { $0 != language }
                            languages = picked.map(\.rawValue).joined(separator: ",")
                        }))
                    .disabled(on == [language])   // one always stays on
                }
            } header: {
                Text("Keyboard Languages")
            } footer: {
                Text("Two ways to type in both. One Prosper keyboard: turn both on here, then switch with its language key or the menu a hold on its toolbar toggle opens; needs Full Access. Or a keyboard per language: also add Prosper (Bulgarian) in Settings › General › Keyboard › Keyboards and switch with the globe; each opens in its own language. With Bulgarian off here, neither shows the language key. The terminal's keyboard has the language key too, each session opening in English while it's on.")
            }

            Section {
                NavigationLink("System Keyboard Toolbar") { ShortcutEditor(bar: .toolbar, sheet: false) }
                NavigationLink("Terminal Shortcut Keys") { ShortcutEditor(sheet: false) }
            } footer: {
                Text("The System Keyboard Toolbar shows above the Prosper keyboard in other apps when you tap the toolbar toggle at the leading edge of its strip. Terminal Shortcut Keys are the bar under the terminal. The toolbar list needs Full Access; without it, the keyboard shows the default keys.")
            }

            Section {
                Toggle("Save Copies Automatically", isOn: $saveCopies)
                Toggle("Sync with Mac", isOn: $syncClips)   // #621
                    .onChange(of: syncClips) { _, on in if on { ClipboardSync.kick() } }
                Button("Open Prosper in iOS Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            } header: {
                Text("Clipboard History")
            } footer: {
                Text("On by default: the Prosper keyboard keeps what you copy in other apps, the latest copy each time it shows. Needs Full Access. iOS asks before each save unless Settings › Apps › Prosper › Paste from Other Apps is set to Allow.\n\nSync with Mac shares this history with your Mac's while Prosper is open: text and images, not files. The Mac needs Settings › Remote Terminal › Sync clipboard history with iPhone on too.")
            }

            // The keyboards' and the terminal's snippets key (#609).
            if let store = SnippetStore.shared() {
                Section {
                    NavigationLink("Snippets") { SnippetList(store: store) }
                } footer: {
                    Text("Add Snippets to the System Keyboard Toolbar or the Terminal Shortcut Keys, then tap it to type one. In a snippet, {cursor} places the caret, and {clipboard}, {date} and {time} fill in as on the Mac. Needs Full Access in other apps.")
                }
            }

            // The keyboards' and the terminal's quicklinks key (#613).
            if let store = QuicklinkStore.shared() {
                Section {
                    NavigationLink("Quicklinks") { QuicklinkList(store: store) }
                } footer: {
                    Text("Add Quicklinks to the System Keyboard Toolbar or the Terminal Shortcut Keys, then tap it to type a link. In the keyboard, {query} takes the selected text or the word before the cursor. Needs Full Access in other apps.")
                }
            }

            // #614: only once a saved Mac has offered its library.
            if machines.machines.contains(where: { $0.offersLibrary == true }) {
                Section {
                    Toggle("Sync from Mac", isOn: Binding(get: { syncFromMac }, set: { on in
                        MacLibrary.setSync(on)
                        SnippetPush.setSync(on)   // #730
                        syncFromMac = on
                        if !on { library = nil }
                    }))
                    if syncFromMac {
                        Button(syncing ? "Syncing…" : "Sync Now") { Task { await syncNow() } }
                            .disabled(syncing)
                        if let library {
                            LabeledContent(library.title, value: library.date.formatted(date: .abbreviated, time: .shortened))
                        }
                    }
                } footer: {
                    Text("Your Mac's snippets and quicklinks are stored on this phone.")
                }
            }

            // The keyboards' mic key (#598).
            Section {
                if dictation.micLive {   // #2440: ready between dictations too
                    Button("Stop the Mic", role: .destructive) { dictation.stop() }
                }
                Picker("Keep the Mic Ready", selection: $micReadyMinutes) {   // #2440
                    ForEach(Dictation.readyChoices, id: \.self) { Text("\($0) min").tag($0) }
                }
                Picker("Dictation Language", selection: $dictationLanguage) {   // #2441
                    ForEach(Dictation.Language.allCases, id: \.self) { Text($0.name).tag($0) }
                }
                NavigationLink("My Words") { MyWordsList() }   // #3317
                if #available(iOS 26, *) { Toggle("Clean Up Dictation", isOn: $cleansDictation) }   // #612
                SpeechModelRow(model: parakeet)   // #2413
                SpeechModelRow(model: nemotron)   // #2443
                if parakeet.isOnPhone && nemotron.isOnPhone {   // #2443: with one, that one
                    Picker("Speech Model", selection: $speechModel) {
                        ForEach(SpeechModel.Kind.allCases, id: \.self) { Text($0.name).tag($0) }
                    }
                }
            } header: {
                Text("Dictation")
            } footer: {
                Text("Add Dictate to the System Keyboard Toolbar, then tap it in any app to type what you say: in English, or in any of 25 languages, Bulgarian among them, once a speech model is on this iPhone; with both, Speech Model picks the one dictation uses. The first tap opens Prosper to turn the mic on; tap ◀ to go back and keep talking. Done or ✕ ends the dictation, and the mic stays ready, hearing nothing, for the time you choose, so the next tap starts at once. Stop the Mic turns it off. Dictation Language holds it to Bulgarian (with a speech model) or English; tap the language on the dictation strip to switch. Needs Full Access and iOS 26.\n\nClean Up Dictation: when you tap Done, Apple Intelligence on this iPhone fixes the punctuation, capitals and misheard words and drops fillers like “um”, keeping your words. If you edit the text before it finishes, your text stays as you said it. Needs Apple Intelligence.\n\nSpeech models: NVIDIA Parakeet TDT 0.6B v3, post-trained by Moondream, Core ML by FluidInference, under CC BY 4.0; NVIDIA Nemotron Unified ASR 0.6B, Core ML by FluidInference, under OpenMDW 1.1; both run with FluidAudio, under the Apache License 2.0.")
            }

            if VoiceMode.offered { VoiceModeSettings() }   // #3470

            // #3636: the passkey of this iPhone for a page on the Mac.
            Section {
                NavigationLink("Sign-ins") { SignInsPage(model: signIn) }
            } footer: { Text(verbatim: signIn.settingsNote) }

            // #2936: does a sign-in's localhost redirect reach this app, and does Tailscale alone reach the Mac?
            Section {
                NavigationLink("Sign-in Trial") { SignInTrialView(machines: machines.machines) }
            } footer: {
                Text("Tests signing in on this device for a command on your Mac, and connecting through Tailscale only.")
            }

            // #3696: how fast does this device make the Bulgarian voice?
            Section {
                NavigationLink("Voice Trial") { VoiceTrialView() }
            } footer: {
                Text("Tests a Bulgarian voice made on this device.")
            }
            #endif

            if let error { Section { Text(error).foregroundStyle(.red).font(.callout) } }
        }
        .onAppear {
            previewID = UUID()
            SidekickSync.kick()   // #761
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showLogin) { LoginView(account: account) }
        .sheet(isPresented: $confirmDelete) {
            DeleteAccountSheet(busy: $busy) { await delete() }
        }
    }

    /// #614: the Mac synced last if it still offers its library, else the first that does.
    private func syncNow() async {
        let offering = machines.machines.filter { $0.offersLibrary == true }
        guard let m = offering.first(where: { $0.id == library?.machine }) ?? offering.first else { return }
        syncing = true
        defer { syncing = false }
        do {
            let hit = try await connectFirstTransport(m)
            try await MacLibrary.sync(m, over: hit.transport, force: true)
            library = MacLibrary.sharedRoot().flatMap(MacLibrary.load)
            error = nil
        } catch {
            guard !isCancellation(error) else { return }
            self.error = TransportError.message(error, host: m.label)
        }
    }

    private func delete() async {
        busy = true
        defer { busy = false }
        do { try await account.deleteAccount(); error = nil }
        catch { self.error = error.localizedDescription }
    }
}

/// The Prosper keyboard as the settings make it, drawn only (#626): its bar with the toolbar
/// over the keys, as in other apps, following each change. No pasteboard, so no Paste or copy keys.
struct KeyboardPreview: UIViewRepresentable {
    let settings: KeyboardSettings

    @MainActor final class Coordinator {
        let keyboard = TerminalKeyboard()
        let bar = SuggestionBar(suggestions: Suggestions(memory: TypingMemory(defaults: UserDefaults(suiteName: "keyboard.preview") ?? .standard)))
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        let kb = context.coordinator.keyboard, bar = context.coordinator.bar
        kb.bottomInset = TerminalKeyboard.extensionBottomInset
        kb.offersEmoji = false
        kb.allowsNumbersKey = true
        bar.attach(kb)
        bar.host(kb, in: view)
        bar.addToolbar { Shortcuts.Bar.toolbar.load() }
        bar.showsToolbar = true
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.keyboard.settings = settings
    }

    /// The width offered, the bar and keys' height at it.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
        let width = proposal.width ?? 375
        uiView.frame.size.width = width
        let height = uiView.systemLayoutSizeFitting(CGSize(width: width, height: 0), withHorizontalFittingPriority: .required,
                                                    verticalFittingPriority: .fittingSizeLevel).height
        return CGSize(width: width, height: height)
    }
}

/// A theme's name after its swatch (#642): a key in its outline on its backdrop, and its accent.
private struct ThemeLabel: View {
    let theme: KeyboardSettings.Theme
    let accent: KeyboardSettings.Accent

    var body: some View {
        let p = TerminalKeyboard.Style.Palette(theme, accent: accent)
        Label {
            Text(theme.title)
        } icon: {
            HStack(spacing: 3) {
                RoundedRectangle(cornerRadius: 3).fill(Color(p.key))
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color(p.border), lineWidth: 1))
                    .frame(width: 14, height: 14)
                Circle().fill(Color(p.accent)).frame(width: 8, height: 8)
            }
            .padding(4)
            .background(Color(p.backdrop), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.3), lineWidth: 0.5))
        }
    }
}

/// The bottom row's keys beside space: drag to reorder, around space too, switch one off
/// to hide it. Both keyboards read them (`KeyboardSettings.bottomRow`).
struct BottomRowSettings: View {
    @AppStorage(KeyboardSettings.Key.bottomOrder, store: KeyboardSettings.store())
    private var order = KeyboardSettings().bottomOrder
    @AppStorage(KeyboardSettings.Key.bottomHidden, store: KeyboardSettings.store())
    private var hidden = KeyboardSettings().bottomHidden
    private static let names: [Character: String] =
        [".": "Period", ",": "Comma", "/": "Slash", "?": "Question Mark", KeyboardSettings.emojiKey: "Emoji"]

    var body: some View {
        let keys = KeyboardSettings.order(order)
        List {
            Section {
                ForEach(keys, id: \.self) { k in
                    if k == " " {
                        Text("Space").foregroundStyle(.secondary)
                    } else {
                        let name = Self.names[k] ?? String(k)
                        Toggle(isOn: Binding(
                            get: { !hidden.contains(k) },
                            set: { on in hidden = hidden.filter { $0 != k } + (on ? "" : String(k)) })) {
                            HStack {
                                Text(name)
                                Text(String(k)).font(.body.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityLabel(name)
                    }
                }
                .onMove { from, to in
                    var moved = keys
                    moved.move(fromOffsets: from, toOffset: to)
                    order = String(moved)
                }
            } footer: {
                Text("Space widens to take a hidden key's place. Only / (on m) and ? (on .) are also holds, so hiding another key takes its character off the keyboard. Emoji is on this app's keyboard only; in other apps, the globe reaches iOS's own emoji.")
            }
        }
        .environment(\.editMode, .constant(.active))   // keep .onMove handles visible
        .navigationTitle("Keys Beside Space")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Settings › Snippets (#609): the phone's own (`SnippetStore`), by collection; a tap edits
/// one, a swipe deletes it. A rich one (the Mac's RTF) is listed, never edited here. The synced
/// Mac's (#614) follow, read-only: no edit, no delete.
struct SnippetList: View {
    let store: SnippetStore
    @State private var doc = SnippetStore.Document()
    @State private var mac: [SnippetStore.Group] = []   // #614: the Mac's, read-only

    var body: some View {
        List {
            ForEach(SnippetStore.grouped(doc.snippets)) { group in
                Section {
                    ForEach(group.snippets, id: \.name) { snippet in
                        if snippet.richText == true {
                            LabeledContent(snippet.name, value: "Rich text, Mac only")
                        } else {
                            NavigationLink { SnippetForm(store: store, original: snippet) } label: {
                                VStack(alignment: .leading) {
                                    Text(snippet.name)
                                    Text(snippet.preview).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                    .onDelete { rows in
                        rows.forEach { store.delete(group.snippets[$0].name) }
                        doc = store.load()
                        SnippetPush.kick()   // #730
                    }
                } header: {
                    if !group.title.isEmpty { Text(group.title) }
                }
            }
            ForEach(mac) { group in
                Section(group.title) {
                    ForEach(group.snippets, id: \.name) { snippet in
                        VStack(alignment: .leading) {
                            Text(snippet.name)
                            Text(snippet.unavailable ?? snippet.preview).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
            }
        }
        .overlay { if doc.snippets.isEmpty && mac.isEmpty { Text("No snippets yet").foregroundStyle(.secondary) } }
        .toolbar {
            NavigationLink { SnippetForm(store: store, original: nil) } label: { Image(systemName: "plus") }
                .accessibilityLabel("Add Snippet")
        }
        .onAppear {   // and back from the form
            doc = store.load()
            mac = SnippetStore.grouped(fromMac: store.fromMac())
        }
        .navigationTitle("Snippets")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// A snippet's name, keyword, collection and text. Save is off while the name is blank or
/// another snippet's (names are unique, as on the Mac) or the text is empty. Fields the phone
/// doesn't edit (description, auto-expand) keep what the Mac wrote.
struct SnippetForm: View {
    let store: SnippetStore
    let original: SnippetStore.Entry?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var keyword = ""
    @State private var collection = ""
    @State private var text = ""

    init(store: SnippetStore, original: SnippetStore.Entry?) {
        self.store = store
        self.original = original
        _name = State(initialValue: original?.name ?? "")
        _keyword = State(initialValue: original?.keyword ?? "")
        _collection = State(initialValue: original?.collection ?? "")
        _text = State(initialValue: original?.text ?? "")
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }
    private var taken: Bool { trimmed != original?.name && store.load().snippets.contains { $0.name == trimmed } }

    var body: some View {
        Form {
            Section {
                // Labelled: a filled field shows no placeholder, so "su" and "Work" would read alike.
                LabeledContent("Name") { TextField("Required", text: $name) }
                LabeledContent("Keyword") {
                    TextField("Optional", text: $keyword)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                LabeledContent("Collection") { TextField("Optional", text: $collection) }
            } footer: {
                if taken { Text("Another snippet has this name.").foregroundStyle(.red) }
                else { Text("The keyword is for typing it on the Mac; the collection groups it.") }
            }
            Section {
                TextEditor(text: $text)
                    .frame(minHeight: 140)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("Text")
            } footer: {
                Text("{cursor} places the caret. {clipboard}, {date}, {time} and {date:yyyy-MM-dd} fill in as you insert it; one with {argument} inserts only on the Mac.")
            }
        }
        .navigationTitle(original == nil ? "New Snippet" : "Edit Snippet")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    var e = original ?? SnippetStore.Entry(name: "", text: "")
                    e.name = name
                    e.keyword = keyword
                    e.collection = collection
                    e.text = text
                    if store.put(e, replacing: original?.name) { SnippetPush.kick(); dismiss() }   // #730
                }
                .disabled(trimmed.isEmpty || text.isEmpty || taken)
            }
        }
    }
}

/// Settings › Quicklinks (#613): the phone's own (`QuicklinkStore`), A–Z; a tap edits one, a
/// swipe deletes it, Open opens it here, asking for its `{query}` first. The synced Mac's (#614)
/// follow, read-only: Open only.
struct QuicklinkList: View {
    let store: QuicklinkStore
    @State private var links: [QuicklinkStore.Entry] = []
    @State private var mac: (title: String, links: [QuicklinkStore.Entry])?
    @State private var asking: QuicklinkStore.Entry?
    @State private var query = ""

    var body: some View {
        List {
            ForEach(links, id: \.name) { link in
                NavigationLink { QuicklinkForm(store: store, original: link) } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(link.name)
                            Text(link.url).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        openButton(link)
                    }
                }
            }
            .onDelete { rows in
                rows.forEach { store.delete(links[$0].name) }
                reload()
            }
            if let mac, !mac.links.isEmpty {
                Section(mac.title) {
                    ForEach(mac.links, id: \.name) { link in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(link.name)
                                Text(link.url).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            openButton(link)
                        }
                    }
                }
            }
        }
        .overlay { if links.isEmpty && (mac?.links ?? []).isEmpty { Text("No quicklinks yet").foregroundStyle(.secondary) } }
        .alert(asking?.name ?? "", isPresented: Binding { asking != nil } set: { if !$0 { asking = nil } },
               presenting: asking) { link in
            TextField("Query", text: $query)
            Button("Open") { open(link) }
            Button("Cancel", role: .cancel) {}
        }
        .toolbar {
            NavigationLink { QuicklinkForm(store: store, original: nil) } label: { Image(systemName: "plus") }
                .accessibilityLabel("Add Quicklink")
        }
        .onAppear(perform: reload)   // and back from the form
        .navigationTitle("Quicklinks")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func reload() {
        links = store.load().quicklinks.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        mac = store.fromMac()
    }

    private func openButton(_ link: QuicklinkStore.Entry) -> some View {
        Button("Open") {
            if QuicklinkStore.takesQuery(link.url) { query = ""; asking = link } else { open(link) }
        }
        .buttonStyle(.borderless)   // its own tap, not the row's
    }

    /// Filled as the keyboards fill it; a target that isn't a URL (a Mac path) opens nothing.
    private func open(_ link: QuicklinkStore.Entry) {
        guard let url = URL(string: QuicklinkStore.fill(link.url, with: query)) else { return }
        store.used(link.name)
        UIApplication.shared.open(url)
    }
}

/// A quicklink's name and URL. Save is off while either is blank or the name is another link's
/// (names are unique, as on the Mac). The description the Mac may have written is kept.
struct QuicklinkForm: View {
    let store: QuicklinkStore
    let original: QuicklinkStore.Entry?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""

    init(store: QuicklinkStore, original: QuicklinkStore.Entry?) {
        self.store = store
        self.original = original
        _name = State(initialValue: original?.name ?? "")
        _url = State(initialValue: original?.url ?? "")
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }
    private var taken: Bool { trimmed != original?.name && store.load().quicklinks.contains { $0.name == trimmed } }

    var body: some View {
        Form {
            Section {
                LabeledContent("Name") { TextField("Required", text: $name) }
                LabeledContent("URL") {
                    TextField("https://example.com/search?q={query}", text: $url)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            } footer: {
                if taken { Text("Another quicklink has this name.").foregroundStyle(.red) }
                else { Text("{query} takes the selected text or the word before the cursor, encoded in a URL.") }
            }
        }
        .navigationTitle(original == nil ? "New Quicklink" : "Edit Quicklink")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    var e = original ?? QuicklinkStore.Entry(name: "", url: "")
                    e.name = name
                    e.url = url
                    if store.put(e, replacing: original?.name) { dismiss() }
                }
                .disabled(trimmed.isEmpty || url.trimmingCharacters(in: .whitespaces).isEmpty || taken)
            }
        }
    }
}

/// Settings › Dictation › My Words (#3317, `MyWords`), A–Z; a tap edits one, a swipe deletes it.
/// Below them the sessions last listed (`SessionsSnapshot`) whose names aren't in it: a tap adds one.
struct MyWordsList: View {
    @State private var words: [MyWords.Entry] = []
    @State private var sessions: [String] = []

    var body: some View {
        let offers = MyWords.offers(sessions, in: words)
        List {
            Section {
                if words.isEmpty {
                    Text("Add the names and words dictation gets wrong.").foregroundStyle(.secondary)
                }
                ForEach(words, id: \.word) { entry in
                    NavigationLink { MyWordForm(original: entry) } label: {
                        VStack(alignment: .leading) {
                            Text(entry.word)
                            if !entry.heard.isEmpty {
                                Text("Heard as \(entry.heard.joined(separator: ", "))").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .onDelete { rows in
                    rows.map { words[$0].word }.forEach { MyWords.delete($0) }
                    words = MyWords.load()
                }
            } footer: {
                Text("When dictation hears one of the heard-as texts, it always writes your word instead, also when you meant what it heard. A word with a capital letter always gets your spelling. The list stays on this device.")
            }
            if !offers.isEmpty {
                Section("Open Sessions") {
                    ForEach(offers, id: \.self) { name in
                        Button { add(name) } label: { Label(name, systemImage: "plus") }
                            .accessibilityLabel("Add \(name)")
                    }
                }
            }
        }
        .toolbar {
            NavigationLink { MyWordForm(original: nil) } label: { Image(systemName: "plus") }
                .accessibilityLabel("Add Word")
        }
        .onAppear {   // and back from the form
            words = MyWords.load()
            sessions = SessionsSnapshot.read()?.ordered.map(\.title) ?? []
        }
        .navigationTitle("My Words")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func add(_ name: String) {
        MyWords.put(MyWords.entry(name))
        words = MyWords.load()
    }
}

/// A word and what it's often heard as (#3317). Save is off while the word is empty; with another
/// `MyWords.problem`, said below, it says it too (#3326): the keyboard can cover the red line.
struct MyWordForm: View {
    let original: MyWords.Entry?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var word: String
    @State private var heard: String
    @State private var refusal = ""
    @State private var refused = false

    init(original: MyWords.Entry?) {
        self.original = original
        _word = State(initialValue: original?.word ?? "")
        _heard = State(initialValue: original?.heard.joined(separator: ", ") ?? "")
    }

    var body: some View {
        let entry = MyWords.entry(word, heard: heard)
        let problem = MyWords.problem(entry, replacing: original?.word, in: MyWords.load())
        Form {
            Section {
                row("Word") { WordField(name: "Word", prompt: "Required", text: $word) }
                row("Heard As") { HeardField(name: "Heard As", prompt: "Optional", text: $heard) }
            } footer: {
                if let problem, !problem.isEmpty { Text(problem).foregroundStyle(.red) }
                else { Text("Write the word as you want to see it. Under Heard As, put what dictation writes in its place, with a comma between several: Adobe, Доби.") }
            }
        }
        .navigationTitle(original == nil ? "New Word" : "Edit Word")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    if MyWords.put(entry, replacing: original?.word) { return dismiss() }
                    refusal = problem ?? ""
                    refused = true
                }
                .disabled(entry.word.isEmpty)
            }
        }
        .alert(refusal, isPresented: $refused) { Button("OK", role: .cancel) {} }
    }

    /// Laid out as by `LabeledContent`, which sizes the row by the width the field asks for, not the
    /// one it gets, so a text that wraps doesn't fit. VoiceOver reads the name with the field.
    private func row(_ name: String, @ViewBuilder field: () -> some View) -> some View {
        let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout())
        return layout {
            Text(name).accessibilityHidden(true)
            field()
        }
    }
}

/// #3326: the form's one-line field, with spell checking off, which SwiftUI's
/// `autocorrectionDisabled()` leaves on: a tap then selects a word iOS can't spell, and the next
/// letter replaces it. A return ends the editing.
struct WordField: UIViewRepresentable {
    let name: String
    let prompt: String
    @Binding var text: String

    final class Coordinator: NSObject, UITextFieldDelegate {
        var text: Binding<String>
        init(_ text: Binding<String>) { self.text = text }
        @objc func edited(_ field: UITextField) { text.wrappedValue = field.text ?? "" }
        func textFieldShouldReturn(_ field: UITextField) -> Bool { field.resignFirstResponder(); return false }
    }
    func makeCoordinator() -> Coordinator { Coordinator($text) }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.spellCheckingType = .no
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.placeholder = prompt
        field.accessibilityLabel = name
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.edited), for: .editingChanged)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.text = $text
        field.font = .body(context.environment)
        field.textAlignment = context.environment.layoutDirection == .rightToLeft ? .right : .left
        if field.markedTextRange == nil, field.text != text { field.text = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView field: UITextField, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? prompt.width(field.font), height: field.intrinsicContentSize.height)
    }
}

/// #3326: as `WordField`, for a text that wraps and grows the row; a return starts a new line.
struct HeardField: UIViewRepresentable {
    let name: String
    let prompt: String
    @Binding var text: String

    final class Field: UITextView {
        let prompt = UILabel()

        init() {
            super.init(frame: .zero, textContainer: nil)
            isScrollEnabled = false
            backgroundColor = .clear
            textContainerInset = .zero
            textContainer.lineFragmentPadding = 0
            prompt.textColor = .placeholderText
            prompt.isAccessibilityElement = false
            addSubview(prompt)
        }
        required init?(coder: NSCoder) { fatalError() }

        override func layoutSubviews() {
            super.layoutSubviews()
            prompt.frame = CGRect(x: 0, y: 0, width: bounds.width, height: prompt.intrinsicContentSize.height)
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>
        init(_ text: Binding<String>) { self.text = text }
        func textViewDidChange(_ view: UITextView) {
            (view as? Field)?.prompt.isHidden = !view.text.isEmpty
            text.wrappedValue = view.text
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator($text) }

    func makeUIView(context: Context) -> Field {
        let field = Field()
        field.spellCheckingType = .no
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.prompt.text = prompt
        field.accessibilityLabel = name
        field.accessibilityHint = prompt
        field.delegate = context.coordinator
        return field
    }

    func updateUIView(_ field: Field, context: Context) {
        context.coordinator.text = $text
        let align: NSTextAlignment = context.environment.layoutDirection == .rightToLeft ? .right : .left
        field.font = .body(context.environment)
        field.textColor = .label
        field.textAlignment = align
        field.prompt.font = field.font
        field.prompt.textAlignment = align
        if field.markedTextRange == nil, field.text != text { field.text = text }
        field.prompt.isHidden = !field.text.isEmpty
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView field: Field, context: Context) -> CGSize? {
        let width = proposal.width ?? prompt.width(field.font)
        return CGSize(width: width, height: field.sizeThatFits(CGSize(width: min(width, .greatestFiniteMagnitude), height: .greatestFiniteMagnitude)).height)
    }
}

private extension String {
    /// The width a field asks for when offered none: its prompt's.
    func width(_ font: UIFont?) -> CGFloat { ceil((self as NSString).size(withAttributes: font.map { [.font: $0] }).width) }
}

private extension UIFont {
    /// The body font at SwiftUI's own text size, which a view's traits need not have yet.
    static func body(_ environment: EnvironmentValues) -> UIFont {
        .preferredFont(forTextStyle: .body, compatibleWith: UITraitCollection {
            $0.preferredContentSizeCategory = UIContentSizeCategory(environment.dynamicTypeSize)
            $0.legibilityWeight = UILegibilityWeight(environment.legibilityWeight)
        })
    }
}

/// Type-to-confirm account deletion (GitHub-style): the destructive button stays
/// disabled until the user types DELETE, so it can't be hit by a stray tap. Dismisses
/// itself after the work runs; on success the parent's Delete section disappears anyway.
struct DeleteAccountSheet: View {
    @Binding var busy: Bool
    var onConfirm: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    private var armed: Bool { text == "DELETE" }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("This permanently deletes your account and all remote-wake settings from the server. It can't be undone.")
                        .font(.callout)
                }
                Section {
                    TextField("DELETE", text: $text)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .disabled(busy)
                } header: { Text("Type DELETE to confirm") }
                Section {
                    Button(role: .destructive) {
                        Task { await onConfirm(); dismiss() }
                    } label: {
                        HStack {
                            Text("Delete Account")
                            if busy { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(!armed || busy)
                }
            }
            .navigationTitle("Delete account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() }.disabled(busy) }
            }
        }
        .interactiveDismissDisabled(busy)
    }
}

/// #2413: Settings › Dictation's row for one speech model (#2443): download (progress, cancel),
/// delete, its size.
private struct SpeechModelRow: View {
    @ObservedObject var model: SpeechModel

    var body: some View {
        LabeledContent("Speech model", value: model.spec.title)
        switch model.phase {
        case .absent:
            download
        case .downloading(let done):
            ProgressView(value: done) { Text("Downloading… \(Int(done * 100))%") }
            Button("Cancel Download", role: .cancel) { model.cancelDownload() }
        case .downloaded, .loading, .ready, .failed:
            if case .failed(let why) = model.phase { Text(why).font(.footnote).foregroundStyle(.red) }
            if model.phase == .loading { Text("Getting it ready…").foregroundStyle(.secondary) }
            if model.isDownloaded {
                LabeledContent("On This iPhone", value: ByteCountFormatter.string(fromByteCount: model.sizeOnDisk, countStyle: .file))
            } else {
                download
            }
            Button("Delete \(model.spec.kind.name)", role: .destructive) { model.delete() }
        }
    }

    /// shortcut: a foreground URLSession, cut when Prosper leaves the foreground; a background
    /// URLSession if users hit it (#2413).
    @ViewBuilder private var download: some View {
        Button("Download") { model.download() }
        Text("Downloads over Wi-Fi or cellular data. Keep Prosper open until it finishes.")
            .font(.footnote).foregroundStyle(.secondary)
    }
}
