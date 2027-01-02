import Combine
import SwiftUI
import UIKit

// #3720: a page of the Mac that cannot be carried here, as pictures (MacPicture): what the fingers do on it, the bar for a text, and who has
// the page. A picture, a typed text, the title and the site are in memory alone.

/// #3720: where the picture is in the room the screen has for it. Places and ways are in points of the screen, unless it says `page`.
struct PicturePlace: Equatable {
    /// Points of the screen for one dot of the picture.
    static let largest = 2.0

    private(set) var room = CGSize.zero, dots = CGSize.zero
    /// Dots for each point of the page.
    private(set) var scale = 1.0
    private var page: UInt32?
    /// nil: the whole picture.
    private var size: Double?
    /// From the middle of the room to that of the picture.
    private(set) var move = CGVector.zero

    private var whole: Double {
        guard room.width > 0, room.height > 0, dots.width > 0, dots.height > 0 else { return 1 }
        return min(room.width / dots.width, room.height / dots.height, Self.largest)
    }
    var perDot: Double { max(whole, size ?? 0) }
    var isWhole: Bool { size == nil }
    var rect: CGRect {
        let wide = dots.width * perDot, high = dots.height * perDot
        return CGRect(x: (room.width - wide) / 2 + move.dx, y: (room.height - high) / 2 + move.dy, width: wide, height: high)
    }

    /// The next picture. Of another page, or of another size: the whole of it.
    mutating func take(page: UInt32, dots: CGSize, scale: Double) {
        guard page != self.page || dots != self.dots || scale != self.scale else { return }
        (self.page, self.dots, self.scale, size, move) = (page, dots, scale, nil, .zero)
    }

    /// Where the keyboard comes, the width stays: then the size does too, and `spot` of the page stays to be seen.
    mutating func resize(to new: CGSize, spot: CGPoint? = nil) {
        guard new != room, new.width > 0, new.height > 0 else { return }   // no room for a moment while the screen is laid out: no size to keep
        let old = perDot, isSameWidth = new.width == room.width
        room = new
        if isSameWidth { size = old }
        settle()
        guard let spot else { return }
        func way(_ at: Double, _ long: Double) -> Double { let edge = min(24, long / 2); return max(edge, min(at, long - edge)) - at }
        let at = rect.origin, x = at.x + spot.x * scale * perDot, y = at.y + spot.y * scale * perDot
        (move.dx, move.dy) = (move.dx + way(x, room.width), move.dy + way(y, room.height))
        settle()
    }

    /// One finger went `by`: it moves the picture as far as that goes. What is left over is how far the page goes, in its points, to the right
    /// and down.
    mutating func drag(_ by: CGVector) -> CGVector {
        let old = move
        (move.dx, move.dy) = (old.dx + by.dx, old.dy + by.dy)
        settle()
        func rest(_ way: Double, _ done: Double) -> Double { abs(way - done) < 0.01 ? 0 : (done - way) / (perDot * scale) }
        return CGVector(dx: rest(by.dx, move.dx - old.dx), dy: rest(by.dy, move.dy - old.dy))
    }

    /// What is under `at` stays there.
    mutating func pinch(_ factor: Double, at: CGPoint) {
        let old = perDot, new = max(whole, min(old * factor, Self.largest))
        let x = at.x - room.width / 2, y = at.y - room.height / 2
        move = CGVector(dx: x - (x - move.dx) * new / old, dy: y - (y - move.dy) * new / old)
        size = new
        settle()
    }

    /// In points of the page.
    func page(_ at: CGPoint) -> CGPoint {
        let rect = rect
        return CGPoint(x: (at.x - rect.minX) / (perDot * scale), y: (at.y - rect.minY) / (perDot * scale))
    }

    private mutating func settle() {
        if let now = size, now <= whole * 1.000_001 { size = nil }
        func near(_ way: Double, _ long: Double, _ room: Double) -> Double { let most = max(0, (long - room) / 2); return max(-most, min(way, most)) }
        move = CGVector(dx: near(move.dx, dots.width * perDot, room.width), dy: near(move.dy, dots.height * perDot, room.height))
    }
}

