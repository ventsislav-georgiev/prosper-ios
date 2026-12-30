import XCTest
@testable import Prosper

/// #2898: rules the pure functions keep for any input, on seeded random cases: the same ones
/// every run. A failure prints its case's seed and the smallest case that still fails; a crash
/// ends the process, so it prints the seed and the case as made (`Trace`). To run one case
/// alone, give `check` its seed and `cases: 1`.
@MainActor
final class PropertyTests: XCTestCase {
    typealias Seeded = TypoRateTests.Seeded

    override class func setUp() {
        super.setUp()
        Trace.arm()
    }

    override class func tearDown() {
        Trace.disarm()
        super.tearDown()
    }

    /// `holds` on `cases` random cases. `smaller` offers a failing case's cuts, the first that
    /// still fails is taken, until none does.
    private func check<T>(_ rule: String, cases: Int = 300, seed: UInt64 = 2898, line: UInt = #line,
                          smaller: (T) -> [T] = { _ in [] }, show: (T) -> String = { "\($0)" },
                          _ make: (inout Seeded) -> T, _ holds: (T) throws -> Bool) {
        func fails(_ c: T, _ s: UInt64) -> Bool {
            Trace.note("\(rule): seed \(s), case \(show(c))")
            return (try? holds(c)) != true
        }
        for s in seed..<seed + UInt64(cases) {
            var rng = Seeded(state: s)
            var worst = make(&rng)
            guard fails(worst, s) else { continue }
            var budget = 2000
            while budget > 0, let cut = smaller(worst).first(where: { budget -= 1; return budget >= 0 && fails($0, s) }) { worst = cut }
            return XCTFail("\(rule): seed \(s), smallest case \(show(worst))", line: line)
        }
    }

    /// The halves of `a`, then `a` without each element.
    private static func cuts<E>(_ a: [E]) -> [[E]] {
        guard a.count > 1 else { return a.isEmpty ? [] : [[]] }
        let half = a.count / 2
        return [Array(a[..<half]), Array(a[half...])] + a.indices.map { i in var b = a; b.remove(at: i); return b }
    }

    private static func bytes(_ n: ClosedRange<Int>, of set: [UInt8]? = nil, _ r: inout Seeded) -> [UInt8] {
        (0..<Int.random(in: n, using: &r)).map { _ in set?.randomElement(using: &r) ?? UInt8.random(in: 0...255, using: &r) }
    }

    // MARK: - 1. Frames

    private struct Stream { var frames: [(UInt8, [UInt8])]; var cuts: [Int] }

    private func stream(_ r: inout Seeded) -> Stream {
        let frames = (0..<Int.random(in: 1...6, using: &r)).map { _ in (UInt8.random(in: 0...255, using: &r), Self.bytes(0...300, &r)) }
        return Stream(frames: frames, cuts: (0..<Int.random(in: 0...8, using: &r)).map { _ in Int.random(in: 0...2000, using: &r) })
    }

    private static func smaller(_ s: Stream) -> [Stream] {
        cuts(s.frames).filter { !$0.isEmpty }.map { Stream(frames: $0, cuts: s.cuts) } + cuts(s.cuts).map { Stream(frames: s.frames, cuts: $0) }
            + s.frames.indices.flatMap { i in cuts(s.frames[i].1).prefix(2).map { p in var t = s; t.frames[i].1 = p; return t } }
    }

    func testAFrameComesBackAndLeavesTheRest() {
        check("encode, then pop", smaller: Self.smaller, stream) { s in
            let (type, payload) = s.frames[0]
            let rest = Data(s.frames.dropFirst().flatMap(\.1))
            var buf = FrameCodec.encode(type, Data(payload)) + rest
            guard let got = try FrameCodec.pop(&buf) else { return false }
            return got.0 == type && got.1 == Data(payload) && buf == rest
        }
    }

