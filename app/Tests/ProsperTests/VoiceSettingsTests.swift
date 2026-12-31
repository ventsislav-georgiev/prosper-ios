@preconcurrency import AVFoundation
@testable import Prosper
import SwiftUI
import XCTest

/// #3470: the voice that reads answers, and its speed. Made-up voices, or the simulator's own; nothing is heard.
@MainActor
final class VoiceSettingsTests: XCTestCase {
    private let defaults = UserDefaults(suiteName: "voice-settings-tests")!
    private var windows: [UIWindow] = []
    override func setUp() async throws { defaults.removePersistentDomain(forName: "voice-settings-tests") }
    override func tearDown() async throws {
        windows.forEach { $0.isHidden = true }
        windows = []
        defaults.removePersistentDomain(forName: "voice-settings-tests")
    }

    private static let voices = [
        PhoneVoice(id: "samantha", name: "Samantha", code: "en-US", gender: "Female"),
        PhoneVoice(id: "fred", name: "Fred", code: "en-US", gender: "Male"),
        PhoneVoice(id: "junior", name: "Junior", code: "en-US"),
        PhoneVoice(id: "eddy-us", name: "Eddy", code: "en-US"),
        PhoneVoice(id: "bells", name: "Bells", code: "en-US", isLeftOut: true),
        PhoneVoice(id: "eddy-uk", name: "Eddy", code: "en-GB"),
        PhoneVoice(id: "zoe", name: "Zoe (Enhanced)", code: "en-US", quality: .enhanced, gender: "Female"),
        PhoneVoice(id: "evan", name: "Evan", code: "en-US", quality: .enhanced, gender: "Male"),
        PhoneVoice(id: "ava", name: "Ava (Premium)", code: "en-US", quality: .premium, gender: "Female"),
        PhoneVoice(id: "daria", name: "Daria", code: "bg-BG", gender: "Female"),
        PhoneVoice(id: "anna", name: "Anna", code: "de-DE", gender: "Female"),
    ]
    private static let found = VoiceList.Found(voices: voices, automatic: [.english: voices[0], .bulgarian: voices[9]])

    /// What the phone has, as the test says; read off the main thread.
    private final class Phone: @unchecked Sendable {
        private let lock = NSLock()
        private var now = VoiceSettingsTests.found, count = 0, onMain = false
        var found: VoiceList.Found { get { lock.withLock { now } } set { lock.withLock { now = newValue } } }
        var reads: Int { lock.withLock { count } }
        var readOnMain: Bool { lock.withLock { onMain } }
        func read() -> VoiceList.Found { lock.withLock { count += 1; onMain = onMain || Thread.isMainThread; return now } }
    }

