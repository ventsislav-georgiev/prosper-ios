import GameController
import UIKit

/// The shift key: a tap uppercases the next letter only, a quick second tap locks caps,
/// and a tap on either lit state turns it off. Pure, so the timing rules are testable.
/// The shortcut bar's sticky ctrl, alt and shift run on it too: once is spent by the
/// next key that takes it (`typedLetter`), locked stays.
struct ShiftState: Equatable {
    enum Mode: Equatable { case off, once, locked }
    static let doubleTapWindow: TimeInterval = 0.3
    private(set) var mode: Mode = .off
    /// The one-shot is auto-capitalization's (`autoShift`), not the user's tap.
    private(set) var auto = false
    private var lastTap: TimeInterval = -.greatestFiniteMagnitude

    var uppercase: Bool { mode != .off }

    /// `locks` false: a quick second tap turns it off like a slow one (Enable Caps Lock off).
    mutating func tap(at time: TimeInterval, locks: Bool = true) {
        auto = false
        switch mode {
        case .off: mode = .once
        case .once: mode = locks && time - lastTap <= Self.doubleTapWindow ? .locked : .off
        case .locked: mode = .off
        }
        lastTap = time
    }

    /// A letter went out: a one-shot shift is spent, caps lock stays.
    mutating func typedLetter() { if mode == .once { mode = .off; auto = false } }

    /// Auto-capitalization (the keyboard extension only): one-shot on at a sentence start,
    /// off elsewhere. Caps lock is the user's and stays.
    ///
    /// ponytail: off also clears a one-shot the user tapped, so shift then a digit then
    /// a letter types it lowercase. Track who set it if that ever matters.
    mutating func autoShift(_ on: Bool) { if mode != .locked { mode = on ? .once : .off; auto = on } }
}

/// The Keyboard section of the app's Settings: Apple's Settings › General › Keyboard
/// switches, for the features this keyboard has. iOS tells a custom keyboard none of its
/// own. The app writes them to the App Group's defaults (`store`); the extensions read
/// them each time they appear, the app's keyboard each time it rises.
struct KeyboardSettings: Equatable {
    static let suiteName = "group.eu.illegible.prosperios"
    /// The shared defaults, nil if unavailable. Settable for tests.
    static var store: () -> UserDefaults? = { UserDefaults(suiteName: suiteName) }

    enum Key {
        static let autoCapitalization = "keyboard.autoCapitalization"
        static let autoCorrection = "keyboard.autoCorrection"
        static let capsLock = "keyboard.capsLock"
        static let predictiveText = "keyboard.predictiveText"
        static let characterPreview = "keyboard.characterPreview"
        static let bottomOrder = "keyboard.bottomOrder"
        static let bottomHidden = "keyboard.bottomHidden"
        static let keySize = "keyboard.keySize"
        static let saveCopies = "keyboard.saveCopies"
        static let languages = "keyboard.languages"
        static let numbers = "keyboard.numbers"
        static let numpadHidesToolbar = "keyboard.numpadHidesToolbar"
        static let numpadSlides = "keyboard.numpadSlides"
        static let toolbarRows = "keyboard.toolbarRows"
        static let theme = "keyboard.theme"
        static let toolbarTheme = "keyboard.toolbarTheme"
        static let accent = "keyboard.accent"
        static let cleansDictation = "keyboard.cleansDictation"
    }

    /// Shift on at a sentence start (`TerminalKeyboard.autoCapitalize`). Off by default.
    var autoCapitalization = false
    /// A separator replaces a misspelled word (`Suggestions.correction`).
    var autoCorrection = true
    /// A quick second shift tap locks caps (`ShiftState.tap`).
    var capsLock = true
    /// The bar's words; Paste and AutoFill stay (`Suggestions.state`).
    var predictiveText = true
    /// The bubble over a pressed key; a hold's symbol still shows (`refreshPressed`).
    var characterPreview = true
    /// The clipboard history keeps a clip copied elsewhere unasked (`SuggestionBar.saveCopy`,
    /// #601). On by default; unless iOS allows Prosper to paste, each save asks first. Read
    /// as `object(forKey:) as? Bool` (`init`): a key never written is on.
    var saveCopies = true
    /// The keys beside space, space itself as " ", in the bottom row's order (`bottomRow`).
    var bottomOrder = KeyboardSettings.bottomKeys
    /// Those of them that don't show; space always does, and takes their room (`place`).
    var bottomHidden = "?"   // #1608: a hold on "." instead; a stored value, even "", wins (`init`)
    static let bottomKeys = ".,/ ?" + String(emojiKey)
    /// The emoji key's stand-in in `bottomOrder` and `bottomHidden` (#515). An order or a
    /// hidden set stored before it existed lacks it, so it shows, last before return (`order`).
    static let emojiKey: Character = "😀"
    /// The Prosper keyboard's languages (#624), stored as `Layout` raw values joined by ","
    /// (`AppStorage` has no arrays). English only by default, so nobody's keys change until
    /// they turn another on; never empty, in `Layout.allCases` order. With two or more, the
    /// toggle's menu switches them (`TerminalKeyboard.languages`).
    var languages: [TerminalKeyboard.Layout] = [.english]
    static func languages(_ stored: String?) -> [TerminalKeyboard.Layout] {
        let picked = Set((stored ?? "").split(separator: ",").compactMap { TerminalKeyboard.Layout(rawValue: String($0)) })
        let all = TerminalKeyboard.Layout.allCases.filter(picked.contains)
        return all.isEmpty ? [.english] : all
    }
    /// The Prosper keyboard's digits (#625): a row over the letters (`row`, as before), or a
    /// 123 key at the bottom row's left that swaps the letters for a numpad (`key`), the four
    /// rows taller in the five's height (#1501, `metrics(rows:)`). Same keys height either way.
    var numbers = Numbers.row
    enum Numbers: String, CaseIterable { case row, key }
    /// The extension's toolbar rows (#694), with Row or Key alike since #1501: Two adds a bar row
    /// (`TerminalKeyboard.toolbarRowHeight`), One doesn't. One by default since #1501; a stored Two stays.
    var toolbarRows = ToolbarRows.one
    enum ToolbarRows: String, CaseIterable { case one, two }
    /// The numpad takes the bar's height too while it shows (#625): 123's, or the menu's (#650).
    var numpadHidesToolbar = false
    /// Whether the numpad slides in (#1827); off swaps it at once.
    var numpadSlides = true
    /// Clean Up Dictation (#612): at Done, the on-device model tidies what was dictated
    /// (`SuggestionBar.cleanUp`). Off by default; iOS 26, Full Access.
    var cleansDictation = false
    /// Portrait rows' height and gap (`TerminalKeyboard.metrics`, #583); landscape keeps its own.
    var keySize = KeySize.normal
    enum KeySize: String, CaseIterable {
        case normal, medium, large, extraLarge
        /// The picker's label (#1610): `rawValue.capitalized` would read "Extralarge".
        var title: String { self == .extraLarge ? "Extra Large" : rawValue.capitalized }
        static var tallest: KeySize { allCases.max(by: { $0.row.height < $1.row.height })! }
        /// Row height and gap. Every key grows taller only: space keeps its width (`place`).
        var row: (height: CGFloat, gap: CGFloat) {
            switch self {
            case .normal: return (TerminalKeyboard.rowHeight, TerminalKeyboard.rowGap)
            case .medium: return (42, 15)
            case .large: return (44, 16)
            case .extraLarge: return (48, 17)   // #1610
            }
        }
    }

    /// The keyboards' look (#626): every view they draw reads it (`TerminalKeyboard.Style`).
    /// The Keys theme since #642: the keys, the menu and the panels.
    var theme = Theme.dark
    /// The toolbar's caps, its toggle and lit modifiers (#642); nil is Match keys, and so is
    /// a stored value no theme has.
    var toolbarTheme: Theme?
    /// #626's three, then the Mac app's (#642), which bring their own accent (`mac`).
    enum Theme: String, CaseIterable {
        case dark, light, black, neon, amber, blossom, contrastDark = "contrast-dark", contrastLight = "contrast-light",
             crimson, daylight, ember, emerald, fern, gold, graphite, indigo, lavender, lime, mint, rose,
             silver, solar, teal, royal
        /// The one place a stored value becomes a theme: Violet, gone, is Royal Purple.
        init?(rawValue: String) {
            guard let t = Self.allCases.first(where: { $0.rawValue == (rawValue == "violet" ? "royal" : rawValue) }) else { return nil }
            self = t
        }
        var title: String {
            switch self {
            case .dark: return "Dark"
            case .light: return "Light"
            case .black: return "True Black"
            default: return Self.mac[self]!.title
            }
        }
        /// One of the Mac app's, its own accent and the neon look (`Style.Palette.neon`).
        var isMac: Bool { Self.mac[self] != nil }
        /// Copied from the Mac app's extensions/theme-*/theme.json (theme-default is Neon): its
        /// appearance, then blue, blueBright, indigo, magenta, terminal, bgTop, bgBottom,
        /// sidebar, card, cardHi, textPrimary, textSecondary (`Style.Palette.init(_:accent:)`).
        static let mac: [Theme: (title: String, light: Bool, hex: [UInt32])] = [
            .neon: ("Neon", false, [0x21CCFF, 0x75EBFF, 0x5C80FF, 0xF545B0, 0x45FFB5, 0x0B1018, 0x05080D, 0x080C13, 0x131923, 0x1B232F, 0xE8F2FC, 0x8C9EBA]),
            .amber: ("Amber Terminal", false, [0xFFB000, 0xFFD166, 0xFF7A1A, 0xFF4D6D, 0xFFE08A, 0x14100A, 0x0B0905, 0x0F0C07, 0x1E1810, 0x2A2216, 0xF5ECDD, 0xB8A98C]),
            .blossom: ("Blossom", true, [0xBA1C51, 0xE23C79, 0x0E728B, 0xBA3912, 0x11734A, 0xF8EDF0, 0xF2DEE5, 0xF5E6EB, 0xFFFFFF, 0xF8F2F4, 0x34141F, 0x72525E]),
            .contrastDark: ("High Contrast Dark", false, [0xE0FF00, 0xF0FF80, 0x66C2FF, 0xFF3DC8, 0x33FF85, 0x000000, 0x000000, 0x000000, 0x101010, 0x202020, 0xFFFFFF, 0xC8C8C8]),
            .contrastLight: ("High Contrast Light", true, [0x0000C2, 0x2E2EDB, 0x6A00B8, 0xB3006B, 0x00602E, 0xFFFFFF, 0xFFFFFF, 0xFFFFFF, 0xF2F2F2, 0xE5E5E5, 0x000000, 0x3C3C3C]),
            .crimson: ("Crimson", false, [0xF63159, 0xFC889F, 0xD166F5, 0xFF9B29, 0x4CF0A4, 0x1A0B0D, 0x0C0506, 0x130809, 0x291618, 0x381E22, 0xF9EBED, 0xB78F94]),
            .daylight: ("Daylight", true, [0x0062D1, 0x1F8CF9, 0x451FE0, 0xC11554, 0x087D52, 0xEDF2F7, 0xDFE7F1, 0xE7EDF5, 0xFFFFFF, 0xF2F5F8, 0x142234, 0x526072]),
            .ember: ("Ember", false, [0xFF3F0F, 0xFF8E6B, 0x3BD8F7, 0xFF479D, 0x4FEE9E, 0x1A100B, 0x0C0805, 0x130C08, 0x291D16, 0x38281E, 0xF9F1EB, 0xB79F8F]),
            .emerald: ("Emerald", false, [0x17E864, 0x75F5A8, 0x9271F4, 0xFF5291, 0x68F3C9, 0x0B1A13, 0x050C09, 0x08130E, 0x162920, 0x1E382C, 0xEBF9F3, 0x8FB7A5]),
            .fern: ("Fern", true, [0x1E7911, 0x35A31F, 0xA5540D, 0xB11644, 0x0E712F, 0xEFF7EE, 0xE2F0E0, 0xE9F4E8, 0xFFFFFF, 0xF3F7F2, 0x153414, 0x547252]),
            .gold: ("Gold", false, [0xD6B351, 0xEDD997, 0x7F9CBD, 0xE6566A, 0x60C797, 0x141311, 0x0A0908, 0x0F0E0C, 0x21201D, 0x2E2C28, 0xF9F5EB, 0xB7AA8F]),
            .graphite: ("Graphite", false, [0x9CA7B4, 0xCAD1D8, 0x717F8E, 0xE05C69, 0x65C394, 0x111214, 0x08090A, 0x0C0D0F, 0x1D1F21, 0x282B2E, 0xEBF2F9, 0x8FA2B7]),
            .indigo: ("Indigo", false, [0x7075FF, 0xADB0FF, 0xFFA53D, 0xFF52AE, 0x5EF3B5, 0x0B0B1A, 0x05050C, 0x080813, 0x161629, 0x1E1E38, 0xEBEBF9, 0x8F8FB7]),
            .lavender: ("Lavender", true, [0x6D1CCA, 0x8945E3, 0x9A6804, 0xBF184F, 0x11734A, 0xF2EDF7, 0xE7DFF1, 0xEDE7F5, 0xFFFFFF, 0xF5F2F8, 0x241434, 0x625272]),
            .lime: ("Lime", false, [0x73ED1D, 0xAEF66F, 0x47AAF5, 0xFF476C, 0x42F0CD, 0x101A0B, 0x080C05, 0x0C1308, 0x1C2816, 0x27381F, 0xF0F9EB, 0x9CB78F]),
            .mint: ("Mint", true, [0x057A57, 0x11AC78, 0xBA3412, 0xB51248, 0x0A7136, 0xEDF7F4, 0xDFF1EA, 0xE7F4EF, 0xFFFFFF, 0xF2F8F6, 0x143429, 0x527267]),
            .rose: ("Rose", false, [0xFF42BA, 0xFF8FD2, 0x36F2EC, 0xFF6952, 0x5FF2BC, 0x1A0B15, 0x0C050A, 0x13080F, 0x291622, 0x381E30, 0xF9EBF4, 0xB78FA9]),
            .silver: ("Silver", true, [0x434E60, 0x637288, 0x657186, 0xA92839, 0x1C6949, 0xF1F2F4, 0xE5E7EB, 0xECEDF0, 0xFFFFFF, 0xF4F5F6, 0x141F34, 0x525E72]),
            .solar: ("Solar", true, [0x9E5F00, 0xD18605, 0x0D6687, 0xAC115E, 0x306F11, 0xF8F4EC, 0xF3ECDD, 0xF6F0E6, 0xFFFFFF, 0xF8F6F1, 0x342814, 0x726652]),
            .teal: ("Teal", false, [0x09E1B6, 0x67F9E0, 0xFBAF2D, 0xFB4BA3, 0x58EEA8, 0x0A1A19, 0x050C0C, 0x081313, 0x152928, 0x1E3937, 0xEBF9F8, 0x8FB7B5]),
            .royal: ("Royal Purple", false, [0xA87BFF, 0xC7A8FF, 0xE8B84A, 0xFF5CB8, 0x5FF2A8, 0x1A0F2E, 0x0F081C, 0x140B24, 0x26173F, 0x33205A, 0xF3EEFF, 0xA99BC9]),
        ]
    }
    /// What lights up (#626): return, the toolbar's send and lit modifiers, the panels'
    /// highlights. None is neutral, the labels' colour. Dark, Light and True Black's only:
    /// a Mac theme lights in its own blue (#642).
    var accent = Accent.violet
    /// The theme the accent lights (#655): the keys' unless a Mac one, else the toolbar's
    /// unless a Mac one, else none. Settings' Accent row is on by the same rule.
    var accentTheme: Theme? { [theme, toolbarTheme ?? theme].first { !$0.isMac } }
    enum Accent: String, CaseIterable { case violet, blue, pink, orange, green, none }

    init() {}
    /// What `defaults` holds, the default for anything it doesn't; nil is all defaults.
    init(_ defaults: UserDefaults?) {
        func read(_ key: String, _ value: inout Bool) {
            if let v = defaults?.object(forKey: key) as? Bool { value = v }
        }
        read(Key.autoCapitalization, &autoCapitalization)
        read(Key.autoCorrection, &autoCorrection)
        read(Key.capsLock, &capsLock)
        read(Key.predictiveText, &predictiveText)
        read(Key.characterPreview, &characterPreview)
        read(Key.saveCopies, &saveCopies)
        read(Key.numpadHidesToolbar, &numpadHidesToolbar)
        read(Key.numpadSlides, &numpadSlides)
        read(Key.cleansDictation, &cleansDictation)
        numbers = defaults?.string(forKey: Key.numbers).flatMap(Numbers.init) ?? numbers
        toolbarRows = defaults?.string(forKey: Key.toolbarRows).flatMap(ToolbarRows.init) ?? toolbarRows
        bottomOrder = defaults?.string(forKey: Key.bottomOrder) ?? bottomOrder
        bottomHidden = defaults?.string(forKey: Key.bottomHidden) ?? bottomHidden
        keySize = defaults?.string(forKey: Key.keySize).flatMap(KeySize.init) ?? keySize
        theme = defaults?.string(forKey: Key.theme).flatMap(Theme.init) ?? theme
        toolbarTheme = defaults?.string(forKey: Key.toolbarTheme).flatMap(Theme.init)
        accent = defaults?.string(forKey: Key.accent).flatMap(Accent.init) ?? accent
        languages = Self.languages(defaults?.string(forKey: Key.languages))
    }

    /// The language the Prosper keyboard last switched to, in the App Group so it outlives
    /// the extension's process; the keyboard writes it, never the app.
    static let activeLanguageKey = "keyboard.activeLanguage"
    static var activeLanguage: TerminalKeyboard.Layout? {
        get { store()?.string(forKey: activeLanguageKey).flatMap(TerminalKeyboard.Layout.init) }
        set { store()?.set(newValue?.rawValue, forKey: activeLanguageKey) }
    }

    /// The Prosper extension shown last, by its own language, so the next one to appear can
    /// tell a globe hop from a re-show (#640). Written with Full Access only (`shown`).
    static let shownExtensionKey = "keyboard.shownExtension"
    static var shownExtension: TerminalKeyboard.Layout? {
        get { store()?.string(forKey: shownExtensionKey).flatMap(TerminalKeyboard.Layout.init) }
        set { store()?.set(newValue?.rawValue, forKey: shownExtensionKey) }
    }

    /// An extension's languages and the one it shows (#640). `fixed` is its Info.plist's
    /// language. The main one (Prosper, the one people keep alone) always has the Languages
    /// setting, so Bulgarian only there types Bulgarian. A language's own extension (Prosper
    /// (Bulgarian)) has the setting when its language is in it, else that language only: with
    /// Bulgarian off, each is one language with no language key, and the globe switches.
    /// After a globe hop (`last`, another extension), without Full Access or with nothing to
    /// keep, it opens in `fixed` (the first of `all` without it); re-shown, at the last one
    /// switched to (`active`) while that's in `all`. No `last` yet reads as a re-show.
    static func languages(fixed: TerminalKeyboard.Layout, main: Bool, settings: KeyboardSettings,
                          fullAccess: Bool, last: TerminalKeyboard.Layout?, active: TerminalKeyboard.Layout?)
        -> (all: [TerminalKeyboard.Layout], shown: TerminalKeyboard.Layout) {
        let all = main || settings.languages.contains(fixed) ? settings.languages : [fixed]
        let own = all.contains(fixed) ? fixed : all[0]
        guard fullAccess, last == nil || last == fixed, let active, all.contains(active) else { return (all, own) }
        return (all, active)
    }

