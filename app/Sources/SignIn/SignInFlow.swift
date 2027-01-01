import Foundation

/// #3583: what the screen shows of the sign-in that is under way.
struct SignInShown: Equatable, Sendable, PasskeyPrivate {
    enum Step: Sendable {
        /// The Mac has its turn.
        case waiting
        /// Card 2: Sign In, Refuse. After a try that gave nothing it is the same card with another text.
        case question
        case safari
        /// The answer is on its way.
        case sending
        case signedIn
        case over
    }
    enum Text: Equatable, Sendable {
        case of(SignInText)
        /// The Mac did not answer. It is tried again.
        case noReply
        /// The sheet was closed, or there is no passkey.
        case noAnswer
        /// The person is back, and there is no sign of the extension.
        case noExtension
        /// The keychain took nothing, so Safari was not opened.
        case notStored
    }

    let step: Step, text: Text
    /// The names of the target and of the Mac.
    let target: String, mac: String
    /// The host that asks for the passkey. Also when it was refused.
    let host: String?

    var sizes: KeyValuePairs<String, Int> { ["host": host?.utf8.count ?? 0] }
}

/// #3583: the course of one sign-in, from "Open" to its end. One at a time on this phone. It writes no log.
///
/// Two loops run beside each other: `listen` asks the Mac how it stands, and `watch` looks for the answer of Safari while a question is
/// open. An answer goes over a connection of its own, as the other one may stand in a `wait`.
@MainActor final class SignInFlow: ObservableObject {
    @Published private(set) var shown: SignInShown?

    private let macs: any SignInMacs, handover: any SignInHandover, records: any SignInRecords
    private let openSafari: @MainActor (URL) -> Void
    private let now: @MainActor () -> ContinuousClock.Instant, date: @MainActor () -> Date
    private let nap: @MainActor (Duration) async -> Void
    private let known: [String: String]

    private var run: Run?
    /// Every `q` that is over: answered, refused, past its end, or replaced. Nothing is given or taken for it any more.
    private var closed: Set<String> = []

    private static let look: Duration = .milliseconds(500), again: Duration = .seconds(2), refusals = 5

    /// One sign-in. Whoever waited for something looks at `isOver` and at the question again before it goes on.
    private final class Run {
        let mac: String, macName: String, id: String, target: SignInTarget
        var isOver = false
        /// The Mac has our `open`.
        var isOpened = false
        var seen: Int?
        var question: (sent: PasskeyAsk.Sent, ask: PasskeyAsk, end: SignInEnd)?
        /// The extension may have the question.
        var isAsked = false
        var answer: PasskeyAnswer?
        var link: (any SignInLink)?, answerLink: (any SignInLink)?

        init(mac: String, macName: String, id: String, target: SignInTarget) {
            (self.mac, self.macName, self.id, self.target) = (mac, macName, id, target)
        }
    }

