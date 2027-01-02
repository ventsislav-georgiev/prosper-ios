#if !targetEnvironment(macCatalyst)
import Combine
import SwiftUI

/// #3699: the audio session without Apple's voice, so a sample of our voice is never said by another.
@MainActor
final class NoOtherVoice: VoiceSound {
    var onEnded: ((Int) -> Void)?
    var onInterrupted: (() -> Void)?
    /// A call or Siri took the sound: no fault of the voice.
    var wasInterrupted = false
    private let session: VoiceSound

    init(session: VoiceSound) {
        self.session = session
        session.onInterrupted = { [weak self] in self?.wasInterrupted = true; self?.onInterrupted?() }
    }

    func hasVoice(_ language: VoiceText.Language) -> Bool { false }
    func takeSession() throws { try session.takeSession() }
    func giveSessionBack() { session.giveSessionBack() }
    func say(_ sentence: String, _ language: VoiceText.Language, id: Int) {}
    func stopAtWord() -> Bool { false }
    func stopNow() {}
}

/// #3699: the sample of our voice, made by it at the speed set. Loaded at the first tap, let go with the page.
@MainActor
final class ProsperSample: ObservableObject {
    enum State { case idle, making, failed }

    @Published private(set) var state = State.idle
    private let dictation: DictationService
    private let sound: NoOtherVoice
    private let make: @MainActor (VoiceSound) -> ProsperVoice
    private var speaker: VoiceSpeaker?
    private var sub: AnyCancellable?

    /// `session` and `make` set by tests only.
    init(dictation: DictationService = .shared, session: VoiceSound? = nil, make: @escaping @MainActor (VoiceSound) -> ProsperVoice = { ProsperVoice(apple: $0) }) {
        self.dictation = dictation
        self.make = make
        sound = NoOtherVoice(session: session ?? LiveVoice())
        sub = dictation.$state.sink { [weak self] s in
            MainActor.assumeIsolated { if s?.isRunning == true { self?.stop() } }
        }
    }

    func say() {
        guard !dictation.micLive else { return }
        let speaker = speaker ?? fresh()
        self.speaker = speaker
        sound.wasInterrupted = false
        speaker.keep(true)   // tries again after a failure
        state = .making
        speaker.speak(VoiceSample.text(.bulgarian), .bulgarian, replacing: true) { [weak self] end in
            guard let self else { return }
            switch end {
            case .replaced: break   // the next one's state counts
            case .finished, .stopped: self.state = .idle
            case .interrupted where self.sound.wasInterrupted: self.state = .idle
            default: self.state = .failed
            }
        }
    }

    private func fresh() -> VoiceSpeaker {
        let voice = make(sound)
        voice.patience = 10   // the loading counts too: an older phone may need more than an answer is given
        voice.onBegun = { [weak self] in if self?.state == .making { self?.state = .idle } }
        return VoiceSpeaker(sound: voice)
    }

    func stop() {
        speaker?.stop()
        state = .idle
    }

    /// Stops, and gives the memory back.
    func letGo() {
        stop()
        speaker?.keep(false)
        speaker = nil
    }
}

extension VoiceFiles {
    private var megabytes: Int { Int((Double(totalBytes) / 1_000_000).rounded()) }
    var size: String { "\(megabytes) MB" }
    var spokenSize: String { "\(megabytes) megabytes" }

    /// What VoiceOver says when `old` turns into `new`.
    static func news(_ old: Phase, _ new: Phase) -> String? {
        switch (old, new) {
        case (.downloading, .downloading): nil
        case (_, .downloading): "Downloading Prosper voice"
        case (.downloading, .ready): "Prosper voice downloaded"
        case (.downloading, .absent): "Download cancelled"
        case (.ready, .absent): "Prosper voice deleted"
        case (_, .failed(let why)): "Prosper voice: \(why)"
        default: nil
        }
    }
}

