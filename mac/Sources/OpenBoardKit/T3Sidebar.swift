import Foundation

/**
 The order T3 Code's sidebar lists threads in, and moving a thread within it.

 Ported from T3's `threadSort.ts`, `threadGroups.ts` and `threadList.ts` (in
 `packages/client-runtime/src/state/`) and `packages/shared/src/pinOrderKey.ts`. The keys
 must match T3's byte for byte: a move writes one, and T3 sorts it against its own.

 Pinned threads come first, then groups, then the rest. Each sorts by a string key, smaller
 first. A drag in T3 stores the key; an active thread nobody dragged has one implied by
 when it was created or un-settled, newest first. So replies and finished turns move
 nothing — only a new, un-settled, pinned or dragged thread does.

 A group is one block, at its oldest member's place, and one pinned member puts the whole
 group under Pinned.

 T3's Working shelf and compact sidebar order threads differently. Both are off by default
 and neither is on its server to ask about.
 */
extension T3Code {
    public struct SidebarRow: Sendable, Equatable {
        public enum Section: Int, Sendable { case pinned, grouped, active }

        public let threadID: String
        public let section: Section
        /// The group it is listed in.
        public let groupID: String?
        /// Where it sorts. Nil only for a pinned thread T3 has stored no place for, which
        /// lists last.
        public let key: String?
        /// Pinned itself, rather than listed there because its group is.
        public let isPinned: Bool

        public var sessionID: String { T3Code.sessionPrefix + threadID }
        /// T3 keeps no place for an unpinned member of a pinned group.
        public var isMovable: Bool { section != .pinned || isPinned }
    }

    /// One thread's new place, to send to T3.
    public struct SidebarMove: Sendable, Equatable {
        public let threadID: String
        public let isPinned: Bool
        public let key: String
    }

    /// What the order is worked out from.
    struct Placed: Sendable, Equatable {
        let id: String
        let groupID: String?
        let isPinned: Bool
        /// The keys a drag stored, for each section.
        var pinKey: String?
        var activeKey: String?
        /// When `activeKey` was.
        var activeKeyAt: Date
        let createdAt: Date
        /// When it was created or last un-settled.
        let anchor: Date
        /// Listed, as opposed to a settled or snoozed thread that only holds its group's place.
        let isListed: Bool
    }

    /// Every thread that can affect the sidebar's order, as of one snapshot.
    public struct SidebarSnapshot: Sendable, Equatable {
        var threads: [Placed] = []

        public init() {}

        init(_ snapshot: ShellSnapshot, now: Date) {
            threads = snapshot.threads.compactMap { thread in
                let isListed = T3Code.isEligible(thread, now: now)
                // Nearly every thread is neither, and dates are slow to parse.
                guard isListed || thread.group != nil, thread.archivedAt == nil,
                      thread.deletedAt == nil, thread.lineage?.relationshipToParent != "subagent"
                else { return nil }
                let date = { (value: String?) in value.flatMap(T3Code.date(from:)) ?? .distantPast }
                let created = date(thread.createdAt)
                return Placed(
                    id: thread.id, groupID: thread.group?.id, isPinned: thread.pinnedAt != nil,
                    pinKey: thread.pinOrderKey, activeKey: thread.activeOrderKey,
                    activeKeyAt: date(thread.activeOrderAt), createdAt: created,
                    anchor: max(created, date(thread.unsettledAt)), isListed: isListed
                )
            }
        }

        /// Whether T3 reports this thread where `move` put it.
        public func reflects(_ move: SidebarMove) -> Bool {
            threads.first { $0.id == move.threadID }
                .map { (move.isPinned ? $0.pinKey : $0.activeKey) == move.key } ?? false
        }

        /// The snapshot as it will be once T3 has applied `move`. Unchanged if the thread
        /// is gone, or has been pinned or unpinned since.
        public func applying(_ move: SidebarMove, at now: Date) -> SidebarSnapshot {
            var next = self
            if let index = threads.firstIndex(where: {
                $0.id == move.threadID && $0.isPinned == move.isPinned
            }) {
                if move.isPinned {
                    next.threads[index].pinKey = move.key
                } else {
                    next.threads[index].activeKey = move.key
                    next.threads[index].activeKeyAt = now
                }
            }
            return next
        }

