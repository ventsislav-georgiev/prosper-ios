import JavaScriptCore
import XCTest
@testable import Prosper

/// #3582: the files of the Safari extension as they are built into the app.
@MainActor
final class SafariExtensionTests: XCTestCase {
    private func file(_ name: String) throws -> Data {
        let plugins = try XCTUnwrap(Bundle.main.builtInPlugInsURL)
        return try Data(contentsOf: plugins.appendingPathComponent("ProsperSafari.appex/\(name)"))
    }

    /// Another host, permission, script or world must be a change here too.
    func testTheManifestNamesExactAddressesAndOneWorld() throws {
        let m = try XCTUnwrap(JSONSerialization.jsonObject(with: file("manifest.json")) as? [String: Any])
        XCTAssertEqual(Set(m.keys), ["manifest_version", "name", "description", "version", "icons", "background", "content_scripts", "permissions"])
        XCTAssertEqual(m["manifest_version"] as? Int, 3)
        XCTAssertEqual(m["name"] as? String, "Prosper Sign-in")
        XCTAssertEqual(m["permissions"] as? [String], ["nativeMessaging"])
        let scripts = try XCTUnwrap(m["content_scripts"] as? [[String: Any]]), script = try XCTUnwrap(scripts.first)
        XCTAssertEqual(scripts.count, 1)
        XCTAssertEqual(Set(script.keys), ["matches", "js", "run_at", "all_frames"], "no `world`: the extension's own")
        XCTAssertEqual(script["js"] as? [String], ["content.js"])
        XCTAssertEqual(script["all_frames"] as? Bool, false)

        // Google is missing ON PURPOSE: the operator allows it only after the security reader has passed the code (#3582). Then its
        // line goes into the manifest, and this list becomes empty.
        let notYet = ["accounts.google.com"]
        let hosts = PasskeyAsk.passkeyHosts.keys.filter { !notYet.contains($0) }.sorted()
        XCTAssertEqual(hosts, ["webauthn.io"])
        XCTAssertEqual(script["matches"] as? [String], hosts.map { "https://\($0)/robots.txt" })

        // App Store Connect refuses the upload without these two.
        XCTAssertEqual((m["background"] as? [String: Any])?["persistent"] as? Bool, false)
        let icons = try XCTUnwrap(m["icons"] as? [String: String])
        XCTAssertFalse(icons.isEmpty)
        for (size, name) in icons { XCTAssertEqual(UIImage(data: try file(name))?.size.width, Double(size).map { CGFloat($0) }, name) }
    }

