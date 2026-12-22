import Foundation

/**
 Dragging a row up and down a list of equal-height rows: where it would land, and which
 rows step aside for it. Here so it is testable without a pointer.
 */
public enum RowDrag {
    public struct Row: Sendable, Equatable {
        /// The stretch of the list it stays within, as T3 keeps pinned threads above the
        /// rest. Nil for a row with no order to move it in.
        public let lane: String?
        /// Rows that stay together. One of them moves within its block, and any other row
        /// lands outside it.
        public let block: String?
        public let isMovable: Bool

        public init(lane: String?, block: String? = nil, isMovable: Bool = true) {
            self.lane = lane
            self.block = block
            self.isMovable = isMovable
        }
    }

    /// The index the row at `from` would land on.
    public static func target(from: Int, offset: Double, rowHeight: Double, rows: [Row]) -> Int {
        guard rows.indices.contains(from), rowHeight > 0 else { return from }
        let moved = rows[from]
        guard moved.isMovable, moved.lane != nil else { return from }
        let reaches = { (row: Row) in
            row.lane == moved.lane && (moved.block == nil || row.block == moved.block && row.isMovable)
        }
        var (first, last) = (from, from)
        while first > 0, reaches(rows[first - 1]) { first -= 1 }
        while last + 1 < rows.count, reaches(rows[last + 1]) { last += 1 }
        let target = min(max(from + Int((offset / rowHeight).rounded()), first), last)

        guard moved.block == nil, let block = rows[target].block else { return target }
        // Over someone else's block: whichever side of it is nearer.
        var (top, bottom) = (target, target)
        while top > first, rows[top - 1].block == block { top -= 1 }
        while bottom < last, rows[bottom + 1].block == block { bottom += 1 }
        return target > from
            ? (bottom - target < target - top + 1 ? bottom : top - 1)
            : (target - top < bottom - target + 1 ? top : bottom + 1)
    }

    /// How many rows the one at `index` steps aside: -1 up, 1 down, 0 not at all.
    public static func shift(of index: Int, from: Int, to: Int) -> Int {
        if index > from, index <= to { return -1 }
        if index < from, index >= to { return 1 }
        return 0
    }
}
