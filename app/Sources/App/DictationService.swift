import SwiftUI
import AVFAudio
import Combine
import os
import Speech

/// Prosper's side of the keyboards' speech-to-text (#598). A keyboard can't record, and an app
/// can start the mic only in the foreground, so the keyboard's mic key opens Prosper
/// (`prosper://dictate?id=`): it starts the mic here, keeps it running in the background
/// (`UIBackgroundModes` audio) while the dictation runs, and the keyboard drives it over the
/// App Group (`Dictation`). #2440: Done and ✕ end the dictation only; the mic stays ready, its
/// input going nowhere (nothing transcribed or kept), so the next mic tap starts at once with no
/// hop, till Stop or `Dictation.readyMinutes` with none (`MicReady`). A live session keeps the
/// orange dot and mutes the keys' haptics. Apple's engine,
/// on the device, in English: `SpeechTranscriber`, or `DictationTranscriber` where the
/// hardware lacks it. A call, Siri or a route change ends it; the next tap opens Prosper again.
///
/// #2413: with Parakeet downloaded (`SpeechModel`; #2443: or Nemotron, as Settings picks), the
/// whole dictation is recorded too while
/// the model loads, and at Done (or the stop on silence) Parakeet's text of it replaces the
/// preview: Apple's live words where the user's first language is English, else "Listening…".
/// If Parakeet fails, the preview goes in as heard, or nothing and a note without one. Without
/// the model it's Apple's, in English, as before.
///
/// #2414: once the model is loaded, Parakeet's own live words, in any of its languages, take over
/// the preview (`LivePreview`) and Apple's stops; till then it's as above.
///
/// #2441: Settings' or the strip's language (`Dictation.Language`): Bulgarian holds Parakeet to
/// Cyrillic, with no Apple preview, and without the model a note says so, not English; English
/// keeps Apple's route, holding Parakeet to Latin; Automatic is all the above.
///
/// #3329: a voice message to a session (`startVoice`): ends on a pause, by itself, or when told, by
/// its id; its words stay in `state`, never in the file the keyboards read.
///
/// ponytail: a fresh analyzer per dictation (the model stays loaded, `processLifetime`); keep
/// one running between dictations if its start lag shows on a device.
@MainActor
final class DictationService: ObservableObject {
    static let shared = DictationService()

    /// The screen (`DictationScreen`): opened by the keyboard's link, closed by Stop.
    @Published var showing = false
    /// What the keyboards read, as last written (#3329: a voice message without its words); nil before the first dictation.
    @Published private(set) var state: Dictation.State?
    /// Permissions and the model's download, while they hold up the start.
    @Published private(set) var status: String?
    /// The engine runs.
    private var micOn = false

    /// A dictation runs: preparing, listening or finishing.
    var warm: Bool { state?.isRunning ?? false }
    /// #2440: the mic on: a dictation runs, or it's ready for the next. What Stop turns off.
    var micLive: Bool { warm || state?.micBeat != nil }
    /// #2440: since when the mic is ready with no dictation.
    private var ready = MicReady()