    func testTheTargetKeepsItsIdAndHasTheNewName() throws {
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: file("Info.plist"), format: nil) as? [String: Any])
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, "eu.illegible.prosperios.safari")
        XCTAssertEqual(info["CFBundleDisplayName"] as? String, "Prosper Sign-in")
        XCTAssertEqual(info["CFBundleShortVersionString"] as? String, Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        let ext = try XCTUnwrap(info["NSExtension"] as? [String: Any])
        XCTAssertEqual(ext["NSExtensionPointIdentifier"] as? String, "com.apple.Safari.web-extension")
        XCTAssertEqual(ext["NSExtensionPrincipalClass"] as? String, "ProsperSafari.SafariWebExtensionHandler")
        for name in ["page.js", "passkey.js"] { XCTAssertThrowsError(try file(name), name) }
    }

    func testNoLogNoWayOutAndNoCodeFromText() throws {
        for name in ["background.js", "content.js"] {
            let code = String(decoding: try file(name), as: UTF8.self)
            for word in ["console", "eval(", "innerHTML", "Function(", "import(", "fetch(", "XMLHttp", "dispatchEvent", "CustomEvent", "postMessage(", "localStorage",
                         "sessionStorage", "credentials.create", "dataset"] {
                XCTAssertFalse(code.contains(word), "\(name): \(word)")
            }
        }
    }

    // MARK: in JavaScriptCore

    /// A page as the script sees it. `shown` holds what was put on the page, `told` the messages to the app.
    private static let fakes = """
        var told = [], replies = {}, calls = [], shown = [], native = [], waits = [], isFocused = true;
        var emitter = () => { const all = {}; return { all,
            addEventListener: (n, f) => { (all[n] = all[n] || []).push(f); },
            removeEventListener: (n, f) => { all[n] = (all[n] || []).filter((g) => g !== f); } }; };
        var fire = (on, n, e) => (on.all[n] || []).slice().forEach((f) => f(e));
        var element = (tag) => { const e = { ...emitter(), tag, style: {}, kids: [], attributes: {}, textContent: "", isGone: false,
            append: (...k) => e.kids.push(...k), remove: () => { e.isGone = true; }, setAttribute: (n, v) => { e.attributes[n] = v; },
            attachShadow: (o) => { e.mode = o.mode; return e; } }; return e; };
        var all = (e) => e.isGone ? [] : [e, ...e.kids.flatMap(all)];
        var find = (test) => shown.flatMap(all).find(test);
        var line = () => find((e) => e.attributes.role === "status")?.textContent ?? "none";
        var button = () => find((e) => e.tag === "button");
        var tap = (isTrusted = true) => { const b = button(); if (b) fire(b, "click", { isTrusted }); };
        var document = { ...emitter(), readyState: "complete", visibilityState: "visible", hasFocus: () => isFocused,
            documentElement: { append: (e) => shown.push(e) }, createElement: element };
        var page = emitter(), addEventListener = page.addEventListener, removeEventListener = page.removeEventListener;
        var location = { origin: "https://login.shop.example" };
        var setTimeout = (f, ms) => { waits.push(ms); Promise.resolve().then(f); };
        var buffer = (...b) => new Uint8Array(b).buffer;
        var good = { rawId: buffer(251, 255, 254), response: {
            clientDataJSON: buffer(1), authenticatorData: buffer(2, 3), signature: buffer(4), userHandle: null } };
        var navigator = { credentials: { get: (o) => new Promise((done, fail) => calls.push({ o: o.publicKey, done, fail })) } };
        var browser = { runtime: {
            getManifest: () => (MANIFEST),
            sendMessage: (m) => { told.push(m); const r = replies[m.kind]; return r === "throw" ? Promise.reject(Error()) : Promise.resolve(typeof r === "function" ? r() : r); },
            sendNativeMessage: (id, m) => { native.push(m); return Promise.resolve("native"); },
            onMessage: { addListener: (f) => { browser.heard = f; } },
        } };
        replies.ask = { q: "q1", origin: "https://login.shop.example", rpId: "shop.example", challenge: "-_8B", keyIds: ["AQI", "_w"], mac: "Studio" };
        replies.call = { call: true }; replies.answer = { taken: true };
        """

    private func page(_ setup: String = "", run: String = "content.js") throws -> JSContext {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, e in XCTFail("\(e?.toString() ?? "") \(e?.objectForKeyedSubscript("line")?.toString() ?? "")") }
        let btoa: @convention(block) (String) -> String = { Data($0.unicodeScalars.map { UInt8($0.value) }).base64EncodedString() }
        let atob: @convention(block) (String) -> String = { text in
            let data = Data(base64Encoded: text + String(repeating: "=", count: (4 - text.count % 4) % 4)) ?? Data()
            return String(String.UnicodeScalarView(data.map { Unicode.Scalar($0) }))
        }
        js.setObject(btoa, forKeyedSubscript: "btoa" as NSString)
        js.setObject(atob, forKeyedSubscript: "atob" as NSString)
        js.evaluateScript(Self.fakes.replacingOccurrences(of: "MANIFEST", with: String(decoding: try file("manifest.json"), as: UTF8.self)))
        js.evaluateScript(setup)
        js.evaluateScript(String(decoding: try file(run), as: UTF8.self))
        return js
    }

    private func value(_ js: JSContext, _ code: String) -> String { js.evaluateScript(code)?.toString() ?? "" }
    private func kinds(_ js: JSContext) -> String { value(js, "told.map((m) => m.kind).join()") }

    func testWithoutAQuestionNothingShows() throws {
        for reply in ["{}", "undefined", "'throw'", "{ ...replies.ask, origin: 'https://other.test' }", "{ check: 'yes' }"] {
            let js = try page("replies.ask = \(reply)")
            XCTAssertEqual(value(js, "[shown.length, calls.length].join()"), "0,0", reply)
            XCTAssertEqual(value(js, "JSON.stringify(told)"), #"[{"kind":"ask"}]"#, reply)
        }
    }

    func testCheckSaysThatItWorksAndAsksNoPasskey() throws {
        let js = try page("replies.ask = { check: true }")
        XCTAssertEqual(value(js, "[line(), typeof button(), calls.length, told.length].join()"), "It works. Go back to Prosper.,undefined,0,1")
    }

    func testThePasskeyIsAskedOnceByItselfWithTheKeyIds() throws {
        let js = try page()
        XCTAssertEqual(kinds(js), "ask,call")
        XCTAssertEqual(value(js, "calls.length"), "1")
        XCTAssertEqual(value(js, "[...calls[0].o.challenge].join()"), "251,255,1")
        XCTAssertEqual(value(js, "calls[0].o.allowCredentials.map((k) => k.type + [...k.id].join('-')).join()"), "public-key1-2,public-key255")
        XCTAssertEqual(value(js, "[calls[0].o.rpId, calls[0].o.userVerification].join()"), "shop.example,required")
        XCTAssertEqual(value(js, "[line(), button().textContent, button().attributes['aria-label']].join('|')"), "Signing in on Studio|Sign In|Sign in on Studio with your passkey")
        XCTAssertEqual(value(js, "[shown.length, shown[0].mode, shown[0].kids[0].attributes['aria-label'], shown[0].kids[0].attributes.role].join()"), "1,closed,Prosper,region")
        js.evaluateScript("fire(document, 'visibilitychange'); fire(page, 'focus')")
        XCTAssertEqual(value(js, "calls.length"), "1")
    }

    func testAReloadShowsTheButtonOnly() throws {
        for reply in ["{ call: false }", "{}", "'throw'"] {
            let js = try page("replies.call = \(reply)")
            XCTAssertEqual(value(js, "calls.length"), "0", reply)
            js.evaluateScript("tap()")
            XCTAssertEqual(value(js, "calls.length"), "1", "the button: \(reply)")
        }
    }

    func testTheOneCallWaitsUntilThePageIsInFront() throws {
        for (hide, show) in [("document.visibilityState = 'hidden'", "document.visibilityState = 'visible'; fire(document, 'visibilitychange')"),
                             ("isFocused = false", "isFocused = true; fire(page, 'focus')")] {
            let js = try page(hide)
            XCTAssertEqual(kinds(js), "ask", "the one call is not used up")
            js.evaluateScript(show)
            XCTAssertEqual(kinds(js), "ask,call", show)
            XCTAssertEqual(value(js, "calls.length"), "1")
        }
        let js = try page("replies.call = () => { document.visibilityState = 'hidden'; return { call: true }; }")
        XCTAssertEqual(value(js, "calls.length"), "0", "it went away in between")
    }

    func testATapBeforeTheOneCallIsNotAskedTwice() throws {
        let js = try page("isFocused = false")
        js.evaluateScript("tap(); isFocused = true; fire(page, 'focus')")
        XCTAssertEqual(value(js, "calls.length"), "1")
        XCTAssertEqual(kinds(js), "ask")
        let second = try page("replies.call = () => { tap(); return { call: true }; }")
        XCTAssertEqual(value(second, "calls.length"), "1")
    }

    func testAMadeClickDoesNothingAndATapCallsAtOnce() throws {
        let js = try page("replies.call = {}")
        XCTAssertEqual(value(js, "tap(false); calls.length"), "0")
        XCTAssertEqual(value(js, "tap(); calls.length"), "1", "in the same turn as the tap")
    }

    func testTheAnswerGoesToTheAppOnceAndThePanelFollows() throws {
        let js = try page("replies.state = () => ({ sent: waits.length === 3 })")
        js.evaluateScript("tap(); var lines = []; replies.answer = () => { lines.push(line(), typeof button()); return { taken: true }; }; calls[0].done(good); calls[1].done(good)")
        XCTAssertEqual(value(js, "JSON.stringify(told.filter((m) => m.kind === 'answer'))"),
                       #"[{"kind":"answer","q":"q1","keyId":"-__-","clientDataJSON":"AQ","authenticatorData":"AgM","signature":"BA","userHandle":""}]"#)
        XCTAssertEqual(value(js, "lines.join()"), "Sending to your Mac,undefined")
        XCTAssertEqual(value(js, "[line(), waits.join()].join('|')"), "Your Mac has it. You can go back.|1000,1000,1000")
    }

    func testThePanelSaysToGoBackWhenTheMacIsNotReached() throws {
        for (setup, states) in [("replies.answer = {}", 0), ("replies.answer = 'throw'", 0), ("replies.state = {}", 20)] {
            let js = try page(setup)
            js.evaluateScript("calls[0].done(good)")
            XCTAssertEqual(value(js, "line()"), "Go back to Prosper to finish.", setup)
            XCTAssertEqual(value(js, "told.filter((m) => m.kind === 'state').length"), "\(states)", setup)
        }
    }

    func testAnErrorIsToldWithoutItsWordsAndTheButtonStays() throws {
        for fault in ["calls[0].fail({ name: 'NotAllowedError', message: 'secret' })", "calls[0].done(null)"] {
            let js = try page()
            js.evaluateScript(fault)
            XCTAssertEqual(value(js, "JSON.stringify(told.at(-1))"), #"{"kind":"failed","q":"q1"}"#, fault)
            js.evaluateScript("tap(); calls[1].done(good)")
            XCTAssertEqual(value(js, "told.filter((m) => m.kind === 'answer').length"), "1", fault)
        }
        let js = try page("navigator.credentials.get = () => { throw Error(); }")
        XCTAssertEqual(kinds(js), "ask,call,failed")
        // A tap ends the call before it: that is not the person's answer.
        let two = try page()
        two.evaluateScript("tap(); calls[0].fail({})")
        XCTAssertEqual(kinds(two), "ask,call")
        two.evaluateScript("calls[1].fail({})")
        XCTAssertEqual(kinds(two), "ask,call,failed")
    }

    /// The panel is added after what is there, and only when the page has its text.
    func testThePageStaysAsItIs() throws {
        let js = try page("document.readyState = 'loading'")
        XCTAssertEqual(value(js, "shown.length"), "0")
        js.evaluateScript("fire(document, 'DOMContentLoaded')")
        XCTAssertEqual(value(js, "shown.length"), "1")
        let words = value(js, "JSON.stringify(shown.flatMap(all).map((e) => [e.textContent, e.attributes]))")
        for word in ["q1", "-_8B", "AQI", "shop.example"] { XCTAssertFalse(words.contains(word), word) }
    }

    func testTheBackgroundPassesOnlyThePagesOfTheManifest() throws {
        let js = try page(run: "background.js")
        for sender in ["{ frameId: 1, url: 'https://webauthn.io/robots.txt' }", "{ frameId: 0, url: 'https://webauthn.io/' }", "{ frameId: 0 }",
                       "{ frameId: 0, url: 'https://webauthn.io.other.test/robots.txt' }", "{ frameId: 0, url: 'http://webauthn.io/robots.txt' }",
                       "{ frameId: 0, url: 'https://accounts.google.com/robots.txt' }"] {
            XCTAssertEqual(value(js, "String(browser.heard({ kind: 'ask' }, \(sender))) + native.length"), "undefined0", sender)
        }
        js.evaluateScript("browser.heard({ kind: 'ask', page: 'https://other.test/robots.txt' }, { frameId: 0, url: 'https://webauthn.io/robots.txt?x' })")
        XCTAssertEqual(value(js, "JSON.stringify(native)"), #"[{"kind":"ask","page":"https://webauthn.io/robots.txt?x"}]"#, "the address is the browser's, not the script's")
    }
}
