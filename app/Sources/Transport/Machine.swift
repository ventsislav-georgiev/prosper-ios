import CryptoKit
import Combine   // MachineStore's @Published; no SwiftUI, so the keyboards don't link it (#735)
import Foundation
import OSLog
import Security

/// Identity reported by a Mac over the `0x08`/`0x18` handshake (PLAN §2a). Non-secret:
/// `wakeId` is only *actionable* with the owner's session (the server re-derives the
/// account tag from the authenticated email). `wakeId` is absent on Macs that have
/// never configured remote wake.
struct MachineInfo {
    let deviceId: String
    let hostname: String?
    let wakeId: String?
    var ops: Set<SessionVerb> = []   // #590: empty from an older Mac
    // #779: protocol 1.0's keys, each nil from a pre-#776 Prosper.
    var server: String? = nil   // "prosper" or "dch"
    var os: String? = nil       // "macOS 27.0", "Linux 6.8"
    var name: String? = nil     // the host's display name
    var proto: String? = nil    // "<major>.<minor>"; nil is 1.0
    var tls: String? = nil      // #2945: the hash of the key it offers on port 8772; only a claim until `proves`
    /// #2945: the key proved by the connection this reply came on, with its state; nil: it came on port 8771.
    /// `ops` are that connection's: a word a Mac lists on 8772 alone is here only with a key.
    var key: MacKey? = nil
    /// #3517: what `ops` lists of frame 0x39. No SessionVerb: no row of the app is for it.
    var pages: Set<PageWord> = []
    enum PageWord: String { case blocks = "web_blocks", carry = "web_carry", look = "web_look" }

    /// #779: the newest protocol major this app speaks; a host on a newer one is refused.
    static let protoMajor = 1

    /// #779: `proto`'s major: "<major>.<minor>", both decimal. nil when it isn't that shape.
    static func major(_ proto: String) -> Int? {
        let parts = proto.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { ("0"..."9").contains($0) } }) else { return nil }
        return Int(parts[0])
    }

    /// #779: false for a host on a newer major. Missing or unreadable reads as 1.0.
    static func supports(_ proto: String?) -> Bool {
        (proto.flatMap(major) ?? 1) <= protoMajor
    }
}

/// Cached remote-wake state for a Machine, mirrored from `GET /wake/:id/meta`
/// (PLAN §4). Kept on the Machine so the gating UI can decide whether to offer a
/// Wake button even before (or without) a fresh signed-in meta fetch.
struct WakeInfo: Codable, Equatable {
    var enabled: Bool
    var intervalAC: Int?
    var intervalBatt: Int?
}

/// A saved machine (PLAN §3): a display name plus an ordered, priority-ranked list of
/// addresses (Tailscale IPs or names). Identity fields are filled opportunistically
/// from the handshake and overwritten on every successful connect (not first-write-wins),
/// so a re-keyed Mac self-heals.
struct Machine: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String
    var addresses: [String]
    var serverDeviceId: String?
    var wakeId: String?
    var cachedWake: WakeInfo?
    /// #614: the handshake listed `library`; nil before one, or from an older Mac.
    var offersLibrary: Bool?
    // #779: from the handshake, as `serverDeviceId`; nil before one, or from an older Prosper.
    var server: String?
    var os: String?
    var hostName: String?   // the host's `name`, else its `hostname`
    var proto: String?
    /// #2945: the key it proves itself with; nil before one, or from an older Prosper.
    var keys: MacKeys?
    var key: MacKey? { keys?.key }

    /// #779: what the Machines screen and the session list call it: the name the user gave it
    /// (#628), or the host's own name when they gave none (blank, or an address: migrated ones).
    var label: String { name.isEmpty || addresses.contains(name) ? hostName ?? name : name }

    /// #779: "Linux 6.8 · dch" under a dch host; nil for Prosper.
    var osLine: String? { server == "dch" ? [os, "dch"].compactMap { $0 }.joined(separator: " · ") : nil }

    /// A handshake's identity, overwriting the last one. An absent wakeId keeps the old one (wake
    /// off, not configured), except on a dch host, which has no wake (#779). A host on a newer
    /// protocol offers no library.
    mutating func adopt(_ info: MachineInfo) {
        serverDeviceId = info.deviceId
        if let w = info.wakeId { wakeId = w } else if info.server == "dch" { wakeId = nil; cachedWake = nil }
        offersLibrary = MachineInfo.supports(info.proto) && info.ops.contains(.library)
        server = info.server
        os = info.os
        hostName = info.name ?? info.hostname
        proto = info.proto
    }
}

