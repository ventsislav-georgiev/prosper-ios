import AVFoundation
import Combine
import GameController
import os
import SwiftUI
import SwiftTerm
import UIKit
import UniformTypeIdentifiers

/// Live terminal for one session. SwiftTerm renders; `SessionConnection` keeps the
/// byte pipe alive across drops. A status chip surfaces only when reconnecting.
struct TerminalScreen: View {
    let transport: SessionTransport
    let session: DchSession
    /// #2083: the host's ops, for the drawer's X-ray reads.
    let ops: Set<SessionVerb>
    /// #2081: the session's current row (counts for the context bar), seeded from the list's and
    /// kept fresh here: the list's own poll ends while a session is pushed.
    @State private var live: DchSession
    /// #2134: the bar's Questions and Schedules lists, read while the screen shows.
    @State private var inbox: [XrayTab: [XrayItem]] = [:]
    @StateObject private var conn: SessionConnection
    @StateObject private var handle: TermHandle
    @StateObject private var pages: PagesModel   // #3660
    @State private var editingShortcuts = false
    @State private var confirmKill = false
    @Environment(\.dismiss) private var dismiss

    init(transport: SessionTransport, session: DchSession, live: DchSession? = nil, pastesImages: Bool = true,
         ops: Set<SessionVerb> = [], mac: String = "the Mac") {
        self.transport = transport
        self.session = session
        self.ops = ops
        _live = State(initialValue: live ?? session)
        _conn = StateObject(wrappedValue: SessionConnection(transport: transport, session: session, pastesImages: pastesImages))
        _handle = StateObject(wrappedValue: TermHandle(voice: .live(session: live ?? session, ops: ops, over: transport)))   // #3332
        _pages = StateObject(wrappedValue: PagesModel(mac: mac, session: session.name, transport: transport))
    }

    /// #2197: the one decision: claude and codex sessions only; a shell gets no bar and no drawer.
    /// Follows the live row both ways, as the Mac does (a shell that starts claude gains the bar).
    static func offersXray(_ s: DchSession?) -> Bool { s?.isAgent == true }
    private var xray: Bool { Self.offersXray(live) }

    var body: some View {
        ZStack(alignment: .top) {
            TerminalHost(conn: conn, handle: handle)
                // The host VC owns keyboard avoidance via `keyboardLayoutGuide`. If
                // SwiftUI ALSO insets for the keyboard the two stack and the layout
                // never restores on dismiss.
                .ignoresSafeArea(.keyboard)
            statusChip
        }
        // #2081: the context bar is header, so the terminal starts under it.
        .safeAreaInset(edge: .top, spacing: 0) {
            if xray {
                ContextBar(session: live, questions: live.barQuestions(polled: XrayLists.openCount(inbox[.questions])),
                           schedules: live.barSchedules(polled: XrayLists.openCount(inbox[.schedules])), voice: handle.voice) { handle.openDrawer($0, tab: $1) }
            }
        }
        .navigationTitle(session.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !pages.blocks.isEmpty {   // #3660
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { pages.pressed() } label: {
                        HStack(spacing: 2) { Image(systemName: "globe"); Text(verbatim: "\(pages.blocks.count)").font(.footnote.monospacedDigit()) }
                    }
                    .disabled(pages.isAsking)
                    .accessibilityLabel(Text(verbatim: "Browser pages, \(pages.blocks.count)"))
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                // Kill the session from inside the terminal — `exit` alone can't
                // end it when the server predates the exit frame.
                Button(role: .destructive) { confirmKill = true } label: {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { editingShortcuts = true } label: { Image(systemName: "slider.horizontal.3") }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                // SwiftTerm has no dismiss control of its own.
                Button { handle.vc?.toggleKeyboard() } label: {
                    Image(systemName: handle.keyboardShown ? "keyboard.chevron.compact.down" : "keyboard")
                }
                .disabled(!TerminalHostVC.acceptsInput(conn.state))
            }
        }
        .sheet(isPresented: $handle.drawerShown, onDismiss: { handle.drawerClosed() }) {
            XrayDrawer(session: live, transport: transport, ops: ops, group: handle.group, initial: handle.tab)
        }
        .sheet(isPresented: $editingShortcuts, onDismiss: { handle.vc?.reloadShortcuts() }) {
            ShortcutEditor()
        }
        .sheet(isPresented: $pages.isListShown, onDismiss: { pages.listGone() }) { PagesList(model: pages) }
        .fullScreenCover(item: Binding(get: { pages.shown }, set: { if $0 == nil { pages.shown?.close() } }), onDismiss: {
            pages.pageGone()
            if conn.state == .ended { dismiss() }
        }) { PageOnScreen.view($0) }
        .task { [handle, pages] in
            pages.say = { [weak handle] in handle?.vc?.showToast($0, for: 4) }
            pages.onCover = { [weak handle] in $0 ? handle?.lowerKeyboard() : handle?.drawerClosed() }
            pages.isFree = { [weak handle] in handle?.vc?.viewIfLoaded?.window?.rootViewController?.presentedViewController == nil }
            handle.opensPage = { [weak pages] in pages?.tapped($0) ?? false }
            await pages.appeared()
        }
        .alert("Stop \(session.title)?", isPresented: $confirmKill) {
            Button("Stop", role: .destructive) {
                Task {
                    conn.close()
                    try? await transport.kill(name: session.name)
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .onReceive(conn.$state) { state in
            // Remote process finished (`exit`) — pop back to the session list
            // instead of reattaching (which would recreate the session).
            if state == .ended, pages.shown == nil { dismiss() }   // #3660: not from under a page; then when it is closed
            if state == .connected { ClipboardSync.kick() }   // #621
        }
        // #2086: the row over the device's watch stream while it's wanted, else the #2081 list
        // refresh. The list's own stream ended with its `.task` on the push; this one ends with
        // the screen's, before the list's restarts on the pop: one stream per device.
        .task {
            await Self.keepLive(session, over: transport, watch: SessionWatch.wanted(ops, UpdateMode.effective),
                                device: SessionWatch.device) { live = $0 }
        }
        // #2134: the bar's open questions and active schedules, every 15 s into the drawer's cache.
        .task(id: xray) {
            guard xray, ops.contains(.ctl), ops.contains(.xray) else { return }
            while !Task.isCancelled {
                // #2157: only the counts the list row doesn't carry; keep looping, a later row can drop a key.
                let tabs = Self.inboxTabs(for: live)
                if !tabs.isEmpty {
                    await XrayLists.load(name: session.name, ops: ops, over: transport, tabs: tabs, rereads: false) { inbox[$0] = $1 }
                }
                try? await Task.sleep(nanoseconds: 15_000_000_000)
            }
        }
        // #2081: opening the drawer lists at once, so its PRs are fresh with the stream on too.
        .task(id: handle.drawerShown) {
            guard handle.drawerShown, let row = await Self.liveRow(session, over: transport), !Task.isCancelled else { return }
            live = row
        }
        .onAppear { handle.offersXray = xray }
        .onChange(of: xray) { _, on in
            handle.offersXray = on
            if !on { handle.drawerShown = false }
        }
        // #3332: what voice says of the session is from its current row.
        .onChange(of: live) { _, row in handle.voice?.session = row }
        .onChange(of: live.barQuestions(polled: XrayLists.openCount(inbox[.questions])), initial: true) { _, n in handle.voice?.questions = n ?? 0 }
        .onAppear { conn.deliver(ShareInbox.take(for: session.name)) }   // Share › Prosper (#610)
        .onDisappear { conn.close(); pages.end() }
    }

    /// #2086: keeps the row live until cancelled: each list the watch stream pushes while
    /// `watch`; else, or once the Mac refuses or closes the stream (for the rest of the screen),
    /// a list at once, then one per the poll's slowest wait (#2081). A failed list waits a turn.
    /// #2157: the inbox tabs still worth polling: those whose count the list row doesn't carry.
    static func inboxTabs(for s: DchSession) -> Set<XrayTab> {
        var t = Set<XrayTab>()
        if s.questions == nil { t.insert(.questions) }
        if s.schedules == nil { t.insert(.schedules) }
        return t
    }

    @MainActor static func keepLive(_ session: DchSession, over t: SessionTransport, watch: Bool, device: String?,
                         sleep: () async -> Void = {
                             try? await Task.sleep(nanoseconds: UInt64(SessionPoll.slowest(UpdateMode.effective) * 1_000_000_000))
                         }, apply: (DchSession) -> Void) async {
        if watch, !(await SessionWatch.run(t, device: device, apply: { apply(session.live(in: $0)) })) { return }
        while !Task.isCancelled {
            if let row = await liveRow(session, over: t), !Task.isCancelled { apply(row) }
            await sleep()
        }
    }

    /// #2081: the session's row in a fresh list; nil when the list fails.
    static func liveRow(_ session: DchSession, over transport: SessionTransport) async -> DchSession? {
        guard let list = try? await transport.listSessions() else { return nil }
        return session.live(in: list)
    }

    @ViewBuilder private var statusChip: some View {
        // A refused or lost paste happens around a drop, so it outranks "Reconnecting…"
        // for its few seconds; entering `.failed` clears it, so the retry capsule shows.
        if let notice = conn.notice {
            Label(notice, systemImage: "exclamationmark.triangle")
                .font(.caption).padding(.horizontal, 12).padding(.vertical, 6)
                .background(.thinMaterial, in: Capsule()).padding(.top, 8)
        } else {
            stateChip
        }
    }

    @ViewBuilder private var stateChip: some View {
        switch conn.state {
        case .stalled, .reconnecting:
            Label("Reconnecting…", systemImage: "arrow.triangle.2.circlepath")
                .font(.caption).padding(.horizontal, 12).padding(.vertical, 6)
                .background(.thinMaterial, in: Capsule()).padding(.top, 8)
        case .failed(let msg):
            Button { conn.retry() } label: {
                Label("\(msg) Tap to retry.", systemImage: "exclamationmark.triangle")
                    .font(.caption).padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.thinMaterial, in: Capsule())
            }
            .buttonStyle(.plain).padding(.top, 8)
            .accessibilityLabel(msg)
            .accessibilityHint("Retries the connection")
        default:
            EmptyView()
        }
    }
}

/// Bridges the SwiftUI nav bar to the UIKit view controller. `keyboardShown` drives
/// the toolbar toggle icon; the VC publishes it on show/hide.
final class TermHandle: ObservableObject {
    weak var vc: TerminalHostVC?
    @Published var keyboardShown = false
    /// #2081: the X-ray drawer; the keyboard goes down while it shows and comes back after.
    @Published var drawerShown = false
    /// #2134: which drawer and tab it opens on; the edge swipe opens X-ray.
    private(set) var group = XrayGroup.xray
    private(set) var tab: XrayTab?
    private var keyboardBeforeDrawer = false
    /// #3332: voice mode, nil where it can't run.
    let voice: VoiceMode?

    init(voice: VoiceMode? = nil) { self.voice = voice }

    /// #3660: a tapped link that is to the Mac itself; false: it is not.
    var opensPage: (URL) -> Bool = { _ in false }

    /// #2197: false for shells: no path opens the drawer. Set by the screen.
    var offersXray = false

    func openDrawer(_ group: XrayGroup = .xray, tab: XrayTab? = nil) {
        guard offersXray, !drawerShown else { return }
        self.group = group
        self.tab = tab
        lowerKeyboard()
        drawerShown = true
    }

    /// Until `drawerClosed`.
    func lowerKeyboard() {
        MainActor.assumeIsolated { voice?.stopListening() }   // #3332: never the mic on under it; an answer is still said
        keyboardBeforeDrawer = keyboardShown
        if keyboardShown { vc?.toggleKeyboard() }
    }

    func drawerClosed() {
        if keyboardBeforeDrawer, !keyboardShown { vc?.toggleKeyboard() }
        keyboardBeforeDrawer = false
    }
}

/// Hosts SwiftTerm's `TerminalView` in a view controller — needed for
/// `view.keyboardLayoutGuide` (iOS 15+), which tracks the keyboard frame and
/// resizes the terminal above it on show and restores it on hide.
private struct TerminalHost: UIViewControllerRepresentable {
    let conn: SessionConnection
    let handle: TermHandle
    func makeUIViewController(context: Context) -> TerminalHostVC {
        let vc = TerminalHostVC(conn: conn, handle: handle)
        handle.vc = vc
        return vc
    }
    func updateUIViewController(_ vc: TerminalHostVC, context: Context) {}
}

final class TerminalHostVC: UIViewController, TerminalViewDelegate, UIGestureRecognizerDelegate,
                            UIEditMenuInteractionDelegate {
    private let conn: SessionConnection
    let handle: TermHandle
    private var tv: DchTerminalView!
    private var started = false
    private var scrollThumb: ScrollThumb?
    private var kbConstraint: NSLayoutConstraint!
    private var pendingRemoteScroll = 0            // jog lines held for the next batch
    private var lastRemoteScrollSend: CFTimeInterval = 0
    private var kbOverlap: CGFloat = 0   // keyboard cover height while shown (for live re-lift)
    private var emptyRows = 0   // the live screen's, under its text, when it last showed (#3510)
    private var kbAnimGen = 0            // #2108: newest keyboard animation; a stale completion leaves the mask alone
    private var kbAnimating = false      // #2108: the mask stays off while the content slides
    private var kbFrame: CGRect?         // last keyboard frame (screen coords), re-applied after rotation
    /// Sticky ctrl / alt / shift from the shortcut bar: off, once, or locked (double tap).
    private var modifiers: [ShortcutKey.Kind: ShiftState] = [:]
    /// Non-nil while a scroll burst is being assembled: SwiftTerm's output lands here
    /// instead of the socket, so N wheel events cost one write. See `emitScroll`.
    private var coalescing: [UInt8]?
    private var shortcutBar: ShortcutBar?
    private(set) var longPress: UILongPressGestureRecognizer?
    private(set) var selectPan: UIPanGestureRecognizer?
    private(set) var singleTap: UITapGestureRecognizer?
    private(set) var doubleTap: UITapGestureRecognizer?
    /// Grabs a selection handle at the touch-down, so a one-cell nudge (shorter than a
    /// pan's start) still moves it instead of ending as a tap.
    private(set) var handlePress: UILongPressGestureRecognizer?
    /// The scroll strip's jog drag, on `tv` (see `addScrollThumb`).
    private(set) var scrollPan: UIPanGestureRecognizer?
    /// Where the latest touch came down (`tv` coordinates, from `shouldReceive`). A pan
    /// reports `.began` ~12 pt along the drag, so a handle grab is measured from here.
    var touchDown: CGPoint?
    /// True once the latest touch was held still on the scroll strip for the hold's
    /// duration (the hold asked to begin there and was refused).
    private var heldOnStrip = false
    /// The double-tap selection, buffer lines, `end` exclusive. Prosper keeps its own
    /// copy: SwiftTerm's ends aren't public, and it drops its selection on every feed
    /// while mouse reporting is on (always, here) — `feed` puts this one back.
    private(set) var selection: (start: (row: Int, col: Int), end: (row: Int, col: Int))?
    /// Non-nil while a selection handle is dragged: true for the start handle.
    private var draggingStart: Bool?
    /// From the touch-down to the grabbed handle: the handle keeps its offset from the
    /// finger, so a grab beside it doesn't jump it under the finger.
    private var grabOffset = CGPoint.zero
    private var editMenu: UIEditMenuInteraction?
    private weak var toast: UIView?
    /// After a turn: UIKit places the keyboard afresh, as a raise does, and posts the frame
    /// it lands at (#607). Tests swap it for the frame a system keyboard would post.
    lazy var replaceKeyboard: () -> Void = { [unowned self] in
        if self.tv.isFirstResponder { self.tv.reloadInputViews() }
    }
    /// Where a tapped link goes: the default browser. Tests swap it so nothing leaves.
    var openURL: (URL) -> Void = { UIApplication.shared.open($0) }
    /// Where Copy puts the selection and Paste reads (#1521). Tests swap in a private named one: reading the
    /// general one back can raise the paste-permission prompt.
    var pasteboard = UIPasteboard.general
    /// Every width the terminal had (#1016): rows a TUI drew before a rotation keep that
    /// width, and the One line copies need it to tell a split token from a word break.
    private var drawnWidths: Set<Int> = []
    /// …on the main screen only: a full-screen app (alternate screen) redraws at the new width.
    private var wrapWidths: Set<Int> { tv.getTerminal().isCurrentBufferAlternate ? [] : drawnWidths }
    /// The keyboards' clipboard history (#597), for the bar's clipboard key (#603). Tests swap
    /// in a throwaway one.
    lazy var history = ClipboardHistory.shared()
    /// The keyboards' snippets (#609), for the bar's snippets key. Tests swap in a throwaway one.
    lazy var snippets = SnippetStore.shared()
    /// The keyboards' quicklinks (#613), for the bar's quicklinks key. Tests swap in a throwaway one.
    lazy var quicklinks = QuicklinkStore.shared()
    /// The panel over the terminal while open: the history's (`showClips`), the snippets' or the
    /// quicklinks'.
    private(set) var panel: KeysPanel?
    var clipsPanel: ClipboardPanel? { panel as? ClipboardPanel }
    var snippetsPanel: SnippetPanel? { panel as? SnippetPanel }
    var quicklinksPanel: QuicklinkPanel? { panel as? QuicklinkPanel }
    var menuPanel: ToggleMenu? { panel as? ToggleMenu }
    var appearancePanel: AppearancePanel? { panel as? AppearancePanel }
    /// The system's keyboards, for the menu's Next Keyboard (#691). Tests stub it.
    static var systemKeyboards: () -> Int = { UITextInputMode.activeInputModes.count }
    /// The panel's room with the keyboard as it is: the safe area's top to the bar. Tests stub it.
    lazy var clipsRoom: () -> CGFloat = { [weak self] in
        guard let self else { return 0 }
        return (self.shortcutBar?.frame.minY ?? self.view.bounds.maxY) - self.view.safeAreaInsets.top
    }
    /// Less room than the panel's 42 pt header and two 53 pt rows: the keyboard goes first.
    static let clipsMinRoom: CGFloat = 150
    /// #3332: the voice card's one row on its side.
    static let voiceMinRoom: CGFloat = 80
    /// The panel lowered the keyboard, so its close raises it again.
    private var panelLoweredKeyboard = false

    /// #3316: the camera while open, in either size, and its screen in the full one.
    private(set) var camera: CameraView?
    private(set) var cameraScreen: CameraVC?
    /// The keyboard before it: whether it was up, and as the system's keys (#691).
    private var cameraKeys = (up: false, system: false)
    /// What the camera shows. Tests swap in one with a drawn picture.
    var cameraSource: () -> CameraSource = { LiveCamera() }
    /// The bar's mic key (#604), the keyboard's client on the app's own service: nil on the
    /// Mac and below iOS 26. Tests swap in one on a throwaway store, with fake pings.
    var dictation: DictationClient? {
        didSet {
            dictation?.insert = { [weak self] in self?.dictated($0) }
            dictation?.onStrip = { [weak self] strip in
                self?.dictationStrip.show(strip)
                if strip == .idle { self?.lastDictated = "" }
            }
            dictation?.hint = { [weak self] in self?.dictationStrip.note($0) }   // #2417: by the bar, not up top
        }
    }
    /// The keyboard's strip, over the whole bar while dictating, its keys too (the mic's tap is
    /// the strip's Done): room for the words heard (#2412).
    private(set) lazy var dictationStrip: DictationStrip = {
        let strip = DictationStrip(done: { [weak self] in self?.dictation?.done() },
                                   cancel: { [weak self] in self?.dictation?.cancel() })
        strip.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(strip)
        if let bar = shortcutBar {
            NSLayoutConstraint.activate([
                strip.topAnchor.constraint(equalTo: bar.topAnchor), strip.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
                strip.leadingAnchor.constraint(equalTo: bar.leadingAnchor), strip.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            ])
        }
        return strip
    }()
    /// This dictation's last send, for the next phrase's spacing.
    private var lastDictated = ""
    /// #3332: voice mode's card, while it is open.
    private(set) var voiceCard: VoiceCard?
    private var voiceSub: AnyCancellable?
    private var voiceLoweredKeyboard = false
    /// #3367: how much that keyboard covered, the last size of the view, and a turn under way.
    private var voiceKeysCover: CGFloat = 0, voiceFitSize = CGSize.zero, turning = false
    /// Shows the Copy menu at a point in `tv`. Tests swap it to see when it would show.
    lazy var presentMenu: (CGPoint) -> Void = { [weak self] p in
        self?.editMenu?.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: p))
    }
    private var stateSub: AnyCancellable?

    /// The Mac's "Prosper" dark palette (#1754). The phone terminal is always dark.
    /// sRGB: SwiftTerm.Color has no colour space, so no Display P3. 8-bit widened to 16-bit (x257).
    static let ansiHex: [UInt32] = [
        0x000000, 0xff453a, 0x32d74b, 0xffd60a, 0x0a84ff, 0xff4fd8, 0x40d8ff, 0xe6e6e6,
        0x767676, 0xff6961, 0x5af78e, 0xfff066, 0x5ca8ff, 0xff77ff, 0x70f0ff, 0xffffff,
    ]
    static let ansiPalette: [SwiftTerm.Color] = ansiHex
        .map { SwiftTerm.Color(red: UInt16($0 >> 16 & 255) * 257, green: UInt16($0 >> 8 & 255) * 257, blue: UInt16($0 & 255) * 257) }

    init(conn: SessionConnection, handle: TermHandle) {
        self.conn = conn
        self.handle = handle
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let tv = DchTerminalView(frame: .zero, font: TerminalFont.mono(size: TerminalPrefs.fontSize))
        _ = DchTerminalView.routeReplace   // dictation/predictive replace goes the paste way (#281)
        self.tv = tv
        tv.terminalDelegate = self
        tv.restyled = { [weak self] in self?.shortcutBar?.reload(); self?.voiceCard?.restyle() }   // its caps and backdrop (#642)
        tv.rowsChanged = { [weak self] in self?.fitBar() }   // Hide Toolbar on the Numpad (#692)
        tv.backgroundColor = .black
        tv.nativeBackgroundColor = .black
        tv.nativeForegroundColor = .white
        tv.installColors(TerminalHostVC.ansiPalette)   // the Mac's Prosper palette (#1754)
        tv.contentInsetAdjustmentBehavior = .never
        // Default .scaleToFill stretches the cached layer on bounds change instead
        // of redrawing — that's the "frozen old frame" after a keyboard resize.
        // .redraw forces drawRect on every size change.
        tv.contentMode = .redraw
        tv.allowMouseReporting = true     // lets wheel events reach mouse-mode apps
        // We drive scrolling ourselves (SwiftTerm's iOS UIScrollView scrollback is
        // unreliable: it slams to the bottom on every redraw). Kill native pan-scroll.
        tv.isScrollEnabled = false
        // SwiftTerm installs its own TerminalAccessory as inputAccessoryView; drop it —
        // we render our own shortcut bar in the VC hierarchy instead.
        tv.inputAccessoryView = nil
        // iPhone: our compact keyboard instead of the system one (see TerminalKeyboard).
        tv.refreshInputView()
        // #3316: the keyboard put away takes the small camera on it along.
        tv.resigned = { [weak self] in
            self?.voiceLoweredKeyboard = false   // #3367: raised over the card and put away again: not the card's to bring back
            if self?.camera?.size == .small { self?.closeCamera(raise: false) }
        }
        tv.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(tv)

        // DECOUPLED keyboard avoidance: the terminal keeps its height at all times
        // so the grid NEVER resizes on keyboard show/hide. Resizing the grid
        // forced the remote TUI to reflow, and Claude Code defers its repaint to its
        // own render tick (~1s) — leaving the freed rows blank after the keyboard
        // hides. With a fixed grid there is no reflow and no repaint gap.
        // Instead, on show we translate the terminal UP (see kbChange) so the cursor/
        // input row stays visible above the keyboard; the top rows clip off-screen.
        // The shortcut bar lives in our own hierarchy (not inputAccessoryView — the
        // keyboard's remote input window swallowed its touches) and always visible:
        // it rests on the safe-area bottom and rides the keyboard top via kbConstraint.
        // The terminal ends at the bar's RESTING top — tied to the bar's height, not its
        // position — so at rest the bar covers nothing, and with the keyboard up it
        // overlays the rows the keyboard covers anyway. The grid changes only when the
        // bar's row count does (rotation, key-set edit), never with the keyboard.
        view.clipsToBounds = true   // clip the translated-up terminal at the view top
        let bar = ShortcutBar()
        bar.onKey = { [weak self] key in self?.handleKey(key) }
        bar.translatesAutoresizingMaskIntoConstraints = false
        // #2434: a panel (`cover`) ends at the bar's top, and its card's height (its rows) holds
        // at the same default priority as the bar's: a long list squeezed the bar's rows. Its
        // height is its row count alone.
        bar.setContentCompressionResistancePriority(.required, for: .vertical)
        // #3332: nor may the large texts of the voice card stretch it: the terminal ends at its height.
        bar.setContentHuggingPriority(.required, for: .vertical)
        view.addSubview(bar)
        shortcutBar = bar

        kbConstraint = bar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)
        NSLayoutConstraint.activate([
            tv.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            tv.leftAnchor.constraint(equalTo: view.leftAnchor),
            tv.rightAnchor.constraint(equalTo: view.rightAnchor),
            // tv.bottom sits one bar-height above the safe bottom: fixed across the keyboard.
            tv.bottomAnchor.anchorWithOffset(to: view.safeAreaLayoutGuide.bottomAnchor)
                .constraint(equalTo: bar.heightAnchor),
            bar.leftAnchor.constraint(equalTo: view.leftAnchor),
            bar.rightAnchor.constraint(equalTo: view.rightAnchor),
            kbConstraint,   // bar height comes from its intrinsic size (row count)
        ])
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(kbChange(_:)),
                       name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        nc.addObserver(self, selector: #selector(kbHide(_:)),
                       name: UIResponder.keyboardWillHideNotification, object: nil)
        // A clean repaint on foreground (the system usually does this, but the
        // forced path guarantees no stale pixels survive a background round-trip).
        nc.addObserver(self, selector: #selector(onForeground),
                       name: UIApplication.didBecomeActiveNotification, object: nil)
        // A hardware keyboard takes the compact keyboard away; unplugging brings it back.
        nc.addObserver(self, selector: #selector(hardwareKeyboardChanged),
                       name: .GCKeyboardDidConnect, object: nil)
        nc.addObserver(self, selector: #selector(hardwareKeyboardChanged),
                       name: .GCKeyboardDidDisconnect, object: nil)

        disableSelectionGestures()
        addSelectionGesture()
        addTapGesture()
        addLongPressGesture()
        addScrollThumb()
        // #2081: a swipe in from the right edge opens the drawer. No delegate: the terminal's
        // recognizers already run alongside any other, and the back swipe is the left edge.
        let edge = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(onEdgeSwipe(_:)))
        edge.edges = .right
        view.addGestureRecognizer(edge)

