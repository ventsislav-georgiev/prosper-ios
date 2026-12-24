#if !targetEnvironment(macCatalyst)
import AuthenticationServices
import CryptoKit
import SafariServices
import SwiftUI

/// #2951: a trial on the demo site webauthn.io only. Does the iCloud passkey answer a question of ours
/// through the Safari extension (ProsperSafari), and in which of the three places does the extension run?
enum TrialCheck: String, CaseIterable {
    case challenge = "Our challenge"
    case type = "Type webauthn.get"
    case origin = "Origin https://webauthn.io"
    case rpIdHash = "Site id hash"
    case userPresent = "User present"
    case userVerified = "User verified (Face ID or passcode)"
    case signature = "Signature"

    /// The checks `result` passes. `publicKey` is the DER from Make Test Passkey, nil when none is known.
    static func passed(_ result: TrialResult, challenge: String, publicKey: Data?) -> Set<TrialCheck> {
        guard let client = Data(base64url: result["clientDataJSON"]),
              let auth = Data(base64url: result["authenticatorData"]), auth.count >= 37 else { return [] }
        let said = clientData(result)
        var ok = Set<TrialCheck>()
        if said["challenge"] as? String == challenge { ok.insert(.challenge) }
        if said["type"] as? String == "webauthn.get" { ok.insert(.type) }
        if said["origin"] as? String == TrialQuestion.origin { ok.insert(.origin) }
        if auth.prefix(32) == Data(SHA256.hash(data: Data(TrialQuestion.rpId.utf8))) { ok.insert(.rpIdHash) }
        if auth[32] & 0x01 != 0 { ok.insert(.userPresent) }
        if auth[32] & 0x04 != 0 { ok.insert(.userVerified) }
        if let publicKey, let key = try? P256.Signing.PublicKey(derRepresentation: publicKey),
           let der = Data(base64url: result["signature"]),
           let signature = try? P256.Signing.ECDSASignature(derRepresentation: der),
           key.isValidSignature(signature, for: auth + Data(SHA256.hash(data: client))) { ok.insert(.signature) }
        return ok
    }

    static func clientData(_ result: TrialResult) -> [String: Any] {
        Data(base64url: result["clientDataJSON"])
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }

    static func flags(_ result: TrialResult) -> [String] {
        guard let auth = Data(base64url: result["authenticatorData"]), auth.count >= 37 else { return [] }
        let names: [(UInt8, String)] = [(0x01, "user present"), (0x04, "user verified"), (0x08, "can be synced"),
                                        (0x10, "is synced"), (0x40, "has key data"), (0x80, "has extensions")]
        return names.filter { auth[32] & $0.0 != 0 }.map(\.1)
    }
}

extension Data {
    var base64url: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    init?(base64url s: String) {
        let plain = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        self.init(base64Encoded: plain + String(repeating: "=", count: (4 - plain.count % 4) % 4))
    }
}

/// The questions so far and what came back. The shared items hold the newest question only, so the app
/// keeps the rest in an item of its own, away from the extension.
@MainActor
final class PasskeyTrial: ObservableObject {
    struct Opening: Codable, Equatable {
        var question: TrialQuestion
        var contact: Date?
        var results: [TrialResult] = []
    }
    /// One signature with its opening, for the list and the sample.
    struct Answer { var opening: Opening; var result: TrialResult }

    static let maxOpenings = 12
    @Published private(set) var openings: [Opening]
    @Published private(set) var error: String?
    private let shared: TrialBox
    private let own: TrialBox

    init(shared: TrialBox = KeychainBox.shared, own: TrialBox = KeychainBox.own) {
        self.shared = shared
        self.own = own
        openings = own.read("openings").flatMap { try? JSONDecoder().decode([Opening].self, from: $0) } ?? []
        collect()
    }

    /// A new question for `place`. False when it can't be saved: then nothing should open.
    func begin(_ place: TrialPlace, now: Date = Date()) -> Bool {
        collect()   // the last question's answers, before they are dropped
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return false }
        let question = TrialQuestion(challenge: Data(bytes).base64url, place: place, time: now)
        guard succeeded(shared.ask(question)) else { return false }
        openings = (openings + [Opening(question: question)]).suffix(Self.maxOpenings)
        save()
        return true
    }

    /// Takes in what the extension left.
    func collect() {
        guard let q = shared.question else { return }
        var all = openings
        let i = all.firstIndex { $0.question.id == q.id } ?? all.count
        if i == all.count { all.append(Opening(question: q)) }
        all[i].contact = shared.contact(q.id)
        all[i].results = shared.results(q.id)
        guard all != openings else { return }
        openings = all
        save()
    }

    func clear() {
        let a = shared.clear(), b = own.clear()
        guard succeeded(a), succeeded(b) else { return }
        openings = []
    }

    private func save() {
        if let data = try? JSONEncoder().encode(openings) { _ = succeeded(own.set("openings", data)) }
    }

    private func succeeded(_ status: OSStatus) -> Bool {
        error = status == errSecSuccess ? nil : "The keychain refused (\(status))."
        return status == errSecSuccess
    }

    var answers: [Answer] {
        openings.flatMap { o in o.results.filter(\.isSignature).map { Answer(opening: o, result: $0) } }
    }

    /// The key from Make Test Passkey for this credential, in any place so far.
    func publicKey(_ credential: String) -> String? {
        guard !credential.isEmpty else { return nil }
        return openings.flatMap(\.results).last { !$0.isSignature && $0["credentialId"] == credential }?["publicKey"]
    }

    func checks(_ a: Answer) -> Set<TrialCheck> {
        TrialCheck.passed(a.result, challenge: a.opening.question.challenge,
                          publicKey: publicKey(a.result["credentialId"]).flatMap { Data(base64url: $0) })
    }

    /// The table's cell: the newest answer of that place and world.
    func outcome(_ place: TrialPlace, _ world: String) -> String {
        let opened = openings.filter { $0.question.place == place }
        guard let last = opened.last else { return "not tried" }
        if let a = answers.last(where: { $0.result.place == place && $0.result["world"] == world }) {
            if let error = a.result.error { return error }
            return checks(a).count == TrialCheck.allCases.count ? "worked" : "answered, a check failed"
        }
        return last.contact == nil ? "extension did not run" : "no answer"
    }

    /// The newest good answer, whole: a made-up account on a demo site.
    var sample: String? {
        guard let a = answers.last(where: { $0.result.error == nil }) else { return nil }
        let said = TrialCheck.clientData(a.result), passed = checks(a)
        var out: [String: Any] = [
            "askedChallenge": a.opening.question.challenge,
            "publicKey": publicKey(a.result["credentialId"]) ?? "",
            "clientDataType": said["type"] ?? "", "origin": said["origin"] ?? "",
            "crossOrigin": said["crossOrigin"] ?? "not there",
            "flags": TrialCheck.flags(a.result),
            "place": a.result.place.name, "world": a.result["world"], "iOS": a.result.system,
            "time": a.result.time.ISO8601Format(),
            "checks": Dictionary(uniqueKeysWithValues: TrialCheck.allCases.map { ($0.rawValue, passed.contains($0)) }),
        ]
        for key in ["type", "credentialId", "clientDataJSON", "authenticatorData", "signature", "userHandle"] {
            out[key] = a.result[key]
        }
        return (try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]))
            .map { String(decoding: $0, as: UTF8.self) }
    }
}

