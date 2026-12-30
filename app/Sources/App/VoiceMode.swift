import Combine
import Foundation
import OSLog
import UIKit

/// #3332: voice mode's microphone, `DictationService` or a test's own.
@MainActor
struct VoiceEar {
    var start: @MainActor (UUID, VoicePause.Mode) -> Void
    var end: @MainActor (UUID) -> Void
    var cancel: @MainActor (UUID) -> Void
    var state: @MainActor () -> Dictation.State?
    var ending: @MainActor () -> VoicePause.Ending?
    /// After each change of `state`, on the main queue.
    var changed: AnyPublisher<Void, Never>
    /// The speech model stays loaded meanwhile.
    var keep: @MainActor (Bool) -> Void

    static func live() -> VoiceEar {
        #if DEBUG
        if let text = ProcessInfo.processInfo.environment["PROSPER_VOICE_TEXT"], !text.isEmpty {
            return .typed(text.components(separatedBy: "|"))
        }
        #endif
        let s = DictationService.shared
        return VoiceEar(start: { s.startVoice($0, $1) }, end: { s.endVoice($0) }, cancel: { s.cancelVoice($0) },
                        state: { s.state }, ending: { s.voiceEnding },
                        changed: s.$state.map { _ in }.receive(on: DispatchQueue.main).eraseToAnyPublisher(),
                        keep: { s.keepModel($0) })
    }

    #if DEBUG
    /// The simulator's: each recording takes the next of `texts`, the last one again and again; the mic is
    /// never on. A tap ends after the pause, as speech does.
    static func typed(_ texts: [String]) -> VoiceEar {
        var left = texts
        var text = ""
        var state: Dictation.State?
        var ending: VoicePause.Ending?
        let changed = PassthroughSubject<Void, Never>()
        let over = { (id: UUID, why: VoicePause.Ending) in
            guard state?.id == id, state?.isRunning == true else { return }
            ending = why
            state = Dictation.State(id: id, phase: .ended, heartbeat: Date(), phrases: why.dropsWords ? [] : [text])
            changed.send()
        }
        return VoiceEar(start: { id, mode in
            if state?.id != id {
                text = left.count > 1 ? left.removeFirst() : left.first ?? ""
                ending = nil
                state = Dictation.State(id: id, phase: .listening, heartbeat: Date(), tail: text)
                changed.send()
            }
            guard mode == .tap else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(VoicePause.pause) * VoicePause.slot) { over(id, .pause) }
        }, end: { over($0, .asked) }, cancel: { over($0, .cancelled) }, state: { state }, ending: { ending },
        changed: changed.receive(on: DispatchQueue.main).eraseToAnyPublisher(), keep: { _ in })
    }
    #endif
}

/// #3332: the open X-ray follow, `VoiceFollow` or a test's own.
struct VoiceTail {
    var events: AsyncStream<VoiceEvent>
    var expect: (String) -> Void
    var stop: () -> Void
}

/// #3332: what the phone says and shows by itself, in the language of the person's own words.
enum VoiceLine {
    typealias Language = VoiceText.Language

    /// After `told`: what the session does now. `said` leaves out a title the voice of `l` can't read.
    static func delivered(_ l: Language, state: String?, title: String?, questions: Int) -> (shown: String, said: String) {
        let en = l == .english
        let done = en ? "Delivered." : "Доставено."
        switch state {
        case "blocked":
            let t = done + (en ? " It is waiting for you on the screen. Voice cannot answer that."
                               : " Чака те на екрана. С глас не може да се отговори на това.")
            return (t, t)
        case "working":
            let ends = CharacterSet(charactersIn: ".!?…:;").union(.whitespacesAndNewlines)
            func working(_ title: String?) -> String {
                let t = title?.trimmingCharacters(in: ends) ?? ""
                return done + (en ? " It is working\(t.isEmpty ? "" : " on \(t)"). It answers when this step ends."
                                  : " Работи\(t.isEmpty ? "" : " по \(t)"). Ще отговори, когато стъпката свърши.")
            }
            let spoken = title.flatMap { VoiceText.spoken($0) }
            let reads = spoken.map { !en || $0.language == .english } ?? false
            return (working(title), working(reads ? spoken?.text : nil))
        default:
            guard questions > 0 else { return (done, done) }
            let one = questions == 1
            let t = done + (en ? " It also has \(questions) open question\(one ? "; name it" : "s; name one") to answer it."
                               : " Има и \(questions) \(one ? "отворен въпрос" : "отворени въпроса"); назови \(one ? "го" : "въпроса"), за да отговориш.")
            return (t, t)
        }
    }

