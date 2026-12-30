import Intents
import SwiftUI
import XCTest
import UIKit
import UniformTypeIdentifiers
@testable import Prosper

/// Share › Prosper (#610): what was shared reaches the session as the terminal's own paste
/// keys send it, never with a Return, through an App Group handoff the app takes once.
@MainActor
final class ShareTests: XCTestCase {
    private let mac = UUID()
    private var dir: URL!
    private var suite: String!
    /// What reached the suggestions' store (#2798), in place of the system's.
    private var donated: [INInteraction] = []
    private var deleted: [String] = []
    private var deletedAll = 0
    private let system = (ShareSuggestions.donate, ShareSuggestions.delete, ShareSuggestions.deleteAll)

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("share-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        suite = "share-tests-\(UUID().uuidString)"
        let (d, s) = (dir, suite!)
        ShareInbox.dir = { d }
        ShareInbox.defaults = { UserDefaults(suiteName: s) }
        SessionsSnapshot.dir = { d }
        ShareInbox.pending = nil
        ShareSuggestions.donate = { [unowned self] in donated.append($0) }
        ShareSuggestions.delete = { [unowned self] in deleted.append($0) }
        ShareSuggestions.deleteAll = { [unowned self] in deletedAll += 1 }
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        UserDefaults().removePersistentDomain(forName: suite)
        ShareInbox.dir = { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ShareInbox.group) }
        ShareInbox.defaults = { UserDefaults(suiteName: ShareInbox.group) }
        SessionsSnapshot.dir = { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: SessionsSnapshot.group) }
        ShareInbox.pending = nil
        (ShareSuggestions.donate, ShareSuggestions.delete, ShareSuggestions.deleteAll) = system
        super.tearDown()
    }

    private func item(text: String? = nil, image: Data? = nil, session: String = "main") -> ShareItem {
        ShareItem(target: ShareTarget(machine: mac, session: session), text: text, image: image)
    }

    private static let open = Array("\u{1b}[200~".utf8), close = Array("\u{1b}[201~".utf8)

    /// A JPEG `width`×`height`, no alpha.
    private func jpeg(_ width: Int, _ height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
            .jpegData(withCompressionQuality: 0.8) { c in
                UIColor.systemTeal.setFill()
                c.fill(CGRect(x: 0, y: 0, width: width, height: height))
            }
    }

    // MARK: - Payload → bytes

    func testTextIsOneBracketedPasteWithItsNewlineInsideAndNoReturn() {
        let out = item(text: "echo one\nrm -rf x").outbound
        XCTAssertEqual(out, [.bytes(Self.open + Array("echo one\nrm -rf x".utf8) + Self.close)],
                       "one paste, the newline inside it")
        guard case .bytes(let b) = out.last else { return XCTFail("no bytes") }
        XCTAssertEqual(Array(b.suffix(Self.close.count)), Self.close, "nothing after the closer: no Return, nothing runs")
    }

    /// The pasted text is sanitized as every paste is: a shared closer can't end it early.
    func testAnInjectedCloserCannotEndThePaste() {
        guard case .bytes(let b) = item(text: "a\u{1b}[201~\rrm -rf x").outbound.first else { return XCTFail("no bytes") }
        XCTAssertEqual(b.count(where: { $0 == 0x1b }), 2, "only the paste's own opener and closer keep ESC")
        XCTAssertNotEqual(b.last, 0x0d)
    }

    func testLinkGoesAsItsText() async throws {
        let model = ShareModel(machines: [])
        await model.load([NSItemProvider(object: URL(string: "https://example.com/a?b=1")! as NSURL)])
        XCTAssertEqual(model.text, "https://example.com/a?b=1")
        XCTAssertEqual(item(text: model.text).outbound, [.bytes(Self.open + Array("https://example.com/a?b=1".utf8) + Self.close)])
    }

    func testTextsAndLinksJoinALineApartAndAFileIsRefused() async throws {
        let model = ShareModel(machines: [])
        await model.load([NSItemProvider(object: "look" as NSString),
                          NSItemProvider(object: URL(string: "https://example.com")! as NSURL)])
        XCTAssertEqual(model.text, "look\nhttps://example.com")
        XCTAssertFalse(model.unusable)

        let file = ShareModel(machines: [])
        await file.load([NSItemProvider(object: dir.appendingPathComponent("x.pdf") as NSURL)])
        XCTAssertNil(file.text)
        XCTAssertTrue(file.unusable, "a file is not text: the sheet says what it takes")
    }

    /// A provider registered by type, as a share sheet's text arrives cross-process (#610 QA):
    /// an attributed string, UTF-8 data, or a string under public.utf8-plain-text, all as "look".
    func testTextRegisteredByTypeIsRead() async throws {
        func registered(_ value: NSSecureCoding) -> NSItemProvider {
            let p = NSItemProvider()
            p.registerItem(forTypeIdentifier: UTType.plainText.identifier) { completion, _, _ in completion?(value, nil) }
            return p
        }
        let cases: [(String, NSItemProvider)] = [
            ("attributed", registered(NSAttributedString(string: "look"))),
            ("data", registered(Data("look".utf8) as NSData)),
            ("utf8 item", NSItemProvider(item: "look" as NSString, typeIdentifier: UTType.utf8PlainText.identifier)),
        ]
        for (name, p) in cases {
            let model = ShareModel(machines: [])
            await model.load([p])
            XCTAssertEqual(model.text, "look", name)
            XCTAssertFalse(model.unusable, name)
        }

        let joined = ShareModel(machines: [])
        await joined.load([registered(NSAttributedString(string: "text")),
                           NSItemProvider(object: URL(string: "https://example.com")! as NSURL)])
        XCTAssertEqual(joined.text, "text\nhttps://example.com")

        let rtf = NSItemProvider()
        let rtfData = Data(#"{\rtf1\ansi look}"#.utf8)
        rtf.registerItem(forTypeIdentifier: UTType.rtf.identifier) { completion, _, _ in completion?(rtfData as NSData, nil) }
        let rich = ShareModel(machines: [])
        await rich.load([rtf])
        XCTAssertFalse(rich.text?.contains("rtf1") ?? false, "no RTF markup is pasted")

        let file = ShareModel(machines: [])
        await file.load([NSItemProvider(object: dir.appendingPathComponent("x.pdf") as NSURL)])
        XCTAssertTrue(file.unusable)
    }

    /// The extension item's own text stands in only when no provider gave text or an image.
    func testExtensionItemTextIsTheLastFallback() async throws {
        let empty = NSItemProvider()
        empty.registerItem(forTypeIdentifier: UTType.plainText.identifier) { completion, _, _ in completion?(nil, nil) }
        let model = ShareModel(machines: [])
        await model.load([empty], fallback: "one\ntwo")
        XCTAssertEqual(model.text, "one\ntwo")
        XCTAssertFalse(model.unusable)

        let both = ShareModel(machines: [])
        await both.load([NSItemProvider(item: "look" as NSString, typeIdentifier: UTType.utf8PlainText.identifier)], fallback: "look")
        XCTAssertEqual(both.text, "look", "not appended twice")

        let none = ShareModel(machines: [])
        await none.load([empty], fallback: "")
        XCTAssertTrue(none.unusable)
    }

    // MARK: - Image

    /// The Paste key's image path: the Mac's clipboard, then ^V; any text after, as its paste.
    func testImageGoesToTheClipboardThenCtrlVThenTheText() {
        let png = Data([0x89, 0x50, 0x4e, 0x47])
        XCTAssertEqual(item(text: "see", image: png).outbound,
                       [.clipboard(png), .bytes([0x16]), .bytes(Self.open + Array("see".utf8) + Self.close)])
    }

    func testImageIsCutToItsSideAsPNG() async throws {
        let model = ShareModel(machines: [])
        await model.load([NSItemProvider(item: jpeg(3000, 1000) as NSData, typeIdentifier: UTType.jpeg.identifier)])
        let png = try XCTUnwrap(model.image, "a shared JPEG gave no image")
        XCTAssertEqual(Array(png.prefix(4)), [0x89, 0x50, 0x4e, 0x47], "the Mac's clipboard is read as PNG")
        let size = try XCTUnwrap(UIImage(data: png)).size
        XCTAssertEqual(size.width, ShareInbox.imageSide)
        XCTAssertEqual(size.height, (ShareInbox.imageSide / 3).rounded(), accuracy: 1)
        XCTAssertNil(ShareInbox.png(Data("not an image".utf8)))
    }

    /// Delivered before the session is live, the image and its ^V still land, in order, once it is.
    func testDeliveryWaitsForTheSessionAndKeepsOrder() async throws {
        let transport = SpyTransport()
        let conn = SessionConnection(transport: transport, session: DchSession(name: "main"))
        let png = Data([0x89, 0x50, 0x4e, 0x47])
        conn.deliver(item(text: "hi", image: png))
        conn.start(cols: 80, rows: 24)
        try await Task.sleep(nanoseconds: 200_000_000)
        transport.stream.emit("$ ")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(transport.stream.clipboards, [png])
        XCTAssertEqual(transport.stream.sent, [[0x16], Self.open + Array("hi".utf8) + Self.close])
    }

    // MARK: - Preselection

    func testLastSessionIsPreselectedOnlyOnItsMacAndWhenListed() {
        let sessions = [DchSession(name: "a"), DchSession(name: "b")]
        XCTAssertNil(ShareInbox.preselect(sessions, on: mac), "nothing used yet: the user picks")
        ShareInbox.last = ShareTarget(machine: mac, session: "b")
        XCTAssertEqual(ShareInbox.preselect(sessions, on: mac), "b")
        XCTAssertNil(ShareInbox.preselect(sessions, on: UUID()), "another Mac's b is not this one")
        XCTAssertNil(ShareInbox.preselect([DchSession(name: "a"), DchSession(name: "c")], on: mac), "gone")
        XCTAssertEqual(ShareInbox.preselect([DchSession(name: "only")], on: mac), "only")
    }

    func testSheetListsTheLastMacAndPreselectsItsSession() async {
        let a = Machine(name: "Studio", addresses: ["studio"]), b = Machine(name: "Laptop", addresses: ["laptop"])
        ShareInbox.last = ShareTarget(machine: b.id, session: "two")
        let model = ShareModel(machines: [a, b])
        XCTAssertEqual(model.machine, b.id)
        var dialed: [String] = []
        model.list = { dialed.append($0.name); return [DchSession(name: "one"), DchSession(name: "two")] }
        model.text = "x"
        await model.load()
        XCTAssertEqual(dialed, ["Laptop"])
        XCTAssertEqual(model.selected, "two")
        XCTAssertEqual(model.item?.target, ShareTarget(machine: b.id, session: "two"))
        XCTAssertEqual(model.item?.text, "x")
    }

    func testNoMacAndUnreachableMacSayWhy() async {
        let none = ShareModel(machines: [])
        await none.load()
        XCTAssertEqual(none.note, "Add a machine in Prosper first.")

        let model = ShareModel(machines: [Machine(name: "Studio", addresses: ["studio"])])
        model.list = { _ in throw TransportError.hostUnreachable("timed out") }
        await model.load()
        XCTAssertEqual(model.note, "Can't reach Studio. Check Tailscale, and that Prosper or dch serve is running on it.")
        XCTAssertNil(model.item)
    }

    // MARK: - Suggestions (#2798)

    func testSuggestionIdentifierRoundTripsAnyNameAndRefusesAMalformedOne() {
        for name in ["main", "two words", "a.b:c", "x/y//z/", "/lead", " ", "сесия №1", "\u{301}accent", UUID().uuidString] {
            let t = ShareTarget(machine: mac, session: name)
            XCTAssertEqual(ShareSuggestions.target(ShareSuggestions.id(t)), t, name)
            XCTAssertEqual(ShareSuggestions.intent(t, title: "Title").conversationIdentifier, ShareSuggestions.id(t))
        }
        for bad in [nil, "", "main", mac.uuidString, "\(mac.uuidString)/", "\(mac.uuidString):main", "not-a-uuid/main"] {
            XCTAssertNil(ShareSuggestions.target(bad), bad ?? "nil")
        }
    }

    /// Two Macs, `last` on the first: the sheet as opened from `target`'s suggestion.
    private func suggested(_ session: String, gone: Bool = false) -> (model: ShareModel, a: Machine, b: Machine) {
        let a = Machine(name: "Studio", addresses: ["studio"]), b = Machine(name: "Laptop", addresses: ["laptop"])
        ShareInbox.last = ShareTarget(machine: a.id, session: "one")
        let model = ShareModel(machines: [a, b], target: ShareTarget(machine: gone ? UUID() : b.id, session: session))
        model.list = { _ in [DchSession(name: "one"), DchSession(name: "two")] }
        model.text = "x"
        return (model, a, b)
    }

    func testATappedSuggestionWinsOverTheLastSession() async {
        let (model, a, b) = suggested("two")
        XCTAssertEqual(model.machine, b.id)
        await model.load()
        XCTAssertEqual(model.item?.target, ShareTarget(machine: b.id, session: "two"))
        XCTAssertFalse(model.ended)

        model.machine = a.id
        await model.load()
        XCTAssertEqual(model.selected, "one", "another Mac: the last session there, as ever")
    }

    func testAnEndedSuggestionPicksNothingAndSaysSo() async {
        let (model, a, b) = suggested("three")
        ShareInbox.last = ShareTarget(machine: b.id, session: "one")
        await model.load()
        XCTAssertNil(model.selected, "not the last session in its place")
        XCTAssertNil(model.item)
        XCTAssertTrue(model.ended)
        XCTAssertNil(model.note, "the list still shows")
        XCTAssertEqual(model.sessions.count, 2)

        model.list = { _ in [DchSession(name: "only")] }
        await model.load()
        XCTAssertNil(model.selected, "nor the only one")

        model.machine = a.id
        XCTAssertFalse(model.ended)
        await model.load()
        XCTAssertEqual(model.selected, "only", "another Mac: as ever")
        XCTAssertFalse(model.ended)

        let removed = suggested("one", gone: true).model
        await removed.load()
        XCTAssertNil(removed.selected, "a removed Mac's session is not another Mac's by the same name")
        XCTAssertTrue(removed.ended)
    }

    func testASentSessionIsLastAndSuggestedByItsTitle() async throws {
        let (model, _, b) = suggested("two")
        model.list = { _ in [DchSession(name: "two", alias: "API refactor")] }
        await model.load()
        model.sent(try XCTUnwrap(model.item))
        let target = ShareTarget(machine: b.id, session: "two")
        XCTAssertEqual(ShareInbox.last, target)
        let intent = try XCTUnwrap(donated.first?.intent as? INSendMessageIntent)
        XCTAssertEqual(donated.count, 1)
        XCTAssertEqual(intent.speakableGroupName?.spokenPhrase, "API refactor")
        XCTAssertEqual(ShareSuggestions.target(intent.conversationIdentifier), target)
        XCTAssertEqual(donated.first?.groupIdentifier, intent.conversationIdentifier, "what a delete names")
        XCTAssertNil(intent.content, "nothing shared is donated")
    }

    func testOnlyAMacsEndedSessionsAreDeletedAndEachOnce() {
        let other = UUID()
        for (m, s) in [(mac, "a"), (mac, "b"), (mac, "b"), (other, "b")] {
            ShareSuggestions.used(ShareTarget(machine: m, session: s), title: s)
        }
        ShareSuggestions.listed([DchSession(name: "a"), DchSession(name: "c")], on: mac)
        XCTAssertEqual(deleted, ["\(mac.uuidString)/b"])
        ShareSuggestions.listed([DchSession(name: "a")], on: mac)
        XCTAssertEqual(deleted.count, 1, "already gone")

        ShareInbox.save(machines: [Machine(id: mac, name: "Studio", addresses: [])])
        XCTAssertEqual(deleted, ["\(mac.uuidString)/b", "\(other.uuidString)/b"], "the removed Mac's")
        XCTAssertEqual(deletedAll, 0)
    }

    func testSignOutDeletesEverySuggestion() async throws {
        ShareSuggestions.used(ShareTarget(machine: mac, session: "a"), title: "a")
        let channel = try XCTUnwrap(UserDefaults(suiteName: suite))
        await AccountStore(stored: .some(nil), channelDefaults: channel).signOut()
        XCTAssertEqual(deletedAll, 1)
        ShareSuggestions.listed([], on: mac)
        XCTAssertEqual(deleted, [], "none left to delete")
    }

    /// The app's session list on `transport`, opening `session`, until `done` or 3 s; with no
    /// addresses the list goes through `transport` itself.
    private func showList(_ transport: SessionTransport, _ machine: Machine?, open session: String? = nil,
                          until done: () -> Bool) async throws {
        let store = MachineStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        store.machines = machine.map { [$0] } ?? []
        // In the app's scene: without one the pushed terminal never finishes appearing.
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            SessionListView(transport: transport, title: "Studio", machine: machine, store: store,
                            account: AccountStore(stored: .some(nil)), openSession: session)
        })
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0..<60 where !done() { try await Task.sleep(nanoseconds: 50_000_000) }
    }

    func testAListThatFailsDeletesNothingAndOneThatLandsDeletesTheEnded() async throws {
        let studio = Machine(id: mac, name: "Studio", addresses: [])
        ShareSuggestions.used(ShareTarget(machine: mac, session: "gone"), title: "gone")
        for error in [TransportError.server("no"), TransportError.hostUnreachable("asleep"), CancellationError()] as [Error] {
            let failing = SpyTransport()
            failing.failure = error
            try await showList(failing, studio) { failing.lists > 0 }
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertGreaterThan(failing.lists, 0, "it never listed")
            XCTAssertEqual(deleted, [], "\(error)")
        }
        let landing = SpyTransport()
        landing.list = [DchSession(name: "main")]
        try await showList(landing, studio) { !deleted.isEmpty }
        XCTAssertEqual(deleted, ["\(mac.uuidString)/gone"])
    }

    func testAnOpenedSessionIsSuggestedAndTheDemosIsNot() async throws {
        let demo = SpyTransport()
        demo.list = [DchSession(name: "main", alias: "Main work")]
        try await showList(demo, nil, open: "main") { !demo.stream.resizes.isEmpty }
        XCTAssertFalse(demo.stream.resizes.isEmpty, "the demo's session never opened")
        XCTAssertEqual(donated.count, 0)

        let real = SpyTransport()
        real.list = demo.list
        try await showList(real, Machine(id: mac, name: "Studio", addresses: []), open: "main") { !donated.isEmpty }
        let intent = try XCTUnwrap(donated.first?.intent as? INSendMessageIntent, "not donated")
        XCTAssertEqual(ShareSuggestions.target(intent.conversationIdentifier), ShareTarget(machine: mac, session: "main"))
        XCTAssertEqual(intent.speakableGroupName?.spokenPhrase, "Main work")
    }

    /// iOS takes a donation only while the app's Info.plist names the intent, and offers the
    /// sheet for it only while the extension's does.
    func testTheAppAndTheExtensionDeclareTheIntent() throws {
        let app = Bundle(for: ShareModel.self).infoDictionary
        XCTAssertEqual(app?["NSUserActivityTypes"] as? [String], ["INSendMessageIntent"])
        let url = try XCTUnwrap(Bundle(for: ShareModel.self).builtInPlugInsURL).appendingPathComponent("ProsperShare.appex")
        let ext = try XCTUnwrap(Bundle(url: url)?.infoDictionary?["NSExtension"] as? [String: Any])
        let attributes = try XCTUnwrap(ext["NSExtensionAttributes"] as? [String: Any])
        XCTAssertEqual(attributes["IntentsSupported"] as? [String], ["INSendMessageIntent"])
        XCTAssertNotNil(attributes["NSExtensionActivationRule"])
    }

    // MARK: - Picture (#3321)

    func testInitialsAreTheFirstTwoWords() {
        for (title, letters) in [("api-server", "AS"), ("demo", "D"), ("two words here", "TW"), ("a_b", "AB"), ("a.b", "AB"),
                                 ("a/b", "AB"), ("a:b", "AB"), ("сесия №1", "С1"), ("7 zip", "7Z"), ("--x", "X"), ("(demo)", "D"),
                                 ("🚀 launch", "🚀"), ("🚀launch", "🚀"), ("❤️ demo", "❤️"), ("👩‍💻-api", "👩‍💻"),
                                 ("", ""), (" -_./: ", ""), ("…", "")] {
            XCTAssertEqual(ShareSuggestions.initials(title), letters, title)
        }
    }

    /// Fixed values: a changed hash or order would recolour every session, and a per-launch one fails.
    func testAConversationKeepsItsColorAndOthersSpread() {
        let mac = "00000000-0000-0000-0000-000000000001/"
        XCTAssertEqual(ShareSuggestions.color(mac + "demo"), 0x7E2FA8)
        XCTAssertEqual(ShareSuggestions.color(mac + "api-server"), 0x00796B)
        XCTAssertEqual(ShareSuggestions.color(mac + "docs"), 0xB01E62)
        let used = Set((0..<100).map { ShareSuggestions.color(mac + "demo-\($0)") })
        XCTAssertEqual(used, Set(ShareSuggestions.colors), "each colour is used")
    }

    func testWhiteReadsOnEveryColor() {
        for rgb in ShareSuggestions.colors {
            let l = zip([16, 8, 0], [0.2126, 0.7152, 0.0722]).reduce(0.0) { sum, part in
                let c = Double(rgb >> UInt32(part.0) & 255) / 255
                return sum + part.1 * (c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4))
            }
            XCTAssertGreaterThanOrEqual(1.05 / (l + 0.05), 4.5, String(rgb, radix: 16))
        }
    }

    /// Something is drawn on the conversation's colour, in the middle, and none of it near the circle's edge.
    func testThePictureIsItsColorWithTheLettersInsideTheCircle() throws {
        for title in ["demo", "api-server", "www-web", "щит жив", "🚀 launch", ""] {
            let image = try XCTUnwrap(UIImage(data: ShareSuggestions.picture("x", title: title))?.cgImage, title)
            XCTAssertEqual([image.width, image.height], [180, 180])
            var px = [UInt8](repeating: 0, count: 180 * 180 * 4)
            let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            try XCTUnwrap(CGContext(data: &px, width: 180, height: 180, bitsPerComponent: 8, bytesPerRow: 720, space: space,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                .draw(image, in: CGRect(x: 0, y: 0, width: 180, height: 180))
            let rgb = ShareSuggestions.color("x")
            let fill = [16, 8, 0].map { Int(rgb >> UInt32($0) & 255) }
            var xs: [Int] = [], ys: [Int] = [], far = 0.0
            for y in 0..<180 { for x in 0..<180 where (0..<3).contains(where: { abs(Int(px[(y * 180 + x) * 4 + $0]) - fill[$0]) > 6 }) {
                xs.append(x); ys.append(y)
                far = max(far, hypot(Double(x) - 89.5, Double(y) - 89.5))
            } }
            XCTAssertGreaterThan(xs.count, 500, "\(title): nothing drawn")
            XCTAssertLessThan(xs.count, 180 * 90, "\(title): not on its colour")
            XCTAssertLessThan(far, 72, "\(title): too near the circle's edge, 90")
            XCTAssertEqual(Double((xs.min() ?? 0) + (xs.max() ?? 0)) / 2, 89.5, accuracy: 6, title)
            XCTAssertEqual(Double((ys.min() ?? 0) + (ys.max() ?? 0)) / 2, 89.5, accuracy: 9, title)
        }
    }

    func testADonatedSessionCarriesItsPicture() throws {
        let t = ShareTarget(machine: mac, session: "demo")
        ShareSuggestions.used(t, title: "api-server")
        let intent = try XCTUnwrap(donated.first?.intent as? INSendMessageIntent)
        let image = try XCTUnwrap(intent.image(forParameterNamed: \.speakableGroupName), "an empty circle in the share sheet")
        XCTAssertEqual(image, INImage(imageData: ShareSuggestions.picture(ShareSuggestions.id(t), title: "api-server")))
        XCTAssertNotEqual(image, INImage(imageData: ShareSuggestions.picture(ShareSuggestions.id(t), title: "demo")))
    }

    // MARK: - Handoff

    func testHandoffRoundTripsOnceAndOnlyForItsLink() throws {
        let sent = item(text: "hello", image: Data([1, 2, 3]))
        let url = try XCTUnwrap(ShareInbox.post(sent))
        XCTAssertEqual(url.absoluteString, "prosper://share?id=\(sent.id.uuidString)")
        XCTAssertNil(ShareInbox.open(URL(string: "prosper://share?id=\(UUID().uuidString)")!), "a stale link")
        XCTAssertNil(ShareInbox.open(URL(string: "prosper://sessions?mac=x")!))
        XCTAssertEqual(ShareInbox.open(url), sent)
        XCTAssertNil(ShareInbox.open(url), "taken: a replayed link pastes nothing")
    }

    func testPendingGoesToItsSessionsTerminalOnly() {
        ShareInbox.pending = item(text: "x", session: "main")
        XCTAssertNil(ShareInbox.take(for: "other"))
        XCTAssertNil(ShareInbox.take(for: "main"), "the first terminal after a share takes it, or drops it")
        ShareInbox.pending = item(text: "x", session: "main")
        XCTAssertEqual(ShareInbox.take(for: "main")?.text, "x")
        XCTAssertNil(ShareInbox.pending)
    }

    func testMachinesMirrorAndTheSameGroupAsTheKeyboards() {
        let m = Machine(name: "Studio", addresses: ["100.1.2.3", "studio.ts.net"])
        ShareInbox.save(machines: [m])
        XCTAssertEqual(ShareInbox.machines(), [m])
        XCTAssertEqual(ShareInbox.group, KeyboardSettings.suiteName)
    }
}