    private let store: Dictation.Store?
    private let engine = AVAudioEngine()
    private let mic: Mic
    private let models: [SpeechModel]
    /// #3329: tests put their own in, as `mic` and `models`: Speech Recognition's permission, Apple's
    /// engine, the model's pass, the language, Prosper in front, the clock and the log.
    var askSpeech: () async -> SFSpeechRecognizerAuthorizationStatus = DictationService.askSpeechRecognition
    var startApple: @MainActor (_ status: @escaping (String?) -> Void, _ heard: @escaping (String, Bool) -> Void) async throws -> LiveSpeech = DictationService.apple
    var transcribe: @MainActor (SpeechModel, [Float], Dictation.Language) async throws -> String = { try await $0.transcribe($1, language: $2) }
    var spoken: () -> Dictation.Language = { Dictation.language(KeyboardSettings.store()) }
    var inFront: @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }
    var now: () -> Date = Date.init
    var log: (String) -> Void = { Logger(subsystem: "eu.illegible.prosper", category: "dictation").notice("\($0, privacy: .public)") }
    private let feed = Feed()
    private var pings: DarwinPings?
    private var beat: Timer?
    private var heardAt = Date()
    /// The running `Transcription` (iOS 26).
    private var transcription: LiveSpeech?
    /// #3329: the voice message `state` is, or was, about; nil for a keyboard's dictation.
    private var voice: Voice?
    private var pauseBeat: Timer?
    /// #3329: the last keyboard request started, so a voice message after it never brings it back (`takePending`).
    private var taken: UUID?
    /// #2413: the dictation's engine, its recording at 16 kHz, and Apple's finished preview
    /// phrases, held back from `phrases` till Parakeet's text replaces them.
    private var engineChoice = Engine.apple
    private let recording = Feed()
    private let audio = Recording()
    private var held = ""
    /// #2443: the dictation's speech model, picked at its start.
    private var model = SpeechModel.parakeet
    /// #3315: its load, followed for the strip.
    private var modelPhase: AnyCancellable?
    /// #2414: Parakeet's live words once the model is ready; nil with Apple alone.
    private var live: LivePreview?

    enum Engine: Equatable {
        case apple
        /// `preview`: Apple's English live words show while it records.
        case parakeet(preview: Bool)
    }

    /// Parakeet once it's downloaded, loaded or loading (Done waits for the load, #2413), Apple's
    /// preview where the user's first language is English; Apple alone otherwise. #2441: held to
    /// Bulgarian, Parakeet with no Apple preview, nil without the model; held to English, Apple's
    /// preview always.
    static func chooseEngine(for model: SpeechModel.Phase, preferred: [String],
                             language: Dictation.Language = .auto) -> Engine? {
        switch model {
        case .downloaded, .loading, .ready: break
        case .absent, .downloading, .failed: return language == .bg ? nil : .apple
        }
        let first = preferred.first ?? ""
        switch language {
        case .auto: return .parakeet(preview: first == "en" || first.hasPrefix("en-"))
        case .bg: return .parakeet(preview: false)
        case .en: return .parakeet(preview: true)
        }
    }

    /// #3315: a model on the phone whose last load failed is still the dictation's: Done tries it
    /// again, and says why if it can't. Only one not on the phone is Apple's, or the download note.
    static func chooseEngine(for model: SpeechModel, preferred: [String], language: Dictation.Language) -> Engine? {
        chooseEngine(for: model.isOnPhone ? .downloaded : model.phase, preferred: preferred, language: language)
    }

    /// #3315: what the strip says while the dictation's model loads and it records, or Done waits.
    static func loading(_ phase: Dictation.State.Phase, model: SpeechModel) -> String? {
        switch phase {
        case .listening, .finishing, .transcribing: model.phase == .loading ? model.language.loading : nil
        case .preparing, .ended, .off: nil
        }
    }

    /// #3315: the load failed with no words of Apple's to go on with: as Done at once, which
    /// tries the load again over what was said and else says why, not "Listening…" to nobody.
    static func endsEarly(_ phase: Dictation.State.Phase, engine: Engine, model: SpeechModel.Phase) -> Bool {
        guard case .failed = model else { return false }
        return phase == .listening && engine == .parakeet(preview: false)
    }

    /// #2441: the App Group's, read afresh: the strip's chip may change it mid-dictation.
    private var language: Dictation.Language { spoken() }

    /// `shared`; its own only in tests.
    init(store: Dictation.Store? = .shared(), mic: Mic? = nil, models: [SpeechModel]? = nil) {
        self.store = store
        self.mic = mic ?? .real(engine)
        self.models = models ?? SpeechModel.all
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.takePending() }
        }
        center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            let began = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue
            Task { @MainActor in if began { self?.end("The mic stopped for a call or Siri — tap the mic to start again") } }
        }
        center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            // ponytail: a route change (headphones in or out) that stopped the engine ends it;
            // restart it in the foreground if that bites.
            Task { @MainActor in
                guard let me = self, me.micOn else { return }   // #2412: our own stop (#2440: Stop, the idle timeout)
                me.micOn = me.mic.isRunning()
                if !me.micOn, me.state?.phase != .preparing { me.end("The audio route changed — tap the mic to start again") }
            }
        }
    }

    /// `prosper://dictate?id=`: the screen, and listening for that request at once.
    func open(_ url: URL) -> Bool {
        guard let id = Dictation.id(from: url) else { return false }
        showing = true
        start(id)
        return true
    }

    /// Stop: the mic off now, the screen closed. Needs no keyboard.
    func stop() {
        end(nil)
        showing = false
    }

    /// The keyboard's request when Prosper was opened by hand after its hop failed.
    func takePending() {
        guard !warm, let r = store?.request, r.id != taken, abs(r.date.timeIntervalSinceNow) < Dictation.leftover,
              store?.state?.id != r.id else { return }
        showing = true
        start(r.id)
    }

    /// Also the terminal's mic key (#604), in place: no sheet. The request is taken up at
    /// once, so its `DictationClient` finds it on the return (`appear`).
    func start(_ id: UUID) { start(id, voice: nil) }

    /// #3329: a voice message, whatever runs now dropped. `.tap` ends on a pause, `.hold` when told.
    /// Called again while `id` runs, it only changes the mode: a press starts as a hold, and a quick
    /// release makes it a tap. Follow `state` while its `id` is this one; another id there: replaced.
    func startVoice(_ id: UUID, _ mode: VoicePause.Mode) {
        if voice?.id == id, runs(id) { voice?.mode = mode; return }
        start(id, voice: Voice(id: id, mode: mode, start: now()))
    }

    /// #3329: done talking: `state` goes on to `.ended` with the text in `phrases`. Nothing if `id` is over.
    func endVoice(_ id: UUID) { finishVoice(id, .asked) }

    /// #3329: ✕, also while the text is on its way: `.ended` without words. Nothing if `id` is over.
    func cancelVoice(_ id: UUID) { finishVoice(id, .cancelled) }

    /// #3329: why the voice message in `state` ended; nil while it runs, or when it stopped otherwise
    /// (a call, the mic, the model: `note`). Send only after `.pause` and `.asked`.
    var voiceEnding: VoicePause.Ending? { voice?.ending }

    /// #3329: a voice card opens (true) or closes: the speech model, once loaded, stays meanwhile.
    func keepModel(_ on: Bool) { models.forEach { $0.keep(on) } }

    private func start(_ id: UUID, voice new: Voice?) {
        guard !(warm && state?.id == id), #available(iOS 26, *) else { return }
        halt()
        logVoice()   // #3329: replaced
        audio.reset()
        voice = new
        if new == nil { taken = id }
        model = SpeechModel.current(among: models)   // #2443
        model.dictationStarted(language: language)   // #2413: its load, alongside the mic's start
        modelPhase = model.$phase.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.modelMoved() }
        write(Dictation.State(id: id, phase: .preparing, heartbeat: Date()))
        keepAlive()
        Task { await begin(id) }
    }

    /// #3315: the model ready, or its load failed: the strip follows at once.
    private func modelMoved() {
        guard let s = state, warm else { return }
        if s.loading != Self.loading(s.phase, model: model) { update { _ in } }
        if Self.endsEarly(s.phase, engine: engineChoice, model: model.phase) { Task { [voice] in await finish(cancel: false, voice: voice?.id) } }
    }

    @available(iOS 26, *)
    private func begin(_ id: UUID) async {
        guard runs(id) else { return }   // #3315: ✕, or another start, before its turn
        guard let choice = Self.chooseEngine(for: model, preferred: Locale.preferredLanguages,
                                             language: language) else {
            return end("Bulgarian needs the speech model — download it in Settings")   // #2441
        }
        // #3315: after each wait nothing shared is touched unless this dictation still runs (`step`);
        // past the last one it all goes in one turn.
        let mine = { [weak self] in self?.runs(id) ?? false }
        do {
            status = "Asking for the microphone…"
            guard let allowed = try await Self.step(mine, { await mic.ask() }) else { return }
            guard allowed else {
                return end("Microphone access is off — allow it in Settings › Apps › Prosper")
            }
            engineChoice = choice
            held = ""
            if choice != .parakeet(preview: false) {
                status = "Asking for Speech Recognition…"   // #656: the second prompt, its own words
                guard let speech = try await Self.step(mine, { await askSpeech() }) else { return }
                guard speech == .authorized else {
                    return end("Speech Recognition is off — allow it in Settings › Apps › Prosper")
                }
                guard let t = try await Self.step(mine, late: { t in Task { await t.halt(cancel: true) } }, {
                    try await startApple({ [weak self] in if mine() { self?.status = $0 } },
                                         { [weak self] in if mine() { self?.heard($0, final: $1) } })
                }) else { return }
                transcription = t
                t.attach(to: feed)
            }
            if choice != .apple || voice != nil {   // #2413; #3329: with Apple alone for its levels
                audio.reset()
                recording.attach(Recording.format) { [audio] in audio.append($0) }
            }
            if choice != .apple { live = LivePreview(model) }
            if !mic.isRunning() {
                try mic.start(Self.tap(feed, recording))
                micOn = true
            }
            status = nil
            heardAt = now()
            voice?.listening = heardAt
            update { $0.phase = .listening }
            if voice != nil {   // #3329
                let beat = Timer(timeInterval: VoicePause.slot, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.checkPause() }
                }
                RunLoop.main.add(beat, forMode: .common)   // also while something scrolls
                pauseBeat?.invalidate()
                pauseBeat = beat
            }
            modelMoved()   // #3315: it may have failed before
        } catch {
            end("The mic couldn't start: \(error.localizedDescription)")
        }
    }

    private func runs(_ id: UUID) -> Bool { state?.id == id && warm }

    /// #3315: one wait of a dictation's start. Nil once it isn't `mine` any more (Done, ✕ or a newer
    /// start meanwhile), whatever came, an error too: `late` drops a result.
    static func step<T>(_ mine: () -> Bool, late: (T) -> Void = { _ in }, _ work: () async throws -> T) async throws -> T? {
        do {
            let result = try await work()
            if mine() { return result }
            late(result)
        } catch {
            if mine() { throw error }
        }
        return nil
    }

    nonisolated private static func askSpeechRecognition() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) } }
    }

    private static func apple(status: @escaping (String?) -> Void, heard: @escaping (String, Bool) -> Void) async throws -> LiveSpeech {
        guard #available(iOS 26, *) else { throw CancellationError() }   // `start` has checked
        return try await Transcription.start(status: status, heard: heard)
    }

    /// Built off the main actor: the block runs on the audio thread.
    nonisolated private static func tap(_ feed: Feed, _ recording: Feed) -> AVAudioNodeTapBlock {
        { buffer, _ in feed.push(buffer); recording.push(buffer) }
    }

    /// The heartbeat and the keyboards' pings, while a dictation runs.
    private func keepAlive() {
        if pings == nil {
            pings = DarwinPings([.start, .stop, .cancel]) { [weak self] in self?.ping($0) }
        }
        if beat == nil {
            beat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
            beat?.tolerance = 0.2   // #764: well inside `Dictation.stale`; iOS may batch the wakeups
        }
    }

    private func ping(_ p: Dictation.Ping) {
        switch p {
        case .start: if let id = store?.request?.id { start(id) }
        case .stop: Task { await finish(cancel: false) }
        case .cancel: Task { await finish(cancel: true) }
        case .changed: break
        }
    }

    private func tick() {
        guard let s = state, warm else {
            // #2440: the mic ready, no dictation: its beat for the keyboards, off once idle too long
            guard micOn, state != nil else { return }
            let minutes = Dictation.readyMinutes(KeyboardSettings.store())
            if ready.expired(at: Date(), minutes: minutes) {
                return end("The mic turned off after \(minutes) minutes without dictation")
            }
            return update { _ in }
        }
        if let loud = audio.loudAt, loud > heardAt { heardAt = loud }   // #2413: no preview words without Apple's
        if voice == nil, s.phase == .listening, now().timeIntervalSince(heardAt) >= Dictation.quiet {   // #3329: a voice message has `checkPause`
            Task { await finish(cancel: false) }
        } else if s.phase == .listening, let live,
                  ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue,   // #2414: a hot phone skips the preview; Done's pass still runs
                  live.tick(language: language, read: { [audio] in audio.samples(from: $0) }, show: { [weak self] in self?.showLive($0, id: s.id) }) {
            stopApple()
        }
        update { $0.heartbeat = Date() }
    }

    /// Done (the last phrase finalized and kept) or ✕ (the tail dropped). #2440: then the mic
    /// ready (`rest`), not off; ✕'s at once, Done's once its last phrase is read. The next
    /// dictation starts with no hop. #3329: `voice`, the message it is for, nil for a keyboard's: a
    /// keyboard's Done or ✕ never ends a voice message, and a late end never a newer dictation.
    private func finish(cancel: Bool, voice asked: UUID? = nil) async {
        guard voice?.id == asked, asked == nil || state?.id == asked else { return }
        let t = transcription
        let recorded = engineChoice != .apple && (state?.phase == .listening || state?.phase == .finishing)
        guard t != nil || recorded else {
            if cancel, voice != nil, state?.phase == .finishing {   // #3329: ✕ while Apple's last phrase is awaited
                rest()
                return update { $0.phase = .ended }
            }
            // #2413: ✕ while Parakeet transcribes drops its text.
            if var s = state, s.stopPreparing() || (cancel && s.dropTranscribing()) { rest(); write(s) }
            return
        }
        stopClock()
        transcription = nil
        engineChoice = .apple
        recording.detach()
        let preview = live
        live = nil
        preview?.stop()
        let id = state?.id
        if cancel { audio.reset(); rest() } else { feed.detach(); update { $0.phase = .finishing } }
        if !recorded { audio.reset() }   // #3329: only its levels were wanted
        if let t {
            if cancel || voice == nil { await t.halt(cancel: cancel) }
            else if await !Self.bounded(Dictation.finishLimit, { await t.halt(cancel: false) }) { Task { await t.halt(cancel: true) } }
        }
        if !cancel, state?.id == id { rest() }   // not a newer dictation's mic
        guard state?.id == id, state?.phase == .listening || state?.phase == .finishing else { return }
        guard !cancel, recorded else {
            return update { s in
                if !cancel, !s.tail.isEmpty { s.phrases.append(s.tail) }   // no final came: the tail as heard
                s.tail = ""
                s.phase = .ended
            }
        }
        // #2413: Parakeet's text of the whole recording replaces the preview; the heartbeat goes
        // on meanwhile, so the keyboard waits for it, and ✕ still drops it.
        update { $0.phase = .transcribing }
        keepAlive()
        await preview?.settled()   // #2414: never two passes at once
        // #3329: ended or replaced meanwhile: the recording and the model may be a newer one's.
        guard state?.id == id, state?.phase == .transcribing else {
            if state?.id == id { audio.reset() }
            return
        }
        var text: String?, short = false
        let samples = voice == nil ? audio.take() : VoicePause.padded(audio.take())
        do { text = try await transcribe(model, samples, language) }   // #2441
        catch { short = error as? SpeechModel.ModelError == .shortOfMemory }   // #3315
        guard state?.id == id, state?.phase == .transcribing else { return }
        rest()
        update { $0.settle(text, shortOfMemory: short) }
    }

    /// #3329: `work` over within `limit`; false: it still runs.
    static func bounded(_ limit: TimeInterval, _ work: @escaping () async -> Void) async -> Bool {
        var over = false
        Task { await work(); over = true }
        return await SpeechModel.wait(within: limit, while: { true }) { over ? true : nil } != nil
    }

    /// #3329: ten times a second while a voice message listens.
    private func checkPause() {
        guard let v = voice, v.ending == nil, let since = v.listening, state?.phase == .listening else {
            pauseBeat?.invalidate()
            pauseBeat = nil
            return
        }
        let t = now()
        if let ending = VoicePause.ending(levels: audio.levels, words: v.words.map { $0.timeIntervalSince(since) },
                                          at: t.timeIntervalSince(since), mode: v.mode) { finishVoice(v.id, ending) }
    }

    /// The first ending counts, but ✕ wins over any.
    private func finishVoice(_ id: UUID, _ ending: VoicePause.Ending) {
        guard voice?.id == id, runs(id), voice?.ending == nil || ending == .cancelled else { return }
        voice?.ending = ending
        Task { await finish(cancel: ending.dropsWords, voice: id) }
    }

    /// #3329: the end of listening, for the log.
    private func stopClock() {
        guard let since = voice?.listening, voice?.stopped == nil else { return }
        voice?.stopped = now()
        voice?.speech = VoicePause.lastSpeech(audio.levels).map { since.addingTimeInterval(Double($0 + 1) * VoicePause.slot) }
    }

    /// #3329: one line per voice message, times only, never words.
    private func logVoice() {
        guard let v = voice, !v.logged else { return }
        voice?.logged = true
        log(v.line(end: now(), how: v.ending?.rawValue ?? (warm ? "replaced" : "stopped")))
    }

    /// #2414: Parakeet previews now: Apple's English preview off for this dictation.
    private func stopApple() {
        guard transcription != nil else { return }
        feed.detach()
        if let t = transcription { Task { await t.halt(cancel: true) } }
        transcription = nil
    }

    private func showLive(_ text: String, id: UUID?) {
        guard state?.id == id else { return }
        update { $0.preview(text) }
    }

    private func heard(_ text: String, final: Bool) {
        guard let s = state, s.phase == .listening || s.phase == .finishing else { return }
        heardAt = now()
        update { $0.heard(text, final: final, preview: engineChoice != .apple, held: &held) }
    }

    /// The mic off, the session given back, the keyboards told (`note`, the reason shown).
    func end(_ note: String?) {
        guard micLive else { return }   // #2440: a ready mic too
        micOff()
        update { s in
            s.phase = .off
            s.tail = ""
            s.note = note
        }
    }

    /// The engine stopped, its tap gone, the session given back; no heartbeat, no pings.
    private func micOff() {
        halt()
        ready = MicReady()
        mic.stop()
        micOn = false
        beat?.invalidate()
        beat = nil
        pings = nil
        status = nil
    }

    /// #2440: the dictation over, the mic kept ready for the next: its input cut (`halt`, so
    /// nothing is transcribed or kept), the engine, the heartbeat and the pings on. Off instead
    /// when the mic never started (Done or ✕ while it got ready), and (#2447) when Prosper is the
    /// app in front: the ready mic saves the system keyboard's hop, and Prosper's own mic needs none
    /// (#3329: nor does a voice message, wherever Prosper is).
    private func rest() {
        halt()
        guard voice == nil, micOn, mic.isRunning(), !inFront() else { return micOff() }
        ready.rest(at: Date())
        status = nil
    }

    /// The running dictation dropped: its input cut here, at once, so a late stop never cuts
    /// the next one's.
    private func halt() {
        stopClock()
        feed.detach()
        recording.detach()
        if let t = transcription { Task { await t.halt(cancel: true) } }
        transcription = nil
        live?.stop()   // #2414
        live = nil
    }

    private func update(_ change: (inout Dictation.State) -> Void) {
        guard var s = state else { return }
        change(&s)
        write(s)
    }

    private func write(_ s: Dictation.State) {
        var s = s
        if voice != nil {   // #3329
            if voice?.ending?.dropsWords == true, !s.isRunning { s.phrases = []; s.tail = "" }
            if s.phrases != state?.phrases || s.tail != state?.tail, !(s.phrases.isEmpty && s.tail.isEmpty) { voice?.words = now() }
        }
        s.micBeat = micOn ? Date() : nil   // #2440
        s.loading = Self.loading(s.phase, model: model)   // #3315
        if !s.isRunning { models.forEach { $0.dictationEnded() } }   // #2413: its idle release
        state = s
        store?.state = voice == nil ? s : s.wordless
        DarwinPings.post(.changed)
        if !s.isRunning { logVoice() }
    }
}

