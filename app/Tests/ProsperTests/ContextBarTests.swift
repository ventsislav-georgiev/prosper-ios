import XCTest
import SwiftUI
import UIKit.UIGestureRecognizerSubclass
@testable import Prosper
import SwiftTerm

/// #2081: the session screen's context bar (subagents, shells, open PRs, "X-ray") and its drawer.
final class ContextBarTests: XCTestCase {

    private func prs(_ n: Int) -> SessionMeta {
        SessionMeta(open: (0..<n).map { .init(url: nil, repo: "o/r", num: $0 + 1, title: "") })
    }

    /// #2134: all five counts, always, in order; zero or missing is disabled, never left out.
    func testCountsAlwaysShownDisabledAtZeroOrMissing() {
        var s = DchSession(name: "a")
        var c = s.contextCounts()
        XCTAssertEqual(c.map(\.tab), [.prs, .questions, .schedules, .agents, .shells])
        XCTAssertEqual(c.map(\.group), [.inbox, .inbox, .inbox, .agents, .agents])
        XCTAssertEqual(c.map(\.n), [nil, nil, nil, 0, nil])
        XCTAssertEqual(c.map(\.enabled), [false, false, false, false, false])
        XCTAssertEqual(c.map(\.text), [nil, nil, nil, nil, nil], "#2140: disabled slots draw the glyph alone, no 0 or –")
        XCTAssertEqual(c.map(\.spoken), ["Open pull requests unavailable", "Open questions unavailable", "Pending schedules unavailable",
                                         "No agents", "Running shells unavailable"])

        s.agents = 2; s.shells = 1; s.meta = prs(3)
        c = s.contextCounts(questions: 1, schedules: 0)
        XCTAssertEqual(c.map(\.n), [3, 1, 0, 2, 1])
        XCTAssertEqual(c.map(\.enabled), [true, true, false, true, true])
        XCTAssertEqual(c.map(\.text), ["3", "1", nil, "2", "1"], "enabled slots draw their count")
        XCTAssertEqual(c.map(\.spoken), ["3 open pull requests", "1 open question", "No pending schedules",
                                         "2 agents", "1 running shell"])

        s.meta = SessionMeta(open: prs(3).open, openTotal: 120)
        XCTAssertEqual(s.contextCounts().first?.n, 120)

        s.agents = 1; s.shells = 0; s.meta = SessionMeta(merged: 4)
        c = s.contextCounts(questions: 0, schedules: 2)
        XCTAssertEqual(c.map(\.enabled), [false, false, true, true, false], "merged-only PRs: nothing open")
        XCTAssertEqual(c.map(\.spoken), ["No open pull requests", "No open questions", "2 pending schedules",
                                         "1 agent", "No running shells"])
    }

    /// #2098: model and effort text; nil when both are absent.
    func testModelAndEffortText() {
        var s = DchSession(name: "a")
        XCTAssertNil(s.contextModelText)
        XCTAssertNil(s.contextModelSpoken)
        s.model = "opus"; s.effort = "high"; s.agents = 2
        XCTAssertEqual(s.contextModelText, "opus · high")
        XCTAssertEqual(s.contextModelSpoken, "model opus, high effort")
        s.effort = nil
        XCTAssertEqual(s.contextModelText, "opus")
        XCTAssertEqual(s.contextModelSpoken, "model opus")
        s.model = nil; s.effort = "high"
        XCTAssertEqual(s.contextModelText, "high effort")
        XCTAssertEqual(s.contextModelSpoken, "high effort")
    }

