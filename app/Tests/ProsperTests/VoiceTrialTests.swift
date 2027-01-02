import CryptoKit
import SwiftUI
import XCTest
@testable import Prosper

/// #3696: the Bulgarian voice's files, its engine, and the trial page. No network, no sound, no mic. What needs the
/// voice's own files reads them from VOICE_FILES, and the Mac's results from VOICE_GOLDEN (TEST_RUNNER_…), else it's skipped.
@MainActor
final class VoiceTrialTests: XCTestCase {
    /// Hugging Face, as the test says: what a file's address answers.
    private final class Server: URLProtocol {
        enum Answer { case whole(Data), cut(Data), status(Int), half(Data) }
        static let lock = NSLock()
        static var answers: [String: Answer] = [:]
        static var asked: [String] = []

        override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "huggingface.co" }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            let url = request.url!
            let answer = Self.lock.withLock { Self.asked.append(url.absoluteString); return Self.answers[url.lastPathComponent] }
            func reply(_ code: Int, _ data: Data) {
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
            }
            switch answer {
            case .whole(let data): reply(200, data); client?.urlProtocolDidFinishLoading(self)
            case .cut(let data): reply(200, data.prefix(data.count / 2)); client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            case .half(let data): reply(200, data.prefix(data.count / 2))   // and no more
            case .status(let code): reply(code, Data("no".utf8)); client?.urlProtocolDidFinishLoading(self)
            case nil: client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            }
        }
    }

    private var root: URL!
    private var folder: URL { root.appendingPathComponent("Voices/v") }
    private let bodies = ["a.onnx": Data("first file".utf8), "b.onnx": Data("the second".utf8), "c.onnx": Data("third, longer".utf8)]

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceTrialTests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        Server.lock.withLock { Server.asked = []; Server.answers = bodies.mapValues { .whole($0) } }
        URLProtocol.registerClass(Server.self)
    }

    override func tearDown() {
        URLProtocol.unregisterClass(Server.self)
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func files() -> VoiceFiles {
        VoiceFiles(directory: folder, files: bodies.keys.sorted().map { name in
            SpeechModel.File(path: name, size: Int64(bodies[name]!.count),
                             sha256: SHA256.hash(data: bodies[name]!).map { String(format: "%02x", $0) }.joined())
        })
    }

    private var onDisk: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
    private var asked: [String] { Server.lock.withLock { Server.asked.map { URL(string: $0)!.lastPathComponent } } }
    private func answer(_ name: String, _ a: Server.Answer) { Server.lock.withLock { Server.answers[name] = a } }

    private func until(_ what: String, _ ok: () -> Bool) async throws {
        for _ in 0..<500 where !ok() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ok(), what)
    }

    private func settled(_ f: VoiceFiles) async throws {
        try await until("the download ended") { if case .downloading = f.phase { false } else { true } }
    }

    // MARK: The files

    func testTheFilesArePinned() {
        let all = [VoiceFiles.text, VoiceFiles.sound, VoiceFiles.stress]
        XCTAssertEqual(VoiceFiles.shared.files, all)
        XCTAssertEqual(VoiceFiles.shared.totalBytes, 51_869_863)
        XCTAssertTrue(all.allSatisfy { $0.sha256.count == 64 && $0.sha256.allSatisfy(\.isHexDigit) })
        XCTAssertEqual(VoiceFiles.url(for: VoiceFiles.text).absoluteString,
                       "https://huggingface.co/monydochev/bgmtts3-fast/resolve/110bc7aeb8f8384626adff835c7534cd0ba4c18b/text.q8.onnx")
        XCTAssertTrue(VoiceFiles.shared.directory.path.contains("/Library/Application Support/Voices/"))
    }

    func testNothingIsFetchedBeforeTheTap() async throws {
        let f = files()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: NavigationStack { VoiceTrialView(files: f) })
        window.isHidden = false
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(asked, [], "the page alone fetches nothing")
        XCTAssertEqual(f.phase, .absent)
        XCTAssertEqual(onDisk, [])

        f.download()
        try await settled(f)
        XCTAssertEqual(f.phase, .ready)
        XCTAssertEqual(asked, ["a.onnx", "b.onnx", "c.onnx"])
        XCTAssertEqual(onDisk, ["a.onnx", "b.onnx", "c.onnx"])
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("c.onnx")), bodies["c.onnx"])
        XCTAssertEqual(try URL(fileURLWithPath: folder.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true, "out of backups")
        XCTAssertEqual(files().phase, .ready, "still there at the next start")
        window.isHidden = true
    }

    func testAWrongChecksumIsRefusedAndTheNextTapGoesOn() async throws {
        let f = files()
        answer("b.onnx", .whole(Data("the sEcond".utf8)))   // the right size
        f.download()
        try await settled(f)
        XCTAssertEqual(f.phase, .failed("b.onnx didn't match its checksum."))
        XCTAssertEqual(onDisk, ["a.onnx"], "the wrong file is gone")
        XCTAssertEqual(files().phase, .absent)

        answer("b.onnx", .whole(bodies["b.onnx"]!))
        f.download()
        try await settled(f)
        XCTAssertEqual(f.phase, .ready)
        XCTAssertEqual(asked, ["a.onnx", "b.onnx", "b.onnx", "c.onnx"], "a checked file isn't fetched again")
    }

    func testABrokenDownloadLeavesNothingThatLooksWhole() async throws {
        for bad in [Server.Answer.cut(bodies["a.onnx"]!), .whole(bodies["a.onnx"]!.dropLast()), .status(503)] {
            let f = files()
            answer("a.onnx", bad)
            f.download()
            try await settled(f)
            guard case .failed = f.phase else { return XCTFail("\(bad): \(f.phase)") }
            XCTAssertEqual(onDisk, [], "\(bad)")
            XCTAssertEqual(files().phase, .absent, "\(bad)")
        }
        // Killed in the middle: a part under its hidden name.
        try Data("first".utf8).write(to: folder.appendingPathComponent(".a.onnx.partial"))
        XCTAssertEqual(files().phase, .absent)
        answer("a.onnx", .whole(bodies["a.onnx"]!))
        let f = files()
        f.download()
        try await settled(f)
        XCTAssertEqual(onDisk, ["a.onnx", "b.onnx", "c.onnx"], "the part is gone")
    }

    func testCancelThenAgain() async throws {
        let f = files()
        answer("b.onnx", .half(bodies["b.onnx"]!))
        f.download()
        f.download()   // a second tap
        try await until("the second file is on its way") { asked.contains("b.onnx") }
        f.cancelDownload()
        try await settled(f)
        XCTAssertEqual(f.phase, .absent, "no error: it was asked for")
        XCTAssertEqual(onDisk, ["a.onnx"])
        answer("b.onnx", .whole(bodies["b.onnx"]!))
        f.download()
        try await settled(f)
        XCTAssertEqual(f.phase, .ready)
        XCTAssertEqual(asked, ["a.onnx", "b.onnx", "b.onnx", "c.onnx"])
    }

    func testDeleteRemovesAll() async throws {
        let f = files()
        await f.delete()
        XCTAssertEqual(f.phase, .absent, "nothing there: no error")
        f.download()
        try await settled(f)
        await f.delete()
        XCTAssertEqual(f.phase, .absent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))

        answer("c.onnx", .half(bodies["c.onnx"]!))
        f.download()
        try await until("the last file is on its way") { asked.last == "c.onnx" && onDisk.contains("b.onnx") }
        let deleted = Task { await f.delete() }
        await Task.yield()
        f.download()   // a tap meanwhile does nothing
        await deleted.value
        XCTAssertEqual(f.phase, .absent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "a download under way puts nothing back")
        answer("c.onnx", .whole(bodies["c.onnx"]!))
        f.download()
        try await settled(f)
        XCTAssertEqual(f.phase, .ready, "Delete waited for the download to end, so the next can start")
    }

    // MARK: The engine

    func testSoundsToNumbers() {
        XCTAssertEqual(VoiceEngine.ids("$a-b ᵻ'"), [0, 0, 43, 16, 44, 16, 177, 176])
        XCTAssertEqual(VoiceEngine.ids("aжb"), [0, 43, 44], "what the model doesn't know is left out")
        XCTAssertEqual(VoiceEngine.ids("ˈɛɡ"), [0, 156, 86, 92])
    }

    func testLengths() {
        let l = { (frames: Float) in log1p(frames) }
        XCTAssertEqual(VoiceEngine.durations([0, -1, l(3.4), 1, l(3.6), 1, l(9), 0, l(0.2), 1, 99, 1]), [1, 3, 4, 0, 1, 244],
                       "the first always sounds; off is 0; on is 1 at least; 5.5 is the most")
        let (index, position) = VoiceEngine.frames([1, 0, 2])
        XCTAssertEqual(index, [0, 2, 2])
        let want: [Float] = [0, 1, 0, log(2) / 4, 0, 1, 0, log(3) / 4, 0.5, 0.5, 1, log(3) / 4]
        for (a, b) in zip(position, want) { XCTAssertEqual(a, b, accuracy: 1e-6) }
        XCTAssertEqual(position.count, want.count)
    }

    func testTheEndFades() {
        var audio = [Float](repeating: 1, count: 1000)
        VoiceEngine.fadeOut(&audio)
        XCTAssertEqual(audio.last, 0)
        XCTAssertEqual(audio[1000 - 181], 0.5, accuracy: 0.001)
        XCTAssertEqual(audio[639], 1)
        XCTAssertLessThan(audio[640], 1, "15 ms")
        var short: [Float] = [1, 1]
        VoiceEngine.fadeOut(&short)
        XCTAssertEqual(short, [0.5, 0])
    }

    func testTheNoise() {
        let n = VoiceEngine.noise(100_000).map(Double.init)
        let mean = n.reduce(0, +) / 1e5, square = n.map { $0 * $0 }.reduce(0, +) / 1e5, fourth = n.map { pow($0, 4) }.reduce(0, +) / 1e5
        XCTAssertEqual(mean, 0, accuracy: 0.02)
        XCTAssertEqual(square, 1, accuracy: 0.02)
        XCTAssertEqual(fourth, 3, accuracy: 0.1, "Gaussian")
        XCTAssertEqual(VoiceEngine.noise(50), VoiceEngine.noise(50), "the same each time")
    }

    private func given(_ name: String) throws -> URL {
        guard let path = ProcessInfo.processInfo.environment[name] else { throw XCTSkip("no \(name)") }
        return URL(fileURLWithPath: path)
    }

    private func floats(_ url: URL) throws -> [Float] {
        try Data(contentsOf: url).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    /// All ten sentences against the model's own Python on the Mac, with its noise and with ours.
    func testAsTheMacMakesIt() throws {
        let directory = try given("VOICE_FILES"), golden = try given("VOICE_GOLDEN")
        struct Made: Decodable { let ipa: String, ids: [Int64], durations: [Int] }
        let made = try JSONDecoder().decode([Made].self, from: Data(contentsOf: golden.appendingPathComponent("golden.json")))
        XCTAssertEqual(made.map(\.ipa), VoiceTrial.sentences)
        let noise = try floats(golden.appendingPathComponent("noise.f32"))
        let engine = try VoiceEngine(directory)
        for (i, m) in made.enumerated() {
            XCTAssertEqual(VoiceEngine.ids(m.ipa), m.ids, "\(i)")
            let mac = try floats(golden.appendingPathComponent("\(i).f32"))
            for (name, got, least) in [("its noise", try engine.speak(m.ipa) { Array(noise.prefix($0)) }, 0.999), ("ours", try engine.speak(m.ipa), 0.98)] {
                XCTAssertEqual(got.durations, m.durations, "\(i) \(name)")
                XCTAssertEqual(got.audio.count, mac.count, "\(i) \(name)")
                let n = mac.count - VoiceEngine.fade
                var ab = 0.0, aa = 0.0, bb = 0.0, far: Float = 0
                for k in 0..<min(n, got.audio.count) {
                    let (a, b) = (Double(got.audio[k]), Double(mac[k]))
                    ab += a * b; aa += a * a; bb += b * b
                    far = max(far, abs(got.audio[k] - mac[k]))
                }
                let like = ab / (aa * bb).squareRoot()
                print("VOICE \(i) \(name): like \(like), farthest \(far)")
                XCTAssertGreaterThan(like, least, "\(i) \(name)")
                XCTAssertEqual(aa / bb, 1, accuracy: 0.05, "\(i) \(name): as loud")
                XCTAssertEqual(got.audio.last, 0)
            }
        }
    }

    /// The page's own way from files to figures, with no sound and no waiting.
    func testTheTrialWithTheRealVoice() async throws {
        let directory = try given("VOICE_FILES")
        let sound = Silent()
        let trial = VoiceTrial(directory: directory, dictation: dictation(), sound: sound, wait: { _ in })
        trial.measure()
        for _ in 0..<2400 where trial.running { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertNil(trial.problem)
        let f = try XCTUnwrap(trial.figures)
        XCTAssertEqual(f.rounds, VoiceTrial.rounds)
        XCTAssertEqual(f.speeds.count, 100)
        XCTAssertGreaterThan(try XCTUnwrap(f.load), 0)
        XCTAssertGreaterThan(try XCTUnwrap(f.memoryPeak), try XCTUnwrap(f.memoryBefore) + 50_000_000, "the voice is in memory")
        print("VOICE report\n\(trial.report)")
    }

    // MARK: The trial

    private final class Silent: VoiceTrialSound {
        var played: [Int] = [], starts = 0, stops = 0
        func start() throws { starts += 1 }
        func play(_ audio: [Float]) { played.append(audio.count) }
        func stop() { stops += 1 }
    }

    private func dictation(asking: Bool = false) -> DictationService {
        DictationService(store: nil, mic: Mic(ask: { if asking { try? await Task.sleep(for: .seconds(60)) }; return false },
                                              start: { _ in }, stop: {}, isRunning: { false }))
    }

    /// Time that moves only as the test says.
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var t = 100.0
        var now: Double { lock.withLock { t } }
        func pass(_ s: Double) { lock.withLock { t += s } }
    }

    func testTheFigures() async throws {
        let clock = Clock(), sound = Silent(), made = Clock()
        var waits: [Double] = []
        // 2 s of sound each, made in 0.5 s, but the third sentence of each round takes 3 s, the very first 1 s.
        let trial = VoiceTrial(directory: root, dictation: dictation(), sound: sound, now: { clock.now },
                               wait: { clock.pass($0); waits.append($0) }, memory: { UInt64(clock.now) * 1_048_576 },
                               heat: { clock.now > 150 ? .fair : .nominal }) {
            clock.pass(4)
            return { _ in
                let n = Int(made.now) - 100
                made.pass(1)
                clock.pass(n == 0 ? 1 : n % 10 == 2 ? 3 : 0.5)
                return [Float](repeating: 0, count: 48_000)
            }
        }
        XCTAssertNil(trial.figures)
        trial.measure()
        trial.measure()   // a second tap
        try await until("it ended") { !trial.running }
        XCTAssertNil(trial.problem)
        XCTAssertEqual(sound.starts, 10)
        XCTAssertEqual(sound.stops, 1)
        XCTAssertEqual(sound.played, Array(repeating: 48_000, count: 100))
        // Sentence 2 waits till 1 is over (1.5 s left); 3 is then made in 3 s while 2 plays 2 s: a gap of 1 s.
        XCTAssertEqual(waits[0], 1.5, accuracy: 0.001, "one sentence ahead")
        XCTAssertEqual(trial.figures?.gap ?? 0, 1, accuracy: 0.001)
        let rows = trial.figures?.rows.map { "\($0.title): \($0.value)" } ?? []
        XCTAssertEqual(rows.prefix(8), ["Rounds: 10 of 10", "Load: 4.00 s", "First Sound: 1.00 s", "First Sound, Slowest Later: 0.50 s",
                                        "Speed, Slowest: 0.7×", "Speed, Median: 4.0×", "Longest Gap: 1.00 s", "Memory Before: 100 MB"])
        XCTAssertEqual(rows.suffix(2), ["Heat Before: Normal", "Heat After: Fair"])
        XCTAssertEqual(Double(trial.figures?.memoryPeak ?? 0) / 1_048_576, clock.now, accuracy: 5, "the last sentence was made 3.5 s before the end")
        XCTAssertTrue(trial.report.hasSuffix(rows.joined(separator: "\n")))
        XCTAssertTrue(trial.report.hasPrefix("Device: "))
    }

    func testStopAndFailure() async throws {
        let sound = Silent()
        var mine = 0
        let trial = VoiceTrial(directory: root, dictation: dictation(), sound: sound, wait: { _ in mine += 1; try await Task.sleep(for: .seconds(60)) }) { { _ in [0, 0] } }
        trial.measure()
        try await until("it plays") { mine > 0 }
        trial.stop()
        try await until("it stopped") { !trial.running }
        XCTAssertNil(trial.problem, "no error: it was asked for")
        XCTAssertEqual(sound.stops, 1)
        XCTAssertEqual(trial.figures?.rounds, 0, "what it has stays on the page")

        // No files: says why, and can go again.
        let bare = VoiceTrial(directory: root, dictation: dictation(), sound: sound)
        bare.measure()
        try await until("it failed") { !bare.running }
        let why = try XCTUnwrap(bare.problem)
        XCTAssertTrue(why.contains("text.q8.onnx"), why)
        XCTAssertFalse(why.contains(root.path), "the file's name is enough: \(why)")
        XCTAssertEqual(sound.starts, 1, "no sound taken for it")
    }

    /// It would take the audio session from the mic.
    func testTheMicGoesFirst() async throws {
        let sound = Silent(), busy = dictation(asking: true)
        let trial = VoiceTrial(directory: root, dictation: busy, sound: sound, wait: { _ in try await Task.sleep(for: .seconds(60)) }) { { _ in [0, 0] } }
        trial.measure()
        try await until("it plays") { !sound.played.isEmpty }
        busy.start(UUID())
        try await until("a dictation stops it") { !trial.running }
        XCTAssertEqual(sound.stops, 1)
        XCTAssertTrue(busy.micLive)
        trial.measure()
        XCTAssertFalse(trial.running)
        XCTAssertEqual(trial.problem, "The mic is on. Stop it, then try again.")
        XCTAssertEqual(sound.starts, 1)
        busy.stop()
    }
}