    /// `known` is another table in tests only.
    init(macs: any SignInMacs, handover: any SignInHandover, records: any SignInRecords, openSafari: @escaping @MainActor (URL) -> Void,
         now: @escaping @MainActor () -> ContinuousClock.Instant = { .now }, date: @escaping @MainActor () -> Date = { Date() },
         nap: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0, clock: .continuous) },
         known: [String: String] = PasskeyAsk.passkeyHosts) {
        (self.macs, self.handover, self.records, self.openSafari) = (macs, handover, records, openSafari)
        (self.now, self.date, self.nap, self.known) = (now, date, nap, known)
    }

    /// #3586: the sign-in that goes on, by the hash of its Mac and its id.
    var underWay: (mac: String, id: String)? { run.flatMap { $0.isOver ? nil : ($0.mac, $0.id) } }

    /// #3636: the question that is open now, for card 2.
    var ask: PasskeyAsk? { run?.question?.ask }

    // MARK: what the person and iOS do

    /// "Open" on card 1. `mac`: the hash of its key that the person confirmed. False: another sign-in comes first.
    func open(_ id: String, _ target: SignInTarget, mac: String, macName: String) -> Bool {
        guard run?.isOver != false else { return false }
        let run = Run(mac: mac, macName: macName, id: id, target: target)
        self.run = run
        show(run, .waiting, .of(.waiting))
        Task { await listen(run) }
        return true
    }

    /// "Sign In" on card 2, and "Try Again".
    func signIn() {
        guard let run, !run.isOver, shown?.step == .question else { return }
        look(run)   // it may be over, or the answer came after all
        guard !run.isOver, run.answer == nil, let (sent, ask, end) = run.question, let page = URL(string: "https://\(ask.host)/robots.txt") else { return }
        let record = SignInRecord(mac: run.mac, macName: run.macName, id: run.id, target: run.target.raw, sent: sent, end: end)
        run.isAsked = records.write(record) && handover.write(ask, end: end, mac: run.macName)
        guard run.isAsked else {
            erase()
            return show(run, .question, .notStored)
        }
        show(run, .safari, .of(.question))
        openSafari(page)
    }

    /// "Refuse" and "Stop", also while an answer is on its way.
    func refuse(_ quiet: SignInRequest.Quiet) {
        if let run, !run.isOver { end(run, .refuse(id: run.id, quiet), .refused) }
    }

    /// "I Have No Passkey Here".
    func hasNoPasskey() {
        if let run, !run.isOver, run.answer == nil, let ask = run.question?.ask { end(run, .cannot(id: run.id, q: ask.q, .noPasskey), .noPasskey) }
    }

    /// #3586: the person has read how it ended.
    func done() {
        if underWay == nil { shown = nil }
    }

    /// At every start of the app, every time it comes to the front, and when the phone is unlocked.
    func returned() {
        guard let run, !run.isOver else { return resume() }
        // After a sleep they are dead, and nobody would say so before the time limit.
        run.link?.close()
        run.answerLink?.close()
        // An erase can fail. Nothing in the keychains is for the question that is open now, if any: what lies there is over.
        if !run.isAsked { erase() } else if run.answer != nil { handover.erase() }
        back(run)
    }

    // MARK: start and return

    /// iOS may have ended the app in the middle. What is over is erased, and so is what an earlier erase has left.
    private func resume() {
        let record: SignInRecord
        switch records.read() {
        case .refused: return
        case .nothing: return handover.erase()
        case .found(let found): record = found
        }
        guard !record.end.isOver(at: now(), date: date()), let target = try? SignInTarget(record.target, for: record.target.name),
              let ask = try? PasskeyAsk(record.sent, for: target, end: record.end.end, at: now(), known: known), !closed.contains(ask.q) else { return erase() }
        let run = Run(mac: record.mac, macName: record.macName, id: record.id, target: target)
        (run.isOpened, run.isAsked, run.question) = (true, true, (record.sent, ask, record.end))
        self.run = run
        show(run, .safari, .of(.question))
        if let answer = record.answer.flatMap({ try? PasskeyAnswer($0, for: ask, at: now()) }) {
            handover.erase()
            go(run, answer)
        }
        back(run)
        Task { await listen(run) }
        Task { await watch(run, ask.q) }
    }

    /// The person is back from Safari.
    private func back(_ run: Run) {
        let left = look(run)
        guard !run.isOver, shown?.step == .safari else { return }
        switch left {
        case .nothing?: show(run, .question, .noExtension)
        case .found?: show(run, .question, .noAnswer)
        case .refused?, nil: break
        }
    }

    // MARK: Safari

    private func watch(_ run: Run, _ q: String) async {
        while !run.isOver, run.question?.ask.q == q {
            look(run)
            await nap(Self.look)
        }
    }

    /// Ends the question when its time is over, else takes the answer when one is there.
    @discardableResult private func look(_ run: Run) -> SignInRead<SignInHanded>? {
        guard let (sent, ask, end) = run.question else { return nil }
        guard !end.isOver(at: now(), date: date()) else {
            if run.answer == nil {
                finish(run, .over, .of(.timedOut))
            } else {   // the Mac may have it and has the last word
                close(run)
                show(run, .waiting, .of(.sent))
            }
            return nil
        }
        guard run.isAsked, run.answer == nil else { return nil }
        let left = handover.read()
        guard case .found(let handed) = left else { return left }
        switch handed {
        case .ran: break
        case .noAnswer: if shown?.step == .safari { show(run, .question, .noAnswer) }
        case .answer(let q, let raw):
            guard q == ask.q else { break }   // of an older question
            guard let answer = try? PasskeyAnswer(raw, for: ask, at: now()) else {
                run.isAsked = false
                erase()
                show(run, .question, .of(.answerDoesNotFit))
                break
            }
            // In this order: whenever iOS ends the app, the answer is in one place at least, and it is never taken as a new one. When
            // the record cannot be written the answer stays where it is until the next look.
            let record = SignInRecord(mac: run.mac, macName: run.macName, id: run.id, target: run.target.raw, sent: sent, end: end, answer: answer.raw)
            guard records.write(record) else { break }
            handover.erase()
            go(run, answer)
        }
        return left
    }

    // MARK: the Mac

    private func go(_ run: Run, _ answer: PasskeyAnswer) {
        run.answer = answer
        show(run, .sending, .of(.sent))
        Task { await send(answer, run) }
    }

    /// The same bytes on a new connection, until the Mac has said something to them or they are over.
    private func send(_ answer: PasskeyAnswer, _ run: Run) async {
        func counts() -> Bool {
            guard !run.isOver, run.answer?.q == answer.q, let end = run.question?.end else { return false }
            return !end.isOver(at: now(), date: date())
        }
        while counts() {
            do {
                let link = try await macs.connect(to: run.mac)
                defer { link.close() }
                guard counts() else { return }
                run.answerLink = link
                let status = try await ask(.answer(id: run.id, answer), run, on: link)
                guard counts() else { return }
                return answered(run, status)
            } catch {
                guard counts() else { return }
                switch Self.lasting(error) {
                case nil:
                    show(run, .sending, .noReply)
                    await nap(Self.again)
                case let refusal? where refusal.code == .gone:   // this question is over; `listen` hears whether all of it is
                    close(run)
                    return show(run, .waiting, .of(.onItsWay))
                case let refusal?: return finish(run, .over, .of(refusal.text))
                }
            }
        }
    }

    private func listen(_ run: Run) async {
        while !run.isOver {
            do {
                if run.link == nil {
                    let link = try await macs.connect(to: run.mac)
                    guard !run.isOver else { return link.close() }
                    run.link = link
                }
                guard let link = run.link else { continue }
                let isWait = run.isOpened
                let status = try await ask(isWait ? .wait(id: run.id, seen: run.seen) : .open(id: run.id, run.target), run, on: link)
                guard !run.isOver else { return }
                run.isOpened = true
                guard isWait else {
                    settle(run, status)
                    continue
                }
                run.seen = status.n
                if status.state == .question {
                    heard(run, status.question ?? .init(nil))
                } else {   // the page has its answer or asks no more
                    answered(run, status)
                }
            } catch {
                guard !run.isOver else { return }
                let refusal = Self.lasting(error)
                if let refusal { return finish(run, .over, .of(refusal.text)) }
                run.link?.close()
                (run.link, run.seen) = (nil, nil)
                if shown?.step == .waiting { show(run, .waiting, (error as? SignInRefusal)?.code == .busy ? .of(.busy) : .noReply) }
                await nap(Self.again)
            }
        }
    }

    /// Each `wait` brings the same question again. Only a new `q` is a new one, with an end of its own.
    private func heard(_ run: Run, _ sent: PasskeyAsk.Sent) {
        let q = PasskeyAsk.question(sent.q)
        if let q, q == run.question?.ask.q || closed.contains(q) { return }
        close(run)
        let limit = SignInEnd(end: PasskeyEnd(until: sent.until, arrived: now(), date: date()), arrived: date())
        do throws(PasskeyAsk.Refusal) {
            let ask = try PasskeyAsk(sent, for: run.target, end: limit.end, at: now(), known: known)
            run.question = (sent, ask, limit)
            show(run, .question, .of(.question))
            Task { await watch(run, ask.q) }
        } catch {
            let isSite = error != .hostNotListed && error != .hostNotKnown
            let no: SignInRequest = if let q, !isSite { .cannot(id: run.id, q: q, .notASite) } else { .refuse(id: run.id, .short) }
            end(run, no, error.text, host: sent.origin.flatMap(PasskeyAsk.host))
        }
    }

    /// Every request goes through here. The key is looked at right before the bytes go, and again when the reply is there.
    private func ask(_ request: SignInRequest, _ run: Run, on link: any SignInLink) async throws -> SignInStatus {
        try check(link, run)
        let reply = try await link.send(request)
        try check(link, run)
        return try SignInWire.status(reply.type, reply.payload, of: run.id)
    }

    private func check(_ link: any SignInLink, _ run: Run) throws {
        switch link.key {
        case .confirmed(run.mac): break
        case .unreadable: throw SignInRefusal(.unreadable)
        default: throw SignInRefusal(.off, why: "other_key")
        }
    }

    /// nil: it is worth another try.
    private static func lasting(_ error: any Error) -> SignInRefusal? {
        guard let refusal = error as? SignInRefusal, refusal.code != .busy, refusal.code != .unreadable else { return nil }
        return refusal
    }

    /// A "no" of the person or of our rules. It is over here at once; the Mac hears it if it can be reached.
    private func end(_ run: Run, _ no: SignInRequest, _ text: SignInText, host: String? = nil) {
        finish(run, .over, .of(text), host: host)
        Task {
            for _ in 0..<Self.refusals {
                do {
                    let link = try await macs.connect(to: run.mac)
                    defer { link.close() }
                    let status = try await ask(no, run, on: link)
                    // The answer was quicker.
                    if status.state == .signedIn, self.run === run { show(run, .signedIn, .of(.signedIn)) }
                    return
                } catch {
                    if Self.lasting(error) != nil { return }
                    await nap(Self.again)
                }
            }
        }
    }

    // MARK: the state

    /// The question is over. The panel in Safari may say so when the Mac has the answer.
    private func answered(_ run: Run, _ status: SignInStatus) {
        let question = run.answer == nil ? nil : run.question
        close(run)
        if let question, status.state == .sent || status.state == .signedIn { handover.sent(question.ask, end: question.end) }
        settle(run, status)
    }

    private func settle(_ run: Run, _ status: SignInStatus) {
        if status.state.isOver {
            finish(run, .over, .of(status.text))
        } else if status.state == .signedIn {
            finish(run, .signedIn, .of(.signedIn))
        } else {   // `question` without one: the next `wait` brings it
            show(run, .waiting, .of(status.state == .question ? .onItsWay : status.text))
        }
    }

    private func finish(_ run: Run, _ step: SignInShown.Step, _ text: SignInShown.Text, host: String? = nil) {
        let host = host ?? run.question?.ask.host
        close(run)
        run.isOver = true
        run.link?.close()
        run.answerLink?.close()
        show(run, step, text, host: host)
    }

    /// Of the question that is open: no answer is taken for it or sent any more.
    private func close(_ run: Run) {
        guard let q = run.question?.ask.q else { return }
        closed.insert(q)
        (run.question, run.answer, run.isAsked) = (nil, nil, false)
        erase()
    }

    private func erase() {
        records.erase()
        handover.erase()
    }

    private func show(_ run: Run, _ step: SignInShown.Step, _ text: SignInShown.Text, host: String? = nil) {
        shown = SignInShown(step: step, text: text, target: run.target.raw.name, mac: run.macName, host: host ?? run.question?.ask.host)
    }
}
