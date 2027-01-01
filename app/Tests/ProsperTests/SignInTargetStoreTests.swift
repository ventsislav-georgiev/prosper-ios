import SwiftUI
import XCTest
@testable import Prosper

/// #3584: the targets of the phone: their file, the form and the rows.
@MainActor
final class SignInTargetStoreTests: XCTestCase {
    private var folder = URL.temporaryDirectory
    private var store: SignInTargetStore { SignInTargetStore(file: folder.appendingPathComponent("new/SignInTargets.json")) }

    override func setUp() async throws { folder = URL.temporaryDirectory.appendingPathComponent("sign-in-\(UUID().uuidString)") }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func target(_ name: String) throws -> SignInTarget { try SignInTarget(PasskeySample.raw(name), for: name) }
    private func refusal(_ draft: SignInTargetDraft) -> SignInTarget.Refusal? { do { _ = try draft.checked(); return nil } catch { return error } }

    // MARK: The file

    func testSaveReadChangeDelete() throws {
        XCTAssertEqual(try store.load(), [], "no file yet")
        try store.save(target("a"))
        try store.save(target("b"))
        XCTAssertEqual(try store.load(), [PasskeySample.raw("a"), PasskeySample.raw("b")])
        XCTAssertEqual(try store.target("b"), try target("b"))
        XCTAssertNil(try store.target("c"))
        try store.save(target("c"), replacing: "a")
        XCTAssertEqual(try store.load().map(\.name), ["c", "b"], "in its place")
        try store.save(target("c"), replacing: "c")
        XCTAssertThrowsError(try store.save(target("b"))) { XCTAssertEqual($0 as? SignInTargetStore.Failure, .taken) }
        XCTAssertThrowsError(try store.save(target("b"), replacing: "c")) { XCTAssertEqual($0 as? SignInTargetStore.Failure, .taken) }
        try store.delete("c")
        XCTAssertEqual(try store.load().map(\.name), ["b"])
    }

    func testTheFileIsTheAppsOwnAndProtected() throws {
        let file = SignInTargetStore().file
        XCTAssertEqual(file.deletingLastPathComponent().standardizedFileURL, URL.applicationSupportDirectory.standardizedFileURL)
        try store.save(target("a"))
        // The simulator keeps no protection with a file, so only what is asked for can be seen here.
        XCTAssertTrue(SignInTargetStore.writing.contains(.completeFileProtection))
    }

    func testADamagedFileIsNotEmptied() throws {
        try store.save(target("a"))
        let damaged = Data(try Data(contentsOf: store.file).dropLast(9))
        try damaged.write(to: store.file)
        for change in [{ try self.store.save(self.target("b")) }, { try self.store.delete("a") }, { _ = try self.store.load() }, { _ = try self.store.target("a") }] as [() throws -> Void] {
            XCTAssertThrowsError(try change()) { XCTAssertEqual($0 as? SignInTargetStore.Failure, .damaged) }
        }
        XCTAssertEqual(try Data(contentsOf: store.file), damaged, "as it was")
        let stage = SignInStage(List { SignInTargetSection(store: store) })
        defer { stage.close() }
        XCTAssertTrue(stage.labels.contains("Your targets could not be read. Nothing in them was changed."), "\(stage.labels)")
        XCTAssertFalse(stage.labels.contains("Add Target"))
        XCTAssertTrue(stage.labels.contains("Delete All Targets"))
        XCTAssertEqual(try Data(contentsOf: store.file), damaged)
        try store.deleteAll()
        XCTAssertEqual(try store.load(), [])
    }

    func testAFileThatCannotBeOpenedIsAnError() throws {
        try FileManager.default.createDirectory(at: store.file, withIntermediateDirectories: true)   // a folder in its place
        XCTAssertThrowsError(try store.load()) { XCTAssertEqual($0 as? SignInTargetStore.Failure, .unreadable) }
        XCTAssertThrowsError(try store.save(target("a")))
    }

