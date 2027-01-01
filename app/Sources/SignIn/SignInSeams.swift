import Foundation

// #3583: what the course of a sign-in (SignInFlow) needs of the world. Small protocols, so that it runs in a test against a made-up Mac,
// a made-up keychain and a made-up clock.

/// #3583: the way to the Macs.
@MainActor protocol SignInMacs {
    /// A new connection to 8772 of the Mac with this key, checked, and with `SignInWire.op` in its 0x18. It throws when there is none
    /// now: then it is tried again. A SignInRefusal (`off` with `other_key`, `version`) is for good: the sign-in ends with its text.
    func connect(to key: String) async throws -> any SignInLink
}

/// #3583: one connection.
@MainActor protocol SignInLink: AnyObject {
    /// `.confirmed`: this very connection showed that hash, and the person's yes to it stands at this moment. Read anew each time.
    var key: SignInMacKey { get }
    /// One request, its reply. Throws when the connection is lost, after `request.limit`, and at once after `close`.
    func send(_ request: SignInRequest) async throws -> (type: UInt8, payload: Data)
    func close()
}

// #3586: the real parts of #3582 in place of the seams' own types.
typealias SignInRead = HandoverRead
typealias SignInHanded = HandoverGiven
typealias SignInEnd = HandoverEnd
extension HandoverStore: SignInHandover {}

/// #3583: the one item that the app shares with Safari's extension.
@MainActor protocol SignInHandover {
    /// In place of whatever is there, an old answer too. `mac`: the name for the panel. False: nothing was stored.
    func write(_ ask: PasskeyAsk, end: SignInEnd, mac: String) -> Bool
    /// `.nothing`: no sign of the extension.
    func read() -> SignInRead<SignInHanded>
    /// The question and the answer. When it fails it is done again at the next start or return of the app.
    func erase()
    /// The Mac has the answer. After `erase`; the next one takes this mark away as well.
    func sent(_ ask: PasskeyAsk, end: SignInEnd)
}

/// #3583: the app's own record, in its own keychain group. One that cannot be decoded is `.nothing`.
@MainActor protocol SignInRecords {
    func write(_ record: SignInRecord) -> Bool
    func read() -> SignInRead<SignInRecord>
    func erase()
}

/// #3583: what the app must still know when iOS has ended it while the person was in Safari.
struct SignInRecord: Equatable, Codable, Sendable, PasskeyPrivate {
    /// The hash of the Mac's key: the answer goes to no other.
    let mac: String
    let macName: String, id: String
    let target: SignInTarget.Raw
    let sent: PasskeyAsk.Sent
    let end: SignInEnd
    /// It has passed every check, and the Mac has not said yes to it.
    var answer: PasskeyAnswer.Raw?

    var sizes: KeyValuePairs<String, Int> { ["answer": answer == nil ? 0 : 1] }
}