        conn.onScreen = { [weak self] screen in
            MainActor.assumeIsolated { self?.applyScreen(screen) }
        }
        conn.onBytes = { [weak self] slice in
            MainActor.assumeIsolated { self?.feed(slice) }
            if !slice.isEmpty { MainActor.assumeIsolated { self?.fedHostBytes = true } }
            // Dynamic re-lift: as output streams and the caret moves down, keep the
            // bottom row above the keyboard. rangeChanged doesn't fire reliably on
            // stream (verified in the spike) — the feed path is the dependable hook.
            MainActor.assumeIsolated { self?.relift() }
        }
        tv.onResize = { [weak self] cols, rows in
            MainActor.assumeIsolated {
                self?.clearSelection()   // a reflow moves the text under it
                self?.drawnWidths.insert(cols)
                self?.conn.resize(cols: cols, rows: rows)
            }
        }
        tv.laidOut = { [weak self] in   // #2830: the offset moved, the first whole row may have too
            guard let self, !self.kbAnimating else { return }
            self.clipPartialRow()
            if let n = self.tv.emptyRows(), n != self.emptyRows { self.relift() }   // #3510: back from reading further up
        }
        tv.onSelectionEnded = { [weak self] in self?.selection = nil }
        tv.onCopy = { [weak self] in
            guard let self, self.selection != nil else { return false }
            self.copySelection()
            return true
        }
        tv.onPaste = { [weak self] s in self?.sendText(s) }
        tv.pasteBracketed = { [weak self] in self?.pasteBracketed ?? true }
        tv.collect = { [weak self] body in
            guard let self else { body(); return [] }
            return self.collect(body)
        }
        tv.sendWhole = { [weak self] in if !$0.isEmpty { self?.conn.send(ArraySlice($0)) } }
        stateSub = conn.$state.sink { [weak self] in self?.applyInputState($0) }
        #if !targetEnvironment(macCatalyst)
        if #available(iOS 26, *), let store = Dictation.Store.shared() {
            let d = DictationClient(store: store)
            // No hop: the mic is here. Started in place, no sheet; `dictate` takes it up. Its
            // pings stay Darwin's: the service hears the app's own (checked in-process).
            d.open = { url, done in
                guard let id = Dictation.id(from: url) else { return done(false) }
                DictationService.shared.start(id)
                done(true)
            }
            dictation = d
        }
        #endif
        startVoice()
        // Leaving for another app ends dictation as leaving the screen does (`disappear`).
        nc.addObserver(self, selector: #selector(onBackground),
                       name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    @objc private func onBackground() {
        dictation?.disappear()
        handle.voice?.background()
        conn.background(grace: UpdateMode.effective.detachGrace)   // #771: battery
    }

    /// OQ-13 (a): a `.failed` session takes no input until retried — the keyboard is
    /// not silently eating keys. `send` dropping while failed stays as the backstop.
    static func acceptsInput(_ state: ConnectionState) -> Bool {
        if case .failed = state { return false }
        return true
    }

    /// Dim the terminal and its bar and drop the keyboard while input is refused;
    /// retry restores them (the keyboard stays down until the user raises it).
    func applyInputState(_ state: ConnectionState) {
        let on = Self.acceptsInput(state)
        tv.inputLocked = !on
        if let voice = handle.voice, voice.connected != on { voice.connected = on }   // #3332
        if !on, tv.isFirstResponder { _ = tv.resignFirstResponder() }
        if !on || state == .ended { closeCamera(raise: false) }   // #3316: nothing takes its photo
        tv.alpha = on ? 1 : 0.4
        shortcutBar?.alpha = on ? 1 : 0.4
        shortcutBar?.isUserInteractionEnabled = on
        shortcutBar?.capsEnabled = on
        if on { tv.accessibilityTraits.remove(.notEnabled) }
        else { tv.accessibilityTraits.insert(.notEnabled) }
    }

    /// Whether the terminal would take the keyboard now.
    var keyboardInputEnabled: Bool { tv.canBecomeFirstResponder }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        startIfNeeded()
    }

    /// Attach once, at the grid size the view settled on.
    func startIfNeeded() {
        guard !started else { return }
        started = true
        let size = terminalSize
        conn.start(cols: size.cols, rows: size.rows)
    }

    /// The grid the view currently presents — what the pty must be told to match.
    var terminalSize: (cols: Int, rows: Int) {
        let t = tv.getTerminal()
        return (t.cols, t.rows)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        closeCamera(raise: false)
        _ = tv.resignFirstResponder()
        dictation?.disappear()   // ✕, as the keyboard's: what's finished goes in, the strip clears
        voiceLoweredKeyboard = false   // the card brings no keyboard back to a screen that goes
        handle.voice?.close()
    }

    /// #3332: voice mode's card comes and goes with it; a recording ends whatever else uses the mic or its place.
    private func startVoice() {
        guard let voice = handle.voice else { return }
        voice.onStart = { [weak self] in
            guard let self else { return }
            if let d = self.dictation, d.strip != .idle { d.cancel() }
            if self.dictationStrip.noting { self.dictationStrip.show(.idle) }
            self.closeCamera()
            self.cover(nil)
        }
        voice.onReason = { [weak self] in self?.showToast($0) }
        voiceSub = voice.$open.removeDuplicates().sink { [weak self, weak voice] on in
            MainActor.assumeIsolated { self?.showVoice(on ? voice : nil) }
        }
    }

    /// On the key bar and over the terminal's bottom rows: the grid stays. With the numpad in the bar's place it
    /// lies on the keys.
    private func showVoice(_ voice: VoiceMode?) {
        let had = voiceCard != nil
        voiceCard?.removeFromSuperview()
        voiceCard = nil
        guard let voice, let bar = shortcutBar else {
            if voiceLoweredKeyboard {
                voiceLoweredKeyboard = false
                _ = tv.becomeFirstResponder()
            }
            if had { animateKeyboard(nil, offset: lift()) }   // after the keys: theirs counts
            return
        }
        lowerKeysForVoice()
        let card = VoiceCard(voice: voice) { [weak voice] in voice?.close() }
        card.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)
        let top = card.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor)
        top.priority = .required - 1   // with no room even for its mic it reaches higher; the bar keeps its height
        NSLayoutConstraint.activate([
            top,
            card.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            card.bottomAnchor.constraint(equalTo: bar.topAnchor),
        ])
        if let thumb = scrollThumb {   // what can be seen ends at the card
            let end = thumb.bottomAnchor.constraint(equalTo: card.topAnchor)
            end.priority = .required - 1   // over the bar's
            end.isActive = true
        }
        view.layoutIfNeeded()   // #3499: in its place at once, with its height: only the terminal slides
        voiceCard = card
        animateKeyboard(nil, offset: lift())
    }

    /// Too little room over the keys (landscape): they go for the card's time, as for a panel.
    private func lowerKeysForVoice() {
        guard tv.isFirstResponder, clipsRoom() < Self.voiceMinRoom else { return }
        voiceKeysCover = kbOverlap   // first: they take it along
        voiceLoweredKeyboard = tv.resignFirstResponder()
    }

    /// #3367: the phone was turned with the card open: the keys it lowered are back where both have room, and go again
    /// where they don't. Not under anything that lies over the terminal.
    private func fitVoice() {
        guard voiceCard != nil, !turning, panel == nil, !handle.drawerShown, presentedViewController == nil else { return }
        lowerKeysForVoice()
        if voiceLoweredKeyboard, clipsRoom() - voiceKeysCover >= Self.voiceMinRoom { voiceLoweredKeyboard = !tv.becomeFirstResponder() }
    }

    /// The terminal's current input view: the compact keyboard on iPhone, nil where the
    /// system keyboard is used (iPad, Mac, hardware keyboard).
    var keyboardInputView: UIView? { tv.inputView }

    @objc func onEdgeSwipe(_ g: UIScreenEdgePanGestureRecognizer) {
        if g.state == .began { handle.openDrawer() }
    }

    @objc private func hardwareKeyboardChanged() {
        if camera?.size == .small, !TerminalKeyboard.appliesHere { closeCamera() }   // #3316: the keys under it go
        tv.refreshInputView()
    }

    /// Full dismiss (drops keyboard AND SwiftTerm's floating accessory) or raise.
    /// `resignFirstResponder` is the only thing that removes the accessory bar.
    func toggleKeyboard() {
        if tv.isFirstResponder { _ = tv.resignFirstResponder() }
        else { _ = tv.becomeFirstResponder() }
    }

    /// Rebuild the shortcut bar after the editor changed the key set, and pick up a
    /// new text size. A font change reflows the grid (SwiftTerm recomputes cols/rows
    /// in layoutSubviews → onResize → pty resize), then we repaint from scratch. So can
    /// the key set: gaining or losing the bar's second row moves the terminal's bottom.
    func reloadShortcuts() {
        let before = terminalSize
        shortcutBar?.reload()
        let size = TerminalPrefs.fontSize
        let fontChanged = tv.font.pointSize != size
        if fontChanged {
            tv.font = TerminalFont.mono(size: size)
            tv.setNeedsLayout()
        }
        view.layoutIfNeeded()            // settle the new grid before we state its size
        // A new cell size or a new bar height is a new grid — same rules as rotation.
        if fontChanged || terminalSize != before { repairAfterSizeChange() }
    }

    /// Force a full repaint — the button form of "resize the window to fix it".
    ///
    /// Local half: mark every row dirty and run a display pass, so nothing that was
    /// already received stays unpainted.
    ///
    /// Remote half (`conn.resync()`): what actually fixes missing glyphs. The remote
    /// program's idea of the screen and ours have diverged — it thinks it already
    /// drew those cells, so it will never send them again. The server jiggles the pty
    /// size (which Node/Ink apps treat as a real resize and re-render on) and then
    /// hands us dch's own VT mirror, which is authoritative even when the program
    /// repaints nothing at all. `applyScreen` paints it.
    ///
    /// `mirror: false` keeps the jiggle and drops the mirror — for repairs that follow
    /// a GRID CHANGE, where dch's copy was captured at the old width. See
    /// `repairAfterSizeChange`.
    func forceRedraw(mirror: Bool = true) {
        let t = tv.getTerminal()
        t.refresh(startRow: 0, endRow: max(0, t.rows - 1))
        tv.feed(byteArray: [])   // queuePendingDisplay() is internal; feed is the public door
        if mirror { conn.resync() } else { conn.redraw() }
    }

    /// Repair after the grid itself changed size (rotation).
    ///
    /// Two departures from the plain repair, both learned from landscape coming back
    /// with the right half black:
    ///
    /// State the measured grid outright instead of trusting the layout pass to have
    /// reported it. `onResize` fires from `layoutSubviews` only when SwiftTerm's cols/rows
    /// actually changed; anything that swallows that one callback leaves the pty at the
    /// portrait width, and the remote program keeps wrapping to a width we don't have.
    /// Re-stating a size we already sent costs one frame and is a no-op at the pty.
    ///
    /// And skip dch's mirror. It is a snapshot of the screen at the OLD geometry: the
    /// remote reflows on the SIGWINCH the resize just caused, but it only re-emits cells
    /// it thinks changed — so painting the old-width mirror on top of the reflowed screen
    /// re-narrows it permanently. The pty jiggle still forces Ink/Claude to re-render,
    /// which is the half that matters after a resize, and a program that ignores WINCH
    /// wrote nothing new for the mirror to hold anyway.
    func repairAfterSizeChange() {
        // Settle the layout before measuring. A rotation coordinator's completion can run
        // before the new bounds have reached the terminal view, and measuring there would
        // re-state the size we already had.
        view.layoutIfNeeded()
        let grid = terminalSize
        conn.resize(cols: grid.cols, rows: grid.rows)
        forceRedraw(mirror: false)
    }

    /// Paint dch's rendered screen over ours — see `TerminalMath.snapshotPaint` for
    /// the byte sequence and how the caret is placed.
    private func applyScreen(_ screen: ArraySlice<UInt8>) {
        guard !screen.isEmpty else { return }
        let out = TerminalMath.snapshotPaint(screen)
        clearSelection()   // the whole screen is repainted under it
        tv.feed(byteArray: out[...])
        // The mirror IS the live screen, so show the live screen: painting it while
        // the user is scrolled back leaves the caret and the input row above the
        // viewport, looking like input landing outside the terminal.
        if tv.canScroll { tv.scroll(toPosition: 1) }
        relift()
    }

    /// Rotation changes the grid: the remote program reflows to the new size but
    /// repaints only what it thinks changed, so the screen can come back partly
    /// blank. Resync from dch's mirror once the new size settles. (The keyboard glue
    /// refits in `viewDidLayoutSubviews`: the bounds settle after this completion.)
    override func viewWillTransition(to size: CGSize,
                                     with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        turning = true
        let queued = coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self else { return }
            self.turning = false
            // Repair first: its layout pass also settles a bar that gained or lost a
            // row at the new width, and the lift must be measured on that final grid.
            self.repairAfterSizeChange()
            self.relift()
            // A system keyboard's frame for the turn can come out short by the new bottom
            // inset, and only the keyboard's next placement posts the right one (#607 QA).
            // Place it afresh once the turn is over (UIKit drops a reload mid-turn).
            DispatchQueue.main.async { [weak self] in
                self?.replaceKeyboard()
                self?.fitVoice()
            }
        }
        if !queued { turning = false }   // its completion never comes
    }

    /// A shortcut-bar key was tapped.
    private func handleKey(_ key: ShortcutKey) {
        // The compact keyboard's word ends here: an arrow or tab moved on from it.
        (keyboardInputView as? TerminalKeyboard)?.resetWord()
        // #3316: the small camera leaves the bar as it is: its key closes it, and so does one that opens something else.
        if key.id == Shortcuts.camera.id { return camera == nil ? capturePhoto() : closeCamera() }
        if key.kind == .insertText || [Shortcuts.clipboard, Shortcuts.snippets, Shortcuts.quicklinks, Shortcuts.menu].contains(where: { $0.id == key.id }) { closeCamera() }
        if key.id == Shortcuts.clipboard.id { return showClips(clipsPanel == nil) }
        if key.id == Shortcuts.snippets.id { return showSnippets(snippetsPanel == nil) }
        if key.id == Shortcuts.quicklinks.id { return showQuicklinks(quicklinksPanel == nil) }
        if key.id == Shortcuts.dictate.id { return dictate() }
        if key.id == Shortcuts.menu.id { return showMenu(menuPanel == nil) }
        if ["copyLine", "cutLine"].contains(key.id) { copyCaretLine(cut: key.id == "cutLine") }   // cut's bytes then delete it
        if key.kind == .bytes, key.bytes.isEmpty { return }
        switch key.kind {
        case .ctrl, .alt, .shift:
            modifiers[key.kind, default: ShiftState()].tap(at: CACurrentMediaTime())
            shortcutBar?.modes = modifiers.mapValues(\.mode)
            // ctrl and alt pair with a TYPED letter, so arming one with the keyboard down
            // leads nowhere — raise it. shift doesn't: the keyboard has its own, so the
            // bar's is for bar keys, and raising the keyboard would cover the output.
            // Every other key acts on its own: the bar is always visible, and only the
            // nav-bar button or a terminal tap moves the keyboard.
            // A once tap waits out the double-tap window first: the bar rides the rising
            // keyboard, so a second tap would land on its bottom row and type a chord
            // instead of locking (QA #277). The re-check drops a raise the user undid.
            guard key.kind != .shift, let mode = modifiers[key.kind]?.mode, mode != .off,
                  !tv.isFirstResponder else { return }
            if mode == .locked { _ = tv.becomeFirstResponder(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + ShiftState.doubleTapWindow) { [weak self] in
                guard let self, self.modifiers[key.kind]?.mode != .off,
                      !self.tv.isFirstResponder else { return }
                _ = self.tv.becomeFirstResponder()
            }
        case .pasteText, .pasteImage:
            paste()
        case .insertText:
            let accepts = conn.$state.map(Self.acceptsInput).eraseToAnyPublisher()
            let vc = InsertTextVC(accepts: accepts, onRetry: { [weak self] in self?.conn.retry() }) {
                [weak self] text, send in self?.sendText(text, thenEnter: send)
            }
            present(UINavigationController(rootViewController: vc), animated: true)
        case .bytes:
            sendModified(key.bytes, fromBar: true)
        case .redraw:
            forceRedraw()
        }
    }

    /// The clipboard history's panel over the terminal, read afresh; or the terminal back (#603).
    /// A clip copied elsewhere is kept first under Save Copies Automatically (#601), as the
    /// keyboard keeps it as it appears.
    func showClips(_ on: Bool) {
        guard on, let history, shortcutBar != nil else { return cover(nil) }
        if KeyboardSettings.current().saveCopies { history.save(pasteboard); ClipboardSync.kick() }   // #621
        let clips = ClipboardPanel(history: history, pasteboard: pasteboard)
        clips.onPick = { [weak self] in self?.pick($0) }
        cover(clips)
    }

    /// The snippets' panel over the terminal, read afresh; or the terminal back (#609).
    func showSnippets(_ on: Bool) {
        let list = on ? snippets.map(SnippetPanel.init) : nil
        list?.onPick = { [weak self] in self?.send($0) }
        cover(list)
    }

    /// The quicklinks' panel over the terminal, read afresh; or the terminal back (#613). The
    /// terminal has no selection to fill a `{query}`, so those are off.
    func showQuicklinks(_ on: Bool) {
        let list = on ? quicklinks.map { QuicklinkPanel(store: $0, hasQuery: false) } : nil
        list?.onPick = { [weak self] link, _ in self?.send(link) }
        cover(list)
    }

    /// The system keyboard toggle's menu over the terminal, or the terminal back (#691): its items
    /// (`ToggleMenu.items`), Prosper's keys' own while they're up, Next Keyboard there with more
    /// than one system keyboard: the system's in their place till the keyboard next goes down,
    /// or till Next Keyboard, which the system's always has, puts them back.
    func showMenu(_ on: Bool) {
        let kb = tv.isFirstResponder ? keyboardInputView as? TerminalKeyboard : nil
        let system = tv.isFirstResponder && tv.systemKeys
        let next = system || kb != nil && Self.systemKeyboards() > 1
        cover(on ? ToggleMenu(items: ToggleMenu.items(
            keyboard: kb, close: { [weak self] in self?.cover(nil) },
            clipboard: history.map { _ in { [weak self] in self?.showClips(true) } },
            snippets: snippets.map { _ in { [weak self] in self?.showSnippets(true) } },
            quicklinks: quicklinks.map { _ in { [weak self] in self?.showQuicklinks(true) } },
            dictate: dictation.map { _ in { [weak self] in self?.dictate() } },
            // #2439: where the bar offers the camera key (not on the Mac).
            camera: Shortcuts.terminalActions.contains { $0.id == Shortcuts.camera.id } ? { [weak self] in self?.capturePhoto() } : nil,
            appearance: kb.map { _ in { [weak self] in self?.showAppearance(true) } },
            nextKeyboard: next ? { [weak self] in self?.tv.systemKeys = !system; self?.tv.refreshInputView() } : nil),
            // Hide Keyboard with it up (#734): the terminal back, then down as `toggleKeyboard`'s.
            hideKeyboard: tv.isFirstResponder ? { [weak self] in self?.cover(nil); _ = self?.tv.resignFirstResponder() } : nil) : nil)
    }

    /// The menu's Appearance over the terminal (#691), as the keyboard's (`SuggestionBar.showAppearance`):
    /// a pick stored for both keyboards, the keys and the bar restyled, the panel drawn again.
    func showAppearance(_ on: Bool) {
        guard on, let kb = keyboardInputView as? TerminalKeyboard else { return cover(nil) }
        let look = AppearancePanel(settings: kb.settings, enabled: true)
        look.onPick = { [weak self, weak kb] new in
            guard let kb, let store = KeyboardSettings.store() else { return }
            new.store(over: kb.settings, in: store)
            kb.settings = new
            self?.showAppearance(true)
        }
        look.keep(appearancePanel)
        cover(look)
    }

    /// `new` over the terminal down to the bar, in the open panel's place, or the terminal back.
    /// With under two rows of room (landscape with the keyboard up, #603 QA: 39 pt) the keyboard
    /// goes for the panel's time, and comes back at its close, however it closes.
    private func cover(_ new: KeysPanel?) {
        panel?.removeFromSuperview()
        panel = nil
        if new == nil, panelLoweredKeyboard {
            panelLoweredKeyboard = false
            _ = tv.becomeFirstResponder()
        }
        guard let new, let bar = shortcutBar else { return }
        handle.voice?.stopListening()   // #3332: never the mic on under a panel
        if tv.isFirstResponder, clipsRoom() < Self.clipsMinRoom { panelLoweredKeyboard = tv.resignFirstResponder() }
        new.onClose = { [weak self] in self?.cover(nil) }
        new.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(new)
        // Filter mode (#665) covers the bar too, and the keyboard goes for its time (a close
        // brings it back as above, Done at once): no key reaches the terminal mid-filter.
        let overList = new.bottomAnchor.constraint(equalTo: bar.topAnchor)   // rides the keyboard with the bar
        let overBar = new.bottomAnchor.constraint(equalTo: bar.bottomAnchor)
        // #972: filter mode two rows tall above the keys, as the extension's, not the screen's height.
        let full = new.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor)
        let twoRows = new.heightAnchor.constraint(equalToConstant: PanelFilter.twoRowsHeight)
        twoRows.priority = .required - 1   // over the list's hug; less room (landscape): the safe area's top wins
        let filtering = [overBar, twoRows, new.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor)]
        var lowered = false
        new.overBar = { [weak self] on in
            guard let self else { return }
            NSLayoutConstraint.deactivate(on ? [overList, full] : filtering)
            NSLayoutConstraint.activate(on ? filtering : [overList, full])
            if on, self.tv.isFirstResponder {
                lowered = self.tv.resignFirstResponder()
                self.panelLoweredKeyboard = self.panelLoweredKeyboard || lowered
            } else if !on, lowered {
                lowered = false
                self.panelLoweredKeyboard = false
                _ = self.tv.becomeFirstResponder()
            }
            self.view.layoutIfNeeded()
        }
        NSLayoutConstraint.activate([
            full,
            new.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            new.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            overList,
        ])
        panel = new
    }

    /// A snippet pick (#609): resolved as the keyboard's (`SnippetStore.resolve`), out as one
    /// paste (`sendText`, never a return), then ← (the bar's) back to its `{cursor}`.
    private func send(_ snippet: SnippetStore.Entry) {
        showSnippets(false)
        guard let out = snippets?.resolve(snippet, pasteboard: pasteboard, history: history) else { return }
        sendText(out.text)
        if out.back > 0 { conn.send(ArraySlice(Array(repeating: [0x1b, 0x5b, 0x44] as [UInt8], count: out.back).joined())) }
    }

    /// A quicklink pick (#613): its URL as one paste (`sendText`), never a return.
    private func send(_ link: QuicklinkStore.Entry) {
        showQuicklinks(false)
        guard !QuicklinkStore.takesQuery(link.url) else { return }
        sendText(link.url)
        quicklinks?.used(link.name)
    }

    /// The mic key (#604): the keyboard's (`DictationClient.tap`), on the app's own mic. A
    /// fresh start never takes up another's request (a keyboard's, mid-hop); `appear` arms the
    /// client's pings and poll. Cold, its hop is the in-place start (`open`), so it's taken up
    /// at once, as the keyboard's coming back.
    func dictate() {
        guard let d = dictation else { return }
        handle.voice?.close()   // #3332: never two on one mic
        if d.strip == .idle {
            d.store.request = nil
            d.appear()
        }
        d.tap()
        if d.hopping { d.appear() }
    }

    /// Finished phrases to the pty, one paste each (`sendText`), spaced as the keyboard's
    /// (`Dictation.spaced`) from this dictation's last. Never a newline, never a return:
    /// dictation must never run a command.
    /// ponytail: the first phrase isn't spaced from what's before the caret; read the
    /// screen if that bites.
    private func dictated(_ text: String) {
        let phrase = Dictation.spaced(text.split(whereSeparator: \.isNewline).joined(separator: " "), after: lastDictated)
        guard !phrase.isEmpty else { return }
        lastDictated = phrase
        sendText(phrase)
    }

    /// A history pick, as the keyboard's (`SuggestionBar.pick`): on the pasteboard, and text
    /// sent as the paste key sends it. The pty takes no image, so a note says to paste it.
    private func pick(_ clip: ClipboardHistory.Clip) {
        showClips(false)
        guard history?.copy(clip, to: pasteboard) == true else { return }
        if let text = clip.text { sendText(text) } else { showToast("Copied — paste it") }
    }

    /// The caret's line off the screen, soft wraps joined, blanks trimmed both ends (Claude
    /// Code indents its continuation rows): on the pasteboard and in the history, as the
    /// keyboard's copy line (`SuggestionBar.keep`), with a note as the long press's. An empty
    /// line leaves the clip be. Claude Code hard-wraps its input, so there it is the caret's
    /// visual row only: what cut line and delete all delete (its ^U), so a cut's clip is what
    /// went. #976: the shell's prompts stay out (`TerminalMath.promptCommand`, `shellPrompt`).
    func copyCaretLine(cut: Bool = false) {
        let term = tv.getTerminal()
        let text = shellLine(cell(at: CGPoint(x: 0, y: tv.caretFrame.midY), term).line + term.buffer.totalLinesTrimmed)
        guard !text.isEmpty else { return }
        pasteboard.string = text
        history?.record(text, from: pasteboard)
        ClipboardSync.kick()   // #621
        showToast((cut ? "Cut line\n" : "Copied line\n") + (text.count > 60 ? String(text.prefix(60)) + "…" : text), lines: 2)
    }

    /// The shell line through scroll-invariant row `row`: its soft wraps joined, its prompts out.
    private func shellLine(_ row: Int, prompt: String? = nil) -> String {
        let term = tv.getTerminal()
        var i = row
        while term.getScrollInvariantLine(row: i)?.isWrapped == true { i -= 1 }
        let start = i
        var text = ""
        repeat {
            text += term.getScrollInvariantLine(row: i).map(Self.rowText) ?? ""
            i += 1
        } while term.getScrollInvariantLine(row: i)?.isWrapped == true
        // #976: zsh shows no right prompt on a wrapped line, so only a lone row can carry one.
        let edge = i - start == 1 && (term.getScrollInvariantLine(row: start)?.getTrimmedLength() ?? 0) >= term.cols - 1
        return TerminalMath.promptCommand(text, prompt: prompt ?? shellPrompt, atEdge: edge)
    }

    /// #976: the shell's left prompt, as the text left of the caret when a typed key first goes
    /// out on a row with nothing right of the caret but blanks or a right prompt, ending in a
    /// blank as zsh's `% ` and bash's `$ ` do. Copy line takes it off a row that starts with it.
    private(set) var shellPrompt: String?
    /// #1059: the last few prompts learned, newest last (zsh's "% " before Claude Code's "> ").
    private(set) var shellPrompts: [String] = []
    private weak var promptRow: BufferLine?
    private func notePrompt() {
        let term = tv.getTerminal()
        guard !term.isCurrentBufferAlternate,
              let l = term.getScrollInvariantLine(row: cell(at: CGPoint(x: 0, y: tv.caretFrame.midY), term).line + term.buffer.totalLinesTrimmed),
              l !== promptRow else { return }
        promptRow = l
        let x = term.buffer.x
        let left = l.translateToString(endCol: x, skipNullCellsFollowingWide: true).replacingOccurrences(of: "\0", with: " ")
        let right = l.translateToString(trimRight: true, startCol: x, skipNullCellsFollowingWide: true).replacingOccurrences(of: "\0", with: " ")
        guard left.last == " ", !left.allSatisfy(\.isWhitespace),
              TerminalMath.promptCommand("." + right, prompt: nil, atEdge: l.getTrimmedLength() >= term.cols - 1) == "." else { return }
        shellPrompt = left
        shellPrompts = Array((shellPrompts.filter { $0 != left } + [left]).suffix(4))
    }

    private var fedHostBytes = false

    /// Text reaches the pty as ONE bracketed paste, exactly what `dch --send` does on
    /// the Mac: readline, Claude Code and vim insert it verbatim instead of running
    /// each line at its newline. Wrapped only when the host turned 2004 on (SwiftTerm's
    /// `bracketedPasteMode`); dch re-arms it on every attach (master.c:2017), so it is
    /// not stale after a reconnect; before a fresh view has fed any host byte the re-arm
    /// can't have landed yet, so it is wrapped regardless. Sanitized either way.
    private func sendText(_ s: String, thenEnter: Bool = false) {
        tv.flushHeld()
        (keyboardInputView as? TerminalKeyboard)?.resetWord()   // a paste ends the typed word
        conn.send(ArraySlice(TerminalMath.pasteBytes(s, thenEnter: thenEnter, bracketed: pasteBracketed)))
    }
    private var pasteBracketed: Bool { fedHostBytes ? tv.getTerminal().bracketedPasteMode : true }

    /// #1521: the one Paste key. Text wins when the clipboard has both (a web page's copy): the
    /// as a Mac terminal's ⌘V does. Asked of the types first, so an empty clipboard reads
    /// nothing and raises no paste prompt.
    static func pasteChoice(hasStrings: Bool, hasImages: Bool) -> ShortcutKey.Kind? {
        hasStrings ? .pasteText : hasImages ? .pasteImage : nil
    }

    func paste() {
        switch Self.pasteChoice(hasStrings: pasteboard.hasStrings, hasImages: pasteboard.hasImages) {
        case .pasteText: if let s = pasteboard.string, !s.isEmpty { sendText(s) }
        case .pasteImage: pasteImage(then: [0x16])
        default: break
        }
    }

    /// Push the copied image to the remote machine's clipboard, then send the paste
    /// keystroke (ctrl-V) that makes the TUI read it. Claude Code's image paste looks
    /// at the clipboard of the machine it runs on, so the keystroke alone only ever
    /// worked when Universal Clipboard had carried the phone's image to the Mac.
    ///
    /// With nothing image-shaped on the pasteboard, still send the keystroke: the
    /// remote clipboard may well hold the image already.
    ///
    /// ponytail: sends the image at full size. Downscale if big screenshots ever feel
    /// slow over the tailnet.
    func pasteImage(then keystroke: [UInt8]) { pasteImage(copiedImagePNG, then: keystroke) }

    /// #2428: `image`'s bytes, read only once the host takes them, to the host's clipboard,
    /// then `keystroke`: the paste key's copied image or the camera's photo.
    func pasteImage(_ image: () -> Data?, then keystroke: [UInt8]) {
        // #779: a host without image paste gets neither the image nor a lone ctrl-V, which sends
        // a TUI to an empty clipboard; the pasteboard isn't even read.
        guard conn.pastesImages else { return conn.refuseImagePaste() }
        if let data = image() { conn.putClipboard(data) }
        conn.send(ArraySlice(keystroke))
    }

    /// The camera key (#2428): the camera in the size last used (#3316), Use Photo pasting its
    /// photo as the paste key pastes an image, X the terminal back as it was. A host without
    /// image paste says so before the camera opens (#779).
    func capturePhoto(access: CameraCapture.Access = CameraCapture.access,
                      ask: (@escaping (Bool) -> Void) -> Void = { AVCaptureDevice.requestAccess(for: .video, completionHandler: $0) }) {
        guard conn.pastesImages else { return conn.refuseImagePaste() }
        switch access {
        case .noCamera: return showToast("No camera on this device")
        case .denied: return showToast("Camera is off for Prosper\nTurn it on in Settings, Prosper")
        case .notAsked: return ask { on in DispatchQueue.main.async { [weak self] in self?.capturePhoto(access: on ? .ready : .denied) } }
        case .ready: break
        }
        // Not twice, nor over a sheet or for a screen or session gone while the system asked.
        guard camera == nil, view.window != nil, presentedViewController == nil, Self.acceptsInput(conn.state) else { return }
        cover(nil)   // brings back a keyboard the panel lowered
        handle.voice?.close()   // #3332: likewise, before the keyboard's state is kept
        let cam = CameraView(source: cameraSource(), shrinks: TerminalKeyboard.appliesHere)
        cam.onClose = { [weak self] in self?.closeCamera() }
        cam.onSize = { [weak self] size in
            CameraView.Size.last = size
            self?.showCamera(size)
        }
        cam.onUse = { [weak self] photo in
            self?.closeCamera()
            guard let data = CameraCapture.encode(photo) else { return }
            self?.pasteImage({ data }, then: [0x16])
        }
        camera = cam
        cameraKeys = (tv.isFirstResponder, tv.systemKeys)
        showCamera(cam.shrinks ? .last : .full)
        cam.start()
    }

    /// #3316: the camera in `size`, moved there running when it is open in the other one. Small, it
    /// lies on the compact keyboard, so the keyboard's height and turns are its own and the
    /// terminal's grid stays.
    private func showCamera(_ size: CameraView.Size) {
        guard let cam = camera else { return }
        let slides = !UIAccessibility.isReduceMotionEnabled
        if size == .full {
            let screen = CameraVC()
            cameraScreen = screen
            screen.view.frame = view.window?.bounds ?? view.bounds
            let from = cam.window.map { screen.view.convert(cam.convert(cam.bounds, to: $0), from: nil) }
            cam.size = .full   // first: the keyboard going no longer closes it
            cam.frame = slides ? from ?? screen.view.bounds : screen.view.bounds
            screen.view.addSubview(cam)
            present(screen, animated: slides && from == nil)
            // At once under a camera that grows from its place: the keys are over the app's window.
            if from == nil { _ = tv.resignFirstResponder() } else { UIView.performWithoutAnimation { _ = tv.resignFirstResponder() } }
            guard slides, from != nil else { return }
            cam.layoutIfNeeded()
            UIView.animate(withDuration: 0.3, delay: 0, options: .curveEaseInOut) {
                cam.frame = screen.view.bounds
                cam.layoutIfNeeded()
            }
        } else if let screen = cameraScreen {
            let land = { [weak self] in
                screen.dismiss(animated: false) {
                    guard let self, self.camera === cam else { return }
                    self.cameraScreen = nil
                    UIView.performWithoutAnimation { self.dockCamera(cam) }
                }
            }
            guard slides else { return land() }
            UIView.animate(withDuration: 0.3, delay: 0, options: .curveEaseInOut) {
                let all = screen.view.bounds
                let height = TerminalKeyboard.keysHeight(compact: self.traitCollection.verticalSizeClass == .compact,
                                                         size: KeyboardSettings.current().keySize) + TerminalKeyboard.bottomPadding
                cam.frame = CGRect(x: 0, y: all.maxY - height, width: all.width, height: height)
                cam.layoutIfNeeded()
            } completion: { [weak self] _ in
                if self?.camera === cam { land() }
            }
        } else {
            dockCamera(cam)
        }
    }

    /// The camera on the compact keyboard, raised with it if need be.
    private func dockCamera(_ cam: CameraView) {
        tv.systemKeys = false
        tv.refreshInputView()
        guard tv.becomeFirstResponder(), let keys = keyboardInputView as? TerminalKeyboard else { return showCamera(.full) }
        keys.showNumpad(false, animated: false)   // the bar back (#692)
        cam.size = .small
        cam.frame = keys.bounds
        keys.addSubview(cam)
    }

    /// #3316: the camera off and gone, whichever way it ends; the keyboard as it was before it,
    /// or down where `raise` is false.
    private func closeCamera(raise: Bool = true) {
        guard let cam = camera else { return }
        camera = nil
        cam.stop()
        let (up, system) = cameraKeys
        let back = { [weak self] in
            guard let self, raise, up else {
                if self?.tv.isFirstResponder == true { _ = self?.tv.resignFirstResponder() }
                // Not at once: the keys would show as they slide away.
                return DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { cam.removeFromSuperview() }
            }
            _ = self.tv.becomeFirstResponder()
            if system {
                self.tv.systemKeys = true
                self.tv.refreshInputView()
            }
            cam.removeFromSuperview()
        }
        guard let screen = cameraScreen else { return back() }
        cameraScreen = nil
        screen.dismiss(animated: !UIAccessibility.isReduceMotionEnabled, completion: back)
    }

    /// The copied image as PNG, whatever the pasteboard is holding it as. Photos hands
    /// over HEIC as often as PNG, and Claude Code reads the clipboard as PNG
    /// (`the clipboard as «class PNGf»`), so anything else is converted here rather
    /// than shipped in a form the far end can't use.
    func copiedImagePNG() -> Data? {
        let pb = pasteboard
        // `hasImages` answers from the type list alone — no paste prompt, and nothing
        // read — so a bar press with text on the clipboard stays silent.
        guard pb.hasImages else { return nil }
        if let png = pb.data(forPasteboardType: UTType.png.identifier), !png.isEmpty { return png }
        for id in pb.types where UTType(id)?.conforms(to: .image) == true {
            guard let data = pb.data(forPasteboardType: id), !data.isEmpty else { continue }
            if let png = UIImage(data: data)?.pngData() { return png }
        }
        return pb.image?.pngData()
    }

    /// Send a key with the bar's lit modifiers applied (`TerminalMath.modified`). A key
    /// that takes them spends every once modifier; locked ones stay. One that doesn't
    /// goes out as it is and leaves them all lit.
    private func sendModified(_ bytes: [UInt8], fromBar: Bool) {
        tv.flushHeld()
        var lit: TerminalMath.Modifiers = []
        for (kind, flag) in [(ShortcutKey.Kind.shift, TerminalMath.Modifiers.shift), (.alt, .alt), (.ctrl, .ctrl)]
        where (modifiers[kind]?.mode ?? .off) != .off { lit.insert(flag) }
        guard let out = TerminalMath.modified(bytes, by: lit, fromBar: fromBar) else {
            return conn.send(ArraySlice(bytes))
        }
        for kind in modifiers.keys { modifiers[kind]?.typedLetter() }
        // A letter that went out as ^C or alt+b was a command, not text: the compact
        // keyboard's word ends there.
        if !lit.isDisjoint(with: [.ctrl, .alt]) { (keyboardInputView as? TerminalKeyboard)?.resetWord() }
        shortcutBar?.modes = modifiers.mapValues(\.mode)
        conn.send(ArraySlice(out))
    }

    /// What `body` sends through the delegate, caught instead of sent: a scroll burst, a
    /// terminal edit (#1058). Nests.
    private func collect(_ body: () -> Void) -> [UInt8] {
        let outer = coalescing
        coalescing = []
        defer { coalescing = outer }
        body()
        return coalescing ?? []
    }

    // MARK: - Scroll by swipe → terminal input

    /// Strip ALL of SwiftTerm's built-in gestures (long-press selection, multi-tap
    /// word/line select, and its single tap). We install our own tap so we control
    /// caret-tap vs mouse-click routing, and our own double tap (`selectWord`).
    private func disableSelectionGestures() {
        for g in tv.gestureRecognizers ?? [] {
            if g is UILongPressGestureRecognizer || g is UITapGestureRecognizer {
                tv.removeGestureRecognizer(g)
            }
        }
    }

    /// Pan on the terminal text = copy mode (see `onSelectPan`). Scrolling moved to
    /// the edge thumb — one finger motion, one job.
    private func addSelectionGesture() {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(onSelectPan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        tv.addGestureRecognizer(pan)
        selectPan = pan
        let press = UILongPressGestureRecognizer(target: self, action: #selector(onHandlePress(_:)))
        press.minimumPressDuration = 0
        press.allowableMovement = .greatestFiniteMagnitude
        press.delegate = self
        tv.addGestureRecognizer(press)
        handlePress = press
    }

    @objc private func onHandlePress(_ g: UILongPressGestureRecognizer) { _ = dragHandle(g) }

    /// Big auto-hiding jog wheel on the right edge. Tap the screen to reveal it;
    /// hold it off center to scroll that way, faster the further you pull. Only the
    /// terminal view scrolls — no bytes reach the remote app except the scroll itself.
    private func addScrollThumb() {
        let thumb = ScrollThumb()
        thumb.translatesAutoresizingMaskIntoConstraints = false
        thumb.onJog = { [weak self] lines in self?.jogScroll(lines) }
        thumb.onJogEnd = { [weak self] in self?.jogScroll(0, endOfDrag: true) }
        view.addSubview(thumb)
        // Its drag lives on the terminal, gated to touches that come down on the strip, so
        // the strip never wins hit-testing: taps and double taps reach the last columns.
        thumb.pan.delegate = self
        tv.addGestureRecognizer(thumb.pan)
        scrollPan = thumb.pan
        // The strip spans what you can SEE, and the pill rests in the middle of it, so
        // every inset here reads as "the wheel starts off center". Visible starts under
        // the nav bar — which sits INSIDE the top safe area, so `tv.top` is that edge;
        // anchoring to `view.top` hid a nav bar's worth of strip behind the bar and
        // parked the pill half of it high. Visible ends at the shortcut bar, which is
        // always on screen — resting at the bottom or riding the keyboard — measured
        // against the bar itself, not the keyboard height, which is relative to the safe
        // area and would leave the pill half an inset low.
        // Wide: the right fifth of the terminal, never under a fingertip (44 pt). A thin
        // strip had to be found before it could be used; a fifth is hit without looking.
        // A multiplier, so rotation and iPad resizing carry it along (#736).
        let share = thumb.widthAnchor.constraint(equalTo: tv.widthAnchor, multiplier: ScrollThumb.widthShare)
        share.priority = .required - 1
        let end = thumb.bottomAnchor.constraint(equalTo: shortcutBar?.topAnchor ?? view.bottomAnchor)
        end.priority = .init(1)   // #3499: the voice card's top goes first, and this must not pull that down
        NSLayoutConstraint.activate([
            thumb.rightAnchor.constraint(equalTo: view.rightAnchor),
            thumb.topAnchor.constraint(equalTo: tv.topAnchor),
            end,
            thumb.widthAnchor.constraint(greaterThanOrEqualToConstant: ScrollThumb.minWidth),
            share,
        ])
        scrollThumb = thumb
    }

    /// One tick of the jog wheel: signed whole lines, negative = up. Every scroll in
    /// the app funnels through `emitScroll`, so mouse-mode apps, alternate-screen TUIs
    /// and plain scrollback each get the form they understand.
    ///
    /// Scrollback is local and goes out per frame. Anything the REMOTE has to answer is
    /// batched (see `TerminalMath.remoteScrollBatch`) — one arrow key per frame makes the
    /// remote repaint the whole screen 60 times a second, which is what tore and stuttered.
    func jogScroll(_ lines: Int, endOfDrag: Bool = false) {
        let term = tv.getTerminal()
        guard isRemoteScroll(term) else {
            guard lines != 0 else { return }
            emitScroll(up: lines < 0, count: abs(lines), term: term)
            return
        }
        let now = CACurrentMediaTime()
        let send = TerminalMath.batchRemoteScroll(
            pending: &pendingRemoteScroll, add: lines,
            sinceLastSend: now - lastRemoteScrollSend, force: endOfDrag)
        guard send != 0 else { return }
        lastRemoteScrollSend = now
        emitScroll(up: send < 0, count: abs(send), term: term)
    }

    /// True when scrolling is a round-trip: a mouse-reporting app, or the alternate
    /// screen where there is no scrollback of our own to move.
    private func isRemoteScroll(_ term: Terminal) -> Bool {
        (tv.allowMouseReporting && term.mouseMode != .off) || term.isCurrentBufferAlternate
    }

    /// The single tap waits for the double tap to fail (see `shouldRequireFailureOf`).
    private func addTapGesture() {
        let double = UITapGestureRecognizer(target: self, action: #selector(onDoubleTap(_:)))
        double.numberOfTapsRequired = 2
        double.delegate = self
        tv.addGestureRecognizer(double)
        doubleTap = double
        let tap = UITapGestureRecognizer(target: self, action: #selector(onTap(_:)))
        tap.delegate = self
        tv.addGestureRecognizer(tap)
        singleTap = tap
        let menu = UIEditMenuInteraction(delegate: self)
        tv.addInteraction(menu)
        editMenu = menu
    }

    /// Hold on the text = copy the command under the finger as one line (`copyLine`).
    private func addLongPressGesture() {
        let lp = UILongPressGestureRecognizer(target: self, action: #selector(onLongPress(_:)))
        lp.delegate = self   // for `shouldBeRequiredToFailBy`
        tv.addGestureRecognizer(lp)
        longPress = lp
    }

    @objc private func onLongPress(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began else { return }
        copyLine(at: g.location(in: tv))
    }

    /// Copy the block under `p` (`tv` coordinates) — a wrapped command under Claude's ⏺,
    /// a code paragraph — to the clipboard as one line (`TerminalMath.commandBlock`, then
    /// `oneLine`). A blank row copies nothing and leaves the clipboard alone. Both
    /// screens alike: Claude Code's fullscreen mode lives on the alternate one (#459).
    func copyLine(at p: CGPoint) {
        let term = tv.getTerminal()
        // Screen rows, not getText's soft-joined lines: the touched row is then just the
        // buffer line under the point, mapped to its merged row. A soft-wrapped continuation
        // (isWrapped: a shell line typed past the edge) is appended to the row above with no
        // glue: that wrap falls at any column, mid-word too, so oneLine's word-wrap rule
        // must never see it as a row break (QA #287).
        var rows: [String] = [], starts: [Int] = []   // starts: each merged row's first buffer line
        // #977: a shell's prompt rows (OSC 133 marks them, or they start with the learned prompt).
        var marked: Set<Int> = [], learned: [Int: String] = [:]
        let shell = !term.isCurrentBufferAlternate
        let touched = cell(at: p, term).line
        var line = touched
        var i = term.buffer.totalLinesTrimmed
        while let l = term.getScrollInvariantLine(row: i) {
            let s = Self.rowText(l)   // a wrap right after a typed space keeps it
            if l.isWrapped, !rows.isEmpty { rows[rows.count - 1] += s } else {
                if shell, l.count > 0, case .prompt = l[0].semanticContent { marked.insert(rows.count) }
                if shell, let pr = shellPrompts.filter(s.hasPrefix).max(by: { $0.count < $1.count }) { learned[rows.count] = pr }
                rows.append(s)
                starts.append(i)
            }
            if i - term.buffer.totalLinesTrimmed == touched { line = rows.count - 1 }
            i += 1
        }
        // #977: a prompt row is a block alone, its command only. A learned prompt is a guess: a
        // row indented under it is a TUI's wrapped message (Claude Code's "> "), so it stays joined.
        let indented = { (r: Int) in rows.indices.contains(r) && rows[r].first == " " && !rows[r].allSatisfy(\.isWhitespace) }
        // #1059: an older prompt's row stops only right above a row with the current prompt (or
        // a marked one): a program started there, so output starting with "% " stays joined.
        let stops = marked.union(learned.keys.filter { r in !indented(r + 1)
            && (learned[r] == shellPrompt || learned[r + 1] == shellPrompt || marked.contains(r + 1)) })
        // ponytail: in vim/less, whose `~` rows and status line are never blank, a hold
        // joins the whole paragraph under the finger; detect those apps if that bites.
        let block = TerminalMath.commandBlock(rows, at: line, stops: stops, cols: term.cols, widths: wrapWidths) {
            Self.textColours(term, from: starts[$0])
        }
        let text = stops.contains(line) ? shellLine(touched + term.buffer.totalLinesTrimmed, prompt: learned[line])
            : TerminalMath.oneLine(block.joined(separator: "\n"), cols: term.cols, widths: wrapWidths)
        guard !text.isEmpty else { return }
        pasteboard.string = text
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        showToast("Copied as one line\n" + (text.count > 60 ? String(text.prefix(60)) + "…" : text), lines: 2)
    }

    /// A row's text for a copy. trimRight drops only never-written cells at the end, never a
    /// typed space, and the cell a wide char left empty at the edge goes. Never-written cells
    /// inside it (a TUI's cursor-move gaps: Claude Code's input box) are blanks, not NULs
    /// (#603 QA: its words came out glued). Cells a shell marked as its prompt (OSC 133) are
    /// blanks too, so a copy takes the command only (#976).
    static func rowText(_ l: BufferLine) -> String {
        l.translateToString(trimRight: true, skipNullCellsFollowingWide: true) {
            if case .prompt = $0.semanticContent { return " " } else { return $0.getCharacter() }
        }.replacingOccurrences(of: "\0", with: " ")
    }

    /// #2833: the text colours of the line at `row` and its soft-wrapped rest, in order, repeats
    /// collapsed: one entry is a line drawn whole in it. Blanks and a head marker don't count.
    private static func textColours(_ term: Terminal, from row: Int) -> [Attribute.Color] {
        var out: [Attribute.Color] = [], atStart = true
        var i = row
        while let l = term.getScrollInvariantLine(row: i), i == row || l.isWrapped {
            for c in 0..<l.count {
                let ch = l[c].getCharacter()
                if ch == "\0" || ch.isWhitespace { continue }
                defer { atStart = false }
                if atStart, TerminalMath.headMarkers.contains(ch) { continue }
                if out.last != l[c].attribute.fg { out.append(l[c].attribute.fg) }
            }
            i += 1
        }
        return out
    }

    /// A pill under the nav bar that fades out by itself after `seconds`; 0 `lines`: as many as the text takes.
    func showToast(_ text: String, lines: Int = 0, for seconds: Double = 1.5) {
        toast?.removeFromSuperview()   // a quick second hold replaces the pill, not stacks on it
        let label = UILabel()
        label.text = text
        label.numberOfLines = lines
        label.lineBreakMode = .byTruncatingTail
        label.textAlignment = .center
        label.textColor = .white
        // #3368: on its side there is no height over the keys for the largest sizes.
        let low = traitCollection.verticalSizeClass == .compact && traitCollection.preferredContentSizeCategory > .extraExtraLarge
        label.font = .preferredFont(forTextStyle: .footnote, compatibleWith: low ? UITraitCollection(preferredContentSizeCategory: .extraExtraLarge) : traitCollection)
        let pill = UIView()
        pill.backgroundColor = UIColor(white: 0.18, alpha: 0.95)
        pill.layer.cornerRadius = 12
        pill.isUserInteractionEnabled = false
        pill.addSubview(label)
        view.addSubview(pill)
        toast = pill
        for v in [label, pill] { v.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([   // set here, not layoutMargins: on a phone the pill had none
            label.topAnchor.constraint(equalTo: pill.topAnchor, constant: 8), label.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -8),
            label.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 12), label.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -12),
            pill.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            pill.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            pill.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -32),
        ])
        UIAccessibility.post(notification: .announcement, argument: text)
        UIView.animate(withDuration: 0.3, delay: seconds, options: []) { pill.alpha = 0 } completion: { _ in
            pill.removeFromSuperview()
        }
    }

    /// The cell under a point in `tv` coordinates: buffer `line`, screen `row`
    /// (line − yDisp) and `col`. `TerminalView` is a scroll view, so a gesture location is
    /// in CONTENT space, and SwiftTerm draws buffer line i at content y = i × cellH
    /// whatever the offset. Offset-relative math is wrong at the live bottom: SwiftTerm
    /// pins the offset to contentSize − bounds there, which puts the strip under the last
    /// row (bounds mod cellH) at the TOP, and every row lands one low for most of its
    /// height (#284). bounds / rows smears that strip over the grid the same way. The
    /// cell size is the caret's — SwiftTerm's cellDimension is internal. `line` is the
    /// buffer line actually under the point, so at the live bottom the strip above the
    /// screen gives yDisp − 1; `row`/`col` stay clamped to the screen for clicks.
    private func cell(at p: CGPoint, _ term: Terminal) -> (line: Int, row: Int, col: Int) {
        let caret = tv.caretFrame.size
        let size = caret.width > 0 && caret.height > 0 ? caret
            : CGSize(width: tv.bounds.width / CGFloat(max(1, term.cols)),
                     height: tv.bounds.height / CGFloat(max(1, term.rows)))
        let top = CGFloat(term.buffer.yDisp) * size.height     // screen row 0, content space
        let (row, col) = TerminalMath.gridCell(
            point: CGPoint(x: p.x, y: p.y - top),
            size: CGSize(width: size.width * CGFloat(term.cols), height: size.height * CGFloat(term.rows)),
            rows: term.rows, cols: term.cols)
        return (min(max(0, Int(p.y / size.height)), term.buffer.yDisp + term.rows - 1), row, col)
    }

    /// Screen cell under a point in `tv` coordinates (see `cell(at:)`) — what the tap's
    /// mouse click and `tapRaisesKeyboard` take.
    func gridPos(_ p: CGPoint, _ term: Terminal) -> (row: Int, col: Int) {
        let c = cell(at: p, term)
        return (c.row, c.col)
    }

    /// Tap on the input line → raise the keyboard. Tap on content above it while a
    /// mouse-mode app is running → forward a left click (lets TUIs like Claude Code
    /// react to taps). Normal screen (no mouse mode) → always raise the keyboard.
    /// A tap on an http(s) link opens it instead — before either of those, so a
    /// mouse-mode app never sees the click. Every tap also flashes the scroll thumb.
    @objc private func onTap(_ g: UITapGestureRecognizer) { tap(at: g.location(in: tv)) }

    func tap(at p: CGPoint) {
        clearSelection()
        scrollThumb?.show()
        if let url = link(at: p) { return follow(url) }
        let term = tv.getTerminal()
        let (row, col) = gridPos(p, term)
        let caret = term.getCursorLocation()
        if term.mouseMode != .off, !TerminalMath.tapRaisesKeyboard(row: row, caretRow: caret.y) {
            let press = term.encodeButton(button: 0, release: false, shift: false, meta: false, control: false)
            term.sendEvent(buttonFlags: press, x: col, y: row)
            let release = term.encodeButton(button: 0, release: true, shift: false, meta: false, control: false)
            term.sendEvent(buttonFlags: release, x: col, y: row)
        } else {
            _ = tv.becomeFirstResponder()
        }
    }

    /// #3660: one to the Mac itself would mean the phone in the browser here.
    private func follow(_ url: URL) { if !handle.opensPage(url) { openURL(url) } }

    /// The web link under `p` (`tv` coordinates), if any: an OSC 8 hyperlink (SwiftTerm's),
    /// else a plain-text URL (`TerminalMath.webLink`: joined across wrapped rows, trailing
    /// "." or ")" left out). Only http(s) comes back (`webURL`).
    func link(at p: CGPoint) -> URL? {
        let term = tv.getTerminal()
        let c = cell(at: p, term)
        if let s = term.link(at: .buffer(Position(col: c.col, row: c.line)), mode: .explicitOnly) {
            return Self.webURL(s)
        }
        return Self.webURL(TerminalMath.webLink(row: c.line, col: c.col, cols: term.cols, line: rowCells(term)))
    }

    /// Buffer line i's cells (nil for a wide char's second half) and whether it soft-wraps,
    /// the row shape `TerminalMath.webLink` and `wordRange` read; nil past the buffer.
    private func rowCells(_ term: Terminal) -> (Int) -> (cells: [Character?], wrapped: Bool)? {
        let base = term.buffer.totalLinesTrimmed
        return { i in
            term.getScrollInvariantLine(row: i + base).map { l in
                ((0..<min(term.cols, l.count)).map { l[$0].width == 0 ? nil : term.getCharacter(for: l[$0]) },
                 l.isWrapped)
            }
        }
    }

    /// `s` as a URL when it is http or https; nil for anything else a terminal can print
    /// (file:, javascript:, ssh:, app schemes), which must never open from a tap.
    static func webURL(_ s: String?) -> URL? {
        guard let s, let url = URL(string: s), url.host?.isEmpty == false,
              ["http", "https"].contains(url.scheme?.lowercased()) else { return nil }
        return url
    }

    // MARK: - Keyboard avoidance

    @objc private func kbChange(_ n: Notification) {
        guard var end = (n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
        else { return }
        // Rotation posts the compact keyboard's bottom edge right but its height stale
        // (278 for the 202 pt landscape keyboard, 334 for the 276 pt portrait one), and
        // after the transition: its view has the real height.
        if let kb = keyboardInputView as? TerminalKeyboard, kb.window != nil {
            end = CGRect(x: end.minX, y: end.maxY - kb.bounds.height, width: end.width, height: kb.bounds.height)
        }
        // #607 evidence: `log stream --level debug --predicate 'subsystem == "eu.illegible.prosper"'`.
        Logger(subsystem: "eu.illegible.prosper", category: "keyboard").debug(
            "\(n.name.rawValue, privacy: .public) end \(NSCoder.string(for: end), privacy: .public) view \(NSCoder.string(for: self.view.frame), privacy: .public) safe \(self.view.safeAreaInsets.bottom, privacy: .public)")
        kbFrame = end
        // The taller keys have landed in the bar's place: only now may the bar hide (#1837).
        if let bar = shortcutBar, !bar.isHidden, (keyboardInputView as? TerminalKeyboard)?.lentHeight ?? 0 > 0,
           view.convert(end, from: nil).minY <= bar.frame.minY + 0.5 { bar.isHidden = true }
        // Back from the numpad: the bar shows once the shorter keys have left its place, never
        // under the taller ones still there: they are see-through between their caps (#1830).
        if let bar = shortcutBar, bar.isHidden, (keyboardInputView as? TerminalKeyboard)?.lentHeight == 0,
           view.convert(end, from: nil).minY >= bar.frame.maxY - 0.5 { bar.isHidden = false }
        applyKeyboard(end, notification: n)
    }

    /// Fit the bar and the lift to a keyboard frame (screen coordinates).
    ///
    /// Split out of `kbChange` because rotation posts the new keyboard frame while
    /// `view` is still the old orientation: the overlap then comes out measured
    /// against the wrong height, which left the shortcut bar floating mid-screen and
    /// the input row lifted out of view. `viewDidLayoutSubviews` re-measures the same
    /// frame once the bounds have caught up.
    private func applyKeyboard(_ end: CGRect, notification n: Notification?) {
        let overlap = keyboardOverlap(end)
        let shown = overlap > 0
        kbConstraint.constant = -overlap   // glue the shortcut bar to the keyboard top
        handle.keyboardShown = shown
        kbOverlap = shown ? overlap : 0
        animateKeyboard(n, offset: lift())
    }

    /// How far a keyboard at `end` (screen coordinates) reaches above the safe bottom, less
    /// the hidden bar's height it was lent (`fitBar`): the bar's place, the terminal's bottom.
    private func keyboardOverlap(_ end: CGRect) -> CGFloat {
        let safeBottomY = view.bounds.maxY - view.safeAreaInsets.bottom
        let top = view.convert(end, from: nil).minY
        // Lent while the bar hides and the taller keys still reach into its place: on the swap
        // back too, before their shorter frame comes (#1830).
        let lent = shortcutBar.map { $0.isHidden && ((keyboardInputView as? TerminalKeyboard)?.lentHeight ?? 0 > 0
            || top < $0.frame.maxY - 0.5) ? $0.bounds.height : 0 } ?? 0
        return max(0, safeBottomY - top - lent)
    }

    /// Hide Toolbar on the Numpad, as the extension's (`SuggestionBar.fitRows`, #692): the bar
    /// hides while the numpad shows and lends the keys its height. The grid keeps its size: it
    /// ends at the bar's height, not the bar.
    func fitBar() {
        guard let bar = shortcutBar else { return }
        let kb = keyboardInputView as? TerminalKeyboard
        let hides = kb?.showsNumpad == true && kb?.settings.numpadHidesToolbar == true
        let lent = kb?.lentHeight ?? 0
        kb?.lentHeight = hides ? bar.bounds.height : 0
        // The bar hides once the taller keys' frame reaches its place, and shows once the shorter
        // keys' have left it (`kbChange`), never before: either racing the reload showed the
        // rows under the bar, or the bar under the keys, for frames (#1828, #1837, #1830).
        let keysLeft = kb.map { $0.window != nil && $0.convert($0.bounds, to: view).minY >= bar.frame.maxY - 0.5 } ?? true
        if kbOverlap == 0 || !hides && (!bar.isHidden || keysLeft) {
            bar.isHidden = hides
        } else if (hides ? lent == 0 : lent > 0), tv.isFirstResponder { tv.reloadInputViews() }
    }

    /// In the app the host sits in SwiftUI, which gives this view its new frame and safe
    /// area only after rotation's keyboard frame and after `viewWillTransition`'s
    /// completion (iPhone 17e landscape: 370 tall with a 20 pt safe bottom while the
    /// frame came, 292 with none once settled). The overlap measured then left the bar
    /// off the keyboard top until the keyboard next rose (#607): re-glue on every layout.
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        fitBar()   // the bar's height after a turn
        if !kbAnimating { clipPartialRow() }
        if view.bounds.size != voiceFitSize {
            voiceFitSize = view.bounds.size
            DispatchQueue.main.async { [weak self] in self?.fitVoice() }   // not from inside a layout
        }
        if voiceCard != nil { relift() }   // #3499: it grows with its text, at once, and the terminal with it
        guard kbOverlap > 0, let f = kbFrame else { return }
        let overlap = keyboardOverlap(f)
        guard overlap > 0, overlap != kbOverlap else { return }
        kbConstraint.constant = -overlap
        kbOverlap = overlap
        relift()
    }

    @objc private func kbHide(_ n: Notification) {
        if camera?.size == .small, presentedViewController != nil { closeCamera() }   // #3316: a sheet over the terminal
        kbOverlap = 0   // first: the bar back at once, not after a frame (#1830)
        (keyboardInputView as? TerminalKeyboard)?.showNumpad(false, animated: false)   // the letters next time, the bar back (#692)
        shortcutBar?.isHidden = false   // and if the numpad left just before
        kbConstraint.constant = 0
        handle.keyboardShown = false
        animateKeyboard(n, offset: lift())
    }

    /// #2100: the top of the view shows whole rows only. Once rows have scrolled off, SwiftTerm
    /// pins the offset to the content's end, which cuts a scrollback row at the top, and the
    /// keyboard lift cuts a row anywhere: either left half a row under the context bar. The mask
    /// starts at the first row boundary.
    /// #2830: that boundary comes from the real offset (buffer line i is drawn at i × cell
    /// height). Until something scrolls, and on the alternate screen, the offset is 0 and the
    /// first row is whole. `tv.laidOut` re-runs this when the offset moves.
    /// Only the view's own content is masked:
    /// the status chip, keyboard and accessory live elsewhere.
    ///
    /// #2108 (ruling: "slide under the bar"): while the keyboard moves the content, the mask
    /// is off, so rows slide under the header like any scrolling list (the view clips to
    /// bounds, so they are cut at the bar's bottom edge); at rest the half row stays hidden.
    /// The mask returns once, in the animation's completion, unless a newer animation began.
    /// Animating the mask along with the content was tried and failed QA: do not.
    func clipPartialRow() {
        clipFoot()
        let cell = tv.caretFrame.height
        guard cell > 0, tv.bounds.height >= cell else { view.layer.mask = nil; return }
        var m = (tv.frame.minY - tv.contentOffset.y).truncatingRemainder(dividingBy: cell)
        if m < 0 { m += cell }
        if m < 0.5 || cell - m < 0.5 { m = 0 }   // aligned (or a pixel off): nothing to hide
        let frame = CGRect(x: 0, y: m, width: view.bounds.width, height: view.bounds.height - m)
        // Unchanged: no work (output lays the terminal out). A layer derives its frame from its
        // position, so the origin comes back a rounding error off.
        if let old = view.layer.mask, old.bounds.size == frame.size, abs(old.frame.minY - m) < 0.01 { return }
        let mask = (view.layer.mask as? CALayer) ?? CALayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)   // a bare layer animates its frame by itself
        mask.backgroundColor = UIColor.black.cgColor
        mask.frame = frame
        view.layer.mask = mask
        CATransaction.commit()
    }

    /// #3612: further up SwiftTerm starts the view with a whole row, which cuts one at the foot: hidden there, as at the top.
    private func clipFoot() {
        let cell = tv.caretFrame.height, top = tv.contentOffset.y
        guard cell > 0, tv.readsUp else { tv.layer.mask = nil; return }
        let foot = top + tv.bounds.height - covered - tv.transform.ty   // where the bar or the card begins
        let mask = tv.layer.mask ?? CALayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.backgroundColor = UIColor.black.cgColor
        mask.frame = CGRect(x: 0, y: top, width: tv.bounds.width, height: ((foot + 0.5) / cell).rounded(.down) * cell - top)
        tv.layer.mask = mask
        CATransaction.commit()
    }

    /// #3499: how much of the terminal's foot is covered: the keyboard's part, and the voice card on the bar.
    private var covered: CGFloat { kbOverlap + (voiceCard?.bounds.height ?? 0) }

    /// The lift over that, for the lowest row with text. Once rows have scrolled off, the last one ends at the view's
    /// foot, under a row lower (`clipPartialRow`): that strip counts too (#3510). Not read from the offset, which comes
    /// after the output. While the person reads further up, output moves nothing: they don't see the rows it changes.
    private func lift() -> CGFloat {
        emptyRows = tv.emptyRows() ?? emptyRows
        let strip = tv.canScroll ? max(0, tv.bounds.height - CGFloat(tv.getTerminal().rows) * tv.caretFrame.height) : 0
        return caretLiftOffset(overlap: covered, under: strip)
    }

    /// Re-run the lift as content streams in (output fills the screen, the caret
    /// drops to the bottom) while the keyboard is already up — so the bottom row
    /// keeps tracking just above the keyboard. Instant (no animation) to follow
    /// output smoothly; a no-op when the offset hasn't changed.
    private func relift() {
        let offset = lift()
        guard covered > 0 else { return }
        let t = offset > 0 ? CGAffineTransform(translationX: 0, y: -offset) : .identity
        if tv.transform != t { tv.transform = t; if !kbAnimating { clipPartialRow() } }
    }

    /// How far to lift the terminal so the lowest non-empty row clears the bar+keyboard.
    /// Content-aware, not bottom-anchored: a fresh session (content at the TOP, empty
    /// bottom) gets ~0 lift so its input stays visible, while Claude (input + 3 HUD
    /// lines at the bottom) lifts the full covered height. Lift only what's needed.
    ///
    /// Geometry: tv ends one bar-height above the safe bottom, exactly where the bar's
    /// top rests. The keyboard raises the bar by `overlap`, so its top — the new visible
    /// bottom — lands `overlap` above tv's bottom: visible = tv height − overlap, and
    /// the strip bar+keyboard cover is `overlap` tall (the bar's own height is already
    /// outside the grid).
    private func caretLiftOffset(overlap: CGFloat, under strip: CGFloat) -> CGFloat {
        let visibleH = tv.bounds.height - overlap
        let contentBottom = tv.bottomY(over: emptyRows) + strip + 8   // small breathing room below content
        // Never lift past the strip the bar and keyboard actually cover: clearing them
        // is the whole job, and anything beyond pushes the input row off the TOP of
        // the screen. The cell height behind `contentBottom` comes from SwiftTerm's
        // caret frame, which is briefly stale mid-rotation — this is the ceiling that
        // keeps that from throwing the layout.
        return min(max(0, contentBottom - visibleH), overlap)
    }

    /// Slide the terminal up by `offset` and lay out the bar, riding the keyboard's
    /// own animation curve/duration. The grid never resizes (tv bounds are fixed), so
    /// there is no SIGWINCH and no remote repaint — the freed-rows blank gap is gone.
    private func animateKeyboard(_ n: Notification?, offset: CGFloat) {
        let dur = (n?.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
        let target = offset > 0 ? CGAffineTransform(translationX: 0, y: -offset) : .identity
        // A dismissal posts both the frame change and the hide. The second finds the content
        // already headed to the same lift: its animation is a no-op that completes at once, so it
        // must not own the mask, or the resting mask came back as a band for the whole lower.
        let joins = kbAnimating && target == tv.transform
        if !joins { kbAnimGen += 1 }
        let gen = kbAnimGen
        // A move in flight counts: a numpad swap during it must not bring the mask back early.
        let moves = !joins && (kbAnimating || abs(target.ty - tv.transform.ty) >= 0.5)
        if moves { kbAnimating = true; view.layer.mask = nil; tv.layer.mask = nil }
        UIView.animate(withDuration: dur, animations: {
            self.tv.transform = target
            if !moves && !self.kbAnimating { self.clipPartialRow() }
            self.view.layoutIfNeeded()
        }, completion: { _ in
            guard moves, gen == self.kbAnimGen else { return }
            self.kbAnimating = false
            self.clipPartialRow()
        })
    }

    @objc private func onForeground() {
        handle.voice?.foreground()
        conn.foreground()   // #771: reattach if the background grace detached it
        forceRedraw()
    }

    /// Drag over the text = copy mode. The whole buffer (scrollback and screen) opens
    /// in a native text view, scrolled to the bottom, so selecting is the system's —
    /// handles, double-tap word, triple-tap line, Select All — not SwiftTerm's. See
    /// `CopyTextVC`.
    @objc private func onSelectPan(_ g: UIPanGestureRecognizer) {
        guard g.state == .began, presentedViewController == nil else { return }
        let term = tv.getTerminal()
        let all = term.getText(start: Position(col: 0, row: 0),
                               end: Position(col: term.cols, row: Int.max))
        let vc = CopyTextVC(text: TerminalMath.trimTrailingBlankLines(all), cols: term.cols, widths: wrapWidths)
        present(UINavigationController(rootViewController: vc), animated: true)
    }

    /// Mirror SwiftTerm's macOS `scrollWheel`: mouse-mode apps get wheel events,
    /// alternate-screen apps (less/vim/TUIs) get arrow keys, a normal screen scrolls
    /// SwiftTerm's own local scrollback.
    private func emitScroll(up: Bool, count: Int, term: Terminal) {
        if tv.allowMouseReporting && term.mouseMode != .off {
            let flags = term.encodeButton(button: up ? 4 : 5, release: false,
                                          shift: false, meta: false, control: false)
            // Each sendEvent hands its bytes straight back through the delegate, so a
            // burst of ten wheel events used to be ten writes — and a mouse-mode app
            // (Claude Code) answers EVERY one with a full repaint. That's what the
            // batching was supposed to prevent, and this was the path it missed.
            // Catching them turns the burst into the single write the far end wants.
            let burst = collect { for _ in 0..<count { term.sendEvent(buttonFlags: flags, x: 1, y: 1) } }
            if !burst.isEmpty { conn.send(ArraySlice(burst)) }
        } else if term.isCurrentBufferAlternate {
            let seq: [UInt8] = up
                ? (term.applicationCursor ? EscapeSequences.moveUpApp : EscapeSequences.moveUpNormal)
                : (term.applicationCursor ? EscapeSequences.moveDownApp : EscapeSequences.moveDownNormal)
            // ONE write for the whole burst: the remote reads all the keys in a single
            // chunk and answers with a single repaint, which is the point of batching.
            var burst = [UInt8]()
            burst.reserveCapacity(seq.count * count)
            for _ in 0..<count { burst.append(contentsOf: seq) }
            tv.send(burst)
        } else {
            if up { tv.scrollUp(lines: count) } else { tv.scrollDown(lines: count) }
        }
    }

    // Let our scroll pan and the single-tap coexist.
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    // ...but not with the long-press: the tap and the pans wait for it to fail (lift under
    // 0.5 s, or drift past 10 pt), so a hold neither raises the keyboard nor opens copy
    // mode, and a quick tap or a drag behaves as before.
    // Everything but the double tap waits for the handle press, which fails at once off a
    // handle: on one, a touch of any length is a handle drag, never a tap or copy mode.
    // The single tap also waits for the double tap, so a double tap never delivers the
    // tap's mouse click or keyboard raise; every single tap pays the double-tap interval.
    // And for the pan: UIKit still counts a drag under ~45 pt as a tap. A pan that never
    // began fails at lift, costing a tap nothing. Same for the strip's scroll pan: a
    // short jog that began is no tap (no keyboard, no click) (#738).
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
        (other === longPress && g !== longPress && g !== handlePress)
            || (other === handlePress && g !== handlePress && g !== doubleTap)
            || (g === singleTap && (other === doubleTap || other === selectPan || other === scrollPan))
    }

    // SwiftTerm's mouse-mode pan (no delegate of its own) waits for the scroll pan, so a
    // drag on the strip never reaches the app. While a selection shows it also waits for
    // the copy-mode pan, the long press and the handle press, so a handle drag never
    // reaches the app as a press and release. Asked per touch, so it follows the selection.
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard other is UIPanGestureRecognizer, other.view === tv,
              other !== selectPan, other !== scrollPan else { return false }
        return g === scrollPan || (selection != nil && (g === selectPan || g === longPress || g === handlePress))
    }

    // A touch that comes down on the scroll strip scrolls; there the copy-mode pan and the
    // hold stand aside, and a still hold lifted there is no tap either (no keyboard, no
    // click). The handle press begins only on a handle — and wins even on the strip,
    // since every other recognizer waits for it to fail. With the strip a fifth of the
    // width, copy mode and the hold start left of it (#736).
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === handlePress { return handle(at: touchDown ?? g.location(in: tv)) != nil }
        if g === scrollPan { return touchOnStrip }
        if g === longPress { heldOnStrip = touchOnStrip }
        if g === selectPan || g === longPress { return !touchOnStrip }
        if g === singleTap { return !heldOnStrip }
        return true
    }

    /// True when the latest touch came down on the scroll strip.
    private var touchOnStrip: Bool {
        guard let thumb = scrollThumb, let d = touchDown else { return false }
        return thumb.bounds.contains(thumb.convert(d, from: tv))
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        touchDown = touch.location(in: tv)
        heldOnStrip = false
        return true
    }

    // MARK: - Double-tap selection

    /// Feed host bytes, keeping the double-tap selection across them: SwiftTerm drops it
    /// on every feed, so it goes back unless the output scrolled the text (the view
    /// moved, scrollback was trimmed, or the screen switched) — then it's gone.
    func feed(_ bytes: ArraySlice<UInt8>) {
        let t = tv.getTerminal()
        let before = (t.buffer.yDisp, t.buffer.totalLinesTrimmed, t.isCurrentBufferAlternate)
        tv.feed(byteArray: bytes)
        tv.followShorterBuffer()
        guard selection != nil else { return }
        if before == (t.buffer.yDisp, t.buffer.totalLinesTrimmed, t.isCurrentBufferAlternate) {
            applySelection()
        } else {
            clearSelection()
        }
    }

    @objc private func onDoubleTap(_ g: UITapGestureRecognizer) { selectWord(at: g.location(in: tv)) }

    /// Double tap = select the word under `p` locally (`TerminalMath.wordRange`), with
    /// SwiftTerm's handles and the Copy menu. Never a mouse click, even in mouse mode.
    /// Inside a plain-text web link it takes the whole URL a tap opens, scheme and query
    /// too, across a hard wrap at the edge as well (Copy then copies the URL, not the rows).
    func selectWord(at p: CGPoint) {
        clearSelection()
        let term = tv.getTerminal()
        let c = cell(at: p, term)
        let line = rowCells(term)
        if let u = TerminalMath.webLinkSpan(row: c.line, col: c.col, cols: term.cols, line: line) {
            selection = (u.start, u.end)
        } else if let cells = line(c.line)?.cells, let r = TerminalMath.wordRange(cells, at: c.col) {
            selection = ((c.line, r.lowerBound), (c.line, r.upperBound))
        } else { return }
        applySelection()
        showEditMenu()
    }

    func clearSelection() {
        editMenu?.dismissMenu()
        guard selection != nil else { return }
        selection = nil
        draggingStart = nil
        tv.clearSelection()
    }

    private func applySelection() {
        guard let s = selection else { return }
        tv.setSelectionRange(start: Position(col: s.start.col, row: s.start.row),
                             end: Position(col: s.end.col, row: s.end.row))
    }

    /// Drives a handle drag from the handle press. True when `g` started on a handle.
    private func dragHandle(_ g: UIGestureRecognizer) -> Bool { dragHandle(g.state, at: g.location(in: tv)) }

    /// `dragHandle(_:)` for a gesture in `state` with the finger at `p`. The grab is
    /// tested where the touch came down (`touchDown`), and the handle moves by as much as
    /// the finger has since, so a press alone leaves it where it is.
    func dragHandle(_ state: UIGestureRecognizer.State, at p: CGPoint) -> Bool {
        if state == .began {
            let down = touchDown ?? p
            draggingStart = handle(at: down)
            guard let moving = draggingStart, let s = selection else { return false }
            let e = moving ? s.start : s.end, size = tv.caretFrame.size
            grabOffset = CGPoint(x: CGFloat(e.col) * size.width - down.x,
                                 y: (CGFloat(e.row) + 0.5) * size.height - down.y)
            editMenu?.dismissMenu()
        }
        guard let moving = draggingStart, let s = selection else { return false }
        switch state {
        case .began:
            break
        case .changed:
            let d = TerminalMath.dragSelection(start: s.start, end: s.end, movingStart: moving,
                                               to: handleCell(at: CGPoint(x: p.x + grabOffset.x, y: p.y + grabOffset.y)))
            selection = (d.start, d.end)
            draggingStart = d.movingStart
            applySelection()
        default:
            draggingStart = nil
            showEditMenu()
        }
        return true
    }

    /// Which handle is under `p` (`tv` coordinates): true = start, false = end, nil =
    /// neither. A handle stands on its end's cell boundary, one row tall; the target
    /// is a finger wide around it (22 pt). Equally near both, the start handle wins.
    func handle(at p: CGPoint) -> Bool? {
        guard let s = selection else { return nil }
        let size = tv.caretFrame.size
        func distance(_ e: (row: Int, col: Int)) -> CGFloat {
            let x = CGFloat(e.col) * size.width, top = CGFloat(e.row) * size.height
            return max(abs(p.x - x), top - p.y, p.y - top - size.height, 0)
        }
        let a = distance(s.start), b = distance(s.end)
        guard min(a, b) <= 22 else { return nil }
        return a <= b
    }

    /// The cell boundary under a dragged handle, kept to the rows on screen: the
    /// strip between the nav bar and the shortcut bar, whatever the keyboard lift.
    /// Past the top or bottom it scrolls local scrollback one line per move; a
    /// mouse-mode or alternate-screen app has none of its own, so there it clamps.
    private func handleCell(at p: CGPoint) -> (row: Int, col: Int) {
        let term = tv.getTerminal()
        let top = tv.convert(CGPoint(x: 0, y: view.safeAreaInsets.top), from: view).y
        let bottom = tv.convert(CGPoint(x: 0, y: voiceCard?.frame.minY ?? shortcutBar?.frame.minY ?? view.bounds.maxY), from: view).y
        if !isRemoteScroll(term) {
            if p.y < top { tv.scrollUp(lines: 1) } else if p.y > bottom { tv.scrollDown(lines: 1) }
        }
        let h = max(1, tv.caretFrame.height)
        let y0 = term.buffer.yDisp
        let first = max(y0, Int(top / h))
        let last = max(first, min(y0 + term.rows - 1, Int(bottom / h) - 1))
        return TerminalMath.handleCell(point: p, cell: tv.caretFrame.size, lines: first...last, cols: term.cols)
    }

    private func showEditMenu() {
        guard let s = selection else { return }
        let size = tv.caretFrame.size
        presentMenu(CGPoint(x: CGFloat(s.start.col) * size.width, y: CGFloat(s.start.row) * size.height))
    }

    func editMenuInteraction(_ i: UIEditMenuInteraction, menuFor c: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard selection != nil else { return nil }
        return UIMenu(children: [UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) {
            [weak self] _ in self?.copySelection()
        }])
    }

    /// Copy puts the selected text on the clipboard and ends the selection. A selection
    /// that is exactly a web link copies the URL: a hard wrap's line break and the next
    /// row's indent stay out, as when a tap opens it.
    func copySelection() {
        guard let s = selection else { return }
        let term = tv.getTerminal()
        if let u = TerminalMath.webLinkSpan(row: s.start.row, col: s.start.col, cols: term.cols, line: rowCells(term)),
           u.start == s.start, u.end == s.end {
            pasteboard.string = u.url
        } else {
            pasteboard.string = term.getText(start: Position(col: s.start.col, row: s.start.row),
                                             end: Position(col: s.end.col, row: s.end.row))
        }
        clearSelection()
    }

    // MARK: - TerminalViewDelegate (nonisolated; SwiftTerm calls on main)

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        MainActor.assumeIsolated {
            notePrompt()
            if coalescing != nil {
                coalescing?.append(contentsOf: data)   // scroll burst — one write, see emitScroll
                return
            }
            tv.flushHeld()   // a held edit goes first (#1058)
            if data.count == 1 || SessionConnection.isKittyKey(Array(data)) {
                // Only a single typed ASCII key takes the bar's modifiers: an ESC-led frame
                // is a terminal reply (OSC/DCS/APC, kitty flags) or a key sequence (arrows,
                // alt+key, return's ESC CR), multi-byte text (é, emoji) is not a chord, and
                // neither is a lone DEL (0x7f: backspace, or one per character autocorrect
                // replaces — it would go out as ^_ and eat the arm); all pass through whole,
                // leaving the modifiers lit (#315, #320, #326). A lone Esc is a typed key:
                // with ctrl it goes out unchanged (controlByte(0x1b) == 0x1b) and disarms.
                // #321: so does a kitty key report (every key under flag 8): the modifiers go
                // in its modifier field.
                sendModified(Array(data), fromBar: false)
            } else {
                conn.send(data)
            }
        }
    }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    /// Nothing to sync: the jog wheel shows no position, it rests centered. (Reporting
    /// one was the bug — SwiftTerm defines `position` as 0 for the alternate screen,
    /// where every full-screen TUI lives, so the pill jumped to the top on every chunk
    /// of output.)
    func scrolled(source: TerminalView, position: Double) {}
    /// Unreachable today: `disableSelectionGestures` strips the tap recognizer that would
    /// call it, and taps go through `link(at:)`. The filter stays so a SwiftTerm update
    /// that calls it again can't open file: or javascript: links (QA mutant M286).
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        Self.webURL(link).map(follow)
    }
    func bell(source: TerminalView) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) { relift() }
}

