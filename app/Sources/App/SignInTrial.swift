import AuthenticationServices
import Network
import os
import SwiftUI
import UniformTypeIdentifiers

// #2936: Settings › Sign-in Trial. Shows whether the localhost redirect a sign-in on the Mac waits
// for reaches a listener in this app, from inside the system's sign-in sheet. The pasted address
// and the answer hold secrets: they stay in memory, and no text here, shown or logged, ever
// carries a query value.

/// The address a waiting `vault login` or `aws sso login` printed, and the redirect it names.
struct SignInAddress {
    /// Fixed sentences: a refusal never repeats what was pasted.
    enum Refusal: String, Error, CaseIterable {
        case tooLong = "This is too long for a sign-in address."
        case notHTTPS = "This is not a sign-in address. It must be one line that starts with https://."
        case noRedirect = "This address does not say where the answer goes. Copy the whole address."
        case notLocal = "The answer to this sign-in does not go to localhost, so this app cannot catch it."
        case badPort = "The answer must go to a port from 1024 to 65535."
        case badState = "Part of this address is damaged. Copy it again."
    }

    static let limit = 8192

    let url: URL
    /// The site the sheet opens.
    let host: String
    /// The redirect's host as the address has it: localhost, 127.0.0.1 or [::1].
    let loopback: String
    let port: UInt16
    let path: String
    /// Every `state` value: none or one. An answer must carry the same.
    private let state: [String?]

    init(_ pasted: String) throws {
        guard pasted.utf8.count <= Self.limit else { throw Refusal.tooLong }
        let text = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        // https in lower case only: ASWebAuthenticationSession raises an exception on another scheme.
        guard let page = URLComponents(string: text, encodingInvalidCharacters: false), page.scheme == "https",
              let host = page.encodedHost, !host.isEmpty, let url = page.url else { throw Refusal.notHTTPS }
        let redirects = Self.values(of: "redirect_uri", in: page.percentEncodedQuery)
        guard redirects.count == 1, let redirect = redirects[0],
              let back = URLComponents(string: redirect, encodingInvalidCharacters: false) else { throw Refusal.noRedirect }
        guard back.scheme == "http", let loopback = back.encodedHost,
              ["localhost", "127.0.0.1", "[::1]"].contains(loopback) else { throw Refusal.notLocal }
        guard let port = back.port, (1024...65535).contains(port) else { throw Refusal.badPort }
        state = Self.values(of: "state", in: page.percentEncodedQuery)
        guard state.count <= 1, !state.contains(nil) else { throw Refusal.badState }
        self.url = url
        self.host = host
        self.loopback = loopback
        self.port = UInt16(port)
        path = back.percentEncodedPath.isEmpty ? "/" : back.percentEncodedPath
    }

    /// The target ("/path?query") of a request that is this sign-in's answer, nil for any other
    /// one: a GET for exactly the path, with the same `state` (none equals none). `head` is the
    /// request up to the blank line. Quotes and controls are refused, no browser sends them: the
    /// person pastes the address into a shell.
    func answer(in head: Data) -> String? {
        let line = String(decoding: head.prefix { $0 != 0x0D }, as: UTF8.self)
        let parts = line.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "GET", parts[2].hasPrefix("HTTP/1.") else { return nil }
        guard parts[1].utf8.allSatisfy({ (0x21...0x7E).contains($0) && !"\"'<>#`\\".utf8.contains($0) }) else { return nil }
        let cut = parts[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        guard cut[0] == path, Self.values(of: "state", in: cut.count == 2 ? String(cut[1]) : nil) == state else { return nil }
        return String(parts[1])
    }

    /// The names of a target's query keys, for the page. They come from outside: ASCII letters,
    /// digits and `_-.` only, cut at 40, twelve at most. An item without "=" could be a value: not shown.
    static func keyNames(in target: String) -> [String] {
        let all = items(target.split(separator: "?", maxSplits: 1).dropFirst().first.map(String.init)).map { item -> String in
            let name = item.name.filter { $0.isASCII && ($0.isLetter || $0.isNumber || "_-.".contains($0)) }
            return item.value == nil || name.isEmpty ? "(no name)" : String(name.prefix(40))
        }
        return all.count > 12 ? all.prefix(12) + ["\(all.count - 12) more"] : all
    }

    /// A key's values, decoded; a value that can't be is nil.
    private static func values(of name: String, in query: String?) -> [String?] {
        items(query).filter { $0.name == name }.map { $0.value.flatMap(decoded) }
    }

    private static func items(_ query: String?) -> [(name: String, value: String?)] {
        (query ?? "").split(separator: "&").map { item in
            let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            return (decoded(pair[0]) ?? "", pair.count == 2 ? pair[1] : nil)
        }
    }

    private static func decoded(_ s: String) -> String? {
        s.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
    }
}

/// Waits on 127.0.0.1 and ::1, never the wildcard, at one address's port for its answer, and
/// replies with a redirect to `prosper://signin-done`, which closes the sheet. Main queue only.
@MainActor
final class SignInListener {
    enum Bound: Equatable { case ready, taken, unavailable }

