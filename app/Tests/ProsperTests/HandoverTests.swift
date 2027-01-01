import XCTest
@testable import Prosper

/// The items in memory: an unsigned test build has no keychain groups.
final class HandoverMemoryBox: HandoverBox {
    var items: [String: Data] = [:]
    var isLocked = false, refusesRead = false, refusesRemove = false, refusesAdd = false, trialErased = 0
    /// The one item that cannot be removed.
    var stuck: String?
    /// The other program writes between the read and what comes after it.
    var afterRead: () -> Void = {}
    func add(_ key: String, _ data: Data) -> Bool {
        guard !isLocked, !refusesAdd, items[key] == nil else { return false }
        items[key] = data
        return true
    }
    func all() -> HandoverRead<[String: Data]> {
        defer { afterRead() }
        return isLocked || refusesRead ? .refused : items.isEmpty ? .nothing : .found(items)
    }
    func remove(_ key: String?) -> Bool {
        guard !refusesRemove, key == nil || key != stuck else { return false }
        if let key { items[key] = nil } else { items = [:] }
        return true
    }
    func eraseTrial() { trialErased += 1 }
}

/// #3582: the question and the answer between the app and Safari's extension, and the keychain they travel in.
@MainActor
final class HandoverTests: XCTestCase {
    private typealias S = PasskeySample
    private let box = HandoverMemoryBox()
    private let date = Date(timeIntervalSince1970: 1_800_000_000)
    private let page = "https://login.shop.example/robots.txt"
    private var later = 0.0, dateMoved = 0.0

    /// `later` moves both clocks; `dateMoved` the date alone, as a restart of the phone or the person does.
    private var store: HandoverStore {
        HandoverStore(box: box, now: { S.arrived + .seconds(self.later) }, date: { self.date + self.later + self.dateMoved })
    }
    private var end: HandoverEnd { HandoverEnd(end: S.end, arrived: date) }

    private func write(_ q: String = S.q, mac: String = "Studio") throws {
        XCTAssertTrue(store.write(try S.ask(["q": q]), end: end, mac: mac))
    }

    private func reply(_ kind: String, q: String? = S.q, page: String? = nil, _ more: [String: Any] = [:]) -> [String: Any] {
        var message: [String: Any] = ["kind": kind, "page": page ?? self.page]
        if let q, kind != "ask" { message["q"] = q }
        return HandoverHandler(store: store).reply(to: message.merging(more) { $1 })
    }

    private let answer = ["keyId": "AQ", "clientDataJSON": "e30", "authenticatorData": "-_8", "signature": "MA", "userHandle": ""]
    private func takes(_ more: [String: Any] = [:], q: String = S.q, page: String? = nil) -> Bool {
        reply("answer", q: q, page: page, (answer as [String: Any]).merging(more) { $1 })["taken"] as? Bool == true
    }

    private func left() -> String {
        switch store.read() {
        case .refused: "refused"
        case .nothing: "nothing"
        case .found(.ran): "ran"
        case .found(.noAnswer): "no answer"
        case .found(.answer(let q, let raw)): "\(q) \(raw.keyId.count) \(raw.clientDataJSON.count) \(raw.authenticatorData.count) \(raw.signature.count) \(raw.userHandle?.count ?? -1)"
        }
    }

    // MARK: who gets the question

    func testThePageOfTheHostGetsTheQuestion() throws {
        try write()
        XCTAssertEqual(left(), "nothing", "no sign of the extension")
        let got = reply("ask")
        XCTAssertEqual(got as NSDictionary, ["q": S.q, "origin": "https://login.shop.example", "rpId": "shop.example", "challenge": S.text(S.bytes(32)),
                                             "keyIds": [S.text(S.bytes(20))], "mac": "Studio"])
        XCTAssertEqual(left(), "ran")
        XCTAssertEqual(reply("ask").count, 6, "a reload gets it again")
        for address in [page + "?x=1", page + "#y", page + "?x#y"] { XCTAssertEqual(reply("ask", page: address).count, 6, address) }
    }

    func testNoOtherPageGetsOrGivesAnything() throws {
        try write()
        let before = box.items
        for address in ["https://login.shop.example/", "https://login.shop.example/robots.txt/", "https://login.shop.example/a/robots.txt", "http://login.shop.example/robots.txt",
                        "https://shop.example/robots.txt", "https://login.shop.example.other.test/robots.txt", "https://login.shop.example:444/robots.txt",
                        "https://me@login.shop.example/robots.txt", "https://other.test/?https://login.shop.example/robots.txt", ""] {
            for kind in ["ask", "call", "failed"] { XCTAssertTrue(reply(kind, page: address).isEmpty, "\(kind) \(address)") }
            XCTAssertFalse(takes(page: address), address)
        }
        XCTAssertEqual(box.items, before)
    }

