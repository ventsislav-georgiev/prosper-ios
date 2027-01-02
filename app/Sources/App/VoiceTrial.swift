#if !targetEnvironment(macCatalyst)
import AVFAudio
import Combine
import SwiftUI

/// #3696: where a trial's sentences go: this device's speaker, or a test's own.
@MainActor
protocol VoiceTrialSound: AnyObject {
    /// Ready to play, before each round.
    func start() throws
    /// Plays after what came before.
    func play(_ audio: [Float])
    func stop()
}

/// What the trial measured. Times in seconds, memory in bytes.
struct VoiceTrialFigures {
    var load: TimeInterval?
    /// From the start of an answer to its first sound, for each round.
    var first: [TimeInterval] = []
    /// Seconds of sound made in a second of work, for each sentence.
    var speeds: [Double] = []
    /// The longest silence between two sentences because the next wasn't made yet.
    var gap: TimeInterval?
    var memoryBefore: UInt64?
    var memoryPeak: UInt64?
    var heatBefore: ProcessInfo.ThermalState?
    var heatAfter: ProcessInfo.ThermalState?
    var rounds = 0

    var rows: [(title: String, value: String)] {
        var rows: [(title: String, value: String)] = [("Rounds", "\(rounds) of \(VoiceTrial.rounds)")]
        func add<T>(_ title: String, _ value: T?, _ text: (T) -> String) { if let value { rows.append((title, text(value))) } }
        let seconds = { (s: TimeInterval) in String(format: "%.2f s", s) }
        let times = { (x: Double) in String(format: "%.1f×", x) }
        let memory = { (b: UInt64) in "\(b / 1_048_576) MB" }
        add("Load", load, seconds)
        add("First Sound", first.first, seconds)
        add("First Sound, Slowest Later", first.dropFirst().max(), seconds)
        add("Speed, Slowest", speeds.min(), times)
        add("Speed, Median", speeds.isEmpty ? nil : speeds.sorted()[speeds.count / 2], times)
        add("Longest Gap", gap, seconds)
        add("Memory Before", memoryBefore, memory)
        add("Highest Memory", memoryPeak, memory)
        add("Heat Before", heatBefore, \.words)
        add("Heat After", heatAfter, \.words)
        return rows
    }
}

extension ProcessInfo.ThermalState {
    fileprivate var words: String {
        switch self {
        case .nominal: "Normal"
        case .fair: "Fair"
        case .serious: "Serious"
        case .critical: "Critical"
        @unknown default: "Unknown"
        }
    }
}

/// Settings › Voice Trial (#3696): makes ten Bulgarian sentences one after the other and plays them like an answer, ten
/// times over, and measures. The next sentence is made while the one before plays.
@MainActor
final class VoiceTrial: ObservableObject {
    static let rounds = 10
    /// Sentence to audio. Called off the main thread.
    typealias Speak = @Sendable (String) throws -> [Float]

    @Published private(set) var figures: VoiceTrialFigures?
    @Published private(set) var running = false
    @Published private(set) var problem: String?

    private let open: @Sendable () throws -> Speak
    private let sound: VoiceTrialSound
    private let now: () -> TimeInterval
    private let wait: (TimeInterval) async throws -> Void
    private let memory: () -> UInt64
    private let heat: () -> ProcessInfo.ThermalState
    private let dictation: DictationService
    private var task: Task<Void, Never>?
    private var sub: AnyCancellable?

