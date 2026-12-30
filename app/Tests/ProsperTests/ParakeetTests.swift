import FluidAudio
import XCTest
import UIKit
@testable import Prosper

/// #2413: Parakeet on the phone: the pinned manifest and its checks (a bad digest never takes a
/// file's name), the choice between Parakeet and Apple, Parakeet's text replacing the preview,
/// and the keyboard waiting for it. Files in a throwaway directory; no network, no model, no mic.
@MainActor
final class ParakeetTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ParakeetTests-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    func testManifestIsPinnedAndWhole() {
        let files = SpeechModel.Spec.parakeet.files
        XCTAssertEqual(Set(files.map(\.path)).count, files.count)
        XCTAssertTrue(files.allSatisfy { $0.sha256.count == 64 && $0.sha256.allSatisfy(\.isHexDigit) && $0.size > 0 })
        for model in ["Preprocessor", "Encoder", "Decoder", "JointDecisionv3"] {
            XCTAssertTrue(files.contains { $0.path == "\(model).mlmodelc/weights/weight.bin" }, model)
        }
        XCTAssertTrue(files.contains { $0.path == "parakeet_vocab.json" })
        XCTAssertEqual(SpeechModel.Spec.parakeet.totalBytes, 632_162_964)   // "~630 MB" in Settings
        XCTAssertEqual(SpeechModel.Spec.parakeet.revision.count, 40)
        XCTAssertEqual(SpeechModel.Spec.parakeet.url(for: files[0]).absoluteString,
                       "https://huggingface.co/FluidInference/parakeet-ultra-coreml/resolve/\(SpeechModel.Spec.parakeet.revision)/Preprocessor.mlmodelc/analytics/coremldata.bin")
        XCTAssertTrue(SpeechModel.Spec.parakeet.directory.path.contains("/Library/Application Support/SpeechModels/"))
    }

    func testABadDigestOrSizeIsRejected() throws {
        let body = Data("hello".utf8)
        let good = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        let destination = dir.appendingPathComponent("a/b.bin")
        for file in [SpeechModel.File(path: "a/b.bin", size: 5, sha256: String(repeating: "0", count: 64)),
                     SpeechModel.File(path: "a/b.bin", size: 6, sha256: good)] {
            let temp = dir.appendingPathComponent("b.partial")
            try body.write(to: temp)
            XCTAssertThrowsError(try SpeechModel.accept(temp, as: file, at: destination)) {
                XCTAssertEqual($0 as? SpeechModel.ModelError, .corrupt("a/b.bin"))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        }

        let temp = dir.appendingPathComponent("b.partial")
        try body.write(to: temp)
        let file = SpeechModel.File(path: "a/b.bin", size: 5, sha256: good)
        try SpeechModel.accept(temp, as: file, at: destination)
        XCTAssertEqual(try Data(contentsOf: destination), body)
        XCTAssertTrue(SpeechModel.isDownloaded(in: dir, files: [file]))
        XCTAssertFalse(SpeechModel.isDownloaded(in: dir, files: [file, SpeechModel.File(path: "c", size: 1, sha256: good)]))
        XCTAssertEqual(SpeechModel.bytesOnDisk(in: dir, files: [file]), 5)
    }

    /// #2425: a cancelled download's stray `.partial` is removed, and never counted in the size.
    func testStrayPartialsAreRemovedAndNotCounted() throws {
        let file = SpeechModel.File(path: "a/b.bin", size: 5, sha256: "")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("a"), withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: dir.appendingPathComponent("a/b.bin"))
        let stray = dir.appendingPathComponent("a/.x.partial")
        try Data(count: 1000).write(to: stray)
        XCTAssertEqual(SpeechModel.bytesOnDisk(in: dir, files: [file]), 5)
        SpeechModel.removeStrayPartials(in: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stray.path))
        XCTAssertTrue(SpeechModel.isDownloaded(in: dir, files: [file]))
        XCTAssertEqual(SpeechModel.bytesOnDisk(in: dir, files: [file]), 5)
    }

    /// A cold launch by the keyboard's hop finds it downloaded, not loaded: still Parakeet.
    func testParakeetOnceDownloadedElseApple() {
        for phase: SpeechModel.Phase in [.absent, .downloading(0.5), .failed("no")] {
            XCTAssertEqual(DictationService.chooseEngine(for: phase, preferred: ["bg-BG", "en-US"]), .apple, "\(phase)")
        }
        for phase: SpeechModel.Phase in [.downloaded, .loading, .ready] {
            XCTAssertEqual(DictationService.chooseEngine(for: phase, preferred: ["bg-BG", "en-US"]), .parakeet(preview: false), "\(phase)")
        }
        XCTAssertEqual(DictationService.chooseEngine(for: .downloaded, preferred: ["en-US"]), .parakeet(preview: true))
        XCTAssertEqual(DictationService.chooseEngine(for: .ready, preferred: ["en-GB", "bg-BG"]), .parakeet(preview: true))
        XCTAssertEqual(DictationService.chooseEngine(for: .ready, preferred: ["en"]), .parakeet(preview: true))
        XCTAssertEqual(DictationService.chooseEngine(for: .ready, preferred: []), .parakeet(preview: false))
    }

    /// #2441: Bulgarian is Parakeet's alone, no Apple preview, nil (the note) without the model;
    /// English keeps Apple's route, its preview whatever the first language; Automatic as before.
    func testChooseEngineByLanguage() {
        for phase: SpeechModel.Phase in [.absent, .downloading(0.5), .failed("no")] {
            XCTAssertNil(DictationService.chooseEngine(for: phase, preferred: ["bg-BG"], language: .bg), "\(phase)")
            XCTAssertEqual(DictationService.chooseEngine(for: phase, preferred: ["bg-BG"], language: .en), .apple, "\(phase)")
            XCTAssertEqual(DictationService.chooseEngine(for: phase, preferred: ["bg-BG"], language: .auto), .apple, "\(phase)")
        }
        for phase: SpeechModel.Phase in [.downloaded, .loading, .ready] {
            for preferred in [["en-US"], ["bg-BG"]] {
                XCTAssertEqual(DictationService.chooseEngine(for: phase, preferred: preferred, language: .bg), .parakeet(preview: false))
                XCTAssertEqual(DictationService.chooseEngine(for: phase, preferred: preferred, language: .en), .parakeet(preview: true))
            }
            XCTAssertEqual(DictationService.chooseEngine(for: phase, preferred: ["bg-BG"], language: .auto), .parakeet(preview: false))
            XCTAssertEqual(DictationService.chooseEngine(for: phase, preferred: ["en-US"], language: .auto), .parakeet(preview: true))
        }
    }

    /// #2441: the pick as FluidAudio's script filter; none for Automatic.
    func testLanguageMapsToTheScriptFilter() {
        XCTAssertNil(SpeechModel.fluid(.auto))
        XCTAssertEqual(SpeechModel.fluid(.bg)?.rawValue, "bg")
        XCTAssertEqual(SpeechModel.fluid(.en)?.rawValue, "en")
    }

    /// #2443: Nemotron's manifest: one revision, every file sized and digested, only what the
    /// fp16 offline path reads from coreml/ (no int8, streaming or .mlpackage copies).
    func testNemotronManifestIsPinnedAndOnlyWhatItLoads() {
        let spec = SpeechModel.Spec.nemotron
        let files = spec.files
        XCTAssertEqual(spec.revision.count, 40)
        XCTAssertTrue(spec.revision.allSatisfy(\.isHexDigit))
        XCTAssertEqual(Set(files.map(\.path)).count, files.count)
        XCTAssertTrue(files.allSatisfy { $0.sha256.count == 64 && $0.sha256.allSatisfy(\.isHexDigit) && $0.size > 0 })
        let bundles = ["nemotron_unified_encoder", "nemotron_unified_decoder", "nemotron_unified_joint_decision_single_step"]
        for bundle in bundles {
            XCTAssertTrue(files.contains { $0.path == "\(bundle).mlmodelc/weights/weight.bin" }, bundle)
            XCTAssertTrue(files.contains { $0.path == "\(bundle).mlmodelc/model.mil" }, bundle)
        }
        XCTAssertTrue(files.allSatisfy { f in f.path == "vocab.json" || bundles.contains { f.path.hasPrefix("\($0).mlmodelc/") } })
        XCTAssertFalse(files.contains { $0.path.contains("int8") || $0.path.contains("streaming") || $0.path.contains(".mlpackage") })
        XCTAssertEqual(spec.totalBytes, 1_222_476_882)   // "~1.2 GB" in Settings
        XCTAssertEqual(spec.url(for: files.last!).absoluteString,
                       "https://huggingface.co/FluidInference/nemotron-labs-unified-asr-0.6b-coreml/resolve/\(spec.revision)/coreml/vocab.json")
        XCTAssertTrue(spec.directory.path.contains("/Library/Application Support/SpeechModels/nemotron-unified-"))
        XCTAssertNotEqual(spec.directory, SpeechModel.Spec.parakeet.directory)
        XCTAssertTrue(SpeechModel.Spec.parakeet.folder.isEmpty)
    }

    /// #2443: the chosen model when it's on the phone, else the other one there, else Apple's;
    /// the language then as before: Bulgarian needs a model, English keeps Apple's preview.
    func testTheModelChoiceAcrossDownloadsChoicesAndLanguages() {
        let sets: [Set<SpeechModel.Kind>] = [[], [.parakeet], [.nemotron], [.parakeet, .nemotron]]
        for onPhone in sets {
            for chosen in [nil] + SpeechModel.Kind.allCases.map(Optional.some) {
                let kind = SpeechModel.pick(chosen, onPhone: onPhone)
                switch onPhone.count {
                case 0: XCTAssertNil(kind)
                case 1: XCTAssertEqual(kind, onPhone.first)
                default: XCTAssertEqual(kind, chosen ?? .parakeet)
                }
                let phase: SpeechModel.Phase = kind == nil ? .absent : .downloaded
                for language in Dictation.Language.allCases {
                    let engine = DictationService.chooseEngine(for: phase, preferred: ["bg-BG"], language: language)
                    switch (kind, language) {
                    case (nil, .bg): XCTAssertNil(engine)
                    case (nil, _): XCTAssertEqual(engine, .apple)
                    case (_, .en): XCTAssertEqual(engine, .parakeet(preview: true))
                    case (_, _): XCTAssertEqual(engine, .parakeet(preview: false))
                    }
                }
            }
        }
        XCTAssertEqual(SpeechModel.prompt(.auto).rawValue, "auto")
        XCTAssertEqual(SpeechModel.prompt(.bg).promptId, 30)
        XCTAssertEqual(SpeechModel.prompt(.en).promptId, 0)
    }

    /// #2443: `current` follows the choice among the models on the phone, and only one stays
    /// loaded: the others let go before one loads, unless a dictation still uses them.
    func testOneModelLoadedAtATime() {
        let parakeet = SpeechModel(.parakeet, phase: .ready)
        let nemotron = SpeechModel(.nemotron, phase: .downloaded)
        let both = [parakeet, nemotron]
        XCTAssertTrue(SpeechModel.current(chosen: .nemotron, among: both) === nemotron)
        XCTAssertTrue(SpeechModel.current(chosen: .parakeet, among: both) === parakeet)
        XCTAssertTrue(SpeechModel.current(chosen: nil, among: both) === parakeet)
        let alone = SpeechModel(.nemotron, phase: .absent)
        XCTAssertTrue(SpeechModel.current(chosen: .nemotron, among: [parakeet, alone]) === parakeet)

        parakeet.dictationStarted()
        SpeechModel.releaseOthers(than: nemotron, in: both)
        XCTAssertEqual(parakeet.phase, .ready, "a dictation still uses it")
        parakeet.dictationEnded()
        SpeechModel.releaseOthers(than: nemotron, in: both)
        XCTAssertEqual(parakeet.phase, .downloaded)
        XCTAssertNil(parakeet.idleRelease)
        XCTAssertEqual(nemotron.phase, .downloaded)
    }

    func testParakeetsTextReplacesThePreview() {
        var s = Dictation.State(id: UUID(), phase: .transcribing, heartbeat: Date(), tail: "the dentist on Tuesday")
        s.settle("Зъболекарят във вторник.")
        XCTAssertEqual(s.phrases, ["Зъболекарят във вторник."])
        XCTAssertEqual(s.tail, "")
        XCTAssertEqual(s.phase, .ended)

        s = Dictation.State(id: UUID(), phase: .transcribing, heartbeat: Date(), tail: "as previewed")
        s.settle(nil)   // Parakeet failed: the preview as heard
        XCTAssertEqual(s.phrases, ["as previewed"])

        XCTAssertNil(s.note)

        s = Dictation.State(id: UUID(), phase: .transcribing, heartbeat: Date(), tail: "noise")
        s.settle("  ")   // nothing said
        XCTAssertEqual(s.phrases, [])
        XCTAssertEqual(s.phase, .ended)

        s = Dictation.State(id: UUID(), phase: .transcribing, heartbeat: Date())
        s.settle(nil)   // failed with no preview (not English first): nothing, and why
        XCTAssertEqual(s.phrases, [])
        XCTAssertEqual(s.phase, .off)
        XCTAssertEqual(s.note, "The speech model didn't load — tap the mic to try again")

        s = Dictation.State(id: UUID(), phase: .transcribing, heartbeat: Date(), tail: "preview")
        XCTAssertTrue(s.dropTranscribing())   // ✕
        XCTAssertEqual(s.phrases, [])
        XCTAssertEqual(s.phase, .ended)
        XCTAssertFalse(s.dropTranscribing())
    }

    /// Done's `finishLimit` doesn't cut Parakeet short: the keyboard types its text, not the preview.
    func testTheKeyboardWaitsForParakeet() throws {
        let store = Dictation.Store(dir: dir)
        var clock = Date(timeIntervalSince1970: 1_000_000)
        var typed: [String] = []
        let c = DictationClient(store: store)
        c.polls = false
        c.now = { clock }
        c.ping = { _ in }
        c.insert = { typed.append($0) }
        func app(_ id: UUID?, _ phase: Dictation.State.Phase, _ phrases: [String] = [], tail: String = "") {
            store.state = Dictation.State(id: id, phase: phase, heartbeat: clock, phrases: phrases, tail: tail)
        }
        app(nil, .listening)
        c.appear()
        c.tap()
        let id = try XCTUnwrap(store.request?.id)
        app(id, .listening, tail: "preview words")
        c.sync()
        c.done()
        clock += Dictation.finishLimit + 5
        app(id, .transcribing, tail: "preview words")
        c.sync()
        XCTAssertEqual(typed, [])
        XCTAssertEqual(c.strip, .finishing("preview words"))
        app(id, .ended, ["Думи от Parakeet."])
        c.sync()
        XCTAssertEqual(typed, ["Думи от Parakeet."])
        XCTAssertEqual(c.strip, .idle)
    }

    /// Done waits for a load still running, at most `loadWait`; past it, nothing (the fallback).
    func testDoneWaitsForTheLoadBounded() async throws {
        var start = Date()
        let none: Int? = await SpeechModel.wait(within: 0.3, while: { true }) { nil }
        XCTAssertNil(none)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.3)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)

        start = Date()
        let late = await SpeechModel.wait(within: 30, while: { true }) { Date().timeIntervalSince(start) > 0.2 ? 7 : nil }
        XCTAssertEqual(late, 7)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)

        start = Date()
        let failed: Int? = await SpeechModel.wait(within: 30, while: { false }) { nil }   // the load failed
        XCTAssertNil(failed)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        XCTAssertEqual(SpeechModel.loadWait, 30)

        do {   // no load running and none loaded: at once
            _ = try await SpeechModel(.parakeet, phase: .failed("no")).transcribe([Float](repeating: 0, count: 32_000))
            XCTFail("transcribed without a model")
        } catch {
            XCTAssertEqual(error as? SpeechModel.ModelError, .notReady)
        }
    }

    /// Let go after the last dictation's `idleDelay`; the next dictation cancels that.
    func testIdleReleaseAfterTheLastDictation() async throws {
        let model = SpeechModel(.parakeet, phase: .ready)
        XCTAssertEqual(model.idleDelay, .seconds(180))
        model.idleDelay = .milliseconds(100)
        model.dictationStarted()
        XCTAssertNil(model.idleRelease)
        model.dictationEnded()
        XCTAssertNotNil(model.idleRelease)
        model.dictationStarted()   // the next one
        XCTAssertNil(model.idleRelease)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(model.phase, .ready)
        model.dictationEnded()
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(model.phase, .downloaded)
        XCTAssertNil(model.idleRelease)
    }

    /// A memory warning lets it go, unless a dictation records or transcribes.
    func testMemoryWarningReleasesWhenIdle() async throws {
        let model = SpeechModel(.parakeet, phase: .ready)
        model.dictationStarted()
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(model.phase, .ready)
        model.dictationEnded()
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(model.phase, .downloaded)
    }

    /// No preview and Parakeet failed: nothing typed, the note shown.
    func testTheKeyboardShowsTheFailedLoad() throws {
        let store = Dictation.Store(dir: dir)
        let clock = Date(timeIntervalSince1970: 1_000_000)
        var typed: [String] = [], hints: [String] = []
        let c = DictationClient(store: store)
        c.polls = false
        c.now = { clock }
        c.ping = { _ in }
        c.insert = { typed.append($0) }
        c.hint = { hints.append($0) }
        store.state = Dictation.State(id: nil, phase: .listening, heartbeat: clock)
        c.appear()
        c.tap()
        let id = try XCTUnwrap(store.request?.id)
        store.state = Dictation.State(id: id, phase: .listening, heartbeat: clock)
        c.sync()
        c.done()
        var s = Dictation.State(id: id, phase: .transcribing, heartbeat: clock)
        s.settle(nil)
        store.state = s
        c.sync()
        XCTAssertEqual(typed, [])
        XCTAssertEqual(hints, ["The speech model didn't load — tap the mic to try again"])
        XCTAssertEqual(c.strip, .idle)
    }
}

