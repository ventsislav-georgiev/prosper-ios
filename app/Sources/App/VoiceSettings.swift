#if !targetEnvironment(macCatalyst)
@preconcurrency import AVFoundation
import Combine
import SwiftUI

/// #3470: a voice on the phone, as the lists show it.
struct PhoneVoice: Identifiable, Equatable {
    enum Quality: String, CaseIterable { case premium = "Premium", enhanced = "Enhanced", standard = "Standard" }

    let id: String
    let name: String
    /// "en-US".
    let code: String
    var quality = Quality.standard
    /// nil where iOS doesn't tell it.
    var gender: String?
    /// A novelty voice, or the person's own.
    var isLeftOut = false

    /// As in Settings: "Ava (Enhanced)". iOS may have put the quality in the name already.
    var label: String { quality == .standard ? plainName : "\(plainName) (\(quality.rawValue))" }
    var plainName: String {
        let mark = " (\(quality.rawValue))"
        return name.hasSuffix(mark) ? String(name.dropLast(mark.count)) : name
    }

    /// "United States, Female". The region tells English voices apart; Bulgarian has one.
    func detail(_ language: VoiceText.Language) -> String {
        [language == .english ? region : nil, gender].compactMap { $0 }.joined(separator: ", ")
    }

    private var region: String? { Locale(identifier: code).region.map { Locale(identifier: "en").localizedString(forRegionCode: $0.identifier) ?? $0.identifier } }

    /// Those Settings offers for `language`, the best quality first, then by name and region.
    static func groups(_ all: [PhoneVoice], _ language: VoiceText.Language) -> [(quality: Quality, voices: [PhoneVoice])] {
        let mine = all.filter { !$0.isLeftOut && VoiceChoice.fits($0.code, language) }.sorted { a, b in
            let order = a.plainName.localizedStandardCompare(b.plainName)
            return order == .orderedSame ? (a.region ?? "", a.id) < (b.region ?? "", b.id) : order == .orderedAscending
        }
        return Quality.allCases.compactMap { q in
            let voices = mine.filter { $0.quality == q }
            return voices.isEmpty ? nil : (q, voices)
        }
    }
}

extension PhoneVoice {
    init(_ v: AVSpeechSynthesisVoice) {
        self.init(id: v.identifier, name: v.name, code: v.language,
                  quality: v.quality == .premium ? .premium : v.quality == .enhanced ? .enhanced : .standard,
                  gender: v.gender == .male ? "Male" : v.gender == .female ? "Female" : nil,
                  isLeftOut: !v.voiceTraits.isDisjoint(with: [.isNoveltyVoice, .isPersonalVoice]))
    }
}

/// #3470: the voices on the phone, read off the main thread (iOS can take a while the first time), and
/// again when they change or Prosper is back in front: one may have been downloaded or deleted meanwhile.
@MainActor
final class VoiceList: ObservableObject {
    struct Found: Equatable {
        var voices: [PhoneVoice] = []
        /// What Automatic means now.
        var automatic: [VoiceText.Language: PhoneVoice] = [:]
    }

    /// nil until first read.
    @Published private(set) var found: Found?
    private let read: @Sendable () -> Found
    private var reading: Task<Void, Never>?
    private var subs = Set<AnyCancellable>()

    init(center: NotificationCenter = .default, read: @escaping @Sendable () -> Found = VoiceList.onPhone) {
        self.read = read
        for name in [AVSpeechSynthesizer.availableVoicesDidChangeNotification, UIApplication.didBecomeActiveNotification] {
            center.publisher(for: name).receive(on: DispatchQueue.main)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.load() } }.store(in: &subs)
        }
        load()
    }

    private func load() {
        reading?.cancel()   // the newest reading counts
        reading = Task { [weak self, read] in
            let new = await Task.detached(priority: .userInitiated) { read() }.value
            guard !Task.isCancelled, let self, self.found != new else { return }
            self.found = new
        }
    }

    /// The voice picked by `id`; nil is Automatic, also for one that is gone or of another language.
    func picked(_ id: String, _ language: VoiceText.Language) -> PhoneVoice? {
        found?.voices.first { $0.id == id && !$0.isLeftOut && VoiceChoice.fits($0.code, language) }
    }

    nonisolated static func onPhone() -> Found {
        var found = Found(voices: AVSpeechSynthesisVoice.speechVoices().map { PhoneVoice($0) })
        for l in [VoiceText.Language.english, .bulgarian] { found.automatic[l] = VoiceChoice.automatic(l).map { PhoneVoice($0) } }
        return found
    }
}

/// #3470: says how a picked voice sounds, in voice mode's own way. Never while the mic is on: giving the
/// audio session back would stop a dictation, or the mic kept ready for the next.
@MainActor
final class VoiceSample: ObservableObject {
    private let speaker: VoiceSpeaker
    private let dictation: DictationService
    private var sub: AnyCancellable?

    init(speaker: VoiceSpeaker? = nil, dictation: DictationService = .shared) {
        self.speaker = speaker ?? VoiceSpeaker()
        self.dictation = dictation
        // A dictation tells this before its mic starts.
        sub = dictation.$state.sink { [weak self] s in
            MainActor.assumeIsolated { if s?.isRunning == true { self?.stop() } }
        }
    }

    static func text(_ language: VoiceText.Language) -> String {
        language == .bulgarian ? "Така ще звучат отговорите." : "This is how the answers will sound."
    }

    /// Keeps the pick, "" for Automatic, then says the sample with it in place of the one before.
    func pick(_ id: String, _ language: VoiceText.Language, in choice: Binding<String>) {
        choice.wrappedValue = id
        guard !dictation.micLive else { return }
        speaker.speak(Self.text(language), language, replacing: true)
    }

