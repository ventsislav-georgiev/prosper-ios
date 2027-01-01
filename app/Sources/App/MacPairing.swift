@preconcurrency import AVFoundation
import SwiftUI
import UIKit

/// #3598: what the Mac's Pair iPhone shows as a QR code: PROSPER-MAC:1:<hash>:<address>:<name>. The name is the last part
/// and may hold ":". Read only from the app's own camera: never from a link, never from the clipboard.
struct PairingCode: Equatable {
    let hash: String, address: String, name: String

    enum Problem: Error { case foreign, newer }
    /// More than a QR code holds.
    static let longest = 3000, longestName = 64

    static func read(_ text: String) throws -> PairingCode {
        guard text.utf8.count <= longest else { throw Problem.foreign }
        let parts = text.unicodeScalars.split(separator: ":", maxSplits: 4, omittingEmptySubsequences: false).map { String($0) }
        guard parts.count > 1, parts[0] == "PROSPER-MAC" else { throw Problem.foreign }
        guard parts[1] == "1" else {
            throw (1...3).contains(parts[1].utf8.count) && parts[1].utf8.allSatisfy { (48...57).contains($0) } ? Problem.newer : .foreign
        }
        guard parts.count == 5, MacKey.hash(parts[2]) != nil, MacKey.short(parts[2]) != nil, isTailscale(parts[3]) else { throw Problem.foreign }
        let name = String(SessionMeta.plain(parts[4]).trimmingCharacters(in: .whitespaces).prefix(longestName))
        return PairingCode(hash: parts[2], address: parts[3], name: name.isEmpty ? parts[3] : name)
    }

    /// 100.64.0.0/10 as the Mac writes it: four plain numbers.
    private static func isTailscale(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        guard parts.count == 4, let a = parts[0], let b = parts[1], let c = parts[2], let d = parts[3] else { return false }
        return a == 100 && b & 0xc0 == 64 && "\(a).\(b).\(c).\(d)" == text
    }
}

extension MacKey {
    private static let letters = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    /// The 16 characters the Mac shows for this hash, without the dashes: its first 80 bits. nil for what is no hash.
    static func short(_ hash: String) -> String? {
        let base64 = hash.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "="
        guard let data = Data(base64Encoded: base64), data.count == 32, text(data) == hash else { return nil }
        let bytes = [UInt8](data)
        return String((0..<16).map { i in
            let bit = i * 5, two = Int(bytes[bit / 8]) << 8 | Int(bytes[bit / 8 + 1])
            return letters[two >> (11 - bit % 8) & 31]
        })
    }

    /// What a person typed, as `short` writes it: no spaces or dashes, capitals, and the letters the code never has as the
    /// digits they look like. nil: not 16 characters.
    static func typed(_ text: String) -> String? {
        guard text.utf8.count <= 100 else { return nil }
        let plain = String(text.unicodeScalars.filter { !$0.properties.isWhitespace && $0.properties.generalCategory != .dashPunctuation }).uppercased()
            .replacingOccurrences(of: "O", with: "0").replacingOccurrences(of: "I", with: "1").replacingOccurrences(of: "L", with: "1")
        return plain.count == 16 ? plain : nil
    }
}

enum PairText {
    #if targetEnvironment(macCatalyst)
    static let scans = false
    #else
    static let scans = true
    #endif
    static let place = "On your Mac: Prosper, Settings, General, Remote Terminal, Pair iPhone."
    static let confirm = "To confirm it, \(scans ? "scan or type" : "type") the code your Mac shows. \(place)"
    static let foreign = "This is not a pairing code from Prosper on a Mac."
    static let newer = "This code needs a newer Prosper. Update the app."
    /// All a wrong code says: not where it differs, and not which code answered.
    static let wrong = "The code does not match."
    static let changed = "This Mac was changed meanwhile. Try again."
    static let noCamera = "No camera on this device."
    static let denied = "Camera is off for Prosper. Turn it on in Settings, Prosper."
    static let typeInstead = "Without the camera: add the Mac by its address, then tap Edit and Type Code."
    static let ownScreen = "Go on only if you read the code off your Mac's own screen, in Prosper's Settings. Not from a web page, a message or a terminal."