    func testTheHandlerIgnoresAnythingElse() throws {
        try write()
        let before = box.items, handler = HandoverHandler(store: store)
        let good: [String: String] = answer.merging(["kind": "answer", "page": page, "q": S.q]) { $1 }
        for message: Any? in [nil, "ask", [String: String](), ["kind": "ask"], ["page": page], ["kind": "read", "page": page], ["kind": "ask", "page": page, "more": "1"],
                              ["kind": "ask", "page": 1], ["kind": "call", "page": page], good.filter { $0.key != "signature" }, good.merging(["more": "1"]) { $1 },
                              good.merging(["q": "q-00000000-0000-4000-8000-000000000002"]) { $1 }, good.merging(["keyId": ""]) { $1 }, good.merging(["signature": "a+b"]) { $1 },
                              good.merging(["userHandle": "ä"]) { $1 }, good.merging(["signature": String(repeating: "a", count: 65_536)]) { $1 }] {
            XCTAssertTrue(handler.reply(to: message).isEmpty, "\(String(describing: message).prefix(160))")
        }
        for kind in ["call", "failed"] { XCTAssertTrue(reply(kind, q: "q-00000000-0000-4000-8000-000000000002").isEmpty, kind) }
        XCTAssertEqual(box.items, before)
        XCTAssertTrue(takes(["signature": String(repeating: "a", count: 60_000)]))
    }

    // MARK: once

    func testTheCallWithoutATapIsGivenOnceForAQuestion() throws {
        try write()
        XCTAssertEqual(reply("call")["call"] as? Bool, true)
        XCTAssertEqual(reply("call")["call"] as? Bool, false, "a reload or a second tab")
        _ = reply("failed")
        try write()
        XCTAssertEqual(left(), "nothing", "Try Again: the error before is gone")
        XCTAssertEqual(reply("call")["call"] as? Bool, false, "the same question again")
        let next = "q-00000000-0000-4000-8000-000000000002"
        try write(next)
        XCTAssertEqual(box.items.count, 1, "nothing is left of the question before")
        XCTAssertEqual(reply("call", q: next)["call"] as? Bool, true)
    }

    func testOneAnswerIsTakenAndNothingIsGivenAfterIt() throws {
        try write()
        XCTAssertTrue(takes())
        XCTAssertEqual(left(), "\(S.q) 1 2 2 1 0")
        let before = box.items
        XCTAssertFalse(takes(["keyId": "AgM"]))
        for kind in ["ask", "call", "failed"] { XCTAssertTrue(reply(kind).isEmpty, kind) }
        XCTAssertEqual(box.items, before)
        // Two at the same moment: both saw the free place, and the add decides.
        let key = HandoverStore.key(.answer, S.q)
        XCTAssertFalse(store.add(key, HandoverItem(q: S.q, host: S.host, end: end)))
    }

    func testAnErrorFromSafariDoesNotTakeThePlaceOfTheAnswer() throws {
        try write()
        _ = reply("ask")
        XCTAssertTrue(reply("failed").isEmpty)
        XCTAssertEqual(left(), "no answer")
        XCTAssertEqual(reply("ask").count, 6)
        XCTAssertTrue(takes())
        XCTAssertEqual(left(), "\(S.q) 1 2 2 1 0")
    }

    func testAfterRefuseATabThatStillHoldsTheQuestionGetsNothing() throws {
        try write()
        _ = reply("ask")
        store.erase()
        XCTAssertTrue(box.items.isEmpty)
        for kind in ["ask", "call", "failed", "state"] { XCTAssertTrue(reply(kind).isEmpty, kind) }
        XCTAssertFalse(takes())
        XCTAssertTrue(box.items.isEmpty)
        XCTAssertEqual(left(), "nothing")
    }

    func testALateAnswerToTheQuestionBeforeIsNotTaken() throws {
        try write()
        let next = "q-00000000-0000-4000-8000-000000000002"
        try write(next)
        XCTAssertFalse(takes())
        // It slipped in while the app wrote the new one: it is not read as the answer to that.
        XCTAssertTrue(store.add(HandoverStore.key(.answer, S.q), HandoverItem(q: S.q, host: S.host, end: end, answer: answer)))
        XCTAssertEqual(left(), "nothing")
        XCTAssertTrue(takes(q: next))
        XCTAssertTrue(left().hasPrefix(next))
    }

