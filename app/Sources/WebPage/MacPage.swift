import UIKit
import WebKit

/// #3517: the time iOS gives an app that leaves the front. Settable for tests.
@MainActor struct PageBackground {
    /// The seconds left, or nil when it gives none; then the closure is called before they are over.
    var hold: (_ over: @escaping @MainActor () -> Void) -> Double?
    var release: () -> Void

    static func live() -> PageBackground {
        var task = UIBackgroundTaskIdentifier.invalid
        let release = {
            guard task != .invalid else { return }
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        return PageBackground(hold: { over in
            release()
            task = UIApplication.shared.beginBackgroundTask(withName: "page of a Mac") { MainActor.assumeIsolated { over(); release() } }
            return task == .invalid ? nil : UIApplication.shared.backgroundTimeRemaining
        }, release: release)
    }
}

/// #3517: one page of a Mac in a web view here. The screen calls `open`, `leave` (the app went to the back), `comeBack` and `close`, shows
/// `webView` while there is one, and asks the person about what `onLink` gives. Nothing of the page is kept when it is closed.
///
/// A page must never send to a port that is not ours: another app could hold it by then, and would get the page's key and its cookie. So
/// each end goes one way (`end`): first the page goes, then what is left of it is cut, then the port closes.
@MainActor final class MacPage: NSObject, ObservableObject {
    /// `away`: ended because the app was left; `comeBack` opens it again.
    enum State { case closed, opening, shown, away, failed }

    /// How long a page stays as it is after the app was left: a short look at another app costs nothing. What is left of iOS's time after
    /// it is for the end, which takes up to 9 s: the empty page 2, the last answers 2, the quiet 5.
    static let stay = 15.0, needed = 10.0
    /// For the empty page to come.
    static let blankTime = 2.0

    @Published private(set) var state = State.closed
    /// Why it failed, or, while it is shown, why its last connection was not carried.
    @Published private(set) var trouble: PageTrouble?
    /// #3660: where the page is that was asked for last, before its port is taken: what the screen shows and its texts name.
    @Published private(set) var spot: PageSpot?
    /// Not @Published: `deinit` has to read it.
    private(set) var webView: WKWebView? { willSet { objectWillChange.send() } }
    /// A link out of the page that the person tapped, http or https, and its host as it is to be shown. Nothing here opens it.
    var onLink: (URL, _ host: String) -> Void = { _, _ in }

    private let block: PageBlock, session: String, transport: ProsperTransport
    private let time: PageTime, background: PageBackground
    /// Since the first `open`; nil: it is to be asked before the port is taken.
    private var address: PageAddress?
    /// In memory only. It stays while the app is away, for what the page itself saved.
    private var store = WKWebsiteDataStore.nonPersistent()
    private(set) var listener: PageListener?
    /// The port of an end under way, until it is closed.
    private var leaving: PageListener?
    /// Counts openings; one that is not the last does nothing more.
    private var turn = 0
    /// Set while the app is away and the page is as it was.
    private var waiting: (task: Task<Void, Never>, until: ContinuousClock.Instant)?
    private var isAway = false
    private var blanking: (page: WKNavigation?, alarm: Task<Void, Never>, done: CheckedContinuation<Bool, Never>)?
    private var lastTap: ContinuousClock.Instant?

    /// Of all pages: the last port that is closing, and one that stays open because its page did not go in time. The next page waits for both.
    /// #3660: `kept` holds one port, so the screen keeps one MacPage at a time and closes it before it opens another (`OpenPage.start`). With
    /// two, at two ports: the phone slept, both come back, and both are thrown away; the second takes the place of the first here, whose port
    /// then closes with its page perhaps still sending. Whoever takes that port gets nothing today only because nobody replaces `kept`. Who
    /// ever sets it over another has to end that one first as an ending, `quiet()` then `close()`, with a test.
    private static var ending: Task<Void, Never>?
    private(set) static var kept: PageListener?

    init(_ block: PageBlock, session: String, transport: ProsperTransport, time: PageTime = PageTime(), background: PageBackground? = nil) {
        (self.block, self.session, self.transport, self.time, self.background) = (block, session, transport, time, background ?? .live())
    }