    func stop() { speaker.stop() }
}

/// Settings › Voice Mode (#3470): the voice for each language and the speed, from the next sentence on.
struct VoiceModeSettings: View {
    @AppStorage private var english: String
    @AppStorage private var bulgarian: String
    @AppStorage private var speed: VoiceChoice.Speed
    @StateObject private var list: VoiceList
    @ObservedObject private var files: VoiceFiles

    @MainActor init(store: UserDefaults = .standard, list: VoiceList? = nil, files: VoiceFiles = .shared) {
        self.files = files
        _english = AppStorage(wrappedValue: "", VoiceChoice.key(.english), store: store)
        _bulgarian = AppStorage(wrappedValue: "", VoiceChoice.key(.bulgarian), store: store)
        _speed = AppStorage(wrappedValue: .normal, VoiceChoice.speedKey, store: store)
        _list = StateObject(wrappedValue: list ?? VoiceList())
    }

    var body: some View {
        Section {
            row("English Voice", .english, $english)
            row("Bulgarian Voice", .bulgarian, $bulgarian)
            Picker("Speaking Speed", selection: $speed) {
                ForEach(VoiceChoice.Speed.allCases, id: \.self) { Text($0.name).tag($0) }
            }
        } header: {
            Text("Voice Mode")
        } footer: {
            Text("The voice that reads answers aloud in voice mode. To add better voices, open the iPhone's Settings › Accessibility › Read & Speak (Spoken Content on some iOS versions) › Voices. Apps can't use Siri's voices.")
        }
    }

    private func row(_ title: String, _ language: VoiceText.Language, _ choice: Binding<String>) -> some View {
        NavigationLink { VoicePicker(title: title, language: language, choice: choice, list: list, files: files) } label: {
            // Blank, not "Automatic", until the voices are read.
            LabeledContent(title, value: list.picked(choice.wrappedValue, language)?.label
                           ?? (list.found == nil && !choice.wrappedValue.isEmpty ? "" : none(language)))
        }
        .looks(at: files)
    }

    /// The voice in use when none is picked.
    private func none(_ language: VoiceText.Language) -> String {
        language == .bulgarian && files.phase == .ready ? "Prosper" : "Automatic"
    }
}

private extension View {
    /// #3699: the files may be gone when the page comes, or Prosper is back in front.
    func looks(at files: VoiceFiles) -> some View {
        onAppear { files.look() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in files.look() }
    }
}

/// The voices of one language (#3470), Automatic first. A tap picks one and says a sample with it.
/// #3699: for Bulgarian Prosper's own is above them, and stands for Automatic while its files are here.
struct VoicePicker: View {
    let title: String
    let language: VoiceText.Language
    @Binding var choice: String
    @ObservedObject var list: VoiceList
    @StateObject private var sample: VoiceSample
    @ObservedObject private var dictation: DictationService
    @ObservedObject private var files: VoiceFiles
    @StateObject private var ownSample: ProsperSample

    @MainActor init(title: String, language: VoiceText.Language, choice: Binding<String>, list: VoiceList,
         sample: VoiceSample? = nil, dictation: DictationService = .shared, files: VoiceFiles = .shared, ownSample: ProsperSample? = nil) {
        self.title = title
        self.language = language
        _choice = choice
        self.list = list
        _sample = StateObject(wrappedValue: sample ?? VoiceSample())
        self.dictation = dictation
        self.files = files
        _ownSample = StateObject(wrappedValue: ownSample ?? ProsperSample())
    }

    var body: some View {
        let picked = list.picked(choice, language), noneIsPicked = picked == nil && (list.found != nil || choice.isEmpty)
        let hasOwn = language == .bulgarian && files.phase == .ready
        List {
            if language == .bulgarian {
                ProsperVoiceSection(files: files, sample: ownSample, isPicked: noneIsPicked, pick: {
                    sample.stop()
                    choice = ""
                    ownSample.say()
                }, download: {
                    ownSample.stop()
                    files.download { [choice = $choice] in choice.wrappedValue = "" }
                })
            }
            if !hasOwn { Section { row("", "Automatic", automatic, isPicked: noneIsPicked) } }
            if let found = list.found {
                ForEach(PhoneVoice.groups(found.voices, language), id: \.quality) { group in
                    Section(group.quality.rawValue) {
                        ForEach(group.voices) { row($0.id, $0.plainName, $0.detail(language), isPicked: $0.id == picked?.id) }
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
            if hasOwn { DeleteProsperVoice(files: files) { ownSample.letGo() } }
        }
        .looks(at: files)
        .safeAreaInset(edge: .bottom) {   // #3487: seen wherever the list is scrolled to
            if dictation.micLive {
                Text("The mic is on, so no sample is said. Stop the Mic, in Settings under Dictation, turns it off.")
                    .font(.footnote).foregroundStyle(Color.secondary)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)   // the list keeps its room
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .background(.bar)
            }
        }
        .onDisappear { sample.stop(); ownSample.letGo() }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var automatic: String {
        guard let found = list.found else { return "" }
        guard let now = found.automatic[language] else { return "No voice for this language on this device" }
        return "Now: " + [now.plainName, now.quality.rawValue, now.detail(language)].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private func row(_ id: String, _ name: String, _ detail: String, isPicked: Bool) -> some View {
        Button { ownSample.stop(); sample.pick(id, language, in: $choice) } label: {
            HStack {
                VStack(alignment: .leading) {
                    Text(name).foregroundStyle(Color.primary)
                    if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(Color.secondary) }
                }
                Spacer()
                if isPicked { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .contentShape(Rectangle())
        }
        .accessibilityHint("Picks this voice and says a sample")
        .accessibilityAddTraits(isPicked ? .isSelected : [])
    }
}
#endif
