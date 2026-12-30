import UIKit

/// Speech-to-text from the system keyboards' toolbar (#598). A keyboard has no microphone,
/// so its mic key hops to Prosper (`prosper://dictate?id=`), which starts the mic in the
/// foreground and keeps it on in the background (`DictationService`): after Done or ✕ it stays
/// ready for the next dictation, which needs no hop, for the minutes set in Settings (#2440). Back in the host,
/// the keyboard drives it over the App Group: its `Request` file and Darwin pings one way,
/// the app's `State` file (a heartbeat, the finished phrases, the unfinished tail) and a
/// `changed` ping the other. Apple's English, or Parakeet's 25 languages once downloaded (#2413).
enum Dictation {
    enum Ping: String, CaseIterable {
        case start, stop, cancel, changed
        var name: String { "eu.illegible.prosperios.dictation." + rawValue }
    }

    /// The app writes its state every second while a dictation runs; older than this, it's gone.
    static let stale: TimeInterval = 3
    /// A warm start the app hasn't taken up by then: it's gone after all, so the key hops.
    static let ackLimit: TimeInterval = 1.5
    /// Done's last phrase not back by then: the tail as last shown goes in instead.
    static let finishLimit: TimeInterval = 2
    /// Phrases of a dictation that ended this recently still go in when the keyboard is back.
    static let leftover: TimeInterval = 60
    /// A dictation with no new words for this long ends as Done (`DictationService`).
    static let quiet: TimeInterval = 30
    /// #2440: Settings' choices of how long the mic stays ready with no dictation, in minutes.
    static let readyChoices = [5, 10, 15]
    static let readyKey = "dictation.readyMinutes"
    /// `readyKey` in `defaults`, 10 for none or one not offered.
    static func readyMinutes(_ defaults: UserDefaults?) -> Int {
        let m = defaults?.integer(forKey: readyKey) ?? 0
        return readyChoices.contains(m) ? m : 10
    }

    /// #2441: the spoken language, Settings' or the strip's chip: Automatic (any of Parakeet's,
    /// or Apple's English), or held to Bulgarian or English. The app reads it at each dictation's
    /// start and each Parakeet pass. A plain enum, for the next model to map as it needs.
    enum Language: String, CaseIterable {
        case auto, bg, en
        var name: String {
            switch self { case .auto: "Automatic"; case .bg: "Bulgarian"; case .en: "English" }
        }
        /// The strip's chip.
        var short: String {
            switch self { case .auto: "Auto"; case .bg: "BG"; case .en: "EN" }
        }
        /// #3315: the strip while the speech model loads for it.
        var loading: String { self == .auto ? "Loading the speech model…" : "Loading \(name)…" }
        /// The chip's tap: Auto, BG, EN, round again.
        var next: Language { Self.allCases[(Self.allCases.firstIndex(of: self)! + 1) % Self.allCases.count] }
    }
    static let languageKey = "dictation.language"
    /// `languageKey` in `defaults`, Automatic for none or one unknown.
    static func language(_ defaults: UserDefaults?) -> Language {
        defaults?.string(forKey: languageKey).flatMap(Language.init(rawValue:)) ?? .auto
    }

    /// The keyboard's: the dictation it asked for, and how many of its phrases it has typed,
    /// so a reloaded keyboard types each exactly once.
    struct Request: Codable, Equatable {
        var id = UUID()
        var date: Date
        var applied = 0
    }

    /// The app's, for the request `id`. `phrases` only grow while it runs.
    struct State: Codable, Equatable {
        enum Phase: String, Codable {
            /// Permissions, the model, the mic: on its way to `listening`.
            case preparing, listening, finishing
            /// #2413: the mic off, Parakeet turning the whole recording into the text that
            /// replaces the preview; Done waits for it past `finishLimit`.
            case transcribing
            /// `id` is over at Done or ✕ (the app's own on silence too); the mic off (#2412), or
            /// ready for the next (`micBeat`, #2440).
            case ended
            /// The mic is off: Stop, a call or Siri (`note`).
            case off
        }
        var id: UUID?
        var phase: Phase
        var heartbeat: Date
        var phrases: [String] = []
        var tail = ""
        var note: String?
        /// #2440: the mic's own heartbeat, written with each state while the engine runs (also
        /// ready between dictations); nil with it off. Apart from `heartbeat`, so a ready mic
        /// never makes an old dictation's phrases fresh again (`leftover`).
        var micBeat: Date?
        /// #3315: `Language.loading` while the speech model still loads, the mic already
        /// recording; nil once it's ready or failed, and in a state saved before this.
        var loading: String?
        /// #3315: `loading` till there are words: they win.
        var loadingShown: String? { tail.isEmpty ? loading : nil }

