import Foundation

/**
 T3 Code on other machines.

 The T3 app shows the threads of every machine it is connected to in one sidebar, but each
 machine's server only knows its own. So each is read by itself, at an address and with a
 token given by hand: T3 keeps its own list of machines encrypted.

 This Mac's server is not one of these. It is found by its runtime file — see
 `T3Code.readRuntime`.
 */
extension T3Code {
    public struct Server: Codable, Equatable, Identifiable, Sendable {
        /// T3's own id for the machine's server, so a machine added again at another
        /// address is still the same one.
        public let id: String
        /// What T3 calls the machine.
        public let name: String
        /// Scheme, host and port, as `address(from:)` gives it.
        public let address: String
        public let token: String

        public init(id: String, name: String, address: String, token: String) {
            self.id = id
            self.name = name
            self.address = address
            self.token = token
        }

        /// Nil if the server does not say which one it is: its threads could not be told
        /// from another's.
        public init?(environment: Environment, address: URL, token: String) {
            guard let id = environment.environmentId, UUID(uuidString: id) != nil else { return nil }
            let label = environment.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.init(
                id: id, name: label.isEmpty ? address.host() ?? address.absoluteString : label,
                address: address.absoluteString,
                token: token.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    /**
     A typed address as the base every request goes to, or nil if it is not one.

     `keith` and `keith:3773` are enough: T3 serves plain HTTP on 3773 unless told
     otherwise. An address with a scheme is taken at its word.
     */
    public static func address(from typed: String) -> URL? {
        let typed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasScheme = typed.contains("://")
        guard var parts = URLComponents(string: hasScheme ? typed : "http://" + typed),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil
        else { return nil }
        parts.scheme = scheme
        if !hasScheme, parts.port == nil { parts.port = 3773 }
        parts.query = nil
        parts.fragment = nil
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        return parts.url
    }

    /// Where commands go, over a WebSocket.
    public static func socketURL(for origin: URL) -> URL? {
        guard var parts = URLComponents(url: origin, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = parts.scheme == "https" ? "wss" : "ws"
        parts.path += "/ws"
        // Without it the server answers 426 rather than upgrading.
        parts.queryItems = [URLQueryItem(name: "orchestrationProtocol", value: String(protocolVersion))]
        return parts.url
    }

    // MARK: - whose thread it is

    /*
     A thread on another machine is `<thread>@<server>` everywhere in the app, and only the
     thread on the wire: T3's ids are unique within one server, not across them. The thread
     comes first because the log shows the start of an id.
     */

    static func threadID(_ thread: String, onServer server: String) -> String { "\(thread)@\(server)" }

    /// The server a thread is on, or nil for this Mac's.
    public static func serverID(ofThread threadID: String) -> String? {
        guard let at = threadID.lastIndex(of: "@") else { return nil }
        let server = String(threadID[threadID.index(after: at)...])
        return UUID(uuidString: server) == nil ? nil : server
    }

    /// The id its own server knows it by.
    static func wireID(_ threadID: String) -> String {
        serverID(ofThread: threadID).map { String(threadID.dropLast($0.count + 1)) } ?? threadID
    }

    // MARK: - the file

    /// The machines added by hand. Tokens included, so the file is kept as this Mac's
    /// token is — see `readToken`.
    public static func readServers(
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> [Server] {
        guard let data = try? Data(contentsOf: AppPaths.t3Servers(env: env)) else { return [] }
        return (try? JSONDecoder().decode([Server].self, from: data)) ?? []
    }

    public static func saveServers(
        _ servers: [Server], env: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try writePrivate(encoder.encode(servers), to: AppPaths.t3Servers(env: env))
    }

    /// Run on the other machine. Only what the board does: read threads, answer one, move one.
    public static let remoteMintCommand = "t3 auth session issue --label OpenBoard --ttl 365d "
        + "--scope orchestration:read --scope orchestration:operate --token-only"
}

extension T3Code.ShellSnapshot {
    /// The same snapshot with its threads marked as another machine's.
    public func onServer(_ server: String) -> Self {
        var snapshot = self
        for index in threads.indices {
            snapshot.threads[index].id = T3Code.threadID(threads[index].id, onServer: server)
        }
        return snapshot
    }
}

extension T3Code.SidebarSnapshot {
    /// One sidebar for several servers, as T3 lists them: sorted together, and a group can
    /// have members on more than one.
    public init(merging snapshots: [Self]) {
        threads = snapshots.flatMap(\.threads)
    }
}