    static func noSecureAnswer(_ label: String) -> String {
        "“\(label)” did not answer securely. Prosper may not be running there, only dch, or it is an older version."
    }
    static func done(_ label: String) -> String { "The key of “\(label)” is confirmed." }
    /// #3585: another key took the place of a confirmed one. The same Mac with a new key has already let go of this iPhone by itself.
    static let before = MachineStore.untoldText("If the key before was another Mac's, that Mac")
}

/// #3598: pairing with one saved Mac (`id`), or with the one a code is from (nil).
@MainActor
final class PairModel: ObservableObject {
    enum Start: String, Identifiable { case scan, type; var id: String { rawValue } }
    /// A key a person must decide on before it is kept.
    struct Question: Equatable {
        let id: UUID, hash: String
        var code: PairingCode?   // nil: typed
        /// The saved key's hash when this was asked.
        let old: String?
        let title: String, text: [String], use: String
    }
    enum Step: Equatable { case scan, type, ask(Question), done(String), closed }

    @Published private(set) var step: Step
    @Published private(set) var note: String?
    @Published private(set) var busy = false
    /// The Mac of the key that went may still list this iPhone.
    @Published private(set) var isListedBefore = false
    /// Another text: what was said of the one before goes.
    @Published var typed = "" { didSet { if typed != oldValue { note = nil } } }
    let id: UUID?
    private let store: MachineStore
    /// The Mac of a code that is not saved yet, to look at and save.
    private let added: (Machine) -> Void
    /// Kept; with the address the code gave.
    private let paired: (String?) -> Void
    private var asking: Task<Void, Never>?
    /// Settable for tests.
    var transport: (String, UUID) -> ProsperTransport = { ProsperTransport(host: $0, mac: .mac($1)) }

    init(store: MachineStore, id: UUID?, start: Start, added: @escaping (Machine) -> Void = { _ in }, paired: @escaping (String?) -> Void = { _ in }) {
        (self.store, self.id, self.added, self.paired) = (store, id, added, paired)
        step = start == .scan ? .scan : .type
    }

    func go(_ start: Start) {
        guard !busy else { return }
        note = nil
        step = start == .scan ? .scan : .type
    }

    /// The sheet went away: an answer still to come changes nothing.
    func stop() {
        asking?.cancel()
        step = .closed
    }

    // MARK: Scanned

    func scanned(_ text: String) {
        guard step == .scan else { return }
        let code: PairingCode
        do { code = try PairingCode.read(text) } catch {
            note = (error as? PairingCode.Problem) == .newer ? PairText.newer : PairText.foreign
            return
        }
        note = nil
        guard let mac = id.map({ id in store.machines.first { $0.id == id } }) ?? Self.saved(code, in: store.machines) else {
            guard id == nil else { return note = PairText.changed }   // removed
            added(Machine(name: code.name, addresses: [code.address], keys: MacKeys(key: MacKey(hash: code.hash, state: .confirmed))))
            return step = .closed
        }
        // Not by the name alone: a code from elsewhere with a guessed name would bring its key and its address.
        if mac.key?.hash == code.hash || mac.key == nil && id != nil && Self.has(code.address, mac) {
            keep(mac.id, code.hash, code, old: mac.key?.hash)
        } else {
            step = .ask(Self.question(mac, code, found: id == nil))
        }
    }

    /// The saved Mac a code is from: by its key, else its address, else its name. A foreign code then never makes a second one.
    static func saved(_ code: PairingCode, in machines: [Machine]) -> Machine? {
        machines.first { $0.key?.hash == code.hash } ?? machines.first { has(code.address, $0) }
            ?? machines.first { same(code.name, $0.label) || same(code.name, $0.hostName ?? "") }
    }
    private static func has(_ address: String, _ mac: Machine) -> Bool {
        (mac.addresses + [mac.name]).contains { same($0, address) }
    }
    private static func same(_ a: String, _ b: String) -> Bool { ForgetKeyPage.matches(a, b) }

