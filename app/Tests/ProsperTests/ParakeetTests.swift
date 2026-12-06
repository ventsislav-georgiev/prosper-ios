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
