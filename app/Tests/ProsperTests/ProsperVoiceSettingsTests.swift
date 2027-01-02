import CryptoKit
import SwiftUI
import XCTest
@testable import Prosper

/// #3699: Prosper's own Bulgarian voice in Settings. Made-up files, server, engine and player: no network, nothing is heard.
@MainActor
final class ProsperVoiceSettingsTests: XCTestCase {
    /// Hugging Face, as the test says. A held file gives its first half, and the rest once let go.
    private final class Server: URLProtocol {
        enum Answer { case whole, held, cut, status(Int) }
        static let lock = NSLock()
        static var answers: [String: Answer] = [:]
        static var asked: [String] = []
        private var isOver = false

        override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "huggingface.co" }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() { Self.lock.withLock { isOver = true } }
        override func startLoading() {
            let url = request.url!, name = url.lastPathComponent, body = ProsperVoiceSettingsTests.bodies[name]!
            let answer = Self.lock.withLock { Self.asked.append(name); return Self.answers[name] ?? .whole }
            var code = 200
            if case .status(let c) = answer { code = c }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            let half = body.count / 2
            switch answer {
            case .whole: client?.urlProtocol(self, didLoad: body); client?.urlProtocolDidFinishLoading(self)
            case .status: client?.urlProtocolDidFinishLoading(self)
            case .cut: client?.urlProtocol(self, didLoad: body.prefix(half)); client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            case .held: client?.urlProtocol(self, didLoad: body.prefix(half)); wait(name, Data(body.suffix(from: half)))
            }
        }
        private func wait(_ name: String, _ rest: Data) {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.01) { [self] in
                let (over, held) = Self.lock.withLock { () -> (Bool, Bool) in
                    if case .held = Self.answers[name] { return (isOver, true) }
                    return (isOver, false)
                }
                if over { return }
                if held { return wait(name, rest) }
                client?.urlProtocol(self, didLoad: rest)
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    /// Together as big as the real ones.
    nonisolated fileprivate static let bodies = ["a.onnx": Data("first file".utf8), "b.onnx": Data(count: 51_869_853)]
    private static let list = bodies.keys.sorted().map { name in
        SpeechModel.File(path: name, size: Int64(bodies[name]!.count), sha256: SHA256.hash(data: bodies[name]!).map { String(format: "%02x", $0) }.joined())
    }

    /// Our voice's parts, as the test says.
    private final class Engine: @unchecked Sendable {
        final class Token: Sendable {}
        private let lock = NSLock()
        private var _asked: [String] = [], _opens = 0, _broken = false, _held = false
        private weak var token: Token?
        var asked: [String] { lock.withLock { _asked } }
        var opens: Int { lock.withLock { _opens } }
        var isLoaded: Bool { lock.withLock { token != nil } }
        var broken: Bool { get { lock.withLock { _broken } } set { lock.withLock { _broken = newValue } } }
        var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }

        func open() async throws -> BulgarianSpeech {
            lock.withLock { _opens += 1 }
            while held { try await Task.sleep(for: .milliseconds(5)) }
            if broken { throw CocoaError(.fileReadCorruptFile) }
            let token = Token()
            lock.withLock { self.token = token }
            return BulgarianSpeech(sentences: { _ = token; return [.init(text: $0, sounds: "a")] }, make: { [self] _, speed in
                _ = token
                lock.withLock { _asked.append("\(speed)") }
                return VoicePiece(samples: [0.1, 0.1])
            })
        }
    }

    private final class Player: VoicePlayer {
        var begun = 0, moved = 0, isOver = true, plays = 0, stops = 0
        func play(_ piece: VoicePiece) throws { begun = 1; moved = 1; isOver = false; plays += 1 }
        func endAtWord() -> Bool { false }
        func stop() { if !isOver { stops += 1 }; begun = 0; moved = 0; isOver = true }
    }

    /// The real page over the made-up defaults, as Settings opens it.
    private struct Page: View {
        @AppStorage private var choice: String
        let page: (Binding<String>) -> VoicePicker
        init(_ store: UserDefaults, _ page: @escaping (Binding<String>) -> VoicePicker) {
            _choice = AppStorage(wrappedValue: "", VoiceChoice.key(.bulgarian), store: store)
            self.page = page
        }
        var body: some View { NavigationStack { page($choice) } }
    }

