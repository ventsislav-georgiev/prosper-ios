import SwiftUI
import UIKit

@main
struct ProsperApp: App {
    // Device-token callbacks and notification taps for live status (`LiveStatus`).
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // The per-session bell is gone; drop the switches it persisted.
        UserDefaults.standard.removeObject(forKey: "sessionAlerts.v1")
        #if DEBUG
        // ponytail: run the cheap assert-based self-checks once at launch so a broken
        // backoff schedule / Machine migration / wakeId derivation trips in dev.
        _backoffSelfCheck()
        _wakeSelfCheck()
        _machineSelfCheck()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            // Screenshot hook (env-gated, never set for real users): jump straight
            // to a screen so App Store captures are deterministic.
            if uiScreen == "demo-terminal" {
                NavigationStack {
                    TerminalScreen(transport: DemoTransport(),
                                   session: DchSession(name: "demo", alias: "Demo session"))
                }
            } else {
                HomeView()
            }
        }
    }
}

/// Optional deep-link target for reproducible screenshots. Unset in normal use.
let uiScreen = ProcessInfo.processInfo.environment["PROSPER_UI_SCREEN"]

/// Navigation routes for the Remote Terminal feature. `connect` = the machine
/// picker; `sessions` = the dch session list for a machine (id, or the demo sentinel),
/// optionally opening one session once it is listed (a tapped alert), `tap` telling one
/// tap's screen from the last one's; `settings` = the account screen.
enum Route: Hashable {
    case connect
    case sessions(MachineRef, open: String? = nil, tap: UUID? = nil)
    case settings
    /// #2773: the emergency channel, for one Mac (nil: the last one picked). `tap` as above.
    case channel(macId: String?, tap: UUID? = nil)
}

extension Route {
    /// A link to one session, opened once it is listed: Share › Prosper's (#610), which also
    /// takes its item off the disk for the terminal to paste, a widget row's and the
    /// intents' (#611). nil for any other link, and for the last session before there is one.
    static func opening(_ url: URL) -> Route? {
        if let item = ShareInbox.open(url) {
            ShareInbox.pending = item
            return .sessions(.machine(item.target.machine), open: item.target.session, tap: UUID())
        }
        if url == IntentLink.last, let last = ShareInbox.last {
            return .sessions(.machine(last.machine), open: last.session, tap: UUID())
        }
        return SessionsSnapshot.target(url).map { .sessions(.machine($0.machine), open: $0.session, tap: UUID()) }
    }
}

/// What `Route.sessions` points at: a saved Machine (by id) or the offline demo.
/// `id`-based so renames/reorders don't break an in-flight navigation.
enum MachineRef: Hashable {
    case machine(UUID)
    case demo
}

/// App home. A list of Prosper features; tap one to open it. Remote Terminal
/// (the dch/dtach client over Tailscale) is the first and currently only one.
/// Tapping it jumps straight to the first machine's session list (auto-connect),
/// or the machine picker if there's no machine saved yet.
struct HomeView: View {
    @StateObject private var store: MachineStore
    /// #3586: the one sign-in with a passkey, over the same saved Macs.
    @StateObject private var signIn: SignInModel
    @StateObject private var account = AccountStore()
    @ObservedObject private var live = LiveStatus.shared
    @ObservedObject private var dictation = DictationService.shared
    @State private var path: NavigationPath
    @State private var showHelp = false
    @State private var notificationsDenied = false   // Turn On met an earlier "Don't Allow"

    /// `store`, `route`, `signIn`: the tests'.
    init(store: MachineStore? = nil, route: Route? = nil, signIn: SignInModel? = nil) {
        let saved = OneStore(store)
        _store = StateObject(wrappedValue: saved.store)
        _signIn = StateObject(wrappedValue: signIn ?? SignInModel(store: saved.store))
        var p = NavigationPath()
        if let route { p.append(route) }
        switch uiScreen {                        // screenshot deep-links (env-gated)
        case "connect": p.append(Route.connect)
        case "demo-sessions": p.append(Route.sessions(.demo))
        default: break
        }
        _path = State(initialValue: p)
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                #if !targetEnvironment(macCatalyst)
                if account.isSignedIn && !live.asked && !live.enabled { notificationsCard }
                #endif
                SignInHomeRow(model: signIn)   // #3636
                NavigationLink(value: store.machines.first.map { Route.sessions(.machine($0.id)) } ?? Route.connect) {
                    Label("Remote Terminal", systemImage: "terminal")
                }
                if account.isSignedIn {
                    NavigationLink(value: Route.channel(macId: nil)) {
                        Label("Message a Session", systemImage: "paperplane")
                    }
                }
                NavigationLink(value: Route.settings) {
                    Label("Settings", systemImage: "gearshape")
                }
            }
            .navigationTitle("Prosper")
            .toolbar { helpButton($showHelp) }
            .sheet(isPresented: $showHelp) { HelpView() }
            // iOS asks only once; after a denial Turn On shows no prompt, so say so.
            .alert("Notifications are off", isPresented: $notificationsDenied) {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
                }
                Button("Later", role: .cancel) {}
            } message: {
                Text("Notifications are off for Prosper. Allow them in the Settings app, then turn on Live status in Prosper's Settings.")
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .connect:
                    ConnectScreen(store: store) { ref in go(.sessions(ref)) }
                case .sessions(let ref, let open, let tap):
                    sessionList(for: ref, open: open, tap: tap)
                case .settings:
                    SettingsView(account: account, machines: store, signIn: signIn)
                case .channel(let macId, let tap):
                    ChannelScreen(macId: macId).id(Route.channel(macId: macId, tap: tap))
                }
            }
        }
        .task { signIn.start(live) }
        .background { SignInPlace(model: signIn).accessibilityHidden(true) }   // #3636
        .onOpenURL { open($0) }
        // Shortcuts, the controls and the Action Button (#611): their link, taken once. On
        // the next turn: cleared inside the publish, the link would be stored back after.
        .onReceive(IntentLink.shared.$url.compactMap { $0 }.receive(on: DispatchQueue.main)) { url in
            IntentLink.shared.url = nil
            open(url)
        }
        #if !targetEnvironment(macCatalyst)
        .sheet(isPresented: $dictation.showing) { DictationScreen(service: dictation) }
        #endif
        .onReceive(store.$machines) { ShareInbox.save(machines: $0) }   // for Share › Prosper (#610)
        .onReceive(store.$machines) { live.saveNames($0.map { ($0.serverDeviceId, $0.name) }) }   // the card's Mac name (#628)
        .onReceive(live.$target) { t in
            guard let t else { return }
            live.target = nil
            // Already in that session (an alert tapped in Notification Center): stay put.
            guard t.banners(over: live.attached) else { return }
            if let r = t.route(in: store.machines) { go(r) } else { path = NavigationPath() }
        }
    }

    /// Asked once, after sign-in: Turn On or Not now, and never again after Not now
    /// (Settings keeps the switch).
    private var notificationsCard: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Label("Turn on notifications", systemImage: "bell.badge").font(.headline)
                Text("Prosper notifies you only when a session needs you, and shows a live card on the Lock Screen while agents work on your Mac.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            Button("Turn On") { Task { if !(await live.turnOn()) { notificationsDenied = true } } }
            Button("Not now") { live.notNow() }.foregroundStyle(.secondary)
        }
    }

    /// A link the app is opened on: the mic, the camera, one session (`Route.opening`), or the Live
    /// Activity's link and a tapped "needs you" alert: that Mac's sessions (and the
    /// session, for an alert), or just home when no saved Mac matches.
    private func open(_ url: URL) {
        // Not on the Mac: no Prosper keyboard there, and a link mustn't turn its mic on.
        #if !targetEnvironment(macCatalyst)
        if dictation.open(url) { return }   // the keyboard's mic key (#598): its screen, listening
        if CameraCapture.open(url) { return }   // the keyboard's camera key (#2429): the photo to the history
        #endif
        if let r = Route.opening(url) { return go(r) }
        if let t = LiveTarget(url: url) { live.target = t }
    }

    /// Pick a machine from the picker → collapse back to a single Home → Sessions level
    /// (so Back from the new session list returns Home, never machine→machine→…).
    private func go(_ route: Route) {
        path = NavigationPath()
        path.append(route)
    }

    @ViewBuilder private func sessionList(for ref: MachineRef, open: String?, tap: UUID?) -> some View {
        // "Change" PUSHES the picker on top of Sessions (Home → Sessions → Machines),
        // so Back from Machines returns to Sessions — the expected hierarchy.
        switch ref {
        case .demo:
            SessionListView(transport: DemoTransport(), title: demoTitle, machine: nil,
                            store: store, account: account, onChangeMachine: { path.append(Route.connect) })
        case .machine(let id):
            if let m = store.machines.first(where: { $0.id == id }) {
                // `.id(ref)` because SwiftUI reuses a destination view of the same type at
                // the same depth: without it, switching machines kept the previous machine's
                // @State — its transport (so the new machine's row dialed the OLD Mac), its
                // half-finished `trying` address, and its leftover error text. A new tap is
                // a fresh list too, so its session opens even if an earlier tap opened it.
                SessionListView(transport: ProsperTransport(host: m.addresses.first ?? m.name, mac: .mac(m.id)),
                                title: m.label, machine: m, store: store, account: account,
                                onChangeMachine: { path.append(Route.connect) }, openSession: open)
                    .id(Route.sessions(ref, open: open, tap: tap))
                    .modifier(NewKeyAlert(store: store, id: id))   // #2945
            } else {
                ConnectScreen(store: store) { r in go(.sessions(r)) }
            }
        }
    }
}

