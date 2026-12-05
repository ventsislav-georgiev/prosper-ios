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

    /// Terminal-only: on the terminal's bar (not the Mac's), never on the keyboard's toolbar,
    /// not in the default bar.
    func testCameraKeyIsTheTerminalsOnly() {
        XCTAssertNil(Shortcuts.hostKey(Shortcuts.camera.id), "the keyboard extension can't open the camera")
        XCTAssertFalse(Shortcuts.Bar.toolbar.catalog.contains { $0.id == Shortcuts.camera.id })
        #if targetEnvironment(macCatalyst)
        XCTAssertFalse(Shortcuts.Bar.terminal.catalog.contains(Shortcuts.camera))
        #else
        XCTAssertTrue(Shortcuts.Bar.terminal.catalog.contains(Shortcuts.camera))
        #endif
        XCTAssertFalse(Shortcuts.defaults.contains(Shortcuts.camera), "added in the editor")
        XCTAssertNotNil(UIImage(systemName: Shortcuts.camera.systemImage ?? ""))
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