    /// All but `directory` set by tests only.
    init(directory: URL, dictation: DictationService = .shared, sound: VoiceTrialSound? = nil,
         now: @escaping () -> TimeInterval = { CACurrentMediaTime() },
         wait: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         memory: @escaping () -> UInt64 = VoiceTrial.footprint,
         heat: @escaping () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState },
         open: (@Sendable () throws -> Speak)? = nil) {
        self.open = open ?? {
            let engine = try VoiceEngine(directory)
            // In memory as it will be in use, for the figures.
            let stress = try VoiceGraph(directory.appendingPathComponent(VoiceFiles.stress.path), threads: 2)
            return { ipa in try withExtendedLifetime(stress) { try engine.speak(ipa).audio } }
        }
        self.sound = sound ?? VoiceTrialSpeaker()
        self.now = now
        self.wait = wait
        self.memory = memory
        self.heat = heat
        self.dictation = dictation
        // A dictation tells this before its mic starts.
        sub = dictation.$state.sink { [weak self] s in
            MainActor.assumeIsolated { if s?.isRunning == true { self?.stop() } }
        }
    }

    func measure() {
        guard task == nil else { return }
        // Giving the audio session back would stop the mic.
        guard !dictation.micLive else { problem = "The mic is on. Stop it, then try again."; return }
        problem = nil
        figures = VoiceTrialFigures(memoryBefore: memory(), heatBefore: heat())
        running = true
        task = Task {
            let watch = Task { while !Task.isCancelled { note(); try? await Task.sleep(for: .milliseconds(50)) } }
            do { try await run() } catch { if !Task.isCancelled { problem = error.localizedDescription } }
            watch.cancel()
            sound.stop()
            running = false
            task = nil
        }
    }

    func stop() { task?.cancel() }

    private func note() { figures?.memoryPeak = max(figures?.memoryPeak ?? 0, memory()) }

    private func run() async throws {
        let began = now()
        let speak = try await Task.detached(priority: .userInitiated, operation: open).value
        figures?.load = now() - began
        for round in 1...Self.rounds {
            try await answer(speak)
            figures?.rounds = round
            figures?.heatAfter = heat()
        }
    }

    private func answer(_ speak: @escaping Speak) async throws {
        try Task.checkCancellation()
        let asked = now()
        try sound.start()
        /// When what was given to the speaker so far is over.
        var over: TimeInterval?
        for ipa in Self.sentences {
            let began = now()
            let audio = try await Task.detached(priority: .userInitiated) { try speak(ipa) }.value
            try Task.checkCancellation()
            let made = now()
            let length = Double(audio.count) / VoiceEngine.rate
            figures?.speeds.append(length / max(made - began, 0.000_001))
            note()
            sound.play(audio)
            if let over {
                figures?.gap = max(figures?.gap ?? 0, made - over)
            } else {
                figures?.first.append(now() - asked)
            }
            let starts = max(over ?? made, made)
            over = starts + length
            if starts > made { try await wait(starts - made) }   // one sentence ahead, no more
        }
        if let over, over > now() { try await wait(over - now()) }
    }

    /// For a message: the figures, and what they were measured on.
    var report: String {
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let on = [("Device", machine), ("iOS", UIDevice.current.systemVersion), ("Build", build)]
        return (on + (figures?.rows ?? []).map { ($0.title, $0.value) }).map { "\($0.0): \($0.1)" }.joined(separator: "\n")
    }

    /// The app's memory as iOS counts it against its limit.
    nonisolated static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let got = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return got == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// In sounds: making them from text is #3697.
    static let sentences = [
        "ɡɔtˈɔvɔ. pɔprˈavix ɡrˈɛʃkata v ɫˈɔɡina i tˈɛstɔvɛtɛ mˈinaxa.",
        "ɔtvˈɔrix pˈuɫ rikuˈɛst nˈɔmɛr ʧˈɛtri stˈɔtin ɔsɛmdɛsˈɛt i dvˈɛ i ʧˈakam prɔvˈɛrkata v ɡˈitxɤp.",
        "nˈɔvata vˈɛrsija ɛdnˈɔ tˈɔʧka ʧˈɛtiri tˈɔʧka dvˈɛ ɛ kaʧˈɛna f tˌɛstfɫˈajt f ʧɛtirinˈajsɛt i pˈɛt ʧasˈa.",
        "kˈɔdɤt rabˈɔti, nɔ ɔstˈavat ˈɔʃtɛ dvˈɛ rˈabɔti: ɫˈɔɡɔvɛtɛ i kˈɛʃɤt.",
        "tˈɛstɔvɛtɛ vɤrvʲˈaxa pˈɛt ʧˈasa, a sˈɤrvɤrɤt pˈadna f pˈɛt ʧasˈa sutrintˈɤ.",
        "prɔmɛnˈix trˈi fˈajɫa i istrˈix stˈɔ i dvˈajsɛt rˈɛda, kɔˈitɔ nˈikɔj nɛ pˈɔɫzvaʃɛ.",
        "da pˈusna li dipɫˈɔj sɛɡˈa, ilˈi da iʃʧˈakamɛ dɔ ɔsɛmnˈajsti januˈari?",
        "bˈiɫdɤt pˈadna zaradˈi lˈipsvaʃt klʲˈuʧ f kˈɔnfik tˈɔʧka jˈamɤɫ. dɔbˈavix ɡɔ i pˈusnax ɔtnˈɔvɔ.",
        "pamɛttˈɤ spˈadna s trˈijsɛt i pˈɛt prɔʦˈɛnta, ɔt ɛdnˈɔ ʦʲˈaɫɔ i dvˈɛ ɡˌiɡabˈajta na sˈɛdɛm stˈɔtin i ɔsɛmdɛsˈɛt mɛɡabˈajta, a ɛkrˈanɤt sɛ ɔtvˈarʲa za nˈuɫa ʦʲˈaɫɔ i ˈɔsɛm sɛkˈundi.",
        "nˈɛ sɤm pˈipaɫ bˈazata dˈanni. mˈɔɡa da vˈɤrna stˈarata kɔɫˈɔna, nɔ pˈɤrvɔ napravˈi rɛzˈɛrvnɔ kˈɔpiɛ.",
    ]
}

