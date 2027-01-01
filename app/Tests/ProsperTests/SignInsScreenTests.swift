import SwiftUI
import XCTest
@testable import Prosper

/// #3584: Settings, Sign-ins: first use, and what is signed in on each Mac.
@MainActor
final class SignInsScreenTests: XCTestCase {
    private let file = URL.temporaryDirectory.appendingPathComponent("sign-ins-\(UUID().uuidString).json")
    private let id = UUID()
    private var sent: [Data] = [], done: [SignInsScreen.Action] = []
    override func tearDown() async throws { try? FileManager.default.removeItem(at: file) }

    private func login(_ id: String, _ target: String = "work-vault", session: String = "api", state: SignInState = .signedIn) -> SignInList.Login {
        .init(id: id, target: target, session: session, state: state, since: 14 * 3600 + 300, until: 22 * 3600 + 300)
    }
    private func mac(_ logins: [SignInList.Login]?) -> SignInMac { SignInMac(id: id, name: "Studio", logins: logins) }
    private let ready = SignInsScreen.Setup(hasScanned: true, isOnAtMac: true, isAllowed: true, canOpenSettings: true)

    private func screen(_ macs: [SignInMac], _ setup: SignInsScreen.Setup? = nil) -> some View {
        var time = Date.FormatStyle(locale: Locale(identifier: "en_GB")).hour().minute()
        time.timeZone = .gmt
        return NavigationStack {
            SignInsScreen(setup: setup ?? ready, store: SignInTargetStore(file: file), macs: macs, time: time, act: { self.done.append($0) },
                          send: { mac, request in XCTAssertEqual(mac, self.id); self.sent.append(request.payload) })
        }
    }

    func testTheRowsOfAMac() {
        for text in [UIContentSizeCategory.large, SignInStage.largest] {
            sent = []
            let stage = SignInStage(screen([mac([login("l1"), login("l2", "billing", session: "")])]), text: text)
            defer { stage.close() }
            let labels = stage.labels
            XCTAssertTrue(labels.contains("work-vault, session \"api\", since 14:05 · ends 22:05 if not used"), "\(labels)")
            XCTAssertTrue(labels.contains("billing, since 14:05 · ends 22:05 if not used"), "\(labels)")
            XCTAssertTrue(labels.contains("End closes the page on the Mac. It does not sign you out at the site. Use the site's own list of devices for that."))
            XCTAssertFalse(labels.contains { $0.hasPrefix("Turn off sign-ins") }, "only when the list cannot be read")
            let buttons = ["End the sign-in to work-vault of api on Studio", "End the sign-in to billing on Studio", "End all sign-ins on Studio"]
            for label in buttons {
                XCTAssertGreaterThanOrEqual(stage.buttons.first { $0.accessibilityLabel == label }?.accessibilityFrame.height ?? 0, 44, label)
                stage.tap(label)
            }
            XCTAssertEqual(sent, [SignInRequest.end(login: "l1"), .end(login: "l2"), .endAll].map(\.payload))
        }
    }

    func testNothingSignedInHasNoEnd() {
        let stage = SignInStage(screen([mac([])]))
        defer { stage.close() }
        XCTAssertTrue(stage.labels.contains("Nothing is signed in."))
        XCTAssertFalse(stage.labels.contains { $0.hasPrefix("End") }, "\(stage.labels)")
    }

    func testAListThatCannotBeReadStillHasItsWayOut() {
        XCTAssertThrowsError(try SignInWire.list(SignInWire.yes, Data("{\"v\":1,\"requests\":[],\"logins\":[{}]}".utf8))) { error in
            let logins = (error as? SignInRefusal)?.code == .unreadable ? nil : [self.login("l1")]
            let stage = SignInStage(screen([mac(logins)]))
            defer { stage.close() }
            XCTAssertTrue(stage.labels.contains("Prosper could not read what is signed in on Studio."), "\(stage.labels)")
            XCTAssertFalse(stage.labels.contains("Nothing is signed in."))
            stage.tap("End all sign-ins on Studio")
            stage.tap("Turn off sign-ins from this iPhone on Studio")
            XCTAssertEqual(sent, [SignInRequest.endAll, .switchOff].map(\.payload))
        }
        var mac = mac(nil)
        mac.ended(nil, SignInEnded(ended: 0, left: 1))
        let stage = SignInStage(screen([mac]))
        defer { stage.close() }
        XCTAssertTrue(stage.labels.contains(SignInCard.notClosed("Studio")))
        mac.ended(nil, SignInEnded(ended: 1, left: 0))
        XCTAssertEqual(mac.logins, [])
        XCTAssertFalse(mac.allNotClosed)
    }

