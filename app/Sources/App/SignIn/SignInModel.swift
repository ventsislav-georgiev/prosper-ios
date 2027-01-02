import Combine
import UIKit
import UserNotifications

// #3586: the sign-in from the phone as the app runs it. No view is here: the screens (#3636) watch `shown`, `card`, `macs` and `signedIn`, and
// call the functions of the same names as the buttons. It writes no log.

/// #3586: one request on a connection of its own, beside what the flow needs.
@MainActor protocol SignInAsking: SignInMacs {
    func ask<T>(_ request: SignInRequest, of id: UUID, _ read: (UInt8, Data) throws -> T) async throws -> T
}

extension SavedSignInMacs: SignInAsking {}

/// #3586: what the model needs of the world. The defaults are the real parts.
@MainActor struct SignInParts {
    var macs: any SignInAsking
    var handover: any SignInHandover = HandoverStore()
    var records: any SignInRecords = SignInRecordStore()
    var check = HandoverStore()
    /// #3636: that Check worked is kept here.
    var marks = UserDefaults.standard
    var targets = SignInTargetStore()
    /// nil: as `targets` has it. It gives nil when this phone has none of that name. An error is never that.
    var target: ((String) throws -> SignInTarget?)?
    var openSafari: @MainActor (URL) -> Void = { UIApplication.shared.open($0) }
    var isBehind: @MainActor () -> Bool = { UIApplication.shared.applicationState == .background }
    var begin: @MainActor (@escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier = { ends in
        UIApplication.shared.beginBackgroundTask(withName: "sign-in") { MainActor.assumeIsolated { ends() } }
    }
    var end: @MainActor (UIBackgroundTaskIdentifier) -> Void = { UIApplication.shared.endBackgroundTask($0) }
    /// Without the person's leave it does nothing. Here nobody asks for it: that is for the switch of the alerts.
    var tell: @MainActor () async -> Void = { try? await UNUserNotificationCenter.current().add(SignInNote.request) }
    var takeBack: @MainActor () -> Void = {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [SignInNote.id])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [SignInNote.id])
    }
    var now: @MainActor () -> ContinuousClock.Instant = { .now }
    var date: @MainActor () -> Date = { Date() }
    var nap: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0, clock: .continuous) }
    var known = PasskeyAsk.passkeyHosts
    var center = NotificationCenter.default
}

/// #3586: the local notification while the app is behind. One fixed text, and nothing of the sign-in in it.
enum SignInNote {
    static let id = "sign-in-waits", text = "Your Mac waits for your passkey"

    static var request: UNNotificationRequest {
        let content = UNMutableNotificationContent()
        (content.body, content.sound) = (text, .default)
        content.userInfo = ["kind": SignInPush.kind]   // a tap opens the app where it is
        return UNNotificationRequest(identifier: id, content: content, trigger: nil)
    }
}

