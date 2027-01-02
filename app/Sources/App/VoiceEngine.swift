#if !targetEnvironment(macCatalyst)
import Foundation

/// #3696: one model file opened with ONNX Runtime on the CPU, through its C API. One call at a time.
final class VoiceGraph: @unchecked Sendable {
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    enum Input {
        case ints([Int64], shape: [Int64])
        case floats([Float], shape: [Int64])
        case bools([Bool], shape: [Int64])
    }

    private static let api: UnsafePointer<OrtApi> = OrtGetApiBase()!.pointee.GetApi(UInt32(ORT_API_VERSION))!
    /// One for the process, never let go.
    private static let environment = Result {
        var env: OpaquePointer?
        try check(api.pointee.CreateEnv(ORT_LOGGING_LEVEL_ERROR, "voice", &env))
        return env
    }

    private var session: OpaquePointer?

    init(_ file: URL, threads: Int32) throws {
        let api = Self.api.pointee
        let env = try Self.environment.get()
        var options: OpaquePointer?
        try Self.check(api.CreateSessionOptions(&options))
        defer { api.ReleaseSessionOptions(options) }
        try Self.check(api.SetIntraOpNumThreads(options, threads))
        do { try Self.check(api.CreateSession(env, file.path, options, &session)) } catch {
            // It names the file with its whole path, twice.
            let folder = file.deletingLastPathComponent().path + "/"
            throw Failure(errorDescription: error.localizedDescription.replacingOccurrences(of: folder, with: ""))
        }
    }

    deinit { if let session { Self.api.pointee.ReleaseSession(session) } }

    /// The outputs' numbers, in `outputs`' order.
    func run(_ inputs: [(name: String, value: Input)], _ outputs: [String]) throws -> [[Float]] {
        let api = Self.api.pointee
        var values: [OpaquePointer?] = []
        var results = [OpaquePointer?](repeating: nil, count: outputs.count)
        defer { (values + results).forEach { if let v = $0 { api.ReleaseValue(v) } } }
        for input in inputs {
            switch input.value {
            case .ints(let v, let shape): values.append(try Self.tensor(v, shape, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64))
            case .floats(let v, let shape): values.append(try Self.tensor(v, shape, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT))
            case .bools(let v, let shape): values.append(try Self.tensor(v, shape, ONNX_TENSOR_ELEMENT_DATA_TYPE_BOOL))
            }
        }
        let names = (inputs.map(\.name) + outputs).map { strdup($0) }
        defer { names.forEach { free($0) } }
        let pointers = names.map { UnsafePointer($0) }
        try Self.check(api.Run(session, nil, Array(pointers[..<inputs.count]), values, inputs.count,
                               Array(pointers[inputs.count...]), outputs.count, &results))
        return try results.map { value in
            var info: OpaquePointer?
            try Self.check(api.GetTensorTypeAndShape(value, &info))
            defer { api.ReleaseTensorTypeAndShapeInfo(info) }
            var count = 0
            try Self.check(api.GetTensorShapeElementCount(info, &count))
            var data: UnsafeMutableRawPointer?
            try Self.check(api.GetTensorMutableData(value, &data))
            guard let data, count > 0 else { return [] }
            return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: count))
        }
    }

    /// A copy of `numbers` in memory of ONNX Runtime's own.
    private static func tensor<T>(_ numbers: [T], _ shape: [Int64], _ type: ONNXTensorElementDataType) throws -> OpaquePointer? {
        precondition(Int(shape.reduce(1, *)) == numbers.count)
        let api = api.pointee
        var allocator: UnsafeMutablePointer<OrtAllocator>?
        try check(api.GetAllocatorWithDefaultOptions(&allocator))
        var value: OpaquePointer?
        try check(api.CreateTensorAsOrtValue(allocator, shape, shape.count, type, &value))
        var data: UnsafeMutableRawPointer?
        try check(api.GetTensorMutableData(value, &data))
        numbers.withUnsafeBytes { if let from = $0.baseAddress { data?.copyMemory(from: from, byteCount: $0.count) } }
        return value
    }

    private static func check(_ status: OpaquePointer?) throws {
        guard let status else { return }
        defer { api.pointee.ReleaseStatus(status) }
        throw Failure(errorDescription: api.pointee.GetErrorMessage(status).map { String(cString: $0) })
    }
}

/// #3696: the Bulgarian voice, bgmtts3-fast: a sentence's sounds (IPA) to 24 kHz audio, as `synth_ipa` in the
/// model's own tts.py does it. text.onnx gives how long each sound lasts, sound.onnx the audio. One call at a time.
final class VoiceEngine: @unchecked Sendable {
    static let rate = 24_000.0
    /// Samples in a frame.
    static let hop = 256
    /// The model's fourth voice.
    static let man2: Int64 = 3
    /// 15 ms.
    static let fade = 360

    private let text: VoiceGraph
    private let sound: VoiceGraph