    static func noAnswer(_ l: Language) -> String {
        l == .english ? "No answer yet. I don't know if it read the message." : "Още няма отговор. Не знам дали е прочела съобщението."
    }
    static func finished(_ l: Language) -> String { l == .english ? "It finished without a spoken answer." : "Приключи без отговор." }
    static func unknown(_ l: Language) -> String { l == .english ? "I don't know if it arrived." : "Не знам дали пристигна." }
    static func tooLong(_ l: Language) -> String {
        l == .english ? "That was over 3 minutes. Nothing was sent." : "Това беше над 3 минути. Нищо не е изпратено."
    }
    static let heardNothing = "I heard nothing. Nothing was sent."
    static let left = "Stopped when you left Prosper. Nothing was sent."
    static let noVoice = "This phone has no voice for that language. Get one in Settings, Accessibility, Spoken Content, Voices."

    /// How a refusal reads, what of it is said, and whether it can be sent again: under its id, or a new one.
    static func refused(_ why: TellRefusal, stored: Bool, _ l: Language) -> (shown: String, said: String, retry: VoiceMode.Retry?) {
        let en = l == .english
        var said = en ? "Not delivered." : "Не е доставено."
        let notSent = en ? "Not sent." : "Не е изпратено."
        var more = ""
        var retry: VoiceMode.Retry?
        switch why {
        case .text(.tooLong): said = notSent + (en ? " The message is too long." : " Съобщението е твърде дълго.")
        case .text, .badId: said = notSent
        case .unreachable: said = notSent + (en ? " Your Mac could not be reached." : " Няма връзка с Mac-а."); retry = .same
        case .server(let words): said = notSent; more = words; retry = .same
        case .oldMac: said += en ? " Update Prosper on your Mac to use voice." : " Обнови Prosper на Mac-а, за да ползваш глас."
        case .notClaude: said += en ? " Voice works with Claude sessions for now." : " Засега гласът работи само със сесии на Claude."
        case .noInbox: said += en ? " The session takes no messages now." : " Сесията не приема съобщения сега."; retry = .same
        case .idTaken: retry = .fresh
        case .notTold: retry = .same
        case .usage, .otherSession: break
        }
        if stored { said += en ? " It is saved in the ledger." : " Запазено е в дневника." }
        return (more.isEmpty ? said : "\(said) \(more)", said, retry)
    }
}

/// #3332: talking to a session: a press records, the words go to the session as a message, and its answer
/// is spoken. It never types into the terminal, never answers a prompt, and keeps every word in memory only.
@MainActor
final class VoiceMode: ObservableObject {
    enum Phase: Equatable {
        case idle, listening
        /// The mic is off, the final words are on their way.
        case finishing
        case sending, delivered
        /// The message is in the session's transcript.
        case reading
        /// It answered; its turn goes on.
        case working
        case done, failed
    }
    /// "Send Again": with the message's own id, or a new one where that id is another text's.
    enum Retry { case same, fresh }

    /// What the voice needs from outside; tests put their own in.
    @MainActor
    struct Parts {
        var ear: VoiceEar
        var speaker: VoiceSpeaker
        var follow: @MainActor () -> VoiceTail
        var tell: @MainActor (_ id: String, _ text: String) async -> TellResult
        var defaults: UserDefaults? = .standard
        var now: () -> Date = { Date() }
        var keepAwake: @MainActor (Bool) -> Void = { UIApplication.shared.isIdleTimerDisabled = $0 }
        var felt: @MainActor () -> Void = { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        var log: (String) -> Void = { Logger(subsystem: "eu.illegible.prosper", category: "voice").notice("\($0, privacy: .public)") }
    }