/// Reports view-driven grid changes so the pty resizes to match.
/// FiraCode Nerd Font Mono, bundled so folder/git/powerline glyphs (Nerd Font
/// private-use codepoints) render instead of `?`/.notdef. Registered once at process
/// scope; falls back to the system monospace if the bundle is missing the files.
enum TerminalFont {
    private static let registered: Bool = {
        var ok = false
        for file in ["FiraCodeNerdFontMono-Regular", "FiraCodeNerdFontMono-Bold"] {
            if let url = Bundle.main.url(forResource: file, withExtension: "ttf") {
                ok = CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil) || ok
            }
        }
        return ok
    }()

    static func mono(size: CGFloat) -> UIFont {
        _ = registered
        return UIFont(name: "FiraCodeNFM-Reg", size: size)
            ?? .monospacedSystemFont(ofSize: size, weight: .regular)
    }
}

/// Auto-hiding jog wheel for scrolling the terminal. A strip over the right fifth of
/// the terminal (at least 44 pt), revealed as a faint band with the pill on its edge:
/// a drag that comes down on it scrolls, shown or hidden, and never starts a text
/// selection. The strip itself takes no touches (its `pan` lives on the terminal), so
/// taps and double taps reach the last columns.
///
/// It is a spring-centered wheel, not a scrollbar: the pill rests in the middle,
/// scrolls while held off center (faster the further off), and springs back on
/// release. A scrollbar can't work here — the alternate screen every full-screen TUI
/// runs in has no scrollback to be positioned in, so there is no position to show
/// and no absolute target to drag to.
private final class ScrollThumb: UIView {
    /// The strip's share of the terminal's width, and its floor (#736).
    static let widthShare: CGFloat = 0.2
    static let minWidth: CGFloat = 44
    private static let pillSize = CGSize(width: 18, height: 88)
    private static let idleDelay: TimeInterval = 1.6
    /// The pill runs the WHOLE strip, and full deflection is the end of it. A short
    /// capped travel put top speed a thumb-length from center, which left no room to
    /// aim: everything past that point felt identical. With the full track the near
    /// half stays precise (the rate is cubed) and dragging to the very top is a
    /// distinct, deliberate "as fast as it goes".
    private static func travel(in bounds: CGRect) -> CGFloat {
        max(0, (bounds.height - pillSize.height) / 2)
    }

