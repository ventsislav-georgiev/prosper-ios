import UIKit

// #3582: the app's side of the handover to Safari's extension. The extension does not build this file.

/// #3582: what the extension left.
enum HandoverGiven {
    /// It took the question and has no answer yet.
    case ran
    /// The sheet was closed, or there is no passkey: iOS says the same for both. The place for the answer is still free.
    case noAnswer
    /// Not checked: that is for PasskeyAnswer.
    case answer(q: String, PasskeyAnswer.Raw)
}

extension HandoverStore {
    /// In place of whatever is there. `mac`: its name, for the panel. False: nothing was stored, so do not open Safari.
    func write(_ ask: PasskeyAsk, end: HandoverEnd, mac: String) -> Bool {
        write(HandoverItem(q: ask.q, host: ask.host, end: end, question: .init(
            rpId: ask.rpId, challenge: PasskeyAsk.text(ask.challenge), keyIds: ask.keyIds.map(PasskeyAsk.text), mac: Self.line(mac))))
    }

    /// `.nothing`: no sign of the extension, or the question is over.
    func read() -> HandoverRead<HandoverGiven> {
        let items: [String: HandoverItem]
        switch live() {
        case .refused: return .refused
        case .nothing: return .nothing
        case .found(let found): items = found
        }
        guard let q = items[Self.question]?.q else { return .nothing }
        if let answer = items[Self.key(.answer, q)]?.answer {
            func bytes(_ key: String) -> Data { PasskeyAsk.bytes(answer[key]) ?? Data() }   // PasskeyAnswer refuses an empty one
            return .found(.answer(q: q, .init(keyId: bytes("keyId"), clientDataJSON: bytes("clientDataJSON"),
                                              authenticatorData: bytes("authenticatorData"), signature: bytes("signature"), userHandle: bytes("userHandle"))))
        }
        if items[Self.key(.failed, q)] != nil { return .found(.noAnswer) }
        return items[Self.key(.ran, q)] == nil ? .nothing : .found(.ran)
    }

    /// The Mac has the answer: the panel in Safari may say so. After `erase`.
    func sent(_ ask: PasskeyAsk, end: HandoverEnd) {
        _ = add(Self.key(.sent, ask.q), HandoverItem(q: ask.q, host: ask.host, end: end))
    }

    /// Once, at the start of the app. What is over goes now and at every return; what the trial left goes now.
    @MainActor func start() {
        box.eraseTrial()
        _ = live()
        nonisolated(unsafe) let store = self   // used on the main queue alone
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in _ = store.live() }
    }

    /// A name that the Mac wrote, as one short line: no breaks, no signs that turn the direction of the text.
    private static func line(_ name: String) -> String {
        let plain = String(String.UnicodeScalarView(name.unicodeScalars.map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned: " "
            default: scalar
            }
        }))
        return String(plain.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(40))
    }
}
