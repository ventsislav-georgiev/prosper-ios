import Foundation
import Network
import XCTest
@testable import Prosper

/// #3517: a clock that stands still. Naps of half a second and less are real: they wait for what the system still has under way.
final class PageClock: @unchecked Sendable {
    private let lock = NSLock()
    private var at = ContinuousClock.now
    private var sleepers: [UUID: (due: ContinuousClock.Instant, wake: CheckedContinuation<Void, any Error>)] = [:]

    var time: PageTime {
        PageTime(nap: { [self] s in
            lock.withLock { all.append(s) }
            if s <= 0.5 { return try await Task.sleep(for: .seconds(s)) }
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { c in
                    let isOver = lock.withLock { () -> Bool in
                        if Task.isCancelled { return true }
                        sleepers[id] = (at + .seconds(s), c)
                        return false
                    }
                    if isOver { c.resume(throwing: CancellationError()) }
                }
            } onCancel: { lock.withLock { sleepers.removeValue(forKey: id) }?.wake.resume(throwing: CancellationError()) }
        }, now: { [self] in lock.withLock { at } })
    }

    func advance(_ seconds: Double) {
        let due = lock.withLock { () -> [CheckedContinuation<Void, any Error>] in
            at += .seconds(seconds)
            let all = sleepers.filter { $0.value.due <= at }
            all.keys.forEach { sleepers.removeValue(forKey: $0) }
            return all.map(\.value.wake)
        }
        due.forEach { $0.resume() }
    }

    /// As when the phone slept: the time is another, and no timer ran.
    func jump(_ seconds: Double) { lock.withLock { at += .seconds(seconds) } }

    /// #3521: every nap that was asked for, in seconds; and how many of the clock are not over.
    private var all: [Double] = []
    var asked: [Double] { lock.withLock { all } }
    var naps: Int { lock.withLock { sleepers.count } }
}

/// #3517: the made-up server of a page on the Mac. What it says to a path is set by the test; anything else gets "ok".
@MainActor final class PageSite {
    struct Request { let method, path, head: String, body: Data }
    typealias Answer = (Request, NWConnection) -> Void

    let listener: NWListener
    let requests = Box<[Request]>([]), answers = Box<[String: Answer]>([:]), ends = Box(0)
    var number: UInt16 { listener.port?.rawValue ?? 0 }
    var paths: [String] { requests.v.map(\.path) }

    init() throws {
        let (requests, answers, ends) = (requests, answers, ends)
        listener = try loopbackServer { c in
            var buf = Data()
            func read() {
                c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, e in
                    buf.append(d ?? Data())
                    while let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                        let head = String(decoding: buf[..<end.lowerBound], as: UTF8.self)
                        let size = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }.flatMap { Int($0.split(separator: " ").last ?? "") } ?? 0
                        guard buf.count >= end.upperBound + size else { break }
                        let words = head.split(separator: " ")
                        let r = Request(method: String(words[0]), path: String(words[1]), head: head, body: Data(buf[end.upperBound..<(end.upperBound + size)]))
                        buf = Data(buf[(end.upperBound + size)...])
                        requests.v.append(r)
                        (answers.v[String(r.path.split(separator: "?", omittingEmptySubsequences: false)[0])] ?? { Self.say("ok", on: $1) })(r, c)
                    }
                    if done { ends.v += 1 } else if e == nil { read() }
                }
            }
            read()
        }
    }

    nonisolated static func say(_ text: String, _ type: String = "text/plain", more: String = "", status: String = "200 OK", on c: NWConnection) {
        c.send(content: Data("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\n\(more)Content-Length: \(text.utf8.count)\r\n\r\n\(text)".utf8), completion: .idempotent)
    }
}