extension PageText {
    static func picturesOff(_ mac: String) -> String { "Pictures of pages are off on \(mac)." }

    static func picture(_ trouble: PageTrouble, mac: String, isShown: Bool) -> String {
        switch trouble {
        case .mac(.off): picturesOff(mac)
        case .mac(.noAnswer): "\(mac) gives no picture of this page right now."
        default: line(trouble, mac: mac, port: nil, isShown: isShown)
        }
    }

    /// How an act ended; nil: nothing to say.
    static func word(_ word: PageAnswer.Word, isTaken: Bool, mac: String) -> String? {
        switch word {
        case .done: nil
        case .inUseThere: "You are using this page on \(mac). Try again in a moment."
        case .stale: isTaken ? "Claude just changed this page. It is yours now: look again and tap." : "The page changed. Look again and tap."
        case .later: "This opens a menu on \(mac). Choose it there for now."
        case .busy: "The page is busy. Try again in a moment."
        case .unanswered: "\(mac) did not answer. It may have been done: look before you try again."
        }
    }

    static func kind(_ kind: PageField.Kind) -> String {
        switch kind {
        case .text: "Text"
        case .password: "Password"
        case .email: "Email"
        case .number: "Number"
        }
    }
}

/// #3720: the pictures of one page on the screen, what was typed and not sent, and the question at the end.
@MainActor final class OpenPicture: PageOnScreen {
    enum Answer { case give, keep, cancel }
    /// How long a word stays; how long a page that is going on may be without one; how long Done waits for the Mac.
    static let wordTime = 8.0, flash = 1.0, giveTime = 3.0

    let page: MacPicture
    /// The picture, once `place` knows of it.
    @Published private(set) var shown: MacPicture.Shown?
    /// What stands in the bar. It goes with the field it was typed for, before `kind` does: a password is never there in the clear.
    @Published var text = ""
    /// Of the field on the Mac; nil: no bar.
    @Published private(set) var kind: PageField.Kind?
    /// Counts up when the bar is to have the keyboard.
    @Published private(set) var calls = 0
    @Published private(set) var said: String?
    @Published private(set) var isAsking = false
    /// "Give Back" was chosen: it closes with the Mac's answer, or without.
    @Published private(set) var isLeaving = false
    var place = PicturePlace()

    private let list: () async throws -> [PageBlock], time: PageTime
    /// The list's row as of the page that is there; nil: not known, so no site is named.
    @Published private var row: PageBlock?
    @Published private var isFlashOver = false
    private var number: UInt32?, hasMark = false, isGiven = false
    /// Where the finger went down, in points of the page, and on which picture.
    private var finger: (at: CGPoint, n: UInt32)?
    /// Of the last tap.
    private var spot: CGPoint?
    private var watches: Set<AnyCancellable> = []
    private var asks, word, flashes, leaving: Task<Void, Never>?