/// The mic behind `DictationService`; tests put their own in, so none records.
struct Mic {
    var ask: () async -> Bool
    var start: (@escaping AVAudioNodeTapBlock) throws -> Void
    /// Off, its tap gone, the session given back.
    var stop: () -> Void
    var isRunning: () -> Bool

    static func real(_ engine: AVAudioEngine) -> Mic {
        Mic(ask: { await AVAudioApplication.requestRecordPermission() }, start: { tap in
            let session = AVAudioSession.sharedInstance()
            // Mixable, so music plays on; the speaker, not the earpiece, for what plays.
            try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
            try session.setActive(true)
            let input = engine.inputNode
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 4096, format: input.outputFormat(forBus: 0), block: tap)
            engine.prepare()
            try engine.start()
        }, stop: {
            if engine.isRunning { engine.stop() }
            engine.inputNode.removeTap(onBus: 0)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }, isRunning: { engine.isRunning })
    }
}

/// #3329: a voice message being dictated: how it ends, and its times for the log.
private struct Voice {
    let id: UUID
    var mode: VoicePause.Mode
    let start: Date
    var listening: Date?
    /// The live words last changed.
    var words: Date?
    var speech: Date?
    var stopped: Date?
    var ending: VoicePause.Ending?
    var logged = false

    /// Seconds after the start.
    func line(end: Date, how: String) -> String {
        let after = { (d: Date?) in d.map { String(format: "%.2f", $0.timeIntervalSince(start)) } ?? "-" }
        return "voice \(mode.rawValue) \(how): mic \(after(listening)), last speech \(after(speech)), listening over \(after(stopped)), text \(after(end))"
    }
}