    /// Signed whole lines to scroll for this tick; negative = up.
    var onJog: ((Int) -> Void)?
    /// The drag ended — whoever batches scroll must flush what it still holds.
    var onJogEnd: (() -> Void)?

    /// The jog drag. The host adds it to the terminal view and gates it to the strip.
    let pan = UIPanGestureRecognizer()
    private let pill = UIView()
    /// The zone itself, shown with the pill: a faint full-height band, hairline on its
    /// left edge. The terminal is always black, so a white tint reads on it (#736).
    private let band = UIView()
    private var pillY: NSLayoutConstraint!
    private var hideTimer: Timer?
    private var jog: CADisplayLink?
    private var lastTick: CFTimeInterval = 0
    private var remainder: CGFloat = 0
    private var dragging = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        pill.alpha = 0
        isUserInteractionEnabled = false
        band.alpha = 0
        band.isUserInteractionEnabled = false
        band.backgroundColor = UIColor.white.withAlphaComponent(0.06)
        band.frame = bounds
        band.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        let hairline = UIView(frame: CGRect(x: 0, y: 0, width: 0.5, height: bounds.height))
        hairline.backgroundColor = UIColor.white.withAlphaComponent(0.18)
        hairline.autoresizingMask = [.flexibleHeight, .flexibleRightMargin]
        band.addSubview(hairline)
        addSubview(band)
        pill.backgroundColor = UIColor.white.withAlphaComponent(0.55)
        pill.layer.cornerRadius = Self.pillSize.width / 2
        pill.isUserInteractionEnabled = false
        pill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pill)
        pillY = pill.centerYAnchor.constraint(equalTo: centerYAnchor)
        NSLayoutConstraint.activate([
            pill.rightAnchor.constraint(equalTo: rightAnchor, constant: -4),
            pill.widthAnchor.constraint(equalToConstant: Self.pillSize.width),
            pill.heightAnchor.constraint(equalToConstant: Self.pillSize.height),
            pillY,
        ])
        pan.addTarget(self, action: #selector(onPan(_:)))
        pan.maximumNumberOfTouches = 1
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func show() {
        hideTimer?.invalidate()
        if pill.alpha < 1 { UIView.animate(withDuration: 0.15) { self.pill.alpha = 1; self.band.alpha = 1 } }
        scheduleHide()
    }

    private func scheduleHide() {
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: Self.idleDelay, repeats: false) { [weak self] _ in
            guard let self, !self.dragging else { return }
            UIView.animate(withDuration: 0.3) { self.pill.alpha = 0; self.band.alpha = 0 }
        }
    }

    @objc private func onPan(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            dragging = true
            remainder = 0
            show()
            hideTimer?.invalidate()
            startJog()
        case .changed:
            let dy = g.translation(in: self).y
            g.setTranslation(.zero, in: self)
            let limit = Self.travel(in: bounds)
            pillY.constant = min(max(pillY.constant + dy, -limit), limit)
        default:
            dragging = false
            stopJog()
            recenter()
            scheduleHide()
        }
    }

    /// Spring back to the middle so the next pull has full travel both ways.
    private func recenter() {
        pillY.constant = 0
        UIView.animate(withDuration: 0.2, delay: 0, usingSpringWithDamping: 0.7,
                       initialSpringVelocity: 0) { self.layoutIfNeeded() }
    }

    private func startJog() {
        guard jog == nil else { return }
        lastTick = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        // 60 Hz, not the 120 Hz a ProMotion screen offers: the terminal repaints at most
        // once per 16.7 ms, so faster ticks don't draw more — they just split the same
        // motion into steps of 0, 1, 0, 1 lines that land two-at-a-time in one repaint.
        // Ticking at the redraw rate makes every drawn frame advance evenly.
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        jog = link
    }

    private func stopJog() {
        jog?.invalidate()
        jog = nil
        onJogEnd?()
    }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        let elapsed = CGFloat(now - lastTick)
        lastTick = now
        let travel = Self.travel(in: bounds)
        let lines = TerminalMath.jogLines(offset: pillY.constant, travel: travel,
                                         elapsed: elapsed, remainder: &remainder)
        if lines != 0 { onJog?(lines) }
    }
}