// MARK: #2414 live preview

/// A transcriber that answers only when told: its calls counted, each answering "w<count of samples>".
@MainActor
private final class FakeTranscriber: PreviewTranscriber {
    var isReady = true
    private(set) var calls: [Int] = []
    private(set) var languages: [Dictation.Language] = []
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func transcribe(_ samples: [Float], language: Dictation.Language) async throws -> String {
        calls.append(samples.count)
        languages.append(language)
        await withCheckedContinuation { waiting.append($0) }
        return "w\(samples.count)"
    }

    /// Lets the waiting pass answer, then lets its task run.
    func answer() async {
        while waiting.isEmpty { await Task.yield() }
        waiting.removeFirst().resume()
        for _ in 0..<5 { await Task.yield() }
    }
}

extension ParakeetTests {
    /// One pass at a time, nothing before the model is ready, nothing after Done or ✕.
    func testLivePreviewTicksSkipWhileBusyAndStop() async {
        let fake = FakeTranscriber()
        let live = LivePreview(fake, window: 100)
        var audio = [Float](repeating: 0, count: 10)
        var shown: [String] = []
        let read: (Int) -> [Float] = { Array(audio[min($0, audio.count)...]) }

        fake.isReady = false
        XCTAssertFalse(live.tick(read: read) { shown.append($0) }, "no work while the model loads")
        fake.isReady = true
        XCTAssertTrue(live.tick(read: read) { shown.append($0) })
        audio += [Float](repeating: 0, count: 10)
        XCTAssertFalse(live.tick(read: read) { shown.append($0) }, "skipped: a pass runs")
        await fake.answer()
        XCTAssertEqual(shown, ["w10"])
        XCTAssertTrue(live.tick(read: read) { shown.append($0) })
        live.stop()   // Done or ✕ mid-pass
        await fake.answer()
        await live.settled()
        XCTAssertEqual(shown, ["w10"], "a pass ending after Done shows nothing")
        XCTAssertFalse(live.tick(read: read) { shown.append($0) })
        XCTAssertEqual(fake.calls, [10, 20])
    }