/// #3329: when a voice message is over, from how loud each tenth of a second was. Speech is what
/// stands out from the quietest moment around it, so a noisy place still has pauses; `fixed` as well,
/// so a quiet room's rustle isn't speech. The floor is looked for on both sides, so talking from the
/// very start counts once the first gap comes.
enum VoicePause {
    enum Mode: String { case tap, hold }

    enum Ending: String {
        case pause
        /// `endVoice`: a release, or a tap that sends now.
        case asked
        case cancelled, noSpeech
        /// Stopped at `longest`, the words kept; not to be sent unasked.
        case tooLong

        var dropsWords: Bool { self == .cancelled || self == .noSpeech }
    }

    /// Seconds each level covers.
    static let slot = 0.1
    static let pause = 15, noSpeech: TimeInterval = 8, longest: TimeInterval = 180
    /// About -40 dBFS, as `Recording.loud`; the floor: the quietest 0.3 s within 5 s, times 3.
    static let fixed: Float = 0.01, above: Float = 3
    private static let quietest = 3, near = 50

    /// Why it ends now, nil to go on. `at` and `words` (when the live words last changed) in seconds
    /// of listening. The words count only where no speech was loud enough, and at twice the pause:
    /// they come in steps of a second or more. Holding has no pause, only the longest.
    static func ending(levels: [Float], words: TimeInterval?, at now: TimeInterval, mode: Mode) -> Ending? {
        if now >= longest { return .tooLong }
        guard mode == .tap else { return nil }
        if let last = lastSpeech(levels) { return levels.count - 1 - last >= pause ? .pause : nil }
        if let words { return now - words >= 2 * Double(pause) * slot ? .pause : nil }
        return now >= noSpeech ? .noSpeech : nil
    }