private final class DchTerminalView: TerminalView {
    var onResize: ((Int, Int) -> Void)?
    /// After each layout pass: a scroll view has one per frame in which its offset moved,
    /// however much output moved it.
    var laidOut: (() -> Void)?
    /// The clipboard text of a `paste:` (Cmd-V, edit menu).
    var onPaste: (String) -> Void = { _ in }
    /// Whether `onPaste` wraps the text as a bracketed paste (#1008).
    var pasteBracketed: () -> Bool = { true }
    /// What the closure sends, caught instead of sent; and bytes sent as one write with no
    /// bar modifiers (#1058).
    var collect: (() -> Void) -> [UInt8] = { $0(); return [] }
    var sendWhole: ([UInt8]) -> Void = { _ in }
    /// SwiftTerm's own copy and select-all (Cmd-C, Cmd-A) end the double-tap selection.
    var onSelectionEnded: () -> Void = {}
    /// Cmd-C on the double-tap selection: true when it copied it as the menu's Copy does.
    var onCopy: () -> Bool = { false }

    override func copy(_ sender: Any?) {
        if !onCopy() { super.copy(sender) }
        onSelectionEnded()
    }
    override func selectAll(_ sender: Any?) { super.selectAll(sender); onSelectionEnded() }

    /// SwiftTerm's paste sends the clipboard raw, through `send(source:data:)` where an
    /// armed ctrl keeps one byte of it. It goes the shortcut bar's way instead:
    /// `TerminalMath.pasteBytes`, sanitized, bracketed when the host turned 2004 on,
    /// whole, ctrl untouched (#262).
    override func paste(_ sender: Any?) {
        if let s = UIPasteboard.general.string, !s.isEmpty { onPaste(s) }
    }