/// #3586: one store for two StateObjects, and none for a HomeView that SwiftUI makes and never uses.
@MainActor private final class OneStore {
    private let given: MachineStore?
    lazy var store = given ?? MachineStore()
    init(_ given: MachineStore?) { self.given = given }
}

/// Display title for the offline demo machine row.
let demoTitle = "Demo"

/// Unobtrusive `?` toolbar item shared by Home and the machine picker.
@ToolbarContentBuilder
func helpButton(_ shown: Binding<Bool>) -> some ToolbarContent {
    ToolbarItem(placement: .topBarTrailing) {
        Button { shown.wrappedValue = true } label: { Image(systemName: "questionmark.circle") }
            .accessibilityLabel("How it works")
    }
}

/// Machine picker (PLAN §3): a list of saved Machines, each with one or more
/// priority-ordered addresses. Tapping a machine connects; an editor adds machines and
/// reorders their addresses by drag. The offline demo lives at the bottom.
struct ConnectScreen: View {
    @ObservedObject var store: MachineStore
    let onConnect: (MachineRef) -> Void
    @State private var editing: Machine?           // nil = sheet closed; .some = add/edit
    @State private var scanning = false            // #3598: a code from a Mac
    @State private var scanned: Machine?           // the new Mac it is from, edited once the scanner has gone
    @State private var showHelp = false

