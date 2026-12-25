import Foundation
@testable import OpenBoardKit

/**
 T3 Code on more than one machine: whose thread is whose, and one order for all of them.
 */
func runT3ServersTests() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let one = "03f6e528-3ce7-4f38-8ccd-40b5cfd977e1"
    let two = "9a1c7d42-55b0-4c0e-9d39-0f6f0a1b2c3d"

    func snapshot(_ threads: [(id: String, status: String, minute: Int)]) throws -> T3Code.ShellSnapshot {
        let object: [String: Any] = [
            "projects": [["id": "p", "title": "Repo", "workspaceRoot": "/repo"]],
            "threads": threads.map {
                [
                    "id": $0.id, "projectId": "p", "title": "Thread \($0.id)", "status": $0.status,
                    "createdAt": "2026-12-20T10:\($0.minute):00.000Z",
                ]
            },
        ]
        return try JSONDecoder().decode(
            T3Code.ShellSnapshot.self, from: try JSONSerialization.data(withJSONObject: object)
        )
    }

    func payload(_ request: Data) throws -> [String: Any] {
        let object = try Harness.require(try JSONSerialization.jsonObject(with: request) as? [String: Any])
        return try Harness.require(object["payload"] as? [String: Any])
    }

    // MARK: - addresses

    test("an address is taken as typed, and a bare name means T3's own port") {
        let address = { (typed: String) in T3Code.address(from: typed)?.absoluteString }
        expectEqual(address("box"), "http://box:3773")
        expectEqual(address(" box:4000 "), "http://box:4000")
        expectEqual(address("100.68.1.2"), "http://100.68.1.2:3773")
        expectEqual(address("HTTP://box:3773/"), "http://box:3773")
        expectEqual(address("https://box.example.ts.net"), "https://box.example.ts.net")
        expectEqual(address("https://box.example/t3/?a=1#x"), "https://box.example/t3")
        for bad in ["", "   ", "ftp://box", "http://", "http://me:secret@box", "two words"] {
            expect(address(bad) == nil, bad)
        }
    }

    test("commands go to the same server, encrypted when it is") {
        let socket = { (origin: String) in
            URL(string: origin).flatMap(T3Code.socketURL(for:))?.absoluteString
        }
        expectEqual(socket("http://127.0.0.1:3773"), "ws://127.0.0.1:3773/ws?orchestrationProtocol=2")
        expectEqual(socket("https://box.example/t3"), "wss://box.example/t3/ws?orchestrationProtocol=2")
    }

    // MARK: - whose thread

    test("a thread on another machine is known by both ids, and by its own on the wire") {
        let id = T3Code.threadID("abc", onServer: one)
        expectEqual(T3Code.serverID(ofThread: id), one)
        expectEqual(T3Code.wireID(id), "abc")
        for local in ["abc", "mcp:0", "a@b"] {
            expect(T3Code.serverID(ofThread: local) == nil, local)
            expectEqual(T3Code.wireID(local), local)
        }
        let answer = try payload(T3Code.respondRequest(
            threadID: id, requestID: "r", decision: "accept", commandID: "c"
        ))
        expectEqual(answer["threadId"] as? String, "abc")
        let move = try payload(T3Code.reorderRequest(
            T3Code.SidebarMove(threadID: id, isPinned: false, key: "h"), commandID: "c"
        ))
        expectEqual(move["threadId"] as? String, "abc")
    }

    test("the thread in front is marked with its machine, if that machine is read") {
        let url = "t3code://app/#/\(one)/abc"
        expectEqual(T3Code.threadID(fromAppURL: url, servers: [two, one]), "abc@\(one)")
        expectEqual(T3Code.threadID(fromAppURL: url, servers: [two]), "abc")
    }

    test("two machines with the same thread id are two sessions") {
        var here = T3Code.State(), there = T3Code.State()
        let threads = try snapshot([("a", "running", 10)])
        let local = here.apply(threads, now: now), remote = there.apply(threads.onServer(one), now: now)
        expectEqual(local.emissions.map(\.sessionID), ["t3:a"])
        expectEqual(remote.emissions.map(\.sessionID), ["t3:a@\(one)"])
        expectEqual(remote.titles, ["t3:a@\(one)": "Thread a"])
        expectEqual(remote.projects, ["t3:a@\(one)": "Repo"])
    }

    test("a server judges only its own threads") {
        // Otherwise each read of one machine would take the others' off the board.
        var here = T3Code.State(), there = T3Code.State()
        _ = here.apply(try snapshot([("a", "running", 10)]), now: now)
        _ = there.apply(try snapshot([("b", "running", 10)]).onServer(one), now: now)
        let board = ["t3:a", "t3:gone", "t3:b@\(one)", "t3:gone@\(one)", "t3:c@\(two)", "cli"]
        expectEqual(here.orphaned(board), ["t3:gone"])
        expectEqual(there.orphaned(board, server: one), ["t3:gone@\(one)"])
    }

    // MARK: - one sidebar

    test("threads from every machine sort together, and move beside each other") {
        var here = T3Code.State(), there = T3Code.State()
        let sidebar = T3Code.SidebarSnapshot(merging: [
            here.apply(try snapshot([("a", "idle", 10), ("c", "idle", 30)]), now: now).sidebar,
            there.apply(try snapshot([("b", "idle", 20)]).onServer(one), now: now).sidebar,
        ])
        let remote = "b@\(one)"
        expectEqual(sidebar.rows().map(\.threadID), ["c", remote, "a"], "newest first")
        let moves = T3Code.sidebarMoves(
            moving: remote, beside: "a", below: true, in: sidebar.rows(), now: now
        )
        expectEqual(moves.map(\.threadID), [remote])
        let after = moves.reduce(sidebar) { $0.applying($1, at: now) }
        expectEqual(after.rows().map(\.threadID), ["c", "a", remote])
    }

    // MARK: - adding one

    test("a machine is named as T3 names it, and must say which it is") {
        let url = try Harness.require(URL(string: "http://box:3773"))
        let server = { (json: String) -> T3Code.Server? in
            let environment = try JSONDecoder().decode(T3Code.Environment.self, from: Data(json.utf8))
            return T3Code.Server(environment: environment, address: url, token: " secret\n")
        }
        expectEqual(
            try server(#"{"environmentId":"\#(one)","label":"studio"}"#),
            T3Code.Server(id: one, name: "studio", address: "http://box:3773", token: "secret")
        )
        expectEqual(try server(#"{"environmentId":"\#(one)"}"#)?.name, "box")
        expect(try server(#"{"label":"studio"}"#) == nil)
        expect(try server(#"{"environmentId":"not-an-id"}"#) == nil)
    }

    test("the machines and their tokens live in their own 0600 file") {
        let home = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ob-t3s-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let env = ["OPENBOARD_HOME": home.path]

        expectEqual(T3Code.readServers(env: env), [])
        let servers = [
            T3Code.Server(id: one, name: "studio", address: "http://studio:3773", token: "s1"),
            T3Code.Server(id: two, name: "vps", address: "https://vps.example", token: "s2"),
        ]
        try T3Code.saveServers(servers, env: env)
        expectEqual(T3Code.readServers(env: env), servers)
        let path = AppPaths.t3Servers(env: env).path
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        expectEqual(mode, 0o600)
        try T3Code.saveServers([], env: env)
        expectEqual(T3Code.readServers(env: env), [])
    }
}
