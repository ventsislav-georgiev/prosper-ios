import XCTest
import UIKit
@testable import Prosper

/// The keyboards' speech-to-text (#598): the App Group files and link, the heartbeat rule, the
/// mic kept ready after Done and ✕ till Stop or the idle timeout (#2440), the strip's words, spacing, and the keyboard's client: each phrase typed once (a reload too),
/// the hop, Done and ✕, leaving. A throwaway directory, a fixed clock and recorded pings
/// throughout: no mic, no permission, no URL opened.
@MainActor
final class DictationTests: XCTestCase {
    typealias Proxy = KeyboardExtensionTests.FakeProxy

    private var store: Dictation.Store!
    private var clock = Date(timeIntervalSince1970: 1_000_000)
    private var pings: [Dictation.Ping] = []
    private var opened: [URL] = []
    private var opens = true
    private var typed: [String] = []
    private var hints: [String] = []

    override func setUp() {
        super.setUp()
        store = Dictation.Store(dir: FileManager.default.temporaryDirectory.appendingPathComponent("DictationTests-\(UUID())"))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: store.dir)
        super.tearDown()
    }

    private func client() -> DictationClient {
        let c = DictationClient(store: store)
        c.polls = false
        c.now = { [unowned self] in self.clock }
        c.ping = { [unowned self] in self.pings.append($0) }
        c.open = { [unowned self] url, done in self.opened.append(url); done(self.opens) }
        c.insert = { [unowned self] in self.typed.append($0) }
        c.hint = { [unowned self] in self.hints.append($0) }
        return c
    }

    /// The app, as `DictationService` writes it: `id`'s phase, phrases and tail, beating now.
    private func app(_ id: UUID?, _ phase: Dictation.State.Phase, _ phrases: [String] = [], tail: String = "",
                     note: String? = nil, micBeat: Date? = nil) {
        store.state = Dictation.State(id: id, phase: phase, heartbeat: clock, phrases: phrases, tail: tail, note: note,
                                      micBeat: micBeat)
    }

    func testFilesAndLinkRoundTrip() throws {
        XCTAssertNil(store.request)
        let r = Dictation.Request(date: clock, applied: 2)
        store.request = r
        XCTAssertEqual(Dictation.Store(dir: store.dir).request, r, "on disk: the other keyboard reads it")
        store.request = nil
        XCTAssertNil(store.request)
        app(r.id, .listening, ["One."], tail: "two")
        XCTAssertEqual(store.state?.phrases, ["One."])
        XCTAssertEqual(store.state?.tail, "two")

        XCTAssertEqual(Dictation.id(from: Dictation.url(r.id)), r.id)
        XCTAssertNil(Dictation.id(from: try XCTUnwrap(URL(string: "prosper://sessions?id=\(r.id)"))))
        XCTAssertNil(Dictation.id(from: try XCTUnwrap(URL(string: "other://dictate?id=\(r.id)"))))
    }

    /// Warm: the app beat within `stale` and a dictation runs; `ended` and `off` never are.
    func testHeartbeatFreshness() {
        let s = Dictation.State(id: nil, phase: .listening, heartbeat: clock)
        XCTAssertTrue(s.warm(at: clock + 2.9))
        XCTAssertFalse(s.warm(at: clock + Dictation.stale), "stale: the app is gone")
        XCTAssertFalse(Dictation.State(id: nil, phase: .off, heartbeat: clock).warm(at: clock))
        XCTAssertFalse(Dictation.State(id: nil, phase: .ended, heartbeat: clock).warm(at: clock), "no dictation runs after Done or ✕")
        // #2440: a ready mic starts warm, by its own beat, never making the dictation warm again.
        let ready = Dictation.State(id: nil, phase: .ended, heartbeat: clock - 600, micBeat: clock)
        XCTAssertFalse(ready.warm(at: clock))
        XCTAssertTrue(ready.startsWarm(at: clock + 2.9))
        XCTAssertFalse(ready.startsWarm(at: clock + Dictation.stale), "stale: the app is gone")
        XCTAssertFalse(Dictation.State(id: nil, phase: .ended, heartbeat: clock).startsWarm(at: clock), "the mic off")
        XCTAssertTrue(s.startsWarm(at: clock), "a dictation runs")
    }

    /// Done or ✕ while the mic is still getting ready wins: over there, ended (#2412: a mic not
    /// yet on never turns on; #2440: one already on stays ready), never listening. Once it listens, `finish` halts the
    /// transcription first, so nothing changes here.
    func testStopWhilePreparing() {
        var s = Dictation.State(id: UUID(), phase: .preparing, heartbeat: clock)
        XCTAssertTrue(s.stopPreparing())
        XCTAssertEqual(s.phase, .ended)
        XCTAssertFalse(s.isRunning)
        for phase in [Dictation.State.Phase.listening, .finishing, .ended, .off] {
            var other = Dictation.State(id: UUID(), phase: phase, heartbeat: clock, tail: "two")
            XCTAssertFalse(other.stopPreparing(), "\(phase)")
            XCTAssertEqual(other.phase, phase)
            XCTAssertEqual(other.tail, "two")
        }
    }

    /// #2440: Done and ✕ end the dictation only: the app's state after either (`ended`, the mic's
    /// beat on) starts the next dictation warm, with no hop.
    func testDoneAndCancelKeepTheMicReady() throws {
        app(nil, .listening)
        let c = client()
        c.appear()
        c.tap()
        var id = try XCTUnwrap(store.request?.id)
        app(id, .listening, ["One."], tail: "two", micBeat: clock)
        c.sync()
        c.cancel()
        XCTAssertEqual(pings, [.start, .cancel])
        XCTAssertEqual(c.strip, .idle)
        app(id, .ended, ["One."], micBeat: clock)   // the service's answer to ✕
        XCTAssertEqual(store.state?.warm(at: clock), false, "no dictation runs")
        clock += 60
        app(id, .ended, ["One."], micBeat: clock)   // a ready tick
        c.tap()
        XCTAssertEqual(pings, [.start, .cancel, .start], "✕: warm start")
        XCTAssertEqual(c.strip, .starting)
        id = try XCTUnwrap(store.request?.id)
        app(id, .listening, ["Three."], micBeat: clock)
        c.sync()
        c.done()
        app(id, .ended, ["Three."], micBeat: clock)   // Done's answer
        c.sync()
        XCTAssertEqual(c.strip, .idle)
        c.tap()
        XCTAssertEqual(pings, [.start, .cancel, .start, .stop, .start], "Done: warm start")
        XCTAssertTrue(opened.isEmpty, "never a hop")
        XCTAssertEqual(typed, ["One.", "Three."])
    }

    /// #2440: Stop the Mic, a call or the idle timeout turn it off (`off`, no mic beat), and an
    /// app gone stops beating: the next tap opens Prosper again.
    func testStoppedMicHops() throws {
        app(UUID(), .off, micBeat: nil)
        let c = client()
        c.appear()
        c.tap()
        XCTAssertEqual(pings, [], "no warm start")
        XCTAssertEqual(opened, [Dictation.url(try XCTUnwrap(store.request?.id))], "the hop")

        let d = client()
        app(UUID(), .ended, micBeat: clock - Dictation.stale)   // Prosper suspended or killed
        d.tap()
        XCTAssertEqual(pings, [])
        XCTAssertEqual(opened.count, 2)
    }

    /// #2440: the ready mic's idle timeout, on Settings' value as it is at each tick, so a change
    /// applies to the running wait; none before a dictation ended.
    func testMicReadyTimesOut() {
        var ready = MicReady()
        XCTAssertFalse(ready.expired(at: clock + 3600, minutes: 5), "not ready: no timeout")
        ready.rest(at: clock)
        XCTAssertFalse(ready.expired(at: clock + 599, minutes: 10))
        XCTAssertTrue(ready.expired(at: clock + 600, minutes: 10))
        XCTAssertFalse(ready.expired(at: clock + 420, minutes: 15))
        XCTAssertTrue(ready.expired(at: clock + 420, minutes: 5), "picked 5 at 7 min: off at the next tick")
        ready.rest(at: clock + 420)   // the next dictation's end restarts it
        XCTAssertFalse(ready.expired(at: clock + 600, minutes: 5))
        XCTAssertNil(MicReady().since)
    }

    /// #2440: Settings' minutes: 5, 10 or 15, 10 by default and for anything else.
    func testReadyMinutesSetting() throws {
        let suite = "DictationTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(Dictation.readyMinutes(nil), 10)
        XCTAssertEqual(Dictation.readyMinutes(defaults), 10)
        defaults.set(15, forKey: Dictation.readyKey)
        XCTAssertEqual(Dictation.readyMinutes(defaults), 15)
        defaults.set(5, forKey: Dictation.readyKey)
        XCTAssertEqual(Dictation.readyMinutes(defaults), 5)
        defaults.set(7, forKey: Dictation.readyKey)
        XCTAssertEqual(Dictation.readyMinutes(defaults), 10)
    }

    /// #2441: Automatic by default and for anything unknown; the pick kept by its raw value.
    func testLanguageSetting() throws {
        let suite = "DictationTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(Dictation.language(nil), .auto)
        XCTAssertEqual(Dictation.language(defaults), .auto)
        defaults.set("bg", forKey: Dictation.languageKey)
        XCTAssertEqual(Dictation.language(defaults), .bg)
        defaults.set("en", forKey: Dictation.languageKey)
        XCTAssertEqual(Dictation.language(defaults), .en)
        defaults.set("fr", forKey: Dictation.languageKey)
        XCTAssertEqual(Dictation.language(defaults), .auto)
        XCTAssertEqual(Dictation.languageKey, "dictation.language")
    }

    /// #2441: the strip's chip shows the pick and cycles Auto, BG, EN into the shared key;
    /// hidden with Done (opening, cleaning, a note).
    func testStripLanguageChipCycles() throws {
        let suite = "DictationTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let strip = DictationStrip(done: {}, cancel: {})
        strip.defaults = { defaults }
        strip.show(.listening(""))
        XCTAssertFalse(strip.languageButton.isHidden)
        XCTAssertEqual(strip.languageButton.configuration?.attributedTitle.map { String($0.characters) }, "Auto")
        var seen: [String?] = []
        for _ in 0..<3 {
            strip.languageButton.sendActions(for: .touchUpInside)
            seen.append(defaults.string(forKey: Dictation.languageKey))
        }
        XCTAssertEqual(seen, ["bg", "en", "auto"])
        strip.languageButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(strip.languageButton.configuration?.attributedTitle.map { String($0.characters) }, "BG")
        XCTAssertEqual(strip.languageButton.accessibilityLabel, "Dictation language: Bulgarian")
        strip.show(.cleaning)
        XCTAssertTrue(strip.languageButton.isHidden)
        strip.show(.starting)
        XCTAssertFalse(strip.languageButton.isHidden)
        strip.note("The mic stopped")
        XCTAssertTrue(strip.languageButton.isHidden)
    }

    /// #2412: the strip's words whole when they fit; else the newest that do, cut at a word.
    func testStripKeepsTheNewestWords() {
        let fits10 = { (t: String) in t.count <= 10 }
        XCTAssertEqual(DictationStrip.newest("Listening…", fits: fits10), "Listening…")
        XCTAssertEqual(DictationStrip.newest("one two three four", fits: fits10), "…four")
        XCTAssertEqual(DictationStrip.newest("one two three fo", fits: { $0.count <= 12 }), "…three fo")
        XCTAssertEqual(DictationStrip.newest("supercalifragilistic", fits: fits10), "…supercalifragilistic", "one word: the label cuts it")
        XCTAssertEqual(DictationStrip.newest("", fits: fits10), "")
    }

    func testSpacingAndEnglish() {
        XCTAssertEqual(Dictation.spaced(" Hello.", after: ""), "Hello.")
        XCTAssertEqual(Dictation.spaced("Hello.", after: "Say"), " Hello.")
        XCTAssertEqual(Dictation.spaced("Hello.", after: "Say "), "Hello.")
        XCTAssertEqual(Dictation.spaced("Hello.", after: "line\n"), "Hello.")
        XCTAssertEqual(Dictation.spaced("aside", after: "("), "aside")
        XCTAssertEqual(Dictation.spaced(", then", after: "first"), ", then")
        XCTAssertEqual(Dictation.english(["bg-BG", "en-GB", "en-US"]), "en-GB")
        XCTAssertEqual(Dictation.english(["bg-BG"]), "en-US", "English only: no Bulgarian engine")
    }

    /// A warm start goes straight to the app; each finished phrase goes in once, a reloaded
    /// keyboard reading the count back; Done waits for the last phrase.
    func testWarmStartTypesEachPhraseOnceAcrossAReload() throws {
        app(nil, .listening)
        let c = client()
        c.appear()
        c.tap()
        XCTAssertEqual(pings, [.start])
        XCTAssertEqual(c.strip, .starting)
        XCTAssertTrue(opened.isEmpty, "warm: no hop")
        let id = try XCTUnwrap(store.request?.id)

        app(id, .listening, tail: "hello")
        c.sync()
        XCTAssertEqual(c.strip, .listening("hello"))
        XCTAssertEqual(typed, [])
        app(id, .listening, ["Hello there."], tail: "how")
        c.sync()
        c.sync()
        XCTAssertEqual(typed, ["Hello there."], "once")
        XCTAssertEqual(store.request?.applied, 1)

        let reloaded = client()   // the extension relaunched mid-dictation
        app(id, .listening, ["Hello there.", "How are you?", "Fine."])
        reloaded.appear()
        XCTAssertEqual(typed, ["Hello there.", "How are you? Fine."], "only the new ones, in one go")
        XCTAssertEqual(reloaded.strip, .listening(""))

        app(id, .listening, ["Hello there.", "How are you?", "Fine."], tail: "bye")
        reloaded.sync()
        reloaded.tap()   // the mic key again: Done
        XCTAssertEqual(pings, [.start, .stop])
        XCTAssertEqual(reloaded.strip, .finishing("bye"))
        clock += 0.5
        app(id, .ended, ["Hello there.", "How are you?", "Fine.", "Bye."])
        reloaded.sync()
        XCTAssertEqual(typed.last, "Bye.", "Done: the tail, finalized, goes in")
        XCTAssertEqual(reloaded.strip, .idle)
        XCTAssertNil(store.request)
        XCTAssertEqual(hints, [])
    }

    /// Cold: the key opens Prosper with its request; leaving for it isn't ✕, and back from it
    /// the dictation goes on, what was said meanwhile typed.
    func testColdStartHopsAndResumesAfterBack() throws {
        let c = client()
        c.appear()
        c.tap()
        let id = try XCTUnwrap(store.request?.id)
        XCTAssertEqual(opened, [Dictation.url(id)])
        XCTAssertEqual(c.strip, .opening)
        XCTAssertEqual(pings, [])
        c.disappear()
        XCTAssertEqual(pings, [], "the hop isn't leaving")
        XCTAssertNotNil(store.request)

        app(id, .listening, ["Said in Prosper."], tail: "and")
        let back = client()
        back.appear()
        XCTAssertEqual(typed, ["Said in Prosper."])
        XCTAssertEqual(back.strip, .listening("and"))
    }

    /// iOS refused the open: a hint; the request stays for Prosper opened by hand.
    func testFailedOpenHints() {
        opens = false
        let c = client()
        c.appear()
        c.tap()
        XCTAssertEqual(c.strip, .idle)
        XCTAssertEqual(hints, ["Open Prosper to start the mic"])
        XCTAssertNotNil(store.request)
        let later = client()
        later.appear()
        XCTAssertNil(store.request, "never taken up: dropped")
        XCTAssertEqual(later.strip, .idle)
    }

    /// A heartbeat that looked fresh but no answer: the app is gone after all, so it hops.
    func testUnansweredWarmStartHops() {
        app(nil, .listening)
        let c = client()
        c.appear()
        c.tap()
        c.sync()
        XCTAssertTrue(opened.isEmpty)
        clock += Dictation.ackLimit + 0.1
        c.sync()
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(c.strip, .opening)
    }

    /// ✕: finished phrases go in, the tail doesn't; Done with no answer: the tail as shown.
    func testCancelDropsTheTailAndDoneFallsBackToIt() throws {
        app(nil, .listening)
        let c = client()
        c.appear()
        c.tap()
        var id = try XCTUnwrap(store.request?.id)
        app(id, .listening, tail: "first")
        c.sync()
        app(id, .listening, ["First."], tail: "scrap this")
        c.cancel()
        XCTAssertEqual(typed, ["First."])
        XCTAssertEqual(pings.last, .cancel)
        XCTAssertEqual(c.strip, .idle)

        app(id, .ended, ["First."])
        c.tap()
        id = try XCTUnwrap(store.request?.id)
        app(id, .listening, tail: "almost there")
        c.sync()
        c.done()
        clock += 1
        c.sync()
        XCTAssertEqual(c.strip, .finishing("almost there"))
        clock += Dictation.finishLimit
        app(id, .listening, tail: "almost there")   // beating, but no final
        c.sync()
        XCTAssertEqual(typed, ["First.", "almost there"])
        XCTAssertEqual(c.strip, .idle)
    }

    /// Leaving mid-dictation (not for the hop) is ✕; the app stopping (a call, Siri) or going
    /// away ends it with a hint, its finished phrases in.
    func testLeavingCancelsAndTheAppStoppingEnds() throws {
        app(nil, .listening)
        let c = client()
        c.appear()
        c.tap()
        var id = try XCTUnwrap(store.request?.id)
        app(id, .listening, tail: "x")
        c.sync()
        c.disappear()
        XCTAssertEqual(pings, [.start, .cancel])
        XCTAssertNil(store.request)

        app(id, .ended)
        c.appear()
        c.tap()
        id = try XCTUnwrap(store.request?.id)
        app(id, .listening)
        c.sync()
        app(id, .off, ["Last."], note: "The mic stopped for a call or Siri — tap the mic to start again")
        c.sync()
        XCTAssertEqual(typed, ["Last."])
        XCTAssertEqual(hints, ["The mic stopped for a call or Siri — tap the mic to start again"])
        XCTAssertEqual(c.strip, .idle)

        app(nil, .listening)
        c.tap()
        id = try XCTUnwrap(store.request?.id)
        app(id, .listening)
        c.sync()
        clock += Dictation.stale
        c.sync()
        XCTAssertEqual(c.strip, .idle, "no heartbeat: the app is gone")
        XCTAssertEqual(hints.count, 2)
    }

    /// #1080: which ends ask the bar to clean up: Done and the app's own stop on silence, once
    /// each; ✕, leaving and the mic stopping (a call, an error) never.
    func testWhichEndsCleanUp() throws {
        var cleans = 0
        let c = client()
        c.clean = { cleans += 1; return nil }
        func listen() throws -> UUID {
            app(nil, .listening)
            c.appear()
            c.tap()
            let id = try XCTUnwrap(store.request?.id)
            app(id, .listening, ["One."])
            c.sync()
            return id
        }
        var id = try listen()
        app(id, .ended, ["One."])
        c.sync()
        c.sync()
        XCTAssertEqual(cleans, 1, "silence")
        id = try listen()
        c.done()
        app(id, .ended, ["One."])
        c.sync()
        XCTAssertEqual(cleans, 2, "Done")
        id = try listen()
        c.cancel()
        _ = try listen()
        c.disappear()
        id = try listen()
        app(id, .off, ["One."], note: "x")
        c.sync()
        XCTAssertEqual(cleans, 2, "✕, leaving, the mic off")
    }

    // MARK: The toolbar key

    private func rig(_ text: String, dictation: DictationClient?, fullAccess: Bool = true)
        -> (TerminalKeyboard, SuggestionBar, Proxy) {
        let doc = Proxy()
        doc.text = text
        doc.autocapitalizationType = .none
        let kb = TerminalKeyboard()
        kb.target = doc
        let suite = "DictationTests.\(UUID().uuidString)"
        let bar = SuggestionBar(suggestions: Suggestions(memory: TypingMemory(defaults: UserDefaults(suiteName: suite)!)))
        bar.dictation = dictation
        let pb = UIPasteboard(name: .init("prosper.test.\(UUID())"), create: true)
        if fullAccess { bar.suggestions.pasteboard = { pb } }
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
        bar.attach(kb)
        bar.host(kb, in: view)
        bar.addToolbar { Shortcuts.Bar.toolbar.defaults + [Shortcuts.dictate] }
        view.layoutIfNeeded()
        return (kb, bar, doc)
    }

    private static func caps(_ v: UIView) -> [KeyCapButton] {
        v.subviews.flatMap { ($0 as? KeyCapButton).map { [$0] } ?? caps($0) }
    }

    /// The toolbar's and, on iOS 26, the terminal's (#604), added in the editor, an iOS 16
    /// symbol; on the toolbar only with Full Access and a client (the controller makes one on iOS 26).
    func testMicKeyIsOnBothBarsAndNeedsFullAccessAndAClient() throws {
        XCTAssertEqual(Shortcuts.hostKey(Shortcuts.dictate.id), .dictate)
        XCTAssertTrue(Shortcuts.Bar.toolbar.catalog.contains(Shortcuts.dictate))
        XCTAssertTrue(Shortcuts.Bar.terminal.catalog.contains(Shortcuts.dictate))
        XCTAssertFalse(Shortcuts.Bar.terminal.defaults.contains(Shortcuts.dictate))
        if #available(iOS 26, *) {
            XCTAssertTrue(Shortcuts.Bar.toolbar.defaults.contains(Shortcuts.dictate), "in the default toolbar (#690)")
        } else {
            XCTAssertFalse(Shortcuts.Bar.toolbar.defaults.contains(Shortcuts.dictate), "no dead mic below iOS 26")
        }
        XCTAssertNotNil(UIImage(systemName: try XCTUnwrap(Shortcuts.dictate.systemImage)))

        let label = Shortcuts.dictate.label
        let (_, none, _) = rig("", dictation: client(), fullAccess: false)
        XCTAssertFalse(Self.caps(try XCTUnwrap(none.toolbar)).contains { $0.accessibilityLabel == label }, "no Full Access")
        let (_, clientless, _) = rig("", dictation: nil)
        XCTAssertFalse(Self.caps(try XCTUnwrap(clientless.toolbar)).contains { $0.accessibilityLabel == label }, "below iOS 26")
        let (kb, full, _) = rig("", dictation: client())
        XCTAssertTrue(Self.caps(try XCTUnwrap(full.toolbar)).contains { $0.accessibilityLabel == label })
        withExtendedLifetime(kb) {}
    }

    /// The key starts it; the strip covers the bar with the words not yet typed; phrases go in
    /// at the cursor, spaced; the strip's ✕ ends it.
    func testKeyStripAndTyping() throws {
        app(nil, .listening)
        let c = client()
        let (kb, bar, doc) = rig("Note:", dictation: c)
        c.appear()
        bar.press(Shortcuts.dictate)
        XCTAssertEqual(pings, [.start])
        let strip = bar.dictationStrip
        XCTAssertFalse(strip.isHidden)
        XCTAssertEqual(strip.frame, bar.bounds)
        XCTAssertEqual(strip.label.text, "Starting the mic…")
        let id = try XCTUnwrap(store.request?.id)
        app(id, .listening, ["Buy milk."], tail: "and")
        c.sync()
        XCTAssertEqual(doc.text, "Note: Buy milk.")
        XCTAssertEqual(strip.label.text, "and")
        strip.cancelButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(pings, [.start, .cancel])
        XCTAssertTrue(strip.isHidden)
        XCTAssertEqual(doc.text, "Note: Buy milk.", "the tail dropped")
        c.disappear()
        withExtendedLifetime(kb) {}
    }

    /// ✕ and Done hug the edges, the words between them, a short status or a long tail (#600).
    func testStripLayout() {
        let strip = DictationStrip(done: {}, cancel: {})
        strip.frame = CGRect(x: 0, y: 0, width: 402, height: SuggestionBar.height)
        for s in [DictationClient.Strip.listening(""), .listening(String(repeating: "and then some ", count: 9))] {
            strip.show(s)
            strip.setNeedsLayout()
            strip.layoutIfNeeded()
            let cancel = strip.cancelButton.convert(strip.cancelButton.bounds, to: strip)
            let done = strip.doneButton.convert(strip.doneButton.bounds, to: strip)
            let label = strip.label.convert(strip.label.bounds, to: strip)
            XCTAssertLessThan(cancel.minX, 8)
            XCTAssertGreaterThanOrEqual(cancel.width, 44)
            XCTAssertLessThan(cancel.maxX, 64, "the ✕ at the edge, not centred in a wide button")
            XCTAssertGreaterThan(done.maxX, 402 - 8)
            XCTAssertGreaterThanOrEqual(label.minX, cancel.maxX)
            XCTAssertLessThanOrEqual(label.maxX, done.minX)
        }
        // #2412: a taller strip (the terminal's two-row bar) wraps to three lines, the newest
        // words last; a short status is never cut.
        strip.frame = CGRect(x: 0, y: 0, width: 402, height: 88)
        let long = (1...60).map { "word\($0)" }.joined(separator: " ")
        strip.show(.listening(long))
        strip.layoutIfNeeded()
        let shown = strip.label.text ?? ""
        XCTAssertEqual(strip.label.numberOfLines, 3)
        XCTAssertTrue(shown.hasPrefix("…word"), shown)
        XCTAssertTrue(shown.hasSuffix("word60"), shown)
        XCTAssertGreaterThan(shown.count, 60, "more than one line's worth")
        XCTAssertLessThanOrEqual(strip.label.frame.height, 88)
        strip.show(.listening(""))
        strip.layoutIfNeeded()
        XCTAssertEqual(strip.label.text, "Listening…")
    }
}
