@preconcurrency import AVFoundation
import UIKit

/// #3316: what `CameraView` shows and takes its photo from. The simulator has no camera: tests
/// swap in one with a drawn picture.
@MainActor
protocol CameraSource: AnyObject {
    /// The running picture. The same view in both sizes, so a switch never restarts it.
    var preview: UIView { get }
    /// Why there is no picture, nil once there is one.
    var onStatus: ((String?) -> Void)? { get set }
    func start()
    func stop()
    /// The photo as the preview frames it now, upright; nil when none could be taken.
    func take(_ done: @escaping (UIImage?) -> Void)
    /// The zoom now, held to what the device can do.
    var zoom: CGFloat { get set }
    /// Focus and expose at `point` (`preview`'s coordinates).
    func focus(at point: CGPoint)
}

/// #3316: the terminal's camera, in the keyboard's place (`small`) or over the screen (`full`):
/// X, the size button, the handle and the shutter over the picture, then the still photo with
/// Retake and Use Photo. The host moves this one view between the two (`TerminalHostVC.showCamera`).
final class CameraView: UIView {
    enum Size: String {
        case small, full
        static let key = "cameraSize"
        /// The app's own; tests swap in a throwaway one.
        static var defaults = UserDefaults.standard
        /// The size last used, full the first time.
        static var last: Size {
            get { defaults.string(forKey: key).flatMap(Size.init) ?? .full }
            set { defaults.set(newValue.rawValue, forKey: key) }
        }
    }

    let source: CameraSource
    var onClose: () -> Void = {}
    var onUse: (UIImage) -> Void = { _ in }
    /// The size button or the handle asked for the other size.
    var onSize: (Size) -> Void = { _ in }
    /// Whether there is a small size here: no switch on iPad or with a hardware keyboard.
    let shrinks: Bool
    var size = Size.full { didSet { fitSize() } }
    /// The photo taken, till Retake.
    private(set) var photo: UIImage? { didSet { showControls() } }
    private var status: String? { didSet { showControls() } }
    private var taking = false { didSet { showControls() } }
    private var stopped = false
    private var pinchedFrom: CGFloat = 1

    let close = CameraView.round("xmark", "Close Camera")
    let resize = CameraView.round("arrow.down.right.and.arrow.up.left", "Small Camera")
    let shutter = UIButton(type: .custom)
    let retake = CameraView.word("Retake", prominent: false)
    let use = CameraView.word("Use Photo", prominent: true)
    let handle = UIView()
    let message = UILabel()
    private let still = UIImageView()
    /// The picture's card: inset with round corners in the small size, the whole view in the full.
    private let card = UIView()
    private var inset: [NSLayoutConstraint] = []