    func testAStreamCutAnywhereGivesTheSameFrames() {
        check("a stream in pieces", smaller: Self.smaller, stream) { s in
            let wire = s.frames.reduce(into: Data()) { $0 += FrameCodec.encode($1.0, Data($1.1)) }
            let at = [0] + s.cuts.map { $0 % (wire.count + 1) }.sorted() + [wire.count]
            var buf = Data(), got: [(UInt8, Data)] = []
            for (a, b) in zip(at, at.dropFirst()) {
                buf.append(wire[a..<b])
                while let f = try FrameCodec.pop(&buf) { got.append(f) }
            }
            return buf.isEmpty && got.count == s.frames.count && zip(got, s.frames).allSatisfy { $0.0 == $1.0 && $0.1 == Data($1.1) }
        }
    }

    func testAShortFrameIsNoFrameAndStays() {
        check("a frame cut short", smaller: Self.smaller, stream) { s in
            let whole = FrameCodec.encode(s.frames[0].0, Data(s.frames[0].1))
            let short = Data(whole.prefix((s.cuts.first ?? 0) % whole.count))
            var buf = short
            return try FrameCodec.pop(&buf) == nil && buf == short
        }
    }

    func testRandomBytesAreAFrameNoneOrAThrow() {
        check("random bytes", smaller: Self.cuts, { Self.bytes(0...400, of: Bool.random(using: &$0) ? [0, 0, 0, 1, 7, 255] : nil, &$0) }) { b in
            var buf = Data(b)
            do {
                while true {
                    let before = buf.count
                    guard let f = try FrameCodec.pop(&buf) else { return buf.count == before }
                    if buf.count != before - 5 - f.1.count { return false }
                }
            } catch { return true }
        }
    }

    func testALengthOverTheCapThrows() {
        check("a length over maxFrame", { (UInt32.random(in: UInt32(FrameCodec.maxFrame) + 1...(Bool.random(using: &$0) ? .max : UInt32(FrameCodec.maxFrame) + 9), using: &$0), Self.bytes(0...20, &$0)) }) { len, tail in
            var buf = Data([1]) + withUnsafeBytes(of: len.bigEndian) { Data($0) } + Data(tail)
            do { _ = try FrameCodec.pop(&buf); return false } catch { return true }
        }
    }

    // MARK: - 2. Decoders

    /// One decoder of outside data and a payload it takes: `read` tells whether it found anything
    /// (asserted on the payload as written, so its keys are the real ones).
    private struct Reader { let name: String; let sample: String; let read: (Data) -> Bool }

    private static let feed = #"{"server_now":1300,"last_pull":1000,"messages":["#
        + #"{"id":"m_1","seq":1,"dir":"down","kind":"send","client_id":"c1","created_at":1200,"body_json":"{\"text\":\"hi\",\"session\":\"api\",\"set_default\":true}"},"#
        + #"{"id":"m_2","seq":2,"dir":"down","kind":"send","created_at":1200,"body_json":"{\"text\":\"hi\"}"},"#
        + #"{"id":"u_1","seq":1,"dir":"up","kind":"receipt","created_at":1201,"body_json":"{\"for\":\"m_1\",\"status\":\"delivered\",\"via\":\"x\",\"session\":{\"name\":\"api\",\"title\":\"A\",\"state\":\"idle\"}}"},"#
        + #"{"id":"u_2","seq":2,"dir":"up","kind":"reply","created_at":1202,"body_json":"{\"to\":\"m_1\",\"text\":\"ok\",\"unprompted\":false}"},"#
        + #"{"id":"u_3","seq":3,"dir":"up","kind":"prompt","created_at":1203,"body_json":"{\"question\":\"Go?\",\"context\":[\"a\"],\"options\":[{\"digit\":1,\"label\":\"Yes\",\"detail\":\"d\"}],\"lines\":[\"l\"],\"hidden\":false}"},"#
        + #"{"id":"u_4","seq":4,"dir":"up","kind":"sessions","created_at":1204,"body_json":"{\"default\":\"api\",\"sessions\":[{\"name\":\"api\"}]}"}]}"#