    /// #2098: hosts the bar in a UIHostingController at `width`; the bar reports the X-ray label's
    /// and the model text's frames through preference keys (SwiftUI frames can't be read from UIKit).
    @MainActor private func frames(_ s: DchSession, width: CGFloat, questions: Int? = 66, schedules: Int? = 55)
        -> (xray: CGRect, model: CGRect, slots: [CGRect]) {
        var f = (xray: CGRect.zero, model: CGRect.zero, slots: [CGRect]())
        let root = ContextBar(session: s, questions: questions, schedules: schedules, open: { _, _ in })
            .onPreferenceChange(XrayFrameKey.self) { f.xray = $0 }
            .onPreferenceChange(SlotFramesKey.self) { f.slots = $0 }
            .onPreferenceChange(ModelFrameKey.self) { f.model = $0 }
        let host = UIHostingController(rootView: root)
        let win = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 200))
        win.rootViewController = host; win.makeKeyAndVisible()
        host.view.frame = win.bounds
        host.view.setNeedsLayout(); host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        return f
    }

    /// #2098: at 320 pt with big counts and a long model name, X-ray is wholly inside the bar at its
    /// right edge (#2134) and the model text is cut below its ideal width.
    @MainActor func testXrayStaysVisibleAtNarrowWidth() {
        var s = DchSession(name: "a")
        s.agents = 88; s.shells = 99; s.meta = prs(77)
        s.model = "claude-opus-4-7-with-a-very-long-name-indeed"; s.effort = "xhigh"
        let f = frames(s, width: 320), ideal = frames(s, width: 2000).model.width
        XCTAssertGreaterThanOrEqual(f.xray.width, 44, "the button was measured, a full hit target")
        XCTAssertEqual(f.xray.maxX, 320 - 8, accuracy: 0.5, "at the right edge of the bar inside its 8 pt padding")
        XCTAssertGreaterThanOrEqual(f.xray.minX, f.model.maxX, "after the model text")
        XCTAssertLessThan(f.model.width, ideal - 1, "the model text truncates")
    }

    /// #2140: five slots of one width and one gap (>= 6), where they are whether the counts are zero or
    /// live (2 digits); at 320 pt they shrink (not below 44) and 12/34/5/67/8 fit whole before X-ray.
    @MainActor func testSlotsAreEvenAndStable() {
        for width in [402.0, 320.0] {
            var zero = DchSession(name: "a"); zero.agents = 0; zero.shells = 0
            var live = DchSession(name: "a"); live.agents = 12; live.shells = 34; live.meta = prs(56)
            let z = frames(zero, width: width, questions: 0, schedules: 0)
            let l = frames(live, width: width, questions: 78, schedules: 90)
            XCTAssertEqual(l.slots.count, 5)
            XCTAssertEqual(z.slots, l.slots, "nothing moves from zero to live at \(width)")
            XCTAssertEqual(Set(l.slots.map { $0.width.rounded() }).count, 1, "one width")
            XCTAssertGreaterThanOrEqual(l.slots[0].width, 44)
            let gaps = zip(l.slots, l.slots.dropFirst()).map { $1.minX - $0.maxX }
            XCTAssertGreaterThanOrEqual(gaps.min() ?? 0, 6 - 0.01)
            XCTAssertEqual(gaps.max() ?? 0, gaps.min() ?? 0, accuracy: 0.5, "one gap")
            XCTAssertLessThanOrEqual(l.slots[4].maxX + 4, l.xray.minX, "X-ray is after the slots")
        }
        var s = DchSession(name: "a"); s.agents = 12; s.shells = 34; s.meta = prs(5)
        let f = frames(s, width: 320, questions: 67, schedules: 8)
        XCTAssertEqual(f.slots[0].width, 46, accuracy: 0.5, "320 pt: one 46 pt slot, as wide as the bar allows")
        XCTAssertEqual(f.slots[0].minX, 8, accuracy: 0.5)
        XCTAssertLessThanOrEqual(f.slots[4].maxX + 4, f.xray.minX)
        XCTAssertEqual(ContextCount(n: 120, spoken: "", group: .agents, tab: .agents).text, "99+")
        XCTAssertTrue(ContextCount(n: 120, spoken: "", group: .agents, tab: .agents).compact)
        XCTAssertFalse(ContextCount(n: 12, spoken: "", group: .agents, tab: .agents).compact)
        XCTAssertEqual(ContextCount(n: 99, spoken: "", group: .agents, tab: .agents).text, "99")
    }

    /// #3347: at the largest text size every count, "99+" too, stays 2 pt inside its key, with the voice button and without.
    @MainActor func testCountsStayInTheirKeysAtTheLargestText() throws {
        for (n, width, size, talks) in [88, 188].flatMap({ n in [402.0, 320].flatMap { w in [DynamicTypeSize.large, .accessibility5].flatMap { s in [false, true].map { (n, w, s, $0) } } } }) {
            var s = DchSession(name: "a", state: "idle", agent: "claude"); s.agents = n; s.shells = n; s.meta = prs(n); s.model = "opus"
            let label = "\(n) \(width) \(size) \(talks)", rig = talks ? VoiceModeRig(s) : nil
            var slots: [CGRect] = []
            let host = UIHostingController(rootView: ContextBar(session: s, questions: n, schedules: n, voice: rig?.voice, open: { _, _ in })
                .onPreferenceChange(SlotFramesKey.self) { slots = $0 }.dynamicTypeSize(size))
            let win = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 200))
            win.rootViewController = host; win.makeKeyAndVisible()
            defer { win.isHidden = true }
            host.view.frame = win.bounds; host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            XCTAssertEqual(slots.count, 5)
            let bar = try XCTUnwrap(find(host.view, slots))
            let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.preferredRange = .standard
            let image = UIGraphicsImageRenderer(bounds: bar, format: format).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            let w = Int(bar.width), h = Int(bar.height)
            var px = [UInt8](repeating: 0, count: w * h)
            let c = try XCTUnwrap(CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            c.draw(try XCTUnwrap(image.cgImage), in: CGRect(x: 0, y: 0, width: w, height: h))
            /// How much a column differs along the glyphs' middle, clear of the key's border and its round corners.
            func spread(_ x: Int) -> Int { let col = (14..<h - 14).map { Int(px[$0 * w + x]) }; return col.max()! - col.min()! }
            for (i, k) in slots.enumerated() {
                let left = Int(k.minX.rounded(.up)) + 1, right = Int(k.maxX.rounded(.down)) - 2   // the first columns inside the 1 pt border
                XCTAssertGreaterThan((left + 4..<right - 4).map(spread).max()!, 40, "\(label): \(i) was drawn")
                for x in [Int(k.minX) - 2, left, right, Int(k.maxX) + 2] { XCTAssertLessThan(spread(x), 40, "\(label): \(i) reaches \(x) of \(k)") }
            }
        }
    }

    /// The 40 pt strip of `view` the slots lie in, in its coordinates (the bar is centred in the host).
    @MainActor private func find(_ view: UIView, _ slots: [CGRect]) -> CGRect? {
        guard let s = slots.first else { return nil }
        let safe = view.bounds.inset(by: view.safeAreaInsets)
        return CGRect(x: 0, y: (safe.midY - s.midY).rounded(), width: view.bounds.width, height: ContextBar.height)
    }

    /// #2098: on a 402 pt phone "opus · high" is drawn whole, at its ideal width.
    @MainActor func testModelTextWholeOnAWidePhone() {
        var s = DchSession(name: "a")
        s.agents = 2; s.model = "opus"; s.effort = "high"
        let f = frames(s, width: 402), ideal = frames(s, width: 2000).model.width
        XCTAssertGreaterThan(ideal, 20, "the text was measured")
        XCTAssertEqual(f.model.width, ideal, accuracy: 0.5, "no truncation")
    }

    /// #2115: under an inline nav bar, the bar's accessibility elements lie in the 40 pt bar only,
    /// not the `.bar` material that runs up under the nav bar (QA saw (0,0,402,148)), so the
    /// back button stays its own target. #2134: one element per button.
    @MainActor func testAccessibilityFrameIsTheBarOnly() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 700)
        var s = DchSession(name: "t"); s.agents = 2
        let host = UIHostingController(rootView: NavigationStack {
            Color.clear
                .safeAreaInset(edge: .top, spacing: 0) { ContextBar(session: s, open: { _, _ in }) }
                .navigationTitle("t").navigationBarTitleDisplayMode(.inline)
        })
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        // SwiftUI builds its accessibility nodes only for an assistive client: switch on the
        // automation flag XCUITest uses (libAccessibility, test target only).
        let sym = try XCTUnwrap(dlsym(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW), "_AXSSetAutomationEnabled"))
        let automation = unsafeBitCast(sym, to: (@convention(c) (Bool) -> Void).self)
        automation(true)
        defer { automation(false) }
        // #2188: poll (bounded) until the nav controller exists and its bar is laid out, not a fixed wait.
        func navController() -> UINavigationController? {
            host.children.first as? UINavigationController ?? host.children.lazy.compactMap { $0.navigationController }.first
        }
        // At least the old 0.5 s (the accessibility tree settles too), then until laid out, at most 5 s.
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let deadline = Date().addingTimeInterval(4.5)
        while Date() < deadline {
            if let n = navController(), n.navigationBar.convert(n.navigationBar.bounds, to: nil).maxY > 40 { break }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        func find(_ o: NSObject, _ label: String, _ depth: Int = 0) -> NSObject? {
            if o.accessibilityLabel == label, o.isAccessibilityElement { return o }
            guard depth < 40 else { return nil }
            var kids = (o.accessibilityElements as? [NSObject]) ?? []
            let n = o.accessibilityElementCount()
            if n > 0, n != NSNotFound { kids += (0..<n).compactMap { o.accessibilityElement(at: $0) as? NSObject } }
            if let v = o as? UIView { kids += v.subviews }
            return kids.lazy.compactMap { find($0, label, depth + 1) }.first
        }
        let nav = try XCTUnwrap(navController())
        let navBottom = nav.navigationBar.convert(nav.navigationBar.bounds, to: nil).maxY
        XCTAssertGreaterThan(navBottom, 40, "the nav bar was laid out")
        for label in ["2 agents", "Open questions unavailable", "X-ray"] {
            let f = try XCTUnwrap(find(host.view, label), "\(label): its own element").accessibilityFrame
            if label == "X-ray" { XCTAssertEqual(f.height, ContextBar.height, accuracy: 0.5, "the full bar height is the hit area: \(f)") }
            XCTAssertLessThanOrEqual(f.height, ContextBar.height + 0.5, "\(label) is within the bar: \(f)")
            XCTAssertGreaterThanOrEqual(f.minY, navBottom - 0.5, "\(label) starts under the nav bar: \(f)")
            XCTAssertLessThanOrEqual(f.maxY, navBottom + ContextBar.height + 0.5, "\(label) ends with the bar: \(f)")
        }
    }

    func testDecodeListShells() throws {
        let rows = try ProsperTransport.decodeList(Data(#"[{"name":"a","shells":2},{"name":"b"},{"name":"c","shells":-1},{"name":"d","shells":"3"},{"name":"e","shells":true},{"name":"f","shells":1.5},{"name":"g","shells":0}]"#.utf8))
        XCTAssertEqual(rows.map(\.shells), [2, nil, nil, nil, nil, nil, 0])
    }

    func testDecodeListQuestions() throws {
        let rows = try ProsperTransport.decodeList(Data(#"[{"name":"a","questions":2},{"name":"b"},{"name":"c","questions":-1},{"name":"d","questions":"3"},{"name":"e","questions":1.5},{"name":"g","questions":0}]"#.utf8))
        XCTAssertEqual(rows.map(\.questions), [2, nil, nil, nil, nil, 0])
    }

    func testBarQuestionsPrecedence() {
        var s = DchSession(name: "a")
        XCTAssertEqual(s.barQuestions(polled: 4), 4, "unknown: the poll")
        s.questions = 0
        XCTAssertEqual(s.barQuestions(polled: 4), 0, "0 is known")
        s.questions = 7
        XCTAssertEqual(s.barQuestions(polled: 4), 7)
    }

    func testDecodeListSchedules() throws {
        let rows = try ProsperTransport.decodeList(Data(#"[{"name":"a","schedules":2},{"name":"b"},{"name":"c","schedules":-1},{"name":"d","schedules":"3"},{"name":"e","schedules":1.5},{"name":"g","schedules":0}]"#.utf8))
        XCTAssertEqual(rows.map(\.schedules), [2, nil, nil, nil, nil, 0])
    }

    func testBarSchedulesPrecedence() {
        var s = DchSession(name: "a")
        XCTAssertEqual(s.barSchedules(polled: 4), 4, "unknown: the poll")
        s.schedules = 0
        XCTAssertEqual(s.barSchedules(polled: 4), 0, "0 is known")
        s.schedules = 7
        XCTAssertEqual(s.barSchedules(polled: 4), 7)
    }

    func testInboxTabs() {
        var s = DchSession(name: "a")
        XCTAssertEqual(TerminalScreen.inboxTabs(for: s), [.questions, .schedules])
        s.questions = 0
        XCTAssertEqual(TerminalScreen.inboxTabs(for: s), [.schedules])
        s.schedules = 0; s.questions = nil
        XCTAssertEqual(TerminalScreen.inboxTabs(for: s), [.questions])
        s.questions = 1
        XCTAssertEqual(TerminalScreen.inboxTabs(for: s), [])
    }

    /// The bar draws the list's current row, found by name; a row the list lost keeps the one opened.
    func testLiveRowUpdatesTheCounts() {
        let opened = DchSession(name: "a")
        var now = DchSession(name: "a"); now.agents = 3; now.meta = prs(2)
        XCTAssertEqual(opened.live(in: [DchSession(name: "b"), now]).contextCounts().map(\.n), [2, nil, nil, 3, nil])
        XCTAssertEqual(opened.live(in: [DchSession(name: "b")]), opened)
        XCTAssertEqual(ContextBar(session: opened.live(in: [now]), open: { _, _ in }).session.agents, 3)
    }

    /// The screen's own refresh (the list's poll ends on the push) takes the row from a fresh list.
    func testLiveRowFromAFreshList() async {
        let spy = SpyTransport()
        var row = DchSession(name: "t"); row.agents = 3
        spy.list = [DchSession(name: "x"), row]
        let got = await TerminalScreen.liveRow(DchSession(name: "t"), over: spy)
        XCTAssertEqual(got?.agents, 3)
        XCTAssertEqual(got?.contextCounts().first { $0.tab == .agents }?.spoken, "3 agents")
        XCTAssertEqual(spy.lists, 1)
    }

    /// #2133: ten 70 pt capsules wrap at a phone width and none leaves it.
    func testFlowLayoutWrapsWithinWidth() {
        let f = FlowLayout.frames(Array(repeating: CGSize(width: 70, height: 30), count: 10), width: 375, spacing: 6)
        XCTAssertEqual(f.count, 10)
        XCTAssertGreaterThan(Set(f.map(\.minY)).count, 1)
        XCTAssertLessThanOrEqual(f.map(\.maxX).max() ?? 0, 375)
        XCTAssertEqual(f[0].origin, .zero)
        XCTAssertEqual(f.filter { $0.minX == 0 }.count, Set(f.map(\.minY)).count, "each row starts at the leading edge")
    }

    /// Hosted for real: the bar sits between the nav bar and the terminal, and the right-edge
    /// swipe presents the drawer. The bar's button runs the same `TermHandle.openDrawer`; a
    /// unit test can't tap SwiftUI, nor read its accessibility tree without VoiceOver on.
    /// #2102: the segment is short, the section header and VoiceOver keep the full name.
    func testSegmentTitlesAreShort() {
        XCTAssertEqual(XrayTab.prs.segmentTitle, "PRs")
        XCTAssertEqual(XrayTab.prs.title, "Pull requests")
        for t in XrayTab.allCases where t != .prs { XCTAssertEqual(t.segmentTitle, t.title) }
        XCTAssertTrue(XrayTab.allCases.allSatisfy { $0.segmentTitle.count <= 9 })
    }

    /// #2243: counts in the titles and VoiceOver labels; zero is known-empty, nil is unknown.
    func testCountedTitles() {
        XCTAssertEqual(XrayTab.title(.prs, count: 11), "PRs 11")
        XCTAssertEqual(XrayTab.title(.questions, count: 16), "Questions 16")
        XCTAssertEqual(XrayTab.title(.agents, count: 0), "Agents 0")
        XCTAssertEqual(XrayTab.title(.shells, count: 3), "Shells 3")
        XCTAssertEqual(XrayTab.title(.prs, count: nil), "PRs")
        XCTAssertEqual(XrayTab.title(.tasks, count: 4), "Tasks")
        XCTAssertEqual(XrayTab.spoken(.prs, count: 11), "Pull requests, 11 open")
        XCTAssertEqual(XrayTab.spoken(.questions, count: 16), "Questions, 16 open")
        XCTAssertEqual(XrayTab.spoken(.agents, count: 2), "Agents, 2 running")
        XCTAssertEqual(XrayTab.spoken(.shells, count: 3), "Shells, 3")
        XCTAssertEqual(XrayTab.spoken(.prs, count: 0), "Pull requests, 0 open")
        XCTAssertEqual(XrayTab.spoken(.prs, count: nil), "Pull requests")
        XCTAssertEqual(XrayTab.spoken(.memory, count: 2), "Memory")
    }

    /// #2243: Agents count the live (running, background) subagents; Shells every row; unread lists are unknown.
    func testTabCountsFromLists() throws {
        let now = Date()
        let agents = ["running", "background", "done", "failed"].compactMap { XrayLists.agent(["type": "w", "state": $0], now: now) }
        XCTAssertEqual(XrayTab.count(.agents, items: agents), 2)
        XCTAssertEqual(XrayTab.count(.agents, items: []), 0)
        XCTAssertNil(XrayTab.count(.agents, items: nil))
        XCTAssertEqual(XrayTab.count(.shells, items: [XrayItem(title: "a", detail: ""), XrayItem(title: "b", detail: "")]), 2)
        XCTAssertEqual(XrayTab.count(.questions, items: [XrayItem(title: "a", detail: ""), XrayItem(title: "b", detail: "", open: false)]), 1)
        XCTAssertNil(XrayTab.count(.tasks, items: []))
    }

    /// #2259: a whole list keeps its count under Updating...; cut rows and no list show none.
    func testTabCountKeepsAWholeListWhileUpdating() {
        let rows = [XrayItem(title: "a", detail: ""), XrayItem(title: "b", detail: "", open: false), XrayItem(title: "c", detail: "")]
        var s = XrayLists.Shown()
        func n(_ t: XrayTab) -> XrayTab.Count { XrayDrawer.tabCount(t, shown: s, final: s.settled.contains(t), unavailable: false) }
        XCTAssertEqual(n(.questions), .loading)
        s.got(.questions, rows, whole: true)   // cached, not settled
        XCTAssertEqual(n(.questions), .known(2))
        s.got(.questions, rows + rows, whole: false)
        s.settle(.questions, final: false, partial: true)
        XCTAssertEqual(n(.questions), .known(2), "R4: a kept whole list under Updating… keeps its count")
        s.got(.shells, rows, whole: false)
        s.settle(.shells, final: true, partial: true)
        XCTAssertEqual(n(.shells), XrayTab.Count.none, "cut rows that ended: no count, no loader")
    }

    /// #2530 (Mac #2525 countLoading): a tab whose count is not known yet holds the loader: Reading… (no list), an empty
    /// kept list not yet final, cut rows under "Updating…". A failure with nothing shown, or no reads, has none.
    func testTabCountLoadsUntilKnown() {
        let rows = [XrayItem(title: "a", detail: ""), XrayItem(title: "b", detail: "")]
        var s = XrayLists.Shown()
        XCTAssertEqual(XrayDrawer.tabCount(.agents, shown: s, final: false, unavailable: false), .loading, "Reading…")
        XCTAssertEqual(XrayDrawer.tabCount(.agents, shown: s, final: false, unavailable: true), XrayTab.Count.none, "failed, nothing shown")
        XCTAssertEqual(XrayDrawer.tabCount(.agents, shown: s, final: true, unavailable: true), XrayTab.Count.none, "no reads")
        s.got(.questions, [], whole: true)   // an empty cached list, not final: the body says Reading…
        XCTAssertEqual(XrayDrawer.tabCount(.questions, shown: s, final: false, unavailable: false), .loading)
        s.got(.shells, rows, whole: false)   // #2530: cut rows land at once
        XCTAssertEqual(XrayDrawer.tabCount(.shells, shown: s, final: false, unavailable: false), .loading, "cut rows: the loader")
        XCTAssertEqual(XrayDrawer.tabCount(.shells, shown: s, final: false, unavailable: true), .loading, "cut rows shown: still the loader")
        XCTAssertEqual(XrayTab.title(.questions, .loading), "Questions \u{2026}")
        XCTAssertEqual(XrayTab.spoken(.questions, .loading), "Questions, loading")
        XCTAssertEqual(XrayTab.title(.agents, .known(2)), "Agents 2")
        XCTAssertEqual(XrayTab.spoken(.agents, .known(2)), "Agents, 2 running")
        XCTAssertEqual(XrayTab.title(.shells, .none), "Shells")
        XCTAssertEqual(XrayTab.spoken(.shells, .none), "Shells")
        XCTAssertEqual(XrayTab.title(.tasks, .loading), "Tasks", "a tab with no count slot gets no loader")
        XCTAssertEqual(XrayTab.spoken(.tasks, .loading), "Tasks")
    }

    /// #2530 (Mac #2525 (d)): a final empty Questions answer is a known 0 ("Questions 0"), not a blank; said unavailable
    /// (a failed re-read over it) it has none, as its body's "Questions unavailable".
    func testFinalEmptyQuestionsIsAKnownZero() {
        var s = XrayLists.Shown()
        s.got(.questions, [], whole: true); s.settle(.questions, final: true, partial: false)
        let n = XrayDrawer.tabCount(.questions, shown: s, final: true, unavailable: false)
        XCTAssertEqual(n, .known(0))
        XCTAssertEqual(XrayTab.title(.questions, n), "Questions 0")
        XCTAssertEqual(XrayTab.spoken(.questions, n), "Questions, 0 open")
        XCTAssertEqual(XrayDrawer.tabCount(.questions, shown: s, final: true, unavailable: true), XrayTab.Count.none)
    }

    /// #2197: claude and codex only; nil and anything unexpected get no bar and no drawer.
    func testXrayOfferedForAgentSessionsOnly() {
        func s(_ a: String?) -> DchSession { var x = DchSession(name: "t"); x.agent = a; return x }
        XCTAssertTrue(TerminalScreen.offersXray(s("claude")))
        XCTAssertTrue(TerminalScreen.offersXray(s("codex")))
        XCTAssertFalse(TerminalScreen.offersXray(s(nil)))
        XCTAssertFalse(TerminalScreen.offersXray(s("bash")))
        XCTAssertFalse(TerminalScreen.offersXray(nil))
        var o = s(nil); o.claudeSessionId = "abc"
        XCTAssertTrue(TerminalScreen.offersXray(o), "older host: a claude session id means Claude")
        o.claudeSessionId = ""
        XCTAssertFalse(TerminalScreen.offersXray(o))
        let rows = try? ProsperTransport.decodeList(Data(#"[{"name":"a","claude_session_id":"x"},{"name":"b","claude_session_id":""}]"#.utf8))
        XCTAssertEqual(rows?.map { TerminalScreen.offersXray($0) }, [true, false])
        let h = TermHandle()
        h.openDrawer()
        XCTAssertFalse(h.drawerShown, "a shell's handle never opens the drawer")
        h.offersXray = true
        h.openDrawer()
        XCTAssertTrue(h.drawerShown)
    }

    func testBarAndEdgeSwipeOpenTheDrawer() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        var live = DchSession(name: "t"); live.agents = 2; live.agent = "claude"
        let spy = SpyTransport()
        let host = UIHostingController(rootView: NavigationStack {
            TerminalScreen(transport: spy, session: live, live: live)
        })
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func spin(_ s: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
        func until(_ ok: () -> Bool) { for _ in 0..<40 where !ok() { spin(0.1) } }
        spin(0.5)
        func find(_ vc: UIViewController) -> TerminalHostVC? {
            vc as? TerminalHostVC ?? vc.children.lazy.compactMap(find).first
        }
        let vc = try XCTUnwrap(find(host))
        // The terminal sits under the bar: its top is ~40 pt below the nav bar's bottom.
        let nav = try XCTUnwrap(host.children.first as? UINavigationController ?? host.children.lazy.compactMap { $0.navigationController }.first)
        let top = vc.view.convert(vc.view.bounds, to: window).minY
        XCTAssertGreaterThanOrEqual(top - nav.navigationBar.frame.maxY, 30, "the terminal is under the context bar")

        // #2100: the grid's top is a whole row; the partial strip SwiftTerm leaves there once
        // rows have scrolled is masked, and nothing is before (#2830).
        let tvv = try XCTUnwrap(vc.view.subviews.first { $0 is SwiftTerm.TerminalView } as? SwiftTerm.TerminalView)
        let cell = tvv.caretFrame.height
        let strip = tvv.bounds.height.truncatingRemainder(dividingBy: cell)
        XCTAssertEqual(try XCTUnwrap(vc.view.layer.mask).frame.minY, 0, accuracy: 0.5, "nothing has scrolled")
        tvv.feed(text: String(repeating: "x\r\n", count: 80))
        spin(0.1)
        let mask = try XCTUnwrap(vc.view.layer.mask, "the view masks the partial row")
        XCTAssertEqual(mask.frame.minY, strip, accuracy: 0.5)
        XCTAssertEqual(mask.frame.maxY, vc.view.bounds.maxY, "the mask leaves the rest whole")

        // #2108: no mask while the keyboard lifts the content; one at the row edge once it lands.
        func post(_ name: Notification.Name, _ frame: CGRect) {
            NotificationCenter.default.post(name: name, object: nil, userInfo: [
                UIResponder.keyboardFrameEndUserInfoKey: NSValue(cgRect: frame),
                UIResponder.keyboardAnimationDurationUserInfoKey: 0.4])
        }
        func edgeOK() -> Bool {
            guard let m = vc.view.layer.mask else { return false }
            let c = tvv.caretFrame.height
            var r = (tvv.frame.minY + tvv.bounds.height.truncatingRemainder(dividingBy: c)).truncatingRemainder(dividingBy: c)
            if r < 0 { r += c }
            return abs(m.frame.minY - ((r < 0.5 || c - r < 0.5) ? 0 : r)) < 0.5
        }
        let kb = CGRect(x: 0, y: 400, width: 390, height: 300)
        post(UIResponder.keyboardWillChangeFrameNotification, kb)
        XCTAssertNotEqual(tvv.transform.ty, 0, "the keyboard lifted the content")
        XCTAssertNil(vc.view.layer.mask, "no mask while the content slides")
        vc.view.layoutIfNeeded()
        XCTAssertNil(vc.view.layer.mask, "a layout pass mid-animation keeps it off")
        until { vc.view.layer.mask != nil }
        XCTAssertTrue(edgeOK(), "the mask is back at the row edge")
        // A dismissal as the app gets it: the frame change and the hide, both to the same rest.
        // The second finds the content already headed there: its no-op animation must not
        // end the move (that put the resting mask back as a band for the whole lower).
        let gone = CGRect(x: 0, y: 700, width: 390, height: 300)
        for hideFirst in [false, true] {
            post(UIResponder.keyboardWillChangeFrameNotification, kb)
            until { vc.view.layer.mask != nil }
            if hideFirst { post(UIResponder.keyboardWillHideNotification, gone) }
            post(UIResponder.keyboardWillChangeFrameNotification, gone)
            if !hideFirst { post(UIResponder.keyboardWillHideNotification, gone) }
            for _ in 0..<6 {
                spin(0.05)
                XCTAssertNil(vc.view.layer.mask, "no mask while the content lowers (hide first: \(hideFirst))")
            }
            until { vc.view.layer.mask != nil }
            XCTAssertEqual(tvv.transform.ty, 0)
            XCTAssertTrue(edgeOK(), "the mask is back at rest after the lower")
        }
        // A raise and an at-once lower: one mask, correct, after the last animation.
        post(UIResponder.keyboardWillHideNotification, CGRect(x: 0, y: 700, width: 390, height: 300))
        post(UIResponder.keyboardWillChangeFrameNotification, kb)
        post(UIResponder.keyboardWillHideNotification, CGRect(x: 0, y: 700, width: 390, height: 300))
        XCTAssertNil(vc.view.layer.mask)
        spin(0.2)
        XCTAssertNil(vc.view.layer.mask, "the stale completion left the mask off")
        until { vc.view.layer.mask != nil }
        XCTAssertEqual(tvv.transform.ty, 0)
        XCTAssertEqual(try XCTUnwrap(vc.view.layer.mask).frame.minY, strip, accuracy: 0.5, "back to the resting mask")
        until { spy.lists > 0 }
        XCTAssertEqual(spy.lists, 1, "the screen lists its row once on appearing")
        let edge = try XCTUnwrap(vc.view.gestureRecognizers?.lazy.compactMap { $0 as? UIScreenEdgePanGestureRecognizer }.first)
        XCTAssertEqual(edge.edges, .right)
        // A began swipe: the recognizer sends its action to the host VC.
        edge.state = .began
        until { host.presentedViewController != nil }
        XCTAssertNotNil(host.presentedViewController, "the swipe opened no drawer")
        until { spy.lists > 1 }
        XCTAssertEqual(spy.lists, 2, "opening the drawer lists at once")
        host.dismiss(animated: false)
        until { host.presentedViewController == nil }
    }

    /// The terminal's host in a window whose height leaves about half a row over, so an offset
    /// at the content's end cuts a row in half.
    @MainActor private func maskRig() throws -> (UIWindow, TerminalHostVC, SwiftTerm.TerminalView) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let vc = TerminalHostVC(conn: SessionConnection(transport: SpyTransport(), session: DchSession(name: "t")),
                                handle: TermHandle())
        // In the app the safe area above is the header's, outside this view.
        let parent = UIViewController()
        parent.addChild(vc)
        parent.view.addSubview(vc.view)
        vc.didMove(toParent: parent)
        window.rootViewController = parent
        window.makeKeyAndVisible()
        vc.view.frame = CGRect(x: 0, y: 100, width: 390, height: 600)
        vc.view.layoutIfNeeded()
        let tv = try XCTUnwrap(vc.view.subviews.first { $0 is SwiftTerm.TerminalView } as? SwiftTerm.TerminalView)
        let cell = tv.caretFrame.height
        vc.view.frame.size.height += cell * 1.5 - tv.bounds.height.truncatingRemainder(dividingBy: cell)
        vc.view.layoutIfNeeded()
        XCTAssertEqual(tv.frame.minY, 0, "the terminal starts at the view's top")
        XCTAssertEqual(tv.bounds.height.truncatingRemainder(dividingBy: cell), cell / 2, accuracy: 1)
        return (window, vc, tv)
    }

    /// Where the first whole row starts in the host's view, measured from the drawn rows: line i
    /// is `caretFrame.height` tall and the caret sits on line yBase + y.
    @MainActor private func firstWholeRow(_ vc: TerminalHostVC, _ tv: SwiftTerm.TerminalView) -> CGFloat {
        var top = tv.convert(tv.caretFrame, to: vc.view).minY
        let cell = tv.caretFrame.height
        while top >= cell - 0.5 { top -= cell }
        while top < -0.5 { top += cell }
        return top
    }

    @MainActor private func assertMask(_ vc: TerminalHostVC, _ tv: SwiftTerm.TerminalView, cuts: Bool, _ what: String,
                            line: UInt = #line) throws {
        let mask = try XCTUnwrap(vc.view.layer.mask, what, line: line)
        let row = firstWholeRow(vc, tv)
        if cuts { XCTAssertGreaterThan(row, 1, "\(what): a row is cut", line: line) }
        else { XCTAssertEqual(row, 0, accuracy: 0.5, "\(what): the first row is whole", line: line) }
        XCTAssertEqual(mask.frame.minY, row, accuracy: 0.5, what, line: line)
        XCTAssertEqual(mask.frame.maxY, vc.view.bounds.maxY, accuracy: 0.5, what, line: line)
        XCTAssertNil(mask.animationKeys(), "\(what): the mask never animates", line: line)
    }

    private func spin(_ s: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

    /// #2830: until something scrolls the first row is whole; the mask comes with the first
    /// scrolled row and goes with a clear, on the alternate screen and after a resize too.
    @MainActor func testTheMaskFollowsTheRealOffset() throws {
        let (window, vc, tv) = try maskRig()
        defer { window.isHidden = true }
        spin(0.1)
        try assertMask(vc, tv, cuts: false, "empty")
        tv.feed(text: "one\r\ntwo")
        spin(0.1)
        try assertMask(vc, tv, cuts: false, "short")

        tv.feed(text: String(repeating: "\r\nx", count: tv.getTerminal().rows - 1))   // one row past the last
        spin(0.1)
        XCTAssertEqual(tv.getTerminal().buffer.yDisp, 1)
        try assertMask(vc, tv, cuts: true, "short, then filled")
        // Output that moves nothing writes nothing.
        let mask = try XCTUnwrap(vc.view.layer.mask)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.backgroundColor = UIColor.red.cgColor
        CATransaction.commit()
        tv.feed(text: "y")
        tv.setNeedsLayout()
        spin(0.1)
        XCTAssertEqual(mask.backgroundColor, UIColor.red.cgColor, "an unchanged mask was written again")
        tv.feed(text: String(repeating: "x\r\n", count: 80))
        spin(0.1)
        try assertMask(vc, tv, cuts: true, "more rows than fit")

        tv.feed(text: "\u{1b}[?1049h\u{1b}[Hfull screen")
        spin(0.1)
        XCTAssertTrue(tv.getTerminal().isCurrentBufferAlternate)
        try assertMask(vc, tv, cuts: false, "alternate screen")
        tv.feed(text: "\u{1b}[?1049l")
        spin(0.1)
        try assertMask(vc, tv, cuts: true, "back from the alternate screen")

        vc.view.frame.size.height -= 3
        spin(0.1)
        try assertMask(vc, tv, cuts: true, "resized")

        tv.feed(text: "\u{1b}cagain")
        spin(0.1)
        XCTAssertEqual(tv.getTerminal().buffer.yDisp, 0)
        try assertMask(vc, tv, cuts: false, "filled, then cleared")
    }

    /// #2830 with the keyboard up: no lift leaves a short session's first row whole; a lift that
    /// cuts a row masks it, with rows scrolled off and without.
    @MainActor func testTheMaskFollowsTheLift() throws {
        let (window, vc, tv) = try maskRig()
        defer { window.isHidden = true }
        let cell = tv.caretFrame.height
        func raise() { raiseKeyboard(vc) }
        tv.feed(text: "one\r\ntwo")
        raise()
        spin(0.4)
        XCTAssertEqual(tv.transform.ty, 0, "two rows need no lift")
        try assertMask(vc, tv, cuts: false, "short, keyboard up")

        // Fills the grid without scrolling; the next keyboard frame lifts it.
        let rows = tv.getTerminal().rows
        tv.feed(text: "\u{1b}[\(rows);1Hlast")
        raise()
        XCTAssertNil(vc.view.layer.mask, "no mask while the content slides")
        tv.feed(text: "\r\nmore")   // the offset moves mid-slide
        tv.layoutIfNeeded()
        XCTAssertNil(vc.view.layer.mask, "a moved offset mid-slide keeps it off")
        spin(0.4)
        XCTAssertLessThan(tv.transform.ty, -cell, "a full grid lifts")
        try assertMask(vc, tv, cuts: true, "scrolled and lifted")

        tv.feed(text: "\u{1b}c\u{1b}[\(rows);1Hlast")
        spin(0.1)
        XCTAssertEqual(tv.contentOffset.y, 0)
        try assertMask(vc, tv, cuts: true, "lifted, nothing scrolled")
    }

    /// The keyboard over the lowest 200 points of the host.
    @MainActor private func raiseKeyboard(_ vc: TerminalHostVC) {
        let v = vc.view.convert(vc.view.bounds, to: nil)
        NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil, userInfo: [
            UIResponder.keyboardFrameEndUserInfoKey: NSValue(cgRect: CGRect(x: 0, y: v.maxY - 200, width: 390, height: 200)),
            UIResponder.keyboardAnimationDurationUserInfoKey: 0.2])
    }

    /// Screen row `row` holds drawn text: pixels off the background in the first ten columns or so.
    @MainActor private func isDrawn(_ vc: TerminalHostVC, _ tv: SwiftTerm.TerminalView, row: Int) throws -> Bool {
        let cell = tv.caretFrame.height
        let y = tv.convert(CGPoint(x: 0, y: CGFloat(tv.getTerminal().buffer.yDisp + row) * cell), to: vc.view).y
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let strip = CGRect(x: 0, y: y + 1, width: 60, height: cell - 2).integral
        let shot = UIGraphicsImageRenderer(bounds: strip, format: format).image { _ in
            XCTAssertTrue(vc.view.drawHierarchy(in: vc.view.bounds, afterScreenUpdates: true))
        }
        let image = try XCTUnwrap(shot.cgImage)
        var px = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let ctx = try XCTUnwrap(CGContext(data: &px, width: image.width, height: image.height, bitsPerComponent: 8,
                                          bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        // The strip's last column of pixels is past the short text: the background.
        let bg = (image.width - 1) * 4
        return stride(from: 0, to: px.count, by: 4).filter { i in
            (0..<3).contains { abs(Int(px[i + $0]) - Int(px[bg + $0])) > 60 }
        }.count > 5
    }

    /// The scroll view agrees with a buffer that has no scrollback, and shows it whole.
    @MainActor private func assertAtTheTop(_ vc: TerminalHostVC, _ tv: SwiftTerm.TerminalView, _ what: String,
                                           line: UInt = #line) throws {
        let cell = tv.caretFrame.height
        XCTAssertEqual(tv.getTerminal().buffer.yDisp, 0, what, line: line)
        XCTAssertEqual(tv.contentOffset.y, 0, "\(what): the offset", line: line)
        XCTAssertEqual(tv.contentSize.height, CGFloat(tv.getTerminal().rows) * cell, accuracy: 0.5,
                       "\(what): the content is the screen's rows", line: line)
        XCTAssertTrue(tv.bounds.contains(tv.caretFrame), "\(what): the caret is in view", line: line)
        try assertMask(vc, tv, cuts: false, what, line: line)
    }

    private static let clear = "\u{1b}[H\u{1b}[2J\u{1b}[3J"
    private static let lines = (1...80).map { "l\($0)\r\n" }.joined()
    @MainActor private func feed(_ vc: TerminalHostVC, _ s: String) { vc.feed(Array(s.utf8)[...]) }

    /// #2831: `clear` drops the scrollback, and the view goes back to the top with the buffer.
    @MainActor func testAClearedScrollbackShowsTheScreen() throws {
        let (window, vc, tv) = try maskRig()
        defer { window.isHidden = true }
        for (what, chunks) in [("one feed", [Self.clear + "$ p"]),
                               ("split", ["\u{1b}[H\u{1b}[2J\u{1b}[", "3J", "$ p"])] {
            feed(vc, Self.lines)
            spin(0.1)
            XCTAssertGreaterThan(tv.contentOffset.y, tv.bounds.height, "\(what): follows the bottom")
            try assertMask(vc, tv, cuts: true, "\(what): long")
            for c in chunks { feed(vc, c) }
            XCTAssertEqual(tv.contentOffset.y, 0, "\(what): at once")
            spin(0.1)
            try assertAtTheTop(vc, tv, what)
            XCTAssertTrue(try isDrawn(vc, tv, row: 0), "\(what): the prompt is drawn")
            XCTAssertFalse(try isDrawn(vc, tv, row: 3), "\(what): an old row is still drawn")
            feed(vc, "\r\n")
        }
        feed(vc, Self.lines)
        spin(0.1)
        XCTAssertEqual(tv.contentOffset.y, tv.contentSize.height - tv.bounds.height, accuracy: 0.5, "follows again")
        try assertMask(vc, tv, cuts: true, "long again")

        tv.scrollUp(lines: 10)
        spin(0.1)
        feed(vc, Self.clear + "$ p")
        spin(0.1)
        try assertAtTheTop(vc, tv, "cleared under a reader")
        feed(vc, Self.lines)
        spin(0.1)
        XCTAssertEqual(tv.contentOffset.y, tv.contentSize.height - tv.bounds.height, accuracy: 0.5, "the reader follows")
    }

    /// #2831: ESC[3J alone keeps the screen's rows, whole; a reader scrolled back into the
    /// dropped rows sees the screen, and follows the output again.
    @MainActor func testDroppedScrollbackAloneKeepsTheScreen() throws {
        let (window, vc, tv) = try maskRig()
        defer { window.isHidden = true }
        // The dropped rows are empty, the screen's are not: only a redraw shows them.
        feed(vc, String(repeating: "\r\n", count: 80) + "\u{1b}[H" + Array(repeating: "x", count: 5).joined(separator: "\r\n"))
        spin(0.1)
        tv.scroll(toPosition: 0)
        spin(0.1)
        XCTAssertEqual(tv.contentOffset.y, 0)
        XCTAssertFalse(try isDrawn(vc, tv, row: 1), "scrolled back to an empty row")
        feed(vc, "\u{1b}[3J")
        spin(0.1)
        try assertAtTheTop(vc, tv, "scrolled back")
        for row in 0..<5 { XCTAssertTrue(try isDrawn(vc, tv, row: row), "row \(row) is drawn") }

        feed(vc, "\u{1b}[\(tv.getTerminal().rows);1H\r\n" + Self.lines)
        spin(0.1)
        XCTAssertEqual(tv.contentOffset.y, tv.contentSize.height - tv.bounds.height, accuracy: 0.5, "follows again")
        let top = tv.getTerminal().getLine(row: 0)?.translateToString(trimRight: true)
        feed(vc, "\u{1b}[3J")
        spin(0.1)
        try assertAtTheTop(vc, tv, "at the bottom")
        XCTAssertEqual(tv.getTerminal().getLine(row: 0)?.translateToString(trimRight: true), top)
        XCTAssertTrue(try isDrawn(vc, tv, row: 0), "the first row is drawn")
    }

    /// #2831: a full-screen program's ESC[3J, and one inside a synchronized update, which is
    /// shown when the update ends.
    @MainActor func testClearsOnTheAlternateScreenAndInAnUpdate() throws {
        let (window, vc, tv) = try maskRig()
        defer { window.isHidden = true }
        feed(vc, Self.lines + "\u{1b}[?1049h" + Self.clear + "tui")
        spin(0.1)
        XCTAssertTrue(tv.getTerminal().isCurrentBufferAlternate)
        try assertAtTheTop(vc, tv, "alternate screen")
        XCTAssertTrue(try isDrawn(vc, tv, row: 0), "the program is drawn")
        feed(vc, Self.lines + Self.clear + "tui")
        spin(0.1)
        try assertAtTheTop(vc, tv, "alternate screen, filled")
        feed(vc, "\u{1b}[?1049l")
        spin(0.1)
        try assertMask(vc, tv, cuts: true, "back from the alternate screen")

        let old = tv.contentOffset.y
        XCTAssertGreaterThan(old, 0)
        feed(vc, "\u{1b}[?2026h" + Self.clear)
        XCTAssertEqual(tv.contentOffset.y, old, "half an update moves nothing")
        feed(vc, "$ p\u{1b}[?2026l")
        spin(0.1)
        try assertAtTheTop(vc, tv, "the update ended")
        XCTAssertTrue(try isDrawn(vc, tv, row: 0), "the update is drawn")
    }

    /// #2831 with the keyboard up: the lift goes with the rows, and the prompt is over the keys.
    @MainActor func testAClearWithTheKeyboardUp() throws {
        let (window, vc, tv) = try maskRig()
        defer { window.isHidden = true }
        feed(vc, Self.lines)
        raiseKeyboard(vc)
        feed(vc, Self.clear)
        tv.layoutIfNeeded()
        XCTAssertNil(vc.view.layer.mask, "no mask while the content slides")
        spin(0.4)
        feed(vc, Self.lines)
        raiseKeyboard(vc)
        spin(0.4)
        XCTAssertLessThan(tv.transform.ty, 0, "a full grid lifts")
        feed(vc, Self.clear + "$ p")
        raiseKeyboard(vc)   // the next measure: the byte path's own is the connection's
        spin(0.4)
        XCTAssertEqual(tv.transform.ty, 0, "one row needs no lift")
        try assertAtTheTop(vc, tv, "keyboard up")
        XCTAssertTrue(try isDrawn(vc, tv, row: 0), "the prompt is drawn")
    }

    /// #2831: output that drops nothing leaves the offset alone: an odd one stays, where a
    /// re-sync would put it right, and so does a reader's.
    @MainActor func testOrdinaryOutputDoesNotMoveTheView() throws {
        let (window, vc, tv) = try maskRig()
        defer { window.isHidden = true }
        feed(vc, "one")
        spin(0.1)
        tv.contentOffset.y = 3
        feed(vc, "x")
        spin(0.1)
        XCTAssertEqual(tv.contentOffset.y, 3, accuracy: 0.5, "a short session was re-synced")
        feed(vc, "\r\n" + String(repeating: Self.lines, count: 20))   // past the scrollback limit, twice
        spin(0.1)
        XCTAssertGreaterThan(CGFloat(tv.getTerminal().buffer.totalLinesTrimmed), tv.contentSize.height / tv.caretFrame.height)
        let odd = tv.contentOffset.y - 3
        tv.contentOffset.y = odd
        feed(vc, "x")
        spin(0.1)
        XCTAssertEqual(tv.contentOffset.y, odd, accuracy: 0.5, "a long session was re-synced")
        tv.scrollUp(lines: 10)
        spin(0.1)
        // The full buffer drops a line per new one: the reader's rows stay, their numbers move.
        let read = tv.getTerminal().getLine(row: 0)?.translateToString(trimRight: true)
        feed(vc, "x\r\ny\r\nz")
        spin(0.1)
        XCTAssertEqual(tv.getTerminal().getLine(row: 0)?.translateToString(trimRight: true), read, "a reader was moved")
        XCTAssertEqual(tv.contentOffset.y, CGFloat(tv.getTerminal().buffer.yDisp) * tv.caretFrame.height, accuracy: 0.5)

        // A grid that grew leaves the alternate screen lines above its rows: not stale either.
        feed(vc, "\u{1b}[?1049h" + Self.lines)
        spin(0.1)
        XCTAssertGreaterThan(tv.contentOffset.y, 3)
        let alt = tv.contentOffset.y - 3
        tv.contentOffset.y = alt
        feed(vc, "x")
        spin(0.1)
        XCTAssertEqual(tv.contentOffset.y, alt, accuracy: 0.5, "the alternate screen was re-synced")
    }
}