    /// Past `window`, a span's text is committed and the next pass starts after it, so a pass
    /// never re-reads more than the window.
    func testLivePreviewCommitsPastTheWindow() async {
        let fake = FakeTranscriber()
        let live = LivePreview(fake, window: 100)
        var audio = [Float](repeating: 0, count: 120)
        var shown: [String] = []
        let read: (Int) -> [Float] = { Array(audio[min($0, audio.count)...]) }

        XCTAssertTrue(live.tick(read: read) { shown.append($0) })
        await fake.answer()
        XCTAssertEqual(shown.last, "w120")
        audio += [Float](repeating: 0, count: 30)
        XCTAssertTrue(live.tick(read: read) { shown.append($0) })
        await fake.answer()
        XCTAssertEqual(shown.last, "w120 w30", "committed words, then the live span's")
        audio += [Float](repeating: 0, count: 50)
        XCTAssertTrue(live.tick(read: read) { shown.append($0) })
        await fake.answer()
        XCTAssertEqual(shown.last, "w120 w80")
        XCTAssertEqual(fake.calls, [120, 30, 80])
        XCTAssertFalse(live.tick(read: { _ in [] }) { shown.append($0) }, "no new audio: no pass")
    }

    /// #2441: each pass gets the language as it is then; Automatic by default.
    func testLivePreviewPassesTheLanguage() async {
        let fake = FakeTranscriber()
        let live = LivePreview(fake, window: 100)
        var audio = [Float](repeating: 0, count: 10)
        let read: (Int) -> [Float] = { Array(audio[min($0, audio.count)...]) }
        for language in [Dictation.Language.bg, .en] {
            XCTAssertTrue(live.tick(language: language, read: read) { _ in })
            await fake.answer()
            audio += [0]
        }
        XCTAssertTrue(live.tick(read: read) { _ in })
        await fake.answer()
        XCTAssertEqual(fake.languages, [.bg, .en, .auto])
    }

