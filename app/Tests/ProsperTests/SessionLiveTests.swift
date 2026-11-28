import XCTest
@testable import Prosper

/// #2086: the session screen's row, live over the watch stream while it's wanted, else (or once
/// the stream fails) the #2081 list refresh.
@MainActor
final class SessionLiveTests: XCTestCase {
    private let session = DchSession(name: "t")

    private func row(_ agents: Int, shells: Int = 0) -> DchSession {
        var r = DchSession(name: "t"); r.agents = agents; r.shells = shells; return r
    }

    private func waitUntil(_ what: String, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(5)
        while !cond() {
            if Date() > end { XCTFail("timed out waiting for: \(what)"); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// The screen's loop, each row it applies collected; `waits` counts the refresh's waits.
    private func run(_ spy: SpyTransport, watch: Bool, _ rows: Box<[DchSession]>, _ waits: Box<Int>) -> Task<Void, Never> {
        let s = session
        return Task {
            await TerminalScreen.keepLive(s, over: spy, watch: watch, device: "phone-1",
                                          sleep: { waits.v += 1; try? await Task.sleep(nanoseconds: 20_000_000) }) { rows.v.append($0) }
        }
    }

    func testAListEventUpdatesTheRowWithNoPeriodicList() async throws {
        let spy = SpyTransport()
        spy.events = [.heartbeat, .list([DchSession(name: "other"), row(2, shells: 1)]), .list([row(3)])]
        let rows = Box<[DchSession]>([]), waits = Box(0)
        let task = run(spy, watch: true, rows, waits)
        try await waitUntil("both lists applied") { rows.v.count == 2 }
        XCTAssertEqual(rows.v.map(\.agents), [2, 3], "the row by name from each list")
        XCTAssertEqual(rows.v.first?.shells, 1)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(spy.watches, 1)
        XCTAssertEqual(spy.lists, 0, "the stream, not the refresh")
        XCTAssertEqual(waits.v, 0)
        task.cancel()
        await task.value
    }

    func testNotWantedUsesTheRefresh() async throws {
        let spy = SpyTransport()
        spy.list = [row(4)]
        spy.events = [.list([row(9)])]
        let rows = Box<[DchSession]>([]), waits = Box(0)
        let task = run(spy, watch: false, rows, waits)
        try await waitUntil("a list at once, then another after a wait") { spy.lists >= 2 }
        task.cancel()
        await task.value
        XCTAssertEqual(spy.watches, 0, "no stream")
        XCTAssertEqual(rows.v.first?.agents, 4)
        XCTAssertGreaterThanOrEqual(waits.v, 1)
    }

    func testARefusedStreamFallsBackToTheRefresh() async throws {
        let spy = SpyTransport()
        spy.list = [row(5)]   // events nil: the stream is refused
        let rows = Box<[DchSession]>([]), waits = Box(0)
        let task = run(spy, watch: true, rows, waits)
        try await waitUntil("the refresh lists, twice") { spy.lists >= 2 }
        task.cancel()
        await task.value
        XCTAssertEqual(spy.watches, 1, "not reopened: the refresh for the rest of the screen")
        XCTAssertEqual(rows.v.first?.agents, 5)
    }
}