    /// Keyboard text (a clipboard keyboard extension, dictation, predictive text) lands
    /// here and SwiftTerm sends it raw, so an ESC sequence or a CR inside it acted as
    /// typed on the host (#270, QA #81). Text carrying any control byte goes the paste
    /// way instead — filtered and bracketed. One key (any single byte: a letter, Return's
    /// "\n", Tab, or a third-party keyboard's ESC/^C) and plain printable words keep
    /// SwiftTerm's typed path: no control byte means nothing to inject or run, and its
    /// auto-period and ctrl/meta handling stay as they were. A C1 control (U+0080..U+009F)
    /// is two UTF-8 bytes, so it never takes the one-key exemption (#293). Pasted text
    /// replaces a pending mark the way the typed path does: the mark (never sent) is dropped.
    override func insertText(_ text: String) {
        guard text.utf8.count != 1, Self.isPaste(text) else { return typeText(text) }
        sendPaste(text)
    }

    /// #1058: an edit held back for the rest of this event, as what it does to the host's line:
    /// `gone` deleted from its end, then `typed`. UIKit runs a keyboard extension's deletes
    /// as select-two, deleteBackward, insertText(first) (`deleteBackwardAndNotifyAtEnd:
    /// deletionCount:reinsertTextInLoop:`), then inserts the word: SwiftTerm sent DEL DEL and
    /// the letter for each (QA: 8 DELs, 3 letters retyped for "delt" → "delta's "). Held,
    /// the retyped start cancels against what was deleted, and the rest is one write.
    private var held: (gone: String, typed: String)?