    func testAKeptTargetIsCheckedAgain() throws {
        var raw = PasskeySample.raw("a")
        raw.sites.append("okta.com")
        try FileManager.default.createDirectory(at: store.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode([raw]).write(to: store.file)
        XCTAssertThrowsError(try store.target("a")) { XCTAssertEqual($0 as? SignInTarget.Refusal, .never) }
        let stage = SignInStage(NavigationStack { List { SignInTargetSection(store: store) } })
        defer { stage.close() }
        XCTAssertTrue(stage.labels.contains { $0.contains("Prosper does not take this target any more. Check its hosts.") }, "\(stage.labels)")
    }

    // MARK: Making one

    func testTheStartAddressMakesSiteAndName() throws {
        var draft = SignInTargetDraft()
        try draft.paste(" https://admin.shop.example/x\n")
        XCTAssertEqual(try draft.checked().raw, .init(name: "admin-shop", start: "https://admin.shop.example/x", sites: ["admin.shop.example"],
                                                      signin: ["accounts.google.com"], parts: ["www.gstatic.com"]))
        try draft.paste("https://pay.shop.example/")
        XCTAssertEqual([draft.name, draft.sites], ["pay-shop", "pay.shop.example"], "the one before is gone")
        draft.name = "mine"
        draft.sites += "\nmore.example"
        try draft.paste("https://shop.example/")
        XCTAssertEqual([draft.name, draft.sites], ["mine", "shop.example\nmore.example"], "what the person wrote stays")
    }

    func testARefusedAddressChangesNothing() throws {
        var draft = SignInTargetDraft()
        try draft.paste("https://shop.example/")
        let before = draft
        for (text, why) in [("", .start), ("shop.example", .start), ("http://shop.example/", .start), ("https://me:word@shop.example/", .start), ("https://shop.example:444/", .start),
                            ("https://192.0.2.1/", .host), ("https://accounts.google.com/", .never), ("https://shop.okta.com/", .never)] as [(String, SignInTarget.Refusal)] {
            XCTAssertThrowsError(try draft.paste(text), text) { XCTAssertEqual($0 as? SignInTarget.Refusal, why, text) }
            XCTAssertEqual(draft, before, text)
        }
    }

    func testAnUnknownTargetTakesOnlyTheName() throws {
        for name in ["billing", "admin.shop.example", "openai-admin"] {
            var draft = SignInTargetDraft(asked: name)
            XCTAssertEqual([draft.name, draft.start, draft.sites, draft.signin, draft.parts], [name, "", "", "accounts.google.com", "www.gstatic.com"], "no host, whatever the name is")
            XCTAssertNotNil(refusal(draft))
            try draft.paste("https://shop.example/")
            XCTAssertEqual(try draft.checked().raw.name, name)
            draft.name = "other"
            XCTAssertEqual(refusal(draft), .name, "it stays the one that was asked for")
        }
        XCTAssertEqual(refusal({ var draft = SignInTargetDraft(asked: "a b"); try? draft.paste("https://shop.example/"); return draft }()), .name)
    }

    func testAHostOfMoreHostsIsChecked() {
        var draft = SignInTargetDraft(PasskeySample.raw("a"))
        XCTAssertEqual(try draft.checked().raw, PasskeySample.raw("a"), "there and back")
        draft.parts = "cdn.example, b.example\n\nc.example"
        XCTAssertEqual(try draft.checked().raw.parts, ["cdn.example", "b.example", "c.example"])
        draft.parts = "*.example"
        XCTAssertEqual(refusal(draft), .host)
        draft.parts = ""
        draft.sites += "\n1password.com"
        XCTAssertEqual(refusal(draft), .never)
    }

    func testTheReadyOneIsATarget() throws {
        let openAI = try SignInTarget(SignInTargetDraft.openAI, for: "openai-admin")
        XCTAssertTrue(openAI.isConsole)
        XCTAssertEqual(openAI.asking, ["admin.openai.com", "auth.openai.com", "accounts.google.com"])
        XCTAssertEqual(openAI.raw.parts, ["auth-cdn.oaistatic.com", "openaiapi-site.azureedge.net", "api.openai.com", "challenges.cloudflare.com", "www.gstatic.com"])
    }

    // MARK: The form

    func testOpenAIIsOneTapAndOnlyOnce() throws {
        let button = "Add OpenAI Admin, admin.openai.com"
        func labels(_ form: SignInTargetForm) -> [String] {
            let stage = SignInStage(NavigationStack { form })
            defer { stage.close() }
            return stage.labels
        }
        XCTAssertFalse(labels(SignInTargetForm(store: store, asked: "billing")).contains(button), "not for another name")
        XCTAssertTrue(labels(SignInTargetForm(store: store, asked: "openai-admin")).contains(button))
        let stage = SignInStage(NavigationStack { SignInTargetForm(store: store) })
        defer { stage.close() }
        stage.tap(button)
        XCTAssertEqual(try store.load(), [SignInTargetDraft.openAI])
        XCTAssertFalse(labels(SignInTargetForm(store: store)).contains(button), "it is there already")
    }

    func testARefusedTargetIsNotSaved() throws {
        var draft = SignInTargetDraft(PasskeySample.raw("a"))
        draft.sites = "okta.com\nshop.example"
        let stage = SignInStage(NavigationStack { SignInTargetForm(store: store, draft: draft) })
        defer { stage.close() }
        XCTAssertTrue(stage.labels.contains("Prosper never lets an agent into this site: it guards your account or your passwords."), "\(stage.labels)")
        let save = try XCTUnwrap(stage.buttons.first { $0.accessibilityLabel == "Save" })
        XCTAssertTrue(save.accessibilityTraits.contains(.notEnabled))
        _ = save.accessibilityActivate()
        XCTAssertEqual(try store.load(), [])
    }

    func testThePasteButtonFillsTheForm() throws {
        let stage = SignInStage(NavigationStack { SignInTargetForm(store: store) })
        defer { stage.close() }
        func find(_ view: UIView) -> UIPasteControl? { view as? UIPasteControl ?? view.subviews.lazy.compactMap(find).first }
        let paste = try XCTUnwrap(find(stage.host.view))
        XCTAssertGreaterThanOrEqual(paste.bounds.height, 44)
        XCTAssertTrue(stage.labels.contains("Paste"), "\(stage.labels)")
        // What the system does after a tap; the clipboard itself is not read here.
        paste.target?.paste?(itemProviders: [NSItemProvider(object: "https://admin.shop.example/x" as NSString)])
        SignInStage.spin(0.5)
        XCTAssertTrue(stage.labels.contains("https://admin.shop.example/x"), "\(stage.labels)")
        stage.tap("Save")
        XCTAssertEqual(try store.load().map(\.name), ["admin-shop"])
    }

    func testSaveChangesTheOneThatWasOpened() throws {
        try store.save(target("a"))
        try store.save(target("b"))
        func save(as name: String) -> [String] {
            var draft = SignInTargetDraft(PasskeySample.raw("a"))
            draft.name = name
            let stage = SignInStage(NavigationStack { SignInTargetForm(store: store, original: PasskeySample.raw("a"), draft: draft) })
            defer { stage.close() }
            stage.tap("Save")
            return stage.labels
        }
        XCTAssertTrue(save(as: "b").contains("Another target has this name."))
        XCTAssertEqual(try store.load().map(\.name), ["a", "b"])
        _ = save(as: "c")
        XCTAssertEqual(try store.load().map(\.name), ["c", "b"])
    }

    func testShots() throws {
        var bad = SignInTargetDraft(PasskeySample.raw("admin-shop"))
        bad.sites = "shop.example\nokta.com"
        try SignInStage.shots([
            ("form-new", AnyView(NavigationStack { SignInTargetForm(store: store) })),
            ("form-asked", AnyView(NavigationStack { SignInTargetForm(store: store, asked: "billing") })),
            ("form-edit", AnyView(NavigationStack { SignInTargetForm(store: store, original: PasskeySample.raw("admin-shop")) })),
            ("form-refused", AnyView(NavigationStack { SignInTargetForm(store: store, draft: bad) })),
        ])
    }
}
