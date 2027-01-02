import Combine
import GameController
import SwiftUI
import UIKit
import WebKit

// #3660: the browser pages of a session on the iPhone: what the globe in the terminal's top bar and a tapped link to the Mac itself lead
// to, the list of them, and the screen around one (MacPage). Nothing here names a host or a port to the Mac: it names a page the Mac listed.

enum PageText {
    /// Why it is not open, or why nothing of it arrives. `isShown`: the page itself is still on the screen.
    static func line(_ trouble: PageTrouble, mac: String, port: UInt16?, isShown: Bool = false) -> String {
        let at = port.map { "port \($0)" } ?? "its port"
        return switch trouble {
        case .mac(.off): "The browser pane is off on \(mac). Turn it on in Settings > General > Agent control."
        case .mac(.notYou): "\(mac) could not check this iPhone. Look at Tailscale on both, then try again."
        case .mac(.noBlock): "This page was closed on \(mac)."
        case .mac(.noPage): "The page did not load on \(mac). Reload it there."
        case .mac(.notHere): onlyThere(mac)
        case .mac(.moved): "The page on \(mac) went to another address."
        case .mac(.noAnswer): "Nothing answers at \(at) on \(mac). Is the server still running?"
        case .mac(.full): "Too many connections to this page. Close it on your other device, or try again."
        case .notConfirmed: "\(PairText.scans ? "Scan" : "Type") the code of \(mac) first, so that this iPhone knows it is your Mac. \(PairText.place)"
        case .mac(.version), .macTooOld: "This needs a newer Prosper on \(mac)."
        case .portTaken: "\(at.prefix(1).uppercased() + at.dropFirst()) is in use on this iPhone, so the page cannot open. Close the other app, then try again."
        case .link(let error): link(error, mac, isShown)
        case .portLost, .pageStopped: "iOS ended this page. What you typed in it and did not send may be lost."
        case .mac(.busy), .mac(.badRequest), .mac(.tooLarge), .mac(.other), .mac(.unreadable), .badAddress, .noPort, .setUp:
            "The page could not be opened. Try again."
        }
    }

    private static func link(_ error: any Error, _ mac: String, _ isShown: Bool) -> String {
        if TransportError.keyCard(error, host: mac) != nil { return TransportError.message(error, host: mac) }
        if isShown { return "No connection to \(mac). The page stays; what you send now does not arrive." }
        return error is TransportError ? TransportError.message(error, host: mac) : TransportError.unreachable(mac)
    }

    /// Why a row of the list cannot be opened here; nil: it can.
    static func why(_ block: PageBlock, mac: String) -> String? {
        switch (block.way, block.state) {
        case (.page, _): nil
        case (.picture, _) where block.hasPictures: nil
        case (.picture, _), (.none, .page): onlyThere(mac)
        case (.none, .loading): "The page is still loading on \(mac)."
        case (.none, _): line(.mac(.noPage), mac: mac, port: nil)
        }
    }

    static func onlyThere(_ mac: String) -> String { "This page can only be seen on \(mac) for now." }
    static func openThere(_ mac: String) -> String { "This page is on \(mac). Open it in the browser pane there first." }
    static func title(_ block: PageBlock) -> String { block.title.isEmpty ? block.spot?.text ?? "Page" : block.title }
    static func opener(_ block: PageBlock) -> String { block.isMine ? "Opened by you" : "Opened by Claude" }

    /// As VoiceOver says a row.
    static func spoken(_ block: PageBlock, mac: String) -> String {
        let all = [title(block), "page from \(mac)", opener(block).prefix(1).lowercased() + opener(block).dropFirst()]
        return (all + [why(block, mac: mac)].compactMap { $0 }).joined(separator: ", ")
    }

    /// On the return, when the page had to be ended meanwhile.
    static func again(isTyped: Bool) -> String {
        "This page was loaded again because you were away." + (isTyped ? " What you typed and did not send may be lost." : "")
    }
}