    private struct Message {
        var id: String
        let words: String
        let language: VoiceText.Language
        var stage = Phase.failed
        var line = ""
        /// It was never sent: the card says "Send", not "Send Again".
        var unsent = true
        var retry: Retry?
        var arrived = false, answered = false, ended = false, sawWork = false, saidNoAnswer = false
        /// The Mac's answer to the tell is still out.
        var telling = false
        /// For the log: seconds are counted from `pressed`.
        let pressed: Date
        var over, text, sentAt, told, arrivedAt, reply, voice: Date?
        var logged = false
    }

    static let tapLimit: TimeInterval = 0.35, noAnswerAfter: TimeInterval = 60, longestAwake: TimeInterval = 300
    /// A state seen this long is no passing one; after a return the follow and the list need longer.
    static let settled: TimeInterval = 5, afterReturn: TimeInterval = 10
    static let mutedKey = "voice.muted", hintKey = "voice.hintSeen"

    /// iOS 26 only, and not the Mac app: dictation doesn't run elsewhere.
    static var offered: Bool {
        #if targetEnvironment(macCatalyst)
        return false
        #else
        if #available(iOS 26, *) { return true }
        return false
        #endif
    }

    // MARK: What the screen tells

    /// The session's current row.
    @Published var session: DchSession {
        didSet {
            guard session.state != oldValue.state else { return }
            restingSince = isWorking ? nil : restingSince ?? parts.now()
            markWork()
        }
    }
    var questions = 0
    @Published var connected = true
    let ops: Set<SessionVerb>
    /// A recording starts: the terminal's own dictation, its panels and the camera go.
    var onStart: () -> Void = {}
    /// Why a press did nothing.
    var onReason: (String) -> Void = { _ in }

    // MARK: What the card shows

    @Published private(set) var open = false
    @Published private(set) var phase = Phase.idle
    @Published private(set) var words = ""
    @Published private(set) var status = ""
    /// The session's answer, as it is spoken.
    @Published private(set) var answer: String?
    /// The answer was not heard to its end.
    @Published private(set) var playable = false
    /// "Send", "Send Again", or no such button.
    @Published private(set) var sendTitle: String?
    @Published private(set) var speaking = false
    @Published var showsHint = false
    @Published var muted: Bool {
        didSet {
            guard muted != oldValue else { return }
            parts.defaults?.set(muted, forKey: Self.mutedKey)
            parts.speaker.muted = muted
        }
    }

    private let parts: Parts
    private var recording: (uuid: UUID, pressed: Date, holding: Bool)?
    private var overAt: Date?
    private var messages: [Message] = []
    /// Why nothing was sent, or a missing voice.
    private var note = ""
    /// Answers that came while the mic was on.
    private var held: [VoiceAnswer] = []
    private var given = Set<Int>()   // offsets of the answers' texts
    private var lastAnswer: VoiceText.Spoken?
    private var said: String?
    private var lines = 0, answers = 0   // with the speaker now: the phone's own, the session's
    private var title: String?
    private var toldQuestions = false
    private var tail: VoiceTail?
    private var reader: Task<Void, Never>?
    private var ticker: Timer?
    private var subs = Set<AnyCancellable>()
    private var front = true
    private var frontSince = Date.distantPast
    private var restingSince: Date?
    private var speakingSince: Date?
    private var awakeSince = Date.distantPast
    private var awake = false, kept = false

    init(session: DchSession, ops: Set<SessionVerb>, parts: Parts) {
        self.session = session
        self.ops = ops
        self.parts = parts
        muted = parts.defaults?.bool(forKey: Self.mutedKey) ?? false
        parts.speaker.muted = muted
        restingSince = session.state == "working" ? nil : parts.now()
        parts.ear.changed.sink { [weak self] in MainActor.assumeIsolated { self?.heard() } }.store(in: &subs)
        parts.speaker.$speaking.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }.store(in: &subs)
    }

