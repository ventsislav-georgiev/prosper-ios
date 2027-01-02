#if !targetEnvironment(macCatalyst)
@preconcurrency import AVFoundation
import Combine
import os
import UIKit

/// #3698: one sentence made: its sound, where its words end, and the silence after it, all in samples.
struct VoicePiece: Sendable {
    var samples: [Float]
    var wordEnds: [Int] = []
    var pause = 0
}

/// #3698: the Bulgarian voice loaded: a whole answer to its sentences, and a sentence's sounds to audio. Tests put their own in.
struct BulgarianSpeech: Sendable {
    var sentences: @Sendable (String) async throws -> [BulgarianSounds.Sentence]
    var make: @Sendable (_ sounds: String, _ speed: Float) async throws -> VoicePiece

    /// Off the main thread. One sentence is read at once: that loads the word lists, and a stress model that can't run fails here.
    static func open(_ directory: URL) async throws -> BulgarianSpeech {
        let graphs = try Graphs(directory)
        let sounds = BulgarianSounds { try await graphs.stress($0) }
        _ = try await sounds.sentences("Готово е.")
        return BulgarianSpeech(sentences: { try await sounds.sentences($0) }, make: { try await graphs.make($0, $1) })
    }

    /// An actor: a stopped answer's last sentence may still be in the making when the next answer asks.
    private actor Graphs {
        private let engine: VoiceEngine
        private let model: VoiceGraph

        init(_ directory: URL) throws {
            engine = try VoiceEngine(directory)
            model = try VoiceGraph(directory.appendingPathComponent(VoiceFiles.stress.path), threads: 2)
        }

        func stress(_ q: BulgarianSounds.Question) throws -> [Float] {
            let signs = Int64(q.ids.count), words = Int64(q.words), vowels = Int64(q.vowels)
            return try model.run([("ids", .ints(q.ids, shape: [1, signs])), ("att", .ints(q.ids.map { _ in 1 }, shape: [1, signs])),
                                  ("tok_word", .ints(q.tokWord, shape: [1, signs])), ("chars", .ints(q.chars, shape: [words, Int64(q.letters)])),
                                  ("vpos", .ints(q.vpos, shape: [words, vowels])), ("vmask", .bools(q.vmask, shape: [words, vowels])),
                                  ("cap", .floats(q.cap, shape: [words]))], ["logits"])[0]
        }

        func make(_ sounds: String, _ speed: Float) throws -> VoicePiece {
            var (durations, audio) = try engine.speak(sounds, speed: speed)
            // As the author does it: never cut off at the top.
            let peak = audio.reduce(0) { max($0, abs($1)) }
            if peak > 0.97 { for i in audio.indices { audio[i] *= 0.97 / peak } }
            return VoicePiece(samples: audio, wordEnds: VoiceEngine.wordEnds(sounds, durations))
        }
    }
}

/// #3698: the pieces being played and how far they are. The audio thread reads it, so it stays as it is when a player has to
/// be made again. Nothing is let go on that thread.
final class VoiceTape: @unchecked Sendable {
    private struct State {
        var pieces: [VoicePiece] = []
        var index = 0, offset = 0
        /// Pieces that were begun, and samples given out.
        var begun = 0, moved = 0
        /// The piece fades from here and is the last one.
        var cut: Int?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    var begun: Int { state.withLock { $0.begun } }
    var moved: Int { state.withLock { $0.moved } }
    /// Nothing is left to give out.
    var isOver: Bool { state.withLock { $0.index >= $0.pieces.count } }

    func add(_ piece: VoicePiece) { state.withLock { $0.pieces.append(piece) } }
    func clear() { state.withLock { $0 = State() } }

    /// Ends with a fade, now or where the word is over. False when there is nothing to end: nothing begun, or only a pause left.
    func end(atWord: Bool) -> Bool {
        state.withLock { s in
            guard s.index < s.pieces.count, s.begun > s.index else { return false }
            let piece = s.pieces[s.index]
            guard s.offset < piece.samples.count else { return false }
            let at = atWord ? piece.wordEnds.first { $0 >= s.offset } ?? piece.samples.count : s.offset
            s.cut = min(s.cut ?? at, at)
            return true
        }
    }