    init(_ directory: URL, threads: Int32 = 2) throws {
        text = try VoiceGraph(directory.appendingPathComponent(VoiceFiles.text.path), threads: threads)
        sound = try VoiceGraph(directory.appendingPathComponent(VoiceFiles.sound.path), threads: threads)
    }

    /// `speed`: 1 is normal; the author makes up to 1.4 this way.
    func speak(_ ipa: String, speed: Float = 1, noise: (Int) -> [Float] = VoiceEngine.noise) throws -> (durations: [Int], audio: [Float]) {
        let ids = Self.ids(ipa), count = Int64(ids.count)
        let read = try text.run([("tokens", .ints(ids, shape: [1, count])), ("voice", .ints([Self.man2], shape: [1]))],
                                ["h", "style", "dout"])
        let durations = Self.durations(read[2], speed: speed)
        let (index, position) = Self.frames(durations)
        let frames = Int64(index.count), samples = index.count * Self.hop
        var audio = try sound.run([("h", .floats(read[0], shape: [1, count, Int64(read[0].count) / count])),
                                   ("style", .floats(read[1], shape: [1, Int64(read[1].count)])),
                                   ("idx", .ints(index, shape: [frames])),
                                   ("pos", .floats(position, shape: [frames, 4])),
                                   ("noise", .floats(noise(samples), shape: [1, Int64(samples)]))], ["wav"])[0]
        Self.fadeOut(&audio)
        return (durations, audio)
    }

    /// The model's symbols.json, in its order: a symbol's place is its number. Of the two ' the last counts.
    private static let symbols: [Unicode.Scalar: Int64] = {
        let all = "$;:,.!?¡¿—…\"«»“” ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
            + "ɑɐɒæɓʙβɔɕçɗɖðʤəɘɚɛɜɝɞɟʄɡɠɢʛɦɧħɥʜɨɪʝɭɬɫɮʟɱɯɰŋɳɲɴøɵɸθœɶʦɹɺɾɻʀʁɽʂʃʈʧʉʊʋⱱʌɣɤʍχʎʏʑʐʒʔʡʕʢǀǁǂǃ"
            + "ˈˌːˑʼʴʰʱʲʷˠˤ˞↓↑→↗↘'\u{0329}'ᵻ"
        return Dictionary(all.unicodeScalars.enumerated().map { ($1, Int64($0)) }, uniquingKeysWith: { $1 })
    }()

    /// Starts with a 0; a - is a space; what the model doesn't know is left out.
    static func ids(_ ipa: String) -> [Int64] {
        [0] + ipa.unicodeScalars.compactMap { symbols[$0 == "-" ? " " : $0] }
    }

    /// `dout` is a pair for each symbol: its length as log(1 + frames), and whether it sounds at all (> 0).
    static func durations(_ dout: [Float], speed: Float = 1) -> [Int] {
        var all = stride(from: 0, to: dout.count, by: 2).map { i in
            dout[i + 1] > 0 ? max(Int((expm1(min(max(dout[i], 0), 5.5)) / speed).rounded(.toNearestOrEven)), 1) : 0
        }
        if !all.isEmpty { all[0] = max(all[0], 1) }
        return all
    }

    /// #3698: the samples at which a word is over: where the first space or mark after it begins.
    static func wordEnds(_ ipa: String, _ durations: [Int]) -> [Int] {
        let ids = ids(ipa)
        let isGap = { (id: Int64) in id <= 16 }   // the marks and the space come first among the symbols
        var ends: [Int] = [], at = 0
        for (i, n) in durations.enumerated() where i < ids.count {
            if i > 0, isGap(ids[i]), !isGap(ids[i - 1]) { ends.append(at * hop) }
            at += n
        }
        return ends
    }

    /// For each frame, its symbol, and where in it the frame is: four numbers.
    static func frames(_ durations: [Int]) -> (index: [Int64], position: [Float]) {
        var index: [Int64] = [], position: [Float] = []
        for (i, n) in durations.enumerated() {
            for k in 0..<n {
                let at = Float(k) / Float(n)
                index.append(Int64(i))
                position += [at, 1 - at, sin(.pi * at), log1p(Float(n)) / 4]
            }
        }
        return (index, position)
    }

    static func fadeOut(_ audio: inout [Float]) {
        let n = min(fade, audio.count)
        for i in 0..<n { audio[audio.count - 1 - i] *= Float(i) / Float(n) }
    }

    /// Gaussian, the same each time, so a sentence always sounds the same.
    static func noise(_ count: Int) -> [Float] {
        var state: UInt64 = 0
        func uniform() -> Double {   // SplitMix64, in (0, 1]
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Double(((z ^ (z >> 31)) >> 11) + 1) / 9_007_199_254_740_992
        }
        return (0..<count).map { _ in Float((-2 * log(uniform())).squareRoot() * cos(2 * .pi * uniform())) }
    }
}
#endif
