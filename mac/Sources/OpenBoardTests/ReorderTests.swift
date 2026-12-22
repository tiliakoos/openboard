import Foundation
@testable import OpenBoardKit

/**
 The order sessions are listed in: T3 Code's sidebar, a drag within it, and the board
 following along.
 */
func runReorderTests() {
    let alwaysAlive: (Int?) -> Bool = { _ in true }
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    func active(
        _ id: String, minute: Double, key: String? = nil, group: String? = nil, listed: Bool = true
    ) -> T3Code.Placed {
        let created = start.addingTimeInterval(minute * 60)
        return T3Code.Placed(
            id: id, groupID: group, isPinned: false, pinKey: nil, activeKey: key,
            activeKeyAt: created, createdAt: created, anchor: created, isListed: listed
        )
    }

    func pinned(_ id: String, key: String?, group: String? = nil) -> T3Code.Placed {
        T3Code.Placed(
            id: id, groupID: group, isPinned: true, pinKey: key, activeKey: nil,
            activeKeyAt: .distantPast, createdAt: start, anchor: start, isListed: true
        )
    }

    func sidebar(_ threads: [T3Code.Placed]) -> T3Code.SidebarSnapshot {
        var snapshot = T3Code.SidebarSnapshot()
        snapshot.threads = threads
        return snapshot
    }

    func order(_ threads: [T3Code.Placed]) -> [String] { sidebar(threads).rows().map(\.threadID) }

    /// The order once T3 has applied the move, or nil if it has no such place.
    func move(_ id: String, beside target: String, below: Bool, in threads: [T3Code.Placed]) -> [String]? {
        let now = start.addingTimeInterval(86_400)
        let before = sidebar(threads)
        let moves = T3Code.sidebarMoves(
            moving: id, beside: target, below: below, in: before.rows(), now: now
        )
        guard !moves.isEmpty else { return nil }
        let after = moves.reduce(before) { $0.applying($1, at: now) }
        expect(moves.allSatisfy { after.reflects($0) && !before.reflects($0) })
        return after.rows().map(\.threadID)
    }

    // MARK: - T3's keys

    test("order keys are the ones T3's own code makes") {
        // Produced by T3's `pinOrderKeyBetween` and `activeOrderKeyAt`, not by this port.
        expectEqual(T3Code.impliedOrderKey(at: Date(timeIntervalSince1970: 0)), "0zzzzzzzzzzn")
        expectEqual(T3Code.impliedOrderKey(at: Date(timeIntervalSince1970: 1_797_900_000.123)), "0zrkdzdspfgn")
        expectEqual(T3Code.impliedOrderKey(at: Date(timeIntervalSince1970: 1_797_953_461.091)), "0zrkduqswyen")
        expectEqual(T3Code.orderKey(between: "ai", and: "ck"), "b")
        expectEqual(T3Code.orderKey(between: nil, and: nil), "n")
    }

    test("keys T3 could not have written, or out of order, give none") {
        expect(T3Code.orderKey(between: "ceba", and: "abba") == nil)
        expect(T3Code.orderKey(between: "a", and: "c") == nil, "a trailing a leaves no room")
        expect(T3Code.orderKey(between: "b", and: "b") == nil)
        expect(T3Code.orderKey(between: "B1", and: nil) == nil)
    }

    test("there is always room for one more between two threads") {
        var low = T3Code.impliedOrderKey(at: start.addingTimeInterval(1)), high = T3Code.impliedOrderKey(at: start)
        for step in 0..<200 {
            guard let key = T3Code.orderKey(between: low, and: high) else {
                expect(false, "no key at step \(step)")
                return
            }
            expect(low < key && key < high, "step \(step)")
            if step.isMultiple(of: 2) { low = key } else { high = key }
        }
    }

    // MARK: - the sidebar

    test("pinned threads come first in their own order, then active ones newest first") {
        expectEqual(
            order([
                active("old", minute: 1), pinned("p2", key: "h"), active("new", minute: 9),
                pinned("unplaced", key: nil), pinned("p1", key: "d"), active("dragged", minute: 5, key: "n"),
            ]),
            ["p1", "p2", "unplaced", "new", "old", "dragged"],
            "a plain key sorts after every timed one, as in T3"
        )
    }

    test("groups come before other active threads, each in one block, oldest member first") {
        expectEqual(
            order([
                active("alone", minute: 99), active("a2", minute: 8, group: "a"), active("b1", minute: 5, group: "b"),
                active("a1", minute: 1, group: "a"), active("a3", minute: 9, group: "a"),
            ]),
            ["b1", "a1", "a2", "a3", "alone"]
        )
        // Settled, its first thread is not listed, but the group stays where it was.
        expectEqual(
            order([
                active("a1", minute: 1, group: "a", listed: false), active("a2", minute: 8, group: "a"),
                active("b1", minute: 5, group: "b"),
            ]),
            ["b1", "a2"]
        )
    }

    test("one pinned thread takes its whole group under Pinned") {
        let threads = [
            pinned("p", key: "d"), active("g2", minute: 3, group: "g"), pinned("lead", key: "h", group: "g"),
            active("new", minute: 9), pinned("q", key: "m"),
        ]
        expectEqual(order(threads), ["p", "lead", "g2", "q", "new"])
        let rows = sidebar(threads).rows()
        expectEqual(rows.filter(\.isMovable).map(\.threadID), ["p", "lead", "q", "new"], "T3 keeps no place for g2")
    }

    test("the order is read from a snapshot, without threads T3 does not list") {
        let json = """
        {"projects": [], "threads": [
          {"id": "old", "createdAt": "2026-12-22T10:00:00.000Z"},
          {"id": "back", "createdAt": "2026-12-01T10:00:00.000Z", "unsettledAt": "2026-12-22T12:00:00.000Z"},
          {"id": "new", "createdAt": "2026-12-22T11:00:00.000Z", "activeOrderKey": null},
          {"id": "settled", "createdAt": "2026-12-22T13:00:00.000Z", "settledOverride": "settled"},
          {"id": "child", "createdAt": "2026-12-22T13:00:00.000Z", "lineage": {"relationshipToParent": "subagent"}},
          {"id": "in", "createdAt": "2026-12-20T11:00:00.000Z", "group": {"id": "g", "name": "G"}},
          {"id": "pin", "createdAt": "2026-12-01T10:00:00.000Z", "pinnedAt": "2026-12-02T10:00:00.000Z", "pinOrderKey": "d"}
        ]}
        """
        let snapshot = try JSONDecoder().decode(T3Code.ShellSnapshot.self, from: Data(json.utf8))
        var state = T3Code.State()
        let update = state.apply(snapshot, now: start)
        expectEqual(update.sidebar.rows().map(\.threadID), ["pin", "in", "back", "new", "old"])
    }

    test("a thread lands exactly where it is dropped") {
        let rows = [active("a", minute: 4), active("b", minute: 3), active("c", minute: 2), active("d", minute: 1)]
        expectEqual(move("d", beside: "b", below: false, in: rows), ["a", "d", "b", "c"])
        expectEqual(move("a", beside: "c", below: true, in: rows), ["b", "c", "a", "d"])
        expectEqual(move("a", beside: "d", below: true, in: rows), ["b", "c", "d", "a"])
        expectEqual(move("c", beside: "a", below: false, in: rows), ["c", "a", "b", "d"])
        let pins = [pinned("x", key: "d"), pinned("y", key: "g"), pinned("z", key: "h")]
        expectEqual(move("z", beside: "x", below: false, in: pins + rows), ["z", "x", "y", "a", "b", "c", "d"])
        expectEqual(move("x", beside: "y", below: true, in: pins + rows), ["y", "x", "z", "a", "b", "c", "d"])
    }

    test("a thread moves within its group, and the group stays where it was") {
        let threads = [
            active("a1", minute: 1, group: "a"), active("a2", minute: 2, group: "a"),
            active("a3", minute: 3, group: "a"), active("b1", minute: 9, group: "b"),
            active("c1", minute: 0, group: "c"),
        ]
        expectEqual(order(threads), ["b1", "a1", "a2", "a3", "c1"])
        expectEqual(move("a1", beside: "a3", below: true, in: threads), ["b1", "a2", "a3", "a1", "c1"])
        expectEqual(move("a3", beside: "a1", below: false, in: threads), ["b1", "a3", "a1", "a2", "c1"])
        expect(move("a1", beside: "b1", below: true, in: threads) == nil, "not into another group")
    }

    test("a thread dropped beside a group lands outside it") {
        let threads = [
            pinned("p", key: "d"), pinned("g1", key: "h", group: "g"), pinned("g2", key: "t", group: "g"),
            pinned("q", key: "m"),
        ]
        expectEqual(order(threads), ["p", "g1", "g2", "q"], "q's key is between the group's")
        expectEqual(move("p", beside: "g1", below: true, in: threads), ["g1", "g2", "p", "q"])
        expectEqual(move("q", beside: "g2", below: false, in: threads), ["p", "q", "g1", "g2"])
    }

    test("a thread started after a drop at the top still lists above it") {
        let threads = [active("a", minute: 2), active("b", minute: 1)]
        let moves = T3Code.sidebarMoves(
            moving: "b", beside: "a", below: false, in: sidebar(threads).rows(), now: start.addingTimeInterval(600)
        )
        let after = moves.reduce(sidebar(threads + [active("later", minute: 11)])) { $0.applying($1, at: start) }
        expectEqual(after.rows().map(\.threadID), ["later", "b", "a"])
    }

    test("no move across sections, or beside a pin with no place") {
        let rows = [pinned("p", key: "d"), pinned("unplaced", key: nil), active("a", minute: 1)]
        expect(move("a", beside: "p", below: true, in: rows) == nil)
        expect(move("p", beside: "unplaced", below: true, in: rows) == nil)
        expect(move("ghost", beside: "a", below: true, in: rows) == nil)
        expect(move("a", beside: "a", below: true, in: rows) == nil)
    }

    test("a move is one RPC frame, by section") {
        for (isPinned, type) in [(true, "thread.pin.reorder"), (false, "thread.active.reorder")] {
            let data = T3Code.reorderRequest(
                T3Code.SidebarMove(threadID: "t1", isPinned: isPinned, key: "h"), commandID: "openboard:abc"
            )
            let object = try Harness.require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            expectEqual(object["tag"] as? String, "orchestration.dispatchCommand")
            let payload = try Harness.require(object["payload"] as? [String: Any])
            expectEqual(payload["type"] as? String, type)
            expectEqual(payload["threadId"] as? String, "t1")
            expectEqual(payload["orderKey"] as? String, "h")
        }
    }

    // MARK: - the board follows

    func ids(_ registry: SessionRegistry) -> [String?] { registry.occupancy().map { $0.entry?.sessionID } }

    test("sessions sit in T3's order, others after them, and newcomers slot in") {
        var registry = SessionRegistry()
        for id in ["cli", "a", "b"] { _ = registry.claim(sessionID: id, isAlive: alwaysAlive) }
        expect(registry.arrange(by: ["c", "b", "a"]))
        expectEqual(ids(registry), ["b", "a", "cli", nil, nil, nil])
        expect(!registry.arrange(by: ["c", "b", "a"]), "nothing moved")

        let new = registry.claim(sessionID: "c", state: .working, isAlive: alwaysAlive)
        expectEqual(new.entry?.slot, 1, "the key it ended up on, not the one it was given")
        expectEqual(ids(registry), ["c", "b", "a", "cli", nil, nil])
    }

    test("following T3 changes keys and nothing else, and skips action keys") {
        var registry = SessionRegistry()
        registry.reserve([2])
        for id in ["a", "b", "c"] { _ = registry.claim(sessionID: id, isAlive: alwaysAlive) }
        let before = registry.entries
        registry.arrange(by: ["c", "b", "a"])
        expectEqual(ids(registry), ["c", nil, "b", "a", nil, nil])
        for entry in before {
            var after = try Harness.require(registry.entry(forSession: entry.sessionID))
            after.slot = entry.slot
            expectEqual(after, entry)
        }
    }

    test("T3's order never decides who has a key") {
        var registry = SessionRegistry()
        for i in 1...6 { _ = registry.claim(sessionID: "s\(i)", state: .working, now: start, isAlive: alwaysAlive) }
        _ = registry.claim(sessionID: "top", state: .working, now: start, isAlive: alwaysAlive)
        registry.arrange(by: ["top", "s6", "s5", "s4", "s3", "s2", "s1"])
        expectEqual(ids(registry), ["s6", "s5", "s4", "s3", "s2", "s1"])
        expect(registry.waitingEntry(forSession: "top") != nil)
    }

    test("a session T3 does not list is placed by hand, and stays there") {
        var registry = SessionRegistry()
        for id in ["a", "b", "c", "d"] { _ = registry.claim(sessionID: id, isAlive: alwaysAlive) }
        expect(registry.place(sessionID: "d", beside: "b", below: false))
        expectEqual(ids(registry), ["a", "d", "b", "c", nil, nil])
        expect(registry.place(sessionID: "a", beside: "c", below: true))
        expectEqual(ids(registry), ["d", "b", "c", "a", nil, nil])
        registry.arrange(by: ["c"])
        expectEqual(ids(registry), ["c", "d", "b", "a", nil, nil])
        expect(!registry.place(sessionID: "a", beside: "ghost", below: true))
        expect(!registry.place(sessionID: "a", beside: "a", below: true))
    }

    // MARK: - without the pad

    test("off the board, everything is shown but what was taken off and idle chats") {
        let shown = SessionRegistry.isShownWithoutPad
        expect(shown(.working, false, false))
        expect(shown(.done, false, false))
        expect(!shown(.working, true, false), "taken off by hand")
        expect(!shown(.idle, false, false), "only seen listed")
        expect(shown(.idle, false, true), "put back by hand")
    }

    test("a session with no key can be taken off and put back, and nobody loses a key") {
        var registry = SessionRegistry()
        for i in 1...7 { _ = registry.claim(sessionID: "s\(i)", state: .working, now: start, isAlive: alwaysAlive) }
        expect(registry.hold(sessionID: "s7"))
        registry.release(sessionID: "s1")
        expect(registry.rebalance(now: start, isAlive: alwaysAlive).isEmpty, "held stays off")

        _ = registry.claim(sessionID: "s8", state: .working, now: start, isAlive: alwaysAlive)
        expect(registry.putBack(sessionID: "s7"))
        expect(registry.rebalance(now: start, isAlive: alwaysAlive).isEmpty)
        expectEqual(registry.entries.count, 6)
        registry.release(sessionID: "s2")
        expectEqual(registry.rebalance(now: start, isAlive: alwaysAlive).map(\.entry.sessionID), ["s7"])
        expect(!registry.hold(sessionID: "s7"), "on a key now: that is bench")
    }

    test("one put back by hand stays listed after its half hour") {
        var registry = SessionRegistry()
        for i in 1...7 { _ = registry.claim(sessionID: "s\(i)", state: .working, now: start, isAlive: alwaysAlive) }
        registry.setState(sessionID: "s7", to: .done, now: start)
        let later = start.addingTimeInterval(3600)
        expect(registry.listedWaiting(now: later).isEmpty)
        registry.putBack(sessionID: "s7")
        expectEqual(registry.listedWaiting(now: later).map(\.sessionID), ["s7"])
    }

    // MARK: - the drag

    typealias Row = RowDrag.Row

    func target(_ from: Int, _ rowsDown: Double, in rows: [Row]) -> Int {
        RowDrag.target(from: from, offset: rowsDown * 44, rowHeight: 44, rows: rows)
    }

    test("a dragged row lands on the nearest row of its own lane") {
        let rows = [
            Row(lane: "pinned"), Row(lane: "pinned"),
            Row(lane: "active"), Row(lane: "active"), Row(lane: "active"), Row(lane: nil),
        ]
        expectEqual(target(2, 0.4, in: rows), 2)
        expectEqual(target(2, 0.6, in: rows), 3)
        expectEqual(target(2, 20, in: rows), 4, "never past the last of its lane")
        expectEqual(target(4, -20, in: rows), 2, "nor above the pinned ones")
        expectEqual(target(1, -1, in: rows), 0)
        expectEqual(target(5, -3, in: rows), 5, "a row with no lane does not move")
        expectEqual((0...5).map { RowDrag.shift(of: $0, from: 1, to: 3) }, [0, 0, -1, -1, 0, 0])
        expectEqual((0...5).map { RowDrag.shift(of: $0, from: 4, to: 2) }, [0, 0, 1, 1, 0, 0])
    }

    test("a row jumps over a group, and a group's rows stay inside it") {
        let member = Row(lane: "pinned", block: "g")
        let rows = [
            Row(lane: "pinned"), member, member, Row(lane: "pinned", block: "g", isMovable: false),
            Row(lane: "pinned"),
        ]
        expectEqual(target(0, 1, in: rows), 0, "nearer its own place than past the group")
        expectEqual(target(0, 2, in: rows), 3)
        expectEqual(target(0, 3, in: rows), 3)
        expectEqual(target(4, -1, in: rows), 4)
        expectEqual(target(4, -2, in: rows), 1)
        expectEqual(target(4, -4, in: rows), 0)
        expectEqual(target(1, 9, in: rows), 2, "not past the member T3 keeps no place for")
        expectEqual(target(2, -9, in: rows), 1)
        expectEqual(target(3, -1, in: rows), 3)
    }
}