    struct Limits {
        /// Bytes of a request before its blank line.
        var head = 32_768
        /// Seconds one connection may take, so a silent or endless one goes away.
        var connection = 5.0
        var connections = 8
    }

    /// Up, first or again: after `restart`, or when the system took the sockets.
    var onReady: () -> Void = {}
    /// It could not listen; already closed.
    var onFail: (Bound) -> Void = { _ in }
    /// The one good answer's target. The port is closing; the reply is on its way.
    var onAnswer: (String) -> Void = { _ in }

    @MainActor private final class Connection {
        let nw: NWConnection
        var head = Data()
        var limit: DispatchWorkItem?
        init(_ nw: NWConnection) { self.nw = nw }
    }

    private let address: SignInAddress
    private let limits: Limits
    private(set) var listeners: [NWListener] = []
    private var bound: [Bound?] = []
    private var connections: [Connection] = []
    private var closed = false

    init(_ address: SignInAddress, limits: Limits = Limits()) {
        self.address = address
        self.limits = limits
    }

    deinit {
        listeners.forEach { $0.cancel() }
        connections.forEach { $0.nw.cancel() }
    }

    func start() {
        guard !closed, listeners.isEmpty else { return }
        guard Self.stopping == 0 else { return Self.waiting.append { [weak self] in self?.start() } }
        for host in ["127.0.0.1", "::1"] as [NWEndpoint.Host] {
            let p = NWParameters.tcp
            // macOS calls ::1 "in use" without it once 127.0.0.1 holds the port; the simulator does not mind.
            // It hides no other app: a socket on either address still counts as taken. One on the wildcard
            // may not, but then the answer comes here, as the closer match.
            p.allowLocalEndpointReuse = true
            p.requiredInterfaceType = .loopback
            p.requiredLocalEndpoint = .hostPort(host: host, port: NWEndpoint.Port(integerLiteral: address.port))
            guard let l = try? NWListener(using: p) else { return fail(.unavailable) }
            l.newConnectionHandler = { [weak self] c in MainActor.assumeIsolated { self?.accept(c) } }
            l.stateUpdateHandler = { [weak self, weak l] s in
                MainActor.assumeIsolated { if let l { self?.changed(s, of: l) } }
            }
            listeners.append(l)
        }
        bound = [nil, nil]
        listeners.forEach { $0.start(queue: .main) }
    }

    /// New sockets on the same port. Connections already accepted go on.
    func restart() {
        guard !closed, !listeners.isEmpty else { return }   // empty: a start is under way
        Self.stop(listeners)
        listeners = []
        start()
    }

    /// Listeners of any try that are still closing, and the starts that wait for them: started
    /// sooner, about half the binds fail, as if another app had the port.
    private static var stopping = 0
    private static var waiting: [() -> Void] = []

    private static func stop(_ old: [NWListener]) {
        for l in old {
            stopping += 1
            l.stateUpdateHandler = { s in
                guard case .cancelled = s else { return }
                MainActor.assumeIsolated {
                    stopping -= 1
                    guard stopping == 0 else { return }
                    let starts = waiting
                    waiting = []
                    starts.forEach { $0() }
                }
            }
            l.cancel()
        }
    }