    init(_ block: PageBlock, mac: String, page: MacPicture, center: NotificationCenter = .default,
         isActive: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }, time: PageTime = PageTime(),
         list: @escaping () async throws -> [PageBlock]) {
        (self.page, self.list, self.time) = (page, list, time)
        super.init(block, mac: mac, center: center, isActive: isActive)
        row = block
        // Each of these tells before it changes, and gives what it will be.
        page.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &watches)
        page.$picture.dropFirst().sink { [weak self] in self?.took($0) }.store(in: &watches)
        page.$field.dropFirst().sink { [weak self] in self?.took($0) }.store(in: &watches)
        page.$word.dropFirst().sink { [weak self] in self?.took($0) }.store(in: &watches)
        page.$trouble.dropFirst().sink { [weak self] in self?.took($0) }.store(in: &watches)
        page.$isActing.dropFirst().sink { [weak self] _ in DispatchQueue.main.async { self?.goOnLeaving() } }.store(in: &watches)
    }

    deinit { [asks, word, flashes, leaving].forEach { $0?.cancel() } }

    // MARK: The app comes and goes

    override func covers() {
        isAsking = false
        super.covers()
    }

    override func leaves() { page.leave() }
    override func front() { if page.state == .closed { page.open() } else { page.comeBack() } }

    override func ends() {
        [asks, word, flashes, leaving].forEach { $0?.cancel() }
        (isAsking, said) = (false, nil)
        page.close()
    }

    // MARK: What the Mac says

    private func took(_ new: MacPicture.Shown?) {
        defer { shown = new }
        guard let new else { return }
        place.take(page: new.page, dots: CGSize(width: new.image.width, height: new.image.height), scale: new.scale)
        guard new.page != number else { return }
        (number, spot, row) = (new.page, nil, nil)   // a picture carries no address, and the one that was listed can be of the page before
        asks?.cancel()
        asks = Task { [weak self, list, id = block.id] in
            let now = try? await list().first { $0.id == id }
            if !Task.isCancelled { self?.row = now }
        }
    }

    private func took(_ field: PageField?) {
        if field?.kind != kind { (text, kind) = ("", field?.kind) }
        if field?.mark != nil, !hasMark { calls += 1 }
        hasMark = field?.mark != nil
    }

    private func took(_ new: PageAnswer.Word?) {
        word?.cancel()
        said = new.flatMap { PageText.word($0, isTaken: page.isStaleTaken, mac: mac) }
        guard said != nil else { return }
        word = Task { [weak self, time] in
            guard (try? await time.nap(Self.wordTime)) != nil, !Task.isCancelled else { return }
            self?.said = nil
        }
    }

    private func took(_ trouble: PageTrouble?) {
        guard case .mac(.noPage)? = trouble else {
            flashes?.cancel()
            (flashes, isFlashOver) = (nil, false)
            return
        }
        guard flashes == nil else { return }
        flashes = Task { [weak self, time] in
            guard (try? await time.nap(Self.flash)) != nil, !Task.isCancelled else { return }
            self?.isFlashOver = true
        }
    }

    // MARK: What the screen shows

    var title: String { row.map(PageText.title) ?? "Page" }
    var site: String { [row?.spot?.text, "Page from \(mac)"].compactMap { $0 }.joined(separator: " · ") }
    /// Of the picture, as VoiceOver says it.
    var spoken: String { "Picture of the page \(title). VoiceOver cannot read this page here yet." }
    var trouble: String? {
        guard let trouble = page.trouble else { return nil }
        // It comes for a moment too while a page goes on to the next.
        if case .mac(.noPage) = trouble, !isFlashOver, page.state != .failed { return nil }
        return PageText.picture(trouble, mac: mac, isShown: page.state == .shown)
    }
    var hasPage: Bool { page.isTaken && page.state == .shown }
    /// Until the Mac has answered nothing can be sent.
    var canType: Bool { page.field?.mark != nil && !page.isActing }

    // MARK: Fingers

    /// `n`: the picture that is on the screen now.
    func down(at: CGPoint, n: UInt32) { finger = (place.page(at), n) }

    func tapped() {
        guard let finger else { return }
        if page.tap(at: finger.at, n: finger.n) { spot = finger.at }
    }

    func dragged(_ by: CGVector, at: CGPoint) {
        let rest = place.drag(by)
        if rest != .zero { page.scroll(by: rest, at: place.page(at)) }
    }

    /// With the bar there the keyboard takes room: what was tapped stays to be seen.
    func resized(_ room: CGSize) { place.resize(to: room, spot: kind == nil ? nil : spot) }

    // MARK: Text, and who has the page

    func send() { if page.type(text) { text = "" } }
    func press(_ key: PageAct.Key) { page.press(key) }
    func give() { page.give() }
    func remedied() { if !isClosed { page.open() } }

    func done() {
        if hasPage, canAsk, !isLeaving { isAsking = true } else { close() }
    }

    func answered(_ answer: Answer) {
        guard isAsking else { return }
        isAsking = false
        switch answer {
        case .cancel: return
        case .keep: close()
        case .give:
            isLeaving = true
            leaving = Task { [weak self, time] in
                guard (try? await time.nap(Self.giveTime)) != nil, !Task.isCancelled else { return }
                self?.close()
            }
            goOnLeaving()
        }
    }

    /// What ran before is waited for, then the `give` itself. One that cannot be sent is not waited for.
    private func goOnLeaving() {
        guard isLeaving, !isClosed, !page.isActing else { return }
        if !isGiven, page.give() { isGiven = true } else { close() }
    }
}