    init(source: CameraSource, shrinks: Bool) {
        self.source = source
        self.shrinks = shrinks
        super.init(frame: .zero)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overrideUserInterfaceStyle = .dark
        maximumContentSizeCategory = .accessibilityMedium   // the words stay on one line beside each other
        accessibilityViewIsModal = true   // the keys under the small size
        build()
        fitSize()
        source.onStatus = { [weak self] in self?.status = $0 }
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(left), name: UIApplication.didEnterBackgroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(start), name: UIApplication.willEnterForegroundNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Also on the way back from another app.
    @objc func start() { if !stopped { source.start() } }
    @objc private func left() { source.stop() }

    /// For good: nothing starts it again, and a photo still on its way is dropped.
    func stop() {
        stopped = true
        source.stop()
    }

    // MARK: - Controls

    @objc func shoot() {
        guard photo == nil, !taking, status == nil else { return }
        taking = true
        source.take { [weak self] image in
            guard let self, !self.stopped else { return }
            self.taking = false
            self.photo = image
            UIAccessibility.post(notification: image == nil ? .announcement : .screenChanged,
                                 argument: image == nil ? "The photo couldn't be taken" : self.use)
        }
    }

    @objc func takeAgain() { photo = nil }
    @objc private func usePhoto() { if let photo, !stopped { onUse(photo) } }   // a second tap as it goes pastes nothing
    @objc private func closeTapped() { onClose() }
    @objc private func resizeTapped() { onSize(size == .full ? .small : .full) }
    override func accessibilityPerformEscape() -> Bool { onClose(); return true }

    /// The handle: up for full, down for small, once per drag. Down in the small size does nothing.
    func dragged(by dy: CGFloat) -> Bool {
        guard shrinks, abs(dy) > 40, (dy < 0) == (size == .small) else { return false }
        onSize(dy < 0 ? .full : .small)
        return true
    }

    @objc private func onDrag(_ g: UIPanGestureRecognizer) {
        guard g.state == .changed, dragged(by: g.translation(in: nil).y) else { return }
        g.isEnabled = false   // ends this drag
        g.isEnabled = true
    }

    @objc private func onPinch(_ g: UIPinchGestureRecognizer) {
        if g.state == .began { pinchedFrom = source.zoom }
        source.zoom = pinchedFrom * g.scale
    }

    @objc private func onTap(_ g: UITapGestureRecognizer) {
        let p = g.location(in: source.preview)
        source.focus(at: p)
        let square = UIView(frame: CGRect(x: p.x - 35, y: p.y - 35, width: 70, height: 70))
        square.layer.borderColor = UIColor.systemYellow.cgColor
        square.layer.borderWidth = 1
        source.preview.addSubview(square)
        UIView.animate(withDuration: 0.3, delay: 0.6) { square.alpha = 0 } completion: { _ in square.removeFromSuperview() }
    }

    // The small size lies on the keys, and an unhandled touch goes on to them: it types nothing.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {}

    private func showControls() {
        still.image = photo
        still.isHidden = photo == nil
        source.preview.isHidden = photo != nil || status != nil   // the text over black, not a frozen picture
        (shutter.isHidden, retake.isHidden, use.isHidden) = (photo != nil, photo == nil, photo == nil)
        shutter.isEnabled = !taking && status == nil
        shutter.alpha = shutter.isEnabled ? 1 : 0.4
        message.text = status
        message.isHidden = status == nil || photo != nil
        if let status, photo == nil { UIAccessibility.post(notification: .announcement, argument: status) }
    }

    private func fitSize() {
        let small = size == .small
        backgroundColor = small ? .secondarySystemBackground : .black
        card.layer.cornerRadius = small ? 24 : 0
        inset.forEach { $0.constant = small ? 6 : 0 }
        resize.configuration?.image = UIImage(systemName: small ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left")
        resize.accessibilityLabel = small ? "Full Screen Camera" : "Small Camera"
    }

    private func build() {
        card.backgroundColor = .black
        card.clipsToBounds = true
        still.contentMode = .scaleAspectFit
        still.isAccessibilityElement = true
        still.accessibilityLabel = "Photo"
        source.preview.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(onPinch)))
        source.preview.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(onTap)))

        message.font = .preferredFont(forTextStyle: .callout)
        message.adjustsFontForContentSizeCategory = true
        message.textColor = .white
        message.textAlignment = .center
        message.numberOfLines = 0

        let bar = UIView()
        bar.backgroundColor = .white
        bar.layer.cornerRadius = 2.5
        bar.isUserInteractionEnabled = false
        handle.addSubview(bar)
        handle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(onDrag)))
        (handle.isHidden, resize.isHidden) = (!shrinks, !shrinks)

        shutter.backgroundColor = .white
        shutter.layer.cornerRadius = 30
        shutter.layer.borderWidth = 5
        shutter.layer.borderColor = UIColor(white: 0.55, alpha: 1).cgColor
        shutter.accessibilityLabel = "Take Photo"

        close.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        resize.addTarget(self, action: #selector(resizeTapped), for: .touchUpInside)
        shutter.addTarget(self, action: #selector(shoot), for: .touchUpInside)
        retake.addTarget(self, action: #selector(takeAgain), for: .touchUpInside)
        use.addTarget(self, action: #selector(usePhoto), for: .touchUpInside)

        addSubview(card)
        for v in [source.preview, still, message] { card.addSubview(v) }
        for v in [handle, close, resize, shutter, retake, use] { addSubview(v) }
        for v in [card, source.preview, still, message, handle, bar, close, resize, shutter, retake, use] {
            v.translatesAutoresizingMaskIntoConstraints = false
        }
        inset = [card.topAnchor.constraint(equalTo: topAnchor), card.leadingAnchor.constraint(equalTo: leadingAnchor),
                 trailingAnchor.constraint(equalTo: card.trailingAnchor), bottomAnchor.constraint(equalTo: card.bottomAnchor)]
        let safe = safeAreaLayoutGuide
        let low = shutter.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -16)
        low.priority = .defaultHigh   // the card's own bottom where the safe area ends at it
        NSLayoutConstraint.activate(inset + [source.preview, still].flatMap { v in
            [v.topAnchor.constraint(equalTo: card.topAnchor), v.bottomAnchor.constraint(equalTo: card.bottomAnchor),
             v.leadingAnchor.constraint(equalTo: card.leadingAnchor), v.trailingAnchor.constraint(equalTo: card.trailingAnchor)]
        } + [
            close.topAnchor.constraint(equalTo: safe.topAnchor, constant: 14),
            close.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 18),
            resize.topAnchor.constraint(equalTo: close.topAnchor),
            resize.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -18),
            handle.topAnchor.constraint(equalTo: safe.topAnchor, constant: 6),
            handle.leadingAnchor.constraint(equalTo: close.trailingAnchor),
            handle.trailingAnchor.constraint(equalTo: resize.leadingAnchor),
            handle.heightAnchor.constraint(equalToConstant: 44),
            bar.topAnchor.constraint(equalTo: handle.topAnchor, constant: 6),
            bar.centerXAnchor.constraint(equalTo: handle.centerXAnchor),
            bar.widthAnchor.constraint(equalToConstant: 48), bar.heightAnchor.constraint(equalToConstant: 5),
            low, shutter.bottomAnchor.constraint(lessThanOrEqualTo: card.bottomAnchor, constant: -14),
            shutter.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            shutter.widthAnchor.constraint(equalToConstant: 60), shutter.heightAnchor.constraint(equalToConstant: 60),
            retake.centerYAnchor.constraint(equalTo: shutter.centerYAnchor),
            retake.leadingAnchor.constraint(equalTo: close.leadingAnchor),
            use.centerYAnchor.constraint(equalTo: shutter.centerYAnchor),
            use.trailingAnchor.constraint(equalTo: resize.trailingAnchor),
            use.leadingAnchor.constraint(greaterThanOrEqualTo: retake.trailingAnchor, constant: 8),
            message.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            message.leadingAnchor.constraint(equalTo: close.leadingAnchor, constant: 44),
            message.trailingAnchor.constraint(equalTo: resize.trailingAnchor, constant: -44),
        ])
        showControls()
    }

    private static func round(_ symbol: String, _ label: String) -> UIButton {
        var c = UIButton.Configuration.filled()
        c.image = UIImage(systemName: symbol)
        c.preferredSymbolConfigurationForImage = .init(pointSize: 16, weight: .medium)
        c.baseBackgroundColor = UIColor(white: 0.1, alpha: 0.6)
        c.baseForegroundColor = .white
        c.cornerStyle = .capsule
        let b = UIButton(configuration: c)
        b.accessibilityLabel = label
        NSLayoutConstraint.activate([b.widthAnchor.constraint(equalToConstant: 44), b.heightAnchor.constraint(equalToConstant: 44)])
        return b
    }

    private static func word(_ title: String, prominent: Bool) -> UIButton {
        var c = UIButton.Configuration.filled()
        c.title = title
        c.titleLineBreakMode = .byTruncatingTail
        c.baseBackgroundColor = prominent ? .white : UIColor(white: 0.1, alpha: 0.6)
        c.baseForegroundColor = prominent ? .black : .white
        c.cornerStyle = .capsule
        let b = UIButton(configuration: c)
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        return b
    }
}

