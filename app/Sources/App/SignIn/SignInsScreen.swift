import SwiftUI

/// #3584: what is signed in on one Mac.
struct SignInMac: Identifiable, Equatable, PasskeyPrivate {
    let id: UUID
    let name: String
    /// nil: the list could not be read.
    private(set) var logins: [SignInList.Login]?
    /// `end` could not close these.
    private(set) var notClosed: Set<String> = []
    /// The same for End All while there is no list to mark them in.
    private(set) var allNotClosed = false

    var sizes: KeyValuePairs<String, Int> { ["logins": logins?.count ?? -1] }

    init(id: UUID, name: String, logins: [SignInList.Login]?) {
        (self.id, self.name, self.logins) = (id, SignInNames(mac: name).mac, logins)
        notClosed = Set((logins ?? []).filter(\.state.isOver).map(\.id))
    }

    /// The reply to `end`. `login` nil: to End All. A row goes only when the Mac has nothing left open; one that was ended already
    /// goes too.
    mutating func ended(_ login: String?, _ reply: SignInEnded) {
        let named = (logins ?? []).map(\.id).filter { login == nil || $0 == login }
        if reply.left > 0 {
            notClosed.formUnion(named)
            allNotClosed = logins == nil
        } else if let login {
            logins?.removeAll { $0.id == login }
        } else {
            (logins, allNotClosed) = ([], false)
        }
    }
}

/// #3584: Settings, Sign-ins. It says what was tapped and does nothing of it itself.
struct SignInsScreen: View {
    /// First use; the steps go away when all three are done.
    struct Setup: Equatable {
        var hasScanned: Bool, isOnAtMac: Bool, isAllowed: Bool
        /// From iOS 26.2 the app can open the right page of Settings.
        var canOpenSettings: Bool
        var isDone: Bool { hasScanned && isOnAtMac && isAllowed }
    }
    enum Action: Equatable { case scanCode, openSettings, check }
    /// #3636: why a Mac has no list, or what went wrong with the last thing asked of it. `isAll`: there is nothing to end there.
    struct Note: Equatable { let text: String, isAll: Bool }

    let setup: Setup, store: SignInTargetStore, macs: [SignInMac]
    var notes: [SignInMac.ID: Note] = [:]
    /// #3636: requests nobody has opened yet, of every Mac.
    var waiting: [SignInModel.Waiting] = []
    var choose: (SignInModel.Waiting) -> Void = { _ in }
    /// #3683: the row of a login is on the screen.
    var seen: (SignInMac.ID, String) -> Void = { _, _ in }
    var time = Date.FormatStyle.dateTime.hour().minute()
    let act: (Action) -> Void
    /// Only `end`, `endAll` and `switchOff`.
    let send: (SignInMac.ID, SignInRequest) -> Void
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        List {
            if !waiting.isEmpty {
                Section("Waiting") { ForEach(waiting) { one in SignInRow(title: "A Sign-in Waits", names: one.names) { choose(one) } } }
            }
            if !setup.isDone {
                Section("First use") {
                    step("1. Scan the code on your Mac.", setup.hasScanned)
                    if !setup.hasScanned { Button("Scan Code") { act(.scanCode) } }
                    step("2. On the Mac: Settings, General, Agent control, Sign in from iPhone: Turn On.", setup.isOnAtMac)
                    step("3. Allow the extension: \(setup.canOpenSettings ? "Open Settings" : Self.settingsPath), then allow it for accounts.google.com.", setup.isAllowed)
                    if !setup.isAllowed {
                        if setup.canOpenSettings { Button("Open Settings") { act(.openSettings) } }
                        Button("Check") { act(.check) }
                    }
                }
            }
            SignInTargetSection(store: store)
            ForEach(macs) { mac in
                let note = notes[mac.id]
                Section {
                    if let note, note.isAll {
                        Text(verbatim: note.text)
                    } else if let logins = mac.logins {
                        if logins.isEmpty { Text("Nothing is signed in.").foregroundStyle(.secondary) }
                        ForEach(logins) { login in row(login, mac).onAppear { seen(mac.id, login.id) } }
                        if !logins.isEmpty { endAll(mac) }
                    } else {
                        Text(verbatim: "Prosper could not read what is signed in on \(mac.name).")
                        if mac.allNotClosed { problem(mac) }
                        endAll(mac)
                        Button("Turn Off Sign-ins from This iPhone", role: .destructive) { send(mac.id, .switchOff) }
                            .accessibilityLabel(Text(verbatim: "Turn off sign-ins from this iPhone on \(mac.name)"))
                    }
                    if let note, !note.isAll { Text(verbatim: note.text).font(.footnote).foregroundStyle(.red) }
                } header: {
                    Text(verbatim: "Signed in now on \(mac.name)")
                } footer: {
                    if mac.logins != [], note?.isAll != true {
                        Text("End closes the page on the Mac. It does not sign you out at the site. Use the site's own list of devices for that.")
                    }
                }
            }
        }
        .navigationTitle("Sign-ins")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func step(_ text: String, _ isDone: Bool) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(AttributedString(text).breaksAtDots).accessibilityLabel(Text(verbatim: text)).frame(maxWidth: .infinity, alignment: .leading)
            if isDone { Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityLabel("Done") }
        }
        .accessibilityElement(children: .combine)
    }

    private func row(_ login: SignInList.Login, _ mac: SignInMac) -> some View {
        let names = SignInNames(mac: mac.name, target: login.target, session: login.session)
        let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
        return layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: names.target)
                Group {
                    if !names.session.isEmpty { SignInSessionLine(text: "session \"\(names.session)\"") }
                    Text(verbatim: times(login))
                }
                .font(.footnote).foregroundStyle(.secondary)
                if mac.notClosed.contains(login.id) { problem(mac) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            Button { send(mac.id, .end(login: login.id)) } label: { Text("End").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()) }
                .buttonStyle(.borderless)   // the row itself takes no tap
                .accessibilityLabel(Text(verbatim: "End the sign-in to \(names.target)\(names.session.isEmpty ? "" : " of \(names.session)") on \(names.mac)"))
        }
    }

    private func endAll(_ mac: SignInMac) -> some View {
        Button("End All", role: .destructive) { send(mac.id, .endAll) }
            .accessibilityLabel(Text(verbatim: "End all sign-ins on \(mac.name)"))
    }

    private func problem(_ mac: SignInMac) -> some View {
        Text(verbatim: SignInCard.notClosed(mac.name)).font(.footnote).foregroundStyle(.red)
    }

    private func times(_ login: SignInList.Login) -> String {
        func at(_ seconds: Int) -> String { Date(timeIntervalSince1970: Double(seconds)).formatted(time) }
        return "since \(at(login.since))" + (login.until.map { " · ends \(at($0)) if not used" } ?? "")
    }

    static var settingsPath: String {
        if #available(iOS 18, *) { "Settings › Apps › Safari › Extensions" } else { "Settings › Safari › Extensions" }
    }
}
