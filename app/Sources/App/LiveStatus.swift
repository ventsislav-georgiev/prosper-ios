import Foundation
import OSLog
import Security
import SwiftUI
import UIKit
import UserNotifications
#if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
import ActivityKit
#endif

// Live session status by push (contract v1): the Prosper Worker holds the APNs key and
// pushes this phone a quiet Live Activity per Mac, plus a loud alert only when a session
// needs the user. The phone's part is handing the Worker its tokens and routing taps.

/// The APNs environment the tokens belong to: Debug builds are signed for the sandbox,
/// Release (TestFlight) for production.
enum PushEnv {
    static func name(debug: Bool) -> String { debug ? "sandbox" : "production" }
    #if DEBUG
    static let current = name(debug: true)
    #else
    static let current = name(debug: false)
    #endif
}

enum PushKind: String, Codable {
    case alert                         // the APNs device token
    case laStart = "la_start"          // Live Activity push-to-start (iOS 17.2+)
    case laUpdate = "la_update"        // one activity's update token
}

/// `POST`/`DELETE /push/tokens` on the account server, with the magic-link Bearer.
struct PushTokens {
    var base = serverBaseURL
    let session: String
    let deviceId: String
    var env = PushEnv.current
    /// #764: the effective update mode, on every POST: the Worker paces this phone's pushes by
    /// it. An older Worker ignores it.
    var mode = UpdateMode.effective
    /// Sends one request and returns the status code. Tests substitute it.
    var send: (URLRequest) async throws -> Int = { req in
        let (_, resp) = try await URLSession.shared.data(for: req)
        return (resp as? HTTPURLResponse)?.statusCode ?? 0
    }
    /// Seconds before each try. A token lost to one dropped request is a card the Worker
    /// can't update, so network errors and 5xx get two more tries; a 4xx won't change.
    var retryDelays: [UInt64] = [0, 2, 6]
    /// Checked before every POST try: false once the switch is off, so a repost or a retry
    /// still under way can't hand the Worker a token after turnOff's DELETE.
    var live: @MainActor () -> Bool = { true }