    /// The preview is the strip's tail only while listening, never typed; Done's pass replaces it.
    func testLivePreviewIsTailOnlyAndTheFinalPassReplacesIt() {
        var s = Dictation.State(id: UUID(), phase: .listening, heartbeat: Date(), phrases: [], tail: "", note: nil)
        s.preview("Здравей, как")
        s.preview("Здравей, как си")
        XCTAssertEqual(s.tail, "Здравей, как си")
        XCTAssertEqual(s.phrases, [])
        for phase in [Dictation.State.Phase.finishing, .transcribing, .ended, .off] {
            var t = s
            t.phase = phase
            t.preview("late")
            XCTAssertEqual(t.tail, "Здравей, как си", "\(phase): no preview after Done or ✕")
        }
        s.phase = .transcribing
        s.settle("Здравей, как си?")
        XCTAssertEqual(s.phrases, ["Здравей, как си?"])
        XCTAssertEqual(s.tail, "")
    }
}

// MARK: #3315 a dictation right after a release

/// A phone with room for one model: loads and slow releases counted, no real model.
@MainActor
private final class FakePhone {
    var total: UInt64 = 3_000 << 20
    var held = 0
    var loads: [String] = []
    var running = 0, mostRunning = 0, mostHeld = 0
    var loadTime: UInt64 = 50_000_000
    var releaseTime: UInt64 = 800_000_000
    var fails = false