    var body: some View {
        List {
            if store.machines.isEmpty {
                Section {
                    Text("Add a machine to get started — its Tailscale name or IP, running Prosper (Mac) or dch serve (Mac or Linux).")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            ForEach(store.machines) { m in
                Section {
                    Button { onConnect(.machine(m.id)) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(m.label).font(.headline).foregroundStyle(.primary)
                                if let first = m.addresses.first {
                                    Text([first, m.osLine].compactMap { $0 }.joined(separator: " · "))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            WakeBadge(wake: m.cachedWake)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                    Button { editing = m } label: { Label("Edit", systemImage: "pencil") }
                        .font(.callout)
                    Button(role: .destructive) {
                        Task { if await store.leave(m.id, .remove) { store.untold = m.label } }   // #3585
                    } label: { Label(store.leaving.contains(m.id) ? "Removing…" : "Remove", systemImage: "trash") }
                        .font(.callout)
                        .disabled(store.leaving.contains(m.id))
                }
            }
            Section {
                Button { editing = Machine(name: "", addresses: [""]) } label: {
                    Label("Add machine", systemImage: "plus")
                }
                if PairText.scans {
                    Button { scanning = true } label: { Label("Scan Code from Mac", systemImage: "qrcode.viewfinder") }
                }
            } footer: {
                Text("Each machine's [Tailscale](https://tailscale.com) name(s) or IP(s), running Prosper (Mac) or dch serve (Mac or Linux). [How it works](prosper://help)")
            }
            // Secondary: an offline sample so the app is explorable before a real
            // machine is set up. Tucked at the bottom, out of the daily path.
            Section {
                Button { onConnect(.demo) } label: {
                    Label("Try the demo", systemImage: "play.circle")
                }
            } footer: { Text("Explore a sample session — no machine required.") }
        }
        .navigationTitle("Machines")
        .alert("The Mac was not told", isPresented: Binding(get: { store.untold != nil }, set: { if !$0 { store.untold = nil } })) {
            Button("OK") { store.untold = nil }
        } message: { Text(MachineStore.untoldText(store.untold ?? "")) }
        .toolbar { helpButton($showHelp) }
        .sheet(isPresented: $showHelp) { HelpView() }
        .sheet(item: $editing) { m in MachineEditor(store: store, draft: m) }
        .sheet(isPresented: $scanning, onDismiss: { if let m = scanned { scanned = nil; editing = m } }) {
            PairSheet(PairModel(store: store, id: nil, start: .scan, added: { scanned = $0 }))
        }
        .environment(\.openURL, OpenURLAction { url in
            if url.absoluteString == "prosper://help" { showHelp = true; return .handled }
            return .systemAction
        })
    }
}

/// Add/edit a Machine: a name plus an editable, drag-reorderable address list (PLAN §3
/// — addresses are tried in priority order, so order matters).
struct MachineEditor: View {
    @ObservedObject var store: MachineStore
    @State var draft: Machine
    @Environment(\.dismiss) private var dismiss
    @State private var editMode: EditMode = .active   // keep .onMove handles visible
    @State private var forgetting = false
    @State private var pairing: PairModel.Start?   // #3598

    private var isNew: Bool { !store.machines.contains { $0.id == draft.id } }

    var body: some View {
        NavigationStack {
            List {
                Section("Name") {
                    TextField("Studio Mac", text: $draft.name)
                        .autocorrectionDisabled()
                }
                Section {
                    ForEach(draft.addresses.indices, id: \.self) { i in
                        TextField("my-mac.tailnet.ts.net or 100.x.y.z", text: $draft.addresses[i])
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                    .onMove { from, to in draft.addresses.move(fromOffsets: from, toOffset: to) }
                    .onDelete { draft.addresses.remove(atOffsets: $0) }
                    Button { draft.addresses.append("") } label: { Label("Add address", systemImage: "plus") }
                } header: { Text("Addresses (drag to set priority)") }
                footer: { Text("Tried top-to-bottom; the first that connects wins.") }
                if !isNew {   // #2945
                    KeySection(store: store, id: draft.id, pair: { pairing = $0 }) { forgetting = true }
                } else if draft.key != nil {   // #3598: scanned
                    Section { Text(KeySection.line(draft)) } footer: { Text(PairText.ownScreen) }
                }
            }
            .sheet(item: $pairing) { start in
                // Save would drop the address the code gave.
                PairSheet(PairModel(store: store, id: draft.id, start: start, paired: { address in
                    if let address, !draft.addresses.contains(address) { draft.addresses.insert(address, at: 0) }
                }))
            }
            .navigationDestination(isPresented: $forgetting) { ForgetKeyPage(store: store, id: draft.id) }
            .environment(\.editMode, $editMode)
            .navigationTitle(isNew ? "Add machine" : "Edit machine")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { Button("Save") { save() }.disabled(!valid) }
            }
        }
        .interactiveDismissDisabled()   // swipe-down would discard unsaved reorder/name edits
    }

    private var valid: Bool {
        !draft.name.trimmingCharacters(in: .whitespaces).isEmpty
            && draft.addresses.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    private func save() {
        var m = draft
        m.name = m.name.trimmingCharacters(in: .whitespaces)
        m.addresses = m.addresses.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if isNew {
            store.add(m)
            Task { await store.greet(m.id) }   // #3636: scanned
        } else {
            store.update(m.id) { $0.edit(m) }
        }
        dismiss()
    }
}

struct SessionListView: View {
    @State var transport: SessionTransport
    let title: String
    let machine: Machine?              // nil for the demo
    @ObservedObject var store: MachineStore   // observed so handshake-populated cachedWake redraws the badge
    @ObservedObject var account: AccountStore
    var onChangeMachine: () -> Void = {}
    var openSession: String? = nil     // a tapped alert's session, opened once it is listed
    @State private var openTried = false
    @State private var sessions: [DchSession] = []
    @State private var error: String?
    @State private var notice: String?             // agent refusal; unlike `error`, gates nothing
    @State private var loading = false             // connect/list round-trip in flight
    @State private var trying: String?             // address being dialed right now
    @State private var unreachable: TransportError?   // `isDown`: the poll dials again; `offersWake`: the Wake card
    @State private var open: DchSession?          // programmatic push target
    @State private var connected = false           // the full refresh and its handshake ran here
    @State private var pollRound = 0               // bumped to list at once and poll fast again
    @State private var listedAt: Date?             // #963: the last list landed; nil forces the next poll at once
    @State private var watchRetry: Date?           // #775: refused; a fresh 0x08 may offer it again from then
    @State private var busyWait: TimeInterval?     // #827: refresh turned away "busy": the wait before it tries again
    @AppStorage(UpdateMode.key) private var updateMode = UpdateMode.live   // #764: Settings › Updates
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var renaming: DchSession?       // rename alert
    @State private var renameText = ""
    @State private var killing: DchSession?        // kill-confirm alert
    @State private var creating = false            // the New session form (#2084)
    @State private var created: DchSession?        // its session, opened once the form has gone
    @State private var sleeping = false            // sleep round-trip in flight
    // #590: the Mac's verbs, from the handshake; empty (an older Mac, the demo) hides
    // Restart, the new Stop and the ⋯ menu.
    @State private var ops: Set<SessionVerb> = []
    // #590: name → "Restarting…"/"Stopping…" while its verb runs; "" is Restart stale agents' line.
    @State private var running: [String: String] = [:]
    @State private var confirmingRestartAll = false
    @State private var stoppingAll: [String]?      // Stop all's confirm: the tab's names, counted when asked
    @State private var failed: (title: String, message: String)?   // a verb's error 0x13, as written
    @State private var showingHistory = false      // #589: the ⋯ menu's History sheet
    @State private var showingChat = false         // #646: the ⋯ menu's Chat sheet
    @State private var showingCommands = false     // #615: the ⋯ menu's Commands sheet
    @State private var pairing: PairModel.Start?   // #3598: the key card's Scan Code and Type Code
    // The chosen group's segment. Scene storage, so the list an alert or Live Activity
    // rebuilds (a new `.id`) comes back on the same tab. #967: per Mac (`DchSession.tab`).
    @SceneStorage("sessions.sidekickTabs") private var sidekickTabs = ""
    @AppStorage(DchSession.sidekickKey) private var sidekickPattern = DchSession.sidekickDefault
    @AppStorage(SidekickSync.groupsKey) private var groupsData: Data?   // #1769
    private var grouped: (primary: [DchSession], sections: [DchSession.Section]) {
        DchSession.grouped(DchSession.ordered(sessions), DchSession.groups(groupsData, sidekick: sidekickPattern))
    }
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.dismiss) private var dismiss

    // Live store snapshot so the badge tracks cachedWake after handshake (the `machine`
    // prop is a stale value-type copy captured at navigation time).
    /// #967: this Mac's chosen tab; the demo list keys as "demo".
    private var tabKey: String { machine?.id.uuidString ?? "demo" }
    /// The chosen group's id; nil is Sessions.
    private var chosenTab: String? {
        get { DchSession.tab(sidekickTabs, machine: tabKey) }
        nonmutating set { sidekickTabs = DchSession.tab(sidekickTabs, machine: tabKey, set: newValue) }
    }

    /// #967: an empty Sessions segment is dimmed and can't be chosen, so it never writes the tab;
    /// a group has a segment only with sessions (#1769). #1054: UIKit's, since the segmented Picker
    /// draws a `.disabled` segment enabled.
    private func tabPicker(_ g: (primary: [DchSession], sections: [DchSession.Section]), shows: Int?) -> some View {
        SegmentPicker(titles: ["Sessions (\(g.primary.count))"] + g.sections.map { "\($0.group.name) (\($0.sessions.count))" },
                      enabled: [!g.primary.isEmpty] + g.sections.map { _ in true },
                      selection: Binding(get: { shows.map { $0 + 1 } ?? 0 }, set: { i in
            if i > 0 { chosenTab = g.sections[i - 1].group.id } else if !g.primary.isEmpty { chosenTab = nil }
        })).header
    }

    private var liveMachine: Machine? {
        guard let id = machine?.id else { return nil }
        return store.machines.first { $0.id == id }
    }

    /// #3626: a person forgot its key, and none was seen since.
    private var keyForgotten: Bool { liveMachine?.keys.map { $0.key == nil } ?? false }

    /// Name the address being dialed, so a machine with several addresses shows the
    /// fallback walking down the list instead of one silent spinner.
    private var connectLabel: String {
        guard let a = trying, a != title else { return "Connecting to \(title)…" }
        return "Connecting to \(title) — \(a)…"
    }

    var body: some View {
        List {
            // Machine row → back to the picker to switch/manage connections.
            Button { onChangeMachine() } label: {
                // #1527: at accessibility sizes stack the name over "Change" so neither breaks mid-word.
                let names = VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.headline)
                    if let os = liveMachine?.osLine { Text(os).font(.caption).foregroundStyle(.secondary) }
                }
                let change = HStack {
                    Text("Change").font(.caption).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                }
                if typeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack { Image(systemName: "desktopcomputer"); names; WakeBadge(wake: liveMachine?.cachedWake) }
                        change
                    }
                } else {
                    HStack {
                        Image(systemName: "desktopcomputer")
                        names
                        WakeBadge(wake: liveMachine?.cachedWake)
                        Spacer()
                        change
                    }
                }
            }
            .foregroundStyle(.primary)
            // Connecting: a real round-trip is in flight and nothing resolved yet.
            if loading && sessions.isEmpty && error == nil && unreachable == nil {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(connectLabel).foregroundStyle(.secondary)
                }
            }
            // Host unreachable + a real machine → the Wake gating/waking card.
            if let e = unreachable, let card = TransportError.keyCard(e, host: title) {
                keyCard(e, card)
            } else if let e = unreachable, let m = machine, Self.offersWake(e, server: liveMachine?.server) {
                Section {
                    WakeFailedView(machine: m, message: TransportError.message(e, host: title), account: account, machines: store) { t, _ in
                        transport = t
                        unreachable = nil
                        Task { await refresh() }
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .listRowBackground(Color.clear)
                }
            } else if let line = error ?? notice ?? unreachable.map({ TransportError.message($0, host: title) }) {
                Text(line).foregroundStyle(.secondary)
            }
            if let line = running[""] {
                HStack(spacing: 10) { ProgressView(); Text(line).foregroundStyle(.secondary) }
            }
            let g = grouped
            if g.sections.isEmpty {
                ForEach(g.primary) { s in row(s) }
            } else {
                // Own section, picker as its header: the machine card above stays in one piece.
                let shows = DchSession.shown(g, tab: chosenTab)
                Section {
                    ForEach(shows.map { g.sections[$0].sessions } ?? g.primary) { s in row(s) }
                } header: {
                    tabPicker(g, shows: shows)
                } footer: {
                    // R1220-2: a session here by its title alone says so.
                    if let i = shows, g.sections[i].titleOnly { Text(DchSession.titleOnlyNote) }
                }
            }
        }
        // The chosen group's last session gone (or the group removed): back to Sessions for good.
        .onChange(of: grouped.sections.contains { $0.group.id == chosenTab }) { _, has in
            if !has { chosenTab = nil }
        }
        .navigationTitle("Sessions")
        .toolbar {
            // Only offer Sleep when remote wake is known-enabled — otherwise a tap would
            // strand the Mac asleep with no way to wake it back.
            if liveMachine?.cachedWake?.enabled == true {
                Button { Task { await sleepMachine() } } label: {
                    if sleeping { ProgressView() } else { Image(systemName: "moon") }
                }
                .disabled(sleeping || unreachable != nil || error != nil || loading)   // can't sleep an unreachable Mac
            }
            // #779: only once this screen's handshake ran (no + flashing on a dch host); a dch host lists it.
            if connected, SessionVerb.create.allowed(server: liveMachine?.server, ops: ops) {
                Button { notice = nil; creating = true } label: { Image(systemName: "plus") }
                    .disabled(sleeping || unreachable != nil || error != nil || loading)   // no new session on an unreachable Mac
            }
            controlsMenu
            Button { Task { await refresh() } } label: { Image(systemName: "arrow.clockwise") }
                .disabled(sleeping || loading)
        }
        // A `.task` reruns each time a pushed session pops back: that return is the poll's
        // cheap list, not a second handshake.
        // #3626: but after Forget one refresh each time: its handshake learns the key and lets the syncs go.
        .task { if !connected || keyForgotten { await refresh() } }
        .task(id: busyWait) { await retryBusy() }
        // Restarted (a list at once) on a return, a foreground, a sheet closing, a verb's
        // `relist`, a mode change, the watch stream offered or refused (#775). Off, nil, while the
        // app is away or a sheet covers the list; a pushed session cancels it on its own (the
        // list's `.task`s end on the push). Ending it closes the stream.
        .task(id: polling ? PollKey(round: pollRound, mode: mode, watch: SessionWatch.wanted(ops, mode)) : nil) {
            await pollStates(mode)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
            .receive(on: DispatchQueue.main)) { _ in lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled }
        // Programmatic push for tap-to-attach and newly created sessions.
        .navigationDestination(isPresented: Binding(get: { open != nil },
                                                    set: { if !$0 { open = nil } })) {
            if let open {
                // Tracked so that session's own "needs you" alert doesn't banner over it.
                TerminalScreen(transport: transport, session: open, live: open.live(in: sessions),   // #2081
                               pastesImages: SessionVerb.pasteImage.allowed(server: liveMachine?.server, ops: ops),
                               ops: ops, mac: title)   // #2083, #3660
                    .onAppear {
                        LiveStatus.shared.attached = LiveTarget(macId: liveMachine?.serverDeviceId, session: open.name)
                        if let machine {
                            let target = ShareTarget(machine: machine.id, session: open.name)
                            ShareInbox.last = target   // #610
                            ShareSuggestions.used(target, title: open.title)   // #2798
                        }
                    }
                    .onDisappear {
                        // Only our own: after a switch the next terminal's onAppear can run first.
                        if LiveStatus.shared.attached == LiveTarget(macId: liveMachine?.serverDeviceId, session: open.name) {
                            LiveStatus.shared.attached = nil
                        }
                    }
            }
        }
        .alert("Rename session", isPresented: Binding(get: { renaming != nil },
                                                      set: { if !$0 { renaming = nil } })) {
            TextField("Alias", text: $renameText)
            Button("Save") { commitRename(renameText) }
            Button("Clear", role: .destructive) { commitRename("") }
            Button("Cancel", role: .cancel) { renaming = nil }
        } message: { Text("Empty alias reverts to the original name.") }
        .alert("Stop \(killing?.title ?? "")?", isPresented: Binding(get: { killing != nil },
                                                                     set: { if !$0 { killing = nil } })) {
            Button("Stop", role: .destructive) {
                if let k = killing { Task { try? await transport.kill(name: k.name); await relist() } }
                killing = nil
            }
            Button("Cancel", role: .cancel) { killing = nil }
        } message: { Text("Ends the session and its running program. Can't be undone.") }
        .alert("Restart stale agents?", isPresented: $confirmingRestartAll) {
            Button("Restart") {
                run(SessionVerb.restart.failTitle(all: true), "Restarting stale agents…", [""]) { try await $0.restart(names: nil) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Each pauses for up to minutes.") }
        .alert("Stop \(stoppingAll?.count ?? 0) session\(stoppingAll?.count == 1 ? "" : "s")?",
               isPresented: Binding(get: { stoppingAll != nil }, set: { if !$0 { stoppingAll = nil } })) {
            Button("Stop", role: .destructive) {
                if let names = stoppingAll {
                    run(SessionVerb.stop.failTitle(all: true), "Stopping…", names) { try await $0.stop(names: names) }
                }
                stoppingAll = nil
            }
            Button("Cancel", role: .cancel) { stoppingAll = nil }
        }
        .alert(failed?.title ?? "", isPresented: Binding(get: { failed != nil }, set: { if !$0 { failed = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(failed?.message ?? "") }
        .sheet(isPresented: $showingHistory) {
            HistorySheet(transport: transport, ops: ops) { await relist() }
        }
        .sheet(isPresented: $showingChat) { ChatScreen(chat: ChatSession(transport: transport)) }
        .sheet(isPresented: $showingCommands) {
            // #735: each list fetched goes to the keyboards too, with this Mac's addresses.
            let cache = (liveMachine ?? machine).flatMap { m in CommandStore.shared().map { (store: $0, machine: m) } }
            CommandsScreen(session: CommandsSession(transport: transport, cache: cache))
        }
        .sheet(item: $pairing, onDismiss: { Task { await refresh() } }) { start in
            PairSheet(PairModel(store: store, id: machine?.id, start: start))
        }
        .sheet(isPresented: $creating, onDismiss: { if let s = created { created = nil; open = s } }) {
            // #2084: the Group picker only where the host takes a group; a chosen group tab preselects it.
            let groups = ops.contains(.createGroup) ? DchSession.groups(groupsData, sidekick: sidekickPattern) : nil
            NewSessionForm(host: title, transport: transport, sessions: sessions.map(\.name), groups: groups,
                           group: groups == nil ? nil : NewSessionForm.preselected(grouped, tab: chosenTab)) { created = $0 }
        }
    }

    /// #2945: in the sessions' place when the Mac did not prove its key.
    private func keyCard(_ e: TransportError, _ card: (title: String, text: [String])) -> some View {
        KeyCard(card: card, close: { dismiss() }) {
            if case .noSecureAnswer = e { Button("Try Again") { Task { await refresh() } } }
            if case .wrongKey = e { PairButtons { pairing = $0 } }   // #3598
        }
    }

    /// #1518: the row's actions by touch, the swipe and the long-press menu, in place of the
    /// inline buttons; a running verb's progress stays beside the row (under it at
    /// accessibility sizes, so the name and state keep the width).
    @ViewBuilder private func row(_ s: DchSession) -> some View {
        let actions = s.rowActions(ops: ops, busy: running[s.name] != nil)
        let label = SessionRow(session: s)
            .contentShape(Rectangle())
            .onTapGesture { open = s }
            .accessibilityAction { open = s }
        // #590: its verb runs; the row still opens, and every other row is free.
        let progress = running[s.name].map { text in
            HStack(spacing: 6) { ProgressView(); Text(text).font(.caption).foregroundStyle(.secondary) }
        }
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .trailing, spacing: 8) { label; progress }
            } else {
                HStack(spacing: 16) { label; progress }
            }
        }
        .swipeActions(allowsFullSwipe: false) {
            // The first is the outermost: Stop at the edge, as the menu's last verb.
            ForEach(actions.reversed(), id: \.self) { a in
                if case .openPR = a {} else { action(a, s, swipe: true) }
            }
        }
        .contextMenu {
            ForEach(actions, id: \.self) { a in action(a, s, swipe: false) }
        }
    }

    /// One row action, as the old inline buttons ran it. A swipe's Stop is red but not
    /// `.destructive`: that role animates the row out before the session has gone.
    @ViewBuilder private func action(_ a: SessionRowAction, _ s: DchSession, swipe: Bool) -> some View {
        switch a {
        case .rename:
            Button { renaming = s; renameText = s.alias ?? "" } label: { Label("Rename", systemImage: "pencil") }
                .tint(.gray)
        case .restart:
            Button {
                run(SessionVerb.restart.failTitle(all: false), "Restarting…", [s.name]) { try await $0.restart(names: [s.name]) }
            } label: { Label("Restart agent", systemImage: "arrow.triangle.2.circlepath") }
                .tint(.blue)
        case .stop:
            // #590: the Mac's Stop runs unasked (dch records it, so it can be revived);
            // an older Mac has only kill, which can't be undone, so that one asks.
            Button(role: swipe ? nil : .destructive) {
                if ops.contains(.stop) {
                    run(SessionVerb.stop.failTitle(all: false), "Stopping…", [s.name]) { try await $0.stop(names: [s.name]) }
                } else { killing = s }
            } label: { Label("Stop", systemImage: "xmark.circle") }
                .tint(.red)
        case let .openPR(chip, url):
            Link(destination: url) { Label("Open \(chip)", systemImage: "arrow.up.right.square") }
        }
    }

    /// #590: the Mac's ⋯ (Agent Island): Restart stale agents (#706: stale only, as the Mac's;
    /// no force here) and Stop all in <tab>…, each on its op.
    /// #589: and History, on any of the Mac's verbs. #646: and Chat, on `.chat`. #615: and
    /// Commands, on `.commands`.
    @ViewBuilder private var controlsMenu: some View {
        // #656: items only from `menuItems`, so the gate and the menu can't drift.
        let items = ops.intersection(SessionVerb.menuItems)
        if !items.isEmpty {
            Menu {
                if items.contains(.history) {
                    Button { showingHistory = true } label: { Label("History", systemImage: "clock.arrow.circlepath") }
                }
                if items.contains(.chat) {
                    Button { showingChat = true } label: { Label("Chat", systemImage: "bubble.left.and.bubble.right") }
                }
                if items.contains(.commands) {
                    Button { showingCommands = true } label: { Label("Commands", systemImage: "command") }
                }
                if items.contains(.restart) {
                    Button("Restart stale agents") { confirmingRestartAll = true }
                        .disabled(sessions.isEmpty || running[""] != nil)
                }
                if items.contains(.stop) {
                    let tab = shownTab, names = tab.sessions.map(\.name).filter { running[$0] == nil }
                    Button("Stop all in \(tab.name)…", role: .destructive) { stoppingAll = names }
                        .disabled(names.isEmpty)
                }
            } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("Session controls")
                .disabled(sleeping || unreachable != nil || error != nil)
        }
    }

    /// #590: the visible tab, for Stop all: its name and its sessions.
    private var shownTab: (name: String, sessions: [DchSession]) {
        let g = grouped
        return DchSession.shown(g, tab: chosenTab).map { (g.sections[$0].group.name, g.sections[$0].sessions) } ?? ("Sessions", g.primary)
    }

    /// #590: run a verb, `rows` showing `text` until its one reply lands (hours, for a
    /// queued restart), then re-list. Its error goes up as the Mac wrote it, under `title` (#589).
    private func run(_ title: String, _ text: String, _ rows: [String],
                     _ op: @escaping (SessionTransport) async throws -> [String]) {
        for n in rows { running[n] = text }
        let t = transport
        Task {
            if let f = await Self.attempt(title, on: t, op) { failed = f }
            for n in rows where running[n] == text { running[n] = nil }
            await relist()
        }
    }

    /// #589: one verb's reply as its alert: nil when it went through (or was cancelled),
    /// else `title` over the Mac's message as written ("2 resumed, 1 failed"). #2814: a lost
    /// reply has its own title, not a failure's.
    static func attempt(_ title: String, on t: SessionTransport,
                        _ op: (SessionTransport) async throws -> [String]) async -> (title: String, message: String)? {
        do { _ = try await op(t); return nil } catch {
            return isCancellation(error) ? nil : (TransportError.title(error, failTitle: title), error.localizedDescription)
        }
    }

    /// The poll runs: the app in front and no sheet over the list.
    private var polling: Bool {
        scenePhase == .active && !showingHistory && !showingChat && !showingCommands
    }

    /// The mode the poll goes by: Settings › Updates, Battery saver in Low Power Mode.
    private var mode: UpdateMode { UpdateMode.resolve(stored: updateMode.rawValue, lowPower: lowPower) }
    private struct PollKey: Equatable { let round: Int; let mode: UpdateMode; let watch: Bool }
    /// #775: the polling task runs the watch stream, not the poll.
    private var watching: Bool { polling && SessionWatch.wanted(ops, mode) }

    /// After a verb that changes the list: listed again at once, and the poll back to its
    /// fastest. The full refresh only when the screen is in error, which a list can't clear.
    /// #775: with the stream up the Mac re-lists on its own; one list now only keeps it snappy.
    private func relist() async {
        guard error == nil, unreachable == nil else { return await refresh() }
        notice = nil
        guard watching else { listedAt = nil; pollRound += 1; return }
        if let list = try? await transport.listSessions() { show(list) }
    }

    /// A list from the poll or the stream: kept for the widget, shown when it moved. An equal
    /// array still marks the state dirty and redraws every row.
    private func show(_ list: [DchSession]) {
        remember(list)
        listedAt = Date()
        if !loading, list != sessions { sessions = list }
    }

    /// #775: the list as the Mac pushes it, until the task ends. Refused (error 0x13, or the
    /// Mac closed it): "watch" leaves `ops`, so the key changes and the poll takes over, and
    /// the 0x2d sync goes back to its own triggers.
    private func watchStates() async {
        let refused = await SessionWatch.run(transport, device: SessionWatch.device,
                                             ready: { error == nil && !loading },
                                             down: { unreachable }, redial: { await refresh() },
                                             listedAt: { listedAt }, apply: show)
        guard refused, !Task.isCancelled else { return }
        watchRetry = Date().addingTimeInterval(SessionWatch.retry)
        ops.remove(.watch)
        SidekickSync.offer(ops, over: transport)
    }

    /// #775: after a refusal, a fresh 0x08 at most once a `SessionWatch.retry`: "watch" back in
    /// its ops changes the key, and the stream takes over again.
    private func recheckWatch() async {
        watchRetry = Date().addingTimeInterval(SessionWatch.retry)
        guard let t = transport as? ProsperTransport, let info = try? await store.machineInfo(over: t), !Task.isCancelled,
              info.ops.contains(.watch), MachineInfo.supports(info.proto) else { return }
        watchRetry = nil
        SidekickSync.offer(info.ops, over: t)
        ops = info.ops
    }

    /// Poll the sessions' states while the list is on screen (`polling`).
    ///
    /// The row's working/idle/blocked label is the reason to open the list at all, and
    /// without the poll it stays frozen at whatever the last manual refresh saw. Each poll
    /// is a connection of its own, so the wait grows while nothing moves (`SessionPoll`).
    private func pollStates(_ mode: UpdateMode) async {
        // Only ever started while polling (`.task(id:)`), so a change cancels the loop
        // outright instead of leaving a timer ticking.
        guard polling else { return }
        if SessionWatch.wanted(ops, mode) { return await watchStates() }
        // A first appearance has `.task { refresh() }` in flight, so it waits. Any restart
        // after that lists at once: the rows are as old as the time away. #963: not one a
        // list just answered, the launch's scene turning active after that refresh.
        await SessionPoll.run(transport, mode: mode,
                              first: SessionPoll.first(connected: connected, listedAt: listedAt, mode: mode),
                              shown: { sessions }, ready: { error == nil && !loading },
                              apply: show, refused: { error = $0.localizedDescription },
                              down: { unreachable }, redial: { await refresh() }, listed: {
            if mode == .live, let due = watchRetry, Date() >= due { await recheckWatch() }
        }, listedAt: { listedAt })
    }

    private func commitRename(_ alias: String) {
        guard let r = renaming else { return }
        let a = alias.trimmingCharacters(in: .whitespaces)
        let t = transport
        Task {
            if let f = await Self.rename(r.name, to: a.isEmpty ? nil : a, on: t) { failed = f }
            await relist()
        }
        renaming = nil
    }

    /// #814: a rename's alert, as `attempt` words it: nil when it went through or was cancelled.
    static func rename(_ name: String, to alias: String?, on t: SessionTransport) async -> (title: String, message: String)? {
        await attempt("Rename failed", on: t) { try await $0.rename(name: name, alias: alias); return [] }
    }

    /// Open a throwaway session that triggers `prosper://sleep` on the Mac, then
    /// drop it. `open` runs the URL through the local Prosper app (PowerSleepControl)
    /// which sleeps the machine; the session exits on its own and we close our end.
    /// The Mac then goes unreachable, so we pop back to the machine picker — staying
    /// on a session list whose host just fell asleep would only show dead rows.
    private func sleepMachine() async {
        sleeping = true
        defer { sleeping = false }
        do {
            let stream = try await withDeadline(seconds: 8) {
                try await transport.create(
                    name: nil, command: ["sh", "-c", "open prosper://sleep; exit 0;"], cols: 80, rows: 24)
            }
            stream.close()
            onChangeMachine()
        } catch {
            guard !isCancellation(error) else { return }
            self.error = error.localizedDescription
        }
    }

    private func refresh() async {
        // #779: a host refused for a newer protocol gets only the 0x08 that may lift it.
        if let m = liveMachine, !MachineInfo.supports(m.proto), let t = transport as? ProsperTransport {
            loading = true
            let info = try? await store.machineInfo(over: t)
            loading = false
            if let info { store.update(m.id) { $0.adopt(info) } }
            guard MachineInfo.supports(info?.proto ?? m.proto) else { busyWait = nil; return refuse() }
        }
        loading = true
        trying = nil                 // never label this dial with the previous one's address
        defer { trying = nil }
        do {
            sessions = try await listWalkingAddresses()
            listedAt = Date()
            remember(sessions)
            error = nil
            notice = nil
            unreachable = nil
            // Only a listed session: attaching to a name that's gone would create it anew.
            if !openTried, let name = openSession {
                openTried = true
                open = sessions.first { $0.name == name }
            }
            loading = false          // connected: stop spinning + re-enable +/refresh BEFORE the slow handshake
            await handshake()        // opportunistic, may take ~2s — must not gate the toolbar
            if !Task.isCancelled { connected = true }   // a push mid-handshake: again on the return
            busyWait = nil           // #827: last: it ends the retry task, which may be the one running this
        } catch let e as TransportError {
            loading = false
            busyWait = Self.retryWait(e)
            // Down on a real machine → the poll dials again, under the Wake card where waking can
            // help; other errors (protocol/rejected) are plain text and hold until a refresh.
            if e.isDown, machine != nil {
                // #3714: Refresh can bring this card in the middle of a long wait: the next dial counts from the card.
                if RefusedPort.isRefused(e), !RefusedPort.isRefused(unreachable) { pollRound += 1 }
                unreachable = e
                error = nil
            } else {
                error = TransportError.message(e, host: title)
                unreachable = nil
            }
        } catch {
            loading = false
            // Leaving the screen cancels this task; that is not a failure and must never
            // reach the UI as "Swift.CancellationError".
            guard !isCancellation(error) else { return }
            self.error = error.localizedDescription
            unreachable = nil
            busyWait = nil
        }
    }

    /// #827: a refresh turned away "busy" tries again, its message on the error line meanwhile,
    /// until one lists or fails otherwise. Leaving the screen cancels it.
    private func retryBusy() async {
        while let wait = busyWait {
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if error != nil, !loading { await refresh() }   // not over a manual refresh still in flight
        }
    }

    /// The Wake card for `e`: not on a dch host, which has no wake (#779), nor for a Mac that Tailscale
    /// does not reach (#2944): waking it changes nothing.
    static func offersWake(_ e: TransportError, server: String?) -> Bool {
        if case .hostUnreachable = e { return server != "dch" }
        return false
    }

    /// #827: the wait before a refresh turned away "busy" (the host's connection limit) tries
    /// again, the poll's failure backoff; nil for every other error, which holds until a refresh.
    static func retryWait(_ error: Error) -> TimeInterval? {
        if case TransportError.refused("busy", _) = error { return SessionPoll.failed(after: nil) }
        return nil
    }

    /// #779: a host on a newer protocol. Its rows go and the screen shows why; the poll, the
    /// stream and every control wait on `error`, so nothing more is sent to it.
    private func refuse() {
        sessions = []
        ops = []
        error = Self.newerProtocol
    }
    static let newerProtocol = "This host needs a newer Prosper. Update the app."

    /// The sessions widget's snapshot (#611): a saved Mac's list, as just listed. The share
    /// sheet's suggestions (#2798) lose the sessions it no longer has.
    private func remember(_ list: [DchSession]) {
        guard let m = liveMachine ?? machine else { return }
        SessionsSnapshot.save(SessionsSnapshot(machine: m, sessions: list))
        ShareSuggestions.listed(list, on: m.id)
    }

    /// List the sessions, walking the machine's addresses in priority order (PLAN §3).
    /// A wrong or asleep address answers with silence, not a refusal, so each gets its
    /// own 5s deadline and the transport is swapped to whichever address answered —
    /// attaching afterwards uses the live one, not the dead first entry.
    ///
    /// Always dialed from the machine's CURRENT addresses, never from the `transport` this
    /// screen was built with: that one is a snapshot, so a single-address machine kept
    /// talking to whatever host the snapshot named after the addresses were edited.
    private func listWalkingAddresses() async throws -> [DchSession] {
        guard let mac = liveMachine ?? machine, !mac.addresses.isEmpty else {
            return try await transport.listSessions()      // the demo has no addresses
        }
        let hit = try await connectFirstTransport(mac) { trying = $0 }
        transport = hit.transport
        return hit.sessions
    }

    /// Opportunistic identity handshake (PLAN §3): send 0x08, and if a 0x18 reply lands
    /// within the timeout, overwrite the machine's serverDeviceId/wakeId (refresh, not
    /// first-write-wins) and refresh cachedWake from /meta when signed in. Legacy Macs
    /// never reply → left untouched.
    private func handshake() async {
        guard let m = machine, let t = transport as? ProsperTransport else { return }
        guard let info = try? await store.machineInfo(over: t) else { return }
        store.update(m.id) { $0.adopt(info) }
        // #779: a newer protocol: nothing more goes to this host, the syncs below included.
        guard MachineInfo.supports(info.proto) else { return refuse() }
        ops = info.ops
        offerSyncs(info, over: t)
        // #2945: its key, if it offers one and none is known. Its own task: a blocked port never holds the list. What
        // waited for a key goes now.
        let held = liveMachine?.keys?.held == true
        Task { if await store.learn(info, over: t, for: m.id), held { offerSyncs(info, over: t) } }
        if let session = account.session, let wakeId = info.wakeId {
            let meta = await WakeClient(session: session).meta(wakeId: wakeId)
            store.update(m.id) { mm in
                switch meta {
                case .enabled(let batt, _): mm.cachedWake = WakeInfo(enabled: true, intervalAC: nil, intervalBatt: batt)
                case .disabled:          mm.cachedWake = WakeInfo(enabled: false, intervalAC: nil, intervalBatt: nil)
                case .unknown:           break
                }
            }
        }
    }

    /// What goes by itself once a Mac answered. #2945: `byItself`, so nothing goes while its key is forgotten.
    private func offerSyncs(_ info: MachineInfo, over live: ProsperTransport) {
        guard let m = machine else { return }
        let t = live.byItself
        // #614: the Mac's snippets and quicklinks, for the keyboards and the terminal bar; not
        // on the Mac, which has them already. Its own task: a slow reply never holds the list.
        #if !targetEnvironment(macCatalyst)
        if info.ops.contains(.library), let mm = liveMachine { Task { try? await MacLibrary.sync(mm, over: t) } }
        if let mm = liveMachine, SessionVerb.commands.allowed(server: info.server, ops: info.ops) {
            CommandStore.shared()?.connected(mm)   // #735: the keyboards' Commands tile; #779: never a dch host without commands
        }
        // #621: and a sync, if it lists clipboard; #2493: the keyboards' push to this Mac too
        ClipboardSync.offer(info.ops, over: t, machine: m.id.uuidString, addresses: (liveMachine ?? m).addresses)
        SnippetPush.offer(info.ops, over: t, machine: m.id.uuidString)   // #730: the phone's snippets, if it lists snippets_put
        #endif
        SidekickSync.offer(info.ops, over: t)   // #761: the sidekick pattern, if it lists sidekick
    }
}

extension DchSession {
    /// Display order for the Sessions screen: by the alias or name (`orderTitle`), case-insensitive and
    /// numeric-aware (s2 before s10), ties on `name`. Applied at render time so
    /// `sessions` (and the poll's equality check) stays in server order.
    static func ordered(_ list: [DchSession]) -> [DchSession] {
        list.sorted {
            let c = $0.orderTitle.localizedStandardCompare($1.orderTitle)
            return c == .orderedSame ? $0.name < $1.name : c == .orderedAscending
        }
    }

    /// Settings key and default for the sidekick name pattern.
    static let sidekickKey = "sidekickPattern"
    static let sidekickDefault = "-qa"

    // `split` and its matcher: Sidekick.swift (#761).

    /// The section shown, nil for Sessions: the chosen group's while it has sessions; the first
    /// group's when they are all there is (an empty Sessions tab reads as a Mac with no sessions).
    static func shown(_ g: (primary: [DchSession], sections: [Section]), tab: String?) -> Int? {
        g.sections.firstIndex { $0.group.id == tab } ?? (g.primary.isEmpty && !g.sections.isEmpty ? 0 : nil)
    }

    /// #967: the chosen group per Mac, nil for Sessions. `stored` is comma-separated
    /// "machine=group id", or a bare "machine" for the Sidekicks group (as before #1769).
    static func tab(_ stored: String, machine: String) -> String? {
        for e in stored.split(separator: ",") {
            let p = e.split(separator: "=", maxSplits: 1)
            if p.first == Substring(machine) { return p.count > 1 ? String(p[1]) : "sidekicks" }
        }
        return nil
    }

    static func tab(_ stored: String, machine: String, set id: String?) -> String {
        var ids = stored.split(separator: ",").map(String.init).filter { $0.split(separator: "=", maxSplits: 1).first != Substring(machine) }
        if let id { ids.append("\(machine)=\(id)") }
        return ids.joined(separator: ",")
    }
}

extension SessionVerb {
    /// #590: the verbs with an item in the ⋯ menu, which builds from these alone. #656: revive,
    /// pin and forget have their own buttons, library and clipboard none.
    static let menuItems: Set<SessionVerb> = [.history, .chat, .commands, .restart, .stop]

    /// #590: the ⋯ menu shows on any verb with an item in it, never empty (#656).
    static func menuShown(_ ops: Set<SessionVerb>) -> Bool {
        !ops.isDisjoint(with: menuItems)
    }

    /// #589: an error alert's title. A named row's verb is "Resume failed", "Restart failed",
    /// "Stop failed"; an all-run's is the action itself, as the island labels it ("Resume
    /// interrupted", "Restart stale agents"), over the Mac's summary ("2 resumed, 1 failed").
    func failTitle(all: Bool) -> String {
        switch self {
        case .history: "History"
        case .revive:  all ? "Resume interrupted" : "Resume failed"
        case .restart: all ? "Restart stale agents" : "Restart failed"
        case .stop:    all ? "Stop all" : "Stop failed"
        case .library: "Sync from Mac"
        case .pin:     "Pin failed"
        case .forget:  all ? "Clear unpinned" : "Remove failed"
        case .clipboard: "Clipboard sync"   // #621: never shown, a sync failure is only logged
        case .chat:    "Chat"   // #646: never shown, a chat's error stays inline in the chat
        case .commands: "Commands"   // #615: never shown, a command's error stays inline
        case .reviveNoMessage: all ? "Resume interrupted (no message)" : "Resume (no message) failed"   // #668
        case .clipboardMaxSide: "Clipboard sync"   // #712: never shown, as clipboard's
        case .snippetsPut: "Snippet sync"   // #730: never shown, a push failure is only logged
        case .sidekick: "Sidekick sync"   // #761: never shown, a sync failure is only logged
        case .groups: "Groups sync"   // #1769: never shown, as sidekick's
        case .watch: "Session list"   // #775: never shown, a refused stream falls back to the poll
        case .create, .createGroup: "New session"   // #779: never shown, the + hides instead; #2084 inline in the form
        case .pasteImage: "Image paste"   // #779: never shown, the terminal says it in its status line
        case .ctl, .xray: "X-ray"   // #2083: never shown, a failed read is only logged
        case .ctlTell: "Voice message"   // #3331: never shown, voice mode says it in its own words
        case .ctlInterrupt: "Interrupt"   // #3333: never shown, as ctlTell's
        case .signIn: "Sign-in"   // #3585: never shown, its cards say it in their own words
        }
    }
}

extension DchHistoryRow {
    /// #593: the agent's session name outranks the dch name, as on the Sessions tab.
    var title: String { alias ?? agentName ?? name }

    /// #589: the island's end words (#585); nothing the user did on purpose reads as a crash.
    /// "closed" (dch -k), "exited" / "exited (N)", "ended (signal N)" for TERM, HUP and INT,
    /// "crashed (signal N)" for any other signal, "vanished" ("" too); else as dch wrote it.
    static func endLabel(_ end: String) -> String {
        switch end {
        case "", "vanished": return "vanished"
        case "killed": return "closed"
        case "exit 0": return "exited"
        case "signal 15", "signal 1", "signal 2": return "ended (\(end))"
        default:
            if end.hasPrefix("signal ") { return "crashed (\(end))" }
            if end.hasPrefix("exit ") { return "exited (\(end.dropFirst(5)))" }
            return end
        }
    }

    /// #634: a row's swipes. Pin or Unpin on `.pin`, Remove on `.forget` but never on a pinned
    /// row (the Mac refuses it): Unpin first. An older Mac offers neither.
    enum Action { case pin, unpin, remove }
    static func actions(_ r: DchHistoryRow, ops: Set<SessionVerb>) -> [Action] {
        (ops.contains(.pin) ? [r.pinned ? .unpin : .pin] : []) + (ops.contains(.forget) && !r.pinned ? [.remove] : [])
    }

    /// #634: Clear unpinned shows on `.forget`, with an unpinned row to clear.
    static func clearShown(_ rows: [DchHistoryRow], ops: Set<SessionVerb>) -> Bool {
        ops.contains(.forget) && rows.contains { !$0.pinned }
    }

    /// #634: "Cleared 12", plus ", 1 failed" when any did.
    static func clearedLabel(_ c: HistoryCleared) -> String {
        "Cleared \(c.cleared)" + (c.failed > 0 ? ", \(c.failed) failed" : "")
    }

    /// #589: "Resume interrupted (N)", N the records dch's revive-all takes; nil (no button) at 0.
    static func resumeAllLabel(_ rows: [DchHistoryRow]) -> String? {
        let n = rows.filter(\.takes).count
        return n > 0 ? "Resume interrupted (\(n))" : nil
    }

    /// #668: "No message" beside every Resume and Resume interrupted, only while the Mac's
    /// dch takes --no-message (1.27.0, `.reviveNoMessage`).
    static func noMessageShown(_ ops: Set<SessionVerb>) -> Bool {
        ops.isSuperset(of: [.revive, .reviveNoMessage])
    }
}

/// #589: the Mac's History tab (Agent Island): ended sessions, newest first, each with
/// Resume (on `.revive`), and Resume interrupted over them. As on the Mac, neither asks
/// first nor opens the session: the resumed one shows up in the list. After every reply,
/// an error too, the history reloads and `changed` re-lists the sessions. Pinned rows come
/// first, as the Mac orders them; swipes pin, unpin and remove, and Clear unpinned asks first (#634).
struct HistorySheet: View {
    let transport: SessionTransport
    let ops: Set<SessionVerb>
    private var canRevive: Bool { ops.contains(.revive) }
    let changed: () async -> Void
    @State private var rows: [DchHistoryRow]?
    @State private var error: String?              // the history read's, as written (dch too old)
    // Names resuming; "" is Resume interrupted. ponytail: lost when the sheet closes (the
    // revive still runs and the list still re-lists); lift into SessionListView if it matters.
    @State private var running: Set<String> = []
    @State private var failed: (title: String, message: String)?
    @State private var note: String?               // #925: the Mac's note on an ok Resume; not an error
    @State private var confirmClear = false
    @State private var clearing = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack {
            List {
                if let note { Text(note).foregroundStyle(.secondary) }
                if let error {
                    Text(error).foregroundStyle(.secondary)
                } else if let rows, rows.isEmpty {
                    Text("No ended sessions.").foregroundStyle(.secondary)
                } else if rows == nil {
                    ProgressView()
                }
                if canRevive, let rows {
                    if running.contains("") {
                        HStack(spacing: 10) { ProgressView(); Text("Resuming…").foregroundStyle(.secondary) }
                    } else if let label = DchHistoryRow.resumeAllLabel(rows) {
                        let all = Button(label) { resume(nil) }
                            .accessibilityHint("Brings back the sessions that ended abnormally in the last 3 days")
                        if DchHistoryRow.noMessageShown(ops) {
                            // #668: side by side while they fit, else stacked; neither truncates.
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 12) { all.buttonStyle(.borderless); Spacer(minLength: 0); noMessage(nil) }
                                VStack(alignment: .leading, spacing: 8) { all.buttonStyle(.borderless); noMessage(nil) }
                            }
                        } else {
                            all
                        }
                    }
                }
                if let rows, DchHistoryRow.clearShown(rows, ops: ops) {
                    if clearing {
                        HStack(spacing: 10) { ProgressView(); Text("Clearing…").foregroundStyle(.secondary) }
                    } else {
                        Button("Clear unpinned", role: .destructive) { confirmClear = true }
                    }
                }
                ForEach(rows ?? [], id: \.name) { r in
                    row(r).swipeActions(allowsFullSwipe: false) {
                        ForEach(DchHistoryRow.actions(r, ops: ops), id: \.self) { a in
                            switch a {
                            case .pin:    Button("Pin") { act(r.name, .pin) }.tint(.orange)
                            case .unpin:  Button("Unpin") { act(r.name, .unpin) }.tint(.gray)
                            case .remove: Button("Remove", role: .destructive) { act(r.name, .remove) }
                            }
                        }
                    }
                }
            }
            .navigationTitle("History")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .task { await reload() }
            .refreshable { await reload() }
            .confirmationDialog("Clear unpinned?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Clear unpinned", role: .destructive) { clear() }
            } message: { Text("Removes every unpinned record from the Mac's History.") }
            .alert(failed?.title ?? "", isPresented: Binding(get: { failed != nil }, set: { if !$0 { failed = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(failed?.message ?? "") }
        }
    }

    private func row(_ r: DchHistoryRow) -> some View {
        let end = DchHistoryRow.endLabel(r.end)
        let seen = r.lastSeen > 0
            ? Date(timeIntervalSince1970: TimeInterval(r.lastSeen)).formatted(.relative(presentation: .named)) : nil
        let ran = Duration.seconds(r.runtime)
            .formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
        // #656: at accessibility sizes the name and caption wrap in full and Resume goes under them.
        let ax = typeSize.isAccessibilitySize
        let text = VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(r.title).lineLimit(ax ? nil : 1)
                if r.pinned {
                    Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary).accessibilityLabel("Pinned")
                }
            }
            // #585: only a crash is coloured, the island's orange.
            (Text(end).foregroundColor(end.hasPrefix("crashed") ? .orange : .secondary)
                + Text([seen, "ran \(ran)"].compactMap { $0 }.map { " · \($0)" }.joined()).foregroundColor(.secondary))
                .font(.caption).lineLimit(ax ? nil : 2)   // #656: "ran 1h…" wraps at large type, not cut
            if let cwd = r.cwd, !cwd.isEmpty {
                Text(cwd).font(.caption2.monospaced()).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
            }
        }
        let action = Group {
            if running.contains(r.name) {
                HStack(spacing: 6) { ProgressView(); Text("Resuming…").font(.caption).foregroundStyle(.secondary) }
            } else if canRevive {
                // #668: "No message" under Resume keeps the row's text as wide as before.
                VStack(alignment: ax ? .leading : .trailing, spacing: 6) {
                    Button("Resume") { resume(r.name) }.buttonStyle(.borderless)
                    if DchHistoryRow.noMessageShown(ops) { noMessage(r.name) }
                }
            }
        }
        return Group {
            if ax {
                VStack(alignment: .leading, spacing: 8) { text; action }
            } else {
                HStack(spacing: 12) { text; Spacer(minLength: 0); action.layoutPriority(1) }
            }
        }
    }

    /// #668: a record's (or Resume interrupted's, nil) Resume (no message).
    private func noMessage(_ name: String?) -> some View {
        Button("No message") { resume(name, noMessage: true) }
            .buttonStyle(.borderless)
            .accessibilityLabel(name == nil ? "Resume interrupted (no message)" : "Resume (no message)")
            .accessibilityHint("Relaunches without typing the resume message")
    }

    /// A record's Resume, or Resume interrupted (nil). Minutes, at worst: the row shows
    /// "Resuming…" meanwhile and every other row stays free.
    private func resume(_ name: String?, noMessage: Bool = false) {
        let key = name ?? ""
        running.insert(key)
        note = nil
        let t = transport
        Task {
            if let f = await Self.resume(name, noMessage: noMessage, on: t, note: { note = $0 }) { failed = f }
            running.remove(key)
            await reload()
            await changed()
        }
    }

    /// One revive: a record's `{"name"}`, or `{"all":true}` for nil. nil when it went
    /// through, else its alert ("Resume failed" for a name, "Resume interrupted" for all).
    /// #668: `noMessage` adds `"no_message":true`; no deadline, the Mac waits up to 5 min.
    static func resume(_ name: String?, noMessage: Bool = false, on t: SessionTransport,
                       note: (String) -> Void = { _ in }) async -> (title: String, message: String)? {
        let verb: SessionVerb = noMessage ? .reviveNoMessage : .revive
        return await SessionListView.attempt(verb.failTitle(all: name == nil), on: t) {
            let r = try await $0.revive(name: name, noMessage: noMessage)
               // #925
            if let m = r.message { note(m) }   // #925
            return r.names
        }
    }

    /// #634: one swipe; its error goes up through the alert, then the history reloads.
    private func act(_ name: String, _ a: DchHistoryRow.Action) {
        let t = transport
        Task {
            if let f = await Self.act(name, a, on: t) { failed = f }
            await reload()
        }
    }

    static func act(_ name: String, _ a: DchHistoryRow.Action, on t: SessionTransport) async -> (title: String, message: String)? {
        switch a {
        case .pin:    await SessionListView.attempt("Pin failed", on: t) { try await $0.pin(name: name, pin: true) }
        case .unpin:  await SessionListView.attempt("Unpin failed", on: t) { try await $0.pin(name: name, pin: false) }
        case .remove: await SessionListView.attempt(SessionVerb.forget.failTitle(all: false), on: t) { try await $0.forget(name: name) }
        }
    }

    private func clear() {
        clearing = true
        let t = transport
        Task {
            failed = await Self.clear(on: t)
            clearing = false
            await reload()
        }
    }

    /// #634: Clear unpinned's one alert, its tally or the Mac's error; nil only when cancelled.
    static func clear(on t: SessionTransport) async -> (title: String, message: String)? {
        let title = SessionVerb.forget.failTitle(all: true)
        do { return (title, DchHistoryRow.clearedLabel(try await t.forgetAll())) } catch {
            return isCancellation(error) ? nil : (title, error.localizedDescription)
        }
    }

    private func reload() async {
        do {
            rows = try await transport.history()
            error = nil
        } catch let e {
            if !isCancellation(e) { error = e.localizedDescription }
        }
    }
}