    /// The last level that is speech; a lone loud one is a click or a knock.
    static func lastSpeech(_ levels: [Float]) -> Int? {
        func loud(_ i: Int) -> Bool {
            guard levels.indices.contains(i), levels[i] >= fixed, let floor = floor(levels, around: i) else { return false }
            return levels[i] >= above * floor
        }
        return levels.indices.last { loud($0) && (loud($0 - 1) || loud($0 + 1)) }
    }

    private static func floor(_ levels: [Float], around i: Int) -> Float? {
        let from = max(0, i - near), to = min(levels.count, i + near + 1) - quietest
        guard from <= to else { return nil }
        return (from...to).map { levels[$0..<$0 + quietest].reduce(0, +) / Float(quietest) }.min()
    }

    /// A second of sound at least, silence after the words: the models hear nothing in less.
    static func padded(_ samples: [Float]) -> [Float] {
        samples.isEmpty ? samples : samples + [Float](repeating: 0, count: max(0, 16_000 - samples.count))
    }
}

/// #2440: the mic between dictations: ready from the end of one (Done, ✕, the stop on silence)
/// till the next starts; off at Stop or after `minutes` with none, as Settings has it now, so a
/// change there applies to the running wait.
struct MicReady: Equatable {
    private(set) var since: Date?