// MARK: The views

struct PictureScreen: View {
    @ObservedObject var open: OpenPicture
    @Environment(\.verticalSizeClass) private var tall
    private var page: MacPicture { open.page }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if page.state != .failed { lines }
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
                if let kind = open.kind { bar(kind) }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { PageTop(title: open.title, site: open.site) { open.done() } }
            .toolbarBackground(.visible, for: .navigationBar)
        }
        .tells(open.trouble).tells(open.said).tells(open.hasPage ? Self.taken : nil)
        .alert("Give the page back to Claude?", isPresented: Binding(get: { open.isAsking }, set: { _ in })) {
            Button("Give Back") { open.answered(.give) }
            Button("Keep It") { open.answered(.keep) }
            Button("Cancel", role: .cancel) { open.answered(.cancel) }
        }
    }

    private static let taken = "You have this page. Claude waits."

    @ViewBuilder private var lines: some View {
        if let trouble = open.trouble { PageLine(trouble, "exclamationmark.triangle") { Button("Try Again") { open.remedied() } } }
        if let said = open.said { PageLine(said, "info.circle") {} }
        if open.hasPage {
            PageLine(Self.taken, "hand.tap") { Button("Give Back to Claude") { open.give() }.disabled(page.isActing || open.isLeaving) }
        }
    }

    @ViewBuilder private var content: some View {
        if page.state == .failed {
            PageFailed(text: open.trouble, remedy: "Try Again") { open.remedied() }
        } else if open.shown != nil {
            PictureHolder(open: open, isDim: open.trouble != nil, spoken: open.spoken)
        } else {
            ProgressView("Opening…")
        }
    }

    private func bar(_ kind: PageField.Kind) -> some View {
        // One row where the screen is low: the picture needs the rest.
        let rows = tall == .compact ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 0))
        return VStack(spacing: 0) {
            Divider()
            rows {
                HStack(spacing: 0) {
                    key(.enter, "Return") { Image(systemName: "return") }
                    key(.tab, "Tab") { Text("Tab") }
                    key(.escape, "Escape") { Text("Esc") }
                    key(.backspace, "Delete") { Image(systemName: "delete.left") }
                    key(.left, "Left") { Image(systemName: "arrow.left") }
                    key(.up, "Up") { Image(systemName: "arrow.up") }
                    key(.down, "Down") { Image(systemName: "arrow.down") }
                    key(.right, "Right") { Image(systemName: "arrow.right") }
                }
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                HStack(spacing: 8) {
                    Text(PageText.kind(kind)).font(.footnote.weight(.semibold)).foregroundStyle(.secondary).fixedSize().accessibilityHidden(true)
                    PictureInput(open: open).fixedSize(horizontal: false, vertical: true)
                    Button("Send") { open.send() }.disabled(!open.canType || open.text.isEmpty).fixedSize()
                }
                .frame(minHeight: 44)
            }
            .padding(.horizontal, 12)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        }
        .background(.bar)
    }

    private func key(_ key: PageAct.Key, _ name: String, @ViewBuilder _ face: () -> some View) -> some View {
        Button { open.press(key) } label: { face().font(.callout).frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle()) }
            .disabled(!open.canType).accessibilityLabel(Text(verbatim: name))
    }
}

private struct PictureHolder: UIViewRepresentable {
    let open: OpenPicture, isDim: Bool, spoken: String

    func makeUIView(context: Context) -> PictureView { PictureView(open) }

    func updateUIView(_ view: PictureView, context: Context) {
        view.image.alpha = isDim ? 0.4 : 1
        view.accessibilityLabel = spoken
    }
}

/// The picture and the fingers on it. It hears of a picture, and of its end, at once and not with the next drawing of the screen.
final class PictureView: UIView {
    let image = UIImageView()
    private let open: OpenPicture
    /// Of the picture that is in `image`.
    private var number: UInt32 = 0
    private var watch: AnyCancellable?

