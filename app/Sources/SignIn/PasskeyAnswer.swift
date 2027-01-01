import CryptoKit
import Foundation

// #3581: the rules of the Mac's ProsperWebBlock/PasskeyAnswer.swift at f429e7581. Here they run before the answer leaves the phone, and
// the Mac runs them again. Added: the end of the question, and a user handle of no bytes counts as none (the Mac's frame does that).

/// #3581: what Safari gave for one question, checked against it: the only thing that may go to the Mac. The initializer is the only way
/// to one. Pure.
///
/// The signature itself is not checked: that takes the public key, which only the site has. The site checks it.
struct PasskeyAnswer: Sendable, PasskeyPrivate {
    enum Refusal: String, Error, Sendable, CaseIterable {
        case keyIdSize, keyIdNotAsked
        case clientDataSize
        /// Not UTF-8, not JSON, not an object.
        case clientDataShape
        case clientDataDoubleKey
        case type, challenge, origin, crossOrigin, topOrigin
        case authenticatorDataSize, rpIdHash
        case personNotPresent, personNotVerified, syncedButNotSyncable
        /// The flags say that more data follows, and none does.
        case moreDataFlags
        case signature, userHandle
        /// The question is over. Only the phone says this.
        case late
    }

    /// What came from the extension, not checked.
    struct Raw: Equatable, Codable, Sendable, PasskeyPrivate {
        var keyId, clientDataJSON, authenticatorData, signature: Data, userHandle: Data?

        var sizes: KeyValuePairs<String, Int> {
            ["keyId": keyId.count, "clientDataJSON": clientDataJSON.count, "authenticatorData": authenticatorData.count,
             "signature": signature.count, "userHandle": userHandle?.count ?? 0]
        }
    }

    static let maxClientData = 4 * 1024, authenticatorDataSize = 37, signatureSizes = 8...72, userHandleSizes = 1...64

    /// The bytes as iOS gave them: the site's check of the signature needs exactly these.
    let raw: Raw
    private let ask: PasskeyAsk

    /// Of the question it was checked with.
    var q: String { ask.q }
    var sizes: KeyValuePairs<String, Int> { raw.sizes }

    /// One that was made in time may be sent again later: the Mac says whether it still counts.
    init(_ raw: Raw, for ask: PasskeyAsk, at now: ContinuousClock.Instant = .now) throws(Refusal) {
        guard ask.end.secondsLeft(at: now) != nil else { throw .late }
        var raw = raw
        if raw.userHandle?.isEmpty == true { raw.userHandle = nil }
        guard PasskeyAsk.keyIdSizes.contains(raw.keyId.count) else { throw .keyIdSize }
        guard ask.keyIds.isEmpty || ask.keyIds.contains(raw.keyId) else { throw .keyIdNotAsked }
        try Self.checkClientData(raw.clientDataJSON, for: ask)
        try Self.checkAuthenticatorData([UInt8](raw.authenticatorData), for: ask)
        // ES256 in DER: a sequence (0x30) whose length, one byte at these sizes, is all the rest.
        let signature = [UInt8](raw.signature)
        guard Self.signatureSizes.contains(signature.count), signature[0] == 0x30, Int(signature[1]) == signature.count - 2 else {
            throw .signature
        }
        if let userHandle = raw.userHandle, !Self.userHandleSizes.contains(userHandle.count) { throw .userHandle }
        (self.raw, self.ask) = (raw, ask)
    }

    /// The same question: true only for the one this answer was checked with.
    func answers(_ ask: PasskeyAsk) -> Bool { self.ask == ask }

    /// By its fields, not by its bytes: iOS writes it and may add fields or change their order.
    private static func checkClientData(_ data: Data, for ask: PasskeyAsk) throws(Refusal) {
        guard data.count <= maxClientData else { throw .clientDataSize }
        // A NUL is never JSON, but in UTF-16, which JSONSerialization would read as well.
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil,
              let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw .clientDataShape }
        guard members(of: data) == fields.count else { throw .clientDataDoubleKey }
        guard fields["type"] as? String == "webauthn.get" else { throw .type }
        guard PasskeyAsk.bytes(fields["challenge"]) == ask.challenge else { throw .challenge }
        guard let origin = fields["origin"] as? String, origin == "https://" + ask.host else { throw .origin }
        if let sent = fields["crossOrigin"] {
            guard PasskeyAsk.bool(sent) == false else { throw .crossOrigin }
        }
        if let sent = fields["topOrigin"] {
            guard sent as? String == origin else { throw .topOrigin }
        }
    }

    /// How many members the outer object has as it is written. JSONSerialization keeps one of two members with the same key and
    /// says nothing; then this is more than it returns, also when one key is written with \u escapes. The text is known to be
    /// valid JSON, so outside of texts each colon at the first level is one member.
    private static func members(of json: Data) -> Int {
        var depth = 0, count = 0, inText = false, isEscaped = false
        for byte in json {
            if inText {
                if isEscaped { isEscaped = false }
                else if byte == UInt8(ascii: "\\") { isEscaped = true }
                else if byte == UInt8(ascii: "\"") { inText = false }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""): inText = true
            case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
            case UInt8(ascii: ":") where depth == 1: count += 1
            default: break
            }
        }
        return count
    }

    /// SHA-256 of the rpId (32 bytes), flags (1), counter (4). Any counter is right: a synced key always says 0. Exactly these
    /// bytes: more would be extensions, and we ask for none. The two reserved flags (0x02, 0x20) mean nothing yet and are let be.
    private static func checkAuthenticatorData(_ bytes: [UInt8], for ask: PasskeyAsk) throws(Refusal) {
        guard bytes.count == authenticatorDataSize else { throw .authenticatorDataSize }
        guard bytes.prefix(32).elementsEqual(SHA256.hash(data: Data(ask.rpId.utf8))) else { throw .rpIdHash }
        let flags = bytes[32]
        guard flags & 0x01 != 0 else { throw .personNotPresent }
        guard flags & 0x04 != 0 else { throw .personNotVerified }
        guard flags & 0x10 == 0 || flags & 0x08 != 0 else { throw .syncedButNotSyncable }
        guard flags & 0xC0 == 0 else { throw .moreDataFlags }
    }
}