    func close() {
        closed = true
        onReady = {}
        onFail = { _ in }
        onAnswer = { _ in }
        Self.stop(listeners)
        listeners = []
        connections.forEach(drop)
    }

    func changed(_ state: NWListener.State, of l: NWListener) {
        guard let i = listeners.firstIndex(where: { $0 === l }) else { return }
        switch state {
        case .ready: bound[i] = .ready
        case .failed where bound[i] == .ready: return restart()   // the system took the socket
        case .failed(let e), .waiting(let e):
            guard bound[i] == nil else { return }
            bound[i] = e == .posix(.EADDRINUSE) ? .taken : .unavailable
        default: return
        }
        guard let v4 = bound[0], let v6 = bound[1] else { return }
        let all = Self.verdict(v4: v4, v6: v6, host: address.loopback)
        if all == .ready { onReady() } else { fail(all) }
    }

    /// A port taken on either address is taken: "localhost" may be tried as ::1 first, and another
    /// app would get the answer. With no ::1 at all, nobody can hold it and "localhost" falls back
    /// to 127.0.0.1, so the wait goes on, unless the redirect names [::1] itself.
    static func verdict(v4: Bound, v6: Bound, host: String) -> Bound {
        if v4 == .taken || v6 == .taken { return .taken }
        return v4 == .ready && (v6 == .ready || host != "[::1]") ? .ready : .unavailable
    }

    private func fail(_ why: Bound) {
        let tell = onFail
        close()
        tell(why)
    }

    // MARK: One connection

    /// Over the limit the oldest goes, not the new one: silent connections must not keep the
    /// real one out, and that one asks at once.
    private func accept(_ nw: NWConnection) {
        guard !closed else { return nw.cancel() }
        if connections.count >= limits.connections { drop(connections[0]) }
        let c = Connection(nw)
        connections.append(c)
        let limit = DispatchWorkItem { [weak self, weak c] in
            MainActor.assumeIsolated { if let c { self?.drop(c) } }
        }
        c.limit = limit
        DispatchQueue.main.asyncAfter(deadline: .now() + limits.connection, execute: limit)
        nw.start(queue: .main)
        read(c)
    }

    private func drop(_ c: Connection) {
        c.limit?.cancel()
        c.nw.cancel()
        connections.removeAll { $0 === c }
    }

    private func read(_ c: Connection) {
        c.nw.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self, weak c] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self, let c, self.connections.contains(where: { $0 === c }) else { return }
                c.head.append(data ?? Data())
                if c.head.count > self.limits.head { return self.refuse(c) }
                if let end = c.head.range(of: Data("\r\n\r\n".utf8)) {
                    guard let target = self.address.answer(in: c.head[..<end.lowerBound]) else { return self.refuse(c) }
                    return self.take(target, from: c)
                }
                if done || error != nil { return self.drop(c) }
                self.read(c)
            }
        }
    }

    private func refuse(_ c: Connection) {
        c.head = Data()
        Self.send(Self.reply("404 Not Found", "", "Not found."), on: c.nw) { [weak self, weak c] in
            if let c { self?.drop(c) }
        }
    }

    /// The good answer: the port closes, everyone else is dropped, and this connection lives on by
    /// itself until the browser has the whole reply, or its time is up.
    private func take(_ target: String, from c: Connection) {
        let tell = onAnswer
        connections.removeAll { $0 === c }
        c.limit?.cancel()
        close()
        let nw = c.nw
        let limit = DispatchWorkItem { nw.cancel() }
        DispatchQueue.main.asyncAfter(deadline: .now() + limits.connection, execute: limit)
        Self.send(Self.reply("302 Found", "Location: \(SignInTrial.done)\r\n", "You can go back to Prosper."), on: nw) {
            limit.cancel()
            nw.cancel()
        }
        tell(target)
    }

    private static func reply(_ status: String, _ headers: String, _ body: String) -> Data {
        Data(("HTTP/1.1 \(status)\r\n\(headers)Cache-Control: no-store\r\nContent-Type: text/plain; charset=utf-8\r\n"
            + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)").utf8)
    }

    /// Sends `reply` and its end, then reads until the other side closes: closing with bytes
    /// unread would reset the connection and could take the reply with it.
    private static func send(_ reply: Data, on nw: NWConnection, then done: @escaping @MainActor () -> Void) {
        func drain() {
            nw.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, end, error in
                MainActor.assumeIsolated { if end || error != nil { done() } else { drain() } }
            }
        }
        nw.send(content: reply, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in MainActor.assumeIsolated { drain() } })
    }
}