    // MARK: the end

    func testTheEndIsOverByEitherClock() {
        for (seconds, date, over) in [(0, 0, false), (179, 179, false), (180, 10, true), (10, 180, true), (10, -1, true), (-1, 10, true), (10, 86_400, true)] as [(Double, Double, Bool)] {
            XCTAssertEqual(end.isOver(at: S.arrived + .seconds(seconds), date: self.date + date), over, "\(seconds) \(date)")
        }
        let sooner = HandoverEnd(end: .init(until: 1_800_000_030, arrived: S.arrived, date: date), arrived: date)
        XCTAssertFalse(sooner.isOver(at: S.arrived + .seconds(29), date: date + 29))
        XCTAssertTrue(sooner.isOver(at: S.arrived + .seconds(5), date: date + 30), "the Mac's own end, by the date too")
    }

    func testWhatIsOverIsErasedAtEveryCallOfTheExtension() throws {
        for message: Any? in [nil, ["kind": "ask", "page": page], ["kind": "ask", "page": "https://other.test/robots.txt"]] {
            later = 0
            try write()
            XCTAssertTrue(takes())
            later = 180
            XCTAssertTrue(HandoverHandler(store: store).reply(to: message).isEmpty)
            XCTAssertTrue(box.items.isEmpty)
        }
        later = 0
        try write()
        dateMoved = -5   // a restart set the phone's own clock back to a time that seems good; the date says no
        XCTAssertTrue(reply("ask").isEmpty)
        XCTAssertTrue(box.items.isEmpty)
    }

    func testTheAppReadsNothingThatIsOver() throws {
        try write()
        XCTAssertTrue(takes())
        later = 180
        XCTAssertEqual(left(), "nothing")
        XCTAssertTrue(box.items.isEmpty)
        box.items["junk"] = Data("x".utf8)
        XCTAssertEqual(left(), "nothing")
        XCTAssertTrue(box.items.isEmpty, "what cannot be read has no end")
    }

    func testEveryStartAndReturnOfTheAppErases() throws {
        try write()
        let delegate = AppDelegate()
        delegate.handover = store
        XCTAssertTrue(delegate.application(.shared, willFinishLaunchingWithOptions: nil))
        XCTAssertEqual(box.trialErased, 1)
        XCTAssertEqual(box.items.count, 1, "it still counts")
        later = 180
        box.isLocked = true
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(box.items.count, 1)
        box.isLocked = false
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertTrue(box.items.isEmpty, "the next return")
        later = 0
        try write()
        later = 180
        _ = delegate.application(.shared, willFinishLaunchingWithOptions: nil)
        XCTAssertTrue(box.items.isEmpty, "a start")
    }

    // MARK: a keychain that says no

    func testALockedPhoneIsNotNoAnswer() throws {
        try write()
        XCTAssertTrue(takes())
        box.isLocked = true
        XCTAssertEqual(left(), "refused")
        XCTAssertTrue(reply("ask").isEmpty)
        XCTAssertFalse(store.write(try S.ask(), end: end, mac: "Studio"))
        box.isLocked = false
        XCTAssertEqual(left(), "\(S.q) 1 2 2 1 0", "after the unlock it is there")
    }

    func testAWriteThatFailsSaysSo() throws {
        box.refusesAdd = true
        XCTAssertFalse(store.write(try S.ask(), end: end, mac: "Studio"))
        box.refusesAdd = false
        try write()
        XCTAssertEqual(reply("ask").count, 6)
        box.refusesAdd = true
        XCTAssertFalse(takes())
        XCTAssertEqual(reply("call")["call"] as? Bool, false)
        box.refusesAdd = false
        box.refusesRemove = true
        XCTAssertFalse(store.write(try S.ask(["q": "q-00000000-0000-4000-8000-000000000002"]), end: end, mac: "Studio"), "the one before is still there")
    }

    /// Otherwise the answer before would count for the same question when it is asked again.
    func testNothingIsWrittenWhileAnOldItemStays() throws {
        try write()
        XCTAssertTrue(takes())
        box.stuck = HandoverStore.key(.answer, S.q)
        XCTAssertFalse(store.write(try S.ask(), end: end, mac: "Studio"))
        (box.stuck, box.items, box.refusesRead) = (nil, [:], true)
        XCTAssertFalse(store.write(try S.ask(), end: end, mac: "Studio"), "what is there is not known")
        XCTAssertTrue(box.items.isEmpty)
    }

