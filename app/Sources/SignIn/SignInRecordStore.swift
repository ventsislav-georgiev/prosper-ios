import Foundation

/// #3586: one item of the keychain that is written over in one step. A seam, because an unsigned test build has no keychain groups.
protocol SignInRecordBox {
    func read(_ key: String) -> HandoverRead<Data>
    /// In place of what is there, and what is there stays when it fails.
    func replace(_ key: String, _ data: Data) -> Bool
    func remove(_ key: String?) -> Bool
}

extension KeychainBox: SignInRecordBox {}

/// #3586: the app's own record of the sign-in under way: one item in its own keychain group, on this device only, when it is unlocked.
struct SignInRecordStore: SignInRecords {
    static let key = "record"
    var box: any SignInRecordBox = KeychainBox.own

    func write(_ record: SignInRecord) -> Bool { (try? JSONEncoder().encode(record)).map { box.replace(Self.key, $0) } ?? false }

    func read() -> SignInRead<SignInRecord> {
        switch box.read(Self.key) {
        case .refused: return .refused
        case .nothing: return .nothing
        case .found(let data):
            if let record = try? JSONDecoder().decode(SignInRecord.self, from: data) { return .found(record) }
            erase()   // of another version: it has no end that anybody could read
            return .nothing
        }
    }

    func erase() { _ = box.remove(Self.key) }
}