    /// The same, from the App Group; without Full Access it's never read.
    static func languages(fixed: TerminalKeyboard.Layout, main: Bool, settings: KeyboardSettings, fullAccess: Bool)
        -> (all: [TerminalKeyboard.Layout], shown: TerminalKeyboard.Layout) {
        languages(fixed: fixed, main: main, settings: settings, fullAccess: fullAccess,
                  last: fullAccess ? shownExtension : nil, active: fullAccess ? activeLanguage : nil)
    }

    /// An extension on screen in `language`: the next one to appear reads both (#640).
    /// Without Full Access the group isn't shared, so nothing is written.
    static func shown(_ fixed: TerminalKeyboard.Layout, in language: TerminalKeyboard.Layout, fullAccess: Bool) {
        guard fullAccess else { return }
        shownExtension = fixed
        activeLanguage = language
    }

    /// Every key of `bottomKeys` once, in `stored`'s order: unknown ones dropped, missing
    /// ones (a key added since) at the end.
    static func order(_ stored: String) -> [Character] {
        var seen = Set<Character>()
        return (stored + bottomKeys).filter { bottomKeys.contains($0) && seen.insert($0).inserted }
    }

    /// Both keyboards' bottom row, before the extension's globe: the shown keys, then return.
    var bottomRow: [TerminalKeyboard.Key] {
        Self.order(bottomOrder).filter { $0 == " " || !bottomHidden.contains($0) }
            .map { $0 == " " ? .space : $0 == Self.emojiKey ? .emoji : .char(String($0)) } + [.ret]
    }

    /// Each look value changed from `old`, stored as the app's Settings pickers store it (Match
    /// Keys is their ""): an Appearance pick (#641), on both keyboards (#691).
    func store(over old: KeyboardSettings, in store: UserDefaults) {
        if theme != old.theme { store.set(theme.rawValue, forKey: Key.theme) }
        if toolbarTheme != old.toolbarTheme { store.set(toolbarTheme?.rawValue ?? "", forKey: Key.toolbarTheme) }
        if accent != old.accent { store.set(accent.rawValue, forKey: Key.accent) }
        if keySize != old.keySize { store.set(keySize.rawValue, forKey: Key.keySize) }
        if numbers != old.numbers { store.set(numbers.rawValue, forKey: Key.numbers) }
        if toolbarRows != old.toolbarRows { store.set(toolbarRows.rawValue, forKey: Key.toolbarRows) }
        if numpadHidesToolbar != old.numpadHidesToolbar { store.set(numpadHidesToolbar, forKey: Key.numpadHidesToolbar) }
        if numpadSlides != old.numpadSlides { store.set(numpadSlides, forKey: Key.numpadSlides) }
    }

    /// The shared values. Without Full Access an extension can't reach the group: defaults.
    static func current(fullAccess: Bool = true) -> KeyboardSettings {
        KeyboardSettings(fullAccess ? store() : nil)
    }

    // MARK: AutoFill hop

    /// The globe's advance toggles between the two most recent keyboards, so with both
    /// Prosper keyboards there it never reaches Apple's. AutoFill marks the tap here; the
    /// sibling, appearing, advances once more (`hops`), to the next keyboard in Settings
    /// order. Not gated on Full Access: without it the group isn't shared and the mark
    /// expires unread.
    static let hopKey = "keyboard.autofillHop"
    /// How long a mark stays fresh: the sibling appears 50–60 ms after the tap.
    static let hopWindow: TimeInterval = 0.5

    static func markHop(from bundle: String, at date: Date = Date()) {
        store()?.set(["from": bundle, "at": date.timeIntervalSince1970], forKey: hopKey)
    }

    /// The mark, removed as it's read, so a hop never repeats.
    static func takeHop() -> (from: String, at: Date)? {
        guard let defaults = store(), let mark = defaults.dictionary(forKey: hopKey) else {
            return nil
        }
        defaults.removeObject(forKey: hopKey)
        guard let from = mark["from"] as? String, let at = mark["at"] as? TimeInterval else {
            return nil
        }
        return (from, Date(timeIntervalSince1970: at))
    }

    /// Hop on: a fresh mark from the other Prosper keyboard, in a login field.
    static func hops(_ mark: (from: String, at: Date)?, own: String, now: Date,
                     login: Bool) -> Bool {
        guard let mark, login, mark.from != own else { return false }
        let age = now.timeIntervalSince(mark.at)
        return age >= 0 && age < hopWindow
    }
}

/// Every finger on the compact keyboard, in press order, and what each one types. Pure,
/// so the multi-touch rules are testable; the view maps each UITouch to an id and the
/// key nearest it and feeds it here.
///
/// - Shift acts on touch-down; backspace deletes on touch-down, then repeats while held.
/// - Every other key types on lift, as whatever key is under the finger then, so sliding
///   to correct works; until the finger has traveled `tapSlop`, the key it landed on.
/// - A new touch types any earlier one still waiting first, so rolled typing keeps its
///   order and a second tap on a key that's still held counts twice.
/// - A character touch still waiting after `holdDelay` (the view's timer calls `hold`)
///   becomes that key's `holdSymbol` and stays it: lifting types the symbol. A touch a
///   rollover already typed has nothing left to convert.
/// - A cancelled touch that was still a tap (it traveled at most `tapSlop`) still types:
///   the user pressed the key before a system gesture took it. One that traveled further
///   was a swipe (the home gesture starting in the strip under the space bar) and types
///   nothing.
/// - A cancelled touch that began below the bottom row's keys types nothing however
///   little it traveled: that strip is where the home gesture starts, and the system
///   cancels it inside `tapSlop`. One there that lifts normally still types.
/// - A space touch still waiting after `holdDelay` (`startTrackpad`) is a trackpad, as on
///   Apple's keyboard: every `caretStep` its finger travels sideways moves the caret one
///   character, and every `lineStep` up or down one line; each axis carries its own
///   remainder, so a diagonal drag moves both. Lifting it types nothing. Other fingers are
///   ignored until it lifts.
///   Never one begun under the keys: that strip is the home gesture's.
///
/// Points are in the view's coordinates; the defaults suit callers that don't care
/// about travel.
struct KeyTouchTracker {
    typealias Key = TerminalKeyboard.Key
    /// `caret`: trackpad steps, negative left. `line`: trackpad lines, negative up; one move
    /// yields its `caret` before its `line`. `lineRepeat`: a trackpad finger went under `floor`
    /// (true), or back over it or lifted (false).
    enum Effect: Equatable { case press(Key), startRepeat, stopRepeat, caret(Int), line(Int), lineRepeat(Bool) }

    /// How far a finger may travel and still count as a tap if it's cancelled.
    static let tapSlop: CGFloat = 10
    /// How long a character touch stays down before it types its symbol instead.
    static let holdDelay: TimeInterval = 0.35
    /// How far a trackpad finger travels sideways per character the caret moves.
    ///
    /// ponytail: fixed steps, no acceleration. Tune them on device; add a speed curve if
    /// long moves feel slow.
    static let caretStep: CGFloat = 9
    /// How far a trackpad finger travels up or down per line: a key row, four times
    /// `caretStep`, so a sideways drag's wobble, under a row, never changes line and a drag goes
    /// a line per row it crosses.
    ///
    /// The space bar sits about 100 pt over the screen's bottom (874 pt tall), so a drag has
    /// room for 2 lines down: under `floor` it goes on (`lineRepeat`, #965). Kept a row, not
    /// shorter, since shorter steps read as jumps. A Normal row at every Key size (#583): it
    /// measures the finger's travel, not the keys, so a taller row doesn't slow the drag.
    static let lineStep: CGFloat = TerminalKeyboard.rowHeight
    /// #965: a trackpad finger under this (the view sets it a `lineStep` under its bottom, in
    /// iOS's strip near the screen's edge) goes on down while it stays there.
    var floor: CGFloat = .infinity

    private struct Touch {
        let id: Int; var key: Key; var done: Bool
        let start: CGPoint; var travel: CGFloat = 0
        var belowKeys = false
        /// Set by a hold: what the touch types instead of `key`.
        var symbol: String?
        /// Set by a space hold: trackpad mode, the point its caret and line steps count from.
        var anchor: CGPoint?
        /// A trackpad touch under `floor`.
        var deep = false
        var output: Key { symbol.map(Key.char) ?? key }
        mutating func reach(_ p: CGPoint) { travel = max(travel, hypot(p.x - start.x, p.y - start.y)) }
    }
    private var touches: [Touch] = []

    /// A space hold is moving the caret: the keyboard blanks its labels until it lifts.
    var isTrackpad: Bool { touches.contains { $0.anchor != nil } }
    /// Keys under a finger right now, for the pressed look.
    var held: [Key] { touches.map(\.key) }
    /// The key of the touch still waiting to type a character: it gets the preview.
    var previewKey: Key? {
        guard let t = touches.last, !t.done, case .char = t.key else { return nil }
        return t.key
    }
    /// The symbol that touch will type, once a hold converted it: the preview shows it.
    var previewSymbol: String? { previewKey == nil ? nil : touches.last?.symbol }

    private static func actsOnDown(_ key: Key) -> Bool { key == .shift || key == .backspace }

    /// `belowKeys`: the touch began in the app's strip under the bottom row, over the home gesture.
    mutating func began(_ id: Int, _ key: Key, at point: CGPoint = .zero, belowKeys: Bool = false) -> [Effect] {
        if isTrackpad { return [] }   // a second finger on the trackpad: never tracked
        var out: [Effect] = []
        for i in touches.indices where !touches[i].done {
            out.append(.press(touches[i].output))
            touches[i].done = true
        }
        switch key {
        case .shift: out.append(.press(.shift))
        case .backspace: out += [.press(.backspace), .startRepeat]
        default: break
        }
        touches.append(Touch(id: id, key: key, done: Self.actsOnDown(key), start: point, belowKeys: belowKeys))
        return out
    }

    /// Shift and backspace stay what they were; a lift key follows the finger to any
    /// other lift key. A trackpad touch steps the caret instead, whatever key it's over.
    @discardableResult
    mutating func moved(_ id: Int, _ key: Key, at point: CGPoint? = nil) -> [Effect] {
        guard let i = touches.firstIndex(where: { $0.id == id }) else { return [] }
        if let point { touches[i].reach(point) }
        if let anchor = touches[i].anchor {
            guard let point else { return [] }
            let steps = Int((point.x - anchor.x) / Self.caretStep)
            let lines = Int((point.y - anchor.y) / Self.lineStep)
            touches[i].anchor = CGPoint(x: anchor.x + CGFloat(steps) * Self.caretStep,
                                        y: anchor.y + CGFloat(lines) * Self.lineStep)
            let deep = point.y > floor, was = touches[i].deep
            touches[i].deep = deep
            return (steps == 0 ? [] : [.caret(steps)]) + (lines == 0 ? [] : [.line(lines)]) + (deep == was ? [] : [.lineRepeat(deep)])
        }
        guard !touches[i].done, touches[i].symbol == nil, !Self.actsOnDown(key) else { return [] }
        // A thumb's lift rolls a few points off where it landed: a tap keeps the key it
        // landed on till the finger has slid past `tapSlop`.
        if point != nil, touches[i].travel <= Self.tapSlop { return [] }
        touches[i].key = key
        return []
    }

    /// The touch has stayed down `holdDelay`, now at `point`: a space touch becomes a
    /// trackpad until it lifts, and lifting types nothing (Apple's types no space either).
    /// True if it did.
    mutating func startTrackpad(_ id: Int, at point: CGPoint) -> Bool {
        guard let i = touches.firstIndex(where: { $0.id == id }), !touches[i].done,
              touches[i].key == .space, !touches[i].belowKeys else { return false }
        touches[i].done = true
        touches[i].anchor = point
        return true
    }

    /// The touch has stayed down `holdDelay`, now over `key`: the nearest key, uncorrected,
    /// since a hold is deliberate. True if it now types that key's symbol in `symbols`.
    mutating func hold(_ id: Int, over key: Key,
                       symbols: [String: String] = TerminalKeyboard.holdSymbol) -> Bool {
        guard let i = touches.firstIndex(where: { $0.id == id }), !touches[i].done,
              touches[i].symbol == nil, case .char(let c) = key,
              let symbol = symbols[c] else { return false }
        touches[i].key = key
        touches[i].symbol = symbol
        return true
    }

    mutating func ended(_ id: Int) -> [Effect] { finish(id, cancelled: false) }
    mutating func cancelled(_ id: Int, at point: CGPoint? = nil) -> [Effect] {
        if let point, let i = touches.firstIndex(where: { $0.id == id }) { touches[i].reach(point) }
        return finish(id, cancelled: true)
    }

    private mutating func finish(_ id: Int, cancelled: Bool) -> [Effect] {
        guard let i = touches.firstIndex(where: { $0.id == id }) else { return [] }
        let t = touches.remove(at: i)
        if t.deep { return [.lineRepeat(false)] }
        if t.key == .backspace { return held.contains(.backspace) ? [] : [.stopRepeat] }
        if t.done { return [] }
        if cancelled, t.travel > Self.tapSlop || t.belowKeys { return [] }
        return [.press(t.output)]
    }

    mutating func reset() { touches.removeAll() }
}

/// Trackpad steps through a host field's document proxy, whose `adjustTextPosition` counts
/// Characters (WebKit) or UTF-16 units (UIKit), and whose context lags each move until the
/// host round-trips. The host isn't named, and UIKit's keyboard daemon can crash when the
/// caret lands inside a surrogate pair, so below the poll limit (`poll`) no move is sized
/// to land inside one:
/// - One move is in flight at a time: steps queue until the context changes from the one
///   the move left to one its landing explains, and the next move is sized from the
///   context then. Until the next move any other context is an older answer from a host
///   that's behind (`believed`), and the steps wait for the latest.
/// - A Character goes at its UTF-16 length unless the host is known to count Characters
///   (`utf16` false): UIKit lands exactly, WebKit goes further, by whole Characters.
/// - Until the host is known, a move is no longer in units than the Characters in sight,
///   and the context after it tells which happened (`landings`): WebKit's overshoot
///   goes back, and the host is known from then on.
/// - Right after a move UIKit's proxy shows its own guess, the move taken as Characters,
///   until the host answers with its units. A context after a move that isn't plain is
///   believed only 40 ms on (`settled`), unless it splits a Character, which no guess
///   does; a WebKit landing only once the view stops waiting (`timedOut`), and once the
///   host is known to count units, never.
/// - Past the end of the context (a line's or the document's) one unit goes blind, and
///   any move that lands inside a Character (a CR LF) gets one more code point the same
///   way, so below the poll limit it never stops between a surrogate pair's halves. The
///   host counts units then, so a context reading as that code point taken as a Character
///   is the guess.
/// - The view stops waiting 0.3 s after the move or after the last new context the host
///   showed (`poll`): a host still answering older moves is working, not ignoring this one.
/// - A move that can't show (a long run of one character in WebKit's fixed windows) is
///   taken as landed when the view stops waiting (`timedOut`).
/// - A field whose context stays empty after a move gets every step as asked (`blank`).
/// - Line moves (`lines`) go as legs of such steps (`lineLeg`), each sized from the context
///   the last one landed in, so they keep all of the above.
/// - A keyboard sees only the text, never the host's layout: its lines are the text's, and
///   a paragraph the host wraps is one of them. With `wrap` set, a line move inside one goes
///   a row of that many Characters instead.
struct CaretWalk {
    /// The host counts UTF-16 units; nil until a move shows which.
    var utf16: Bool?
    /// The Characters a host's row is guessed to hold (the view's `wrapGuess`): a line longer
    /// than that is rows of it, and a line move goes a row. nil: lines are the text's.
    var wrap: Int?
    /// Steps asked for and not sent yet, negative left.
    private(set) var queued = 0
    /// The move in flight: the proxy's context it left (`seen`), the context it was sized
    /// from, its direction, the Characters it crossed and the units it sent, and whether
    /// they were all single units and no line break, or the move was blind, and whether
    /// the view stopped waiting for it (`late`).
    private var sent: (seen: (String, String), before: String, after: String,
                       dir: Int, chars: Int, units: Int, plain: Bool, blind: Bool, late: Bool)?
    /// The field showed no context even after a move (`timedOut`): nothing to size by or
    /// see a split in, so steps go as asked until it shows some.
    var blank = false
    /// The context the last move was taken to land in, until a touch or the poll limit.
    private var believed: (String, String)?
    /// Where the walk reckons the caret is while the proxy still shows `seen`.
    private var reckoned: (seen: (String, String), before: String, after: String)?
    /// The context the last step saw, and the polls since a move or since it last changed.
    private var shown: (String, String)?
    private var quiet = 0
    /// Polls since the last move, and the most polls after a move the host has been seen
    /// to change its context (`step`), 0 while it answers by the next poll, at most 40 (0.8 s)
    /// so the walk stops waiting (`poll`) well inside the view's 2 s.
    private var age = 0, lag = 0
    /// Line moves asked for and not crossed yet, negative up.
    private(set) var lines = 0
    /// The column line moves aim for, in Characters from the line's start: kept from line
    /// to line, so a short one on the way doesn't shorten the next, until a sideways step
    /// goes. Kept past a touch (`drop`) and an idle walk too, as iOS keeps it from arrow to
    /// arrow, while the context still reads as where the walk left the caret (`kept`, `kin`):
    /// any other (typing, an edit, a tap in the host field) means the caret moved without it.
    /// A key's edit drops it too (`edited`), even where the text reads as before (#965).
    ///
    /// ponytail: a toolbar edit undone again reads as where the walk left it, and keeps the goal.
    private var goal: Int?
    private var kept: (String, String)?
    /// The line move under way: the Characters it walked on the line it started on, nil
    /// once it crossed a break, 0 once it landed; whether the leg in flight crosses one;
    /// and once the last is crossed (with `wrap`, each), its landing: to the line's start
    /// while that's out of sight, counting the Characters walked there, then right.
    private var walked: Int? = 0, crossing = false
    private var landing: Landing?
    private enum Landing { case start(Int, Int), right(Int) }
    /// Sideways steps asked for during a line move: they go once it has landed.
    private var held = 0
    var idle: Bool { sent == nil && queued == 0 && lines == 0 && landing == nil && held == 0 }