    /// The Worker's checks, mirrored so a bad value fails here instead of as a 400: tokens
    /// are lowercase hex, 16-512 characters.
    static func isValidToken(_ t: String) -> Bool {
        (16...512).contains(t.count) && t.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// 1-128 characters of [A-Za-z0-9._:-]; `Activity.id` is a UUID string.
    static func isValidActivityId(_ s: String) -> Bool {
        (1...128).contains(s.count) && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._:-".contains($0)) }
    }

    /// `activity_id` and `mac_id` belong to `la_update` alone; the Worker refuses them on
    /// the other kinds, so they are never sent there.
    @discardableResult
    func post(_ kind: PushKind, token: String, activityId: String? = nil, macId: String? = nil) async -> Bool {
        guard Self.isValidToken(token) else { return false }
        var body = ["device_id": deviceId, "kind": kind.rawValue, "token": token, "env": env, "mode": mode.rawValue]
        if kind == .laUpdate {
            guard let activityId, Self.isValidActivityId(activityId), let macId, !macId.isEmpty else { return false }
            body["activity_id"] = activityId
            body["mac_id"] = macId
        }
        return await call("POST", body, while: live)
    }

    /// #3738: why a card's token is taken back; the Worker reads none as swiped away.
    enum Why: String { case ended, dismissed }

    /// Without `kind`, every token of this device. A 404 means the Worker already dropped
    /// it (it clears a Mac's activity rows itself after an end), which is as good.
    @discardableResult
    func delete(_ kind: PushKind? = nil, activityId: String? = nil, why: Why? = nil) async -> Bool {
        var body = ["device_id": deviceId]
        body["kind"] = kind?.rawValue
        if let activityId {
            guard Self.isValidActivityId(activityId) else { return false }
            body["activity_id"] = activityId
            if kind == .laUpdate { body["why"] = why?.rawValue }
        }
        return await call("DELETE", body)
    }

    private func call(_ method: String, _ body: [String: String],
                      while live: @MainActor () -> Bool = { true }) async -> Bool {
        var req = URLRequest(url: base.appendingPathComponent("/push/tokens"))
        req.httpMethod = method
        // Three tries at URLSession's 60 s default would stall sign-out for minutes.
        req.timeoutInterval = 10
        req.setValue("Bearer \(session)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
        for delay in retryDelays {
            if delay > 0 { try? await Task.sleep(nanoseconds: delay * 1_000_000_000) }
            guard await live() else { return false }
            guard let code = try? await send(req) else { continue }
            guard code < 500 else { continue }
            // A refusal is an answer, not a blip: a 403 on la_update is a Mac this account
            // hasn't activated, and that card just stales out to "status unavailable".
            if code >= 400 {
                Logger(subsystem: "eu.illegible.prosper", category: "push")
                    .error("\(method, privacy: .public) /push/tokens \(body["kind"] ?? "all", privacy: .public): \(code)")
            }
            return (200..<300).contains(code)
        }
        return false
    }
}

/// The last token per key (alert, la_start, la_update per activity), re-posted on a
/// foreground (at most each `LiveStatus.repostEvery`): the Worker keeps a few install ids
/// per account and evicts the least recently updated, so a resident app that posted once at
/// launch would drop off.
/// Keyed, so one foreground posts each key once.
struct PushTokenCache {
    struct Entry: Equatable, Codable {
        let kind: PushKind
        let token: String
        var activityId: String? = nil
        var macId: String? = nil
    }

    private(set) var entries: [String: Entry] = [:]

    init() {}

    /// #1504: the la_update entries a cold launch reads back, so a card dismissed while the
    /// app was killed still gets its DELETE; unreadable data is an empty cache.
    init(stored: Data?) {
        for e in stored.flatMap({ try? JSONDecoder().decode([Entry].self, from: $0) }) ?? [] where e.kind == .laUpdate {
            remember(e)
        }
    }

    /// #1504: only the la_update tokens: the alert and la_start ones come back on every launch.
    var stored: Data? { try? JSONEncoder().encode(entries.values.filter { $0.kind == .laUpdate }) }

    mutating func remember(_ e: Entry) { entries["\(e.kind.rawValue)/\(e.activityId ?? "")"] = e }
    mutating func forget(activityId: String) { entries["\(PushKind.laUpdate.rawValue)/\(activityId)"] = nil }
    mutating func clear() { entries = [:] }

    /// The la_update activity ids missing from `live`: cards that ended while the app
    /// wasn't watching.
    func stale(live: Set<String>) -> [String] {
        entries.values.compactMap { $0.kind == .laUpdate ? $0.activityId : nil }.filter { !live.contains($0) }
    }

    /// True when every one went up.
    @discardableResult
    func repost(_ client: PushTokens) async -> Bool {
        var all = true
        for e in entries.values {
            if !(await client.post(e.kind, token: e.token, activityId: e.activityId, macId: e.macId)) { all = false }
        }
        return all
    }
}

/// This install's `device_id` for the Worker: a UUID kept in the Keychain per account,
/// readable after first unlock (a push-started activity hands over its token while the
/// phone is locked) and never synced off the device.
enum InstallID {
    static func isValid(_ s: String) -> Bool {
        (8...64).contains(s.count) && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    static func key(email: String) -> String {
        "install-id/" + email.trimmingCharacters(in: .whitespaces).lowercased()
    }

    static func get(email: String,
                    load: (String) -> String? = PushKeychain.load,
                    save: (String, String) -> Void = PushKeychain.save) -> String {
        let k = key(email: email)
        if let id = load(k), isValid(id) { return id }
        let id = UUID().uuidString
        save(id, k)
        return id
    }
}

enum PushKeychain {
    private static let service = "eu.illegible.prosperios.push"

    /// #3582: only the app's own group, as in `Keychain`.
    static let box = KeychainBox(suffix: KeychainBox.own.suffix, service: service)

    static func load(_ account: String) -> String? { load(account, box) }
    static func load(_ account: String, _ box: KeychainBox) -> String? {
        if case .found(let data) = box.read(account) { String(data: data, encoding: .utf8) } else { nil }
    }

    static func save(_ value: String, _ account: String) { save(value, account, box, replace) }
    static func save(_ value: String, _ account: String, _ box: KeychainBox, _ replace: (String, String) -> Void) {
        // An id that could not be read is not replaced by a new one.
        if case .refused = box.read(account) { return }
        replace(value, account)
    }

    private static func replace(_ value: String, _ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}

extension LiveTarget {
    /// The saved machine the push names, matched on the Mac's info-frame device id.
    func machine(in machines: [Machine]) -> Machine? {
        guard let macId else { return nil }
        return machines.first { $0.serverDeviceId == macId }
    }

    /// Where the tap lands: that Mac's session list, opening the session once listed; nil
    /// is home. Every call is a new route (`tap`), so a second tap for the same place
    /// still navigates after the user moved away by hand.
    func route(in machines: [Machine]) -> Route? {
        // #2773: the relay names the Mac; no saved Machine is needed to reach its channel.
        if channel, let macId { return .channel(macId: macId, tap: UUID()) }
        return machine(in: machines).map { .sessions(.machine($0.id), open: session, tap: UUID()) }
    }
}

/// #3586: what a push is for. One that calls itself a sign-in and is not a good one leads nowhere.
enum LivePush: Equatable {
    case signIn(SignInPush?), session(LiveTarget)

    init(userInfo: [AnyHashable: Any]) {
        self = userInfo["kind"] as? String == SignInPush.kind ? .signIn(SignInPush(userInfo: userInfo)) : .session(LiveTarget(userInfo: userInfo))
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

/// The phone side of live status: the switch, the tokens, and where a tap goes.
///
/// Tokens are posted on every launch (the device token comes back from
/// `registerForRemoteNotifications`, the activity sequences replay the current token) and
/// re-posted from `cache` on a foreground, so one that failed to post heals then.
@MainActor
final class LiveStatus: ObservableObject {
    static let shared = LiveStatus()

    static let enabledKey = "liveStatus.enabled"
    private static let askedKey = "liveStatus.asked"
    static let cacheKey = "liveStatus.cache"

    private let defaults: UserDefaults
    /// The "Live status and alerts" switch.
    @Published private(set) var enabled: Bool {
        didSet { defaults.set(enabled, forKey: Self.enabledKey) }
    }
    /// The Turn On / Not now card was answered; it never comes back after Not now.
    @Published private(set) var asked: Bool {
        didSet { defaults.set(asked, forKey: Self.askedKey) }
    }
    /// Live Activities allowed for Prosper in the Settings app, as of the last foreground.
    @Published private(set) var activitiesAllowed = true
    /// A tapped alert or card waiting for Home to route it.
    @Published var target: LiveTarget?
    /// The session open on screen, so its own alert doesn't banner over it.
    var attached: LiveTarget?
    /// #2773: a channel alert that arrived with Prosper in front, so an open channel
    /// screen for that Mac refreshes its feed.
    @Published private(set) var channelPing: LiveTarget?

    /// #3586: a push of a sign-in that was tapped, or that came with Prosper in front, until the model has taken it.
    @Published var tappedSignIn: SignInPush?
    @Published var arrivedSignIn: SignInPush?

    func tapped(_ push: LivePush) {
        switch push {
        case .signIn(let push): if let push { tappedSignIn = push }
        case .session(let to): target = to
        }
    }

    /// Whether it banners with Prosper in front. Not a sign-in that says nothing good, nor our own "Your Mac waits": the person is here.
    func presented(_ push: LivePush) -> Bool {
        switch push {
        case .signIn(let push):
            if let push { arrivedSignIn = push }
            return push != nil
        case .session(let to):
            presented(to)
            return to.banners(over: attached)
        }
    }

    /// An alert shown in the foreground: a channel one pings the channel screen.
    func presented(_ target: LiveTarget) {
        if target.channel { channelPing = target }
    }

    private var observers: [Task<Void, Never>] = []
    private var tracked: Set<String> = []
    private(set) var cache: PushTokenCache {
        didSet { defaults.set(cache.stored, forKey: Self.cacheKey) }   // #1504: post, end, rotation, clear
    }
    private var reposting = false
    /// The last repost that all went up (#764): a foreground within `repostEvery` of it sends
    /// nothing. iOS calls "active" after every Control Center pull and Face ID sheet too.
    private var repostedAt: Date?
    static let repostEvery: TimeInterval = 15 * 60
    /// Settable for tests.
    var now: () -> Date = Date.init
    /// #764: the mode the tokens last all went up with; a foreground with another reposts
    /// whatever the interval (a change while suspended was never heard).
    private var sentMode: UpdateMode?
    /// The mode change waiting out `modeDebounce` (`modeChanged`).
    private(set) var modeChange: Task<Void, Never>?
    /// Settable for tests.
    var modeNow: () -> UpdateMode = { .effective }
    var modeDebounce: Duration = .seconds(2)
    /// #1504: the cards still up, nil where ActivityKit can't tell. Settable for tests.
    var liveActivities: () -> Set<String>? = {
        #if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
        if #available(iOS 16.2, *) {
            return Set(Activity<ProsperSessionsAttributes>.activities
                .filter { $0.activityState == .active || $0.activityState == .stale }.map(\.id))
        }
        #endif
        return nil
    }
    /// #3738: cards that ended by themselves and still stand on the lock screen. Settable for tests.
    var endedActivities: () -> Set<String> = {
        #if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
        if #available(iOS 16.2, *) {
            return Set(Activity<ProsperSessionsAttributes>.activities.filter { $0.activityState == .ended }.map(\.id))
        }
        #endif
        return []
    }
    /// #1078: re-apply each running card's own content (stale date kept), so it redraws and
    /// reads the new Mac name; nothing server-facing changes. Settable for tests.
    var redrawCards: () -> Void = {
        #if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
        if #available(iOS 16.2, *) {
            for a in Activity<ProsperSessionsAttributes>.activities { Task { await a.update(a.content) } }
        }
        #endif
    }
    /// Token tries on the wire. forget() waits them out before its DELETE (#577): the
    /// server may still apply a cancelled one, and a row it commits after the DELETE
    /// outlives the switch.
    private var sending: [UUID: Task<Int, Error>] = [:]
    private let signedIn: () -> PushTokens?
    private let notificationsAllowed: () async -> Bool
    private let requestAuthorization: () async -> Bool

    /// Tests substitute the defaults, the client and the permission check and request.
    init(defaults: UserDefaults = .standard,
         client: @escaping () -> PushTokens? = {
             Keychain.load().map { PushTokens(session: $0.session, deviceId: InstallID.get(email: $0.email)) }
         },
         notificationsAllowed: @escaping () async -> Bool = {
             await UNUserNotificationCenter.current().notificationSettings().authorizationStatus != .denied
         },
         requestAuthorization: @escaping () async -> Bool = {
             (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
         }) {
        self.defaults = defaults
        enabled = defaults.bool(forKey: Self.enabledKey)
        asked = defaults.bool(forKey: Self.askedKey)
        cache = PushTokenCache(stored: defaults.data(forKey: Self.cacheKey))
        signedIn = client
        self.notificationsAllowed = notificationsAllowed
        self.requestAuthorization = requestAuthorization
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { _ in
            Task { @MainActor in await LiveStatus.shared.foreground() }
        }
        // #764: Low Power Mode is Battery saver; Settings › Updates calls `modeChanged` itself.
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange,
                                               object: nil, queue: .main) { _ in
            Task { @MainActor in LiveStatus.shared.modeChanged() }
        }
    }

    /// Re-post every cached token, once per key; a foreground while one is in flight
    /// adds nothing. Notifications turned off in the Settings app turn the switch off,
    /// so the Worker forgets this device.
    func foreground() async {
        guard enabled, !reposting, let client = client() else { return }
        reposting = true
        defer { reposting = false }
        #if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
        if #available(iOS 16.1, *) { activitiesAllowed = ActivityAuthorizationInfo().areActivitiesEnabled }
        #endif
        guard await notificationsAllowed() else { return await turnOff() }
        await dropStale()
        // A failed one goes again at the next foreground: only a full repost counts.
        if let at = repostedAt, now().timeIntervalSince(at) < Self.repostEvery, client.mode == sentMode { return }
        if await cache.repost(client) { repostedAt = now(); sentMode = client.mode }
    }

    /// #764: the effective mode moved (Settings › Updates, Low Power Mode): every token again
    /// with it, once it has held `modeDebounce`, so a quick flip and back sends nothing.
    /// Nothing with the switch off, signed out, or no token yet.
    func modeChanged() {
        modeChange?.cancel()
        let wait = modeDebounce
        modeChange = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self else { return }
            guard enabled, !reposting, !cache.entries.isEmpty, let client = client(), client.mode != sentMode else { return }
            reposting = true
            defer { reposting = false }
            if await cache.repost(client) { repostedAt = now(); sentMode = client.mode }
        }
    }

    /// The Worker rotates cards: it ends one and push-starts the next. A re-posted dead
    /// card's token would make it think the phone still holds that card.
    /// #1504: also at launch and on each token wake. All are forgotten before any DELETE, so a
    /// second run under way finds nothing and sends nothing twice.
    func dropStale() async {
        guard enabled, let live = liveActivities() else { return }
        let gone = cache.stale(live: live), ended = endedActivities()
        for id in gone { tracked.remove(id); cache.forget(activityId: id) }
        guard let client = client() else { return }
        for id in gone { await client.delete(.laUpdate, activityId: id, why: ended.contains(id) ? .ended : nil) }
    }

    /// From the app delegate at launch, and after Turn On. The returned stale check is for tests.
    @discardableResult
    func launch() -> Task<Void, Never>? {
        guard enabled else { return nil }
        let check = Task { await dropStale() }   // #1504: a card dismissed while the app was killed
        guard Keychain.load() != nil else { return check }
        UIApplication.shared.registerForRemoteNotifications()
        observeActivities()
        return check
    }

    /// Ask for permission and, if given, start handing the Worker tokens.
    @discardableResult
    func turnOn() async -> Bool {
        asked = true
        guard await requestAuthorization() else { return false }
        enabled = true
        launch()
        return true
    }

    func notNow() { asked = true }

    /// The switch off: the Worker forgets this device, and no card stays behind.
    func turnOff() async {
        // ponytail: a DELETE that fails all its tries leaves the Worker alerting until the
        // tokens go invalid; persist a pending delete if that shows up.
        await forget(client())
    }

    /// Sign-out, while the Bearer still works. Asks again on the next sign-in if it was on.
    func signOut(session: String, email: String) async {
        if enabled { asked = false }
        await forget(client() ?? PushTokens(session: session, deviceId: InstallID.get(email: email)))
    }

    /// The cards end and the state clears before the device-wide DELETE (#572): a turnOn
    /// during these awaits then tracks from scratch instead of being wiped by a later
    /// stop(), and what it posted goes again after the DELETE took it.
    private func forget(_ tokens: PushTokens?) async {
        enabled = false
        repostedAt = nil
        sentMode = nil
        await stop()
        // ponytail: bounded by each try's 10 s timeout, and the tries run side by side.
        for t in sending.values { _ = try? await t.value }
        await tokens?.delete()
        if enabled, let client = client() { await cache.repost(client) }
    }

    func alertToken(_ token: Data) {
        Task { await post(.alert, token: token.hex) }
    }

    private func client() -> PushTokens? {
        guard var c = signedIn() else { return nil }
        c.mode = modeNow()
        c.live = { [weak self] in self?.enabled == true }
        let send = c.send
        c.send = { [weak self] req in
            guard let self else { return try await send(req) }
            return try await self.onWire(req, send)
        }
        return c
    }

    /// One try, checked against the switch and registered in the same main-actor turn, so
    /// forget() can't miss a POST that passed live() but isn't on the wire yet.
    private func onWire(_ req: URLRequest, _ send: @escaping (URLRequest) async throws -> Int) async throws -> Int {
        guard enabled || req.httpMethod != "POST" else { throw CancellationError() }
        let id = UUID(), t = Task { try await send(req) }
        sending[id] = t
        defer { sending[id] = nil }
        return try await t.value
    }

    func post(_ kind: PushKind, token: String, activityId: String? = nil, macId: String? = nil) async {
        guard enabled, let client = client() else { return }
        cache.remember(.init(kind: kind, token: token, activityId: activityId, macId: macId))
        if !(await client.post(kind, token: token, activityId: activityId, macId: macId)) { repostedAt = nil }   // heal at the next foreground
    }

    private func observeActivities() {
        #if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
        guard observers.isEmpty else { return }
        if #available(iOS 17.2, *) {
            observers.append(Task {
                for await token in Activity<ProsperSessionsAttributes>.pushToStartTokenUpdates {
                    await post(.laStart, token: token.hex)
                    await dropStale()   // #1504: a push-to-start wake
                }
            })
        }
        if #available(iOS 16.2, *) {
            Activity<ProsperSessionsAttributes>.activities.forEach(track)
            observers.append(Task {
                for await activity in Activity<ProsperSessionsAttributes>.activityUpdates { track(activity) }
            })
        }
        #endif
    }