        /// Preparing, listening or finishing: the mic on, or on its way.
        var isRunning: Bool { phase != .ended && phase != .off }

        /// The app is running a dictation with the mic on: a start needs no hop.
        func warm(at now: Date) -> Bool {
            isRunning && abs(now.timeIntervalSince(heartbeat)) < Dictation.stale
        }

        /// #2440: a dictation runs or the mic is ready for the next: a start needs no hop.
        func startsWarm(at now: Date) -> Bool {
            warm(at: now) || micBeat.map { abs(now.timeIntervalSince($0)) < Dictation.stale } == true
        }
    }

    /// The two files in a directory of the App Group's container.
    struct Store {
        let dir: URL

        static func shared() -> Store? {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: KeyboardSettings.suiteName)
                .map { Store(dir: $0.appendingPathComponent("Dictation", isDirectory: true)) }
        }

        var request: Request? {
            get { read("request.json") }
            nonmutating set { write(newValue, "request.json") }
        }
        var state: State? {
            get { read("state.json") }
            nonmutating set { write(newValue, "state.json") }
        }

        private func read<T: Decodable>(_ name: String) -> T? {
            (try? Data(contentsOf: dir.appendingPathComponent(name))).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
        }

        private func write<T: Encodable>(_ value: T?, _ name: String) {
            let url = dir.appendingPathComponent(name)
            guard let value else { try? FileManager.default.removeItem(at: url); return }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? JSONEncoder().encode(value).write(to: url, options: .atomic)
        }
    }

    static func url(_ id: UUID) -> URL { URL(string: "prosper://dictate?id=\(id.uuidString)")! }

    /// The request a `prosper://dictate` link carries.
    static func id(from url: URL) -> UUID? {
        guard url.scheme == "prosper", url.host == "dictate" else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "id" }?.value.flatMap(UUID.init(uuidString:))
    }

    /// A phrase as it goes in after `before`: a space between words, none at a line's or a
    /// bracket's start, nor before punctuation.
    static func spaced(_ phrase: String, after before: String) -> String {
        let p = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = before.last, let first = p.first, !last.isWhitespace,
              !"([{\"'“‘/".contains(last), !",.;:!?)]}”’".contains(first) else { return p }
        return " " + p
    }

    /// The user's English, the first English in their languages, else US English.
    static func english(_ preferred: [String]) -> String {
        preferred.first { $0 == "en" || $0.hasPrefix("en-") } ?? "en-US"
    }
}

/// Darwin notifications: system-wide, no payload, delivered on the main run loop. Observing
/// lasts as long as the object.
final class DarwinPings {
    private let handle: (Dictation.Ping) -> Void
    private static var center: CFNotificationCenter { CFNotificationCenterGetDarwinNotifyCenter() }

    init(_ pings: [Dictation.Ping], handle: @escaping (Dictation.Ping) -> Void) {
        self.handle = handle
        for ping in pings {
            CFNotificationCenterAddObserver(Self.center, Unmanaged.passUnretained(self).toOpaque(), { _, observer, name, _, _ in
                guard let observer, let name,
                      let ping = Dictation.Ping.allCases.first(where: { $0.name == name.rawValue as String }) else { return }
                let me = Unmanaged<DarwinPings>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async { me.handle(ping) }
            }, ping.name as CFString, nil, .deliverImmediately)
        }
    }

    deinit { CFNotificationCenterRemoveEveryObserver(Self.center, Unmanaged.passUnretained(self).toOpaque()) }