    func render(_ out: UnsafeMutablePointer<Float>, _ count: Int) {
        state.withLockUnchecked { s in
            var n = 0
            while n < count, s.index < s.pieces.count {
                let sounding = s.pieces[s.index].samples.count
                if let cut = s.cut, s.offset >= min(cut + VoiceEngine.fade, sounding) { s.index = s.pieces.count; break }
                var v = s.offset < sounding ? s.pieces[s.index].samples[s.offset] : 0
                if let cut = s.cut, s.offset >= cut { v *= 1 - Float(s.offset - cut + 1) / Float(VoiceEngine.fade) }
                out[n] = v
                n += 1
                s.begun = max(s.begun, s.index + 1)
                s.moved += 1
                s.offset += 1
                if s.offset >= sounding + s.pieces[s.index].pause { s.index += 1; s.offset = 0 }
            }
            while n < count { out[n] = 0; n += 1 }
        }
    }
}

/// #3698: where the pieces go: the phone's speaker, or a test's own.
@MainActor
protocol VoicePlayer: AnyObject {
    /// Since the last `stop`: pieces begun, and samples given out.
    var begun: Int { get }
    var moved: Int { get }
    /// All that was given was heard to its end.
    var isOver: Bool { get }
    /// Plays after what came before, with no gap.
    func play(_ piece: VoicePiece) throws
    /// False when nothing sounds.
    func endAtWord() -> Bool
    /// Silent, and off the audio session, when it returns.
    func stop()
}

@MainActor
final class SpeakerPlayer: VoicePlayer {
    private let tape = VoiceTape()
    private let make: () -> AVAudioEngine
    private var engine: AVAudioEngine?
    private var overSince: TimeInterval?
    private let wait: (TimeInterval) -> Void
    private var sub: AnyCancellable?

    /// All set by tests only.
    init(center: NotificationCenter = .default, make: @escaping () -> AVAudioEngine = { AVAudioEngine() },
         wait: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.make = make
        self.wait = wait
        // The route changed: iOS stopped the engine. A new one goes on where the tape is. #3743: a little later, for when
        // headphones went away `stop` comes too, and nothing may reach the speaker before it.
        sub = center.publisher(for: .AVAudioEngineConfigurationChange).delay(for: .seconds(0.2), scheduler: DispatchQueue.main).sink { [weak self] n in
            MainActor.assumeIsolated {
                guard let self, let engine = self.engine, n.object as? AVAudioEngine === engine, !engine.isRunning else { return }
                self.engine = nil
                try? self.start()   // else it stays silent, and Apple's voice takes over
            }
        }
    }

    var begun: Int { tape.begun }
    var moved: Int { tape.moved }

    /// What was given out is heard a little later, over Bluetooth much later.
    var isOver: Bool {
        guard tape.isOver else { overSince = nil; return false }
        let now = CACurrentMediaTime(), since = overSince ?? now
        overSince = since
        let session = AVAudioSession.sharedInstance()
        return now - since >= session.outputLatency + session.ioBufferDuration
    }

    func play(_ piece: VoicePiece) throws {
        tape.add(piece)
        overSince = nil
        if engine == nil { try start() }
    }

    func endAtWord() -> Bool { tape.end(atWord: true) }

    func stop() {
        if let engine, engine.isRunning, tape.end(atWord: false) {
            // The fade has to reach the speaker; the mic may be next, so this waits: 30 to 60 ms.
            for _ in 0..<20 where !tape.isOver { wait(0.002) }
            wait(min(AVAudioSession.sharedInstance().ioBufferDuration, 0.025))
        }
        engine?.stop()
        engine = nil
        overSince = nil
        tape.clear()
    }

    private func start() throws {
        let engine = make(), format = AVAudioFormat(standardFormatWithSampleRate: VoiceEngine.rate, channels: 1)!
        let node = Self.source(tape, format)
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.start()
        self.engine = engine
    }

    /// Not of the main actor: the audio thread calls the block.
    nonisolated private static func source(_ tape: VoiceTape, _ format: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { _, _, count, list in
            if let out = UnsafeMutableAudioBufferListPointer(list).first?.mData { tape.render(out.assumingMemoryBound(to: Float.self), Int(count)) }
            return noErr
        }
    }
}

/// #3698: Prosper's own voice for Bulgarian, beside iOS's for the rest, in the same audio session. It takes a whole text at
/// once, for the stress of a word can hang on the sentence before. Each sentence is made while the one before plays. Apple's
/// voice says what this one can't: all of it, or the sentences not begun yet. No word and no sound of it is logged or written.
@MainActor
final class ProsperVoice: VoiceSound {
    private enum Failure: Error { case notLoaded, nothingToSay }

    /// One text, from `say` to `onEnded`.
    private final class Saying {
        let id: Int
        /// The sentences as Apple's voice would say them: all, until it takes over.
        var left: [String]
        /// No piece comes any more: all were made, or one could not be.
        var isMade = false, failed = false
        /// Apple's voice has it.
        var isHanded = false
        var tasks: [Task<Void, Never>] = []

