@testable import Prosper
import SwiftUI
import XCTest

/// #3332: voice mode's card on the terminal and its button in the context bar.
@MainActor
final class VoiceCardTests: XCTestCase {
    private var windows: [UIWindow] = []
    private let hardware = TerminalKeyboard.hardwareKeyboardConnected
    override func setUp() async throws { TerminalKeyboard.hardwareKeyboardConnected = { false } }
    override func tearDown() async throws {
        TerminalKeyboard.hardwareKeyboardConnected = hardware
        windows.forEach { $0.isHidden = true }
        windows = []
    }

    private func terminal(_ r: VoiceModeRig, _ size: CGSize, transport: SpyTransport = SpyTransport(), pastesImages: Bool = true, handle: TermHandle? = nil) throws -> TerminalHostVC {
        let vc = TerminalHostVC(conn: SessionConnection(transport: transport, session: r.voice.session, pastesImages: pastesImages), handle: handle ?? TermHandle(voice: r.voice))
        let w = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        w.frame = CGRect(origin: .zero, size: size)
        if size.width > size.height { w.traitOverrides.verticalSizeClass = .compact }
        w.rootViewController = vc
        w.makeKeyAndVisible()
        windows.append(w)
        vc.view.frame = w.bounds
        vc.view.layoutIfNeeded()
        return vc
    }

