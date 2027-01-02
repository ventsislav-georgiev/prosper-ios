import SwiftUI

// #3636: the rows of Home and Settings that lead to a sign-in.

extension SignInModel {
    /// A request that nobody has opened yet.
    struct Waiting: Identifiable, Equatable, PasskeyPrivate {
        let mac: UUID, request: SignInList.Request, names: SignInNames
        var id: String { "\(mac) \(request.id)" }
        var sizes: KeyValuePairs<String, Int> { [:] }
    }

    var waiting: [Waiting] {
        macs.flatMap { mac in
            mac.requests.filter { !isUnderWay($0.id, mac.id) }
                .map { Waiting(mac: mac.id, request: $0, names: SignInNames(mac: mac.name, target: $0.target, session: $0.session)) }
        }
    }

    /// What a Mac says of itself in place of its list, or beside it.
    func note(_ mac: Mac) -> SignInsScreen.Note? {
        let names = SignInNames(mac: mac.name)
        guard let problem = mac.problem else { return mac.signedIn.logins == nil ? .init(text: "Asking \(names.mac)…", isAll: true) : nil }
        let isAll = [.trouble(.macTooOld), .text(.off), .text(.otherKey), .text(.updateMac)].contains(problem)
        return .init(text: SignInCard.says(problem, names).lines.map(\.string).joined(separator: " "), isAll: isAll)
    }

    var setup: SignInsScreen.Setup {
        .init(hasScanned: !macs.isEmpty, isOnAtMac: macs.contains { $0.signedIn.logins != nil && $0.problem != .text(.off) },
              isAllowed: isChecked, canOpenSettings: SignInSettings.canOpen)
    }

    /// Under the row of Settings: a Mac that takes no sign-ins says so there already.
    var settingsNote: String {
        let notes = macs.compactMap { $0.problem == nil ? nil : note($0) }.filter(\.isAll).map(\.text)
        return (["Sign in to a site on your Mac with the passkey of this iPhone."] + (macs.isEmpty ? ["Scan the code on your Mac first."] : notes)).joined(separator: "\n")
    }
}

struct SignInRow: View {
    let title: String, names: SignInNames
    let tap: () -> Void
    var body: some View {
        Button(action: tap) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(Color.primary)
                    Text(verbatim: "\(names.target) on \(names.mac)").font(.footnote).foregroundStyle(Color.secondary)   // the plain one is a pale blue in a button
                }
            } icon: { Image(systemName: "person.badge.key") }
        }
        .accessibilityLabel(Text(verbatim: "\(title): \(names.target) on \(names.mac)"))
    }
}

/// #3636: the one row of Home, only while something waits: the sign-in under way, else the first request. #3683: under it what was signed in
/// while nobody looked.
struct SignInHomeRow: View {
    @ObservedObject var model: SignInModel
    var body: some View {
        if model.isUnderWay, let shown = model.shown {
            Section {
                SignInRow(title: shown.step == .question ? "Your Passkey Is Needed" : "Sign-in Under Way", names: SignInNames(mac: shown.mac, target: shown.target)) { model.comeBack() }
            }
        } else if let first = model.waiting.first {
            Section {
                SignInRow(title: "A Sign-in Waits", names: first.names) { model.choose(first.request, of: first.mac) }
                    .task(id: first.mac) { await model.watch(first.mac) }
            }
        }
        let unseen = model.unseen.filter { one in model.macs.contains { $0.id == one.mac } }
        if !unseen.isEmpty {
            Section {
                ForEach(unseen) { one in
                    SignInRow(title: "Signed In", names: SignInNames(mac: model.macs.first { $0.id == one.mac }?.name ?? "", target: one.target)) { model.look(one) }
                        .task(id: one.mac) { await model.watch(one.mac) }
                }
            }
        }
    }
}

/// #3636: Settings, Sign-ins over the model.
struct SignInsPage: View {
    @ObservedObject var model: SignInModel
    @State private var scans = false

    var body: some View {
        SignInsScreen(setup: model.setup, store: model.targets, macs: model.macs.map(\.signedIn),
                      notes: Dictionary(uniqueKeysWithValues: model.macs.compactMap { mac in model.note(mac).map { (mac.id, $0) } }),
                      waiting: model.waiting, choose: { model.choose($0.request, of: $0.mac) }, seen: { model.saw($1, of: $0) }, act: act, send: send)
            .onAppear { model.macs.forEach { model.refresh($0.id) } }
            .onChange(of: model.macs.map(\.id)) { old, new in new.filter { !old.contains($0) }.forEach { model.refresh($0) } }
            .modifier(ScanCode(store: model.store, isOn: $scans))
    }

    private func act(_ action: SignInsScreen.Action) {
        switch action {
        case .scanCode: scans = true
        case .openSettings: SignInSettings.open()
        case .check: model.check()
        }
    }

    private func send(_ mac: UUID, _ request: SignInRequest) {
        switch request {
        case .end(let login): model.end(login, of: mac)
        case .endAll: model.endAll(mac)
        case .switchOff: model.switchOff(mac)
        default: break   // SignInsScreen sends no other
        }
    }
}