    #if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
    /// Hand the Worker this activity's update token (and every rotation of it); take it
    /// back when the activity ends.
    @available(iOS 16.2, *)
    private func track(_ activity: Activity<ProsperSessionsAttributes>) {
        guard tracked.insert(activity.id).inserted else { return }
        let id = activity.id, mac = activity.attributes.macId
        observers.append(Task {
            for await token in activity.pushTokenUpdates {
                await post(.laUpdate, token: token.hex, activityId: id, macId: mac)
                await dropStale()   // #1504: a token-rotation wake
            }
        })
        observers.append(Task { await follow(activity.activityStateUpdates, of: id) })
    }

    /// #3738: the first end or dismissal takes the token back, saying which; what follows it
    /// (an ended card's own dismissal) is not read.
    @available(iOS 16.2, *)
    nonisolated func follow<States: AsyncSequence & Sendable>(_ states: States, of id: String) async
        where States.Element == ActivityState {
        do {
            for try await state in states where state == .ended || state == .dismissed {
                await ended(id, why: state == .ended ? .ended : .dismissed)
                return
            }
        } catch {}
    }
    #endif

    /// The Macs' names for the card (#628); a rename redraws the running cards (#1078).
    func saveNames(_ macs: [(id: String?, name: String)]) {
        if MacNames.save(macs) { redrawCards() }
    }