    /// The screen forgot `close`. The web view may still be held by another view, so it is emptied and taken out; then as in `end`.
    deinit {
        guard let listener else { return }
        let view = webView, background = background
        Task { @MainActor in
            _ = background.hold {}   // #3703: in front no time was held, and the app can go to the back right now
            listener.refuse()
            if let view { Self.empty(view) }
            let before = Self.ending
            Self.ending = Task {
                await before?.value
                await listener.quiet()
                await listener.close()
                background.release()   // #3695: not sooner, or iOS could stop the app with the page half gone
            }
        }
    }

    // MARK: What the screen calls

    func open() {
        guard state != .opening, state != .shown else { return }
        (state, trouble, isAway) = (.opening, nil, false)
        turn += 1
        let mine = turn
        Task { await show(mine) }
    }

    /// The app went to the back.
    func leave() {
        isAway = true
        switch state {
        case .opening: drop(.away)
        case .shown where waiting == nil: finish(.away, after: Self.stay)
        default: break
        }
    }

    /// The app is in front again. Before the end began nothing happens, unless the phone slept over the time at which it had to begin.
    func comeBack() {
        isAway = false
        if let waiting {
            stopWaiting()
            background.release()
            guard time.now() >= waiting.until else { return }
            throwAway(.away)
        }
        if state == .away { open() }
    }

    /// The person closed it.
    func close() {
        switch state {
        case .opening: drop(.closed)
        case .shown: finish(.closed, after: 0)
        default: state = .closed
        }
        (address, trouble, store) = (nil, nil, .nonPersistent())
    }

    // MARK: Opening

    private func ask() async throws -> PageAddress { try await transport.page(block.id, of: session) }

    /// The port first, then a new cookie, then the address, asked and checked anew.
    private func show(_ mine: Int) async {
        func check() throws { if mine != turn { throw CancellationError() } }
        do {
            let known = address
            var asked = known, last: Task<Void, Never>?
            // #3703: until nothing is left to wait for: the end of another page can begin during each await here, and it may have the same port.
            repeat {
                last = Self.ending
                await last?.value
                try check()
                if let kept = Self.kept {
                    // #3695: the page thrown away may still send. As an end, so that an opening that comes meanwhile waits for it too.
                    Self.kept = nil
                    let before = Self.ending
                    Self.ending = Task { await before?.value; await kept.quiet(); await kept.close() }
                } else if asked == nil {
                    asked = try await ask()
                    try check()
                }
            } while Self.ending != last || Self.kept != nil
            let first = asked!
            spot = PageSpot(first.url)
            let cookie = PageGate.newCookie(), transport = transport
            let listener = try PageListener(first, block: block.id, session: session, cookie: cookie, time: time) { try await transport.link().conn }
            listener.onLost = { [weak self, unowned listener] in self?.lost(listener) }
            listener.onTrouble = { [weak self] in if mine == self?.turn { self?.trouble = $0 } }
            self.listener = listener
            try await listener.start()
            try check()
            let now = known == nil ? first : try await ask()
            try check()
            guard now.host == first.host, now.port == first.port else {
                address = nil
                throw PageTrouble.mac(.moved)
            }
            let view = try await makeView(now)
            try check()
            await store.httpCookieStore.setCookie(Self.cookie(cookie, for: now))
            try check()
            (address, webView, state) = (now, view, .shown)
            view.load(URLRequest(url: now.url))
        } catch {
            guard mine == turn else { return }   // whoever began another turn closed the port
            trouble = error as? PageTrouble ?? .link(error)
            drop(.failed)
        }
    }

    /// An opening that is not to go on. No page was loaded, so the port can close at once.
    private func drop(_ now: State) {
        turn += 1
        state = now
        guard let listener else { return }
        self.listener = nil
        let before = Self.ending
        Self.ending = Task { await before?.value; await listener.close() }
    }

    static func cookie(_ value: String, for address: PageAddress) -> HTTPCookie {
        HTTPCookie(properties: [.name: PageGate.cookieName, .value: value, .domain: address.name, .path: "/",
                                HTTPCookiePropertyKey("HttpOnly"): "TRUE", .sameSitePolicy: HTTPCookieStringPolicy.sameSiteStrict])!
    }

