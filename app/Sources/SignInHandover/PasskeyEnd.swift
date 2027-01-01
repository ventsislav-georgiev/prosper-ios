import Foundation

// #3582: out of PasskeyAsk.swift, unchanged, as the Safari extension needs both.

/// #3581: a value of a sign-in. Whatever writes it out (a text, a debugger, `dump`) sees sizes, never what it holds.
protocol PasskeyPrivate: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var sizes: KeyValuePairs<String, Int> { get }
}

extension PasskeyPrivate {
    var description: String { "\(Self.self)(" + sizes.map { "\($0.key): \($0.value)" }.joined(separator: ", ") + ")" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: sizes.map { (label: $0.key, value: $0.value as Any) }, displayStyle: .struct) }
}

/// #3581: how long a question may stay open here. By the clock that runs on while the phone sleeps and that nobody can set. Make it
/// once, when a `q` is new, and keep it: the Mac sends the same question again with every `wait`.
struct PasskeyEnd: Equatable, Codable, Sendable {
    static let longest = 180.0

    let arrived, ends: ContinuousClock.Instant

    /// `until`: the Mac's end, in seconds since 1970. It only makes the end sooner. One that is already past is not believed: then one
    /// of the two clocks is wrong, and the Mac says `gone` when it is over.
    init(until: Int?, arrived: ContinuousClock.Instant = .now, date: Date = Date()) {
        let left = until.map { Double($0) - date.timeIntervalSince1970 } ?? Self.longest
        self.arrived = arrived
        ends = arrived + .seconds(left > 0 ? min(left, Self.longest) : Self.longest)
    }

    /// nil: over. Also when `now` is before the arrival: the phone was restarted, and its clock began anew.
    func secondsLeft(at now: ContinuousClock.Instant = .now) -> Double? {
        now >= arrived && now < ends ? (ends - now) / .seconds(1) : nil
    }
}
