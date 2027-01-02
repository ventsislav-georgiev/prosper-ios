import Combine
import SafariServices
import SwiftUI

// #3636: the card of a sign-in on the screen: which card the model means, what each of its buttons calls, and the one place it shows from.

extension SignInModel {
    /// The card, and what it was made of: a tap counts for that, whatever came meanwhile.
    struct Face: Equatable, PasskeyPrivate {
        enum Source: Equatable { case card(Card), shown(SignInShown) }
        let card: SignInCard, of: Source
        var sizes: KeyValuePairs<String, Int> { [:] }
    }

    /// Whether the sheet is there. `card` lies over `shown`.
    var isUp: Bool { card != nil || shown != nil && !isAway }

    var face: Face? {
        if let card { return Face(card: face(card), of: .card(card)) }
        return shown.map { Face(card: face($0), of: .shown($0)) }
    }

    private func face(_ card: Card) -> SignInCard {
        let names = names(card.mac)
        switch card.what {
        case .asking: return .asking(names)
        case .refused(let quiet): return .refused(quiet, names)
        case .over: return .says(.over, names)
        case .unknownMac: return .unknownMac
        case .problem(let problem): return .says(problem, names)
        case .signedIn(let one, let problem):
            let names = SignInNames(mac: names.mac, target: one.target)
            return problem.map { endFailed($0, names) } ?? .signedIn(names, hasEnd: one.login != nil)
        case .request(let asked):
            let names = SignInNames(mac: names.mac, target: asked.request.target, session: asked.request.session)
            switch asked.target {
            case .found(let target): return .ask(target, names, asked: asked.request.asked)
            case .missing: return .noTarget(names)
            case .refused(let refusal): return .targetRefused(refusal)
            case .notRead(let failure): return .targetsNotRead(failure)
            }
        }
    }

    private func face(_ shown: SignInShown) -> SignInCard {
        let names = SignInNames(mac: shown.mac, target: shown.target), stop = [SignInCard.Choice("Stop", .stop)]
        switch (shown.step, shown.text) {
        case (.signedIn, _):
            guard let endProblem else { return .signedIn(names, hasEnd: signedIn != nil) }
            return endFailed(endProblem, names)
        case (.question, .of(.question)): return question.map { .passkey($0, names) } ?? .waiting
        // The question is still open, so the way on and the way out are both there.
        case (.question, .notStored): return SignInCard.says(.notStored, names).with([.init("Try Again", .tryAgain), .init("Refuse", .refuse(.short))])
        case (.safari, _): return .inSafari
        case (_, .notStored): return .says(.notStored, names)
        case (_, .noAnswer): return .says(.noPasskeyAnswer, names)
        case (_, .noExtension): return .extensionDidNotRun(names, canOpenSettings: SignInSettings.canOpen)
        case (_, .noReply): return SignInCard.says(.tryingAgain, names).with(stop)
        case (let step, .of(let text)):
            let card = SignInCard.says(text, names, host: shown.host)
            return step != .over && card.choices.map(\.action) == [.done] ? card.with(stop) : card   // it goes on, such as `busy`
        }
    }

    private func endFailed(_ problem: Problem, _ names: SignInNames) -> SignInCard {
        SignInCard.says(problem, names).with([.init("Try Again", .end), .init("Done", .done)])
    }

    private func names(_ mac: UUID?) -> SignInNames { SignInNames(mac: macs.first { $0.id == mac }?.name ?? "") }
}

/// #3636: the page of the extension in the Settings app.
enum SignInSettings {
    static let id = "eu.illegible.prosperios.safari"
    static var canOpen: Bool {
        #if targetEnvironment(macCatalyst)
        false
        #else
        if #available(iOS 26.2, *) { true } else { false }
        #endif
    }
    @MainActor static func open() {
        #if !targetEnvironment(macCatalyst)
        if #available(iOS 26.2, *) { SFSafariSettings.openExtensionsSettings(forIdentifiers: [id]) { _ in } }
        #endif
    }
}

/// #3636: the card, and what opens from it: the form of a target and the scanner.
struct SignInCardSheet: View {
    @ObservedObject var model: SignInModel
    /// The last one stays while the sheet goes away.
    @State private var face: SignInModel.Face?
    @State private var form: Form?
    @State private var scans = false
    /// #3683: when this card came in place of another, or the sheet with it.
    @State private var changed: ContinuousClock.Instant
    /// A finger on its way to the button that stood there before, such as Stop, opens nothing. The button looks as always.
    static let settles: Duration = .milliseconds(500)
    /// Settable for tests.
    static var tellVoiceOver: () -> Void = { AccessibilityNotification.ScreenChanged().post() }

    private struct Form {
        /// Of card 1; nil: of a sign-in that the Mac ended over its target.
        let asked: SignInModel.Asked?
        let name: String, original: SignInTarget.Raw?
    }