/// Persisted list of Machines (PLAN §3). Replaces the old newline `hostHistory`
/// string; migrates those entries into single-address Machines on first launch.
@MainActor
final class MachineStore: ObservableObject {
    @Published var machines: [Machine] { didSet { persist() } }
    /// #3585: on their way out (`leave`): the key is still saved, and the phone confirms it no more.
    @Published var leaving: Set<UUID> = []
    /// #3585: the name of a removed Mac that may not have heard it; until the person has read so.
    @Published var untold: String?

    private let key = SavedMacs.appKey
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode([Machine].self, from: data) {
            machines = decoded
        } else {
            // One-time migration: fold the old newline-joined hostHistory into
            // single-address Machines (name == address). ponytail: read-and-drop the
            // legacy key so the migration runs exactly once.
            machines = MachineStore.migrate(hostHistory: defaults.string(forKey: "hostHistory"))
            defaults.removeObject(forKey: "hostHistory")
            persist()
        }
    }

    /// Build single-address Machines from a legacy newline hostHistory string.
    nonisolated static func migrate(hostHistory raw: String?) -> [Machine] {
        guard let raw, !raw.isEmpty else { return [] }
        return raw.split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { Machine(name: $0, addresses: [$0]) }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(machines) { defaults.set(data, forKey: key) }
    }

    func add(_ m: Machine) { machines.append(m) }

    /// Overwrite identity + cached wake for a machine after a handshake (PLAN §3:
    /// refresh-overwrite, not first-write-wins). No-op if the machine is gone.
    func update(_ id: UUID, _ body: (inout Machine) -> Void) {
        guard let i = machines.firstIndex(where: { $0.id == id }) else { return }
        body(&machines[i])
    }

    /// #2945: the key a Mac without one offered in `info`, kept once a connection to port 8772 of the same address
    /// showed that very key. True: kept now. A closed or blocked port changes nothing.
    func learn(_ info: MachineInfo, over t: ProsperTransport, for id: UUID) async -> Bool {
        // Asked again after the wait: the addresses may have been edited, or another learning was first.
        func due() -> Bool {
            machines.contains { $0.id == id && $0.key == nil && ($0.addresses.isEmpty ? [$0.name] : $0.addresses).contains(t.host) }
        }
        guard let hash = info.tls, due(), await t.proves(hash), due() else { return false }
        update(id) { $0.learned(hash) }
        return true
    }
}

/// #2945: the public key a Mac proves itself with on port 8772, kept as its hash. No secret.
struct MacKey: Codable, Equatable {
    /// `seen`: learned by itself. `confirmed`: a person compared it at the Mac.
    enum State: String, Codable {
        case seen, confirmed
        /// An unknown state is the weaker one: failing here would lose the whole list of Macs.
        init(from decoder: Decoder) throws {
            self = (try? decoder.singleValueContainer().decode(String.self)).flatMap(State.init(rawValue:)) ?? .seen
        }
    }
    var hash: String
    var state: State

    /// `tls` of a 0x18: 43 characters of base64url; anything else is missing.
    static func hash(_ sent: Any?) -> String? {
        guard let s = sent as? String, s.utf8.count == 43, s.utf8.allSatisfy({ c in
            (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c) || c == 45 || c == 95
        }) else { return nil }
        return s
    }

    /// SHA-256 over the 65 bytes of the uncompressed P-256 point, base64url without "="; nil for any other key.
    static func hash(of key: SecKey) -> String? {
        guard let point = SecKeyCopyExternalRepresentation(key, nil) as Data?, point.count == 65, point.first == 4 else { return nil }
        return text(Data(SHA256.hash(data: point)))
    }

