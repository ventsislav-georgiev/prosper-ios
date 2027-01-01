import Foundation

// #3584: every text of a sign-in from the phone, as sections e and f of the plan (#3256) have them. Values only: nothing here is a view.

/// #3584: the names a card speaks of. The Mac and the agent can write anything into theirs, so each is cleaned here, in one place.
struct SignInNames: Equatable, Sendable, PasskeyPrivate {
    let mac, target, session: String
    var sizes: KeyValuePairs<String, Int> { ["mac": mac.count, "target": target.count, "session": session.count] }

    init(mac: String, target: String = "", session: String = "") {
        let mac = Self.plain(mac)
        (self.mac, self.target, self.session) = (mac.isEmpty ? "your Mac" : mac, Self.plain(target), Self.plain(session))
    }

    /// On one line, at most 64 characters with two marks each. What changes how a line reads goes, and no name ends its own quotes.
    static func plain(_ name: String) -> String {
        let line = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let kept = line.unicodeScalars.filter { ![.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) }
        return String(String.UnicodeScalarView(kept)).prefix(64).reduce(into: "") { out, letter in
            out += "\"\u{201C}\u{201D}\u{201E}\u{201F}\u{2033}".contains(letter) ? "'" : String(String.UnicodeScalarView(letter.unicodeScalars.prefix(3)))
        }
    }
}

/// #3584: what goes wrong on the phone's own side, so that the Mac has no word for it and SignInText has no key.
enum SignInTrouble: Sendable, CaseIterable {
    /// 8772 works, but its `ops` have no `signin_passkey`.
    case macTooOld
    case keyOnlySeen
    /// No answer in the time limit: first by itself again, then the person's turn.
    case tryingAgain, noAnswer
    /// The sheet was closed, or there is no passkey: iOS says the same for both.
    case noPasskeyAnswer
    /// No sign of the extension when the person is back.
    case extensionDidNotRun
    case notStored
}

/// #3584: one card. What it says and which buttons it has; SignInCardView draws it.
struct SignInCard: Equatable, Sendable, PasskeyPrivate {
    enum Action: Equatable, Sendable {
        case open, refuse(SignInRequest.Quiet), makeTarget, editTarget, stop, signIn, noPasskey, end, scanCode, openSettings, tryAgain
        /// Closes the card and sends nothing.
        case done
    }
    struct Choice: Equatable, Sendable {
        let word: String, spoken: String, action: Action
        init(_ word: String, _ action: Action, spoken: String? = nil) { (self.word, self.action, self.spoken) = (word, action, spoken ?? word) }
    }
    struct Line: Equatable, Sendable {
        let text: AttributedString
        /// Ends the line, on one clipped line of its own.
        var session: String?
        var string: String { String(text.characters) + (session.map { " " + $0 } ?? "") }
    }

    var title: String?
    /// On a line of its own, whole.
    var host: String?
    var lines: [Line] = []
    let choices: [Choice]
    /// Under the buttons.
    var note: String?

    var sizes: KeyValuePairs<String, Int> { ["lines": lines.count, "choices": choices.count] }

    /// Card 1. Only for a checked target of this phone. `asked`: by the Mac's clock, in seconds since 1970.
    static func ask(_ target: SignInTarget, _ names: SignInNames, asked: Int, now: Date = Date()) -> Self {
        let name = target.raw.name, host = target.startHost
        var lines = [Line(text: bold("Asked by an agent on ", names.mac, ", \(ago(asked, now)).") + AttributedString(names.session.isEmpty ? "" : " It calls its session"),
                          session: names.session.isEmpty ? nil : "\"\(names.session)\"."),
                     line("If you open it, the agent can read and click there as you, until you end it.")]
        if target.isConsole { lines.append(line("What it makes there, such as a key or a member, stays after you end it.")) }
        return Self(title: "Sign in to \(name)?", host: host, lines: lines, choices: [
            Choice("Open", .open, spoken: "Open \(name), \(host), for an agent on \(names.mac)"),
            Choice("Refuse", .refuse(.short), spoken: "Refuse the sign-in to \(name)"),
            Choice("Refuse, and Quiet for Today", .refuse(.day), spoken: "Refuse, and no sign-in questions from \(names.mac) today"),
        ])
    }

    static func noTarget(_ names: SignInNames) -> Self {
        Self(title: "Your iPhone has no target \"\(names.target)\"",
             lines: [line("An agent on \(names.mac) asks for it. Make it only if you told the agent this name.")],
             choices: [Choice("Make Target", .makeTarget), Choice("Refuse", .refuse(.short))])
    }

    static let waiting = Self(title: "The agent is on its way to the sign-in", lines: [line("Stay here. Your passkey is needed soon.")], choices: [Choice("Stop", .stop)])