    // MARK: Check, and what the panel says at the end

    func testCheckHasAMarkOfItsOwn() throws {
        XCTAssertTrue(reply("ask").isEmpty)
        XCTAssertTrue(store.allowCheck(of: S.host))
        XCTAssertEqual(reply("ask") as NSDictionary, ["check": true])
        XCTAssertTrue(reply("ask", page: "https://other.test/robots.txt").isEmpty)
        for kind in ["call", "failed"] { XCTAssertTrue(reply(kind, q: HandoverStore.check).isEmpty) }
        XCTAssertFalse(takes(q: HandoverStore.check))
        XCTAssertEqual(left(), "nothing")
        later = 100
        XCTAssertTrue(store.allowCheck(of: S.host), "again")
        later = 279
        XCTAssertEqual(reply("ask").count, 1)
        later = 280
        XCTAssertTrue(reply("ask").isEmpty)
        later = 0
        XCTAssertTrue(store.allowCheck(of: S.host))
        try write()
        XCTAssertEqual(reply("ask").count, 6, "a question goes first")
        XCTAssertEqual(box.items.count, 2, "and ends the Check")
    }

    func testThePanelHearsThatTheMacHasIt() throws {
        try write()
        XCTAssertTrue(takes())
        XCTAssertTrue(reply("state").isEmpty)
        store.erase()
        XCTAssertTrue(reply("state").isEmpty, "the app has it, the Mac not yet")
        store.sent(try S.ask(), end: end)
        XCTAssertEqual(reply("state") as NSDictionary, ["sent": true])
        XCTAssertTrue(reply("state", page: "https://other.test/robots.txt").isEmpty)
        XCTAssertTrue(reply("state", q: "q-00000000-0000-4000-8000-000000000002").isEmpty)
        XCTAssertTrue(reply("ask").isEmpty)
        later = 180
        XCTAssertTrue(reply("state").isEmpty)
    }

    /// #3586: the same cleaning as on the cards, marks too.
    func testTheNameOfTheMacIsOneShortLine() throws {
        let marks = String(repeating: "\u{301}", count: 500)
        for (name, want) in [(" My\n\u{202E}Mac\u{0} ", "My Mac"), ("a\u{2028}b\u{200F}c", "a bc"), (String(repeating: "x", count: 90), String(repeating: "x", count: 64)),
                             ("Büro 2", "Büro 2"), ("x" + marks + "y", "x\u{301}\u{301}y")] {
            try write(mac: name)
            let got = try XCTUnwrap(reply("ask")["mac"] as? String)
            XCTAssertEqual(Array(got.unicodeScalars), Array(want.unicodeScalars))
            XCTAssertEqual(got, SignInNames(mac: name).mac)
        }
    }

    /// #3586, N2 of #3582: the extension reads an old question that is over, and the app writes the new one before the old one is erased.
    func testAnOldQuestionThatIsErasedLeavesTheNewOne() throws {
        try write()
        later = 180
        let new = "q-00000000-0000-4000-8000-000000000002", app = store
        let fresh = HandoverEnd(end: PasskeyEnd(until: nil, arrived: S.arrived + .seconds(180)), arrived: date + 180)
        let ask = try S.ask(["q": new])
        box.afterRead = { [box] in
            box.afterRead = {}
            XCTAssertTrue(app.write(ask, end: fresh, mac: "Studio"))
        }
        XCTAssertTrue(reply("ask").isEmpty, "it has read the old one")
        XCTAssertEqual(reply("ask")["q"] as? String, new)
        XCTAssertEqual(left(), "ran")
    }

    func testPrintingShowsSizesOnly() throws {
        try write()
        XCTAssertTrue(takes())
        guard case .found(let items) = store.live() else { return XCTFail() }
        var out = ""
        for item in items.values { dump(item, to: &out); out += "\(item) \(String(reflecting: item)) \(item.question.map { "\($0)" } ?? "")" }
        XCTAssertEqual(items.count, 2)
        for word in [S.q, S.host, "shop.example", S.text(S.bytes(32)), S.text(S.bytes(20)), "Studio", "e30"] { XCTAssertFalse(out.contains(word), word) }
    }

    // MARK: the keychain