/// How the sign-in sheet went away: by the redirect to `prosper:`, by the person, or it never showed.
enum SignInSheetEnd { case itself, person, failed }

/// The system's sign-in sheet, sharing Safari's sign-ins and passkeys.
@MainActor
final class SignInSheet: NSObject, ASWebAuthenticationPresentationContextProviding {
    /// Shows `url`; the result closes the sheet and is what keeps it alive. nil: it can't show.
    static func open(_ url: URL, ended: @escaping @MainActor (SignInSheetEnd) -> Void) -> (@MainActor () -> Void)? {
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: SignInTrial.done.scheme) { back, error in
            let closed = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
            DispatchQueue.main.async { ended(back != nil ? .itself : closed ? .person : .failed) }
        }
        let anchor = SignInSheet()
        session.presentationContextProvider = anchor   // weak
        session.prefersEphemeralWebBrowserSession = false
        guard session.start() else { return nil }
        return { withExtendedLifetime(anchor) { session.cancel() } }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
    }
}

/// The page's state, and the holder of the two secrets: the pasted address and the answer.
@MainActor
final class SignInTrial: ObservableObject {
    typealias OpenSheet = @MainActor (URL, @escaping @MainActor (SignInSheetEnd) -> Void) -> (@MainActor () -> Void)?
    enum Phase: CaseIterable { case idle, starting, waiting, received, timedOut, cancelled, taken, unavailable, noSheet }

    /// Where the listener sends the browser. Opened from anywhere else it does nothing.
    nonisolated static let done = URL(string: "prosper://signin-done")!

    @Published private(set) var phase = Phase.idle
    @Published private(set) var refusal: String?
    @Published private(set) var address: SignInAddress?
    @Published private(set) var restarts = 0
    @Published private var sheetEnd: SignInSheetEnd?
    @Published private var answer: String?

    private let limit: TimeInterval
    private let limits: SignInListener.Limits
    private let now: () -> Date
    private let openSheet: OpenSheet
    private let center: NotificationCenter
    private var foreground: NSObjectProtocol?
    private(set) var listener: SignInListener?
    private var closeSheet: (@MainActor () -> Void)?
    private var deadline = Date.distantFuture
    private var timer: DispatchWorkItem?
    /// Tells this try's sheet from an earlier one's, whose end can come late.
    private var attempt = 0