    /// Sends the held edit. Every other send goes after it: the host's own sends call this.
    func flushHeld() {
        guard let h = held else { return }
        held = nil
        sendWhole([UInt8](repeating: 0x7f, count: h.gone.count) + Array(h.typed.utf8))
    }

    private func hold(_ edit: (gone: String, typed: String)) {
        if held == nil { DispatchQueue.main.async { [weak self] in self?.flushHeld() } }
        held = edit
    }

    /// A selection deleted is held (DELs only: no kitty keys, no ^H); a caret's backspace isn't.
    override func deleteBackward() {
        guard markedTextRange == nil, let sel = selectedTextRange, !sel.isEmpty, let gone = text(in: sel),
              getTerminal().keyboardEnhancementFlags.isEmpty, !backspaceSendsControlH else {
            flushHeld()
            return super.deleteBackward()
        }
        if held?.typed.isEmpty == false { flushHeld() }
        let before = held?.gone ?? ""
        let out = collect { super.deleteBackward() }
        guard out == [UInt8](repeating: 0x7f, count: gone.count) else { flushHeld(); return sendWhole(out) }
        hold((gone + before, ""))
    }

    /// Typed text after a held delete joins it, less what it retypes of the deleted start.
    private func typeText(_ text: String) {
        guard let h = held, !Self.isPaste(text) else {
            flushHeld()
            return super.insertText(text)
        }
        let out = collect { super.insertText(text) }
        guard out == Array(text.utf8) else { flushHeld(); return sendWhole(out) }   // auto-period, a modifier
        let kept = h.typed.isEmpty ? zip(h.gone, text).prefix { $0 == $1 }.count : 0
        hold((String(h.gone.dropFirst(kept)), h.typed + text.dropFirst(kept)))
    }

