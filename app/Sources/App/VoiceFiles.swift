#if !targetEnvironment(macCatalyst)
import Foundation

/// #3696: the Bulgarian voice's files, fetched at a tap, never bundled: bgmtts3-fast by Mony Dochev, from one pinned
/// revision, each checked against its size and SHA-256 before it takes its name (`SpeechModel.accept`). In
/// Application Support, out of backups.
@MainActor
final class VoiceFiles: ObservableObject {
    static let shared = VoiceFiles()

    enum Phase: Equatable {
        case absent
        case downloading(Double)
        case ready
        case failed(String)
    }

    nonisolated static let revision = "110bc7aeb8f8384626adff835c7534cd0ba4c18b"
    nonisolated static let text = SpeechModel.File(path: "text.q8.onnx", size: 13_961_718,
                                                   sha256: "e1b1597c7e5c7dc8714997986f54ca3e9fa1b2b8c925c320777a8cbbbcd02fc5")
    nonisolated static let sound = SpeechModel.File(path: "sound.q8.onnx", size: 19_477_533,
                                                    sha256: "8d46cbe972de16e656fe47c2040e491312543a26ad1943247d30c669e6361e49")
    /// Which letter of a word is stressed (#3697).
    nonisolated static let stress = SpeechModel.File(path: "stress_small.onnx", size: 18_430_612,
                                                     sha256: "608529df8a9050bb18e2c2ba586b0d5bc7aa095ad91cf0c470b20d3cfef6f5c8")

    let directory: URL
    let files: [SpeechModel.File]
    @Published private(set) var phase: Phase
    private var task: Task<Void, Never>?

    /// `directory` and `files` set by tests only.
    init(directory: URL? = nil, files: [SpeechModel.File] = [text, sound, stress]) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Voices/bgmtts3-fast-\(Self.revision.prefix(7))", isDirectory: true)
        self.files = files
        phase = SpeechModel.isDownloaded(in: self.directory, files: files) ? .ready : .absent
    }

    var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }

    nonisolated static func url(for file: SpeechModel.File) -> URL {
        URL(string: "https://huggingface.co/monydochev/bgmtts3-fast/resolve/\(revision)/\(file.path)")!
    }

    /// Files already checked stay, so the next tap goes on from the first one missing. `done` comes once all are there,
    /// and never after a Cancel (#3699).
    func download(then done: (() -> Void)? = nil) {
        guard task == nil, phase != .ready else { return }
        phase = .downloading(0)
        task = Task {
            do {
                try await fetch()
                if !Task.isCancelled { done?() }
                phase = .ready
            } catch {
                phase = Task.isCancelled ? .absent : .failed(error.localizedDescription)
            }
            task = nil
        }
    }

    private func fetch() async throws {
        var folder = directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        var done: Int64 = 0
        for file in files {
            try Task.checkCancellation()
            if !SpeechModel.isDownloaded(in: directory, files: [file]) {
                let before = done
                try await SpeechModel.fetch(Self.url(for: file), file, to: directory.appendingPathComponent(file.path)) { got in
                    self.phase = .downloading(Double(before + got) / Double(self.totalBytes))
                }
            }
            done += file.size
            phase = .downloading(Double(done) / Double(totalBytes))
        }
    }

    /// #3699: as the disk has it now: the files may have come or gone without us. An error stays until they are there.
    func look() {
        guard task == nil else { return }
        let isThere = SpeechModel.isDownloaded(in: directory, files: files)
        if isThere != (phase == .ready) { phase = isThere ? .ready : .absent }
    }

    func cancelDownload() { task?.cancel() }

    /// Waits for a download to end first: one being checked would put its file back.
    func delete() async {
        while let task {
            task.cancel()
            await task.value
        }
        do {
            if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
            phase = .absent
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }
}
#endif