    init(limit: TimeInterval = 600, limits: SignInListener.Limits = .init(), now: @escaping () -> Date = Date.init,
         center: NotificationCenter = .default, openSheet: @escaping OpenSheet = SignInSheet.open) {
        self.limit = limit
        self.limits = limits
        self.now = now
        self.center = center
        self.openSheet = openSheet
        // Before the app is active again: the earliest the page in the sheet can go on.
        foreground = center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.cameBack() }
        }
    }

    /// The page can go while the sheet is up: a tapped alert opens another screen.
    deinit {
        foreground.map(center.removeObserver)
        timer?.cancel()
        if let closeSheet { DispatchQueue.main.async { closeSheet() } }
    }

    var busy: Bool { phase == .starting || phase == .waiting }
    var canOpen: Bool { address != nil && !busy && phase != .received && phase != .timedOut }
    var hasAnswer: Bool { answer != nil }

    func paste(_ text: String) {
        forget()
        do { address = try SignInAddress(text) } catch { refusal = (error as? SignInAddress.Refusal)?.rawValue }
    }

    /// The page went out of sight. Under a sheet it may only be covered (full screen, in
    /// landscape), so the wait goes on; if it is really gone, `deinit` ends it.
    func disappeared() {
        if closeSheet == nil { forget() }
    }

    /// Both secrets, the port and the sheet: gone.
    func forget() {
        clear()
        address = nil
        refusal = nil
        phase = .idle
    }

    func open() {
        guard canOpen, let address else { return }
        clear()
        phase = .starting
        let l = SignInListener(address, limits: limits)
        l.onReady = { [weak self] in self?.ready() }
        l.onFail = { [weak self] in self?.finish($0 == .taken ? .taken : .unavailable) }
        l.onAnswer = { [weak self] target in
            self?.answer = "http://\(address.loopback):\(address.port)\(target)"
            self?.finish(.received)
        }
        listener = l
        deadline = now().addingTimeInterval(limit)
        let timer = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.finish(.timedOut) } }
        self.timer = timer
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + limit, execute: timer)   // counts while suspended
        l.start()
    }

    /// `pb` keeps it on this device for two minutes, marked so no clipboard history takes it.
    func copy(to pb: UIPasteboard) {
        guard let answer else { return }
        pb.setItems([[UTType.utf8PlainText.identifier: answer, "org.nspasteboard.ConcealedType": Data()]],
                    options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
    }

    private func clear() {
        attempt += 1
        timer?.cancel()
        listener?.close()
        listener = nil
        closeSheet?()
        closeSheet = nil
        answer = nil
        sheetEnd = nil
        restarts = 0
    }

    private func ready() {
        guard phase == .starting, let address else { restarts += 1; return }
        phase = .waiting
        closeSheet = openSheet(address.url) { [weak self, attempt] end in self?.sheetEnded(end, attempt) }
        if closeSheet == nil { finish(.noSheet) }
    }

    private func sheetEnded(_ end: SignInSheetEnd, _ attempt: Int) {
        guard attempt == self.attempt else { return }
        closeSheet = nil
        sheetEnd = end
        if phase == .waiting { finish(end == .failed ? .noSheet : .cancelled) }
    }

    /// iOS may have taken the sockets while the app was suspended.
    private func cameBack() {
        guard busy else { return }
        if now() >= deadline { finish(.timedOut) } else { listener?.restart() }
    }

    private func finish(_ end: Phase) {
        phase = end
        timer?.cancel()
        listener?.close()
        listener = nil
        guard end != .received else { return }   // the redirect closes the sheet: the trial has to show that
        closeSheet?()
        closeSheet = nil
    }

    // MARK: What the page shows

    var status: String {
        let port = address.map { String($0.port) } ?? ""
        switch phase {
        case .idle: return "Ready to open"
        case .starting: return "Starting"
        case .waiting: return "Waiting for the answer"
        case .received: return "The answer arrived"
        case .timedOut: return "Not received: no answer came in 10 minutes"
        case .cancelled: return "Cancelled: the sign-in page closed before an answer came"
        case .taken: return "Another app is using port \(port). Close it, then open again."
        case .unavailable: return "Prosper could not listen on port \(port)"
        case .noSheet: return "The sign-in page could not open"
        }
    }

    /// Every row with text from the address or the answer.
    var rows: [(title: String, value: String)] {
        guard let address else { return [] }
        var rows = [(title: "Opens", value: address.host), ("Port", String(address.port)), ("Path", address.path), ("Status", status)]
        guard phase != .idle else { return rows }
        rows.append(("Received", answer == nil ? "No" : "Yes"))
        if let answer {
            rows.append(("Received Path", address.path))   // the only path taken
            let names = SignInAddress.keyNames(in: answer)
            rows.append(("Received Keys", names.isEmpty ? "None" : names.joined(separator: ", ")))
            rows.append(("Sign-in Page", sheetEnd == nil ? "Still open" : sheetEnd == .itself ? "Closed by itself" : "Closed by you"))
        }
        rows.append(("Listener Restarts", String(restarts)))
        return rows
    }
}

/// Settings › Sign-in Trial (#2936). Not on the Mac: its sandbox lets the app take no connections.
struct SignInTrialView: View {
    @StateObject private var trial: SignInTrial
    @State private var copied = false

    private let machines: [Machine]

    init(machines: [Machine] = [], trial: @autoclosure @escaping @MainActor () -> SignInTrial = SignInTrial()) {
        self.machines = machines
        _trial = StateObject(wrappedValue: trial())
    }

