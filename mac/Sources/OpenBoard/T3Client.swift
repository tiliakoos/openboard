import Foundation
import OpenBoardKit

/**
 The network half of `T3Code`: find one T3 server, read its threads, send it commands. One
 per server: this Mac's, and each machine added by hand.

 An actor so the fetch and the decode never run on the main actor — a snapshot can carry
 every thread, and a slow T3 must not be able to stall painting the pad or a key press.
 What the threads *mean* is decided in `T3Code.State`, which the controller owns.

 Polled over HTTP rather than streamed: T3's stream is Effect-RPC and wants an ack after
 every chunk. A poll every second and a half is one small request and nothing to keep
 alive.
 */
actor T3Client {
    enum Poll: Sendable {
        case snapshot(T3Code.ShellSnapshot)
        /// Why there is no snapshot. For a server that is down — not running, not
        /// answering, or answering with something that does not decode — the reason is
        /// kept for the log.
        case unavailable(T3Code.Status, reason: String? = nil)
        /// The server is there but did not answer in time. The pid was alive when the
        /// request was sent, or another machine's had answered its check, so this is a
        /// busy server, not a relaunch. The controller holds its last snapshot and tries
        /// again.
        case timedOut
    }

    /// Nil for this Mac's own server.
    private let server: T3Code.Server?
    private let session: URLSession
    /// The server whose protocol has been checked. A new pid is a relaunched or updated
    /// T3, and an update is exactly when the protocol could have moved.
    private var checkedPID: Int?

    /// Stands in for the pid of a server on another machine, which is not known. That one
    /// is checked again with every full read and after any failure.
    private static let remotePID = 0

    init(server: T3Code.Server? = nil) {
        self.server = server
        session = Self.makeSession()
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        // Ten seconds to the first byte. The snapshot can be the whole thread list,
        // and a busy T3 often takes longer than two seconds to start sending it.
        // Two seconds cancelled the request, and the retry piled more of the same
        // work on the server. Idle, this returns in well under a second.
        configuration.timeoutIntervalForRequest = 10
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }

    /// Which server answers at an address. Needs no token, and sends none.
    static func environment(at origin: URL) async throws -> T3Code.Environment {
        try await environment(at: origin, session: makeSession())
    }

    private static func environment(at origin: URL, session: URLSession) async throws -> T3Code.Environment {
        let (data, _) = try await session.data(from: origin.appending(path: ".well-known/t3/environment"))
        return try JSONDecoder().decode(T3Code.Environment.self, from: data)
    }

    private struct Endpoint {
        let origin: URL
        let token: String
        let pid: Int
    }

    private enum Located {
        case at(Endpoint)
        case nowhere(T3Code.Status, reason: String? = nil)
    }

    private func locate() -> Located {
        if let server {
            guard let origin = URL(string: server.address) else {
                return .nowhere(.serverDown, reason: "unreadable address \(server.address)")
            }
            return .at(Endpoint(origin: origin, token: server.token, pid: Self.remotePID))
        }
        guard let token = T3Code.readToken() else { return .nowhere(.noToken) }
        guard let runtime = T3Code.readRuntime() else {
            return .nowhere(.serverDown, reason: "no runtime file")
        }
        // A crash leaves the runtime file behind.
        guard SessionRegistry.processIsAlive(runtime.pid) else {
            return .nowhere(.serverDown, reason: "server pid \(runtime.pid) is gone")
        }
        guard let origin = URL(string: runtime.origin) else {
            return .nowhere(.serverDown, reason: "unreadable origin \(runtime.origin)")
        }
        return .at(Endpoint(origin: origin, token: token, pid: runtime.pid))
    }

    /// `full` asks for every thread. Otherwise T3 leaves out idle subagents and all but the
    /// newest settled threads, as it does for its own sidebar.
    func poll(full: Bool) async -> Poll {
        let endpoint: Endpoint
        switch locate() {
        case let .at(found): endpoint = found
        case let .nowhere(status, reason):
            checkedPID = nil
            return .unavailable(status, reason: reason)
        }
        if server != nil, full { checkedPID = nil }
        let result = await read(endpoint, full: full)
        guard let server else { return result }
        guard case let .snapshot(snapshot) = result else {
            // A machine that went away times out like a busy one. The check tells them
            // apart next time: it asks for next to nothing.
            checkedPID = nil
            return result
        }
        return .snapshot(snapshot.onServer(server.id))
    }

    private func read(_ endpoint: Endpoint, full: Bool) async -> Poll {
        if checkedPID != endpoint.pid {
            do {
                let environment = try await Self.environment(at: endpoint.origin, session: session)
                if let server, environment.environmentId != server.id {
                    return .unavailable(.wrongServer)
                }
                let version = environment.orchestrationProtocolVersion
                guard version == T3Code.protocolVersion else {
                    return .unavailable(.protocolMismatch(version))
                }
                checkedPID = endpoint.pid
            } catch {
                return .unavailable(.serverDown, reason: "environment check failed: \(error.localizedDescription)")
            }
        }

        var shell = endpoint.origin.appending(path: "api/orchestration/shell")
        if !full {
            shell.append(queryItems: ["omitIdleSubagents", "omitOlderSettled"].map {
                URLQueryItem(name: $0, value: "1")
            })
        }
        var request = URLRequest(url: shell)
        request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        request.setValue(String(T3Code.protocolVersion), forHTTPHeaderField: "x-t3-orchestration-protocol")
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 || status == 403 { return .unavailable(.tokenRejected) }
            guard status == 200 else {
                return .unavailable(.serverDown, reason: "shell answered HTTP \(status)")
            }
            return .snapshot(try JSONDecoder().decode(T3Code.ShellSnapshot.self, from: data))
        } catch let error as DecodingError {
            return .unavailable(.serverDown, reason: "shell did not decode: \(String("\(error)".prefix(200)))")
        } catch let error as URLError where error.code == .timedOut {
            return .timedOut
        } catch {
            return .unavailable(.serverDown, reason: "shell request failed: \(error.localizedDescription)")
        }
    }

    /// Answer one pending request.
    func respond(threadID: String, requestID: String, decision: String) async -> T3Code.CommandResult {
        await send { commandID in
            T3Code.respondRequest(
                threadID: threadID, requestID: requestID, decision: decision, commandID: commandID
            )
        }
    }

    /// Move one thread in T3's sidebar.
    func reorder(_ move: T3Code.SidebarMove) async -> T3Code.CommandResult {
        await send { T3Code.reorderRequest(move, commandID: $0) }
    }

    /**
     One command: a single RPC over T3's WebSocket, then close.

     Five seconds, then give up — whoever asked is waiting on nothing else.
     */
    private func send(_ frame: (_ commandID: String) -> Data) async -> T3Code.CommandResult {
        let endpoint: Endpoint
        switch locate() {
        case let .at(found): endpoint = found
        case let .nowhere(status, _): return .failed(status.summary(remote: server != nil))
        }
        guard let url = T3Code.socketURL(for: endpoint.origin) else { return .failed("unreadable server address") }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: request)
        let started = Date()
        task.resume()
        // `receive` has no timeout of its own; cancelling the task is what ends it.
        let timeout = Task {
            try? await Task.sleep(for: .seconds(5))
            task.cancel(with: .goingAway, reason: nil)
        }
        defer {
            timeout.cancel()
            task.cancel(with: .normalClosure, reason: nil)
        }

        let frame = frame("openboard:\(UUID().uuidString)")
        do {
            try await task.send(.string(String(decoding: frame, as: UTF8.self)))
            while true {
                let data: Data
                switch try await task.receive() {
                case let .string(text): data = Data(text.utf8)
                case let .data(bytes): data = bytes
                @unknown default: continue
                }
                if let outcome = T3Code.exitOutcome(fromFrame: data) {
                    return outcome
                }
            }
        } catch {
            let timedOut = Date().timeIntervalSince(started) >= 5
            return .failed(timedOut ? "no answer within 5s" : error.localizedDescription)
        }
    }
}