    mutating func rest(at now: Date) { since = now }

    func expired(at now: Date, minutes: Int) -> Bool {
        since.map { now.timeIntervalSince($0) >= TimeInterval(minutes * 60) } ?? false
    }
}

extension Dictation.State {
    /// #3329: a voice message as the keyboards see it: a keyboard types what it reads, so no words.
    var wordless: Self { Self(id: id, phase: phase, heartbeat: heartbeat, micBeat: micBeat) }

    /// Done or ✕ before it listens (nothing transcribing yet): `id` over there, and `begin`,
    /// no longer running, never turns the mic on (#2412). False, nothing changed, in any
    /// other phase.
    mutating func stopPreparing() -> Bool {
        guard phase == .preparing else { return false }
        phase = .ended
        return true
    }

    /// #2413: ✕ while Parakeet transcribes: nothing goes in. False in any other phase.
    mutating func dropTranscribing() -> Bool {
        guard phase == .transcribing else { return false }
        tail = ""
        phase = .ended
        return true
    }

    /// Apple's words, My Words in them (#3317): typed, or with a speech model (#2413) a `preview`
    /// only, never typed, its finished phrases in `held` as heard, so a word goes in once.
    mutating func heard(_ text: String, final: Bool, preview: Bool, held: inout String) {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if preview {
            let shown = (held + " " + words).trimmingCharacters(in: .whitespaces)
            if final { held = shown }
            tail = MyWords.applied(to: shown)
        } else if final {
            if !words.isEmpty { phrases.append(MyWords.applied(to: words)) }
            tail = ""
        } else {
            tail = MyWords.applied(to: words)
        }
    }

    /// #2413: Parakeet's text of the whole recording in place of the preview (`tail`), as one
    /// phrase; nil when it failed, so the preview goes in as heard, as without Parakeet, and
    /// with no preview, nothing and a note the keyboard shows (#3315: its own when memory was short).
    mutating func settle(_ text: String?, shortOfMemory: Bool = false) {
        let final = text.map { MyWords.applied(to: $0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? tail   // #3317: the tail has them
        if !final.isEmpty { phrases.append(final) }
        tail = ""
        phase = .ended
        if text == nil, final.isEmpty {
            phase = .off
            note = shortOfMemory ? "Not enough free memory for the speech model — close an app and tap the mic again"
                : "The speech model didn't load — tap the mic to try again"
        }
    }
}

/// #2413: the whole dictation at 16 kHz mono, as Parakeet takes it, and when it was last loud
/// (the stop on silence has no preview words to go by without Apple's).
private final class Recording: @unchecked Sendable {
    static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
    /// About -40 dBFS: speech near the phone, not a quiet room.
    private static let loud: Float = 0.01
    private let lock = NSLock()
    private var samples: [Float] = []
    private var lastLoud: Date?
    private var slots: [Float] = []

    var loudAt: Date? { lock.withLock { lastLoud } }
    /// #3329: how loud each `VoicePause.slot` was, from the start.
    var levels: [Float] { lock.withLock { slots } }

    func reset() { lock.withLock { samples = []; lastLoud = nil; slots = [] } }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData?[0] else { return }
        let chunk = UnsafeBufferPointer(start: data, count: Int(buffer.frameLength))
        let rms = Self.rms(chunk)
        lock.withLock {
            samples.append(contentsOf: chunk)
            while samples.count >= (slots.count + 1) * Self.slot {
                slots.append(samples[slots.count * Self.slot..<(slots.count + 1) * Self.slot].withUnsafeBufferPointer(Self.rms))
            }
            if rms >= Self.loud { lastLoud = Date() }
        }
    }

    private static let slot = Int(16_000 * VoicePause.slot)

    private static func rms(_ chunk: UnsafeBufferPointer<Float>) -> Float {
        chunk.isEmpty ? 0 : (chunk.reduce(0) { $0 + $1 * $1 } / Float(chunk.count)).squareRoot()
    }

    /// #2414: the samples from `offset` on, kept for the final pass.
    func samples(from offset: Int) -> [Float] { lock.withLock { offset < samples.count ? Array(samples[offset...]) : [] } }

    func take() -> [Float] { lock.withLock { defer { samples = [] }; return samples } }
}

/// The mic tap's side, on the audio thread: buffers go on only while a dictation listens,
/// converted to the analyzer's format.
final class Feed: @unchecked Sendable {
    private let lock = NSLock()
    private var sink: ((AVAudioPCMBuffer) -> Void)?
    private var format: AVAudioFormat?
    private var converter: AVAudioConverter?

