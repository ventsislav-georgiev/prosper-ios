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

    /// #2115: under an inline nav bar, the bar's one accessibility element covers the 32 pt bar only,
    /// not the `.bar` material that runs up under the nav bar (QA saw (0,0,402,148)), so the
    /// back button stays its own target.
    @MainActor func testAccessibilityFrameIsTheBarOnly() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 700)
        var s = DchSession(name: "t"); s.agents = 2
        let host = UIHostingController(rootView: NavigationStack {
            Color.clear
                .safeAreaInset(edge: .top, spacing: 0) { ContextBar(session: s, open: {}) }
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
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        func find(_ o: NSObject, _ depth: Int = 0) -> NSObject? {
            if (o.accessibilityLabel ?? "").hasSuffix("X-ray"), o.isAccessibilityElement { return o }
            guard depth < 40 else { return nil }
            var kids = (o.accessibilityElements as? [NSObject]) ?? []
            let n = o.accessibilityElementCount()
            if n > 0, n != NSNotFound { kids += (0..<n).compactMap { o.accessibilityElement(at: $0) as? NSObject } }
            if let v = o as? UIView { kids += v.subviews }
            return kids.lazy.compactMap { find($0, depth + 1) }.first
        }
        let el = try XCTUnwrap(find(host.view), "the bar's element was found")
        let nav = try XCTUnwrap(host.children.first as? UINavigationController ?? host.children.lazy.compactMap { $0.navigationController }.first)
        let navBottom = nav.navigationBar.convert(nav.navigationBar.bounds, to: nil).maxY
        let f = el.accessibilityFrame
        XCTAssertGreaterThan(navBottom, 40, "the nav bar was laid out")
        XCTAssertEqual(f.height, 32, accuracy: 4, "the element is the 32 pt bar: \(f)")
        XCTAssertGreaterThanOrEqual(f.minY, navBottom - 0.5, "the element starts under the nav bar: \(f)")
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

        // #2108: no mask while the keyboard lifts the content; one at the row edge once it lands.
        tvv.feed(text: String(repeating: "x\r\n", count: 80))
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
}
