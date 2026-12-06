import CryptoKit
import FluidAudio
import Foundation
import os
import UIKit

/// #2413: Parakeet Ultra, the phone's dictation in 25 European languages, Bulgarian among them,
/// told apart on its own, with punctuation and capitals: NVIDIA's Parakeet TDT 0.6B v3 as
/// post-trained by Moondream, in FluidInference's Core ML build, on the Neural Engine through
/// FluidAudio. Downloaded from Settings › Dictation, never bundled.
///
/// The files come from one pinned revision, each checked against its size and SHA-256 before it
/// takes its name; FluidAudio's own download fetches the repository's `main` unchecked, and its
/// loader deletes the folder and fetches again after a failed load, so it's only handed the
/// folder (`AsrModels.loadLocal`). Stored in Application Support, out of backups, in the app's
/// own container: the keyboards don't load it yet.
///
/// The manifest's revision and digests follow Hex's ParakeetUltraModel (github.com/anomalyco/hex,
/// MIT), checked against the Hugging Face repository.
@MainActor
final class ParakeetModel: ObservableObject {
    static let shared = ParakeetModel()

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

    nonisolated static let repository = "FluidInference/parakeet-ultra-coreml"
    nonisolated static let revision = "95eaa59a39d4394f047a4dc5cce480388a60d1b6"

    /// What `AsrModels.loadLocal(version: .ultra)` reads, at `revision`.
    nonisolated static let files: [File] = [
        File(path: "Preprocessor.mlmodelc/analytics/coremldata.bin", size: 243,
             sha256: "c9beeb989c8d66f8be11df59bc6df277ec76cee404f6865b46243835ef562f6d"),
        File(path: "Preprocessor.mlmodelc/coremldata.bin", size: 486,
             sha256: "dbde3f2300842c1fd51ef3ff948a0bcffe65ffd2dca10707f2509f32c1d65b1d"),
        File(path: "Preprocessor.mlmodelc/metadata.json", size: 2841,
             sha256: "2a98699e22d279dd37fa1d238aeb1c6db1df0d6fad687775324157689d8f3acf"),
        File(path: "Preprocessor.mlmodelc/model.mil", size: 28181,
             sha256: "4b8518a956450fec57f06c2a21bdffc26973f7f1fa6842fb38fe917f896b6b93"),
        File(path: "Preprocessor.mlmodelc/weights/weight.bin", size: 491_072,
             sha256: "129b76e3aeafa8afa3ea76d995b964b145fe83700d579f6ff42c4c38fa0968ea"),
        File(path: "Encoder.mlmodelc/analytics/coremldata.bin", size: 243,
             sha256: "d87101d824d6723cf95304da33755c3c60e762663b9ef2b0c4bd0aa166a09a0d"),
        File(path: "Encoder.mlmodelc/coremldata.bin", size: 514,
             sha256: "397a84a4062f563cbc5f56077c674f09a61d85be5090f61d2f1932afb92ac0fe"),
        File(path: "Encoder.mlmodelc/model.mil", size: 1_002_653,
             sha256: "f5d601568a4171d99a314c0fe3f6bc67715da2623732a3fb566e050ea83e5848"),
        File(path: "Encoder.mlmodelc/weights/weight.bin", size: 594_211_328,
             sha256: "315ba01f33cadbf601d43ac7f5c86208b7aa75fdaa34705c9869d5abe3521c9b"),
        File(path: "Decoder.mlmodelc/analytics/coremldata.bin", size: 243,
             sha256: "fe92b6cfaa012abd5248c0bc877832f19807015abffc60d87b8ccc8ccb48b3b5"),
        File(path: "Decoder.mlmodelc/coremldata.bin", size: 560,
             sha256: "3b06e66768f0df7e21795f50e2b29300e33eeb1a2579dc42c695279c2d308497"),
        File(path: "Decoder.mlmodelc/model.mil", size: 13110,
             sha256: "956f600207f88396017ca5c96cfa3acd5bfee60835a5b44b762e033a8fb28955"),
        File(path: "Decoder.mlmodelc/weights/weight.bin", size: 23_604_992,
             sha256: "02a0d219f281b9665bc10c8768649403b2eebbbf4b44c627041d948e0de11bb4"),
        File(path: "JointDecisionv3.mlmodelc/analytics/coremldata.bin", size: 243,
             sha256: "68d38ca646aebafa7a9329e2efda50f5767c49e89fdb5f77f212072bb66f97c4"),
        File(path: "JointDecisionv3.mlmodelc/coremldata.bin", size: 592,
             sha256: "5e3af5a4ce686f6c237cadbd9284e10d333bc0e1546633cd0e430e6194044bc4"),
        File(path: "JointDecisionv3.mlmodelc/model.mil", size: 11777,
             sha256: "791b3c3cf3eb2079c84623fc880f6bba008d1366e5f8b03e9a8ed8bd4d7194a0"),
        File(path: "JointDecisionv3.mlmodelc/weights/weight.bin", size: 12_642_764,
             sha256: "3f310b85b82341c53ec383025ab094a4e462ee1c592e1ad7c6bfe39cff66ca25"),
        File(path: "parakeet_vocab.json", size: 151_122,
             sha256: "7ec60e05f1b24480736ec0eed40900f4626bce1fa9a60fd700ec7e2a59198735"),
    ]

