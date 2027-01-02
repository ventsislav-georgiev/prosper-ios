import CoreGraphics
import Foundation
import Network

/// #3521: one page of a Mac as pictures, for a page that cannot be carried here. The screen calls `open`, `leave` (the app went to the back),
/// `comeBack` and `close` as of a MacPage, shows `picture`, and says what the person does on it. An act is sent once, whatever comes of it;
/// each says whether it was sent at all.
@MainActor final class MacPicture: ObservableObject {
    struct Shown {
        let image: CGImage
        /// What `tap` takes.
        let number: UInt32
        /// Another number: another page, or the same one loaded anew.
        let page: UInt32
        /// Dots for each point of the page.
        let scale: Double
        /// Of the part that is seen, and how far it is scrolled, in points of the page.
        let size: CGSize, scroll: CGPoint
    }

    /// For a reply: the Mac says `same` after 20 s, and an act there can take some seconds.
    static let lookTime = 30.0, actTime = 15.0
    /// A `same` that comes sooner than this is not asked after at once: two that look at one page would answer each other without end.
    static let pause = 1.0

    /// `shown` as long as a picture is here, also while the Mac is asked anew; then `trouble` says why.
    @Published private(set) var state = MacPage.State.closed
    @Published private(set) var trouble: PageTrouble?
    @Published private(set) var picture: Shown?
    /// The person has the page, not the agent.
    @Published private(set) var isTaken: Bool
    @Published private(set) var field: PageField?
    /// Until its answer nothing but a scroll is taken.
    @Published private(set) var isActing = false
    /// How the last act of the person ended, when it was not done.
    @Published private(set) var word: PageAnswer.Word?
    /// #3720: with `stale`: the same answer said that the person has the page now.
    private(set) var isStaleTaken = false

    private let block: PageBlock, session: String, transport: ProsperTransport
    private let time: PageTime, waits = BackoffPolicy(), rand: () -> Double
    private var life: Task<Void, Never>?
    private var conn: NWConnection?
    /// The ends of the time for the `look` and for the act that wait.
    private var looking, acting: Task<Void, Never>?
    private var asked: ContinuousClock.Instant?
    /// Whether the act that runs asks where the focus is afterwards.
    private var movesFocus = false
    /// What was scrolled while an act ran.
    private var rest: (at: CGPoint, by: CGVector)?
    /// The number of the page.
    private var page: UInt32?

    /// `block` is a row of the Mac's list: nothing else names a page there.
    init(_ block: PageBlock, session: String, transport: ProsperTransport, time: PageTime = PageTime(), rand: @escaping () -> Double = { .random(in: 0..<1) }) {
        (self.block, self.session, self.transport, self.time, self.rand) = (block, session, transport, time, rand)
        isTaken = block.isTaken
    }

    /// The screen forgot `close`.
    deinit {
        life?.cancel()
        looking?.cancel()
        acting?.cancel()
        conn?.cancel()
    }

    // MARK: What the screen calls