    /// A PNG in the folder TEST_RUNNER_VOICE_SHOTS names, for a person to look at.
    private func shot(_ name: String, _ view: UIView, over keys: UIView? = nil) {
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
            if let keys { keys.drawHierarchy(in: keys.convert(keys.bounds, to: view), afterScreenUpdates: true) }   // another window
        }
        guard let dir = ProcessInfo.processInfo.environment["VOICE_SHOTS"] else { return }
        try? image.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
    }

    /// Everything on the card is inside it, nothing over another, and what is pressed is 44 pt.
    private func check(_ card: VoiceCard, _ name: String) {
        let shown = [card.languageButton, card.muteButton, card.helpButton, card.closeButton, card.actionButton, card.mic, card.scroll]
            .filter { v in !sequence(first: v as UIView, next: { $0.superview }).prefix { $0 !== card }.contains { $0.isHidden } }
        let frames = shown.map { $0.convert($0.bounds, to: card) }
        for (i, f) in frames.enumerated() {
            XCTAssertTrue(card.bounds.insetBy(dx: -0.5, dy: -0.5).contains(f), "\(name): \(i) \(f) in \(card.bounds)")
            if shown[i] !== card.scroll { XCTAssertGreaterThanOrEqual(min(f.width, f.height), 43.9, "\(name): \(i)") }
            for g in frames[(i + 1)...] { XCTAssertFalse(f.insetBy(dx: 0.5, dy: 0.5).intersects(g), "\(name): \(f) \(g)") }
        }
        XCTAssertGreaterThanOrEqual(card.scroll.bounds.width, 60, name)
        XCTAssertGreaterThanOrEqual(card.scroll.bounds.height, 16, name)
    }

    func testTheCardFitsAndTheTerminalKeepsItsSize() async throws {
        let palette = TerminalKeyboard.Style.palette
        defer { TerminalKeyboard.Style.palette = palette }
        let long = "look why the login test fails on the second run only, fix it, and tell me which of the two builds it came from before you push anything"
        for (name, size, text, theme) in [("portrait-dark", CGSize(width: 402, height: 700), UIContentSizeCategory.large, KeyboardSettings.Theme.dark),
                                          ("portrait-light", CGSize(width: 402, height: 700), .large, .light),
                                          ("narrow", CGSize(width: 320, height: 480), .large, .dark),
                                          ("largest-text", CGSize(width: 402, height: 700), .accessibilityExtraExtraExtraLarge, .dark),
                                          ("landscape-dark", CGSize(width: 874, height: 300), .large, .dark),
                                          ("landscape-light", CGSize(width: 874, height: 300), .large, .light),
                                          ("landscape-largest", CGSize(width: 874, height: 300), .accessibilityExtraExtraExtraLarge, .dark)] {
            TerminalKeyboard.Style.palette = .init(theme, accent: KeyboardSettings.current().accent)
            let r = VoiceModeRig(DchSession(name: "s", alias: "login tests", state: "working", agent: "claude"))
            let vc = try terminal(r, size)
            windows.last?.traitOverrides.preferredContentSizeCategory = text
            try await Task.sleep(nanoseconds: 300_000_000); vc.view.layoutIfNeeded()
            let grid = vc.terminalSize, barFrame = vc.view.subviews.first { $0 is ShortcutBar }?.frame
            XCTAssertNil(vc.voiceCard)
            r.voice.press()
            await r.settle()   // the hint first, then the words
            r.hear(long)
            await r.settle(); vc.view.layoutIfNeeded()
            let card = try XCTUnwrap(vc.voiceCard)
            let bar = try XCTUnwrap(vc.view.subviews.first { $0 is ShortcutBar })
            func look(_ state: String) {
                vc.view.layoutIfNeeded()
                XCTAssertEqual(card.frame.maxY, bar.frame.minY, accuracy: 0.5, "\(name): on the key bar")
                XCTAssertGreaterThanOrEqual(card.frame.minY, vc.view.safeAreaInsets.top - 0.5, name)
                XCTAssertEqual(card.traitCollection.preferredContentSizeCategory, text)
                check(card, "\(name) \(state)")
                shot("\(name)-\(state)", vc.view)
            }
            look("listening")
            XCTAssertEqual(card.statusLabel.text, "Listening…")
            XCTAssertFalse(card.hintLabel.isHidden)
            XCTAssertEqual(card.mic.accessibilityValue, "Listening")
            r.voice.release(); await r.end(long)
            XCTAssertTrue(card.spinner.isAnimating)
            await r.on(.title("Fix the flaky build"))
            await r.told(); look("delivered")
            r.voice.showsHint = false
            await r.on(.arrived(id: r.id), .reply(VoiceAnswer(text: "The test shares a port with the one before it. I gave each its own, and it passes ten times out of ten.", offset: 1)), .answered(id: r.id, offset: 1))
            r.voice.stopSpeaking(); await r.settle(); look("answer")
            XCTAssertEqual(card.actionButton.configuration?.title, "Play")
            await r.say("push it"); await r.told(.refused(.unreachable, stored: false)); await r.settle(); look("error")
            XCTAssertEqual(card.actionButton.configuration?.title, "Send Again")
            XCTAssertEqual("\(vc.terminalSize)", "\(grid)", "\(name): the terminal keeps its size")
            XCTAssertEqual(bar.frame, barFrame, name)
            card.closeButton.sendActions(for: .touchUpInside)
            XCTAssertNil(vc.voiceCard)
            XCTAssertFalse(r.voice.open)
            vc.view.layoutIfNeeded()
            XCTAssertEqual(bar.frame, barFrame, "\(name): after it too")
        }
    }

    /// The status over the answer goes when the turn ends: a long answer still opens at its first line, and one the
    /// person scrolled stays where they left it.
    func testALongAnswerKeepsItsPlaceWhenTheTurnEnds() async throws {
        let r = VoiceModeRig()
        let vc = try terminal(r, CGSize(width: 402, height: 700))
        let long = String(repeating: "The test shares a port with the one before it. ", count: 14)
        for (n, scrolled) in [CGFloat(0), 40].enumerated() {
            await r.say("why does it fail"); await r.told()
            r.voice.showsHint = false
            let at = 2 * n + 1, text = "\(n) " + long
            await r.on(.arrived(id: r.id), .reply(VoiceAnswer(text: text, offset: at)), .answered(id: r.id, offset: at))
            let card = try XCTUnwrap(vc.voiceCard)
            vc.view.layoutIfNeeded()
            XCTAssertEqual(card.statusLabel.text, "Still working…")
            XCTAssertEqual(card.scroll.contentOffset.y, card.answerLabel.frame.minY, accuracy: 0.5)
            XCTAssertGreaterThan(card.scroll.contentSize.height - card.scroll.bounds.height, card.answerLabel.frame.minY + 40, "long enough to scroll")
            card.scroll.contentOffset.y += scrolled
            let was = card.answerLabel.frame.minY
            await r.on(.ended(id: r.id, offset: at))
            vc.view.layoutIfNeeded()
            XCTAssertEqual(card.statusLabel.superview?.isHidden, true)
            XCTAssertLessThan(card.answerLabel.frame.minY, was - 10, "the row over it went")
            XCTAssertEqual(card.scroll.contentOffset.y, card.answerLabel.frame.minY + scrolled, accuracy: 0.5)
        }
    }

    /// The words that say why the button does nothing lie inside their pill, with room around them.
    func testTheReasonLiesInsideItsPill() async throws {
        let r = VoiceModeRig(ops: [.xray])
        let vc = try terminal(r, CGSize(width: 402, height: 700))
        r.voice.press()
        let text = try XCTUnwrap(r.voice.reason)
        for wait in [UInt64(0), 300_000_000] {
            try await Task.sleep(nanoseconds: wait)
            vc.view.layoutIfNeeded()
            let label = try XCTUnwrap(vc.view.subviews.flatMap(\.subviews).compactMap { $0 as? UILabel }.first { $0.text == text })
            let pill = try XCTUnwrap(label.superview)
            XCTAssertEqual(label.frame.minX, 12, accuracy: 0.5)
            XCTAssertEqual(pill.bounds.width - label.frame.maxX, 12, accuracy: 0.5)
            XCTAssertEqual(label.frame.minY, 8, accuracy: 0.5)
            XCTAssertEqual(pill.bounds.height - label.frame.maxY, 8, accuracy: 0.5)
            XCTAssertGreaterThanOrEqual(label.frame.width, label.intrinsicContentSize.width - 0.5, "whole")
        }
        shot("reason", vc.view)
        // At the largest text size it takes the lines it needs: its last word says what it is about.
        windows.last?.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(vc.traitCollection.preferredContentSizeCategory, .accessibilityExtraExtraExtraLarge)
        r.voice.release(); r.voice.press()
        try await Task.sleep(nanoseconds: 300_000_000)
        vc.view.layoutIfNeeded()
        let label = try XCTUnwrap(vc.view.subviews.flatMap(\.subviews).compactMap { $0 as? UILabel }.last { $0.text == text })
        let whole = label.textRect(forBounds: CGRect(x: 0, y: 0, width: label.bounds.width, height: .greatestFiniteMagnitude), limitedToNumberOfLines: 0).height
        XCTAssertGreaterThan(whole, label.font.lineHeight * 1.5, "more than one line")
        XCTAssertGreaterThanOrEqual(label.bounds.height, whole - 1, "none of it is cut")
        shot("reason-largest", vc.view)
    }

    func testTheCardLiesOnTheNumpad() async throws {
        let r = VoiceModeRig(DchSession(name: "s", alias: "login tests", state: "idle", agent: "claude"))
        let vc = try terminal(r, CGSize(width: 402, height: 700))
        vc.toggleKeyboard()
        try await Task.sleep(nanoseconds: 800_000_000)
        let keys = try XCTUnwrap(vc.keyboardInputView as? TerminalKeyboard)
        r.voice.toggle(); r.hear("which port is it")
        let grid = vc.terminalSize, bar = try XCTUnwrap(vc.view.subviews.first { $0 is ShortcutBar })
        for hides in [false, true] {   // Hide Toolbar on the Numpad
            keys.showNumpad(false, animated: false)
            keys.settings.numpadHidesToolbar = hides
            keys.showNumpad(true, animated: false)
            try await Task.sleep(nanoseconds: 800_000_000)
            vc.view.layoutIfNeeded()
            let card = try XCTUnwrap(vc.voiceCard)
            check(card, "numpad")
            XCTAssertNotNil(keys.window)
            XCTAssertEqual(bar.isHidden, hides)
            let top = keys.convert(keys.bounds, to: vc.view).minY
            XCTAssertEqual(card.frame.maxY, hides ? top : bar.frame.minY, accuracy: 1, "on the keys, not under them")
            XCTAssertEqual("\(vc.terminalSize)", "\(grid)")
            shot(hides ? "numpad-no-toolbar" : "numpad", try XCTUnwrap(windows.last), over: keys)
        }
        vc.toggleKeyboard()
    }

    func testTheMicsTouches() async throws {
        let r = VoiceModeRig()
        r.voice.toggle(); await r.end("", .noSpeech)
        let card = VoiceCard(voice: r.voice) {}
        let mics = { r.log.filter { $0.hasPrefix("mic") }.last }
        card.mic.sendActions(for: .touchDown); XCTAssertEqual(mics(), "mic hold")
        r.clock += 1
        card.mic.sendActions(for: .touchUpOutside); XCTAssertEqual(mics(), "mic end")
        await r.end("", .asked)
        card.mic.sendActions(for: .touchDown); card.mic.sendActions(for: .touchUpInside); XCTAssertEqual(mics(), "mic tap")
        _ = card.mic.accessibilityActivate(); XCTAssertEqual(mics(), "mic end", "VoiceOver's second double tap sends")
        await r.end("", .asked)
        _ = card.mic.accessibilityActivate(); XCTAssertEqual(mics(), "mic tap")
        await r.end("", .noSpeech)
        card.mic.sendActions(for: .touchDown); card.mic.sendActions(for: .touchCancel); XCTAssertEqual(mics(), "mic cancel")
    }

    func testTheCardsControls() async throws {
        let r = VoiceModeRig()
        let suite = try XCTUnwrap(UserDefaults(suiteName: "voice-card-tests"))
        suite.removePersistentDomain(forName: "voice-card-tests")
        let card = VoiceCard(voice: r.voice) {}
        card.defaults = { suite }
        card.languageButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(Dictation.language(suite), .bg)
        XCTAssertEqual(card.languageButton.accessibilityLabel, "Dictation language: Bulgarian")
        XCTAssertTrue(card.hintLabel.isHidden)
        card.helpButton.sendActions(for: .touchUpInside); await r.settle()
        XCTAssertFalse(card.hintLabel.isHidden)
        card.muteButton.sendActions(for: .touchUpInside); await r.settle()
        XCTAssertTrue(r.voice.muted)
        XCTAssertEqual(card.muteButton.accessibilityLabel, "Voice off, text only")
        await r.say("go"); await r.told()
        await r.on(.arrived(id: r.id), .reply(VoiceAnswer(text: "Yes.", offset: 1)), .answered(id: r.id, offset: 1))
        XCTAssertEqual(card.answerLabel.text, "Yes.")
        XCTAssertTrue(card.actionButton.isHidden, "muted: no Play")
        r.voice.muted = false; await r.settle()
        card.actionButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(r.sound.said, ["Yes."])
    }

    /// Voice, the terminal's own dictation, the camera and the panels never share the mic or the place.
    func testVoiceAndTheOthersEndEachOther() async throws {
        let r = VoiceModeRig()
        let handle = TermHandle(voice: r.voice)
        let vc = try terminal(r, CGSize(width: 402, height: 700), handle: handle)
        handle.vc = vc
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = DictationClient(store: Dictation.Store(dir: dir))
        client.ping = { _ in }; client.polls = false
        client.open = { _, done in done(true) }
        client.store.state = Dictation.State(id: nil, phase: .listening, heartbeat: Date())   // the mic is there: no hop
        vc.dictation = client
        r.voice.toggle()
        vc.dictate()
        XCTAssertFalse(r.voice.open, "dictation closes the card")
        XCTAssertEqual(r.log.last, "mic cancel")
        XCTAssertNotEqual(client.strip, .idle)
        r.voice.toggle()
        XCTAssertEqual(client.strip, .idle, "and voice ends dictation")
        XCTAssertTrue(vc.dictationStrip.isHidden)

        vc.dictationStrip.note("The mic is off")
        r.voice.stopListening(); r.voice.toggle()
        XCTAssertTrue(vc.dictationStrip.isHidden, "nor is its note under the card")

        vc.showMenu(true)
        XCTAssertEqual(r.log.last, "mic cancel", "never the mic under a panel")
        XCTAssertTrue(r.voice.open)
        r.voice.toggle()
        XCTAssertNil(vc.menuPanel)
        await r.end("", .noSpeech)

        handle.offersXray = true
        r.voice.toggle()
        handle.openDrawer()
        XCTAssertEqual(r.log.last, "mic cancel", "never the mic under the drawer")
        XCTAssertTrue(r.voice.open)
        handle.drawerShown = false
        await r.say("go"); await r.told()
        handle.openDrawer()
        await r.on(.arrived(id: r.id), .reply(VoiceAnswer(text: "Ready.", offset: 1)), .answered(id: r.id, offset: 1))
        r.sound.end()
        XCTAssertEqual(r.sound.said.last, "Ready.", "an answer is said over it")
        handle.drawerShown = false

        let size = CameraView.Size.last
        defer { CameraView.Size.last = size }
        CameraView.Size.last = .small
        vc.cameraSource = { StillCamera() }
        r.voice.toggle()
        vc.capturePhoto(access: .ready)
        XCTAssertNotNil(vc.camera)
        XCTAssertFalse(r.voice.open)
        XCTAssertEqual(r.log.last, "mic cancel")
        r.voice.toggle()
        XCTAssertNil(vc.camera)
        XCTAssertTrue(r.voice.open)
    }

    func testLeavingAndTheBackground() async throws {
        let r = VoiceModeRig()
        let vc = try terminal(r, CGSize(width: 402, height: 700))
        r.voice.toggle()
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(r.log.last, "mic cancel")
        XCTAssertEqual(r.kept.last, false)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(r.kept.last, true)
        r.voice.toggle()
        vc.viewWillDisappear(false)
        XCTAssertFalse(r.voice.open)
        XCTAssertEqual(r.log.last, "mic cancel")
        XCTAssertEqual(r.awake.last, false)
        vc.applyInputState(.failed("gone"))
        XCTAssertEqual(r.voice.reason, "Not connected.")
        r.voice.toggle()
        XCTAssertNil(vc.voiceCard)
        vc.applyInputState(.connected)
        XCTAssertNil(r.voice.reason)
    }

    /// On its side the keys leave the card no room: they go for its time, and a screen that goes raises none.
    func testTheKeyboardGoesWhereTheCardHasNoRoom() async throws {
        let r = VoiceModeRig()
        let handle = TermHandle(voice: r.voice)
        let vc = try terminal(r, CGSize(width: 402, height: 700), handle: handle)
        vc.clipsRoom = { 39 }   // as on its side
        vc.toggleKeyboard()
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertTrue(handle.keyboardShown)
        r.voice.toggle()
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertFalse(handle.keyboardShown, "it went for the card")
        r.voice.close()
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertTrue(handle.keyboardShown, "and is back after it")
        r.voice.toggle()
        try await Task.sleep(nanoseconds: 800_000_000)
        vc.viewWillDisappear(false)
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertFalse(r.voice.open)
        XCTAssertFalse(handle.keyboardShown)
    }

    /// The screen gives voice the session's current row, its open questions and a place in the bar.
    func testTheScreenTellsVoiceOfTheSession() async throws {
        let row = DchSession(name: "t", state: "idle", agent: "claude")
        var now = row
        now.state = "working"; now.questions = 3
        let spy = SpyTransport()
        let host = UIHostingController(rootView: NavigationStack {
            TerminalScreen(transport: spy, session: row, live: row, ops: VoiceModeRig.ops)
        })
        let w = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        w.rootViewController = host
        w.makeKeyAndVisible()
        windows.append(w)
        try await Task.sleep(nanoseconds: 500_000_000)
        func find(_ vc: UIViewController) -> TerminalHostVC? { vc as? TerminalHostVC ?? vc.children.lazy.compactMap(find).first }
        func press(_ v: UIView) -> VoicePress? { v as? VoicePress ?? v.subviews.lazy.compactMap { press($0) }.first }
        let handle = try XCTUnwrap(find(host)).handle
        let voice = try XCTUnwrap(handle.voice)
        XCTAssertNil(voice.reason)
        XCTAssertNotNil(press(w), "its button is in the bar")
        XCTAssertEqual(voice.questions, 0)
        spy.list = [now]
        handle.openDrawer()   // reads the row
        for _ in 0..<40 where voice.questions != 3 { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertEqual(voice.questions, 3)
        XCTAssertEqual(voice.session.state, "working")
        handle.drawerShown = false
        try await Task.sleep(nanoseconds: 600_000_000)
    }

    /// Not even room for its mic: the card reaches higher, the key bar and so the terminal keep their size.
    func testTheBarKeepsItsHeightWithNoRoom() async throws {
        let r = VoiceModeRig()
        let vc = try terminal(r, CGSize(width: 402, height: 230))
        let bar = try XCTUnwrap(vc.view.subviews.first { $0 is ShortcutBar }), was = bar.frame
        r.voice.toggle(); r.hear("which port is it")
        await r.settle(); vc.view.layoutIfNeeded()
        XCTAssertEqual(bar.frame, was)
        let card = try XCTUnwrap(vc.voiceCard)
        XCTAssertEqual(card.frame.maxY, bar.frame.minY, accuracy: 0.5)
        XCTAssertEqual(card.mic.bounds.size, CGSize(width: 56, height: 56))
        XCTAssertGreaterThanOrEqual(card.closeButton.bounds.height, 44)
    }

    func testTheCardTakesANewTheme() throws {
        let palette = TerminalKeyboard.Style.palette
        defer { TerminalKeyboard.Style.palette = palette }
        TerminalKeyboard.Style.palette = .init(.dark, accent: KeyboardSettings.current().accent)
        let r = VoiceModeRig()
        let vc = try terminal(r, CGSize(width: 402, height: 700))
        r.voice.toggle()
        let card = try XCTUnwrap(vc.voiceCard)
        XCTAssertEqual(card.overrideUserInterfaceStyle, .dark)
        TerminalKeyboard.Style.palette = .init(.light, accent: KeyboardSettings.current().accent)
        try XCTUnwrap(vc.keyboardInputView as? TerminalKeyboard).restyled?()
        XCTAssertEqual(card.overrideUserInterfaceStyle, .light)
    }

    // MARK: The bar

    private func bar(_ width: CGFloat, _ voice: VoiceMode?, _ s: DchSession, shot name: String? = nil) -> (slots: [CGRect], xray: CGRect, voice: CGRect, model: CGRect) {
        var f = (slots: [CGRect](), xray: CGRect.zero, voice: CGRect.zero, model: CGRect.zero)
        let root = ContextBar(session: s, questions: 66, schedules: 55, voice: voice, open: { _, _ in })
            .onPreferenceChange(XrayFrameKey.self) { f.xray = $0 }.onPreferenceChange(SlotFramesKey.self) { f.slots = $0 }
            .onPreferenceChange(VoiceFrameKey.self) { f.voice = $0 }.onPreferenceChange(ModelFrameKey.self) { f.model = $0 }
        let w = UIWindow(windowScene: UIApplication.shared.connectedScenes.first as! UIWindowScene)
        w.frame = CGRect(x: 0, y: 0, width: width, height: 200)
        w.rootViewController = UIHostingController(rootView: root)
        w.makeKeyAndVisible()
        windows.append(w)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        if let name { shot(name, w) }
        return f
    }

    func testTheBarAtThreeWidths() {
        var s = DchSession(name: "s", state: "idle", agents: 88, agent: "claude", shells: 99)
        s.meta = SessionMeta(open: (0..<77).map { .init(url: nil, repo: "o/r", num: $0 + 1, title: "") })
        s.model = "opus"; s.effort = "high"
        for width in [320.0, 375, 402] {
            let r = VoiceModeRig(s)
            let f = bar(width, r.voice, s, shot: "bar-\(Int(width))")
            XCTAssertEqual(f.slots.count, 5)
            XCTAssertEqual(f.voice.maxX, width - 8, accuracy: 0.5, "\(width): at the right end")
            XCTAssertGreaterThanOrEqual(f.voice.width, 44)
            XCTAssertGreaterThanOrEqual(f.xray.width, 44)
            XCTAssertGreaterThanOrEqual(f.slots.map(\.width).min()!, width == 320 ? 36 : 44, "\(width)")
            let all = f.slots + [f.xray, f.voice]
            for (a, b) in zip(all, all.dropFirst()) { XCTAssertGreaterThanOrEqual(b.minX - a.maxX, 3.9, "\(width): nothing overlaps") }
            XCTAssertGreaterThanOrEqual(f.slots[0].minX, 7.9)
            if f.model.width > 0 { XCTAssertLessThanOrEqual(f.model.maxX, f.xray.minX + 0.5) }
        }
        let shellRig = VoiceModeRig(DchSession(name: "s"))
        let none = bar(402, nil, s), shell = bar(402, shellRig.voice, s)
        XCTAssertEqual(none.voice, .zero)
        XCTAssertEqual(shell.voice, .zero, "a shell has no button")
        XCTAssertEqual(none.xray, shell.xray)
        let off = VoiceModeRig(DchSession(name: "s", agent: "codex"))
        XCTAssertGreaterThanOrEqual(bar(402, off.voice, s, shot: "bar-off").voice.width, 44, "dimmed, still there")
    }
}

private final class StillCamera: CameraSource {
    let preview = UIView()
    var onStatus: ((String?) -> Void)?
    var zoom: CGFloat = 1
    func start() {}
    func stop() {}
    func take(_ done: @escaping (UIImage?) -> Void) { done(nil) }
    func focus(at point: CGPoint) {}
}