    /// `found`: the person did not choose this Mac.
    static func question(_ mac: Machine, _ code: PairingCode, found: Bool) -> Question {
        let from = "The code is from “\(code.name)” at \(code.address)."
        let known = found ? "“\(mac.label)” is already saved."
            : same(code.name, mac.label) ? "The name is the one saved here, the address is not." : "That is neither the name nor the address saved here."
        var text = mac.key == nil ? ["\(from) \(known)"]
            : ["\(from) Its key is not the one Prosper saved for “\(mac.label)”. One of the two was not your Mac, or someone made a new key on it."]
        text.append(PairText.ownScreen)
        if found, !has(code.address, mac) { text.append("If this is a second Mac, tap Cancel and give the saved one another name first.") }
        return Question(id: mac.id, hash: code.hash, code: code, old: mac.key?.hash,
                        title: mac.key == nil ? "Use this code for “\(mac.label)”?" : "This is another key", text: text, use: "Use the Scanned Key")
    }

    // MARK: Typed

    var ready: Bool { MacKey.typed(typed) != nil && !busy }

    /// The whole hash kept is the one the Mac proved: the saved key's, or the one it shows now.
    func submit() {
        guard step == .type, !busy, let short = MacKey.typed(typed), let id else { return }
        note = nil
        guard let mac = store.machines.first(where: { $0.id == id }) else { return note = PairText.changed }
        if let hash = mac.key?.hash, MacKey.short(hash) == short { return keep(id, hash, nil, old: hash) }
        busy = true
        let transport = transport, old = mac.key?.hash
        asking = Task {
            defer { busy = false }
            do {
                let (hash, address) = try await connectFirst(Self.addresses(mac)) { try await transport($0, id).shows { MacKey.short($0) == short } }
                // The addresses may have been edited, or a key learned, while it was asked.
                guard let now = store.machines.first(where: { $0.id == id }), now.key?.hash == old || now.key?.hash == hash,
                      Self.addresses(now).contains(address) else { return note = PairText.changed }
                if now.key == nil || now.key?.hash == hash { return keep(id, hash, nil, old: now.key?.hash) }
                step = .ask(Question(id: id, hash: hash, old: old, title: "This is another key",
                                     text: ["The code matches the Mac that answers now. Its key is not the one Prosper saved for “\(now.label)”. One of the two was not your Mac, or someone made a new key on it.", PairText.ownScreen],
                                     use: "Use the New Key"))
            } catch {
                guard !Task.isCancelled else { return }
                switch error {
                case TransportError.wrongKey: note = PairText.wrong
                case TransportError.noSecureAnswer: note = PairText.noSecureAnswer(mac.label)
                default: note = TransportError.message(error, host: mac.label)
                }
            }
        }
    }
    private static func addresses(_ mac: Machine) -> [String] { mac.addresses.isEmpty ? [mac.name] : mac.addresses }

    // MARK: Kept

    func use() {
        guard case .ask(let q) = step else { return }
        keep(q.id, q.hash, q.code, old: q.old)
    }

    /// Only over the key the person was told of.
    private func keep(_ id: UUID, _ hash: String, _ code: PairingCode?, old: String?) {
        guard let mac = store.machines.first(where: { $0.id == id }), mac.key?.hash == old || mac.key?.hash == hash else {
            step = code == nil ? .type : .scan
            return note = PairText.changed
        }
        let before = mac.key, listed = store.mayBeListed(before)
        store.update(id) { $0.confirmed(hash, at: code?.address) }
        Task { await store.greet(id) }   // #3636
        isListedBefore = listed && !store.machines.contains { $0.key == before }   // the same key, or another entry has it
        step = .done(mac.label)
        paired(code?.address)
    }
}

/// #3598: the sheet over `PairModel`: the camera or the field, then a question where there is one.
struct PairSheet: View {
    @StateObject private var model: PairModel
    @Environment(\.dismiss) private var dismiss

    init(_ model: @autoclosure @escaping () -> PairModel) { _model = StateObject(wrappedValue: model()) }