    static func text(_ digest: Data) -> String {
        digest.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// #2945: a Mac's key and what became of the last one.
struct MacKeys: Codable, Equatable {
    var key: MacKey?
    /// The key a person forgot: coming back it gets its old state, for it is proven.
    var forgotten: MacKey?
    /// Since Forget: nothing goes to it by itself until a key is seen again or the person turns it on.
    var held: Bool?
    /// Another key came after Forget; until the person has read so.
    var isNew: Bool?
    /// #3585: a Mac under `key` has listed `signin_passkey`. Without it that Mac never heard `confirmed`.
    var signIn: Bool?
}

extension Machine {
    mutating func learned(_ hash: String) {
        guard key == nil else { return }
        let old = keys?.forgotten
        keys = old?.hash == hash ? MacKeys(key: old) : MacKeys(key: MacKey(hash: hash, state: .seen), isNew: old == nil ? nil : true)
    }

    /// #3598: a person compared this key at the Mac. `address`: where the code says the Mac is.
    mutating func confirmed(_ hash: String, at address: String? = nil) {
        keys = MacKeys(key: MacKey(hash: hash, state: .confirmed), signIn: key?.hash == hash ? keys?.signIn : nil)
        if let address, !addresses.contains(address) { addresses.insert(address, at: 0) }
    }

    mutating func forgetKey() {
        guard let key else { return }
        keys = MacKeys(forgotten: key, held: true)
    }

    /// What the editor can change, and no more: the key may have been learned, and the Mac have said who it is (#3636), while it was edited.
    mutating func edit(_ draft: Machine) { (name, addresses) = (draft.name, draft.addresses) }
}

/// #2945: the saved Macs as this program sees them, read at each connect: the app its own list, an extension the
/// App Group's copy of it (`ShareInbox.save`).
enum SavedMacs {
    static let appKey = "machines.v1", sharedKey = "share.machines", group = "group.eu.illegible.prosperios"

    static func data(inExtension: Bool, app: UserDefaults? = .standard, shared: UserDefaults? = UserDefaults(suiteName: group)) -> Data? {
        inExtension ? shared?.data(forKey: sharedKey) : app?.data(forKey: appKey)
    }

    /// Settable for tests.
    static var read: () -> Data? = { data(inExtension: Bundle.main.bundlePath.hasSuffix(".appex")) }

    static func find(_ id: UUID) -> Machine? {
        read().flatMap { try? JSONDecoder().decode([Machine].self, from: $0) }?.first { $0.id == id }
    }

    /// #3720: whether a person compared this key at the Mac, in whichever entry: two can be the same Mac.
    static func isConfirmed(_ hash: String) -> Bool {
        read().flatMap { try? JSONDecoder().decode([Machine].self, from: $0) }?.contains { $0.key == MacKey(hash: hash, state: .confirmed) } == true
    }
}

/// #2945: whose key a transport asks for at each connect. No default: a caller that forgot its Mac would stay plain.
enum KeyOwner {
    /// Not a saved Mac: port 8771, as before.
    case unsaved
    /// `byItself`: no person asked for it (a sync, a keyboard), so a Mac whose key was forgotten gets nothing.
    case mac(UUID, byItself: Bool = false)

    /// nil: port 8771.
    func key() throws -> MacKey? {
        guard case .mac(let id, let byItself) = self else { return nil }
        guard let m = SavedMacs.find(id) else { throw TransportError.macRemoved }
        if m.key == nil, byItself, m.keys?.held == true { throw TransportError.keyForgotten }
        return m.key
    }
}

/// Per-address deadline when walking a machine's addresses. A Mac that is asleep, off
/// the tailnet, or behind a stale LAN address does not refuse the connection — it says
/// nothing at all, so without a deadline the FIRST address swallows the whole attempt
/// and the rest are never tried.
let addressAttemptTimeout: TimeInterval = 5

/// Race `op` against a deadline. Used per address, so one dead address costs 5s, not the
/// whole connect.
func withDeadline<T>(seconds: TimeInterval, _ op: @escaping () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await op() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw TransportError.hostUnreachable("timed out")
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

/// True for the errors that mean "we walked away", not "it failed": leaving a screen
/// cancels its `.task`, and a cancelled deadline race throws `CancellationError`. Never
/// worth showing — a user who pressed Back has already been told what happened.
func isCancellation(_ error: Error) -> Bool {
    error is CancellationError || (error as? URLError)?.code == .cancelled
}

/// Try `addresses` in priority order, each with its own `timeout`; the first to answer
/// wins (PLAN §3). `onTry` fires with each address as it is dialed, so the caller can
/// show which one is being attempted. Throws the last error when every address fails,
/// but `notTailscale` and `noSecureAnswer` over a later `hostUnreachable`, and `wrongKey` over all three.
///
/// `probe` decides what "connected" means and is what the tests substitute; the shipping
/// callers use `connectFirstTransport`, which probes with a real round-trip.
func connectFirst<T>(_ addresses: [String], timeout: TimeInterval = addressAttemptTimeout,
                     interfaces: () -> TailnetPath.Interfaces = TailnetPath.interfaces,
                     onTry: @escaping @MainActor (String) -> Void = { _ in },
                     probe: @escaping (String) async throws -> T) async throws -> (T, String) {
    var lastError: Error = TransportError.hostUnreachable("no addresses")
    for addr in addresses where !addr.trimmingCharacters(in: .whitespaces).isEmpty {
        // Cancelled means the caller left the screen: stop dialing instead of walking the
        // remaining addresses on nobody's behalf, and report the cancel rather than the
        // timeout it caused.
        try Task.checkCancellation()
        await onTry(addr)
        do {
            return (try await withDeadline(seconds: timeout) { try await probe(addr) }, addr)
        } catch {
            // #827: a refusal is the host's answer; the next address reaches the same host.
            if isCancellation(error) || (error as? TransportError)?.isRefusal == true { throw error }
            // #3275: here too, for `timeout` ends the attempt before `connect` gives up on its own.
            let error = TailnetPath.unreached(error, host: addr, interfaces: interfaces)
            Logger(subsystem: "eu.illegible.prosper", category: "transport")
                .error("\(addr, privacy: .public) failed: \(error, privacy: .public)")   // #801: the UI shows only the label
            // #2944: a later address that says nothing does not hide that Tailscale is off.
            if case TransportError.notTailscale = lastError, case TransportError.hostUnreachable = error { continue }
            // #2945: nor that something answered which is not the Mac, or not with its key.
            if case TransportError.wrongKey = lastError, (error as? TransportError)?.isDown == true { continue }
            if case TransportError.noSecureAnswer = lastError, case TransportError.hostUnreachable = error { continue }
            lastError = error
        }
    }
    throw lastError
}

/// Walk a machine's addresses and return the transport that answered, the address it
/// answered on, and the session list that proved it — a full round-trip, so nothing
/// downstream has to re-prove reachability.
func connectFirstTransport(_ mac: Machine, timeout: TimeInterval = addressAttemptTimeout,
                           onTry: @escaping @MainActor (String) -> Void = { _ in })
    async throws -> (transport: ProsperTransport, address: String, sessions: [DchSession]) {
    let ((t, sessions), addr) = try await connectFirst(mac.addresses, timeout: timeout, onTry: onTry) { addr in
        let t = ProsperTransport(host: addr, mac: .mac(mac.id))
        return (t, try await t.listSessions())
    }
    return (t, addr, sessions)
}

#if DEBUG
/// ponytail: one runnable check for the JSON round-trip + the hostHistory migration —
/// the only non-trivial logic here (persistence correctness + a one-shot migration).
func _machineSelfCheck() {
    // Migration: newline string → single-address machines, blanks dropped, order kept.
    let migrated = MachineStore.migrate(hostHistory: "mac-a\n\nmac-b \n")
    assert(migrated.count == 2)
    assert(migrated[0].name == "mac-a" && migrated[0].addresses == ["mac-a"])
    assert(migrated[1].name == "mac-b" && migrated[1].addresses == ["mac-b"])
    assert(MachineStore.migrate(hostHistory: nil).isEmpty)
    assert(MachineStore.migrate(hostHistory: "").isEmpty)

    // Codable round-trip preserves every field incl. nested WakeInfo.
    let m = Machine(name: "Studio", addresses: ["100.1.2.3", "studio.ts.net"],
                    serverDeviceId: "dev-xyz", wakeId: "abc123-studio",
                    cachedWake: WakeInfo(enabled: true, intervalAC: 300, intervalBatt: 600))
    let data = try! JSONEncoder().encode([m])
    let back = try! JSONDecoder().decode([Machine].self, from: data)
    assert(back == [m])
}
#endif
