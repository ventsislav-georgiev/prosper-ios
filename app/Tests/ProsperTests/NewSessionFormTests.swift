import XCTest
import Network
@testable import Prosper

/// #2084: the New session form's Group picker: the create frame's "group", the create_group op,
/// the groups offered, Automatic's preview, the tab's preselect and the no_group refusal.
@MainActor
final class NewSessionFormTests: XCTestCase {
    private let groups = [SessionGroup(id: "sidekicks", name: "Sidekicks", pattern: "-qa"),
                          SessionGroup(id: "g2", name: "Reviews", pattern: "^rev"),
                          SessionGroup(id: "g3", name: "-flag", pattern: "zz")]

    func testCreateGroupOpParses() {
        XCTAssertEqual(SessionVerb.offered(["create", "create_group"]), [.create, .createGroup])
        XCTAssertFalse(SessionVerb.offered(["create"]).contains(.createGroup))
        XCTAssertFalse(SessionVerb.createGroup.allowed(server: "dch", ops: [.create]))
    }

    func testChoicesDropTheOffSidekicksGroupAndFlagNames() {
        XCTAssertEqual(NewSessionForm.choices(groups).map(\.name), ["Sidekicks", "Reviews"])
        let off = [SessionGroup(id: "sidekicks", name: "Sidekicks", pattern: "  "), groups[1]]
        XCTAssertEqual(NewSessionForm.choices(off).map(\.name), ["Reviews"])
        let named = [SessionGroup(id: "x", name: "Sidekicks", pattern: "")]
        XCTAssertEqual(NewSessionForm.choices(named).map(\.name), ["Sidekicks"], "only the legacy id is off")
    }

    func testAutomaticPreviewIsTheListSplit() {
        for name in ["web-qa", "review-1", "rev-2", "plain", "zz", " "] {
            let split = DchSession.grouped([DchSession(name: name.trimmingCharacters(in: .whitespaces), alias: nil)], groups)
            let line = split.sections.first.map { "Automatic (\($0.group.name))" } ?? "Automatic"
            XCTAssertEqual(NewSessionForm.automatic(name, groups), name == " " ? "Automatic" : line, name)
        }
        XCTAssertEqual(NewSessionForm.automatic("web-qa", groups), "Automatic (Sidekicks)")
        XCTAssertEqual(NewSessionForm.automatic("rev-2", groups), "Automatic (Reviews)")
        XCTAssertEqual(NewSessionForm.automatic("plain", groups), "Automatic")
    }

    func testTheChosenTabPreselects() {
        let list = ["main", "web-qa", "rev-1", "zz"].map { DchSession(name: $0, alias: nil) }
        let g = DchSession.grouped(list, groups)
        XCTAssertEqual(NewSessionForm.preselected(g, tab: "g2"), "Reviews")
        XCTAssertEqual(NewSessionForm.preselected(g, tab: "sidekicks"), "Sidekicks")
        XCTAssertNil(NewSessionForm.preselected(g, tab: nil), "Sessions opens on Automatic")
        XCTAssertNil(NewSessionForm.preselected(g, tab: "g3"), "a flag-like name is no choice")
        XCTAssertNil(NewSessionForm.preselected(g, tab: "gone"))
    }

    // MARK: The wire

    /// A loopback host that records the first frame and answers `reply` (type, payload).
    private func host(_ reply: (UInt8, String)) async throws -> (ProsperTransport, Box<[(UInt8, Data)]>, NWListener) {
        let requests = Box<[(UInt8, Data)]>([])
        let listener = try loopbackServer { c in
            let buf = Box(Data())
            func read() {
                c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, err in
                    if let d { buf.v.append(d) }
                    if let frame = try? FrameCodec.pop(&buf.v) {
                        requests.v.append(frame)
                        c.send(content: FrameCodec.encode(reply.0, Data(reply.1.utf8)), contentContext: .finalMessage,
                               isComplete: reply.0 == 0x13, completion: .idempotent)
                    }
                    if done || err != nil { c.cancel() } else { read() }
                }
            }
            read()
        }
        let end = Date().addingTimeInterval(3)
        while (listener.port?.rawValue ?? 0) == 0 {
            if Date() > end { throw XCTSkip("loopback listener never came up") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return (ProsperTransport(host: "127.0.0.1", port: listener.port!.rawValue), requests, listener)
    }

    private func body(_ frame: (UInt8, Data)?) -> [String: Any] {
        frame.flatMap { try? JSONSerialization.jsonObject(with: $0.1) as? [String: Any] } ?? [:]
    }

    func testCreateSendsGroupOnlyWhenChosen() async throws {
        let (t, requests, l) = try await host((0x10, "$ "))
        defer { l.cancel() }
        let name = try await AgentCommand.spawn(name: "a", command: [], group: "Reviews", on: t)
        XCTAssertEqual(name, "a")
        XCTAssertEqual(requests.v.first?.0, 0x02)
        XCTAssertEqual(body(requests.v.first)["group"] as? String, "Reviews")
        XCTAssertEqual(body(requests.v.first)["command"] as? [String], [], "empty: dch's $SHELL")
        _ = try await AgentCommand.spawn(name: "b", command: ["sh"], group: nil, on: t)
        XCTAssertEqual(requests.v.count, 2)
        XCTAssertNil(body(requests.v.last)["group"], "Automatic sends no key")
        XCTAssertEqual(body(requests.v.last)["name"] as? String, "b")
    }

    func testNoGroupIsAnErrorAndNoSession() async throws {
        let (t, _, l) = try await host((0x13, #"{"code":"no_group","message":"no such group in the config"}"#))
        defer { l.cancel() }
        do {
            _ = try await AgentCommand.spawn(name: "a", command: [], group: "Gone", on: t)
            XCTFail("no_group opened a session")
        } catch {
            XCTAssertEqual(error.localizedDescription, "no such group in the config")
        }
    }
}