    init(_ open: OpenPicture) {
        self.open = open
        super.init(frame: .zero)
        clipsToBounds = true
        backgroundColor = .secondarySystemBackground   // a white page ends somewhere
        isAccessibilityElement = true
        accessibilityTraits = .image
        image.contentMode = .scaleToFill
        addSubview(image)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
        pan.maximumNumberOfTouches = 1
        addGestureRecognizer(pan)
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched)))
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        watch = open.$shown.sink { [weak self] new in
            self?.image.image = new.map { UIImage(cgImage: $0.image) }
            self?.number = new?.number ?? 0
            self?.setNeedsLayout()
        }
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        open.resized(bounds.size)
        image.frame = open.place.rect
    }

    /// VoiceOver's double tap would press whatever is in the middle of the page.
    override func accessibilityActivate() -> Bool { true }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        if let touch = touches.first { open.down(at: touch.location(in: self), n: number) }
    }

    @objc func tapped(_ tap: UITapGestureRecognizer) { if tap.state == .ended { open.tapped() } }

    @objc func panned(_ pan: UIPanGestureRecognizer) {
        guard pan.state == .began || pan.state == .changed else { return }
        let way = pan.translation(in: self)
        pan.setTranslation(.zero, in: self)
        open.dragged(CGVector(dx: way.x, dy: way.y), at: pan.location(in: self))
        setNeedsLayout()
    }

    @objc func pinched(_ pinch: UIPinchGestureRecognizer) {
        guard pinch.state == .began || pinch.state == .changed else { return }
        open.place.pinch(pinch.scale, at: pinch.location(in: self))
        pinch.scale = 1
        setNeedsLayout()
    }
}

private struct PictureInput: UIViewRepresentable {
    let open: OpenPicture

    func makeUIView(context: Context) -> PictureField { PictureField(open) }
    func updateUIView(_ field: PictureField, context: Context) {}
}

/// #3720: where a text for the page is typed: nothing in iOS corrects, learns or keeps it, as far as a field can say so. It follows `text` and
/// `kind` at once: what was thrown away is not there any more when the field gets another kind, or when the next key comes.
final class PictureField: UITextField, UITextFieldDelegate {
    private let open: OpenPicture
    private var watches: Set<AnyCancellable> = []

    init(_ open: OpenPicture) {
        self.open = open
        super.init(frame: .zero)
        borderStyle = .roundedRect
        font = .preferredFont(forTextStyle: .body)
        adjustsFontForContentSizeCategory = true
        returnKeyType = .send
        (autocorrectionType, spellCheckingType, autocapitalizationType) = (.no, .no, .none)
        (smartQuotesType, smartDashesType, smartInsertDeleteType, inlinePredictionType) = (.no, .no, .no, .no)
        if #available(iOS 18, *) { (writingToolsBehavior, mathExpressionCompletionType) = (.none, .no) }
        if #available(iOS 27, *) { grammarCheckingType = .no }
        textContentType = nil   // none that iOS would fill, or offer to save
        delegate = self
        addTarget(self, action: #selector(edited), for: .editingChanged)
        open.$text.sink { [weak self] in if self?.text != $0 { self?.text = $0 } }.store(in: &watches)
        // Without a field it gives the keyboard up itself: taken away while the app is in the back, iOS leaves the secure one on the screen.
        open.$kind.sink { [weak self] in if let kind = $0 { self?.take(kind) } else { self?.resignFirstResponder() } }.store(in: &watches)
        open.$calls.dropFirst().sink { [weak self] _ in self?.becomeFirstResponder() }.store(in: &watches)
    }

    required init?(coder: NSCoder) { nil }

    /// What was thrown away does not come back with a shake.
    override var undoManager: UndoManager? { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { becomeFirstResponder() }
    }

    private func take(_ kind: PageField.Kind) {
        isSecureTextEntry = kind == .password
        keyboardType = switch kind {
        case .email: .emailAddress
        case .number: .numbersAndPunctuation   // with a minus, and a Return
        case .text, .password: .default
        }
        accessibilityLabel = PageText.kind(kind)
        reloadInputViews()
    }

    @objc private func edited() { open.text = text ?? "" }

    /// Of a real keyboard too. The page gets the text and no Return.
    func textFieldShouldReturn(_ field: UITextField) -> Bool {
        open.send()
        return false
    }
}
