import AVFoundation
import GameController
import SwiftTerm
import XCTest
import UIKit
@testable import Prosper

/// #2428: the camera key's photo, downscaled and compressed, pasted as the paste key pastes an
/// image. The simulator has no camera: the picker itself isn't driven here, and the terminal's own
/// camera (#3316) shows a drawn picture (`FakeCamera`).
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

    // MARK: - The terminal's own camera (#3316)

    /// The terminal in a real window, its camera drawn, its size store and the hardware keyboard stubbed.
    private func makeCamera(last: CameraView.Size? = nil, keyboard: Bool = true, typing: Bool = true)
        async throws -> (vc: TerminalHostVC, tv: UIView, cam: FakeCamera, transport: SpyTransport, conn: SessionConnection) {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "iPhone only")
        let suite = "CameraCaptureTests.\(UUID())"
        let (defaults, connected) = (CameraView.Size.defaults, TerminalKeyboard.hardwareKeyboardConnected)
        CameraView.Size.defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        TerminalKeyboard.hardwareKeyboardConnected = { !keyboard }
        if let last { CameraView.Size.last = last }
        let (vc, transport, conn) = try await makeVC()
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        window.rootViewController = vc
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in
            window.isHidden = true
            CameraView.Size.defaults.removePersistentDomain(forName: suite)
            CameraView.Size.defaults = defaults
            TerminalKeyboard.hardwareKeyboardConnected = connected
        }
        let cam = FakeCamera()
        vc.cameraSource = { cam }
        let tv = try XCTUnwrap(vc.view.subviews.first { $0 is TerminalView })
        if typing { XCTAssertTrue(tv.becomeFirstResponder()) }
        await settle()
        return (vc, tv, cam, transport, conn)
    }

    private func settle(_ seconds: Double = 0.7) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    private func press(_ key: ShortcutKey, _ vc: TerminalHostVC) throws {
        try XCTUnwrap(vc.view.subviews.lazy.compactMap { $0 as? ShortcutBar }.first).onKey?(key)
    }

    /// Where the camera is: on the compact keyboard, or over the screen, whole there.
    private func assertAt(_ size: CameraView.Size, _ vc: TerminalHostVC, line: UInt = #line) throws {
        let view = try XCTUnwrap(vc.camera, line: line)
        XCTAssertEqual(view.size, size, line: line)
        XCTAssertNotNil(view.window, "on the screen", line: line)
        if size == .small {
            XCTAssertTrue(view.superview is TerminalKeyboard, line: line)
            XCTAssertNil(vc.presentedViewController, line: line)
        } else {
            XCTAssertTrue(view.superview === vc.presentedViewController?.view, line: line)
        }
        XCTAssertEqual(view.frame, view.superview?.bounds, line: line)
    }

    /// Off and gone, the keyboard up or down.
    private func assertGone(_ vc: TerminalHostVC, _ tv: UIView, _ cam: FakeCamera, keyboard: Bool, _ why: String = "", line: UInt = #line) {
        XCTAssertNil(vc.camera, why, line: line)
        XCTAssertFalse(cam.running, "the camera is off \(why)", line: line)
        XCTAssertNil(vc.presentedViewController, why, line: line)
        XCTAssertNil(cam.preview.window, why, line: line)
        XCTAssertEqual(tv.isFirstResponder, keyboard, "the keyboard \(why)", line: line)
    }

    func testCameraOpensInTheSizeLastUsedFullTheFirstTime() async throws {
        let first = try await makeCamera()
        XCTAssertEqual(CameraView.Size.last, .full)
        first.vc.capturePhoto(access: .ready)
        await settle()
        try assertAt(.full, first.vc)
        XCTAssertFalse(first.tv.isFirstResponder)
        XCTAssertEqual(first.cam.starts, 1)

        let small = try await makeCamera(last: .small)
        small.vc.capturePhoto(access: .ready)
        await settle()
        try assertAt(.small, small.vc)
        XCTAssertTrue(small.cam.running)
        small.vc.capturePhoto(access: .ready)
        XCTAssertEqual(small.cam.starts, 1, "not twice")
    }

    /// Each way by the button and by the handle: the same view and picture, never stopped, and the size stored.
    func testSwitchKeepsTheRunningPictureAndStoresTheSize() async throws {
        let (vc, tv, cam, transport, _) = try await makeCamera()
        let sizes = transport.stream.resizes.count
        vc.capturePhoto(access: .ready)
        await settle()
        let view = try XCTUnwrap(vc.camera)
        let picture = cam.preview
        for (step, size) in [CameraView.Size.small, .full, .small, .full].enumerated() {
            if step < 2 { view.resize.sendActions(for: .touchUpInside) } else { XCTAssertTrue(view.dragged(by: size == .small ? 60 : -60)) }
            await settle(1)
            try assertAt(size, vc)
            XCTAssertTrue(vc.camera === view)
            XCTAssertTrue(cam.preview === picture && picture.isDescendant(of: view))
            XCTAssertEqual(CameraView.Size.last, size)
            XCTAssertEqual(tv.isFirstResponder, size == .small)
        }
        XCTAssertFalse(view.dragged(by: -60), "up in the full size")
        XCTAssertFalse(view.dragged(by: 20), "a short drag")
        XCTAssertEqual([cam.starts, cam.stops], [1, 0], "never restarted")
        XCTAssertEqual(transport.stream.resizes.count, sizes, "the Mac's terminal kept its size")
        view.close.sendActions(for: .touchUpInside)
        await settle(1)
        assertGone(vc, tv, cam, keyboard: true)
    }

    /// Small: the keyboard's own place, so neither the bar nor the grid moves.
    func testSmallCameraLeavesTheTerminalsSizeAndTheBar() async throws {
        let (vc, _, _, transport, _) = try await makeCamera(last: .small)
        let bar = try XCTUnwrap(vc.view.subviews.first { $0 is ShortcutBar })
        let (sizes, grid, place) = (transport.stream.resizes.count, vc.terminalSize, bar.frame)
        XCTAssertLessThan(place.maxY, vc.view.bounds.maxY - 150, "the keyboard is up")
        vc.capturePhoto(access: .ready)
        await settle()
        let view = try XCTUnwrap(vc.camera)
        XCTAssertEqual(bar.frame, place)
        XCTAssertFalse(bar.isHidden)
        XCTAssertFalse(view.dragged(by: 60), "down in the small size does nothing")
        vc.tap(at: CGPoint(x: 20, y: 20))   // the terminal: the camera stays
        XCTAssertTrue(vc.camera === view)
        view.close.sendActions(for: .touchUpInside)
        await settle()
        XCTAssertEqual(bar.frame, place)
        XCTAssertEqual(transport.stream.resizes.count, sizes)
        XCTAssertTrue(vc.terminalSize == grid)
        XCTAssertNotNil(vc.keyboardInputView?.window, "the keys are back")
    }

    /// In both sizes, the keyboard up or down before: X, the shutter, Retake, Use Photo.
    func testRetakeUsePhotoAndXInBothSizes() async throws {
        for size in [CameraView.Size.small, .full] {
            for typing in [true, false] {
                let why = "\(size) \(typing)"
                let (vc, tv, cam, transport, _) = try await makeCamera(last: size, typing: typing)
                vc.capturePhoto(access: .ready)
                await settle()
                var view = try XCTUnwrap(vc.camera)
                view.close.sendActions(for: .touchUpInside)
                await settle(1)
                assertGone(vc, tv, cam, keyboard: typing, "X \(why)")
                XCTAssertEqual(transport.stream.clipboards, [], "X pastes nothing")

                vc.capturePhoto(access: .ready)
                await settle()
                view = try XCTUnwrap(vc.camera)
                try assertAt(size, vc)
                XCTAssertTrue(view.use.isHidden && view.retake.isHidden)
                view.shutter.sendActions(for: .touchUpInside)
                XCTAssertNotNil(view.photo)
                XCTAssertTrue(view.shutter.isHidden && !view.use.isHidden && !view.retake.isHidden)
                view.retake.sendActions(for: .touchUpInside)
                XCTAssertNil(view.photo)
                XCTAssertTrue(!view.shutter.isHidden && view.use.isHidden && view.retake.isHidden)
                XCTAssertFalse(cam.preview.isHidden)
                view.shutter.sendActions(for: .touchUpInside)
                view.use.sendActions(for: .touchUpInside)
                view.use.sendActions(for: .touchUpInside)
                await settle(1)
                assertGone(vc, tv, cam, keyboard: typing, "Use Photo \(why)")
                XCTAssertEqual(cam.takes, 2)
                XCTAssertEqual(transport.stream.clipboards, [try XCTUnwrap(CameraCapture.encode(cam.picture))], "once")
                XCTAssertEqual(transport.stream.sent, [[0x16]])
            }
        }
    }

    /// Not asked yet: asked first, the camera on a yes, the note on a no; and none for a screen gone meanwhile.
    func testPermissionIsAskedBeforeTheCameraOpens() async throws {
        let (vc, tv, cam, transport, conn) = try await makeCamera(last: .small)
        func toast() -> String? {
            vc.view.subviews.lazy.flatMap(\.subviews).compactMap { ($0 as? UILabel)?.text }.first { $0.hasPrefix("Camera is off") }
        }
        var answer: ((Bool) -> Void)?
        vc.capturePhoto(access: .notAsked) { answer = $0 }
        XCTAssertNil(vc.camera, "asked first")
        answer?(false)
        await settle(0.1)
        XCTAssertNil(vc.camera)
        XCTAssertEqual(toast(), "Camera is off for Prosper\nTurn it on in Settings, Prosper")
        XCTAssertTrue(tv.isFirstResponder)

        vc.capturePhoto(access: .notAsked) { answer = $0 }
        answer?(true)
        await settle()
        try assertAt(.small, vc)
        vc.camera?.onClose()
        await settle()

        vc.capturePhoto(access: .notAsked) { answer = $0 }
        vc.applyInputState(.failed("gone"))
        conn.close()
        vc.view.window?.rootViewController = UIViewController()
        answer?(true)
        await settle()
        XCTAssertNil(vc.camera)
        XCTAssertEqual(cam.starts, 1)
        XCTAssertEqual(transport.stream.sent, [])
    }

    /// Nothing leaves the camera on: the session's end, the screen going, the keyboard put away.
    func testCameraStopsWithTheSessionTheScreenAndTheKeyboard() async throws {
        for size in [CameraView.Size.small, .full] {
            for state in [ConnectionState.ended, .failed("gone")] {
                let (vc, tv, cam, _, _) = try await makeCamera(last: size)
                vc.capturePhoto(access: .ready)
                await settle()
                vc.applyInputState(.reconnecting(attempt: 1))
                XCTAssertNotNil(vc.camera, "a drop keeps it")
                vc.applyInputState(state)
                await settle(1)
                assertGone(vc, tv, cam, keyboard: false, "\(size) \(state)")
            }
            let (vc, tv, cam, _, _) = try await makeCamera(last: size)
            let window = try XCTUnwrap(vc.view.window)
            vc.capturePhoto(access: .ready)
            await settle()
            window.rootViewController = UIViewController()
            await settle(1)
            assertGone(vc, tv, cam, keyboard: false, "\(size) screen gone")
        }
        let mid = try await makeCamera(last: .full)   // on its way to the small size
        mid.vc.capturePhoto(access: .ready)
        await settle()
        mid.vc.camera?.onSize(.small)
        mid.vc.applyInputState(.ended)
        await settle(1)
        assertGone(mid.vc, mid.tv, mid.cam, keyboard: false, "mid switch")

        let (vc, tv, cam, _, _) = try await makeCamera(last: .small)
        vc.capturePhoto(access: .ready)
        await settle()
        vc.toggleKeyboard()
        await settle()
        assertGone(vc, tv, cam, keyboard: false, "keyboard put away")
    }

    /// A sheet over the terminal, a hardware keyboard, the bar's panel keys and its camera key close the small one.
    func testSmallCameraClosesForWhatTakesItsPlace() async throws {
        let (vc, tv, cam, _, _) = try await makeCamera(last: .small)
        func open() async throws {
            vc.capturePhoto(access: .ready)
            await settle()
            try assertAt(.small, vc)
        }
        try await open()
        try press(Shortcuts.menu, vc)
        XCTAssertNotNil(vc.menuPanel)
        assertGone(vc, tv, cam, keyboard: true, "menu")

        try await open()
        XCTAssertNil(vc.menuPanel, "the camera takes the panel's place")
        try press(Shortcuts.camera, vc)
        await settle()
        assertGone(vc, tv, cam, keyboard: true, "camera key")

        try await open()
        vc.present(UIViewController(), animated: false)
        await settle()
        XCTAssertNil(vc.camera, "a sheet")
        XCTAssertFalse(cam.running)
        vc.capturePhoto(access: .ready)
        XCTAssertNil(vc.camera, "not over a sheet")
        vc.dismiss(animated: false)
        await settle()

        let keys = try XCTUnwrap(vc.keyboardInputView as? TerminalKeyboard)
        keys.showNumpad(true, animated: false)
        try await open()
        XCTAssertFalse(keys.showsNumpad, "its keys may have the bar's place")
        TerminalKeyboard.hardwareKeyboardConnected = { true }
        NotificationCenter.default.post(name: .GCKeyboardDidConnect, object: nil)
        XCTAssertNil(vc.camera, "a hardware keyboard")
        XCTAssertNil(vc.keyboardInputView)
    }

    /// No compact keyboard (iPad, a hardware keyboard): full only, no switch, the stored size kept.
    func testFullOnlyWithoutTheCompactKeyboard() async throws {
        let (vc, _, _, _, _) = try await makeCamera(last: .small, keyboard: false)
        vc.capturePhoto(access: .ready)
        await settle()
        try assertAt(.full, vc)
        let view = try XCTUnwrap(vc.camera)
        XCTAssertTrue(view.resize.isHidden && view.handle.isHidden)
        XCTAssertFalse(view.dragged(by: 60))
        XCTAssertEqual(CameraView.Size.last, .small)
    }

    /// The system's keys (Next Keyboard, #691) are back after either size.
    func testSystemKeysComeBackAfterTheCamera() async throws {
        for size in [CameraView.Size.small, .full] {
            let (vc, tv, _, _, _) = try await makeCamera(last: size)
            let keyboards = TerminalHostVC.systemKeyboards
            TerminalHostVC.systemKeyboards = { 2 }
            defer { TerminalHostVC.systemKeyboards = keyboards }
            vc.showMenu(true)
            try XCTUnwrap(vc.menuPanel?.items.first { $0.title == "Next Keyboard" }).run()
            XCTAssertNil(vc.keyboardInputView)
            vc.capturePhoto(access: .ready)
            await settle()
            try assertAt(size, vc)
            vc.camera?.onClose()
            await settle(1)
            XCTAssertTrue(tv.isFirstResponder)
            XCTAssertNil(vc.keyboardInputView, "\(size)")
        }
    }

    /// Off in the background and on again after, unless closed; no picture says why, X still there,
    /// and a photo that comes after X is dropped.
    func testBackgroundInterruptionAndALatePhoto() {
        let cam = FakeCamera()
        let view = CameraView(source: cam, shrinks: true)
        let nc = NotificationCenter.default
        view.start()
        nc.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertFalse(cam.running)
        nc.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertTrue(cam.running)

        cam.onStatus?("Another app is using the camera")
        XCTAssertEqual(view.message.text, "Another app is using the camera")
        XCTAssertFalse(view.message.isHidden || view.close.isHidden || view.shutter.isEnabled)
        view.shoot()
        XCTAssertEqual(cam.takes, 0)
        cam.onStatus?(nil)
        XCTAssertTrue(view.message.isHidden && view.shutter.isEnabled)

        cam.fails = true
        view.shoot()
        XCTAssertNil(view.photo)
        XCTAssertTrue(view.shutter.isEnabled, "to try again")
        cam.fails = false
        cam.holds = true
        view.shoot()
        view.shoot()
        XCTAssertEqual(cam.takes, 2, "one at a time")
        view.stop()
        cam.held?(cam.picture)
        XCTAssertNil(view.photo)
        nc.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertFalse(cam.running, "closed for good")
    }

    /// The preview's part of the photo, on the sensor's unrotated pixels, its orientation kept.
    func testCropKeepsThePreviewsPartUpright() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let sensor = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 300), format: format).image { ctx in
            UIColor.red.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
            UIColor.green.setFill(); ctx.fill(CGRect(x: 100, y: 0, width: 200, height: 300))
        }
        let shot = UIImage(cgImage: try XCTUnwrap(sensor.cgImage), scale: 1, orientation: .right)   // a phone upright
        let out = CameraCapture.crop(shot, to: CGRect(x: 0.25, y: 0, width: 0.5, height: 1))
        XCTAssertEqual(out.size, CGSize(width: 300, height: 200), "the middle band of a 300 by 400 photo")
        XCTAssertEqual(out.imageOrientation, .right)
        XCTAssertEqual(CameraCapture.crop(shot, to: CGRect(x: 0, y: 0, width: 1, height: 1)).size, shot.size)
    }

    func testEveryCameraControlHasALabel() {
        let view = CameraView(source: FakeCamera(), shrinks: true)
        XCTAssertEqual([view.close, view.resize, view.shutter].map(\.accessibilityLabel), ["Close Camera", "Small Camera", "Take Photo"])
        view.size = .small
        XCTAssertEqual(view.resize.accessibilityLabel, "Full Screen Camera")
        XCTAssertEqual([view.retake, view.use].map { $0.configuration?.title }, ["Retake", "Use Photo"])
        for button in [view.close, view.resize] { XCTAssertNotNil(button.configuration?.image) }
    }

    /// A touch on the camera never reaches the keys under it.
    func testCameraKeepsItsTouches() {
        final class Under: UIView {
            var touched = 0
            override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { touched += 1 }
        }
        let under = Under()
        let view = CameraView(source: FakeCamera(), shrinks: true)
        under.addSubview(view)
        view.touchesBegan([UITouch()], with: nil)
        XCTAssertEqual(under.touched, 0)
    }

    /// The device's camera where there is none: it says so, takes nothing, leaves the audio session to a
    /// dictation, and an interruption's end after `stop` doesn't start it.
    func testLiveCameraWithoutADevice() async throws {
        try XCTSkipUnless(AVCaptureDevice.default(for: .video) == nil, "a real camera")
        let camera = LiveCamera()
        XCTAssertFalse(camera.session.automaticallyConfiguresApplicationAudioSession)
        var said: [String?] = []
        camera.onStatus = { said.append($0) }
        camera.start()
        await settle(0.3)
        XCTAssertEqual(said.first, "The camera didn't start. Close it and try again.")   // the simulator adds an error of its own
        var photo: UIImage? = UIImage()
        camera.take { photo = $0 }
        XCTAssertNil(photo)
        NotificationCenter.default.post(name: AVCaptureSession.wasInterruptedNotification, object: camera.session,
                                        userInfo: [AVCaptureSessionInterruptionReasonKey: AVCaptureSession.InterruptionReason.videoDeviceInUseByAnotherClient.rawValue])
        await settle(0.3)
        XCTAssertEqual(said.last, "Another app is using the camera")
        var before = said.count
        NotificationCenter.default.post(name: AVCaptureSession.interruptionEndedNotification, object: camera.session)
        await settle(0.3)
        XCTAssertGreaterThan(said.count, before, "started again")
        camera.stop()
        before = said.count
        NotificationCenter.default.post(name: AVCaptureSession.interruptionEndedNotification, object: camera.session)
        await settle(0.3)
        XCTAssertEqual(said.count, before, "closed for good")
        XCTAssertFalse(camera.session.isRunning)
    }

    /// The Prosper keyboard's hop keeps the system camera (#2429).
    func testKeyboardsHopStillUsesTheSystemCamera() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/App/CameraCapture.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        let hop = try XCTUnwrap(source.range(of: "static func open(")).upperBound
        XCTAssertTrue(source[hop...].contains("present(from: host)"))
        XCTAssertTrue(source.contains("UIImagePickerController()"))
        XCTAssertFalse(source.contains("CameraView("))
    }
}