/// #3316: the camera over the whole screen. Over it, not instead of it (`CameraCapture.present`).
final class CameraVC: UIViewController {
    init() {
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalPresentationCapturesStatusBarAppearance = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
}

/// #3316: the device's camera: photos only, no microphone, and the audio session left alone, so
/// a dictation goes on. The session is set up, started and stopped on `queue`, never on the main
/// thread.
@MainActor
final class LiveCamera: NSObject, CameraSource, CodeSource, AVCapturePhotoCaptureDelegate, AVCaptureMetadataOutputObjectsDelegate {
    private final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var video: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    private let view = Preview()
    var preview: UIView { view }
    var onStatus: ((String?) -> Void)?
    /// #3598: set before the first `start`, it reads QR codes too.
    var onCode: ((String) -> Void)?
    let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private let codes = AVCaptureMetadataOutput()
    private let queue = DispatchQueue(label: "eu.illegible.prosper.camera")
    private let device = LiveCamera.best()
    private var turns: AVCaptureDevice.RotationCoordinator?
    private var turned: NSKeyValueObservation?
    /// Between `start` and `stop`: only then does the end of an interruption start it again.
    private var wanted = false
    /// The photo on its way: what to do with it, and the part of it the preview showed.
    private var pending: (done: (UIImage?) -> Void, framed: CGRect)?