    private static func object(_ d: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] }

    private static let readers: [Reader] = {
        typealias T = ProsperTransport
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let ok: (Any?) -> Bool = { $0 != nil }
        let names = #"{"names":["a","b"],"message":"note"}"#
        var all: [Reader] = [
            Reader(name: "ChannelFeedPage", sample: feed) { d in
                guard let page = ChannelFeedPage(data: d) else { return false }
                var s = ChannelState()
                s.merge(page)
                _ = ChannelRow.sessions(s)
                return ChannelRow.rows(s).count == 5
            },
            Reader(name: "ChannelMac", sample: #"{"mac_id":"a","name":"studio","enabled":true,"last_pull":1000}"#) { d in
                guard let m = object(d).flatMap(ChannelMac.init) else { return false }
                return !Channel.waiting(lastPull: m.lastPull, serverNow: 1300).isEmpty
            },
            Reader(name: "WakeMeta", sample: #"{"known":true,"enabled":true,"intervalBatt":600,"batteryFloor":20}"#) { d in
                guard case .enabled(let batt, _)? = object(d).map(WakeClient.parseMeta) else { return false }
                return batt + wakeSlackSeconds > 0
            },
            Reader(name: "decodeMachineInfo", sample: #"{"device_id":"d","hostname":"h","wakeId":"w","ops":["list","ctl"],"server":"dch","os":"Linux","name":"n","proto":"1.1"}"#) { ok(T.decodeMachineInfo($0)) },
            Reader(name: "decodeList", sample: #"[{"name":"a","alias":"b","state":"idle","agents":2,"harness":"h","model":"m","effort":"high","activity":1700000000,"agent":"claude","claude_session_id":"s","shells":1,"questions":2,"schedules":3,"group":"g","group_manual":"g","block":{"type":"p","title":"t","beside":"a"},"meta":{"prs":{"merged":2,"open_total":3,"checked":1700000000,"open":[{"url":"https://github.com/o/r/pull/1","repo":"o/r","num":1,"title":"t","ci":"pass","review":"approved","threads":1,"approvals":2,"comments":3,"approvers":["al-ice"],"draft":true,"mergeable":"conflict","autoMerge":true}]}}}]"#) { d in
                guard let rows = try? T.decodeList(d) else { return false }
                for r in rows {
                    _ = r.age(RowDetails(), now: now)
                    _ = r.meta?.statusAge(now: now.timeIntervalSince1970)
                    _ = r.meta?.open.map { $0.statusWords + $0.chip }
                }
                return rows.first?.meta != nil
            },
            Reader(name: "decodeCleared", sample: #"{"cleared":3,"skipped":1,"failed":0}"#) { ok(try? T.decodeCleared($0)) },
            Reader(name: "decodeLibrary", sample: #"{"etag":"e","unchanged":false,"snippets":{"snippets":[{"name":"n","text":"t"}]},"quicklinks":{"version":1,"quicklinks":[{"name":"n","url":"u"}]},"errors":{"a":"b"}}"#) { d in
                guard let l = try? T.decodeLibrary(d) else { return false }
                return ok(l.snippets.flatMap(SnippetStore.decode)) && ok(l.quicklinks.flatMap(QuicklinkStore.decode))
            },
            Reader(name: "decodeClipboardRows", sample: #"[{"id":"i","date":"2026-01-01T00:00:00Z","kind":"text","source":"Mac","text":"t","size":4}]"#) { (try? T.decodeClipboardRows($0))?.isEmpty == false },
            Reader(name: "decodeSent", sample: #"{"added":["a"],"skipped":[{"id":"b","reason":"duplicate"}]}"#) { (try? T.decodeSent($0))?.skipped.isEmpty == false },
            Reader(name: "decodeModels", sample: #"[{"id":"i","name":"n","loaded":true}]"#) { (try? T.decodeModels($0))?.isEmpty == false },
            Reader(name: "decodeCommands", sample: #"[{"id":"i","title":"t","subtitle":"s","ext":"e","argument":"a","icon":"c"}]"#) { (try? T.decodeCommands($0))?.isEmpty == false },
            Reader(name: "decodeResult", sample: #"{"text":"t","detail":"d"}"#) { ok(try? T.decodeResult($0)) },
            Reader(name: "decodePut", sample: #"{"count":2,"hash":"h"}"#) { ok(try? T.decodePut($0)) },
            Reader(name: "decodeSidekick", sample: #"{"pattern":"p","updated":1700000000000}"#) { ok(try? T.decodeSidekick($0)) },
            Reader(name: "decodeGroups", sample: #"{"groups":[{"id":"g","name":"n","pattern":"p","color":"red"}],"updated":1}"#) { (try? T.decodeGroups($0))?.isEmpty == false },
            Reader(name: "decodeWatchOk", sample: #"{"groups":{"groups":[{"id":"g","name":"n","pattern":"p"}]},"sidekick":{"pattern":"p","updated":1}}"#) { d in
                if case .groups = T.decodeWatchOk(d) { return true } else { return false }
            },
            Reader(name: "decodeNames", sample: names) { ok(try? T.decodeNames($0)) },
            Reader(name: "decodeRevive", sample: names) { ok((try? T.decodeRevive($0))?.message) },
            Reader(name: "decodeError", sample: #"{"code":"c","message":"m"}"#) { d in
                _ = T.isDetach(d)
                if case .refused(_, "m") = T.decodeError(d) { return true } else { return false }
            },
            // The History screen also writes the times out (ProsperApp's `row`).
            Reader(name: "decodeHistory", sample: #"[{"name":"n","alias":"a","agent_name":"g","end":"exited","last_seen":1700000000,"started":1699990000,"runtime":10000,"cwd":"/","command":["sh"],"takes":true,"pinned":false}]"#) { d in
                guard let rows = try? T.decodeHistory(d) else { return false }
                for r in rows {
                    _ = Date(timeIntervalSince1970: TimeInterval(r.lastSeen)).formatted(.relative(presentation: .named))
                    _ = Duration.seconds(r.runtime).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
                }
                return !rows.isEmpty
            },
            Reader(name: "sessionLists", sample: #"[{"name":"s","subagents":[{"description":"d","type":"t","state":"done","started":1700000000,"ended":1700000060,"id":"i"}],"shells":[{"description":"d","command":"c","monitor":false,"background":true,"started":1700000000,"pid":12,"output":"o","agent_description":"a"}]}]"#) { d in
                guard let l = XrayLists.sessionLists(d, name: "s", now: now) else { return false }
                return !l.agents.isEmpty && !l.shells.isEmpty
            },
            Reader(name: "XrayCorpus.decode", sample: #"{"chapters":[{"anchor":"a:1","title":"t","summary":"s","auto":true,"tools":"x","kind":"k","at":1700000000,"response":"r","response_from":"a:2"},{"anchor":"a:2","title":"u","at":1700000100.5}],"refs":[{"shape":"url","text":"https://a.b","key":"k","title":"t","count":3}],"complete":true}"#) { d in
                guard let c = XrayCorpus.decode(d) else { return false }
                return c.chapters.count == 2 && c.chapters.contains { $0.answered?.line.isEmpty == false } && !c.refs.isEmpty
            },
            Reader(name: "lightPrompts", sample: #"{"block":"prompts","partial":true}"# + "\n" + #"{"prompt":{"anchor":"a:1","text":"t","cut":true,"kind":"k","at":1700000000,"response_from":"a:2"}}"# + "\n" + #"{"done":true}"#) { d in
                _ = XrayCorpus.partial(d)
                return XrayCorpus.lightPrompts(d)?.isEmpty == false
            },
            Reader(name: "lightRefs", sample: #"{"block":"refs"}"# + "\n" + #"{"ref":{"shape":"term","text":"t","key":"k","count":2}}"# + "\n" + #"{"done":true}"#) { XrayCorpus.lightRefs($0)?.isEmpty == false },
            Reader(name: "XrayCorpus headers", sample: #"{"block":"questions","schema":1,"stale":true,"age":60,"refreshing":true,"warn":"tasks_command: no","source":"command"}"# + "\n" + #"{"done":true,"warn":"x"}"#) { d in
                if let landed = XrayCorpus.stale(d, now: now) { _ = XrayDrawer.staleLine(landed: landed, now: now) }
                return XrayCorpus.hasHeader(d) && XrayCorpus.refreshing(d) && ok(XrayCorpus.commandWarn(d))
            },
            Reader(name: "XrayCorpus.chapter", sample: #"{"entries":[{"role":"output","text":"\u001b[1mt\u001b[0m","tool":"Bash","error":true}]}"#) { XrayCorpus.chapter($0)?.isEmpty == false },
            Reader(name: "XrayCorpus.ref", sample: #"{"definition":{"title":"t","passage":"p","at":1700000000}}"# + "\n" + #"{"mention":{"sentence":"s","who":"w","turn":3,"at":1700000000,"chapter":"a:1"}}"#) { d in
                let r = XrayCorpus.ref(d)
                return !r.definitions.isEmpty && !r.mentions.isEmpty
            },
            Reader(name: "XrayCorpus.search", sample: #"{"hits":[{"snippet":"s","answer":true,"tool":"t","who":"w","turn_title":"u","at":1700000000,"chapter":"a:1"}]}"#) { XrayCorpus.search($0)?.isEmpty == false },
        ]
        let row = #"{"id":"1","title":"t","status":"pending","label":"l","note":"n","description":"d","cut":true,"options":["a"],"recommended":"a","asker":"s","blocked_by":["2"],"kind":"k","path":"/p","scope":"g","body":"b","prompt":"p","human":"h","cron":"* * * * *","jitter_s":7200,"fires":4,"url":"https://a.b","chapter":"a:1","created":"2026-01-01T00:00:00Z","updated":"2026-01-01T00:00:00Z","next":"2026-01-01T00:00:00Z","last_fired":"2026-01-01T00:00:00Z","expires":"2099-01-01T00:00:00Z"}"#
        for tab in XrayTab.allCases {
            guard let kind = tab.kind else { continue }
            let lines = #"{"schema":1,"block":"\#(kind.flag.drop { $0 == "-" })","title":"T","partial":true}"# + "\n" + #"{"\#(kind.key)":\#(row)}"# + "\n" + #"{"done":true}"#
            all.append(Reader(name: "XrayLists.decode \(tab)", sample: lines) { !XrayLists.decode(tab, $0).isEmpty })
            guard XrayLists.followed.contains(tab) else { continue }
            all.append(Reader(name: "XrayFollow \(tab)", sample: lines) { d in
                var f = XrayFollow()
                _ = f.feed(d.prefix(d.count / 3))
                _ = f.feed(d.dropFirst(d.count / 3) + Data("\n".utf8))
                return f.isPartial(tab) && !f.items(tab).isEmpty
            })
        }
        return all
    }()

    /// JSON values no sender should write: ints no Int or Double holds, fractions, wrong types.
    private static let odd = ["1e300", "-1e300", "1e999", "1e-300", "-1", "0", "1.5", "9223372036854775807", "-9223372036854775808", "9223372036854775808",
                              "-9223372036854775809", "18446744073709551616", "true", "false", "null", "[]", "{}", "[[[1e300]]]",
                              #"[{"seq":1e300}]"#, #""""#, #""1e300""#, #""\u0000""#, #""\ud83d""#, #""e\u0301\n\u202e""#]

    /// `v` as JSON, some of its values (inside a string of JSON too) odd ones, under their own keys.
    private static func spoiled(_ v: Any, _ r: inout Seeded) -> String {
        if Int.random(in: 0..<8, using: &r) == 0 { return odd.randomElement(using: &r)! }
        if let o = v as? [String: Any] {
            return "{" + o.keys.sorted().map { k in quoted(k) + ":" + spoiled(o[k]!, &r) }.joined(separator: ",") + "}"
        }
        if let a = v as? [Any] { return "[" + a.map { spoiled($0, &r) }.joined(separator: ",") + "]" }
        if let s = v as? String, s.hasPrefix("{"), let o = object(Data(s.utf8)) { return quoted(spoiled(o, &r)) }
        return quoted(v)
    }

    private static func quoted(_ v: Any) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: v, options: .fragmentsAllowed), as: UTF8.self)
    }

    func testNoPayloadCrashesADecoder() {
        for reader in Self.readers {
            XCTAssertTrue(reader.read(Data(reader.sample.utf8)), "\(reader.name) reads its own sample")
            let sample = Array(reader.sample.utf8)
            let lines = reader.sample.split(separator: "\n").map { try! JSONSerialization.jsonObject(with: Data($0.utf8)) }
            check(reader.name, show: { String(decoding: $0, as: UTF8.self) }, { r -> [UInt8] in
                switch Int.random(in: 0..<10, using: &r) {
                case 0: return Self.bytes(0...80, &r)
                case 1: return Array(sample.prefix(Int.random(in: 0...sample.count, using: &r)))
                case 2:
                    var b = sample
                    for _ in 0..<Int.random(in: 1...4, using: &r) { b[Int.random(in: b.indices, using: &r)] = UInt8.random(in: 0...255, using: &r) }
                    return b
                default: return Array(lines.map { Self.spoiled($0, &r) }.joined(separator: "\n").utf8)
                }
            }) { b in
                _ = reader.read(Data(b))
                return true   // back at all is the rule
            }
        }
    }

    // MARK: - 3. FlowLayout

    func testWrappedRowsNeverOverlapAndKeepTheirSizes() {
        struct Case { var sizes: [CGSize]; let width, spacing: CGFloat }
        check("FlowLayout.frames", smaller: { c in Self.cuts(c.sizes).map { Case(sizes: $0, width: c.width, spacing: c.spacing) } }, { r in
            Case(sizes: (0..<Int.random(in: 0...20, using: &r)).map { _ in CGSize(width: .random(in: 1...260, using: &r), height: .random(in: 1...60, using: &r)) },
                 width: .random(in: 0...400, using: &r), spacing: Bool.random(using: &r) ? 0 : .random(in: 0...12, using: &r))
        }) { c in
            let f = FlowLayout.frames(c.sizes, width: c.width, spacing: c.spacing)
            let apart = f.indices.allSatisfy { i in
                f[..<i].allSatisfy { $0.maxX <= f[i].minX || f[i].maxX <= $0.minX || $0.maxY <= f[i].minY || f[i].maxY <= $0.minY }
            }
            return f.map(\.size) == c.sizes && apart && f.allSatisfy { $0.minX >= 0 && $0.minY >= 0 && ($0.width > c.width || $0.maxX <= c.width) }
        }
    }

    // MARK: - 4. ClipboardHistory.merge

    func testMergingTheMacsClipsTwiceIsMergingThemOnce() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PropertyTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        typealias Clip = ClipboardHistory.Clip
        func clips(_ r: inout Seeded) -> [Clip] {
            (0..<Int.random(in: 0...12, using: &r)).map { _ in
                let n = Int.random(in: 0..<8, using: &r)   // few values: the same clip comes often
                let age = Bool.random(using: &r) ? Double(Int.random(in: -3...3, using: &r)) * 86_400 : .random(in: -86_400...40 * 86_400, using: &r)
                return Clip(text: n < 6 ? ["a", "b", "e\u{301}", "\u{e9}", "", "👩‍👩‍👧"][n] : nil, image: n < 6 ? nil : "\(n).png",
                            date: now.addingTimeInterval(-age), source: ClipboardHistory.mac)
            }
        }
        check("merge", smaller: { (c: [[Clip]]) in c.indices.flatMap { i in Self.cuts(c[i]).map { var d = c; d[i] = $0; return d } } },
              show: { $0.map { $0.map { "\($0.text ?? $0.image ?? "-") \(now.timeIntervalSince($0.date)) s old" } }.description },
              { [clips(&$0), clips(&$0)] }) { batches in
            let h = ClipboardHistory(dir: root.appendingPathComponent(UUID().uuidString), cap: 5)
            h.now = { now }
            for b in batches {
                h.merge(b)
                let once = h.clips
                h.merge(b)
                guard h.clips == once, zip(once, once.dropFirst()).allSatisfy({ $0.date >= $1.date }), once.allSatisfy({ $0.date <= now }),
                      once.indices.allSatisfy({ i in !once[..<i].contains { $0.text == once[i].text && $0.image == once[i].image } })
                else { return false }
                if let oldest = once.last { h.pin(oldest.id, true) }   // a pin is only ever the phone's own
            }
            return true
        }
    }

    // MARK: - 5. Snippets and Quicklinks

    private static func text(_ r: inout Seeded) -> String {
        let parts = ["", " ", "a", "Z", "\"", "\\", "/", "\n", "\r\n", "\t", "\0", "\u{2028}", "e\u{301}", "\u{e9}", "\u{301}", "👩‍👩‍👧", "🇧🇬", "ж", "\u{202e}", "{cursor}"]
        return (0..<Int.random(in: 0...5, using: &r)).map { _ in parts.randomElement(using: &r)! }.joined()
    }
    private static func maybe(_ r: inout Seeded) -> String? { Bool.random(using: &r) ? text(&r) : nil }

    /// The same document, and its text the same to the byte: `==` takes "é" and "e" + U+0301 for one.
    func testASnippetDocumentComesBackAsItWas() {
        typealias S = SnippetStore
        check("Snippets decode(encode)", smaller: { (d: S.Document) in Self.cuts(d.snippets).map { var e = d; e.snippets = $0; return e } }, { r in
            S.Document(version: Bool.random(using: &r) ? nil : .random(in: -1...9, using: &r),
                       collections: Bool.random(using: &r) ? nil : [.init(name: Self.text(&r), prefix: Self.maybe(&r), suffix: Self.maybe(&r))],
                       snippets: (0..<Int.random(in: 0...6, using: &r)).map { _ in
                           .init(name: Self.text(&r), keyword: Self.maybe(&r), text: Self.text(&r), collection: Self.maybe(&r), description: Self.maybe(&r),
                                 autoExpand: [nil, true, false].randomElement(using: &r)!, richText: [nil, true, false].randomElement(using: &r)!)
                       })
        }) { d in
            guard let data = S.encode(d), let back = S.decode(data) else { return false }
            var want = d
            want.version = d.version ?? 1   // decode's own rule: a missing version is 1
            return back == want && back.snippets.map { Array($0.text.utf8) } == d.snippets.map { Array($0.text.utf8) }
        }
    }

    func testAQuicklinkDocumentComesBackAsItWas() {
        typealias Q = QuicklinkStore
        check("Quicklinks decode(encode)", smaller: { (d: Q.Document) in Self.cuts(d.quicklinks).map { var e = d; e.quicklinks = $0; return e } }, { r in
            Q.Document(version: .random(in: -1...9, using: &r), quicklinks: (0..<Int.random(in: 0...6, using: &r)).map { _ in
                .init(name: Self.text(&r), url: Self.text(&r), description: Self.maybe(&r))
            })
        }) { d in
            guard let data = Q.encode(d), let back = Q.decode(data) else { return false }
            return back == d && back.quicklinks.map { Array($0.url.utf8) } == d.quicklinks.map { Array($0.url.utf8) }
        }
    }

    // MARK: - 6. TerminalMath

    /// A mirror's bytes, half of them ending in a caret report or a near miss of one.
    private func screen(_ r: inout Seeded) -> [UInt8] {
        let text = Self.bytes(0...30, of: Bool.random(using: &r) ? Array("\u{1b}[;H0159\r\n x".utf8) : nil, &r)
        guard Bool.random(using: &r) else { return text }
        return text + Array(["\u{1b}[", "\u{1b}[", "["].randomElement(using: &r)!.utf8) + Self.bytes(0...5, of: Array("17;;".utf8), &r) + [0x48]
    }

    func testACaretReportIsFoundAtTheEndOnly() {
        check("cupTail", smaller: Self.cuts, screen) { (b: [UInt8]) in
            let slice = (b + b)[b.count...]   // a slice whose indices don't start at 0
            let tail = TerminalMath.cupTail(slice)
            let want = String(String.UnicodeScalarView(b.map { Unicode.Scalar($0) })).range(of: "\u{1b}\\[([0-9]+;[0-9]*|;[0-9]+)H\\z", options: .regularExpression) != nil
            let cup = Array("\u{1b}[12;7H".utf8)
            return TerminalMath.endsWithCUP(slice) == want && (tail != nil) == want && tail.map { slice[$0] == 0x1b } ?? true
                && TerminalMath.cupTail((b + cup)[...]) == b.count
        }
    }

    func testASnapshotEndsAtTheCaretItCameWithOrRestoresIt() {
        check("snapshotPaint", smaller: Self.cuts, screen) { (b: [UInt8]) in
            let slice = (b + b)[b.count...]
            let out = TerminalMath.snapshotPaint(slice)
            return out.suffix(2).elementsEqual(Array("\u{1b}8".utf8)) || TerminalMath.endsWithCUP(out[...])
        }
    }

    func testAWordHoldsItsColumnInsideTheRow() {
        check("wordRange", smaller: { c in [(Array(c.0.dropFirst()), c.1 - 1)] + Self.cuts(c.0).map { ($0, c.1) } }, { r in
            ((0..<Int.random(in: 0...30, using: &r)).map { _ in [nil, "a", "7", "~", "/", ".", " ", ";", "\0", "漢", "é"].randomElement(using: &r)! },
             Int.random(in: -2...32, using: &r))
        }) { (c: ([Character?], Int)) in
            guard let w = TerminalMath.wordRange(c.0, at: c.1) else { return true }
            return w.contains(c.1) && c.0.indices.contains(w.lowerBound) && w.upperBound <= c.0.count
        }
    }

    func testADraggedSelectionKeepsItsStartFirst() {
        check("dragSelection", { r in
            let p = (0..<3).map { _ in (row: Int.random(in: 0...3, using: &r), col: Int.random(in: 0...4, using: &r)) }
            return (p, Bool.random(using: &r))
        }) { (c: ([(row: Int, col: Int)], Bool)) in
            let (a, b, p) = (c.0[0], c.0[1], c.0[2])
            guard (a.row, a.col) != (b.row, b.col) else { return true }   // a selection is never empty
            let (start, end) = (a.row, a.col) < (b.row, b.col) ? (a, b) : (b, a)
            let s = TerminalMath.dragSelection(start: start, end: end, movingStart: c.1, to: p)
            return (s.start.row, s.start.col) < (s.end.row, s.end.col)
        }
    }

    func testATouchAnywhereLandsInsideTheGrid() {
        struct Case { let point: CGPoint; let size: CGSize; let rows, cols, first: Int }
        check("gridCell and handleCell", { r in
            let far: CGFloat = Bool.random(using: &r) ? 1e6 : 500
            return Case(point: CGPoint(x: .random(in: -far...far, using: &r), y: .random(in: -far...far, using: &r)),
                        size: CGSize(width: .random(in: 0...900, using: &r), height: .random(in: 0...900, using: &r)),
                        rows: .random(in: 0...80, using: &r), cols: .random(in: 0...200, using: &r), first: .random(in: 0...5000, using: &r))
        }) { c in
            let g = TerminalMath.gridCell(point: c.point, size: c.size, rows: c.rows, cols: c.cols)
            let lines = c.first...(c.first + c.rows)
            let h = TerminalMath.handleCell(point: c.point, cell: CGSize(width: c.size.width / 50, height: c.size.height / 50), lines: lines, cols: c.cols)
            return (0..<max(c.rows, 1)).contains(g.row) && (0..<max(c.cols, 1)).contains(g.col) && lines.contains(h.row) && (0...c.cols).contains(h.col)
        }
    }
}

/// The case under test, written out if it crashes the process: XCTest then tells only the test's name.
private enum Trace {
    nonisolated(unsafe) private static let text = UnsafeMutablePointer<UInt8>.allocate(capacity: 8192)
    nonisolated(unsafe) private static var count = 0

    static func note(_ s: String) {
        var s = "\nPropertyTests crashed on \(s)\n"
        count = s.withUTF8 { b in
            let n = min(b.count, 8192)
            if n > 0 { text.update(from: b.baseAddress!, count: n) }
            return n
        }
    }

    /// Swift's traps and Objective-C's exceptions; the default then ends the process as before.
    static func arm() {
        _ = text   // made here, not in the handler
        for sig in [SIGTRAP, SIGABRT] {
            signal(sig) { s in
                write(STDERR_FILENO, Trace.text, Trace.count)
                signal(s, SIG_DFL)
                raise(s)
            }
        }
    }

    static func disarm() { for sig in [SIGTRAP, SIGABRT] { signal(sig, SIG_DFL) } }
}
