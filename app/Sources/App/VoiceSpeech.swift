@preconcurrency import AVFoundation

/// #3330: what the phone says in voice mode: an agent's answer, written for the eye, made into text
/// for the ear. Pure; nothing here is logged or stored.
enum VoiceText {
    enum Language: String { case english, bulgarian }

    struct Spoken: Equatable {
        let text: String
        let language: Language
    }

    /// The most that is said of one text, in characters, before its closing lines.
    static let limit = 600

    // MARK: For the ear

    /// `text` as it is said; nil when nothing is left to say, and the caller only shows it.
    /// `fallback`: the language when no letter is left to tell it by (a text that is all code).
    static func spoken(_ text: String, fallback: Language = .english) -> Spoken? {
        let page = read(text)
        let words = page.blocks.map(\.text).joined(separator: "\n")
        // By the words alone: code and addresses are Latin in a Bulgarian answer too.
        let language = language(of: words, fallback: fallback)
        let bulgarian = language == .bulgarian
        let (said, isCut) = limited(words.replacingOccurrences(of: link, with: bulgarian ? "линк" : "a link"))
        var lines = said.isEmpty ? [] : [said]
        if page.code { lines.append(bulgarian ? "На екрана има код." : "There is code on the screen.") }
        if page.table { lines.append(bulgarian ? "На екрана има таблица." : "There is a table on the screen.") }
        if isCut { lines.append(bulgarian ? "Останалото е на екрана." : "The rest is on the screen.") }
        return lines.isEmpty ? nil : Spoken(text: lines.joined(separator: "\n"), language: language)
    }

    /// Bulgarian when at least 30 % of the letters are Cyrillic.
    static func language(of text: String, fallback: Language = .english) -> Language {
        var letters = 0, cyrillic = 0
        for s in text.unicodeScalars where s.properties.isAlphabetic {
            letters += 1
            if (0x0400...0x052F).contains(s.value) { cyrillic += 1 }
        }
        guard letters > 0 else { return fallback }
        return cyrillic * 10 >= letters * 3 ? .bulgarian : .english
    }

    /// The first paragraph of a turn's `response`, still as written, with the titles, code and tables
    /// before it. `cut`: dch's `response_cut`. A long response is its first 1024 bytes, a line with only
    /// "…", then its last ones; a paragraph that runs into that line stops at its last full sentence.
    static func firstParagraph(_ response: String, cut: Bool) -> String {
        var text = response.replacingOccurrences(of: "\r\n", with: "\n")
        if cut, let gap = text.range(of: "\n…\n") { text = String(text[..<gap.lowerBound]) }
        let lines = text.components(separatedBy: "\n")
        var fence: String?
        for (i, line) in lines.enumerated() {
            fence = nextFence(fence, line)
            guard fence == nil, isBlank(line) else { continue }
            let head = lines[..<i].joined(separator: "\n")
            if read(head).blocks.contains(where: { !$0.isTitle }) { return head }
        }
        guard cut else { return text }
        let c = Array(text)
        // An end right at the cut proves nothing: "1." may have been 1.4. A list item ends the one before it.
        var end = ends(in: c, lines: false).last { $0 < c.count } ?? 0
        if let item = text.range(of: #"\n[ \t]*([-*+•]|\d{1,3}[.)])[ \t][^\n]*\z"#, options: .regularExpression) {
            end = max(end, text.distance(from: text.startIndex, to: item.lowerBound))
        }
        if end == 0 { end = c.lastIndex(where: \.isWhitespace) ?? c.count }
        return String(c[..<end])
    }

    // MARK: Sentences

