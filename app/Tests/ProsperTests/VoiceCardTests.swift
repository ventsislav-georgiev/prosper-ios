@testable import Prosper
import SwiftTerm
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

    private func terminal(_ r: VoiceModeRig, _ size: CGSize, transport: SpyTransport = SpyTransport(), pastesImages: Bool = true, handle: TermHandle? = nil, conn: SessionConnection? = nil) throws -> TerminalHostVC {
        let vc = TerminalHostVC(conn: conn ?? SessionConnection(transport: transport, session: r.voice.session, pastesImages: pastesImages), handle: handle ?? TermHandle(voice: r.voice))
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

    // MARK: #3499: the terminal over the card

    /// The last drawn row's foot, and where the first whole row starts, in the host's view.
    private func rows(_ vc: TerminalHostVC) throws -> (tv: TerminalView, first: CGFloat, last: CGFloat, cell: CGFloat) {
        let tv = try XCTUnwrap(vc.view.subviews.first { $0 is TerminalView } as? TerminalView), t = tv.getTerminal()
        let cell = tv.caretFrame.height
        let row = (0..<t.rows).last { t.getLine(row: $0)?.hasAnyContent() == true } ?? 0
        func foot(_ row: Int) -> CGFloat { tv.convert(CGPoint(x: 0, y: CGFloat(t.buffer.yDisp + row) * cell), to: vc.view).y }
        return (tv, (0...t.rows).map(foot).first { $0 >= vc.view.safeAreaInsets.top - 0.5 } ?? .infinity, foot(row + 1), cell)
    }
    private func text(_ lines: Int) -> String { (1...lines).map { "line \($0) of what the agent types" }.joined(separator: "\r\n") }

    /// A full terminal: the last row ends at the card, and a whole row shows.
    private func checkLift(_ vc: TerminalHostVC, _ name: String, line: UInt = #line) throws {
        vc.view.layoutIfNeeded()
        let card = try XCTUnwrap(vc.voiceCard, name, line: line), r = try rows(vc)
        print("LIFT \(name): card \(card.frame.minY) last \(r.last) first \(r.first) cell \(r.cell) height \(r.tv.bounds.height) ty \(r.tv.transform.ty)")
        XCTAssertEqual(r.last, card.frame.minY, accuracy: 0.5, "\(name): the last row ends at the card", line: line)
        if card.frame.minY - vc.view.safeAreaInsets.top >= r.cell { XCTAssertLessThanOrEqual(r.first + r.cell, card.frame.minY + 0.5, "\(name): a whole row shows", line: line) }
        let strip = try XCTUnwrap(vc.view.subviews.first { "\(type(of: $0))" == "ScrollThumb" })
        XCTAssertEqual(strip.frame.maxY, card.frame.minY, accuracy: 0.5, "\(name): the scroll strip ends there", line: line)
    }

    func testTheTerminalMovesUpOverTheCard() async throws {
        let long = "look why the login test fails on the second run only, fix it, and tell me which of the two builds it came from before you push anything"
        for (name, size, category) in [("upright", CGSize(width: 402, height: 700), UIContentSizeCategory.large), ("upright-4", CGSize(width: 402, height: 704), .large),
                                       ("upright-8", CGSize(width: 402, height: 708), .large), ("upright-12", CGSize(width: 402, height: 712), .large),
                                       ("narrow", CGSize(width: 320, height: 480), .large), ("largest-text", CGSize(width: 402, height: 700), .accessibilityExtraExtraExtraLarge),
                                       ("side", CGSize(width: 874, height: 300), .large), ("side-largest", CGSize(width: 874, height: 300), .accessibilityExtraExtraExtraLarge)] {
            let r = VoiceModeRig(DchSession(name: "s", alias: "login tests", state: "working", agent: "claude")), spy = SpyTransport()
            let vc = try terminal(r, size, transport: spy)
            windows.last?.traitOverrides.preferredContentSizeCategory = category
            try await Task.sleep(nanoseconds: 300_000_000); vc.view.layoutIfNeeded()
            let tv = try XCTUnwrap(vc.view.subviews.first { $0 is TerminalView } as? TerminalView), grid = "\(vc.terminalSize)", bounds = tv.bounds.size
            tv.feed(text: text(120)); vc.view.layoutIfNeeded()
            XCTAssertEqual(tv.transform, .identity, name)
            let before = try rows(vc).last
            shot("lift-\(name)-before", vc.view)
            r.voice.press()
            XCTAssertNil(vc.view.layer.mask, "\(name): it slides, no half-row mask meanwhile")
            XCTAssertNotNil(tv.layer.animationKeys(), name)
            XCTAssertNil(vc.voiceCard?.layer.animationKeys(), "\(name): the card is in its place at once")
            try checkLift(vc, "\(name) open")
            await r.settle(); r.voice.showsHint = false; await r.settle()
            try checkLift(vc, "\(name) small")
            let small = try XCTUnwrap(vc.voiceCard).frame.minY
            await r.settle(); r.hear(long); await r.settle()
            try checkLift(vc, "\(name) grown")
            if size.height > size.width { XCTAssertLessThan(try XCTUnwrap(vc.voiceCard).frame.minY, small - 10, "\(name): it grew") }
            try await Task.sleep(nanoseconds: 400_000_000)
            shot("lift-\(name)-open", vc.view)
            r.voice.release(); await r.end(long); await r.told(); r.voice.showsHint = false; await r.settle()
            try checkLift(vc, "\(name) shrunk")
            r.voice.close()
            XCTAssertEqual(tv.transform, .identity, "\(name): back")
            XCTAssertEqual(try rows(vc).last, before, accuracy: 0.5, name)
            XCTAssertEqual("\(vc.terminalSize)", grid, name)
            XCTAssertEqual(tv.bounds.size, bounds, name)
        }
    }

    private func post(_ name: Notification.Name, _ vc: TerminalHostVC, _ height: CGFloat) {
        let v = vc.view.convert(vc.view.bounds, to: nil)
        NotificationCenter.default.post(name: name, object: nil, userInfo: [
            UIResponder.keyboardFrameEndUserInfoKey: NSValue(cgRect: CGRect(x: 0, y: v.maxY - height, width: v.width, height: height)),
            UIResponder.keyboardAnimationDurationUserInfoKey: 0.2])
    }

    /// A terminal with text and the card with few words, its keyboard as the test posts it.
    private func lifted(_ lines: String) async throws -> (r: VoiceModeRig, vc: TerminalHostVC, tv: TerminalView, feed: (String) -> Void) {
        let r = VoiceModeRig(), conn = SessionConnection(transport: SpyTransport(), session: r.voice.session)
        let vc = try terminal(r, CGSize(width: 402, height: 708), conn: conn)
        let tv = try XCTUnwrap(vc.view.subviews.first { $0 is TerminalView } as? TerminalView)
        tv.feed(text: lines); vc.view.layoutIfNeeded()
        r.voice.toggle(); await r.settle(); r.voice.showsHint = false; await r.settle()
        return (r, vc, tv, { conn.onBytes?(ArraySlice($0.utf8)) })
    }
    private func land() async throws { try await Task.sleep(nanoseconds: 400_000_000) }

    func testTheLiftWithTheKeyboardAndTheCard() async throws {
        let (r, vc, tv, _) = try await lifted(text(120))
        let card = try XCTUnwrap(vc.voiceCard), bar = try XCTUnwrap(vc.view.subviews.first { $0 is ShortcutBar }), rest = bar.frame.minY
        for _ in 0..<2 {
            post(UIResponder.keyboardWillChangeFrameNotification, vc, 250)
            XCTAssertEqual(bar.frame.minY, rest - 250 + vc.view.safeAreaInsets.bottom, accuracy: 0.5)
            try checkLift(vc, "keyboard up"); try await land(); try checkLift(vc, "keyboard up, landed")
            post(UIResponder.keyboardWillChangeFrameNotification, vc, 250)
            XCTAssertNotNil(vc.view.layer.mask, "the same frame again moves nothing")
            shot("lift-keyboard", vc.view)
            // Its words come with the keyboard up: no room for all of them.
            r.hear(String(repeating: "look why the login test fails ", count: 8)); await r.settle()
            try checkLift(vc, "keyboard up, grown")
            post(UIResponder.keyboardWillHideNotification, vc, 0)
            XCTAssertEqual(bar.frame.minY, rest, accuracy: 0.5)
            try checkLift(vc, "keyboard down"); try await land(); try checkLift(vc, "keyboard down, landed")
            XCTAssertNotNil(vc.view.layer.mask, "the half row is hidden again")
            post(UIResponder.keyboardWillHideNotification, vc, 0)
            XCTAssertNotNil(vc.view.layer.mask, "nor does a second hide")
            r.hear("look"); await r.settle()
        }
        // Closed over the keyboard: the keyboard's own lift is left, and closed while it goes: none.
        post(UIResponder.keyboardWillChangeFrameNotification, vc, 250); try await land()
        r.voice.close(); try await land()
        try checkBar(vc, bar.frame.minY, "the card closed")
        XCTAssertNil(card.superview)
        r.voice.toggle(); await r.settle(); try checkLift(vc, "opened over the keyboard")
        post(UIResponder.keyboardWillHideNotification, vc, 0)
        r.voice.close(); try await land()
        XCTAssertEqual(tv.transform, .identity)
        XCTAssertNotNil(vc.view.layer.mask)
    }

    /// As the keyboard's: output moves it, the person's own scrolling doesn't.
    func testTheLiftFollowsTheOutput() async throws {
        let (r, vc, tv, feed) = try await lifted("one\r\ntwo")
        XCTAssertEqual(tv.transform, .identity, "what is at the top stays there")
        var near: [CGFloat] = []
        for n in 1...60 {
            feed("\r\nmore \(n)")
            let last = try rows(vc).last, card = try XCTUnwrap(vc.voiceCard).frame.minY
            XCTAssertLessThanOrEqual(last, card + 0.5, "row \(n)")
            if tv.transform != .identity, last < card - 0.5 { near.append(card - last) }
        }
        XCTAssertGreaterThan(near.count, 3)
        // The grid's last row has only the strip under it, whose height is the phone's.
        let strip = tv.bounds.height.truncatingRemainder(dividingBy: tv.caretFrame.height)
        for gap in near.dropLast() { XCTAssertEqual(gap, 8, accuracy: 0.5, "no more than it needs") }
        XCTAssertEqual(try XCTUnwrap(near.last), min(8, strip), accuracy: 0.5, "the last row")
        vc.view.layoutIfNeeded(); try checkLift(vc, "filled")
        feed("\u{1b}[2J\u{1b}[Htop")
        XCTAssertEqual(tv.transform, .identity, "cleared: back at the top")
        feed((1...60).map { $0 % 4 == 0 ? "\r\n" : "\r\nline \($0)" }.joined() + "\r\nend")
        vc.view.layoutIfNeeded()
        let ty = tv.transform.ty
        for n in 1...9 {
            tv.scrollUp(lines: 1); tv.layoutIfNeeded()
            XCTAssertEqual(tv.transform.ty, ty, accuracy: 0.5, "scrolled \(n)")
        }
        r.voice.close()
        XCTAssertEqual(tv.transform, .identity)
    }

    func testASelectionUnderTheLift() async throws {
        let (r, vc, tv, _) = try await lifted(text(120))
        let cell = tv.caretFrame.size
        func at(_ row: Int, _ col: CGFloat) -> CGPoint { CGPoint(x: col * cell.width, y: (CGFloat(row) + 0.5) * cell.height) }
        // The last line, pressed where it shows, is the line that is selected.
        let last = try rows(vc).last, line = tv.getTerminal().buffer.yDisp + tv.getTerminal().rows - 1
        let p = vc.view.convert(CGPoint(x: 2.5 * cell.width, y: last - cell.height / 2), to: tv)
        vc.selectWord(at: p)
        XCTAssertEqual(vc.selection?.start.row, line)
        // A handle dragged onto the card stays on the rows that show.
        vc.selectWord(at: at(line - 6, 2.5))
        let end = at(line - 6, 4)
        vc.touchDown = end
        _ = vc.dragHandle(.began, at: end)
        r.hear(String(repeating: "look why the login test fails ", count: 8)); await r.settle()
        tv.scrollUp(lines: 20); tv.layoutIfNeeded()
        let card = try XCTUnwrap(vc.voiceCard)
        _ = vc.dragHandle(.changed, at: vc.view.convert(CGPoint(x: 100, y: card.frame.minY + 1), to: tv))
        _ = vc.dragHandle(.ended, at: vc.view.convert(CGPoint(x: 100, y: card.frame.minY + 1), to: tv))
        let s = try XCTUnwrap(vc.selection), dragged = min(s.start.row, s.end.row)
        XCTAssertLessThanOrEqual(tv.convert(CGPoint(x: 0, y: CGFloat(dragged + 1) * cell.height), to: vc.view).y, card.frame.minY + cell.height)
        XCTAssertEqual(tv.getTerminal().buffer.yDisp, line - tv.getTerminal().rows + 1 - 19, "over the card's edge it scrolls on")
    }

    // MARK: #3510: the terminal over the keyboard, with no card

    /// The last row ends at `bar`, and the top of the view starts with a whole row.
    private func checkBar(_ vc: TerminalHostVC, _ bar: CGFloat, _ name: String, line: UInt = #line) throws {
        vc.view.layoutIfNeeded()
        let r = try rows(vc), mask = try XCTUnwrap(vc.view.layer.mask, name, line: line)
        print("BAR \(name): bar \(bar) last \(r.last) cell \(r.cell) height \(r.tv.bounds.height) ty \(r.tv.transform.ty) mask \(mask.frame.minY)")
        XCTAssertEqual(r.last, bar, accuracy: 0.5, "\(name): the last row ends at the bar", line: line)
        let over = (r.last - mask.frame.minY) / r.cell
        XCTAssertEqual(over, over.rounded(), accuracy: 0.05, "\(name): no half row at the top", line: line)
    }

    /// Heights over a whole row's: the strip under the last row goes through all it can be, on any phone.
    func testTheLastRowOverTheKeyboard() async throws {
        var strips: [CGFloat] = []
        for (name, width, from, keys) in [("upright", CGFloat(402), CGFloat(700), CGFloat(300)), ("side", 874, 340, 170)] {
            for more in stride(from: CGFloat(0), to: 18, by: 3) {
                let conn = SessionConnection(transport: SpyTransport(), session: VoiceModeRig().voice.session)
                let vc = try terminal(VoiceModeRig(), CGSize(width: width, height: from + more), conn: conn)
                let tv = try XCTUnwrap(vc.view.subviews.first { $0 is TerminalView } as? TerminalView)
                let bar = try XCTUnwrap(vc.view.subviews.first { $0 is ShortcutBar }), name = "\(name)-\(Int(more))"
                strips.append(tv.bounds.height.truncatingRemainder(dividingBy: tv.caretFrame.height))
                /// Down to the bar row by row: each whole, and no further than the 8 pt under it.
                func fill() throws {
                    for n in 1..<tv.getTerminal().rows {
                        conn.onBytes?(ArraySlice("\u{1b}[\(n + 1);1Hmore \(n)".utf8)); tv.layoutIfNeeded()
                        let last = try rows(vc).last
                        XCTAssertLessThanOrEqual(last, bar.frame.minY + 0.5, "\(name): row \(n)")
                        if tv.transform != .identity { XCTAssertGreaterThanOrEqual(last, bar.frame.minY - 8.5, "\(name): row \(n), no more than it needs") }
                    }
                }
                post(UIResponder.keyboardWillChangeFrameNotification, vc, keys); try await land()
                XCTAssertEqual(tv.transform, .identity, "\(name): nothing to lift")
                conn.onBytes?(ArraySlice("one\r\ntwo".utf8))
                XCTAssertEqual(tv.transform, .identity, "\(name): two rows are far from the bar")
                try fill()   // nothing scrolled off yet
                // The screen filled, then cleared but for a row or so: what scrolled off is above it.
                conn.onBytes?(ArraySlice((text(120) + "\u{1b}[2J\u{1b}[Htop").utf8)); vc.view.layoutIfNeeded()
                XCTAssertEqual(tv.transform, .identity, "\(name): the text is at the top again")
                try fill()
                conn.onBytes?(ArraySlice(("\r\n" + text(40)).utf8)); try await land()
                try checkBar(vc, bar.frame.minY, name)
                shot("bar-\(name)", vc.view)
                post(UIResponder.keyboardWillHideNotification, vc, 0); try await land()
                XCTAssertEqual(tv.transform, .identity, name)
                post(UIResponder.keyboardWillChangeFrameNotification, vc, keys); try await land()
                try checkBar(vc, bar.frame.minY, "\(name) again")
            }
        }
        XCTAssertGreaterThan(try XCTUnwrap(strips.max()), 11, "the strips that cut the row are among them")
    }

    /// Read further up while it writes on: the terminal stays, whatever rows show, the top included.
    func testReadingUpDoesNotMoveTheLift() async throws {
        for height in stride(from: CGFloat(700), to: 718, by: 3) {
            let conn = SessionConnection(transport: SpyTransport(), session: VoiceModeRig().voice.session)
            let vc = try terminal(VoiceModeRig(), CGSize(width: 402, height: height), conn: conn)
            let tv = try XCTUnwrap(vc.view.subviews.first { $0 is TerminalView } as? TerminalView)
            post(UIResponder.keyboardWillChangeFrameNotification, vc, 300); try await land()
            conn.onBytes?(ArraySlice(((1...90).map { $0 % 4 == 0 ? "" : "line \($0)" }.joined(separator: "\r\n") + "\r\nend").utf8))
            tv.layoutIfNeeded()
            let ty = tv.transform.ty
            XCTAssertLessThan(ty, 0)
            while tv.getTerminal().buffer.yDisp > 0 {
                tv.scrollUp(lines: 1); tv.layoutIfNeeded()
                conn.onBytes?(ArraySlice(".".utf8))
                XCTAssertEqual(tv.transform.ty, ty, accuracy: 0.1, "\(height), at \(tv.getTerminal().buffer.yDisp)")
            }
        }
    }

    /// Further up, a session that erases its last rows and draws them again moves nothing. Back at the live screen the lift fits it.
    func testReadingUpThroughAMenu() async throws {
        let conn = SessionConnection(transport: SpyTransport(), session: VoiceModeRig().voice.session)
        let vc = try terminal(VoiceModeRig(), CGSize(width: 402, height: 709), conn: conn)
        let tv = try XCTUnwrap(vc.view.subviews.first { $0 is TerminalView } as? TerminalView), rows = tv.getTerminal().rows
        func write(_ text: String) { conn.onBytes?(ArraySlice(text.utf8)); vc.view.layoutIfNeeded() }
        let erase = "\u{1b}[?25l\u{1b}[\(rows - 9);1H\u{1b}[J", draw = "\u{1b}[\(rows - 9);1H" + (0..<10).map { "menu \($0)" }.joined(separator: "\r\n")
        write(text(120))   // with the keyboard down: what shows then counts once it is up
        post(UIResponder.keyboardWillChangeFrameNotification, vc, 300); try await land()
        let full = tv.transform.ty, cell = tv.caretFrame.height
        for up in [1, 7, 60] {
            tv.scrollUp(lines: up); tv.layoutIfNeeded()
            for out in [erase, draw, erase] {
                write(out)
                XCTAssertEqual(tv.transform.ty, full, accuracy: 0.1, "\(up) up")
            }
            // The keyboard changes meanwhile: by the keyboard's part alone.
            post(UIResponder.keyboardWillChangeFrameNotification, vc, 280); try await land()
            XCTAssertEqual(tv.transform.ty, full + 20, accuracy: 0.5, "\(up) up, a lower keyboard")
            post(UIResponder.keyboardWillChangeFrameNotification, vc, 300); try await land()
            XCTAssertEqual(tv.transform.ty, full, accuracy: 0.1, "\(up) up, the keyboard back")
            tv.scrollDown(lines: up); tv.layoutIfNeeded()
            XCTAssertEqual(tv.transform.ty, full + 10 * cell, accuracy: 8.5, "back after \(up), with no output")
            XCTAssertGreaterThan(tv.transform.ty, full + 9 * cell)
            write(draw)
            XCTAssertEqual(tv.transform.ty, full, accuracy: 0.1, "drawn again")
            // The other way round: read up over a short screen that fills.
            write(erase)
            let low = tv.transform.ty
            XCTAssertGreaterThan(low, full + 9 * cell)
            tv.scrollUp(lines: up); tv.layoutIfNeeded()
            for out in [draw, erase, draw] {
                write(out)
                XCTAssertEqual(tv.transform.ty, low, accuracy: 0.1, "\(up) up, short")
            }
            tv.scrollDown(lines: up); tv.layoutIfNeeded()
            XCTAssertEqual(tv.transform.ty, full, accuracy: 0.1, "back after \(up), filled")
        }
    }

    // MARK: #3612: reading further up

    private func bare(_ size: CGSize) throws -> (vc: TerminalHostVC, tv: TerminalView, bar: UIView, write: (String) -> Void) {
        let conn = SessionConnection(transport: SpyTransport(), session: VoiceModeRig().voice.session)
        let vc = try terminal(VoiceModeRig(), size, conn: conn)
        let tv = try XCTUnwrap(vc.view.subviews.first { $0 is TerminalView } as? TerminalView), bar = try XCTUnwrap(vc.view.subviews.first { $0 is ShortcutBar })
        return (vc, tv, bar, { conn.onBytes?(ArraySlice($0.utf8)); vc.view.layoutIfNeeded() })
    }

    private func resize(_ vc: TerminalHostVC, _ size: CGSize) {
        vc.view.window?.frame.size = size
        vc.view.frame.size = size
        vc.view.layoutIfNeeded()
    }

    /// The lowest row: its text's number, and how far into that text the row ends.
    private func lowest(_ tv: TerminalView) -> (text: Int, end: Int) {
        let t = tv.getTerminal(), last = t.buffer.totalLinesTrimmed + t.buffer.yDisp + t.rows - 1
        var row = last
        while t.getScrollInvariantLine(row: row)?.isWrapped == true { row -= 1 }
        let text = (row...last).compactMap { t.getScrollInvariantLine(row: $0)?.translateToString(trimRight: $0 == last) }.joined()
        return (Int(text.prefix(4)) ?? -1, text.count)
    }

    /// From half a row to a few of them on the side, more upright.
    private func long(_ texts: ClosedRange<Int>) -> String {
        texts.map { String(format: "%04d ", $0) + String(repeating: "abcdefghi ", count: [1, 9, 3, 31][$0 % 4]) }.joined(separator: "\r\n")
    }
    private let upright = CGSize(width: 402, height: 700), side = CGSize(width: 874, height: 340)

    /// Turned to the side and back, and again: the same text is the lowest, whatever the session draws meanwhile.
    func testTheReadingPlaceOverATurn() async throws {
        for keys in [false, true] {
            let (vc, tv, _, write) = try bare(upright)
            if keys { post(UIResponder.keyboardWillChangeFrameNotification, vc, 300); try await land() }
            write(long(1...90) + "\r\nend")
            for up in [7, 1, 1, 1, 30, 60] {
                tv.scrollUp(lines: up); tv.layoutIfNeeded()
                let before = lowest(tv), name = "\(keys ? "keyboard, " : "")\(up) up, text \(before)"
                for n in 1...3 {
                    resize(vc, side)
                    if keys { post(UIResponder.keyboardWillChangeFrameNotification, vc, 170); try await land() }
                    write("\r\nmore"); try await Task.sleep(nanoseconds: 20_000_000)
                    let wide = lowest(tv)
                    XCTAssertEqual(wide.text, before.text, "\(name): on the side, turn \(n)")
                    XCTAssertGreaterThanOrEqual(wide.end, before.end, "\(name): on the side, turn \(n)")
                    XCTAssertLessThan(wide.end - before.end, tv.getTerminal().cols, "\(name): on the side, turn \(n)")
                    resize(vc, upright)
                    if keys { post(UIResponder.keyboardWillChangeFrameNotification, vc, 300); try await land() }
                    write("\r\nmore"); try await Task.sleep(nanoseconds: 20_000_000)
                    XCTAssertEqual("\(lowest(tv))", "\(before)", "\(name): back, turn \(n)")
                }
            }
        }
    }

    /// Scrolled on the side, then upright: the place is the one read last.
    func testTheReadingPlaceIsTheNewest() throws {
        let (vc, tv, _, write) = try bare(upright)
        write(long(1...90) + "\r\nend")
        tv.scrollUp(lines: 40); tv.layoutIfNeeded()
        resize(vc, side)
        tv.scrollUp(lines: 20); tv.layoutIfNeeded()
        let wide = lowest(tv)
        resize(vc, upright)
        XCTAssertEqual(lowest(tv).text, wide.text)
        // At the live screen it stays there, output in the same frame as the turn included.
        resize(vc, side)
        tv.scroll(toPosition: 1); tv.layoutIfNeeded()
        tv.feed(text: "\r\n" + text(90)); resize(vc, upright)
        XCTAssertEqual(tv.contentOffset.y, tv.contentSize.height - tv.bounds.height, accuracy: 0.5, "live")
    }

    /// Upright the same text takes more rows: the oldest are dropped, the ones read among them.
    func testAReadingPlaceThatIsDropped() throws {
        let (vc, tv, _, write) = try bare(side)
        write(long(1...900) + "\r\nend")
        tv.scroll(toPosition: 0); tv.layoutIfNeeded()
        let before = lowest(tv).text, t = tv.getTerminal()
        resize(vc, upright)
        let texts = (0..<t.rows).compactMap { t.getLine(row: $0)?.translateToString(trimRight: true) }.compactMap { Int($0.prefix(4)) }
        XCTAssertGreaterThan(try XCTUnwrap(texts.first), before, "the text read was dropped")
        XCTAssertLessThan(tv.contentOffset.y, tv.bounds.height, "near the oldest, not at the live screen")
    }

    /// #3663: read at the oldest text while a long answer runs on, until the lines read are dropped. Then another size.
    func testAReadingPlaceThatOutputDropped() async throws {
        keepTextSize()
        for (rows, size) in [(120, 8.2), (120, 13.2), (700, 8.2), (700, 13.2), (700, nil)] as [(Int, CGFloat?)] {
            TerminalPrefs.fontSize = 11.7
            let (vc, tv, _, write) = try bare(upright), t = tv.getTerminal(), name = "\(rows) rows, \(size.map { "\($0)" } ?? "a turn")"
            write(long(1...400) + "\r\nend")
            tv.scroll(toPosition: 0); tv.layoutIfNeeded()
            let trimmed = t.buffer.totalLinesTrimmed
            for n in 1...rows { write("\r\nmore \(n)") }
            XCTAssertEqual(t.buffer.totalLinesTrimmed, trimmed + rows, name)
            XCTAssertEqual(t.buffer.yDisp, 0, "\(name): still at the oldest")
            if let size { try await textSize(vc, size) } else { resize(vc, side) }
            XCTAssertEqual(t.buffer.yDisp, 0, "\(name): the oldest text kept")
            XCTAssertEqual(tv.contentOffset.y, 0, accuracy: 0.5, "\(name): drawn there")
        }
    }

    /// #3663: read some way below the oldest text of a full history; the larger text itself drops it.
    func testAReadingPlaceThatALargerTextDropped() async throws {
        keepTextSize()
        for (up, size) in [(20, 14), (60, 16), (60, 20), (150, 20)] as [(Int, CGFloat)] {
            TerminalPrefs.fontSize = 11.7
            let (vc, tv, _, write) = try bare(upright), t = tv.getTerminal(), name = "row \(up), \(size)"
            write(long(1...400) + "\r\nend")
            tv.scrollTo(row: up); tv.layoutIfNeeded()
            XCTAssertEqual(t.buffer.yDisp, up, name)
            let before = lowest(tv).text
            try await textSize(vc, size)
            let kept = (0..<t.rows).compactMap { t.getScrollInvariantLine(row: t.buffer.totalLinesTrimmed + $0) }.filter { !$0.isWrapped }
                .compactMap { Int($0.translateToString(trimRight: true).prefix(4)) }
            XCTAssertGreaterThan(try XCTUnwrap(kept.first), before, "\(name): dropped")
            XCTAssertEqual(t.buffer.yDisp, 0, "\(name): the oldest text kept")
            XCTAssertEqual(tv.contentOffset.y, 0, accuracy: 0.5, "\(name): drawn there")
        }
    }

    /// #3663: a larger text gives the line another number. Output that passes the old one has not dropped it.
    func testAReadingPlaceThatOutputDidNotDrop() async throws {
        keepTextSize()
        TerminalPrefs.fontSize = 11.7
        let (vc, tv, _, write) = try bare(upright), t = tv.getTerminal()
        write(long(1...120) + "\r\nend")
        tv.scrollUp(lines: 20); tv.layoutIfNeeded()
        let before = lowest(tv), row = t.buffer.totalLinesTrimmed + t.buffer.yDisp + t.rows - 1
        try await textSize(vc, 16)
        checkPlace(tv, before, "larger")
        for _ in 0..<1500 where t.buffer.totalLinesTrimmed <= row { write("\r\nmore") }
        XCTAssertGreaterThan(t.buffer.totalLinesTrimmed, row)
        checkPlace(tv, before, "output")
        try await textSize(vc, 11.7)
        checkPlace(tv, before, "back")
    }

    /// #3646: the text size in the Edit sheet, which closes: the same text is the lowest, and back at the old size the same row.
    private func textSize(_ vc: TerminalHostVC, _ size: CGFloat) async throws {
        TerminalPrefs.fontSize = size
        vc.reloadShortcuts()
        try await Task.sleep(nanoseconds: 20_000_000)   // SwiftTerm tells of the new grid a turn of the main queue later
    }
    private func keepTextSize() {
        let old = UserDefaults.standard.object(forKey: TerminalPrefs.sizeKey)
        UserDefaults.standard.removeObject(forKey: TerminalPrefs.sizeKey)
        addTeardownBlock { UserDefaults.standard.set(old, forKey: TerminalPrefs.sizeKey) }
    }
    private func checkPlace(_ tv: TerminalView, _ before: (text: Int, end: Int), _ name: String, line: UInt = #line) {
        let now = lowest(tv)
        XCTAssertEqual(now.text, before.text, name, line: line)
        XCTAssertGreaterThanOrEqual(now.end, before.end, name, line: line)
        XCTAssertLessThan(now.end - before.end, tv.getTerminal().cols, name, line: line)
        XCTAssertEqual(tv.contentOffset.y, CGFloat(tv.getTerminal().buffer.yDisp) * tv.caretFrame.height, accuracy: 0.5, "\(name): drawn there", line: line)
    }

    func testTheReadingPlaceOverATextSize() async throws {
        keepTextSize()
        for keys in [false, true] {
            TerminalPrefs.fontSize = 11.7
            let (vc, tv, _, write) = try bare(upright)
            if keys { post(UIResponder.keyboardWillChangeFrameNotification, vc, 300); try await land() }
            write(long(1...90) + "\r\nend")
            for up in [7, 1, 30, 60] {
                tv.scrollUp(lines: up); tv.layoutIfNeeded()
                let before = lowest(tv), name = "\(keys ? "keyboard, " : "")\(up) up, text \(before)"
                for size in [11.2, 8.2, 13.2] as [CGFloat] {
                    try await textSize(vc, size)
                    checkPlace(tv, before, "\(name): \(size)")
                    write("\r\nmore"); try await Task.sleep(nanoseconds: 20_000_000)
                    checkPlace(tv, before, "\(name): \(size), output")
                    try await textSize(vc, 11.7)
                    XCTAssertEqual("\(lowest(tv))", "\(before)", "\(name): back from \(size)")
                }
            }
        }
    }

    /// Every step down and up again, on the side too.
    func testTheReadingPlaceOverEveryTextSize() async throws {
        keepTextSize()
        for (shape, size) in [("upright", upright), ("side", side)] {
            TerminalPrefs.fontSize = 20
            let (vc, tv, _, write) = try bare(size)
            write(long(1...90) + "\r\nend")
            tv.scrollUp(lines: 40); tv.layoutIfNeeded()
            let before = lowest(tv), sizes = Array(stride(from: CGFloat(19.5), through: 8, by: -0.5))
            for s in sizes + sizes.reversed() {
                try await textSize(vc, s)
                checkPlace(tv, before, "\(shape) \(s)")
            }
        }
    }

    /// At the live screen it stays there; a full-screen program has no lines further up.
    func testATextSizeAtTheLiveScreen() async throws {
        keepTextSize()
        let (vc, tv, _, write) = try bare(upright)
        func checkLive(_ name: String, line: UInt = #line) {
            XCTAssertEqual(tv.contentOffset.y, tv.contentSize.height - tv.bounds.height, accuracy: tv.caretFrame.height, name, line: line)
            XCTAssertNil(tv.getTerminal().getScrollInvariantLine(row: tv.getTerminal().buffer.totalLinesTrimmed + tv.getTerminal().buffer.yDisp + tv.getTerminal().rows), name, line: line)
        }
        write(long(1...90) + "\r\nend")
        for size in [11.2, 8.2, 13.2, 11.7] as [CGFloat] {
            try await textSize(vc, size)
            checkLive("\(size)")
            write("\r\nmore"); checkLive("\(size), output")
        }
        write("\u{1b}[?1049h\u{1b}[Hfull")
        for size in [11.2, 13.2, 11.7] as [CGFloat] {
            try await textSize(vc, size)
            XCTAssertEqual(tv.contentOffset.y, 0, accuracy: 0.5, "full screen \(size)")
            XCTAssertEqual(tv.getTerminal().getLine(row: 0)?.translateToString(trimRight: true), "full", "\(size)")
        }
        write("\u{1b}[?1049l"); checkLive("back from it")
    }

    /// The lowest row shown over the bar is whole, and no more than the cut one is hidden.
    private func checkFoot(_ vc: TerminalHostVC, _ tv: TerminalView, _ bar: CGFloat, _ name: String, line: UInt = #line) {
        vc.view.layoutIfNeeded()
        let cell = tv.caretFrame.height, mask = tv.layer.mask?.frame
        let foot = min(bar, mask.map { tv.convert(CGPoint(x: 0, y: $0.maxY), to: vc.view).y } ?? .infinity)
        let rows = vc.view.convert(CGPoint(x: 0, y: foot), to: tv).y / cell
        XCTAssertEqual(rows, rows.rounded(), accuracy: 0.05, "\(name): the lowest row is whole", line: line)
        XCTAssertLessThan(bar - foot, cell - 0.5, "\(name): only the cut row is hidden", line: line)
        if let mask { XCTAssertEqual(mask.minY, tv.contentOffset.y, accuracy: 0.5, "\(name): nothing hidden at the top", line: line) }
    }

    func testTheLowestRowIsWholeFurtherUp() async throws {
        for (name, size, keys) in [("upright", upright, CGFloat(300)), ("side", side, 170)] {
            let plain = try bare(size).tv, cell = plain.caretFrame.height
            let pixel = (2 * cell - 1 / 3 - plain.bounds.height.truncatingRemainder(dividingBy: cell)).truncatingRemainder(dividingBy: cell)   // the lowest row a pixel short: not cut
            for more in Array(stride(from: CGFloat(0), to: 18, by: 3)) + [pixel] {
                let (vc, tv, bar, write) = try bare(CGSize(width: size.width, height: size.height + more)), name = "\(name)-\(Int(more))"
                write(text(120))
                for up in [1, 5, 200] {
                    tv.scrollUp(lines: up); tv.layoutIfNeeded()
                    checkFoot(vc, tv, bar.frame.minY, "\(name) \(up) up")
                    write("\r\nmore"); checkFoot(vc, tv, bar.frame.minY, "\(name) \(up) up, output")
                }
                post(UIResponder.keyboardWillChangeFrameNotification, vc, keys)
                XCTAssertNil(tv.layer.mask, "\(name): none while it slides")
                try await land()
                checkFoot(vc, tv, bar.frame.minY, "\(name) keyboard")
                // Short live text: the lift is less than what the keyboard covers.
                tv.scroll(toPosition: 1); tv.layoutIfNeeded()
                XCTAssertNil(tv.layer.mask, "\(name): none at the live screen")
                write("\u{1b}[2J\u{1b}[H" + Array(repeating: "short", count: tv.getTerminal().rows - 4).joined(separator: "\r\n"))
                tv.scrollUp(lines: 30); tv.layoutIfNeeded()
                XCTAssertLessThan(tv.transform.ty, 0, name)
                checkFoot(vc, tv, bar.frame.minY, "\(name) keyboard, short")
            }
        }
    }

    /// The cursor on an empty row under the text: that row is over the bar too. A hidden cursor doesn't count.
    func testTheCursorsRowOverTheKeyboard() async throws {
        let (vc, tv, bar, write) = try bare(CGSize(width: 402, height: 709))
        let rows = tv.getTerminal().rows, cell = tv.caretFrame.height
        /// The foot of the screen's row `row`, from 0.
        func foot(_ row: Int) -> CGFloat { tv.convert(CGPoint(x: 0, y: CGFloat(tv.getTerminal().buffer.yDisp + row + 1) * cell), to: vc.view).y }
        write(text(120))
        post(UIResponder.keyboardWillChangeFrameNotification, vc, 300); try await land()
        for under in [0, 1, 3] {
            write("\u{1b}[\(rows - 9);1H\u{1b}[J\u{1b}[\(rows - 9 + under);1H")   // the last text is on the row above
            XCTAssertEqual(foot(rows - 10 + under), bar.frame.minY - 8, accuracy: 0.5, "the cursor \(under + 1) under the text")
            write("\u{1b}[?25l")
            XCTAssertEqual(foot(rows - 11), bar.frame.minY - 8, accuracy: 0.5, "hidden: the text alone")
            write("\u{1b}[?25h")
            XCTAssertEqual(foot(rows - 10 + under), bar.frame.minY - 8, accuracy: 0.5, "shown again")
        }
        write("\u{1b}[5;1H")
        XCTAssertEqual(foot(rows - 11), bar.frame.minY - 8, accuracy: 0.5, "the cursor up in the text")
    }

    func testTheLastRowOverTheNumpad() async throws {
        let t = try turn()
        for upright in [true, false] {
            try await t.turn(upright: upright)
            try rows(t.vc).tv.feed(text: "\r\n" + text(120))
            try await t.keys()
            let keys = try XCTUnwrap(t.vc.keyboardInputView as? TerminalKeyboard), bar = try XCTUnwrap(t.vc.view.subviews.first { $0 is ShortcutBar })
            for hides in [false, true] {   // Hide Toolbar on the Numpad
                let name = "\(upright ? "upright" : "side")-\(hides ? "no-toolbar" : "toolbar")"
                keys.showNumpad(false, animated: false); try await t.wait()
                try checkBar(t.vc, bar.frame.minY, "\(name) letters")
                shot("keys-\(name)", t.w, over: keys)
                keys.settings.numpadHidesToolbar = hides
                keys.showNumpad(true, animated: false); try await t.wait()
                XCTAssertEqual(bar.isHidden, hides, name)
                try checkBar(t.vc, hides ? keys.convert(keys.bounds, to: t.vc.view).minY : bar.frame.minY, "\(name) numpad")
                shot("numpad-\(name)", t.w, over: keys)
            }
            try await t.keys()
        }
    }

    /// With no card to close nothing moves: the terminal is not laid out before it has its size.
    func testNoCardNoLayout() throws {
        let r = VoiceModeRig()
        let vc = TerminalHostVC(conn: SessionConnection(transport: SpyTransport(), session: r.voice.session), handle: TermHandle(voice: r.voice))
        vc.loadViewIfNeeded()
        XCTAssertEqual(vc.view.subviews.first { $0 is TerminalView }?.bounds.size, .zero)
    }

    /// #3333: the Interrupt button, its text and what "?" says about it.
    func testTheInterruptOnTheCard() async throws {
        for (name, size, text) in [("portrait", CGSize(width: 402, height: 700), UIContentSizeCategory.large), ("narrow", CGSize(width: 320, height: 480), .large),
                                   ("largest-text", CGSize(width: 402, height: 700), .accessibilityExtraExtraExtraLarge),
                                   ("landscape", CGSize(width: 874, height: 300), .large), ("landscape-largest", CGSize(width: 874, height: 300), .accessibilityExtraExtraExtraLarge)] {
            let r = VoiceModeRig(DchSession(name: "s", alias: "login tests", state: "working", agent: "claude"), ops: VoiceModeRig.stopOps)
            let vc = try terminal(r, size)
            windows.last?.traitOverrides.preferredContentSizeCategory = text
            try await Task.sleep(nanoseconds: 300_000_000); vc.view.layoutIfNeeded()
            await r.say("tell me which of the two builds it came from")
            await r.on(.title("Fix the flaky build")); await r.told(); await r.settle()
            let card = try XCTUnwrap(vc.voiceCard)
            func look(_ state: String) { vc.view.layoutIfNeeded(); check(card, "\(name) \(state)"); shot("interrupt-\(name)-\(state)", vc.view) }
            look("first")   // with the hint
            XCTAssertEqual(card.hintLabel.text, VoiceCard.hint + " " + VoiceCard.interruptHint)
            r.voice.showsHint = false; await r.settle(); look("button")
            XCTAssertFalse(card.actionButton.isHidden)
            XCTAssertEqual(card.actionButton.configuration?.title, "Interrupt")
            XCTAssertEqual(card.actionButton.accessibilityHint, "Stops the step it is on, so it answers now")
            card.actionButton.sendActions(for: .touchUpInside); card.actionButton.sendActions(for: .touchUpInside)
            await r.settle()
            XCTAssertEqual(r.requests, 1, "two quick taps")
            XCTAssertTrue(card.actionButton.isHidden)
            await r.stopped(.ok); await r.settle(); look("stopped")
            XCTAssertEqual(card.statusLabel.text, "Stopped. It answers now.")
        }
        let old = VoiceModeRig()
        XCTAssertEqual(VoiceCard(voice: old.voice) {}.hintLabel.text, VoiceCard.hint)
    }

    /// Send Again goes before Interrupt, Interrupt before Play; a tap does what the button says.
    func testWhatTheOneButtonDoes() async throws {
        let r = VoiceModeRig(DchSession(name: "s", state: "working", agent: "claude"), ops: VoiceModeRig.stopOps)
        let card = VoiceCard(voice: r.voice) {}
        var title: String? { card.actionButton.isHidden ? nil : card.actionButton.configuration?.title }
        await r.say("one"); await r.told(); let one = r.id
        await r.say("two"); await r.told()
        await r.on(.arrived(id: one), .reply(VoiceAnswer(text: "First.", offset: 1)), .answered(id: one, offset: 1))
        r.voice.stopSpeaking(); await r.settle()
        XCTAssertTrue(r.voice.playable)
        XCTAssertEqual(title, "Interrupt")
        r.voice.session.state = "idle"; await r.settle()
        XCTAssertEqual(title, "Play")
        XCTAssertNil(card.actionButton.accessibilityHint)
        r.voice.session.state = "working"   // not drawn yet: it still says Play
        card.actionButton.sendActions(for: .touchUpInside); await r.settle()
        XCTAssertEqual(r.asked, 0)
        XCTAssertEqual(r.sound.said.last, "First.")
        r.voice.stopSpeaking()
        await r.say("three"); await r.told(.unknown); await r.settle()
        XCTAssertEqual(title, "Send Again")
        card.actionButton.sendActions(for: .touchUpInside); await r.settle()
        XCTAssertEqual(r.asked, 0)
        XCTAssertEqual(r.sent.count, 4)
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
        // #3368: on its side, at the same text size, one line: two reached behind the keys.
        windows.last?.traitOverrides.verticalSizeClass = .compact
        try await Task.sleep(nanoseconds: 300_000_000)
        r.voice.release(); r.voice.press()
        vc.view.layoutIfNeeded()
        let low = try XCTUnwrap(vc.view.subviews.flatMap(\.subviews).compactMap { $0 as? UILabel }.last { $0.text == text })
        XCTAssertLessThan(low.bounds.height, 30)
        XCTAssertGreaterThanOrEqual(low.bounds.width, low.intrinsicContentSize.width - 0.5, "whole")
    }

    func testTheCardLiesOnTheNumpad() async throws {
        let r = VoiceModeRig(DchSession(name: "s", alias: "login tests", state: "idle", agent: "claude"))
        let vc = try terminal(r, CGSize(width: 402, height: 700))
        vc.toggleKeyboard()
        try await Task.sleep(nanoseconds: 800_000_000)
        let keys = try XCTUnwrap(vc.keyboardInputView as? TerminalKeyboard)
        r.voice.toggle(); r.hear("which port is it")
        try rows(vc).tv.feed(text: text(120))
        let grid = vc.terminalSize, bar = try XCTUnwrap(vc.view.subviews.first { $0 is ShortcutBar })
        for hides in [false, true] {   // Hide Toolbar on the Numpad
            keys.showNumpad(false, animated: false)
            keys.settings.numpadHidesToolbar = hides
            keys.showNumpad(true, animated: false)
            try await Task.sleep(nanoseconds: 800_000_000)
            vc.view.layoutIfNeeded()
            let card = try XCTUnwrap(vc.voiceCard)
            check(card, "numpad"); try checkLift(vc, "numpad \(hides)")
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

    /// #3367: a terminal at the foot of the screen, where the keyboard covers it: tall as upright, or as low as on its side.
    @MainActor private struct Turn {
        let r = VoiceModeRig(), handle: TermHandle, vc: TerminalHostVC, w: UIWindow, spy = SpyTransport()
        init(_ make: (VoiceModeRig, SpyTransport, TermHandle) throws -> TerminalHostVC) throws {
            handle = TermHandle(voice: r.voice)
            vc = try make(r, spy, handle)
            handle.vc = vc
            w = try XCTUnwrap(vc.view.window)
            // Part of a whole window, as in the app: the keyboard comes in the window's coordinates.
            let root = UIViewController()
            w.rootViewController = root
            w.frame = try XCTUnwrap(w.windowScene).screen.bounds
            root.addChild(vc); root.view.addSubview(vc.view); vc.didMove(toParent: root)
        }
        func wait() async throws { try await Task.sleep(nanoseconds: 900_000_000); vc.view.layoutIfNeeded() }
        func turn(upright: Bool, wait: Bool = true) async throws {
            let screen = w.bounds, height: CGFloat = upright ? 800 : 400   // 39 pt over the keys, as on a phone
            vc.view.frame = CGRect(x: 0, y: screen.maxY - height, width: screen.width, height: height)
            w.layoutIfNeeded()
            if wait { try await self.wait() }
        }
        var grids: [String] { spy.stream.resizes.map { "\($0.cols) \($0.rows)" } }
        func keys() async throws { vc.toggleKeyboard(); try await wait() }
        func card() async throws { r.voice.toggle(); try await wait() }
    }
    private func turn() throws -> Turn {
        try Turn { try terminal($0, CGSize(width: 402, height: 700), transport: $1, handle: $2) }
    }

    func testTheKeyboardIsBackWhenThePhoneIsTurnedUpright() async throws {
        var plain: [Bool: [String]] = [:]
        let bare = try turn()
        try await bare.turn(upright: false)
        for upright in [true, false] {
            bare.spy.stream.resizes.removeAll()
            try await bare.turn(upright: upright)
            plain[upright] = bare.grids
        }
        XCTAssertEqual(plain[true]?.count, 1)
        try await bare.turn(upright: true); try await bare.keys(); try await bare.turn(upright: false)
        XCTAssertTrue(bare.handle.keyboardShown, "with no card nothing lowers it")
        bare.vc.viewWillDisappear(false)
        let t = try turn()
        try await t.turn(upright: false); try await t.keys()
        try rows(t.vc).tv.feed(text: text(120))
        XCTAssertLessThan(t.vc.clipsRoom(), TerminalHostVC.voiceMinRoom)
        try await t.card()
        XCTAssertFalse(t.handle.keyboardShown)
        var shown: [Bool] = []
        let sub = t.handle.$keyboardShown.dropFirst().removeDuplicates().sink { shown.append($0) }
        defer { sub.cancel() }
        for upright in [true, false, true] {
            t.spy.stream.resizes.removeAll()
            shown = []
            try await t.turn(upright: upright)
            XCTAssertEqual(shown, [upright], "once")
            let card = try XCTUnwrap(t.vc.voiceCard), bar = try XCTUnwrap(t.vc.view.subviews.first { $0 is ShortcutBar })
            XCTAssertEqual(card.frame.maxY, bar.frame.minY, accuracy: 0.5)
            XCTAssertGreaterThanOrEqual(t.vc.clipsRoom(), TerminalHostVC.voiceMinRoom)
            if upright {
                let keys = try XCTUnwrap(t.vc.keyboardInputView)
                XCTAssertEqual(bar.frame.maxY, keys.convert(keys.bounds, to: t.vc.view).minY, accuracy: 1, "on the keys")
            }
            XCTAssertEqual(t.grids, plain[upright], "the grid, once, as without a card")
            try checkLift(t.vc, "turned, upright \(upright)")
        }
        XCTAssertEqual(t.r.voice.phase, .listening, "and the mic stays on")
        XCTAssertFalse(t.r.log.contains("mic cancel"))
        // Theirs again: put away now, it stays away after the card.
        try await t.keys()
        t.r.voice.close(); try await t.wait()
        XCTAssertFalse(t.handle.keyboardShown)
    }

    func testTheCardBringsBackOnlyTheKeyboardItLowered() async throws {
        // Closed before the card.
        var t = try turn()
        try await t.turn(upright: false); try await t.card()
        try await t.turn(upright: true)
        XCTAssertFalse(t.handle.keyboardShown, "it was closed")
        t.vc.viewWillDisappear(false)
        // Raised over the card, and closed by the person.
        t = try turn()
        try await t.turn(upright: false); try await t.keys(); try await t.card()
        try await t.keys(); XCTAssertTrue(t.handle.keyboardShown)
        try await t.keys(); XCTAssertFalse(t.handle.keyboardShown)
        try await t.turn(upright: true)
        XCTAssertFalse(t.handle.keyboardShown, "they closed it")
        t.vc.viewWillDisappear(false)
        // Raised over the card and lowered by a panel: that one's to bring back.
        t = try turn()
        try await t.turn(upright: false); try await t.keys(); try await t.card()
        try await t.keys()
        t.vc.showMenu(true); try await t.wait()
        XCTAssertFalse(t.handle.keyboardShown)
        try await t.turn(upright: true)
        XCTAssertFalse(t.handle.keyboardShown, "the panel's")
        t.vc.showMenu(false); try await t.wait()
        XCTAssertTrue(t.handle.keyboardShown)
        t.vc.viewWillDisappear(false)
        // Still on its side, a little taller: no room yet.
        t = try turn()
        try await t.turn(upright: false); try await t.keys(); try await t.card()
        t.vc.view.frame = t.vc.view.frame.inset(by: UIEdgeInsets(top: -20, left: 0, bottom: 0, right: 0)); t.w.layoutIfNeeded(); try await t.wait()
        XCTAssertFalse(t.handle.keyboardShown, "no room")
        t.r.voice.close(); try await t.wait()
        XCTAssertTrue(t.handle.keyboardShown, "the card closed: as ever")
        t.vc.viewWillDisappear(false)
    }

    /// What lies over the terminal keeps the keyboard down; it is back with the card's close, as ever.
    func testNoKeyboardUnderAnotherScreen() async throws {
        for over in ["panel", "drawer", "sheet"] {
            let t = try turn()
            t.handle.offersXray = true
            try await t.turn(upright: false); try await t.keys(); try await t.card()
            switch over {
            case "panel": t.vc.showMenu(true)
            case "drawer": t.handle.openDrawer()
            default: t.vc.present(UIViewController(), animated: false)
            }
            try await t.wait()
            try await t.turn(upright: true)
            XCTAssertFalse(t.handle.keyboardShown, over)
            switch over {
            case "panel": t.vc.showMenu(false)
            case "drawer": t.handle.drawerShown = false; t.handle.drawerClosed()
            default: t.vc.dismiss(animated: false)
            }
            try await t.wait()
            t.r.voice.close(); try await t.wait()
            XCTAssertTrue(t.handle.keyboardShown, over)
            t.vc.viewWillDisappear(false)
        }
    }

    /// The keyboard waits for the turn's end; a turn that queues nothing doesn't hold it for good.
    func testTheKeyboardWaitsForTheTurnsEnd() async throws {
        for queues in [true, false] {
            let t = try turn(), c = Coordinator(queues: queues)
            try await t.turn(upright: false); try await t.keys(); try await t.card()
            t.vc.viewWillTransition(to: CGSize(width: 402, height: 800), with: c)
            try await t.turn(upright: true)
            XCTAssertEqual(t.handle.keyboardShown, !queues)
            c.done?(c); try await t.wait()
            XCTAssertTrue(t.handle.keyboardShown)
            t.vc.viewWillDisappear(false)
        }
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

/// A turn whose end the test says.
private final class Coordinator: NSObject, UIViewControllerTransitionCoordinator {
    typealias Step = (UIViewControllerTransitionCoordinatorContext) -> Void
    let queues: Bool
    var done: Step?
    init(queues: Bool) { self.queues = queues }
    func animate(alongsideTransition animation: Step?, completion: Step?) -> Bool {
        if queues { done = completion }
        return queues
    }
    func animateAlongsideTransition(in view: UIView?, animation: Step?, completion: Step?) -> Bool { false }
    func notifyWhenInteractionEnds(_ handler: @escaping Step) {}
    func notifyWhenInteractionChanges(_ handler: @escaping Step) {}
    var isAnimated: Bool { true }
    var presentationStyle: UIModalPresentationStyle { .none }
    var initiallyInteractive: Bool { false }
    var isInterruptible: Bool { false }
    var isInteractive: Bool { false }
    var isCancelled: Bool { false }
    var transitionDuration: TimeInterval { 0 }
    var percentComplete: CGFloat { 0 }
    var completionVelocity: CGFloat { 0 }
    var completionCurve: UIView.AnimationCurve { .linear }
    func viewController(forKey key: UITransitionContextViewControllerKey) -> UIViewController? { nil }
    func view(forKey key: UITransitionContextViewKey) -> UIView? { nil }
    let containerView = UIView()
    var targetTransform: CGAffineTransform { .identity }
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