    var body: some View {
        List {
            Section {
                PasteButton(payloadType: String.self) { texts in
                    Task { @MainActor in trial.paste(texts.first ?? "") }
                }
                .disabled(trial.busy)
                if let refusal = trial.refusal { Text(refusal).foregroundStyle(.red) }
            } footer: {
                Text("Tests if a sign-in that a command on your Mac waits for can finish on this device. Copy the address the command shows, paste it here, then tap Open and sign in.")
            }
            if trial.address != nil {
                Section {
                    ForEach(trial.rows, id: \.title) { LabeledContent($0.title, value: $0.value) }
                    if trial.canOpen { Button("Open") { trial.open() } }
                }
            }
            if trial.hasAnswer {
                Section {
                    Button(copied ? "Copied" : "Copy Address") { trial.copy(to: .general); copied = true }
                } footer: {
                    Text("Paste it into the session on your Mac that waits for it, never into a chat: it holds your sign-in code. The copy stays on this device and goes away after 2 minutes.")
                }
            }
            PathCheckSection(machines: machines)
        }
        .onChange(of: trial.hasAnswer) { copied = false }
        .onDisappear { trial.disappeared() }
        .navigationTitle("Sign-in Trial")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Tailscale check

/// #2944: what one connection to an address gave (`ProsperTransport.checkPath`), measured on the
/// device before the rule guards the app's own connections.
struct PathCheck {
    /// nil: the connection never got ready.
    var tailnet: TailnetPath?
    var answered = false
    var reason: String?
    var seconds: TimeInterval = 0
    var interface: String?

    var verdict: String {
        guard let tailnet else { return "Not connected: \(reason ?? "no reason given")" }
        return tailnet.refusal.map { "Refused: \($0.rawValue)" } ?? "Would connect"
    }

    /// The lines under the verdict.
    var details: [String] {
        var lines: [String] = []
        if let tailnet {
            if tailnet.refusal == nil { lines.append(answered ? "The Mac answered" : "No answer: \(reason ?? "no reason given")") }
            lines.append("Own address: \(Self.address(tailnet.own))")
            lines.append("On interface: \(tailnet.interfaces.isEmpty ? "none" : tailnet.interfaces.joined(separator: ", "))")
            lines.append("Other side: \(Self.address(tailnet.peer))")
        }
        return lines + ["Path: \(interface ?? "unknown")", String(format: "Time: %.2f s", seconds)]
    }

    private static func address(_ endpoint: NWEndpoint?) -> String {
        guard case .hostPort(let host, _)? = endpoint else { return endpoint.map { "\($0)" } ?? "not known" }
        return "\(host)"
    }

    /// The types `path` uses and its first interface's name: "other (utun4)" for a tunnel.
    static func interface(_ path: NWPath) -> String {
        let types: [(NWInterface.InterfaceType, String)] =
            [(.wifi, "Wi-Fi"), (.cellular, "mobile data"), (.wiredEthernet, "cable"), (.loopback, "loopback"), (.other, "other")]
        let used = types.filter { path.usesInterfaceType($0.0) }.map(\.1).joined(separator: " + ")
        return (used.isEmpty ? "unknown" : used) + (path.availableInterfaces.first.map { " (\($0.name))" } ?? "")
    }

    /// Every saved address in order.
    @MainActor
    static func run(_ machines: [Machine], port: UInt16 = 8771, timeout: TimeInterval = 6,
                    each: (_ mac: String, _ address: String, PathCheck) -> Void) async {
        for mac in machines {
            for address in mac.addresses {
                let check = await ProsperTransport(host: address, port: port, mac: .unsaved).checkPath(timeout: timeout)
                if Task.isCancelled { return }   // the page is gone
                each(mac.label, address, check)
            }
        }
    }

    static let badTestAddress = "Type an IPv4 address and a port, like 192.168.1.20:9000."

    /// "192.168.1.20:9000"; nil for anything else.
    static func testAddress(_ typed: String) -> (host: String, port: UInt16)? {
        let parts = typed.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: ":")
        guard parts.count == 2, let ip = IPv4Address(parts[0]), let port = UInt16(parts[1]), port > 0,
              ip.rawValue.map(String.init).joined(separator: ".") == parts[0], String(port) == parts[1] else { return nil }
        return (parts[0], port)
    }
}

extension ProsperTransport {
    /// #2944: one connection of its own for the Sign-in Trial page. The rule looks at it before anything
    /// is sent: refused, it closes with nothing sent; else one handshake. Never throws: a failure is
    /// the result. `judge` is settable for tests, which have no tunnel.
    func checkPath(timeout: TimeInterval = 6, judge: (NWConnection) -> TailnetPath = { TailnetPath($0) }) async -> PathCheck {
        let start = Date()
        var check = PathCheck()
        let waiting = OSAllocatedUnfairLock<(why: String, path: String?)?>(initialState: nil)
        do {
            let conn = try await connectUnguardedForSignInTrial(timeout: timeout) { error, path in
                let why = path?.unsatisfiedReason == .localNetworkDenied ? "iOS does not let Prosper use the local network" : "\(error)"
                waiting.withLock { $0 = (why, path.map(PathCheck.interface)) }
            }
            defer { conn.cancel() }
            check.interface = conn.currentPath.map(PathCheck.interface)
            let tailnet = judge(conn)
            check.tailnet = tailnet
            if tailnet.refusal == nil {
                conn.send(content: FrameCodec.encode(F.machineInfo, Self.machineInfoRequest), completion: .contentProcessed { _ in })
                let (type, payload) = try await withDeadline(seconds: timeout) {
                    try await withTaskCancellationHandler { try await FrameCodec.readOne(from: conn) } onCancel: { conn.cancel() }
                }
                if type == F.error { throw Self.decodeError(payload) }
                check.answered = type == F.machineInfoResp && Self.decodeMachineInfo(payload) != nil
                if !check.answered { check.reason = "unreadable answer" }
            }
        } catch TransportError.hostUnreachable(let why) {
            check.reason = why
        } catch {
            check.reason = error.localizedDescription
        }
        if check.tailnet == nil, let last = waiting.withLock({ $0 }) {
            check.reason = [check.reason, last.why].compactMap { $0 }.joined(separator: ", ")
            check.interface = last.path
        }
        check.seconds = Date().timeIntervalSince(start)
        return check
    }
}

private struct PathCheckSection: View {
    let machines: [Machine]
    @State private var results: [(mac: String, address: String, check: PathCheck)] = []
    @State private var task: Task<Void, Never>?
    @State private var typed = ""
    @State private var refused = false