    /// #1008: what a paste delivered goes into SwiftTerm's input buffer, unsent, as typed
    /// text does, so a later replace over it (the next dictation hypothesis, predictive text)
    /// deletes it instead of sending it again (QA #87 finding 7). It is written as a mark
    /// over the pending mark or the caret, and the mark is dropped at once: it never commits.
    /// Unbracketed, the host ran each line as a typed Return: only the last line's tail stays.
    private func sendPaste(_ text: String) {
        var sent = TerminalMath.pasteText(text)
        if !pasteBracketed(), let nl = sent.lastIndex(where: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
            sent = String(sent[sent.index(after: nl)...])
            markedTextRange = nil   // a pending mark goes with the rest
            selectedTextRange = textRange(from: beginningOfDocument, to: endOfDocument)   // all of it ran
        }
        setMarkedText(sent, selectedRange: NSRange(location: sent.utf16.count, length: 0))
        markedTextRange = nil
        inputDelegate?.textWillChange(self)   // the keyboard re-reads the text, with no mark
        inputDelegate?.textDidChange(self)
        onPaste(text)
    }

    /// `replace(_:withText:)` (predictive text, text replacement, dictation updates) is
    /// `public`, not `open`, and SwiftTerm sends it raw — a dictated newline ran the line
    /// (#281). Neither an override nor a claimed `@objc(replaceRange:withText:)` compiles
    /// (selector conflict with the superclass), but UIKit calls it by selector, so the
    /// method is added to this subclass at runtime. Replace text is never a key press, so
    /// unlike `insertText` there is no one-byte exemption: any control byte, even a lone
    /// "\n", makes it a paste (QA #94). Such text deletes the replaced range the typed
    /// way, then goes out as a paste. A SwiftTerm bump that drops the method logs and
    /// leaves replace raw rather than crashing.
    ///
    /// The pasted text then takes the replaced range's place in SwiftTerm's input buffer (#1008).
    static let routeReplace: Void = {
        let sel = #selector(UITextInput.replace(_:withText:))
        typealias Fn = @convention(c) (AnyObject, Selector, UITextRange, NSString) -> Void
        guard let method = class_getInstanceMethod(TerminalView.self, sel),
              let imp = class_getMethodImplementation(TerminalView.self, sel) else {
            Logger(subsystem: "eu.illegible.prosper", category: "input")
                .error("replace(_:withText:) not routed: selector missing")
            return
        }
        let base = unsafeBitCast(imp, to: Fn.self)
        let route: @convention(block) (DchTerminalView, UITextRange, NSString) -> Void = { tv, range, text in
            tv.flushHeld()
            guard tv.markedTextRange == nil else { return base(tv, sel, range, text) }
            guard isPaste(text as String) else {
                let (r, t) = tv.keepingSharedPrefix(range, text as String)
                return tv.sendWhole(tv.collect { base(tv, sel, r, t as NSString) })
            }
            tv.sendWhole(tv.collect { base(tv, sel, range, "") })
            // base leaves the caret past the range, not at its start, when the caret was beyond it
            tv.selectedTextRange = tv.textRange(from: range.start, to: range.start)
            tv.sendPaste(text as String)
        }
        let types = method_getTypeEncoding(method)
        class_addMethod(DchTerminalView.self, sel, imp_implementationWithBlock(route), types)
    }()

    /// #1058: a replace (predictive text) keeps what its text shares with the replaced text's
    /// start, so only the rest is deleted and typed, in one write. Not when the caret is inside
    /// the range (base moves it differently), nor for an auto-period ("." or ". "), which base
    /// rewrites against the replaced text.
    private func keepingSharedPrefix(_ range: UITextRange, _ text: String) -> (UITextRange, String) {
        let period = [".", ". "]
        guard let old = self.text(in: range), let caret = selectedTextRange?.start,
              compare(caret, to: range.end) != .orderedAscending, !period.contains(text) else { return (range, text) }
        let kept = zip(old, text).prefix { $0 == $1 }.count
        let tail = String(text.dropFirst(kept))
        guard kept > 0, !period.contains(tail),
              let start = position(from: range.start, offset: String(old.prefix(kept)).utf16.count),
              let r = textRange(from: start, to: range.end) else { return (range, text) }
        return (r, tail)
    }

    /// Text carrying a C0 or C1 control (nvim takes U+009B as ESC, #293). `insertText`
    /// exempts a single byte (one key) itself.
    private static func isPaste(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value < 0x20 || TerminalMath.c1Controls.contains($0.value) }
    }
    private var lastCols = 0
    private var lastRows = 0

    /// Only English is ever typed here. SwiftTerm hardcodes `keyboardType` to
    /// `.default` and doesn't mark it `open`, so a Swift override won't compile —
    /// but UIKit reads the trait by selector, so claiming the selector on this
    /// subclass wins. `.asciiCapable` drops non-Latin keyboards and Emoji from the
    /// switcher; with one Latin keyboard left, iOS hides the globe and emoji keys. (The
    /// compact keyboard has an emoji key of its own, `TerminalKeyboard.Key.emoji`.)
    @objc(keyboardType) var asciiKeyboardType: UIKeyboardType { .asciiCapable }

    /// The compact keyboard took another theme: the host's shortcut bar follows (#642).
    var restyled: (() -> Void)?
    /// Its rows changed what the bar should take: the numpad, Key Size, the size class (#692).
    var rowsChanged: (() -> Void)?

    /// Built on first need, and only on devices that use it.
    private lazy var compactKeyboard: TerminalKeyboard = {
        let kb = TerminalKeyboard()
        kb.target = self
        kb.inputHost = self   // its height then reaches the input host (`inputHost`)
        kb.sendBytes = { [weak self] in self?.send($0) }   // through the host's send, like any key
        kb.restyled = { [weak self] in self?.restyled?() }
        kb.rowsChanged = { [weak self] in self?.rowsChanged?() }
        kb.laidOut = { [weak self] in self?.rowsChanged?() }   // the bar back the frame the keys shrink (#1830)
        kb.allowsNumbersKey = true   // Numbers: Key here too (#692): four taller rows (#1501), the bar as it is
        kb.screenWords = { [weak self] in self.map { TerminalKeyboard.screenWords(in: $0.getTerminal()) } ?? [] }
        kb.moveCaret = { [weak self] in   // the space-bar trackpad: arrow keys, like the bar's
            guard let self else { return }
            self.send(TerminalKeyboard.arrowBytes($0,
                                                  applicationCursor: self.getTerminal().applicationCursor))
        }
        return kb
    }()

    /// Install the compact keyboard where it applies, the system one elsewhere. Runs at
    /// setup, before the keyboard rises, and when a hardware keyboard comes or goes.
    func refreshInputView() {
        let want: UIView? = TerminalKeyboard.appliesHere && !systemKeys ? compactKeyboard : nil
        guard inputView !== want else { return }
        (inputView as? TerminalKeyboard)?.showNumpad(false, animated: false)   // the bar back (#692)
        inputView = want
        if isFirstResponder { reloadInputViews() }
    }

    /// The menu's Next Keyboard (#691): the system's keyboard, till the keyboard next goes down.
    var systemKeys = false

    /// Set while the session is `.failed`: taps and the toolbar toggle can't raise the keyboard.
    var inputLocked = false
    /// The keyboard went, whoever put it away (#3316).
    var resigned: () -> Void = {}
    override func resignFirstResponder() -> Bool {
        let gone = super.resignFirstResponder()
        if gone { resigned() }
        return gone
    }
    override var canBecomeFirstResponder: Bool { !inputLocked && super.canBecomeFirstResponder }

    override func becomeFirstResponder() -> Bool {
        guard !inputLocked else { return false }
        if !isFirstResponder { systemKeys = false }   // a tap while up keeps the system's (#691)
        refreshInputView()
        if let kb = inputView as? TerminalKeyboard {   // every Keyboard setting the extension's takes (#692)
            let settings = KeyboardSettings.current()
            kb.settings = settings
            kb.languages = settings.languages   // English first while on, the language key to switch
            if !settings.languages.contains(kb.layout) { kb.layout = settings.languages[0] }
        }
        return super.becomeFirstResponder()
    }

    override func layoutSubviews() {
        super.layoutSubviews()   // a new size rewraps the lines in here
        let t = getTerminal()
        if t.cols != lastCols || t.rows != lastRows {
            lastCols = t.cols
            lastRows = t.rows
            showPlace()
            onResize?(t.cols, t.rows)
        }
        if !readsUp { place = nil } else if place?.row != lowestRow { takePlace() }
        laidOut?()
    }

    /// #3612: the lowest row shown while the person reads further up, as its text's first line and the cell in it where the
    /// row ends: a rewrap keeps that line object, not its number. Taken after a layout pass, for a later one's new size, and
    /// again only once another row (`row`) is the lowest: turned there and back it is the same one. `top`: the number of `line`.
    private var place: (line: BufferLine, end: Int, row: Int, top: Int)?
    private var lowestRow: Int { let t = getTerminal(); return t.buffer.totalLinesTrimmed + t.buffer.yDisp + t.rows - 1 }

    private func takePlace() {
        let t = getTerminal()
        var row = lowestRow, end = t.cols - 1
        while t.getScrollInvariantLine(row: row)?.isWrapped == true { row -= 1; end += t.cols }
        place = t.getScrollInvariantLine(row: row).map { ($0, end, lowestRow, row) }
    }

    /// The row with that text is the lowest again. SwiftTerm doesn't count the lines a rewrap adds or takes above it, and
    /// goes to the live screen when the text gets shorter than the offset.
    private func showPlace() {
        guard let (line, end, _, top) = place else { return }
        let t = getTerminal(), first = t.buffer.totalLinesTrimmed
        var row = first
        while let l = t.getScrollInvariantLine(row: row), l !== line { row += 1 }
        // #3663: no longer kept: the oldest text is the nearest. SwiftTerm uses a dropped line again for new text, at the
        // live screen, so the object alone does not tell: its old number does.
        guard top >= first, t.getScrollInvariantLine(row: row) != nil else {
            place = nil
            scrollTo(row: 0)
            return
        }
        place?.top = row
        for _ in 0..<(end / t.cols) where t.getScrollInvariantLine(row: row + 1)?.isWrapped == true { row += 1 }
        // Twice (#3646): a new text size rewraps before the scroll view has the new height. The first call sets it, and a
        // shorter one takes the view to the live screen.
        for _ in 0..<2 { scrollTo(row: row + 1 - t.rows - first) }
        place?.row = lowestRow
    }

    /// The person reads further up: there are rows under the ones shown.
    var readsUp: Bool { getTerminal().getScrollInvariantLine(row: lowestRow + 1) != nil }

    /// #2831: dropping the scrollback (ESC[3J, what `clear` sends) shortens the buffer without
    /// SwiftTerm telling the scroll view, which stayed scrolled past the end: a blank screen.
    /// Run after a feed. Stale = the last line the content has room for is not in the buffer.
    /// An update still open (mode 2026) is left alone: SwiftTerm syncs when it ends.
    func followShorterBuffer() {
        let t = getTerminal()
        let cell = caretFrame.height
        guard cell > 0, !t.synchronizedOutputActive else { return }
        let last = Int((contentSize.height / cell).rounded()) - 1
        guard t.getScrollInvariantLine(row: t.buffer.totalLinesTrimmed + last) == nil else { return }
        scrollTo(row: t.buffer.yDisp)   // the size, the offset, and following again when nothing is left below
        setNeedsDisplay()   // an offset already right moves nothing, yet the rows under it changed
    }

    /// SwiftTerm keeps it to itself. Full-screen programs and agents' menus hide the cursor and leave it anywhere.
    private var cursorHidden = false
    override func showCursor(source: Terminal) { super.showCursor(source: source); cursorHidden = false }
    override func hideCursor(source: Terminal) { super.hideCursor(source: source); cursorHidden = true }

    /// The rows under the lowest non-empty one, the cursor's own counted as text (#3612). nil while the person reads
    /// further up, where the live screen doesn't show.
    func emptyRows() -> Int? {
        let t = getTerminal()
        guard !readsUp else { return nil }
        let cursor = cursorHidden ? -1 : t.getCursorLocation().y
        return (0..<t.rows).first { t.rows - 1 - $0 == cursor || t.getLine(row: t.rows - 1 - $0)?.hasAnyContent() == true } ?? max(0, t.rows - 1)
    }

    /// Y (tv-local, pre-transform) of the bottom edge of the lowest non-empty row.
    /// Drives the keyboard lift so the real content bottom — not the empty grid
    /// bottom — clears the keyboard. Handles Claude's input + 3 HUD footer lines
    /// (lifted as a block) and a fresh top-anchored prompt (no lift) identically.
    func bottomY(over empty: Int) -> CGFloat {
        let rows = max(1, getTerminal().rows)
        return CGFloat(max(1, rows - empty)) * (caretFrame.height > 0 ? caretFrame.height : bounds.height / CGFloat(rows))
    }
}

/// SwiftTerm stays out of the shared key core (Sources/Keys): the keyboard extension
/// doesn't link it.
extension TerminalKeyboard {
    /// The lowercase runs of three or more letters in the visible rows and up to
    /// `scrollback` lines above them: what the host hands `screenWords`.
    static func screenWords(in term: Terminal, scrollback: Int = 200) -> Set<String> {
        let first = term.buffer.totalLinesTrimmed
        let top = first + term.buffer.yDisp
        var out = Set<String>()
        for row in max(first, top - scrollback) ..< top + term.rows {
            guard let line = term.getScrollInvariantLine(row: row) else { continue }
            let text = line.translateToString(trimRight: true).lowercased()
            for run in text.utf8.split(whereSeparator: { $0 < 0x61 || $0 > 0x7A }) where run.count >= 3 {
                out.insert(String(decoding: run, as: UTF8.self))
            }
        }
        return out
    }

    /// A trackpad step of `offset` characters as arrow keys: left for negative, right for
    /// positive, in the cursor-key mode the program asked for (DECCKM). Never up or down:
    /// in a shell that's history.
    static func arrowBytes(_ offset: Int, applicationCursor: Bool) -> [UInt8] {
        let key = offset < 0
            ? (applicationCursor ? EscapeSequences.moveLeftApp : EscapeSequences.moveLeftNormal)
            : (applicationCursor ? EscapeSequences.moveRightApp : EscapeSequences.moveRightNormal)
        return Array(repeating: key, count: abs(offset)).flatMap { $0 }
    }
}