    var body: some View {
        NavigationStack {
            List {
                switch model.step {
                case .scan: scan
                case .type: type
                case .ask(let q):
                    Section(q.title) { ForEach(q.text, id: \.self) { Text($0) } }
                    Section {
                        Button(q.use, role: .destructive) { model.use() }
                        Button("Cancel") { dismiss() }
                    }
                case .done(let label):
                    Label(PairText.done(label), systemImage: "checkmark.shield")
                    if model.isListedBefore { Text(PairText.before) }
                case .closed: EmptyView()
                }
            }
            .navigationTitle("Pair with Your Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Close") { dismiss() } }
            }
        }
        .onChange(of: model.step) { _, step in if step == .closed { dismiss() } }
        .onDisappear { model.stop() }
    }

    @ViewBuilder private var note: some View {
        if let note = model.note { Label(note, systemImage: "exclamationmark.triangle").foregroundStyle(.primary) }
    }

    @ViewBuilder private var scan: some View {
        Section {
            ScanPane { model.scanned($0) }.listRowInsets(EdgeInsets())
            note
            if model.id != nil { Button("Type Code Instead") { model.go(.type) } }
        } footer: {
            Text(model.id == nil ? "\(PairText.place)\n\(PairText.typeInstead)" : PairText.place)
        }
    }

    @ViewBuilder private var type: some View {
        Section {
            TextField("ABCD-EFGH-JKMN-PQRS", text: $model.typed)
                .font(.body.monospaced())
                .minimumScaleFactor(0.4)   // the largest text: all 19 characters on the narrowest phone
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onSubmit { model.submit() }
                .accessibilityLabel("Code")
            note
            Button { model.submit() } label: {
                HStack(spacing: 10) {
                    Text("Pair")
                    if model.busy { ProgressView() }
                }
            }
            .disabled(!model.ready)
            if PairText.scans { Button("Scan Code Instead") { model.go(.scan) }.disabled(model.busy) }
        } header: { Text("The 16 characters under the code") } footer: { Text(PairText.place) }
    }
}

/// What reads QR codes: `LiveCamera`; the simulator has none, so tests swap in one.
@MainActor
protocol CodeSource: AnyObject {
    var preview: UIView { get }
    var onStatus: ((String?) -> Void)? { get set }
    var onCode: ((String) -> Void)? { get set }
    func start()
    func stop()
}

/// #3598: the camera from the question for it to its picture, or why there is none.
@MainActor
final class CodeScanner: ObservableObject {
    @Published private(set) var status: String?
    @Published private(set) var source: CodeSource?
    private var stopped = false
    /// Settable for tests.
    static var access: () -> CameraCapture.Access = { CameraCapture.access }
    static var ask: (@escaping @Sendable (Bool) -> Void) -> Void = { AVCaptureDevice.requestAccess(for: .video, completionHandler: $0) }
    static var make: () -> CodeSource = { LiveCamera() }

    func start(_ found: @escaping (String) -> Void) {
        stopped = false
        guard source == nil else { source?.start(); return }
        switch Self.access() {
        case .noCamera: status = PairText.noCamera
        case .denied: status = PairText.denied
        case .notAsked: Self.ask { [weak self] on in Task { @MainActor in if on { self?.open(found) } else { self?.status = PairText.denied } } }
        case .ready: open(found)
        }
    }

    /// Not for a sheet that went while the system asked, nor twice.
    private func open(_ found: @escaping (String) -> Void) {
        guard !stopped, source == nil else { return }
        let camera = Self.make()
        camera.onStatus = { [weak self] in self?.status = $0 }
        camera.onCode = found
        source = camera
        camera.start()
    }

    func stop() {
        stopped = true
        source?.stop()
    }
}

private struct ScanPane: View {
    let found: (String) -> Void
    @StateObject private var scanner = CodeScanner()

    var body: some View {
        ZStack {
            if let status = scanner.status {
                Text(status).multilineTextAlignment(.center).padding()
            } else if let source = scanner.source {
                Picture(view: source.preview).accessibilityElement().accessibilityLabel("Camera. Point it at the code on your Mac.")
            }
        }
        .frame(maxWidth: .infinity, minHeight: scanner.status == nil ? 300 : nil)
        .onAppear { scanner.start(found) }
        .onDisappear { scanner.stop() }
    }

    private struct Picture: UIViewRepresentable {
        let view: UIView
        func makeUIView(context: Context) -> UIView { view }
        func updateUIView(_ view: UIView, context: Context) {}
    }
}