/// #3586: the one sign-in of this phone, and what its Macs say of theirs.
@MainActor final class SignInModel: ObservableObject {
    /// Why something could not be had of a Mac.
    enum Problem: Equatable {
        case text(SignInText), trouble(SignInTrouble)
        /// Not reached, in the words of `TransportError.message`. For the screen alone.
        case way(String)
    }
    /// The phone's own target of the name that the agent gave.
    enum Target: Equatable {
        case found(SignInTarget)
        /// It was looked for, and there is none.
        case missing
        /// It is there, and the rules do not take it any more.
        case refused(SignInTarget.Refusal)
        /// Nobody knows whether there is one. Never to be shown as `missing`.
        case notRead(SignInTargetStore.Failure)
    }
    /// One saved Mac whose key the person confirmed. The same Mac saved twice stands here once.
    struct Mac: Identifiable, Equatable, PasskeyPrivate {
        let id: UUID
        /// The name as saved; the cards clean it.
        var name: String
        var requests: [SignInList.Request] = []
        /// What is signed in there, and what could not be closed. Its `logins` are nil until a list was read.
        var signedIn: SignInMac
        /// Of the last thing that was asked of it.
        var problem: Problem?
        var sizes: KeyValuePairs<String, Int> { ["requests": requests.count, "logins": signedIn.logins?.count ?? -1] }
    }
    struct Asked: Equatable, PasskeyPrivate {
        let mac: UUID, request: SignInList.Request, target: Target
        var sizes: KeyValuePairs<String, Int> { [:] }
    }
    /// What the person has to read or choose, apart from the sign-in under way (`shown`).
    struct Card: Equatable, PasskeyPrivate {
        enum What: Equatable {
            /// A push was tapped, and the Mac is asked.
            case asking
            case request(Asked)
            case refused(SignInRequest.Quiet)
            /// The Mac's list does not have what the push spoke of.
            case over
            /// No saved Mac with a confirmed key goes with the push.
            case unknownMac
            case problem(Problem)
            /// #3683: the row "Signed In" of Home was tapped. The problem: why "End Sign-in" did not end it.
            case signedIn(Unseen, Problem?)
        }
        /// nil for `unknownMac` alone.
        let mac: UUID?, what: What
        var sizes: KeyValuePairs<String, Int> { [:] }
    }
    struct Login: Equatable, PasskeyPrivate {
        let mac: UUID, id: String
        var sizes: KeyValuePairs<String, Int> { [:] }
    }

    /// #3683: it ended as signed in while its card was closed.
    struct Unseen: Identifiable, Equatable, Codable, PasskeyPrivate {
        let mac: UUID, target: String
        /// Of the request, to find the login. nil: iOS ended the app in between, and nobody knows them any more.
        let session: String?, asked: Int?
        /// As the Mac's list had it, once that is sure.
        var login: String?
        /// The login's own end, as far as it is known.
        var until: Date
        var id: String { "\(mac) \(target) \(session ?? "") \(asked ?? 0)" }
        var sizes: KeyValuePairs<String, Int> { [:] }
    }

    /// The sign-in under way or how it ended.
    @Published private(set) var shown: SignInShown?
    @Published private(set) var card: Card?
    @Published private(set) var macs: [Mac] = []
    /// The login that the last sign-in became. nil: the Mac's list does not show one for sure, and the card has no End.
    @Published private(set) var signedIn: Login?
    /// #3636: why "End Sign-in" on its card did not end it.
    @Published private(set) var endProblem: Problem?
    /// #3636: the person closed the card of the sign-in under way, which goes on. A tap brings it back.
    @Published private(set) var isAway = false
    /// #3636: closed before the question was there, so that one brings it back, once: it is open for three minutes only.
    private var comesBack = false
    /// #3636: the page of Check said that the extension runs there.
    @Published private(set) var isChecked: Bool

    /// #3683: for the rows of Home, until they were seen. They outlive a restart, as the requests do that the Mac lists again.
    @Published private(set) var unseen: [Unseen] {
        didSet { if unseen != oldValue { parts.marks.set(try? JSONEncoder().encode(unseen), forKey: Self.unseenKey) } }
    }
    /// How long one stays whose end the Mac has not said: as long as a Mac keeps a login that nobody uses.
    static let unseenLimit: TimeInterval = 8 * 3600

    /// Between two lists of one Mac that only the coming to the front asks for.
    static let floor: Duration = .seconds(30)

    let store: MachineStore
    var targets: SignInTargetStore { parts.targets }
    private let parts: SignInParts, flow: SignInFlow
    private var watches: Set<AnyCancellable> = []
    /// The list that is asked of each Mac now, when the last one was, and how often something changed there by our hand.
    private var asks: [UUID: Task<Read, Never>] = [:], askedAt: [UUID: ContinuousClock.Instant] = [:], changes: [UUID: Int] = [:]
    /// What is on its way to a Mac, by what it does there.
    private var out: Set<String> = []
    private enum Read { case list, failed, brokenOff }
    private var tap: SignInPush?, taps = 0
    /// #3636: the request that was chosen last, for "Try Again". nil after a push: then its list is asked again.
    private var chosen: (request: SignInList.Request, mac: UUID)?
    /// The request of this run's sign-in, as the list had it.
    private var current: (mac: UUID, request: SignInList.Request)?
    /// The hash of its Mac, also after iOS ended the app in the middle. `isUnread`: it came to its end while the app was behind.
    private var key: String?, isUnread = false
    private var background = UIBackgroundTaskIdentifier.invalid, isSpent = false
    private var hasTold = false, telling: Task<Void, Never>?, isTelling = false

    init(store: MachineStore, parts: SignInParts? = nil) {
        let parts = parts ?? SignInParts(macs: SavedSignInMacs(store: store))
        (self.store, self.parts) = (store, parts)
        isChecked = parts.marks.bool(forKey: Self.checkedKey)
        unseen = parts.marks.data(forKey: Self.unseenKey).flatMap { try? JSONDecoder().decode([Unseen].self, from: $0) } ?? []
        flow = SignInFlow(macs: parts.macs, handover: parts.handover, records: parts.records, openSafari: parts.openSafari,
                          now: parts.now, date: parts.date, nap: parts.nap, known: parts.known)
    }

    // MARK: the app