    static func post(_ ping: Dictation.Ping) {
        CFNotificationCenterPostNotification(center, CFNotificationName(ping.name as CFString), nil, nil, true)
    }
}

/// The keyboard's side of dictation (#598): the mic key, the listening strip, and each finished
/// phrase typed once. The app's heartbeat says whether a start can go straight to it or has to
/// hop. Done waits for the last phrase (`finishLimit`, then the tail as shown goes in), then
/// the bar may clean up what was typed (`clean`, #612), as at the app's own stop on silence
/// (#1080); ✕ types the finished phrases and drops
/// the tail, or while cleaning keeps them as spoken. Leaving mid-dictation (another app, the
/// keyboard down) is ✕, but not the hop to Prosper: back from it, the dictation goes on.
final class DictationClient {
    enum Strip: Equatable {
        case idle, opening, starting
        case listening(String)
        /// #3315: it records, the speech model not ready yet: what loads.
        case loading(String)
        /// `loading` (#3315): Done waits for the load.
        case finishing(String, loading: String? = nil)
        /// Done's text with the model (#612): ✕ keeps it as spoken.
        case cleaning
    }

    let store: Dictation.Store
    var now: () -> Date = Date.init
    var ping: (Dictation.Ping) -> Void = DarwinPings.post
    /// Opens Prosper (the controller's responder-chain open), then whether iOS did.
    var open: (URL, @escaping (Bool) -> Void) -> Void = { $1(false) }
    var insert: (String) -> Void = { _ in }
    var onStrip: (Strip) -> Void = { _ in }
    var hint: (String) -> Void = { _ in }
    /// At Done's end (#612) or the app's on silence (#1080): the bar's cleanup under way (`SuggestionBar.cleanUp`), nil with none.
    var clean: () -> Task<Void, Never>? = { nil }
    /// That cleanup, till it's back (`cleaned`), ✕ or the keyboard going cancels it.
    private(set) var cleaning: Task<Void, Never>?
    /// Polls while a dictation runs (a lost ping, the timeouts); off in tests.
    var polls = true

    private(set) var strip = Strip.idle {
        didSet { if strip != oldValue { onStrip(strip) }; poll() }
    }
    private(set) var request: Dictation.Request?
    /// When the strip's current wait began (`ackLimit`, `finishLimit`).
    private var since = Date.distantPast
    /// The key opened Prosper: the keyboard going away now isn't the user leaving.
    private(set) var hopping = false
    private var pings: DarwinPings?
    private var timer: Timer?

    init(store: Dictation.Store) { self.store = store }

    /// The mic key: start, or Done while one runs.
    func tap() {
        switch strip {
        case .idle: start()
        case .starting, .listening, .loading: done()
        case .opening, .finishing, .cleaning: break
        }
    }

    func done() {
        guard request != nil else { return end() }
        ping(.stop)
        since = now()
        if case .listening(let tail) = strip { strip = .finishing(tail) } else { strip = .finishing("") }
        sync()
    }

    /// ✕: the finished phrases go in, the tail doesn't.
    func cancel() {
        guard request != nil else { return end() }
        if let s = mine() { apply(s) }
        ping(.cancel)
        end()
    }

    func appear() {
        hopping = false
        if pings == nil { pings = DarwinPings([.changed]) { [weak self] _ in self?.sync() } }
        guard let saved = store.request else { return end() }
        guard store.state?.id == saved.id else {   // never taken up: the hop failed
            store.request = nil
            return end()
        }
        request = saved
        strip = .starting
        sync()
    }

    func disappear() {
        pings = nil
        if !hopping, request != nil || cleaning != nil { cancel() }
        timer?.invalidate()
        timer = nil
    }

