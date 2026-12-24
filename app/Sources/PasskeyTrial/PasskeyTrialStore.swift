import Foundation
import Security

/// #2951: what the app and its Safari extension (ProsperSafari) share: the question, the answers
/// and the keychain items they travel in. Only those two targets build this file.

enum TrialPlace: String, Codable, CaseIterable {
    case safari, inApp, signIn
    var name: String {
        switch self {
        case .safari: "Safari"
        case .inApp: "In-app page"
        case .signIn: "Sign-in sheet"
        }
    }
}

struct TrialQuestion: Codable, Equatable {
    static let rpId = "webauthn.io"
    static let origin = "https://webauthn.io"
    var id = UUID().uuidString
    var challenge: String   // base64url, 32 random bytes
    var rpId = TrialQuestion.rpId
    var place: TrialPlace
    var time: Date
}

/// One answer or error, as the extension sent it. The handler adds the place, the iOS version and the time.
struct TrialResult: Codable, Equatable {
    var fields: [String: String]
    var place: TrialPlace
    var system: String
    var time: Date
    subscript(_ key: String) -> String { fields[key] ?? "" }
    var isSignature: Bool { self["op"] == "get" }
    var error: String? { self["errorName"].isEmpty ? nil : self["errorName"] }
}

/// The items. A seam, because an unsigned test build has no shared keychain group.
protocol TrialBox {
    /// Never replaces: `errSecDuplicateItem` when the key is taken.
    func add(_ key: String, _ data: Data) -> OSStatus
    func set(_ key: String, _ data: Data) -> OSStatus
    func read(_ key: String) -> Data?
    func clear() -> OSStatus
}

/// Keychain items in one access group, on this device only and never synced.
struct KeychainBox: TrialBox {
    let suffix: String
    /// The app and the extension, nobody else: not the App Group, which the keyboards have too.
    static let shared = KeychainBox(suffix: "eu.illegible.prosperios.passkey-trial")
    /// The app's own group, which the extension has no access to.
    static let own = KeychainBox(suffix: "eu.illegible.prosperios")

    private static let service = "eu.illegible.prosperios.passkey-trial"

    /// The team prefix ("ABCDE12345."), read off an item saved without a group: iOS puts it in the first
    /// group of the entitlements and names that group in full. So no team id stands in this public repo.
    private static let prefix: String? = {
        let probe: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service + ".prefix",
            kSecAttrAccount as String: "probe",
        ]
        var add = probe
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
        var query = probe
        query[kSecReturnAttributes as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let group = (item as? [String: Any])?[kSecAttrAccessGroup as String] as? String,
              let dot = group.firstIndex(of: ".") else { return nil }
        return String(group[...dot])
    }()

    private func query(_ key: String?) -> [String: Any]? {
        guard let prefix = Self.prefix else { return nil }
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccessGroup as String: prefix + suffix,
        ]
        if let key { q[kSecAttrAccount as String] = key }
        return q
    }

    func add(_ key: String, _ data: Data) -> OSStatus {
        guard var q = query(key) else { return errSecMissingEntitlement }
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil)
    }

    func set(_ key: String, _ data: Data) -> OSStatus {
        guard let q = query(key) else { return errSecMissingEntitlement }
        let status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        return status == errSecItemNotFound ? add(key, data) : status
    }

    func read(_ key: String) -> Data? {
        guard var q = query(key) else { return nil }
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess ? item as? Data : nil
    }

    func clear() -> OSStatus {
        guard let q = query(nil) else { return errSecMissingEntitlement }
        let status = SecItemDelete(q as CFDictionary)
        return status == errSecItemNotFound ? errSecSuccess : status
    }
}

/// The items' names. The app writes the question; the extension only adds, each item under the question's
/// id, so a late answer to an older question can never touch the new one.
extension TrialBox {
    private func decode<T: Decodable>(_ key: String) -> T? {
        read(key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    var question: TrialQuestion? { decode("question") }

    /// Drops everything of the question before it.
    func ask(_ question: TrialQuestion) -> OSStatus {
        let status = clear()
        guard status == errSecSuccess else { return status }
        guard let data = try? JSONEncoder().encode(question) else { return errSecParam }
        return add("question", data)
    }

    /// When the content script first asked for this question.
    func contact(_ id: String) -> Date? { decode("contact-\(id)") }
    func saveContact(_ id: String, _ time: Date) {
        if let data = try? JSONEncoder().encode(time) { _ = add("contact-\(id)", data) }
    }

    func results(_ id: String) -> [TrialResult] {
        (0..<TrialHandler.maxResults).compactMap { decode("result-\(id)-\($0)") }
    }
    /// The first free place; false when all are taken. `add` refuses a taken one, so two at once both land.
    func saveResult(_ id: String, _ result: TrialResult) -> Bool {
        guard let data = try? JSONEncoder().encode(result) else { return false }
        for n in 0..<TrialHandler.maxResults {
            let status = add("result-\(id)-\(n)", data)
            if status != errSecDuplicateItem { return status == errSecSuccess }
        }
        return false
    }
}

/// The extension's side: two kinds of message, fixed keys, only for an open question. Anything else gets
/// an empty reply and changes nothing.
struct TrialHandler {
    static let maxResults = 8
    static let maxBytes = 64 * 1024
    static let maxAge: TimeInterval = 5 * 60
    static let resultKeys: Set = ["kind", "id", "op", "world", "errorName", "errorMessage", "type", "credentialId",
                                  "clientDataJSON", "authenticatorData", "signature", "userHandle", "publicKey"]

    let box: TrialBox
    var now = Date()

    func reply(to message: Any?) -> [String: Any] {
        guard let m = message as? [String: String],
              m.reduce(0, { $0 + $1.key.utf8.count + $1.value.utf8.count }) <= Self.maxBytes,
              let q = box.question, (0..<Self.maxAge).contains(now.timeIntervalSince(q.time)) else { return [:] }
        switch m["kind"] {
        case "ask" where m.count == 1:
            box.saveContact(q.id, now)
            return ["question": ["id": q.id, "challenge": q.challenge, "rpId": q.rpId]]
        case "result":
            guard Set(m.keys) == Self.resultKeys, m["id"] == q.id,
                  ["create isolated", "get isolated", "get main"].contains("\(m["op"]!) \(m["world"]!)") else { return [:] }
            let v = ProcessInfo.processInfo.operatingSystemVersion
            return ["saved": box.saveResult(q.id, TrialResult(
                fields: m, place: q.place, system: "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)", time: now))]
        default:
            return [:]
        }
    }
}
