import Foundation
import JavaScriptCore

/// #3697: the text step of the Bulgarian voice (bgmtts3-fast by Mony Dochev): a whole answer, as `VoiceText` gives it, to its
/// sentences with the sounds the voice's model takes. The author publishes his rules as JavaScript, so they run here as they
/// are, and ours stand beside them (Resources/BulgarianSounds/answer.js). An actor: nothing of it runs on the main thread,
/// and the lists are read at the first answer. No text of an answer may go to a log from here, so no error carries any.
actor BulgarianSounds {
    struct Sentence: Equatable {
        /// With a mark after every stressed vowel; its last sign tells how long the pause after it is.
        let text: String
        /// IPA.
        let sounds: String
    }

    /// One sentence for the stress model (stress_small.onnx), by the names of its inputs.
    struct Question: Equatable {
        /// [1, T]; `att` is 1 everywhere.
        let ids: [Int64], tokWord: [Int64]
        /// [words, letters]
        let chars: [Int64]
        /// [words, vowels]
        let vpos: [Int64], vmask: [Bool]
        /// [words]
        let cap: [Float]
        let words: Int, letters: Int, vowels: Int
    }

    /// The model's `logits`, [words, vowels]: for each word, one number per vowel. Sendable, so a closure written in main-actor
    /// code does not take the model to the main thread.
    typealias Model = @Sendable (Question) async throws -> [Float]

    enum Failure: Error { case resource(String), script, logits }

    private let model: Model
    private var answer: JSValue?

    init(model: @escaping Model) { self.model = model }

    func sentences(_ text: String) async throws -> [Sentence] {
        let js = try loaded()
        let asked = try call(js, "prepare", [text])
        guard let feats = asked.forProperty("feats")?.toArray(), let state = asked.forProperty("state") else { throw Failure.script }
        var best: [Any] = []
        for feat in feats {
            guard let feat = feat as? [String: Any] else { best.append(NSNull()); continue }
            let q = try Question(feat)
            best.append(try Self.best(try await model(q), q))
        }
        guard let said = try call(js, "finish", [state, best]).toArray() as? [[String: String]] else { throw Failure.script }
        return try said.map {
            guard let text = $0["text"], let sounds = $0["sounds"] else { throw Failure.script }
            return Sentence(text: text, sounds: sounds)
        }
    }

    /// The vowel with the highest number, for each word.
    static func best(_ logits: [Float], _ q: Question) throws -> [Int] {
        guard logits.count == q.words * q.vowels, logits.allSatisfy(\.isFinite) else { throw Failure.logits }
        return (0..<q.words).map { w in
            let row = logits[(w * q.vowels)..<((w + 1) * q.vowels)]
            return row.firstIndex(of: row.max()!)! - row.startIndex
        }
    }

    private func call(_ object: JSValue, _ name: String, _ arguments: [Any]) throws -> JSValue {
        let value = object.invokeMethod(name, withArguments: arguments)
        // The exception's own words may hold the answer's.
        guard object.context.exception == nil, let value, !value.isUndefined else {
            object.context.exception = nil
            throw Failure.script
        }
        return value
    }

    // MARK: The scripts and the lists

    private func loaded() throws -> JSValue {
        if let answer { return answer }
        guard let context = JSContext() else { throw Failure.script }
        // JSContext has no modules: each file becomes a function, and an import reads what an earlier one returned.
        context.evaluateScript("const modules = {};")
        for name in ["g2p_bg", "normalize", "text", "lexicon", "stress", "answer"] {
            let source = String(decoding: try Self.resource(name, "js"), as: UTF8.self)
                .replacingOccurrences(of: #"import(\{[^}]*\})from"\./(?:g2p/)?(\w+)\.js";"#, with: "const$1=modules.$2;", options: .regularExpression)
                .replacingOccurrences(of: #"export(\{[^}]*\});\s*$"#, with: "return$1;", options: .regularExpression)
            context.evaluateScript("modules.\(name) = (() => {\(source)})();")
            guard context.exception == nil else { throw Failure.resource(name) }
        }
        var data: [String: Any] = [:]
        for (key, name) in [("tables", "tables"), ("acronyms", "acronyms"), ("numbers", "num_stress")] {
            data[key] = try JSONSerialization.jsonObject(with: Self.resource(name, "json"))
        }
        for (key, name) in [("vocabulary", "vocab"), ("multi", "multi-stress"), ("english", "english")] {
            let text = try (Self.resource(name, "lzma") as NSData).decompressed(using: .lzma)
            data[key] = String(decoding: text as Data, as: UTF8.self)
        }
        let made = try call(context.evaluateScript("modules.answer"), "createAnswer", [data])
        answer = made
        return made
    }

    private static func resource(_ name: String, _ type: String) throws -> Data {
        guard let url = Bundle.main.url(forResource: name, withExtension: type) else { throw Failure.resource(name) }
        return try Data(contentsOf: url)
    }
}

private extension BulgarianSounds.Question {
    init(_ f: [String: Any]) throws {
        func numbers(_ key: String) throws -> [NSNumber] {
            if let flat = f[key] as? [NSNumber] { return flat }
            guard let rows = f[key] as? [[NSNumber]] else { throw BulgarianSounds.Failure.script }
            return rows.flatMap { $0 }
        }
        guard let words = f["Nw"] as? Int, let letters = f["L"] as? Int, let vowels = f["V"] as? Int else { throw BulgarianSounds.Failure.script }
        self.init(ids: try numbers("ids").map(\.int64Value), tokWord: try numbers("tok_word").map(\.int64Value),
                  chars: try numbers("chars").map(\.int64Value), vpos: try numbers("vpos").map(\.int64Value),
                  vmask: try numbers("vmask").map(\.boolValue), cap: try numbers("cap").map(\.floatValue),
                  words: words, letters: letters, vowels: vowels)
    }
}