    /// nil where voice can't run at all.
    static func live(session: DchSession, ops: Set<SessionVerb>, over transport: SessionTransport) -> VoiceMode? {
        guard offered else { return nil }
        let name = session.name
        return VoiceMode(session: session, ops: ops, parts: Parts(ear: .live(), speaker: VoiceSpeaker(), follow: {
            let f = VoiceFollow(name: name) { transport }
            return VoiceTail(events: f.events, expect: { f.expect($0) }, stop: { f.stop() })
        }, tell: { id, text in
            // The person may leave Prosper the moment they let go: iOS gives the message time to get out.
            var task = UIBackgroundTaskIdentifier.invalid
            let over = {
                guard task != .invalid else { return }
                UIApplication.shared.endBackgroundTask(task)
                task = .invalid
            }
            task = UIApplication.shared.beginBackgroundTask(withName: "voice message", expirationHandler: over)
            defer { over() }
            return await transport.tell(name: name, id: id, text: text)
        }))
    }

    // MARK: The button

    /// None for a shell.
    var hasButton: Bool { VoiceBlock.block(session, ops: ops) != .notAgent }

    /// Why a press does nothing; nil when it works.
    var reason: String? {
        switch VoiceBlock.block(session, ops: ops) {
        case .codex?, .notAgent?: return "Voice works with Claude sessions for now."
        case .otherHost?: return "Voice works with sessions on this Mac for now."
        // dch's own server lists "create"; Prosper serves it unlisted (`SessionVerb`).
        case .oldMac?: return ops.contains(.create) ? "Update dch on this host to use voice." : "Update Prosper on your Mac to use voice."
        case nil: return connected ? nil : "Not connected."
        }
    }

    /// The mic went down: it listens at once. While it listens without being held: send now.
    func press() {
        if let r = recording {
            if !r.holding, phase == .listening { parts.ear.end(r.uuid) }
            return
        }
        if let reason { return onReason(reason) }
        guard phase != .sending else { return }
        onStart()   // first: it may bring back a keyboard the card has no room over
        show()
        let uuid = UUID(), at = parts.now()
        recording = (uuid, at, true)
        (overAt, note, said, awakeSince, words) = (nil, "", nil, at, "")
        if tail == nil { openTail() }
        parts.speaker.stop()   // the sound's session is back before the mic takes it
        parts.felt()
        parts.ear.start(uuid, .hold)
        refresh()
    }

    /// Let go: a tap goes on till a pause, a hold is over.
    func release() {
        guard let r = recording, r.holding else { return }
        recording?.holding = false
        guard let s = parts.ear.state(), s.id == r.uuid, s.isRunning else { return }   // over already; else it would start again
        if parts.now().timeIntervalSince(r.pressed) < Self.tapLimit { parts.ear.start(r.uuid, .tap) } else { parts.ear.end(r.uuid) }
    }

    /// iOS took the touch away (an alert, a gesture): not the person's "send".
    func pressLost() {
        if recording?.holding == true { drop("") }
    }

    /// VoiceOver's double tap: start, and send.
    func toggle() {
        press()
        release()
    }

    // MARK: The card

