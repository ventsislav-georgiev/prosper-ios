import Network
import OSLog
import UIKit
import WebKit
import XCTest
@testable import Prosper

/// #3517: a page in a real web view, carried to a made-up Mac: its rules, its ways out, and how it ends and comes back. MARK is its key.
@MainActor final class MacPageTests: XCTestCase {
    private let clock = PageClock()
    private var site: PageSite!, mac: PageMac!, port: UInt16 = 0
    private var page: MacPage!
    private var window: UIWindow!
    private var links: [String] = []
    /// What iOS gives; nil: no time. And whether it is held now.
    private var given: Double? = 30
    private var isHeld = false
    private var over: (@MainActor () -> Void)?
    /// Called when the time is given back.
    private var released: () -> Void = {}

    override func setUp() async throws {
        site = try PageSite()
        mac = try PageMac(site)
        try await until("the fakes") { self.site.number != 0 && self.mac.number != 0 }
        port = PageSocket.free()
        mac.page.v = port
        mac.address.v = "http://127.0.0.1:\(port)/p?key=MARK"
        html("<title>t</title><p>here")
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
        page = make()
    }

    override func tearDown() async throws {
        page.close()
        clock.advance(5)
        await MacPage.kept?.close()
        try await until("the port free") { PageSocket(self.port, reuse: true).isBound }
        window.isHidden = true
        site.listener.cancel()
        mac.listener.cancel()
    }

