import Combine
import SwiftUI
import UIKit

/// #3332: a button to hold or tap: down, let go, taken away by iOS. VoiceOver's double tap is `toggle`.
final class VoicePress: UIControl {
    var onPress: () -> Void = {}
    var onRelease: () -> Void = {}
    var onLost: () -> Void = {}
    var onToggle: () -> Void = {}
    var onDown: (Bool) -> Void = { _ in }

    override init(frame: CGRect) {
        super.init(frame: frame)
        addAction(UIAction { [weak self] _ in self?.onDown(true); self?.onPress() }, for: .touchDown)
        addAction(UIAction { [weak self] _ in self?.onDown(false); self?.onRelease() }, for: [.touchUpInside, .touchUpOutside])
        addAction(UIAction { [weak self] _ in self?.onDown(false); self?.onLost() }, for: .touchCancel)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func accessibilityActivate() -> Bool {
        onToggle()
        return true
    }

    func drive(_ voice: VoiceMode) {
        onPress = { [weak voice] in voice?.press() }
        onRelease = { [weak voice] in voice?.release() }
        onLost = { [weak voice] in voice?.pressLost() }
        onToggle = { [weak voice] in voice?.toggle() }
    }
}

/// #3332: voice mode's card, over the terminal's bottom rows and on its key bar: the words, what became of
/// them, the answer and a large mic. The terminal under it keeps its size. In the keyboard's colours, as the
/// dictation strip; VoiceOver reads it where it is touched, nothing is announced.
final class VoiceCard: UIView {
    private typealias Style = TerminalKeyboard.Style

    let nameLabel = UILabel(), wordsLabel = UILabel(), statusLabel = UILabel(), answerLabel = UILabel(), hintLabel = UILabel()
    let languageButton = UIButton(configuration: .plain())
    let muteButton = UIButton(configuration: .plain())
    let helpButton = UIButton(configuration: .plain())
    let closeButton = UIButton(configuration: .plain())
    let actionButton = UIButton(configuration: .plain())
    let mic = VoicePress()
    let scroll = UIScrollView()
    let spinner = UIActivityIndicatorView(style: .medium)
    /// Where the language chip's pick goes; the App Group's, a scratch suite in tests.
    var defaults: () -> UserDefaults? = KeyboardSettings.store

    private let voice: VoiceMode
    private let onClose: () -> Void
    private let micIcon = UIImageView(image: UIImage(systemName: "mic.fill"))
    private let dot = UIView()
    private let texts = UIStackView(), rows = UIStackView(), chips = UIStackView(), foot = UIStackView()
    private let space = UIView()
    private var cap: NSLayoutConstraint!
    private var micSize: NSLayoutConstraint!
    private var compact: Bool?
    private var sub: AnyCancellable?
    /// What `actionButton` says now: a tap does that, though the voice may be further by a moment.
    private var action: String?
    /// What `aim` last scrolled for, so a text the person scrolled stays where they left it.
    private var aimed: [String?] = []

    static let hint = "Voice asks for work. It never approves anything. Its voice is chosen in Settings."
    /// #3333: only where it can.
    static let interruptHint = "Interrupt stops the step it is on. That work stays paused until you say to go on."

    init(voice: VoiceMode, onClose: @escaping () -> Void) {
        self.voice = voice
        self.onClose = onClose
        super.init(frame: .zero)
        layer.cornerRadius = 14
        layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        layer.borderWidth = 1

        func font(_ style: UIFont.TextStyle, _ weight: UIFont.Weight = .regular) -> UIFont {
            let size = UIFontDescriptor.preferredFontDescriptor(withTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)).pointSize
            return UIFontMetrics(forTextStyle: style).scaledFont(for: .systemFont(ofSize: size, weight: weight))
        }
        nameLabel.font = font(.footnote, .semibold)
        wordsLabel.font = font(.body)
        statusLabel.font = font(.subheadline)
        answerLabel.font = font(.body)
        hintLabel.font = font(.footnote)
        hintLabel.text = voice.canOrder ? Self.hint + " " + Self.interruptHint : Self.hint
        for l in [nameLabel, wordsLabel, statusLabel, answerLabel, hintLabel] {
            l.adjustsFontForContentSizeCategory = true
            l.numberOfLines = l === nameLabel ? 1 : 0
        }
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        chips.maximumContentSizeCategory = .extraExtraLarge   // the row's controls: the texts take the room