    nonisolated static let totalBytes = files.reduce(0) { $0 + $1.size }

    /// Application Support/SpeechModels/parakeet-ultra-<revision>, out of backups.
    nonisolated static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SpeechModels/parakeet-ultra-\(revision.prefix(7))", isDirectory: true)
    }

    /// Loading takes about this much (the encoder may sit on the Neural Engine at 16 bits).
    static let loadMemory: UInt64 = 1_500 << 20

    /// #2413: how long Done waits for a load still running, and how long the model stays loaded
    /// after the last dictation.
    static let loadWait: TimeInterval = 30
    var idleDelay: Duration = .seconds(180)

    @Published private(set) var phase: Phase
    private var manager: AsrManager?
    private var downloadTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    /// #2413: a dictation records or transcribes: the model stays.
    private var inUse = false
    private(set) var idleRelease: Task<Void, Never>?

    /// `phase` set by tests only.
    init(phase: Phase? = nil) {
        self.phase = phase ?? (Self.isDownloaded() ? .downloaded : .absent)
        // #2413: Prosper must outlive the background (the terminal); the model goes first.
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in if let self, !self.inUse { self.release() } }
        }
    }

    // MARK: Files

    /// Every file at its size; each was checked against its digest before it got its name.
    nonisolated static func isDownloaded(in directory: URL = directory, files: [File] = files) -> Bool {
        files.allSatisfy { size(of: directory.appendingPathComponent($0.path)) == $0.size }
    }

    /// #2425: the manifest's files only, so strays (a cancelled file's `.partial`) don't show in Settings.
    nonisolated static func bytesOnDisk(in directory: URL = directory, files: [File] = files) -> Int64 {
        files.reduce(0) { $0 + (size(of: directory.appendingPathComponent($1.path)) ?? 0) }
    }

    /// #2425: removes every hidden `.*.partial` under `directory`, left by a download that was cut short.
    nonisolated static func removeStrayPartials(in directory: URL = directory) {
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
        // Chunk by chunk, each drained: the encoder is 594 MB.
        while try autoreleasepool(invoking: {
            guard let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func url(for file: File) -> URL {
        URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(file.path)")!
    }

    nonisolated private static func size(of url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    // MARK: Settings › Dictation

    var sizeOnDisk: Int64 { Self.bytesOnDisk() }

    /// #2413: at a dictation's start (before choosing its engine, so a failed load tries again
    /// once per dictation) and once after a download, for the first load's compile. Loaded in the
    /// background; a load that ends with no dictation running is let go at once.
    func load() {
        guard manager == nil, loadTask == nil, downloadTask == nil else { return }
        guard Self.isDownloaded() else { phase = .absent; return }
        let free = UInt64(max(0, os_proc_available_memory()))   // 0: iOS sets no limit (the simulator)
        guard free == 0 || free >= Self.loadMemory else { phase = .failed(ModelError.shortOfMemory.localizedDescription); return }
        phase = .loading
        let directory = Self.directory
        loadTask = Task {
            do {
                let models = try await Task.detached(priority: .userInitiated) {
                    try AsrModels.loadLocal(from: directory, version: .ultra)
                }.value
                let manager = AsrManager(config: .default)
                try await manager.loadModels(models)
                guard !Task.isCancelled else { return await manager.cleanup() }   // released meanwhile
                self.manager = manager
                phase = .ready
                loadTask = nil
                if !inUse { release() }
            } catch {
                guard !Task.isCancelled else { return }
                phase = .failed(error.localizedDescription)
                loadTask = nil
            }
        }
    }

    /// #2413: a dictation starts: the idle release off, the model loading if it isn't.
    func dictationStarted() {
        inUse = true
        idleRelease?.cancel()
        idleRelease = nil
        switch phase {
        case .downloaded, .failed: load()
        default: break
        }
    }

    /// #2413: the dictation is over (typed, dropped or failed): let the model go after `idleDelay`.
    func dictationEnded() {
        guard inUse else { return }
        inUse = false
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
        loadTask?.cancel()
        loadTask = nil
        if let manager { Task { await manager.cleanup() } }
        manager = nil
        if phase == .loading || phase == .ready { phase = .downloaded }
    }

    /// Over Wi-Fi or cellular. Files already checked stay, so a cancelled download goes on from
    /// the next file.
    /// shortcut: a cancelled file starts over; resume with a Range request if that bites.
    func download() {
        guard downloadTask == nil else { return }
        phase = .downloading(Double(Self.bytesOnDisk()) / Double(Self.totalBytes))
        downloadTask = Task {
            do {
                let directory = Self.directory
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                Self.removeStrayPartials(in: directory)   // #2425
                var excluded = URLResourceValues()
                excluded.isExcludedFromBackup = true
                var folder = directory
                try folder.setResourceValues(excluded)
                var done: Int64 = 0
                for file in Self.files {
                    try Task.checkCancellation()
                    let destination = directory.appendingPathComponent(file.path)
                    if Self.size(of: destination) != file.size {
                        let before = done
                        try await Self.fetch(file, to: destination) { got in
                            self.phase = .downloading(Double(before + got) / Double(Self.totalBytes))
                        }
                    }
                    done += file.size
                    phase = .downloading(Double(done) / Double(Self.totalBytes))
                }
                downloadTask = nil
                load()   // #2413: the first load's compile, while Settings shows; let go after
            } catch {
                downloadTask = nil
                phase = Task.isCancelled ? .absent : .failed(error.localizedDescription)
            }
        }
    }

    func cancelDownload() { downloadTask?.cancel() }

    /// The files gone; dictation is Apple's again.
    func delete() {
        downloadTask?.cancel()
        downloadTask = nil
        release()
        try? FileManager.default.removeItem(at: Self.directory)
        phase = .absent
    }

    /// A whole recording, 16 kHz mono, to text; "" when nothing was said. #2413: waits up to
    /// `loadWait` for a load still running; past it, or once it failed, `notReady`. #2441: held to
    /// `language`'s script (FluidAudio's token filter), any of its 25 with `.auto`.
    func transcribe(_ samples: [Float], language: Dictation.Language = .auto) async throws -> String {
        let manager = await Self.wait(within: Self.loadWait, while: { self.loadTask != nil }) { self.manager }
        guard let manager else { throw ModelError.notReady }
        // Under a second: Parakeet wants one, and it's no dictation.
        guard samples.count >= 16_000 else { return "" }
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        return try await manager.transcribe(samples, decoderState: &state, language: Self.fluid(language)).text
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// #2441: FluidAudio's script filter for the pick; none for Automatic.
    nonisolated static func fluid(_ language: Dictation.Language) -> Language? {
        switch language {
        case .auto: nil
        case .bg: .bulgarian
        case .en: .english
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
    private static func fetch(_ file: File, to destination: URL, progress: @escaping @MainActor (Int64) -> Void) async throws {
        let watch = TaskWatch()
        let poll = Task { @MainActor in
            while !Task.isCancelled {
                progress(watch.received)
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        defer { poll.cancel() }
        let (location, response) = try await URLSession.shared.download(from: url(for: file), delegate: watch)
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

/// The download's task, for its byte count.
private final class TaskWatch: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    var received: Int64 { lock.withLock { task?.countOfBytesReceived ?? 0 } }
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) { lock.withLock { self.task = task } }
}
