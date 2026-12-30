import CryptoKit
import FluidAudio
import Foundation
import os
import UIKit

/// #2413: an on-device speech model for dictation, downloaded from Settings › Dictation, never
/// bundled, on the Neural Engine through FluidAudio. Two, each downloaded and deleted on its own
/// (#2443), only one loaded at a time:
/// - Parakeet Ultra: NVIDIA's Parakeet TDT 0.6B v3 as post-trained by Moondream, in 25 European
///   languages, Bulgarian among them, told apart on its own; #2441's language holds it to a script.
/// - Nemotron (#2443): NVIDIA's Nemotron Unified ASR 0.6B, the same 25, told which by a language
///   prompt (#2441's pick, or its own detection with Automatic). The fp16 encoder: the int8 one
///   fails to load on A16 (FluidAudio issue #828).
///
/// The files come from one pinned revision, each checked against its size and SHA-256 before it
/// takes its name; FluidAudio's own download fetches the repository's `main` unchecked, and its
/// loader deletes the folder and fetches again after a failed load, so it's only handed the
/// folder. Stored in Application Support, out of backups, in the app's own container: the
/// keyboards don't load it yet.
///
/// Parakeet's revision and digests follow Hex's ParakeetUltraModel (github.com/anomalyco/hex,
/// MIT), checked against the Hugging Face repository; Nemotron's are the repository's own (its
/// API's LFS digests, the small files hashed here).
@MainActor
final class SpeechModel: ObservableObject {
    static let parakeet = SpeechModel(.parakeet)
    static let nemotron = SpeechModel(.nemotron)
    static let all = [parakeet, nemotron]

    enum Kind: String, CaseIterable {
        case parakeet, nemotron

        var name: String { rawValue.capitalized }
    }

    enum Phase: Equatable {
        /// Not downloaded: dictation is Apple's, in English.
        case absent
        case downloading(Double)
        /// On the phone, not loaded: a dictation loads it (#2413, it's 1.2–1.5 GB in memory).
        case downloaded
        /// Downloaded, loading for the Neural Engine (its first load compiles, 12–17 s).
        case loading
        case ready
        /// The download, or the last load, failed: dictation is Apple's till the next one tries.
        case failed(String)
    }

    struct File: Equatable {
        let path: String
        let size: Int64
        let sha256: String
    }

    /// What one model downloads, from where, and what loading it takes.
    struct Spec {
        let kind: Kind
        /// Settings' words for it.
        let title: String
        let repository: String
        let revision: String
        /// The files' folder in the repository ("" or "coreml/"); on the phone they sit at the top.
        let folder: String
        let files: [File]
        /// Loading takes about this much.
        let loadMemory: UInt64

        var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }

        /// Application Support/SpeechModels/<name>-<revision>, out of backups.
        var directory: URL {
            let name = kind == .parakeet ? "parakeet-ultra" : "nemotron-unified"
            return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("SpeechModels/\(name)-\(revision.prefix(7))", isDirectory: true)
        }

        func url(for file: File) -> URL {
            URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(folder)\(file.path)")!
        }