    private static let daria = PhoneVoice(id: "daria", name: "Daria", code: "bg-BG", gender: "Female")
    private let defaults = UserDefaults(suiteName: "prosper-voice-settings-tests")!
    private let engine = Engine(), player = Player(), session = VoiceModeRig.Sound(), appleSound = VoiceModeRig.Sound()
    private var root: URL!
    private var folder: URL { root.appendingPathComponent("v") }
    private var windows: [UIWindow] = []
    private var automation: (@convention(c) (Bool) -> Void)?

    override func setUp() async throws {
        defaults.removePersistentDomain(forName: "prosper-voice-settings-tests")
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ProsperVoiceSettingsTests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        Server.lock.withLock { Server.asked = []; Server.answers = [:] }
        URLProtocol.registerClass(Server.self)
        // SwiftUI builds its accessibility nodes only for an assistive client.
        let sym = try XCTUnwrap(dlsym(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW), "_AXSSetAutomationEnabled"))
        automation = unsafeBitCast(sym, to: (@convention(c) (Bool) -> Void).self)
        automation?(true)
    }

    override func tearDown() async throws {
        automation?(false)
        for w in windows { w.rootViewController?.dismiss(animated: false); w.isHidden = true; w.rootViewController = nil }
        windows = []
        URLProtocol.unregisterClass(Server.self)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: "prosper-voice-settings-tests")
    }

    // MARK: Helpers

    private func answer(_ name: String, _ a: Server.Answer) { Server.lock.withLock { Server.answers[name] = a } }
    private var asked: [String] { Server.lock.withLock { Server.asked } }
    private var pick: String { get { defaults.string(forKey: VoiceChoice.key(.bulgarian)) ?? "" } set { defaults.set(newValue, forKey: VoiceChoice.key(.bulgarian)) } }

    /// Sparse: the right sizes, which is all that is asked at a start.
    private func putFiles() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in Self.list {
            let url = folder.appendingPathComponent(file.path)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(file.size))
            try handle.close()
        }
    }

    private func files() -> VoiceFiles { VoiceFiles(directory: folder, files: Self.list) }
    private func isThere() -> Bool { SpeechModel.isDownloaded(in: folder, files: Self.list) }
    private func quiet() -> DictationService { DictationService(store: nil, mic: Mic(ask: { false }, start: { _ in }, stop: {}, isRunning: { false })) }

    private func own(_ dictation: DictationService? = nil) -> ProsperSample {
        ProsperSample(dictation: dictation ?? quiet(), session: session) { [unowned self] apple in
            ProsperVoice(apple: apple, player: player, defaults: defaults, center: NotificationCenter(), onPhone: { [unowned self] in isThere() },
                         freeMemory: { 0 }, open: { [engine] in try await engine.open() })
        }
    }

    private func voices() async throws -> VoiceList {
        let list = VoiceList(center: NotificationCenter()) { .init(voices: [Self.daria], automatic: [.bulgarian: Self.daria]) }
        try await until("the voices are read") { list.found != nil }
        return list
    }

    @discardableResult
    private func open(_ f: VoiceFiles, _ sample: ProsperSample? = nil, list: VoiceList? = nil, language: VoiceText.Language = .bulgarian,
                      text: UIContentSizeCategory = .large, style: UIUserInterfaceStyle = .light) async throws -> UIWindow {
        let list = if let list { list } else { try await voices() }
        let sample = sample ?? own(), apple = VoiceSample(speaker: VoiceSpeaker(sound: appleSound), dictation: quiet()), quiet = quiet()
        return try await show(AnyView(Page(defaults) {
            VoicePicker(title: "Bulgarian Voice", language: language, choice: $0, list: list, sample: apple, dictation: quiet, files: f, ownSample: sample)
        }), text: text, style: style)
    }

    private func show(_ view: AnyView, text: UIContentSizeCategory = .large, style: UIUserInterfaceStyle = .light) async throws -> UIWindow {
        let w = UIWindow(windowScene: UIApplication.shared.connectedScenes.first as! UIWindowScene)
        w.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        w.traitOverrides.preferredContentSizeCategory = text
        w.overrideUserInterfaceStyle = style
        w.rootViewController = UIHostingController(rootView: view)
        w.makeKeyAndVisible()
        windows.append(w)
        try await Task.sleep(for: .milliseconds(300))
        return w
    }

    private func until(_ what: String, line: UInt = #line, _ ok: () -> Bool) async throws {
        for _ in 0..<500 where !ok() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ok(), what, line: line)
    }

    private func elements(_ o: NSObject, _ depth: Int = 0) -> [NSObject] {
        if let v = o as? UIView, v.isHidden { return [] }
        if o.isAccessibilityElement { return [o] }
        guard depth < 60 else { return [] }
        var kids = (o.accessibilityElements as? [NSObject]) ?? []
        let n = o.accessibilityElementCount()
        if n > 0, n != NSNotFound { kids += (0..<n).compactMap { o.accessibilityElement(at: $0) as? NSObject } }
        if let v = o as? UIView { kids += v.subviews }
        return kids.flatMap { elements($0, depth + 1) }
    }

    private func find(_ w: UIWindow, _ start: String) -> NSObject? { elements(w).first { $0.accessibilityLabel?.hasPrefix(start) == true } }
    private func has(_ w: UIWindow, _ text: String) -> Bool { elements(w).contains { $0.accessibilityLabel?.contains(text) == true } }
    private func tap(_ w: UIWindow, _ start: String, line: UInt = #line) throws {
        _ = try XCTUnwrap(find(w, start), "\(start) in \(elements(w).map { $0.accessibilityLabel ?? "-" })", line: line).accessibilityActivate()
    }
    private func isPicked(_ w: UIWindow, _ start: String) -> Bool { find(w, start)?.accessibilityTraits.contains(.selected) == true }

    private func alert(_ w: UIWindow) -> UIAlertController? {
        var c = w.rootViewController
        while let next = c?.presentedViewController { c = next }
        return c as? UIAlertController
    }

    private func press(_ alert: UIAlertController, _ title: String) async throws {
        try await Task.sleep(for: .milliseconds(600))   // it takes no tap while it comes in
        let action = try XCTUnwrap(alert.actions.first { $0.title == title }), dismiss = NSSelectorFromString("_dismissWithAction:")
        XCTAssertTrue(alert.responds(to: dismiss), "what a tap on its button calls")
        alert.perform(dismiss, with: action)
        try await until("\(title) closes it") { alert.presentingViewController == nil }
    }

    private static let offer = "Download Prosper voice, 52 megabytes", voice = "Prosper, Made on this device", delete = "Delete Prosper Voice"

    // MARK: The download

    func testNothingIsFetchedBeforeTheTapAndAGoodDownloadPicksProsper() async throws {
        pick = "daria"
        answer("b.onnx", .held)
        let f = files(), w = try await open(f)
        XCTAssertNotNil(find(w, Self.offer))
        XCTAssertTrue(has(w, "52 MB"))
        XCTAssertNotNil(find(w, "Automatic"))
        XCTAssertTrue(isPicked(w, "Daria"))
        XCTAssertNil(find(w, Self.delete))
        XCTAssertEqual(asked, [], "the page alone fetches nothing")

        try tap(w, Self.offer)
        try await until("half of it") { find(w, "Downloading Prosper voice")?.accessibilityValue == "50 percent" }
        XCTAssertNotNil(find(w, "Cancel Download"))
        XCTAssertNil(find(w, Self.offer))
        XCTAssertNil(find(w, Self.delete))
        XCTAssertEqual(pick, "daria", "not before it ends")

        answer("b.onnx", .whole)
        try await until("there") { find(w, Self.voice) != nil }
        XCTAssertEqual(pick, "", "Prosper is the voice in use")
        XCTAssertTrue(isPicked(w, Self.voice))
        XCTAssertFalse(isPicked(w, "Daria"))
        XCTAssertNil(find(w, "Automatic"), "Prosper stands for it")
        XCTAssertNil(find(w, "Cancel Download"))
        XCTAssertNotNil(find(w, Self.delete))
        XCTAssertEqual(player.plays + appleSound.said.count, 0, "no sample without a tap")
    }

    func testCancelKeepsThePick() async throws {
        pick = "daria"
        answer("b.onnx", .held)
        let f = files(), w = try await open(f)
        try tap(w, Self.offer)
        try await until("on its way") { asked == ["a.onnx", "b.onnx"] && find(w, "Cancel Download") != nil }
        f.look()
        guard case .downloading = f.phase else { return XCTFail("a look leaves a download alone: \(f.phase)") }
        try tap(w, "Cancel Download")
        try await until("offered again") { find(w, Self.offer) != nil }
        XCTAssertEqual(f.phase, .absent)
        XCTAssertEqual(pick, "daria")
        XCTAssertNil(find(w, Self.delete))
    }

    /// The tap comes when the last file is in, before the voice is.
    func testACancelAtTheVeryEndKeepsThePickAndDeletesNothing() async throws {
        pick = "daria"
        let f = files(), w = try await open(f)
        let sub = f.$phase.sink { [weak f] in if $0 == .downloading(1) { f?.cancelDownload() } }
        try tap(w, Self.offer)
        try await until("there") { f.phase == .ready }
        sub.cancel()
        XCTAssertEqual(pick, "daria")
        XCTAssertTrue(isThere())
    }

    func testAFailureSaysWhyAndTriesAgain() async throws {
        pick = "daria"
        answer("b.onnx", .cut)
        let f = files(), w = try await open(f)
        try tap(w, Self.offer)
        try await until("failed") { find(w, "Try Again") != nil }
        guard case .failed(let why) = f.phase else { return XCTFail("\(f.phase)") }
        XCTAssertTrue(has(w, why), why)
        XCTAssertEqual(find(w, "Try Again")?.accessibilityLabel, "Try Again, download Prosper voice, 52 megabytes")
        XCTAssertEqual(pick, "daria")
        f.look()
        XCTAssertEqual(f.phase, .failed(why), "the word stays")
        answer("b.onnx", .whole)
        try tap(w, "Try Again")
        try await until("there") { find(w, Self.voice) != nil }
        XCTAssertEqual(asked, ["a.onnx", "b.onnx", "b.onnx"])
        XCTAssertEqual(pick, "")
    }

    func testThePageMayBeLeftMeanwhile() async throws {
        pick = "daria"
        answer("b.onnx", .held)
        let f = files()
        let w = try await open(f)
        try tap(w, Self.offer)
        try await until("on its way") { asked.contains("b.onnx") }
        w.rootViewController = UIViewController()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(pick, "daria")
        answer("b.onnx", .whole)
        try await until("there") { f.phase == .ready }
        XCTAssertEqual(pick, "")
    }

    /// What a finger on Cancel finds when the download ends under it.
    func testWhereCancelWasIsNoButton() async throws {
        let unread = VoiceList(center: NotificationCenter()) { Thread.sleep(forTimeInterval: 20); return .init() }
        let read = try await voices()
        for (name, list, text) in [("read", read, UIContentSizeCategory.large), ("small", read, .extraSmall), ("not read yet", unread, .large),
                                   ("largest", read, .accessibilityExtraExtraExtraLarge)] {
            try? FileManager.default.removeItem(at: folder)
            answer("b.onnx", .held)
            let f = files(), w = try await open(f, list: list, text: text)
            f.download()
            try await until("\(name): loading") { find(w, "Cancel Download") != nil }
            try await Task.sleep(for: .milliseconds(500))   // the rows have settled
            let cancel = try XCTUnwrap(find(w, "Cancel Download")).accessibilityFrame
            XCTAssertGreaterThan(cancel.height, 10, name)
            answer("b.onnx", .whole)
            try await until("\(name): there") { find(w, Self.voice) != nil }
            try await Task.sleep(for: .milliseconds(500))
            let under = elements(w).filter { $0.accessibilityTraits.contains(.button) && $0.accessibilityFrame.contains(CGPoint(x: cancel.midX, y: cancel.midY)) }
            XCTAssertEqual(under.map { $0.accessibilityLabel ?? "-" }, [], name)
            if let delete = find(w, Self.delete) {   // at the largest size it is further down the page
                XCTAssertGreaterThan(delete.accessibilityFrame.minY - cancel.maxY, 44, "\(name): a row away at least")
            } else {
                XCTAssertEqual(name, "largest")
            }
            w.isHidden = true
        }
    }

    // MARK: Delete

    func testDeleteAsksFirst() async throws {
        try putFiles()
        let f = files(), w = try await open(f)
        XCTAssertTrue(isPicked(w, Self.voice))
        try tap(w, Self.delete)
        try await until("asked") { alert(w) != nil }
        let first = try XCTUnwrap(alert(w))
        XCTAssertEqual(first.title, "Delete the Prosper voice?")
        XCTAssertEqual(first.message, "This frees 52 MB. Apple's voice reads Bulgarian answers from then on.")
        try await press(first, "Cancel")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(isThere(), "Cancel deletes nothing")
        XCTAssertEqual(f.phase, .ready)

        try tap(w, Self.delete)
        try await until("asked again") { alert(w) != nil }
        XCTAssertTrue(isThere(), "nothing goes before the answer")
        try await press(try XCTUnwrap(alert(w)), "Delete")
        try await until("gone") { find(w, Self.offer) != nil }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertTrue(isPicked(w, "Automatic"))
        XCTAssertNil(find(w, Self.delete))
    }

    func testAVoiceThatCannotBeDeletedStaysInUseAndSaysWhy() async throws {
        try putFiles()
        let f = files()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        let why = await f.deleteOrSay()
        XCTAssertNotNil(why)
        XCTAssertEqual(f.phase, .ready)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        let then = await f.deleteOrSay()
        XCTAssertNil(then)
        XCTAssertEqual(f.phase, .absent)
    }

    func testFilesGoneBehindOurBack() async throws {
        try putFiles()
        let f = files(), w = try await open(f)
        XCTAssertNotNil(find(w, Self.voice))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("a.onnx"))
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await until("seen when Prosper is back in front") { find(w, Self.offer) != nil && find(w, "Automatic") != nil }

        try putFiles()
        let late = files()
        try FileManager.default.removeItem(at: folder)
        let other = try await open(late)
        try await until("seen when the page opens") { find(other, Self.offer) != nil }
        XCTAssertEqual(late.phase, .absent)
    }

    // MARK: The sample

    func testTheSampleIsMadeByProsperAtTheSpeedSet() async throws {
        try putFiles()
        pick = "daria"
        defaults.set("faster", forKey: VoiceChoice.speedKey)
        let sample = own(), w = try await open(files(), sample)
        XCTAssertEqual(engine.opens, 0, "the page alone loads nothing")
        engine.held = true
        try tap(w, Self.voice)
        XCTAssertEqual(pick, "", "the tap clears the Apple pick")
        try await until("loading shows") { engine.opens == 1 && has(w, "Getting the sample ready") }
        engine.held = false
        try await until("it plays") { player.plays == 1 }
        XCTAssertEqual(engine.asked, ["1.2"])
        XCTAssertEqual(sample.state, .idle)
        player.isOver = true
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(sample.state, .idle, "said to its end: no error")

        defaults.set("slower", forKey: VoiceChoice.speedKey)
        try tap(w, Self.voice)
        try await until("again") { player.plays == 2 }
        XCTAssertEqual(engine.asked, ["1.2", "0.85"])
        XCTAssertEqual(engine.opens, 1, "still loaded")
        try tap(w, "Daria")
        XCTAssertEqual(player.stops, 1, "ours ends before Apple's begins")
        XCTAssertEqual(appleSound.said.count, 1)
        try tap(w, Self.voice)
        XCTAssertFalse(appleSound.talks, "and the other way")
        XCTAssertEqual(session.said, [], "never Apple's voice")
    }

    func testLeavingThePageStopsTheSampleAndGivesTheMemoryBack() async throws {
        try putFiles()
        let sample = own(), w = try await open(files(), sample)
        var log: [String] = []
        session.note = { log.append($0) }
        try tap(w, Self.voice)
        try await until("it plays") { player.plays == 1 }
        XCTAssertTrue(engine.isLoaded)
        w.rootViewController = UIViewController()
        try await until("stopped") { player.stops == 1 }
        try await until("let go") { !engine.isLoaded }
        XCTAssertEqual(log, ["sound on", "sound off"])

        engine.held = true   // left while it loads
        sample.say()
        try await until("loading") { engine.opens == 2 }
        sample.letGo()
        XCTAssertEqual(sample.state, .idle)
        engine.held = false
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(engine.isLoaded)
        XCTAssertEqual(player.plays, 1)
    }

    func testASampleThatFailsSaysSoInTheRow() async throws {
        try putFiles()
        engine.broken = true
        let sample = own(), w = try await open(files(), sample)
        try tap(w, Self.voice)
        try await until("says so") { has(w, "The sample couldn't be made. Tap Prosper to try again.") }
        XCTAssertEqual(session.said + appleSound.said, [], "never Apple's voice")
        engine.broken = false
        try tap(w, Self.voice)
        try await until("the next tap tries again") { player.plays == 1 }
        XCTAssertFalse(has(w, "couldn't be made"))
        player.isOver = true
        try await Task.sleep(for: .milliseconds(200))

        try FileManager.default.removeItem(at: folder)
        try tap(w, Self.voice)
        try await until("the files are gone") { has(w, "The voice's files are no longer on this device. Download them again.") && find(w, Self.offer) != nil }
        try tap(w, Self.offer)
        try await until("there again") { find(w, Self.voice) != nil }
        XCTAssertFalse(has(w, "no longer on this device") || has(w, "couldn't be made"), "the old error is gone")
    }

    func testFilesDeletedWhileTheSampleLoads() async throws {
        try putFiles()
        engine.held = true
        let sample = own()
        sample.say()
        try await until("loading") { engine.opens == 1 }
        XCTAssertEqual(sample.state, .making)
        try FileManager.default.removeItem(at: folder)
        engine.held = false
        try await until("says so") { sample.state == .failed }
        XCTAssertEqual(player.plays, 0)
    }

    func testACallIsNoFaultAndNoSampleWhileTheMicIsOn() async throws {
        try putFiles()
        let sample = own()
        sample.say()
        try await until("it plays") { player.plays == 1 }
        session.onInterrupted?()
        XCTAssertEqual(sample.state, .idle)
        XCTAssertEqual(player.stops, 1)
        sample.say()
        sample.say()   // a second tap at once
        XCTAssertEqual(sample.state, .making)
        try await until("once more") { player.plays == 2 }

        let busy = DictationService(store: nil, mic: Mic(ask: { try? await Task.sleep(nanoseconds: 60_000_000_000); return false }, start: { _ in }, stop: {}, isRunning: { false }))
        let other = own(busy)
        busy.start(UUID())
        defer { busy.stop() }
        other.say()
        XCTAssertEqual(other.state, .idle)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(player.plays, 2)
    }

    func testALoadingOfFourSecondsIsNoFailure() async throws {
        try putFiles()
        engine.held = true
        let sample = own()
        sample.say()
        try await Task.sleep(for: .seconds(4))   // an answer would be given to Apple's voice after 3
        XCTAssertEqual(sample.state, .making)
        engine.held = false
        try await until("it plays") { player.plays == 1 }
        sample.stop()
    }

    func testADictationStopsTheSample() async throws {
        try putFiles()
        let busy = DictationService(store: nil, mic: Mic(ask: { try? await Task.sleep(nanoseconds: 60_000_000_000); return false }, start: { _ in }, stop: {}, isRunning: { false }))
        let sample = own(busy)
        sample.say()
        try await until("it plays") { player.plays == 1 }
        busy.start(UUID())
        defer { busy.stop() }
        XCTAssertEqual(player.stops, 1)
    }

    // MARK: The rest

    func testTheSettingsRowNamesTheVoiceInUse() async throws {
        let f = files(), list = try await voices()
        let w = try await show(AnyView(NavigationStack { Form { VoiceModeSettings(store: defaults, list: list, files: f) } }))
        func says(_ name: String) -> Bool {
            elements(w).contains { ($0.accessibilityLabel ?? "").hasPrefix("Bulgarian Voice") && "\($0.accessibilityLabel ?? "") \($0.accessibilityValue ?? "")".contains(name) }
        }
        try await until("Automatic") { says("Automatic") }
        try putFiles()
        f.look()
        try await until("Prosper") { says("Prosper") }
        XCTAssertFalse(elements(w).contains { ($0.accessibilityLabel ?? "").hasPrefix("English Voice") && "\($0.accessibilityLabel ?? "") \($0.accessibilityValue ?? "")".contains("Prosper") })
        pick = "daria"
        try await until("Apple's") { says("Daria") }
        pick = "gone"
        try await until("one that is gone counts as none") { says("Prosper") }
    }

    func testTheEnglishPageHasNoProsper() async throws {
        try putFiles()
        let w = try await open(files(), language: .english)
        XCTAssertNotNil(find(w, "Automatic"))
        XCTAssertNil(find(w, "Prosper"))
        XCTAssertNil(find(w, Self.delete))
    }

    func testWhatVoiceOverIsTold() {
        let all: [(VoiceFiles.Phase, VoiceFiles.Phase, String?)] = [
            (.absent, .downloading(0), "Downloading Prosper voice"), (.downloading(0), .downloading(0.5), nil),
            (.downloading(1), .ready, "Prosper voice downloaded"), (.downloading(0.5), .absent, "Download cancelled"),
            (.downloading(0.5), .failed("No room."), "Prosper voice: No room."), (.ready, .absent, "Prosper voice deleted"), (.absent, .ready, nil)]
        for (old, new, want) in all { XCTAssertEqual(VoiceFiles.news(old, new), want, "\(old) \(new)") }
    }

    func testTheCreditAndTheLicences() async throws {
        let w = try await open(files())
        XCTAssertTrue(has(w, "Voice: bgmtts3-fast by Mony Dochev, under CC BY 4.0, used unchanged."))
        XCTAssertTrue(has(w, "Downloads from Hugging Face over Wi-Fi or cellular data"), "#3785: where the files come from")
        XCTAssertNotNil(find(w, "Credits and Licenses"))
        XCTAssertTrue(VoiceLicences.texts.contains("Permission is hereby granted, free of charge"))
        XCTAssertTrue(VoiceLicences.texts.contains("Carnegie Mellon University"))
        XCTAssertEqual(VoiceFiles.shared.size, "52 MB", "the real files")
    }

    /// PNGs in the folder TEST_RUNNER_VOICE_SHOTS names, for a person to look at.
    func testShots() async throws {
        guard let dir = ProcessInfo.processInfo.environment["VOICE_SHOTS"] else { throw XCTSkip("no folder") }
        let list = try await voices()
        func shoot(_ w: UIWindow, _ name: String) async throws {
            try await Task.sleep(for: .milliseconds(700))
            let image = UIGraphicsImageRenderer(bounds: w.bounds).image { _ in w.drawHierarchy(in: w.bounds, afterScreenUpdates: true) }
            try image.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
        for (look, style, text) in [("light", UIUserInterfaceStyle.light, UIContentSizeCategory.large), ("dark", .dark, .large),
                                    ("largest", .light, .accessibilityExtraExtraExtraLarge)] {
            try? FileManager.default.removeItem(at: folder)
            pick = ""
            engine.broken = true
            answer("b.onnx", .cut)
            let f = files(), w = try await open(f, list: list, text: text, style: style)
            try await shoot(w, "1-absent-\(look)")
            f.download()
            try await until("failed") { if case .failed = f.phase { true } else { false } }
            try await shoot(w, "2-failed-\(look)")
            answer("b.onnx", .held)
            f.download()
            try await until("half") { if case .downloading(let d) = f.phase { d > 0.4 } else { false } }
            try await shoot(w, "3-loading-\(look)")
            answer("b.onnx", .whole)
            try await until("there") { f.phase == .ready }
            try await shoot(w, "4-there-\(look)")
            try tap(w, "Daria")
            try await shoot(w, "5-apple-picked-\(look)")
            engine.broken = false
            engine.held = true
            try tap(w, Self.voice)
            try await shoot(w, "6-sample-loads-\(look)")
            engine.broken = true
            engine.held = false
            try await shoot(w, "7-sample-failed-\(look)")
            if let scroll = Self.scroll(w) { scroll.setContentOffset(CGPoint(x: 0, y: max(0, scroll.contentSize.height - 700)), animated: false) }
            try await Task.sleep(for: .milliseconds(300))
            try tap(w, Self.delete)
            try await shoot(w, "8-delete-asks-\(look)")
            w.rootViewController?.dismiss(animated: false)
            w.isHidden = true
            try await shoot(try await show(AnyView(NavigationStack { VoiceLicences() }), text: text, style: style), "9-licences-\(look)")
            try await shoot(try await show(AnyView(NavigationStack { Form { VoiceModeSettings(store: defaults, list: list, files: f) } }), text: text, style: style), "10-settings-\(look)")
        }
    }

    private static func scroll(_ v: UIView) -> UIScrollView? { (v as? UICollectionView) ?? v.subviews.lazy.compactMap { scroll($0) }.first }
}
