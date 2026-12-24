import CryptoKit
import JavaScriptCore
import XCTest
@testable import Prosper

/// The items in memory: an unsigned test build has no shared keychain group.
private final class MemoryBox: TrialBox {
    var items: [String: Data] = [:]
    var refuses: OSStatus?
    func add(_ key: String, _ data: Data) -> OSStatus {
        if let refuses { return refuses }
        guard items[key] == nil else { return errSecDuplicateItem }
        items[key] = data
        return errSecSuccess
    }
    func set(_ key: String, _ data: Data) -> OSStatus { items[key] = data; return errSecSuccess }
    func read(_ key: String) -> Data? { items[key] }
    func clear() -> OSStatus { items = [:]; return errSecSuccess }
}

/// #2951: the passkey trial: the extension's handler, the app's checks, the web files and the target.
@MainActor
final class PasskeyTrialTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func asked(_ box: MemoryBox, place: TrialPlace = .safari) -> TrialQuestion {
        let q = TrialQuestion(challenge: Data(repeating: 7, count: 32).base64url, place: place, time: start)
        XCTAssertEqual(box.ask(q), errSecSuccess)
        return q
    }

    private func message(_ q: TrialQuestion, _ more: [String: String] = [:]) -> [String: String] {
        var m = Dictionary(uniqueKeysWithValues: TrialHandler.resultKeys.map { ($0, "") })
        m.merge(["kind": "result", "id": q.id, "op": "get", "world": "isolated"]) { $1 }
        return m.merging(more) { $1 }
    }

    private func saved(_ box: MemoryBox, _ m: Any?, after: TimeInterval = 1) -> Bool {
        TrialHandler(box: box, now: start + after).reply(to: m)["saved"] as? Bool == true
    }

    // MARK: Handler

    func testTheHandlerGivesTheOpenQuestionAndNotesTheFirstContact() {
        let box = MemoryBox(), q = asked(box)
        let reply = TrialHandler(box: box, now: start + 2).reply(to: ["kind": "ask"])
        XCTAssertEqual(reply["question"] as? [String: String], ["id": q.id, "challenge": q.challenge, "rpId": "webauthn.io"])
        _ = TrialHandler(box: box, now: start + 9).reply(to: ["kind": "ask"])
        XCTAssertEqual(box.contact(q.id), start + 2)
    }

    func testTheHandlerIgnoresAnythingElse() {
        let box = MemoryBox(), q = asked(box)
        let before = box.items
        let handler = TrialHandler(box: box, now: start + 1)
        for m: Any? in [nil, "ask", ["kind": "read"], ["id": q.id], ["kind": "ask", "more": "1"], ["kind": 1],
                        message(q, ["extra": "1"]), message(q).filter { $0.key != "signature" },
                        message(q, ["op": "sign"]), message(q, ["world": "other"]), message(q, ["op": "create", "world": "main"]),
                        message(q, ["id": "another"]), message(q, ["signature": String(repeating: "a", count: 65_536)])] {
            XCTAssertTrue(handler.reply(to: m).isEmpty, "\(String(describing: m).prefix(200))")
        }
        XCTAssertEqual(box.items, before)
        XCTAssertTrue(saved(box, message(q, ["signature": String(repeating: "a", count: 60_000)])))
    }

    func testOnlyAnOpenQuestionIsAnswered() {
        let empty = MemoryBox(), q = asked(MemoryBox())
        XCTAssertTrue(TrialHandler(box: empty, now: start).reply(to: ["kind": "ask"]).isEmpty)
        XCTAssertFalse(saved(empty, message(q)))
        let box = MemoryBox(), open = asked(box)
        for age in [300.0, 4000, -1] {
            XCTAssertTrue(TrialHandler(box: box, now: start + age).reply(to: ["kind": "ask"]).isEmpty, "\(age)")
            XCTAssertFalse(saved(box, message(open), after: age), "\(age)")
        }
        XCTAssertTrue(saved(box, message(open), after: 299))
    }

    func testAQuestionTakesEightResultsAndTheNewOneStartsEmpty() {
        let box = MemoryBox(), q = asked(box, place: .signIn)
        for n in 0..<8 { XCTAssertTrue(saved(box, message(q, ["errorName": "\(n)"]))) }
        XCTAssertFalse(saved(box, message(q)))
        XCTAssertEqual(box.results(q.id).map { $0["errorName"] }, (0..<8).map(String.init))
        XCTAssertEqual(box.results(q.id).first?.place, .signIn)
        let next = asked(box)
        XCTAssertEqual(box.items.count, 1)
        XCTAssertFalse(saved(box, message(q)), "a late answer to the question before")
        XCTAssertTrue(box.results(next.id).isEmpty)
    }

    func testAKeychainThatRefusesIsNotSaved() {
        let box = MemoryBox(), q = asked(box)
        box.refuses = errSecMissingEntitlement
        XCTAssertFalse(saved(box, message(q)))
        let trial = PasskeyTrial(shared: box, own: MemoryBox())
        XCTAssertFalse(trial.begin(.safari))
        XCTAssertNotNil(trial.error)
    }

    // MARK: Checks

    private let key = P256.Signing.PrivateKey()

    /// What a passkey of `key` answers, with one thing changed at a time.
    private func answer(_ challenge: String, type: String = "webauthn.get", origin: String = "https://webauthn.io",
                        rpId: String = "webauthn.io", flags: UInt8 = 0x1D, signer: P256.Signing.PrivateKey? = nil) throws -> [String: String] {
        let client = Data(#"{"type":"\#(type)","challenge":"\#(challenge)","origin":"\#(origin)","crossOrigin":false}"#.utf8)
        let auth = Data(SHA256.hash(data: Data(rpId.utf8))) + [flags, 0, 0, 0, 0]
        let signature = try (signer ?? key).signature(for: auth + Data(SHA256.hash(data: client)))
        return ["type": "public-key", "credentialId": "Y3JlZA", "clientDataJSON": client.base64url,
                "authenticatorData": auth.base64url, "signature": signature.derRepresentation.base64url, "userHandle": "dXNlcg"]
    }

    private func passed(_ fields: [String: String], _ challenge: String, key publicKey: Data?) -> Set<TrialCheck> {
        TrialCheck.passed(TrialResult(fields: fields, place: .safari, system: "26.5.0", time: start),
                          challenge: challenge, publicKey: publicKey)
    }

    func testEachCheckFailsOnItsOwn() throws {
        let c = Data(repeating: 7, count: 32).base64url, der = key.publicKey.derRepresentation
        let all = Set(TrialCheck.allCases)
        XCTAssertEqual(passed(try answer(c), c, key: der), all)
        XCTAssertEqual(passed(try answer("AAAA"), c, key: der), all.subtracting([.challenge]))
        XCTAssertEqual(passed(try answer(c, type: "webauthn.create"), c, key: der), all.subtracting([.type]))
        for origin in ["https://webauthn.io.evil.example", "http://webauthn.io", "https://sub.webauthn.io"] {
            XCTAssertEqual(passed(try answer(c, origin: origin), c, key: der), all.subtracting([.origin]))
        }
        XCTAssertEqual(passed(try answer(c, rpId: "example.com"), c, key: der), all.subtracting([.rpIdHash]))
        XCTAssertEqual(passed(try answer(c, flags: 0x1C), c, key: der), all.subtracting([.userPresent]))
        XCTAssertEqual(passed(try answer(c, flags: 0x19), c, key: der), all.subtracting([.userVerified]))
        XCTAssertEqual(passed(try answer(c, signer: .init()), c, key: der), all.subtracting([.signature]))
        XCTAssertEqual(passed(try answer(c), c, key: nil), all.subtracting([.signature]))
        XCTAssertEqual(passed(try answer(c).merging(["authenticatorData": "AAAA"]) { $1 }, c, key: der), [])
        XCTAssertEqual(passed([:], c, key: der), [])
    }

    func testBase64urlHasNoPaddingAndReadsBack() {
        for n in 0..<5 {
            let d = Data(repeating: 0xFB, count: n)
            XCTAssertNil(d.base64url.rangeOfCharacter(from: CharacterSet(charactersIn: "+/=")))
            XCTAssertEqual(Data(base64url: d.base64url), d)
        }
    }

    // MARK: The app's side

    func testResultsStayAcrossQuestionsAndTheSampleIsWhole() throws {
        let shared = MemoryBox(), own = MemoryBox()
        let trial = PasskeyTrial(shared: shared, own: own)
        XCTAssertEqual(trial.outcome(.safari, "isolated"), "not tried")
        XCTAssertTrue(trial.begin(.safari, now: start))
        XCTAssertEqual(trial.outcome(.safari, "isolated"), "extension did not run")
        let first = try XCTUnwrap(shared.question)
        XCTAssertEqual(Data(base64url: first.challenge)?.count, 32)
        _ = TrialHandler(box: shared, now: start + 1).reply(to: ["kind": "ask"])
        trial.collect()
        XCTAssertEqual(trial.outcome(.safari, "isolated"), "no answer")
        XCTAssertNil(trial.sample)
        XCTAssertTrue(saved(shared, message(first, ["op": "create", "credentialId": "Y3JlZA",
                                                    "publicKey": key.publicKey.derRepresentation.base64url])))
        XCTAssertTrue(saved(shared, message(first, ["errorName": "NotAllowedError", "world": "main"])))

        // The next place, not collected before: the first one's answers and key are kept.
        XCTAssertTrue(trial.begin(.inApp, now: start + 60))
        let second = try XCTUnwrap(shared.question)
        XCTAssertNotEqual(second.challenge, first.challenge)
        XCTAssertTrue(saved(shared, message(second, try answer(second.challenge)), after: 61))
        trial.collect()
        XCTAssertEqual(trial.outcome(.safari, "main"), "NotAllowedError")
        XCTAssertEqual(trial.outcome(.inApp, "isolated"), "worked")

        let again = PasskeyTrial(shared: shared, own: own)
        XCTAssertEqual(again.openings, trial.openings)
        let sample = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(again.sample).utf8)) as? [String: Any])
        for (k, v) in try answer(second.challenge) where k != "signature" { XCTAssertEqual(sample[k] as? String, v, k) }
        XCTAssertEqual(sample["askedChallenge"] as? String, second.challenge)
        XCTAssertEqual(sample["publicKey"] as? String, key.publicKey.derRepresentation.base64url)
        XCTAssertEqual(sample["origin"] as? String, "https://webauthn.io")
        XCTAssertEqual(sample["crossOrigin"] as? Bool, false)
        XCTAssertEqual(sample["flags"] as? [String], ["user present", "user verified", "can be synced", "is synced"])
        XCTAssertFalse((sample["signature"] as? String ?? "").isEmpty)

        XCTAssertTrue(saved(shared, message(second, try answer("AAAA").merging(["world": "main"]) { $1 }), after: 62))
        trial.collect()
        XCTAssertEqual(trial.outcome(.inApp, "main"), "answered, a check failed")
        trial.clear()
        XCTAssertTrue(trial.openings.isEmpty && shared.items.isEmpty && own.items.isEmpty)
    }

    /// From outside, the panel's link only brings the app to the front: nobody takes it.
    func testTheLinkOpensNothing() throws {
        for link in ["prosper://passkey-trial", "prosper://passkey-trial?id=1&machine=2&session=x"] {
            let url = try XCTUnwrap(URL(string: link))
            XCTAssertNil(Route.opening(url))
            XCTAssertNil(LiveTarget(url: url))
            XCTAssertNil(Dictation.id(from: url))
            XCTAssertFalse(Shortcuts.isCamera(url))
        }
    }

    // MARK: The target

    private func webFile(_ name: String) throws -> Data {
        let plugins = try XCTUnwrap(Bundle.main.builtInPlugInsURL)
        return try Data(contentsOf: plugins.appendingPathComponent("ProsperSafari.appex/\(name)"))
    }

    /// Another host, permission or a page's own way in must be a change here too.
    func testTheManifestNamesTheOneSite() throws {
        let m = try XCTUnwrap(JSONSerialization.jsonObject(with: webFile("manifest.json")) as? [String: Any])
        XCTAssertEqual(Set(m.keys), ["manifest_version", "name", "description", "version", "icons", "background", "content_scripts", "permissions"])
        XCTAssertEqual(m["manifest_version"] as? Int, 3)
        XCTAssertEqual(m["permissions"] as? [String], ["nativeMessaging"])
        let scripts = try XCTUnwrap(m["content_scripts"] as? [[String: Any]])
        XCTAssertEqual(scripts.map { $0["world"] as? String }, [nil, "MAIN"])
        for s in scripts {
            XCTAssertEqual(s["matches"] as? [String], ["https://webauthn.io/*"])
            XCTAssertEqual(s["all_frames"] as? Bool, false)
            for f in s["js"] as? [String] ?? [] { XCTAssertFalse(try webFile(f).isEmpty) }
        }
        XCTAssertFalse(try webFile("background.js").isEmpty)
        // App Store Connect refuses the upload without these two.
        XCTAssertEqual((m["background"] as? [String: Any])?["persistent"] as? Bool, false)
        let icons = try XCTUnwrap(m["icons"] as? [String: String])
        XCTAssertFalse(icons.isEmpty)
        for (size, file) in icons { XCTAssertEqual(UIImage(data: try webFile(file))?.size.width, Double(size).map { CGFloat($0) }, file) }
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: webFile("Info.plist"), format: nil) as? [String: Any])
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, PasskeyTrialScreen.extensionID)
        XCTAssertEqual(info["CFBundleShortVersionString"] as? String,
                       Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        let ext = try XCTUnwrap(info["NSExtension"] as? [String: Any])
        XCTAssertEqual(ext["NSExtensionPointIdentifier"] as? String, "com.apple.Safari.web-extension")
        XCTAssertEqual(ext["NSExtensionPrincipalClass"] as? String, "ProsperSafari.SafariWebExtensionHandler")
    }

    /// The app's own group first: the account sign-in is saved without naming one, and must not land in the shared one.
    func testTheKeychainGroups() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func plist(_ path: String) throws -> [String: Any] {
            try XCTUnwrap(PropertyListSerialization.propertyList(
                from: Data(contentsOf: app.appendingPathComponent(path)), format: nil) as? [String: Any])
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

    // MARK: The web files, in JavaScriptCore

    /// A page as the scripts see it. One global object stands for both worlds, `browser` set for the extension's
    /// scripts only. `events` holds what happened, in order.
    private static let fakes = """
        var events = [], sent = [], tags = {}, listeners = {}, reply = {}, answer = null, thrown = null;
        var document = {
            readyState: "complete",
            documentElement: { append: () => events.push("panel") },
            addEventListener: (n, f, o) => (listeners[n] = listeners[n] || []).push({ f, once: o && o.once }),
            dispatchEvent: (e) => {
                const all = listeners[e.type] || [];
                listeners[e.type] = all.filter((l) => !l.once);
                all.forEach((l) => l.f(e));
            },
            createElement: (tag) => {
                const e = { tag, style: {}, handlers: [], append: () => {}, attachShadow: () => ({ append: () => {} }),
                    addEventListener: (_, f) => e.handlers.push(f) };
                (tags[tag] = tags[tag] || []).push(e);
                return e;
            },
        };
        class CustomEvent { constructor(type, o) { this.type = type; this.detail = o && o.detail; } }
        var crypto = { getRandomValues: (a) => a.map((_, i) => i + 1) };
        var buffer = (...b) => new Uint8Array(b).buffer;
        var asked = (op) => (o) => {
            events.push(op); asked.last = o.publicKey;
            if (thrown) throw thrown;
            return answer;
        };
        var navigator = { credentials: { create: asked("create"), get: asked("get") } };
        var native = [];
        var extension = { runtime: {
            id: "x",
            sendMessage: (m) => { events.push("send " + m.kind); sent.push(m); return m.kind === "ask" ? Promise.resolve(reply) : Promise.resolve({ saved: true }); },
            sendNativeMessage: (id, m) => { native.push(m); return Promise.resolve("native"); },
            onMessage: { addListener: (f) => { extension.heard = f; } },
        } };
        var tap = (title, isTrusted = true) => {
            tags.button.find((b) => b.textContent === title).handlers.forEach((f) => f({ isTrusted }));
        };
        var good = { type: "public-key", rawId: buffer(251, 255, 254), response: {
            clientDataJSON: buffer(1), authenticatorData: buffer(2, 3), signature: buffer(4), userHandle: buffer(5) } };
        """

    /// `main`: page.js in the page's own world; "isolated": in the extension's, as Safari 17 would; nil: not there.
    private func page(question: Bool = true, main: String? = "main", pageFirst: Bool = true) throws -> JSContext {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, e in XCTFail("\(e?.toString() ?? "") \(e?.objectForKeyedSubscript("line")?.toString() ?? "")") }
        let btoa: @convention(block) (String) -> String = { s in
            Data(s.unicodeScalars.map { UInt8($0.value) }).base64EncodedString()
        }
        let atob: @convention(block) (String) -> String = { s in
            let d = Data(base64Encoded: s + String(repeating: "=", count: (4 - s.count % 4) % 4)) ?? Data()
            return String(String.UnicodeScalarView(d.map { Unicode.Scalar($0) }))
        }
        js.setObject(btoa, forKeyedSubscript: "btoa" as NSString)
        js.setObject(atob, forKeyedSubscript: "atob" as NSString)
        js.evaluateScript(Self.fakes)
        if question { js.evaluateScript(#"reply = { question: { id: "q1", challenge: "-_8B", rpId: "webauthn.io" } }"#) }
        func run(_ names: [String]) throws { for n in names { js.evaluateScript(String(decoding: try webFile(n), as: UTF8.self)) } }
        js.evaluateScript("var browser = extension")
        // The app's reply comes after both scripts, whichever ran first: WebKit runs page.js before content.js.
        js.evaluateScript("var later = []; extension.runtime.sendMessage = ((send) => (m) => m.kind === 'ask' "
            + "? (send(m), new Promise((done) => later.push(() => done(reply)))) : send(m))(extension.runtime.sendMessage)")
        if !pageFirst { try run(["passkey.js", "content.js"]) }
        if let main {
            if main == "main" { js.evaluateScript("browser = undefined") }
            try run(["passkey.js", "page.js"])
            js.evaluateScript("browser = extension")
        }
        if pageFirst { try run(["passkey.js", "content.js"]) }
        js.evaluateScript("later.forEach((f) => f())")
        return js
    }

    private func value(_ js: JSContext, _ code: String) -> String { js.evaluateScript(code)?.toString() ?? "" }

    func testNoQuestionNoPanel() throws {
        let js = try page(question: false)
        XCTAssertEqual(value(js, "events.join()"), "send ask")
        XCTAssertEqual(value(js, "JSON.stringify(sent)"), #"[{"kind":"ask"}]"#)
        XCTAssertEqual(value(js, "typeof prosperTrialCall"), "undefined")
    }

    func testATapAsksThePasskeyAtOnceAndSendsTheAnswer() throws {
        for (title, world, pageFirst) in [("Sign (extension)", "isolated", true), ("Sign (page)", "main", true), ("Sign (page)", "main", false)] {
            let js = try page(pageFirst: pageFirst)
            js.evaluateScript("answer = Promise.resolve(good); events = []; sent = []")
            // In the same turn as the tap: nothing is awaited before the call.
            XCTAssertEqual(value(js, "tap('\(title)'); events.join()"), "get", title)
            XCTAssertEqual(value(js, "[...asked.last.challenge].join()"), "251,255,1")
            XCTAssertEqual(value(js, "[asked.last.rpId, asked.last.allowCredentials.length, asked.last.userVerification].join()"),
                           "webauthn.io,0,required")
            let sent = try XCTUnwrap(js.evaluateScript("sent[0]")?.toDictionary() as? [String: String])
            XCTAssertEqual(Set(sent.keys), TrialHandler.resultKeys)
            XCTAssertEqual(sent.filter { !$0.value.isEmpty }, [
                "kind": "result", "id": "q1", "op": "get", "world": world, "type": "public-key", "credentialId": "-__-",
                "clientDataJSON": "AQ", "authenticatorData": "AgM", "signature": "BA", "userHandle": "BQ"], title)
            XCTAssertEqual(value(js, "tags.a[0].href"), "prosper://passkey-trial")
        }
    }

    func testMakeTestPasskeySendsThePublicKey() throws {
        let js = try page()
        js.evaluateScript("""
            answer = Promise.resolve({ type: "public-key", rawId: buffer(1), response: { clientDataJSON: buffer(1),
                getAuthenticatorData: () => buffer(9), getPublicKey: () => buffer(8) } });
            events = []; sent = [];
            """)
        XCTAssertEqual(value(js, "tap('Make Test Passkey'); events.join()"), "create")
        XCTAssertEqual(value(js, "[sent[0].op, sent[0].world, sent[0].publicKey, sent[0].authenticatorData].join()"),
                       "create,isolated,CA,CQ")
        XCTAssertEqual(value(js, "[asked.last.authenticatorSelection.residentKey, asked.last.pubKeyCredParams[0].alg].join()"), "required,-7")
    }

    func testAnErrorIsSentWithItsNameAndMessage() throws {
        for title in ["Sign (extension)", "Sign (page)"] {
            for fault in ["answer = Promise.reject({ name: 'NotAllowedError', message: 'No gesture' })",
                          "thrown = { name: 'NotAllowedError', message: 'No gesture' }"] {
                let js = try page()
                js.evaluateScript("sent = []; \(fault); tap('\(title)')")
                XCTAssertEqual(value(js, "[sent[0].errorName, sent[0].errorMessage, sent[0].signature].join()"),
                               "NotAllowedError,No gesture,", title)
            }
            let js = try page()
            js.evaluateScript("sent = []; answer = Promise.resolve(null); tap('\(title)')")
            XCTAssertNotEqual(value(js, "sent[0].errorName"), "", "no credential")
        }
    }

    func testThePagesWorldIsNeverClaimedWithoutIt() throws {
        for main in [nil, "isolated"] {
            let js = try page(main: main)
            js.evaluateScript("events = []; sent = []; answer = Promise.resolve(good); tap('Sign (page)')")
            XCTAssertEqual(value(js, "[events[0], sent[0].world, sent[0].errorName].join()"), "send result,main,NoMainWorld")
        }
    }

    /// The page can click and send events too: neither asks the passkey nor sends an answer on its own.
    func testThePagesOwnClickAndEventDoNothing() throws {
        let js = try page()
        js.evaluateScript("events = []; ['Make Test Passkey', 'Sign (extension)', 'Sign (page)'].forEach((t) => tap(t, false))")
        js.evaluateScript("const n = Object.keys(listeners).find((k) => k.endsWith('-answer'));"
            + "document.dispatchEvent(new CustomEvent(n, { detail: '{}' }))")
        XCTAssertEqual(value(js, "events.join()"), "")
        // After a tap: one answer, with our keys only, and one that isn't JSON is an error.
        js.evaluateScript("answer = new Promise(() => {}); sent = []; tap('Sign (page)');"
            + "document.dispatchEvent(new CustomEvent(n, { detail: '{\"kind\":\"x\",\"more\":\"y\",\"signature\":\"z\"}' }));"
            + "document.dispatchEvent(new CustomEvent(n, { detail: '{}' }))")
        XCTAssertEqual(value(js, "[sent.length, sent[0].kind, sent[0].more, sent[0].signature].join()"), "1,result,,z")
        js.evaluateScript("sent = []; tap('Sign (page)'); document.dispatchEvent(new CustomEvent(n, { detail: 'x' }))")
        XCTAssertEqual(value(js, "sent[0].errorName"), "BadAnswer")
    }

    func testTheBackgroundPassesOnlyTheSitesTopFrame() throws {
        let js = try page()
        js.evaluateScript(String(decoding: try webFile("background.js"), as: UTF8.self))
        for sender in ["{ frameId: 1, url: 'https://webauthn.io/' }", "{ frameId: 0, url: 'https://webauthn.io.evil.example/' }",
                       "{ frameId: 0, url: 'http://webauthn.io/' }", "{ frameId: 0 }"] {
            XCTAssertEqual(value(js, "String(extension.heard({ kind: 'ask' }, \(sender))) + native.length"), "undefined0", sender)
        }
        js.evaluateScript("extension.heard({ kind: 'ask' }, { frameId: 0, url: 'https://webauthn.io/' })")
        XCTAssertEqual(value(js, "JSON.stringify(native)"), #"[{"kind":"ask"}]"#)
    }

    /// Nothing of a question or an answer in a log, and no code made from text.
    func testNoLogsAndNoCodeFromText() throws {
        for f in ["background.js", "passkey.js", "content.js", "page.js"] {
            let code = String(decoding: try webFile(f), as: UTF8.self)
            for word in ["console.", "eval(", "innerHTML", "Function(", "import(", "fetch("] {
                XCTAssertFalse(code.contains(word), "\(f): \(word)")
            }
        }
    }
}