    /// Once, when Home is there. A push that was tapped before waits in `live`.
    func start(_ live: LiveStatus) {
        guard watches.isEmpty else { return }
        flow.$shown.dropFirst().sink { [weak self] in self?.goes($0) }.store(in: &watches)
        func on(_ name: Notification.Name, _ act: @escaping @MainActor (SignInModel) -> Void) {
            parts.center.publisher(for: name).sink { [weak self] _ in MainActor.assumeIsolated { self.map(act) } }.store(in: &watches)
        }
        on(UIApplication.didBecomeActiveNotification) { $0.returned() }
        on(UIApplication.protectedDataDidBecomeAvailableNotification) { $0.flowReturned() }
        on(UIApplication.didEnterBackgroundNotification) { $0.leaves() }
        // On the next turn: what is set inside the publish would be stored back after.
        store.$machines.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self else { return }
            sort()
            // #3636: paired from its card, or meanwhile.
            if card?.what == .unknownMac, let tap, mac(of: tap) != nil { tapped(tap) }
        }.store(in: &watches)
        live.$tappedSignIn.compactMap { $0 }.receive(on: DispatchQueue.main).sink { [weak self, weak live] push in
            live?.tappedSignIn = nil
            self?.tapped(push)
        }.store(in: &watches)
        live.$arrivedSignIn.compactMap { $0 }.receive(on: DispatchQueue.main).sink { [weak self, weak live] push in
            live?.arrivedSignIn = nil
            self?.arrived(push)
        }.store(in: &watches)
        returned()
    }

    private func returned() {
        guard !parts.isBehind() else { return flowReturned() }
        (isSpent, hasTold) = (false, false)
        takeBack()
        flowReturned()
        hold()
        sort()
        sweep()
        if isUnread {
            isUnread = false
            Task { await ended() }
        }
        for mac in macs where askedAt[mac.id].map({ parts.now() - $0 >= Self.floor }) ?? true { Task { await ask(mac.id) } }
        if case .request(let asked)? = card?.what { choose(asked.request, of: asked.mac) }   // the phone was locked, or the target was made meanwhile
        if card?.what == .asking, let tap { tapped(tap) }
    }

    /// #3636: the mark of Check first: the flow erases what lies there when nothing is under way.
    private func flowReturned() {
        if !isChecked, parts.check.tookCheck(of: Self.checkHost) {
            isChecked = true
            parts.marks.set(true, forKey: Self.checkedKey)
        }
        flow.returned()
    }

    /// A list nobody sees. Its connection would be dead after the sleep.
    private func leaves() {
        for (id, ask) in asks {
            ask.cancel()
            (asks[id], askedAt[id]) = (nil, nil)
        }
    }

    /// Each step of the sign-in.
    private func goes(_ new: SignInShown?) {
        let old = shown?.step
        shown = new
        // `.question` with this text is a new question alone.
        if new?.step == .question, new?.text == .of(.question) {
            if comesBack { isAway = false }
            if parts.isBehind() { tell() }
        }
        if new?.step != .question { takeBack() }
        hold()
        if let way = flow.underWay { key = way.mac }
        guard let new, new.step != old, new.step == .signedIn || new.step == .over else { return }
        if let (mac, request) = current { change(mac) { $0.requests.removeAll { $0.id == request.id } } }   // #3636: it waits no more, also until the list is read
        if isAway, new.step == .signedIn { keep(new) }
        if isAway { Task { leftAway() } }   // not inside the publish
        isUnread = parts.isBehind()
        if !isUnread { Task { await ended() } }
    }

    /// #3683: a row in Home says so.
    private func keep(_ new: SignInShown) {
        guard let mac = current?.mac ?? paired().first(where: { $0.key?.hash == key })?.id else { return }
        changes[mac, default: 0] += 1   // a list from before it does not have it, and would take the row away
        unseen.append(Unseen(mac: mac, target: new.target, session: current?.request.session, asked: current?.request.asked, until: parts.date() + Self.unseenLimit))
    }

    /// #3683: what the Mac lists now: the login of a row, or that it is not there any more.
    private func learn(_ id: UUID, _ logins: [SignInList.Login]) {
        unseen = unseen.compactMap { one in
            guard one.mac == id else { return one }
            let rows = logins.filter { Self.isOf($0, one.target, one.session, one.asked) && (one.login == nil || $0.id == one.login) }
            guard !rows.isEmpty else { return nil }
            var one = one
            if rows.count == 1, one.session != nil {
                one.login = rows[0].id
                if let until = rows[0].until { one.until = Date(timeIntervalSince1970: Double(until)) }
            }
            return one
        }
    }

    /// #3683: a login whose time is over, also when its Mac cannot be asked.
    private func sweep() {
        let date = parts.date()
        unseen.removeAll { $0.until <= date }
    }

    private static func isOf(_ login: SignInList.Login, _ target: String, _ session: String?, _ asked: Int?) -> Bool {
        login.target == target && (session == nil || login.session == session) && login.since >= asked ?? 0 && login.state == .signedIn
    }

    /// #3636: nobody looks at its card, so nothing of it stays. What is signed in stands in Settings, and until it was seen in Home.
    private func leftAway() {
        guard isAway, !isUnderWay else { return }
        flow.done()
        (isAway, signedIn) = (false, nil)
    }

    /// iOS lets the app run on for about 30 s behind Safari. Once it took that away, there is none before the person is back.
    private func hold() {
        let isNeeded = isTelling || [.waiting, .safari, .sending].contains(shown?.step)
        if isNeeded, !isSpent, background == .invalid {
            background = parts.begin { [weak self] in
                self?.isSpent = true
                self?.letGo()
            }
        } else if !isNeeded {
            letGo()
        }
    }

    private func letGo() {
        let id = background
        background = .invalid
        if id != .invalid { parts.end(id) }
    }

    /// Once until the person is back, whatever the Mac asks.
    private func tell() {
        guard !hasTold else { return }
        (hasTold, isTelling) = (true, true)
        telling = Task {
            await parts.tell()
            isTelling = false
            hold()
        }
    }

    /// Behind the one that is still on its way out.
    private func takeBack() {
        guard let before = telling else { return }
        telling = nil
        Task {
            await before.value
            parts.takeBack()
        }
    }

    // MARK: the Macs and their lists

    /// The saved Macs whose key is confirmed right now.
    private func paired() -> [Machine] {
        var hashes: Set<String> = []
        return store.machines.filter { mac in
            guard let hash = mac.key?.hash, mac.key?.state == .confirmed, case .confirmed = store.known(hash) else { return false }
            return hashes.insert(hash).inserted
        }
    }

    /// Nothing of a Mac stays that was removed or whose key is not confirmed any more.
    private func sort() {
        let old = macs
        macs = paired().map { machine in
            var mac = old.first { $0.id == machine.id } ?? Mac(id: machine.id, name: machine.label, signedIn: SignInMac(id: machine.id, name: machine.label, logins: nil))
            mac.name = machine.label
            return mac
        }
        func isHere(_ id: UUID) -> Bool { macs.contains { $0.id == id } }
        if let id = card?.mac, !isHere(id) { card = nil }
        if let id = signedIn?.mac, !isHere(id) { signedIn = nil }
        askedAt = askedAt.filter { isHere($0.key) }
        unseen.removeAll { one in !store.machines.contains { $0.id == one.mac } }
    }

    private func change(_ id: UUID, _ body: (inout Mac) -> Void) {
        if let at = macs.firstIndex(where: { $0.id == id }) { body(&macs[at]) }
    }

    private func hash(_ id: UUID) -> String? { paired().first { $0.id == id }?.key?.hash }

    /// One list at a time of each Mac: who wants one while it is out waits for that one.
    @discardableResult private func ask(_ id: UUID) async -> Read {
        if let out = asks[id] { return await out.value }
        askedAt[id] = parts.now()
        let task = Task {
            let end = await read(id)
            if !Task.isCancelled { asks[id] = nil }   // before anybody who waited goes on; `leaves` has taken a cancelled one out
            return end
        }
        asks[id] = task
        return await task.value
    }

    private func read(_ id: UUID) async -> Read {
        while !Task.isCancelled, hash(id) != nil {
            let before = changes[id]
            let found: Result<SignInList, any Error>
            do { found = .success(try await parts.macs.ask(.list, of: id) { try SignInWire.list($0, $1) }) } catch { found = .failure(error) }
            guard !Task.isCancelled else { break }
            guard changes[id] == before else { continue }   // from before what we did there
            sort()
            change(id) { mac in
                switch found {
                case .success(let list):
                    (mac.requests, mac.problem) = (list.requests.filter(Self.isOpen), nil)
                    mac.signedIn = SignInMac(id: id, name: mac.name, logins: list.logins)
                case .failure(let error):
                    (mac.requests, mac.problem) = ([], problem(error, mac.name))
                    mac.signedIn = SignInMac(id: id, name: mac.name, logins: nil)
                }
            }
            guard case .success(let list) = found else { return .failed }
            learn(id, list.logins)
            return .list
        }
        return .brokenOff
    }

    /// What was read before this moment does not count.
    @discardableResult private func askAnew(_ id: UUID) async -> Read {
        changes[id, default: 0] += 1
        return await ask(id)
    }

    private static func isOpen(_ request: SignInList.Request) -> Bool { !request.state.isOver && request.state != .signedIn }

    private func problem(_ error: any Error, _ name: String) -> Problem {
        switch error {
        case let error as SignInUnready: .trouble(error.trouble)
        case let refusal as SignInRefusal: .text(refusal.text)
        case let error as TransportError: .way(TransportError.message(error, host: SignInNames(mac: name).mac))
        default: .trouble(.noAnswer)
        }
    }

    // MARK: the push

    /// Nothing of it is believed: the Mac is asked, and its list alone says what there is.
    private func tapped(_ push: SignInPush) {
        taps += 1
        (tap, chosen) = (push, nil)
        sort()
        guard let mac = self.mac(of: push) else {
            card = Card(mac: nil, what: .unknownMac)
            return
        }
        guard !isUnderWay(push.id, mac.id) else {
            (card, isAway) = (nil, false)
            return
        }
        card = Card(mac: mac.id, what: .asking)
        let turn = taps, id = mac.id, isOut = asks[id] != nil
        func found() -> SignInList.Request? { macs.first { $0.id == id }?.requests.first { $0.id == push.id } }
        Task {
            var read = await ask(id)
            // That list may have been on its way before the request was there.
            if isOut, read == .list, turn == taps, found() == nil { read = await askAnew(id) }
            guard turn == taps, card?.what == .asking else { return }
            switch read {
            case .list: if let request = found() { choose(request, of: id) } else { card = Card(mac: id, what: .over) }
            case .failed: card = Card(mac: id, what: .problem(macs.first { $0.id == id }?.problem ?? .trouble(.noAnswer)))
            case .brokenOff: break   // the app went behind, and the return asks again; or the Mac is gone, and its card with it
            }
        }
    }

    /// The app was in front. Nobody tapped, so no card comes: the rows alone are read anew.
    private func arrived(_ push: SignInPush) {
        sort()
        if let id = mac(of: push)?.id { Task { await askAnew(id) } }
    }

    private func mac(of push: SignInPush) -> Mac? {
        let hashes = store.machines.filter { $0.serverDeviceId == push.macId && $0.key?.state == .confirmed }.compactMap { $0.key?.hash }
        guard let id = paired().first(where: { hashes.contains($0.key?.hash ?? "") })?.id else { return nil }
        return macs.first { $0.id == id }
    }

    /// #3636
    var isUnderWay: Bool { flow.underWay != nil }
    /// #3636: of card 2. Checked, and the one that `signIn` takes to Safari.
    var question: PasskeyAsk? { flow.ask }

    func isUnderWay(_ request: String, _ mac: UUID) -> Bool { flow.underWay.map { $0.id == request && $0.mac == hash(mac) } ?? false }

    // MARK: what the screens call

    /// A row of `requests`, and again after the form of a target. It asks nothing of the Mac.
    func choose(_ request: SignInList.Request, of mac: UUID) {
        taps += 1
        chosen = (request, mac)
        card = Card(mac: mac, what: .request(Asked(mac: mac, request: request, target: target(request.target))))
    }

    private func target(_ name: String) -> Target {
        do { return try (parts.target ?? parts.targets.target)(name).map { .found($0) } ?? .missing } catch let refusal as SignInTarget.Refusal { return .refused(refusal) } catch {
            return .notRead(error as? SignInTargetStore.Failure ?? .unreadable)
        }
    }

    /// "Open". The target is read at this moment. While another sign-in goes on, `card` says so (SignInText.busy).
    func open(_ request: SignInList.Request, of mac: UUID) {
        guard !isUnderWay(request.id, mac) else { return (card, isAway) = (nil, false) }   // a second tap
        guard !out.contains("refuse \(mac) \(request.id)") else { return }
        guard let hash = hash(mac), let name = store.machines.first(where: { $0.id == mac })?.label else {
            return card = Card(mac: mac, what: .problem(.trouble(.keyOnlySeen)))
        }
        guard case .found(let target) = target(request.target) else { return choose(request, of: mac) }
        taps += 1
        let before = (current, signedIn)
        (current, signedIn) = ((mac, request), nil)
        guard flow.open(request.id, target, mac: hash, macName: name) else {
            (current, signedIn) = before
            return card = Card(mac: mac, what: .problem(.text(.busy)))
        }
        (card, isAway, endProblem) = (nil, false, nil)
    }

    /// "Refuse" on card 1. Of the sign-in under way it is `refuse(_:)`.
    func refuse(_ request: SignInList.Request, of mac: UUID, _ quiet: SignInRequest.Quiet) {
        guard !isUnderWay(request.id, mac) else { return flow.refuse(quiet) }
        send(.refuse(id: request.id, quiet), to: mac, as: "refuse \(mac) \(request.id)", { try SignInWire.status($0, $1, of: request.id) }) { [self] result in
            let what: Card.What = switch result {
            case .success(let status): status.state == .refused ? .refused(quiet) : .problem(.text(status.text))
            case .failure(let refusal as SignInRefusal) where refusal.code == .gone: .over
            case .failure(let error): .problem(problem(error, macs.first { $0.id == mac }?.name ?? ""))
            }
            // Another card may be there by now.
            if case .request(let asked)? = card?.what, asked.request.id == request.id, asked.mac == mac { card = Card(mac: mac, what: what) }
            Task { await askAnew(mac) }
        }
    }

    /// "Sign In", and "Try Again" after Safari.
    func signIn() { flow.signIn() }
    /// "Refuse" on card 2, and "Stop" on the way there: the frame has no word of its own for that.
    func refuse(_ quiet: SignInRequest.Quiet = .short) { flow.refuse(quiet) }
    /// "I Have No Passkey Here". For a foreign site the flow itself says `not_a_site`.
    func cannot() { flow.hasNoPasskey() }

    /// "Try Again" on a card that is not of a question: card 1 again, or the list for a push that was tapped.
    func tryAgain() {
        if let chosen { choose(chosen.request, of: chosen.mac) } else if let tap { tapped(tap) } else { done() }
    }

    /// "Done" on a card. A sign-in under way goes on, and its own card is there again when this one lay over it.
    func done() {
        let isOver = card != nil && isUnderWay
        taps += 1
        (card, tap) = (nil, nil)
        guard !isOver else { return }
        flow.done()
        isAway = isUnderWay
        comesBack = isAway && shown?.step != .question
        if flow.shown == nil { (signedIn, endProblem) = (nil, nil) }
    }

    /// #3636: the sheet went away, by a swipe or by Close.
    func closed() {
        card = nil
        done()
    }

    /// #3636: the row in Home.
    func comeBack() { isAway = false }

    /// #3683: the row "Signed In" in Home. Its card is there, so it was seen.
    func look(_ one: Unseen) {
        unseen.removeAll { $0.id == one.id }
        card = Card(mac: one.mac, what: .signedIn(one, nil))
    }

    /// #3683: its row in Settings is on the screen.
    func saw(_ login: String, of mac: UUID) { unseen.removeAll { $0.mac == mac && $0.login == login } }

    /// #3683: the time of the taps on the card.
    var now: ContinuousClock.Instant { parts.now() }

    static let checkHost = SignInTargetDraft.google.signin, checkedKey = "signIn.checked", unseenKey = "signIn.unseen"

    /// #3636: "Check": the page of the extension without a question. A sign-in under way has its question for that page, so it comes first.
    func check() {
        guard !isUnderWay else { return comeBack() }
        guard parts.check.allowCheck(of: Self.checkHost), let page = URL(string: "https://\(Self.checkHost)/robots.txt") else {
            return card = Card(mac: nil, what: .problem(.trouble(.notStored)))
        }
        parts.openSafari(page)
    }

    /// The person wants to see the rows now.
    func refresh(_ mac: UUID) { Task { await ask(mac) } }

    /// #3636: as long as a request or a "Signed In" stands in Home: one that is over, or that was answered elsewhere, goes away by itself.
    func watch(_ mac: UUID) async {
        while !Task.isCancelled {
            sweep()
            await parts.nap(Self.floor)
            if !Task.isCancelled, !parts.isBehind() { refresh(mac) }
        }
    }

    /// "End" on a row. `login`: the id of that very row.
    func end(_ login: String, of mac: UUID) {
        let isOfCard = signedIn == Login(mac: mac, id: login)
        send(.end(login: login), to: mac, as: "end \(mac) \(login)", { try SignInWire.ended($0, $1) }) { [self] result in
            take(result, login, mac)
            if case .signedIn(let one, _)? = card?.what, Login(mac: one.mac, id: one.login ?? "") == Login(mac: mac, id: login) {   // #3683
                switch result {
                case .success(let ended) where ended.left == 0: done()
                case .success: card = Card(mac: mac, what: .signedIn(one, .text(.endFailed)))
                case .failure(let error): card = Card(mac: mac, what: .signedIn(one, problem(error, macs.first { $0.id == mac }?.name ?? "")))
                }
            }
            guard isOfCard, signedIn == Login(mac: mac, id: login) else { return }
            switch result {
            case .success(let ended): if ended.left == 0 { done() } else { endProblem = .text(.endFailed) }
            case .failure(let error): endProblem = problem(error, macs.first { $0.id == mac }?.name ?? "")
            }
        }
    }

    /// "End Sign-in" on the card "Signed in".
    func endSignedIn() {
        if case .signedIn(let one, _)? = card?.what {
            if let login = one.login { end(login, of: one.mac) }
        } else if let signedIn {
            end(signedIn.id, of: signedIn.mac)
        }
    }

    func endAll(_ mac: UUID) {
        send(.endAll, to: mac, as: "end all \(mac)", { try SignInWire.ended($0, $1) }) { [self] result in
            take(result, nil, mac)
            if case .success(let ended) = result {
                guard ended.left == 0 else {   // `left` does not say which
                    Task { await askAnew(mac) }
                    return
                }
                unseen.removeAll { $0.mac == mac }
                if signedIn?.mac == mac { done() }
            }
        }
    }

    /// "Turn Off Sign-ins from This iPhone". Only the Mac turns them on again.
    func switchOff(_ mac: UUID) {
        send(.switchOff, to: mac, as: "switch \(mac)", { try SignInWire.switchedOff($0, $1) }) { [self] result in
            change(mac) {
                switch result {
                case .success: ($0.requests, $0.signedIn, $0.problem) = ([], SignInMac(id: mac, name: $0.name, logins: []), .text(.off))
                case .failure(let error): $0.problem = problem(error, $0.name)
                }
            }
            guard case .success = result else { return }
            unseen.removeAll { $0.mac == mac }
            if signedIn?.mac == mac { done() }
        }
    }

    /// Whether the very request is on its way: `end`, `endAll` and `switchOff` of a row.
    private func send<T>(_ request: SignInRequest, to mac: UUID, as name: String, _ read: @escaping (UInt8, Data) throws -> T,
                         _ then: @escaping @MainActor (Result<T, any Error>) -> Void) {
        guard out.insert(name).inserted else { return }   // a second tap is the same one
        Task {
            let result: Result<T, any Error>
            do { result = .success(try await parts.macs.ask(request, of: mac, read)) } catch { result = .failure(error) }
            out.remove(name)
            changes[mac, default: 0] += 1   // a list that was out meanwhile may be from before it
            then(result)
        }
    }

    private func take(_ result: Result<SignInEnded, any Error>, _ login: String?, _ mac: UUID) {
        change(mac) {
            switch result {
            case .success(let ended): ($0.problem, _) = (nil, $0.signedIn.ended(login, ended))
            case .failure(let error): $0.problem = problem(error, $0.name)   // the rows stay
            }
        }
    }

    /// The sign-in is at its end: what does the Mac list now? The frame does not say which login a request became. It is the one row of this
    /// target and this session, and not older than the request; if more than one can be meant, none is.
    private func ended() async {
        guard let mac = paired().first(where: { $0.key?.hash == key })?.id else { return }
        await askAnew(mac)
        guard shown?.step == .signedIn, let (own, request) = current, own == mac else { return }
        let rows = (macs.first { $0.id == mac }?.signedIn.logins ?? []).filter { Self.isOf($0, request.target, request.session, request.asked) }
        signedIn = rows.count == 1 ? Login(mac: mac, id: rows[0].id) : nil
    }
}