    private func until(_ what: String, line: UInt = #line, _ done: () -> Bool) async {
        for _ in 0..<200 { if done() { return }; try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTFail("never: \(what)", line: line)
    }

    // MARK: The list

    func testTheBestQualityFirstThenByNameAndRegion() {
        let groups = PhoneVoice.groups(Self.voices.reversed(), .english)
        XCTAssertEqual(groups.map(\.quality), [.premium, .enhanced, .standard])
        XCTAssertEqual(groups.map { $0.voices.map(\.id) },
                       [["ava"], ["evan", "zoe"], ["eddy-uk", "eddy-us", "fred", "junior", "samantha"]], "no novelty voice, no other language")
        let bulgarian = PhoneVoice.groups(Self.voices, .bulgarian)
        XCTAssertEqual(bulgarian.map(\.quality), [.standard], "a group with none is not shown")
        XCTAssertEqual(bulgarian.map { $0.voices.map(\.id) }, [["daria"]])
    }

    func testNamesAndDetails() {
        func voice(_ id: String) -> PhoneVoice { Self.voices.first { $0.id == id }! }
        XCTAssertEqual([voice("ava"), voice("evan"), voice("samantha")].map(\.label), ["Ava (Premium)", "Evan (Enhanced)", "Samantha"], "the quality once")
        XCTAssertEqual(voice("ava").plainName, "Ava")
        XCTAssertEqual(voice("zoe").detail(.english), "United States, Female")
        XCTAssertEqual(voice("eddy-uk").detail(.english), "United Kingdom", "iOS doesn't say male or female")
        XCTAssertEqual(voice("daria").detail(.bulgarian), "Female")
    }

    /// The simulator has novelty voices and one of each gender.
    func testAVoiceOfIOS() throws {
        let all = AVSpeechSynthesisVoice.speechVoices()
        let novelty = try XCTUnwrap(all.first { $0.voiceTraits.contains(.isNoveltyVoice) })
        XCTAssertTrue(PhoneVoice(novelty).isLeftOut)
        let man = try XCTUnwrap(all.first { $0.gender == .male && $0.voiceTraits.isEmpty }), row = PhoneVoice(man)
        XCTAssertEqual(row, PhoneVoice(id: man.identifier, name: man.name, code: man.language, gender: "Male"))
        XCTAssertEqual(PhoneVoice(try XCTUnwrap(all.first { $0.gender == .female })).gender, "Female")
    }

    func testTheListIsReadAgainWhenVoicesChangeOrProsperIsBack() async {
        let center = NotificationCenter(), phone = Phone()
        let list = VoiceList(center: center) { phone.read() }
        XCTAssertNil(list.found, "the screen doesn't wait for it")
        await until("read") { list.found == Self.found }
        XCTAssertEqual(list.picked("ava", .english)?.label, "Ava (Premium)")
        XCTAssertNil(list.picked("daria", .english), "another language's")
        XCTAssertNil(list.picked("bells", .english), "not offered")
        XCTAssertNil(list.picked("", .english))
        phone.found.voices.removeAll { $0.id == "ava" }
        center.post(name: AVSpeechSynthesizer.availableVoicesDidChangeNotification, object: nil)
        await until("deleted") { list.picked("ava", .english) == nil }
        phone.found = Self.found
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await until("downloaded") { list.picked("ava", .english) != nil }
        XCTAssertEqual(phone.reads, 3)
        XCTAssertFalse(phone.readOnMain)
    }

    func testAnOldReadingNeverReplacesANewerOne() async throws {
        let center = NotificationCenter(), phone = Phone(), gate = DispatchSemaphore(value: 0)
        let list = VoiceList(center: center) {
            let found = phone.read()
            if phone.reads == 1 { gate.wait() }   // the first one is slow
            return found
        }
        await until("the first reads") { phone.reads == 1 }
        phone.found.voices.removeAll { $0.id == "ava" }
        let new = phone.found
        center.post(name: AVSpeechSynthesizer.availableVoicesDidChangeNotification, object: nil)
        await until("the second is in") { list.found == new }
        gate.signal()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(list.found, new)
    }

    // MARK: What is said

    private final class FakeSynthesizer: AVSpeechSynthesizer, @unchecked Sendable {
        var said: [AVSpeechUtterance] = []
        override func speak(_ utterance: AVSpeechUtterance) { said.append(utterance) }
        override func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool { true }
    }

    private func pick(_ id: String?, _ language: VoiceText.Language = .english) { defaults.set(id, forKey: VoiceChoice.key(language)) }

    func testTheNextSentenceHasThePickedVoiceAndSpeed() throws {
        let fake = FakeSynthesizer(), live = LiveVoice(center: NotificationCenter(), defaults: defaults) { fake }
        func say(_ language: VoiceText.Language) -> AVSpeechUtterance { live.say("One.", language, id: 1); return fake.said.last! }
        let english = try XCTUnwrap(VoiceChoice.automatic(.english)), bulgarian = try XCTUnwrap(VoiceChoice.automatic(.bulgarian))
        XCTAssertEqual(english.language.prefix(2), "en")
        XCTAssertEqual(bulgarian.language.prefix(2), "bg")
        let other = try XCTUnwrap(AVSpeechSynthesisVoice.speechVoices().first { $0.language == "en-GB" && $0.identifier != english.identifier })

        XCTAssertEqual(say(.english).voice?.identifier, english.identifier)
        XCTAssertEqual(say(.english).rate, AVSpeechUtteranceDefaultSpeechRate)
        pick(other.identifier)
        XCTAssertEqual(say(.english).voice?.identifier, other.identifier)
        XCTAssertEqual(say(.bulgarian).voice?.identifier, bulgarian.identifier, "each language its own")
        for speed in VoiceChoice.Speed.allCases {
            defaults.set(speed.rawValue, forKey: VoiceChoice.speedKey)
            XCTAssertEqual(say(.english).rate, speed.rate)
        }
        XCTAssertEqual(VoiceChoice.Speed.allCases.map(\.rate), VoiceChoice.Speed.allCases.map(\.rate).sorted())
        XCTAssertEqual(Set(VoiceChoice.Speed.allCases.map(\.rate)).count, 4)
        defaults.set("warp", forKey: VoiceChoice.speedKey)
        XCTAssertEqual(say(.english).rate, AVSpeechUtteranceDefaultSpeechRate)

        pick("com.apple.voice.premium.en-US.Nobody")
        XCTAssertEqual(say(.english).voice?.identifier, english.identifier, "no longer on the phone")
        pick(bulgarian.identifier)
        XCTAssertEqual(say(.english).voice?.identifier, english.identifier, "never another language's")
        XCTAssertTrue(live.hasVoice(.english))
        pick("")
        XCTAssertEqual(say(.english).voice?.identifier, english.identifier)
    }

    // MARK: The sample

    private func sample(_ sound: VoiceModeRig.Sound) -> VoiceSample {
        VoiceSample(speaker: VoiceSpeaker(sound: sound), dictation: DictationService(store: nil, mic: Mic(ask: { false }, start: { _ in }, stop: {}, isRunning: { false })))
    }

    func testATapKeepsThePickAndSaysOneSample() {
        let sound = VoiceModeRig.Sound(), sample = sample(sound)
        var log: [String] = [], choice = ""
        sound.note = { log.append($0) }
        let binding = Binding(get: { choice }, set: { choice = $0; log.append("pick \($0)") })
        sample.pick("ava", .english, in: binding)
        XCTAssertEqual(log, ["pick ava", "sound on"], "kept first: the sample is said with it")
        XCTAssertEqual(sound.said, [VoiceSample.text(.english)])
        sample.pick("daria", .bulgarian, in: binding)
        XCTAssertEqual(sound.said.count, 1, "after the word being said")
        XCTAssertFalse(sound.talks, "the first is cut there")
        sound.end()
        XCTAssertEqual(sound.said, [VoiceSample.text(.english), VoiceSample.text(.bulgarian)])
        sound.end()
        XCTAssertEqual(sound.said.count, 2, "the first is not said again")
        XCTAssertEqual(log, ["pick ava", "sound on", "pick daria", "sound off"])
        for l in [VoiceText.Language.english, .bulgarian] { XCTAssertEqual(VoiceText.language(of: VoiceSample.text(l)), l) }
    }

    func testLeavingTheScreenStopsTheSample() async {
        let sound = VoiceModeRig.Sound(), sample = sample(sound)
        var log: [String] = []
        sound.note = { log.append($0) }
        let phone = Phone(), list = VoiceList(center: NotificationCenter()) { phone.read() }
        let host = show(AnyView(VoicePicker(title: "English Voice", language: .english, choice: .constant("ava"), list: list, sample: sample)))
        await until("shown") { list.found != nil }
        try? await Task.sleep(nanoseconds: 200_000_000)
        sample.pick("ava", .english, in: .constant(""))
        XCTAssertEqual(log, ["sound on"])
        host.rootView = AnyView(Text("Settings"))
        await until("stopped") { log == ["sound on", "sound off"] }
        XCTAssertFalse(sound.talks)
    }

    // MARK: On the screen

    private func show(_ view: AnyView, _ size: CGSize = CGSize(width: 402, height: 874), text: UIContentSizeCategory = .large) -> UIHostingController<AnyView> {
        let host = UIHostingController(rootView: view)
        let w = UIWindow(windowScene: UIApplication.shared.connectedScenes.first as! UIWindowScene)
        w.frame = CGRect(origin: .zero, size: size)
        w.traitOverrides.preferredContentSizeCategory = text
        w.rootViewController = host
        w.makeKeyAndVisible()
        windows.append(w)
        return host
    }

    /// PNGs in the folder TEST_RUNNER_VOICE_SHOTS names, for a person to look at.
    func testShots() async throws {
        guard let dir = ProcessInfo.processInfo.environment["VOICE_SHOTS"] else { throw XCTSkip("no folder") }
        let phone = Phone(), list = VoiceList(center: NotificationCenter()) { phone.read() }
        await until("read") { list.found != nil }
        pick("ava")
        // Its question for the mic is never answered: it stays on its way.
        let busy = DictationService(store: nil, mic: Mic(ask: { try? await Task.sleep(nanoseconds: 60_000_000_000); return false }, start: { _ in }, stop: {}, isRunning: { false }))
        busy.start(UUID())
        defer { busy.stop() }
        for (name, text) in [("normal", UIContentSizeCategory.large), ("largest", .accessibilityExtraExtraExtraLarge)] {
            for (screen, view) in [("settings", AnyView(NavigationStack { Form { VoiceModeSettings(store: defaults, list: list) }.navigationTitle("Settings").navigationBarTitleDisplayMode(.inline) })),
                                   ("english", AnyView(NavigationStack { VoicePicker(title: "English Voice", language: .english, choice: .constant("ava"), list: list, sample: self.sample(VoiceModeRig.Sound())) })),
                                   ("bulgarian", AnyView(NavigationStack { VoicePicker(title: "Bulgarian Voice", language: .bulgarian, choice: .constant(""), list: list, sample: self.sample(VoiceModeRig.Sound())) })),
                                   ("mic-on", AnyView(NavigationStack { VoicePicker(title: "Bulgarian Voice", language: .bulgarian, choice: .constant(""), list: list, sample: self.sample(VoiceModeRig.Sound()), dictation: busy) }))] {
                let host = show(view, text: text)
                try await Task.sleep(nanoseconds: 700_000_000)
                let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true) }
                try image.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(screen)-\(name).png"))
            }
        }
    }
}