    var body: some View {
        Section {
            Button(task == nil ? "Check" : "Checking…") {
                start { await PathCheck.run(machines) { results.append(($0, $1, $2)) } }
            }
            .disabled(task != nil || machines.isEmpty)
            TextField("Test address, host:port", text: $typed)
                .keyboardType(.numbersAndPunctuation)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onChange(of: typed) { refused = false }
            Button("Check Test Address") {
                guard let (host, port) = PathCheck.testAddress(typed) else { refused = true; return }
                start {
                    let check = await ProsperTransport(host: host, port: port, mac: .unsaved).checkPath()
                    if !Task.isCancelled { results.append(("Test address", "\(host):\(port)", check)) }
                }
            }
            .disabled(task != nil || typed.isEmpty)
            if refused { Text(PathCheck.badTestAddress).foregroundStyle(.red) }
            ForEach(results.indices, id: \.self) { i in
                let r = results[i]
                VStack(alignment: .leading) {
                    Text("\(r.mac), \(r.address)")
                    Text(r.check.verdict).font(.headline)
                    ForEach(r.check.details, id: \.self) { Text($0).foregroundStyle(.secondary) }
                }
                .accessibilityElement(children: .combine)
            }
        } header: {
            Text("Tailscale Check")
        } footer: {
            Text((machines.isEmpty ? "Add a Mac first. " : "") + "Opens a connection to each saved Mac and looks if it goes through Tailscale. Only then does it ask the Mac who it is; else it closes and sends nothing. The test address is for a listener outside Tailscale. If iOS asks about the local network, answer, then check again.")
        }
        .onDisappear { task?.cancel() }
    }

    private func start(_ work: @escaping @MainActor () async -> Void) {
        results = []
        refused = false
        task = Task {
            await work()
            task = nil
        }
    }
}
