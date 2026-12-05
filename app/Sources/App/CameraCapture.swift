import AVFoundation
import UIKit

/// #2428: a quick photo for an agent to see: the system camera (capture, then Retake / Use
/// Photo), its photo downscaled and compressed. The terminal's camera key pastes it
/// (`TerminalHostVC.capturePhoto`).
enum CameraCapture {
    /// Claude's recommended longest side: larger is downscaled on its end anyway.
    static let maxSide: CGFloat = 1568
    /// JPEG: the Mac re-encodes any image it is sent as PNG for the pasteboard
    /// (`DchConnection.setPasteboardImage`), so the wire carries the small form.
    static let quality: CGFloat = 0.7

    enum Access { case ready, noCamera, denied }

    static var access: Access {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else { return .noCamera }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .denied, .restricted: return .denied
        default: return .ready   // not asked yet: the picker asks
        }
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
    static func present(from host: UIViewController, done: @escaping (Data?) -> Void) {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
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
