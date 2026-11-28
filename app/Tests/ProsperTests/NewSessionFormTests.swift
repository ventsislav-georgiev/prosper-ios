import XCTest
import Network
import SwiftUI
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

    /// A loopback host that records the first frame and answers `reply` (type, payload), then
    /// `late` 150 ms on (a 0x13 there closes, as serve's late no_group does).
    private func host(_ reply: (UInt8, String), late: (UInt8, String)? = nil) async throws -> (ProsperTransport, Box<[(UInt8, Data)]>, NWListener) {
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
                        if let late {
                            DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
                                c.send(content: FrameCodec.encode(late.0, Data(late.1.utf8)), contentContext: .finalMessage,
                                       isComplete: late.0 == 0x13, completion: .idempotent)
                            }
                        }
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

    /// #2110: dch 1.204's child re-check fails after serve's: its stderr line (0x10), then 0x13
    /// no_group. The form gets the error (shown inline, no finish), not a session that ends.
    func testLateNoGroupAfterOutputIsAnError() async throws {
        let (t, _, l) = try await host((0x10, "dch: --group: no group Gone in the config (no_group)\r\n"),
                                       late: (0x13, #"{"code":"no_group","message":"no such group in the config"}"#))
        defer { l.cancel() }
        do {
            _ = try await NewSessionForm.spawn(agent: false, name: "a", group: "Gone", on: t)
            XCTFail("a late no_group opened a session")
        } catch {
            XCTAssertEqual(error.localizedDescription, "no such group in the config")
        }
    }

    // MARK: Hosted (#2084 QA round 2: a later form ignored Create and the Group row)

    /// Every view under `root`.
    private func views(_ root: UIView) -> [UIView] { [root] + root.subviews.flatMap(views) }

    /// The form's rows top down: the name, its footer, the Group picker, Create, Create agent session.
    private func rows(_ root: UIView) -> [UICollectionViewCell] {
        views(root).compactMap { $0 as? UICollectionViewCell }.filter { $0.window != nil && !$0.isHidden }
            .sorted { $0.convert($0.bounds, to: nil).minY < $1.convert($1.bounds, to: nil).minY }
    }

    private func spin(_ s: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

    private func until(_ s: TimeInterval = 3, _ ok: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(s)
        while !ok(), Date() < end { spin(0.05) }
        return ok()
    }

    /// The list's presenter as SessionListView has it: the form's session pushes once the sheet has gone.
    private final class Presenter: ObservableObject {
        @Published var creating = false
        @Published var open: DchSession?
        var created: DchSession?
    }

    private struct Host: View {
        @ObservedObject var p: Presenter
        let transport: SessionTransport
        let groups: [SessionGroup]
        var body: some View {
            NavigationStack {
                Text("list")
                    .navigationDestination(isPresented: Binding(get: { p.open != nil }, set: { if !$0 { p.open = nil } })) {
                        TextField("terminal", text: .constant(p.open?.name ?? ""))
                    }
            }
            .sheet(isPresented: $p.creating, onDismiss: { if let s = p.created { p.created = nil; p.open = s } }) {
                NewSessionForm(host: "h", transport: transport, sessions: [], groups: groups, group: nil) { p.created = $0 }
            }
        }
    }

    /// Present, type, Create, the session pushes, back, again (QA saw later forms ignore Create and the
    /// Group row): each form opens full height, nothing in it is left mid-move once the keyboard is up,
    /// and a hit at Create and at the Group row lands on that row. The medium-detent desync itself did
    /// not show in a unit test; the full-height check guards the fix.
    func testALaterFormStillCreatesAfterASessionOpenedAndWentBack() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let p = Presenter()
        let root = UIHostingController(rootView: Host(p: p, transport: MockTransport(), groups: groups))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        spin(0.3)
        for round in 1...4 {
            p.creating = true
            XCTAssertTrue(until { root.presentedViewController?.view.window != nil }, "form \(round) up")
            let sheet = try XCTUnwrap(root.presentedViewController?.view)
            spin(0.8)
            XCTAssertLessThan(sheet.convert(sheet.bounds, to: nil).minY, window.bounds.height / 4,
                              "form \(round) opens full height: no detent for the keyboard to move")
            let field = try XCTUnwrap(views(sheet).compactMap { $0 as? UITextField }.first, "form \(round) field")
            field.inputView = UIView(frame: CGRect(x: 0, y: 0, width: 0, height: 336))   // a keyboard, with or without a hardware one
            field.becomeFirstResponder()
            field.insertText("s\(round)")
            spin(0.8)
            for v in sequence(first: sheet, next: \.superview) {   // nothing left mid-move: the hit-test geometry is the drawn one
                let l = v.layer, d = l.presentation() ?? l
                XCTAssertEqual(d.position.y, l.position.y, accuracy: 0.5, "form \(round): \(type(of: v)) drawn off its frame")
            }
            let r = rows(sheet)
            XCTAssertEqual(r.count, 5, "form \(round): name, footer, Group, Create, Create agent session")
            guard r.count == 5 else { return }
            let create = r[3]
            let f = create.convert(create.bounds, to: nil)
            XCTAssertTrue(sheet.convert(sheet.bounds, to: nil).contains(CGPoint(x: f.midX, y: f.midY)), "form \(round): Create \(f) off the form")
            let hit = window.hitTest(CGPoint(x: f.midX, y: f.midY), with: nil)
            XCTAssertTrue(hit?.isDescendant(of: create) == true, "form \(round): a tap at Create lands on \(hit.map { "\(type(of: $0))" } ?? "nothing")")
            let group = r[2].convert(r[2].bounds, to: nil)
            let groupHit = window.hitTest(CGPoint(x: group.maxX - 40, y: group.midY), with: nil)
            XCTAssertTrue(groupHit?.isDescendant(of: r[2]) == true, "form \(round): a tap at Group lands on \(groupHit.map { "\(type(of: $0))" } ?? "nothing")")
            // A unit test has no touch to send (SwiftUI's rows take no selection, its AX tree is off),
            // so the form's finish runs as Create's would: its session, then the sheet goes.
            field.resignFirstResponder()
            p.created = DchSession(name: "s\(round)", alias: nil)
            p.creating = false
            XCTAssertTrue(until { p.open?.name == "s\(round)" }, "form \(round): its session opened")
            XCTAssertTrue(until { root.presentedViewController == nil }, "form \(round) gone")
            spin(0.6)
            p.open = nil   // back to the list
            spin(0.2)      // the next form comes while the pop still runs, as a quick tap on + does
        }
    }

    /// "Create agent session" with a group: ONE 0x02 create carries the agent's command and the group.
    func testAgentInAGroupIsOneCreateWithBoth() async throws {
        let (t, requests, l) = try await host((0x10, "$ "))
        defer { l.cancel() }
        let name = try await NewSessionForm.spawn(agent: true, name: "a", group: "Reviews", on: t)
        XCTAssertEqual(name, "a")
        XCTAssertEqual(requests.v.count, 1, "one frame")
        XCTAssertEqual(requests.v.first?.0, 0x02)
        XCTAssertEqual(body(requests.v.first)["group"] as? String, "Reviews")
        XCTAssertEqual(body(requests.v.first)["command"] as? [String],
                       AgentCommand.argv(UserDefaults.standard.string(forKey: AgentCommand.key) ?? ""))
    }
}