    func attach(_ format: AVAudioFormat?, _ sink: @escaping (AVAudioPCMBuffer) -> Void) {
        lock.withLock { self.format = format; self.sink = sink; converter = nil }
    }

    func detach() { lock.withLock { sink = nil } }

    func push(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard let sink else { return }
        guard let format, format != buffer.format else { return sink(buffer) }
        if converter?.inputFormat != buffer.format { converter = AVAudioConverter(from: buffer.format, to: format) }
        let frames = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 1
        guard let converter, let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, out.frameLength > 0 { sink(out) }
    }
}

/// Apple's live words of one dictation: `Transcription`, a fake in tests.
protocol LiveSpeech: AnyObject {
    func attach(to feed: Feed)
    func halt(cancel: Bool) async
}

/// One dictation's analyzer, its input, and the reader of its results.
@available(iOS 26, *)
private final class Transcription: LiveSpeech {
    let analyzer: SpeechAnalyzer
    let input: AsyncStream<AnalyzerInput>.Continuation
    let reader: Task<Void, Never>
    private let format: AVAudioFormat?

    private init(analyzer: SpeechAnalyzer, input: AsyncStream<AnalyzerInput>.Continuation, reader: Task<Void, Never>,
                 format: AVAudioFormat?) {
        self.format = format
        self.analyzer = analyzer
        self.input = input
        self.reader = reader
    }

    /// The user's English if the engine has it, else US English; its model installed first.
    @MainActor
    static func start(status: @escaping (String?) -> Void,
                      heard: @escaping (String, Bool) -> Void) async throws -> Transcription {
        let want = Locale(identifier: Dictation.english(Locale.preferredLanguages))
        let module: any SpeechModule
        let reader: Task<Void, Never>
        if SpeechTranscriber.isAvailable {
            let locale = await SpeechTranscriber.supportedLocale(equivalentTo: want) ?? Locale(identifier: "en-US")
            let t = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
            module = t
            reader = Task { @MainActor in
                do { for try await r in t.results { heard(String(r.text.characters), r.isFinal) } } catch {}
            }
        } else {
            let locale = await DictationTranscriber.supportedLocale(equivalentTo: want) ?? Locale(identifier: "en-US")
            let t = DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation],
                                         reportingOptions: [.volatileResults, .frequentFinalization], attributeOptions: [])
            module = t
            reader = Task { @MainActor in
                do { for try await r in t.results { heard(String(r.text.characters), r.isFinal) } } catch {}
            }
        }
        do {
            if let install = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                let progress = Task { @MainActor in
                    while !Task.isCancelled {
                        status("Downloading the English speech model… \(Int(install.progress.fractionCompleted * 100))%")
                        try? await Task.sleep(nanoseconds: 500_000_000)
                    }
                }
                defer { progress.cancel() }
                try await install.downloadAndInstall()
            }
            status("Starting the mic…")
            let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])
            let analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .userInitiated, modelRetention: .processLifetime))
            if let context = MyWords.context(MyWords.load()) { try? await analyzer.setContext(context) }   // #3317: refused, it hears as without
            try await analyzer.prepareToAnalyze(in: format)
            let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
            try await analyzer.start(inputSequence: stream)
            return Transcription(analyzer: analyzer, input: input, reader: reader, format: format)
        } catch {
            reader.cancel()
            throw error
        }
    }

    /// The mic's input to it: the caller's step, once the dictation is sure to be its own (#3315).
    func attach(to feed: Feed) {
        feed.attach(format) { [input] in input.yield(AnalyzerInput(buffer: $0)) }
    }

    /// Done: what was heard finalized, its last results read. ✕: dropped at once. The feed is
    /// the caller's to detach first.
    func halt(cancel: Bool) async {
        input.finish()
        if cancel {
            await analyzer.cancelAndFinishNow()
            reader.cancel()
        } else {
            try? await analyzer.finalizeAndFinishThroughEndOfInput()
            await reader.value
        }
    }
}