    private func until(_ what: String, _ seconds: Double = 8, _ ok: () async -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while await !ok() {
            if Date() > end { XCTFail("timed out waiting for: \(what)"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func html(_ text: String, at path: String = "/p", more: String = "") {
        site.answers.v[path] = { _, c in PageSite.say(text, "text/html", more: more, on: c) }
    }

    private func make(strict: Bool = false) -> MacPage {
        let background = PageBackground(hold: { [unowned self] over in (isHeld, self.over) = (given != nil, over); return given },
                                        release: { [unowned self] in isHeld = false; released() })
        let p = MacPage(PageBlock(["block": "b1", "strict": strict])!, session: "s", transport: ProsperTransport(host: "127.0.0.1", port: mac.number),
                        time: clock.time, background: background)
        p.onLink = { [unowned self] in links.append("\($0.absoluteString) | \($1)") }
        return p
    }

    /// Opens it and waits until the page is there.
    @discardableResult private func shown(_ p: MacPage? = nil) async throws -> WKWebView {
        let p = p ?? page!
        p.open()
        try await until("the web view") { p.webView != nil || p.state == .failed }
        let view = try XCTUnwrap(p.webView, "\(String(describing: p.trouble))")
        window.rootViewController!.view.addSubview(view)
        view.frame = CGRect(x: 0, y: 0, width: 300, height: 500)
        try await until("the page") { view.url != nil && !view.isLoading }
        return view
    }

    private func js(_ view: WKWebView, _ body: String) async -> String {
        let code = "try { return String(await Promise.race([(async () => { \(body) })(), new Promise(r => setTimeout(() => r('TIMEOUT'), 5000))])) } catch (e) { return 'THREW ' + e.name }"
        // A call into a page that goes away never comes back, so it has an end here too.
        return await withCheckedContinuation { done in
            var isOver = false
            func end(_ text: String) { if !isOver { isOver = true; done.resume(returning: text) } }
            view.callAsyncJavaScript(code, arguments: [:], in: nil, in: .page) { result in
                switch result {
                case .success(let value): end(value as? String ?? "nil")
                case .failure(let error): end("ERROR \(error)")
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { end("NEVER CAME BACK") }
        }
    }

    /// Leaves, and lets the timer of the stay begin to sleep.
    private func left() async throws {
        page.leave()
        try await Task.sleep(nanoseconds: 50_000_000)
    }

    /// #3703: while somebody still comes to the port the time is held; then it is given back, once.
    private func heldUntilQuiet(_ then: @escaping () -> Void = {}) async throws {
        var times = 0
        released = { times += 1; then() }
        defer { released = {} }
        for _ in 0..<4 {
            XCTAssertTrue(isHeld, "the time went back before the quiet")
            let c = PageClient(port)
            c.send("GET / HTTP/1.1\r\n\r\n")
            try await until("its end") { c.end != nil }
            XCTAssertEqual(c.got.count, 0)
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        XCTAssertTrue(isHeld, "the time went back before the quiet")
        try await until("the time given back") { !isHeld }
        XCTAssertEqual(times, 1)
    }

    /// Whether the port is held by anybody.
    private var isTaken: Bool { !PageSocket(port).isBound }
    private var cookies: [String] { get async { await page.webView?.configuration.websiteDataStore.httpCookieStore.allCookies().map { "\($0.domain) \($0.value)" } ?? [] } }

    // MARK: A page

    func testAPageOpensAtItsOwnAddressAndSendsAndStreams() async throws {
        for (host, name) in [("127.0.0.1", "127.0.0.1"), ("localhost", "localhost"), ("[::1]", "::1")] {
            mac.address.v = "http://\(host):\(port)/p?key=MARK"
            site.requests.v = []
            site.answers.v["/echo"] = { r, c in PageSite.say(String(decoding: r.body, as: UTF8.self), on: c) }
            let stream = Box<NWConnection?>(nil)
            site.answers.v["/stream"] = { _, c in stream.v = c; c.send(content: Data("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\none".utf8), completion: .idempotent) }
            let view = try await shown()
            XCTAssertEqual(site.paths.first, "/p?key=MARK")
            XCTAssertTrue(site.requests.v[0].head.contains("Host: \(host):\(port)"))
            let sent = await js(view, "return await (await fetch('/echo', {method: 'POST', body: 'a body'})).text()")
            XCTAssertEqual(sent, "a body")
            XCTAssertTrue(site.requests.v.last!.head.contains("Origin: http://\(host):\(port)"))
            let first = await js(view, "window.r = (await fetch('/stream')).body.getReader(); return new TextDecoder().decode((await r.read()).value)")
            XCTAssertEqual(first, "one")
            stream.v!.send(content: Data("two".utf8), completion: .idempotent)
            let second = await js(view, "return new TextDecoder().decode((await r.read()).value)")
            XCTAssertEqual(second, "two")
            stream.v!.forceCancel()
            let end = await js(view, "await r.read(); return 'an end'")
            XCTAssertEqual(end, "THREW TypeError")
            let seen = await js(view, "return document.cookie"), kept = await cookies
            XCTAssertEqual(seen, "")
            XCTAssertEqual(kept.map { String($0.split(separator: " ")[0]) }, [name])
            XCTAssertFalse(site.requests.v.contains { $0.head.contains(PageGate.cookieName) })
            XCTAssertNil(page.trouble)
            page.close()
            try await until("closed") { !isTaken }
        }
    }

    /// K4: a page that throws its cookies away ends in the text.
    func testWithoutItsCookieThePageGetsTheText() async throws {
        let view = try await shown(), before = mac.carried.v.count
        await view.configuration.websiteDataStore.httpCookieStore.deleteCookie(view.configuration.websiteDataStore.httpCookieStore.allCookies()[0])
        let got = await js(view, "const r = await fetch('/x'); return r.status + (await r.text()).slice(0, 13)")
        XCTAssertEqual(got, "403Only the page")
        XCTAssertEqual(mac.carried.v.count, before)
    }

    /// Nothing of the address, the cookie or the page in the log of this process, and nothing in the store's files.
    func testNothingOfThePageIsWritten() async throws {
        let start = Date()
        html("<title>MARKTITLE</title><body>MARKBODY")
        let view = try await shown()
        _ = await js(view, "localStorage.x = 'MARKSTORE'; await fetch('/gone?MARKQUERY')")
        let all = await cookies, cookie = try XCTUnwrap(all.first?.split(separator: " ").last.map(String.init))
        mac.page.v = 1
        mac.links.v.forEach { $0.cancel() }   // or the next one goes over a connection that is there
        _ = await js(view, "await fetch('/moved?MARKMOVED')")
        try await until("the trouble") { page.trouble != nil }
        XCTAssertFalse("\(page.trouble!)".contains("MARK"))
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
        page.close()
        try await until("closed") { !isTaken }
        let log = try OSLogStore(scope: .currentProcessIdentifier)
        // WebKit writes the address itself, marked `sensitive`: the system blanks that out for every reader but this process.
        let lines = try log.getEntries(at: log.position(date: start)).filter { $0.date >= start && ($0.composedMessage.contains("MARK") || $0.composedMessage.contains(cookie)) }.filter {
            guard let entry = $0 as? OSLogEntryWithPayload, entry.subsystem == "com.apple.WebKit" else { return true }
            return entry.formatString.replacing("%{sensitive}s", with: "").range(of: #"%(\{[^}]*\})?[s@]"#, options: .regularExpression) != nil
        }.map(\.composedMessage)
        XCTAssertEqual(lines, [])
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let files = FileManager.default.enumerator(at: home, includingPropertiesForKeys: [.contentModificationDateKey])!.compactMap { $0 as? URL }.filter {
            ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) >= start
        }
        for f in files { if let d = try? Data(contentsOf: f) { XCTAssertNil(d.range(of: Data("MARK".utf8)), f.lastPathComponent) } }
        // A new opening of it knows nothing of the last.
        mac.page.v = port
        let again = try await shown()
        let stored = await js(again, "return localStorage.x")
        XCTAssertEqual(stored, "undefined")
    }

    /// #3695: WebKit writes the address into the log of this process, blanked out for all who read it from outside. So nothing here may read it.
    func testNoProductSourceReadsTheLog() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var readers: [String] = []
        for dir in ["Sources", "Keyboard", "Share", "Widgets", "SafariExtension"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(at: app.appendingPathComponent(dir), includingPropertiesForKeys: nil)).compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
            XCTAssertFalse(files.isEmpty, dir)
            readers += try files.filter { try String(contentsOf: $0, encoding: .utf8).contains("OSLogStore") }.map(\.lastPathComponent)
        }
        XCTAssertEqual(readers, [])
    }

    // MARK: The ways out (K6)

    func testThePageReachesNoOtherPort() async throws {
        let other = PageSocket(host: "127.0.0.1"), six = PageSocket(other.port, host: "::1")
        XCTAssertTrue(other.isBound && six.isBound)
        site.answers.v["/away"] = { [port] _, c in PageSite.say("", more: "Location: http://127.0.0.1:\(other.port)/r\r\n", status: "302 Found", on: c); _ = port }
        html("""
            <link rel=preconnect href="http://127.0.0.1:\(other.port)"><link rel=prefetch href="http://127.0.0.1:\(other.port)/pf">
            <script src="http://127.0.0.1:\(other.port)/s.js"></script><iframe src="http://localhost:\(other.port)/f"></iframe>
            <a id=ping href="#x" ping="http://127.0.0.1:\(other.port)/ping">p</a>
            """)
        let view = try await shown()
        let got = await js(view, """
            const o = ['127.0.0.1', 'localhost', '[::1]'].map(h => h + ':\(other.port)'), out = [];
            for (const h of o) {
                for (const c of ['omit', 'include']) out.push(await fetch('http://' + h + '/a', {mode: 'no-cors', credentials: c}).then(() => 'got', () => 'no'));
                navigator.sendBeacon('http://' + h + '/b', 'x');
                fetch('http://' + h + '/k', {method: 'POST', mode: 'no-cors', keepalive: true}).catch(() => {});
                new Image().src = 'http://' + h + '/i';
                out.push(await new Promise(r => { try { const s = new WebSocket('ws://' + h + '/w'); s.onopen = () => r('got'); s.onerror = () => r('no') } catch { r('no') } }));
            }
            out.push(await fetch('/away', {mode: 'no-cors'}).then(() => 'got', () => 'no'));
            document.getElementById('ping').click();
            const w = new Worker(URL.createObjectURL(new Blob(["fetch('http://127.0.0.1:\(other.port)/w', {mode: 'no-cors'}).then(() => postMessage('got'), () => postMessage('no'))"])));
            out.push(await new Promise(r => { w.onmessage = e => r(e.data); w.onerror = () => r('no') }));
            return [...new Set(out)].join();
            """)
        XCTAssertEqual(got, "no")
        _ = await js(view, "location.href = 'http://127.0.0.1:\(other.port)/go'; await new Promise(r => setTimeout(r, 300))")
        XCTAssertEqual(view.url?.port, Int(port))
        XCTAssertEqual(other.taken() + six.taken(), 0)
        XCTAssertEqual(links, [])
    }

    func testThePageHasNoOtherWayOut() async throws {
        html("<iframe id=f srcdoc='x'></iframe>")
        let view = try await shown()
        let names = await js(view, "return ['RTCPeerConnection', 'webkitRTCPeerConnection', 'WebTransport', 'fetchLater'].map(n => typeof window[n] + typeof f.contentWindow[n]).join() + ('geolocation' in navigator)")
        XCTAssertEqual(names, "undefinedundefined,undefinedundefined,undefinedundefined,undefinedundefinedfalse")
        // #3695: not every iOS has each of them, so they are made up and the script runs once more.
        let made = await js(view, "const all = ['RTCPeerConnection', 'webkitRTCPeerConnection', 'WebTransport', 'fetchLater']; for (const n of all) window[n] = 1; \(MacPage.script); return all.filter(n => n in window).join()")
        XCTAssertEqual(made, "")
        let bridge = await js(view, "return Object.keys(window.webkit?.messageHandlers ?? {}).length")
        XCTAssertEqual(bridge, "0")
        let media = await js(view, "await navigator.mediaDevices.getUserMedia({audio: true, video: true}); return 'given'")
        XCTAssertEqual(media, "THREW NotAllowedError")
        let motion = await js(view, "return window.DeviceMotionEvent?.requestPermission ? await DeviceMotionEvent.requestPermission() : 'denied'")
        XCTAssertEqual(motion, "denied")
        // By the names the system calls: one that is a little off would never be asked.
        for name in ["webView:requestMediaCapturePermissionForOrigin:initiatedByFrame:type:decisionHandler:", "webView:requestDeviceOrientationAndMotionPermissionForOrigin:initiatedByFrame:decisionHandler:"] {
            XCTAssertTrue(page.responds(to: NSSelectorFromString(name)), name)
        }
        let opened = await js(view, "return window.open('/p') === null && window.open('https://example.com') === null")
        XCTAssertEqual(opened, "true")
        page.tapped()
        for url in ["prosper://signin-done", "tel:1", "mailto:a@example.com", "itms-apps://x", "data:text/html,x", "about:blank"] {
            _ = await js(view, "const a = document.createElement('a'); a.href = '\(url)'; document.body.append(a); a.click(); await new Promise(r => setTimeout(r, 100))")
            XCTAssertEqual(view.url?.port, Int(port), url)
        }
        XCTAssertEqual(links, [])
        XCTAssertEqual(page.state, .shown)
    }

    func testADownloadIsNotTaken() async throws {
        html("x", at: "/file", more: "Content-Disposition: attachment; filename=a.html\r\n")
        // The second is one that iOS could show itself, by its own picture of a file.
        site.answers.v["/bin"] = { _, c in PageSite.say("\0\u{1}\u{2}", "application/octet-stream", on: c) }
        site.answers.v["/zip"] = { _, c in PageSite.say("PK", "application/zip", on: c) }
        let view = try await shown()
        for body in ["location.href = '/file'", "location.href = '/bin'", "location.href = '/zip'", "const a = document.createElement('a'); a.href = '/plain'; a.download = 'x'; document.body.append(a); a.click()"] {
            view.evaluateJavaScript(body, completionHandler: nil)   // not waited for: the page may go away under it
            try await Task.sleep(nanoseconds: 300_000_000)
            // While the answer is awaited it is the new address already; one that is shown stays.
            try await until("the page again after \(body)") { view.url?.path == "/p" && !view.isLoading }
        }
        XCTAssertTrue(Set(site.paths).isSuperset(of: ["/file", "/bin", "/zip"]))
        XCTAssertFalse(site.paths.contains("/plain"))
    }

    func testALinkOutIsHandedOutAfterATapOnly() async throws {
        let view = try await shown()
        XCTAssertTrue(view.gestureRecognizers?.contains { $0 is UITapGestureRecognizer && $0.delegate === page } == true)
        func press(_ url: String, _ more: String = "") async {
            _ = await js(view, "const a = document.createElement('a'); a.href = '\(url)'; \(more) document.body.append(a); a.click(); await new Promise(r => setTimeout(r, 150))")
        }
        await press("https://example.com/a")
        XCTAssertEqual(links, [])
        page.tapped()
        await press("https://Example.com/a", "a.target = '_blank';")
        XCTAssertEqual(links, ["https://example.com/a | example.com"])
        await press("https://example.com/second")
        XCTAssertEqual(links.count, 1, "one tap, two links")
        for url in ["http://127.0.0.1:1/", "http://localhost/", "http://[::1]/", "https://a@example.com/", "https://x.localhost./"] {
            page.tapped()
            await press(url)
        }
        XCTAssertEqual(links.count, 1)
        page.tapped()
        clock.jump(1.5)
        await press("https://example.com/late")
        XCTAssertEqual(links.count, 1)
        // One of its own for a new window stays here.
        // Not by `press`: a call into a page that goes away never comes back.
        view.evaluateJavaScript("const a = document.createElement('a'); a.href = '/next'; a.target = '_blank'; document.body.append(a); a.click()", completionHandler: nil)
        try await until("the next page") { view.url?.path == "/next" }
    }

    func testAStrictBlockIsStrictHere() async throws {
        let p = make(strict: true), view = try await shown(p)
        XCTAssertTrue(view.configuration.defaultWebpagePreferences.isLockdownModeEnabled)
        p.close()
        try await until("closed") { !isTaken }
        let plain = try await shown()
        XCTAssertFalse(plain.configuration.defaultWebpagePreferences.isLockdownModeEnabled)
    }

    // MARK: No page, with a reason

    func testAPortInUseOpensNothing() async throws {
        let other = PageSocket(port)
        page.open()
        try await until("the reason") { page.state == .failed }
        XCTAssertNil(page.webView)
        guard case .portTaken? = page.trouble else { XCTFail("\(String(describing: page.trouble))"); return }
        other.close()
        try await shown()
    }

    func testABadAddressLoadsNothing() async throws {
        mac.address.v = "http://example.com:\(port)/"
        page.open()
        try await until("the reason") { page.state == .failed }
        guard case .badAddress? = page.trouble else { XCTFail("\(String(describing: page.trouble))"); return }
        XCTAssertNil(page.webView)
        XCTAssertFalse(isTaken)
    }

    // MARK: Leaving and coming back

    private static let polls = """
        <script>
        fetch('/wait');
        setInterval(() => fetch('/poll', {headers: {'X-Key': 'MARK'}}).catch(() => {}), 20);
        addEventListener('pagehide', () => {
            navigator.sendBeacon('/save', 'typed');
            for (let i = 0; i < 3; i++) fetch('/keep', {method: 'POST', keepalive: true, body: 'x'}).catch(() => {});
        });
        </script>
        """

    /// L1: the page's own save arrives; then nobody who takes the port gets anything.
    func testTheEndLeaksNothing() async throws {
        html(Self.polls)
        for path in ["/wait", "/keep"] { site.answers.v[path] = { _, _ in } }   // never answered
        for round in 0..<3 {
            site.requests.v = []
            let view = try await shown()
            try await until("polls") { site.paths.filter { $0 == "/poll" }.count > 3 }
            let taker = PageSocket(port, host: "*", reuse: true)
            XCTAssertTrue(taker.isBound)
            page.close()
            XCTAssertEqual(page.state, .closed)
            try await until("the port closed") { PageSocket(self.port, host: "::1").isBound && page.webView == nil }
            XCTAssertEqual(view.url?.absoluteString, "about:blank")
            try await Task.sleep(nanoseconds: 700_000_000)
            XCTAssertEqual(taker.taken(), 0, "round \(round)")
            XCTAssertEqual(site.requests.v.first { $0.path == "/save" }.map { String(decoding: $0.body, as: UTF8.self) }, "typed")
            XCTAssertFalse(isHeld)
            taker.close()
        }
    }

    /// #3695: a slow way to the Mac does not cost the save.
    func testASaveThatTakesASecondArrives() async throws {
        // No connection is kept for the save, so it needs one of its own, and the Mac takes a second to say yes to it.
        html("<script>addEventListener('pagehide', () => navigator.sendBeacon('/save', 'typed'))</script>", more: "Connection: close\r\n")
        try await shown()
        mac.holds.v = true
        page.close()
        try await until("the save on its way") { !mac.held.v.isEmpty }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(mac.held.v.count, 1)
        XCTAssertEqual(mac.links.v.last?.state, .ready, "the save was cut")
        mac.held.v.forEach { $0() }
        try await until("the save") { site.paths.contains("/save") }
        XCTAssertEqual(site.requests.v.last.map { String(decoding: $0.body, as: UTF8.self) }, "typed")
        try await until("the end") { page.webView == nil && !isTaken }
    }

    /// #3695: a connection that is only kept open holds nothing up.
    func testAnIdleConnectionDoesNotHoldTheEndUp() async throws {
        try await shown()
        page.close()
        let from = Date()
        try await until("the empty page") { page.webView?.url?.absoluteString == "about:blank" }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(mac.links.v.contains { $0.state == .ready }, "no idle connection")
        try await until("the end") { page.webView == nil }
        XCTAssertLessThan(Date().timeIntervalSince(from), 1.5)
    }

    /// L1: the port stays ours, and lets nobody in, until nobody came for a while.
    func testThePortClosesOnlyWhenItIsQuiet() async throws {
        let view = try await shown()
        page.close()
        try await until("the empty page") { view.url?.absoluteString == "about:blank" && page.webView == nil }
        let before = mac.carried.v.count
        for _ in 0..<5 {
            let c = PageClient(port)
            c.send("GET / HTTP/1.1\r\n\r\n")
            try await until("its end") { c.end != nil }
            XCTAssertEqual(c.got.count, 0)
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertTrue(isTaken)
        }
        try await until("the port closed") { !isTaken }
        XCTAssertEqual(mac.carried.v.count, before)
    }

    /// D7: a short look at another app.
    func testBackBeforeTheEndBeganNothingHappens() async throws {
        let view = try await shown(), asked = mac.asked.v.filter { $0 == "open" }.count
        _ = await js(view, "document.title = 'typed'")
        try await left()
        XCTAssertTrue(isHeld)
        clock.advance(MacPage.stay - 1)
        try await Task.sleep(nanoseconds: 100_000_000)
        page.comeBack()
        XCTAssertFalse(isHeld)
        clock.advance(60)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(page.webView === view)
        XCTAssertEqual(page.state, .shown)
        let title = await js(view, "return document.title")
        XCTAssertEqual(title, "typed")
        XCTAssertEqual(mac.asked.v.filter { $0 == "open" }.count, asked)
    }

    /// L2 and L4: it ends in time; on return the port is first, the cookie is new, and the address is asked again.
    func testAfterTheStayItEndsAndOpensAnew() async throws {
        let view = try await shown(), old = await cookies
        _ = await js(view, "localStorage.draft = 'mine'")
        given = 18   // 8 s of it are to stay
        try await left()
        clock.advance(7)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(page.state, .shown)
        clock.advance(1.5)
        try await until("the end") { page.webView == nil && !isTaken && !isHeld }
        XCTAssertEqual(page.state, .away)
        mac.address.v = "http://127.0.0.1:\(port)/second?key=MARK"
        var wasOurs: [Bool] = []
        mac.heard.v = { [port] o in if o["do"] as? String == "open" { wasOurs.append(!PageSocket(port).isBound && !PageSocket(port, host: "::1").isBound) } }
        page.comeBack()
        try await until("the page") { page.webView?.url?.path == "/second" && page.webView?.isLoading == false }
        XCTAssertEqual(wasOurs, [true])
        XCTAssertFalse(page.webView === view)
        let new = await cookies, draft = await js(page.webView!, "return localStorage.draft")
        XCTAssertEqual(new.count, 1)
        XCTAssertNotEqual(new, old)
        XCTAssertEqual(draft, "mine")
        let c = PageClient(port)
        c.send("GET / HTTP/1.1\r\nCookie: prosper-page=\(old[0].split(separator: " ")[1])\r\n\r\n")
        try await until("403") { c.end != nil }
        XCTAssertTrue(c.text.hasPrefix("HTTP/1.1 403"))
    }

    func testBackWhileItEndsOpensAnew() async throws {
        let view = try await shown()
        try await left()
        clock.advance(MacPage.stay + 0.5)
        try await until("the end began") { page.state == .away }
        page.comeBack()
        try await until("the page") { page.state == .shown && page.webView?.url?.path == "/p" }
        XCTAssertFalse(page.webView === view)
    }

    /// L2
    func testWithNoTimeFromTheSystemItEndsAtOnce() async throws {
        try await shown()
        given = nil
        page.leave()
        XCTAssertEqual(page.state, .away)
        try await until("the end") { page.webView == nil && !isTaken }
    }

    /// L2: a page that does not go away in time.
    func testAPageThatDoesNotGoIsThrownAwayAndThePortStays() async throws {
        let view = try await shown(), store = view.configuration.websiteDataStore
        view.evaluateJavaScript("while (true) {}", completionHandler: nil)
        try await Task.sleep(nanoseconds: 200_000_000)
        given = MacPage.needed   // so it ends at once
        page.leave()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(page.webView === view)
        clock.advance(MacPage.blankTime + 0.1)
        try await until("thrown away") { page.webView == nil }
        XCTAssertNil(view.superview)
        try await heldUntilQuiet()
        over?()   // the system's last word, too late: nothing more to do
        XCTAssertEqual(page.state, .away)
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertTrue(isTaken)
        let c = PageClient(port)
        c.send("GET / HTTP/1.1\r\n\r\n")
        try await until("its end") { c.end != nil }
        XCTAssertEqual(c.got.count, 0)
        page.comeBack()
        try await until("the page") { page.webView?.url?.path == "/p" }
        XCTAssertFalse(page.webView!.configuration.websiteDataStore === store)
    }

    /// The system's last word comes before the end began, and while it runs.
    func testWhenTheTimeIsOverThePageIsThrownAway() async throws {
        let view = try await shown()
        page.leave()
        over?()
        XCTAssertNil(page.webView)
        XCTAssertNil(view.superview)
        XCTAssertEqual(page.state, .away)
        XCTAssertTrue(isTaken)
        page.comeBack()
        try await until("the page") { page.webView?.url?.path == "/p" }
    }

    /// L3: the phone slept over the time.
    func testAfterASleepWithThePageLoadedItIsNotUsedAgain() async throws {
        html(Self.polls)
        for path in ["/wait", "/keep"] { site.answers.v[path] = { _, _ in } }
        let view = try await shown(), old = await cookies, first = try XCTUnwrap(page.listener)
        try await until("polls") { site.paths.filter { $0 == "/poll" }.count > 3 }
        let taker = PageSocket(port, host: "*", reuse: true)
        XCTAssertTrue(taker.isBound)
        page.leave()
        clock.jump(600)
        page.comeBack()
        XCTAssertFalse(page.webView === view)
        XCTAssertNil(view.superview)
        // #3695: the old port stays, and lets nobody in, until nobody came for a while.
        for _ in 0..<5 {
            let c = PageClient(port)
            c.send("GET / HTTP/1.1\r\n\r\n")
            try await until("its end") { c.end != nil }
            XCTAssertEqual(c.got.count, 0)
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertEqual(first.listeners.count, 2, "closed before the quiet")
        }
        try await until("the page") { page.webView?.url?.path == "/p" }
        XCTAssertFalse(page.webView === view)
        let new = await cookies
        XCTAssertNotEqual(new, old)
        XCTAssertEqual(taker.taken(), 0)
    }

    /// #3695: closed and opened again while the old port gets its quiet: the second opening waits for it too.
    func testOpenedTwiceAfterASleepWaitsForTheOldPort() async throws {
        try await shown()
        page.leave()
        clock.jump(600)
        page.comeBack()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(page.listener)
        page.close()
        page.open()
        try await until("the page") { page.webView?.url?.path == "/p" || page.state == .failed }
        XCTAssertEqual(page.state, .shown, "\(String(describing: page.trouble))")
    }

    /// #3703: an opening given up before it began leaves the old port to the next one.
    func testAnOpeningGivenUpDoesNotTakeTheOldPort() async throws {
        try await shown()
        page.leave()
        clock.jump(600)
        page.comeBack()
        page.close()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNotNil(MacPage.kept)
        try await shown()
    }

    /// #3703: while an opening waits for the end of one page, that of another with its own port begins.
    func testAnOpeningWaitsForAnEndThatBeganWhileItWaited() async throws {
        let other = PageSocket.free(), first = make(), last = make()
        (mac.page.v, mac.address.v) = (other, "http://127.0.0.1:\(other)/p")
        try await shown(first)
        (mac.page.v, mac.address.v) = (port, "http://127.0.0.1:\(port)/p")
        try await shown()
        first.close()
        last.open()
        try await Task.sleep(nanoseconds: 50_000_000)
        page.close()
        try await until("the page") { last.webView?.url?.path == "/p" || last.state == .failed }
        XCTAssertEqual(last.state, .shown, "\(String(describing: last.trouble))")
        last.close()
        try await until("closed") { last.webView == nil && !isTaken }
    }

    /// #3703: the same while the Mac is asked for the address; also when the other page is thrown away, with no end of its own.
    func testAnOpeningWaitsForAnEndThatBeganWhileItAsked() async throws {
        for isThrown in [false, true] {
            try await shown()
            let last = make()
            var isFirst = true
            mac.heard.v = { [unowned self] o in
                guard isFirst, o["do"] as? String == "open" else { return }
                isFirst = false
                if isThrown { page.leave(); over?() } else { page.close() }
            }
            last.open()
            try await until("the page") { last.webView?.url?.path == "/p" || last.state == .failed }
            XCTAssertFalse(isFirst)
            XCTAssertEqual(last.state, .shown, "\(isThrown) \(String(describing: last.trouble))")
            last.close()
            try await until("closed") { last.webView == nil && !isTaken }
            page.close()
        }
    }

    /// L3: the system took the port, in front and at the back.
    func testALostPortThrowsThePageAway() async throws {
        for isAway in [false, true] {
            let view = try await shown()
            if isAway { page.leave() }
            page.listener!.changed(.failed(.posix(.ECONNABORTED)), 1)
            XCTAssertNil(page.webView)
            XCTAssertNil(view.superview)
            XCTAssertEqual(isHeld, isAway)
            XCTAssertEqual(page.state, isAway ? .away : .failed)
            if isAway {
                // #3703: back at once. The opening waits, or the time of a later `leave` could be the one given back.
                page.comeBack()
                var hasWaited: [Bool] = []
                try await heldUntilQuiet { hasWaited.append(MacPage.kept != nil) }
                XCTAssertEqual(hasWaited, [true], "the opening went on before the time was given back")
                try await until("the page") { page.webView?.url?.path == "/p" }
            } else if case .portLost? = page.trouble {} else { XCTFail("\(String(describing: page.trouble))") }
        }
    }

    /// L3: the phone slept over the time, and the timer runs before the app says that it is back: no clean end any more.
    func testATimerThatRunsLateThrowsThePageAway() async throws {
        html(Self.polls)
        site.answers.v["/wait"] = { _, _ in }
        let view = try await shown()
        try await left()
        clock.advance(600)
        try await until("thrown away") { page.webView == nil }
        XCTAssertNil(view.superview)
        XCTAssertEqual(page.state, .away)
        try await heldUntilQuiet()
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertTrue(isTaken)
        XCTAssertFalse(site.paths.contains("/save"))
        page.comeBack()
        try await until("the page") { page.webView?.url?.path == "/p" }
        XCTAssertFalse(page.webView === view)
    }

    /// L3: the system took the port while the page was on its way out; also when it is opened again already.
    func testALostPortDuringTheEndThrowsThePageAway() async throws {
        given = nil
        for (way, then) in [("close", MacPage.State.closed), ("leave", .away), ("close and open", .opening)] {
            let view = try await shown(), port = try XCTUnwrap(page.listener)
            if way == "leave" { page.leave() } else { page.close() }
            if then == .opening { page.open() }
            XCTAssertTrue(page.webView === view)
            port.changed(.failed(.posix(.ECONNABORTED)), 0)
            XCTAssertNil(page.webView, way)
            XCTAssertNil(view.superview, way)
            XCTAssertEqual(page.state, then)
            XCTAssertNil(page.trouble)
            if then == .opening {
                try await until("the page") { page.webView?.url?.path == "/p" }
                XCTAssertFalse(page.webView === view)
            }
        }
    }

    /// L1 without `close`: the page is let go while its web view is still on the screen.
    func testAPageThatIsForgottenEndsTheSameWay() async throws {
        html(Self.polls)
        for path in ["/wait", "/keep"] { site.answers.v[path] = { _, _ in } }
        for isLeft in [true, false] {
            var p: MacPage? = make()
            weak var old = p
            let view = try await shown(p), taker = PageSocket(port, host: "*", reuse: true)
            XCTAssertTrue(taker.isBound)
            // #3703: in front no time is held yet, and the app can go to the back right then.
            if isLeft { p?.leave() }
            XCTAssertEqual(isHeld, isLeft)
            var wasFree: [Bool] = []
            released = { [port] in wasFree.append(PageSocket(port, host: "::1").isBound) }
            p = nil
            try await until("let go") { old == nil && view.superview == nil }
            for _ in 0..<4 {
                let c = PageClient(port, v6: true)
                c.send("GET / HTTP/1.1\r\n\r\n")
                try await until("its end") { c.end != nil }
                XCTAssertEqual(c.got.count, 0)
                try await Task.sleep(nanoseconds: 200_000_000)
                XCTAssertTrue(isHeld, "the time went back before the quiet")
                XCTAssertFalse(PageSocket(port, host: "::1").isBound)
            }
            try await until("the port closed") { PageSocket(self.port, host: "::1").isBound }
            try await until("the time given back") { !isHeld }
            XCTAssertEqual(wasFree, [true], "the time went back before the port was closed")
            XCTAssertEqual(view.url?.absoluteString, "about:blank")
            XCTAssertEqual(taker.taken(), 0)
            taker.close()
            released = {}
        }
    }

    func testAMovedPageDoesNotComeBackByItself() async throws {
        try await shown()
        given = nil
        page.leave()
        try await until("the end") { !isTaken }
        let to = PageSocket.free()
        (mac.page.v, mac.address.v) = (to, "http://127.0.0.1:\(to)/p")
        page.comeBack()
        try await until("the reason") { page.state == .failed }
        guard case .mac(.moved)? = page.trouble else { XCTFail("\(String(describing: page.trouble))"); return }
        XCTAssertNil(page.webView)
        page.open()
        try await until("the page there") { page.webView?.url?.port == Int(to) }
        port = to
    }

    func testAPageTheSystemEndedEndsTheSameWay() async throws {
        let view = try await shown()
        page.webViewWebContentProcessDidTerminate(view)
        XCTAssertEqual(page.state, .failed)
        guard case .pageStopped? = page.trouble else { XCTFail("\(String(describing: page.trouble))"); return }
        try await until("the end") { page.webView == nil && !isTaken }
        XCTAssertEqual(view.url?.absoluteString, "about:blank")
    }

    func testClosedOrLeftWhileItOpens() async throws {
        mac.holds.v = true
        for isClose in [true, false] {
            page.open()
            try await until("the port") { page.listener != nil }
            if isClose { page.close() } else { page.leave() }
            XCTAssertEqual(page.state, isClose ? .closed : .away)
            try await until("free") { !isTaken }
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertNil(page.webView)
            XCTAssertNil(page.trouble)
        }
    }
}