    /// `steps` more Characters, negative left (0 checks the move in flight), and `lines`
    /// more lines, negative up, given the proxy's context now, and whether 40 ms have
    /// passed since the last move (`settled`): the units to move it now.
    mutating func step(_ steps: Int, lines n: Int = 0, before raw: String, after a: String,
                       settled: Bool = true) -> Int {
        // ponytail: WebKit's before-context opening on a line's break shows a space after it
        // that isn't in the text (Safari, a paragraph's start); a line that does start with
        // a space reads a Character short there.
        let b = utf16 != true && raw.hasPrefix("\n ") ? "\n" + raw.dropFirst(2) : raw
        if !b.isEmpty || !a.isEmpty { blank = false }
        let changed = shown.map { !Self.same($0, b, a) } ?? false
        if changed { quiet = 0 }
        shown = (b, a)
        if n != 0, idle, goal != nil, !(kept.map { Self.kin($0, b, a) } ?? false) { goal = nil }
        defer { kept = idle && goal != nil ? (b, a) : nil }
        if blank { defer { queued = 0 }; return queued + steps }   // no lines: nothing to see them by
        if lines != 0 || landing != nil { held += steps } else { queued += steps; if steps != 0 { goal = nil } }
        lines += n
        if let r = reckoned, !Self.same(r.seen, b, a) { reckoned = nil }
        if let s = sent {
            // The host answers this late: a guess shows at once, so a context changing later
            // is the host's own. During a line move, no landing is believed before that, so no
            // leg is sized from UIKit's guess, whose emptied side is no line's start or end.
            // ponytail: the lag is learned, not known: a field's first line move on a host slower
            // than the view's settle can still size a leg from a guess, and one host stall sets
            // the most for the field (a backlog of guessed legs answered one by one sets more).
            // Time the host's answers if that shows.
            if changed, age > 1 { lag = min(max(lag, age), 40) }
            if lines != 0 || landing != nil, lag > 0, age <= lag, !s.late { return 0 }
            if Self.same(s.seen, b, a) {
                // Nothing shown when the view stopped waiting: UIKit's proxy shows at least its
                // guess, so WebKit, which ignored a move past the end of its text (again, in
                // Characters) or went its units in Characters where its windows read the same.
                guard s.late, utf16 == nil, s.units != s.chars else { return 0 }
                utf16 = false
                queued += s.dir * (s.units > (s.dir < 0 ? s.before : s.after).count ? s.chars : s.chars - s.units)
            } else if Self.splits(before: b, after: a) {
                utf16 = true
                return send(s.dir * Self.codePoint(before: b, after: a, dir: s.dir), (b, a), b, a, dir: s.dir, chars: 1, blind: true)
            } else if !s.plain, !settled {
                return 0   // UIKit's guess, maybe: a line break crossed in Characters
            } else if s.blind {
                // Past a line's end a blind unit lands after its break: any other context is the
                // host's answer to a move before it, in a new window.
                if crossing, s.dir > 0, b.last?.isNewline != true { return 0 }
                // A known UIKit host's extra lands exactly its units on: the Character's landing
                // instead is its guess. One that neither explains crossed out of sight.
                if utf16 == true, !(s.dir < 0 ? s.before : s.after).isEmpty {
                    let fit = Self.landings(before: s.before, after: s.after, dir: s.dir, chars: s.chars, units: s.units,
                                            nowBefore: b, nowAfter: a)
                    if fit.units == 0, fit.chars != 0 { return 0 }
                }
            } else {
                let fit = Self.landings(before: s.before, after: s.after, dir: s.dir, chars: s.chars, units: s.units,
                                        nowBefore: b, nowAfter: a)
                // So does a plain leg, its Characters beside it: a context showing none there,
                // and still reading as where the leg left, is that answer too.
                let stayed = s.plain && (s.dir < 0 ? a : b).isEmpty && !(s.dir < 0 ? b : a).isEmpty
                    && Self.agree(Array(s.before.utf16)[...], Array(s.after.utf16)[...], Array(b.utf16), Array(a.utf16))
                if stayed || fit.units == 0 && fit.chars == 0 {
                    guard s.late else { return 0 }   // an older answer: the host is behind
                } else if fit.chars > fit.units, fit.back > 0 {
                    guard utf16 == nil, s.late else { return 0 }   // UIKit's guess, maybe
                    utf16 = false
                    return send(-s.dir * fit.back, (b, a), b, a, dir: -s.dir, chars: fit.back)
                } else if fit.units > fit.chars {
                    utf16 = true
                }
                // A leg that took all of one side lands, in UIKit's guess, in the window it was
                // sized in, that side empty: no line's end or start where UIKit cut the window
                // there (after a sentence's space, before at a break). Believed once the host
                // shows another window, or at the poll limit. ponytail: a line that does end in a
                // space waits out the poll limit; a cut elsewhere (a sentence's start before the
                // caret) still reads as the line's start.
                if lines != 0 || landing != nil, fit.units == 2, !s.late,
                   s.dir > 0 ? a.isEmpty && s.after.last?.isWhitespace == true
                             : b.isEmpty && s.before.first?.isNewline == true { return 0 }
            }
            sent = nil
            believed = (b, a)
        }
        if sent == nil, queued == 0, believed.map({ Self.same($0, b, a) }) ?? true {
            let (before, after) = reckoned.map { ($0.before, $0.after) } ?? (b, a)
            lineLeg(before: Array(before), after: Array(after))
        }
        // Nothing sent since the walk believed a landing: any other context is an older answer.
        if sent == nil, let w = believed, !Self.same(w, b, a), queued != 0 { return 0 }
        guard queued != 0 else { return 0 }
        let (before, after) = reckoned.map { ($0.before, $0.after) } ?? (b, a)
        let d = queued.signum(), ahead = d < 0 ? Array(before.reversed()) : Array(after)
        var units = 0, n = 0, plain = true
        for c in ahead.prefix(abs(queued)) {
            let w = utf16 == false ? 1 : c.utf16.count
            if utf16 == nil, n > 0, units + w > ahead.count { break }   // WebKit's overshoot stays in sight
            units += w
            n += 1
            plain = plain && c.utf16.count == 1 && !c.isNewline
        }
        if n == 0 { queued -= d; return send(d, (b, a), before, after, dir: d, chars: 1, blind: true) }
        queued -= d * n
        return send(d * units, (b, a), before, after, dir: d, chars: n, plain: plain)
    }

    /// The view stopped waiting for the move in flight to show, its context still `seen`,
    /// or with none in flight, for the context `believed` to come back (forgotten now):
    /// - A blind move from no context at all: the field shows none (`blank`).
    /// - Any other blind move (past the document's end): forgotten, with the steps behind.
    ///   ponytail: a host only stalled at a line's end looks the same, and a step stacked
    ///   on the forgotten move can split an emoji starting the next line; tell them apart
    ///   when a device shows how.
    /// - One over as many units as Characters whose landing reads as `seen` does, as far as
    ///   `seen` reaches (a long run of one character): taken as landed there.
    /// - Any other keeps waiting, now `late`: a next move sized from a context that hasn't
    ///   shown this one could land inside a Character once the host applies both. A WebKit
    ///   landing it shows is believed now, and so are one that shows nothing and one its
    ///   landing doesn't explain (`step`). ponytail: 0.3 s with nothing new shown (`poll`),
    ///   so a UIKit host taking longer than that over one move is taken for WebKit if the
    ///   walk doesn't know it yet, and its older answers for the latest; wait on the host's
    ///   own signal if a device shows one.
    mutating func timedOut() {
        guard let s = sent else { believed = nil; return }
        if s.blind, crossing { crossing = false; sent = nil; edge(); return }   // no break past it: the text's end
        if s.blind {
            if s.seen.0.isEmpty, s.seen.1.isEmpty { blank = true; sent = nil } else { drop() }
            return
        }
        sent?.late = true
        let n = s.chars
        let landed = s.dir > 0 ? (s.before + s.after.prefix(n), String(s.after.dropFirst(n)))
                               : (String(s.before.dropLast(n)), s.before.suffix(n) + s.after)
        guard s.units == s.chars, Self.agree(Array(landed.0.utf16)[...], Array(landed.1.utf16)[...],
                                  Array(s.seen.0.utf16), Array(s.seen.1.utf16)) else { return }
        reckoned = (s.seen, landed.0, landed.1)
        sent = nil
    }

    /// `ticks` of the view's 20 ms poll, one a poll on time: past 15 since the move or since
    /// the host last showed a new context (it's still answering older moves), or past the
    /// host's `lag` if it has shown more, the view stops waiting.
    ///
    /// ponytail: a host answering later than that (a stall past 0.3 s it hasn't shown yet) has
    /// UIKit's guess believed, whose emptied side reads as a line's start or the text's: the
    /// move ends a line or a column short. Wait on the host's own signal if a device shows one.
    mutating func poll(_ ticks: Int = 1) {
        quiet += ticks
        age += ticks
        if quiet > max(15, lag) { timedOut() }
    }

    /// #965: the keys typed or deleted: the next line move sets a new goal column, as a text
    /// editor's does, even after a letter typed and deleted again.
    mutating func edited() { goal = nil }

    /// Forget the move in flight, the steps behind it and what the field showed: a touch
    /// starts afresh, looking for context again. The goal column stays, as long as the
    /// context still reads as `kept`.
    mutating func drop() {
        sent = nil; reckoned = nil; believed = nil; queued = 0; blank = false
        lines = 0; walked = 0; crossing = false; landing = nil; held = 0
    }

    /// The next leg of a line move, in Characters, from the context the last one landed in:
    /// down, to the caret line's end and over its break; up, to its start and over the break
    /// before it. A leg stops where the context does, to be read again, so none lands in
    /// text the host hasn't shown. Hosts show no break past a line's end, so that crossing
    /// goes blind, and one that never shows was the text's end (`timedOut`); no context
    /// before the caret is the text's start. The goal column is counted from the start line's
    /// start, walked to first if the context doesn't reach it. After the last break, that
    /// column, or the line's end if it's shorter. Then the sideways steps held behind it.
    /// A landing the context already shows goes in one move (`reach`).
    ///
    /// With `wrap`, one line at a time: a row inside the caret's line if it has one that
    /// way, at the goal's place in the row (`goal` mod `wrap`), else over the break to the
    /// next line's first row or the last line's last.
    ///
    /// ponytail: a host that hides the line's break shows no edge either, so a line move
    /// from the first line (UIKit) or the last (every host) walks to the edge, and stays
    /// there as iOS's own arrows do. A wrapped line's rows are cut every `wrap` Characters,
    /// not at words as the host wraps, so the column drifts a word's width; one whose start
    /// is out of sight has it guessed at the context's start, not walked to (a visible jump),
    /// so a cut context puts the rows elsewhere. A row move with no line's start in sight at all
    /// (UIKit's context, cut at the line) goes `wrap` Characters, keeping the caret's place in
    /// the row, not the goal's, once a short row clamped it.
    private mutating func lineLeg(before: [Character], after: [Character]) {
        if crossing { crossing = false; walked = nil }
        let br = before.lastIndex(where: \.isNewline), col = br.map { before.count - $0 - 1 }
        while queued == 0 {
            if lines != 0, wrap == nil || landing == nil {
                landing = nil
                let down = lines > 0, rest = after.prefix { !$0.isNewline }.count
                // A wrapped line's row that way, its start out of sight: `wrap` on.
                if let w = wrap, walked == 0, col == nil, (down ? rest - 1 : before.count) >= w {
                    queued = down ? w : -w; lines -= lines.signum()
                    return
                }
                // The column from the line's start, which a host can cut off (a sentence, a
                // window): walked to it first, counting, if it's out of sight. A wrapped line's,
                // with a row or more in sight, is guessed at the context's start instead.
                if goal == nil, col == nil, !before.isEmpty, wrap.map({ before.count < $0 }) ?? true {
                    queued = -before.count
                    walked = walked.map { $0 + queued }
                    return
                }
                let c = col ?? before.count, g = goal ?? c - (walked ?? 0)
                goal = g
                // Its start in sight or guessed: the goal's place in the row that way, or the
                // line's end.
                if let w = wrap, let k = walked, col != nil || before.count >= w || before.isEmpty {
                    let from = c - k, end = c + rest, at = from == end ? max(from - 1, 0) : from
                    let row = at - at % w + (down ? w : -w)
                    if down ? end > row : row >= 0 {
                        queued = min(row + g % w, end) - c; lines -= lines.signum(); walked = 0
                        return
                    }
                }
                // The line it goes to in sight: there in one move, no stop at a line's end.
                if let to = Self.reach(wrap == nil ? lines : lines.signum(), column: g, wrap: wrap, before: before, after: after) {
                    queued = to; lines = wrap == nil ? 0 : lines - lines.signum(); walked = 0
                    return
                }
                if down, let k = after.firstIndex(where: \.isNewline) {
                    queued = k + 1
                } else if !down, let br {
                    queued = br - before.count
                } else if !(down ? after : before).isEmpty {
                    queued = down ? after.count : -before.count   // to the edge of what's shown
                    walked = walked.map { $0 + queued }
                    return
                } else if down {
                    queued = 1   // blind
                } else {
                    edge()
                    continue
                }
                crossing = true
                lines -= lines.signum()
                if lines == 0 || wrap != nil { landing = .start(g, 0) }
                return
            }
            switch landing {
            case .start(let g, let n)?:
                if col == nil, !before.isEmpty, wrap.map({ before.count < $0 }) ?? true {
                    queued = -before.count; landing = .start(g, n + before.count); return
                }
                let c = col ?? before.count   // a wrapped line's start, guessed as above
                // Wrapped: the goal's place in the line's last row (up, landed at its end and `n`
                // back from there), or its first (down, landed at its start).
                let g = wrap.map { w in max(c + n - 1, 0) / w * w + g % w } ?? g
                queued = min(g - c, 0)
                landing = g > c ? .right(g - c) : nil
                if landing == nil { walked = 0 }
            case .right(let n)?:
                let line = after.prefix { !$0.isNewline }
                queued = min(n, line.count)
                landing = queued < n && queued == after.count && queued > 0 ? .right(n - queued) : nil
                if landing == nil { walked = 0 }
            case nil:
                if walked != 0 { edge(back: true); continue }   // up and down cancelled out before it landed
                if held != 0 { goal = nil }
                queued = held
                held = 0
                return
            }
        }
    }

    /// The line move met the text's edge: it stays there, as iOS's own ↑ on the first line
    /// and ↓ on the last do, however many lines were left. Its lines cancelling out (`back`)
    /// goes back where it started instead, or if it crossed a line on the way, lands on the
    /// one it reached.
    private mutating func edge(back: Bool = false) {
        lines = 0
        if back, walked == nil { landing = .start(goal ?? 0, 0); return }
        queued = back ? -(walked ?? 0) : 0
        walked = 0
        landing = nil
    }

    /// Where a move of `n` lines (negative up) lands, in Characters from the caret, if the
    /// context shows it: the line from its start to column `g`, or to its end if shorter.
    /// Up needs the break before that line in sight, as a host can cut a line's start; down,
    /// the line's end or the column, as a host can cut the after-context anywhere. Safari's
    /// textarea shows lines above; a UITextView's context, cut at a line or a sentence it
    /// can't be told from, and every after-context, stopping at the line's end, never do.
    /// With `wrap`, the column is `g`'s place in the line's first row (down) or last (up).
    static func reach(_ n: Int, column g: Int, wrap: Int? = nil, before: [Character], after: [Character]) -> Int? {
        let side = n > 0 ? after : before, brs = side.indices.filter { side[$0].isNewline }
        if n > 0 {
            guard brs.count >= n else { return nil }
            let start = brs[n - 1] + 1, line = after[start...].prefix { !$0.isNewline }, g = wrap.map { g % $0 } ?? g
            guard line.count >= g || start + line.count < after.count else { return nil }
            return start + min(g, line.count)
        }
        guard brs.count > -n else { return nil }
        let start = brs[brs.count + n - 1] + 1, end = brs[brs.count + n]
        let g = wrap.map { w in max(end - start - 1, 0) / w * w + g % w } ?? g
        return start + min(g, end - start) - before.count
    }

    private mutating func send(_ units: Int, _ seen: (String, String), _ before: String, _ after: String,
                               dir: Int, chars: Int, plain: Bool = false, blind: Bool = false) -> Int {
        sent = (seen, before, after, dir, chars, abs(units), plain, blind, false)
        quiet = 0
        age = 0
        return units
    }

    private static func same(_ seen: (String, String), _ before: String, _ after: String) -> Bool {
        seen.0.utf16.elementsEqual(before.utf16) && seen.1.utf16.elementsEqual(after.utf16)
    }

    /// The caret `kept` read at, as a host can show it later: UIKit's guess when the walk went
    /// idle and the host's late answer cut their windows apart (a UITextView's after-context
    /// at a line's end is empty), so both sides agree as far as both reach, and the before,
    /// which typing changes, is empty in both or neither.
    private static func kin(_ kept: (String, String), _ before: String, _ after: String) -> Bool {
        kept.0.isEmpty == before.isEmpty
            && agree(Array(kept.0.utf16)[...], Array(kept.1.utf16)[...], Array(before.utf16), Array(after.utf16))
    }

    /// How well the context a host shows now fits a move of `units` (sign `dir`) over
    /// `chars` Characters from between `before` and `after` landing in UTF-16 units, and in
    /// Characters, n of them too far (`back`). Each landing is checked in the text the walk
    /// saw, Characters clamped to its end: 0 if it doesn't fit, 1 if both sides agree as far
    /// as both reach (WebKit's windows slide, UIKit's stop at the line), 2 if both reach
    /// exactly as far. Where both landings are one, they fit alike.
    static func landings(before: String, after: String, dir: Int, chars: Int, units: Int,
                         nowBefore: String, nowAfter: String) -> (units: Int, chars: Int, back: Int) {
        let head = uncut(Array(before.utf16), start: true), text = head + uncut(Array(after.utf16), start: false)
        let at = head.count, widths = (dir < 0 ? Array(before.reversed()) : Array(after)).map(\.utf16.count)
        let crossed = min(units, widths.count)
        let b = uncut(Array(nowBefore.utf16), start: true), a = uncut(Array(nowAfter.utf16), start: false)
        func fit(_ q: Int) -> Int {
            guard text.indices.contains(q) || q == text.count else { return 0 }
            let tb = text[..<q], ta = text[q...]
            guard agree(tb, ta, b, a) else { return 0 }
            return tb.count == b.count && ta.count == a.count ? 2 : 1
        }
        return (fit(at + dir * units), fit(at + dir * widths.prefix(crossed).reduce(0, +)), crossed - chars)
    }

    /// The units of the code point next to a caret inside a Character, toward `dir`: 2 for
    /// a whole surrogate pair, else 1 (a lone half, or U+FFFD in its place).
    private static func codePoint(before: String, after: String, dir: Int) -> Int {
        let u = dir < 0 ? Array(before.utf16.suffix(2).reversed()) : Array(after.utf16.prefix(2))
        guard u.count == 2 else { return 1 }
        return dir < 0 ? (UTF16.isTrailSurrogate(u[0]) && UTF16.isLeadSurrogate(u[1]) ? 2 : 1)
                       : (UTF16.isLeadSurrogate(u[0]) && UTF16.isTrailSurrogate(u[1]) ? 2 : 1)
    }

    /// Two contexts around one caret read the same as far as both reach.
    private static func agree(_ tb: ArraySlice<UInt16>, _ ta: ArraySlice<UInt16>, _ b: [UInt16], _ a: [UInt16]) -> Bool {
        tb.suffix(b.count).elementsEqual(b.suffix(tb.count)) && ta.prefix(a.count).elementsEqual(a.prefix(ta.count))
    }

    /// `units` without the surrogate half (or U+FFFD) a context's window may have cut off
    /// at its far end, its `start` for a before-context.
    private static func uncut(_ units: [UInt16], start: Bool) -> [UInt16] {
        guard let x = start ? units.first : units.last,
              x == 0xFFFD || (start ? UTF16.isTrailSurrogate(x) : UTF16.isLeadSurrogate(x)) else { return units }
        return start ? Array(units.dropFirst()) : Array(units.dropLast())
    }