        /// Top to bottom, as the sidebar shows them.
        public func rows() -> [SidebarRow] {
            let listed = threads.filter(\.isListed)
            let pinnedGroups = Set(listed.filter(\.isPinned).compactMap(\.groupID))
            let inPinned = { (thread: Placed) in
                thread.isPinned || thread.groupID.map(pinnedGroups.contains) ?? false
            }
            let created = Dictionary(
                listed.map { ($0.id, $0.createdAt) }, uniquingKeysWith: { first, _ in first }
            )

            let pinned = listed.filter(inPinned)
            let pinnedKeys = T3Code.groupKeys(pinned.map { ($0, $0.pinKey, .distantPast) }) { _ in nil }
            let pinnedRows = pinned.map { thread in
                SidebarRow(
                    threadID: thread.id, section: .pinned, groupID: thread.groupID,
                    key: thread.groupID == nil ? thread.pinKey : pinnedKeys[thread.id],
                    isPinned: thread.isPinned
                )
            }

            let implied = { (thread: Placed) in T3Code.impliedOrderKey(at: thread.anchor) }
            let activeKeys = T3Code.groupKeys(
                threads.map { ($0, $0.activeKey, $0.activeKeyAt) }, impliedPlace: implied
            )
            let activeRows = listed.filter { !inPinned($0) }.map { thread in
                SidebarRow(
                    threadID: thread.id, section: thread.groupID == nil ? .active : .grouped,
                    groupID: thread.groupID,
                    key: activeKeys[thread.id] ?? thread.activeKey ?? implied(thread),
                    isPinned: false
                )
            }

            let sorted = { (rows: [SidebarRow]) in
                rows.sorted { a, b in
                    switch (a.key, b.key) {
                    case let (x?, y?) where x != y: return x < y
                    case (_?, nil): return true
                    case (nil, _?): return false
                    case (nil, nil) where created[a.threadID] != created[b.threadID]:
                        return created[a.threadID] ?? .distantPast > created[b.threadID] ?? .distantPast
                    default: return a.threadID < b.threadID
                    }
                }
            }
            return T3Code.blocks(of: sorted(pinnedRows)).flatMap { $0 }
                + T3Code.blocks(of: sorted(activeRows.filter { $0.section == .grouped })).flatMap { $0 }
                + sorted(activeRows.filter { $0.section == .active })
        }
    }

    /**
     The keys grouped threads sort by, by thread id.

     A group sits at its oldest member's place. A member nobody has moved lists below that
     one, and below the members moved before it was created.
     */
    private static func groupKeys(
        _ threads: [(thread: Placed, key: String?, movedAt: Date)],
        impliedPlace: (Placed) -> String?
    ) -> [String: String] {
        var keys: [String: String] = [:]
        let grouped = threads.filter { $0.thread.groupID != nil }
        for members in Dictionary(grouping: grouped, by: \.thread.groupID).values {
            let members = members.sorted {
                let (a, b) = ($0.thread, $1.thread)
                return a.createdAt != b.createdAt ? a.createdAt < b.createdAt : a.id < b.id
            }
            let moved = members.filter { $0.key != nil }
            let place = members[0].key ?? impliedPlace(members[0].thread)
            var floor = members[0].key == nil ? place : moved.compactMap(\.key).min()
            for (index, member) in members.enumerated() {
                var key = index == 0 ? place : member.key
                if key == nil {
                    let above = moved.filter { $0.movedAt < member.thread.createdAt }.compactMap(\.key)
                    key = (above + [floor].compactMap { $0 }).max().map { $0 + "n" }
                    floor = key
                }
                keys[member.thread.id] = key
            }
        }
        return keys
    }

    /// Consecutive rows as T3 lists them: a group together at its highest member's place,
    /// every other thread by itself.
    private static func blocks(of rows: [SidebarRow]) -> [[SidebarRow]] {
        let groups = Dictionary(grouping: rows, by: \.groupID)
        var placed: Set<String> = []
        return rows.compactMap { row in
            guard let group = row.groupID else { return [row] }
            return placed.insert(group).inserted ? groups[group] : nil
        }
    }

