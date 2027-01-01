import Foundation

/// #3586: the push that a sign-in waits: `{"mac_id", "kind": "signin", "id"}` beside `aps`. It says where to ask and what for, and nothing of it
/// is shown or believed: whether there is such a request, the Mac's own `list` says.
struct SignInPush: Equatable, Sendable, PasskeyPrivate {
    static let kind = "signin"

    /// The Mac's info-frame device id, as the phone keeps it in `serverDeviceId`.
    let macId: String
    /// Of the request.
    let id: String

    var sizes: KeyValuePairs<String, Int> { ["macId": macId.utf8.count] }

    /// nil: not one. The id is "si-" and 26 small letters or digits, as the Mac makes it and the relay takes it.
    init?(userInfo: [AnyHashable: Any]) {
        guard userInfo["kind"] as? String == Self.kind, let macId = userInfo["mac_id"] as? String, (1...128).contains(macId.utf8.count),
              let id = userInfo["id"] as? String, id.utf8.count == 29, id.hasPrefix("si-"),
              id.utf8.dropFirst(3).allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x7A).contains($0) }) else { return nil }
        (self.macId, self.id) = (macId, id)
    }
}