    func model(_ kind: SpeechModel.Kind, onPhone: Bool = true, phase: SpeechModel.Phase = .downloaded) -> SpeechModel {
        let real = SpeechModel.Spec.of(kind)
        let missing = SpeechModel.File(path: "missing", size: 1, sha256: "")
        let spec = SpeechModel.Spec(kind: kind, title: "", repository: "", revision: "test3315", folder: "",
                                    files: onPhone ? [] : [missing], loadMemory: real.loadMemory)
        let model = SpeechModel(kind, phase: phase, spec: spec)
        model.settleWait = 0.6
        model.freeMemory = { [self] in max(1, total - min(total, UInt64(held) * (2_000 << 20))) }
        model.read = { [self] _, prompt in
            loads.append(prompt.rawValue)
            running += 1
            held += 1
            mostRunning = max(mostRunning, running)
            mostHeld = max(mostHeld, held)
            // As a real load: cancelling it doesn't cut it short.
            await Task.detached { [loadTime] in try? await Task.sleep(nanoseconds: loadTime) }.value
            running -= 1
            if fails { held -= 1; throw SpeechModel.ModelError.corrupt("x") }
            return .parakeet(AsrManager(config: .default))
        }
        model.cleanup = { [self] _ in
            await Task.detached { [releaseTime] in try? await Task.sleep(nanoseconds: releaseTime) }.value
            // iOS counts it as free a little after.
            Task { try? await Task.sleep(nanoseconds: 200_000_000); held -= 1 }
        }
        return model
    }
}

extension ParakeetTests {
    private func until(_ what: String, line: UInt = #line, _ done: () -> Bool) async {
        let ok = await SpeechModel.wait(within: 5, while: { true }) { done() ? true : nil }
        XCTAssertNotNil(ok, what, line: line)
    }

    private func engine(_ model: SpeechModel, _ language: Dictation.Language) -> DictationService.Engine? {
        DictationService.chooseEngine(for: model, preferred: ["bg-BG"], language: language)
    }

    /// Too short to transcribe: "" with a model, else a throw.
    private var short: [Float] { [Float](repeating: 0, count: 100) }

    /// The reported case: English, then Bulgarian at once, and back: Nemotron loads again for the
    /// prompt once the old one is gone, and the dictation is the speech model's all along.
    func testALanguageSwitchLoadsNemotronAgainOnceTheOldOneIsGone() async throws {
        let phone = FakePhone()
        let model = phone.model(.nemotron)
        model.dictationStarted(language: .en)
        await until("loaded") { model.phase == .ready }
        for (n, language) in [Dictation.Language.bg, .en, .auto, .bg].enumerated() {
            model.dictationEnded()
            model.dictationStarted(language: language)
            XCTAssertEqual(engine(model, language), .parakeet(preview: language == .en), "\(language)")
            let text = try await model.transcribe(short, language: language)   // Done at once waits for it
            XCTAssertEqual(text, "")
            XCTAssertEqual(model.phase, .ready, "\(language)")
            XCTAssertEqual(phone.loads.count, n + 2)
            XCTAssertEqual(phone.loads.last, SpeechModel.prompt(language).rawValue)
        }
        XCTAssertEqual(phone.mostHeld, 1, "never two in memory")

        // The strip's chip mid-dictation: this one keeps its prompt, the next loads the new one's.
        _ = try await model.transcribe(short, language: .en)
        XCTAssertEqual(phone.loads.count, 5)
        model.dictationEnded()
        model.dictationStarted(language: .en)
        _ = try await model.transcribe(short, language: .en)
        XCTAssertEqual(phone.loads.last, SpeechModel.prompt(.en).rawValue)
        XCTAssertEqual(phone.held, 1)
        model.release()
        await until("gone") { phone.held == 0 && SpeechModel.leaving == 0 }
    }