        static func of(_ kind: Kind) -> Spec { kind == .parakeet ? parakeet : nemotron }
    }

    enum ModelError: LocalizedError, Equatable {
        case badStatus(Int)
        case corrupt(String)
        case notReady
        case shortOfMemory

        var errorDescription: String? {
            switch self {
            case .badStatus(let code): "The server answered \(code)."
            case .corrupt(let path): "\(path) didn't match its checksum."
            case .notReady: "The speech model isn't loaded."
            case .shortOfMemory: "Not enough free memory to load it."
            }
        }
    }

    /// #2413: how long Done waits for a load still running, and how long the model stays loaded
    /// after the last dictation.
    static let loadWait: TimeInterval = 30
    var idleDelay: Duration = .seconds(180)
    /// #3315: how long a load waits for the model let go, or the load cancelled, before it, and
    /// then for iOS to count that memory as free.
    var leaveWait: TimeInterval = 30
    var settleWait: TimeInterval = 5
    /// #3315: the models and cancelled loads not gone yet, of any model.
    private(set) static var leaving = 0
    /// #3315: tests put their own in: the free memory (0: iOS sets no limit, the simulator), the
    /// load and the letting go.
    var freeMemory: () -> UInt64 = { UInt64(max(0, os_proc_available_memory())) }
    var read: (Spec, NemotronUnifiedLanguage) async throws -> Loaded = SpeechModel.read
    var cleanup: (Loaded) async -> Void = SpeechModel.cleanup

    /// #2443: the user's pick in Settings › Dictation, in this app's defaults.
    nonisolated static let choiceKey = "dictation.speechModel"

    let spec: Spec
    @Published private(set) var phase: Phase
    private var manager: Loaded?
    private var downloadTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    /// #3315: the last dictation's, or load's: what the strip says is loading.
    private(set) var language = Dictation.Language.auto
    /// #2443: the language prompt Nemotron is loaded (or loading) with; nil for Parakeet.
    private var prompt: NemotronUnifiedLanguage?
    /// #2413: a dictation records or transcribes: the model stays.
    private(set) var inUse = false
    private(set) var idleRelease: Task<Void, Never>?
    /// #3329: a voice card is open: no idle release (`keep`).
    private(set) var kept = false

    enum Loaded {
        case parakeet(AsrManager)
        case nemotron(UnifiedAsrManager)
    }

    /// `phase` and `spec` set by tests only.
    init(_ kind: Kind, phase: Phase? = nil, spec: Spec? = nil) {
        let spec = spec ?? Spec.of(kind)
        self.spec = spec
        self.phase = phase ?? (Self.isDownloaded(in: spec.directory, files: spec.files) ? .downloaded : .absent)
        // #2413: Prosper must outlive the background (the terminal); the model goes first.
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in if let self, !self.inUse { self.release() } }
        }
    }

    // MARK: Which one

    /// #2443: the model a dictation uses: the chosen one when it's on the phone, else the other
    /// one on the phone, else none (Apple's).
    nonisolated static func pick(_ chosen: Kind?, onPhone: Set<Kind>) -> Kind? {
        if let chosen, onPhone.contains(chosen) { return chosen }
        return Kind.allCases.first(where: onPhone.contains)
    }

    /// Downloaded, so a dictation may use it (a failed load tries again; a failed download doesn't).
    var isOnPhone: Bool {
        switch phase {
        case .downloaded, .loading, .ready: true
        case .absent, .downloading: false
        case .failed: Self.isDownloaded(in: spec.directory, files: spec.files)
        }
    }

    /// #2443: the model for the next dictation, by `pick`; with none on the phone, the chosen one
    /// (its phase says Apple's).
    static func current(chosen: Kind? = UserDefaults.standard.string(forKey: choiceKey).flatMap(Kind.init(rawValue:)),
                        among models: [SpeechModel] = all) -> SpeechModel {
        let kind = pick(chosen, onPhone: Set(models.filter(\.isOnPhone).map(\.spec.kind)))
        return models.first { $0.spec.kind == (kind ?? chosen ?? .parakeet) } ?? models[0]
    }

    /// #2443: only one big model in memory: the others let go (those not in a dictation) before
    /// `model` loads.
    static func releaseOthers(than model: SpeechModel, in models: [SpeechModel] = all) {
        for other in models where other !== model && !other.inUse { other.release() }
    }

    // MARK: Files

    /// Every file at its size; each was checked against its digest before it got its name.
    nonisolated static func isDownloaded(in directory: URL, files: [File]) -> Bool {
        files.allSatisfy { size(of: directory.appendingPathComponent($0.path)) == $0.size }
    }

    /// #2425: the manifest's files only, so strays (a cancelled file's `.partial`) don't show in Settings.
    nonisolated static func bytesOnDisk(in directory: URL, files: [File]) -> Int64 {
        files.reduce(0) { $0 + (size(of: directory.appendingPathComponent($1.path)) ?? 0) }
    }

    /// #2425: removes every hidden `.*.partial` under `directory`, left by a download that was cut short.
    nonisolated static func removeStrayPartials(in directory: URL) {
        let fm = FileManager.default
        guard let walk = fm.enumerator(at: directory, includingPropertiesForKeys: nil) else { return }
        for case let url as URL in walk where url.lastPathComponent.hasPrefix(".") && url.pathExtension == "partial" {
            try? fm.removeItem(at: url)
        }
    }

    /// `downloaded`, fetched for `file`, becomes `destination` only at its size and digest; else it
    /// goes and the download fails.
    nonisolated static func accept(_ downloaded: URL, as file: File, at destination: URL) throws {
        let fm = FileManager.default
        guard size(of: downloaded) == file.size, try sha256(of: downloaded) == file.sha256 else {
            try? fm.removeItem(at: downloaded)
            throw ModelError.corrupt(file.path)
        }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: downloaded, to: destination)
    }

    nonisolated static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        // Chunk by chunk, each drained: an encoder is 0.6–1.2 GB.
        while try autoreleasepool(invoking: {
            guard let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func size(of url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    var isDownloaded: Bool { Self.isDownloaded(in: spec.directory, files: spec.files) }

    // MARK: Settings › Dictation

    var sizeOnDisk: Int64 { Self.bytesOnDisk(in: spec.directory, files: spec.files) }

    /// #2413: at a dictation's start (before choosing its engine, so a failed load tries again
    /// once per dictation) and once after a download, for the first load's compile. Loaded in the
    /// background; a load that ends with no dictation running is let go at once. #2443: the other
    /// model goes first; Nemotron loads with `language`'s prompt. #3315: what was let go before
    /// it is out of memory first, one load at a time; `.loading` meanwhile, so the mic starts at once.
    func load(language: Dictation.Language = .auto) {
        guard manager == nil, loadTask == nil, downloadTask == nil else { return }
        guard isDownloaded else { phase = .absent; return }
        Self.releaseOthers(than: self)
        self.language = language
        phase = .loading
        let prompt = Self.prompt(language)
        self.prompt = spec.kind == .nemotron ? prompt : nil
        let dictating = inUse
        loadTask = Task {
            do {
                guard await Self.wait(within: leaveWait, while: { !Task.isCancelled }, { Self.leaving == 0 ? true : nil }) != nil else {
                    throw ModelError.notReady
                }
                guard await Self.wait(within: settleWait, while: { !Task.isCancelled }, { self.hasRoom ? true : nil }) != nil else {
                    throw ModelError.shortOfMemory
                }
                guard !Task.isCancelled else { return }
                if dictating, !inUse, !kept {   // ✕ while it waited: nobody wants it
                    loadTask = nil
                    return release()
                }
                let loaded = try await read(spec, prompt)
                guard !Task.isCancelled else { return await cleanup(loaded) }   // released meanwhile
                self.manager = loaded
                phase = .ready
                loadTask = nil
                if !inUse, !kept { release() }
            } catch {
                guard !Task.isCancelled else { return }
                phase = .failed(error.localizedDescription)
                loadTask = nil
            }
        }
    }

    private var hasRoom: Bool {
        let free = freeMemory()
        return free == 0 || free >= spec.loadMemory
    }

    private static func read(_ spec: Spec, prompt: NemotronUnifiedLanguage) async throws -> Loaded {
        let directory = spec.directory
        switch spec.kind {
        case .parakeet:
            let models = try await Task.detached(priority: .userInitiated) {
                try AsrModels.loadLocal(from: directory, version: .ultra)
            }.value
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            return .parakeet(manager)
        case .nemotron:
            let manager = UnifiedAsrManager(config: UnifiedConfig(family: .nemotronMultilingual(prompt)),
                                            encoderPrecision: .fp16)
            try await manager.loadModels(from: directory)
            return .nemotron(manager)
        }
    }

    /// #2413: a dictation starts: the idle release off, the model loading if it isn't. #2443:
    /// Nemotron loaded with another language's prompt loads again with this one's.
    func dictationStarted(language: Dictation.Language = .auto) {
        inUse = true
        self.language = language
        idleRelease?.cancel()
        idleRelease = nil
        if let prompt, prompt != Self.prompt(language) { release() }
        switch phase {
        case .downloaded, .failed: load(language: language)
        default: break
        }
    }

    /// #2413: the dictation is over (typed, dropped or failed): let the model go after `idleDelay`.
    func dictationEnded() {
        guard inUse else { return }
        inUse = false
        if !kept { releaseLater() }
    }

    /// #3329: held while a voice card is open, so its next message loads nothing; let go, the
    /// `idleDelay` starts. It loads nothing itself, and a memory warning with no dictation still
    /// takes the model.
    func keep(_ on: Bool) {
        guard on != kept else { return }
        kept = on
        if on {
            idleRelease?.cancel()
            idleRelease = nil
        } else if !inUse {
            releaseLater()
        }
    }

    private func releaseLater() {
        idleRelease?.cancel()
        let delay = idleDelay
        idleRelease = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            release()
        }
    }

    /// #2413: the model out of memory, still on the phone.
    func release() {
        idleRelease?.cancel()
        idleRelease = nil
        // #3315: the next load waits for both.
        if let loadTask {
            loadTask.cancel()
            Self.leaving += 1
            Task { await loadTask.value; Self.leaving -= 1 }
        }
        loadTask = nil
        prompt = nil
        if let manager {
            Self.leaving += 1
            Task { await cleanup(manager); Self.leaving -= 1 }
        }
        manager = nil
        if phase == .loading || phase == .ready { phase = .downloaded }
    }

    private static func cleanup(_ loaded: Loaded) async {
        switch loaded {
        case .parakeet(let manager): await manager.cleanup()
        case .nemotron(let manager): await manager.cleanup()
        }
    }

    /// Over Wi-Fi or cellular. Files already checked stay, so a cancelled download goes on from
    /// the next file.
    /// shortcut: a cancelled file starts over; resume with a Range request if that bites.
    func download() {
        guard downloadTask == nil else { return }
        let spec = spec
        phase = .downloading(Double(sizeOnDisk) / Double(spec.totalBytes))
        downloadTask = Task {
            do {
                let directory = spec.directory
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                Self.removeStrayPartials(in: directory)   // #2425
                var excluded = URLResourceValues()
                excluded.isExcludedFromBackup = true
                var folder = directory
                try folder.setResourceValues(excluded)
                var done: Int64 = 0
                for file in spec.files {
                    try Task.checkCancellation()
                    let destination = directory.appendingPathComponent(file.path)
                    if Self.size(of: destination) != file.size {
                        let before = done
                        try await Self.fetch(spec.url(for: file), file, to: destination) { got in
                            self.phase = .downloading(Double(before + got) / Double(spec.totalBytes))
                        }
                    }
                    done += file.size
                    phase = .downloading(Double(done) / Double(spec.totalBytes))
                }
                downloadTask = nil
                phase = .downloaded
                // #2413: the first load's compile, while Settings shows; let go after. #2443: not
                // while the other model serves a dictation.
                if !Self.all.contains(where: { $0 !== self && $0.inUse }) { load() }
            } catch {
                downloadTask = nil
                phase = Task.isCancelled ? .absent : .failed(error.localizedDescription)
            }
        }
    }

    func cancelDownload() { downloadTask?.cancel() }

    /// The files gone; dictation is Apple's again, or the other model's.
    func delete() {
        downloadTask?.cancel()
        downloadTask = nil
        release()
        try? FileManager.default.removeItem(at: spec.directory)
        phase = .absent
    }

    /// A whole recording, 16 kHz mono, to text; "" when nothing was said. #2413: waits up to
    /// `loadWait` for a load still running; past it, or once it failed, `notReady` (#3315: or
    /// `shortOfMemory`, when that was why). #2441:
    /// Parakeet is held to `language`'s script (FluidAudio's token filter), any of its 25 with
    /// `.auto`; Nemotron keeps the prompt it loaded with (#2443, the language at the dictation's start).
    func transcribe(_ samples: [Float], language: Dictation.Language = .auto) async throws -> String {
        // #3315: a load that failed while it recorded tries once more: the recording is here.
        if manager == nil, loadTask == nil, inUse { load(language: language) }
        let manager = await Self.wait(within: Self.loadWait, while: { self.loadTask != nil }) { self.manager }
        guard let manager else {
            throw phase == .failed(ModelError.shortOfMemory.localizedDescription) ? ModelError.shortOfMemory : .notReady
        }
        // Under a second: Parakeet wants one, and it's no dictation.
        guard samples.count >= 16_000 else { return "" }
        let text: String
        switch manager {
        case .parakeet(let manager):
            var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
            text = try await manager.transcribe(samples, decoderState: &state, language: Self.fluid(language)).text
        case .nemotron(let manager):
            text = try await manager.transcribe(samples)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// #2441: FluidAudio's script filter for the pick; none for Automatic.
    nonisolated static func fluid(_ language: Dictation.Language) -> Language? {
        switch language {
        case .auto: nil
        case .bg: .bulgarian
        case .en: .english
        }
    }

    /// #2443: Nemotron's language prompt for the pick; its own detection for Automatic.
    nonisolated static func prompt(_ language: Dictation.Language) -> NemotronUnifiedLanguage {
        switch language {
        case .auto: .auto
        case .bg: .bg
        case .en: .en
        }
    }

    /// #2413: `value` once it has one, polled while `pending`, for `limit` seconds at most.
    static func wait<T>(within limit: TimeInterval, while pending: () -> Bool, _ value: () -> T?) async -> T? {
        let deadline = Date().addingTimeInterval(limit)
        while value() == nil, pending(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return value()
    }

    /// One file into a temporary file beside it, its progress polled, then `accept`ed.
    private static func fetch(_ url: URL, _ file: File, to destination: URL, progress: @escaping @MainActor (Int64) -> Void) async throws {
        let watch = TaskWatch()
        let poll = Task { @MainActor in
            while !Task.isCancelled {
                progress(watch.received)
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        defer { poll.cancel() }
        let (location, response) = try await URLSession.shared.download(from: url, delegate: watch)
        let temp = destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).partial")
        try FileManager.default.createDirectory(at: temp.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: temp)
        // #2425: whatever ends this (cancel, bad status, a failed accept or move), no `.partial` stays.
        // After a good `accept` it's already moved, so this is a no-op.
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.moveItem(at: location, to: temp)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw ModelError.badStatus(status)
        }
        try await Task.detached(priority: .utility) { try accept(temp, as: file, at: destination) }.value
    }
}

extension SpeechModel.Spec {
    /// What `AsrModels.loadLocal(version: .ultra)` reads.
    static let parakeet = SpeechModel.Spec(
        kind: .parakeet, title: "Parakeet (25 languages, ~630 MB)",
        repository: "FluidInference/parakeet-ultra-coreml",
        revision: "95eaa59a39d4394f047a4dc5cce480388a60d1b6",
        folder: "",
        files: [
            .init(path: "Preprocessor.mlmodelc/analytics/coremldata.bin", size: 243,
                  sha256: "c9beeb989c8d66f8be11df59bc6df277ec76cee404f6865b46243835ef562f6d"),
            .init(path: "Preprocessor.mlmodelc/coremldata.bin", size: 486,
                  sha256: "dbde3f2300842c1fd51ef3ff948a0bcffe65ffd2dca10707f2509f32c1d65b1d"),
            .init(path: "Preprocessor.mlmodelc/metadata.json", size: 2841,
                  sha256: "2a98699e22d279dd37fa1d238aeb1c6db1df0d6fad687775324157689d8f3acf"),
            .init(path: "Preprocessor.mlmodelc/model.mil", size: 28181,
                  sha256: "4b8518a956450fec57f06c2a21bdffc26973f7f1fa6842fb38fe917f896b6b93"),
            .init(path: "Preprocessor.mlmodelc/weights/weight.bin", size: 491_072,
                  sha256: "129b76e3aeafa8afa3ea76d995b964b145fe83700d579f6ff42c4c38fa0968ea"),
            .init(path: "Encoder.mlmodelc/analytics/coremldata.bin", size: 243,
                  sha256: "d87101d824d6723cf95304da33755c3c60e762663b9ef2b0c4bd0aa166a09a0d"),
            .init(path: "Encoder.mlmodelc/coremldata.bin", size: 514,
                  sha256: "397a84a4062f563cbc5f56077c674f09a61d85be5090f61d2f1932afb92ac0fe"),
            .init(path: "Encoder.mlmodelc/model.mil", size: 1_002_653,
                  sha256: "f5d601568a4171d99a314c0fe3f6bc67715da2623732a3fb566e050ea83e5848"),
            .init(path: "Encoder.mlmodelc/weights/weight.bin", size: 594_211_328,
                  sha256: "315ba01f33cadbf601d43ac7f5c86208b7aa75fdaa34705c9869d5abe3521c9b"),
            .init(path: "Decoder.mlmodelc/analytics/coremldata.bin", size: 243,
                  sha256: "fe92b6cfaa012abd5248c0bc877832f19807015abffc60d87b8ccc8ccb48b3b5"),
            .init(path: "Decoder.mlmodelc/coremldata.bin", size: 560,
                  sha256: "3b06e66768f0df7e21795f50e2b29300e33eeb1a2579dc42c695279c2d308497"),
            .init(path: "Decoder.mlmodelc/model.mil", size: 13110,
                  sha256: "956f600207f88396017ca5c96cfa3acd5bfee60835a5b44b762e033a8fb28955"),
            .init(path: "Decoder.mlmodelc/weights/weight.bin", size: 23_604_992,
                  sha256: "02a0d219f281b9665bc10c8768649403b2eebbbf4b44c627041d948e0de11bb4"),
            .init(path: "JointDecisionv3.mlmodelc/analytics/coremldata.bin", size: 243,
                  sha256: "68d38ca646aebafa7a9329e2efda50f5767c49e89fdb5f77f212072bb66f97c4"),
            .init(path: "JointDecisionv3.mlmodelc/coremldata.bin", size: 592,
                  sha256: "5e3af5a4ce686f6c237cadbd9284e10d333bc0e1546633cd0e430e6194044bc4"),
            .init(path: "JointDecisionv3.mlmodelc/model.mil", size: 11777,
                  sha256: "791b3c3cf3eb2079c84623fc880f6bba008d1366e5f8b03e9a8ed8bd4d7194a0"),
            .init(path: "JointDecisionv3.mlmodelc/weights/weight.bin", size: 12_642_764,
                  sha256: "3f310b85b82341c53ec383025ab094a4e462ee1c592e1ad7c6bfe39cff66ca25"),
            .init(path: "parakeet_vocab.json", size: 151_122,
                  sha256: "7ec60e05f1b24480736ec0eed40900f4626bce1fa9a60fd700ec7e2a59198735"),
        ],
        loadMemory: 1_500 << 20)   // the encoder may sit on the Neural Engine at 16 bits

    /// #2443: what `UnifiedAsrManager.loadModels(from:)` reads with the fp16 offline encoder: none
    /// of the repository's int8, streaming or .mlpackage copies (16.8 GB in all).
    static let nemotron = SpeechModel.Spec(
        kind: .nemotron, title: "Nemotron (25 languages, ~1.2 GB)",
        repository: "FluidInference/nemotron-labs-unified-asr-0.6b-coreml",
        revision: "bd13ddde81d3134719c520845346b3252daf3175",
        folder: "coreml/",
        files: [
            .init(path: "nemotron_unified_encoder.mlmodelc/analytics/coremldata.bin", size: 243,
                  sha256: "7b0aa759a1d681e34db4939bdf930b847ee4d5d59fa923c2a4e3509dfc5dde2f"),
            .init(path: "nemotron_unified_encoder.mlmodelc/coremldata.bin", size: 538,
                  sha256: "58c14deacfdd9b6ca6049450c06b6c2f47a0ff1c1627434839e8c41ab837488f"),
            .init(path: "nemotron_unified_encoder.mlmodelc/metadata.json", size: 3293,
                  sha256: "26e769ef6beea9272ebc2abad4ca81b35d71287556abdc6904891dcfb35a92a1"),
            .init(path: "nemotron_unified_encoder.mlmodelc/model.mil", size: 976_715,
                  sha256: "54152e98e4fb33240243b9aa38eeae46b13052cab20c3a21ff8ef401b16c3cd0"),
            .init(path: "nemotron_unified_encoder.mlmodelc/weights/weight.bin", size: 1_195_652_736,
                  sha256: "c8a477dd6a8e817c66740c5c5b9230be8680e321ddd120239f6ccf965bab31a5"),
            .init(path: "nemotron_unified_decoder.mlmodelc/analytics/coremldata.bin", size: 243,
                  sha256: "93b62b4a28bf99a52f496dff2b25022d907ded1918936490ed83f0493edbd01b"),
            .init(path: "nemotron_unified_decoder.mlmodelc/coremldata.bin", size: 564,
                  sha256: "9f5ae02afe1022a82c0cddbf3a48ceca947e9e34c33b28b3ce216dbe0b8297ad"),
            .init(path: "nemotron_unified_decoder.mlmodelc/metadata.json", size: 3445,
                  sha256: "70664a31626b36eda11becaa4b3b378efb7d368405b3eedb075cc4b5fa46f11e"),
            .init(path: "nemotron_unified_decoder.mlmodelc/model.mil", size: 13106,
                  sha256: "9c89bbd4cc33f55e3a04526e8f17e1dd6952fe2720c65bd61692dd4dec8a0349"),
            .init(path: "nemotron_unified_decoder.mlmodelc/weights/weight.bin", size: 18_360_832,
                  sha256: "ba1e400896aa4ba2e6fa989322401c38948a0c82cbc94d54bc7d2324d4a1acab"),
            .init(path: "nemotron_unified_joint_decision_single_step.mlmodelc/analytics/coremldata.bin", size: 243,
                  sha256: "07dc3bb72c56aa7aa0e43173a4f89bf8474f28b110395a4123b266ace6526794"),
            .init(path: "nemotron_unified_joint_decision_single_step.mlmodelc/coremldata.bin", size: 560,
                  sha256: "8148c3f4980957565f5bbe05cff27f20c38f9e79b23c3bac19c0c218901c92ec"),
            .init(path: "nemotron_unified_joint_decision_single_step.mlmodelc/metadata.json", size: 3262,
                  sha256: "7cfe900ed38b8e564809b0972801741af1e93a267d491cf8a6b0e246b28c38c2"),
            .init(path: "nemotron_unified_joint_decision_single_step.mlmodelc/model.mil", size: 9613,
                  sha256: "6885efe2bffe960ac1220d89d6dca61e4eb5c09e454fcc8250d8cace3ab13fa5"),
            .init(path: "nemotron_unified_joint_decision_single_step.mlmodelc/weights/weight.bin", size: 7_384_000,
                  sha256: "2b69d8d77dbd0b57f949a2ca705ff49c179a65c241241a98bb16fa5a4e6e6acc"),
            .init(path: "vocab.json", size: 67489,
                  sha256: "09ae4e49089dd601216ec052dd8bbd474a3709db6e332478ce6a54e47da2ad22"),
        ],
        // shortcut: Parakeet's 1.5 GB scaled up for the larger encoder, unmeasured; measure on a phone.
        loadMemory: 2_000 << 20)
}

/// The download's task, for its byte count.
private final class TaskWatch: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    var received: Int64 { lock.withLock { task?.countOfBytesReceived ?? 0 } }
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) { lock.withLock { self.task = task } }
}