        closeButton.configuration?.image = UIImage(systemName: "xmark")
        closeButton.accessibilityLabel = "Close voice"
        closeButton.addAction(UIAction { [weak self] _ in self?.onClose() }, for: .touchUpInside)
        helpButton.configuration?.image = UIImage(systemName: "questionmark.circle")
        helpButton.accessibilityLabel = "What voice can do"
        helpButton.addAction(UIAction { [weak voice] _ in voice?.showsHint.toggle() }, for: .touchUpInside)
        muteButton.addAction(UIAction { [weak voice] _ in voice?.muted.toggle() }, for: .touchUpInside)
        languageButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.defaults()?.set(Dictation.language(self.defaults()).next.rawValue, forKey: Dictation.languageKey)
            self.show()
        }, for: .touchUpInside)
        for b in [languageButton, muteButton, helpButton, closeButton] {
            b.configuration?.contentInsets = .init(top: 4, leading: 4, bottom: 4, trailing: 4)
            b.configuration?.preferredSymbolConfigurationForImage = Style.symbol
            b.setContentHuggingPriority(.required, for: .horizontal)
            b.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            b.heightAnchor.constraint(equalToConstant: 44).isActive = true
            chips.addArrangedSubview(b)
        }
        actionButton.maximumContentSizeCategory = .accessibilityMedium
        actionButton.configuration?.contentInsets = .init(top: 8, leading: 4, bottom: 8, trailing: 8)
        actionButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        actionButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        actionButton.addAction(UIAction { [weak self] _ in
            switch self?.action {
            case nil: break
            case "Interrupt": self?.voice.interrupt()
            case "Play": self?.voice.play()
            default: self?.voice.sendAgain()
            }
        }, for: .touchUpInside)

        dot.backgroundColor = .systemRed
        dot.layer.cornerRadius = 5
        spinner.hidesWhenStopped = true
        let state = UIStackView(arrangedSubviews: [dot, spinner, statusLabel])
        state.spacing = 8
        state.alignment = .center
        texts.axis = .vertical
        texts.spacing = 6
        [wordsLabel, state, answerLabel, hintLabel].forEach(texts.addArrangedSubview)
        scroll.addSubview(texts)
        scroll.alwaysBounceVertical = false
        scroll.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))

        mic.drive(voice)
        mic.isAccessibilityElement = true
        mic.accessibilityLabel = "Talk to \(voice.session.title)"
        mic.accessibilityHint = "Double tap to start, and again to send"
        mic.accessibilityTraits = [.button, .startsMediaSession]
        mic.onDown = { [weak self] down in self?.mic.transform = down ? .init(scaleX: 0.94, y: 0.94) : .identity }
        micIcon.contentMode = .center
        micIcon.isUserInteractionEnabled = false
        mic.addSubview(micIcon)

        for v in [texts, micIcon, rows] { v.translatesAutoresizingMaskIntoConstraints = false }
        foot.alignment = .center
        foot.spacing = 8
        addSubview(rows)
        let hug = scroll.heightAnchor.constraint(equalTo: texts.heightAnchor)
        hug.priority = .defaultHigh - 1   // under the labels' own: with no room it scrolls, no text is cut
        cap = scroll.heightAnchor.constraint(lessThanOrEqualToConstant: 100)
        micSize = mic.widthAnchor.constraint(equalToConstant: 64)
        let guide = safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            rows.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 12),
            rows.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -8),
            rows.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            rows.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            texts.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            texts.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            texts.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            texts.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            texts.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            hug, cap, micSize, mic.heightAnchor.constraint(equalTo: mic.widthAnchor),
            micIcon.centerXAnchor.constraint(equalTo: mic.centerXAnchor), micIcon.centerYAnchor.constraint(equalTo: mic.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 10), dot.heightAnchor.constraint(equalToConstant: 10),
        ])
        arrange()
        show()
        sub = voice.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in MainActor.assumeIsolated { self?.show() } }
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func tapped() { voice.stopSpeaking() }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        arrange()
    }

    /// Upright: the controls, the texts, the mic below. On its side: one row, the texts left and the mic right.
    private func arrange() {
        let side = traitCollection.verticalSizeClass == .compact
        // Five lines of words and the state under them; on its side two lines.
        let line = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection).lineHeight
        cap.constant = side ? max(2 * line + 2, 58) : 7 * line
        guard side != compact else { return }
        compact = side
        for v in rows.arrangedSubviews + foot.arrangedSubviews { v.removeFromSuperview() }
        let head = UIStackView(arrangedSubviews: side ? [] : [nameLabel, chips])
        head.alignment = .center
        rows.axis = side ? .horizontal : .vertical
        rows.alignment = side ? .center : .fill
        rows.spacing = side ? 8 : 4
        micSize.constant = side ? 56 : 64
        mic.layer.cornerRadius = micSize.constant / 2
        if side {
            [scroll, actionButton, chips, mic].forEach(rows.addArrangedSubview)
        } else {
            [actionButton, space, mic].forEach(foot.addArrangedSubview)
            [head, scroll, foot].forEach(rows.addArrangedSubview)
        }
        rows.setCustomSpacing(side ? 8 : 4, after: chips)
    }

    /// In the theme's colours; the key bar's `restyle` calls it again.
    func restyle() {
        overrideUserInterfaceStyle = Style.palette.style
        backgroundColor = Style.backdrop
        layer.borderColor = Style.hairline.cgColor
        nameLabel.textColor = Style.hint
        wordsLabel.textColor = Style.label
        statusLabel.textColor = Style.hint
        answerLabel.textColor = Style.label
        hintLabel.textColor = Style.hint
        spinner.color = Style.hint
        for b in [languageButton, muteButton, helpButton, closeButton] { b.configuration?.baseForegroundColor = Style.icon }
        actionButton.configuration?.baseForegroundColor = Style.accent
    }

    private func show() {
        restyle()
        nameLabel.text = "To: \(voice.session.title)"
        wordsLabel.text = voice.words
        wordsLabel.isHidden = voice.words.isEmpty
        statusLabel.text = voice.status
        statusLabel.superview?.isHidden = voice.status.isEmpty
        answerLabel.text = voice.answer
        answerLabel.isHidden = voice.answer == nil || voice.phase == .listening || voice.phase == .finishing
        hintLabel.isHidden = !voice.showsHint

        let l = Dictation.language(defaults())
        languageButton.configuration?.attributedTitle = AttributedString(l.short, attributes: .init([.font: UIFont.systemFont(ofSize: 13, weight: .semibold)]))
        languageButton.accessibilityLabel = "Dictation language: \(l.name)"
        muteButton.configuration?.image = UIImage(systemName: voice.muted ? "speaker.slash" : "speaker.wave.2")
        muteButton.accessibilityLabel = voice.muted ? "Voice off, text only" : "Voice on"
        muteButton.accessibilityHint = voice.muted ? "Speaks the answers" : "Shows the answers without speaking"

        action = voice.sendTitle ?? (voice.canInterrupt ? "Interrupt" : voice.playable && !voice.muted && !answerLabel.isHidden ? "Play" : nil)
        actionButton.isHidden = action == nil
        actionButton.accessibilityHint = action == "Interrupt" ? "Stops the step it is on, so it answers now" : nil
        if let action {
            actionButton.configuration?.attributedTitle = AttributedString(action, attributes: .init([.font: UIFont.preferredFont(forTextStyle: .body)]))
        }

        let listens = voice.phase == .listening, busy = voice.phase == .finishing || voice.phase == .sending
        dot.isHidden = !listens
        if busy { spinner.startAnimating() } else { spinner.stopAnimating() }
        mic.backgroundColor = listens ? .systemRed : Style.accent
        micIcon.tintColor = listens ? .white : Style.onAccent
        micIcon.preferredSymbolConfiguration = .init(pointSize: 24, weight: .medium)
        mic.alpha = busy ? 0.4 : 1
        mic.accessibilityValue = listens ? "Listening" : busy ? "Sending" : nil

        aim()
    }

    /// Where not all fits: a new answer from its start, the hint asked for, else the newest words or what became of them.
    private func aim() {
        let answer = answerLabel.isHidden ? nil : answerLabel.text
        let now = ["\(voice.phase)", voice.words, voice.status, answer, "\(voice.showsHint)"]
        guard now != aimed else { return }
        let asked = voice.showsHint && aimed.last == "false", new = answer != nil && (aimed.count < 5 || aimed[3] != answer)
        aimed = now
        let below = scroll.contentOffset.y - answerLabel.frame.minY   // where the answer stood
        setNeedsLayout()
        (superview ?? self).layoutIfNeeded()
        let end = max(0, scroll.contentSize.height - scroll.bounds.height)
        guard let state = statusLabel.superview else { return }
        let last = state.isHidden || compact == true && voice.phase == .listening && !wordsLabel.isHidden ? wordsLabel : state
        let y = asked ? hintLabel.frame.minY : new ? answerLabel.frame.minY
            : answer != nil ? answerLabel.frame.minY + below   // the status over it comes and goes: the answer stays put
            : last.frame.maxY - scroll.bounds.height
        scroll.contentOffset.y = max(0, min(end, y))
    }
}

/// #3332: the touches of the context bar's voice button: SwiftUI's own gestures don't say when iOS takes a touch away.
struct VoiceTouch: UIViewRepresentable {
    let voice: VoiceMode
    @Binding var down: Bool

    func makeUIView(context: Context) -> VoicePress {
        let v = VoicePress()
        v.drive(voice)
        v.onDown = { down = $0 }
        return v
    }
    func updateUIView(_ v: VoicePress, context: Context) {}
}