    private func show() {
        guard !open else { return }
        open = true
        toldQuestions = false
        showsHint = parts.defaults?.bool(forKey: Self.hintKey) != true
        parts.defaults?.set(true, forKey: Self.hintKey)
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] t in
            guard let self else { return t.invalidate() }
            MainActor.assumeIsolated { self.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    /// ✕, or the session left: what records is dropped, what was sent stays sent, nothing is said any more.
    func close() {
        guard open else { return }
        open = false
        if let r = recording { recording = nil; parts.ear.cancel(r.uuid) }
        parts.speaker.stop()
        ticker?.invalidate()
        ticker = nil
        reader?.cancel()
        reader = nil
        tail?.stop()
        tail = nil
        messages.indices.forEach(log)
        (messages, held, note, title) = ([], [], "", nil)
        (lastAnswer, answer, playable) = (nil, nil, false)
        refresh()
    }

    /// What records is dropped and the card stays (a panel goes over it).
    func stopListening() { drop("") }

    /// Prosper leaves the screen: nothing is recorded there. A text being said may end.
    func background() {
        front = false
        drop(VoiceLine.left)
        refresh()
    }

    func foreground() {
        guard !front else { return }
        front = true
        frontSince = parts.now()
        refresh()
    }

    func stopSpeaking() { parts.speaker.stop() }

    /// The answer that was not heard, or not to its end.
    func play() {
        guard recording == nil, !speaking, let a = lastAnswer else { return }
        say(a)
        refresh()
    }

    func sendAgain() {
        guard recording == nil, let i = messages.indices.last, let how = messages[i].retry else { return }
        parts.speaker.stop()
        if how == .fresh { messages[i].id = VoiceMessage.newId() }
        awakeSince = parts.now()
        send(i)
    }

    // MARK: The recording

    private func heard() {
        guard let r = recording, let s = parts.ear.state() else { return }
        guard s.id == r.uuid else { return drop("") }   // another dictation took the mic
        if s.phase != .preparing, s.phase != .listening, overAt == nil {
            overAt = parts.now()
            parts.felt()
        }
        if s.isRunning {
            words = Self.join(s.phrases + [s.tail])
            return refresh()
        }
        let ending = s.phase == .ended ? parts.ear.ending() : nil   // off: a call can still leave .pause there
        let text = Self.join(s.phase == .off ? s.phrases + [s.tail] : s.phrases)
        recording = nil
        if text.isEmpty {
            note = s.note ?? VoiceLine.heardNothing
        } else {
            let l = VoiceText.language(of: text)
            messages.append(Message(id: VoiceMessage.newId(), words: text, language: l, pressed: r.pressed, over: overAt, text: parts.now()))
            let i = messages.count - 1
            (lastAnswer, answer, playable) = (nil, nil, false)
            if ending == .pause || ending == .asked {
                send(i)
            } else {   // a call, the mic gone, or over 3 minutes: theirs to send
                messages[i].retry = .same
                if ending == .tooLong {
                    messages[i].line = VoiceLine.tooLong(l)
                    say(messages[i].line, l)
                } else {
                    messages[i].line = [s.note, "Nothing was sent."].compactMap { $0 }.joined(separator: ". ")
                }
            }
        }
        flush()
        refresh()
    }

    private static func join(_ parts: [String]) -> String {
        parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func drop(_ why: String) {
        guard let r = recording else { return }
        recording = nil   // first: its end is no news
        parts.ear.cancel(r.uuid)
        note = why
        flush()
        refresh()
    }

    // MARK: The message

    private func send(_ i: Int) {
        let (id, text) = (messages[i].id, messages[i].words)
        (messages[i].stage, messages[i].line, messages[i].retry, messages[i].unsent) = (.sending, "", nil, false)
        (messages[i].sentAt, messages[i].telling) = (parts.now(), true)
        tail?.expect(id)   // before it is told: a chapter read earlier is not looked at again
        refresh()
        Task { [weak self, tell = parts.tell] in
            let result = await tell(id, text)
            self?.told(id, result)
        }
    }

    private func told(_ id: String, _ result: TellResult) {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return }   // closed meanwhile
        let l = messages[i].language
        messages[i].telling = false
        var ok = false
        if case .told = result { (messages[i].told, ok) = (parts.now(), true) }
        let m = messages[i]
        if m.arrived, !ok || m.answered || m.ended || i != messages.count - 1 {   // #3367: the transcript is further: no news
            logReplied()
        } else if ok {
            let line = VoiceLine.delivered(l, state: session.state, title: title, questions: toldQuestions ? 0 : questions)
            messages[i].line = line.shown
            if questions > 0, session.state != "blocked", !isWorking, recording == nil { toldQuestions = true }
            say(line.said, l)
            settle(i)
        } else if case .refused(let why, let stored) = result {
            let r = VoiceLine.refused(why, stored: stored, l)
            fail(i, r.shown, r.said, r.retry)
        } else {
            fail(i, VoiceLine.unknown(l), VoiceLine.unknown(l), .same)
        }
        refresh()
    }

    private func fail(_ i: Int, _ shown: String, _ said: String, _ retry: Retry?) {
        (messages[i].stage, messages[i].line, messages[i].retry) = (.failed, shown, retry)
        say(said, messages[i].language)
    }

    /// How far a message is.
    private func settle(_ i: Int) {
        let m = messages[i]
        messages[i].retry = nil
        messages[i].stage = m.ended ? .done : m.answered ? .working : m.arrived ? .reading : .delivered
    }

    // MARK: The answer

    private func openTail() {
        let t = parts.follow()
        tail = t
        reader = Task { [weak self] in
            for await e in t.events {
                guard !Task.isCancelled else { return }
                self?.on(e)
            }
        }
    }

    private func on(_ e: VoiceEvent) {
        let at = parts.now()
        switch e {
        case .title(let t): title = t
        case .arrived(let id):
            update(id) { $0.arrived = true; $0.arrivedAt = at }
            markWork()
        case .reply(let a), .response(let a):
            given.insert(a.offset)
            if recording == nil { give(a) } else { held.append(a) }
        case .answered(let id, let offset):
            let has = given.contains(offset)   // not when dch left the text out
            update(id) { if has { $0.answered = true; $0.reply = $0.reply ?? at } }
        case .ended(let id, let offset):
            let has = given.contains(offset)
            update(id) {
                $0.ended = true
                if has { $0.answered = true; $0.reply = $0.reply ?? at }
            }
            if let i = messages.firstIndex(where: { $0.id == id }), !messages[i].answered { silentEnd(i) }
        }
        logReplied()
        refresh()
    }

    /// The line of each message replied to, once the Mac has answered its tell too.
    private func logReplied() {
        guard recording == nil else { return }
        for i in messages.indices where messages[i].reply != nil {
            if answers > 0 { messages[i].voice = messages[i].voice ?? parts.now() }
            if !messages[i].telling { log(i) }
        }
    }

    /// In the transcript before the Mac's "told": the transcript leads, and the mic is free (#3367).
    private func update(_ id: String, _ change: (inout Message) -> Void) {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return }
        change(&messages[i])
        if messages[i].arrived || messages[i].stage != .sending { settle(i) }
    }