    /// The caret between `before` and `after` is inside one Character: between a surrogate
    /// pair's halves (lone, or each shown as U+FFFD), or between pieces that join into one
    /// (CR LF, a combining mark, a ZWJ sequence, a keycap). A CR with nothing after it is
    /// a CR LF's half too: the after-context stops at the line's end.
    static func splits(before: String, after: String) -> Bool {
        guard let l = before.utf16.last else { return false }
        guard let r = after.utf16.first else { return l == 0x0D }
        if UTF16.isLeadSurrogate(l) || l == 0xFFFD, UTF16.isTrailSurrogate(r) || r == 0xFFFD { return true }
        guard let x = before.last, let y = after.first else { return false }
        return (String(x) + String(y)).count == 1
    }
}

/// Compact terminal keyboard for iPhone, installed as the terminal's `inputView`.
///
/// Why it exists: on Face ID iPhones the system keyboard reserves an empty ~73 pt strip
/// under its keys (globe/dictation) plus padding above them, and an app can't shrink
/// it. This one is five 38 pt rows (Key size Normal) with only `bottomPadding` under them, reaching into
/// the home-indicator strip instead of stopping above it: 276 pt against the system's
/// 308, with a digit row the system keyboard doesn't have. The bottom row pulls in from
/// the sides so its outer keys clear the display's rounded corners, and carries `.` `,`
/// `/` `?` beside space. Character keys show a press preview above the key.
///
/// There is one page, no symbols page: like Gboard, each letter and digit shows a small
/// symbol in its corner (`holdSymbol`) and holding the key types it, so every printable
/// ASCII character is a tap or a hold away and none costs a page switch and back.
///
/// Touches are handled by this view, not per key: each finger goes to the nearest key
/// (no dead zones in the gaps or margins) and `KeyTouchTracker` decides what it types,
/// so fast repeats, rolled typing and system-cancelled taps aren't dropped (while a
/// cancelled swipe, like the home gesture, types nothing). A touch between two letters
/// goes to the one that continues the word being typed (`corrected`).
///
/// Holding space turns the keys into a trackpad, as on Apple's keyboard: the labels blank
/// out and a drag moves the caret (`caret`), through `moveCaret` in the app (arrow keys)
/// and the field's document proxy in the extension, where up and down move it by line
/// (`line`).
///
/// Output goes through the terminal's own `UIKeyInput` (`insertText` / `deleteBackward`),
/// so the host's sticky ctrl behaves exactly as it does for the system keyboard. Return
/// is the exception: like Slack's it types a newline, `newlineBytes` (meta-enter) sent
/// raw through `sendBytes`; submitting is the shortcut bar's enter. The system keyboard
/// keeps return = submit.
///
/// The same view is the Prosper keyboard extension's, for every other app (Sources/Keys
/// is compiled by both targets; nothing here may reach into Sources/App or SwiftTerm).
/// There `target` is the host's `UITextDocumentProxy` and `sendBytes` is nil, so return
/// types a real "\n", titled by the field's return key (`returnTitle`); the globe key
/// shows when iOS asks for one (`showsGlobe`), shift follows the field's
/// auto-capitalization (`autoCapitalize`). The Bulgarian extension's has
/// Bulgarian letters (`Layout`); the app's is always English.
final class TerminalKeyboard: UIInputView, UIInputViewAudioFeedback {
    enum Key: Hashable {
        case char(String), shift, backspace, space, ret
        /// Next keyboard; the extension's only. Its cap takes its own touches (`makeCap`).
        case globe
        /// Opens the emoji picker in place of the caps (`EmojiPicker`).
        case emoji
        /// 123 on the letters, ABC on the numpad: swaps them (`showNumpad`, Numbers: Key, #625).
        case numbers
        /// The next of `languages`, one tap (#638): titled with where it goes, as 123 is.
        case language
    }

    static let rowHeight: CGFloat = 38
    static let rowGap: CGFloat = 13
    static let topPadding: CGFloat = 6
    static let keyGap: CGFloat = 9
    /// #1523: Numbers: Key's letter rows sit closer, so their taller keys get wider too.
    static let numbersKeyGap: CGFloat = 5
    /// The letter rows' horizontal gap in this layout (`place`); the numpad keeps `keyGap`.
    var letterGap: CGFloat { numbersKey ? Self.numbersKeyGap : Self.keyGap }
    static let sideMargin: CGFloat = 3
    static let keysHeight = keysHeight(compact: false)
    /// Rows, gaps and the top pad: the above at `size` (#583), or in a compact vertical size class (iPhone
    /// landscape) shorter ones. The portrait keys on a 402 pt tall landscape screen took
    /// 63% of it and hid the focused field; these come to 149 pt, so the extension
    /// (32 pt bar + 149 + 6) was about the Apple keyboard's landscape height (QA measured
    /// the old 36 + 174 + 6 ~30 pt taller); `extensionBottomInset` has since added 10.
    /// The bar + the 3 pt top pad is the bubble's compact rise (`KeyPreview.rise(compact:)`).
    /// #1501: `rows` under five (Numbers: Key) fill the five's height, a dropped row and gap
    /// 90% into the keys, 10% into the gaps: keys ~30% taller, gaps ~13% wider.
    static func metrics(compact: Bool, size: KeyboardSettings.KeySize = .normal, rows: Int = 5) -> (row: CGFloat, gap: CGFloat, top: CGFloat) {
        let m = compact ? (row: 26, gap: 4, top: 3) : (row: size.row.height, gap: size.row.gap, top: topPadding)
        let extra = CGFloat(5 - rows) * (m.row + m.gap)
        return (m.row + 0.9 * extra / CGFloat(rows), m.gap + 0.1 * extra / CGFloat(rows - 1), m.top)
    }
    /// The host window's system gesture gate holds a touch near the left or right edge
    /// until the lift, so an edge key shows no pressed look and its hold fails: let it
    /// through. `delaysTouchesEnded` stays.
    static func undelayEdges(_ window: UIWindow?) {
        window?.gestureRecognizers?.forEach { $0.delaysTouchesBegan = false }
    }
    /// Five rows' height, Numbers: Key's four too (#1501).
    static func keysHeight(compact: Bool, size: KeyboardSettings.KeySize = .normal) -> CGFloat {
        let m = metrics(compact: compact, size: size)
        return m.top + 5 * m.row + 4 * m.gap
    }
    /// Under the bottom row, in place of the 34 pt home-indicator inset: enough to keep
    /// the space bar off the bottom edge, where the home gesture starts. (Deferring that
    /// gesture does nothing on iPhone; a cancelled touch begun here types nothing, see
    /// the tracker.)
    static let bottomPadding: CGFloat = 28
    /// The extension's `bottomInset`. A touch under it lands on iOS's own strip and never
    /// reaches the keyboard, and thumbs land low: at 6 pt about one space tap in 25 was
    /// lost there (`TypoRateTests`).
    ///
    /// ponytail: sized on the typo harness's assumed thumb (11 pt spread, 6 pt low), not
    /// measured. Tune it on a device.
    static let extensionBottomInset: CGFloat = 16
    /// This keyboard's pad under the bottom row: `bottomPadding` in the app. The extension
    /// sets a few points, since iOS already keeps its own strip under a custom keyboard, so
    /// a touch on its pad is an ordinary key touch, never the home gesture's.
    var bottomInset = TerminalKeyboard.bottomPadding {
        didSet { fitHeight() }
    }
    /// How far from the screen edge the bottom row starts, so its outer keys sit inside
    /// the display's rounded corners: on the iPhone 17 Pro the edge is 20 pt in at 16 pt
    /// up. Landscape's side safe area already exceeds it.
    static let bottomRowInset: CGFloat = 24
    static let height = keysHeight + bottomPadding
    /// The frame this view starts with, which the app's input host never sizes it past:
    /// started at `height`, a Large Key size kept Normal's 276 pt and clipped its bottom
    /// row (#583). The fitted height is still the constraint's (`fitHeight`). #1524: and the
    /// terminal's bar it may lend the numpad (`lentHeight`): five rows since #1501, 318 cut its last.
    static let tallest = keysHeight(compact: false, size: KeyboardSettings.KeySize.tallest) + bottomPadding + ShortcutBar.tallest
    /// ESC CR, meta-enter: Claude Code's "insert newline, don't submit". Return sends it;
    /// so does the shortcut bar's `snl` key.
    static let newlineBytes: [UInt8] = [0x1b, 0x0d]

    /// Whether this device gets the compact keyboard: iPhone with no hardware keyboard.
    /// iPad, the Mac and a connected keyboard keep system behavior.
    static var appliesHere: Bool {
        #if targetEnvironment(macCatalyst)
        return false
        #else
        return UIDevice.current.userInterfaceIdiom == .phone && !hardwareKeyboardConnected()
        #endif
    }
    /// Seam for tests: the simulator may have its hardware keyboard connected.
    static var hardwareKeyboardConnected: () -> Bool = { GCKeyboard.coalesced != nil }

    private static func chars(_ s: String) -> [Key] { s.map { .char(String($0)) } }

    /// Digits lead (shift doesn't change them), then qwerty, then `. , / ?` and the emoji
    /// key beside space for prose and paths, as Settings arranges them
    /// (`KeyboardSettings.bottomRow`). Every other symbol is a hold (`holdSymbol`).
    static let rows: [[Key]] = [
        chars("1234567890"),
        chars("qwertyuiop"),
        chars("asdfghjkl"),
        [.shift] + chars("zxcvbnm") + [.backspace],
        [.char("."), .char(","), .char("/"), .space, .char("?"), .emoji, .ret],
    ]

    /// What holding a letter or digit types, shown in its corner: the digits' US shift
    /// symbols, the letters' Gboard ones, with q and w carrying ` and \. With the taps
    /// that covers all 32 printable ASCII symbols; a few appear twice (@ # $ & * ( ) /),
    /// where both spots are familiar. Keyed by the lowercase key, whatever shift shows.
    static let holdSymbol: [String: String] = [
        "1": "!", "2": "@", "3": "#", "4": "$", "5": "%", "6": "^", "7": "&", "8": "*", "9": "(", "0": ")",
        "q": "`", "w": "\\", "e": "~", "r": "|", "t": "[", "y": "]", "u": "<", "i": ">", "o": "{", "p": "}",
        "a": "@", "s": "#", "d": "&", "f": "*", "g": "-", "h": "+", "j": "=", "k": "(", "l": ")",
        "z": "_", "x": "$", "c": "\"", "v": "'", "b": ":", "n": ";", "m": "/",
        ".": "?",   // #1608: the hidden ? lives here
        ",": "!",   // #1613
    ]

    /// The numpad (Numbers: Key, #625), in every key row's place: 1–9 and 0 as on a calculator
    /// (0 under 8), two columns of the symbols numbers come with, then return, space and ABC
    /// back to the letters. ABC is bottom-left where 123 is, delete the third row's last key
    /// where the letters' delete is (#1827). No previews or autocorrect on it (`press`);
    /// its holds are `activeHolds`.
    static let numpadRows: [[Key]] = [
        chars("123-/") + [.space],
        chars("456:+") + [.char("\"")],
        chars("789()") + [.backspace],
        [.numbers] + chars("0.,@") + [.ret],   // ABC, delete and return where the letters have them (#1827)
    ]
    /// The numpad's column widths, in shares of the row: digits and the last column wider than
    /// the symbols, every numpad key wider than a letter key (`layoutSubviews`).
    static let numpadColumns: [CGFloat] = [1.5, 1.5, 1.5, 1, 1, 1.5]

    /// Apple's "Bulgarian – QWERTY" (phonetic) letters, 11 / 11 / 8, between the same
    /// digits and bottom row.
    static let bulgarianRows: [[Key]] = [
        rows[0],
        chars("явертъуиопю"),
        chars("асдфгхйклшщ"),
        [.shift] + chars("зьцжбнмч") + [.backspace],
        rows[4],
    ]

    /// English's holds on the same physical keys, so all 32 ASCII symbols stay where they
    /// were, except that и holds ѝ, as Apple's does, and its > moves to ю. ш, щ and ч
    /// have none.
    static let bulgarianHoldSymbol: [String: String] = [
        "1": "!", "2": "@", "3": "#", "4": "$", "5": "%", "6": "^", "7": "&", "8": "*", "9": "(", "0": ")",
        "я": "`", "в": "\\", "е": "~", "р": "|", "т": "[", "ъ": "]", "у": "<", "и": "ѝ", "о": "{", "п": "}",
        "ю": ">",
        "а": "@", "с": "#", "д": "&", "ф": "*", "г": "-", "х": "+", "й": "=", "к": "(", "л": ")",
        "з": "_", "ь": "$", "ц": "\"", "ж": "'", "б": ":", "н": ";", "м": "/",
        ".": "?",
        ",": "!",   // #1613
    ]

    /// A keyboard's letters and their dictionary: Bulgarian for the Bulgarian extension
    /// (`init(extension:)`), and in the Prosper extension and the app's terminal (#692) the
    /// one of its `languages` it switched to (#624).
    ///
    /// ponytail: two hand-written layouts. A third language means a table per layout
    /// (rows, holds, checker language) rather than another case in each switch.
    enum Layout: String, CaseIterable {
        case english, bulgarian

        /// An extension's `PrimaryLanguage` ("bg-BG"); anything else is English.
        init(primaryLanguage: String?) {
            self = primaryLanguage?.hasPrefix("bg") == true ? .bulgarian : .english
        }
        /// The one a keyboard extension's Info.plist names (`NSExtensionAttributes`).
        init(extension bundle: Bundle) {
            let ext = bundle.infoDictionary?["NSExtension"] as? [String: Any]
            let attributes = ext?["NSExtensionAttributes"] as? [String: Any]
            self.init(primaryLanguage: attributes?["PrimaryLanguage"] as? String)
        }

        var rows: [[Key]] { self == .english ? TerminalKeyboard.rows : TerminalKeyboard.bulgarianRows }
        var holdSymbol: [String: String] {
            self == .english ? TerminalKeyboard.holdSymbol : TerminalKeyboard.bulgarianHoldSymbol
        }
        /// The three letter rows, for `Suggestions.neighbors`.
        var letterRows: [[Character]] {
            rows[1...3].map { row in
                row.compactMap { if case .char(let c) = $0 { return Character(c) } else { return nil } }
            }
        }
        /// What the toggle's menu calls it (#624), in its own language.
        var name: String { self == .english ? "English" : "Български" }
        /// The language key's title (#638).
        var short: String { self == .english ? "EN" : "БГ" }
        /// `UIInputViewController.primaryLanguage` while it shows: the host's dictation and
        /// spell checking follow it.
        var primaryLanguage: String { self == .english ? "en-US" : "bg-BG" }
        /// The longest letter row: `place` sizes the shift row's keys to match it.
        var columns: Int { rows[1].count }

        /// The checker language for what this layout types. Nil is no dictionary: no
        /// completions, guesses or autocorrect, and never English's in its place.
        var language: String? {
            switch self {
            case .english: return TerminalKeyboard.language
            case .bulgarian: return TerminalKeyboard.bulgarianSpells ? "bg_BG" : nil
            }
        }
    }

    weak var target: UIKeyInput?
    /// The responder this view is the `inputView` of: the app's terminal. Its input host
    /// pins a required height of its own, measured once at install, unless this view's
    /// height is required; and it posts the new frame (the shortcut bar rides that) only
    /// on `reloadInputViews`. So with a host the height is required and a change reloads.
    /// Nil in the extension, where the keys sit under the bar in the controller's view
    /// and `.required - 1` gives way to the system's transient sizes without a conflict.
    weak var inputHost: UIResponder? {
        didSet {
            heightConstraint.isActive = false   // required ⇄ not can't change while active
            heightConstraint.priority = inputHost == nil ? .required - 1 : .required
            heightConstraint.isActive = true
        }
    }
    /// Raw bytes to the terminal, past `insertText` (which makes multi-byte control text
    /// a paste). Nil in the extension: return then types "\n".
    var sendBytes: (([UInt8]) -> Void)?
    /// Return's title, from the field's return key (`returnTitle(for:)`); nil draws the
    /// `return.left` arrow. The extension sets it, the app never does.
    var returnTitle: String? { didSet { refreshLabels() } }
    /// A globe key before `.`, for the extension when iOS asks for one
    /// (`needsInputModeSwitchKey`: Touch ID iPhones and iPad; Face ID iPhones draw their
    /// own under the keyboard). The app never shows it.
    var showsGlobe = false { didSet { if showsGlobe != oldValue { build() } } }
    /// The emoji key, where `settings.bottomRow` has it: the app's keyboard only. The
    /// extension clears it (#515) and reaches the picker through the toggle's hold menu
    /// instead (#629): every group, or Recents and Frequent only where the picker can't
    /// have a font of its own (`EmojiPicker.full`). Set before the picker's first build.
    var offersEmoji = true { didSet { if offersEmoji != oldValue { build() } } }
    /// The extension's Full Access, its controller's on each appearance: where the picker's
    /// recents are kept (`EmojiRecents.store`, #629). The app's keyboard has the group.
    var fullAccess = true
    /// The app's Keyboard settings: the extension's controller sets them when it appears,
    /// the terminal when it takes focus. A new bottom row rebuilds the caps; a new key size
    /// resizes them; a new theme or accent becomes every view's (`Style.palette`, the
    /// toolbar's `Style.bar`) and redraws what this keyboard drew with another (`restyle`).
    var settings = KeyboardSettings() {
        didSet {
            (Style.palette, Style.bar) = (Style.Palette(settings), Style.Palette.bar(settings))
            if [Style.palette, Style.bar] != drawn { restyle() }
            if settings.numbers != oldValue.numbers { return numbersChanged() }
            if settings.bottomRow != oldValue.bottomRow { build() }
            if settings.keySize != oldValue.keySize { fitHeight(); setNeedsLayout(); rowsChanged?() }
            if settings.numpadHidesToolbar != oldValue.numpadHidesToolbar || settings.toolbarRows != oldValue.toolbarRows { rowsChanged?() }
        }
    }
    /// Numbers: Key may apply (#625): the extension's controller sets it, and the terminal's
    /// since #692, whose bar stays as it is; the keys keep their height (#1501).
    var allowsNumbersKey = false { didSet { if allowsNumbersKey != oldValue { numbersChanged() } } }
    /// No digit row, a 123 key instead (`build`).
    var numbersKey: Bool { allowsNumbersKey && settings.numbers == .key }
    /// The numpad shows in the keys' place (`showNumpad`).
    private(set) var showsNumpad = false
    /// The toolbar's second row with Toolbar Rows: Two (`SuggestionBar.fitRows`, #694), a key row
    /// and gap, 0 with One; Numbers doesn't count (#1501): the keys keep their five rows' height.
    var toolbarRowHeight: CGFloat {
        guard settings.toolbarRows == .two else { return 0 }
        let m = Self.metrics(compact: compact, size: settings.keySize)
        return m.row + m.gap
    }
    /// The bar's height, lent to the keys while it hides on the numpad (`SuggestionBar.fitRows`).
    var lentHeight: CGFloat = 0 { didSet { if lentHeight != oldValue { fitHeight(); setNeedsLayout() } } }
    /// The rows changed what the bar should take: Numbers, the numpad, Key Size, the size class.
    var rowsChanged: (() -> Void)?
    /// After every layout: a new height from the host included. Nil in the extension.
    var laidOut: (() -> Void)?
    /// The palettes the caps were built with (`build`), the toolbar's second, and the bar's
    /// redraw for a new one (#626).
    private var drawn: [Style.Palette] = []
    var restyled: (() -> Void)?