    /// Card 2, the only one with Sign In. It takes the checked question alone: one for another host never becomes an ask.
    static func passkey(_ ask: PasskeyAsk, _ names: SignInNames) -> Self {
        Self(title: "Use your passkey for", host: ask.host, lines: [line("This signs in the page on \(names.mac) that the agent opened for \(names.target).")],
             choices: [Choice("Sign In", .signIn, spoken: "Sign in with your passkey for \(ask.host). Opens Safari."), Choice("Refuse", .refuse(.short))],
             note: "Safari opens for a moment, and iOS asks for Face ID.")
    }

    /// `hasEnd`: the phone knows which login it is.
    static func signedIn(_ names: SignInNames, hasEnd: Bool = true) -> Self {
        Self(title: "Signed in", lines: [line("\(names.target) on \(names.mac).")], choices: [Choice("Done", .done)] + (hasEnd ? [Choice("End Sign-in", .end)] : []))
    }

    // MARK: #3636, what the app itself has to say

    static func asking(_ names: SignInNames) -> Self { says("Asking \(names.mac) about the sign-in…") }

    /// A push of a Mac whose key no person has confirmed here. Which one it is nobody knows.
    static let unknownMac = says("This sign-in is from a Mac whose key you have not confirmed on this iPhone. Scan the code on that Mac first. Settings, General, Remote Terminal, Pair iPhone.",
                                 PairText.scans ? [Choice("Scan Code", .scanCode), Choice("Done", .done)] : [Choice("Done", .done)])

    static let inSafari = says("Use your passkey in Safari, then come back.", [Choice("Stop", .stop)])

    /// The phone has the target, and the rules have grown.
    static func targetRefused(_ refusal: SignInTarget.Refusal) -> Self {
        says(refusal == .never ? refusal.text : "Prosper does not take this target any more. Check its hosts.", [Choice("Edit", .editTarget), Choice("Refuse", .refuse(.short))])
    }

    static func targetsNotRead(_ failure: SignInTargetStore.Failure) -> Self {
        says("Your targets could not be read. Nothing in them was changed." + (failure == .damaged ? " In Prosper: Settings, Sign-ins, Targets." : ""),
             [Choice("Try Again", .tryAgain), Choice("Refuse", .refuse(.short))])
    }

    static func says(_ problem: SignInModel.Problem, _ names: SignInNames) -> Self {
        switch problem {
        case .text(let text): says(text, names)
        case .trouble(let trouble): says(trouble, names)
        case .way(let text): says(text, [Choice("Try Again", .tryAgain), Choice("Done", .done)])
        }
    }

    /// Before iOS 26.2 no button leads to the right page, so the way there stands on the card.
    static func extensionDidNotRun(_ names: SignInNames, canOpenSettings: Bool) -> Self {
        var card = says(.extensionDidNotRun, names)
        guard !canOpenSettings else { return card }
        card.lines.append(line(SignInsScreen.settingsPath))
        return card.with(card.choices.filter { $0.action != .openSettings })
    }

    /// The same words over other buttons.
    func with(_ choices: [Choice]) -> Self { Self(title: title, host: host, lines: lines, choices: choices, note: note) }

    /// After the person refused.
    static func refused(_ quiet: SignInRequest.Quiet, _ names: SignInNames) -> Self {
        says(quiet == .day ? "No sign-in questions from \(names.mac) until midnight." : "No sign-in questions from \(names.mac) for 15 minutes.")
    }

    /// How a sign-in stands, or why it does not go on. `host`: the one a question was for (PasskeyAsk.host(of:)).
    static func says(_ text: SignInText, _ names: SignInNames, host: String? = nil) -> Self {
        let mac = names.mac
        switch text {
        case .waiting, .onItsWay, .question: return waiting
        case .signedIn: return signedIn(names)
        case .sent: return says("\(mac) has the answer of your passkey. The page signs in now.", [Choice("Stop", .stop)])
        case .person: return says("The site wants one more step. Do it on \(mac) within 10 minutes.", [Choice("Stop", .stop)])
        case .refused: return says("This sign-in was refused.")
        case .timedOut: return says("Time is up. The agent can ask again.")
        case .noPasskey: return says("No passkey was used. Nothing was signed.")
        case .notASite: return says("The page asked for another site. Nothing was signed.")
        case .failed: return says("The sign-in did not work. \(mac) closed the page and kept nothing of it.")
        case .over: return says("No longer needed. This sign-in is over.")
        case .off: return says("\(mac) does not take sign-ins from this iPhone. On the Mac: Settings, General, Agent control, Sign in from iPhone.")
        case .otherKey: return says("\(mac) has a new key. Scan its code again.", [Choice("Scan Code", .scanCode), Choice("Done", .done)])
        case .otherDevice: return says("Another iPhone or iPad opened this one.")
        case .busy: return says("Another sign-in comes first. This one is next.")
        case .updateMac: return says("Update Prosper on \(mac).")
        case .targetNever: return says(SignInTarget.Refusal.never.text)
        case .targetRefused: return says("\(mac) did not take this target. Check its hosts.", [Choice("Edit", .editTarget), Choice("Done", .done)])
        case .answerRefused: return says("\(mac) did not take the answer of your passkey.")
        case .general: return says("\(mac) could not do this.", [Choice("Try Again", .tryAgain), Choice("Done", .done)])
        case .notInTarget:
            return Self(title: "The page asks for another site", host: host, lines: [line("It is not in \(names.target), so nothing was signed.")], choices: [Choice("Done", .done)])
        case .hostNotKnown: return Self(host: host, lines: [line("Prosper cannot use a passkey for this site yet.")], choices: [Choice("Done", .done)])
        case .questionDoesNotFit: return says("\(mac) sent a question that does not fit. Nothing was signed.")
        case .answerDoesNotFit: return says("The answer does not fit the question. It was not sent.", [Choice("Try Again", .tryAgain), Choice("Refuse", .refuse(.short))])
        case .endFailed: return says(notClosed(mac), [Choice("Try Again", .end), Choice("Done", .done)])
        }
    }