/// #3660: the pages of one session, asked for when its terminal appears and when the globe is pressed.
@MainActor final class PagesModel: ObservableObject {
    @Published private(set) var blocks: [PageBlock] = []
    @Published private(set) var isAsking = false
    @Published var isListShown = false
    /// The one over the terminal, of either kind.
    @Published private(set) var shown: PageOnScreen?
    var open: OpenPage? { shown as? OpenPage }

    let mac: String
    /// A line over the terminal.
    var say: (String) -> Void = { _ in }
    /// Before the list or a page comes over the terminal (true), and when it is there again.
    var onCover: (Bool) -> Void = { _ in }
    /// Whether nothing else is over the terminal by now.
    var isFree: () -> Bool = { true }
    private let list: (() async throws -> [PageBlock])?, make: (PageBlock) -> PageOnScreen
    private var turn = 0, picked: PageBlock?, isCovering = false

    /// `list` nil: not a Mac (the demo), so there are none and no link is one.
    init(mac: String, list: (() async throws -> [PageBlock])?, make: @escaping (PageBlock) -> PageOnScreen) {
        (self.mac, self.list, self.make) = (mac, list, make)
    }

    convenience init(mac: String, session: String, transport: SessionTransport) {
        let t = transport as? ProsperTransport
        self.init(mac: mac, list: t.map { t in { try await t.pages(of: session) } }) { block in
            let t = t!   // a block comes from `list` alone
            return block.way == .picture
                ? OpenPicture(block, mac: mac, page: MacPicture(block, session: session, transport: t)) { try await t.pages(of: session) }
                : OpenPage(block, mac: mac, page: MacPage(block, session: session, transport: t))
        }
    }

    /// The terminal appeared. Quiet: a Mac that does not know the question has no globe.
    func appeared() async {
        guard let list else { return }
        turn += 1
        let mine = turn
        if let all = try? await list(), mine == turn { blocks = all }
    }

    /// The globe.
    func pressed() {
        ask { [weak self] all in
            guard let self else { return }
            if all.isEmpty { return say(PageText.line(.mac(.noBlock), mac: mac, port: nil)) }
            if all.count == 1, PageText.why(all[0], mac: mac) == nil { start(all[0]) } else { showList() }
        }
    }

    /// A link in the terminal. False: it is not to the Mac itself, or there is no Mac to ask.
    func tapped(_ url: URL) -> Bool {
        guard list != nil, let spot = PageSpot(url), spot.isLocal else { return false }
        ask { [weak self] all in
            guard let self else { return }
            // The Mac has three names for itself, and a server often prints another one than the page was opened with.
            let exact = all.filter { $0.spot == spot }
            let same = exact.isEmpty ? all.filter { $0.spot?.isLocal == true && $0.spot?.scheme == spot.scheme && $0.spot?.port == spot.port } : exact
            guard let one = same.first else { return say(PageText.openThere(mac)) }
            if same.count > 1 { return showList() }
            if let why = PageText.why(one, mac: mac) { say(why) } else { start(one) }
        }
        return true
    }

    private func ask(_ then: @escaping ([PageBlock]) -> Void) {
        guard let list, !isCovering else { return }
        turn += 1
        let mine = turn
        isAsking = true
        Task { [weak self] in
            let got: Result<[PageBlock], any Error>
            do { got = .success(try await list()) } catch { got = .failure(error) }
            guard let self, mine == turn else { return }
            isAsking = false
            guard isFree() else { return }   // the person has gone on to something else
            switch got {
            case .success(let all): blocks = all; then(all)
            case .failure(let error): say(PageText.line(error as? PageTrouble ?? .link(error), mac: mac, port: nil))
            }
        }
    }

    private func showList() {
        cover()
        isListShown = true
    }

    private func cover() {
        guard !isCovering else { return }
        isCovering = true
        onCover(true)
    }

