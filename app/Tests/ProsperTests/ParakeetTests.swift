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
        let files = ParakeetModel.files
        XCTAssertEqual(Set(files.map(\.path)).count, files.count)
        XCTAssertTrue(files.allSatisfy { $0.sha256.count == 64 && $0.sha256.allSatisfy(\.isHexDigit) && $0.size > 0 })
        for model in ["Preprocessor", "Encoder", "Decoder", "JointDecisionv3"] {
            XCTAssertTrue(files.contains { $0.path == "\(model).mlmodelc/weights/weight.bin" }, model)
        }
        XCTAssertTrue(files.contains { $0.path == "parakeet_vocab.json" })
        XCTAssertEqual(ParakeetModel.totalBytes, 632_162_964)   // "~630 MB" in Settings
        XCTAssertEqual(ParakeetModel.revision.count, 40)
        XCTAssertEqual(ParakeetModel.url(for: files[0]).absoluteString,
                       "https://huggingface.co/FluidInference/parakeet-ultra-coreml/resolve/\(ParakeetModel.revision)/Preprocessor.mlmodelc/analytics/coremldata.bin")
        XCTAssertTrue(ParakeetModel.directory.path.contains("/Library/Application Support/SpeechModels/"))
    }

    func testABadDigestOrSizeIsRejected() throws {
        let body = Data("hello".utf8)
        let good = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        let destination = dir.appendingPathComponent("a/b.bin")
        for file in [ParakeetModel.File(path: "a/b.bin", size: 5, sha256: String(repeating: "0", count: 64)),
                     ParakeetModel.File(path: "a/b.bin", size: 6, sha256: good)] {
            let temp = dir.appendingPathComponent("b.partial")
            try body.write(to: temp)
            XCTAssertThrowsError(try ParakeetModel.accept(temp, as: file, at: destination)) {
                XCTAssertEqual($0 as? ParakeetModel.ModelError, .corrupt("a/b.bin"))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        }

        let temp = dir.appendingPathComponent("b.partial")
        try body.write(to: temp)
        let file = ParakeetModel.File(path: "a/b.bin", size: 5, sha256: good)
        try ParakeetModel.accept(temp, as: file, at: destination)
        XCTAssertEqual(try Data(contentsOf: destination), body)
        XCTAssertTrue(ParakeetModel.isDownloaded(in: dir, files: [file]))
        XCTAssertFalse(ParakeetModel.isDownloaded(in: dir, files: [file, ParakeetModel.File(path: "c", size: 1, sha256: good)]))
        XCTAssertEqual(ParakeetModel.bytesOnDisk(in: dir), 5)
    }

    /// A cold launch by the keyboard's hop finds it downloaded, not loaded: still Parakeet.
    func testParakeetOnceDownloadedElseApple() {
        for phase: ParakeetModel.Phase in [.absent, .downloading(0.5), .failed("no")] {
            XCTAssertEqual(DictationService.chooseEngine(for: phase, preferred: ["bg-BG", "en-US"]), .apple, "\(phase)")
        }
        for phase: ParakeetModel.Phase in [.downloaded, .loading, .ready] {
            XCTAssertEqual(DictationService.chooseEngine(for: phase, preferred: ["bg-BG", "en-US"]), .parakeet(preview: false), "\(phase)")
        }
        XCTAssertEqual(DictationService.chooseEngine(for: .downloaded, preferred: ["en-US"]), .parakeet(preview: true))
        XCTAssertEqual(DictationService.chooseEngine(for: .ready, preferred: ["en-GB", "bg-BG"]), .parakeet(preview: true))
        XCTAssertEqual(DictationService.chooseEngine(for: .ready, preferred: ["en"]), .parakeet(preview: true))
        XCTAssertEqual(DictationService.chooseEngine(for: .ready, preferred: []), .parakeet(preview: false))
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
        let none: Int? = await ParakeetModel.wait(within: 0.3, while: { true }) { nil }
        XCTAssertNil(none)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.3)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)

        start = Date()
        let late = await ParakeetModel.wait(within: 30, while: { true }) { Date().timeIntervalSince(start) > 0.2 ? 7 : nil }
        XCTAssertEqual(late, 7)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)

        start = Date()
        let failed: Int? = await ParakeetModel.wait(within: 30, while: { false }) { nil }   // the load failed
        XCTAssertNil(failed)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        XCTAssertEqual(ParakeetModel.loadWait, 30)

        do {   // no load running and none loaded: at once
            _ = try await ParakeetModel(phase: .failed("no")).transcribe([Float](repeating: 0, count: 32_000))
            XCTFail("transcribed without a model")
        } catch {
            XCTAssertEqual(error as? ParakeetModel.ModelError, .notReady)
        }
    }

    /// Let go after the last dictation's `idleDelay`; the next dictation cancels that.
    func testIdleReleaseAfterTheLastDictation() async throws {
        let model = ParakeetModel(phase: .ready)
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
        let model = ParakeetModel(phase: .ready)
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