/// #3316: a camera with a drawn picture, answering at once unless `holds`.
@MainActor
final class FakeCamera: CameraSource {
    let picture = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 400)).image { ctx in
        UIColor.systemTeal.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 400))
        UIColor.systemOrange.setFill(); ctx.cgContext.fillEllipse(in: CGRect(x: 90, y: 140, width: 120, height: 120))
        UIColor.systemGreen.setFill(); ctx.fill(CGRect(x: 0, y: 330, width: 300, height: 70))
    }
    lazy var preview: UIView = {
        let v = UIImageView(image: picture)
        v.contentMode = .scaleAspectFill
        v.clipsToBounds = true
        v.isUserInteractionEnabled = true
        return v
    }()
    var onStatus: ((String?) -> Void)?
    private(set) var (starts, stops, takes) = (0, 0, 0)
    private(set) var running = false
    var (fails, holds) = (false, false)
    private(set) var held: ((UIImage?) -> Void)?
    func start() { starts += 1; running = true; onStatus?(nil) }
    func stop() { stops += 1; running = false }
    func take(_ done: @escaping (UIImage?) -> Void) {
        takes += 1
        if holds { held = done } else { done(fails ? nil : picture) }
    }
    var zoom: CGFloat = 1
    func focus(at point: CGPoint) {}
}