/// #3517: a made-up Mac that answers 0x08 and 0x39 as docs/protocol/remote-frames.md says, and carries to a PageSite. The phone and the
/// Mac are one computer here, so the page's port (`page`) and the site's own are two.
@MainActor final class PageMac {
    let listener: NWListener
    let accepted = Box(0), ops = Box(#"["web_blocks","web_carry"]"#), blocks = Box("[]")
    /// The address `open` gives; the port in it is what a `carry` has to name.
    let address = Box(""), page = Box(UInt16(0))
    /// The code each `do` is refused with.
    let refuses = Box<[String: String]>([:])
    /// Called at each request; before its answer.
    let heard = Box<([String: Any]) -> Void>({ _ in })
    /// The frames that came on each carried connection, and the connections themselves.
    let carried = Box<[[(type: UInt8, size: Int)]]>([]), links = Box<[NWConnection]>([])
    /// No answer to a `carry` while set; then the answers that wait.
    let holds = Box(false), held = Box<[() -> Void]>([])
    /// Sent right behind the yes to a `carry`.
    let behind = Box(Data())
    let asked = Box<[String]>([])
    /// #3660: every request as it came, and the connections of a terminal.
    let requests = Box<[[String: Any]]>([]), attached = Box<[NWConnection]>([])
    /// The pieces that the phone's link took from us.
    let sent = Box(0)
    /// #3521: the payload of the newest 0x3b. A `look` after another number gets it; one after the same waits in `looks`, as what answers it.
    let picture = Box<Data?>(nil), looks = Box<[(UInt8, Data) -> Void]>([])
    /// What an `act` is answered with, each once; with none left it waits in `acts`.
    let answers = Box<[String]>([]), acts = Box<[(UInt8, Data) -> Void]>([])
    /// The connections whose end came.
    let gone = Box(0)
    var number: UInt16 { listener.port?.rawValue ?? 0 }

    init(_ site: PageSite, tls: NWProtocolTLS.Options? = nil) throws {
        let (accepted, ops, blocks, address, page, refuses, heard, carried, links) = (accepted, ops, blocks, address, page, refuses, heard, carried, links)
        let (holds, held, behind, asked, sent) = (holds, held, behind, asked, sent)
        let (requests, attached) = (requests, attached)
        let (picture, looks, answers, acts, gone) = (picture, looks, answers, acts, gone)
        listener = try loopbackServer(tls: tls) { c in
            accepted.v += 1
            var buf = Data(), port: NWConnection?, row: Int?, early: [(UInt8, Data)] = [], up = false, down = false
            func say(_ type: UInt8, _ o: [String: Any]) { c.send(content: FrameCodec.encode(type, try! JSONSerialization.data(withJSONObject: o)), completion: .idempotent) }
            func finish() { if up, down { c.cancel(); port?.cancel() } }
            func cut() { c.cancel(); port?.forceCancel() }
            func back() {
                port?.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, e in
                    func next() {
                        if e != nil { return cut() }
                        if done {
                            c.send(content: FrameCodec.encode(0x3a, Data()), completion: .contentProcessed { _ in down = true; finish() })
                        } else { back() }
                    }
                    guard let d, !d.isEmpty else { return next() }
                    c.send(content: FrameCodec.encode(0x10, d), completion: .contentProcessed { e in
                        if e != nil { return cut() }
                        sent.v += 1
                        next()
                    })
                }
            }
            func take(_ type: UInt8, _ payload: Data) {
                if type == 0x3a {
                    up = true
                    port?.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
                    finish()
                } else { port?.send(content: payload, completion: .idempotent) }
            }
            func ask(_ o: [String: Any]) {
                let word = o["do"] as? String ?? "?"
                asked.v.append(word)
                requests.v.append(o)
                heard.v(o)
                if let code = refuses.v[word] {
                    c.send(content: FrameCodec.encode(0x13, Data(#"{"message":"m","code":"\#(code)"}"#.utf8)), completion: .contentProcessed { _ in c.cancel() })
                    return
                }
                switch word {
                case "list": c.send(content: FrameCodec.encode(0x14, Data(#"{"v":1,"blocks":\#(blocks.v)}"#.utf8)), completion: .idempotent)
                case "open": say(0x14, ["v": 1, "address": address.v, "host": "127.0.0.1", "port": Int(page.v)])
                case "carry":
                    guard o["port"] as? Int == Int(page.v) else { say(0x13, ["message": "m", "code": "moved"]); return }
                    row = carried.v.count
                    carried.v.append([])
                    links.v.append(c)
                    func yes() {
                        let p = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: site.listener.port!.rawValue)!, using: .tcp)
                        port = p
                        p.start(queue: .main)
                        c.send(content: FrameCodec.encode(0x14, Data(#"{"v":1}"#.utf8)) + behind.v, completion: .idempotent)
                        early.forEach { take($0.0, $0.1) }
                        early = []
                        back()
                    }
                    if holds.v { held.v.append(yes) } else { yes() }
                case "look", "act":
                    func tell(_ type: UInt8, _ payload: Data) { c.send(content: FrameCodec.encode(type, payload), completion: .contentProcessed { _ in if Self.ends(type, payload) { c.cancel() } }) }
                    if word == "act" {
                        if answers.v.isEmpty { acts.v.append(tell) } else { tell(0x14, Data(answers.v.removeFirst().utf8)) }
                    } else if let now = picture.v, now[1..<5].reduce(0, { $0 << 8 | Int($1) }) != o["after"] as? Int ?? 0 { tell(0x3b, now) } else { looks.v.append(tell) }
                default: say(0x13, ["message": "m", "code": "bad_request"])
                }
            }
            func read() {
                c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, e in
                    buf.append(d ?? Data())
                    while let (type, payload) = try? FrameCodec.pop(&buf) {
                        if let row {
                            carried.v[row].append((type, payload.count))
                            if port == nil { early.append((type, payload)) } else { take(type, payload) }
                        } else if type == 0x08 {
                            c.send(content: FrameCodec.encode(0x18, Data(#"{"device_id":"d1","ops":\#(ops.v)}"#.utf8)), completion: .idempotent)
                        } else if type == 0x39 { ask((try? JSONSerialization.jsonObject(with: payload) as? [String: Any]) ?? [:]) } else if type == 0x01 {
                            attached.v.append(c)
                            c.send(content: FrameCodec.encode(0x10, Data("$ ".utf8)), completion: .idempotent)
                        }
                    }
                    if done || e != nil { gone.v += 1; if row != nil { cut() } } else { read() }
                }
            }
            read()
        }
    }
}

extension PageMac {
    /// #3521: the page looks another way now.
    func show(_ payload: Data) {
        picture.v = payload
        let all = looks.v
        looks.v = []
        all.forEach { $0(0x3b, payload) }
    }

    /// Every refusal but `busy` closes the connection.
    nonisolated static func ends(_ type: UInt8, _ payload: Data) -> Bool { type == 0x13 && !String(decoding: payload, as: UTF8.self).contains("busy") }
}

/// #3517: a program on the phone that talks to a port, as bytes.
@MainActor final class PageClient {
    enum End { case whole, reset }
    let conn: NWConnection
    private(set) var got = Data(), end: End?
    var text: String { String(decoding: got, as: UTF8.self) }

    init(_ port: UInt16, v6: Bool = false, reads: Bool = true) {
        conn = NWConnection(host: v6 ? "::1" : "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        conn.start(queue: .main)
        if reads { read() }
    }

    func read() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] d, _, done, e in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.got.append(d ?? Data())
                if e != nil { self.end = .reset } else if done { self.end = .whole } else { self.read() }
            }
        }
    }

    func send(_ text: String) { send(Data(text.utf8)) }
    func send(_ data: Data) { conn.send(content: data, completion: .idempotent) }
    func finish() { conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent) }
}

/// #3517: another app's socket on this phone, by the system's own calls.
final class PageSocket {
    let fd: Int32, isBound: Bool, port: UInt16
    private(set) var isOpen = true

    /// `host` "*": every address.
    init(_ port: UInt16 = 0, host: String = "127.0.0.1", reuse: Bool = false) {
        let v6 = host.contains(":")
        let fd = socket(v6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        self.fd = fd
        var on: Int32 = 1
        if reuse {
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, 4)
            setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &on, 4)
        }
        var ok: Int32 = -1
        if v6 {
            var a = sockaddr_in6()
            (a.sin6_len, a.sin6_family, a.sin6_port, a.sin6_addr) = (28, sa_family_t(AF_INET6), port.bigEndian, in6addr_loopback)
            ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, 28) } }
        } else {
            var a = sockaddr_in()
            (a.sin_len, a.sin_family, a.sin_port) = (16, sa_family_t(AF_INET), port.bigEndian)
            a.sin_addr.s_addr = host == "*" ? 0 : inet_addr(host)
            ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, 16) } }
        }
        isBound = ok == 0 && listen(fd, 64) == 0
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        var b = sockaddr_in6(), size = socklen_t(28)
        _ = withUnsafeMutablePointer(to: &b) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) } }
        self.port = UInt16(bigEndian: b.sin6_port)   // at the same place in both
    }

    deinit { close() }
    func close() { if isOpen { Darwin.close(fd); isOpen = false } }

    /// How many connections it was given since the last call.
    func taken() -> Int {
        var n = 0
        while case let c = accept(fd, nil, nil), c >= 0 { n += 1; Darwin.close(c) }
        return n
    }

    /// A port that is free on both addresses.
    static func free() -> UInt16 {
        while true {
            let a = PageSocket(), b = PageSocket(a.port, host: "::1")
            if a.isBound, b.isBound { return a.port }
        }
    }
}