    /// Languages switched while the first load still runs: one load at a time, the last language's,
    /// none for the ones dropped before their turn.
    func testLanguageSwitchesDuringTheFirstLoadRunOneLoadAtATime() async throws {
        let phone = FakePhone()
        phone.loadTime = 500_000_000
        let model = phone.model(.nemotron)
        model.dictationStarted(language: .en)
        await until("loading") { phone.running == 1 }
        for language in [Dictation.Language.bg, .en, .bg] {
            model.dictationEnded()
            model.dictationStarted(language: language)
            XCTAssertEqual(engine(model, language), .parakeet(preview: language == .en))
        }
        _ = try await model.transcribe(short, language: .bg)
        XCTAssertEqual(phone.loads, [.en, .bg].map { SpeechModel.prompt($0).rawValue })
        XCTAssertEqual(phone.mostRunning, 1)
        XCTAssertEqual(phone.mostHeld, 1)
        model.release()
        await until("gone") { phone.held == 0 && SpeechModel.leaving == 0 }
    }

    /// ✕ during a load lets the model go as the load ends; so does the other model's turn.
    /// The mic tapped right then still gets the speech model, Bulgarian and Automatic.
    func testAStartRightAfterAReleaseUsesTheSpeechModel() async throws {
        for language in [Dictation.Language.bg, .auto] {
            let phone = FakePhone()
            phone.loadTime = 500_000_000
            let parakeet = phone.model(.parakeet), nemotron = phone.model(.nemotron)
            nemotron.dictationStarted(language: language)
            await until("loading") { phone.running == 1 }
            nemotron.dictationEnded()   // ✕
            await until("let go") { nemotron.phase == .downloaded }
            XCTAssertEqual(phone.held, 1, "still on its way out")
            nemotron.dictationStarted(language: language)
            XCTAssertEqual(engine(nemotron, language), .parakeet(preview: false))
            _ = try await nemotron.transcribe(short, language: language)
            XCTAssertEqual(nemotron.phase, .ready)

            nemotron.dictationEnded()
            SpeechModel.releaseOthers(than: parakeet, in: [parakeet, nemotron])
            parakeet.dictationStarted(language: language)
            XCTAssertEqual(engine(parakeet, language), .parakeet(preview: false))
            _ = try await parakeet.transcribe(short, language: language)
            XCTAssertEqual(phone.mostHeld, 1)
            parakeet.release()
            await until("gone") { phone.held == 0 && SpeechModel.leaving == 0 }
        }
    }

    /// ✕ while the load waits its turn: it never runs, nothing stays; the next start loads.
    func testACancelWhileTheLoadWaitsLoadsNothing() async throws {
        let phone = FakePhone()
        let model = phone.model(.nemotron)
        model.dictationStarted(language: .en)
        await until("loaded") { model.phase == .ready }
        model.dictationEnded()
        model.dictationStarted(language: .bg)
        model.dictationEnded()
        await until("given up") { model.phase == .downloaded }
        XCTAssertEqual(phone.loads.count, 1)
        XCTAssertEqual(phone.held, 0)
        model.dictationStarted(language: .bg)
        _ = try await model.transcribe(short, language: .bg)
        XCTAssertEqual(phone.loads.last, SpeechModel.prompt(.bg).rawValue)
        model.idleDelay = .milliseconds(50)
        model.dictationEnded()
        await until("idle release") { model.phase == .downloaded && phone.held == 0 && SpeechModel.leaving == 0 }
    }

    /// Released while it waits for memory that comes that moment: it doesn't load after all.
    func testAReleaseWhileTheLoadWaitsForMemoryLoadsNothing() async {
        let phone = FakePhone()
        phone.total = 1_000 << 20
        let model = phone.model(.nemotron)
        model.dictationStarted(language: .bg)
        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(model.phase, .loading)
        phone.total = 3_000 << 20
        model.release()
        await until("gone") { SpeechModel.leaving == 0 }
        XCTAssertEqual(phone.loads, [])
    }

    /// The old one not gone within `leaveWait`: no second load beside it; the next start tries again.
    func testTheWaitForTheOldModelIsBounded() async throws {
        let phone = FakePhone()
        phone.total = 9_000 << 20
        phone.releaseTime = 1_500_000_000
        let model = phone.model(.nemotron)
        model.leaveWait = 0.2
        model.dictationStarted(language: .en)
        await until("loaded") { model.phase == .ready }
        model.dictationStarted(language: .bg)
        await until("gave up") { if case .failed = model.phase { true } else { false } }
        XCTAssertEqual(phone.loads.count, 1)
        XCTAssertEqual(phone.held, 1)
        await until("gone") { SpeechModel.leaving == 0 }
        model.dictationStarted(language: .bg)
        _ = try await model.transcribe(short, language: .bg)
        XCTAssertEqual(phone.loads.count, 2)
        model.release()
        await until("gone") { phone.held == 0 && SpeechModel.leaving == 0 }
    }

    /// Only a model not on the phone is Apple's, or Bulgarian's download note.
    func testOnlyAModelNotOnThePhoneAsksForTheDownload() {
        let phone = FakePhone()
        for phase: SpeechModel.Phase in [.absent, .downloading(0.5), .failed("no")] {
            let model = phone.model(.nemotron, onPhone: false, phase: phase)
            XCTAssertNil(engine(model, .bg), "\(phase)")
            XCTAssertEqual(engine(model, .auto), .apple, "\(phase)")
        }
        let model = phone.model(.nemotron, phase: .failed("the last load"))
        XCTAssertEqual(engine(model, .bg), .parakeet(preview: false))
        XCTAssertEqual(engine(model, .auto), .parakeet(preview: false))
    }