    /// Answers as the keychain does: only what stands in the group that is asked for; without a group, the first of any.
    private func keychain(_ items: [(group: String, data: Data)], _ status: OSStatus? = nil, asked: @escaping ([String: Any]) -> Void = { _ in })
        -> (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        { query, out in
            let query = query as! [String: Any], group = query[kSecAttrAccessGroup as String] as? String
            asked(query)
            if let status { return status }
            guard let item = items.first(where: { group == nil || $0.group == group }) else { return errSecItemNotFound }
            out?.pointee = item.data as CFData
            return errSecSuccess
        }
    }

    func testTheAccountIsReadInTheAppsOwnGroupOnly() throws {
        let own = "TEAM.eu.illegible.prosperios", shared = own + ".passkey-trial"
        func data(_ email: String) throws -> Data { try JSONEncoder().encode(Keychain.Stored(email: email, session: "s")) }
        func read(_ items: [(String, Data)], _ status: OSStatus? = nil, prefix: String? = "TEAM.") -> String {
            var box = Keychain.box, query: [String: Any] = [:]
            (box.prefix, box.copy) = ({ prefix }, keychain(items, status) { query = $0 })
            defer { if prefix != nil { XCTAssertEqual(query[kSecAttrService as String] as? String, "eu.illegible.prosperios.account"); XCTAssertEqual(query[kSecAttrAccount as String] as? String, "session") } }
            switch Keychain.read(box) { case .found(let s): return s.email; case .nothing: return "nothing"; case .refused: return "refused" }
        }
        XCTAssertEqual(read([(shared, try data("false@other.test")), (own, try data("me@shop.example"))]), "me@shop.example")
        XCTAssertEqual(read([(shared, try data("false@other.test"))]), "nothing")
        XCTAssertEqual(read([(own, Data("x".utf8))]), "nothing")
        XCTAssertEqual(read([(own, try data("me@shop.example"))], errSecInteractionNotAllowed), "refused", "locked")
        XCTAssertEqual(read([(own, try data("me@shop.example"))], prefix: nil), "refused", "no prefix is not signed out")
    }

    func testTheInstallIdIsReadInTheAppsOwnGroupAndNotReplacedUnread() {
        let own = "TEAM.eu.illegible.prosperios", shared = own + ".passkey-trial"
        var box = PushKeychain.box, saved = 0
        box.prefix = { "TEAM." }
        box.copy = keychain([(shared, Data("false".utf8)), (own, Data("mine".utf8))]) { XCTAssertEqual($0[kSecAttrService as String] as? String, "eu.illegible.prosperios.push") }
        XCTAssertEqual(PushKeychain.load("k", box), "mine")
        PushKeychain.save("new", "k", box) { _, _ in saved += 1 }
        box.copy = keychain([(shared, Data("false".utf8))])
        XCTAssertNil(PushKeychain.load("k", box))
        PushKeychain.save("new", "k", box) { _, _ in saved += 1 }
        XCTAssertEqual(saved, 2)
        box.copy = keychain([], errSecInteractionNotAllowed)
        PushKeychain.save("new", "k", box) { _, _ in saved += 1 }
        box.prefix = { nil }
        XCTAssertNil(PushKeychain.load("k", box))
        PushKeychain.save("new", "k", box) { _, _ in saved += 1 }
        XCTAssertEqual(saved, 2)
    }

    func testAnAccountThatCannotBeReadYetIsReadAtTheNextReturn() {
        var state = HandoverRead<Keychain.Stored>.refused, reads = 0
        let account = AccountStore(channelDefaults: UserDefaults(suiteName: "handover-tests")!, read: { reads += 1; return state })
        func back() { NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil) }
        XCTAssertFalse(account.isSignedIn)
        back()
        XCTAssertFalse(account.isSignedIn)
        state = .found(.init(email: "me@shop.example", session: "s"))
        back()
        XCTAssertEqual(account.email, "me@shop.example")
        XCTAssertTrue(account.isSignedIn)
        back()
        XCTAssertEqual(reads, 3, "read once, then never again")