    /// The app's state for this request, read afresh: phrases typed, the strip follows.
    func sync() {
        guard request != nil else { return }
        let s = mine(), t = now()
        if let s { apply(s) }
        let live = s?.warm(at: t) ?? false
        if let s, !live {   // over: Done's end, the mic off, or the app gone
            if s.phase != .ended {
                if case .finishing(let shown, _) = strip, !shown.isEmpty { insert(shown) }   // Done's, never finalized
                end()   // #2417: the strip gone first, so a hint shown in it (the terminal's) stays
                return hint(s.note ?? "The mic stopped — tap it to start again")
            }
            return end(cleaning: clean())   // #1080: Done's, or the app's own on silence (`quiet`): both clean up
        }
        switch strip {
        case .idle, .opening, .cleaning: break
        case .starting:
            if let s { strip = s.phase == .preparing ? .starting : listening(s) }
            else if t.timeIntervalSince(since) > Dictation.ackLimit { hop() }
        case .listening, .loading:
            if let s { strip = listening(s) } else { end() }   // another request took the mic
        case .finishing(let shown, let loading):
            if t.timeIntervalSince(since) > Dictation.finishLimit, s?.phase != .transcribing {   // #2413
                if !shown.isEmpty { insert(shown) }
                end(cleaning: clean())
            } else if let s, !s.tail.isEmpty || s.loading != loading {
                strip = .finishing(s.tail.isEmpty ? shown : s.tail, loading: s.loading)
            }
        }
    }

    private func listening(_ s: Dictation.State) -> Strip {
        s.loadingShown.map(Strip.loading) ?? .listening(s.tail)
    }

    private func start() {
        let r = Dictation.Request(date: now())
        store.request = r
        request = r
        since = now()
        if store.state?.startsWarm(at: now()) == true {   // #2440: a ready mic too
            ping(.start)
            strip = .starting
        } else {
            hop()
        }
    }

    private func hop() {
        guard let request else { return }
        hopping = true
        strip = .opening
        open(Dictation.url(request.id)) { [weak self] opened in
            guard let self, !opened else { return }
            // The request stays: Prosper opened by hand soon takes it up (`DictationService`).
            self.strip = .idle
            self.hint("Open Prosper to start the mic")
        }
    }

    private func mine() -> Dictation.State? {
        store.state.flatMap { $0.id != nil && $0.id == request?.id ? $0 : nil }
    }

    /// The phrases past `applied`, in one insert, then counted: each goes in once, a reloaded
    /// keyboard reading the count back. None once the dictation is long over (`leftover`).
    private func apply(_ s: Dictation.State) {
        guard var r = request, s.phrases.count > r.applied,
              abs(now().timeIntervalSince(s.heartbeat)) < Dictation.leftover else { return }
        insert(s.phrases[r.applied...].joined(separator: " "))
        r.applied = s.phrases.count
        request = r
        store.request = r
    }

    /// The cleanup's back (#612): the strip goes.
    func cleaned() {
        cleaning = nil
        end()
    }

    /// Over, or on to Done's cleanup (`task`); a cleanup under way is dropped.
    private func end(cleaning task: Task<Void, Never>? = nil) {
        if request != nil { store.request = nil }
        request = nil
        cleaning?.cancel()
        cleaning = task
        strip = task == nil ? .idle : .cleaning
    }

    private func poll() {
        guard polls else { return }
        if strip == .idle || pings == nil {
            timer?.invalidate()
            timer = nil
        } else if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.sync() }
            timer?.tolerance = 0.05   // #764: a backstop to the pings; iOS may batch its wakeups
        }
    }
}

/// The strip over the suggestion bar while dictating (#598): a red dot, the words not yet
/// typed, Done and ✕; while the speech model loads (#3315) or cleaning up (#612) a spinner in the dot's place, ✕ to keep it as spoken.
/// #2441: by Done, the language chip: a tap cycles Auto, BG, EN, in the App Group's
/// `Dictation.languageKey`, which the app reads at the next Parakeet pass and dictation start.
final class DictationStrip: UIView {
    let label = UILabel()
    let doneButton = UIButton(configuration: .plain())
    let languageButton = UIButton(configuration: .plain())
    /// #2441: where the chip's pick goes; the App Group's, a scratch suite in tests.
    var defaults: () -> UserDefaults? = KeyboardSettings.store
    let cancelButton = UIButton(configuration: .plain())
    let spinner = UIActivityIndicatorView(style: .medium)
    private let dot = UIView()
    /// #2417: in the dot's place while a note shows (`note`), as the app's "The mic is off".
    private let micOff = UIImageView(image: UIImage(systemName: "mic.slash"))
    private let middle = UIView()
    /// What the strip says, whole; the label shows its newest words that fit (`fit`, #2412).
    private var text = ""
    /// #2417: how long a note stays up; till then a tap on the strip or the next `show` clears it.
    static var noteShown: TimeInterval = 4
    private(set) var noting = false
    private var noteTimer: Timer?

