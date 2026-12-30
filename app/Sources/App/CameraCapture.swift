import AVFoundation
import UIKit

/// #2428: a quick photo for an agent to see: the system camera (capture, then Retake / Use
/// Photo), its photo downscaled and compressed, for the keyboard's hop (`open`). The terminal's
/// camera key has a view of its own since #3316 (`CameraView`) and pastes its photo
/// (`TerminalHostVC.capturePhoto`).
enum CameraCapture {
    /// Claude's recommended longest side: larger is downscaled on its end anyway.
    static let maxSide: CGFloat = 1568
    /// JPEG: the Mac re-encodes any image it is sent as PNG for the pasteboard
    /// (`DchConnection.setPasteboardImage`), so the wire carries the small form.
    static let quality: CGFloat = 0.7

    enum Access { case ready, notAsked, noCamera, denied }

    static var access: Access {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else { return .noCamera }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .denied, .restricted: return .denied
        case .notDetermined: return .notAsked   // the picker asks; the terminal's camera asks first
        default: return .ready
        }
    }

    /// #3316: `image`'s part inside `framed`, a unit rect on the sensor's own unrotated picture, which
    /// the photo's pixels are too: its orientation is only a tag.
    static func crop(_ image: UIImage, to framed: CGRect) -> UIImage {
        guard let cg = image.cgImage else { return image }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let part = CGRect(x: framed.minX * w, y: framed.minY * h, width: framed.width * w, height: framed.height * h).integral
        return cg.cropping(to: part).map { UIImage(cgImage: $0, scale: image.scale, orientation: image.imageOrientation) } ?? image
    }

    /// `image` as JPEG, its longest side at most `maxSide` pixels, its orientation drawn in.
    static func encode(_ image: UIImage, maxSide: CGFloat = maxSide, quality: CGFloat = quality) -> Data? {
        let w = image.size.width * image.scale, h = image.size.height * image.scale
        guard w > 0, h > 0 else { return nil }
        let k = min(1, maxSide / max(w, h))
        let size = CGSize(width: (w * k).rounded(), height: (h * k).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let scaled = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return scaled.jpegData(compressionQuality: quality)
    }

    /// The camera over `host`; `done` gets the encoded photo on Use Photo, nil on Cancel,
    /// once the camera is gone. The caller checks `access` first.
    /// Over the screen, not instead of it: a terminal taken out of the window runs its
    /// `onDisappear` and closes its session, which left it dead after the camera (#2428).
    static func present(from host: UIViewController, done: @escaping (Data?) -> Void) {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.modalPresentationStyle = .overFullScreen
        let delegate = Delegate(done: done)
        picker.delegate = delegate
        objc_setAssociatedObject(picker, &Delegate.key, delegate, .OBJC_ASSOCIATION_RETAIN)   // the picker holds it weakly
        host.present(picker, animated: true)
    }

    private final class Delegate: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        static var key = 0
        let done: (Data?) -> Void
        init(done: @escaping (Data?) -> Void) { self.done = done }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            let data = (info[.originalImage] as? UIImage).flatMap { CameraCapture.encode($0) }
            picker.dismiss(animated: true) { self.done(data) }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            picker.dismiss(animated: true) { self.done(nil) }
        }
    }
}

/// #2429: `prosper://camera`, the Prosper keyboard's camera key. Use Photo keeps the photo in
/// the clipboard history only, newest first, for the keyboard's panel to paste; never on the
/// pasteboard. Cancel keeps nothing.
extension CameraCapture {
    @MainActor
    static func open(_ url: URL) -> Bool {
        guard Shortcuts.isCamera(url) else { return false }
        whenPresentable { host in
            switch access {
            case .noCamera: return note("No camera on this device", over: host)
            case .denied: return note("Camera is off for Prosper\nTurn it on in Settings, Prosper", over: host)
            case .ready, .notAsked: break
            }
            present(from: host) { data in
                guard let data else { return }
                // #2439: no public API returns to the app the keyboard was in; the note stays
                // till OK, pointing at the system's breadcrumb.
                let saved = keep(data, in: ClipboardHistory.shared())
                note(saved ? savedNote : "The photo couldn't be saved", over: host, fades: !saved)
            }
        }
        return true
    }

    /// #2439: Use Photo's note from the keyboard's hop.
    static let savedNote = "Photo saved to clipboard history\nTap ◀ at the top left to go back and paste it"

    /// Use Photo's bytes into `history`; nil (Cancel) keeps nothing.
    static func keep(_ data: Data?, in history: ClipboardHistory?) -> Bool {
        guard let data, let history else { return false }
        return history.keep(photo: data)
    }

    /// The topmost screen once it can present: on a cold launch the window and a sheet's
    /// transition may still be on their way, so a retry every quarter second for 5 s.
    @MainActor
    private static func whenPresentable(tries: Int = 20, _ run: @escaping (UIViewController) -> Void) {
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow)
        var top = window?.rootViewController
        while let p = top?.presentedViewController, !p.isBeingDismissed { top = p }
        if let top, top.view.window != nil, top.transitionCoordinator == nil, !top.isBeingPresented { return run(top) }
        guard tries > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { whenPresentable(tries: tries - 1, run) }
    }

    /// A short alert over `host`; `fades` closes it by itself.
    @MainActor
    private static func note(_ text: String, over host: UIViewController, fades: Bool = false) {
        let alert = UIAlertController(title: nil, message: text, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .cancel))
        host.present(alert, animated: true)
        guard fades else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak alert] in
            if alert?.presentingViewController != nil, !(alert?.isBeingDismissed ?? true) { alert?.dismiss(animated: true) }
        }
    }
}