    private func uncovered() {
        guard isCovering else { return }
        isCovering = false
        onCover(false)
    }

    /// A row of the list. The page opens once the list is gone.
    func pick(_ block: PageBlock) {
        picked = block
        isListShown = false
    }

    func listGone() {
        guard let block = picked else { return uncovered() }
        picked = nil
        start(block)
    }

    private func start(_ block: PageBlock) {
        cover()
        let page = make(block)
        page.onClosed = { [weak self] in self?.shown = nil }
        shown = page
        page.start()
    }

    func pageGone() { uncovered() }

    /// The terminal went away: whatever is asked opens nothing any more.
    func end() {
        turn += 1
        (isAsking, picked, isListShown) = (false, nil, false)
        shown?.close()
    }
}

/// #3720: what the screen around a page (OpenPage) and that around its pictures (OpenPicture) share: one at a time, and the app that comes and goes.
@MainActor class PageOnScreen: ObservableObject, Identifiable {
    let block: PageBlock, mac: String
    var onClosed: () -> Void = {}
    fileprivate(set) var isClosed = false
    let isActive: @MainActor () -> Bool
    private let center: NotificationCenter
    private var watches: Set<AnyCancellable> = []
    /// MacPage.kept: no two pages at once.
    private static weak var current: PageOnScreen?

    init(_ block: PageBlock, mac: String, center: NotificationCenter, isActive: @escaping @MainActor () -> Bool) {
        (self.block, self.mac, self.center, self.isActive) = (block, mac, center, isActive)
        on(UIApplication.willResignActiveNotification) { $0.covers() }
        on(UIApplication.didEnterBackgroundNotification) { $0.leaves() }
        on(UIApplication.didBecomeActiveNotification) { if !$0.isClosed { $0.front() } }
    }

    final func on(_ name: Notification.Name, _ act: @escaping @MainActor (PageOnScreen) -> Void) {
        center.publisher(for: name).sink { [weak self] _ in MainActor.assumeIsolated { self.map(act) } }.store(in: &watches)
    }

    /// A Mac answers when it likes: with the app not in front by then, the page waits for it.
    final func start() {
        if Self.current !== self { Self.current?.close() }
        Self.current = self
        if isActive() { front() } else { covers() }
    }

    func covers() { PageCover.show(until: center) }
    /// The app is in front: opens it, or goes on.
    func front() {}
    func leaves() {}
    func ends() {}

    final var canAsk: Bool { !isClosed && isActive() && !PageCover.isShown }

    final func close() {
        guard !isClosed else { return }
        isClosed = true
        ends()
        onClosed()
    }
}

/// #3660: one page on the screen: its MacPage as the app comes and goes, what may be lost with it, and one question at a time.
@MainActor final class OpenPage: PageOnScreen {
    enum Question: Equatable { case close, again, link(URL, host: String) }

    let page: MacPage
    @Published private(set) var question: Question?
    /// That it was loaded anew; until the person has put it away.
    @Published private(set) var notice: String?
    private let hasKeys: () -> Bool, openURL: @MainActor (URL) -> Void
    /// The page cannot tell: a script that could call the app is not to be in it. And WebKit has no public word for a key that went into a
    /// page. So the keyboard is asked: it came up for this page, or there is a real one and the page has the keys. Never less than what was
    /// typed; a field that was only tapped counts too.
    private(set) var isTyped = false
    private var wasShown = false
    private var told: AnyCancellable?, looks: [AnyCancellable] = []
    private weak var looked: WKWebView?