    /// The caps rebuilt in `Style.palette`, the picker dropped till it next opens, the bar told.
    private func restyle() {
        if emojiPicker?.isHidden == true { emojiPicker?.removeFromSuperview(); emojiPicker = nil }
        build()
        restyled?()
    }

    private func numbersChanged() {
        if !numbersKey { showsNumpad = false }
        build()
        fitHeight()
        rowsChanged?()
    }

    /// The numpad in the keys' place, or the keys back (#625): pushed in sideways in
    /// `numpadSwap`, or swapped at once under Reduce Motion. Like the emoji picker's, any
    /// touch the caps were tracking is dropped. With Numbers: Row too, from the hold menu (#650).
    func showNumpad(_ on: Bool, animated: Bool = true) {
        guard on != showsNumpad else { return }
        if on, showsEmoji { showEmoji(false) }   // never both (#629)
        stopRepeat(); stopHold(); tracker.reset()
        showsNumpad = on
        // Back to the letters at once while the bar returns: a slide drew it through the keys (#1830).
        if animated, settings.numpadSlides, on || !settings.numpadHidesToolbar, window != nil, !UIAccessibility.isReduceMotionEnabled {
            let push = CATransition()
            push.type = .push
            push.subtype = on ? .fromRight : .fromLeft
            push.duration = Self.numpadSwap
            push.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(push, forKey: "numpad")
        }
        build()
        fitHeight()
        rowsChanged?()
    }
    static let numpadSwap: TimeInterval = 0.2
    /// The extension's suggestions (`SuggestionBar.attach`): asked before every key, it
    /// can autocorrect the word a separator ends, or take the key itself (true: backspace
    /// undoing an autocorrect) and the keyboard types nothing. Nil in the app.
    var willPress: ((Key) -> Bool)?
    /// After every key, shift included: the extension's bar recomputes. Nil in the app.
    var didPress: (() -> Void)?
    /// Where trackpad steps go, negative left: the app sends arrow keys. Nil moves the
    /// host field's caret through its document proxy (the extension).
    var moveCaret: ((Int) -> Void)?
    /// After each trackpad step, or a line move's first: the extension's suggestions forget
    /// the word they were following, and the bar recomputes. Nil in the app.
    var didMoveCaret: (() -> Void)?
    private(set) var shift = ShiftState()
    /// The letters typed since the last non-letter, lowercase: the prefix touch correction
    /// continues. Backspace drops one, shift keeps it, any other key clears it. Keys from
    /// the shortcut bar bypass this keyboard, so the host calls `resetWord` for them.
    private(set) var word = ""
    /// The words on the terminal now (`screenWords(in:)`), for touch correction: names no
    /// dictionary knows, like hosts, services and branches. In the extension, the user's
    /// learned words and contact names instead (`Suggestions.personalWords`). Read only
    /// for an ambiguous touch, and held only until the next one begins.
    var screenWords: (() -> Set<String>)?
    /// What correction looked up for the current touch, so a finger sliding over an
    /// ambiguous spot doesn't repeat the lookups or the screen read: one is a few ms.
    /// Cleared when a touch begins; the completions, when the word changes.
    private var knownCache: [String: Bool] = [:]
    private var screenCache: Set<String>?
    private var completionsCache: (prefix: String, words: [String])?

    private var caps: [[Cap]] = []
    private let keysArea = UILayoutGuide()
    /// Built the first time the emoji key or the menu's Emoji opens it; showing, it hides the caps.
    private(set) var emojiPicker: EmojiPicker?
    var showsEmoji: Bool { emojiPicker?.isHidden == false }
    /// The picker's search shows (#666): the extension's bar hides and lends it its height (`SuggestionBar.fitRows`).
    var searchesEmoji: Bool { showsEmoji && emojiPicker?.filter != nil }
    /// One generator, kept warm — same pattern as `ShortcutBar`.
    private let haptics = UIImpactFeedbackGenerator(style: .light)
    private let repeater = Repeat()
    private let preview = KeyPreview()
    private weak var previewCap: Cap?
    private var tracker = KeyTouchTracker()
    /// The touch the hold timer is waiting on, and where it is now: only the newest touch
    /// can still be waiting (a new one types the others), so one timer is enough.
    private var holdTimer: Timer?
    private var holdTouch: (id: Int, at: CGPoint)?
    /// The labels are blank: a trackpad touch is down (`refreshLabels`).
    private var blanked = false
    /// The extension's trackpad moves, and the field whose way of counting `walk` learned.
    private var walk = CaretWalk()
    private var walkField: UUID?
    private(set) var walkTimer: Timer?
    private var walkPolls = 0
    /// The 20 ms ticks so far, by `clock`: a toolbar edit times a host's answer from its step
    /// by them, and the walk its wait for one.
    private(set) var ticks = 0
    /// The time, in seconds, for `ticks`: a poll on a busy main thread comes late and counts
    /// the ticks it missed (#553 QA: after a long edit the kit polled 3-4 times slower than
    /// the timer, and waits counted in polls held the toolbar 3-6 s). nil: a tick a poll.
    var clock: (() -> TimeInterval)?
    private var polled: TimeInterval?
    /// A line move asked for hasn't sent anything yet (`line`).
    private var lineAsked = false
    /// What runs on each poll once the walk is idle, till it returns true: the rest of a toolbar
    /// edit (`caret(_:then:)`, `wait`). A key, a touch, a move or the poll limit drops it.
    private var landed: (() -> Bool)?
    /// A toolbar edit's step pair under way (`caret(away:back:then:)`), till its step back
    /// lands: the step away, the units the two have sent, and a toolbar press held till then.
    private var pair: (steps: Int, units: Int, next: (() -> Void)?)?
    /// What runs on each poll (`landed`) holds a toolbar press, kept till then (`holding`).
    private var holds = false, heldPress: (() -> Void)?
    /// The field a toolbar press found (`finish`, `field`): its edit, and every press held
    /// behind it, writes there only (`writable`).
    private var editField: UUID?
    /// A toolbar edit's code is running: a press's, a held one's, or what runs on a poll.
    private var acting = 0
    /// A toolbar edit or a caret walk under way: its code running, or a poll waiting on the
    /// host (`walkTimer`). Auto-save reads no clip till it ends (`SuggestionBar.saveCopy`, #699).
    var editing: Bool { acting > 0 || walkTimer != nil }
    /// The context a poll last read, the tick it or the edit's own writes last showed a new
    /// one at, the tick a poll last read a new one at, the ticks a toolbar edit last wrote at
    /// and first wrote at since that read (`wrote`), and the tick a new one ended a silence at
    /// (`pollCaret`).
    private var hostShows: [String?] = [], shownAt = 0, answeredAt = 0, wroteAt = 0, owedAt: Int?, woke = Int.min / 2
    private var heightConstraint: NSLayoutConstraint!
    private var keysHeightConstraint: NSLayoutConstraint!
    private var compact: Bool { traitCollection.verticalSizeClass == .compact }

    /// Rebuilt in place on a switch (#624), its lexicon loaded, `layoutChanged` told.
    var layout: Layout {
        didSet {
            guard layout != oldValue else { return }
            knownCache = [:]; completionsCache = nil
            build()
            emojiPicker?.layout = layout   // its search's keys and words (#666)
            _ = Self.dictionaryKnows("te", language: layout.language)
            layoutChanged?(layout)
        }
    }
    /// What the Prosper extension and the terminal switch between (#624, #692): the Languages setting. Under two,
    /// the toggle's menu has no language and the bottom row no language key (#638).
    var languages: [Layout] = [] { didSet { if languages != oldValue { build() } } }
    /// What the language key switches to: the one after `layout`, wrapping. Nil under two.
    var nextLanguage: Layout? {
        guard languages.count > 1 else { return nil }
        return languages[((languages.firstIndex(of: layout) ?? -1) + 1) % languages.count]
    }
    /// The layout switched: the bar's suggestions follow (`SuggestionBar.attach`).
    var layoutChanged: ((Layout) -> Void)?

    init(layout: Layout = .english) {
        self.layout = layout
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: Self.tallest), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        isMultipleTouchEnabled = true
        addLayoutGuide(keysArea)
        heightConstraint = heightAnchor.constraint(equalToConstant: Self.height)
        heightConstraint.priority = .required - 1
        keysHeightConstraint = keysArea.heightAnchor.constraint(equalToConstant: Self.keysHeight)
        NSLayoutConstraint.activate([
            keysArea.topAnchor.constraint(equalTo: topAnchor),
            keysArea.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            keysArea.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
            keysHeightConstraint,
            heightConstraint,
        ])
        fitHeight()
        build()
        _ = Self.dictionaryKnows("te", language: layout.language)   // loads the lexicon now
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    var enableInputClicksWhenVisible: Bool { true }