    /// Really short of memory: Done tries once more, then says so; with room by then the
    /// recording isn't lost.
    func testShortOfMemorySaysSoAndDoneTriesAgain() async throws {
        let phone = FakePhone()
        phone.total = 1_000 << 20
        let model = phone.model(.nemotron)
        model.dictationStarted(language: .bg)
        XCTAssertEqual(engine(model, .bg), .parakeet(preview: false))
        await until("failed") { model.phase == .failed(SpeechModel.ModelError.shortOfMemory.localizedDescription) }
        do {
            _ = try await model.transcribe(short, language: .bg)
            XCTFail("transcribed without a model")
        } catch { XCTAssertEqual(error as? SpeechModel.ModelError, .shortOfMemory) }
        XCTAssertEqual(phone.loads, [])

        var s = Dictation.State(id: UUID(), phase: .transcribing, heartbeat: Date())
        s.settle(nil, shortOfMemory: true)
        XCTAssertEqual(s.phase, .off)
        XCTAssertEqual(s.note, "Not enough free memory for the speech model — close an app and tap the mic again")
        s = Dictation.State(id: UUID(), phase: .transcribing, heartbeat: Date(), tail: "as previewed")
        s.settle(nil, shortOfMemory: true)
        XCTAssertEqual(s.phrases, ["as previewed"])
        XCTAssertNil(s.note)

        phone.total = 3_000 << 20
        phone.fails = true   // any other failure keeps its own text
        do {
            _ = try await model.transcribe(short, language: .bg)
            XCTFail("transcribed without a model")
        } catch { XCTAssertEqual(error as? SpeechModel.ModelError, .notReady) }
        phone.fails = false
        let text = try await model.transcribe(short, language: .bg)
        XCTAssertEqual(text, "")
        XCTAssertEqual(model.phase, .ready)
        model.dictationEnded()
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        await until("memory warning") { model.phase == .downloaded && phone.held == 0 && SpeechModel.leaving == 0 }
    }
}

// MARK: #3315 the strip while the model loads

extension ParakeetTests {
    /// Only while the dictation's model loads and it records or Done waits; named by its language.
    /// Nothing with the model in memory, so nothing flashes; nothing once it failed.
    func testTheLoadingTextFollowsTheLoad() async throws {
        let phone = FakePhone()
        phone.loadTime = 500_000_000
        let model = phone.model(.nemotron)
        for (language, text) in [(Dictation.Language.bg, "Loading Bulgarian…"), (.en, "Loading English…"), (.auto, "Loading the speech model…")] {
            model.dictationStarted(language: language)
            for phase in [Dictation.State.Phase.listening, .finishing, .transcribing] {
                XCTAssertEqual(DictationService.loading(phase, model: model), text)
            }
            for phase in [Dictation.State.Phase.preparing, .ended, .off] {
                XCTAssertNil(DictationService.loading(phase, model: model), "\(phase)")
            }
            _ = try await model.transcribe(short, language: language)
            XCTAssertNil(DictationService.loading(.listening, model: model))
            model.dictationEnded()
            model.dictationStarted(language: language)   // in memory
            XCTAssertNil(DictationService.loading(.listening, model: model), "no flash")
            model.dictationEnded()
        }
        model.release()
        await until("gone") { phone.held == 0 && SpeechModel.leaving == 0 }

        // Parakeet's load goes on for the next language: that one is named.
        let parakeet = phone.model(.parakeet)
        parakeet.dictationStarted(language: .en)
        parakeet.dictationEnded()
        parakeet.dictationStarted(language: .bg)
        XCTAssertEqual(DictationService.loading(.listening, model: parakeet), "Loading Bulgarian…")
        parakeet.release()
        await until("gone") { phone.held == 0 && SpeechModel.leaving == 0 }

        // Done's second try after a chip change loads, and names, the chip's language.
        phone.total = 1_000 << 20
        model.dictationStarted(language: .en)
        await until("failed") { if case .failed = model.phase { true } else { false } }
        XCTAssertNil(DictationService.loading(.listening, model: model))
        model.load(language: .bg)
        XCTAssertEqual(DictationService.loading(.transcribing, model: model), "Loading Bulgarian…")
        await until("failed again") { if case .failed = model.phase { true } else { false } }
    }

    /// A failed load ends a dictation with nothing else to go on; Apple's words go on.
    func testAFailedLoadEndsTheDictationWithoutApplesWords() {
        XCTAssertTrue(DictationService.endsEarly(.listening, engine: .parakeet(preview: false), model: .failed("no")))
        XCTAssertFalse(DictationService.endsEarly(.listening, engine: .parakeet(preview: true), model: .failed("no")))
        XCTAssertFalse(DictationService.endsEarly(.listening, engine: .apple, model: .failed("no")))
        XCTAssertFalse(DictationService.endsEarly(.preparing, engine: .parakeet(preview: false), model: .failed("no")))
        for phase: SpeechModel.Phase in [.loading, .ready] {
            XCTAssertFalse(DictationService.endsEarly(.listening, engine: .parakeet(preview: false), model: phase))
        }
    }

