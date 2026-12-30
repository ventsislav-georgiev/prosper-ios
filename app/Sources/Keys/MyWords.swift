import Foundation

/// #3317: Settings › Dictation › My Words: the user's own words, each with what it's often heard
/// as (Dobby, heard as "Adobe", "Доби"). Dictation puts the word in a heard-as text's place, in
/// the live words and the final text alike, whichever engine heard it (`DictationService`); Clean
/// Up Dictation keeps the words (`Rewrite.Command.instructions`); Apple's engine gets them as
/// contextual strings. In the App Group's defaults, as Clean Up runs in the keyboard. On this
/// phone only: never logged, synced or sent to the Mac.
enum MyWords {
    struct Entry: Codable, Equatable {
        var word: String
        var heard: [String] = []
    }

    static let key = "dictation.myWords"
    /// Apple's own limit on contextual strings (`AnalysisContext`).
    static let maxWords = 100
    static let maxHeard = 10
    static let maxLength = 40

    // MARK: The list

    /// The list as last saved, read afresh; missing or unreadable, empty. Never writes.
    static func load(_ defaults: UserDefaults? = KeyboardSettings.store()) -> [Entry] {
        defaults?.data(forKey: key).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
    }

    private static func save(_ entries: [Entry], _ defaults: UserDefaults?) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults?.set(data, forKey: key)
    }

    /// `entry` in the place of the one for `old` (nil: added), by word. False, nothing saved,
    /// with a `problem`.
    @discardableResult
    static func put(_ entry: Entry, replacing old: String? = nil, _ defaults: UserDefaults? = KeyboardSettings.store()) -> Bool {
        var all = load(defaults)
        guard problem(entry, replacing: old, in: all) == nil else { return false }
        if let i = all.firstIndex(where: { $0.word == old }) { all[i] = entry } else { all.append(entry) }
        all.sort { $0.word.localizedCaseInsensitiveCompare($1.word) == .orderedAscending }
        save(all, defaults)
        return true
    }

    static func delete(_ word: String, _ defaults: UserDefaults? = KeyboardSettings.store()) {
        let all = load(defaults)
        guard all.contains(where: { $0.word == word }) else { return }
        save(all.filter { $0.word != word }, defaults)
    }

    /// An entry from the form's two fields, `heard` split at commas and line breaks: trimmed, no
    /// blanks, no text twice, nor one that is the word itself.
    static func entry(_ word: String, heard: String = "") -> Entry {
        let word = tidy(word)
        var seen = Set<String>()
        let texts = heard.split { $0 == "," || $0.isNewline }.map { tidy(String($0)) }
            .filter { !$0.isEmpty && $0 != word && seen.insert(fold($0)).inserted }
        return Entry(word: word, heard: texts)
    }

    /// Why `entry` can't be saved, as the form says it; nil when it can. An empty word has no text:
    /// the form isn't filled in yet.
    static func problem(_ entry: Entry, replacing old: String? = nil, in all: [Entry]) -> String? {
        let others = all.filter { $0.word != old }
        if entry.word.isEmpty { return "" }
        if entry.word.count > maxLength || entry.heard.contains(where: { $0.count > maxLength }) {
            return "Use \(maxLength) characters or fewer for each."
        }
        if entry.heard.count > maxHeard { return "Use \(maxHeard) heard-as texts or fewer." }
        if others.count >= maxWords { return "The list is full: \(maxWords) words." }
        if others.contains(where: { fold($0.word) == fold(entry.word) }) { return "This word is already in the list." }
        let taken = Set(others.flatMap(\.heard).map(fold))
        if let text = entry.heard.first(where: { taken.contains(fold($0)) }) { return "“\(text)” is already used for another word." }
        return nil
    }

    /// The open sessions' `names` not in the list yet, to add with a tap; none once it's full.
    static func offers(_ names: [String], in all: [Entry]) -> [String] {
        var seen = Set<String>()
        return names.map(tidy).filter { problem(Entry(word: $0), in: all) == nil && seen.insert(fold($0)).inserted }
    }

    // MARK: The text

    /// `text` with each heard-as text replaced by its word, and a word that has a capital in the
    /// user's own spelling (one without keeps its case: it may start a sentence). Whole words only,
    /// in any case, the longest first; one pass, so what went in is never replaced again. A blank
    /// in a heard-as text stands for any blanks. With nothing to replace, `text` as it came.
    static func apply(_ entries: [Entry], to text: String) -> String {
        var words: [String: String] = [:]
        for e in entries where e.word.contains(where: \.isUppercase) { words[fold(e.word)] = e.word }
        for e in entries { for h in e.heard { words[fold(h)] = e.word } }   // over another entry's spelling
        words[""] = nil
        guard !words.isEmpty else { return text }
        let any = words.keys.sorted { $0.count > $1.count }
            .map { $0.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"\s+"#) }
            .joined(separator: "|")
        // A mark too: it belongs to the letter before it.
        let edge = #"[\p{L}\p{N}\p{M}]"#
        guard let regex = try? NSRegularExpression(pattern: "(?<!\(edge))(?:\(any))(?!\(edge))", options: .caseInsensitive) else { return text }
        let source = text as NSString
        var out = "", end = 0
        for m in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            guard let word = words[fold(source.substring(with: m.range))] else { continue }
            out += source.substring(with: NSRange(location: end, length: m.range.location - end)) + word
            end = NSMaxRange(m.range)
        }
        return end == 0 ? text : out + source.substring(from: end)
    }

    /// `text` by the list as it is now.
    static func applied(to text: String) -> String { apply(load(), to: text) }

    /// The words that are in `text`, for Clean Up Dictation to keep: a small model told of others
    /// may put them in.
    static func words(_ entries: [Entry], in text: String) -> [String] {
        entries.map(\.word).filter { apply([Entry(word: "", heard: [$0])], to: text) != text }
    }

    /// One line, no control characters, single blanks, accents as one character with their letter.
    private static func tidy(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.map { $0.properties.generalCategory == .control ? " " : $0 }))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ").precomposedStringWithCanonicalMapping
    }

    /// What two texts that match have in common.
    private static func fold(_ s: String) -> String {
        s.split(whereSeparator: \.isWhitespace).joined(separator: " ").folding(options: .caseInsensitive, locale: nil)
    }
}