/// This device's speaker, in the audio session voice mode uses (`LiveVoice.takeSession`).
@MainActor
final class VoiceTrialSpeaker: VoiceTrialSound {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: VoiceEngine.rate, channels: 1)!
    private var took = false

    func start() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
        try session.setActive(true)
        took = true
        if node.engine == nil {
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
        }
        try engine.start()
        node.play()
    }

    func play(_ audio: [Float]) {
        guard engine.isRunning, !audio.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(audio.count)) else { return }
        buffer.frameLength = buffer.frameCapacity
        audio.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: audio.count) }
        node.scheduleBuffer(buffer)
    }

    func stop() {
        guard took else { return }
        took = false
        node.stop()
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// Settings › Voice Trial (#3696).
struct VoiceTrialView: View {
    @ObservedObject private var files: VoiceFiles
    @StateObject private var trial: VoiceTrial
    @State private var copied = false

    init(files: VoiceFiles = .shared) {
        self.files = files
        _trial = StateObject(wrappedValue: VoiceTrial(directory: files.directory))
    }

    var body: some View {
        List {
            Section { voice } footer: {
                Text("bgmtts3-fast by Mony Dochev, from Hugging Face, under CC BY 4.0, adapted from Kartoffel-TinyVoca-v0.4 by Sebastian Bodza, under CC BY 4.0. Its stress model is under the MIT License. Runs with ONNX Runtime by Microsoft, under the MIT License.")
            }
            if files.phase == .ready {
                Section {
                    if trial.running { Button("Stop", role: .cancel) { trial.stop() } } else { Button("Measure") { trial.measure() } }
                    if let problem = trial.problem { Text(problem).foregroundStyle(.red) }
                } footer: {
                    Text("Says ten Bulgarian sentences ten times, about 10 minutes, and measures how fast this device makes them. Everything is made on this device. Keep this page open.")
                }
            }
            if let figures = trial.figures {
                Section {
                    ForEach(figures.rows, id: \.title) { LabeledContent($0.title, value: $0.value) }
                    Button(copied ? "Copied" : "Copy") { UIPasteboard.general.string = trial.report; copied = true }
                }
            }
        }
        .onChange(of: trial.figures?.rounds) { copied = false }
        .onChange(of: trial.running) { UIApplication.shared.isIdleTimerDisabled = trial.running }
        .onDisappear { trial.stop(); UIApplication.shared.isIdleTimerDisabled = false }
        .navigationTitle("Voice Trial")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private var voice: some View {
        switch files.phase {
        case .downloading(let done):
            ProgressView(value: done) { Text("Downloading… \(Int(done * 100))%") }
            Button("Cancel Download", role: .cancel) { files.cancelDownload() }
        case .ready:
            LabeledContent("Bulgarian Voice", value: size)
            Button("Delete Voice", role: .destructive) { Task { await files.delete() } }.disabled(trial.running)
        case .absent, .failed:
            if case .failed(let why) = files.phase { Text(why).foregroundStyle(.red) }
            LabeledContent("Bulgarian Voice", value: size)
            Button("Download") { files.download() }
        }
    }

    private var size: String { ByteCountFormatter.string(fromByteCount: files.totalBytes, countStyle: .file) }
}
#endif