        init(id: Int, left: [String]) { (self.id, self.left) = (id, left) }
    }

    var onEnded: ((Int) -> Void)?
    var onInterrupted: (() -> Void)?
    /// #3699: a text's first sentence is made and plays.
    var onBegun: (() -> Void)?
    /// The longest silence before Apple's voice takes over, in seconds.
    var patience: TimeInterval = 3
    /// Free memory needed to load it: it took 262 MB at the highest.
    static let memoryNeeded: UInt64 = 400 << 20
    private static let tick = 0.05

    private let apple: VoiceSound
    private let player: VoicePlayer
    private let defaults: UserDefaults
    private let onPhone: () -> Bool
    private let freeMemory: () -> UInt64
    private let open: @Sendable () async throws -> BulgarianSpeech
    private var sub: AnyCancellable?

    private var speech: BulgarianSpeech?
    private var loading: Task<Void, Never>?
    private var kept = false
    /// It failed, was too slow, or memory ran short: not again until a card opens.
    private var isOut = false
    private var text: Saying?
    /// Below 0, so never one of the speaker's ids.
    private var appleID = 0

    /// All set by tests only.
    init(apple: VoiceSound? = nil, player: VoicePlayer? = nil, defaults: UserDefaults = .standard, center: NotificationCenter = .default,
         directory: URL? = nil, onPhone: (() -> Bool)? = nil,
         freeMemory: @escaping () -> UInt64 = { UInt64(max(0, os_proc_available_memory())) },
         open: (@Sendable () async throws -> BulgarianSpeech)? = nil) {
        let directory = directory ?? VoiceFiles.shared.directory
        self.apple = apple ?? LiveVoice(defaults: defaults)
        self.player = player ?? SpeakerPlayer()
        self.defaults = defaults
        // Asked of the disk each time: Delete may come at any moment.
        self.onPhone = onPhone ?? { SpeechModel.isDownloaded(in: directory, files: [VoiceFiles.text, VoiceFiles.sound, VoiceFiles.stress]) }
        self.freeMemory = freeMemory
        self.open = open ?? { try await BulgarianSpeech.open(directory) }
        self.apple.onEnded = { [weak self] in self?.appleEnded($0) }
        self.apple.onInterrupted = { [weak self] in self?.onInterrupted?() }
        sub = center.publisher(for: UIApplication.didReceiveMemoryWarningNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.memoryWarning() } }
    }

    // MARK: Loaded while a card is open

    /// Its files are whole, and no voice of Apple's was picked by hand.
    private var isOurs: Bool { VoiceChoice.picked(.bulgarian, defaults) == nil && onPhone() }

    func keep(_ on: Bool) {
        kept = on
        if on { isOut = false; load() } else { speech = nil }
    }

    private func load() {
        guard kept, !isOut, speech == nil, loading == nil, isOurs else { return }
        let free = freeMemory()   // 0: no limit, the simulator
        guard free == 0 || free >= Self.memoryNeeded else { isOut = true; return }
        loading = Task { [weak self, open] in
            let made = try? await Task.detached(priority: .userInitiated) { try await open() }.value
            guard let self else { return }
            self.loading = nil
            if made == nil { self.isOut = true }
            if self.kept, !self.isOut { self.speech = made }   // closed meanwhile: let go at once
        }
    }

    private func memoryWarning() {
        isOut = true
        speech = nil
        guard let text, !text.isHanded, !text.isMade else { return }
        text.tasks.first?.cancel()   // what was made is still said
        text.failed = true
    }

    // MARK: VoiceSound

    func hasVoice(_ language: VoiceText.Language) -> Bool { apple.hasVoice(language) || language == .bulgarian && !isOut && isOurs }
    func takeSession() throws { try apple.takeSession() }
    func giveSessionBack() { apple.giveSessionBack() }

    func pieces(_ text: String, _ language: VoiceText.Language) -> [String] {
        let sentences = VoiceText.sentences(text)
        return language == .bulgarian && !sentences.isEmpty ? [text] : sentences
    }

    func say(_ sentence: String, _ language: VoiceText.Language, id: Int) {
        guard language == .bulgarian else { return apple.say(sentence, language, id: id) }
        let new = Saying(id: id, left: VoiceText.sentences(sentence))
        text = new
        guard isOurs else { speech = nil; return handOver(new) }
        load()
        new.tasks = [Task { await make(new, sentence) }, Task { await watch(new) }]
    }