/// Small "remote-wake ready" chip shown on machine rows (picker + session header).
/// Renders only when wake is known-enabled; the minutes come from the cached battery
/// cadence we inferred from `/wake/:id/meta` (falls back to the AC cadence).
struct WakeBadge: View {
    let wake: WakeInfo?
    var body: some View {
        if let w = wake, w.enabled {
            let secs = w.intervalBatt ?? w.intervalAC
            HStack(spacing: 3) {
                Image(systemName: "sunrise.fill")
                Text(secs.map { "\(max(1, $0 / 60)) min" } ?? "Wake")
            }
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(.orange.opacity(0.18), in: Capsule())
            .foregroundStyle(.orange)
            .accessibilityLabel(secs.map { "Remote wake ready, checks every \($0 / 60) minutes" } ?? "Remote wake ready")
        }
    }
}

/// Stand-in transport (PLAN §12: build UI before the server exists).
final class MockTransport: SessionTransport {
    func listSessions() async throws -> [DchSession] {
        [DchSession(name: "prosper-main", alias: nil),
         DchSession(name: "bookplay-main", alias: "Bookplay")]
    }
    func attach(name: String, cols: Int, rows: Int) async throws -> TerminalStream {
        throw TransportError.notConnected
    }
    func create(name: String?, command: [String], cols: Int, rows: Int, group: String?) async throws -> TerminalStream {
        throw TransportError.notConnected
    }
    func kill(name: String) async throws {}
    func rename(name: String, alias: String?) async throws {}
}

extension ShareItem {
    /// What the terminal's own keys send for it: the image as the Paste key sends one (the
    /// Mac's clipboard, then ^V), then the text as ONE bracketed paste, never a Return.
    /// Bracketed regardless: a fresh terminal hasn't heard the host's 2004 yet (`sendText`).
    var outbound: [Outbound] {
        (image.map { [.clipboard($0), .bytes([0x16])] } ?? [])
            + (text.map { [.bytes(TerminalMath.pasteBytes($0))] } ?? [])
    }
}

extension SessionConnection {
    /// A share, queued until the session is live like anything typed before it is.
    func deliver(_ item: ShareItem?) {
        var item = item
        // #779: a host without image paste gets neither the image nor its ctrl-V; the text still goes.
        if !pastesImages, item?.image != nil { item?.image = nil; refuseImagePaste() }
        for out in item?.outbound ?? [] {
            switch out {
            case .bytes(let b): send(b[...])
            case .clipboard(let png): putClipboard(png)
            }
        }
    }
}