    init(model: SignInModel) {
        self.model = model
        _face = State(initialValue: model.face)
        _changed = State(initialValue: model.now)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let face { SignInCardView(card: face.card) { act($0, face.of) } }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Close") { model.closed() } } }
            .navigationDestination(isPresented: Binding(get: { form != nil }, set: { if !$0 { closeForm() } })) {
                if let form {
                    SignInTargetForm(store: model.targets, asked: form.original == nil ? form.name : nil, original: form.original)
                }
            }
        }
        .interactiveDismissDisabled(form != nil)   // a swipe would throw away what was typed
        .modifier(ScanCode(store: model.store, isOn: $scans, id: scanned) { model.tryAgain() })
        // Also what came between `init` and the first look: a Mac that answers at once.
        .onChange(of: model.face, initial: true) { _, new in
            guard let new, new != face else { return }
            let isOther = new.of != face?.of && new.card != face?.card   // the same words again are no news
            face = new
            if let asked = form?.asked, asked.request.id != request(new.of)?.request.id { form = nil }   // another push was tapped
            if isOther {
                changed = model.now
                Self.tellVoiceOver()
            }
        }
    }

    private func request(_ source: SignInModel.Face.Source?) -> SignInModel.Asked? {
        if case .card(let card)? = source, case .request(let asked) = card.what { asked } else { nil }
    }

    private var scanned: UUID? { if case .card(let card)? = face?.of { card.mac } else { nil } }

    private func act(_ action: SignInCard.Action, _ source: SignInModel.Face.Source) {
        let asked = request(source)
        if case .shown(let shown) = source, model.shown != shown { return }   // a tap on what is not there any more
        let isSettled = model.now - changed >= Self.settles
        switch action {
        case .open where !isSettled, .signIn where !isSettled, .tryAgain where !isSettled: break   // what can open Safari
        case .open: if let asked { model.open(asked.request, of: asked.mac) }
        case .refuse(let quiet): if let asked { model.refuse(asked.request, of: asked.mac, quiet) } else { model.refuse(quiet) }
        case .stop: model.refuse()
        case .signIn: model.signIn()
        case .noPasskey: model.cannot()
        case .end: model.endSignedIn()
        case .tryAgain: if case .shown(let shown) = source, shown.step == .question { model.signIn() } else { model.tryAgain() }
        case .makeTarget: if let asked { form = Form(asked: asked, name: asked.request.target, original: nil) }
        case .editTarget:
            guard let name = asked?.request.target ?? model.shown?.target else { return }
            guard let raw = try? model.targets.load().first(where: { $0.name == name }) else { return model.tryAgain() }
            form = Form(asked: asked, name: name, original: raw)
        case .scanCode: scans = true
        case .openSettings: SignInSettings.open()
        case .done: model.done()
        }
    }

    private func closeForm() {
        guard let form else { return }
        self.form = nil
        guard let asked = form.asked else { return model.tryAgain() }
        if request(model.face?.of)?.request.id == asked.request.id { model.choose(asked.request, of: asked.mac) }
    }
}

/// #3636: the scanner over a screen; a Mac that is not saved yet is then looked at and saved, as Machines has it. `then`: something was paired.
struct ScanCode: ViewModifier {
    let store: MachineStore
    @Binding var isOn: Bool
    var id: UUID?
    var then: () -> Void = {}
    @State private var scanned: Machine?
    @State private var editing: Machine?
    @State private var isPaired = false

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $isOn, onDismiss: {
                if let new = scanned { (scanned, editing) = (nil, new) } else if isPaired { then() }
                isPaired = false
            }) {
                PairSheet(PairModel(store: store, id: id, start: PairText.scans ? .scan : .type, added: { scanned = $0 }, paired: { _ in isPaired = true }))
            }
            .sheet(item: $editing, onDismiss: then) { MachineEditor(store: store, draft: $0) }
    }
}

/// #3636: the one place the card shows from: a window of its own over the app's. So it comes whatever else is open there, a sheet, an alert or
/// the keyboard, and nothing of that is closed or moved for it.
@MainActor final class SignInOver {
    private final class Sheet: UIHostingController<SignInCardSheet> {
        var gone: () -> Void = {}
        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            if isBeingDismissed { gone() }
        }
    }

    private let model: SignInModel
    private var watch: AnyCancellable?
    private(set) var window: UIWindow?
    /// The sheet comes or goes by our hand. What changes meanwhile is looked at after it.
    private var isMoving = false
    weak var scene: UIWindowScene? { didSet { sync() } }

    init(_ model: SignInModel) {
        self.model = model
        watch = model.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.sync() }
    }

    private func sync() {
        guard !isMoving else { return }
        let sheet = window?.rootViewController?.presentedViewController
        switch (model.isUp, sheet) {
        case (true, nil):
            guard let scene else { return }
            let window = window ?? make(scene), sheet = Sheet(rootView: SignInCardSheet(model: model))
            sheet.gone = { [weak self] in
                guard let self, !isMoving else { return }
                model.closed()   // a swipe
                sync()
            }
            isMoving = true
            window.rootViewController?.present(sheet, animated: true) { [weak self] in self?.moved() }
        case (false, _?):
            isMoving = true
            window?.rootViewController?.dismiss(animated: true) { [weak self] in self?.moved() }
        case (false, nil):
            guard let window else { return }
            window.isHidden = true   // iOS makes the app's own the key window again
            self.window = nil
        case (true, _?): break
        }
    }

    private func moved() {
        isMoving = false
        sync()
    }

    private func make(_ scene: UIWindowScene) -> UIWindow {
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .init(0.5)   // over the app, and under what iOS itself puts over a text field at 1
        window.rootViewController = UIViewController()
        window.rootViewController?.view.backgroundColor = .clear
        window.accessibilityViewIsModal = true
        self.window = window
        window.makeKeyAndVisible()
        return window
    }
}

/// #3636: behind Home, so that `SignInOver` knows its scene.
struct SignInPlace: UIViewRepresentable {
    let model: SignInModel
    final class Place: UIView {
        var over: SignInOver?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let scene = window?.windowScene { over?.scene = scene }
        }
    }
    func makeUIView(context: Context) -> Place {
        let place = Place()
        place.over = SignInOver(model)
        return place
    }
    func updateUIView(_ place: Place, context: Context) {}
}
