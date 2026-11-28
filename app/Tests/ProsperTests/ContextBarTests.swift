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

    func testCountsWordsAndZerosHidden() {
        var s = DchSession(name: "a")
        XCTAssertEqual(s.contextCounts, [])
        XCTAssertEqual(s.contextAccessibility, "X-ray", "all zero: the button alone")

        s.agents = 2; s.shells = 1; s.meta = prs(3)
        XCTAssertEqual(s.contextCounts.map(\.n), [2, 1, 3])
        XCTAssertEqual(s.contextAccessibility, "2 subagents running, 1 running shell, 3 open pull requests, X-ray")

        s.agents = 1; s.shells = 2; s.meta = prs(1)
        XCTAssertEqual(s.contextAccessibility, "1 subagent running, 2 running shells, 1 open pull request, X-ray")

        s.agents = 0; s.shells = 0; s.meta = SessionMeta(merged: 4)
        XCTAssertEqual(s.contextCounts, [], "zero subagents, zero shells and merged-only PRs show nothing")

        s.shells = nil; s.agents = 5
        XCTAssertEqual(s.contextAccessibility, "5 subagents running, X-ray")
    }

    /// #2098: model and effort after the counts; nil when both are absent.
    func testModelAndEffortText() {
        var s = DchSession(name: "a")
        XCTAssertNil(s.contextModelText)
        XCTAssertEqual(s.contextAccessibility, "X-ray")
        s.model = "opus"; s.effort = "high"; s.agents = 2
        XCTAssertEqual(s.contextModelText, "opus · high")
        XCTAssertEqual(s.contextAccessibility, "2 subagents running, model opus, high effort, X-ray")
        s.effort = nil
        XCTAssertEqual(s.contextModelText, "opus")
        XCTAssertEqual(s.contextAccessibility, "2 subagents running, model opus, X-ray")
        s.model = nil; s.effort = "high"
        XCTAssertEqual(s.contextModelText, "high effort")
        XCTAssertEqual(s.contextAccessibility, "2 subagents running, high effort, X-ray")
    }

    /// #2098: hosts the bar in a UIHostingController at `width`; the bar reports the X-ray label's
    /// and the model text's frames through preference keys (SwiftUI frames can't be read from UIKit).
    @MainActor private func frames(_ s: DchSession, width: CGFloat) -> (xray: CGRect, model: CGRect) {
        var f = (xray: CGRect.zero, model: CGRect.zero)
        let root = ContextBar(session: s, open: {})
            .onPreferenceChange(XrayFrameKey.self) { f.xray = $0 }
            .onPreferenceChange(ModelFrameKey.self) { f.model = $0 }
        let host = UIHostingController(rootView: root)
        let win = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 200))
        win.rootViewController = host; win.makeKeyAndVisible()
        host.view.frame = win.bounds
        host.view.setNeedsLayout(); host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        return f
    }

    /// #2098: at 320 pt with 3 big counts and a long model name, X-ray is wholly inside the bar and the
    /// model text is cut below its ideal width.
    @MainActor func testXrayStaysVisibleAtNarrowWidth() {
        var s = DchSession(name: "a")
        s.agents = 88; s.shells = 99; s.meta = prs(77)
        s.model = "claude-opus-4-7-with-a-very-long-name-indeed"; s.effort = "xhigh"
        let f = frames(s, width: 320), ideal = frames(s, width: 2000).model.width
        XCTAssertGreaterThan(f.xray.width, 5, "the chevron was measured")
        XCTAssertLessThanOrEqual(f.xray.maxX, 320 - 16 + 0.5, "inside the bar's trailing padding")
        XCTAssertGreaterThanOrEqual(f.xray.minX, 0)
        XCTAssertLessThan(f.model.width, ideal - 1, "the model text truncates")
    }

    /// #2098: on a wide phone "opus · high" is drawn whole, at its ideal width.
    @MainActor func testModelTextWholeOnAWidePhone() {
        var s = DchSession(name: "a")
        s.agents = 2; s.model = "opus"; s.effort = "high"
        let f = frames(s, width: 390), ideal = frames(s, width: 2000).model.width
        XCTAssertGreaterThan(ideal, 20, "the text was measured")
        XCTAssertEqual(f.model.width, ideal, accuracy: 0.5, "no truncation")
    }

    func testDecodeListShells() throws {
        let rows = try ProsperTransport.decodeList(Data(#"[{"name":"a","shells":2},{"name":"b"},{"name":"c","shells":-1},{"name":"d","shells":"3"},{"name":"e","shells":true},{"name":"f","shells":1.5},{"name":"g","shells":0}]"#.utf8))
        XCTAssertEqual(rows.map(\.shells), [2, nil, nil, nil, nil, nil, 0])
    }

    /// The bar draws the list's current row, found by name; a row the list lost keeps the one opened.
    func testLiveRowUpdatesTheCounts() {
        let opened = DchSession(name: "a")
        var now = DchSession(name: "a"); now.agents = 3; now.meta = prs(2)
        XCTAssertEqual(opened.live(in: [DchSession(name: "b"), now]).contextAccessibility,
                       "3 subagents running, 2 open pull requests, X-ray")
        XCTAssertEqual(opened.live(in: [DchSession(name: "b")]), opened)
        XCTAssertEqual(ContextBar(session: opened.live(in: [now]), open: {}).session.agents, 3)
    }

    /// The screen's own refresh (the list's poll ends on the push) takes the row from a fresh list.
    func testLiveRowFromAFreshList() async {
        let spy = SpyTransport()
        var row = DchSession(name: "t"); row.agents = 3
        spy.list = [DchSession(name: "x"), row]
        let got = await TerminalScreen.liveRow(DchSession(name: "t"), over: spy)
        XCTAssertEqual(got?.agents, 3)
        XCTAssertEqual(got?.contextAccessibility, "3 subagents running, X-ray")
        XCTAssertEqual(spy.lists, 1)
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

    /// #2108: the keyboard lift moves the content over ~0.25 s; the mask's top has to follow it
    /// frame by frame (a row boundary at every instant), not jump to the final edge at once.
    @MainActor func testMaskFollowsTheContentWhileTheKeyboardRises() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let vc = TerminalHostVC(conn: SessionConnection(transport: SpyTransport(), session: DchSession(name: "t")),
                                handle: TermHandle())
        window.rootViewController = vc
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        vc.view.layoutIfNeeded()
        let tv = try XCTUnwrap(vc.view.subviews.first { $0 is SwiftTerm.TerminalView } as? SwiftTerm.TerminalView)
        tv.feed(text: String(repeating: "line\r\n", count: 200) + "$ ")   // the caret on the bottom row: a full lift
        let cell = tv.caretFrame.height, h = vc.view.bounds.height
        let strip = tv.bounds.height.truncatingRemainder(dividingBy: cell)
        func edge(_ tvMinY: CGFloat) -> CGFloat {
            var m = (tvMinY + strip).truncatingRemainder(dividingBy: cell)
            if m < 0 { m += cell }
            return m < 0.5 || cell - m < 0.5 ? 0 : m
        }
        let y0 = tv.frame.minY
        NotificationCenter.default.post(
            name: UIResponder.keyboardWillChangeFrameNotification, object: nil,
            userInfo: [UIResponder.keyboardFrameEndUserInfoKey: NSValue(cgRect: CGRect(x: 0, y: 500, width: 393, height: 352)),
                       UIResponder.keyboardAnimationDurationUserInfoKey: 0.25])
        let y1 = tv.frame.minY
        XCTAssertGreaterThan(y0 - y1, 3 * cell, "precondition: the content lifts several rows")
        let mask = try XCTUnwrap(vc.view.layer.mask)
        XCTAssertEqual(mask.frame.minY, edge(y1), accuracy: 0.5, "the model value is the final edge")
        let move = try XCTUnwrap(tv.layer.animation(forKey: "transform") as? CABasicAnimation, "the lift animates")
        let k = try XCTUnwrap(mask.animationKeys()?.lazy.compactMap { mask.animation(forKey: $0) as? CAKeyframeAnimation }.first,
                              "the mask jumps to the final edge while the content moves")
        XCTAssertEqual(k.duration, move.duration); XCTAssertEqual(k.beginTime, move.beginTime)
        let heights = try XCTUnwrap(k.values as? [CGFloat]), times = try XCTUnwrap(k.keyTimes?.map { CGFloat($0.doubleValue) })
        XCTAssertEqual(h - heights[0], edge(y0), accuracy: 0.5, "it starts at the resting edge")
        XCTAssertEqual(h - heights[heights.count - 1], edge(y1), accuracy: 0.5, "and ends at the lifted one")
        XCTAssertEqual(times.count, heights.count)
        XCTAssertEqual(times, times.sorted(), "key times run forward")
        let jumps = zip(heights, heights.dropFirst()).filter { abs($0 - $1) > cell / 2 }.count
        XCTAssertEqual(jumps, Int(((y0 - y1) - edge(y0) + edge(y1)) / cell + 0.5),
                       "a row disappears at the top for each boundary that passes it")
    }

    func testBarAndEdgeSwipeOpenTheDrawer() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        var live = DchSession(name: "t"); live.agents = 2
        let spy = SpyTransport()
        let host = UIHostingController(rootView: NavigationStack {
            TerminalScreen(transport: spy, session: DchSession(name: "t"), live: live)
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
        // The terminal sits under the bar: its top is ~32 pt below the nav bar's bottom.
        let nav = try XCTUnwrap(host.children.first as? UINavigationController ?? host.children.lazy.compactMap { $0.navigationController }.first)
        let top = vc.view.convert(vc.view.bounds, to: window).minY
        XCTAssertGreaterThanOrEqual(top - nav.navigationBar.frame.maxY, 30, "the terminal is under the context bar")

        // #2100: the grid's top is a whole row; the partial strip SwiftTerm leaves there is masked.
        let tvv = try XCTUnwrap(vc.view.subviews.first { $0 is SwiftTerm.TerminalView } as? SwiftTerm.TerminalView)
        let cell = tvv.caretFrame.height
        let strip = tvv.bounds.height.truncatingRemainder(dividingBy: cell)
        let mask = try XCTUnwrap(vc.view.layer.mask, "the view masks the partial row")
        XCTAssertEqual(mask.frame.minY, strip, accuracy: 0.5)
        XCTAssertEqual(mask.frame.maxY, vc.view.bounds.maxY, "the mask leaves the rest whole")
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
}
