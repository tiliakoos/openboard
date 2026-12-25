import Foundation

/**
 Where this app keeps things.

 Not in `~/.claude/`: that is Anthropic's directory, so user data there is not obviously
 yours to uninstall, and a reorganisation of it could take a user's settings with it.

 | What | Where |
 |---|---|
 | `config.json`, `calibration.json`, `registry.json`, `hook.sock` | `~/Library/Application Support/OpenBoard/` |
 | `app.log` | `~/Library/Logs/OpenBoard/` |

 Logs are split out because `~/Library/Logs` is where Console.app looks and where "send
 me your logs" already points. Asking someone to open a dotfile directory to file a bug
 report is a worse first impression than it sounds.

 `OPENBOARD_HOME` still overrides everything, and still collapses both directories into
 one, so a test or a scratch run stays entirely self-contained.

 ## Not Application Support alone

 The socket lives here too rather than in a temp directory. A `sockaddr_un` path is
 limited to 104 bytes; this one is about 60, with room to spare, and a fixed location
 means the hook helper can find it without being told.
 */
public enum AppPaths {
    /// The folder name, used under both Application Support and Logs.
    public static let folder = "OpenBoard"

    /// Preferences, calibration, registry, socket.
    public static func state(
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = overrideDirectory(env: env) { return override }
        // `.applicationSupportDirectory` resolves to the container when sandboxed and
        // to ~/Library/Application Support otherwise. This app can never be sandboxed —
        // it needs Input Monitoring, Accessibility, raw HID and Apple Events — but
        // asking the API is still better than assembling the path by hand.
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent(folder)
    }

    /// `app.log`. Separate from state so it can be thrown away without losing settings.
    public static func logs(
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = overrideDirectory(env: env) { return override }
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        return base.appendingPathComponent("Logs/\(folder)")
    }

    public static func socket(
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        state(env: env).appendingPathComponent("hook.sock")
    }

    /// The bearer token for T3 Code's server. See `T3Code.readToken`.
    public static func t3Token(
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        state(env: env).appendingPathComponent("t3code.token")
    }

    /// The other machines T3 Code runs on. See `T3Code.readServers`.
    public static func t3Servers(
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        state(env: env).appendingPathComponent("t3code-servers.json")
    }

    private static func overrideDirectory(env: [String: String]) -> URL? {
        guard let override = env["OPENBOARD_HOME"], !override.isEmpty else { return nil }
        return URL(fileURLWithPath: override)
    }
}