    init(_ block: PageBlock, mac: String, page: MacPage, center: NotificationCenter = .default,
         isActive: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active },
         hasKeys: @escaping () -> Bool = { GCKeyboard.coalesced != nil }, openURL: @escaping @MainActor (URL) -> Void = { UIApplication.shared.open($0) }) {
        (self.page, self.hasKeys, self.openURL) = (page, hasKeys, openURL)
        super.init(block, mac: mac, center: center, isActive: isActive)
        page.onLink = { [weak self] in self?.ask(.link($0, host: $1)) }
        told = page.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
            DispatchQueue.main.async { self?.look() }   // it tells before it changes
        }
        on(UIResponder.keyboardWillShowNotification) { if let one = $0 as? OpenPage, one.hasFocus { one.isTyped = true } }
    }

    // MARK: The app comes and goes

    override func covers() {
        question = nil
        noteKeys()
        super.covers()
    }

    override func leaves() { page.leave() }

    override func front() {
        if page.state == .closed { return page.open() }
        page.comeBack()
        guard page.state == .opening, wasShown else { return }
        notice = PageText.again(isTyped: isTyped)
        (wasShown, isTyped) = (false, false)
    }

    /// Another web view came, or there is none.
    private func look() {
        guard page.webView !== looked else { return }
        looked = page.webView
        looks = []
        guard let view = page.webView else { return }
        wasShown = true
        func on<T>(_ path: KeyPath<WKWebView, T>) {
            view.publisher(for: path).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &looks)
        }
        on(\.title); on(\.canGoBack); on(\.canGoForward)
    }

    private var hasFocus: Bool {
        func holds(_ view: UIView) -> Bool { view.isFirstResponder || view.subviews.contains(where: holds) }
        return page.webView.map(holds) ?? false
    }
    private func noteKeys() { if hasKeys(), hasFocus { isTyped = true } }

    // MARK: What the screen shows

    var title: String { DchSession.Block.text(page.webView?.title) ?? PageText.title(block) }
    /// Never the path; and never `webView.url`, which can be an address that only waits.
    var address: String { (page.spot ?? block.spot)?.text ?? "" }
    var trouble: String? { page.trouble.map { PageText.line($0, mac: mac, port: page.spot?.port, isShown: page.state == .shown) } }
    /// What the button beside it says; nil: nothing helps here.
    var remedy: String? {
        switch page.trouble {
        case nil: nil
        case .mac(.moved): "Open It"
        case .mac(.noBlock) where page.state == .shown: nil
        default: page.state == .shown ? "Reload" : "Try Again"
        }
    }

    // MARK: What the person does

    func remedied() {
        guard !isClosed else { return }   // a press that comes while the screen goes away opens nothing, as in the next ones
        if case .mac(.moved) = page.trouble, page.state == .shown { return again() }
        if page.state == .shown { return reload() }
        (wasShown, isTyped) = (false, false)
        page.open()
    }

    /// A page that never came has nothing WebKit could load again.
    func reload() {
        guard let view = page.webView, view.backForwardList.currentItem != nil else { return reopen() }
        view.reload()
    }

    /// From the address the Mac gives now.
    func again() { may(.again) }
    func done() { may(.close) }

    private func may(_ what: Question) {
        noteKeys()
        if isTyped, page.webView != nil { ask(what) } else { does(what) }
    }

    private func ask(_ one: Question) {
        guard question == nil, canAsk else { return }
        question = one
    }

    func answered(_ one: Question, _ isYes: Bool) {
        guard question == one else { return }
        question = nil
        if isYes { does(one) }
    }

    private func does(_ what: Question) {
        switch what {
        case .close: close()
        case .again: reopen()
        case .link(let url, _): openURL(url)
        }
    }

    private func reopen() {
        guard !isClosed else { return }
        (wasShown, isTyped, notice) = (false, false, nil)
        page.close()
        page.open()
    }

    func read() { notice = nil }

    override func ends() {
        question = nil
        page.close()
    }
}

/// #3660: over everything while the app is not in front, so that iOS's picture of it for the app switcher shows nothing of a page. A
/// window, put there at once: the picture does not wait for SwiftUI, and a question stands above the page.
@MainActor enum PageCover {
    private(set) static var window: UIWindow?
    private static var end: AnyCancellable?
    static var isShown: Bool { window != nil }