    init(done: @escaping () -> Void, cancel: @escaping () -> Void) {
        super.init(frame: .zero)
        isHidden = true
        micOff.isHidden = true
        micOff.isAccessibilityElement = false
        dot.backgroundColor = .systemRed
        dot.layer.cornerRadius = 5
        dot.isAccessibilityElement = false
        label.font = .systemFont(ofSize: 16)
        label.lineBreakMode = .byTruncatingHead   // the latest words show
        label.numberOfLines = 3
        doneButton.configuration?.title = "Done"
        doneButton.addAction(UIAction { _ in done() }, for: .touchUpInside)
        languageButton.configuration?.contentInsets = .init(top: 4, leading: 6, bottom: 4, trailing: 6)
        languageButton.addAction(UIAction { [weak self] _ in self?.cycleLanguage() }, for: .touchUpInside)
        cancelButton.configuration?.image = UIImage(systemName: "xmark")
        cancelButton.accessibilityLabel = "Cancel dictation"
        cancelButton.addAction(UIAction { [weak self] _ in
            if self?.noting == true { self?.show(.idle) } else { cancel() }   // #2417: ✕ on a note dismisses it
        }, for: .touchUpInside)
        // ✕ and Done hug the edges; the dot and words sit centred between them, a long tail
        // filling the middle (#600).
        spinner.hidesWhenStopped = true
        let status = UIStackView(arrangedSubviews: [dot, micOff, spinner, label])
        status.spacing = 8
        status.alignment = .center
        status.translatesAutoresizingMaskIntoConstraints = false
        middle.addSubview(status)
        let row = UIStackView(arrangedSubviews: [cancelButton, middle, languageButton, doneButton])
        row.spacing = 4
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        let centred = status.centerXAnchor.constraint(equalTo: centerXAnchor)
        centred.priority = .defaultLow - 1   // below the label's own width: a long tail shifts, not shrinks
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 4),
            row.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -4),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            middle.heightAnchor.constraint(equalTo: row.heightAnchor),
            status.leadingAnchor.constraint(greaterThanOrEqualTo: middle.leadingAnchor),
            status.trailingAnchor.constraint(lessThanOrEqualTo: middle.trailingAnchor),
            status.centerYAnchor.constraint(equalTo: middle.centerYAnchor),
            centred,
            cancelButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            dot.widthAnchor.constraint(equalToConstant: 10),
            dot.heightAnchor.constraint(equalToConstant: 10),
        ])
        for b in [cancelButton, languageButton, doneButton] { b.setContentHuggingPriority(.required, for: .horizontal) }
        middle.setContentHuggingPriority(.fittingSizeLevel, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        restyle()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// In the theme's colours, Done in its accent (#626); the bar's `restyle` calls it again.
    func restyle() {
        backgroundColor = TerminalKeyboard.Style.backdrop
        label.textColor = TerminalKeyboard.Style.label
        doneButton.configuration?.baseForegroundColor = TerminalKeyboard.Style.accent
        cancelButton.configuration?.baseForegroundColor = TerminalKeyboard.Style.icon
        languageButton.configuration?.baseForegroundColor = TerminalKeyboard.Style.hint
        spinner.color = TerminalKeyboard.Style.hint
        micOff.tintColor = TerminalKeyboard.Style.hint
    }

    func show(_ strip: DictationClient.Strip) {
        noteTimer?.invalidate()
        noteTimer = nil
        noting = false
        micOff.isHidden = true
        isHidden = strip == .idle
        doneButton.isHidden = strip == .opening || strip == .cleaning
        languageButton.isHidden = doneButton.isHidden
        showLanguage()
        cancelButton.accessibilityLabel = strip == .cleaning ? "Keep as spoken" : "Cancel dictation"
        var busy = strip == .cleaning
        switch strip {
        case .idle: text = ""
        case .opening: text = "Opening Prosper…"
        case .starting: text = "Starting the mic…"
        case .listening(let tail): text = tail.isEmpty ? "Listening…" : tail
        case .loading(let what): text = what; busy = true
        case .finishing("", let what?): text = what; busy = true
        case .finishing(let tail, _): text = tail + "…"
        case .cleaning: text = "Cleaning up…"
        }
        label.accessibilityLabel = text
        fit()
        setNeedsLayout()
        dot.isHidden = strip == .idle || strip == .opening || busy
        if busy { spinner.startAnimating() } else { spinner.stopAnimating() }
        if case .listening = strip {
            if dot.layer.animation(forKey: "pulse") == nil {
                let pulse = CABasicAnimation(keyPath: "opacity")
                pulse.fromValue = 1
                pulse.toValue = 0.3
                pulse.duration = 0.8
                pulse.autoreverses = true
                pulse.repeatCount = .infinity
                pulse.isRemovedOnCompletion = false   // survives the keyboard going to the background
                dot.layer.add(pulse, forKey: "pulse")
            }
        } else {
            dot.layer.removeAnimation(forKey: "pulse")
        }
        UIAccessibility.post(notification: .layoutChanged, argument: label)
    }

    /// #2417: the client's hint (`DictationClient.hint`: the mic or Speech Recognition denied,
    /// the model not loaded) where the dictation was, beside a crossed-out mic, for `noteShown`.
    func note(_ text: String) {
        show(.idle)
        noting = true
        isHidden = false
        doneButton.isHidden = true
        languageButton.isHidden = true
        dot.isHidden = true
        micOff.isHidden = false
        cancelButton.accessibilityLabel = "Dismiss"
        self.text = text
        label.accessibilityLabel = text
        fit()
        setNeedsLayout()
        UIAccessibility.post(notification: .announcement, argument: text)
        noteTimer = Timer.scheduledTimer(withTimeInterval: Self.noteShown, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { if self?.noting == true { self?.show(.idle) } }
        }
    }

    /// #2441: the chip's tap: the next language, kept for the app.
    func cycleLanguage() {
        defaults()?.set(Dictation.language(defaults()).next.rawValue, forKey: Dictation.languageKey)
        showLanguage()
    }

    private func showLanguage() {
        let l = Dictation.language(defaults())
        languageButton.configuration?.attributedTitle = AttributedString(l.short, attributes: .init([.font: UIFont.systemFont(ofSize: 13, weight: .semibold)]))
        languageButton.accessibilityLabel = "Dictation language: \(l.name)"
    }

    /// #2417: a tap on a note clears it.
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if noting { show(.idle) } else { super.touchesEnded(touches, with: event) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        fit()
    }

    /// #2412: the words wrap to as many lines as the strip's height holds (three at most), the
    /// newest always showing; unlaid out, the text whole.
    private func fit() {
        let font = label.font ?? .systemFont(ofSize: 16)
        let width = middle.bounds.width - 30   // the dot or spinner and the gap
        let lines = max(1, min(3, Int(bounds.height / font.lineHeight)))
        guard width > 0 else { label.text = text; return }
        if label.preferredMaxLayoutWidth != width { label.preferredMaxLayoutWidth = width }
        if label.numberOfLines != lines { label.numberOfLines = lines }
        let shown = Self.newest(text) { t in
            (t as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin,
                                         attributes: [.font: font], context: nil).height <= CGFloat(lines) * font.lineHeight + 0.5
        }
        if label.text != shown { label.text = shown }
    }

    /// `text` whole when it fits, else "…" and its newest words that do, cut at a word (#2412).
    /// One word too long for it all still comes back, for the label to cut at its head.
    static func newest(_ text: String, fits: (String) -> Bool) -> String {
        guard !fits(text) else { return text }
        var words = text.split(whereSeparator: \.isWhitespace)[...]
        while words.count > 1 {
            words = words.dropFirst()
            let t = "…" + words.joined(separator: " ")
            if fits(t) { return t }
        }
        return "…" + (words.first.map(String.init) ?? "")
    }
}
