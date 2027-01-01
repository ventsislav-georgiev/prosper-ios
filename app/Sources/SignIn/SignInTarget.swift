import Foundation

// #3581: the rules of the Mac's ProsperWebBlock/WebSignInTarget.swift at f429e7581. The Mac checks again and has the last word.

/// #3581: a target of this phone, every part checked. The initializer is the only way to one, so nothing is opened, and no question
/// passes, for a host that did not pass here. Pure.
struct SignInTarget: Equatable, Sendable, PasskeyPrivate {
    /// As the person wrote it and as it is kept and sent; nothing of it is good yet.
    struct Raw: Equatable, Codable, Sendable, PasskeyPrivate {
        var name: String, start: String, sites: [String], signin: [String], parts: [String], strict = true

        var sizes: KeyValuePairs<String, Int> { ["sites": sites.count, "signin": signin.count, "parts": parts.count] }
    }

    /// Fixed words, the same as the Mac's `why`: none of them holds a part of the target.
    enum Refusal: String, Error, Sendable, CaseIterable {
        /// Badly written, or not the one the agent asked for.
        case name
        /// Over 2 KB, not https, another port, a user or password in it, or no address.
        case start
        /// The start address is on no site of the target.
        case startHost
        case noSites, tooManyHosts
        /// Not a DNS name in lower case as PasskeyAsk wants it: an IP address, a port, a "*", a dot at the end.
        case host
        /// A site of SignInNever.
        case never
    }

    static let maxStart = 2048, maxHosts = 40

    let raw: Raw
    /// Where a passkey question may come from.
    let asking: Set<String>
    /// A site is a cloud console: the card warns.
    let isConsole: Bool

    var sizes: KeyValuePairs<String, Int> { raw.sizes }

    /// `asked`: the name the agent asked for; while the person makes the target, its own.
    init(_ raw: Raw, for asked: String) throws(Refusal) {
        guard Self.isName(raw.name), raw.name == asked else { throw .name }
        guard !raw.sites.isEmpty else { throw .noSites }
        guard raw.sites.count + raw.signin.count + raw.parts.count <= Self.maxHosts else { throw .tooManyHosts }
        for host in raw.sites + raw.signin + raw.parts where PasskeyAsk.name(host) != host { throw .host }
        guard raw.sites.allSatisfy({ SignInNever.reason($0) == nil }) else { throw .never }
        guard raw.start.utf8.count <= Self.maxStart, raw.start.utf8.allSatisfy({ (0x21...0x7E).contains($0) }),
              let start = URL(string: raw.start, encodingInvalidCharacters: false), Self.isHTTPS(start) else { throw .start }
        guard let host = start.host(percentEncoded: true)?.lowercased(), raw.sites.contains(host) else { throw .startHost }
        (self.raw, asking) = (raw, Set(raw.sites + raw.signin))
        isConsole = raw.sites.contains(where: SignInNever.isConsole)
    }

    /// 1 to 64 of A-Z a-z 0-9 _ . -
    static func isName(_ text: String) -> Bool {
        (1...64).contains(text.utf8.count) && text.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: "-"): true
            default: false
            }
        }
    }

    /// https on its usual port, to a host name, with no user or password.
    private static func isHTTPS(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && (url.port ?? 443) == 443 && PasskeyAsk.isInternet(url)
    }
}