    func stopAtWord() -> Bool {
        guard let text else { return apple.stopAtWord() }
        text.left = []
        if text.isHanded { if apple.stopAtWord() { return true } } else if player.endAtWord() {
            text.tasks.first?.cancel()
            text.isMade = true   // `watch` tells when it is over
            return true
        }
        drop(text)
        return false
    }

    func stopNow() {
        guard let text else { return apple.stopNow() }
        drop(text)
        if text.isHanded { apple.stopNow() }
    }

    private func drop(_ old: Saying) {
        text = nil
        appleID -= 1
        old.tasks.forEach { $0.cancel() }
        player.stop()
    }

    private func finish(_ old: Saying) {
        drop(old)
        onEnded?(old.id)
    }

    // MARK: This voice

    /// Makes the sentences, one ahead of the one that plays.
    private func make(_ text: Saying, _ whole: String) async {
        do {
            await loading?.value
            try Task.checkCancellation()
            guard let speech else { throw Failure.notLoaded }
            let said = try await speech.sentences(whole).filter { $0.text.contains { $0.isLetter || $0.isNumber } }
            try Task.checkCancellation()
            guard !said.isEmpty else { throw Failure.nothingToSay }
            text.left = said.map { Self.plain($0.text) }
            for (i, sentence) in said.enumerated() {
                while player.begun < i { try await Task.sleep(for: .seconds(Self.tick)) }
                guard isOurs, sentence.sounds.contains(where: \.isLetter) else { throw Failure.nothingToSay }
                let speed = VoiceChoice.speed(defaults).pace
                var piece = try await speech.make(sentence.sounds, speed)
                try Task.checkCancellation()
                guard !piece.samples.isEmpty, piece.samples.allSatisfy(\.isFinite) else { throw Failure.nothingToSay }
                if i < said.count - 1 { piece.pause = Int((Self.pause(after: sentence.text) / speed * Float(VoiceEngine.rate)).rounded()) }
                try player.play(piece)
                if i == 0 { onBegun?() }
            }
            text.isMade = true
        } catch {
            if !Task.isCancelled { text.failed = true }
        }
    }

    /// Tells when it is over, and gives it to Apple's voice when this one can't go on.
    private func watch(_ text: Saying) async {
        var silent = 0.0, moved = player.moved, seen = CACurrentMediaTime()
        while true {
            do { try await Task.sleep(for: .seconds(Self.tick)) } catch { return }
            if text.isMade || text.failed, player.isOver { return text.failed ? handOver(text) : finish(text) }
            let now = CACurrentMediaTime()
            silent = player.moved == moved ? silent + min(now - seen, Self.tick * 2) : 0   // the app may have slept
            (moved, seen) = (player.moved, now)
            guard silent > patience else { continue }
            if speech != nil { speech = nil; isOut = true }   // only the loading is slow: the next answer may find it loaded
            return handOver(text)
        }
    }

    /// The author's pause by the mark at the end, in seconds; after a part of a long sentence a short one or none.
    static func pause(after text: String) -> Float {
        switch text.last(where: { !"\"»“”' ".contains($0) }) {
        case ".": 0.65
        case "?", "!": 0.8
        case "…": 1.05
        case ",", ";", ":", "—", "–": 0.2
        default: 0
        }
    }

    /// Without the marks of stress. The word ѝ has the same sign and keeps it.
    static func plain(_ text: String) -> String {
        text.decomposedStringWithCanonicalMapping
            .replacingOccurrences(of: #"((?<![\p{L}\p{M}])[иИ]\x{0300}(?![\p{L}\p{M}]))|[\x{0300}\x{0301}\x{0331}]"#, with: "$1", options: .regularExpression)
            .precomposedStringWithCanonicalMapping
    }

    // MARK: Apple's voice for the rest

    private func handOver(_ text: Saying) {
        text.tasks.forEach { $0.cancel() }
        text.left.removeFirst(min(player.begun, text.left.count))
        text.isHanded = true
        player.stop()
        appleNext(text)
    }

    private func appleNext(_ text: Saying) {
        guard !text.left.isEmpty else { return finish(text) }
        guard apple.hasVoice(.bulgarian) else { onInterrupted?(); return }   // not heard to its end: the card offers Play
        appleID -= 1
        apple.say(text.left.removeFirst(), .bulgarian, id: appleID)
    }

    private func appleEnded(_ id: Int) {
        if id > 0 { onEnded?(id) } else if id == appleID, let text, text.isHanded { appleNext(text) }
    }
}
#endif
