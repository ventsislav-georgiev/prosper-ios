import Foundation
import Security

// #3582: built into the app and its Safari extension (ProsperSafari), like all files of this folder.

/// #3582: what is read from the keychain. Three cases, as "locked" must never pass for "nothing there".
enum HandoverRead<Value> {
    case found(Value)
    case nothing
    /// The phone is locked, or the keychain says no: read it again later.
    case refused
}

/// #3582: the keychain as the handover uses it. A seam, because an unsigned test build has no keychain groups.
protocol HandoverBox {
    /// Never replaces: false when the key is taken, and when nothing was stored.
    func add(_ key: String, _ data: Data) -> Bool
    func all() -> HandoverRead<[String: Data]>
    /// nil: every item. True when it is gone, also when it was not there.
    func remove(_ key: String?) -> Bool
    /// The items of the trial (#2951), in both groups.
    func eraseTrial()
}

/// #3582: what iOS writes before the names of this app's keychain groups ("ABCDE12345."). It is read off an item saved without a group:
/// iOS puts it in the first group of the entitlements. So no team id stands in this public repo.
final class KeychainPrefix: @unchecked Sendable {
    static let shared = KeychainPrefix(probe: firstGroup)

    private let lock = NSLock(), probe: () -> String?
    private var known: String?

    init(probe: @escaping () -> String?) { self.probe = probe }

    /// nil: it cannot be read now, as before the first unlock. That is never kept: the next caller asks again.
    var value: String? {
        lock.withLock {
            if known == nil { known = probe().flatMap(Self.prefix) }
            return known
        }
    }

    /// The app's first group is its own one, the extension's is the shared one.
    static func prefix(of group: String) -> String? {
        [KeychainBox.shared, .own].first { group.hasSuffix($0.suffix) }.map { String(group.dropLast($0.suffix.count)) }
    }

    /// An item of its own, which can be read while the phone is locked: the trial's could not.
    private static func firstGroup() -> String? {
        let probe: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "eu.illegible.prosperios.group",
            kSecAttrAccount as String: "probe",
        ]
        SecItemAdd(probe.merging([kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 } as CFDictionary, nil)
        var item: CFTypeRef?
        guard SecItemCopyMatching(probe.merging([kSecReturnAttributes as String: true]) { $1 } as CFDictionary, &item) == errSecSuccess else { return nil }
        return (item as? [String: Any])?[kSecAttrAccessGroup as String] as? String
    }
}

/// #3582: the items of one service in one access group, on this device only and never synced.
struct KeychainBox: HandoverBox {
    let suffix: String
    var service = "eu.illegible.prosperios.sign-in"
    var prefix: () -> String? = { KeychainPrefix.shared.value }
    var copy: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching
    var put: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemAdd
    var change: (CFDictionary, CFDictionary) -> OSStatus = SecItemUpdate

    /// The app and the extension, nobody else: not the App Group, which the keyboards have too.
    static let shared = KeychainBox(suffix: "eu.illegible.prosperios.passkey-trial")
    /// The app's own group, which the extension has no access to.
    static let own = KeychainBox(suffix: "eu.illegible.prosperios")

    private func query(_ key: String?, _ more: [CFString: Any] = [:]) -> CFDictionary? {
        guard let prefix = prefix() else { return nil }
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccessGroup: prefix + suffix]
        if let key { query[kSecAttrAccount] = key }
        return query.merging(more) { $1 } as CFDictionary
    }

    func add(_ key: String, _ data: Data) -> Bool {
        query(key, [kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly])
            .map { put($0, nil) == errSecSuccess } ?? false
    }

    /// #3586: in place of what is there, in one step: at no moment is there neither.
    func replace(_ key: String, _ data: Data) -> Bool {
        guard let item = query(key) else { return false }
        let new: [CFString: Any] = [kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        switch change(item, new as CFDictionary) {
        case errSecSuccess: return true
        case errSecItemNotFound: return add(key, data)
        default: return false
        }
    }

    func read(_ key: String) -> HandoverRead<Data> { read(query(key, [kSecReturnData: true])) { $0 as? Data } }

    func all() -> HandoverRead<[String: Data]> {
        read(query(nil, [kSecReturnData: true, kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll])) { found in
            (found as? [[CFString: Any]]).map { items in
                Dictionary(items.compactMap { item in (item[kSecAttrAccount] as? String).map { ($0, item[kSecValueData] as? Data ?? Data()) } }) { $1 }
            }
        }
    }

    private func read<Value>(_ query: CFDictionary?, _ value: (CFTypeRef?) -> Value?) -> HandoverRead<Value> {
        guard let query else { return .refused }
        var item: CFTypeRef?
        switch copy(query, &item) {
        case errSecSuccess: return value(item).map { .found($0) } ?? .refused
        case errSecItemNotFound: return .nothing
        default: return .refused
        }
    }

    func remove(_ key: String?) -> Bool {
        query(key).map { [errSecSuccess, errSecItemNotFound].contains(SecItemDelete($0)) } ?? false
    }

    func eraseTrial() {
        for service in Self.trialServices {   // without a group: in every group of the app
            SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service] as CFDictionary)
        }
    }

    static let trialServices = ["eu.illegible.prosperios.passkey-trial", "eu.illegible.prosperios.passkey-trial.prefix"]
}