/// #3699: Prosper's own voice, above Apple's: its download, then the voice. Delete is not here but at the end of the page:
/// a tap on Cancel as the download ends must not meet it.
struct ProsperVoiceSection: View {
    @ObservedObject var files: VoiceFiles
    @ObservedObject var sample: ProsperSample
    let isPicked: Bool
    let pick: () -> Void
    let download: () -> Void
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        Section {
            switch files.phase {
            case .absent: offer("Download", spoken: "Download Prosper voice, \(files.spokenSize)")
            case .failed(let why): offer("Try Again", spoken: "Try Again, download Prosper voice, \(files.spokenSize)", problem: why)
            case .downloading(let done):
                VStack(alignment: .leading) {
                    Text("Prosper")
                    ProgressView(value: done) { Text("Downloading… \(Int(done * 100))%").font(.caption).foregroundStyle(Color.secondary) }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Downloading Prosper voice")
                .accessibilityValue("\(Int(done * 100)) percent")
                .accessibilityAddTraits(.updatesFrequently)
                Button("Cancel Download", role: .cancel) { files.cancelDownload() }
                    .accessibilityLabel("Cancel Download of Prosper voice")
            case .ready: voice
            }
        } header: {
            Text("Prosper")
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text((files.phase == .ready ? "" : "A Bulgarian voice made on this device. Downloads from Hugging Face over Wi-Fi or cellular data; keep Prosper open until it finishes.\n\n")
                     + "Voice: bgmtts3-fast by Mony Dochev, under CC BY 4.0, used unchanged.")
                NavigationLink { VoiceLicences() } label: { Text("Credits and Licenses").font(.footnote).multilineTextAlignment(.leading) }
            }
        }
        .onChange(of: files.phase) { old, new in
            if let news = VoiceFiles.news(old, new) { AccessibilityNotification.Announcement(news).post() }
        }
        .onChange(of: sample.state) {
            guard sample.state == .failed else { return }
            files.look()
            AccessibilityNotification.Announcement(sampleProblem).post()
        }
    }

    private var sampleProblem: String {
        files.phase == .ready ? "The sample couldn't be made. Tap Prosper to try again."
            : "The voice's files are no longer on this device. Download them again."
    }

    @ViewBuilder private func offer(_ title: String, spoken: String, problem: String? = nil) -> some View {
        let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
        layout {
            VStack(alignment: .leading) {
                Text("Prosper")
                Text(files.size).font(.caption).foregroundStyle(Color.secondary)
                if let problem = problem ?? (sample.state == .failed ? sampleProblem : nil) {
                    Text(problem).font(.caption).foregroundStyle(.red)
                }
            }
            .accessibilityElement(children: .combine)
            if !textSize.isAccessibilitySize { Spacer() }
            Button(title) { download() }.buttonStyle(.bordered).accessibilityLabel(spoken)
        }
    }

    private var voice: some View {
        Button(action: pick) {
            HStack {
                VStack(alignment: .leading) {
                    Text("Prosper").foregroundStyle(Color.primary)
                    Text("Made on this device, \(files.size)").font(.caption).foregroundStyle(Color.secondary)
                    if sample.state == .failed { Text(sampleProblem).font(.caption).foregroundStyle(.red) }
                }
                Spacer()
                if sample.state == .making { ProgressView().accessibilityLabel("Getting the sample ready") }
                if isPicked { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .contentShape(Rectangle())
        }
        .accessibilityHint("Picks this voice and says a sample")
        .accessibilityAddTraits(isPicked ? .isSelected : [])
    }
}

/// #3699: the last of the page, and it asks first.
struct DeleteProsperVoice: View {
    @ObservedObject var files: VoiceFiles
    /// Before the files go.
    let willDelete: () -> Void
    @State private var asks = false
    @State private var problem: String?

    var body: some View {
        Section {
            Button("Delete Prosper Voice", role: .destructive) { asks = true }
                .alert("Delete the Prosper voice?", isPresented: $asks) {
                    Button("Delete", role: .destructive) { Task { await delete() } }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This frees \(files.size). Apple's voice reads Bulgarian answers from then on.")
                }
            if let problem { Text(problem).font(.footnote).foregroundStyle(.red) }
        }
    }

    private func delete() async {
        willDelete()
        problem = await files.deleteOrSay()
    }
}

extension VoiceFiles {
    /// Deletes; why not, when the voice is still whole. It stays in use then.
    func deleteOrSay() async -> String? {
        await delete()
        guard case .failed(let why) = phase else { return nil }
        look()
        return phase == .ready ? why : nil
    }
}

/// #3699: who made the voice and what it runs with, and the licences.
struct VoiceLicences: View {
    /// The text step's own, with the MIT License in full.
    static let texts = Bundle.main.url(forResource: "LICENSE-BulgarianSounds", withExtension: "txt")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""

    var body: some View {
        List {
            Section("Voice") {
                Text("bgmtts3-fast by Mony Dochev, under CC BY 4.0. Adapted from Kartoffel-TinyVoca-v0.4 by Sebastian Bodza, under CC BY 4.0. Prosper uses the published files unchanged.")
                Link("bgmtts3-fast on Hugging Face", destination: URL(string: "https://huggingface.co/monydochev/bgmtts3-fast")!)
                Link("CC BY 4.0, the full text", destination: URL(string: "https://creativecommons.org/licenses/by/4.0/legalcode.en")!)
            }
            Section("Stress Model") {
                Text("From bgmtts3-fast. Copyright (c) 2026 Mony Dochev. Under the MIT License, in full below.")
            }
            Section("ONNX Runtime") {
                Text("Runs the voice. Copyright (c) Microsoft Corporation. Under the MIT License, in full below.")
                Link("Notices for its own parts", destination: URL(string: "https://github.com/microsoft/onnxruntime/blob/v1.28.0/ThirdPartyNotices.txt")!)
            }
            Section("Text and Words") { Text(verbatim: Self.texts).font(.caption) }
        }
        .navigationTitle("Credits and Licenses")
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif
