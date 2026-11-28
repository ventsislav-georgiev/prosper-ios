import Combine
import XCTest
import Network
@testable import Prosper

/// Every key the user presses must reach the pty exactly once and in order, whatever
/// the link does in between: typed while stalled, while reattaching, while the queue
/// is still flushing, or handed back by a transport that couldn't put it on the wire.
@MainActor
final class SessionConnectionDeliveryTests: XCTestCase {

    private func make() -> (SessionConnection, DeliveryTransport) {
        let t = DeliveryTransport()
        let conn = SessionConnection(transport: t, session: DchSession(name: "t", alias: nil))
        conn.onBytes = { _ in }
        return (conn, t)
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 3,
                           _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { XCTFail("timed out waiting for: \(what)"); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Start and bring the first stream live (its first output opens it to input).
    private func startLive(_ conn: SessionConnection, _ t: DeliveryTransport) async throws -> DeliveryStream {
        conn.start(cols: 80, rows: 24)
        try await waitUntil("first attach") { t.streams.count == 1 }
        let s = t.streams[0]
        s.emit("$ ")
        try await waitUntil("connected") { conn.state == .connected }
        try await Task.sleep(nanoseconds: 50_000_000)   // let the loop consume that output
        return s
    }

    /// Drop the link and park the reattach, so the connection sits in `.stalled`.
    private func stall(_ s: DeliveryStream, _ conn: SessionConnection, _ t: DeliveryTransport) async throws {
        t.hold = true
        s.drop()
        try await waitUntil("stalled with the attach parked") { conn.state == .stalled && t.parked }
    }

    private func reattachLive(_ conn: SessionConnection, _ t: DeliveryTransport, index: Int) async throws -> DeliveryStream {
        t.release()
        try await waitUntil("reattach") { t.streams.count == index + 1 }
        let s = t.streams[index]
        s.emit("$ ")
        return s
    }

    func testBytesTypedWhileStalledArriveInOrderAfterReconnect() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        conn.send(Array("a".utf8)[...])
        XCTAssertEqual(s1.text, "a", "a live stream with nothing queued takes input directly")

        try await stall(s1, conn, t)
        conn.send(Array("b".utf8)[...])
        conn.send(Array("c".utf8)[...])
        XCTAssertEqual(conn.queuedByteCount, 2, "typed while stalled must be held, not dropped")

        t.release()
        try await waitUntil("reattach") { t.streams.count == 2 }
        let s2 = t.streams[1]
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(s2.text, "", "flushed before the new dch client showed it was in raw mode")

        conn.send(Array("d".utf8)[...])   // typed after reattach, before the flush
        s2.emit("$ ")
        try await waitUntil("flush") { s2.text == "bcd" }
        conn.send(Array("e".utf8)[...])
        XCTAssertEqual(s2.text, "bcde")
        XCTAssertEqual(s1.text, "a", "nothing may be written twice")
        XCTAssertEqual(conn.queuedByteCount, 0)
    }

    /// A stream that stops taking input part-way through the flush: what it refused and
    /// everything typed after stays in line, in order, for the next stream.
    func testSendsDuringAnInterruptedFlushKeepOrder() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        try await stall(s1, conn, t)
        for c in ["1", "2", "3"] { conn.send(Array(c.utf8)[...]) }

        t.release()
        try await waitUntil("reattach") { t.streams.count == 2 }
        let s2 = t.streams[1]
        s2.acceptLimit = 1
        s2.emit("$ ")
        try await waitUntil("partial flush") { s2.text == "1" }
        conn.send(Array("4".utf8)[...])
        XCTAssertEqual(s2.text, "1", "a send must not jump the queue")

        s2.drop()   // not held: reattaches straight away
        try await waitUntil("third attach") { t.streams.count == 3 }
        let s3 = t.streams[2]
        s3.emit("$ ")
        try await waitUntil("rest flushed") { s3.text == "234" }
    }

    /// The transport took the bytes, then reported they never reached the socket. They
    /// go back in line ahead of anything typed after them.
    func testBytesTheTransportCouldNotSendAreRequeuedFirst() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        conn.send(Array("a".utf8)[...])
        XCTAssertEqual(s1.text, "a")

        s1.accepting = false
        s1.bounce(.bytes(Array("a".utf8)))   // NWConnection: send failed before the kernel
        conn.send(Array("b".utf8)[...])      // refused by the dead stream → queued
        t.hold = true
        s1.drop()
        try await waitUntil("stalled") { t.parked }
        XCTAssertEqual(conn.queuedByteCount, 2)

        let s2 = try await reattachLive(conn, t, index: 1)
        try await waitUntil("flush") { s2.text == "ab" }
    }

    func testQueueClearsOnClose() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        try await stall(s1, conn, t)
        conn.send(Array("x".utf8)[...])
        XCTAssertEqual(conn.queuedByteCount, 1)

        conn.close()
        XCTAssertEqual(conn.queuedByteCount, 0)
        conn.send(Array("y".utf8)[...])
        XCTAssertEqual(conn.queuedByteCount, 0, "a closed session queues nothing")

        // The attach that was in flight must not come back to life.
        t.release()
        try await waitUntil("parked attach returned") { t.streams.count == 2 }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(t.streams[1].closed, "attach finished after close left a live connection")
        XCTAssertEqual(t.streams[1].sent, [])
    }

    func testQueueClearsWhenTheSessionEnds() async throws {
        let (conn, t) = make()
        conn.start(cols: 80, rows: 24)
        try await waitUntil("attach") { t.streams.count == 1 }
        conn.send(Array("x".utf8)[...])   // before the session showed output: held
        XCTAssertEqual(conn.queuedByteCount, 1)

        t.streams[0].exit()
        try await waitUntil("ended") { conn.state == .ended }
        XCTAssertEqual(conn.queuedByteCount, 0)
        conn.send(Array("z".utf8)[...])
        XCTAssertEqual(conn.queuedByteCount, 0)
    }

    /// #223: once the backoff gives up, `retry()` runs the attach loop again and the
    /// session comes back live; in any other state it does nothing.
    func testRetryAfterFailedReattaches() async throws {
        let t = DeliveryTransport()
        let conn = SessionConnection(transport: t, session: DchSession(name: "t", alias: nil),
                                     backoff: BackoffPolicy(maxAttempts: 0))
        conn.onBytes = { _ in }
        let s1 = try await startLive(conn, t)
        conn.retry()
        XCTAssertEqual(t.streams.count, 1, "retry while connected must not attach again")

        s1.drop()
        try await waitUntil("failed") { if case .failed = conn.state { true } else { false } }
        XCTAssertEqual(t.streams.count, 1)

        conn.retry()
        try await waitUntil("reattach") { t.streams.count == 2 }
        let s2 = t.streams[1]
        s2.emit("$ ")
        try await waitUntil("connected") { conn.state == .connected }
        conn.send(Array("a".utf8)[...])
        try await waitUntil("live input") { s2.text == "a" }

        conn.close()
        conn.retry()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(t.streams.count, 2, "retry after close must stay closed")
    }

    /// OQ-13 (a): while `.failed` the terminal is dimmed and refuses the keyboard; the
    /// retry that brings it back re-enables it.
    func testFailedTerminalRefusesKeyboardUntilRetry() async throws {
        let t = DeliveryTransport()
        let conn = SessionConnection(transport: t, session: DchSession(name: "t", alias: nil),
                                     backoff: BackoffPolicy(maxAttempts: 0))
        let vc = TerminalHostVC(conn: conn, handle: TermHandle())
        vc.loadViewIfNeeded()
        let s1 = try await startLive(conn, t)
        XCTAssertTrue(vc.keyboardInputEnabled)

        s1.drop()
        try await waitUntil("failed") { if case .failed = conn.state { true } else { false } }
        XCTAssertFalse(vc.keyboardInputEnabled, "a failed session must refuse the keyboard")
        XCTAssertLessThan(vc.view.subviews.first?.alpha ?? 1, 1, "a failed terminal is dimmed")

        let tv = try XCTUnwrap(vc.view.subviews.first)
        let bar = try XCTUnwrap(vc.view.subviews.lazy.compactMap { $0 as? ShortcutBar }.first)
        vc.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        vc.view.layoutIfNeeded()   // the caps join the bar's rows on its first layout
        let caps = Self.caps(in: bar)
        XCTAssertFalse(caps.isEmpty)
        XCTAssertTrue(tv.accessibilityTraits.contains(.notEnabled))
        XCTAssertLessThan(bar.alpha, 1)
        XCTAssertFalse(bar.isUserInteractionEnabled)
        XCTAssertTrue(caps.allSatisfy { $0.accessibilityTraits.contains(.notEnabled) },
                      "VoiceOver must read the bar keys as dimmed")

        conn.retry()
        XCTAssertTrue(vc.keyboardInputEnabled, "retry re-enables input")
        XCTAssertEqual(tv.alpha, 1)
        XCTAssertFalse(tv.accessibilityTraits.contains(.notEnabled))
        XCTAssertEqual(bar.alpha, 1)
        XCTAssertTrue(bar.isUserInteractionEnabled)
        XCTAssertFalse(caps.contains { $0.accessibilityTraits.contains(.notEnabled) })
        conn.close()
    }

    private static func caps(in v: UIView) -> [KeyCapButton] {
        v.subviews.flatMap { ($0 as? KeyCapButton).map { [$0] } ?? caps(in: $0) }
    }

    /// The outbox depends on it: a drop the backoff is still working on keeps the keyboard.
    func testKeyboardStaysOnWhileStalledOrReconnecting() async throws {
        let (conn, t) = make()
        let vc = TerminalHostVC(conn: conn, handle: TermHandle())
        vc.loadViewIfNeeded()
        let s1 = try await startLive(conn, t)
        try await stall(s1, conn, t)
        XCTAssertTrue(vc.keyboardInputEnabled, "stalled must keep the keyboard")
        vc.applyInputState(.reconnecting(attempt: 2))
        XCTAssertTrue(vc.keyboardInputEnabled, "reconnecting must keep the keyboard")
        conn.close()
    }

    /// OQ-13 (a) backstop: what is sent while `.failed` is dropped, not held for the
    /// stream a retry brings up.
    func testSendWhileFailedIsNotDeliveredAfterRetry() async throws {
        let t = DeliveryTransport()
        let conn = SessionConnection(transport: t, session: DchSession(name: "t", alias: nil),
                                     backoff: BackoffPolicy(maxAttempts: 0))
        conn.onBytes = { _ in }
        let s1 = try await startLive(conn, t)
        s1.drop()
        try await waitUntil("failed") { if case .failed = conn.state { true } else { false } }
        conn.send(Array("x".utf8)[...])

        conn.retry()
        try await waitUntil("reattach") { t.streams.count == 2 }
        let s2 = t.streams[1]
        s2.emit("$ ")
        try await waitUntil("connected") { conn.state == .connected }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(s2.text, "", "input sent while failed must not reach the retried stream")
        conn.close()
    }

    /// The Insert sheet keeps its text while the session is failed: Retry replaces both
    /// send buttons and a line says why; they come back once input is accepted.
    func testInsertSheetHoldsWhileFailed() throws {
        let accepts = CurrentValueSubject<Bool, Never>(true)
        var retried = 0
        let vc = InsertTextVC(accepts: accepts.eraseToAnyPublisher(), onRetry: { retried += 1 }) { _, _ in }
        vc.loadViewIfNeeded()
        let items = try XCTUnwrap(vc.navigationItem.rightBarButtonItems)
        XCTAssertEqual(visibleTitles(vc), ["Insert & Send", "Insert"])
        XCTAssertNil(vc.navigationItem.prompt)

        accepts.send(false)
        assertSameItems(vc, items)
        let retry = try XCTUnwrap(items.first { $0.title == "Retry" })
        XCTAssertEqual(visibleTitles(vc), ["Retry"],
                       "a failed session must not take the text")
        XCTAssertNotNil(vc.navigationItem.prompt)
        XCTAssertNotNil(vc.navigationItem.leftBarButtonItem, "Cancel stays")
        _ = (retry.target as? NSObject)?.perform(retry.action)
        XCTAssertEqual(retried, 1)

        accepts.send(true)
        assertSameItems(vc, items)
        XCTAssertEqual(visibleTitles(vc), ["Insert & Send", "Insert"],
                       "retry brings sending back")
        XCTAssertNil(vc.navigationItem.prompt)
    }

    /// Titles of the right items on show; hidden ones take no room in the bar.
    private func visibleTitles(_ vc: UIViewController) -> [String?]? {
        vc.navigationItem.rightBarButtonItems?.filter { !$0.isHidden }.map(\.title)
    }

    /// The right items are set once: re-assigning them stops iOS drawing the prompt.
    private func assertSameItems(_ vc: UIViewController, _ items: [UIBarButtonItem],
                                 file: StaticString = #filePath, line: UInt = #line) {
        let now = vc.navigationItem.rightBarButtonItems ?? []
        XCTAssertTrue(now.count == items.count && zip(now, items).allSatisfy { $0 === $1 },
                      "rightBarButtonItems was re-assigned", file: file, line: line)
    }

    /// The terminal wires its Insert sheet to the connection: opened while failed it
    /// shows only Retry, and that Retry reattaches the session.
    func testInsertKeyWhileFailedOpensASheetWiredToTheConnection() async throws {
        let t = DeliveryTransport()
        let conn = SessionConnection(transport: t, session: DchSession(name: "t", alias: nil),
                                     backoff: BackoffPolicy(maxAttempts: 0))
        let vc = TerminalHostVC(conn: conn, handle: TermHandle())
        let win = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        win.rootViewController = vc
        win.makeKeyAndVisible()
        defer { win.isHidden = true }
        let s1 = try await startLive(conn, t)
        s1.drop()
        try await waitUntil("failed") { if case .failed = conn.state { true } else { false } }

        let bar = try XCTUnwrap(vc.view.subviews.lazy.compactMap { $0 as? ShortcutBar }.first)
        bar.onKey?(ShortcutKey(id: "insert", label: "insert", kind: .insertText))
        let nav = try XCTUnwrap(vc.presentedViewController as? UINavigationController)
        let sheet = try XCTUnwrap(nav.viewControllers.first as? InsertTextVC)
        sheet.loadViewIfNeeded()
        let items = try XCTUnwrap(sheet.navigationItem.rightBarButtonItems)
        let retry = try XCTUnwrap(items.first { $0.title == "Retry" })
        XCTAssertEqual(visibleTitles(sheet), ["Retry"],
                       "the sheet must follow the failed connection")

        _ = (retry.target as? NSObject)?.perform(retry.action)
        try await waitUntil("retry reattaches") { t.streams.count == 2 }
        assertSameItems(sheet, items)
        XCTAssertEqual(visibleTitles(sheet), ["Insert & Send", "Insert"])
        vc.dismiss(animated: false)
        conn.close()
    }

    /// A bar rebuilt while input is refused (Edit stays open while failed) keeps its
    /// caps read as dimmed.
    func testReloadedBarKeepsCapsDisabled() {
        let bar = ShortcutBar()
        bar.frame = CGRect(x: 0, y: 0, width: 402, height: 86)
        bar.capsEnabled = false
        bar.reload()
        bar.layoutIfNeeded()
        let caps = Self.caps(in: bar)
        XCTAssertFalse(caps.isEmpty)
        XCTAssertTrue(caps.allSatisfy { $0.accessibilityTraits.contains(.notEnabled) },
                      "a rebuilt bar must keep the caps dimmed")
    }

    func testRetryAfterCloseWhileFailedStaysFailed() async throws {
        let t = DeliveryTransport()
        let conn = SessionConnection(transport: t, session: DchSession(name: "t", alias: nil),
                                     backoff: BackoffPolicy(maxAttempts: 0))
        conn.onBytes = { _ in }
        let s1 = try await startLive(conn, t)
        s1.drop()
        try await waitUntil("failed") { if case .failed = conn.state { true } else { false } }

        conn.close()
        conn.retry()
        if case .failed = conn.state {} else { XCTFail("retry after close moved the state to \(conn.state)") }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(t.streams.count, 1, "closed session must not reattach")
    }

    func testRetryRestartsTheBackoffCount() async throws {
        let t = DeliveryTransport()
        let conn = SessionConnection(transport: t, session: DchSession(name: "t", alias: nil),
                                     backoff: BackoffPolicy(base: [0], cap: 0, maxAttempts: 2))
        conn.onBytes = { _ in }
        let s1 = try await startLive(conn, t)
        t.failAttaches = true
        s1.drop()
        try await waitUntil("failed") { if case .failed = conn.state { true } else { false } }
        XCTAssertEqual(t.calls, 3, "first attach + maxAttempts failing reattaches")

        conn.retry()
        try await waitUntil("failed again") { t.calls == 6 && { if case .failed = conn.state { true } else { false } }() }
        XCTAssertEqual(t.calls, 6, "retry gets the full 1 + maxAttempts again, no attach succeeding in between")
    }

    /// #284 QA #90: past the cap the NEWEST frames are refused; the oldest that fit arrive
    /// intact, none cut, so what runs is a prefix of what was typed.
    func testCapKeepsTheOldestWholeFrames() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        try await stall(s1, conn, t)
        let all = (0..<70_000).map { UInt8($0 % 251) }
        stride(from: 0, to: all.count, by: 1000).forEach {
            conn.send(all[$0..<min($0 + 1000, all.count)])
        }
        let kept = SessionConnection.outboxCap / 1000 * 1000   // 65 whole frames
        XCTAssertEqual(conn.queuedByteCount, kept)

        let s2 = try await reattachLive(conn, t, index: 1)
        try await waitUntil("flush") { s2.bytes.count == kept }
        XCTAssertEqual(s2.bytes, Array(all.prefix(kept)))
        XCTAssertTrue(s2.sent.allSatisfy { if case .bytes(let b) = $0 { b.count == 1000 } else { false } },
                      "a frame was cut")
    }

    /// #284 QA #90 probe C1: offline, "echo rm -rf *" + Return, then a paste that fills
    /// the cap. Evicting the oldest frames ran `rm -rf *` on reconnect. Now the paste is
    /// refused, every key after it too, and only the typed line runs.
    func testAPasteThatFillsTheCapNeverEvictsTheTypedLine() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        try await stall(s1, conn, t)
        let line = "echo rm -rf *\r"
        line.utf8.forEach { conn.send([$0][...]) }
        let wrap = TerminalMath.pasteBytes("").count
        conn.send(TerminalMath.pasteBytes(String(repeating: "a", count: SessionConnection.outboxCap - wrap))[...])
        XCTAssertEqual(conn.queuedByteCount, line.utf8.count, "the typed line lost keys, or the paste queued")
        XCTAssertEqual(conn.notice, SessionConnection.pasteLost)
        conn.send(Array("x".utf8)[...])
        XCTAssertEqual(conn.notice, SessionConnection.typedLost, "keys lost behind a lost paste were not told")
        XCTAssertEqual(conn.queuedByteCount, line.utf8.count, "a key queued behind the lost paste")
        conn.send(Array("y".utf8)[...])
        XCTAssertEqual(conn.notice, SessionConnection.typedLost, "the next key cleared the notice")

        let s2 = try await reattachLive(conn, t, index: 1)
        try await waitUntil("flush") { conn.queuedByteCount == 0 }
        XCTAssertEqual(s2.text, line)
        conn.send(Array("z".utf8)[...])
        XCTAssertEqual(s2.text, line + "z", "input still refused after the flush")
        try await stall(s2, conn, t)
        conn.send(Array("w".utf8)[...])
        XCTAssertEqual(conn.queuedByteCount, 1, "typing does not queue again")
    }

    /// #284: a hand-back that overflows a full queue is kept (it is the oldest); the
    /// NEWEST whole frames go from the end, and later keys are refused until the flush.
    func testRequeueOverflowKeepsTheHandBackAndDropsTheNewest() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        try await stall(s1, conn, t)
        let frame = Array(repeating: UInt8(ascii: "q"), count: 1000)
        for _ in 0..<65 { conn.send(frame[...]) }
        conn.send(Array("xy".utf8)[...])
        XCTAssertEqual(conn.queuedByteCount, 65_002)
        XCTAssertNil(conn.notice)

        let handBack = Array(repeating: UInt8(ascii: "h"), count: 1000)
        s1.bounce(.bytes(handBack))
        try await waitUntil("hand-back") { conn.queuedByteCount != 65_002 }
        XCTAssertEqual(conn.queuedByteCount, 65_000, "not the hand-back plus 64 whole frames")
        XCTAssertEqual(conn.notice, SessionConnection.typedLost)
        conn.send(Array("k".utf8)[...])
        XCTAssertEqual(conn.queuedByteCount, 65_000, "a key queued behind the gap")

        let s2 = try await reattachLive(conn, t, index: 1)
        try await waitUntil("flush") { conn.queuedByteCount == 0 }
        XCTAssertEqual(s2.bytes, handBack + Array(repeating: UInt8(ascii: "q"), count: 64_000))
        XCTAssertTrue(s2.sent.allSatisfy { if case .bytes(let b) = $0 { b.count == 1000 } else { false } },
                      "a frame was cut")
    }

    /// #229: a paste over the cap, sent while offline, is refused up front with a notice.
    /// Queued, it could only survive until the next frame behind it, then vanish silently.
    /// #284: the keys after it are refused too, until the flush: run without the paste,
    /// they are not what the user meant.
    func testPasteOverTheCapWhileOfflineIsRefusedWithANotice() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        try await stall(s1, conn, t)
        conn.send(Array("x".utf8)[...])
        let paste = TerminalMath.pasteBytes(String(repeating: "echo hi\n", count: 9000))
        XCTAssertGreaterThan(paste.count, SessionConnection.outboxCap)
        conn.send(paste[...])
        XCTAssertEqual(conn.queuedByteCount, 1, "over-cap paste was queued (or evicted what was)")
        XCTAssertEqual(conn.notice, "Paste too large to send while offline (71 KB)")

        conn.send(Array("y".utf8)[...])
        XCTAssertEqual(conn.queuedByteCount, 1, "a key queued behind the refused paste")
        XCTAssertEqual(conn.notice, SessionConnection.typedLost)
        let s2 = try await reattachLive(conn, t, index: 1)
        try await waitUntil("flush") { s2.text == "x" && conn.queuedByteCount == 0 }
        conn.send(Array("z".utf8)[...])
        XCTAssertEqual(s2.text, "xz", "input still refused after the flush")
    }

    /// A paste just under the cap, queued during a stall, arrives whole with its brackets.
    func testPasteJustUnderTheCapArrivesWholeWithItsBrackets() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        try await stall(s1, conn, t)
        let wrap = TerminalMath.pasteBytes("").count
        let paste = TerminalMath.pasteBytes(String(repeating: "a", count: SessionConnection.outboxCap - wrap))
        XCTAssertEqual(paste.count, SessionConnection.outboxCap)
        conn.send(paste[...])
        XCTAssertEqual(conn.queuedByteCount, paste.count)
        XCTAssertNil(conn.notice)

        let s2 = try await reattachLive(conn, t, index: 1)
        try await waitUntil("flush") { s2.bytes.count == paste.count }
        XCTAssertEqual(Array(s2.bytes.prefix(6)), Array("\u{1b}[200~".utf8), "paste opener lost")
        XCTAssertEqual(s2.bytes, paste)
    }

    /// #262 QA #79, #284: a key typed offline past the cap no longer pushes out the
    /// queued paste; the key is refused and that is told, sticky past the next key.
    func testKeysPastTheCapBehindAPasteAreRefusedWithANotice() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        try await stall(s1, conn, t)
        let wrap = TerminalMath.pasteBytes("").count
        let paste = TerminalMath.pasteBytes(String(repeating: "a", count: SessionConnection.outboxCap - wrap))
        conn.send(paste[...])
        XCTAssertNil(conn.notice)

        conn.send(Array("k".utf8)[...])
        XCTAssertEqual(conn.queuedByteCount, paste.count, "the paste was evicted")
        XCTAssertEqual(conn.notice, SessionConnection.typedLost, "the key vanished silently")
        conn.send(Array("l".utf8)[...])
        XCTAssertEqual(conn.notice, SessionConnection.typedLost, "the next key cleared the notice")
        let s2 = try await reattachLive(conn, t, index: 1)
        try await waitUntil("flush") { s2.bytes.count == paste.count }
        XCTAssertEqual(s2.bytes, paste)
    }

    /// #271 QA #81, #284: keys past the cap (a frame `lostNotice` keeps silent) are
    /// refused, told once, sticky past the next key; the queued arrows stay.
    func testKeysEvictedByTheCapShowTheTypedLostNotice() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        try await stall(s1, conn, t)
        let arrows = Array(Array(repeating: Array("\u{1b}[A".utf8), count: SessionConnection.outboxCap / 3).joined())
        XCTAssertNil(SessionConnection.lostNotice(for: .bytes(arrows)), "precondition: a silent frame")
        conn.send(arrows[...])
        XCTAssertNil(conn.notice)

        conn.send(Array("ab".utf8)[...])
        XCTAssertEqual(conn.queuedByteCount, arrows.count, "the arrows were evicted, or the keys queued")
        XCTAssertEqual(conn.notice, SessionConnection.typedLost, "the keys vanished silently")
        conn.send(Array("c".utf8)[...])
        XCTAssertEqual(conn.notice, SessionConnection.typedLost, "the next key cleared the notice")
        let s2 = try await reattachLive(conn, t, index: 1)
        try await waitUntil("flush") { s2.bytes.count == arrows.count }
        XCTAssertEqual(s2.bytes, arrows)
    }

    /// #262 QA #79 probe b, on the real wire: clipboard text carrying ESC[201~ reaches
    /// the host as ONE bracketed frame whose only closer is the last six bytes, so
    /// nothing after the injected closer runs.
    func testInjectedPasteCloserNeverReachesTheWire() async throws {
        let (s1, host, listener) = try await loopbackStream(on: DispatchQueue(label: "t.conn"))
        defer { listener.cancel() }
        let (conn, t) = make()
        t.prepared = [s1]
        conn.start(cols: 80, rows: 24)
        try await waitUntil("live on the prompt") { conn.state == .connected }
        try await Task.sleep(nanoseconds: 100_000_000)

        conn.send(TerminalMath.pasteBytes("a \u{1b}[201~ rm -rf x\r")[...])
        try await waitUntil("paste on the wire") { !host.input.isEmpty }
        let close = SessionConnection.pasteClose
        XCTAssertEqual(host.input, [SessionConnection.pasteOpen + Array("a [201~ rm -rf x\r".utf8) + close])
        let frame = try XCTUnwrap(host.input.first)
        XCTAssertEqual(frame.firstRange(of: close)?.lowerBound, frame.count - close.count,
                       "an injected closer reached the host: it runs what follows")
        conn.close()
    }

    /// Live with nothing queued, the cap does not apply: an over-cap paste streams.
    func testPasteOverTheCapStreamsWhenLive() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        let paste = TerminalMath.pasteBytes(String(repeating: "echo hi\n", count: 9000))
        conn.send(paste[...])
        XCTAssertEqual(s1.bytes, paste)
        XCTAssertNil(conn.notice)
    }

    /// QA #9: the link flaps twice. Stream A hands back a and b; stream B takes a, dies
    /// before b and hands a back. a must go back ahead of b: the next stream sees "ab".
    func testHandBackAfterAPartialFlushGoesToTheFront() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        conn.send(Array("a".utf8)[...]); conn.send(Array("b".utf8)[...])
        XCTAssertEqual(s1.text, "ab")

        s1.accepting = false
        s1.bounce(.bytes(Array("a".utf8))); s1.bounce(.bytes(Array("b".utf8)))
        try await stall(s1, conn, t)
        try await waitUntil("both handed back") { conn.queuedByteCount == 2 }

        t.release()
        try await waitUntil("reattach") { t.streams.count == 2 }
        let s2 = t.streams[1]
        s2.acceptLimit = 1
        s2.emit("$ ")
        try await waitUntil("partial flush") { s2.text == "a" }
        s2.bounce(.bytes(Array("a".utf8)))   // B never got "a" onto the wire
        try await waitUntil("a handed back") { conn.queuedByteCount == 2 }
        s2.drop()

        try await waitUntil("third attach") { t.streams.count == 3 }
        let s3 = t.streams[2]
        s3.emit("$ ")
        try await waitUntil("flush") { s3.text.count == 2 }
        XCTAssertEqual(s3.text, "ab", "handed-back frames reordered")
    }

    /// #230: ProsperStream's 1 s close failsafe can end stream A before its hand-back
    /// arrives. Once stream B has taken the user's next key, A's late hand-back can't go
    /// ahead of it any more; sent behind it the host would see "ka". It is dropped with a
    /// sticky notice: the typed one for a keystroke (#289), the paste one for a paste.
    func testLateHandBackFromAnOlderStreamIsDroppedOnceTheNextStreamSent() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        conn.send(Array("a".utf8)[...])
        XCTAssertEqual(s1.text, "a")
        try await stall(s1, conn, t)          // A ends with "a"'s completion still pending
        let s2 = try await reattachLive(conn, t, index: 1)
        try await Task.sleep(nanoseconds: 50_000_000)
        conn.send(Array("k".utf8)[...])
        XCTAssertEqual(s2.text, "k")

        s1.bounce(.bytes(Array("a".utf8)))   // A's late hand-back
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(s2.text, "k", "late hand-back sent behind newer input")
        XCTAssertEqual(conn.queuedByteCount, 0)
        XCTAssertEqual(conn.notice, SessionConnection.typedLost, "a dropped keystroke vanished silently")
        conn.send(Array("m".utf8)[...])
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(conn.notice, SessionConnection.typedLost, "the next key cleared the typed-lost notice")

        let paste = TerminalMath.pasteBytes("echo hi\n")
        s1.bounce(.bytes(paste))
        try await waitUntil("paste notice") { conn.notice == SessionConnection.pasteLost }
        XCTAssertEqual(conn.notice, "Paste lost in reconnect, paste again")
        conn.send(Array("l".utf8)[...])
        XCTAssertEqual(s2.text, "kml")
        XCTAssertEqual(conn.notice, "Paste lost in reconnect, paste again",
                       "typing on cleared the lost-paste notice before the user could read it")
    }

    /// #241 QA #63: a paste whose closer came after `pasteWaitMax` left as two frames. A
    /// lone closer handed back after the next stream sent is dropped silently: zsh ended
    /// paste mode on KEYTIMEOUT, and a stray ESC[201~ rings the bell and inserts "~".
    func testLateLonePasteCloserIsDroppedSilently() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        let open = SessionConnection.pasteOpen, body = Array("echo hi\n".utf8)
        let close: [UInt8] = [27, 91, 50, 48, 49, 126]   // ESC[201~
        try await stall(s1, conn, t)
        s1.bounce(.bytes(open))               // handed back in time
        s1.bounce(.bytes(body))
        let s2 = try await reattachLive(conn, t, index: 1)
        try await waitUntil("flush") { s2.sent.count == 2 }

        s1.bounce(.bytes(close))              // late: after the failsafe, s2 already sent
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(s2.sent, [.bytes(open), .bytes(body)], "late lone closer resent")
        XCTAssertEqual(conn.queuedByteCount, 0)
        XCTAssertNil(conn.notice)
    }

    /// #289: a late-dropped key is told, but leaves `lossy` unset on purpose: nothing
    /// queued is behind a gap, so the next key typed offline still queues and arrives.
    func testLateDroppedKeyLeavesInputOpen() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        conn.send(Array("a".utf8)[...])
        try await stall(s1, conn, t)
        let s2 = try await reattachLive(conn, t, index: 1)
        try await Task.sleep(nanoseconds: 50_000_000)
        conn.send(Array("k".utf8)[...])
        s1.bounce(.bytes(Array("a".utf8)))   // A's late hand-back, dropped
        try await waitUntil("typed notice") { conn.notice == SessionConnection.typedLost }

        try await stall(s2, conn, t)
        conn.send(Array("l".utf8)[...])
        XCTAssertEqual(conn.queuedByteCount, 1, "a key refused after a late drop")
        let s3 = try await reattachLive(conn, t, index: 2)
        try await waitUntil("flush") { s3.text == "l" }
    }

    /// #284: a hand-back over the cap on its own (a live paste that streamed, then came
    /// back) is kept whole; only the keys queued behind it go.
    func testOverCapHandBackIsKeptItself() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        let paste = TerminalMath.pasteBytes(String(repeating: "echo hi\n", count: 9000))
        conn.send(paste[...])
        XCTAssertEqual(s1.bytes, paste)
        try await stall(s1, conn, t)
        conn.send(Array("x".utf8)[...])
        s1.bounce(.bytes(paste))
        try await waitUntil("hand-back") { conn.queuedByteCount != 1 }
        XCTAssertEqual(conn.queuedByteCount, paste.count, "the hand-back itself was evicted")
        XCTAssertEqual(conn.notice, SessionConnection.typedLost)
        let s2 = try await reattachLive(conn, t, index: 1)
        try await waitUntil("flush") { conn.queuedByteCount == 0 }
        XCTAssertEqual(s2.sent, [.bytes(paste)])
    }

    /// #284: a flush cut short by a dying stream leaves the gap still queued, so the
    /// queue stays `lossy`: a key typed then is refused, not queued behind the gap.
    func testPartialFlushKeepsTheQueueLossy() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        try await stall(s1, conn, t)
        for c in ["1", "2", "3"] { conn.send(Array(c.utf8)[...]) }
        conn.send(TerminalMath.pasteBytes(String(repeating: "echo hi\n", count: 9000))[...])   // refused: lossy
        XCTAssertEqual(conn.queuedByteCount, 3)

        t.release()
        try await waitUntil("reattach") { t.streams.count == 2 }
        let s2 = t.streams[1]
        s2.acceptLimit = 1
        s2.emit("$ ")
        try await waitUntil("partial flush") { s2.text == "1" }
        conn.send(Array("4".utf8)[...])
        XCTAssertEqual(conn.queuedByteCount, 2, "a key queued behind the gap after a partial flush")
        s2.drop()
        try await waitUntil("third attach") { t.streams.count == 3 }
        let s3 = t.streams[2]
        s3.emit("$ ")
        try await waitUntil("rest flushed") { s3.text == "23" }
    }

    /// SwiftTerm's paste is three sends: opener, text, closer. They leave as ONE frame.
    func testSwiftTermPasteGoesOutAsOneFrame() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        let open = SessionConnection.pasteOpen, body = Array("echo hi\n".utf8), close = SessionConnection.pasteClose
        for f in [open, body] { conn.send(f[...]) }
        XCTAssertEqual(s1.sent, [], "an open paste went out before its closer")
        conn.send(close[...])
        conn.send(Array("k".utf8)[...])
        XCTAssertEqual(s1.sent, [.bytes(open + body + close), .bytes(Array("k".utf8))])
    }

    /// A closer that never comes: after `pasteWaitMax` the held bytes go out as they are.
    func testAPasteWithNoCloserGoesOutAfterTheWait() async throws {
        let old = SessionConnection.pasteWaitMax
        SessionConnection.pasteWaitMax = .milliseconds(100)
        defer { SessionConnection.pasteWaitMax = old }
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        let open = SessionConnection.pasteOpen, body = Array("echo hi\n".utf8)
        conn.send(open[...]); conn.send(body[...])
        XCTAssertEqual(s1.sent, [])
        try await waitUntil("held bytes released") { s1.sent.count == 1 }
        XCTAssertEqual(s1.sent, [.bytes(open + body)])
        conn.send(Array("k".utf8)[...])
        XCTAssertEqual(s1.sent, [.bytes(open + body), .bytes(Array("k".utf8))])
    }

    /// An image paste behind a held text paste does not jump it.
    func testClipboardFlushesAHeldPasteFirst() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        let png = Data([0x89, 0x50, 0x4e, 0x47])
        conn.send(SessionConnection.pasteOpen[...])
        conn.putClipboard(png)
        XCTAssertEqual(s1.sent, [.bytes(SessionConnection.pasteOpen), .clipboard(png)])
    }

    func testOpensPasteUntilTheCloser() {
        let open = SessionConnection.pasteOpen, close = SessionConnection.pasteClose, body = Array("ls\n".utf8)
        XCTAssertTrue(SessionConnection.opensPaste(open))
        XCTAssertTrue(SessionConnection.opensPaste(open + body))
        XCTAssertFalse(SessionConnection.opensPaste(open + body + close))
        XCTAssertFalse(SessionConnection.opensPaste(TerminalMath.pasteBytes("ls", thenEnter: true)))
        XCTAssertFalse(SessionConnection.opensPaste(body), "plain text is no paste")
        XCTAssertFalse(SessionConnection.opensPaste(close), "a lone closer opens nothing")
        XCTAssertFalse(SessionConnection.opensPaste([]))
    }

    /// #253 QA #75 (#251 QA #73): the link drops with SwiftTerm's paste and a key accepted
    /// by the real stream but unreported, and close() reaches its 1 s failsafe. The paste
    /// is one frame, so it goes back whole, never a lone ESC[201~ that zsh, past
    /// KEYTIMEOUT, turns into a bell and "~". Both frames go back in send order, ahead of
    /// the next key, and the late ECANCELED completions send nothing twice. #1039: with
    /// no Enter among them; a lone key still goes again.
    func testFramesPendingAtTheCloseFailsafeAreResentWholeAndInOrder() async throws {
        let open = SessionConnection.pasteOpen, body = Array("echo $((40+2))".utf8), close = SessionConnection.pasteClose
        let (sent, notice) = try await failsafeResend([open, body, close, Array("y".utf8)])
        XCTAssertEqual(sent, [.bytes(open + body + close), .bytes(Array("y".utf8)), .bytes(Array("k".utf8))])
        XCTAssertNil(notice)
    }

    /// #1039: a line-free paste and a lone Enter, both unreported at the failsafe: either may
    /// have reached the host, so resent the command could run twice. Neither goes again and
    /// `mayHaveRun` asks the user to check; a key after the Enter in that batch is still resent.
    func testALoneEnterAtTheCloseFailsafeResendsNothingBeforeIt() async throws {
        let open = SessionConnection.pasteOpen, body = Array("echo $((40+2))".utf8), close = SessionConnection.pasteClose
        let (sent, notice) = try await failsafeResend([open, body, close, [0x0d], Array("x".utf8)])
        XCTAssertEqual(sent, [.bytes(Array("x".utf8)), .bytes(Array("k".utf8))])
        XCTAssertEqual(notice, SessionConnection.mayHaveRun)
    }

    /// #1039: only the failsafe's own batch goes with its lone Enter: a definite hand-back
    /// ahead of it and a key typed after the link dropped are still sent.
    func testALoneEnterDropsOnlyItsFailsafeBatch() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        s1.accepting = false
        s1.bounce(.bytes(Array("a".utf8)))   // failed before the kernel
        for b in [Array("ls".utf8), [0x1b, 0x0d], Array("x".utf8)] { s1.onUnsent?(.bytes(b), true) }   // the failsafe's batch
        conn.send(Array("b".utf8)[...])      // refused by the dead stream → queued
        t.hold = true
        s1.drop()
        try await waitUntil("stalled") { t.parked }
        let s2 = try await reattachLive(conn, t, index: 1)
        try await waitUntil("flush") { conn.queuedByteCount == 0 }
        XCTAssertEqual(s2.text, "axb")
        XCTAssertEqual(conn.notice, SessionConnection.mayHaveRun)
    }

    /// #1046: a kitty-encoded Enter (report-all-keys) drops its failsafe batch like a CR does.
    func testAKittyEnterDropsItsFailsafeBatch() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        s1.accepting = false
        for b in [Array("ls".utf8), Array("\u{1b}[13u".utf8)] { s1.onUnsent?(.bytes(b), true) }
        t.hold = true
        s1.drop()
        try await waitUntil("stalled") { t.parked }
        let s2 = try await reattachLive(conn, t, index: 1)
        conn.send(Array("k".utf8)[...])
        try await waitUntil("flush") { conn.queuedByteCount == 0 }
        XCTAssertEqual(s2.text, "k")
        XCTAssertEqual(conn.notice, SessionConnection.mayHaveRun)
    }

    /// #1046: CR, LF, alt+Enter and a kitty Enter press or repeat with at most a lock on.
    func testIsLoneEnter() {
        for s in ["\r", "\n", "\u{1b}\r", "\u{1b}\n", "\u{1b}[13u", "\u{1b}[13;1u", "\u{1b}[13;65u",
                  "\u{1b}[13;129u", "\u{1b}[13;193u", "\u{1b}[13;1:1u", "\u{1b}[13;1:2u", "\u{1b}[13;65:2u"] {
            XCTAssertTrue(SessionConnection.isLoneEnter(Array(s.utf8)), s.debugDescription)
        }
        for s in ["\u{1b}[13;1:3u", "\u{1b}[13;2u", "\u{1b}[13;3u", "\u{1b}[13;5u", "\u{1b}[13;9u", "\u{1b}[13;66u",
                  "\u{1b}[13;2:1u", "\u{1b}[13;0u", "\u{1b}[13;u", "\u{1b}[13;1:u", "\u{1b}[13;1:1:1u", "\u{1b}[27u",
                  "\u{1b}[13~", "\u{1b}[133u", "\u{1b}[13:13u", "\u{1b}[9u", "ls\r", "\r\r", "", "\u{1b}"] {
            XCTAssertFalse(SessionConnection.isLoneEnter(Array(s.utf8)), s.debugDescription)
        }
    }

    /// Sends `frames` (conn.send calls) while no send completion can report, drops the link so only close()'s
    /// failsafe hands them back, then types "k" on the next stream: what that stream got.
    private func failsafeResend(_ frames: [[UInt8]]) async throws -> ([Outbound], String?) {
        let q = DispatchQueue(label: "t.conn")
        let (s1, host, listener) = try await loopbackStream(on: q)
        defer { listener.cancel() }
        var suspended = false
        defer { if suspended { q.resume() } }

        let (conn, t) = make()
        t.prepared = [s1]
        conn.start(cols: 80, rows: 24)
        try await waitUntil("live on the prompt") { conn.state == .connected }
        try await Task.sleep(nanoseconds: 100_000_000)
        conn.send(Array("a".utf8)[...])
        try await waitUntil("live: a on the wire") { host.input == [Array("a".utf8)] }

        q.suspend(); suspended = true         // a send completion can't report
        for f in frames { conn.send(f[...]) }
        s1.close()                            // the link drops: only the failsafe ends it
        try await waitUntil("reattach") { t.streams.count == 1 }
        let s2 = t.streams[0]
        s2.emit("$ ")
        try await waitUntil("hand-backs flushed") { conn.queuedByteCount == 0 }
        conn.send(Array("k".utf8)[...])
        q.resume(); suspended = false         // the late ECANCELED completions
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(conn.queuedByteCount, 0)
        return (s2.sent, conn.notice)
    }

    /// #1007 QA #79 S2: a paste sent with Enter (`thenEnter`) reaches the host, but its
    /// completion can't report before close()'s 1 s failsafe, which can't tell it arrived.
    /// Resent, zsh, bash and node run the command twice: it reaches the pty once.
    func testAPasteThatRunsALineReachesThePtyOnceAcrossTheCloseFailsafe() async throws {
        let q = DispatchQueue(label: "t.conn")
        let (s1, host, listener) = try await loopbackStream(on: q)
        defer { listener.cancel() }
        var suspended = false
        defer { if suspended { q.resume() } }

        let (conn, t) = make()
        t.prepared = [s1]
        conn.start(cols: 80, rows: 24)
        try await waitUntil("live on the prompt") { conn.state == .connected }
        try await Task.sleep(nanoseconds: 100_000_000)

        q.suspend(); suspended = true         // its send completion can't report
        let paste = TerminalMath.pasteBytes("echo hi", thenEnter: true)
        conn.send(paste[...])
        try await waitUntil("the paste reached the host") { host.input == [paste] }
        s1.close()                            // the link drops: only the failsafe ends it
        try await waitUntil("reattach") { t.streams.count == 1 }
        let s2 = t.streams[0]
        s2.emit("$ ")
        try await Task.sleep(nanoseconds: 100_000_000)
        conn.send(Array("k".utf8)[...])
        q.resume(); suspended = false         // the late completion
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(host.input + s2.sent.map { if case .bytes(let b) = $0 { b } else { [] } },
                       [paste, Array("k".utf8)], "the paste ran twice")
        XCTAssertEqual(conn.notice, SessionConnection.mayHaveRun)
    }

    /// #1007: what the failsafe may not resend. One key (Enter, alt+Enter) and text with
    /// no line in it still go again (#251/#253, pinned on the wire above).
    func testRunsLineIsALineNotAKey() {
        for b in [TerminalMath.pasteBytes("echo hi", thenEnter: true),
                  TerminalMath.pasteBytes("echo hi", thenEnter: true, bracketed: false),
                  TerminalMath.pasteBytes("echo a\necho b"), Array("ls\n".utf8)] {
            XCTAssertTrue(SessionConnection.runsLine(b), String(decoding: b, as: UTF8.self))
        }
        for b in [[0x0d], [0x0a], [0x1b, 0x0d], TerminalMath.pasteBytes("echo hi"), Array("ls".utf8),
                  Array("\u{1b}[13u".utf8), Array("\u{1b}[<64;10;10M".utf8)] {
            XCTAssertFalse(SessionConnection.runsLine(b), String(decoding: b, as: UTF8.self))
        }
    }

    /// #251 M4: the failsafe's hand-backs reach main before the stream's end does, so
    /// SessionConnection requeues them at the old stream's generation, not as late ones.
    func testFailsafeHandsBackBeforeTheStreamEnds() async throws {
        let q = DispatchQueue(label: "t.conn")
        let (s, _, listener) = try await loopbackStream(on: q)
        defer { listener.cancel() }
        let log = Box<[String]>([])
        s.onUnsent = { out, _ in   // as SessionConnection does: main queue, in order
            DispatchQueue.main.async { if case .bytes(let b) = out { log.v.append(String(decoding: b, as: UTF8.self)) } }
        }
        let reader = Task { @MainActor in
            for await _ in s.output {}
            log.v.append("end")
        }
        q.suspend()
        XCTAssertTrue(s.send(Array("a".utf8)[...]))
        XCTAssertTrue(s.send(Array("b".utf8)[...]))
        s.close()
        await reader.value                    // the 1 s failsafe ends it
        q.resume()                            // late ECANCELED: nothing handed back twice
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(log.v, ["a", "b", "end"])
    }

    /// #251 M5: output ends only once the stream is closed AND every write reported; a
    /// write that reported on an open link does not end it.
    func testSettledWritesDoNotEndAnOpenStream() async throws {
        let q = DispatchQueue(label: "t.conn")
        let (s, host, listener) = try await loopbackStream(on: q)
        defer { listener.cancel() }
        let ended = Box(false)
        let reader = Task { @MainActor in
            for await _ in s.output {}
            ended.v = true
        }
        XCTAssertTrue(s.send(Array("a".utf8)[...]))
        try await waitUntil("a on the wire") { host.input == [Array("a".utf8)] }
        try await Task.sleep(nanoseconds: 200_000_000)   // its completion has reported
        XCTAssertFalse(ended.v, "a settled write ended a live stream")
        s.close()
        await reader.value
        XCTAssertTrue(ended.v)
    }

    /// #241 L2: a dropped hand-back is a paste by its ESC[200~ opener, not by its size.
    /// Keys get the typed notice since #289; only CSI/SS3 sequences stay silent (#304).
    func testLateHandBackIsClassifiedByThePasteOpenerNotSize() async throws {
        let keys = Array("\u{1b}[A\u{1b}[A\u{1b}[A\u{1b}[Aabcd".utf8)   // 16 bytes, no opener
        let paste = TerminalMath.pasteBytes("abc")                           // 15 bytes framed
        let typed = Array("abcdefghijklmnop".utf8)                           // 16 bytes, no ESC
        let mouse = Array("\u{1b}[<64;10;10M".utf8)                          // SGR mouse report
        let cases: [([UInt8], String?)] = [(keys, nil), (paste, SessionConnection.pasteLost),
                                           (typed, SessionConnection.typedLost), (mouse, nil),
                                           ([0x1b], SessionConnection.typedLost),         // lone Esc (#296)
                                           ([0x1b, 0x66], SessionConnection.typedLost),   // alt+f
                                           (Array("\u{1b}[A".utf8), nil),                 // cursor up, CSI (#304)
                                           (Array("\u{1b}OP".utf8), nil),                 // F1, SS3
                                           ([0x1b] + Array("é".utf8), SessionConnection.typedLost),  // alt+é
                                           ([0x1b] + Array("б".utf8), SessionConnection.typedLost),  // alt+б
                                           (Array("\u{1b}]11;rgb:1e1e/1e1e/1e1e\u{1b}\\".utf8), nil), // OSC 11 reply (#309)
                                           ([0x1b, 0x1b, 0x5b, 0x41], nil),               // alt+up, ESC ESC [ A
                                           ([0x1b, 0x5b], SessionConnection.typedLost),   // alt+[
                                           (Array("\u{1b}[27u".utf8), SessionConnection.typedLost)] // kitty Esc (#314)
        for (frame, expected) in cases {
            let (conn, t) = make()
            let s1 = try await startLive(conn, t)
            try await stall(s1, conn, t)
            let s2 = try await reattachLive(conn, t, index: 1)
            try await Task.sleep(nanoseconds: 50_000_000)
            conn.send(Array("k".utf8)[...])
            XCTAssertEqual(s2.text, "k")

            s1.bounce(.bytes(frame))
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(conn.notice, expected, "\(frame.count)-byte frame misclassified")
            conn.close()
        }
    }

    /// #309: terminal replies (OSC/DCS/APC/PM) and meta-prefixed sequences are not typed; any
    /// 2-byte ESC-led frame is alt+key and is. Pure, so every row runs without a reconnect cycle.
    func testIsTypedKeyClassifiesRepliesAndAltKeys() {
        let cases: [([UInt8], Bool)] = [
            (Array("\u{1b}]11;rgb:1e1e/1e1e/1e1e\u{1b}\\".utf8), false),   // OSC 11 reply
            (Array("\u{1b}P1$r0m\u{1b}\\".utf8), false),                   // DCS DECRQSS reply
            (Array("\u{1b}_Gi=31;OK\u{1b}\\".utf8), false),                // APC kitty reply
            (Array("\u{1b}^x\u{1b}\\".utf8), false),                       // PM
            ([0x1b, 0x1b, 0x5b, 0x41], false),                              // alt+up, meta-prefixed
            (Array("\u{1b}[A".utf8), false), (Array("\u{1b}OP".utf8), false), // CSI, SS3
            ([0x1b, 0x5b], true), ([0x1b, 0x4f], true),                     // alt+[, alt+O
            ([0x1b, 0x5d], true), ([0x1b, 0x1b], true),                     // alt+], ESC ESC
            ([0x1b], true), ([0x1b, 0x66], true),                           // lone Esc, alt+f
            ([0x1b] + Array("é".utf8), true), ([0x1b] + Array("б".utf8), true), (Array("a".utf8), true), // plain key
            (Array("\u{1b}[27u".utf8), true), (Array("\u{1b}[97;5u".utf8), true),   // kitty Esc, ctrl+a (#314)
            (Array("\u{1b}[13;2u".utf8), true), (Array("\u{1b}[?1u".utf8), false),  // kitty shift+enter; flags reply
            (Array("\u{1b}[97;1:2u".utf8), true),                                     // kitty key-repeat event (colon)
            (Array("\u{1b}[<64;10;10M".utf8), false)]                                // SGR mouse report
        for (frame, typed) in cases {
            XCTAssertEqual(SessionConnection.isTypedKey(frame), typed, "\(frame) misclassified")
        }
    }

    /// #241 QA: unwrapped text (SwiftTerm paste with stale bracketed mode, dictation, IME,
    /// scroll burst) over 16 bytes gets its own notice; a key sequence stays silent.
    func testLostNoticeClassifiesByOpenerThenSize() {
        let plain = { (n: Int) in Outbound.bytes(Array(repeating: UInt8(ascii: "x"), count: n)) }
        XCTAssertEqual(SessionConnection.lostNotice(for: .bytes(TerminalMath.pasteBytes("abc"))),
                       "Paste lost in reconnect, paste again")
        XCTAssertEqual(SessionConnection.lostNotice(for: plain(40)), "Typed text lost in reconnect, type it again")
        XCTAssertEqual(SessionConnection.lostNotice(for: plain(17)), "Typed text lost in reconnect, type it again")
        XCTAssertNil(SessionConnection.lostNotice(for: plain(16)))
        let arrows = Array(String(repeating: "\u{1b}[A", count: 10).utf8)          // 30 bytes
        let mouse = Array(String(repeating: "\u{1b}[<64;1;1M", count: 10).utf8)    // 100 bytes
        XCTAssertEqual(arrows.count, 30); XCTAssertEqual(mouse.count, 100)
        XCTAssertNil(SessionConnection.lostNotice(for: .bytes(arrows)), "a scroll burst of arrows is not typed text")
        XCTAssertNil(SessionConnection.lostNotice(for: .bytes(mouse)), "an SGR mouse burst is not typed text")
        XCTAssertEqual(SessionConnection.lostNotice(for: .clipboard(Data([1]))), "Image paste lost in reconnect, paste again")
    }

    /// #241 (f): a late clipboard hand-back is an image paste lost: notice, sticky past typing.
    func testLateClipboardHandBackShowsTheImageNotice() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        let png = Data([0x89, 0x50, 0x4e, 0x47])
        conn.putClipboard(png)
        XCTAssertEqual(s1.sent, [.clipboard(png)])
        try await stall(s1, conn, t)
        let s2 = try await reattachLive(conn, t, index: 1)
        try await Task.sleep(nanoseconds: 50_000_000)
        conn.send(Array("k".utf8)[...])
        XCTAssertEqual(s2.text, "k")

        s1.bounce(.clipboard(png))
        try await waitUntil("image notice") { conn.notice != nil }
        XCTAssertEqual(conn.notice, "Image paste lost in reconnect, paste again")
        XCTAssertEqual(s2.sent, [.bytes(Array("k".utf8))], "late clipboard sent behind newer input")
        conn.send(Array("l".utf8)[...])
        XCTAssertEqual(conn.notice, "Image paste lost in reconnect, paste again", "typing cleared the image notice")
    }

    /// #241: an accepted LIVE write clears the refusal notice, not just a queued one.
    func testAcceptedLiveWriteClearsTheRefusalNotice() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        try await stall(s1, conn, t)
        conn.send(TerminalMath.pasteBytes(String(repeating: "a", count: SessionConnection.outboxCap))[...])
        XCTAssertNotNil(conn.notice)
        let s2 = try await reattachLive(conn, t, index: 1)
        try await Task.sleep(nanoseconds: 50_000_000)
        conn.send(Array("y".utf8)[...])
        XCTAssertEqual(s2.text, "y", "went out live")
        XCTAssertNil(conn.notice, "an accepted live write left the refusal notice up")
    }

    /// #241: a second refusal restarts the notice's life instead of inheriting the first one's.
    func testASecondRefusalRestartsTheNoticeTimer() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        try await stall(s1, conn, t)
        let paste = TerminalMath.pasteBytes(String(repeating: "a", count: SessionConnection.outboxCap))
        conn.send(paste[...])
        try await Task.sleep(for: .milliseconds(2500))
        conn.send(paste[...])
        try await Task.sleep(for: .milliseconds(2500))   // 5 s after the first, 2.5 s after the second
        XCTAssertNotNil(conn.notice, "the first refusal's timer cleared the second notice early")
        try await waitUntil("expiry", timeout: 3) { conn.notice == nil }
    }

    /// #241: the backoff giving up while a notice is up clears it, so the tappable retry
    /// capsule (statusChip prefers the notice) is never hidden.
    func testEnteringFailedClearsTheNotice() async throws {
        let t = DeliveryTransport()
        let conn = SessionConnection(transport: t, session: DchSession(name: "t", alias: nil),
                                     backoff: BackoffPolicy(base: [0], cap: 0, maxAttempts: 1))
        conn.onBytes = { _ in }
        let s1 = try await startLive(conn, t)
        try await stall(s1, conn, t)
        conn.send(TerminalMath.pasteBytes(String(repeating: "a", count: SessionConnection.outboxCap))[...])
        XCTAssertNotNil(conn.notice)
        t.failAttaches = true
        t.release()
        try await waitUntil("failed") { if case .failed = conn.state { true } else { false } }
        XCTAssertNil(conn.notice, "a notice is hiding the Tap-to-retry capsule")
    }

    /// QA #62: entering `.failed` clears a STICKY notice too (force), not just a refusal.
    func testEnteringFailedClearsAStickyNotice() async throws {
        let t = DeliveryTransport()
        let conn = SessionConnection(transport: t, session: DchSession(name: "t", alias: nil),
                                     backoff: BackoffPolicy(base: [0], cap: 0, maxAttempts: 1))
        conn.onBytes = { _ in }
        let s1 = try await startLive(conn, t)
        let png = Data([0x89, 0x50, 0x4e, 0x47])
        conn.putClipboard(png)
        try await stall(s1, conn, t)
        let s2 = try await reattachLive(conn, t, index: 1)
        try await Task.sleep(nanoseconds: 50_000_000)
        conn.send(Array("k".utf8)[...])
        s1.bounce(.clipboard(png))
        try await waitUntil("sticky notice") { conn.notice != nil }
        conn.send(Array("l".utf8)[...])
        XCTAssertNotNil(conn.notice, "precondition: the notice is sticky")
        t.failAttaches = true
        s2.drop()
        try await waitUntil("failed") { if case .failed = conn.state { true } else { false } }
        XCTAssertNil(conn.notice, "a sticky notice is hiding the Tap-to-retry capsule")
    }

    /// QA #62: a sticky notice outlives typing only; it still expires after `noticeLife`.
    func testAStickyNoticeStillExpiresAfterNoticeLife() async throws {
        let old = SessionConnection.noticeLife
        SessionConnection.noticeLife = .milliseconds(250)
        defer { SessionConnection.noticeLife = old }
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        let png = Data([0x89, 0x50, 0x4e, 0x47])
        conn.putClipboard(png)
        try await stall(s1, conn, t)
        _ = try await reattachLive(conn, t, index: 1)
        try await Task.sleep(nanoseconds: 50_000_000)
        conn.send(Array("k".utf8)[...])
        s1.bounce(.clipboard(png))
        try await waitUntil("sticky notice") { conn.notice != nil }
        conn.send(Array("l".utf8)[...])
        XCTAssertNotNil(conn.notice, "typing cleared the sticky notice")
        try await waitUntil("sticky notice expired") { conn.notice == nil }
        conn.close()
    }

    /// Image paste during a drop: the clipboard must still land before the ctrl-V.
    func testClipboardStaysAheadOfItsKeystrokeAcrossADrop() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        try await stall(s1, conn, t)
        let png = Data([0x89, 0x50, 0x4e, 0x47])
        conn.putClipboard(png)
        conn.send([0x16][...])

        let s2 = try await reattachLive(conn, t, index: 1)
        try await waitUntil("flush") { s2.sent.count == 2 }
        XCTAssertEqual(s2.sent, [.clipboard(png), .bytes([0x16])])
    }

    /// A session that never writes still gets its input, after the fallback.
    func testSilentSessionGetsInputAfterTheFallback() async throws {
        let (conn, t) = make()
        conn.start(cols: 80, rows: 24)
        try await waitUntil("attach") { t.streams.count == 1 }
        conn.send(Array("q".utf8)[...])
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(t.streams[0].text, "")
        try await waitUntil("fallback flush") { t.streams[0].text == "q" }
    }

    // MARK: - #771 background detach

    /// Past the grace the stream detaches; nothing reattaches until the foreground, which
    /// reattaches once. A hand-back from the detached stream and keys typed meanwhile go
    /// out once, in order, and the state never shows a reconnect.
    func testBackgroundDetachesAndForegroundReattachesOnce() async throws {
        let (conn, t) = make()
        var states: [ConnectionState] = []
        let sub = conn.$state.sink { states.append($0) }
        defer { sub.cancel() }
        let s1 = try await startLive(conn, t)
        conn.send(Array("p".utf8)[...])
        XCTAssertEqual(s1.text, "p")

        conn.background(grace: .zero)
        XCTAssertTrue(s1.closed, "battery saver detaches right away")
        s1.bounce(.bytes(Array("p".utf8)))   // the close couldn't put it on the wire
        conn.send(Array("x".utf8)[...])
        try await waitUntil("hand-back queued") { conn.queuedByteCount == 2 }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(t.calls, 1, "a pause is not a drop: no reattach while in the background")

        conn.foreground()
        try await waitUntil("reattach") { t.streams.count == 2 }
        let s2 = t.streams[1]
        s2.emit("$ ")
        try await waitUntil("flush") { s2.text == "px" }
        conn.foreground()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(t.calls, 2, "one attach per resume")
        XCTAssertEqual(s2.text, "px")
        XCTAssertEqual(conn.queuedByteCount, 0)
        XCTAssertTrue(states.allSatisfy { $0 == .connecting || $0 == .connected },
                      "no Reconnecting chip for a deliberate pause: \(states)")
    }

    /// A return within the grace keeps the stream; the grace running out detaches it.
    func testForegroundWithinTheGraceKeepsTheStream() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        conn.background(grace: .milliseconds(150))
        conn.foreground()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(s1.closed)
        conn.send(Array("a".utf8)[...])
        XCTAssertEqual(s1.text, "a")

        conn.background(grace: .milliseconds(100))
        XCTAssertFalse(s1.closed, "not before the grace")
        try await waitUntil("detached after the grace") { s1.closed }
        XCTAssertEqual(t.calls, 1)
    }

    /// Backgrounded while a reattach was in flight: the attach that lands is let go, and
    /// the foreground attaches again.
    func testBackgroundDuringAnAttachDropsItAndWaits() async throws {
        let (conn, t) = make()
        let s1 = try await startLive(conn, t)
        try await stall(s1, conn, t)
        conn.background(grace: .zero)
        t.release()
        try await waitUntil("in-flight attach let go") { t.streams.count == 2 && t.streams[1].closed }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(t.calls, 2)

        conn.foreground()
        let s3 = try await reattachLive(conn, t, index: 2)
        try await waitUntil("connected") { conn.state == .connected }
        conn.send(Array("a".utf8)[...])
        try await waitUntil("live") { s3.text == "a" }
    }

    func testCloseWhileDetachedStaysClosed() async throws {
        let (conn, t) = make()
        _ = try await startLive(conn, t)
        conn.background(grace: .zero)
        conn.close()
        conn.foreground()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(t.calls, 1)
    }

    func testDemoSessionStillEchoesTyping() async throws {
        let conn = SessionConnection(transport: DemoTransport(),
                                     session: DchSession(name: "demo", alias: nil))
        var out = [UInt8]()
        conn.onBytes = { out.append(contentsOf: $0) }
        conn.start(cols: 80, rows: 24)
        conn.send(Array("hi\r".utf8)[...])   // typed before the demo's first output
        try await waitUntil("demo reply") {
            String(decoding: out, as: UTF8.self).contains("\u{2018}hi\u{2019}")
        }
        conn.close()
    }

    /// Both demo scripts fit the narrowest phone (44 columns): no line wraps mid-word in
    /// the in-app demo or on the App Store slide.
    func testDemoScriptsFitANarrowPhone() async throws {
        for (name, end) in [("demo", "live commands."), ("claude", "Done in")] {
            let stream = try await DemoTransport().attach(name: name, cols: 44, rows: 40)
            let reader = Task { @MainActor in
                var out = ""
                for await chunk in stream.output {
                    out += String(decoding: chunk, as: UTF8.self)
                    if out.contains(end) { return out }
                }
                return out
            }
            let watchdog = Task { try await Task.sleep(nanoseconds: 15_000_000_000); stream.close() }
            let out = await reader.value
            watchdog.cancel(); stream.close()
            XCTAssertTrue(out.contains(end), "\(name): the script never finished")
            let plain = out.replacingOccurrences(of: "\u{1b}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
            for line in plain.components(separatedBy: "\r\n") {
                XCTAssertLessThanOrEqual(line.count, 44, "\(name): \(line)")
            }
        }
    }

    /// The real stream: once the server hangs up, input is refused (so the caller keeps
    /// it) instead of vanishing into a cancelled NWConnection.
    func testProsperStreamRefusesInputOnceTheLinkIsGone() async throws {
        let listener = try loopbackServer { c in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { c.cancel() }
        }
        defer { listener.cancel() }
        try await waitUntil("listener") { (listener.port?.rawValue ?? 0) != 0 }

        let stream = try await ProsperTransport(host: "127.0.0.1", port: listener.port!.rawValue)
            .attach(name: "t", cols: 80, rows: 24)
        XCTAssertTrue(stream.send([0x61][...]), "a live stream must take input")
        for await _ in stream.output {}   // ends when the server hangs up
        XCTAssertFalse(stream.send([0x62][...]), "a dead stream swallowed input")
        XCTAssertFalse(stream.putClipboard(Data([1])))
    }

    /// #806: a server that refuses the attach (0x13, dch serve's unknown name) ends the
    /// session with its own message: one connection, no reattach loop.
    func testAttachRefusalShowsTheServerMessageAndNeverReattaches() async throws {
        let accepted = Box(0)
        let listener = try loopbackServer { c in
            accepted.v += 1
            c.send(content: FrameCodec.encode(0x13, Data(#"{"message":"no session named t"}"#.utf8)),
                   completion: .contentProcessed { _ in c.cancel() })
        }
        defer { listener.cancel() }
        try await waitUntil("listener") { (listener.port?.rawValue ?? 0) != 0 }

        let conn = SessionConnection(transport: ProsperTransport(host: "127.0.0.1", port: listener.port!.rawValue),
                                     session: DchSession(name: "t", alias: nil))
        conn.onBytes = { _ in }
        conn.start(cols: 80, rows: 24)
        try await waitUntil("refused") { conn.state == .failed("no session named t") }
        conn.send([0x61][...])   // typed after the refusal: dropped, like `.ended`
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(accepted.v, 1, "a refused attach must not reattach")
        XCTAssertEqual(conn.state, .failed("no session named t"))
        XCTAssertEqual(conn.queuedByteCount, 0)
        conn.close()
    }

    /// #813: a 0x13 after the repaint answers a control frame on a live session, not the
    /// attach: the session stays attached and later output still arrives.
    func testErrorOnALiveSessionKeepsItAttached() async throws {
        let accepted = Box(0)
        let listener = try loopbackServer { c in
            accepted.v += 1
            var d = FrameCodec.encode(0x10, Data("repaint".utf8))
            d.append(FrameCodec.encode(0x13, Data(#"{"message":"busy with an earlier request"}"#.utf8)))
            d.append(FrameCodec.encode(0x10, Data("after".utf8)))
            c.send(content: d, completion: .idempotent)   // and the connection stays open
        }
        defer { listener.cancel() }
        try await waitUntil("listener") { (listener.port?.rawValue ?? 0) != 0 }

        let conn = SessionConnection(transport: ProsperTransport(host: "127.0.0.1", port: listener.port!.rawValue),
                                     session: DchSession(name: "t", alias: nil))
        let out = Box(Data())
        conn.onBytes = { b in DispatchQueue.main.async { out.v.append(contentsOf: b) } }
        conn.start(cols: 80, rows: 24)
        try await waitUntil("after") { String(decoding: out.v, as: UTF8.self).contains("after") }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(conn.state, .connected)
        XCTAssertEqual(accepted.v, 1, "a live session's 0x13 must not reattach")
        conn.close()
    }

    /// #813: a 0x13 followed by the server's FIN is terminal even after server bytes.
    func testErrorThenFinAfterBytesIsTerminal() async throws {
        let accepted = Box(0)
        let listener = try loopbackServer { c in
            accepted.v += 1
            var d = FrameCodec.encode(0x10, Data("repaint".utf8))
            d.append(FrameCodec.encode(0x13, Data(#"{"message":"Could not start the session: x"}"#.utf8)))
            c.send(content: d, completion: .contentProcessed { _ in c.cancel() })
        }
        defer { listener.cancel() }
        try await waitUntil("listener") { (listener.port?.rawValue ?? 0) != 0 }

        let conn = SessionConnection(transport: ProsperTransport(host: "127.0.0.1", port: listener.port!.rawValue),
                                     session: DchSession(name: "t", alias: nil))
        conn.onBytes = { _ in }
        conn.start(cols: 80, rows: 24)
        try await waitUntil("refused") { conn.state == .failed("Could not start the session: x") }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(accepted.v, 1)
        XCTAssertEqual(conn.state, .failed("Could not start the session: x"))
        conn.close()
    }

    /// 0x12 still ends the stream cleanly, not as a refusal.
    func testExitFrameStillEndsCleanly() async throws {
        let listener = try loopbackServer { c in
            c.send(content: FrameCodec.encode(0x12, Data()), completion: .idempotent)
        }
        defer { listener.cancel() }
        try await waitUntil("listener") { (listener.port?.rawValue ?? 0) != 0 }

        let stream = try await ProsperTransport(host: "127.0.0.1", port: listener.port!.rawValue)
            .attach(name: "t", cols: 80, rows: 24)
        for await _ in stream.output {}
        XCTAssertTrue(stream.exited)
        XCTAssertNil(stream.refusal)
    }

    /// #1553: only `"why":"detach"` is a detach; no why, another why, or junk is a plain exit.
    func testExitFrameDecodesDetachOnlyFromTheField() {
        XCTAssertTrue(ProsperTransport.isDetach(Data(#"{"code":0,"why":"detach"}"#.utf8)))
        XCTAssertFalse(ProsperTransport.isDetach(Data(#"{"code":0}"#.utf8)))
        XCTAssertFalse(ProsperTransport.isDetach(Data(#"{"code":0,"why":"kicked"}"#.utf8)))
        XCTAssertFalse(ProsperTransport.isDetach(Data(#"{"code":0,"why":1}"#.utf8)))
        XCTAssertFalse(ProsperTransport.isDetach(Data("not json".utf8)))
        XCTAssertFalse(ProsperTransport.isDetach(Data()))
    }

    /// #1553: a detach frame (then the FIN) leaves the screen on the `.failed` line, not
    /// `.ended`; its retry attaches again. A plain exit with a payload still ends.
    func testDetachFrameOffersReattachAndPlainExitEnds() async throws {
        let accepted = Box(0)
        let listener = try loopbackServer { c in
            accepted.v += 1
            let why = accepted.v == 1 ? #","why":"detach""# : ""
            var d = FrameCodec.encode(0x10, Data("$ ".utf8))
            d.append(FrameCodec.encode(0x12, Data(#"{"code":0\#(why)}"#.utf8)))
            c.send(content: d, completion: .contentProcessed { _ in c.cancel() })
        }
        defer { listener.cancel() }
        try await waitUntil("listener") { (listener.port?.rawValue ?? 0) != 0 }

        let conn = SessionConnection(transport: ProsperTransport(host: "127.0.0.1", port: listener.port!.rawValue),
                                     session: DchSession(name: "t", alias: nil))
        conn.onBytes = { _ in }
        conn.start(cols: 80, rows: 24)
        try await waitUntil("detached") { conn.state == .failed(ProsperStream.detachedLine) }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(conn.state, .failed(ProsperStream.detachedLine))
        XCTAssertEqual(accepted.v, 1, "a detach doesn't reattach on its own")

        conn.retry()
        try await waitUntil("ended") { conn.state == .ended }
        XCTAssertEqual(accepted.v, 2)
        conn.close()
    }

    /// A real ProsperStream to a loopback host that says "$ " and records what it reads.
    /// `q` is the stream's callback queue: suspended, no send completion can report.
    private func loopbackStream(on q: DispatchQueue) async throws -> (ProsperStream, Wire, NWListener) {
        let host = Wire()
        let listener = try loopbackServer { c in
            c.send(content: FrameCodec.encode(0x10, Data("$ ".utf8)), completion: .idempotent)
            func read() {
                c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, err in
                    if let d { host.bytes.append(d) }
                    if !done, err == nil { read() }
                }
            }
            read()
        }
        try await waitUntil("listener") { (listener.port?.rawValue ?? 0) != 0 }
        let c = NWConnection(host: "127.0.0.1", port: listener.port!, using: .tcp)
        c.start(queue: q)
        try await waitUntil("connected") { c.state == .ready }
        return (ProsperStream(conn: c), host, listener)
    }
}

/// What the loopback host read (main queue only).
final class Wire: @unchecked Sendable {
    var bytes = Data()
    /// Input frames the host received; resize/redraw/snapshot frames skipped.
    var input: [[UInt8]] {
        var b = bytes, out: [[UInt8]] = []
        while let (type, p) = try? FrameCodec.pop(&b) { if type == 0x10 { out.append([UInt8](p)) } }
        return out
    }
}

final class Box<T>: @unchecked Sendable {   // main queue only
    var v: T
    init(_ v: T) { self.v = v }
}

// MARK: - Fakes

/// Hands out a fresh stream per attach; `hold` parks the next attach until `release`;
/// `failAttaches` makes every attach throw (a parked one once released). `calls` counts attach attempts.
@MainActor
final class DeliveryTransport: SessionTransport {
    var streams: [DeliveryStream] = []
    var hold = false
    var failAttaches = false
    /// Streams handed out before any fresh `DeliveryStream`, in order.
    var prepared: [TerminalStream] = []
    private(set) var calls = 0
    private(set) var parked = false
    private var gate: CheckedContinuation<Void, Never>?

    func listSessions() async throws -> [DchSession] { [] }
    func attach(name: String, cols: Int, rows: Int) async throws -> TerminalStream {
        calls += 1
        if hold {
            parked = true
            await withCheckedContinuation { gate = $0 }
            parked = false
        }
        if failAttaches { throw TransportError.notConnected }   // after the hold: a parked attach can fail
        if !prepared.isEmpty { return prepared.removeFirst() }
        let s = DeliveryStream()
        streams.append(s)
        return s
    }
    func create(name: String?, command: [String], cols: Int, rows: Int, group: String?) async throws -> TerminalStream {
        try await attach(name: name ?? "", cols: cols, rows: rows)
    }
    func kill(name: String) async throws {}
    func rename(name: String, alias: String?) async throws {}

    func release() {
        hold = false
        gate?.resume()
        gate = nil
    }
}

final class DeliveryStream: TerminalStream {
    let output: AsyncStream<ArraySlice<UInt8>>
    private let cont: AsyncStream<ArraySlice<UInt8>>.Continuation
    private(set) var exited = false
    private(set) var closed = false
    var accepting = true
    /// Refuse input after this many accepted writes (a link dying mid-flush).
    var acceptLimit = Int.max
    private(set) var sent: [Outbound] = []
    var onScreen: ((ArraySlice<UInt8>) -> Void)?
    var onUnsent: ((Outbound, Bool) -> Void)?

    init() {
        var c: AsyncStream<ArraySlice<UInt8>>.Continuation!
        output = AsyncStream(bufferingPolicy: .unbounded) { c = $0 }
        cont = c
    }

    private func take(_ out: Outbound) -> Bool {
        guard accepting, !closed, sent.count < acceptLimit else { return false }
        sent.append(out)
        return true
    }
    func send(_ bytes: ArraySlice<UInt8>) -> Bool { take(.bytes(Array(bytes))) }
    func putClipboard(_ image: Data) -> Bool { take(.clipboard(image)) }
    func resize(cols: Int, rows: Int) {}
    func requestRedraw() {}
    func requestSnapshot() {}
    func close() { closed = true; cont.finish() }

    func emit(_ text: String) { cont.yield(ArraySlice(Array(text.utf8))) }
    func drop() { accepting = false; cont.finish() }
    func exit() { exited = true; drop() }
    func bounce(_ out: Outbound) { onUnsent?(out, false) }

    var bytes: [UInt8] {
        sent.flatMap { if case .bytes(let b) = $0 { return b } else { return [] } }
    }
    var text: String { String(decoding: bytes, as: UTF8.self) }
}