    /// `text` in the pieces said one by one, each with something to say.
    static func sentences(_ text: String) -> [String] {
        let c = Array(text)
        var start = 0
        return (ends(in: c, lines: true) + [c.count]).compactMap { end in
            defer { start = end }
            let piece = String(c[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            return hasWords(piece) ? piece : nil
        }
    }

    private static let marks: Set<Character> = [".", "!", "?", "…"]
    private static let closers: Set<Character> = [")", "]", "\"", "'", "”", "“", "’", "»", "*", "_", "`"]
    /// Never the end of a sentence.
    private static let openAbbreviations: Set<String> = [
        "e.g", "i.e", "vs", "cf", "mr", "mrs", "ms", "dr", "approx", "incl",
        "напр", "т.е", "т.нар", "вж", "ул", "гр", "инж", "проф", "д-р", "прибл", "вкл"]
    /// The end of one only before a capital.
    private static let closingAbbreviations: Set<String> = [
        "etc", "a.m", "p.m", "min", "max", "др", "т.н", "г", "ч", "т", "лв", "мин", "макс", "сек", "бр", "стр", "чл", "хил", "млн", "млрд"]
    /// Abbreviations before a number, else words.
    private static let numbered: Set<String> = ["no", "fig", "sec", "ex", "ver"]

    /// Where the sentences of `c` end, after the closing quotes. `lines`: a line break ends one too.
    private static func ends(in c: [Character], lines: Bool) -> [Int] {
        var out: [Int] = [], start = 0, i = 0
        while i < c.count {
            if lines, c[i].isNewline { out.append(i); i += 1; start = i; continue }
            guard marks.contains(c[i]) else { i += 1; continue }
            let mark = i
            while i < c.count, marks.contains(c[i]) { i += 1 }
            let run = c[mark..<i]
            while i < c.count, closers.contains(c[i]) { i += 1 }
            // Inside a word: 1.4, main.swift, v2.0.1.
            guard i == c.count || c[i].isWhitespace else { continue }
            if goesOn(c, from: start, mark: mark, run: run, after: i) { continue }
            out.append(i)
            start = i
        }
        return out
    }

    private static func goesOn(_ c: [Character], from start: Int, mark: Int, run: ArraySlice<Character>, after: Int) -> Bool {
        guard run.allSatisfy({ $0 == "." || $0 == "…" }),
              let next = c[after...].first(where: { !$0.isWhitespace }) else { return false }
        if run.count > 1 || run.first == "…" { return next.isLowercase }
        let before = c[start..<mark]
        let word = String(before.reversed().prefix { !$0.isWhitespace }.reversed().drop { !$0.isLetter && !$0.isNumber })
        if !word.isEmpty, word.allSatisfy(\.isNumber) {
            // "2. Run it": an item's number, or a date's "5. март".
            return next.isLowercase || before.allSatisfy { $0.isNumber || $0.isWhitespace }
        }
        let low = word.lowercased()
        if openAbbreviations.contains(low) { return true }
        if closingAbbreviations.contains(low) { return !next.isUppercase }
        if numbered.contains(low) { return next.isNumber }
        return word.count == 1 && word != "I" && word.first!.isUppercase   // an initial
    }

    private static func limited(_ text: String) -> (String, Bool) {
        let c = Array(text)
        guard c.count > limit else { return (text, false) }
        let end = ends(in: c, lines: true).last { $0 <= limit } ?? c[...limit].lastIndex(where: \.isWhitespace) ?? limit
        return (String(c[..<end]), true)
    }

    // MARK: Reading Markdown

    private struct Block { var text: String; var isTitle: Bool }

    /// Stands for an address until the language is known.
    private static let link = "\u{E000}"

    private static func read(_ text: String) -> (blocks: [Block], code: Bool, table: Bool) {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: link, with: "")
            .components(separatedBy: "\n").map { $0.without(#"^\s*(>\s?)+"#) }
        var blocks: [Block] = [], code = false, table = false
        var fence: String?, isOpen = false, i = 0
        while i < lines.count {
            let line = lines[i]
            i += 1
            let inside = fence != nil
            fence = nextFence(fence, line)
            if inside || fence != nil { code = true; isOpen = false; continue }
            if line.has(#"^\s*\|"#) || (line.contains("|") && i < lines.count && isRule(lines[i])) {
                table = true
                isOpen = false
                while i < lines.count, lines[i].contains("|") { i += 1 }
                continue
            }
            if isBlank(line) || line.has(#"^\s*(([-*_])(\s*\2){2,}|=+)\s*$"#) { isOpen = false; continue }
            if line.has(#"^\s{0,3}#{1,6}\s"#) {
                blocks.append(Block(text: line.without(#"^\s*#+\s+"#).without(#"\s+#+\s*$"#), isTitle: true))
                isOpen = false
            } else if line.has(#"^\s*[-*+•]\s"#) {
                blocks.append(Block(text: line.without(#"^\s*[-*+•]\s+(\[[ xX]\]\s+)?"#), isTitle: false))
                isOpen = true
            } else if isOpen, !line.has(#"^\s*\d{1,3}[.)]\s"#) {
                blocks[blocks.count - 1].text += " " + line
                blocks[blocks.count - 1].isTitle = false
            } else {
                blocks.append(Block(text: line, isTitle: line.has(#"^\s*\*\*[^*]+\*\*:?\s*$"#)))
                isOpen = true
            }
        }
        blocks = blocks.compactMap { block in
            let text = inline(block.text)
            return hasWords(text) ? Block(text: text, isTitle: block.isTitle) : nil
        }
        return (blocks, code, table)
    }

    /// The fence still open after `line`: a longer or equal run of the same mark closes it.
    private static func nextFence(_ open: String?, _ line: String) -> String? {
        let bare = line.trimmingCharacters(in: .whitespaces)
        guard let r = bare.range(of: #"^(`{3,}(?=[^`]*$)|~{3,})"#, options: .regularExpression) else { return open }
        guard let open else { return String(bare[r]) }
        return bare.hasPrefix(open) && Set(bare).count == 1 ? nil : open
    }

    private static func isRule(_ line: String) -> Bool { line.contains("|") && line.has(#"^\s*\|?(\s*:?-+:?\s*\|?)+\s*$"#) }
    private static func isBlank(_ line: String) -> Bool { line.allSatisfy(\.isWhitespace) }
    private static func hasWords(_ text: String) -> Bool { text.contains { $0.isLetter || $0.isNumber || String($0) == link } }

    /// One paragraph, title or list item: its marks, addresses, paths, hashes and emoji gone, a stop at its end.
    private static func inline(_ raw: String) -> String {
        var t = raw
            .without("\u{1B}\\[[0-9;]*[A-Za-z]")
            .without(#"!\[[^\]]*\]\((?:[^()]|\([^()]*\))*\)"#)
            .replacing(#"\[([^\[\]]*)\]\((?:[^()]|\([^()]*\))*\)"#, "$1")
            .replacing(#"<?\b(?:[A-Za-z][A-Za-z0-9+.-]*://|www\.)[^\s<>()\[\]`"|]*[^\s<>()\[\]`"|.,;:!?'*_…]>?"#, link)
            .without(#"\*\*"#)
            .replacing(#"~~(?=\S)(.+?)(?<=\S)~~"#, "$1")
            .replacing(#"(?<![\w*])\*(?=\S)(.+?)(?<=\S)\*(?![\w*])"#, "$1")
            .replacing(#"(?<!\w)_{1,2}(?=\S)(.+?)(?<=\S)_{1,2}(?!\w)"#, "$1")
            .without("`")
        t = shortPaths(t)
            .without(#"\b[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\b"#)
            .without(#"\b(?=[a-f]*[0-9])(?=[0-9]*[a-f])[0-9a-f]{7,64}\b"#)
        t = String(String.UnicodeScalarView(t.unicodeScalars.compactMap(audible)))
        t = t.without(#"[(\[]\s*[)\]]"#).replacing(#"\s+"#, " ").replacing(#" +([.,;:!?)])(?=\s|$)"#, "$1")
            .without(#"^\s+|[\s,]+$"#)
        let last = t.last { !closers.contains($0) }
        return last.map { marks.contains($0) || $0 == ":" || $0 == ";" } == true ? t : t + "."
    }

    /// A path with two or more slashes: its last part. Only what is surely a path, from its first character
    /// or its file ending: "iOS/macOS/Linux" keeps all its words.
    private static func shortPaths(_ text: String) -> String {
        var t = text
        let path = try! NSRegularExpression(pattern: #"[~\w.@+-]*(?:/[\w.@+-]+)+/?"#)
        for m in path.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let r = Range(m.range, in: text) else { continue }
            let parts = text[r].split(separator: "/")
            guard text[r].filter({ $0 == "/" }).count >= 2, let last = parts.last,
                  "/~.".contains(text[r].first!) || String(last).has(#"\.[A-Za-z]"#),
                  !parts.allSatisfy({ $0.allSatisfy { $0.isNumber || $0 == "." } }) else { continue }   // 12/30/2026
            t.replaceSubrange(Range(m.range, in: t)!, with: last)
        }
        return t
    }

    /// Nil for what a voice would name or trip on: emoji, pictographs, box lines, control and hidden characters.
    private static func audible(_ s: Unicode.Scalar) -> Unicode.Scalar? {
        if String(s) == link || "°№©®™".unicodeScalars.contains(s) { return s }
        if s.properties.isEmojiPresentation || s.value == 0xFE0F { return nil }
        switch s.properties.generalCategory {
        case .control: return s.properties.isWhitespace ? " " : nil
        case .format, .privateUse, .otherSymbol, .unassigned, .enclosingMark: return nil
        default: return s
        }
    }
}

private extension String {
    func has(_ pattern: String) -> Bool { range(of: pattern, options: .regularExpression) != nil }
    func replacing(_ pattern: String, _ with: String) -> String { replacingOccurrences(of: pattern, with: with, options: .regularExpression) }
    func without(_ pattern: String) -> String { replacing(pattern, "") }
}

/// #3330: the phone's voice and its audio session, one sentence at a time. Tests swap in a silent one.
@MainActor
protocol VoiceSound: AnyObject {
    /// The sentence with this id is over: said to its end, or cut.
    var onEnded: ((Int) -> Void)? { get set }
    /// A call or Siri took the sound, the headphones were taken away (#3743), or no voice can say the rest.
    var onInterrupted: (() -> Void)? { get set }
    func hasVoice(_ language: VoiceText.Language) -> Bool
    /// #3698: `text` in the pieces `say` gets one by one; none when it has nothing to say.
    func pieces(_ text: String, _ language: VoiceText.Language) -> [String]
    /// #3698: a voice card is open: what the voice needs stays loaded.
    func keep(_ on: Bool)
    func takeSession() throws
    func giveSessionBack()
    func say(_ sentence: String, _ language: VoiceText.Language, id: Int)
    /// False when nothing was being said, so no `onEnded` comes.
    func stopAtWord() -> Bool
    func stopNow()
}

extension VoiceSound {
    func pieces(_ text: String, _ language: VoiceText.Language) -> [String] { VoiceText.sentences(text) }
    func keep(_ on: Bool) {}
}

/// #3330: says texts, one after the other. Speak only once a dictation has ended, and `stop()` before
/// the mic starts and before this is let go: the audio session is back by the time it returns.
@MainActor
final class VoiceSpeaker: ObservableObject {
    /// How a text ended. The last four said nothing of it: the caller only shows it.
    enum End { case finished, stopped, replaced, interrupted, muted, noVoice, noSound, empty }

    private struct Item {
        var sentences: [String]
        let language: VoiceText.Language
        let onEnd: (End) -> Void
    }

    /// A text is being said, or waits to be.
    @Published private(set) var speaking = false
    /// On: stops at once, and nothing is said until it is off. Not kept: the caller's to remember.
    @Published var muted = false { didSet { if muted { halt(.muted) } } }
    /// How long a word may take to end in a replace, before it is cut.
    var wordTimeout: TimeInterval = 1

    private let sound: VoiceSound
    private var queue: [Item] = []
    /// The sentence the voice has now. While `cutting` it is a replaced text's last word.
    private var saying: Int?
    private var cutting = false
    private var holdsSession = false
    private var lastID = 0

    init(sound: VoiceSound? = nil) {
        self.sound = sound ?? LiveVoice()
        self.sound.onEnded = { [weak self] in self?.ended($0) }
        self.sound.onInterrupted = { [weak self] in self?.halt(.interrupted) }
    }

    /// Says `text` after what is said now, or with `replacing` in its place from the next word on.
    /// `onEnd` comes exactly once; before this returns when nothing can be said, and then what is
    /// being said goes on.
    func speak(_ text: String, _ language: VoiceText.Language, replacing: Bool = false, onEnd: @escaping (End) -> Void = { _ in }) {
        let sentences = sound.pieces(text, language)
        if sentences.isEmpty { return onEnd(.empty) }
        if muted { return onEnd(.muted) }
        guard sound.hasVoice(language) else { return onEnd(.noVoice) }
        if !holdsSession {
            do { try sound.takeSession() } catch { return onEnd(.noSound) }
            holdsSession = true
        }
        let old = replacing ? queue : []
        if replacing { queue = [] }
        queue.append(Item(sentences: sentences, language: language, onEnd: onEnd))
        if !old.isEmpty { cutAtWord() }
        speaking = true
        next()
        old.forEach { $0.onEnd(.replaced) }
    }

    /// Silence at once, with every text ended.
    func stop() { halt(.stopped) }

    /// #3698: from a voice card's opening to its closing.
    func keep(_ on: Bool) { sound.keep(on) }

    private func next() {
        guard saying == nil, let item = queue.first else { return }
        lastID += 1
        saying = lastID
        sound.say(item.sentences[0], item.language, id: lastID)
    }

    private func cutAtWord() {
        guard let id = saying, !cutting else { return }
        guard sound.stopAtWord() else { saying = nil; return }
        cutting = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wordTimeout) { [weak self] in
            guard let self, self.saying == id else { return }
            self.sound.stopNow()
            self.ended(id)
        }
    }

    private func ended(_ id: Int) {
        guard id == saying else { return }   // late, from a text already stopped
        saying = nil
        if cutting { cutting = false; return next() }
        queue[0].sentences.removeFirst()
        guard queue[0].sentences.isEmpty else { return next() }
        let done = queue.removeFirst()
        if queue.isEmpty { rest() } else { next() }
        done.onEnd(.finished)
    }

    private func halt(_ end: End) {
        let old = queue
        queue = []
        if saying != nil { sound.stopNow() }
        saying = nil
        cutting = false
        rest()
        old.forEach { $0.onEnd(end) }   // last: one may speak again
    }

    private func rest() {
        if holdsSession { holdsSession = false; sound.giveSessionBack() }
        if speaking { speaking = false }
    }
}

/// #3470: the voice and speed picked in Settings › Voice Mode. In the app's own defaults, as `voice.muted`:
/// a voice's id belongs to one phone, and no keyboard needs it.
enum VoiceChoice {
    enum Speed: String, CaseIterable {
        case slower, normal, faster, fastest
        var name: String { rawValue.capitalized }
        /// iOS's rate is not linear: these take about 0.85, 1, 1.2 and 1.4 times the speed of normal, measured.
        var rate: Float {
            switch self {
            case .slower: 0.34
            case .normal: AVSpeechUtteranceDefaultSpeechRate   // 0.5
            case .faster: 0.54
            case .fastest: 0.57
            }
        }
        /// #3698: the same four for Prosper's own Bulgarian voice, whose model takes the speed itself.
        var pace: Float {
            switch self {
            case .slower: 0.85
            case .normal: 1
            case .faster: 1.2
            case .fastest: 1.4
            }
        }
    }

    static let speedKey = "voice.speed"
    /// Holds the voice's identifier; none or "" is Automatic.
    static func key(_ language: VoiceText.Language) -> String { "voice.\(language.rawValue)" }

    static func speed(_ defaults: UserDefaults) -> Speed { defaults.string(forKey: speedKey).flatMap(Speed.init(rawValue:)) ?? .normal }

    static func fits(_ code: String, _ language: VoiceText.Language) -> Bool { code.hasPrefix(language == .bulgarian ? "bg" : "en") }

    /// nil when none is picked, it is no longer on the phone, or it speaks another language.
    static func picked(_ language: VoiceText.Language, _ defaults: UserDefaults) -> AVSpeechSynthesisVoice? {
        guard let id = defaults.string(forKey: key(language)), !id.isEmpty,
              let voice = AVSpeechSynthesisVoice(identifier: id), fits(voice.language, language) else { return nil }
        return voice
    }

    /// The user's own English when that is what the phone speaks. Never another language's voice.
    static func automatic(_ language: VoiceText.Language) -> AVSpeechSynthesisVoice? {
        let codes = [AVSpeechSynthesisVoice.currentLanguageCode(), language == .bulgarian ? "bg-BG" : "en-US"]
        return codes.lazy.filter { fits($0, language) }.compactMap { AVSpeechSynthesisVoice(language: $0) }.first { fits($0.language, language) }
    }
}

/// #3330: iOS's own voice, in the app's audio session.
@MainActor
final class LiveVoice: NSObject, VoiceSound, AVSpeechSynthesizerDelegate {
    private final class Utterance: AVSpeechUtterance, @unchecked Sendable { var id = 0 }

    var onEnded: ((Int) -> Void)?
    var onInterrupted: (() -> Void)?
    private let make: () -> AVSpeechSynthesizer
    private let defaults: UserDefaults
    private lazy var synthesizer = fresh()
    /// Stopped, their last sentence not reported over yet.
    private var retired: [AVSpeechSynthesizer] = []

    init(center: NotificationCenter = .default, defaults: UserDefaults = .standard, make: @escaping () -> AVSpeechSynthesizer = { AVSpeechSynthesizer() }) {
        self.make = make
        self.defaults = defaults
        super.init()
        center.addObserver(self, selector: #selector(interrupted), name: AVAudioSession.interruptionNotification, object: nil)
        center.addObserver(self, selector: #selector(routeChanged), name: AVAudioSession.routeChangeNotification, object: nil)
    }

    /// #3470: read for each sentence (0.2 ms), so a change in Settings counts from the next one.
    private func voice(_ language: VoiceText.Language) -> AVSpeechSynthesisVoice? {
        VoiceChoice.picked(language, defaults) ?? VoiceChoice.automatic(language)
    }

    func hasVoice(_ language: VoiceText.Language) -> Bool { voice(language) != nil }

    func takeSession() throws {
        let session = AVAudioSession.sharedInstance()
        // Music plays on, quieter; a podcast pauses.
        try session.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
        try session.setActive(true)
    }

    func giveSessionBack() {
        // Its error "busy" still gives the session back (AVAudioSession.h).
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func say(_ sentence: String, _ language: VoiceText.Language, id: Int) {
        let utterance = Utterance(string: sentence)
        utterance.id = id
        utterance.voice = voice(language)
        utterance.rate = VoiceChoice.speed(defaults).rate
        synthesizer.speak(utterance)
    }

    func stopAtWord() -> Bool { synthesizer.stopSpeaking(at: .word) }

    /// A sentence stopped before it started is said all the same, in full (seen on iOS 26.5). So a stopped
    /// synthesizer is never used again, and is stopped once more if it starts.
    func stopNow() {
        synthesizer.stopSpeaking(at: .immediate)
        retired.append(synthesizer)
        synthesizer = fresh()
    }

    private func fresh() -> AVSpeechSynthesizer {
        let synthesizer = make()
        synthesizer.delegate = self
        return synthesizer
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        Task { @MainActor in
            if self.retired.contains(synthesizer) { synthesizer.stopSpeaking(at: .immediate) }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { over(utterance, synthesizer) }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { over(utterance, synthesizer) }

    nonisolated private func over(_ utterance: AVSpeechUtterance, _ synthesizer: AVSpeechSynthesizer) {
        guard let id = (utterance as? Utterance)?.id else { return }
        Task { @MainActor in
            self.retired.removeAll { $0 === synthesizer }
            self.onEnded?(id)
        }
    }

    @objc nonisolated private func interrupted(_ n: Notification) {
        guard n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
        Task { @MainActor in self.onInterrupted?() }
    }

    /// #3743: what only its wearer hears, or the people in one car. iOS names no port for hearing aids: Bluetooth LE.
    nonisolated private static let privateOutputs: Set<AVAudioSession.Port> = [.headphones, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP, .usbAudio, .carAudio]

    /// #3743: one of those went away, and the speaker would read the rest to others: as a call. It comes on iOS's own thread.
    /// Our own changes of the category have another reason.
    @objc nonisolated private func routeChanged(_ n: Notification) {
        guard n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
              let old = n.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription,
              old.outputs.contains(where: { Self.privateOutputs.contains($0.portType) }) else { return }
        Task { @MainActor in self.onInterrupted?() }
    }
}