    /// The height follows the size class: rotation, or the extension's traits arriving.
    /// (`traitCollectionDidChange`: `registerForTraitChanges` is iOS 17.)
    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if previous?.verticalSizeClass != traitCollection.verticalSizeClass { fitHeight(); setNeedsLayout(); rowsChanged?() }
    }

    private func fitHeight() {
        keysHeightConstraint.constant = Self.keysHeight(compact: compact, size: settings.keySize)
            + lentHeight
        let height = keysHeightConstraint.constant + bottomInset
        guard height != heightConstraint.constant else { return }
        heightConstraint.constant = height
        // Deferred, out of the layout pass that changed the traits.
        // ponytail: the host drops a reload while the keyboard still animates (rising,
        // rotating). Rotation is covered by the app's `kbChange`; a pad change mid-rise
        // isn't, and nothing makes one today. Reload again after the animation if it does.
        if inputHost?.isFirstResponder == true {
            DispatchQueue.main.async { [weak self] in self?.inputHost?.reloadInputViews() }
        }
    }

    /// What a key does. The touch tracker's presses land here; so do the tests'.
    func press(_ key: Key) {
        defer { didPress?() }
        settle()
        landed = nil
        if ![.shift, .globe, .emoji, .numbers, .language].contains(key) { walk.edited() }   // #965
        // The numpad types as it is (#625): only backspace asks, to undo an autocorrect.
        if !showsNumpad || key == .backspace, willPress?(key) == true {
            // ponytail: the text is no longer what the keys typed (an undone autocorrect),
            // so touch correction starts afresh rather than guess it back.
            word = ""
            autoCapitalize()
            return
        }
        switch key {
        case .char(let c) where c.first?.isLetter == true: word += c.lowercased()
        case .backspace: _ = word.popLast()
        case .shift: break
        default: word = ""
        }
        switch key {
        case .char(let c):
            let letter = c.first?.isLetter == true
            target?.insertText(shifted(c))
            if letter, shift.mode == .once { shift.typedLetter(); refreshLabels() }
        case .space: target?.insertText(" ")
        case .ret: if let sendBytes { sendBytes(Self.newlineBytes) } else { target?.insertText("\n") }
        case .backspace: target?.deleteBackward()
        case .shift:
            shift.tap(at: CACurrentMediaTime(), locks: settings.capsLock)
            refreshLabels()
            return   // the user's shift: auto-capitalization doesn't undo it
        case .globe: return   // its cap acts on its own; the tracker never yields it (`nearest`)
        case .emoji: showEmoji(true)
        case .numbers: showNumpad(!showsNumpad)
        case .language: if let next = nextLanguage { layout = next }
        }
        autoCapitalize()
    }

    /// The picker in place of the caps, or the caps back. Whatever touch the caps were
    /// tracking is dropped, so none types after the swap. Opened over the numpad (the
    /// menu's Emoji, #629) it closes the numpad, so ABC goes back to the letters and a bar
    /// hidden for the numpad comes back.
    func showEmoji(_ on: Bool) {
        if on { showNumpad(false, animated: false) }
        if on, emojiPicker == nil {
            let picker = EmojiPicker(inApp: offersEmoji)
            picker.pick = { [weak self] e in self?.typeEmoji(e) }
            picker.delete = { [weak self] in self?.feedback(); self?.press(.backspace) }
            picker.letters = { [weak self] in self?.feedback(); self?.showEmoji(false) }
            picker.searched = { [weak self] in self?.rowsChanged?() }
            picker.layout = layout
            addSubview(picker)
            emojiPicker = picker
        }
        if on { emojiPicker?.fullAccess = fullAccess; emojiPicker?.reload() } else { emojiPicker?.search(false) }
        stopRepeat(); stopHold(); tracker.reset(); refreshPressed()
        if blanked { refreshLabels() }
        emojiPicker?.isHidden = !on
        caps.joined().forEach { $0.isHidden = on }
        setNeedsLayout()
    }

    /// A picker cell: typed the way a `.char` key types, then the word and the double
    /// space's history start afresh, so no emoji ever counts as a letter or a digit
    /// (Swift calls Ⓜ️ a letter and 1️⃣ a number).
    private func typeEmoji(_ e: String) {
        feedback()
        press(.char(e))
        resetWord()
    }

    /// A trackpad step of `offset` characters, negative left: in a host field, through
    /// `walk`, so it never stops inside one. The word touch correction continues ends here,
    /// as it does at an arrow key (`resetWord`).
    func caret(_ offset: Int) {
        settle()
        send(offset)
    }

    private func send(_ offset: Int) {
        landed = nil
        if let moveCaret {
            moveCaret(offset)
        } else {
            walkOn(offset)
        }
        caretMoved()
    }

    /// A step of `offset`, then `then` once the walk has landed it: a toolbar edit's deletes
    /// after its move (`SuggestionBar.edit`). The edit changes the text the walk last saw, so
    /// the walk starts afresh after it. A toolbar press till then is held (`holding`).
    func caret(_ offset: Int, then: @escaping () -> Void) {
        caret(offset)
        landed = holding { [weak self] in self?.walk.drop(); then(); return true }
        if walk.idle { runLanded() }
    }

    /// `check`, a toolbar press held till it passes and going then (`finish`), after what
    /// `check` sent, so a toolbar edit's walk, steps and deletes all go before the next press's
    /// (#553 QA: a quick second dd, reading the context mid-way, dropped the first's deletes
    /// and took the line it left the caret on).
    private func holding(_ check: @escaping () -> Bool) -> () -> Bool {
        holds = true
        return { [weak self] in
            guard let self else { return true }
            let next = self.heldPress
            self.holds = false
            self.heldPress = nil
            guard check() else { self.holds = true; self.heldPress = next; return false }
            self.then({}, next)
            return true
        }
    }

    /// A step of `offset` and, once it lands, back unless `back` says no, then `then` once
    /// that lands: a toolbar edit looking for a fresh context (`SuggestionBar.rewindow`).
    /// Till then the caret is off where the edit left it, so nothing else may act on it: a
    /// key, a touch or a move first sends back the units the pair sent (`settle`), which the
    /// host applies before what follows; a toolbar press, which reads the context, waits for
    /// the pair to land back and goes after `then` (`finish`). (#553 QA: a second ctrl-u in
    /// Safari dropped the step back and took the space after the caret.)
    func caret(away offset: Int, back: @escaping () -> Bool?, then: @escaping () -> Void) {
        pair = (offset, 0, nil)   // none under way: an edit's steps go from what runs on a poll
        send(offset)
        landed = { [weak self] in
            guard let self, let p = self.pair else { return true }
            self.walk.drop()
            guard let b = back() else { return false }   // asked again on the next poll
            guard b else { self.pair = nil; self.then(then, p.next); return true }
            self.send(-p.steps)
            self.landed = { [weak self] in
                let next = self?.pair?.next
                self?.pair = nil
                self?.walk.drop()
                self?.then(then, next)
                return true
            }
            return true
        }
        if walk.idle { runLanded() }
    }

    /// `then`, and a toolbar press held till then after it, held again by what `then` started.
    private func then(_ then: () -> Void, _ next: (() -> Void)?) {
        then()
        if let next { finish(next) }
    }

    /// `act` now, or once a step pair under way has landed back (`caret(away:back:then:)`), or
    /// what holds it has (`holding`).
    /// A press records its field (`editField`); one held goes only in that field.
    func finish(_ act: @escaping () -> Void) {
        if pair != nil { pair?.next = act; return }
        if holds { heldPress = act; return }
        if acting == 0 {
            editField = (target as? UITextDocumentProxy).flatMap(Self.field)
            shownAt = ticks; wroteAt = ticks; owedAt = nil
        } else if !writable() { return }
        acting += 1
        act()
        acting -= 1
    }

    /// The field's `documentIdentifier`, nil where the host has none, as mid-way through a
    /// focus change: read through KVC, since UIKit declares it a UUID and Swift traps on the
    /// nil it then returns (#569 QA: Safari, a tap into another field during delete all).
    static func field(_ doc: UITextDocumentProxy) -> UUID? {
        (doc as? NSObject)?.value(forKey: "documentIdentifier") as? UUID
    }

    /// A step pair under way is dropped: the units it sent go back first, unseen. So is a
    /// press held.
    private func settle() {
        if fieldLeft { leave() }
        holds = false
        heldPress = nil
        guard let p = pair else { return }
        pair = nil
        if p.units != 0 { (target as? UITextDocumentProxy)?.adjustTextPosition(byCharacterOffset: -p.units); guessed = nil }
        walk.drop()
    }

    /// A toolbar edit under way, or a press held, in a field the host no longer serves: another,
    /// or none, since the press (`editField`; #569 QA: after a tap into another field mid-edit,
    /// delete all's and dd's deletes, steps and held presses went on there). A poll checks it
    /// first (`pollCaret`), a key or a move too (`settle`), and each write an edit makes again
    /// (`writable`).
    private var fieldLeft: Bool {
        (acting > 0 || landed != nil || pair != nil || holds)
            && (target as? UITextDocumentProxy).flatMap(Self.field) != editField
    }

    /// A toolbar edit's write (a delete, an insert, a move) may go: the host still serves the
    /// press's field. Else the edit and every press it holds are dropped, and so is every
    /// write the rest of its code tries, the field being the press's no more.
    func writable() -> Bool {
        guard fieldLeft else { return true }
        leave()
        return false
    }

    /// The edit and every press it holds are dropped, nothing sent back: the units a step pair
    /// sent went to the field the host no longer serves.
    private func leave() {
        holds = false
        heldPress = nil
        pair = nil
        landed = nil
        walk = CaretWalk()
        walkField = nil
        walkTimer?.invalidate()
        walkTimer = nil
    }

    /// `check` on each poll from the next, while the walk is idle, till it returns true: a
    /// toolbar edit waiting for the host to show its deletes (`SuggestionBar.deleteBack`), a
    /// toolbar press held till then (`holding`). Dropped as `landed` is; the poll limit
    /// counts from here.
    func wait(_ check: @escaping () -> Bool) {
        landed = holding(check)   // in place of what ran: no step pair under way
        walkPolls = 0
        pollOn()
    }

    /// `landed`, now the walk is idle, kept while it returns false; the timer polls while
    /// anything waits.
    private func runLanded() {
        if let f = landed {
            landed = nil
            acting += 1
            if !f() { landed = f }
            acting -= 1
        }
        if landed == nil, walk.idle {
            walkTimer?.invalidate()
            walkTimer = nil
        } else {
            pollOn()
        }
    }

    private func pollOn() {
        guard walkTimer == nil else { return }
        polled = clock?()
        let t = Timer(timeInterval: 0.02, repeats: true) { [weak self] t in
            if let self { self.pollCaret() } else { t.invalidate() }
        }
        RunLoop.main.add(t, forMode: .common)
        walkTimer = t
    }

    /// A trackpad move of `lines` lines, negative up: in a host field only, through `walk`.
    /// The app ignores it, since a shell's up and down are history, not lines. The word
    /// ends once the move sends something, so one with nowhere to go ends nothing.
    func line(_ lines: Int) {
        guard moveCaret == nil, target is UITextDocumentProxy else { return }
        settle()
        landed = nil
        lineAsked = true
        walkOn(lines: lines)
    }

    private func caretMoved() {
        word = ""
        autoCapitalize()
        didMoveCaret?()
    }

    /// `steps` and `lines` more for `walk`, and what it can send now; polls the host's
    /// context until the walk is idle, or 0.3 s pass without a move landing.
    private func walkOn(_ steps: Int = 0, lines: Int = 0) {
        guard let doc = target as? UITextDocumentProxy, writable() else { return }
        // Another field, on a poll too, drops the walk: nothing more of it goes there (#569: a
        // trackpad drag's rest moved the caret from where a tap into the next field put it).
        if Self.field(doc) != walkField {
            walkField = Self.field(doc)
            walk = CaretWalk()
            lateBy = 0; moveShows = nil; moved = []; guessed = nil
        }
        walk.wrap = wrapGuess
        let units = walk.step(steps, lines: lines, before: doc.documentContextBeforeInput ?? "",
                              after: doc.documentContextAfterInput ?? "", settled: walkPolls >= 3)
        if units != 0 {
            doc.adjustTextPosition(byCharacterOffset: units)
            let owed = moved
            wrote()
            moveShows = [doc.documentContextBeforeInput, doc.documentContextAfterInput]
            guessed = moveShows
            moved = owed + [(ticks, moveShows ?? [])]
            pair?.units += units
            walkPolls = 0
            if lineAsked { lineAsked = false; caretMoved() }
        }
        if walk.idle { runLanded() } else { pollOn() }
    }

    /// A host field's row in Characters, guessed for `walk`, which sees no host layout: the
    /// keyboard's width less a field's usual margins (`fieldInset`), over the mean Character
    /// width of body text at the user's text size but never one under the default (`.large`),
    /// a tenth less since word wrap leaves rows short. nil while too narrow to mean anything.
    ///
    /// ponytail: unsure, it guesses short, as a move staying on its row beats one skipping a
    /// row: a field whose rows hold more (Dynamic Type under large, a fixed font under a size
    /// above it) keeps a move from a row's near end on its row. One holding fewer gets rows too
    /// long, so a move from a row's far end can go two: a font smaller than body, or a field
    /// narrower than the screen less `fieldInset`, as a chat composer with buttons beside it
    /// (Messages' 262 pt, rows of ~31 against 41; the operator's chat app's held 41 and 49).
    /// `fieldInset` and the tenth are the knobs; tune them on device.
    var wrapGuess: Int? {
        let size = traitCollection.preferredContentSizeCategory
        let at = UITraitCollection(traitsFrom: [traitCollection, UITraitCollection(
            preferredContentSizeCategory: size == .unspecified ? .large : max(size, .large))])
        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: at)
        let sample = "the quick brown fox jumps over the lazy dog" as NSString
        let mean = sample.size(withAttributes: [.font: font]).width / CGFloat(sample.length)
        let n = Int((bounds.width - Self.fieldInset) / mean * 0.9)
        return n > 8 ? n : nil
    }
    /// What a host's text field leaves of the screen's width: about 20 pt a side.
    static let fieldInset: CGFloat = 40
    /// Ticks, 200 ms, a poll may read no new context for, or a toolbar edit's write go
    /// unanswered, before the next is a host's answer after a stall (QA's STALL host: 300 ms;
    /// a blocking one answered 150 ms a move behind); and the most an edit holds after one.
    static let stallTicks = 10
    /// Ticks, 100 ms, a toolbar edit holds after it, and after each answer that follows (#575
    /// QA: the field showed the switch 27 ms after the last); and how long before an answer
    /// that ends a stall the edit's last write must have gone (`pollCaret`).
    /// ponytail: a host showing the switch later than that may still take one batch.
    static let wakeTicks = 5

    /// A toolbar edit wrote to the host just now: an answer `stallTicks` past the first write
    /// it owes ends a stall, unless it comes within `wakeTicks` of the last (`pollCaret`).
    func wrote() { wroteAt = ticks; owedAt = owedAt ?? ticks; moveShows = nil; moved = []; guessed = nil }

    /// The most ticks the field took to answer a move of a toolbar edit's on a later poll,
    /// with another context than the one the move showed at once (UIKit's guess), counted
    /// from the first move since the host last showed a new context that it may answer
    /// (`moved`), 60 at most; 0 till it
    /// did: a busy host, whose answers the edit's walks wait for that long
    /// (`SuggestionBar.settled`). Kept till the field changes. `moveShows`: the context the
    /// last move showed at once.
    private(set) var lateBy = 0
    private var moveShows: [String?]?
    /// The context the last move showed at once, UIKit's guess for it; nil after a write, an
    /// unwatched move or a field change. A context other than it is the host's (#688).
    private(set) var guessed: [String?]?
    /// The moves since the host last showed a new context, each with the context it showed at
    /// once (UIKit's guess): an answer is counted from the first whose guess it agrees with
    /// either side, as one disagreeing there was answered before, unseen (#689: a step pair's
    /// answers, its guesses, left QA's UITextView 17 ticks late where it answered in one).
    private var moved: [(at: Int, shows: [String?])] = []

    /// Whether a context `x` may show where the caret was in `y`: each side the same text as
    /// far as both show some, as two windows over it are, of any length; an empty side tells
    /// nothing.
    static func agrees(_ x: [String?], _ y: [String?]) -> Bool {
        let b = x.first.flatMap { $0 } ?? "", a = x.last.flatMap { $0 } ?? ""
        let gb = y.first.flatMap { $0 } ?? "", ga = y.last.flatMap { $0 } ?? ""
        return (b.hasSuffix(gb) || gb.hasSuffix(b)) && (a.hasPrefix(ga) || ga.hasPrefix(a))
    }

    /// The poll timer's tick; tests call it in place of waiting.
    ///
    /// ponytail: polling, not the controller's `textDidChange`, since Safari may send
    /// none; 0.3 s of nothing new is a guess at the slowest host (`CaretWalk.poll`). A
    /// drag past the document's end waits that long before steps back count. A move that
    /// never shows stops the polling after 2 s, still waited on: the next `caret` polls
    /// again, the next touch drops it. An edit dropped there goes no further, but a toolbar
    /// press it held goes then, after the step pair's units came back (#553 QA: a held press
    /// was dropped with the edit).
    func pollCaret() {
        guard !fieldLeft else { return leave() }
        let now = clock?()
        // ponytail: a poll counts 5 ticks at most, so a stalled main thread's first poll after
        // it can't time out a wait before the host's queued answer is read; a host slower
        // than 100 ms a poll still waits longer than its time.
        let n = now.flatMap { now in polled.map { max(1, min(5, Int(((now - $0) / 0.02).rounded()))) } } ?? 1
        polled = now
        walkPolls += 1
        ticks += n
        let doc = target as? UITextDocumentProxy
        let shows = { [doc?.documentContextBeforeInput, doc?.documentContextAfterInput] }
        if let m = moveShows, shows() != m, landed != nil || pair != nil, doc.map(Self.field) == walkField {
            let from = moved.first { Self.agrees(shows(), $0.shows) }?.at ?? moved.first?.at ?? ticks
            lateBy = min(max(lateBy, ticks - from), 60)
            moveShows = shows()
        }
        if shows() != hostShows {
            moved = []
            // A stall's end: the first new context after `stallTicks` of none, the edit's own
            // writes' counted, or after the edit's first write since the last went unanswered
            // `stallTicks`, its last `wakeTicks` or more before (#575 QA r2: ctrl-u's step pair,
            // sent mid-stall 125 ms before its end, showed UIKit's guess as a new context, and
            // the next 300-Character batch went 41 ms after the host's answer, unheld). A host
            // blocking 150 ms a move answers within `stallTicks` of the write it owes; Safari,
            // its step's guess for an answer, within `wakeTicks` of the step back after it.
            if ticks - shownAt > Self.stallTicks
                || owedAt.map({ ticks - $0 > Self.stallTicks }) == true && ticks - wroteAt >= Self.wakeTicks { woke = ticks }
            hostShows = shows(); shownAt = ticks; answeredAt = ticks; owedAt = nil
        }
        // A host answering after a stall may yet take a tap queued in it, after the answers it
        // owed and ahead of what the edit sends next, before the keyboard sees the field change:
        // the edit holds till `wakeTicks` pass without another answer, `stallTicks` at most, so
        // a poll's field check sees it first (#575 QA: STALL, delete all's batch, sized from the
        // host's answer 8 ms before, went to the field a tap 1.1 s before had switched to).
        // ponytail: a host taking such a tap at a stall's end owing no answer shows nothing
        // first, and a write the edit sends right then, on a timeout or after its own last one,
        // still goes there; so may one after a stall that ends within `wakeTicks` of the
        // edit's last write, or `stallTicks` of both its first unanswered one and the last
        // context shown, its own writes' too: a press or a step mid-stall, near its end.
        // One batch at most: up to a context window, QA's ~300 Characters on a long line. A cap
        // on batch size is the lever if that's too much.
        if landed != nil || pair != nil, ticks - woke <= Self.stallTicks, ticks - answeredAt < Self.wakeTicks { return }
        if walk.idle, landed != nil {
            runLanded()   // an edit waiting on the host (`wait`): no move to step
        } else {
            walk.poll(n)   // the host clamped at the document's end, or never showed it
            walkOn()
        }
        if shows() != hostShows { hostShows = shows(); shownAt = ticks }   // its own writes': no answer
        guard walkPolls >= 100 else { return }   // 2 s: a move that never shows waits for the next `caret`
        walkPolls = 0
        let next = pair?.next ?? heldPress
        settle()
        landed = nil
        walkTimer?.invalidate()
        walkTimer = nil
        acting += 1
        next?()
        acting -= 1
    }

    /// Shift on at a sentence start, off elsewhere, when the target is a host app's text
    /// field that asks for it, and only with Auto-Capitalization on: the extension's. The
    /// app's target, the terminal, isn't a document proxy, so it never auto-capitalizes.
    /// `press` calls it after every key; the extension's controller also does when the
    /// field or the selection changes.
    func autoCapitalize() {
        guard let doc = target as? UITextDocumentProxy else { return }
        let on = settings.autoCapitalization
            && Self.shouldCapitalize(before: doc.documentContextBeforeInput, type: doc.autocapitalizationType ?? .none)
        let before = shift
        shift.autoShift(on)
        if shift != before { refreshLabels() }
    }

    /// Whether the next letter starts capitalized, given the text before the cursor and
    /// the field's autocapitalization: at the start of the field, after a newline, and
    /// (sentences) after `. ` `? ` `! ` (closing quotes and brackets
    /// between them allowed) or (words) after any space. Nil text is the start.
    static func shouldCapitalize(before text: String?, type: UITextAutocapitalizationType) -> Bool {
        let text = text ?? ""
        switch type {
        case .allCharacters: return true
        case .words: return text.last.map { $0.isWhitespace } ?? true
        case .sentences:
            guard let last = text.last else { return true }
            if last.isNewline { return true }
            guard last == " " else { return false }
            // A closing quote or bracket after the stop still ends the sentence: `"hi." `.
            let rest = text.reversed().drop { $0 == " " }.drop { "\"')]”’".contains($0) }
            guard let end = rest.first else { return true }   // only spaces before it
            return end.isNewline || ".?!".contains(end)
        default: return false
        }
    }

    /// A field whose value isn't prose, so nothing may rewrite what's typed (no
    /// autocorrect): URLs, email, web search, number and phone pads.
    static func isValueField(_ type: UIKeyboardType) -> Bool {
        switch type {
        case .URL, .emailAddress, .webSearch, .numberPad, .asciiCapableNumberPad, .decimalPad,
             .phonePad, .namePhonePad: return true
        default: return false
        }
    }

    /// Return's title for a host field's return key type; nil keeps the arrow.
    static func returnTitle(for type: UIReturnKeyType) -> String? {
        switch type {
        case .go: return "go"
        case .google, .yahoo, .search: return "search"
        case .join: return "join"
        case .next: return "next"
        case .route: return "route"
        case .send: return "send"
        case .done: return "done"
        case .emergencyCall: return "emergency"
        case .continue: return "continue"
        default: return nil
        }
    }

    // MARK: - Caps

    /// Shared with the extension's `SuggestionBar`, its toolbar and panels, so they match the
    /// keys. The colours are the theme's (#626): `palette`, the settings the last keyboard
    /// took (`settings`), first read from the App Group.
    enum Style {
        static var palette = Palette(.current())
        /// The toolbar's caps, its toggle and lit modifiers: the Toolbar theme's (#642).
        static var bar = Palette.bar(.current())
        /// Letters, space and the numpad's digits: the raised caps.
        static var key: UIColor { palette.key }
        static var keyPressed: UIColor { palette.keyPressed }
        /// Shift, delete and the digit row.
        static var special: UIColor { palette.special }
        static var specialPressed: UIColor { palette.specialPressed }
        /// The toolbar's caps, the menu's tiles, the panels' cards: `special`, white in Light.
        static var surface: UIColor { palette.surface }
        static var surfacePressed: UIColor { palette.surfacePressed }
        /// Behind the extension's bar and keys (`SuggestionBar.host`): its own in light apps too.
        static var backdrop: UIColor { palette.backdrop }
        static var label: UIColor { palette.label }
        static var hint: UIColor { palette.hint }             // secondary label
        /// A cap's border and the panels' separators.
        static var hairline: UIColor { palette.hairline }
        /// The accent (`KeyboardSettings.accent`), its gradient's end on a filled cap
        /// (`wash`), and a label on it.
        static var accent: UIColor { palette.accent }
        static var onAccent: UIColor { palette.onAccent }
        static var wash: [CGColor] { palette.wash }
        /// The toolbar's and the panels' glyphs.
        static var icon: UIColor { palette.icon }
        static let radius: CGFloat = 8
        static let hintFont = UIFont.systemFont(ofSize: 10)
        static let letterFont = UIFont.systemFont(ofSize: 22)
        static let wordFont = UIFont.systemFont(ofSize: 16)
        static let symbol = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)

        struct Palette: Equatable {
            var key, keyPressed, special, specialPressed, surface, surfacePressed, backdrop, label, hint, hairline, icon: UIColor
            var accent = UIColor.clear, accentEnd = UIColor.clear, onAccent = UIColor.white
            var style = UIUserInterfaceStyle.dark
            /// A Mac theme's blue (#642): caps outlined 1 pt in it at 55% (`border`), and on a
            /// dark one haloed in it (`glow`), the old neon toolbar's look.
            var neon: UIColor?
            /// A cap's outline: the hairline, or the neon's.
            var border: UIColor { neon?.withAlphaComponent(0.55) ?? hairline }
            var glow: UIColor? { style == .dark ? neon : nil }
            var wash: [CGColor] { [accent.cgColor, accentEnd.cgColor] }
            /// `wash` as an image to stretch over a cap (`UIBackgroundConfiguration.image`).
            var washImage: UIImage {
                let g = CAGradientLayer()
                g.colors = wash
                g.frame = CGRect(x: 0, y: 0, width: 1, height: 36)
                return UIGraphicsImageRenderer(bounds: g.bounds).image { g.render(in: $0.cgContext) }
            }

            static let dark = Palette(key: UIColor(hex: 0x2B2D34), keyPressed: UIColor(hex: 0x3B3E47),
                                      special: UIColor(hex: 0x1D1F25), specialPressed: UIColor(hex: 0x2B2D34),
                                      backdrop: UIColor(hex: 0x101115), label: UIColor(hex: 0xF2F3F5),
                                      hint: UIColor(white: 1, alpha: 0.55), hairline: UIColor(white: 1, alpha: 0.07))
            static let light = Palette(key: .white, keyPressed: UIColor(hex: 0xADB1BA),
                                       special: UIColor(hex: 0xADB1BA), specialPressed: .white,
                                       backdrop: UIColor(hex: 0xD1D4DA), label: UIColor(hex: 0x111111),
                                       hint: UIColor(white: 0, alpha: 0.5), hairline: UIColor(white: 0, alpha: 0.06),
                                       surface: UIColor(hex: 0xFFFFFF),   // not .white: a table maps that to its own dynamic colour
                                       surfacePressed: UIColor(hex: 0xE4E6EA), style: .light)
            static let black = Palette(key: UIColor(hex: 0x1C1C1E), keyPressed: UIColor(hex: 0x2C2C2E),
                                       special: UIColor(hex: 0x121214), specialPressed: UIColor(hex: 0x1C1C1E),
                                       backdrop: .black, label: UIColor(hex: 0xF2F3F5),
                                       hint: UIColor(white: 1, alpha: 0.55), hairline: UIColor(white: 1, alpha: 0.07))

            init(key: UIColor, keyPressed: UIColor, special: UIColor, specialPressed: UIColor, backdrop: UIColor,
                 label: UIColor, hint: UIColor, hairline: UIColor, surface: UIColor? = nil, surfacePressed: UIColor? = nil,
                 style: UIUserInterfaceStyle = .dark) {
                (self.key, self.keyPressed, self.special, self.specialPressed) = (key, keyPressed, special, specialPressed)
                (self.surface, self.surfacePressed) = (surface ?? special, surfacePressed ?? specialPressed)
                (self.backdrop, self.label, self.hint, self.hairline, self.style) = (backdrop, label, hint, hairline, style)
                icon = label.withAlphaComponent(0.85)
            }

            /// The keys': the Keys theme's.
            init(_ settings: KeyboardSettings) { self.init(settings.theme, accent: settings.accent) }
            /// The toolbar's: its own theme, or the keys' with Match keys (#642).
            static func bar(_ settings: KeyboardSettings) -> Palette {
                Palette(settings.toolbarTheme ?? settings.theme, accent: settings.accent)
            }

            init(_ theme: KeyboardSettings.Theme, accent lit: KeyboardSettings.Accent) {
                switch theme {
                case .dark: self = .dark
                case .light: self = .light
                case .black: self = .black
                default:
                    // A Mac theme (#642): its cards for caps, its own blue for the accent.
                    let mac = KeyboardSettings.Theme.mac[theme]!
                    let c = mac.hex.map { UIColor(hex: $0) }
                    let (blue, blueBright, bgBottom, sidebar, card, cardHi) = (c[0], c[1], c[6], c[7], c[8], c[9])
                    // A light one presses darker (#655): its cardHi is barely off the card and a
                    // special key went lighter, to the card; a fifth of the text's colour goes in.
                    let ink = { (fill: Int) in UIColor(hex: [16, 8, 0].reduce(UInt32(0)) { rgb, shift in
                        let (f, t) = (Double(mac.hex[fill] >> shift & 0xFF), Double(mac.hex[10] >> shift & 0xFF))
                        return rgb | UInt32((f * 0.8 + t * 0.2).rounded()) << shift
                    }) }
                    self.init(key: card, keyPressed: mac.light ? ink(8) : cardHi, special: sidebar,
                              specialPressed: mac.light ? ink(7) : card, backdrop: bgBottom, label: c[10],
                              hint: c[11], hairline: c[11].withAlphaComponent(0.2),
                              surface: card, surfacePressed: cardHi, style: mac.light ? .light : .dark)
                    (accent, accentEnd, onAccent, icon, neon) = (blue, blue, bgBottom, blueBright, blue)
                    return
                }
                let ends: (UInt32, UInt32)
                switch lit {
                case .violet: ends = (0x8B7CFF, 0x5E8BFF)
                case .blue: ends = (0x4C8DFF, 0x2F6BFF)
                case .pink: ends = (0xFF5FA2, 0xE5408A)
                case .orange: ends = (0xFF9F43, 0xFF7A30)
                case .green: ends = (0x34D399, 0x10B981)
                case .none:   // the labels' colour, on the backdrop's
                    (accent, accentEnd, onAccent) = (label, label.withAlphaComponent(0.85), backdrop)
                    return
                }
                (accent, accentEnd) = (UIColor(hex: ends.0), UIColor(hex: ends.1))
                // #952: white is under 3:1 on these (pink 2.8, orange 2.0, green 1.9): Dark's backdrop ink.
                if [.pink, .orange, .green].contains(lit) { onAccent = UIColor(hex: 0x101115) }
            }
        }
    }

    /// Under `SuggestionBar.host` the host view paints the backdrop and the keyboard none: its
    /// fill would cut the toolbar caps' glow off in a line at the bar's bottom edge (#642).
    var hosted = false { didSet { backgroundColor = hosted ? .clear : Style.backdrop } }

    private func build() {
        drawn = [Style.palette, Style.bar]
        overrideUserInterfaceStyle = Style.palette.style
        (hosted ? superview : self)?.backgroundColor = Style.backdrop   // the app's too, over the system's (#626)
        hidePreview()
        caps.joined().forEach { $0.removeFromSuperview() }
        var rows = layout.rows
        rows[rows.count - 1] = settings.bottomRow.filter { offersEmoji || $0 != .emoji }
        if showsGlobe { rows[rows.count - 1].insert(.globe, at: 0) }
        if nextLanguage != nil { rows[rows.count - 1].insert(.language, at: 0) }   // between 123 and the globe
        if numbersKey { rows.removeFirst(); rows[rows.count - 1].insert(.numbers, at: 0) }   // where iOS has it
        if showsNumpad { rows = Self.numpadRows }   // ponytail: no globe on it; ABC goes back to it
        caps = rows.map { $0.map(makeCap) }
        caps.joined().forEach { $0.isHidden = showsEmoji }
        refreshLabels()
        setNeedsLayout()
    }

    private func makeCap(_ key: Key) -> Cap {
        let cap = Cap(key: key)
        // Digits take the special keys' dimmer fill, setting the row off from the letters.
        let plain: Bool
        switch key {
        case .char(let c): plain = showsNumpad || c.first?.isNumber != true
        case .space: plain = true
        default: plain = false
        }
        cap.fill = plain ? Style.key : Style.special
        cap.pressedFill = plain ? Style.keyPressed : Style.specialPressed
        if key == .ret { cap.wash() }   // the accent's (#626)
        cap.accessibilityTraits = .keyboardKey
        if key == .globe {
            // The one cap that takes its own touches: `handleInputModeList` wants a
            // control's touch events, to switch on a tap and list keyboards on a hold.
            // A nil target sends it up the responder chain to the extension's
            // UIInputViewController. VoiceOver's activate falls back to a real tap.
            cap.isUserInteractionEnabled = true
            cap.addTarget(nil, action: #selector(UIInputViewController.handleInputModeList(from:with:)),
                          for: .allTouchEvents)
        } else {
            cap.activate = { [weak self] in self?.press(key) }
        }
        if case .char(let c) = key, let symbol = activeHolds[c] {
            cap.hint.text = symbol
            cap.hint.font = Style.hintFont
            cap.hint.textColor = Style.hint
            // VoiceOver can't hold a key: the symbol is the cap's action instead.
            cap.accessibilityCustomActions = [UIAccessibilityCustomAction(name: symbol) { [weak self] _ in
                self?.press(.char(symbol)); return true
            }]
        }
        addSubview(cap)
        return cap
    }

    // MARK: - Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { feed(touches, .began) }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { feed(touches, .moved) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { feed(touches, .ended) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { feed(touches, .cancelled) }

    /// Whether a touch that hit-tested to `view` is the tracker's. Not `=== self`: UIKit
    /// puts its own content views inside a UIInputView, so key touches land on those. Only
    /// a control (the globe cap) takes its own touches.
    static func feeds(_ view: UIView?) -> Bool { !(view is UIControl) }

    private func feed(_ touches: Set<UITouch>, _ phase: UITouch.Phase) {
        let byID = Dictionary(uniqueKeysWithValues: touches.filter { Self.feeds($0.view) }.map { (Int(bitPattern: ObjectIdentifier($0)), $0) })
        for id in Self.inputOrder(byID.map { ($0.key, $0.value.timestamp) }) {
            track(phase, id: id, at: byID[id]!.location(in: self))
        }
    }

    /// Oldest first. Touches from one event share a timestamp and a Set has no order, so
    /// ties break on the touch id: the same touches always go in the same order.
    static func inputOrder(_ touches: [(id: Int, timestamp: TimeInterval)]) -> [Int] {
        touches.sorted { ($0.timestamp, $0.id) < ($1.timestamp, $1.id) }.map(\.id)
    }

    /// One touch event, `at` in this view's coordinates. The UIKit overrides call it;
    /// so do the tests, which can't make UITouches.
    func track(_ phase: UITouch.Phase, id: Int, at point: CGPoint) {
        // The picker's touches are its own; the hidden caps under them type nothing.
        if showsEmoji { return }
        switch phase {
        case .began:
            if tracker.isTrackpad { return }   // a second finger on the trackpad: ignored
            settle()
            landed = nil
            if !walk.idle { walkOn() }   // a last look for a split before typing
            walk.drop()
            lineAsked = false
            knownCache = [:]; screenCache = nil
            feedback()
            // Only the app's pad lies over the home gesture; the extension's is plain keyboard.
            let bottomRow = bottomInset == Self.bottomPadding ? caps.last?.map(\.frame.maxY).max() ?? .infinity : .infinity
            perform(tracker.began(id, key(at: point), at: point, belowKeys: point.y > bottomRow))
            stopHold()
            if tracker.previewKey != nil || tracker.held.last == .space { startHold(id, at: point) }
        case .moved:
            perform(tracker.moved(id, key(at: point), at: point))
            if holdTouch?.id == id { holdTouch?.at = point }
        case .ended:
            perform(tracker.moved(id, key(at: point), at: point))
            // Lifted on the globe, which takes its own touches: the key it slid from types nothing.
            let onOwnCap = caps.joined().contains { $0.key == .globe && $0.frame.contains(point) }
            perform(tracker.ended(id).filter { if case .press = $0 { !onOwnCap } else { true } })
            if holdTouch?.id == id { stopHold() }
        case .cancelled:
            perform(tracker.cancelled(id, at: point))   // only how far it traveled matters
            if holdTouch?.id == id { stopHold() }
        default:
            return
        }
        if blanked, !tracker.isTrackpad { trackpadEnded() }
        refreshPressed()
    }

    /// The trackpad finger lifted: the labels come back as they were, shift's included.
    /// The extension's bar and shift read the moved caret's text again a moment later.
    ///
    /// ponytail: a proxy may still report the text around the old caret right after
    /// `adjustTextPosition`, and Safari sends no `selectionDidChange`; one re-read 0.1 s
    /// on is a guess at the host's lag. Re-read on the next `textDidChange` if it lags more.
    private func trackpadEnded() {
        refreshLabels()
        guard target is UITextDocumentProxy else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.autoCapitalize()
            self?.didPress?()
        }
    }

    /// The key nearest where `point` aims (`aimed`), so the gaps, margins and the strip
    /// under the bottom row all belong to a key, unless `corrected` moves it to a neighbor
    /// that continues the word. Began, moved and the preview all ask here, so they agree.
    func key(at point: CGPoint) -> Key {
        let keys = caps.joined().map { ($0.key, $0.frame) }
        let point = aimed(point)
        func known(_ s: String) -> Bool {
            if let known = knownCache[s] { return known }
            var known = Self.dictionaryKnows(s, language: layout.language)
                || ShellWords.all.contains { $0.hasPrefix(s) }
            if !known {   // the screen last, and only if the dictionaries don't settle it
                if screenCache == nil { screenCache = screenWords?() ?? [] }
                known = screenCache!.contains { $0.hasPrefix(s) }
            }
            knownCache[s] = known
            return known
        }
        // The dictionary's completions of the word, most likely first (it lists 20): each one
        // `s` starts counts 1 / its rank. One past those, or only the shell or screen's, a little.
        func likely(_ s: String) -> Double {
            if completionsCache?.prefix != word {
                completionsCache = (word, Suggestions.completions(word, language: layout.language).map { $0.lowercased() })
            }
            let w = completionsCache!.words.enumerated().filter { $0.element.hasPrefix(s) }
                .map { 1 / Double($0.offset + 1) }.reduce(0, +)
            return w > 0 ? w : known(s) ? 0.025 : 0
        }
        // #945: the word so far is a whole one: the dictionary's, a shell word or one on the screen.
        func complete(_ s: String) -> Bool {
            if Suggestions.spelled(s, language: layout.language) || ShellWords.all.contains(s) { return true }
            if screenCache == nil { screenCache = screenWords?() ?? [] }
            return screenCache!.contains(s)
        }
        return Self.corrected(nearest(at: point), at: point, keys: keys, prefix: word, known: known, likely: likely,
                              complete: complete)
    }

    /// The key nearest `point`, uncorrected: what a hold converts. Never the globe: a
    /// touch beside its cap goes to the next key over, since only the cap can open the
    /// keyboard list.
    private func nearest(at point: CGPoint) -> Key {
        caps.joined().filter { $0.key != .globe }.min { Self.distance(point, $0.frame) < Self.distance(point, $1.frame) }?.key ?? .space
    }

    /// How far above a touch on the letter rows it aims: thumbs land low.
    ///
    /// ponytail: one fixed lift, not per side or per size class, no Settings slider; 4 pt
    /// because the typo harness (`TypoRateTests`) assumes taps land 4 pt low, so it's an
    /// assumption, not a measurement. Tune it on a device. Settable for tests.
    static var tapLift: CGFloat = 4

    /// Where a touch aims: `tapLift` higher, when both the touch and the lifted point are
    /// nearest a character key on the letter rows. The digit row, the bottom row, shift,
    /// backspace and the strip under the bottom row keep the touch where it is, so a lift
    /// never turns space, shift or backspace into a letter (in landscape the 4 pt row gap
    /// is under the lift), nor a digit into a letter or a letter into a digit.
    private func aimed(_ point: CGPoint) -> CGPoint {
        if showsNumpad { return point }
        let letters = Set(caps.dropFirst(numbersKey ? 0 : 1).dropLast().joined().map(\.key).filter { if case .char = $0 { true } else { false } })
        let lifted = CGPoint(x: point.x, y: point.y - Self.tapLift)
        return letters.contains(nearest(at: point)) && letters.contains(nearest(at: lifted)) ? lifted : point
    }

    /// Start the next word afresh: a key went to the terminal some other way.
    func resetWord() { word = "" }

    /// 0 inside `r`.
    static func distance(_ p: CGPoint, _ r: CGRect) -> CGFloat {
        hypot(max(r.minX - p.x, 0, p.x - r.maxX), max(r.minY - p.y, 0, p.y - r.maxY))
    }

    private func perform(_ effects: [KeyTouchTracker.Effect]) {
        for e in effects {
            switch e {
            case .press(let k): press(k)
            case .startRepeat: startRepeat()
            case .stopRepeat: stopRepeat()
            case .caret(let n): caret(n)
            case .line(let n): line(n)
            case .lineRepeat(let on): if on { startLineRepeat() } else { stopRepeat() }
            }
        }
    }

    /// The pressed look and the preview follow the tracker, not the caps' own tracking.
    private func refreshPressed() {
        let held = tracker.held
        for cap in caps.joined() { cap.isHighlighted = held.contains(cap.key) }
        let cap = tracker.previewKey.flatMap { k in caps.joined().first { $0.key == k } }
        let symbol = tracker.previewSymbol.map(shifted)
        // Character Preview off still shows a hold's symbol, as Apple's still shows its accents.
        // The numpad's keys outsize a bubble, and with the bar hidden it would rise off the view.
        if let cap, !showsNumpad, settings.characterPreview || symbol != nil { showPreview(cap, symbol) } else { hidePreview() }
    }

    /// The holds in force: the layout's, and on the numpad (#1525) only the digits', as on the
    /// digit row, so Numbers: Key keeps ! % ^ and the rest, and ; on the colon, + having its key
    /// (#3313). Its other keys type as they are.
    private var activeHolds: [String: String] {
        guard showsNumpad else { return layout.holdSymbol }
        return layout.holdSymbol.filter { $0.key.first?.isNumber == true }.merging([":": ";"]) { $1 }
    }

    /// `c` as shift types it: a letter uppercased, anything else as is.
    private func shifted(_ c: String) -> String {
        c.first?.isLetter == true && shift.uppercase ? c.uppercased() : c
    }

    /// What every cap shows: blank while a trackpad touch is down, as on Apple's keyboard.
    private func refreshLabels() {
        blanked = tracker.isTrackpad
        for cap in caps.joined() {
            var title: String?, image: String?, label: String
            switch cap.key {
            case .char(let c):
                let s = shifted(c)
                title = s; label = s
            case .shift:
                switch shift.mode {
                case .off: image = "shift"; label = "shift"
                case .once: image = "shift.fill"; label = "shift on"
                case .locked: image = "capslock.fill"; label = "caps lock"
                }
                cap.fill = shift.uppercase ? Style.key : Style.special
            case .backspace: image = "delete.left"; label = "delete"
            case .space: title = layout == .english ? "space" : "БГ"; label = "space"
            case .ret:
                if let returnTitle { title = returnTitle; label = returnTitle } else { image = "return.left"; label = "new line" }
            case .globe: image = "globe"; label = "next keyboard"
            case .emoji: image = "face.smiling"; label = "emoji"
            case .numbers: title = showsNumpad ? "ABC" : "123"; label = showsNumpad ? "letters" : "numbers"
            case .language: title = nextLanguage?.short; label = "Switch to \(nextLanguage?.name ?? "")"
            }
            if blanked { title = nil; image = nil }
            cap.hint.isHidden = blanked
            cap.titleLabel?.font = title?.count == 1 ? Style.letterFont : Style.wordFont
            cap.setTitle(title, for: .normal)
            let img = image.flatMap { UIImage(systemName: $0, withConfiguration: Style.symbol) }
            cap.setImage(img, for: .normal)
            cap.setImage(img, for: .highlighted)   // no default dimming; the fill shows the press
            cap.accessibilityLabel = label
        }
    }

    // MARK: - Press preview

    /// The preview goes in the keyboard's window, not this view, so a top-row bubble can
    /// rise over the shortcut bar whatever the input host's ancestors clip. A held key's
    /// bubble shows the `symbol` it will type.
    private func showPreview(_ cap: Cap, _ symbol: String?) {
        guard let text = symbol ?? cap.title(for: .normal) else { return }
        guard cap !== previewCap || preview.label.text != text || preview.superview == nil else { return }
        let host: UIView = window ?? self
        host.addSubview(preview)   // also brings it to the front
        preview.show(text, over: convert(cap.frame, to: host), within: host.bounds,
                     rise: KeyPreview.rise(compact: compact))
        previewCap = cap
    }

    private func hidePreview() {
        preview.removeFromSuperview()
        previewCap = nil
    }

    /// Test seams: the character in the visible preview, and its frame in its host.
    var previewText: String? { preview.superview == nil ? nil : preview.label.text }
    var previewFrame: CGRect? { preview.superview == nil ? nil : preview.frame }

    private func feedback() {
        UIDevice.current.playInputClick()
        haptics.impactOccurred(intensity: 0.7)
        haptics.prepare()
    }

    // Hold: a character touch still waiting after `holdDelay` types its symbol on lift;
    // a space touch becomes the trackpad.
    private func startHold(_ id: Int, at point: CGPoint) {
        holdTouch = (id, point)
        let t = Timer(timeInterval: KeyTouchTracker.holdDelay, repeats: false) { [weak self] _ in self?.fireHold() }
        RunLoop.main.add(t, forMode: .common)
        holdTimer = t
    }

    private func stopHold() {
        holdTimer?.invalidate()
        holdTimer = nil
        holdTouch = nil
    }

    /// The hold timer's end; tests call it in place of waiting. Space becomes the trackpad;
    /// any other key converts on the key the finger aims at now, without correction: a
    /// hold is deliberate.
    func fireHold() {
        guard let h = holdTouch else { return }
        stopHold()
        if tracker.startTrackpad(h.id, at: h.at) {
            haptics.impactOccurred()
            haptics.prepare()
            refreshLabels()
            refreshPressed()
            return
        }
        guard tracker.hold(h.id, over: nearest(at: aimed(h.at)), symbols: activeHolds) else { return }
        haptics.impactOccurred()
        haptics.prepare()
        refreshPressed()
    }

    // Backspace: the tracker deletes once on touch-down; this repeats after a pause while held.
    private func startRepeat() { repeater.start { [weak self] in self?.press(.backspace) } }

    private func stopRepeat() { repeater.stop() }

    /// #965: a trackpad finger under the tracker's `floor` goes on down, a line once the last
    /// has landed, to the text's end, till it lifts or comes back up.
    private func startLineRepeat() { repeater.start(clicks: false) { [weak self] in if self?.walk.idle == true { self?.line(1) } } }

    /// A held delete's repeat, these keys' and the panels' filter's (#665): `tick` after
    /// 0.4 s, then every 0.08 s with a click (none for the trackpad's lines, which mostly wait), until `stop`.
    final class Repeat {
        private var timer: Timer?

        func start(clicks: Bool = true, _ tick: @escaping () -> Void) {
            stop()
            let delay = Timer(timeInterval: 0.4, repeats: false) { [weak self] _ in
                guard let self else { return }
                let each = Timer(timeInterval: 0.08, repeats: true) { _ in
                    if clicks { UIDevice.current.playInputClick() }
                    tick()
                }
                RunLoop.main.add(each, forMode: .common)
                self.timer = each
            }
            RunLoop.main.add(delay, forMode: .common)
            timer = delay
        }

        func stop() {
            timer?.invalidate()
            timer = nil
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {   // dismissed mid-hold
            stopRepeat(); stopHold(); tracker.reset(); refreshPressed()
            if blanked { refreshLabels() }
        } else {
            Self.undelayEdges(window)   // a no-op in the app's keyboard window (no gate); reaches the extension's before viewDidAppear
        }
    }

    // MARK: - Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        defer { laidOut?() }
        let area = keysArea.layoutFrame.insetBy(dx: Self.sideMargin, dy: 0)
        let m = Self.metrics(compact: compact, size: settings.keySize, rows: numbersKey ? 4 : 5)   // #1501
        tracker.floor = bounds.maxY + KeyTouchTracker.lineStep   // #965: past a drag's second line down
        emojiPicker?.frame = area
        if showsNumpad { return layoutNumpad(in: area, m) }
        for (r, row) in caps.enumerated() {
            let y = area.minY + m.top + CGFloat(r) * (m.row + m.gap)
            // The bottom row clears the screen's rounded corners (a no-op in landscape).
            let pull = r == caps.count - 1 ? max(0, Self.bottomRowInset - area.minX) : 0
            let rowArea = area.insetBy(dx: pull, dy: 0)
            // Shift's row keeps its letters as wide as the longest row's (Bulgarian's 11).
            let columns = row.first?.key == .shift ? layout.columns : 10
            for (cap, f) in zip(row, Self.place(row.map(\.key), width: rowArea.width, columns: columns, gap: letterGap)) {
                cap.frame = CGRect(x: rowArea.minX + f.x, y: y, width: f.w, height: m.row)
            }
        }
    }

    /// The numpad's grid fills the keys' area, the bar's too while lent (`lentHeight`), its rows
    /// the letter rows' gap apart, its columns `numpadColumns`. All of it pulls in like the
    /// bottom row, so its columns line up.
    private func layoutNumpad(in area: CGRect, _ m: (row: CGFloat, gap: CGFloat, top: CGFloat)) {
        let grid = area.insetBy(dx: max(0, Self.bottomRowInset - area.minX), dy: 0)
        let n = CGFloat(caps.count)
        let h = (grid.height - m.top - (n - 1) * m.gap) / n
        let unit = (grid.width - CGFloat(Self.numpadColumns.count - 1) * Self.keyGap) / Self.numpadColumns.reduce(0, +)
        for (r, row) in caps.enumerated() {
            var x = grid.minX
            for (cap, share) in zip(row, Self.numpadColumns) {
                cap.frame = CGRect(x: x, y: grid.minY + m.top + CGFloat(r) * (h + m.gap), width: share * unit, height: h)
                x += share * unit + Self.keyGap
            }
        }
    }

    /// The keys shown, row by row: the letters', or the numpad's.
    var shownKeys: [[Key]] { caps.map { $0.map(\.key) } }

    /// The space bar's minimum width in letter units (#643): space misses matter more than
    /// the keys beside it. 4 is a first guess; tune it on a device.
    static let spaceFloor: CGFloat = 4
    /// How far the keys beside space shrink at most for `spaceFloor` (#643): 123, the language
    /// key, the globe and a punctuation key stay above 60% of a letter. This wins over the floor.
    static let minShrink: CGFloat = 0.6

    /// Horizontal slots for one row, in a row `width` wide. A letter is one unit
    /// (`columns` units and their gaps fill the width). A row of nine or more characters
    /// stretches them to fill it. A row with space gives space the rest, `spaceFloor` at least; a row led by a
    /// special key (shift) pins it and the last key to the edges and stretches the letters
    /// between to fill (#1614); anything else is centered.
    static func place(_ keys: [Key], width: CGFloat, columns: Int = 10, gap: CGFloat = keyGap) -> [(x: CGFloat, w: CGFloat)] {
        let g = gap, u = (width - CGFloat(columns - 1) * g) / CGFloat(columns)
        let n = keys.prefix { if case .char = $0 { return true } else { return false } }.count
        if n >= 9, n == keys.count {
            let kw = (width - g * CGFloat(n - 1)) / CGFloat(n)
            return keys.indices.map { (CGFloat($0) * (kw + g), kw) }
        }
        func w(_ k: Key) -> CGFloat {
            switch k {
            case .char, .globe, .emoji, .language: return u   // the language key as narrow as the globe: space keeps its room (#638)
            case .ret: return 2.25 * u
            case .shift, .backspace: return 1.25 * u   // #1614: the letters between take the freed width
            default: return 1.5 * u
            }
        }
        if keys.contains(.space) {
            let fixed = keys.filter { $0 != .space }.map(w).reduce(0, +), gaps = g * CGFloat(keys.count - 1)
            // Below `spaceFloor` the row's other keys give way, all by one factor (#643).
            let s = fixed > 0 ? min(1, max(minShrink, (width - gaps - spaceFloor * u) / fixed)) : 1
            let spaceW = width - s * fixed - gaps
            var x: CGFloat = 0
            return keys.map { k in
                let kw = k == .space ? spaceW : s * w(k)
                defer { x += kw + g }
                return (x, kw)
            }
        }
        let edged: Bool
        if keys.count >= 2, case .char = keys[0] { edged = false } else { edged = keys.count >= 2 }
        let middle = edged ? Array(keys.dropFirst().dropLast()) : keys
        // #1614: between the edge keys the letters share what is left, so the row fills the width.
        var mw: (Key) -> CGFloat = w
        if edged, let first = keys.first, let last = keys.last, !middle.isEmpty {
            let kw = (width - w(first) - w(last) - g * CGFloat(keys.count - 1)) / CGFloat(middle.count)
            mw = { _ in kw }
        }
        let span = middle.map(mw).reduce(0, +) + g * CGFloat(max(0, middle.count - 1))
        var x = (width - span) / 2
        let mids: [(x: CGFloat, w: CGFloat)] = middle.map { k in
            defer { x += mw(k) + g }
            return (x, mw(k))
        }
        guard edged, let first = keys.first, let last = keys.last else { return mids }
        return [(0, w(first))] + mids + [(width - w(last), w(last))]
    }
}