    /// An ended card's token: no more reposts, and the Worker drops it.
    func ended(_ id: String, why: PushTokens.Why) async {
        tracked.remove(id)
        cache.forget(activityId: id)
        if let client = client() { await client.delete(.laUpdate, activityId: id, why: why) }
    }

    private func stop() async {
        observers.forEach { $0.cancel() }
        observers = []
        tracked = []
        cache.clear()
        #if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
        if #available(iOS 16.2, *) {
            for a in Activity<ProsperSessionsAttributes>.activities { await a.end(nil, dismissalPolicy: .immediate) }
        }
        #endif
    }
}

/// The device-token callbacks and the notification delegate, which SwiftUI has no hook for.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    var handover = HandoverStore()

    /// #3582: what is over of a sign-in goes at every start and return.
    func application(_ application: UIApplication,
                     willFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        handover.start()
        return true
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        LiveStatus.shared.launch()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        LiveStatus.shared.alertToken(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {}

    /// "Needs you" banners even with Prosper open, except over the session it's about.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        let push = LivePush(userInfo: notification.request.content.userInfo)
        return await MainActor.run { LiveStatus.shared.presented(push) } ? [.banner, .list, .sound] : []
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let push = LivePush(userInfo: response.notification.request.content.userInfo)
        await MainActor.run { LiveStatus.shared.tapped(push) }
    }
}
