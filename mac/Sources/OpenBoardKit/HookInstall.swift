import Foundation

/**
 The wiring in `~/.claude/settings.json` that makes any of this happen.

 Without a hook entry per event the board simply never hears about a session. That
 failure is completely silent — the app runs, the pad connects, nothing ever lights —
 so this audits the wiring and names the specific event that is missing.

 ## Why this only ever reads, unless told otherwise

 `settings.json` affects *every* Claude Code session on the machine, not just this app.
 So `audit` is read-only and runs freely; `install` writes only when a person presses
 the button, and takes a timestamped backup first. Nothing here writes on launch.

 ## The failure this exists to catch

 A hook command is an absolute path to a binary inside the app bundle. Move, rename or
 reinstall the app and every hook still *looks* configured while silently failing —
 Claude Code does not report a hook that will not execute. `.stalePath` is that case,
 and it is the reason the audit checks the file exists rather than just comparing text.
 */
public enum HookInstall {
    /**
     Hooks in the schema that are deliberately **not** wired, and why.

     Carried across from `hooks/settings-block.json` in the retired Node repo, where it
     was the only record. Without it the next person to read Claude Code's hook list
     sees an obviously relevant event, wires it up, and re-derives the same dead end.

     - `PermissionDenied`: exists in the schema and was traced across many real
       rejections without firing once. Rejections are observed through the *absence* of
       an approval instead — `PostToolUse` arriving is what proves a prompt was answered.
     */
    public static let deliberatelyUnwired = ["PermissionDenied"]

    /// The events the board needs, and the matcher each carries.
    /// `Notification`'s matcher is a filter: without it every subtype fires a hook,
    /// including ones that map to no state at all.
    public static let events: [(name: String, matcher: String?)] = [
        ("SessionStart", nil),
        ("UserPromptSubmit", nil),
        ("Notification", "permission_prompt|agent_needs_input|elicitation_dialog|idle_prompt"),
        ("Stop", nil),
        // Instead of `Stop`, when the turn died on an API error.
        ("StopFailure", nil),
        ("SessionEnd", nil),
        ("PostToolUse", nil),
        ("PostToolUseFailure", nil),
        ("PermissionRequest", nil),
        ("SubagentStart", nil),
        ("SubagentStop", nil),
    ]

    public enum EventStatus: Equatable, Sendable {
        case ok
        case missing
        /// Wired, but to a binary that is not there any more.
        case stalePath(String)
        /// Wired to a different OpenBoard binary than this build uses.
        case otherPath(String)
        /// Wired by an earlier build, with a filter that leaves some subtypes out.
        case narrowMatcher(missing: [String])

        public var isHealthy: Bool { self == .ok }

        public var label: String {
            switch self {
            case .ok: "ok"
            case .missing: "not wired"
            case .stalePath(let path): "points at a binary that is gone — \(path)"
            case .otherPath(let path): "points at another install — \(path)"
            case .narrowMatcher(let missing): "does not listen for \(missing.joined(separator: ", "))"
            }
        }
    }

    public struct Audit: Equatable, Sendable {
        public let statuses: [String: EventStatus]
        public let settingsExists: Bool

        public init(statuses: [String: EventStatus], settingsExists: Bool) {
            self.statuses = statuses
            self.settingsExists = settingsExists
        }

        public var isHealthy: Bool {
            settingsExists && statuses.values.allSatisfy(\.isHealthy)
        }

        public var problems: [String] {
            statuses
                .filter { !$0.value.isHealthy }
                .keys.sorted()
        }
    }