    /// Also when the person does not want to wait for the next try.
    func open() {
        guard state != .opening && state != .shown || trouble != nil else { return }
        stop()
        (state, trouble) = (picture == nil ? .opening : .shown, nil)
        life = Task { [weak self, transport, time, waits, rand] in
            var tries = 0
            while !Task.isCancelled {
                var gave = false
                do {
                    let conn = try await transport.pictures()
                    guard !Task.isCancelled else { return conn.cancel() }
                    self?.began(conn)
                    var buf = Data()
                    while true {
                        let frame = try await FrameCodec.read(from: conn, &buf, max: PictureWire.longest)
                        try Task.checkCancellation()
                        if try await self?.took(frame) == true { gave = true }
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    tries = gave ? 2 : tries + 1   // not 1, which waits for nothing: a Mac may give a picture and hang up each time
                    guard self?.lost(error, isLast: tries > waits.maxAttempts) == true else { return }
                }
                try? await time.nap(waits.delay(attempt: tries, rand: rand()))
            }
        }
    }

    /// The app went to the back.
    func leave() {
        guard state != .closed else { return }
        stop()
        (state, trouble, picture, page) = (.away, nil, nil, nil)
    }

    /// The app is in front again.
    func comeBack() { if state == .away { open() } }

    /// The person closed it.
    func close() {
        stop()
        (state, trouble, picture, page, word) = (.closed, nil, nil, nil, nil)
    }

    /// `at` in points of the page; `n`: the number of the picture that was on the screen when the finger went down.
    @discardableResult func tap(at: CGPoint, n: UInt32) -> Bool {
        guard n != 0, let picture, CGRect(origin: .zero, size: picture.size).contains(at) else { return false }
        return send(.tap(at), n: n)
    }

    /// How far the page goes to the right and down. While an act runs it is added up, and goes as one after it.
    @discardableResult func scroll(by: CGVector, at: CGPoint) -> Bool {
        guard conn != nil, let picture, [by.dx, by.dy, at.x, at.y].allSatisfy(\.isFinite) else { return false }
        func near(_ way: Double) -> Double { max(-PageAct.farthest, min(way, PageAct.farthest)) }
        let sum = CGVector(dx: near((rest?.by.dx ?? 0) + by.dx), dy: near((rest?.by.dy ?? 0) + by.dy))
        // The finger may be beside the page by now; the Mac takes no place that is.
        rest = (CGPoint(x: max(0, min(at.x, picture.size.width - 1)), y: max(0, min(at.y, picture.size.height - 1))), sum)
        if isActing { return true }
        word = nil
        return scrollOn()
    }

    /// Into the field whose mark the newest answer gave. False: it went nowhere, and is not kept here.
    @discardableResult func type(_ text: String) -> Bool {
        guard let mark = field?.mark, !text.isEmpty, text.utf8.count <= PageAct.longestText else { return false }
        return send(.text(text, mark: mark))
    }

    @discardableResult func press(_ key: PageAct.Key) -> Bool {
        guard let mark = field?.mark else { return false }
        return send(.key(key, mark: mark))
    }

    /// The page is the agent's again.
    @discardableResult func give() -> Bool { send(.give) }

    // MARK: The connection

    /// Nothing of before is asked for or waited for any more.
    private func stop() {
        life?.cancel()
        life = nil
        cut()
    }

    private func cut() {
        conn?.cancel()
        looking?.cancel()
        (conn, looking) = (nil, nil)
        if isActing { ended(PageAnswer(.unanswered)) }   // with `rest`, which nothing takes now
        field = nil
    }

    /// From 0: a new connection gets the newest picture at once, and with it `trouble` ends.
    private func began(_ new: NWConnection) {
        conn = new
        look(after: 0)
    }

    private func look(after number: UInt32, pause: Double = 0) {
        guard let conn, let request = try? PictureWire.look(session, block.id, after: number) else { return }
        looking?.cancel()
        looking = Task { [weak self, time] in
            if pause > 0 { try? await time.nap(pause) }
            guard !Task.isCancelled else { return }
            self?.asked = time.now()
            conn.send(content: request, completion: .contentProcessed { _ in })
            guard (try? await time.nap(Self.lookTime)) != nil, !Task.isCancelled else { return }
            conn.cancel()
        }
    }

    /// True: a picture came.
    private func took(_ frame: (type: UInt8, payload: Data)) async throws -> Bool {
        let reply: PictureWire.Reply
        do { reply = try PictureWire.reply(frame) } catch PageTrouble.mac(.busy) where isActing {
            ended(PageAnswer(.busy))   // the one refusal after which the connection goes on
            return false
        }
        switch reply {
        case .act(let answer):
            guard isActing else { throw PageTrouble.mac(.unreadable) }
            ended(answer)
            return false
        case .same:
            trouble = nil
            let isSoon = asked.map { $0.duration(to: time.now()) < .seconds(Self.pause) } ?? true
            look(after: picture?.number ?? 0, pause: isSoon ? Self.pause : 0)
            return false
        case .picture(let new):
            if new.page != page { (page, field, rest) = (new.page, nil, nil) }   // before the picture is there: no text goes to another page
            guard let image = await Task.detached(priority: .userInitiated, operation: { new.image() }).value else { throw PageTrouble.mac(.unreadable) }
            try Task.checkCancellation()
            picture = Shown(image: image, number: new.number, page: new.page, scale: new.scale,
                            size: CGSize(width: Double(new.width) / new.scale, height: Double(new.height) / new.scale), scroll: new.scroll)
            (state, trouble) = (.shown, nil)
            look(after: new.number)
            return true
        }
    }

    /// False: it is not asked again by itself.
    private func lost(_ error: any Error, isLast: Bool) -> Bool {
        let wasActing = isActing
        cut()
        switch error {
        case PageTrouble.mac(.badRequest) where wasActing:
            trouble = nil   // the page is smaller by now, say; `word` tells it
        case PageTrouble.mac(.noPage), PageTrouble.mac(.noAnswer), PageTrouble.mac(.full), PageTrouble.mac(.busy):
            trouble = error as? PageTrouble   // also while the next page loads
        case TransportError.protocolError(let why) where why != FrameCodec.closedEarly:
            (trouble, picture, state) = (.mac(.unreadable), nil, .failed)
            return false
        case let why as PageTrouble:
            (trouble, picture, state) = (why, nil, .failed)
            return false
        default: trouble = .link(error)
        }
        if isLast { state = .failed }
        return !isLast
    }

    // MARK: The acts

    private func scrollOn() -> Bool {
        guard let (at, by) = rest else { return false }
        rest = nil
        return by != .zero && send(.scroll(at, by: by), isNew: false)
    }

    private func send(_ act: PageAct, n: UInt32? = nil, isNew: Bool = true) -> Bool {
        guard let conn, !isActing, let n = n ?? picture?.number, let request = try? PictureWire.act(session, block.id, n: n, act) else { return false }
        switch act {
        case .tap, .key, .give: movesFocus = true
        case .scroll, .text: movesFocus = false
        }
        // The moment it is sent, not when it is answered: what is typed now must not go where the focus was.
        if movesFocus { field?.mark = nil }
        if isNew { word = nil }
        isActing = true
        conn.send(content: request, completion: .contentProcessed { _ in })
        acting = Task { [time] in
            guard (try? await time.nap(Self.actTime)) != nil, !Task.isCancelled else { return }
            conn.cancel()   // so that a late reply is not taken for that of the next act
        }
        return true
    }

    private func ended(_ answer: PageAnswer) {
        acting?.cancel()
        (acting, isActing) = (nil, false)
        if let taken = answer.taken { isTaken = taken }
        isStaleTaken = answer.word == .stale && answer.taken == true
        if movesFocus || answer.word == .stale || answer.word == .unanswered { field = answer.field }
        if answer.word != .done { word = answer.word }
        _ = scrollOn()
    }
}