// MARK: - Touch correction

extension TerminalKeyboard {
    /// What a touch types once the word typed so far is taken into account. With a
    /// `prefix`, a touch off the center of a letter that starts no `known` word after it
    /// goes to the closest letter within half a key width that does: "tes" and a touch
    /// on r's right edge types t. One that does start a word, landing in the gap beside
    /// its key, still goes to a neighbor in reach the word is that much likelier to go on
    /// with (`likely`, its weight against the touch's distance from each key's center):
    /// after "th", a touch just left of r types e, "the" far likelier than "three". On r's
    /// cap it stays r (#969). A centered hit, an empty prefix or no
    /// neighbor known or likely enough keeps `nearest`, so only an already ambiguous touch
    /// ever moves. A digit, symbol, space or return moves only at its edge, mid-word
    /// (`edged`). A low touch on the row above space may be space (`slipsToSpace`). A hold
    /// isn't corrected at all (`fireHold`). Lowercase in and out; `press`
    /// applies shift.
    ///
    /// The center is checked first, so `known` (and the screen it may read) is asked only
    /// for an ambiguous touch.
    ///
    /// ponytail: the touch's spread is a quarter key, one Gaussian for both axes, tuned on
    /// the typo harness: a third gained the common words less than it cost the rarer ones.
    ///
    /// ponytail: a password typed at a prompt is corrected too, at a key's edge, like the
    /// system keyboard's own dynamic hit areas. A secure-entry signal could switch it off.
    static func corrected(_ nearest: Key, at point: CGPoint, keys: [(Key, CGRect)],
                          prefix: String, known: (String) -> Bool, likely: (String) -> Double = { _ in 0 },
                          complete: (String) -> Bool = { _ in true }) -> Key {
        guard !prefix.isEmpty else { return nearest }
        guard let c = letter(nearest) else { return edged(nearest, at: point, keys: keys, prefix: prefix, known: known, complete: complete) }
        guard let frame = keys.first(where: { $0.0 == nearest })?.1 else { return nearest }
        let center = frame.insetBy(dx: frame.width / 4, dy: frame.height / 4)
        if center.contains(point) { return nearest }
        let reach = frame.width / 2
        let candidates = keys
            .filter { $0.0 != nearest && letter($0.0) != nil && distance(point, $0.1) <= reach }
            .sorted { distance(point, $0.1) < distance(point, $1.1) }
        guard known(prefix + c) else {
            if let k = candidates.first(where: { known(prefix + letter($0.0)!) }) { return k.0 }
            return slipsToSpace(frame: frame, at: point, keys: keys, prefix: prefix, complete: complete) ? .space : nearest
        }
        // #969: odds move only a touch in the gap; one on the cap, however near its edge, is that key.
        if frame.contains(point) { return nearest }
        let sigma = frame.width / 4
        func score(_ k: (Key, CGRect)) -> Double {
            let d = hypot(point.x - k.1.midX, point.y - k.1.midY)
            return likely(prefix + letter(k.0)!) * exp(-Double(d * d / (2 * sigma * sigma)))
        }
        let mine = score((nearest, frame))
        return candidates.filter { score($0) > mine }.max { score($0) < score($1) }?.0 ?? nearest
    }