    /// Said once: `tick` can find the turn over before its end is read.
    private func silentEnd(_ i: Int) {
        let line = VoiceLine.finished(messages[i].language), again = messages[i].line == line
        (messages[i].stage, messages[i].line) = (.done, line)
        if !again { say(line, messages[i].language) }
    }

    private func flush() {
        let all = held
        held = []
        all.forEach(give)
    }

    /// The first paragraph, cleaned for the ear, once.
    private func give(_ a: VoiceAnswer) {
        let text = VoiceText.firstParagraph(a.text, cut: a.cut)
        guard let s = VoiceText.spoken(text, fallback: messages.last?.language ?? .english) else {
            (lastAnswer, answer, playable) = (nil, text, false)
            return
        }
        guard s.text != said else { return }   // the turn ended on the words it began with
        (lastAnswer, answer, said) = (s, s.text, s.text)
        if front { say(s) } else { playable = true }
    }

    // MARK: The voice

    /// In place of the phone's own line, but after another answer.
    private func say(_ a: VoiceText.Spoken) {
        answers += 1
        playable = false
        parts.speaker.speak(a.text, a.language, replacing: lines > 0 && answers == 1) { [weak self] end in
            guard let self else { return }
            self.answers -= 1
            if end != .finished, self.lastAnswer == a { self.playable = true }
            if end == .noVoice { self.note = VoiceLine.noVoice }
            self.refresh()
        }
    }