    /**
     The hook binary that ships beside the running app.

     Derived from the *executable*, not from the bundle directory. `bundleURL` is the
     `.app` for an installed copy but the enclosing folder for a bare executable, so
     appending `Contents/MacOS/` to it produced a path that does not exist when the app
     is run straight out of `swift build` — and Repair then wired every session on the
     machine to it. The wiring looked correct in the audit, in settings.json and in the
     log, and no hook ran again until someone noticed the board had gone quiet.

     `executableURL`'s parent is `Contents/MacOS` inside a bundle and the build
     directory otherwise, and `openboard-hook` is built into both. One rule, both
     layouts, and no way for the debug path to be a fiction.
     */
    public static func hookCommandPath(bundlePath: String? = nil) -> String {
        if let bundlePath {
            return bundlePath + "/Contents/MacOS/openboard-hook"
        }
        if let executable = Bundle.main.executableURL {
            return executable
                .deletingLastPathComponent()
                .appendingPathComponent("openboard-hook").path
        }
        return Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/openboard-hook").path
    }

    public static func settingsURL(
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = env["CLAUDE_CONFIG_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override).appendingPathComponent("settings.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/settings.json")
    }

    /**
     Check the wiring without touching it.

     - Parameter fileExists: injected so the audit stays testable — the stale-path case
       is the whole point and cannot be exercised against a real bundle.
     */
    public static func audit(
        settings: [String: Any]?,
        expectedCommand: String,
        fileExists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> Audit {
        guard let settings else {
            return Audit(
                statuses: Dictionary(uniqueKeysWithValues: events.map { ($0.name, .missing) }),
                settingsExists: false
            )
        }
        let hooks = settings["hooks"] as? [String: Any] ?? [:]
        var statuses: [String: EventStatus] = [:]

        for event in events {
            // Any OpenBoard hook counts as "wired" — matching on the whole command
            // would report a false miss the moment a flag changes.
            guard let found = commands(in: hooks[event.name])
                .first(where: { $0.command.contains("openboard-hook") })
            else {
                statuses[event.name] = .missing
                continue
            }
            let binary = executablePath(from: found.command)
            // Existence first, and the order is the whole point. Matching the expected
            // path used to short-circuit this, so a hook wired to a binary that is not
            // there reported `ok` as long as the running build agreed about where it
            // should be — which is exactly the case that produces a silent board, and
            // the one this parameter was added for. `stalePath` could only ever fire
            // for somebody else's path, never our own.
            if !fileExists(binary) {
                statuses[event.name] = .stalePath(binary)
            } else if binary != expectedCommand {
                statuses[event.name] = .otherPath(binary)
            } else {
                let missing = subtypes(event.matcher).subtracting(subtypes(found.matcher))
                statuses[event.name] = subtypes(found.matcher).isEmpty || missing.isEmpty
                    ? .ok : .narrowMatcher(missing: missing.sorted())
            }
        }
        return Audit(statuses: statuses, settingsExists: true)
    }

    /// This Mac's wiring, against the helper beside the running app.
    public static func auditCurrent() -> Audit {
        audit(settings: loadSettings(), expectedCommand: hookCommandPath())
    }

    /// Every command in one event's hook groups, with its group's matcher.
    private static func commands(in node: Any?) -> [(command: String, matcher: String?)] {
        guard let groups = node as? [[String: Any]] else { return [] }
        return groups.flatMap { group in
            (group["hooks"] as? [[String: Any]] ?? [])
                .compactMap { $0["command"] as? String }
                .map { ($0, group["matcher"] as? String) }
        }
    }

    /// What a matcher lets through. Empty when it lets everything through.
    private static func subtypes(_ matcher: String?) -> Set<String> {
        guard let matcher, matcher != "*" else { return [] }
        return Set(matcher.split(separator: "|").map(String.init))
    }

    /// The binary out of `"/path/to/openboard-hook --event Stop"`. Split on the first
    /// ` --` so a path containing spaces survives, which `/Applications` paths do.
    public static func executablePath(from command: String) -> String {
        guard let range = command.range(of: " --") else {
            return command.trimmingCharacters(in: .whitespaces)
        }
        return String(command[command.startIndex..<range.lowerBound])
            .trimmingCharacters(in: .whitespaces)
    }

    /**
     The settings document with this build's hooks wired in.

     Returns a *new* dictionary — every unrelated key is preserved untouched, because
     this file holds the user's own configuration for every session on the machine.
     Only OpenBoard's own entries are replaced.
     */
    public static func wiring(
        into settings: [String: Any],
        command: String
    ) -> [String: Any] {
        var result = settings
        var hooks = settings["hooks"] as? [String: Any] ?? [:]

        for event in events {
            // Preserve any non-OpenBoard hook groups on this event; someone else's
            // tooling may share it, and dropping their entry would break their setup.
            let existing = (hooks[event.name] as? [[String: Any]] ?? [])
                .compactMap { group -> [String: Any]? in
                    let original = group["hooks"] as? [[String: Any]] ?? []
                    let preserved = original.filter {
                        ($0["command"] as? String)?.contains("openboard-hook") != true
                    }
                    guard preserved.count != original.count else { return group }
                    guard !preserved.isEmpty else { return nil }
                    var group = group
                    group["hooks"] = preserved
                    return group
                }

            var group: [String: Any] = [
                "hooks": [[
                    "type": "command",
                    "command": "\(command) --event \(event.name)",
                    // 5s is generous for a socket write; the hook is fail-open anyway.
                    "timeout": 5,
                    // Never make a person wait on the lights.
                    "async": true,
                ]]
            ]
            if let matcher = event.matcher { group["matcher"] = matcher }
            hooks[event.name] = existing + [group]
        }

        result["hooks"] = hooks
        return result
    }

    public enum InstallError: Error, LocalizedError {
        case unreadable
        case missingBinary(String)
        public var errorDescription: String? {
            switch self {
            case .unreadable:
                "settings.json could not be read as JSON — refusing to overwrite it."
            case let .missingBinary(path):
                "the hook helper is not at \(path) — refusing to wire every session to "
                    + "a command that does not exist."
            }
        }
    }

    /**
     Write the wiring, after backing up.

     Only ever called from an explicit button press. The backup is not optional: this
     file is not ours, and a bug here costs someone every hook they have configured.
     */
    @discardableResult
    public static func install(
        command: String,
        url: URL? = nil,
        fileExists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) throws -> URL {
        // Refused before anything is written, because the cost is asymmetric. A wiring
        // that points nowhere runs on every hook of every session on the machine and
        // fails silently by design — the helper exits 0 so a status light can never
        // break a prompt — so nothing downstream will ever report this. Better to fail
        // the button press, where somebody is watching.
        guard fileExists(command) else { throw InstallError.missingBinary(command) }

        let target = url ?? settingsURL()
        guard let existing = OthersJSON.read(target) else { throw InstallError.unreadable }
        try OthersJSON.replace(target, with: wiring(into: existing, command: command))
        return target
    }

    public static func loadSettings(url: URL? = nil) -> [String: Any]? {
        let target = url ?? settingsURL()
        guard let data = try? Data(contentsOf: target) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

/**
 A JSON settings file that belongs to someone else — `settings.json`, `keybindings.json`.

 Nothing is written over a file that could not be read or could not be backed up: it holds
 the person's own configuration, and a bug here costs them all of it.
 */
enum OthersJSON {
    /// Empty when there is no file yet. Nil when there is one that is not a JSON object.
    static func read(_ url: URL) -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        guard let data = try? Data(contentsOf: url) else { return nil }
        if data.isEmpty { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Back the current file up beside itself, then replace it.
    static func replace(_ url: URL, with document: [String: Any]) throws {
        let files = FileManager.default
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if files.fileExists(atPath: url.path) {
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let name = url.deletingPathExtension().lastPathComponent
            try files.copyItem(
                at: url.resolvingSymlinksInPath(),
                to: url.deletingLastPathComponent().appendingPathComponent("\(name).backup-\(stamp).json")
            )
        }
        let data = try JSONSerialization.data(
            withJSONObject: document, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        try data.write(to: url, options: [.atomic])
    }
}