    static func says(_ trouble: SignInTrouble, _ names: SignInNames) -> Self {
        let mac = names.mac
        switch trouble {
        case .macTooOld: return says("Prosper on \(mac) is too old for sign-ins. Everything else works. Update Prosper on the Mac.")
        case .keyOnlySeen: return says("Scan the code on \(mac) first. Settings, Remote Terminal, Pair iPhone.", [Choice("Scan Code", .scanCode), Choice("Done", .done)])
        case .tryingAgain: return says("\(mac) did not answer. Trying again.")
        case .noAnswer: return says("\(mac) did not answer.", [Choice("Try Again", .tryAgain), Choice("Done", .done)])
        case .noPasskeyAnswer:
            return says("No answer from your passkey.", [Choice("Try Again", .tryAgain), Choice("I Have No Passkey Here", .noPasskey), Choice("Refuse", .refuse(.short))])
        case .extensionDidNotRun:
            return says("The extension did not run. Allow it for accounts.google.com, and make Safari the default browser. In a Private tab it needs its own permission.",
                        [Choice("Open Settings", .openSettings), Choice("Try Again", .tryAgain), Choice("Refuse", .refuse(.short))])
        case .notStored: return says("iPhone could not store the question. Nothing was opened.")
        }
    }

    /// A login that `end` could not close. Its row stays.
    static func notClosed(_ mac: String) -> String { "\(mac) could not close it. It has no way to the network. Try again." }

    /// After "Forget this Mac's key" or removing the Mac, when it was not reached.
    static func mayStillList(_ names: SignInNames) -> String { "\(names.mac) may still list this iPhone. Turn it off there." }

    private static func says(_ text: String, _ choices: [Choice] = [Choice("Done", .done)]) -> Self { Self(lines: [line(text)], choices: choices) }
    /// Verbatim: a name is never read as Markdown.
    private static func line(_ text: String) -> Line { Line(text: AttributedString(text)) }
    private static func bold(_ before: String, _ name: String, _ after: String) -> AttributedString {
        var name = AttributedString(name)
        name.inlinePresentationIntent = .stronglyEmphasized
        return AttributedString(before) + name + AttributedString(after)
    }

    /// A Mac whose clock is ahead asked "just now".
    private static func ago(_ asked: Int, _ now: Date) -> String {
        let date = Date(timeIntervalSince1970: Double(asked))
        guard now.timeIntervalSince(date) >= 60 else { return "just now" }
        let words = RelativeDateTimeFormatter()
        (words.locale, words.unitsStyle) = (Locale(identifier: "en_US"), .full)
        return words.localizedString(for: date, relativeTo: now)
    }
}

extension SignInTarget {
    /// Checked in the initializer, so it is always there.
    var startHost: String { Self.host(ofStart: raw.start) ?? "" }

    static func host(ofStart start: String) -> String? {
        URL(string: start, encodingInvalidCharacters: false)?.host(percentEncoded: true)?.lowercased()
    }
}

extension SignInTarget.Refusal {
    /// Under the form of a target.
    var text: String {
        switch self {
        case .name: "A name has 1 to 64 letters or digits, and can have . _ and - too. No spaces."
        case .start: "Copy an address that starts with https:// and has no password in it."
        case .startHost: "The start address is on none of the sites."
        case .noSites: "A target needs a site."
        case .tooManyHosts: "A target can have 40 hosts at most."
        case .host: "Write a host like shop.example: small letters, no https://, no port and no *."
        case .never: "Prosper never lets an agent into this site: it guards your account or your passwords."
        }
    }
}