    /// The back camera with the most lenses, a front one only where there is none.
    private static func best() -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
        return types.lazy.compactMap { AVCaptureDevice.default($0, for: .video, position: .back) }.first
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
    }

    override init() {
        super.init()
        session.automaticallyConfiguresApplicationAudioSession = false
        view.video.videoGravity = .resizeAspectFill
        view.video.session = session
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(interrupted), name: AVCaptureSession.wasInterruptedNotification, object: session)
        nc.addObserver(self, selector: #selector(resumed), name: AVCaptureSession.interruptionEndedNotification, object: session)
        nc.addObserver(self, selector: #selector(failed), name: AVCaptureSession.runtimeErrorNotification, object: session)
        if let device {
            // Kept level with the ground's as the phone turns.
            let turns = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: view.video)
            self.turns = turns
            turned = turns.observe(\.videoRotationAngleForHorizonLevelPreview) { [weak self] _, _ in
                DispatchQueue.main.async { self?.level() }
            }
        }
    }

    deinit { queue.async { [session] in session.stopRunning() } }

    func start() {
        wanted = true
        let codes = onCode == nil ? nil : codes
        codes?.setMetadataObjectsDelegate(self, queue: .main)
        queue.async { [session, output, device, weak self] in
            if session.inputs.isEmpty, let device, let input = try? AVCaptureDeviceInput(device: device) {
                session.beginConfiguration()
                session.sessionPreset = .photo
                if session.canAddInput(input) { session.addInput(input) }
                if session.canAddOutput(output) { session.addOutput(output) }
                if let codes, session.canAddOutput(codes) {
                    session.addOutput(codes)
                    if codes.availableMetadataObjectTypes.contains(.qr) { codes.metadataObjectTypes = [.qr] }   // any other raises
                }
                session.commitConfiguration()
                // A device with an ultra wide lens starts at it: on to the main one, as the system camera.
                if device.constituentDevices.first?.deviceType == .builtInUltraWideCamera,
                   let main = device.virtualDeviceSwitchOverVideoZoomFactors.first {
                    Self.set(device) { $0.videoZoomFactor = CGFloat(truncating: main) }
                }
            }
            if !session.isRunning, !session.inputs.isEmpty { session.startRunning() }
            let runs = session.isRunning
            DispatchQueue.main.async {
                self?.level()
                guard !session.isInterrupted else { return }   // `interrupted` says why
                self?.onStatus?(runs ? nil : "The camera didn't start. Close it and try again.")
            }
        }
    }

    func stop() {
        wanted = false
        queue.async { [session] in if session.isRunning { session.stopRunning() } }
    }

    private func level() {
        guard let turns, let video = view.video.connection else { return }
        let angle = turns.videoRotationAngleForHorizonLevelPreview
        if video.isVideoRotationAngleSupported(angle) { video.videoRotationAngle = angle }
    }