/// The screen the keyboard's mic key opens (#598): listening at once, the way back named,
/// what's heard, and Stop, which turns the mic off without the keyboard.
struct DictationScreen: View {
    @ObservedObject var service: DictationService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The swipe guide's arrow: left of center, sliding right, on repeat.
    @State private var slide = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                switch service.state?.phase {
                case .preparing?:
                    Label("Getting the mic ready…", systemImage: "mic")
                        .font(.title2.weight(.semibold))
                case .listening?, .finishing?, .transcribing?:
                    if let loading = service.state?.loadingShown {   // #3315
                        Label { Text(loading) } icon: { ProgressView() }
                            .font(.title2.weight(.semibold))
                    } else {
                        Label("Listening — now go back", systemImage: "mic.fill")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.red)
                    }
                    Text("Keep talking: the Prosper keyboard types what you say.")
                        .foregroundStyle(.secondary)
                case .ended? where service.micLive:   // #2440
                    Label("The mic is ready", systemImage: "mic")
                        .font(.title2.weight(.semibold))
                    Text("Tap the mic in the Prosper keyboard to dictate again.")
                        .foregroundStyle(.secondary)
                case .ended?, .off?, nil:
                    Label("The mic is off", systemImage: "mic.slash")
                        .font(.title2.weight(.semibold))
                    if let note = service.state?.note { Text(note).foregroundStyle(.secondary) }
                }
                if let status = service.status { Text(status).font(.callout).foregroundStyle(.secondary) }
                if let s = service.state, service.warm {
                    ScrollView {
                        Text((s.phrases + [s.tail]).joined(separator: " "))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Spacer()
                Button(role: .destructive) { service.stop() } label: {
                    Label(service.micLive ? "Stop the Mic" : "Close", systemImage: "stop.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                if service.state?.phase == .listening || service.state?.phase == .finishing {
                    // Face ID iPhones: a swipe right along the home indicator goes back to the last app.
                    VStack(spacing: 6) {
                        Image(systemName: "arrow.right")
                            .font(.system(size: 34, weight: .bold))
                            .foregroundStyle(.tint)
                            .offset(x: reduceMotion ? 0 : slide ? 50 : -50)
                            .opacity(reduceMotion || !slide ? 1 : 0.3)
                            .accessibilityHidden(true)
                        Text("Swipe right along the bottom edge to go back")
                            .font(.callout.weight(.semibold))
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .combine)
                    .onAppear { withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: false)) { slide = true } }
                    .onDisappear { slide = false }
                }
            }
            .padding()
            .navigationTitle("Dictation")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// #2414: what the live preview transcribes with; `SpeechModel` in the app, a fake in tests.
@MainActor
protocol PreviewTranscriber: AnyObject {
    var isReady: Bool { get }
    func transcribe(_ samples: [Float], language: Dictation.Language) async throws -> String
}

extension SpeechModel: PreviewTranscriber {
    var isReady: Bool { phase == .ready }
}

/// #2414: Parakeet's live words while a dictation listens, in any of its languages. Each tick
/// (the heartbeat, about 1 s) re-transcribes the audio since the last commit, one pass at a time:
/// a tick while one runs is skipped. Once that span reaches `window` its text is committed and
/// the next span starts after it, so a tick costs at most `window` of audio, however long the
/// dictation. Only a preview: the whole recording's pass at Done replaces it.
/// shortcut: a commit cuts at a fixed length, maybe mid-word (the final pass mends it); cut at a
/// quiet stretch if the preview's seams show.
@MainActor
final class LivePreview {
    nonisolated static let window = 20 * 16_000   // 20 s at 16 kHz
    private let transcriber: PreviewTranscriber
    private let window: Int
    private var committed = ""
    private var committedTo = 0
    private var stopped = false
    private(set) var pass: Task<Void, Never>?

    init(_ transcriber: PreviewTranscriber, window: Int = LivePreview.window) {
        self.transcriber = transcriber
        self.window = window
    }

    var busy: Bool { pass != nil }

    /// A pass over `read(offset)`, the samples from `offset` on, in `language` (#2441), its text
    /// (committed words first) handed to `show`. False, nothing run: stopped, the model not ready, or a pass running.
    @discardableResult
    func tick(language: Dictation.Language = .auto, read: (Int) -> [Float], show: @escaping (String) -> Void) -> Bool {
        guard !stopped, transcriber.isReady, pass == nil else { return false }
        let from = committedTo
        let samples = read(from)
        guard !samples.isEmpty else { return false }
        pass = Task { [weak self, transcriber, window] in
            let text = (try? await transcriber.transcribe(samples, language: language)) ?? ""
            guard let self else { return }
            self.pass = nil
            guard !self.stopped, !Task.isCancelled else { return }
            if samples.count >= window, self.committedTo == from {
                self.committed = Self.join(self.committed, text)
                self.committedTo = from + samples.count
                show(self.committed)
            } else {
                show(Self.join(self.committed, text))
            }
        }
        return true
    }

    /// Done or ✕: no more ticks, no more `show`.
    func stop() {
        stopped = true
        pass?.cancel()
    }

    /// Once a running pass is over, so the final pass never runs beside it.
    func settled() async {
        await pass?.value
    }

    private static func join(_ a: String, _ b: String) -> String {
        (a + " " + b).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension Dictation.State {
    /// #2414: Parakeet's live words: the strip's `tail` while listening, never `phrases`.
    mutating func preview(_ text: String) {
        guard phase == .listening else { return }
        tail = MyWords.applied(to: text)   // #3317
    }
}

@available(iOS 26, *)
extension MyWords {
    /// #3317: the words for Apple's engine; nil with none. Only `DictationTranscriber` goes by
    /// them; `SpeechTranscriber` takes them and hears the same, so there the replacement does it all.
    static func context(_ entries: [Entry]) -> AnalysisContext? {
        guard !entries.isEmpty else { return nil }
        let context = AnalysisContext()
        context.contextualStrings[.general] = entries.map(\.word)
        return context
    }
}
