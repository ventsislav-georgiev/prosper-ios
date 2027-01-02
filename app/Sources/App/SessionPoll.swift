import Foundation

/// Settings › Updates (#764): how live the app keeps things. Low Power Mode is Battery saver
/// while it's on, whatever the setting. The raw values go to the Worker as they are.
enum UpdateMode: String, CaseIterable, Identifiable {
    case live, saver
    static let key = "updateMode"
    var id: String { rawValue }
    var title: String { self == .live ? "Real-time" : "Battery saver" }

    /// The mode in force: `stored` (absent or unknown reads as Real-time), saver in Low Power Mode.
    static func resolve(stored: String?, lowPower: Bool) -> UpdateMode {
        lowPower ? .saver : stored.flatMap(UpdateMode.init(rawValue:)) ?? .live
    }

    /// The mode in force now: the poll, the push tokens, and later the watch stream go by it.
    static var effective: UpdateMode {
        resolve(stored: UserDefaults.standard.string(forKey: key), lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    /// #771: how long an open terminal keeps streaming in the background before it detaches.
    /// Real-time rides out a quick app switch; Battery saver stops parsing output nobody sees.
    var detachGrace: Duration { self == .live ? .seconds(30) : .zero }
}

/// The session list's poll (#764): fast while the list moves, slower while it doesn't.
enum SessionPoll {
    /// The wait after a change, and after a list taken at once (a return, a verb).
    static func fastest(_ mode: UpdateMode) -> TimeInterval { mode == .live ? 5 : 15 }
    /// The longest a still list waits: a state label at most this old while the user looks.
    static func slowest(_ mode: UpdateMode) -> TimeInterval { mode == .live ? 30 : 120 }
    /// An asleep or unreachable Mac: stop hammering. Settable for tests.
    static var failureBackoff: TimeInterval = 20

    /// #774: whether a poll moved the list. `last` is nil before the loop's first poll, which
    /// compares against what is shown: the first appearance's refresh lands after the task starts.
    static func changed<T: Equatable>(_ list: [T], last: [T]?, shown: [T]) -> Bool { list != (last ?? shown) }

    /// The wait before the next poll. `wait` is the one before this poll, nil for a poll
    /// taken at once. A change starts over at `fastest`; a still list doubles, to `slowest`.
    static func next(after wait: TimeInterval?, changed: Bool, mode: UpdateMode = .live) -> TimeInterval {
        guard let wait, !changed else { return fastest(mode) }
        return min(max(wait * 2, fastest(mode)), slowest(mode))
    }

    /// #963: a list under this old already answers a poll (re)started now.
    static let fresh: TimeInterval = 2

    /// #963: the wait before a poll task's first list. Before the screen's first refresh and
    /// handshake end, that refresh is the list. After, a restart lists at once, unless a list
    /// landed under `fresh` ago: at launch the scene turns active just after the first refresh.
    static func first(connected: Bool, listedAt: Date?, mode: UpdateMode, now: Date = Date()) -> TimeInterval? {
        guard connected else { return fastest(mode) }
        if let at = listedAt, now.timeIntervalSince(at) < fresh { return fastest(mode) }
        return nil
    }

    /// The wait after a failed poll: never faster than the backoff, never faster than before.
    static func failed(after wait: TimeInterval?) -> TimeInterval {
        max(wait ?? 0, failureBackoff)
    }

    /// #964: the poll loop, until cancelled. `first` is the wait before the first list (nil: at
    /// once); `shown` the list on screen, which the first poll compares against; `ready` false
    /// skips a poll; `refused` gets a refusal's error; `listed` runs after each list is applied.
    /// `sleep` is the wait itself, settable for tests. #1028: `listedAt` the screen's last list,
    /// by `now`: one that lands in a wait (a refresh) pushes the next poll a full wait after it.
    /// #1034: while `down` (Can't reach) a poll is `redial` instead, at most once a failure backoff.
    /// #3626: so is a poll that found a wrong key or no secure answer: that one says so, every other failure is quiet.
    /// #3714: a refused port by `RefusedPort`'s rule.
    /// `t` is read at each list: a redial may have found the Mac at another address.
    @MainActor
    static func run(_ t: @autoclosure () -> SessionTransport, mode: UpdateMode, first: TimeInterval?, shown: () -> [DchSession],
                    ready: () -> Bool, apply: ([DchSession]) -> Void, refused: (TransportError) -> Void,
                    down: () -> TransportError? = { nil }, redial: () async -> Void = {},
                    listed: () async -> Void = {}, listedAt: () -> Date? = { nil }, now: () -> Date = Date.init,
                    sleep: (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) async {
        var wait = first
        var last: [DchSession]? = nil   // #774: read `shown` at the first poll, after refresh()
        var port = RefusedPort()
        while !Task.isCancelled {
            if let gap = port.gap(down(), now: now()) { wait = gap }
            if let wait {
                var from = now()
                await sleep(wait)
                // #1028: a list landed in the wait: the rest of a full wait from that list.
                while !Task.isCancelled, let at = listedAt(), at > from {
                    from = now()
                    let rest = wait - from.timeIntervalSince(at)
                    guard rest > 0 else { break }
                    await sleep(rest)
                }
            }
            guard !Task.isCancelled else { return }   // cancelled in the wait: no request
            guard ready() else {
                wait = next(after: wait, changed: false, mode: mode)
                continue
            }
            if let card = down() {
                // #1034: an unreachable Mac is dialled again, never sooner than the backoff.
                guard let w = wait, w >= port.gap(card, now: now()) ?? failureBackoff else { wait = failed(after: wait); continue }
                await redial()
                wait = down() == nil ? fastest(mode) : failed(after: w)
                continue
            }
            let list: [DchSession]
            do { list = try await t().listSessions() } catch {
                // #827: refused: its message on the error line, which holds the poll until a refresh.
                if let e = error as? TransportError, e.isRefusal, !Task.isCancelled { refused(e) }
                var w = failed(after: wait)
                let redials = port.redials(error, wait: &w, listedAt: listedAt(), now: now())
                wait = w
                if redials { await redial() }
                continue
            }
            guard !Task.isCancelled else { return }   // cancelled mid-list: not applied
            wait = next(after: wait, changed: changed(list, last: last, shown: shown()), mode: mode)
            last = list
            apply(list)
            await listed()
        }
    }
}

/// #3714: the one rule of the poll and the stream for a Mac whose port is refused (`noSecureAnswer`): Prosper restarting
/// there refuses for some seconds, so an open list says it only once it lasts. A value of each run: a return counts anew.
struct RefusedPort {
    /// How long it is quiet, from the first refusal in a row. Settable for tests, as the two below.
    static var patience: TimeInterval = 10
    /// With its card up the Mac is dialled again this often, for `retryFor`, then every failure backoff.
    static var retry: TimeInterval = 5
    static var retryFor: TimeInterval = 120

    private var since: Date?, cardSince: Date?

    static func isRefused(_ e: Error?) -> Bool {
        if case TransportError.noSecureAnswer? = e { return true }
        return false
    }

    /// Whether a list or a stream that failed is dialled again at once, which shows the card: a wrong key always, a
    /// refused port after `patience`, until when `wait` is cut so that the Mac is asked again by then. A list since the
    /// first refusal (`listedAt`) or another failure starts the count anew.
    mutating func redials(_ error: Error, wait: inout TimeInterval, listedAt: Date?, now: Date) -> Bool {
        guard Self.isRefused(error) else { since = nil; return TransportError.keyCard(error, host: "") != nil }
        if let first = since, let at = listedAt, at > first { since = nil }
        let first = since ?? now, left = Self.patience - now.timeIntervalSince(first)
        since = first
        if left > 0 { wait = min(wait, left) }
        return left <= 0
    }

    /// The wait between two dials while the refused port's card is up; nil for no card and every other one.
    mutating func gap(_ card: TransportError?, now: Date) -> TimeInterval? {
        guard Self.isRefused(card) else { cardSince = nil; return nil }
        let up = cardSince ?? now
        cardSince = up
        return now.timeIntervalSince(up) < Self.retryFor ? Self.retry : SessionPoll.failureBackoff
    }
}

/// #775: the list the Mac pushes over its 0x2e watch stream, instead of the poll, while it lists
/// "watch" and the mode is Real-time.
@MainActor
enum SessionWatch {
    /// The stream, not the poll: Battery saver and Low Power Mode keep the poll.
    static func wanted(_ ops: Set<SessionVerb>, _ mode: UpdateMode) -> Bool { mode == .live && ops.contains(.watch) }

    /// A refused stream waits this long for the fresh 0x08 that may offer it again.
    static let retry: TimeInterval = 60
    /// The wait before reopening a dead stream, doubling to the poll's failure backoff. Settable for tests.
    static var reopen: TimeInterval = 1

    /// The same stable per-install id the snippets push sends; `{}` before first unlock.
    static var device: String? { SnippetPush.currentDevice()?.id }

    /// Applies each list, adopts each sidekick pattern, and reopens a dead stream (silence, a
    /// dropped socket, an unreachable Mac) with backoff, never while `ready` is false. True when
    /// the Mac refused it (error 0x13) or closed it cleanly: the caller polls. False once cancelled.
    /// #3626: `t`, `down` and `redial` as the poll's. #3714: so are `listedAt`, `now` and `sleep`.
    static func run(_ t: @autoclosure () -> SessionTransport, device: String?, ready: () -> Bool = { true },
                    down: () -> TransportError? = { nil }, redial: () async -> Void = {},
                    listedAt: () -> Date? = { nil }, now: () -> Date = Date.init,
                    sleep: (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
                    apply: ([DchSession]) -> Void) async -> Bool {
        var wait: TimeInterval = 0
        var port = RefusedPort()
        while !Task.isCancelled {
            if let gap = port.gap(down(), now: now()) { wait = gap }
            if wait > 0 { await sleep(wait) }
            guard !Task.isCancelled else { return false }
            let backoff = min(max(wait * 2, reopen), SessionPoll.failureBackoff)
            guard ready() else { wait = backoff; continue }
            if let card = down() {
                let least = port.gap(card, now: now()) ?? SessionPoll.failureBackoff
                guard wait >= least else { wait = least; continue }
                await redial()
                wait = down() == nil ? 0 : SessionPoll.failureBackoff
                continue
            }
            var heard = false
            do {
                for try await e in t().watch(device: device) {
                    heard = true
                    switch e {
                    case .list(let list): apply(list)
                    case .sidekick(let v): SidekickSync.pushed(v)
                    case .groups(let g): SidekickSync.adopt(g)   // #1769
                    case .heartbeat: break
                    }
                }
                return !Task.isCancelled
            } catch TransportError.server {
                return true
            } catch let e as TransportError where e.isRefusal {
                return true   // #827: the poll takes over, shows it and waits for a refresh
            } catch {
                wait = heard ? reopen : backoff
                if port.redials(error, wait: &wait, listedAt: listedAt(), now: now()) { await redial() }
            }
        }
        return false
    }
}