    private nonisolated static func set(_ device: AVCaptureDevice, _ change: (AVCaptureDevice) -> Void) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        change(device)
        device.unlockForConfiguration()
    }

    var zoom: CGFloat {
        get { device?.videoZoomFactor ?? 1 }
        set {
            guard let device else { return }
            Self.set(device) { $0.videoZoomFactor = min(max(newValue, $0.minAvailableVideoZoomFactor), $0.maxAvailableVideoZoomFactor) }
        }
    }

    func focus(at point: CGPoint) {
        guard let device else { return }
        let p = view.video.captureDevicePointConverted(fromLayerPoint: point)
        Self.set(device) {
            if $0.isFocusPointOfInterestSupported, $0.isFocusModeSupported(.continuousAutoFocus) {
                $0.focusPointOfInterest = p
                $0.focusMode = .continuousAutoFocus
            }
            if $0.isExposurePointOfInterestSupported, $0.isExposureModeSupported(.continuousAutoExposure) {
                $0.exposurePointOfInterest = p
                $0.exposureMode = .continuousAutoExposure
            }
        }
    }

    // MARK: - The photo

    func take(_ done: @escaping (UIImage?) -> Void) {
        // Without a live connection `capturePhoto` raises.
        guard pending == nil, session.isRunning, !session.isInterrupted,
              let photo = output.connection(with: .video), photo.isActive, photo.isEnabled else { return done(nil) }
        pending = (done, view.video.metadataOutputRectConverted(fromLayerRect: view.video.bounds))
        // Upright by gravity, whatever way the screen is locked.
        if let angle = turns?.videoRotationAngleForHorizonLevelCapture, photo.isVideoRotationAngleSupported(angle) {
            photo.videoRotationAngle = angle
        }
        let settings = AVCapturePhotoSettings()
        if output.supportedFlashModes.contains(.auto) { settings.flashMode = .auto }
        output.capturePhoto(with: settings, delegate: self)
    }

    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let image = error == nil ? photo.fileDataRepresentation().flatMap(UIImage.init) : nil
        DispatchQueue.main.async { self.finish(image) }
    }

    /// The last call of every capture: one that gave no photo still ends.
    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor settings: AVCaptureResolvedPhotoSettings, error: Error?) {
        DispatchQueue.main.async { self.finish(nil) }
    }

    private func finish(_ image: UIImage?) {
        guard let (done, framed) = pending else { return }
        pending = nil
        done(image.map { CameraCapture.crop($0, to: framed) })
    }

    nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        let texts = objects.compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }
        MainActor.assumeIsolated { if wanted { texts.forEach { onCode?($0) } } }   // `.main` above
    }

    // MARK: - Interruptions

    @objc private nonisolated func interrupted(_ n: Notification) {
        let reason = (n.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int).flatMap(AVCaptureSession.InterruptionReason.init)
        DispatchQueue.main.async { self.onStatus?(Self.why(reason)) }
    }

    nonisolated static func why(_ reason: AVCaptureSession.InterruptionReason?) -> String {
        switch reason {
        case .videoDeviceInUseByAnotherClient: return "Another app is using the camera"
        case .videoDeviceNotAvailableWithMultipleForegroundApps: return "The camera works with Prosper alone on the screen"
        case .videoDeviceNotAvailableDueToSystemPressure: return "The camera is off until the phone cools down"
        default: return "The camera is paused"
        }
    }

    @objc private nonisolated func resumed() { DispatchQueue.main.async { if self.wanted { self.start() } } }

    /// The system's media service restarted: so does the camera. Any other error says so.
    @objc private nonisolated func failed(_ n: Notification) {
        let reset = (n.userInfo?[AVCaptureSessionErrorKey] as? AVError)?.code == .mediaServicesWereReset
        DispatchQueue.main.async {
            guard self.wanted else { return }
            if reset { self.start() } else { self.onStatus?("The camera stopped. Close it and try again.") }
        }
    }
}