struct PasskeyTrialScreen: View {
    static let site = URL(string: "https://webauthn.io/")!
    static let extensionID = "eu.illegible.prosperios.safari"

    @StateObject private var trial = PasskeyTrial()
    @StateObject private var signIn = TrialSignIn()
    @Environment(\.scenePhase) private var scenePhase
    @State private var isOn: Bool?
    @State private var showsPage = false

    var body: some View {
        List {
            Section {
                if let isOn { LabeledContent("Safari Extension", value: isOn ? "On" : "Off") }
                if #available(iOS 26.2, *) {
                    Button("Open Extension Settings") {
                        SFSafariSettings.openExtensionsSettings(forIdentifiers: [Self.extensionID]) { _ in }
                    }
                }
            } footer: {
                Text("Turn on Prosper Passkey Trial in \(Self.settingsPath), then allow it on webauthn.io.")
            }
            Section {
                Button("Open in Safari") { if trial.begin(.safari) { UIApplication.shared.open(Self.site) } }
                Button("Open in the In-App Page") { if trial.begin(.inApp) { showsPage = true } }
                Button("Open in the Sign-In Sheet") { if trial.begin(.signIn) { signIn.start(Self.site) } }
                if let error = trial.error { Text(error).foregroundStyle(.red) }
            } footer: {
                Text("Each opens the demo site webauthn.io with a new question, open for 5 minutes. Close other webauthn.io tabs first. Safari has to be the default browser.")
            }
            Section("Results") {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    GridRow { Text(""); Text("Extension"); Text("Page") }.foregroundStyle(.secondary)
                    ForEach(TrialPlace.allCases, id: \.self) { place in
                        GridRow {
                            Text(place.name)
                            Text(trial.outcome(place, "isolated"))
                            Text(trial.outcome(place, "main"))
                        }
                    }
                }
                .font(.footnote)
            }
            if let a = trial.answers.last {
                let passed = trial.checks(a)
                Section("Last Answer: \(a.result.place.name), \(a.result["world"] == "main" ? "Page" : "Extension")") {
                    if let error = a.result.error {
                        LabeledContent(error, value: a.result["errorMessage"])
                    } else {
                        ForEach(TrialCheck.allCases, id: \.self) {
                            LabeledContent($0.rawValue, value: passed.contains($0) ? "Yes" : "No")
                        }
                        if trial.publicKey(a.result["credentialId"]) == nil {
                            Text("No public key for this passkey: tap Make Test Passkey, then sign with that one.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Section {
                Button("Copy Sample") { UIPasteboard.general.string = trial.sample }.disabled(trial.sample == nil)
                Button("Clear", role: .destructive) { trial.clear() }
            }
        }
        .navigationTitle("Passkey Trial")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showsPage, onDismiss: trial.collect) { TrialPage(url: Self.site).ignoresSafeArea() }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            trial.collect()
            if #available(iOS 26.2, *) {
                isOn = try? await SFSafariExtensionManager.stateOfExtension(withIdentifier: Self.extensionID).isEnabled
            }
        }
        // While a sheet is up the app stays active, so look each second.
        .task(id: showsPage || signIn.isUp) {
            while showsPage || signIn.isUp, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                trial.collect()
            }
            trial.collect()
        }
    }

    static var settingsPath: String {
        if #available(iOS 18, *) { "Settings › Apps › Safari › Extensions" } else { "Settings › Safari › Extensions" }
    }
}

private struct TrialPage: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url: url) }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

/// The system's sign-in sheet. The panel's link, prosper://passkey-trial, closes it.
@MainActor
private final class TrialSignIn: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    @Published private(set) var isUp = false
    private var session: ASWebAuthenticationSession?

    func start(_ url: URL) {
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "prosper") { [weak self] _, _ in
            Task { @MainActor in self?.isUp = false }
        }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = false   // Safari's own data, as a real sign-in
        self.session = session
        isUp = session.start()
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? ASPresentationAnchor()
    }
}
#endif