    func testAnEndThatFailsKeepsTheRow() {
        var mac = mac([login("l1"), login("l2", "billing")])
        mac.ended("l1", SignInEnded(ended: 0, left: 1))
        XCTAssertEqual(mac.logins?.map(\.id), ["l1", "l2"])
        XCTAssertEqual(mac.notClosed, ["l1"])
        let stage = SignInStage(screen([mac]))
        defer { stage.close() }
        let failed = stage.labels.filter { $0.contains("Studio could not close it. It has no way to the network. Try again.") }
        XCTAssertEqual(failed.count, 1, "\(stage.labels)")
        XCTAssertTrue(failed.first?.hasPrefix("work-vault") == true)
        XCTAssertTrue(stage.labels.contains("End the sign-in to work-vault of api on Studio"), "and can be tried again")
        mac.ended("l1", SignInEnded(ended: 1, left: 0))
        XCTAssertEqual(mac.logins?.map(\.id), ["l2"])
        mac.ended(nil, SignInEnded(ended: 0, left: 1))
        XCTAssertEqual(mac.logins?.map(\.id), ["l2"])
        XCTAssertEqual(SignInMac(id: id, name: "Studio", logins: [login("l1", state: .failed), login("l2")]).notClosed, ["l1"], "as the Mac's own list says")
    }

    func testOneThatWasEndedAlreadyGoes() {
        var mac = mac([login("l1"), login("l2")])
        mac.ended("l1", SignInEnded(ended: 0, left: 0))
        XCTAssertEqual(mac.logins?.map(\.id), ["l2"])
        mac.ended("l9", SignInEnded(ended: 0, left: 0))
        XCTAssertEqual(mac.logins?.map(\.id), ["l2"])
        mac.ended(nil, SignInEnded(ended: 0, left: 0))
        XCTAssertEqual(mac.logins, [])
    }

    func testFirstUseHasATickOrAButtonInEachLine() {
        let first = SignInsScreen.Setup(hasScanned: false, isOnAtMac: false, isAllowed: false, canOpenSettings: true)
        let stage = SignInStage(screen([], first))
        XCTAssertEqual(stage.labels.filter { $0.first?.isNumber == true }, [
            "1. Scan the code on your Mac.", "2. On the Mac: Settings, General, Agent control, Sign in from iPhone: Turn On.",
            "3. Allow the extension: Open Settings, then allow it for accounts.google.com."])
        for label in ["Scan Code", "Open Settings", "Check"] { stage.tap(label) }
        XCTAssertEqual(done, [.scanCode, .openSettings, .check])
        stage.close()

        let old = SignInStage(screen([], .init(hasScanned: true, isOnAtMac: true, isAllowed: false, canOpenSettings: false)))
        XCTAssertTrue(old.labels.contains("1. Scan the code on your Mac., Done"), "\(old.labels)")
        XCTAssertTrue(old.labels.contains { $0.hasPrefix("3. Allow the extension: Settings › ") })
        XCTAssertFalse(old.labels.contains("Scan Code"))
        XCTAssertFalse(old.labels.contains("Open Settings"))
        XCTAssertTrue(old.labels.contains("Check"))
        old.close()

        let after = SignInStage(screen([]))
        defer { after.close() }
        XCTAssertFalse(after.labels.contains { $0.hasPrefix("1.") || $0 == "Check" }, "\(after.labels)")
    }

    func testShots() throws {
        try JSONEncoder().encode([PasskeySample.raw("work-vault"), SignInTargetDraft.openAI]).write(to: file)
        var failed = mac([login("l1", "openai-admin"), login("l2", "billing", session: String(repeating: "long-name-", count: 6))])
        failed.ended("l1", SignInEnded(ended: 0, left: 1))
        let first = SignInsScreen.Setup(hasScanned: true, isOnAtMac: false, isAllowed: false, canOpenSettings: true)
        try SignInStage.shots([
            ("signins-first", AnyView(screen([mac([])], first))),
            ("signins-list", AnyView(screen([mac([login("l1", "openai-admin"), login("l2")])]))),
            ("signins-failed", AnyView(screen([failed]))),
            ("signins-unreadable", AnyView(screen([mac(nil)]))),
        ])
    }
}
