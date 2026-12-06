import XCTest
import UIKit
@testable import Prosper

/// #2428: the camera key's photo, downscaled and compressed, pasted as the paste key pastes an
/// image. The simulator has no camera: the picker itself isn't driven here.
@MainActor
final class CameraCaptureTests: XCTestCase {

    /// A full-resolution 12 MP photo stand-in, with detail so neither form compresses to nothing.
    private func photo(_ size: CGSize, scale: CGFloat = 1) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            for i in 0..<200 {
                UIColor(hue: CGFloat(i % 37) / 37, saturation: 0.8, brightness: 0.9, alpha: 1).setFill()
                ctx.fill(CGRect(x: CGFloat(i * 53 % Int(size.width)), y: CGFloat(i * 97 % Int(size.height)),
                                width: size.width / 7, height: size.height / 11))
            }
        }
    }

    func testEncodeDownscalesToTheLongSideAndCompresses() throws {
        let full = photo(CGSize(width: 4032, height: 3024))
        let data = try XCTUnwrap(CameraCapture.encode(full))
        XCTAssertEqual(Array(data.prefix(2)), [0xFF, 0xD8], "JPEG")
        let out = try XCTUnwrap(UIImage(data: data))
        XCTAssertEqual(out.size.width * out.scale, 1568)
        XCTAssertEqual(out.size.height * out.scale, 1176, "the aspect kept")
        let fullPNG = try XCTUnwrap(full.pngData())
        XCTAssertLessThan(data.count, fullPNG.count / 2, "well under the full-size photo")
        XCTAssertLessThan(data.count, 500_000)

        // A portrait one in points at scale 3: its pixels count; a small one is never upscaled.
        let portrait = try XCTUnwrap(UIImage(data: try XCTUnwrap(CameraCapture.encode(photo(CGSize(width: 1000, height: 1344), scale: 3)))))
        XCTAssertEqual(portrait.size.height * portrait.scale, 1568)
        let small = try XCTUnwrap(UIImage(data: try XCTUnwrap(CameraCapture.encode(photo(CGSize(width: 800, height: 600))))))
        XCTAssertEqual(small.size.width * small.scale, 800)
    }

    /// On the terminal's bar (not the Mac's), pasting directly (#2428), and on the keyboard's
    /// toolbar, hopping to Prosper (#2429); in neither default bar.
    func testCameraKeyIsOnBothBarsAddedInTheEditor() {
        XCTAssertEqual(Shortcuts.hostKey(Shortcuts.camera.id), .camera)
        XCTAssertTrue(Shortcuts.Bar.toolbar.catalog.contains(Shortcuts.camera))
        XCTAssertFalse(Shortcuts.Bar.toolbar.defaults.contains(Shortcuts.camera), "added in the editor")
        #if targetEnvironment(macCatalyst)
        XCTAssertFalse(Shortcuts.Bar.terminal.catalog.contains(Shortcuts.camera))
        #else
        XCTAssertTrue(Shortcuts.Bar.terminal.catalog.contains(Shortcuts.camera))
        #endif
        XCTAssertFalse(Shortcuts.defaults.contains(Shortcuts.camera), "added in the editor")
        XCTAssertNotNil(UIImage(systemName: Shortcuts.camera.systemImage ?? ""))
    }

    /// #2429: the camera's link and the mic's never taken for each other.
    func testCameraURLIsNotDictatesNorTheOtherWayRound() throws {
        XCTAssertTrue(Shortcuts.isCamera(Shortcuts.cameraURL))
        XCTAssertNil(Dictation.id(from: Shortcuts.cameraURL))
        XCTAssertFalse(Shortcuts.isCamera(Dictation.url(UUID())))
        XCTAssertFalse(Shortcuts.isCamera(try XCTUnwrap(URL(string: "other://camera"))))
        XCTAssertFalse(Shortcuts.isCamera(try XCTUnwrap(URL(string: "prosper://sessions"))))
        XCTAssertFalse(CameraCapture.open(Dictation.url(UUID())), "left to the dictation")
        XCTAssertNil(Route.opening(Shortcuts.cameraURL))
    }

    /// #2429: Use Photo's bytes are the history's newest clip, an image; Cancel leaves it as it was.
    func testUsePhotoIsTheNewestImageClipAndCancelKeepsNothing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CameraCaptureTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let history = ClipboardHistory(dir: dir)
        let pb = try XCTUnwrap(UIPasteboard(name: .init("prosper.test.\(UUID())"), create: true))
        defer { UIPasteboard.remove(withName: pb.name) }
        pb.string = "older"
        history.record("older", from: pb)
        let before = history.clips

        XCTAssertFalse(CameraCapture.keep(nil, in: history), "Cancel")
        XCTAssertEqual(history.clips, before)

        let jpeg = try XCTUnwrap(CameraCapture.encode(photo(CGSize(width: 400, height: 300))))
        XCTAssertTrue(CameraCapture.keep(jpeg, in: history))
        let clips = history.clips
        XCTAssertEqual(clips.count, 2)
        XCTAssertNil(clips[0].text)
        let name = try XCTUnwrap(clips[0].image)
        XCTAssertNotNil(UIImage(contentsOfFile: history.url(name).path))
        XCTAssertEqual(clips[1].text, "older")
        XCTAssertFalse(history.capturable(pb), "the pasteboard's clip still counts as kept: the photo never went on it")
    }

    /// #2429: the toolbar's key, with Full Access and the history, hops to Prosper; a failed hop says so.
    func testToolbarCameraKeyHopsToProsper() throws {
        func rig(fullAccess: Bool) -> (TerminalKeyboard, SuggestionBar, AnyObject) {
            let kb = TerminalKeyboard()
            let doc = KeyboardExtensionTests.FakeProxy()   // held: the keyboard holds it weakly
            kb.target = doc
            let bar = SuggestionBar(suggestions: Suggestions(memory: TypingMemory(defaults: UserDefaults(suiteName: "CameraCaptureTests.\(UUID())")!)))
            let pb = UIPasteboard(name: .init("prosper.test.\(UUID())"), create: true)!
            if fullAccess { bar.suggestions.pasteboard = { pb } }
            bar.history = ClipboardHistory(dir: FileManager.default.temporaryDirectory.appendingPathComponent("CameraCaptureTests-\(UUID())"))
            let view = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
            bar.attach(kb)
            bar.host(kb, in: view)
            bar.addToolbar { [Shortcuts.camera] }
            view.layoutIfNeeded()
            return (kb, bar, doc)
        }
        func caps(_ v: UIView) -> [KeyCapButton] { v.subviews.flatMap { ($0 as? KeyCapButton).map { [$0] } ?? caps($0) } }
        let label = Shortcuts.camera.label

        let (kb0, none, doc0) = rig(fullAccess: false)
        none.openApp = { _, done in done(true) }
        none.toolbar?.reload()
        XCTAssertFalse(caps(try XCTUnwrap(none.toolbar)).contains { $0.accessibilityLabel == label }, "no Full Access")

        let (kb, bar, doc) = rig(fullAccess: true)
        bar.toolbar?.reload()
        XCTAssertFalse(caps(try XCTUnwrap(bar.toolbar)).contains { $0.accessibilityLabel == label }, "nothing to open Prosper with")
        var opened: [URL] = []
        bar.openApp = { url, done in opened.append(url); done(true) }
        bar.toolbar?.reload()
        XCTAssertTrue(caps(try XCTUnwrap(bar.toolbar)).contains { $0.accessibilityLabel == label })
        bar.press(Shortcuts.camera)
        XCTAssertEqual(opened, [Shortcuts.cameraURL])
        withExtendedLifetime((kb0, kb, doc0, doc)) {}
    }

    /// #2439: no public API goes back to the app the keyboard was in, so Use Photo's note
    /// points at the system's ◀ breadcrumb.
    func testSavedNotePointsBackToTheApp() {
        XCTAssertEqual(CameraCapture.savedNote, "Photo saved to clipboard history\nTap ◀ at the top left to go back and paste it")
    }

    private func makeVC(pastesImages: Bool = true) async throws -> (TerminalHostVC, SpyTransport, SessionConnection) {
        let transport = SpyTransport()
        let conn = SessionConnection(transport: transport, session: DchSession(name: "t"), pastesImages: pastesImages)
        let vc = TerminalHostVC(conn: conn, handle: TermHandle())
        vc.view.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        vc.view.layoutIfNeeded()
        vc.startIfNeeded()
        try await Task.sleep(nanoseconds: 200_000_000)
        transport.stream.emit("$ ")
        try await Task.sleep(nanoseconds: 50_000_000)
        return (vc, transport, conn)
    }

    /// Use Photo's bytes take the paste key's path: to the host's clipboard as they are, then ctrl-V.
    func testPhotoPastesThroughTheImagePastePath() async throws {
        let (vc, transport, _) = try await makeVC()
        let jpeg = try XCTUnwrap(CameraCapture.encode(photo(CGSize(width: 40, height: 30))))
        vc.pasteImage({ jpeg }, then: [0x16])
        XCTAssertEqual(transport.stream.clipboards, [jpeg])
        XCTAssertEqual(transport.stream.sent, [[0x16]])
    }

    /// #779: a host without image paste says so and the camera never opens; no camera, or
    /// one turned off, a note and nothing sent.
    func testNoCameraOpensWhereNothingCanPaste() async throws {
        let (refusing, t1, conn) = try await makeVC(pastesImages: false)
        refusing.capturePhoto(access: .ready)
        XCTAssertNil(refusing.presentedViewController)
        XCTAssertEqual(conn.notice, SessionConnection.noImagePaste)
        XCTAssertEqual(t1.stream.sent, [])

        let (vc, t2, _) = try await makeVC()
        for access in [CameraCapture.Access.noCamera, .denied] {
            vc.capturePhoto(access: access)
            XCTAssertNil(vc.presentedViewController, "\(access)")
        }
        XCTAssertEqual(t2.stream.clipboards, [])
        XCTAssertEqual(t2.stream.sent, [])
    }
}