        // Known to be signed out: a later item does not sign in by itself.
        state = .nothing
        let none = AccountStore(channelDefaults: UserDefaults(suiteName: "handover-tests")!, read: { state })
        state = .found(.init(email: "me@shop.example", session: "s"))
        back()
        XCTAssertFalse(none.isSignedIn)
    }

    func testThePrefixOfTheGroupsIsNeverKeptWhenItIsMissing() {
        var group: String?, probes = 0
        let prefix = KeychainPrefix { probes += 1; return group }
        XCTAssertNil(prefix.value)
        group = "TEAM.eu.illegible.prosperios"
        XCTAssertEqual(prefix.value, "TEAM.")
        group = nil
        XCTAssertEqual(prefix.value, "TEAM.")
        XCTAssertEqual(probes, 2)
        for (group, want) in [("TEAM.eu.illegible.prosperios.passkey-trial", "TEAM."), ("eu.illegible.prosperios", ""), ("TEAM.else", nil)] as [(String, String?)] {
            XCTAssertEqual(KeychainPrefix.prefix(of: group), want, group)
        }
        XCTAssertFalse(KeychainBox(suffix: "x", prefix: { nil }).add("k", Data()))
        XCTAssertFalse(KeychainBox(suffix: "x", prefix: { nil }).remove(nil))
    }

    func testTheItemsAreReadInTheSharedGroupWithTheirNames() {
        var box = KeychainBox.shared, status = errSecSuccess
        box.prefix = { "TEAM." }
        box.copy = { query, out in
            let query = query as! [String: Any]
            XCTAssertEqual(query[kSecAttrAccessGroup as String] as? String, "TEAM.eu.illegible.prosperios.passkey-trial")
            XCTAssertEqual(query[kSecMatchLimit as String] as? String, kSecMatchLimitAll as String)
            out?.pointee = [[kSecAttrAccount as String: "a", kSecValueData as String: Data([1])], [kSecAttrAccount as String: "b", kSecValueData as String: Data([2])]] as CFArray
            return status
        }
        guard case .found(let all) = box.all() else { return XCTFail() }
        XCTAssertEqual(all, ["a": Data([1]), "b": Data([2])])
        status = errSecItemNotFound
        guard case .nothing = box.all() else { return XCTFail() }
        status = errSecInteractionNotAllowed
        guard case .refused = box.all() else { return XCTFail() }
    }

    /// #3636: the mark says it once, for its host, and not for a Check before this one.
    func testTheMarkOfCheck() {
        let box = HandoverMemoryBox(), store = HandoverStore(box: box), handler = HandoverHandler(store: store)
        func opens(_ host: String) -> Int { handler.reply(to: ["kind": "ask", "page": "https://\(host)/robots.txt"]).count }
        XCTAssertTrue(store.allowCheck(of: "accounts.google.com"))
        XCTAssertFalse(store.tookCheck(of: "accounts.google.com"))
        XCTAssertEqual(opens("webauthn.io"), 0)
        XCTAssertFalse(store.tookCheck(of: "accounts.google.com"))
        XCTAssertEqual(opens("accounts.google.com"), 1)
        XCTAssertEqual(opens("accounts.google.com"), 1, "a reload")
        XCTAssertFalse(store.tookCheck(of: "webauthn.io"))
        XCTAssertTrue(store.tookCheck(of: "accounts.google.com"))
        XCTAssertFalse(store.tookCheck(of: "accounts.google.com"))
        XCTAssertEqual(opens("accounts.google.com"), 1)
        XCTAssertTrue(store.allowCheck(of: "accounts.google.com"))
        XCTAssertFalse(store.tookCheck(of: "accounts.google.com"), "of the Check before")
    }

    /// The app's own group first: the account is saved without naming one, and must not land in the shared one.
    func testTheKeychainGroups() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func plist(_ path: String) throws -> [String: Any] {
            try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: app.appendingPathComponent(path)), format: nil) as? [String: Any])
        }
        let own = "$(AppIdentifierPrefix)eu.illegible.prosperios", shared = own + ".passkey-trial"
        XCTAssertEqual(try plist("Sources/Prosper.entitlements")["keychain-access-groups"] as? [String], [own, shared])
        let ext = try plist("SafariExtension/SafariExtension.entitlements")
        XCTAssertEqual(ext["keychain-access-groups"] as? [String], [shared])
        XCTAssertEqual(ext.count, 1)
        for other in ["Keyboard/Keyboard", "Share/Share", "Widgets/Widgets"] {
            XCTAssertNil(try plist("\(other).entitlements")["keychain-access-groups"], other)
        }
        XCTAssertEqual("$(AppIdentifierPrefix)" + KeychainBox.shared.suffix, shared)
        XCTAssertEqual("$(AppIdentifierPrefix)" + KeychainBox.own.suffix, own)
    }
}
