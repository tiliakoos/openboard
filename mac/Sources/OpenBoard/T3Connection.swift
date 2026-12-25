import Foundation
import OpenBoardKit

/**
 One T3 server the board reads, and what it last said.

 Each is polled by itself, so a machine that is off or slow holds nothing else up, and
 giving up on one takes only its own threads off the board. The sidebar order is the one
 thing worked out across them — see `BoardController.followSidebar`.
 */
@MainActor
final class T3Connection {
    /// Nil for this Mac's own server.
    private(set) var server: T3Code.Server?
    private(set) var client: T3Client
    /// The diff's baseline.
    var state = T3Code.State()
    /// By session id, since a thread has no transcript here to name its row.
    var titles: [String: String] = [:]
    var projects: [String: String] = [:]
    /// Every thread that may hold a key, on the board or not.
    var listed: [T3Code.Listing] = []
    var sidebar = T3Code.SidebarSnapshot()
    var status: T3Code.Status = .serverDown
    var task: Task<Void, Never>?
    var lastLog: String?
    var unknownStatuses: Set<String> = []
    /// Shell requests since the last summary. The poll period is this plus 1.5s.
    var pollTimings: [Duration] = []

    init(server: T3Code.Server? = nil) {
        self.server = server
        client = T3Client(server: server)
        if server == nil { status = .noToken }
    }

    /// In front of its log lines.
    var logName: String { server.map { "t3 \($0.name)" } ?? "t3" }

    /// The same machine with a new token or address. What is known of its threads stands.
    func update(_ server: T3Code.Server) {
        self.server = server
        client = T3Client(server: server)
    }

    /// Everything it said is no longer true.
    func forget() {
        listed = []
        sidebar = T3Code.SidebarSnapshot()
    }
}