    /// Everything is blocked but this one port of this one name; what the page makes itself (blob:, data:) stays.
    static func rules(for address: PageAddress) -> String {
        let host = address.host.replacing(".", with: #"\."#).replacing("[", with: #"\["#).replacing("]", with: #"\]"#)
        let origin = "://\(host)\(address.port == 80 ? "" : ":\(address.port)")/"
        let rules = [(".*", "block")] + ["^http" + origin, "^ws" + origin, "^blob:", "^data:"].map { ($0, "ignore-previous-rules") }
        return String(decoding: try! JSONSerialization.data(withJSONObject: rules.map { ["trigger": ["url-filter": $0], "action": ["type": $1]] }), as: UTF8.self)
    }

    /// What no rule list sees: connections beside http, and the place of the phone. In every frame, before the page's own code.
    /// Known limit (#3695): it does not run in a worker, which still has WebTransport (seen on iOS 26.5).
    static let script = """
        for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'WebTransport', 'fetchLater']) { delete window[name]; delete Window.prototype[name]; }
        delete Navigator.prototype.geolocation;
        """

    private func makeView(_ address: PageAddress) async throws -> WKWebView {
        // One list, written over each time. It holds the host and the port, nothing else of the address.
        guard let rules = try? await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "page-of-a-mac", encodedContentRuleList: Self.rules(for: address))
        else { throw PageTrouble.setUp }
        let c = WKWebViewConfiguration()
        c.websiteDataStore = store
        c.userContentController.add(rules)
        c.userContentController.addUserScript(WKUserScript(source: Self.script, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        c.preferences.isFraudulentWebsiteWarningEnabled = false   // no address of it is looked up anywhere
        // Never set to false: WebKit raises an exception for that in an app that is no browser.
        if block.isStrict { c.defaultWebpagePreferences.isLockdownModeEnabled = true }
        let view = WKWebView(frame: .zero, configuration: c)
        view.allowsLinkPreview = false   // its menu opens links by itself
        (view.navigationDelegate, view.uiDelegate) = (self, self)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        view.addGestureRecognizer(tap)
        return view
    }

    // MARK: The end

    /// `seconds` from now, but in time for iOS: with no time from it, at once.
    private func finish(_ then: State, after seconds: Double) {
        stopWaiting()
        let left = background.hold { [weak self] in self?.timeIsOver(then) }
        let stay = left.map { max(0, min(seconds, $0 - Self.needed)) } ?? 0
        guard stay > 0 else { return begin(then) }
        let time = time
        let until = time.now() + .seconds(stay)
        waiting = (Task { [weak self] in
            guard (try? await time.nap(stay)) != nil, !Task.isCancelled, let self else { return }
            waiting = nil
            // Much too late: the phone slept, and the port may have been that of another app meanwhile.
            if time.now() < until + .seconds(1) { return begin(then) }
            throwAway(then)
            releaseWhenQuiet()
        }, until)
    }

    private func stopWaiting() {
        waiting?.task.cancel()
        waiting = nil
    }

    private func begin(_ then: State) {
        guard webView != nil, let listener else { return }
        (state, leaving, self.listener) = (then, listener, nil)
        let before = Self.ending
        Self.ending = Task {
            await before?.value
            await end(listener)
            leaving = nil
            background.release()
        }
    }

    /// No rule before the empty page: it would stop what the page saves on leaving. What outlives the page (a beacon) is cut while the
    /// port is still ours.
    private func end(_ listener: PageListener) async {
        let isGone = await blank()
        // The page is gone, the port still ours: time for what it sent on leaving, to save what was typed.
        if isGone { await listener.answered() }
        listener.refuse()
        guard isGone, webView != nil else {
            Self.kept = listener
            if webView != nil { discard() }
            await listener.quiet()   // #3703: the page is only asked to go, and `begin` gives the time back after this
            return
        }
        webView = nil
        await listener.quiet()
        await listener.close()
    }

    /// False: it did not go in time, or it was thrown away. Holds no web view itself: one thrown away must be let go at once.
    private func blank() async -> Bool {
        guard webView != nil else { return false }
        let time = time
        return await withCheckedContinuation { done in
            let alarm = Task { [weak self] in
                guard (try? await time.nap(Self.blankTime)) != nil, !Task.isCancelled else { return }
                self?.blanked(false)
            }
            blanking = (nil, alarm, done)
            blanking?.page = webView?.load(URLRequest(url: URL(string: "about:blank")!))
        }
    }

    private func blanked(_ isGone: Bool) {
        let done = blanking?.done
        blanking?.alarm.cancel()
        blanking = nil
        done?.resume(returning: isGone)
    }

    /// The web view is never used again, nor what it stored: a page that could not be unloaded may still send.
    private func discard() {
        if let webView { Self.empty(webView) }
        webView = nil
        store = .nonPersistent()
        blanked(false)
    }

    private static func empty(_ view: WKWebView) {
        view.stopLoading()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.load(URLRequest(url: URL(string: "about:blank")!))
        view.removeFromSuperview()
    }

    /// The end under way is too slow, or its port is gone: the page goes now. The state is as the end or a new opening has set it.
    private func cutShort(_ listener: PageListener) {
        listener.refuse()
        if webView != nil { discard() }
    }

    /// Without the way of `end`: too late for it. The port stays open, and refuses, until the next page.
    private func throwAway(_ now: State) {
        stopWaiting()
        state = now
        discard()
        guard let listener else { return }
        listener.refuse()
        Self.kept = listener
        self.listener = nil
    }

    /// #3703: after `throwAway` the page is only asked to go. iOS can take the port of an app it stops, so its time is held until nobody came
    /// for a while. As an end: the next opening waits for it, so it never gives back the time of a later `leave`.
    private func releaseWhenQuiet() {
        let before = Self.ending, kept = Self.kept, background = background
        Self.ending = Task { await before?.value; await kept?.quiet(); background.release() }
    }

    private func timeIsOver(_ then: State) {
        if let leaving { cutShort(leaving) } else if webView != nil { throwAway(then) }
    }

    /// The system took the port `one`. With an end of it under way the page can still be there.
    private func lost(_ one: PageListener) {
        if one === leaving { return cutShort(one) }
        guard one === listener, state == .opening || state == .shown else { return }
        if !isAway { trouble = .portLost }
        let now = isAway ? State.away : .failed
        if state == .opening { return drop(now) }   // no time is held while it opens
        throwAway(now)
        releaseWhenQuiet()
    }

    // MARK: Links

    @objc func tapped() { lastTap = time.now() }

    /// A script can press a link too, and WebKit calls it the same. VoiceOver presses without a touch.
    private var isTapped: Bool { UIAccessibility.isVoiceOverRunning || lastTap.map { $0.duration(to: time.now()) < .seconds(1) } ?? false }

    /// What may be handed out: http and https, not to this phone itself, no user part that could look like a host.
    static func outside(_ url: URL) -> (url: URL, host: String)? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true), ["http", "https"].contains(parts.scheme), parts.user == nil, parts.password == nil,
              let host = parts.encodedHost?.lowercased(), !host.isEmpty else { return nil }
        let name = host.hasSuffix(".") ? String(host.dropLast()) : host
        guard name != "localhost", !name.hasSuffix(".localhost"), !name.hasPrefix("127."), !name.hasPrefix("["), name != "0.0.0.0" else { return nil }
        return (url, host)
    }
}

extension MacPage: WKNavigationDelegate, WKUIDelegate, UIGestureRecognizerDelegate {
    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        decisionHandler(policy(view, action))
    }