    static func show(until center: NotificationCenter) {
        guard window == nil, let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let over = UIWindow(windowScene: scene), root = UIViewController(), globe = UIImageView(image: UIImage(systemName: "globe"))
        root.view.backgroundColor = .systemBackground
        globe.tintColor = .secondaryLabel
        globe.preferredSymbolConfiguration = .init(pointSize: 48)
        globe.translatesAutoresizingMaskIntoConstraints = false
        root.view.addSubview(globe)
        NSLayoutConstraint.activate([globe.centerXAnchor.constraint(equalTo: root.view.centerXAnchor), globe.centerYAnchor.constraint(equalTo: root.view.centerYAnchor)])
        over.rootViewController = root
        over.windowLevel = .alert + 1
        over.isHidden = false
        over.layoutIfNeeded()
        window = over
        end = center.publisher(for: UIApplication.didBecomeActiveNotification).sink { _ in
            MainActor.assumeIsolated {
                window?.isHidden = true
                (window, end) = (nil, nil)
            }
        }
    }
}

// MARK: The views

struct PagesList: View {
    @ObservedObject var model: PagesModel

    var body: some View {
        NavigationStack {
            List(model.blocks) { block in
                let why = PageText.why(block, mac: model.mac)
                Group {
                    // No disabled button for the others: it would be too pale to read why.
                    if why == nil { Button { model.pick(block) } label: { row(block, why) }.tint(.primary) } else { row(block, why) }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Text(verbatim: PageText.spoken(block, mac: model.mac)))
            }
            .navigationTitle("Browser Pages")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { model.isListShown = false } } }
        }
    }

    private func row(_ block: PageBlock, _ why: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: PageText.title(block)).foregroundStyle(why == nil ? Color.primary : .secondary)
            Group {
                Text(verbatim: [block.title.isEmpty ? nil : block.spot?.text, PageText.opener(block)].compactMap { $0 }.joined(separator: " · "))
                if let why { Text(verbatim: why) }
            }
            .font(.footnote).foregroundStyle(Color.secondary)
        }
    }
}

extension PageOnScreen {
    @ViewBuilder static func view(_ one: PageOnScreen) -> some View {
        if let page = one as? OpenPage { PageScreen(open: page) } else if let picture = one as? OpenPicture { PictureScreen(open: picture) }
    }
}

extension View {
    /// VoiceOver says each new text.
    func tells(_ text: String?) -> some View {
        onChange(of: text, initial: true) { _, text in if let text { AccessibilityNotification.Announcement(text).post() } }
    }
}

struct PageTop: ToolbarContent {
    let title: String, address: String?, mac: String, done: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) { Button("Done", action: done) }
        ToolbarItem(placement: .principal) { PageName(title: title, address: address, mac: mac) }
    }
}

struct PageName: View {
    let title: String, address: String?, mac: String

    private var from: String { (address == nil ? "" : " · ") + "Page from \(mac)" }

    var body: some View {
        VStack(spacing: 0) {
            Text(verbatim: title).font(.subheadline.weight(.semibold))
            HStack(spacing: 0) {
                // #3736: the end of an address says whose page it is: a long one is cut at its start, and the Mac's name goes first.
                if let address { Text(verbatim: address).truncationMode(.head).layoutPriority(1) }
                Text(verbatim: from)
            }
            .font(.caption2).foregroundStyle(.secondary).minimumScaleFactor(0.8)
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: "\(title), \(address ?? "")\(from)"))
    }
}

/// A line above the page.
struct PageLine<Side: View>: View {
    let text, icon: String, side: Side