    /// #1609: a touch low on a letter of the row just above space (or in the gap
    /// under it), over space, after a `complete` word that neither it nor a neighbor in reach
    /// continues: a thumb that meant space. "our" and a low b is "our ", not "ourb"; "lo" and
    /// a low v stays "lov". One letter isn't a word here: "a" and "i" go on with all of them.
    ///
    /// ponytail: the bottom sixth of the drawn cap where the thumb landed (about 6 pt), tuned on the typo
    /// harness: a tenth to a quarter scored the same there, each costing one rushed letter.
    private static func slipsToSpace(frame: CGRect, at point: CGPoint, keys: [(Key, CGRect)],
                                     prefix: String, complete: (String) -> Bool) -> Bool {
        // The cap's bottom where the thumb landed: `point` is aimed (`tapLift` up, always so here).
        guard let space = keys.first(where: { $0.0 == .space })?.1, point.y + tapLift > frame.maxY - frame.height / 6,
              (space.minX...space.maxX).contains(point.x), frame.maxY <= space.minY,
              !keys.contains(where: { letter($0.0) != nil && $0.1.minY >= frame.maxY && $0.1.maxY <= space.minY })
        else { return false }
        return prefix.count > 1 && complete(prefix)
    }

    /// The letter `k` types, or nil.
    private static func letter(_ k: Key) -> String? {
        if case .char(let c) = k, c.first?.isLetter == true { return c }
        return nil
    }

    /// #945: a touch nearest space, return, a digit or a symbol, mid-word, that lands within
    /// `edgeReach` of a letter's edge types the closest such letter that continues a known
    /// word, unless the word so far is `complete`: "woma" and a touch on ?'s top edge under
    /// n is "woman". A word that is one already keeps its space, return or symbol; a touch
    /// further in keeps the key.
    ///
    /// ponytail: a word that is one and the start of a longer one ("ha", "have") keeps the
    /// space, the digit too ("ho7se"); a bigram could say which.
    private static func edged(_ nearest: Key, at point: CGPoint, keys: [(Key, CGRect)], prefix: String,
                              known: (String) -> Bool, complete: (String) -> Bool) -> Key {
        switch nearest {
        case .space, .ret, .char: break
        default: return nearest
        }
        let near = keys.filter { letter($0.0) != nil && distance(point, $0.1) <= $0.1.height * edgeReach }
            .sorted { distance(point, $0.1) < distance(point, $1.1) }
        guard !near.isEmpty, !complete(prefix) else { return nearest }
        return near.first { known(prefix + letter($0.0)!) }?.0 ?? nearest
    }
    /// How far past a letter's edge, in its heights, a non-letter touch may still be it (#945):
    /// 6 pt into space's 38, none of its center.
    static let edgeReach: CGFloat = 0.5

    /// English's checker language. Also the extension's suggestions' (`Suggestions`).
    static let language: String? = {
        let all = UITextChecker.availableLanguages
        return all.contains("en_US") ? "en_US" : all.first { $0.hasPrefix("en") }
    }()
    /// One checker for every keyboard and language (each lookup names its language).
    /// `init` makes a lookup in its layout's language, so that lexicon loads with the
    /// keyboard, not on the first ambiguous touch. It also starts the checker's warm-up: for
    /// ~0.3 s after its first use in a process, guesses come from a cold list ("hese" →
    /// "hess" before "here"), so the first word the bar corrects would get those.
    ///
    /// ponytail: that load is ~130 ms on the main thread, once per process, paid when the
    /// session screen builds the keyboard (UITextChecker is main-actor only). Warm it
    /// after the screen settles if that open ever feels slow.
    static let checker = UITextChecker()

    /// Whether the checker really spells Bulgarian. Listed isn't enough: the simulator
    /// lists bg_BG with no lexicon behind it, where every word passes and nothing is
    /// guessed. So a typo it neither flags nor fixes means none. Settable for tests.
    static var bulgarianSpells: Bool = probeBulgarian()

    /// #957: the probe, with its languages and checker injectable for tests.
    static func probeBulgarian(availableLanguages: [String] = UITextChecker.availableLanguages,
                               checker: UITextChecker = checker) -> Bool {
        let typo = "къша", range = NSRange(location: 0, length: 4)
        return spells(
            listed: availableLanguages.contains("bg_BG"),
            flags: { checker.rangeOfMisspelledWord(in: typo, range: range, startingAt: 0, wrap: false,
                                                   language: "bg_BG").location != NSNotFound },
            guesses: { checker.guesses(forWordRange: range, in: typo, language: "bg_BG") ?? [] })
    }

    /// The probe's verdict from the checker's answers on a typo: listed, the typo flagged,
    /// and something guessed for it. The checker is asked only as far as it has to be.
    static func spells(listed: Bool, flags: () -> Bool, guesses: () -> [String]) -> Bool {
        listed && flags() && !guesses().isEmpty
    }

    /// `s` is a word in `language` (English by default) or the start of one.
    ///
    /// ponytail: the dictionary sees a shell token as a misspelling; `ShellWords` and the
    /// screen cover those.
    static func dictionaryKnows(_ s: String, language: String? = language) -> Bool {
        guard let language else { return false }
        let range = NSRange(location: 0, length: (s as NSString).length)
        if !(checker.completions(forPartialWordRange: range, in: s, language: language) ?? []).isEmpty { return true }
        return checker.rangeOfMisspelledWord(in: s, range: range, startingAt: 0, wrap: false,
                                             language: language).location == NSNotFound
    }
}

extension TerminalKeyboard {
    /// The enlarged character above a pressed key, joined to the key like the system
    /// keyboard's: one shape, the bubble on top and the key below as its stem. The bubble
    /// slides sideways to stay inside `limit`, so edge keys keep it on screen.
    final class KeyPreview: UIView {
        static let extra: CGFloat = 10    // bubble overhang past each side of the key
        static let rise: CGFloat = 48     // bubble height above the key's top
        /// Landscape's shorter bar and top pad leave the extension 35 pt over the digits.
        static func rise(compact: Bool) -> CGFloat { compact ? 35 : rise }
        let label = UILabel()
        private let shape = CAShapeLayer()

        init() {
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            shape.shadowColor = UIColor.black.cgColor
            shape.shadowOpacity = 0.45
            shape.shadowRadius = 3
            shape.shadowOffset = CGSize(width: 0, height: 1)
            layer.addSublayer(shape)
            label.font = .systemFont(ofSize: 32)
            label.textAlignment = .center
            addSubview(label)
        }
        required init?(coder: NSCoder) { fatalError("not used") }

        /// `key` and `limit` in the superview's coordinates.
        func show(_ text: String, over key: CGRect, within limit: CGRect, rise: CGFloat) {
            let w = key.width + 2 * Self.extra
            let x = min(max(key.midX - w / 2, limit.minX + 2), limit.maxX - 2 - w)
            let bubble = CGRect(x: x, y: key.minY - rise, width: w, height: rise + 8)
            frame = bubble.union(key)
            let local = { (r: CGRect) in r.offsetBy(dx: -self.frame.minX, dy: -self.frame.minY) }
            let path = UIBezierPath(roundedRect: local(bubble), cornerRadius: 10)
            path.append(UIBezierPath(roundedRect: local(key), cornerRadius: Style.radius))
            shape.fillColor = Style.key.cgColor   // the theme's, as it is now (#626)
            label.textColor = Style.label
            shape.path = path.cgPath
            shape.shadowPath = path.cgPath
            label.text = text
            label.frame = local(bubble).insetBy(dx: 0, dy: 4).offsetBy(dx: 0, dy: -4)
        }
    }
}

/// One key, drawn only: flat fill that lightens while `isHighlighted` (set by the
/// keyboard's touch tracking), a hairline border, a 1 px top highlight and a crisp bottom
/// shadow like the system keys (#626), or a Mac theme's neon outline and glow (#642), and
/// the hold symbol's `hint` in the top-right corner.
/// Touches go through to the keyboard view. Its colours are `Style`'s as it's made.
private final class Cap: UIButton {
    typealias Style = TerminalKeyboard.Style
    let key: TerminalKeyboard.Key
    var fill: UIColor = .gray { didSet { refill() } }
    var pressedFill: UIColor = .lightGray
    let hint = UILabel()
    private let shine = CALayer()
    /// A Mac theme's 1 pt outline (#642), not the hairline's pixel.
    private let outlined = Style.palette.neon != nil
    /// The accent's gradient over the fill while not pressed (`wash`): return's.
    private var gradient: CAGradientLayer?

    init(key: TerminalKeyboard.Key) {
        self.key = key
        super.init(frame: .zero)
        layer.cornerRadius = Style.radius
        layer.borderColor = Style.palette.border.cgColor
        ShortcutBar.shade(self, glow: Style.palette.glow)
        shine.backgroundColor = UIColor(white: 1, alpha: Style.palette.style == .light ? 0.5 : 0.08).cgColor
        layer.addSublayer(shine)
        setTitleColor(Style.label, for: .normal)
        tintColor = Style.label
        titleLabel?.adjustsFontSizeToFitWidth = true   // a long return title ("emergency")
        titleLabel?.minimumScaleFactor = 0.5
        isUserInteractionEnabled = false
        addSubview(hint)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Filled with the accent: its gradient, a lighter press, the label on it.
    func wash() {
        let g = CAGradientLayer()
        g.colors = Style.wash
        g.cornerRadius = Style.radius
        layer.insertSublayer(g, at: 0)
        gradient = g
        fill = Style.accent
        pressedFill = Style.accent.withAlphaComponent(0.75)
        setTitleColor(Style.onAccent, for: .normal)
        tintColor = Style.onAccent
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let px = 1 / max(traitCollection.displayScale, 1)
        layer.borderWidth = outlined ? 1 : px
        ShortcutBar.trace(self)
        shine.frame = CGRect(x: Style.radius, y: px, width: max(0, bounds.width - 2 * Style.radius), height: px)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let gradient { layer.insertSublayer(gradient, at: 0) }   // under the image UIButton adds at 0
        gradient?.frame = bounds
        CATransaction.commit()
        hint.sizeToFit()
        // Tucked into the corner: at 375 pt a 22 pt M or Z reaches within 3 pt of it.
        hint.frame.origin = CGPoint(x: bounds.maxX - hint.frame.width - 2.5, y: 0)
    }

    override var isHighlighted: Bool { didSet { refill() } }
    private func refill() {
        backgroundColor = isHighlighted ? pressedFill : fill
        gradient?.isHidden = isHighlighted
    }

    /// VoiceOver's double-tap: the cap has no actions of its own to fire.
    var activate: (() -> Void)?
    override func accessibilityActivate() -> Bool { activate?(); return activate != nil }
}
