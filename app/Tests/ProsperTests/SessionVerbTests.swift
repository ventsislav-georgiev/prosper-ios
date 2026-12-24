import XCTest
import Network
@testable import Prosper

/// #590: history, revive, restart and stop on the wire, against a loopback fake of the
/// Mac's session server, and the machineInfo `ops` gate that shows their controls.
@MainActor
final class SessionVerbTests: XCTestCase {

    /// A loopback server that reads one frame into `got` and answers `reply` after `delay`.
    private func fakeMac(_ type: UInt8, _ reply: String, delay: TimeInterval = 0) async throws
        -> (ProsperTransport, Box<(UInt8, Data)?>, NWListener) {
        let got = Box<(UInt8, Data)?>(nil)
        let listener = try loopbackServer { c in
            let buf = Box(Data())
            func read() {
                c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, err in
                    if let d { buf.v.append(d) }
                    if let frame = try? FrameCodec.pop(&buf.v) {
                        got.v = frame
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                            c.send(content: FrameCodec.encode(type, Data(reply.utf8)), completion: .idempotent)
                        }
                    } else if !done, err == nil { read() }
                }
            }
            read()
        }
        let end = Date().addingTimeInterval(3)
        while (listener.port?.rawValue ?? 0) == 0 {
            if Date() > end { throw XCTSkip("loopback listener never came up") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let mac = ProsperTransport(host: "127.0.0.1", port: listener.port!.rawValue)
        mac.replyDeadline = 30   // #1017: a lost reply fails the test instead of stalling the run
        return (mac, got, listener)
    }

    private func sent(_ got: Box<(UInt8, Data)?>) -> (UInt8, NSDictionary?) {
        guard let (t, p) = got.v else { return (0, nil) }
        return (t, (try? JSONSerialization.jsonObject(with: p)) as? NSDictionary)
    }

    func testHistoryDecodesRowsWithAndWithoutOptionals() async throws {
        let (mac, got, l) = try await fakeMac(0x1b, """
            [{"name":"api-main-2","alias":"API","end":"signal 9","last_seen":1700000300,"started":1700000000,
              "runtime":300,"cwd":"/work/api","command":["claude","--model","x"],"takes":true},
             {"name":"docs","end":"exit 0","last_seen":2,"started":1,"runtime":1,"takes":false}]
            """)
        defer { l.cancel() }
        let rows = try await mac.history()
        XCTAssertEqual(got.v?.0, 0x0b)
        XCTAssertEqual(got.v?.1, Data(), "history's request is empty")
        XCTAssertEqual(rows, [
            DchHistoryRow(name: "api-main-2", alias: "API", agentName: nil, end: "signal 9", lastSeen: 1700000300, started: 1700000000,
                          runtime: 300, cwd: "/work/api", command: ["claude", "--model", "x"], takes: true),
            DchHistoryRow(name: "docs", alias: nil, agentName: nil, end: "exit 0", lastSeen: 2, started: 1, runtime: 1,
                          cwd: nil, command: nil, takes: false),
        ])
        XCTAssertThrowsError(try ProsperTransport.decodeHistory(Data("{}".utf8)))
    }

    func testReviveOneAndAll() async throws {
        let (one, got1, l1) = try await fakeMac(0x14, #"{"names":["docs-2"]}"#)
        defer { l1.cancel() }
        let revived = try await one.revive(name: "docs")
        XCTAssertEqual(revived.names, ["docs-2"], "a live name comes back under its free -N")
        XCTAssertEqual(sent(got1).0, 0x0c)
        XCTAssertEqual(sent(got1).1, ["name": "docs"])

        let (all, got2, l2) = try await fakeMac(0x14, #"{"names":[]}"#)
        defer { l2.cancel() }
        let none = try await all.revive(name: nil)
        XCTAssertEqual(none.names, [], "nothing to take is an ok with no names")
        XCTAssertEqual(sent(got2).1, ["all": true])
    }

    /// #925: an ok's "message" is a note; empty or absent is none.
    func testReviveOkMessage() async throws {
        let with = try ProsperTransport.decodeRevive(Data(#"{"names":["docs"],"message":"prompt on screen"}"#.utf8))
        XCTAssertEqual(with.names, ["docs"]); XCTAssertEqual(with.message, "prompt on screen")
        let bare = try ProsperTransport.decodeRevive(Data(#"{"names":["docs"]}"#.utf8))
        XCTAssertNil(bare.message)
        let empty = try ProsperTransport.decodeRevive(Data(#"{"names":[],"message":""}"#.utf8))
        XCTAssertNil(empty.message, "an empty message is none")
    }

    /// #925: the note reaches the sheet's note path and is not an error.
    func testResumeNoteReachesSheet() async throws {
        let (t, _, l) = try await fakeMac(0x14, #"{"names":["docs"],"message":"2 refused"}"#)
        defer { l.cancel() }
        var notes: [String] = []
        let failed = await HistorySheet.resume(nil, on: t, note: { notes.append($0) })
        XCTAssertNil(failed)
        XCTAssertEqual(notes, ["2 refused"])
        let (t2, _, l2) = try await fakeMac(0x14, #"{"names":["docs"]}"#)
        defer { l2.cancel() }
        notes = []
        _ = await HistorySheet.resume("docs", on: t2, note: { notes.append($0) })
        XCTAssertEqual(notes, [])
    }

    func testRestartNamesAndAll() async throws {
        let (one, got1, l1) = try await fakeMac(0x14, #"{"names":["api-main-2"]}"#)
        defer { l1.cancel() }
        let restarted = try await one.restart(names: ["api-main-2"])
        XCTAssertEqual(restarted, ["api-main-2"])
        XCTAssertEqual(sent(got1).0, 0x0d)
        XCTAssertEqual(sent(got1).1, ["names": ["api-main-2"]])

        let (all, got2, l2) = try await fakeMac(0x14, #"{"names":["api-main-2","docs"]}"#)
        defer { l2.cancel() }
        let every = try await all.restart(names: nil)
        XCTAssertEqual(every, ["api-main-2", "docs"])
        XCTAssertEqual(sent(got2).1, ["all": true])
    }

    func testStopSendsTheNames() async throws {
        let (mac, got, l) = try await fakeMac(0x14, #"{"names":["docs","api-main-2"]}"#)
        defer { l.cancel() }
        let stopped = try await mac.stop(names: ["docs", "api-main-2"])
        XCTAssertEqual(stopped, ["docs", "api-main-2"])
        XCTAssertEqual(sent(got).0, 0x0e)
        XCTAssertEqual(sent(got).1, ["names": ["docs", "api-main-2"]])
    }

    /// Error 0x13's message is shown as written, with no "Protocol error:" in front.
    func testErrorMessageComesThroughAsWritten() async throws {
        let msg = "api-main-2: no live session of that name"
        let (mac, _, l) = try await fakeMac(0x13, #"{"message":"\#(msg)"}"#)
        defer { l.cancel() }
        do {
            _ = try await mac.stop(names: ["api-main-2"])
            XCTFail("an error reply must throw")
        } catch {
            XCTAssertEqual(error.localizedDescription, msg)
        }
        XCTAssertEqual(ProsperTransport.decodeMessage(Data(#"{"message":"dch: busy with an earlier request"}"#.utf8)),
                       "dch: busy with an earlier request")
        XCTAssertThrowsError(try ProsperTransport.decodeNames(Data()), "an ok without names is unreadable")
    }

    /// kill still takes the empty ok it always got.
    func testKillStillTakesAnEmptyOk() async throws {
        let (mac, got, l) = try await fakeMac(0x14, "")
        defer { l.cancel() }
        try await mac.kill(name: "docs")
        XCTAssertEqual(sent(got).0, 0x04)
    }

    /// A restart or stop can take minutes: the reply landing well past the 6 s connect timer
    /// and the 5 s address deadline still comes back.
    func testLongWaitStillReturnsTheReply() async throws {
        let (mac, _, l) = try await fakeMac(0x14, #"{"names":["api-main-2"]}"#, delay: 8)
        defer { l.cancel() }
        let start = Date()
        let names = try await mac.restart(names: ["api-main-2"])
        XCTAssertEqual(names, ["api-main-2"])
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 7.5)
    }

    /// #1017: a Mac that takes the request and never answers ends at the reply deadline.
    func testASilentMacEndsAtTheReplyDeadline() async throws {
        let (mac, got, l) = try await fakeMac(0x14, #"{"names":["docs"]}"#, delay: 60)
        defer { l.cancel() }
        mac.replyDeadline = 0.5
        let start = Date()
        do { _ = try await mac.stop(names: ["docs"]); XCTFail("no reply must not succeed") } catch {
            XCTAssertEqual(error.localizedDescription, TransportError.hostUnreachable("timed out").localizedDescription)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertEqual(sent(got).0, 0x0e, "the request went out")
    }

    // MARK: - #2814: the link drops after the request went out

    /// A Mac that reads one frame into `got`, then drops the link: closed, or reset.
    private func droppingMac(reset: Bool = false) async throws -> (ProsperTransport, Box<(UInt8, Data)?>, NWListener) {
        let got = Box<(UInt8, Data)?>(nil)
        let listener = try loopbackServer { c in
            c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, _, _ in
                var buf = d ?? Data()
                got.v = try? FrameCodec.pop(&buf)
                if reset { c.forceCancel() } else { c.cancel() }
            }
        }
        let end = Date().addingTimeInterval(3)
        while (listener.port?.rawValue ?? 0) == 0 {
            if Date() > end { throw XCTSkip("loopback listener never came up") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let mac = ProsperTransport(host: "127.0.0.1", port: listener.port!.rawValue)
        mac.replyDeadline = 30
        return (mac, got, listener)
    }

    private func restart(_ names: [String]?, on t: SessionTransport) async -> (title: String, message: String)? {
        await SessionListView.attempt(SessionVerb.restart.failTitle(all: names == nil), on: t) { try await $0.restart(names: names) }
    }

    private func stop(_ names: [String], on t: SessionTransport) async -> (title: String, message: String)? {
        await SessionListView.attempt(SessionVerb.stop.failTitle(all: names.count > 1), on: t) { try await $0.stop(names: names) }
    }

    func testALostReplyIsNotAFailure() async throws {
        typealias Run = (SessionTransport) async -> (title: String, message: String)?
        let runs: [(String, UInt8, Run)] = [
            ("restart", 0x0d, { await self.restart(["docs"], on: $0) }),
            ("restart", 0x0d, { await self.restart(nil, on: $0) }),
            ("stop", 0x0e, { await self.stop(["docs"], on: $0) }),
            ("stop", 0x0e, { await self.stop(["docs", "web"], on: $0) }),
            ("resume", 0x0c, { await HistorySheet.resume("docs", on: $0) }),
            ("resume", 0x0c, { await HistorySheet.resume(nil, on: $0) }),
            ("resume", 0x0c, { await HistorySheet.resume("docs", noMessage: true, on: $0) }),
            ("resume", 0x0c, { await HistorySheet.resume(nil, noMessage: true, on: $0) }),
        ]
        for reset in [false, true] {
            for (i, (action, type, run)) in runs.enumerated() {
                let (mac, got, l) = try await droppingMac(reset: reset)
                defer { l.cancel() }
                let f = await run(mac)
                XCTAssertEqual(got.v?.0, type, "the request went out, run \(i)")
                XCTAssertEqual(f?.title, "No reply from the Mac", "run \(i), reset \(reset)")
                XCTAssertEqual(f?.message, "The connection dropped before the Mac replied. The \(action) may still be running on the Mac.",
                               "run \(i), reset \(reset)")
            }
        }
    }

    /// Nothing went out: a failure, worded as before.
    func testARefusedConnectionIsStillAFailure() async throws {
        let (mac, _, l) = try await droppingMac()
        l.cancel()
        try await Task.sleep(nanoseconds: 300_000_000)   // the port closes
        let unreachable = TransportError.unreachable("this host")
        let r = await restart(["docs"], on: mac)
        XCTAssertEqual(r?.title, "Restart failed"); XCTAssertEqual(r?.message, unreachable)
        let s = await stop(["docs"], on: mac)
        XCTAssertEqual(s?.title, "Stop failed"); XCTAssertEqual(s?.message, unreachable)
        let v = await HistorySheet.resume("docs", on: mac)
        XCTAssertEqual(v?.title, "Resume failed"); XCTAssertEqual(v?.message, unreachable)
    }

    func testABusyMacsRefusalIsStillAFailureAsWritten() async throws {
        let msg = "docs: Restart failed: dch: busy with an earlier request"
        let (mac, _, l) = try await fakeMac(0x13, #"{"message":"\#(msg)"}"#)
        defer { l.cancel() }
        let f = await restart(["docs"], on: mac)
        XCTAssertEqual(f?.title, "Restart failed")
        XCTAssertEqual(f?.message, msg)
    }

    /// Every other request keeps its title and the unreachable line (#801).
    func testOtherVerbsDroppedAfterTheSendReadAsBefore() async throws {
        let unreachable = TransportError.unreachable("this host")
        let runs: [(String, (SessionTransport) async -> (title: String, message: String)?)] = [
            ("Pin failed", { await HistorySheet.act("docs", .pin, on: $0) }),
            ("Remove failed", { await HistorySheet.act("docs", .remove, on: $0) }),
            ("Rename failed", { await SessionListView.rename("docs", to: "x", on: $0) }),
            ("Sync from Mac", { await SessionListView.attempt("Sync from Mac", on: $0) { _ = try await $0.library(etag: nil); return [] } }),
        ]
        for (title, run) in runs {
            let (mac, got, l) = try await droppingMac()
            defer { l.cancel() }
            let f = await run(mac)
            XCTAssertNotNil(got.v, "the request went out")
            XCTAssertEqual(f?.title, title)
            XCTAssertEqual(f?.message, unreachable, title)
        }
    }

    /// Cancelling closes the connection, which ends the read as a drop does: no alert.
    func testACancelledVerbShowsNoAlert() async throws {
        let (mac, got, l) = try await fakeMac(0x14, #"{"names":["docs"]}"#, delay: 10)
        defer { l.cancel() }
        mac.replyDeadline = nil   // as in the app
        let task = Task { await self.restart(["docs"], on: mac) }
        let end = Date().addingTimeInterval(5)
        while got.v == nil, Date() < end { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNotNil(got.v, "the request went out")
        let start = Date()
        task.cancel()
        let f = await task.value
        XCTAssertNil(f, "\(String(describing: f))")
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "the cancel ended it, not the reply")
    }

    /// The errors loopback can't make: a suspended phone, keepalive, a network gone.
    func testAnyConnectionErrorIsALostReplyForAnActionOnly() {
        for code in [POSIXErrorCode.ECONNABORTED, .ETIMEDOUT, .ENETDOWN, .ENOTCONN] {
            let e = NWError.posix(code)
            guard case TransportError.replyLost("stop") = ProsperTransport.unanswered(e, action: "stop") else {
                XCTFail("\(code)"); continue
            }
            XCTAssertEqual(ProsperTransport.unanswered(e, action: nil) as? NWError, e, "any other request: as it was")
        }
        for e in [TransportError.protocolError("frame too large"), .hostUnreachable("timed out")] {
            XCTAssertEqual(ProsperTransport.unanswered(e, action: "stop").localizedDescription, e.localizedDescription)
        }
    }

    /// No `ops` (an older Mac) means no controls; a subset means only those.
    func testOpsGate() {
        func ops(_ json: String) -> Set<SessionVerb>? {
            ProsperTransport.decodeMachineInfo(Data(json.utf8))?.ops
        }
        XCTAssertEqual(ops(#"{"device_id":"d"}"#), [])
        XCTAssertEqual(ops(#"{"device_id":"d","ops":["stop"]}"#), [.stop])
        XCTAssertEqual(ops(#"{"device_id":"d","ops":["restart","fly"]}"#), [.restart], "unknown ops are ignored")
        XCTAssertEqual(ops(#"{"device_id":"d","ops":["history","revive","restart","stop"]}"#),
                       [.history, .revive, .restart, .stop])
        XCTAssertEqual(ops(#"{"device_id":"d","ops":"stop"}"#), [], "a malformed ops offers nothing")
        XCTAssertEqual(ops(#"{"device_id":"d","ops":["history","library"]}"#), [.history, .library], "#614")
        XCTAssertEqual(ops(#"{"device_id":"d","ops":["history"]}"#)?.contains(.library), false, "an older Mac: hidden")
    }

    /// The demo and stubs answer no verb; their machine has no ops, so nothing asks.
    func testDemoRefusesTheVerbs() async {
        do { _ = try await DemoTransport().stop(names: ["docs"]); XCTFail("demo must refuse") } catch {}
        do { _ = try await DemoTransport().library(etag: nil); XCTFail("demo must refuse") } catch {
            XCTAssertEqual(error.localizedDescription, "Not supported here.")
        }
    }

    // MARK: - #614 Library

    /// No etag: an empty request; a full reply, a file's error and a null file decode.
    func testLibraryFullReply() async throws {
        let (mac, got, l) = try await fakeMac(0x1c, """
            {"etag":"ab12","snippets":{"version":1,"collections":[],"snippets":[{"name":"Sign","text":"— me"}]},
             "quicklinks":null,"errors":{"quicklinks":"too large (over 3 MB)"}}
            """)
        defer { l.cancel() }
        let r = try await mac.library(etag: nil)
        XCTAssertEqual(got.v?.0, 0x0f)
        XCTAssertEqual(got.v?.1, Data(), "no etag: an empty request")
        XCTAssertEqual(r.etag, "ab12")
        XCTAssertFalse(r.unchanged)
        XCTAssertEqual(SnippetStore.decode(try XCTUnwrap(r.snippets))?.snippets.map(\.text), ["— me"])
        XCTAssertNil(r.quicklinks)
        XCTAssertEqual(r.errors, ["quicklinks": "too large (over 3 MB)"])

        let none = try ProsperTransport.decodeLibrary(Data(#"{"etag":"e3","snippets":null,"quicklinks":null}"#.utf8))
        XCTAssertEqual(none, LibraryReply(etag: "e3"), "missing files: null, no errors")
        let links = try ProsperTransport.decodeLibrary(Data(#"{"etag":"e4","snippets":null,"quicklinks":{"version":1,"quicklinks":[{"name":"notes","url":"~/notes"}]}}"#.utf8))
        XCTAssertEqual(QuicklinkStore.decode(try XCTUnwrap(links.quicklinks))?.quicklinks, [.init(name: "notes", url: "~/notes")])
        XCTAssertThrowsError(try ProsperTransport.decodeLibrary(Data("{}".utf8)), "no etag is unreadable")
    }

    /// The stored etag goes back; `unchanged` carries no files.
    func testLibraryUnchanged() async throws {
        let (mac, got, l) = try await fakeMac(0x1c, #"{"etag":"ab12","unchanged":true}"#)
        defer { l.cancel() }
        let r = try await mac.library(etag: "ab12")
        XCTAssertEqual(sent(got).0, 0x0f)
        XCTAssertEqual(sent(got).1, ["etag": "ab12"])
        XCTAssertEqual(r, LibraryReply(etag: "ab12", unchanged: true))
    }

    func testLibraryRefusalComesThroughAsWritten() async throws {
        let (mac, _, l) = try await fakeMac(0x13, #"{"message":"malformed library request"}"#)
        defer { l.cancel() }
        do { _ = try await mac.library(etag: nil); XCTFail("an error reply must throw") } catch {
            XCTAssertEqual(error.localizedDescription, "malformed library request")
        }
    }

    // MARK: - #589 History and Resume

    func testEndLabelsMatchTheIsland() {
        let cases = [
            "": "vanished", "vanished": "vanished", "killed": "closed", "exit 0": "exited",
            "signal 15": "ended (signal 15)", "signal 1": "ended (signal 1)", "signal 2": "ended (signal 2)",
            "signal 9": "crashed (signal 9)", "signal 11": "crashed (signal 11)",
            "exit 1": "exited (1)", "exit 137": "exited (137)", "stopped": "stopped",
        ]
        for (end, label) in cases { XCTAssertEqual(DchHistoryRow.endLabel(end), label, end) }
    }

    /// #593: agent_name decodes, "" as nil; the title is alias, then agent name, then dch name.
    func testHistoryAgentNameIsTheTitle() throws {
        let rows = try ProsperTransport.decodeHistory(Data("""
            [{"name":"api-main-2","agent_name":"harness","end":"exit 0"},
             {"name":"docs","agent_name":"","end":"exit 0"}]
            """.utf8))
        XCTAssertEqual(rows.map(\.agentName), ["harness", nil])
        XCTAssertEqual(rows.map(\.title), ["harness", "docs"])
        var r = rows[0]
        r.alias = "API"
        XCTAssertEqual(r.title, "API", "the alias outranks the agent name")
    }

    /// #2898: a runtime the History row can't write out (it crashed) reads as absent.
    func testAHugeHistoryRuntimeReadsAsAbsent() throws {
        let json = ["9223372036854775807", "-1", "3153600001", "3153600000"].map { #"{"name":"a","runtime":\#($0)}"# }.joined(separator: ",")
        XCTAssertEqual(try ProsperTransport.decodeHistory(Data("[\(json)]".utf8)).map(\.runtime), [0, 0, 0, 3_153_600_000])
    }

    func testResumeInterruptedCountsOnlyTakes() {
        func row(_ name: String, _ takes: Bool) -> DchHistoryRow {
            DchHistoryRow(name: name, alias: nil, agentName: nil, end: "signal 9", lastSeen: 2, started: 1, runtime: 1,
                          cwd: nil, command: nil, takes: takes)
        }
        XCTAssertNil(DchHistoryRow.resumeAllLabel([]), "nothing to take hides the button")
        XCTAssertNil(DchHistoryRow.resumeAllLabel([row("docs", false)]), "no record dch takes hides it too")
        XCTAssertEqual(DchHistoryRow.resumeAllLabel([row("api-main-2", true), row("docs", false), row("web", true)]),
                       "Resume interrupted (2)")
    }

    func testResumeSendsTheNameAndResumeAllSendsAll() async throws {
        let (one, got1, l1) = try await fakeMac(0x14, #"{"names":["docs-2"]}"#)
        defer { l1.cancel() }
        let ok = await HistorySheet.resume("docs", on: one)
        XCTAssertNil(ok, "an ok raises no alert")
        XCTAssertEqual(sent(got1).0, 0x0c)
        XCTAssertEqual(sent(got1).1, ["name": "docs"])

        let (all, got2, l2) = try await fakeMac(0x14, #"{"names":[]}"#)
        defer { l2.cancel() }
        let none = await HistorySheet.resume(nil, on: all)
        XCTAssertNil(none)
        XCTAssertEqual(sent(got2).1, ["all": true])
    }

    func testResumeErrorsKeepTheMacsWordsUnderTheirTitle() async throws {
        let (all, _, l1) = try await fakeMac(0x13, #"{"message":"2 resumed, 1 failed"}"#)
        defer { l1.cancel() }
        let summary = await HistorySheet.resume(nil, on: all)
        XCTAssertEqual(summary?.title, "Resume interrupted", "an all-run's alert is named after the action")
        XCTAssertEqual(summary?.message, "2 resumed, 1 failed")

        let (one, _, l2) = try await fakeMac(0x13, #"{"message":"docs: no history record of that name"}"#)
        defer { l2.cancel() }
        let named = await HistorySheet.resume("docs", on: one)
        XCTAssertEqual(named?.title, "Resume failed")
        XCTAssertEqual(named?.message, "docs: no history record of that name")
    }

    // MARK: - #668: Resume (no message), dch 1.27.0

    func testReviveNoMessageIsOffered() {
        XCTAssertTrue(SessionVerb.offered(["history", "revive", "revive_no_message"]).contains(.reviveNoMessage))
        XCTAssertFalse(SessionVerb.offered(["history", "revive"]).contains(.reviveNoMessage))
        XCTAssertFalse(SessionVerb.menuShown([.reviveNoMessage, .revive]), "no ⋯ item of its own")
    }

    /// #712: clipboard_max_side counts only together with clipboard.
    func testClipboardMaxSideOnlyWithClipboard() {
        XCTAssertEqual(SessionVerb.offered(["clipboard", "clipboard_max_side"]), [.clipboard, .clipboardMaxSide])
        XCTAssertEqual(SessionVerb.offered(["history", "clipboard_max_side"]), [.history], "never without clipboard")
        XCTAssertFalse(SessionVerb.menuShown([.clipboardMaxSide, .clipboard]), "no ⋯ item of its own")
    }

    /// "no_message" goes only as true; without it the frame's bytes are the plain revive's.
    func testReviveNoMessageFrames() async throws {
        func bytes(_ got: Box<(UInt8, Data)?>) -> String? { got.v.map { String(decoding: $0.1, as: UTF8.self) } }
        let (one, got1, l1) = try await fakeMac(0x14, #"{"names":["docs"]}"#)
        defer { l1.cancel() }
        let named = await HistorySheet.resume("docs", noMessage: true, on: one)
        XCTAssertNil(named)
        XCTAssertEqual(sent(got1).0, 0x0c)
        XCTAssertEqual(sent(got1).1, ["name": "docs", "no_message": true])
        XCTAssertTrue(bytes(got1)?.contains(#""no_message":true"#) == true, "a JSON bool, not 1")

        let (all, got2, l2) = try await fakeMac(0x14, #"{"names":[]}"#)
        defer { l2.cancel() }
        let none = await HistorySheet.resume(nil, noMessage: true, on: all)
        XCTAssertNil(none)
        XCTAssertEqual(sent(got2).1, ["all": true, "no_message": true])
        XCTAssertTrue(bytes(got2)?.contains(#""no_message":true"#) == true)

        let (plain, got3, l3) = try await fakeMac(0x14, #"{"names":["docs"]}"#)
        defer { l3.cancel() }
        _ = await HistorySheet.resume("docs", on: plain)
        XCTAssertEqual(bytes(got3), #"{"name":"docs"}"#, "no key at all without it")

        let (plainAll, got4, l4) = try await fakeMac(0x14, #"{"names":[]}"#)
        defer { l4.cancel() }
        _ = try await plainAll.revive(name: nil, noMessage: false)
        XCTAssertEqual(bytes(got4), #"{"all":true}"#)
    }

    func testNoMessageShownOnlyWithTheOp() {
        XCTAssertFalse(DchHistoryRow.noMessageShown([]), "an older Mac")
        XCTAssertFalse(DchHistoryRow.noMessageShown([.history, .revive, .pin, .forget]), "dch under 1.27.0")
        XCTAssertFalse(DchHistoryRow.noMessageShown([.reviveNoMessage]), "never without Resume itself")
        XCTAssertTrue(DchHistoryRow.noMessageShown(SessionVerb.offered(["history", "revive", "revive_no_message"])))
    }

    func testReviveNoMessageErrorKeepsTheMacsWords() async throws {
        let (one, _, l1) = try await fakeMac(0x13, #"{"message":"Resume (no message) needs dch 1.27.0"}"#)
        defer { l1.cancel() }
        let named = await HistorySheet.resume("docs", noMessage: true, on: one)
        XCTAssertEqual(named?.title, "Resume (no message) failed")
        XCTAssertEqual(named?.message, "Resume (no message) needs dch 1.27.0")

        let (all, _, l2) = try await fakeMac(0x13, #"{"message":"Resume (no message) needs dch 1.27.0"}"#)
        defer { l2.cancel() }
        let summary = await HistorySheet.resume(nil, noMessage: true, on: all)
        XCTAssertEqual(summary?.title, "Resume interrupted (no message)")
        XCTAssertEqual(summary?.message, "Resume (no message) needs dch 1.27.0")
    }

    func testRestartAllErrorIsTitledRestartStaleAgents() async throws {
        let (mac, got, l) = try await fakeMac(0x13, #"{"message":"1 restarted, 1 failed"}"#)
        defer { l.cancel() }
        let f = await SessionListView.attempt(SessionVerb.restart.failTitle(all: true), on: mac) { try await $0.restart(names: nil) }
        XCTAssertEqual(f?.title, "Restart stale agents")
        XCTAssertEqual(f?.message, "1 restarted, 1 failed")
        XCTAssertEqual(sent(got).1, ["all": true])
        XCTAssertEqual(SessionVerb.restart.failTitle(all: false), "Restart failed")
        XCTAssertEqual(SessionVerb.stop.failTitle(all: false), "Stop failed")
        XCTAssertEqual(SessionVerb.revive.failTitle(all: false), "Resume failed")
    }

    // MARK: - #634: pin 0x24, forget 0x25, forgetAll 0x26

    func testHistoryPinnedFlag() throws {
        let rows = try ProsperTransport.decodeHistory(Data("""
            [{"name":"keep","end":"exit 0","pinned":true},{"name":"docs","end":"exit 0"}]
            """.utf8))
        XCTAssertEqual(rows.map(\.pinned), [true, false], "an absent key is unpinned")
        XCTAssertEqual(rows.map(\.name), ["keep", "docs"], "the Mac's order stands")
    }

    func testPinAndUnpinFrames() async throws {
        let (on, got1, l1) = try await fakeMac(0x14, #"{"names":["docs"]}"#)
        defer { l1.cancel() }
        let pinned = try await on.pin(name: "docs", pin: true)
        XCTAssertEqual(pinned, ["docs"])
        XCTAssertEqual(sent(got1).0, 0x24)
        XCTAssertEqual(sent(got1).1, ["name": "docs", "pin": true])
        XCTAssertTrue((sent(got1).1?["pin"] as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false,
                      "pin is a JSON bool, as the Mac requires")

        let (off, got2, l2) = try await fakeMac(0x14, #"{"names":["docs"]}"#)
        defer { l2.cancel() }
        let unpinned = try await off.pin(name: "docs", pin: false)
        XCTAssertEqual(unpinned, ["docs"])
        XCTAssertEqual(sent(got2).1, ["name": "docs", "pin": false])
    }

    func testForgetAndForgetAllFrames() async throws {
        let (one, got1, l1) = try await fakeMac(0x14, #"{"names":["docs"]}"#)
        defer { l1.cancel() }
        let removed = try await one.forget(name: "docs")
        XCTAssertEqual(removed, ["docs"])
        XCTAssertEqual(sent(got1).0, 0x25)
        XCTAssertEqual(sent(got1).1, ["name": "docs"])

        let (all, got2, l2) = try await fakeMac(0x14, #"{"cleared":12,"skipped":2,"failed":1}"#)
        defer { l2.cancel() }
        let tally = try await all.forgetAll()
        XCTAssertEqual(tally, HistoryCleared(cleared: 12, skipped: 2, failed: 1))
        XCTAssertEqual(sent(got2).0, 0x26)
        XCTAssertEqual(sent(got2).1, [:], "forgetAll sends {}")
        XCTAssertThrowsError(try ProsperTransport.decodeCleared(Data(#"{"names":[]}"#.utf8)))
    }

    func testRenameErrorThrowsAndAlerts() async throws {
        let (mac, got, l) = try await fakeMac(0x13, #"{"message":"Couldn't rename t: no session: t"}"#)
        defer { l.cancel() }
        do { try await mac.rename(name: "t", alias: "x"); XCTFail("an error reply must throw") } catch {
            guard case TransportError.server(let m) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(m, "Couldn't rename t: no session: t")
        }
        XCTAssertEqual(sent(got).0, 0x06)
        let (again, _, l2) = try await fakeMac(0x13, #"{"message":"Couldn't rename t: no session: t"}"#)
        defer { l2.cancel() }
        let f = await SessionListView.rename("t", to: nil, on: again)
        XCTAssertEqual(f?.title, "Rename failed")
        XCTAssertEqual(f?.message, "Couldn't rename t: no session: t")
    }

    func testRenameOkSucceeds() async throws {
        let (mac, got, l) = try await fakeMac(0x14, "")
        defer { l.cancel() }
        try await mac.rename(name: "t", alias: "x")
        XCTAssertEqual(sent(got).1, ["name": "t", "alias": "x"])
    }

    func testPinErrorsComeThroughAsWritten() async throws {
        let (mac, _, l) = try await fakeMac(0x13, #"{"message":"Pin needs dch 1.25.0"}"#)
        defer { l.cancel() }
        do { _ = try await mac.pin(name: "docs", pin: true); XCTFail("an error reply must throw") } catch {
            guard case TransportError.server(let m) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(m, "Pin needs dch 1.25.0")
        }
        let (old, _, l2) = try await fakeMac(0x13, #"{"message":"docs: pinned (-f forgets it anyway)"}"#)
        defer { l2.cancel() }
        let f = await HistorySheet.act("docs", .remove, on: old)
        XCTAssertEqual(f?.title, "Remove failed")
        XCTAssertEqual(f?.message, "docs: pinned, unpin it first", "the -f hint never shows")
    }

    func testClearUnpinnedReportsOnce() async throws {
        let (mac, _, l) = try await fakeMac(0x14, #"{"cleared":12,"skipped":0,"failed":1}"#)
        defer { l.cancel() }
        let r = await HistorySheet.clear(on: mac)
        XCTAssertEqual(r?.title, "Clear unpinned")
        XCTAssertEqual(r?.message, "Cleared 12, 1 failed")
        XCTAssertEqual(DchHistoryRow.clearedLabel(HistoryCleared(cleared: 3, skipped: 1, failed: 0)), "Cleared 3")

        let (busy, _, l2) = try await fakeMac(0x13, #"{"message":"dch: busy with an earlier request"}"#)
        defer { l2.cancel() }
        let e = await HistorySheet.clear(on: busy)
        XCTAssertEqual(e?.message, "dch: busy with an earlier request")
    }

    func testDashLedNameSendsNothing() async throws {
        let (mac, got, l) = try await fakeMac(0x14, #"{"names":["-x"]}"#)
        defer { l.cancel() }
        do { _ = try await mac.forget(name: "-x"); XCTFail("a dash-led name must be refused") } catch {
            XCTAssertEqual(error.localizedDescription, "a session name starting with - can't be passed to dch")
        }
        do { _ = try await mac.pin(name: "--all", pin: true); XCTFail("a dash-led name must be refused") } catch {}
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(got.v, "no frame went out")
    }

    func testPinAndForgetGates() {
        func ops(_ json: String) -> Set<SessionVerb> {
            ProsperTransport.decodeMachineInfo(Data(json.utf8))?.ops ?? []
        }
        let new = ops(#"{"device_id":"d","ops":["history","revive","pin","forget"]}"#)
        let old = ops(#"{"device_id":"d","ops":["history","revive","restart","stop","library"]}"#)
        XCTAssertEqual(new, [.history, .revive, .pin, .forget])
        let row = DchHistoryRow(name: "docs", alias: nil, agentName: nil, end: "exit 0", lastSeen: 2, started: 1,
                                runtime: 1, cwd: nil, command: nil, takes: false)
        var pinned = row
        pinned.pinned = true
        XCTAssertEqual(DchHistoryRow.actions(row, ops: new), [.pin, .remove])
        XCTAssertEqual(DchHistoryRow.actions(pinned, ops: new), [.unpin], "a pinned row has no Remove")
        XCTAssertEqual(DchHistoryRow.actions(row, ops: [.forget]), [.remove])
        XCTAssertEqual(DchHistoryRow.actions(row, ops: [.pin]), [.pin])
        XCTAssertEqual(DchHistoryRow.actions(row, ops: old), [], "an older Mac: no swipes")
        XCTAssertEqual(DchHistoryRow.actions(row, ops: []), [], "no ops: no swipes")
        XCTAssertTrue(DchHistoryRow.clearShown([pinned, row], ops: new))
        XCTAssertFalse(DchHistoryRow.clearShown([pinned], ops: new), "nothing unpinned to clear")
        XCTAssertFalse(DchHistoryRow.clearShown([row], ops: old), "an older Mac: no Clear unpinned")
    }

    func testDemoRefusesTheHistoryEdits() async {
        do { _ = try await DemoTransport().pin(name: "docs", pin: true); XCTFail("demo must refuse") } catch {}
        do { _ = try await DemoTransport().forgetAll(); XCTFail("demo must refuse") } catch {
            XCTAssertEqual(error.localizedDescription, "Not supported here.")
        }
    }
}