    init(_ text: String, _ icon: String, @ViewBuilder _ side: () -> Side) { (self.text, self.icon, self.side) = (text, icon, side()) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label { Text(verbatim: text) } icon: { Image(systemName: icon).foregroundStyle(.secondary) }
                    .frame(maxWidth: .infinity, alignment: .leading)
                side
            }
            .font(.footnote).padding(.horizontal, 16).padding(.vertical, 8)
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)   // the page needs some of the screen too
            Divider()
        }
        .background(.bar)
    }
}

struct PageFailed: View {
    let text, remedy: String?, act: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Text(verbatim: text ?? "").multilineTextAlignment(.center)
                if let remedy { Button(remedy, action: act).buttonStyle(.borderedProminent) }
            }
            .padding(24).frame(maxWidth: .infinity)
        }
    }
}

struct PageScreen: View {
    @ObservedObject var open: OpenPage
    private var page: MacPage { open.page }
    private var web: WKWebView? { page.webView }

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .top, spacing: 0) { lines }
                .ignoresSafeArea(.keyboard)   // the web view makes room for it itself
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { bars }
                .toolbarBackground(.visible, for: .navigationBar, .bottomBar)
        }
        .tells(open.trouble).tells(open.notice)
        .alert(asked.title, isPresented: Binding(get: { open.question != nil }, set: { _ in }), presenting: open.question) { one in
            Button(asked.yes, role: asked.isLoss ? .destructive : nil) { open.answered(one, true) }
            Button("Cancel", role: .cancel) { open.answered(one, false) }
        } message: { _ in Text(verbatim: asked.text) }
    }

    private var asked: (title: String, text: String, yes: String, isLoss: Bool) {
        switch open.question {
        case .link(_, let host): ("Open this link in the browser?", host, "Open", false)
        case .again: ("Load this page from the start?", "What you typed and did not send will be lost.", "Load", true)
        case .close, nil: ("Close this page?", "What you typed and did not send will be lost.", "Close", true)
        }
    }

    @ViewBuilder private var content: some View {
        if page.state == .failed {
            PageFailed(text: open.trouble, remedy: open.remedy) { open.remedied() }
        } else if let web {
            PageHolder(view: web)
        } else {
            ProgressView("Opening…")
        }
    }

    @ViewBuilder private var lines: some View {
        if page.state == .shown {
            VStack(spacing: 0) {
                if let trouble = open.trouble {
                    PageLine(trouble, "exclamationmark.triangle") { if let remedy = open.remedy { Button(remedy) { open.remedied() } } }
                }
                if let notice = open.notice {
                    PageLine(notice, "arrow.clockwise") { Button("OK") { open.read() } }
                }
            }
        }
    }

    @ToolbarContentBuilder private var bars: some ToolbarContent {
        PageTop(title: open.title, address: open.address, mac: open.mac) { open.done() }
        ToolbarItemGroup(placement: .bottomBar) {
            Button { web?.goBack() } label: { Image(systemName: "chevron.backward") }
                .disabled(web?.canGoBack != true).accessibilityLabel("Back")
            Spacer()
            Button { web?.goForward() } label: { Image(systemName: "chevron.forward") }
                .disabled(web?.canGoForward != true).accessibilityLabel("Forward")
            Spacer()
            Button { open.reload() } label: { Image(systemName: "arrow.clockwise") }
                .disabled(page.state != .shown).accessibilityLabel("Reload")
            Spacer()
            Menu {
                Button("Load From the Start", systemImage: "arrow.uturn.backward") { open.again() }
            } label: { Image(systemName: "ellipsis.circle") }
                .disabled(page.state != .shown).accessibilityLabel("More")
        }
    }
}

/// The web view of the moment; a new one comes after each return.
private struct PageHolder: UIViewRepresentable {
    let view: WKWebView

    func makeUIView(context: Context) -> UIView { UIView() }

    func updateUIView(_ holder: UIView, context: Context) {
        guard view.superview !== holder else { return }
        holder.subviews.forEach { $0.removeFromSuperview() }
        view.frame = holder.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        holder.addSubview(view)
    }
}