    private func policy(_ view: WKWebView, _ action: WKNavigationAction) -> WKNavigationActionPolicy {
        guard let url = action.request.url, !action.shouldPerformDownload else { return .cancel }
        if blanking != nil { return url.absoluteString == "about:blank" ? .allow : .cancel }
        let isLink = action.navigationType == .linkActivated
        if address?.serves(url) == true {
            if action.targetFrame != nil { return .allow }
            if isLink { view.load(URLRequest(url: url)) }   // a link for a new window: there is only this one
            return .cancel
        }
        if let frame = action.targetFrame, !frame.isMainFrame, ["about", "blob", "data"].contains(url.scheme) { return .allow }
        if isLink, isTapped, let out = Self.outside(url) {
            lastTap = nil   // one tap, one link
            onLink(out.url, out.host)
        }
        return .cancel
    }

    func webView(_ view: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        let how = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        decisionHandler(response.canShowMIMEType && !how.hasPrefix("attachment") ? .allow : .cancel)
    }

    func webView(_ view: WKWebView, didFinish page: WKNavigation!) { if let blanking, blanking.page === page { blanked(true) } }

    func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
        if blanking != nil { return blanked(false) }
        guard view === webView, state == .shown else { return }
        if !isAway { trouble = .pageStopped }
        finish(isAway ? .away : .failed, after: 0)
    }

    func webView(_ view: WKWebView, createWebViewWith c: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

    func webView(_ view: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) { decisionHandler(.deny) }

    func webView(_ view: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) { decisionHandler(.deny) }

    func gestureRecognizer(_ one: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