    /// The keyboard: loading, then listening by itself; words win; Done waits; a failed load's note.
    func testTheKeyboardShowsTheLoad() throws {
        let store = Dictation.Store(dir: dir)
        var clock = Date(timeIntervalSince1970: 1_000_000)
        var typed: [String] = [], hints: [String] = [], pings: [Dictation.Ping] = []
        let c = DictationClient(store: store)
        c.polls = false
        c.now = { clock }
        c.ping = { pings.append($0) }
        c.insert = { typed.append($0) }
        c.hint = { hints.append($0) }
        func app(_ id: UUID?, _ phase: Dictation.State.Phase, tail: String = "", loading: String? = nil, _ phrases: [String] = []) {
            store.state = Dictation.State(id: id, phase: phase, heartbeat: clock, phrases: phrases, tail: tail, loading: loading)
            c.sync()
        }
        func begin() throws -> UUID {
            app(nil, .listening)
            c.tap()
            return try XCTUnwrap(store.request?.id)
        }
        let bg = "Loading Bulgarian…"
        c.appear()
        var id = try begin()
        app(id, .listening, loading: bg)
        XCTAssertEqual(c.strip, .loading(bg))
        app(id, .listening, tail: "words", loading: bg)
        XCTAssertEqual(c.strip, .listening("words"), "Apple's words win")
        app(id, .listening, loading: bg)
        app(id, .listening)
        XCTAssertEqual(c.strip, .listening(""), "ready")

        app(id, .listening, loading: bg)
        c.tap()   // Done
        XCTAssertEqual(pings.last, .stop)
        XCTAssertEqual(c.strip, .finishing("", loading: bg))
        clock += Dictation.finishLimit + 5
        app(id, .transcribing, loading: bg)
        XCTAssertEqual(c.strip, .finishing("", loading: bg))
        app(id, .transcribing)
        XCTAssertEqual(c.strip, .finishing(""), "loaded: its text next")
        app(id, .ended, ["Готово."])
        XCTAssertEqual(typed, ["Готово."])
        XCTAssertEqual(c.strip, .idle)

        id = try begin()
        app(id, .listening, loading: bg)
        c.cancel()
        XCTAssertEqual(pings.last, .cancel)
        XCTAssertEqual(c.strip, .idle)

        id = try begin()
        app(id, .listening, loading: bg)
        store.state?.settle(nil, shortOfMemory: true)
        c.sync()
        XCTAssertEqual(c.strip, .idle)
        XCTAssertEqual(hints, ["Not enough free memory for the speech model — close an app and tap the mic again"])
        XCTAssertEqual(typed, ["Готово."])
    }

    /// The strip itself: a spinner for the dot, the text, VoiceOver's label, Done and ✕ there.
    func testTheStripSpinsWhileTheModelLoads() {
        let strip = DictationStrip(done: {}, cancel: {})
        for s in [DictationClient.Strip.loading("Loading Bulgarian…"), .finishing("", loading: "Loading Bulgarian…")] {
            strip.show(s)
            XCTAssertEqual(strip.label.text, "Loading Bulgarian…")
            XCTAssertEqual(strip.label.accessibilityLabel, "Loading Bulgarian…")
            XCTAssertTrue(strip.spinner.isAnimating)
            XCTAssertFalse(strip.doneButton.isHidden)
            XCTAssertFalse(strip.isHidden)
            strip.show(.listening(""))
            XCTAssertEqual(strip.label.accessibilityLabel, "Listening…")
            XCTAssertFalse(strip.spinner.isAnimating)
        }
        strip.show(.finishing("words", loading: "Loading Bulgarian…"))
        XCTAssertEqual(strip.label.text, "words…")
        XCTAssertFalse(strip.spinner.isAnimating)
    }

    /// A state saved before `loading` still reads.
    func testAStateWithoutLoadingStillReads() throws {
        let old = #"{"phase":"listening","heartbeat":0,"phrases":[],"tail":""}"#
        let s = try JSONDecoder().decode(Dictation.State.self, from: Data(old.utf8))
        XCTAssertNil(s.loading)
        XCTAssertEqual(s.phase, .listening)
        var new = s
        new.loading = "Loading Bulgarian…"
        XCTAssertEqual(try JSONDecoder().decode(Dictation.State.self, from: JSONEncoder().encode(new)), new)
    }
}

// MARK: #3315 a start that comes back late

extension ParakeetTests {
    /// A start waiting (a permission, Apple's setup) while ✕ or a newer start came: its result is
    /// dropped, its error isn't the newer one's, and the newer one doesn't wait for it.
    func testALateStartNeverTouchesTheNewerDictation() async throws {
        struct Broken: Error {}
        var running: Int? = 1
        var dropped: [String] = []
        var open: [CheckedContinuation<Void, Never>] = []
        func start(_ n: Int, fails: Bool = false) -> Task<String?, Error> {
            Task { @MainActor in
                try await DictationService.step({ running == n }, late: { dropped.append($0) }) {
                    await withCheckedContinuation { open.append($0) }
                    if fails { throw Broken() }
                    return "start \(n)"
                }
            }
        }
        let first = start(1)
        await until("waits") { open.count == 1 }
        running = nil   // ✕
        running = 2
        let second = start(2, fails: true)
        await until("waits") { open.count == 2 }
        running = 3   // replaced before its turn
        let third = start(3)
        await until("waits") { open.count == 3 }
        open[2].resume()
        let newest = try await third.value
        XCTAssertEqual(newest, "start 3", "not held up by the older ones")
        open[0].resume()
        open[1].resume()
        let late = try await first.value, failed = try await second.value
        XCTAssertNil(late)
        XCTAssertNil(failed, "its error is nobody's")
        XCTAssertEqual(dropped, ["start 1"])

        let fourth = start(3, fails: true)
        await until("waits") { open.count == 4 }
        open[3].resume()
        do {
            _ = try await fourth.value
            XCTFail("its own error shows")
        } catch { XCTAssertTrue(error is Broken) }
    }
}