    private func say(_ line: String, _ l: VoiceText.Language) {
        guard front, recording == nil else { return }
        lines += 1
        parts.speaker.speak(line, l) { [weak self] end in
            self?.lines -= 1
            if end == .noVoice { self?.note = VoiceLine.noVoice }
        }
    }

    // MARK: Time

    private var isWorking: Bool { session.state == "working" }

    private func markWork() {
        guard isWorking else { return }
        for i in messages.indices where messages[i].arrived { messages[i].sawWork = true }
    }

    /// Once a second while the card is open.
    func tick() {
        let now = parts.now()
        let resting = restingSince.map { now.timeIntervalSince($0) >= Self.settled } ?? false
        if front, recording == nil, resting, now.timeIntervalSince(frontSince) >= Self.afterReturn {
            for i in messages.indices {
                let m = messages[i]
                if m.stage == .delivered, !m.saidNoAnswer, let t = m.told, now.timeIntervalSince(t) >= Self.noAnswerAfter {
                    messages[i].saidNoAnswer = true
                    messages[i].line = VoiceLine.noAnswer(m.language)
                    say(messages[i].line, m.language)
                } else if m.stage == .reading, session.state != "blocked", let t = m.arrivedAt,
                          m.sawWork || now.timeIntervalSince(t) >= Self.noAnswerAfter {
                    silentEnd(i)   // the turn is over and wrote nothing
                }
            }
        }
        // A voice that never says it ended would hold the sound for good.
        if let t = speakingSince, now.timeIntervalSince(t) >= Self.longestAwake { parts.speaker.stop() }
        refresh()
    }

    private func refresh() {
        let m = messages.last
        var p = m?.stage ?? .idle
        var text = ""
        if recording != nil {
            let s = parts.ear.state()
            p = overAt == nil ? .listening : .finishing
            text = p == .finishing ? "Getting your words…" : s?.loadingShown ?? (s?.phase == .preparing ? "Starting the mic…" : "Listening…")
        } else {
            if words != m?.words ?? "" { words = m?.words ?? "" }
            switch p {
            case .sending:   // a lost link is tried for up to 44 s
                let long = m?.sentAt.map { parts.now().timeIntervalSince($0) >= Self.settled } ?? false
                text = long ? "Still sending…" : "Sending…"
            case .delivered, .failed: text = m?.line ?? ""
            case .reading: text = "Read, answering…"
            case .working: text = "Still working…"
            case .done: text = m?.answered == true ? "" : m?.line ?? ""
            default: text = note.isEmpty ? "Tap the mic and talk, or hold it." : ""
            }
            text = [note, text].filter { !$0.isEmpty }.joined(separator: " ")
        }
        if phase != p { phase = p }
        if status != text { status = text }
        let send = recording == nil && m?.retry != nil ? (m?.unsent == true ? "Send" : "Send Again") : nil
        if sendTitle != send { sendTitle = send }
        let speaks = parts.speaker.speaking
        if speaking != speaks {
            speaking = speaks
            speakingSince = speaks ? parts.now() : nil
        }

        let waits = messages.contains { [.sending, .delivered, .reading, .working].contains($0.stage) }
        let on = open && front && (recording != nil || waits || speaking)
            && parts.now().timeIntervalSince(awakeSince) < Self.longestAwake
        if on != awake { awake = on; parts.keepAwake(on) }
        let keep = open && front
        if keep != kept { kept = keep; parts.ear.keep(keep) }
    }

    /// One line per message, times only, in seconds from the press.
    private func log(_ i: Int) {
        let m = messages[i]
        guard !m.logged else { return }
        messages[i].logged = true
        let all = [("listening over", m.over), ("text", m.text), ("told", m.told), ("arrived", m.arrivedAt), ("reply", m.reply), ("voice", m.voice)]
        parts.log("voice message: " + all.map { name, t in
            "\(name) \(t.map { String(format: "%.2f", $0.timeIntervalSince(m.pressed)) } ?? "-")"
        }.joined(separator: ", "))
    }
}