    /**
     The writes that put a thread directly above or below `target`. Empty when T3 has no
     such place: a thread that is not listed, one in another section, or in another group.

     A thread in no group takes one key, and beside a group lands outside it. Within a
     group every movable member takes a new key: the group sits at one member's place, so
     moving that member alone would take the group with it.

     `rows` is the whole sidebar in order, not just the threads the menu bar shows — the
     neighbours that bound the keys are T3's.
     */
    public static func sidebarMoves(
        moving threadID: String, beside target: String, below: Bool,
        in rows: [SidebarRow], now: Date
    ) -> [SidebarMove] {
        guard threadID != target,
              let moved = rows.first(where: { $0.threadID == threadID }), moved.isMovable,
              let beside = rows.first(where: { $0.threadID == target }),
              beside.section == moved.section
        else { return [] }
        let blocks = blocks(of: rows.filter { $0.section == moved.section })
        var others = blocks
        let place: Int
        let writes: [SidebarRow]
        if let group = moved.groupID {
            guard beside.groupID == group, beside.isMovable,
                  let index = blocks.firstIndex(where: { $0[0].groupID == group })
            else { return [] }
            var members = blocks[index].filter { $0.isMovable && $0.threadID != threadID }
            guard let at = members.firstIndex(where: { $0.threadID == target }) else { return [] }
            members.insert(moved, at: below ? at + 1 : at)
            others.remove(at: index)
            (place, writes) = (index, members)
        } else {
            others.removeAll { $0[0].threadID == threadID }
            guard let index = others.firstIndex(where: { $0.contains { $0.threadID == target } })
            else { return [] }
            (place, writes) = (below ? index + 1 : index, [moved])
        }

        // Keyless pins list last, so a key can go above one but never below it.
        let above = place > 0 ? others[place - 1][0] : nil
        if above != nil, above?.key == nil { return [] }
        var lower = above?.key
        let upper = place < others.count ? others[place][0].key : nil
        // Room above the first active thread for ones that start later, as T3 leaves it.
        if moved.section != .pinned, lower == nil {
            let top = impliedOrderKey(at: now)
            if upper.map({ top < $0 }) ?? true { lower = top }
        }
        let taken = Set(others.joined().compactMap(\.key))
        var moves: [SidebarMove] = []
        for row in writes {
            repeat { lower = orderKey(between: lower, and: upper) } while lower.map(taken.contains) ?? false
            guard let key = lower else { return [] }
            moves.append(SidebarMove(threadID: row.threadID, isPinned: row.isPinned, key: key))
        }
        return moves
    }

    // MARK: - keys

    /// Prefix of the tier that sorts before every plain key: threads placed by time.
    private static let leadingTier: UInt8 = UInt8(ascii: "0")
    private static let firstDigit = UInt8(ascii: "a")

    /// The key of an active thread nobody has moved. Later sorts higher.
    static func impliedOrderKey(at date: Date) -> String {
        let limit = 141_167_095_653_375 // 26^10 - 1
        let milliseconds = (date.timeIntervalSince1970 * 1000).rounded()
        var value = limit - Int(min(max(milliseconds, 0), Double(limit)))
        var digits: [UInt8] = []
        for _ in 0..<10 {
            digits.append(firstDigit + UInt8(value % 26))
            value /= 26
        }
        return "0" + String(decoding: digits.reversed(), as: UTF8.self) + "n"
    }

    /// A key strictly between two others; nil is the open end. Nil for keys T3 could not
    /// have written, or that are out of order.
    static func orderKey(between before: String?, and after: String?) -> String? {
        let a = Array((before ?? "").utf8), b = Array((after ?? "").utf8)
        guard a.isEmpty || isValid(a), b.isEmpty || isValid(b) else { return nil }
        guard b.isEmpty || a.lexicographicallyPrecedes(b) else { return nil }
        let digits = { (key: [UInt8]) in key.drop { $0 == leadingTier }.map { Int($0 - firstDigit) } }
        let leading = b.isEmpty ? a.first == leadingTier : b.first == leadingTier
        // Between a timed key and a plain one, stay in the timed tier.
        let staysLeading = leading || a.first == leadingTier
        let upper = leading || !staysLeading ? digits(b) : []
        let middle = midpoint(digits(a), upper).map { firstDigit + UInt8($0) }
        return (staysLeading ? "0" : "") + String(decoding: middle, as: UTF8.self)
    }

    private static func isValid(_ key: [UInt8]) -> Bool {
        let digits = key.first == leadingTier ? key.dropFirst() : key[...]
        // A trailing first digit would leave no room for a key directly above it.
        return !digits.isEmpty && digits.last != firstDigit
            && digits.allSatisfy { (firstDigit...UInt8(ascii: "z")).contains($0) }
    }

    /// Midpoint of two digit strings read as fractions of 1. Empty is the open end.
    private static func midpoint(_ a: [Int], _ b: [Int]) -> [Int] {
        if !b.isEmpty {
            var shared = 0
            while shared < b.count, (shared < a.count ? a[shared] : 0) == b[shared] { shared += 1 }
            if shared > 0 {
                return Array(b[..<shared])
                    + midpoint(Array(a.dropFirst(shared)), Array(b.dropFirst(shared)))
            }
        }
        let low = a.first ?? 0
        let high = b.first ?? 26
        if high - low > 1 { return [(low + high + 1) / 2] }
        if b.count > 1 { return [b[0]] }
        return [low] + midpoint(Array(a.dropFirst()), [])
    }
}
