import Foundation
import OpenBoardKit
import SwiftUI

/**
 The part that makes it an app rather than a set of parts.

 Owns the registry, listens on the hook socket, paints the pad, and publishes what the
 menu bar and settings window read. One object, so there is a single answer to "what is
 the board doing" and the three surfaces cannot disagree.

 Two behaviours carried over from the Node version because they were the difference
 between a board you trust and one you don't:

 - **Re-assert on an interval.** There is no lighting readback — device state can only
   be asserted, never queried — and the ChatGPT app repaints these LEDs on its own
   schedule. A single write is correct only at the instant it lands.
 - **Poll faster while the pad is missing.** ~2s while absent so a reconnect is caught
   promptly, ~10s while present where it is only drift repair. On Bluetooth LE, which
   is how this pad attaches, disappearing and reappearing is normal rather than
   exceptional.
 */
@MainActor
final class BoardController: ObservableObject {
    private let model: BoardModel
    private let device: PadTransport
    /// `HIDDevice.survey()` unless a virtual pad answers instead. Injected separately
    /// from the transport because the real one is static — it asks the bus, not a
    /// handle — and a protocol cannot carry it.
    private let surveyPad: @Sendable () -> HIDDevice.Survey
    private let hooks = HookServer()

    private var registry = SessionRegistry()
    private var dispatcher = KeyDispatcher()
    private var reassertTask: Task<Void, Never>?
    /// Holds the calibration legend on the keys while the capture sheet is open.
    private var calibrationTask: Task<Void, Never>?
    private lazy var pushToTalk = PushToTalk(
        log: { Log.write($0) },
        timedOut: { [weak self] key in self?.holdTimedOut(key) }
    )
    private var focusWatcher: FocusWatcher?
    /// What is in front of you — a Terminal tab by tty, a cmux surface by id, or a VS
    /// Code window by title. Drives `viewing`, and is never written into the registry —
    /// see `Viewing`.
    private var focused: FocusedSurface = .elsewhere
    /// Tab titles by tty. Claude Code writes a summary of the session there, and it
    /// stays current as the work changes — unlike anything in the transcript.
    private var terminalTitles: [String: String] = [:]
    /// cmux surfaces by the pid running in them. One read answers both questions the
    /// board asks of cmux — what a session's surface is, and what that surface is
    /// called — so they cannot disagree with each other.
    private var cmuxSurfaces: [Int: Cmux.Surface] = [:]
    /// How to show the settings window. Injected by the delegate that owns it.
    var openSettings: (() -> Void)?
    /// Press versus press-and-hold on the dial.
    private var encoderClick = EncoderClick()
    private var encoderHoldTask: Task<Void, Never>?
    /// Accumulated so one turn logs one line rather than one per tick.
    private var scrolledLines = 0
    private var scrollSummary: Task<Void, Never>?
    private var joystick = Joystick()
    private var deviceIsOpen = false
    /// Last logged values, so a 10s poll does not fill the log with "still fine".
    private var lastOpenLog: String?
    private var lastPresenceLog: String?
    private var lastCmuxLog: String?
    /// T3 Code, read from its servers — see `T3Code`. This Mac's first, then the machines
    /// added in Settings.
    private var t3Connections = [T3Connection()]
    /// Cursor's own chats — see `Cursor`. Their hooks arrive on the socket; their names
    /// and pending state are read from Cursor's chat list.
    private var cursor = Cursor.State()
    private var cursorTitles: [String: String] = [:]
    private var cursorTask: Task<Void, Never>?
    private var lastCursorLog: String?
    /**
     Sessions the board has only seen listed, never reported: every T3 thread that may
     hold a key (`T3Connection.listed`), and desktop and Cursor chats active in the last
     `listedWindow`. Shown off the board (when `isWorthListing`) so they can be put on a key by hand, and never
     placed by themselves — the first T3 snapshot's eighteen old greens are a history,
     not a board.
     */
    private var desktopRecent: [ClaudeDesktop.Chat] = []
    private var desktopRecentAt: Date = .distantPast
    private var cursorRecent: [Cursor.Recent] = []
    private var cursorRecentAt: Date = .distantPast
    /// T3's sidebar as listed: every server's threads in one order, with moves made here
    /// that T3 has not reported back yet.
    private var t3Sidebar: [T3Code.SidebarRow] = []
    /// Moves made in the menu bar, until a snapshot carries them. Without this a drag
    /// would spring back until the next poll. Past `until` T3's own order stands, so one it
    /// never applied cannot hide it.
    private var t3Moves: [(move: T3Code.SidebarMove, until: Date)] = []
    /// `t3Sidebar` by session id, as of the last publish, for the rows.
    private var t3Places: [String: SidebarPlace] = [:]
    /// Listed sessions dismissed by hand, hidden until they report — a new turn makes them
    /// known to the registry, which then decides. In memory: a relaunch lists only what is
    /// recent anyway.
    private var dismissedListed: Set<String> = []
    /// A key freed by a session ending is kept free this long — see the `.ended` branch.
    private var refillHeldUntil: Date = .distantPast
    /// How recent a desktop or Cursor chat must be to be listed. Neither app says on disk
    /// whether a chat is running, so recency stands in for "active" — the same half hour a
    /// finished session stays listed.
    private static let listedWindow = SessionRegistry.recentlyFinished
    /// Sessions already found to belong to a muted surface, so the walk up the process
    /// tree is paid once per session rather than once per hook. Keyed by session id,
    /// not pid, because the OS reuses pids. Cleared whenever the setting changes,
    /// because the answer then does too.
    private var mutedSessions: Set<String> = []
    /// Background (bridge) session id -> the interactive session it continues. Never persisted.
    private var continuations: [String: String] = [:]
    /// The windows jumps left, for the Back action. In memory: window handles do not
    /// outlive the process.
    private var backHistory = BackHistory<Focus.Place>()
    private var lastPaintLog: String?
    private var lastAmbientLog: String?
    private var lastPresenceReason: String?
    /// When `system_profiler` was last asked why the pad is away. Each ask starts a handful
    /// of processes, so not on every 2s look for the pad.
    private var presenceAskedAt = Date.distantPast
    /// `paint` is async and reentrant; these serialise it. See the comment there.
    private var isPainting = false
    private var repaintWanted = false
    /// Paint durations since the last summary, and the pad's answers at that point.
    private var paintTimings: [Duration] = []
    private var paintRPCs = 0
    private var statsSince = Date()
    private var statsAcks = AckStats()

    /**
     Whether dictation is believed to be running — believed, and now corroborated.

     Claude Code still reports nothing back: the press is the only way to know
     recording was *asked for*. What changed is that the ring is painted from the
     microphone's own running state (`MicActivity`, the truth behind the orange
     menu-bar dot), gated by the belief. A tap never lights the ring by itself —
     the rainbow arrives when the mic actually starts, and leaves the moment it
     stops, however it was stopped. The conjunction and its bounds live in
     `VoiceSignal`; this class owns the wiring and the repaints.
     */
    private var voice = VoiceSignal()
    private let micActivity = MicActivity()
    private let handyActivity = HandyActivity()
    private var handyRunning = false
    private var followsHandy: Bool {
        model.preferences.voiceTracking == .handy
            || model.preferences.shortcuts.values.contains { $0.voice && $0.voiceTracking == .handy }
    }
    /// Sweeps a belief whose grace window expired with the mic never starting — the
    /// tap typed a space. Nothing was lit, so this is bookkeeping, not a repaint.
    private var voiceGraceTask: Task<Void, Never>?

    private var voiceIsActive: Bool {
        // A held custom shortcut is not dictation; only the voice key's hold counts.
        // The hold says so itself: looking its key up in the actions map instead
        // missed the long-press keys, whose "ENC.long" is not a key the map has.
        if pushToTalk.isDictation { return true }
        return voice.isActive(handyRunning: followsHandy && handyRunning)
    }

    /// A hold the pad never released. The belief a voice shortcut's press started has
    /// to end with it, or the ring stays lit for a dictation nobody is holding.
    private func holdTimedOut(_ key: String) {
        if model.actions[key] == .shortcut, model.preferences.shortcuts[key]?.voice == true {
            setVoice(false, why: "hold timed out")
        }
        Task { await paint() }
    }

    private func setVoice(_ active: Bool, why: String, tracking: VoiceTracking = .mic) {
        let was = voiceIsActive
        voiceGraceTask?.cancel()
        if active {
            voice.begin(tracking: tracking)
            if tracking == .mic {
                // A mic already running counts as confirmation now: dictation joining an
                // ongoing recording cannot flip a flag that is already up, so this is the
                // only chance to see it. The cost is the old degraded bounds if the tap
                // failed — never worse than the belief-only version.
                if micActivity.isRunning { _ = voice.micChanged(running: true) }
                scheduleVoiceGraceSweep()
                Log.write(
                    voice.micConfirmed
                        ? "voice: on (\(why), mic already running)"
                        : "voice: believed (\(why)) — awaiting mic"
                )
            } else if tracking == .session {
                Log.write("voice: on (\(why), session)")
            }
        } else {
            voice.end()
            Log.write("voice: off (\(why))")
        }
        guard was != voiceIsActive else { return }
        Task { await paint() }
    }

    private func scheduleVoiceGraceSweep() {
        let grace = voice.grace
        voiceGraceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(grace) + .milliseconds(200))
            guard let self, !Task.isCancelled else { return }
            guard self.voice.since != nil, !self.voice.micConfirmed else { return }
            self.voice.end()
            Log.write("voice: belief expired (mic never started — the tap typed a space)")
        }
    }

    /// While a show owns the ring, the re-assert loop must leave it alone: each step
    /// is asserted once and re-sending restarts the firmware's animation from the
    /// beginning, which turns a 4s lap into flashing.
    private var ringBusyUntil: Date = .distantPast
    /// What `paint` last sent the ring. Cleared by anything else that writes it.
    private var lastRing: CodexProtocol.LightingConfig?
    private var lastRingAt: Date = .distantPast
    /// What `paint` last got onto each key, by firmware slot id. Emptied by anything else
    /// that writes the keys, and by any write that may not have landed.
    private var lastKeys: [Int: CodexProtocol.ThreadState] = [:]
    private var lastFullKeys: Date = .distantPast
    /// Every key is rewritten at least this often, changed or not: it is what repairs a
    /// key the ChatGPT app painted over, which nothing here can read back. Not every
    /// resident tick: a full write is ~3s of reports over Bluetooth, holding the lock a
    /// colour change then waits behind, and the ChatGPT app skips writes its own state
    /// has not changed, so it repaints these keys only on its own transitions. Waking
    /// the pad and reconnecting still force a full write.
    private static let fullKeyInterval: TimeInterval = 30
    private var batchAborted = false
    private var retriedTimeout = false
    /// Last pad input or status change. See `AutoOff`.
    private var lastActivity = Date()
    private var lastPadActivity: Date = .distantPast
    private var isDark = false
    private var statusAskedAt: Date = .distantPast
    private var lastStatusLog: String?
    private var runningShow: String?
    private var showTask: Task<Void, Never>?
    private var showSessionID: String?

    /// While absent, a reconnect should be noticed in about this long.
    private let absentInterval: Duration = .seconds(2)
    /// While present this is drift repair, and can be lazy.
    private let presentInterval: Duration = .seconds(10)

    init(
        model: BoardModel,
        device: PadTransport = HIDDevice(),
        surveyPad: @escaping @Sendable () -> HIDDevice.Survey = HIDDevice.survey
    ) {
        self.model = model
        self.device = device
        self.surveyPad = surveyPad
    }

    /// Re-read anything the settings window can change.
    ///
    /// The dispatcher holds its own copy of the bindings, and the debounce history is
    /// cleared so a rebind is not swallowed by the previous key's window.
    func bindingsChanged() {
        // Fold in what the panes edit directly — actions, surfaces, voice — or everything
        // below reads the settings as they were before this change.
        model.updatePreferences { _ in }
        applyPreferences()

        // Muting a surface is retroactive: the sessions already holding its keys give
        // them up here, before the repaint below, so the switch has a visible effect
        // rather than one that arrives whenever those sessions happen to end.
        //
        // The cache goes first: a surface switched back on must be able to claim again,
        // and a session remembered as muted would keep being refused.
        mutedSessions.removeAll()
        sweepUnlistened()
        publish()

        // Every write saves immediately; the debounce lives in the store, so dragging
        // a slider costs one file write rather than one per frame.
        model.persist()
        Task { await paint() }
    }

    /**
     Show one state across all six keys for a moment, then restore the board.

     Brightness and effect only mean anything on the hardware — an emissive key at 55%
     is not a swatch at 55% opacity — so this is the only preview that tells the truth.
     */
    func preview(_ state: SessionState) {
        guard deviceIsOpen else { return }
        let calibration = model.calibration
        let appearance = model.appearances[state] ?? state.defaultAppearance
        lastRing = nil
        lastKeys = [:]

        Task { [weak self] in
            guard let self else { return }
            var batch: [[Data]] = []
            batch.append(self.device.prepare(
                lighting: CodexProtocol.LightingConfig(keys: .off, ambient: .off)
            ))
            for slot in 1...BoardLayout.slotCount {
                guard let physical = calibration.physicalSlot(for: slot) else { continue }
                guard let thread = try? CodexProtocol.ThreadState(
                    physicalSlot: physical,
                    color: appearance.color,
                    brightness: appearance.brightness,
                    effect: CodexProtocol.Effect(rawValue: appearance.effect.deviceCode) ?? .solid,
                    speed: appearance.speed
                ) else { continue }
                batch.append(self.device.prepare(threads: [thread]))
            }
            try? await self.device.write(batch: batch)
            Log.write("preview: \(state.rawValue)")
            try? await Task.sleep(for: .seconds(2))
            // Always hand the board back, or the preview becomes the board. A paint that
            // landed during the preview recorded keys the preview then painted over.
            self.lastKeys = [:]
            await self.paint()
        }
    }

    /**
     Paint the calibration legend and hold it.

     Deliberately **bypasses the calibration mapping**: physical key *n* is painted the
     color of logical slot *n*, because the mapping is the thing being established. Any
     existing record must not influence the capture, or a wrong mapping would confirm
     itself — the pad would light in the order the record already claims.

     It is also the only paint path that runs before a calibration exists, so it cannot
     take the usual "no calibration, do not write" guard.

     Held rather than flashed: Codex repaints these LEDs on its own schedule, so a single
     write can be overwritten within a second or two, leaving someone staring at a pad
     that has gone dark mid-capture. Reasserting every second is what makes the colors
     stay put long enough to read them off.
     */
    func beginCalibrationCapture() {
        guard deviceIsOpen else { return }
        calibrationTask?.cancel()
        lastRing = nil
        lastKeys = [:]
        calibrationTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                var batch: [[Data]] = []
                batch.append(self.device.prepare(
                    lighting: CodexProtocol.LightingConfig(keys: .off, ambient: .off)
                ))
                for entry in CalibrationCapture.legend {
                    guard let thread = try? CodexProtocol.ThreadState(
                        physicalSlot: entry.slot,
                        color: entry.color,
                        // Full brightness, solid: the operator has to distinguish six
                        // hues by eye, and a breathing key at 40% is genuinely hard to
                        // name against another that is mid-fade.
                        brightness: 1.0,
                        effect: .solid,
                        speed: 0
                    ) else { continue }
                    batch.append(self.device.prepare(threads: [thread]))
                }
                try? await self.device.write(batch: batch)
                try? await Task.sleep(for: .seconds(1))
            }
        }
        Log.write("calibration: painting legend")
    }

    /// Stop the capture and hand the board back.
    func endCalibrationCapture() {
        calibrationTask?.cancel()
        calibrationTask = nil
        lastKeys = [:]
        Task { await paint() }
    }

    /// Record what the operator saw, and adopt it immediately.
    func saveCalibration(observed: [Int]) -> Bool {
        guard let record = try? CalibrationCapture.record(observed: observed) else { return false }
        do { try record.save() } catch {
            Log.write("calibration: save failed — \(error.localizedDescription)")
            return false
        }
        model.calibration = record
        Log.write("calibration: saved \(record.rows.map { $0.map(String.init).joined(separator: ",") }.joined(separator: " / "))")
        endCalibrationCapture()
        return true
    }

    /**
     Seed the board from sessions that are already running.

     A hook only fires when a session *does* something, so a session sitting idle in
     another tab would be invisible until you went and typed in it — backwards for a
     board whose job is to tell you what is happening without being asked.
     */
    func reconnect() {
        let found = Discovery.runningSessions()
        // Counted rather than inferred: "9 found, 9 added" and "9 found, 6 added, 3 not
        // listened to" are the same line without this, and the difference is whether a
        // switch in Settings is doing anything at all.
        var skipped = 0
        let added = registry.reconnect(found, isListening: { host in
            let listening = self.model.preferences.listens(to: host)
            if !listening { skipped += 1 }
            return listening
        })
        Log.write(
            "reconnect: \(found.count) running session(s), \(added) added"
                + (skipped > 0 ? ", \(skipped) not listened to" : "")
        )
        // The backfill inside `reconnect` is the first time a restored entry's host is
        // known, so a muted surface can only be recognised here — not when the switch
        // was flipped.
        sweepUnlistened()
        publish()
        Task { await paint() }
    }

    /// Free any key held by a surface that is no longer listened to, and say so.
    ///
    /// Called after discovery and after a settings edit, which are the two moments the
    /// answer can change: one learns a host, the other changes the rule.
    private func sweepUnlistened() {
        let freed = registry.releaseUnlistened { self.model.preferences.listens(to: $0) }
        guard !freed.isEmpty else { return }
        Log.write(
            "surfaces: freed slot\(freed.count == 1 ? "" : "s") "
                + freed.map(String.init).joined(separator: ", ")
                + " — not listening to that surface"
        )
    }

    /// Push configured values into the parts that hold their own copies.
    ///
    /// The dispatcher and the registry cache theirs so their logic stays pure and
    /// testable, which means a config change has to be pushed rather than read.
    private func applyPreferences() {
        let prefs = model.preferences
        dispatcher.actions = model.actions
        dispatcher.scrollLines = prefs.scrollLines
        dispatcher.clockwiseScrollsUp = prefs.encoder.clockwiseScrollsUp
        pushToTalk.maxHoldSeconds = prefs.maxHoldSeconds
        // Cleared so a rebind is not swallowed by the previous binding's window.
        dispatcher.reset()
        registry.staleInterval = prefs.staleInterval
        registry.reserve(Set(model.actions.keys.compactMap(BoardLayout.slot(forKey:))))
    }

    func start() {
        // Say what was loaded, not just that something was. A config read from the
        // wrong path or merged wrongly is otherwise indistinguishable from defaults.
        let prefs = model.preferences
        Log.write(
            "OpenBoard starting (calibration: \(model.isCalibrationConfirmed ? "recorded" : "assumed"))"
        )
        Log.write(
            "config \(PreferencesStore.url().path): "
                + "idle=\(prefs.appearance(for: .idle).color.hex)/"
                + "\(prefs.appearance(for: .idle).effect.rawValue)@"
                + "\(Int(prefs.appearance(for: .idle).brightness * 100))%, "
                + "working=\(prefs.appearance(for: .working).effect.rawValue), "
                + "notifications=\(prefs.notificationStates.map { "\($0.key)->\($0.value.rawValue)" }.sorted().joined(separator: " ")), "
                + "muted=\(prefs.events.filter { !$0.value }.keys.sorted().joined(separator: ",") ) , "
                + "scroll=\(prefs.scrollLines)/"
                + "\(prefs.encoder.clockwiseScrollsUp ? "cw-up" : "cw-down") "
                + "stale=\(prefs.staleHours)h"
        )

        // Asked once at launch and logged, because these are the failures that look
        // like a broken app rather than a missing permission — and because a probe
        // that reports the wrong process's state (as the old AppleScript one did) is
        // only caught by comparing this line against what actually happens next.
        let permissions = PermissionProbe.inspect()
        Log.write(
            "permissions: input-monitoring=\(permissions.inputMonitoring.rawValue) "
                + "accessibility=\(permissions.accessibility.rawValue) "
                + "bluetooth=\(permissions.bluetooth.rawValue) "
                + permissions.automation
                    .map { "automation[\($0.key)]=\($0.value.rawValue)" }
                    .sorted().joined(separator: " ")
        )

        // The wiring the whole system depends on, and the only one that fails without
        // any symptom at all: a hook pointing at a moved bundle still looks configured.
        let audit = HookInstall.auditCurrent()
        Log.write(
            audit.isHealthy
                ? "hooks: all \(HookInstall.events.count) wired to this build"
                : "hooks: PROBLEM — \(audit.problems.map { "\($0) \(audit.statuses[$0].map(String.init(describing:)) ?? "?")" }.joined(separator: ", "))"
        )

        // Only when the preference asks for the chord: a missing binding then means
        // the voice key does nothing at all, which reads as a dead key, not a
        // missing line in a file the user may never have opened.
        if prefs.voiceChord {
            let chord = KeybindingInstall.audit(document: KeybindingInstall.load())
            Log.write(
                chord.isHealthy
                    ? "keybinding: ⌃Y wired to \(KeybindingInstall.action)"
                    : "keybinding: PROBLEM — ⌃Y \(chord.status), voice key is dead until repaired in Settings"
            )
        }

        // Restore the board before anything reads it, so a session keeps the key it
        // had. Entries that cannot still be true are dropped rather than trusted —
        // see RegistryStore.
        registry = RegistryStore.load(staleInterval: prefs.staleInterval)
        applyPreferences()
        if !registry.allEntries.isEmpty {
            Log.write(
                "registry: restored \(registry.entries.count) session(s) — "
                    + registry.entries
                        .sorted { $0.slot < $1.slot }
                        .map { "\($0.slot):\($0.state.rawValue)" }
                        .joined(separator: " ")
                    + (registry.waiting.isEmpty ? "" : ", \(registry.waiting.count) waiting off the board")
            )
        }

        startFocusWatcher()
        startKeyInterception()
        startMicWatcher()
        handyActivity.watch { [weak self] running in
            guard let self else { return }
            let was = self.voiceIsActive
            self.handyRunning = running
            guard was != self.voiceIsActive else { return }
            Log.write("voice: \(running ? "on" : "off") (Handy input)")
            Task { await self.paint() }
        }
        startHookServer()
        startResident()
        startT3()
        startCursor()
        reconnect()
    }

    /// Feed mic transitions into the voice belief. The callback arrives on
    /// MicActivity's own queue; everything stateful happens back on the main actor.
    private func startMicWatcher() {
        micActivity.watch { [weak self] running in
            Task { @MainActor in
                guard let self else { return }
                let was = self.voiceIsActive
                let reason = self.voice.micChanged(running: running)
                let now = self.voiceIsActive
                guard now != was else { return }
                Log.write("voice: \(now ? "on" : "off") (\(reason ?? "mic"))")
                await self.paint()
            }
        }
    }

    // MARK: - key interception

    /**
     Give the pad's keys meaning.

     Layer 1's keycodes are locked by the Codex app and cannot be remapped — but the
     device broadcasts every press on the vendor channel, so meaning is assigned here
     instead. Nothing on the pad has to be reconfigured.

     Registered once, against the device's line stream. The stream survives
     reconnects because the resident reopens the handle, and the handler is attached
     to this object rather than to any particular handle.
     */
    private func startKeyInterception() {
        device.onLine { [weak self] line in
            // A control reporting under a method this app does not know is invisible
            // here — `KeyEvent.parse` returns nil and the guard below drops it. That is
            // how the joystick went unnoticed for months. `openboard-probe --listen`
            // prints the raw stream when a new control needs identifying.
            // The stick shares the stream with the keys but speaks a different
            // method, which is why it looked inert for so long.
            if let sample = Joystick.parse(line) {
                Task { @MainActor in
                    self?.handle(stickAngle: sample.angle, deflection: sample.deflection)
                }
                return
            }
            if let status = PadStatus.parse(line) {
                Task { @MainActor in self?.apply(status) }
                return
            }

            guard let event = KeyEvent.parse(line) else { return }
            Task { @MainActor in self?.handle(key: event) }
        }
    }

    /// One push of the stick is one action, however many samples it emits.
    private func handle(stickAngle angle: Double, deflection: Double) {
        joystick.northAngle = model.preferences.joystick.northAngle
        joystick.clockwise = model.preferences.joystick.clockwise
        joystick.threshold = model.preferences.joystick.threshold

        guard let direction = joystick.update(angle: angle, deflection: deflection) else {
            return
        }
        noteActivity()
        guard let action = model.preferences.joystick.action(for: direction) else {
            Log.write("stick \(direction.rawValue): unbound")
            return
        }
        // The angle is logged because the mapping from angle to direction is the one
        // part that cannot be verified by reading the code — it depends on how the
        // hardware is oriented.
        Log.write(String(format: "stick %@ (a=%.3f)", direction.rawValue, angle))
        perform(action, key: "JOY.\(direction.rawValue)")
    }

    private func handle(key event: KeyEvent) {
        noteActivity()
        guard let intent = dispatcher.intent(for: event) else { return }
        switch intent {
        case let .jump(slot):
            guard model.preferences.agentKeysJump else {
                Log.write("key: slot \(slot) not jumped (turned off)")
                return
            }
            jump(to: slot)
        case let .action(action, key):
            perform(action, key: key)
        case .encoderPressed:
            encoderPressed()

        case let .release(key):
            // Only push-to-talk cares about the release edge, and only when the key
            // that was released is the one holding it — otherwise any other key's
            // release would end the dictation.
            if key == "ENC_CLK" {
                encoderReleased()
            } else if pushToTalk.heldBy == key {
                let voiceShortcut = model.actions[key] == .shortcut
                    && model.preferences.shortcuts[key]?.voice == true
                pushToTalk.end()
                if voiceShortcut { setVoice(false, why: "shortcut released") }
                Task { await paint() }
            }
        case let .scroll(lines):
            Actions.scroll(lines: lines)
            noteScroll(lines)
        }
    }

    private func jump(to slot: Int) {
        guard let view = model.slots.first(where: { $0.slot == slot }), view.isOccupied else {
            Log.write("key: slot \(slot) has no session")
            return
        }
        // Read before the raise, which changes what is in front. Recorded only if the
        // jump happened: otherwise you are still there, and Back would land in place.
        let here = Focus.here()
        let outcome = Focus.raise(view)
        if case .raised = outcome, let here { backHistory.record(here) }
        Log.write("key: jump to slot \(slot) -> \(outcome)")
    }

    /// Back to the window the last jump left, skipping any whose app has quit since.
    private func goBack(key: String) {
        while let place = backHistory.takeLatest() {
            guard let app = Focus.restore(place) else { continue }
            Log.write("key \(key): back to \(app.localizedName ?? "pid \(place.pid)")")
            return
        }
        Log.write("key \(key): nothing to go back to")
    }

    private func perform(_ action: KeyAction, key: String) {
        Log.write("key \(key) -> \(action.rawValue)")
        switch action {
        case .sync:
            Task { await paint() }
        case .settings:
            openSettingsWindow()
        case .reset:
            forgetAllSessions()
        case .approve, .reject:
            let decision: Actions.Decision = action == .approve ? .approve : .reject
            let outcome = Actions.respond(decision, slots: model.slots)
            switch outcome {
            case let .sent(slot):
                Log.write("key \(key): \(action.rawValue) sent to slot \(slot)")
            case .nothingPending:
                Log.write("key \(key): nothing is waiting")
            case let .ambiguous(slots):
                // Refusing is the feature. Guessing would answer a prompt the user
                // never read.
                Log.write(
                    "key \(key): refused — slots \(slots.map(String.init).joined(separator: ", ")) "
                        + "are both waiting; press one of those keys"
                )
            case let .focusFailed(slot, reason):
                Log.write("key \(key): slot \(slot) never came forward (\(reason)) — not sent")
            case let .failed(detail):
                Log.write("key \(key): \(detail)")
            case let .handOff(target):
                respondInT3(decision, target: target, key: key)
            }

        case .snippet:
            let text = model.snippets[key] ?? model.snippet
            let result = Actions.typeSnippet(text)
            Log.write(result.ok ? "key \(key): typed \(text)" : "key \(key): \(result.detail)")

        case .enter:
            let result = Actions.pressEnter()
            Log.write(result.ok ? "key \(key): sent ⏎" : "key \(key): \(result.detail)")

        case .shortcut:
            guard let shortcut = model.preferences.shortcuts[key] else {
                Log.write("key \(key): no shortcut recorded")
                return
            }
            // Hold needs a release edge, and only the pad's caps deliver one. The file
            // is hand-editable, so a hold on the dial or the stick is sent as a tap
            // rather than left to the 60s backstop.
            let canHold = BoardLayout.cells.contains { ($0.isAction || $0.isAgent) && $0.id == key }
            if shortcut.mode == .hold, canHold {
                // Gated on begin's verdict, not `isHeld`: another key's hold used to
                // pass that check and start a belief this key could never release.
                if pushToTalk.begin(shortcut, key: key), shortcut.voice {
                    setVoice(true, why: "shortcut hold", tracking: shortcut.voiceTracking)
                }
            } else {
                if shortcut.mode == .hold { Log.write("key \(key): cannot hold here — tapping") }
                let result = Actions.press(shortcut)
                Log.write(result.ok ? "key \(key): sent \(shortcut.label)" : "key \(key): \(result.detail)")
                if result.ok, shortcut.voice {
                    setVoice(!voiceIsActive, why: "shortcut", tracking: shortcut.voiceTracking)
                }
            }

        case .newtab:
            let result = Actions.newTerminalTab()
            Log.write(result.ok ? "key \(key): opened a Terminal tab" : "key \(key): \(result.detail)")

        case .newtabCmux:
            let result = Actions.newCmuxTab()
            Log.write(
                result.ok
                    ? "key \(key): opened a cmux tab — \(result.detail)"
                    : "key \(key): \(result.detail)"
            )

        case .newWorkspaceCmux:
            let result = Actions.newCmuxWorkspace()
            Log.write(
                result.ok
                    ? "key \(key): opened a cmux workspace — \(result.detail)"
                    : "key \(key): \(result.detail)"
            )

        case .voiceTap:
            // The chord invokes `voice:pushToTalk` directly and types nothing; space
            // is the fallback that also types spaces when the input is not empty.
            let chord = model.preferences.voiceChord
            let result = chord ? Actions.tapVoiceChord() : Actions.tapVoice()
            Log.write(
                result.ok
                    ? "key \(key): voice tap (\(chord ? "⌃Y" : "space"))"
                    : "key \(key): \(result.detail)"
            )
            // The same tap starts and stops it, so the belief flips with the key.
            if result.ok {
                setVoice(!voiceIsActive, why: "tapped", tracking: model.preferences.voiceTracking)
            }

        case .voiceTalk:
            // The release edge ends it — see PushToTalk for why this is never trusted
            // to happen on its own.
            guard key == "ENC.long"
                || BoardLayout.cells.contains(where: { ($0.isAction || $0.isAgent) && $0.id == key })
            else {
                Log.write("key \(key): hold to dictate needs a release edge")
                return
            }
            if pushToTalk.begin(key: key, dictation: true) { Task { await paint() } }

        case .voiceToggle:
            let result = Actions.toggleVoice()
            Log.write(result.ok ? "key \(key): toggled voice" : "key \(key): \(result.detail)")
            if result.ok {
                setVoice(!voiceIsActive, why: "/voice", tracking: model.preferences.voiceTracking)
            }

        case .popover:
            openMenuBarPopover()

        case .tabForward:
            let result = Actions.nextTab()
            Log.write(result.ok ? "key \(key): next tab" : "key \(key): \(result.detail)")

        case .tabBack:
            let result = Actions.previousTab()
            Log.write(result.ok ? "key \(key): previous tab" : "key \(key): \(result.detail)")

        case .prevSession, .nextSession:
            stepSession(forward: action == .nextSession)

        case .back:
            goBack(key: key)

        case .arrowUp, .arrowDown, .arrowLeft, .arrowRight:
            let direction: Joystick.Direction = switch action {
            case .arrowUp: .up
            case .arrowDown: .down
            case .arrowLeft: .left
            default: .right
            }
            let result = Actions.arrow(direction)
            Log.write(result.ok ? "key \(key): arrow \(direction.rawValue)"
                                : "key \(key): \(result.detail)")
        }
    }

    /**
     Watch which session is in front of you.

     Started once, from `start()`. It was briefly created in `bindingsChanged()`
     instead, which never runs at launch and runs on every settings edit — so the
     indicator never appeared and each edit leaked another observer and poll loop.
     */
    private func startFocusWatcher() {
        let watcher = FocusWatcher { [weak self] surface in
            guard let self, self.focused != surface else { return }
            self.focused = surface
            // Which slot it matched, not just what was in front. A handle that matches
            // nothing looks identical in the log to one that matches — and "the
            // indicator does not work" is usually the session having no recorded tty or
            // no name yet, not the watcher.
            let matched = self.registry.entries.first {
                self.isFocused($0, name: self.name(of: $0))
            }
            // Including what the key is told to emit: "the pulse is the wrong color" is
            // otherwise indistinguishable in the log from "focus never matched".
            let emitted = matched.map { entry -> String in
                let shown = Viewing.display(entry.state, isFocused: true)
                let look = Viewing.appearance(shown, isFocused: true, from: self.model.appearances)
                return " -> slot \(entry.slot) (\(shown.rawValue)) "
                    + "\(look.color.hex)/\(look.effect.rawValue)@\(Int(look.brightness * 100))%"
            }
            Log.write("focus: \(Self.describe(surface))" + (emitted ?? ""))
            self.publish()
            Task { await self.paint() }
        }
        focusWatcher = watcher
        watcher.start()
    }

    /**
     Move to the next or previous occupied key, and raise it.

     Wraps, and skips empty slots — stepping through five free keys to reach the one
     other session would make the control useless on a board that is mostly empty,
     which is the normal case.

     Starts from whatever is focused, so it walks from where you are rather than from
     slot 1 every time.
     */
    private func stepSession(forward: Bool) {
        let occupied = model.slots.filter(\.isLive).map(\.slot).sorted()
        guard !occupied.isEmpty else {
            Log.write("key JOY: no sessions to step to")
            return
        }
        // The published flag rather than a second comparison of its own: this used to
        // match a tty by suffix while `publish` matched it exactly, so the two could
        // disagree about which slot you were in, and only one of them painted.
        let current = model.slots.first { slot in
            slot.isLive && slot.cwd != nil && slot.isFocused
        }?.slot

        let next: Int
        if let current, let index = occupied.firstIndex(of: current) {
            let step = forward ? 1 : -1
            next = occupied[(index + step + occupied.count) % occupied.count]
        } else {
            next = forward ? occupied.first! : occupied.last!
        }
        Log.write("key JOY: session \(next)")
        jump(to: next)
    }

    /// Re-read the tab titles, and republish only if one changed.
    ///
    /// On the presence cycle rather than on every repaint: it is an Apple Event per
    /// call, and a title changes when a session changes topic — minutes, not frames.
    private func refreshTerminalTitles() async {
        let titles = await TerminalTitles.read()
        guard titles != terminalTitles else { return }
        terminalTitles = titles
        publish()
    }

    /// Re-read cmux's surfaces, and republish only if something changed.
    ///
    /// On the same cycle and for the same reason as the tab titles: it is a subprocess
    /// per call, and what it answers — which surface a session is in, and what that
    /// surface is called — changes when someone moves a tab or a session changes topic.
    ///
    /// Skipped entirely when cmux is not running, so a user who does not have it never
    /// pays for a process spawn every few seconds.
    private func refreshCmuxSurfaces() async {
        guard Focus.isRunning(bundleID: Cmux.bundleID), let cli = Focus.cmuxCLI else {
            guard !cmuxSurfaces.isEmpty else { return }
            cmuxSurfaces = [:]
            publish()
            return
        }
        /*
         Kept to the sessions on the board, not everything cmux is running.

         cmux's tree holds every process in every surface — language servers,
         `caffeinate`, whatever a session shelled out to a second ago — and on a working
         machine that set changes several times a *second*. Storing all of it made the
         "did anything change" comparison below true on almost every cycle, so the board
         republished and rewrote the registry file continuously for churn no row could
         ever display. Nothing reads this map except by a session's pid.
        */
        let sessionPIDs = Set(registry.allEntries.compactMap(\.pid))
        let surfaces = await Task.detached { Cmux.surfaces(cli: cli) }.value
            .filter { sessionPIDs.contains($0.key) }

        /*
         Logged on change, like `device present`.

         What is worth reading is what the board resolved: which slot is in which
         surface, and under what name. Those are the two things "the cmux row will not
         jump" and "the cmux row has the wrong name" are asking about, and both are
         otherwise invisible.
        */
        let placed = registry.entries
            .sorted { $0.slot < $1.slot }
            .compactMap { entry -> String? in
                guard let pid = entry.pid, let surface = surfaces[pid] else { return nil }
                let name = surface.title.flatMap(TerminalTitle.clean) ?? "unnamed"
                return "\(entry.slot):\(pid)→\(surface.ref) “\(name)”"
            }
        lastCmuxLog = Log.changed(
            "cmux", last: lastCmuxLog,
            to: placed.isEmpty
                ? "reachable, no session on the board is in it"
                : placed.joined(separator: ", ")
        )
        guard surfaces != cmuxSurfaces else { return }
        cmuxSurfaces = surfaces
        publish()
    }

    /// Free the key of any desktop chat archived in the Claude app — it sends no
    /// `SessionEnd` and its process lives on, so nothing else would. See `ClaudeDesktop`.
    private func releaseArchivedDesktopSessions() async {
        let archived = registry.allEntries.filter {
            $0.claudeDesktopSession.map { ClaudeDesktop.isArchived(hostSessionID: $0) } ?? false
        }
        guard !archived.isEmpty else { return }
        for entry in archived {
            SessionTitle.forget(transcriptPath: entry.transcriptPath)
            registry.release(sessionID: entry.sessionID)
            Log.write("released \(Self.place(entry)) (\(entry.sessionID.prefix(8))) — archived in the Claude app")
            if showSessionID == entry.sessionID { stopShow() }
        }
        rebalanceBoard()
        publish()
        await paint()
    }

    /// The desktop chats for the off-board list. At most every ten seconds, and off the
    /// main actor: it lists a directory of a few hundred records.
    private func refreshDesktopChats() async {
        guard Date().timeIntervalSince(desktopRecentAt) >= 10 else { return }
        desktopRecentAt = Date()
        let since = Date().addingTimeInterval(-Self.listedWindow)
        let chats = await Task.detached { ClaudeDesktop.recentChats(since: since) }.value
        let changed = chats.map { [$0.sessionID, $0.title ?? ""] }
            != desktopRecent.map { [$0.sessionID, $0.title ?? ""] }
        desktopRecent = chats
        if changed { publish() }
    }

    /**
     Whether this entry is the session in front of you.

     Two surfaces, matched on what each one actually exposes. A Terminal tab carries the
     session's tty, which is exact. A VS Code window carries its active tab's name, and
     the extension names that tab after the session — so the match is on the name the
     board is already showing in the row, and a chat too young to have been named simply
     does not match rather than matching the wrong one.
     */
    private func isFocused(_ entry: SessionRegistry.Entry, name: String?) -> Bool {
        switch focused {
        case let .terminal(tty):
            return entry.tty == tty
        case let .cmux(surface):
            // By pid, because that is the only thing both sides have: cmux does not
            // expose a tty for a surface, and the registry does not know a surface id
            // until this map is read.
            return entry.pid.flatMap { cmuxSurfaces[$0]?.id } == surface
        case let .vscode(windowTitle):
            guard entry.entrypoint == "claude-vscode", let name else { return false }
            return WindowTitle.names(name, in: windowTitle)
        case let .t3code(threadID):
            return entry.sessionID == T3Code.sessionPrefix + threadID
        case let .cursor(chatID):
            return entry.sessionID == Cursor.sessionPrefix + chatID
        case .elsewhere:
            return false
        }
    }

    /// What the row calls this session — the tab title where the host offers one, and
    /// Claude Code's own name otherwise. Shared by `publish` and the focus match so the
    /// two cannot disagree about what a session is called.
    ///
    /// cmux carries the same titles Terminal does, because it is Claude Code that writes
    /// them; they arrive with the same spinner glyph in front and go through the same
    /// `TerminalTitle.clean`.
    private func name(of entry: SessionRegistry.Entry) -> String? {
        cursorTitles[entry.sessionID]
            ?? t3Connection(forSession: entry.sessionID)?.titles[entry.sessionID]
            ?? entry.tty.flatMap { terminalTitles[$0] }
            ?? entry.pid.flatMap { cmuxSurfaces[$0]?.title }.flatMap(TerminalTitle.clean)
            ?? SessionTitle.forSession(transcriptPath: entry.transcriptPath)
    }

    /// One line for the log. A window title is long and a tty is not, so the title is
    /// clipped rather than allowed to push the matched slot off the end of the line.
    private static func describe(_ surface: FocusedSurface) -> String {
        switch surface {
        case let .terminal(tty): return tty
        case let .cmux(surface): return "cmux \(surface)"
        case let .vscode(windowTitle): return "vscode “\(windowTitle.prefix(60))”"
        case let .t3code(threadID): return "t3 \(threadID.prefix(8))"
        case let .cursor(chatID): return "cursor \(chatID.prefix(8))"
        case .elsewhere: return "elsewhere"
        }
    }

    private func ambientSide() -> CodexProtocol.LightingSide {
        /*
         Dictation owns the ring while it runs.

         Above every mode, `off` included: this is not a summary of the board, it is
         feedback that the machine is listening to you right now — the one moment where
         a light that is otherwise dark by design has something urgent to say. It ends
         the moment the belief does, and the belief is bounded. See `VoiceSignal`.
        */
        if model.preferences.ambient.voiceRainbow, voiceIsActive {
            lastAmbientLog = Log.changed("ring", last: lastAmbientLog, to: "voice: rainbow")
            return CodexProtocol.LightingSide(
                color: RGB(0xFFFFFF), brightness: 1, effect: .rainbow, speed: 0.75
            )
        }

        let mode = Ambient.Mode(rawValue: model.preferences.ambient.mode) ?? .events
        guard let resolved = Ambient.resolve(
            states: signalledStates, mode: mode, appearances: model.appearances,
            // Without this, `fixed` resolves to nothing and the ring is silently dark —
            // a mode that is documented, selectable, and does nothing.
            fixed: model.preferences.ambient.fixed
        ) else { return .off }

        // Logged on change, because a ring that is dark by design and one that is dark
        // by bug look identical — the same trap the config path fell into.
        lastAmbientLog = Log.changed(
            "ring", last: lastAmbientLog,
            // Describe the *appearance*, not the state: in fixed mode there is no
            // winning state, and reading "dark" beside a lit color is worse than no
            // log at all.
            to: resolved.appearance.effect == .off
                ? "\(mode.rawValue): dark"
                : "\(mode.rawValue): \(resolved.state?.rawValue ?? "held") "
                    + "\(resolved.appearance.color.hex)@"
                    + "\(Int(resolved.appearance.brightness * 100))% "
                    + "\(resolved.appearance.effect.rawValue)"
        )

        let appearance = resolved.appearance
        return CodexProtocol.LightingSide(
            color: appearance.color,
            brightness: appearance.brightness,
            effect: CodexProtocol.Effect(rawValue: appearance.effect.deviceCode) ?? .solid,
            speed: appearance.speed
        )
    }

    /**
     Bring the settings window up from a key press.

     `showSettingsWindow:` goes through the responder chain, and an `.accessory` app
     with no Dock icon and no key window frequently has nobody in that chain to receive
     it — `sendAction` returns false and nothing happens, silently. That is exactly what
     the dial did: the press was dispatched and logged, and no window appeared.
     Activating first puts something in the chain.

     There is deliberately **no fallback that hunts for the window and orders it front**.
     An earlier version had one, and logging the app's actual window list disproved it:
     even with Settings open, `NSApp.windows` holds only `NSStatusBarWindow` and
     `MenuBarExtraWindow`. SwiftUI's `Settings` scene simply is not there to be found,
     so that code could never have run — and a fallback that cannot fire is worse than
     none, because it reads as a safety net.
     */
    private func openSettingsWindow() {
        /*
         An injected closure, not `NSApp.delegate as? AppDelegate`.

         That cast silently returned nil from here — SwiftUI's
         `NSApplicationDelegateAdaptor` does not guarantee that `NSApp.delegate` is your
         own type — so the dial logged "settings: opened" and opened nothing. The same
         call worked from `applicationShouldHandleReopen`, which is *inside* the
         delegate and never needed the cast, and that difference is what made it look
         like the hold was broken rather than the plumbing.

         A closure cannot be nil-by-surprise: it is either wired at start or it is not,
         and the log says which.
         */
        guard let openSettings else {
            Log.write("settings: FAILED — no opener wired")
            return
        }
        openSettings()
    }

    /**
     Report a turn of the dial, once per gesture.

     Rotation was the only input that produced no trace at all, which made "did the
     encoder do anything?" unanswerable after the fact — the same blind spot that hid a
     dark ring and an unnamed session earlier.

     Summarised rather than logged per tick: a single turn emits ticks every few
     milliseconds, and one line each would bury everything else. The ticks are collected
     and written out once the turn stops.
     */
    private func noteScroll(_ lines: Int) {
        scrolledLines += lines
        scrollSummary?.cancel()
        scrollSummary = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self, self.scrolledLines != 0 else { return }
            let total = self.scrolledLines
            self.scrolledLines = 0
            Log.write("encoder: scrolled \(abs(total)) lines \(total > 0 ? "up" : "down")")
        }
    }

    /**
     The dial went down.

     The long action fires *while still held* rather than on release. Classifying on
     release feels broken: you hold the dial, nothing happens, you let go, and the
     window appears afterwards — with no way to know whether you held it long enough,
     so people release early and get the wrong action.
     */
    private func encoderPressed() {
        encoderClick.threshold = model.preferences.encoder.longPressInterval
        encoderClick.press()
        encoderHoldTask?.cancel()
        encoderHoldTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .seconds(self.encoderClick.threshold))
            guard !Task.isCancelled, self.encoderClick.shouldFireLong() else { return }
            guard let action = self.model.preferences.encoder.longPress else { return }
            Log.write("key ENC: held past \(Int(self.encoderClick.threshold * 1000))ms")
            self.perform(action, key: "ENC.long")
        }
    }

    /// The dial came back up. Fires the press action only if the hold did not already
    /// take over — otherwise one press would fire both bindings.
    private func encoderReleased() {
        encoderHoldTask?.cancel()
        encoderHoldTask = nil
        let release = encoderClick.release()
        if pushToTalk.heldBy == "ENC.long" {
            pushToTalk.end()
            Task { await paint() }
        }
        switch release {
        case .short:
            guard let action = model.preferences.encoder.click else { return }
            perform(action, key: "ENC")
        case .handled, .spurious:
            break
        }
    }

    /// Open the menu, or close it if it is open: what a click on the icon does.
    private func openMenuBarPopover() {
        toggleMenu(mayOpen: true)
    }

    /**
     Close the menu, for a row that opens one of *our* windows.

     Activating another application dismisses it by itself, which is why jumping to a
     chat needs nothing here. Settings does: it is this app's own window, the panel never
     resigns to it, and the menu is left hanging over the thing it just opened.

     **Only safe from inside the open menu.** Up to macOS 26 this is a click, which would
     open a closed one. That is why it is a separate command from `openSettings`, which
     the dial's long press also calls with no menu on screen.
     */
    func dismissMenuBarPopover() {
        toggleMenu(mayOpen: false)
    }

    /**
     `MenuBarExtra` owns its `NSStatusItem` and offers no way to open or close its window,
     so the item is found through its status bar window.

     Up to macOS 26 the item's button is clicked. macOS 27 ignores that click: the menu is
     an "expanded interface session" there. Cancelling one is public API; asking for one is
     not, so a system without it logs a line and nothing else happens. Both are called by
     name because CI builds with the macOS 26 SDK, which has neither.
     */
    private func toggleMenu(mayOpen: Bool) {
        for window in NSApp.windows {
            guard let button = Self.statusButton(in: window.contentView) else { continue }
            guard #available(macOS 27, *) else {
                button.performClick(nil)
                Log.write("menu: clicked the icon")
                return
            }
            let (ownItem, session, cancel, request) = (
                Selector(("statusItem")), Selector(("expandedInterfaceSession")),
                Selector(("cancel")), Selector(("_requestExpandedInterfaceSession"))
            )
            guard window.responds(to: ownItem),
                  let item = window.perform(ownItem)?.takeUnretainedValue() as? NSStatusItem,
                  item.responds(to: session)
            else { break }
            if let open = item.perform(session)?.takeUnretainedValue() as? NSObject {
                guard open.responds(to: cancel) else { break }
                open.perform(cancel)
                Log.write("menu: closed")
            } else if mayOpen {
                guard item.responds(to: request) else { break }
                item.perform(request)
                Log.write("menu: opened")
            }
            return
        }
        Log.write("menu: FAILED — this macOS has no way in")
    }

    private static func statusButton(in view: NSView?) -> NSStatusBarButton? {
        guard let view else { return nil }
        if let button = view as? NSStatusBarButton { return button }
        for child in view.subviews {
            if let found = statusButton(in: child) { return found }
        }
        return nil
    }

    /// Release the socket and the device handle. Without this the socket file is left
    /// behind and the next launch has to clear it before it can bind.
    func stop() {
        reassertTask?.cancel()
        reassertTask = nil
        // Before anything else: a key left logically down outlives this process and
        // corrupts every keystroke on the machine afterwards.
        pushToTalk.releaseIfHeld()
        handyActivity.stop()
        focusWatcher?.stop()
        // The board survives a restart. Saved on the way out *and* after every change,
        // because a crash never reaches this line.
        RegistryStore.save(registry)
        closeDeviceSync()
        Task { await hooks.stop() }
    }

    // MARK: - hooks

    private func startHookServer() {
        Task {
            do {
                try await hooks.start { [weak self] event in
                    await self?.handle(event)
                }
                Log.write("hook socket listening at \(await hooks.socketPath)")
            } catch {
                // The socket failing to bind is worth surfacing: it means no session
                // will ever report, and the board would sit empty looking healthy.
                Log.write("hook socket FAILED: \(error.localizedDescription)")
                await MainActor.run {
                    self.model.apply(device: .permissionDenied(missing: ["a usable hook socket"]))
                }
            }
        }
    }

    /**
     Read T3 Code's threads for as long as the app runs, from this Mac and every machine
     added in Settings.

     Independent of the pad, like the hook socket: a thread that changes while the pad is
     asleep or away must already be on the board when it comes back.
     */
    private func startT3() {
        t3Connections += T3Code.readServers().map { T3Connection(server: $0) }
        publishT3Servers()
        for connection in t3Connections { startT3(connection) }
    }

    private func startT3(_ connection: T3Connection) {
        connection.task?.cancel()
        connection.task = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.pollT3(connection) else { return }
                try? await Task.sleep(for: delay)
            }
        }
    }

    /// This Mac's token was saved or removed. Asks now, rather than after a 30s wait that
    /// a rejected token would otherwise be sitting in.
    func t3TokenChanged() { startT3(t3Connections[0]) }

    /**
     Read T3 on another machine too. One already added takes the new address and token.

     It has to answer now: only its server can say which machine it is.

     - Returns: why it could not be added, or nil.
     */
    func addT3Server(address typed: String, token: String) async -> String? {
        guard let address = T3Code.address(from: typed) else {
            return "That is not an address. Try http://name:3773."
        }
        let found: T3Code.Environment
        do {
            found = try await T3Client.environment(at: address)
        } catch {
            Log.write("t3: \(address.absoluteString) not added — \(error.localizedDescription)")
            return "No T3 Code server answered at \(address.absoluteString). \(error.localizedDescription)"
        }
        guard let server = T3Code.Server(environment: found, address: address, token: token) else {
            return "The server at \(address.absoluteString) does not say which machine it is."
        }
        if let origin = T3Code.readRuntime().flatMap({ URL(string: $0.origin) }),
           let own = try? await T3Client.environment(at: origin), own.environmentId == server.id {
            return "That is this Mac's own server, which is read already."
        }

        let known = t3Connections.first { $0.server?.id == server.id }
        let servers = t3Connections.compactMap(\.server)
        do {
            try T3Code.saveServers(
                known == nil ? servers + [server] : servers.map { $0.id == server.id ? server : $0 }
            )
        } catch {
            return error.localizedDescription
        }
        Log.write("t3: \(known == nil ? "added" : "updated") \(server.name) at \(server.address)")
        let connection = known ?? T3Connection(server: server)
        if known == nil { t3Connections.append(connection) } else { connection.update(server) }
        publishT3Servers()
        startT3(connection)
        return nil
    }

    /// Stop reading another machine. Its threads leave the board with it.
    func removeT3Server(id: String) async -> String? {
        guard let connection = t3Connections.first(where: { $0.server?.id == id }) else { return nil }
        do {
            try T3Code.saveServers(t3Connections.compactMap(\.server).filter { $0.id != id })
        } catch {
            return error.localizedDescription
        }
        t3Connections.removeAll { $0 === connection }
        publishT3Servers()
        connection.task?.cancel()
        // A read being handled could put a thread back on a key after this let it go.
        await connection.task?.value
        for entry in registry.allEntries where t3ServerID(ofSession: entry.sessionID) == id {
            registry.release(sessionID: entry.sessionID)
            if showSessionID == entry.sessionID { stopShow() }
        }
        Log.write("t3: removed \(connection.server?.name ?? id)")
        followSidebar()
        rebalanceBoard()
        publish()
        Task { await paint() }
        return nil
    }

    private func publishT3Servers() {
        model.apply(t3Status: t3Connections[0].status)
        model.apply(t3Servers: t3Connections.compactMap { connection in
            connection.server.map {
                T3ServerView(id: $0.id, name: $0.name, address: $0.address, status: connection.status)
            }
        })
    }

    private func t3ServerID(ofSession sessionID: String) -> String? {
        T3Code.threadID(fromSession: sessionID).flatMap(T3Code.serverID(ofThread:))
    }

    /// The server a T3 thread is on. Nil for a session that is not one.
    private func t3Connection(forSession sessionID: String) -> T3Connection? {
        guard T3Code.threadID(fromSession: sessionID) != nil else { return nil }
        let server = t3ServerID(ofSession: sessionID)
        return t3Connections.first { $0.server?.id == server }
    }

    /**
     One read of a T3 server, fed through `handle` as if each change were a hook.

     The events go through the same path as every hook, so claiming, the "never steal an
     orange key" rule, laps and the log are the board's own rather than a second copy.
     */
    private func pollT3(_ connection: T3Connection) async -> Duration {
        let asked = ContinuousClock.now
        let result = await connection.client.poll(full: connection.state.needsFullRead(now: Date()))
        connection.pollTimings.append(ContinuousClock.now - asked)
        // A token change restarted the loop while this was in flight; the new loop asks
        // again, and two loops applying snapshots would emit everything twice.
        guard !Task.isCancelled else { return .zero }

        let status: T3Code.Status
        let emissions: [T3Code.Emission]
        var reason: String?
        var titlesChanged = false
        var promptSubmitted = false
        switch result {
        case let .snapshot(snapshot):
            let update = connection.state.apply(snapshot, now: Date())
            emissions = update.emissions
            status = .connected(threads: connection.state.threadCount)
            // Before the events, so a thread's first row already carries its name.
            titlesChanged = update.titles != connection.titles || update.projects != connection.projects
                // Not `updatedAt`: it moves with every running thread, and the row's age
                // only needs to be as fresh as the next publish.
                || update.listed.map { [$0.threadID, $0.title ?? "", $0.phase.rawValue] }
                    != connection.listed.map { [$0.threadID, $0.title ?? "", $0.phase.rawValue] }
            connection.titles = update.titles
            connection.projects = update.projects
            connection.listed = update.listed
            // Also before the events, so a new thread takes its place in the order at once.
            connection.sidebar = update.sidebar
            t3Moves.removeAll { update.sidebar.reflects($0.move) || Date() >= $0.until }
            if followSidebar() {
                titlesChanged = true
                Task { await paint() }
            }
            promptSubmitted = update.promptSubmitted
            // Once per value: a status this was not written against means a nightly
            // changed the model, and the thread is showing white because of it.
            let unknown = Set(snapshot.threads.flatMap { [$0.status, $0.activityRunStatus] }
                .compactMap { $0 })
                .subtracting(T3Code.knownStatuses)
                .subtracting(connection.unknownStatuses)
            if !unknown.isEmpty {
                connection.unknownStatuses.formUnion(unknown)
                Log.write("\(connection.logName): unknown status \(unknown.sorted().joined(separator: ", ")) — shown as idle")
            }
        case let .unavailable(why, detail):
            // A server that is gone may be relaunching, so its keys wait out the grace.
            // A token or protocol problem will not fix itself by waiting.
            // On a clock that stops while the Mac sleeps: another machine is always gone in
            // the first seconds after waking, and the night does not count against it.
            emissions = why == .serverDown
                ? connection.state.serverLost(
                    now: Date(timeIntervalSinceReferenceDate: ProcessInfo.processInfo.systemUptime)
                )
                : connection.state.reset()
            status = why
            reason = detail
        case .timedOut:
            // The pid was alive when this request was sent. A snapshot that misses
            // its deadline is a busy server, not a relaunch: `serverLost` would give
            // the keys up after a minute and blank the board while T3 is busiest.
            // Hold the last snapshot. Two seconds, not fifteen — a long backoff is
            // what left a settled key lit after the server had already answered.
            let held = connection.state.trackedCount
            connection.lastLog = Log.changed(
                connection.logName, last: connection.lastLog,
                to: "busy — shell request timed out, holding \(held) thread\(held == 1 ? "" : "s")"
            )
            return .seconds(2)
        }

        connection.status = status
        publishT3Servers()
        connection.lastLog = Log.changed(
            connection.logName, last: connection.lastLog,
            to: status.summary(remote: connection.server != nil) + (reason.map { " (\($0))" } ?? "")
        )
        // Given up on the server — gone past its grace, or a token it refuses: its threads
        // are not listed either.
        if !connection.state.isPrimed, !connection.listed.isEmpty {
            connection.forget()
            t3Moves.removeAll { T3Code.serverID(ofThread: $0.move.threadID) == connection.server?.id }
            followSidebar()
            titlesChanged = true
        }

        for emission in emissions {
            await handle(HookServer.Event(raw: emission.payload))
        }
        // Released directly rather than as an event: an event muted in the pane is the
        // likeliest way the original release was lost, and it would be refused again.
        if case .connected = status {
            let orphans = connection.state.orphaned(
                registry.allEntries.map(\.sessionID), server: connection.server?.id
            )
            for sessionID in orphans {
                registry.release(sessionID: sessionID)
                Log.write("t3: released \(sessionID.prefix(8)) — its thread is no longer tracked")
                if showSessionID == sessionID { stopShow() }
            }
            if !orphans.isEmpty {
                rebalanceBoard()
                titlesChanged = true
                Task { await paint() }
            }
        }
        if titlesChanged { publish() }
        if promptSubmitted, voiceIsActive {
            setVoice(false, why: "prompt submitted (T3)")
        }
        switch status {
        case .connected: return .milliseconds(1500)
        case .noToken, .serverDown: return .seconds(5)
        // Neither fixes itself, and a saved token restarts the loop at once anyway.
        case .tokenRejected, .protocolMismatch, .wrongServer: return .seconds(30)
        }
    }

    /// Read Cursor's chat list for as long as the app runs — only ever for the chats on
    /// the board, so with none there it costs nothing.
    private func startCursor() {
        cursorTask?.cancel()
        cursorTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.pollCursor() else { return }
                try? await Task.sleep(for: delay)
            }
        }
    }

    /**
     One read of the headers of the Cursor chats on the board, fed through `handle`:
     archived and deleted chats free their keys, a chat waiting on you turns orange, and
     every row takes the chat's own name.
     */
    private func pollCursor() async -> Duration {
        // On a key or waiting for one: a waiting chat that turns orange must be seen.
        let known = registry.allEntries.compactMap { Cursor.chatID(fromSession: $0.sessionID) }
        // Off the main actor: a read can wait up to 100 ms on a write in progress.
        let headers = await Task.detached { Cursor.readHeaders(ids: known) }.value
        // Only when there was something to read: with no chats known nothing is opened.
        if !known.isEmpty {
            lastCursorLog = Log.changed(
                "cursor", last: lastCursorLog,
                to: headers == nil ? "chat list unreadable — keys held as they are" : "chat list readable"
            )
        }
        let update = cursor.apply(headers, known: known)
        for emission in update.emissions {
            await handle(HookServer.Event(raw: emission.payload))
        }
        if headers != nil, update.titles != cursorTitles {
            cursorTitles = update.titles
            publish()
        }
        // The off-board list's recent chats, every ten seconds rather than every poll.
        if Date().timeIntervalSince(cursorRecentAt) >= 10 {
            cursorRecentAt = Date()
            let since = Date().addingTimeInterval(-Self.listedWindow)
            // Unreadable (a write in progress) is not "no chats": keep what was there.
            let recent = await Task.detached { Cursor.readRecent(since: since) }.value ?? cursorRecent
            let changed = recent.map { [$0.chatID, $0.name ?? ""] }
                != cursorRecent.map { [$0.chatID, $0.name ?? ""] }
            cursorRecent = recent
            if changed { publish() }
        }
        return .milliseconds(1500)
    }

    /// One of Cursor's own hook events: translated, then handled like any other.
    private func receiveCursor(_ raw: [String: Any]) async {
        guard let emission = cursor.receive(raw) else {
            if raw["hook_event_name"] as? String == "beforeSubmitPrompt" {
                Log.write("hook beforeSubmitPrompt: refused (Cursor, not an agent chat)")
            }
            return
        }
        // Dictation ends when what it was dictating is sent.
        if emission.claims, voiceIsActive {
            setVoice(false, why: "prompt submitted (Cursor)")
        }
        // Only a prompt takes a key. A tool call or a stop in a chat the board does not
        // know — a subagent's, or Cmd-K's — has nothing to update.
        guard emission.claims || registry.isKnown(emission.sessionID) else { return }
        await handle(HookServer.Event(raw: emission.payload))
    }

    /**
     Approve or reject the one orange T3 thread, through T3's API.

     Not ⏎ and ⎋: T3's approval UI is buttons with no keyboard shortcut. But the same
     rule as a terminal: the thread is brought up first, and the answer goes only once T3
     is in front *showing that thread* — so you see the prompt being answered, and a
     raise that did not land answers nothing.
     */
    private func respondInT3(_ decision: Actions.Decision, target: SlotView, key: String) {
        guard let sessionID = target.sessionID,
              let threadID = T3Code.threadID(fromSession: sessionID),
              let connection = t3Connection(forSession: sessionID)
        else { return }
        let raised = Focus.raise(target)
        // A question needs an answer typed in T3, and T3 itself refuses to dismiss one
        // from outside while the turn is live. Taking you there is the whole answer.
        if target.pendingTool == "user_input" {
            Log.write("key \(key): slot \(target.slot) is a question waiting — answer it in T3 (\(raised))")
            return
        }
        let answer = decision == .approve ? "accept" : "decline"
        Task {
            var landed = false
            let deadline = Date().addingTimeInterval(1.5)
            while !landed, Date() < deadline {
                landed = T3Window.isFrontmost ? await T3Window.focusedThreadID() == threadID : false
                if !landed { try? await Task.sleep(for: .milliseconds(80)) }
            }
            guard landed else {
                Log.write("key \(key): slot \(target.slot) never came forward in T3 (\(raised)) — not sent")
                return
            }
            // Read after the raise, from the latest snapshot: a request answered in T3
            // meanwhile is gone, and its id must not be sent.
            guard let requestID = connection.state.pendingRequestID(forSession: sessionID) else {
                Log.write("key \(key): slot \(target.slot) has nothing pending any more — already answered")
                return
            }
            let result = await connection.client.respond(
                threadID: threadID, requestID: requestID, decision: answer
            )
            switch result {
            case .sent:
                Log.write("key \(key): \(answer) sent to slot \(target.slot) (T3)")
            case let .failed(detail):
                Log.write("key \(key): T3 refused the \(answer) for slot \(target.slot): \(detail)")
            }
        }
    }

    private func handle(_ event: HookServer.Event) async {
        // Cursor's own chats arrive through Claude Code's hooks with Cursor's payload,
        // which the rules below would refuse for having no entrypoint. Translated first,
        // they come back through here as `cursor_*` events — see `Cursor`.
        let raw = event.raw
        if Cursor.isHookPayload(raw) {
            await receiveCursor(raw)
            return
        }

        /*
         Delegating-state carve-out, ahead of `Eligibility.evaluate`.

         `SubagentStart`/`SubagentStop` payloads carry `agent_id`/`agent_type` even
         though they describe the *parent* session's own bookkeeping, not a subagent
         process reporting in — `Eligibility.evaluate`'s first two checks would refuse
         both unconditionally otherwise (Eligibility.swift:79-86). This branch is keyed
         on the two literal event names only, never on "any event with an agent field",
         so a subagent's own PreToolUse/PostToolUse (which also carries those fields)
         still falls through to `Eligibility.evaluate` below and is refused exactly as
         today. `adjustDelegation` never allocates — an unknown `session_id` is
         ignored rather than given a key, so scarcity is preserved by construction.

         This also bypasses the CLAUDE_AGENT_ID/
         CLAUDE_AGENT_TYPE env checks Eligibility would otherwise apply, so a *nested*
         subagent's own SubagentStart could in principle reach `adjustDelegation` and
         over-count. Bounded by the authoritative reconcile on every `Stop` (below),
         which replaces the incremental count with the true `background_tasks` size
         regardless of how it got there.

         No `publish()`/`paint()` here: `SubagentStart` precedes the turn's own `Stop`
         by construction (spike-observed ordering), so there is no visible state change
         to paint at dispatch time — the effect surfaces the next time `Stop` reconciles
         and (possibly) overrides `.done` to `.background`, which already repaints.

         `agentID` (from the same `agent_id` field Eligibility would have rejected on)
         is what turns `delegatingAgentIDs` into a set rather than a bare counter — see
         `SessionRegistry.Entry.delegatingAgentIDs`'s doc comment for the race this
         closes. A missing/empty `agent_id` degrades to a no-op inside
         `adjustDelegation` itself, not here.
         */
        if event.name == "SubagentStart" || event.name == "SubagentStop",
           let sessionID = event.sessionID {
            registry.adjustDelegation(
                sessionID: sessionID, event: event.name,
                agentID: event.eligibilityPayload.agentID
            )
            return
        }

        // Fail-closed: an unrecognised surface gets no key. Applied here rather than
        // in the helper so the rules live in one place and can be reasoned about.
        //
        // The configured list is passed through: without it `entrypoints` in config.json
        // was read, saved and shown, and changed nothing.
        let verdict = Eligibility.evaluate(
            env: event.environment,
            payload: event.eligibilityPayload,
            configured: model.preferences.entrypoints,
            harness: event.harness
        )
        guard verdict.eligible, let hookSessionID = event.sessionID else {
            Log.write("hook \(event.name): refused (\(verdict.reason.rawValue) \(verdict.detail))")
            return
        }

        // The Claude desktop app's own id for this session — a different id from
        // `sessionID`, and the only one its link opens a chat by. Recorded on the entry
        // below, with everything else an event can teach it.
        let desktopSession = event.entrypoint == "claude-desktop"
            ? event.environment["CLAUDE_CODE_HOST_SESSION_ID"].flatMap { $0.isEmpty ? nil : $0 }
            : nil

        guard let state = EventMapper.state(
            for: event.name,
            matcher: event.matcher,
            enabledEvents: model.events,
            notifications: model.notifications
        ) else {
            Log.write("hook \(event.name): no state mapping\(event.matcher.map { " (\($0))" } ?? "")")
            return
        }
        /*
         Remember that this harness has ever worked here.

         Recorded from the first event rather than inferred from the config, because a
         wired hook proves nothing: the file can say all the right things while the
         binary path is stale, which is the exact failure `HookInstall` audits for. An
         event arriving is the only proof that the whole path works end to end.

         Written through `updatePreferences`, which saves — debounced, so a session
         firing a hook every few seconds costs one write rather than one per tool call.
        */
        let sender = event.harness ?? Harness.claudeCode.id
        if !model.preferences.harnessesSeen.contains(sender) {
            model.updatePreferences { $0.harnessesSeen = ($0.harnessesSeen + [sender]).sorted() }
            model.persist()
            Log.write("harness: \(sender) reported for the first time")
        }

        // What the event *maps to*, which is not always what gets applied — the
        // branches below can decline it. A line that reads like a state change while
        // nothing changed is how a stuck key stayed invisible for a whole session, so
        // anything that declines says so on its own line.
        Log.write("hook \(event.name) maps to \(state.rawValue) [\(hookSessionID.prefix(8))]")

        var sessionID = continuations[hookSessionID] ?? hookSessionID
        if event.environment["CLAUDE_CODE_SESSION_KIND"] == "bg",
           !registry.isKnown(sessionID) {
            guard let parent = registry.allEntries.first(where: {
                SessionTranscript.continuation(of: $0.transcriptPath) == hookSessionID
            }) else {
                Log.write("hook \(event.name): refused (background session, parent not known)")
                return
            }
            continuations[hookSessionID] = parent.sessionID
            sessionID = parent.sessionID
            Log.write("hook \(event.name): merged into \(Self.place(parent)) (\(parent.sessionID.prefix(8)))")
            if event.name == "SessionStart" { return }
        }

        if event.name == "SessionStart", continuations[hookSessionID] != nil { return }

        // Dictation ends when what it was dictating is sent.
        if event.name == "UserPromptSubmit", voiceIsActive {
            setVoice(false, why: "prompt submitted")
        }

        /*
         Session ended — drop the entry and shift later sessions up to close the gap.
         CLI endings and T3 releases share this path. `SessionTitle.forget` drops the
         departed session's cached transcript name; the remaining sessions keep theirs.
         */
        if state == .ended {
            mutedSessions.remove(sessionID)
            if let entry = registry.known(forSession: sessionID) {
                SessionTitle.forget(transcriptPath: entry.transcriptPath)
                registry.release(sessionID: sessionID)
                Log.write("hook \(event.name): released \(Self.place(entry)) (\(sessionID.prefix(8)))")
                // Settling a thread mid-lap is having seen it. Left running, the lap held
                // the ring green over whatever session shifted onto the freed key.
                if showSessionID == sessionID { stopShow() }
                // Not refilled at once after `/clear`: it ends a session and starts its
                // successor in the same tab a moment later, and that successor — idle, so
                // unable to displace anyone — must find the key still free. Anything else
                // (a settled thread, a closed tab) is refilled now.
                if event.raw["reason"] as? String == "clear" {
                    refillHeldUntil = Date().addingTimeInterval(3)
                } else {
                    rebalanceBoard()
                }
                publish()
                Task { await paint() }
            }
            return
        }

        // Captured before anything mutates the registry: a lap fires on a *transition*,
        // never on a repaint. Reading it afterwards would compare a state to itself and
        // either fire on every hook or never fire at all.
        let previousState = registry.known(forSession: sessionID)?.state

        /*
         Adopt a session we have never seen start, before anything else looks at it.

         The registry is rebuilt from hooks and `SessionStart` fires once, so a session
         already running when this app starts — after a restart, a rebuild, or the
         cutover from the Node CLI — would otherwise stay invisible forever.

         This runs *first* deliberately. It was originally placed after the
         attention-clear branch, which returns early for PostToolUse — so a session
         quietly working through tool calls, which is most of them, was never adopted
         and the board reported zero sessions while hooks arrived normally.

         Safe here because eligibility has already run: only allowed entrypoints
         (`cli`, `claude-vscode`, `claude-desktop` by default) reach this point, never a
         subagent or an embedded SDK client.
         */
        // A discovered host holding a placeholder hands its slot over here, rather
        // than the session taking a second key and the board showing it twice.
        //
        // CLAUDE_PID first, because if Claude Code ever exports it that is
        // canonical. Fall back to walking up from the hook helper's parent — its
        // ppid is a shell or claude itself, and the claude ancestor's pid is what
        // Terminal's per-tab tty match needs. Without this fallback, every hook
        // arrives with pid=nil and every "jump to slot N" reports noWindow.
        // A known session's live pid is reused: the walk is a `ps` per ancestor, on the
        // main actor, on every hook — and hooks fire several times a minute per session.
        // Not on `SessionStart`: a resume can bring the session up in another tab, and a
        // zombie or a reused pid still answers `kill(pid, 0)` — the old tty would stick.
        let known = event.name == "SessionStart" ? nil : registry.known(forSession: sessionID)
        let hookPID = event.environment["CLAUDE_PID"].flatMap(Int.init)
            ?? known?.pid.flatMap { SessionRegistry.processIsAlive($0) ? $0 : nil }
            ?? event.hookPPID.flatMap(Self.claudePID(fromAncestryOf:))
        // Likewise the tty — another `ps` — while the process is the same.
        let hookTTY = hookPID == known?.pid && known?.tty != nil
            ? known?.tty
            : hookPID.flatMap(Self.tty(forPID:))

        /*
         A surface the board is not listening to gets no key, and neither does a
         headless probe — `claude` driven in a pty with no human behind it (CodexBar's
         usage probe does this every 16 minutes), which reports `cli` like any pty
         session and is only told apart by its parent chain.

         Placed here rather than in `Eligibility`, which is pure and answers from the
         payload and the environment: which app *owns* a session is a question only the
         process table can answer, and the hook payload cannot carry it. Placed before
         the adoption and both claims below, so a muted session never takes a key it
         would immediately have to give back.

         Asked only for a session that is not already on the board, and remembered:
         hooks arrive several times a minute per session, and every one of them would
         otherwise pay for the walk up the process tree just to be refused again.
        */
        // A resume can bring a session back in another surface, so a start asks again.
        if event.name == "SessionStart" { mutedSessions.remove(sessionID) }
        if !registry.isKnown(sessionID), let pid = hookPID {
            let host = mutedSessions.contains(sessionID) ? nil : ProcessAncestry.host(ofPID: pid)
            if host == .headless {
                mutedSessions.insert(sessionID)
                Log.write("hook \(event.name): refused (headless-host pid=\(pid))")
                return
            }
            if let host, !model.preferences.listens(to: host) {
                mutedSessions.insert(sessionID)
            }
            if mutedSessions.contains(sessionID) {
                Log.write("hook \(event.name): refused (not listening to that surface)")
                return
            }
        }

        /*
         A desktop chat takes its key at its first real event, not at `SessionStart`.

         The Claude app starts a hidden warm-up session whenever you switch chats
         (anthropics/claude-code#90798), and fires `SessionStart` for every old chat you
         only click past. Keyed at start, the six keys fill with chats nobody is in. The
         adoption below picks the session up from its first prompt or tool call instead.
        */
        if event.name == "SessionStart", event.entrypoint == "claude-desktop",
           !registry.isKnown(sessionID) {
            Log.write("hook SessionStart: deferred (claude-desktop takes a key at its first event)")
            return
        }

        if registry.adoptRealSessionID(
            sessionID,
            pid: hookPID,
            tty: hookTTY,
            cwd: event.cwd,
            transcriptPath: event.transcriptPath ?? SessionTranscript.locate(sessionID: sessionID),
            entrypoint: event.entrypoint
        ) {
            // Known now, so the branches below apply the event like any other.
            Log.write("hook \(event.name): matched a running session already on the board")
            publish()
        }

        func claim(as state: SessionState) {
            // The tty is what makes a jump exact — Terminal's dictionary exposes it
            // per tab. Omitting it here meant an adopted session could be seen but not
            // raised: "jump to slot 1 -> noWindow".
            let claimed = registry.claim(
                sessionID: sessionID,
                cwd: event.cwd,
                pid: hookPID,
                tty: hookTTY,
                transcriptPath: event.transcriptPath
                    ?? SessionTranscript.locate(sessionID: sessionID),
                entrypoint: event.entrypoint,
                state: state
            )
            logClaim(claimed, event: event.name, sessionID: sessionID)
        }

        // Not for a session waiting off the board: it is known, and the branches below
        // update it in place. `rebalance` at the end decides whether it gets a key.
        if event.name != "SessionStart", !registry.isKnown(sessionID) {
            Log.write("hook \(event.name): adopting a session already in progress")
            claim(as: state)
            // Publish immediately.
            //
            // The branches below can return early — an attention-clear for a session
            // that is not asking for anything does — and a claim that never reaches
            // the model is invisible to everything that reads it. The pad painted
            // correctly from the registry while the menu bar showed nothing and
            // pressing the key reported "slot 1 has no session".
            publish()
            Task { await paint() }
        }

        /*
         Learn anything this entry is still missing, before any branch can return.

         A session restored from disk or discovered from the process table arrives with
         no transcript and no cwd, and nothing else revisits those fields. Placed at the
         bottom of this function it was unreachable for exactly the hook that fires most:
         `PostToolUse` returns early unless the session is in an attention state, so the
         board stayed unnamed while hooks arrived normally — the same trap that once made
         session adoption itself unreachable.
         */
        let transcript = event.transcriptPath
            ?? SessionTranscript.locate(sessionID: sessionID)
        if registry.enrich(
            sessionID: sessionID,
            cwd: event.cwd,
            transcriptPath: transcript,
            entrypoint: event.entrypoint,
            tty: hookTTY,
            pid: hookPID,
            claudeDesktopSession: desktopSession
        ) {
            // Logged once per session, when it happens: an unnamed row is otherwise
            // indistinguishable from a session that genuinely has no transcript.
            Log.write(
                "enriched \(sessionID.prefix(8)): "
                    + "transcript=\(transcript.map { ($0 as NSString).lastPathComponent } ?? "none") "
                    + "cwd=\(event.cwd.map { ($0 as NSString).lastPathComponent } ?? "none")"
            )
            // The adoption above publishes before this runs, and a desktop chat is always
            // adopted, so without this its key cannot open the chat until something else
            // happens to republish.
            publish()
        }

        if event.name == "SessionStart" {
            // Compacting in the middle of a turn restarts the session, not the turn.
            claim(as: event.source == "compact" && previousState == .working ? .working : state)
            // The enrich above ran before this claim, so a new desktop session would
            // otherwise not be jumpable until its first prompt.
            registry.enrich(sessionID: sessionID, claudeDesktopSession: desktopSession)
        } else if EventMapper.clearsAttention.contains(event.name) {
            /*
             A tool just ran, so this session is working — whatever it was showing.

             This used to require an attention state and return otherwise, on the
             reasoning that `PostToolUse` is only interesting as an attention-clear and
             repainting on every tool call would write to the device constantly. The
             optimisation was right and the guard implemented it wrongly: it conflated
             *do not repaint* with *do not record*.

             The consequence was a key stuck on the wrong color for a whole turn. Once
             anything moved a working session to `idle` — an `idle_prompt` notification,
             or a relaunch — `PostToolUse` was the only hook firing for the rest of that
             turn, and it did nothing. The board showed idle white through minutes of
             work, and the log said `PostToolUse -> working` the whole time because the
             line is written before this branch.

             Skipping when it is *already* working keeps the write traffic exactly where
             it was: that is the common case by a wide margin.
             */
            guard let existing = registry.known(forSession: sessionID),
                  existing.state != .working
            else { return }
            registry.setState(sessionID: sessionID, to: .working)
            Log.write("hook \(event.name): \(existing.state.rawValue) -> working")
        } else {
            /*
             `idle_prompt` false-demotion guard, ahead of the delegating override below.

             Claude Code fires a Notification with subtype `idle_prompt` on an idle
             timer (~60s after a turn ends), independent of whether background work is
             still running. A config that maps `idle_prompt` to any state but `.idle` —
             the one `mayReplace` already refuses — would otherwise repaint a purple
             `.background` key. Skipped
             entirely (no `setState`, no repaint) rather than re-applying `.background`,
             matching this function's own "a branch that declines says so on its own
             line, without touching the registry" precedent (`clearsAttention` above).
             */
            let delegatedBefore = registry.known(forSession: sessionID)?.delegatingAgentIDs.count ?? 0
            if EventMapper.suppressesDelegating(
                eventName: event.name,
                matcher: event.matcher,
                delegatedCount: delegatedBefore
            ) {
                Log.write(
                    "hook \(event.name) idle_prompt suppressed (delegating, "
                        + "\(delegatedBefore) in flight) [\(sessionID.prefix(8))]"
                )
                return
            }

            /*
             Background override: a `Stop` that would paint `.done` paints `.background`
             instead while anything the turn started is still running — a shell, a
             monitor, a background subagent, any kind in `background_tasks`. Not
             `.working`: the agent is not mid-turn, and a dev server left running would
             hold a key blue for hours. Not `.done`: something is still going.

             `background_tasks` (every entry, via `backgroundTaskIDs`) is authoritative
             and replaces the whole `delegatingAgentIDs` set — never trusted as a running total
             across `Stop`s. This is a no-op for every event that does not map to
             `.done` — Claude Code's `Stop` is the case this override exists for, but
             another harness's `.done`-mapped events and a `Notification` subtype remapped to `.done`
             (`HarnessPane`'s picker) reach the same override too — so a plain turn with
             no background work writes exactly the same `.done` it always has.

             No deferred-transition replay needed for the last task landing: when the
             final background subagent finishes, the CLI has been observed to inject a
             synthetic `UserPromptSubmit` (its prompt begins with `<task-notification>`)
             followed by a real `Stop` — not a documented contract, but consistent
             across hardware validation. That follow-on `Stop` reconciles the count to
             zero and paints `.done` through this exact path — nothing needs to be
             stashed and replayed when the counter drops.
             */
            if state == .done {
                registry.reconcileDelegation(
                    sessionID: sessionID,
                    ids: event.backgroundTaskIDs
                )
            }
            let delegatedCount = registry.known(forSession: sessionID)?.delegatingAgentIDs.count ?? 0
            let delegating = delegatedCount > 0
            let applied = (state == .done && delegating) ? SessionState.background : state
            if state == .done, delegating {
                Log.write(
                    "hook \(event.name) deferred to background ("
                        + "\(delegatedCount) in flight) [\(sessionID.prefix(8))]"
                )
            }
            registry.setState(sessionID: sessionID, to: applied, pendingTool: event.toolName)
        }

        // A state change can entitle a waiting session to a key — this one, or another.
        rebalanceBoard()
        publish()
        fireLap(from: previousState, sessionID: sessionID)
        /*
         Not awaited. Hooks are handled one at a time, so waiting on the pad here held
         every later hook — the next `Stop` included — in the socket backlog for a whole
         repaint (~3s over Bluetooth). `paint` coalesces: a repaint already in flight
         gets one follow-up, which reads the registry as it is by then.
         */
        Task { await paint() }
    }

    /// Say where a claim landed — on a key, from whom, or nowhere. A key changing hands
    /// without a line is how a working thread once vanished from the board unexplained.
    private func logClaim(_ result: SessionRegistry.ClaimResult, event: String, sessionID: String) {
        let id = sessionID.prefix(8)
        switch result.mode {
        case .kept:
            return
        case .waiting:
            Log.write("hook \(event): no key \(id) may take — waiting off the board")
        default:
            let from = result.displaced.map { " from \($0.sessionID.prefix(8)), which now waits off the board" } ?? ""
            Log.write("hook \(event): \(id) took slot \(result.entry?.slot ?? 0) (\(result.mode.rawValue))\(from)")
        }
    }

    /// Give waiting sessions the keys they are owed, and log each one.
    @discardableResult
    private func rebalanceBoard() -> Bool {
        guard Date() >= refillHeldUntil else { return false }
        let placed = registry.rebalance()
        for placement in placed {
            let from = placement.displaced
                .map { " from \($0.sessionID.prefix(8)), which now waits off the board" } ?? ""
            Log.write(
                "slot \(placement.entry.slot): \(placement.entry.sessionID.prefix(8)) "
                    + "back on the board (\(placement.mode.rawValue))\(from)"
            )
        }
        return !placed.isEmpty
    }

    /// "slot 3", or "off the board" for a session waiting for a key.
    private static func place(_ entry: SessionRegistry.Entry) -> String {
        entry.slot > 0 ? "slot \(entry.slot)" : "off the board"
    }

    /**
     Fire the ring lap a state change earns, if any.

     Separate from `handle` so the rule stays one line: **only a transition**. Firing on
     every paint turns the ring into a strobe and, worse, teaches you that a lap means
     nothing — which costs the one signal that is visible from across the room.
     */
    private func fireLap(from previous: SessionState?, sessionID: String) {
        // Known, not only on a key: one waiting off the board that turns orange still laps
        // the ring, or it would be an orange nobody can see.
        let current = registry.known(forSession: sessionID)?.state
        if current != previous {
            lastActivity = Date()
            if showSessionID == sessionID { stopShow() }
        }
        guard let name = Laps.show(
            from: previous, to: current, settings: model.preferences.ambient
        ) else { return }
        guard let show = Shows.show(named: name) else { return }
        Log.write("lap \(name): \(previous?.rawValue ?? "none") -> \(current?.rawValue ?? "none")")
        play(show: show, sessionID: sessionID)
    }

    /**
     Walk up from a pid until finding a `claude` process.

     Hooks run as children of the shell or of `claude` itself, so the ppid we get
     from the payload is one or two hops away from the session process. `ps -o
     comm=` on each ancestor tells us where in the chain the real `claude` sits.

     Bounded by depth: cyclic process tables are a `ps` bug, not a real state, but
     an unbounded loop here would freeze the hook path.
     */
    static func claudePID(fromAncestryOf pid: Int) -> Int? {
        var current = pid
        for _ in 0..<8 {
            guard let info = ProcessAncestry.defaultParentOf(current) else { return nil }
            // info.path is *current's* command, per `ps -o ppid=,comm=`.
            let comm = info.path.split(separator: "/").last.map(String.init) ?? info.path
            if comm == "claude" { return current }
            guard info.parent > 1 else { return nil }
            current = info.parent
        }
        return nil
    }

    /// The tty of a live process, so a key can raise the right tab later. Captured at
    /// claim time because `ps` cannot resolve one for a dead pid.
    private static func tty(forPID pid: Int) -> String? {
        let raw = Subprocess.run("/bin/ps", ["-o", "tty=", "-p", String(pid)], timeout: 2).trimmed
        // "??" means no controlling terminal — normal for an extension-hosted session.
        guard !raw.isEmpty, raw != "??" else { return nil }
        return raw.hasPrefix("/dev/") ? raw : "/dev/\(raw)"
    }

    // MARK: - the resident loop

    private func startResident() {
        reassertTask = Task { [weak self] in
            var wasPresent: Bool?
            while !Task.isCancelled {
                guard let self else { return }
                let survey = self.surveyPad()
                let present = survey.found
                self.model.apply(isWired: survey.isWired)
                // Which pad, not just whether one is there: the name in the menu bar is
                // filed under this.
                self.model.apply(deviceSerial: survey.serial)
                self.lastPresenceLog = Log.changed("device present", last: self.lastPresenceLog, to: "\(present) (matched \(survey.matched), vendor \(survey.vendorInterfaces), transport \(survey.transport ?? "none"))"
                )
                let changed = present != wasPresent
                wasPresent = present

                if changed, present {
                    // A reconnect: repaint at once rather than waiting out a tick,
                    // then again shortly after, because Codex takes the LEDs back as
                    // it comes up and the first write can lose that race.
                    await self.reopen()
                    await self.paint()
                    try? await Task.sleep(for: .milliseconds(1500))
                    self.lastRing = nil
                    self.lastKeys = [:]
                    await self.paint()
                } else if present {
                    await self.paint()
                    await self.askStatus()
                } else {
                    await self.closeDevice()
                    // The menu bar still shows the board while the pad is away. Through
                    // `paint`, which tidies before its device guard, so the registry is
                    // never mutated while a paint is parked mid-write.
                    await self.paint()
                }

                await self.refreshTerminalTitles()
                await self.refreshCmuxSurfaces()
                await self.releaseArchivedDesktopSessions()
                await self.refreshDesktopChats()
                await self.publishDeviceStatus(present: present)
                self.logPaintStats()
                try? await Task.sleep(for: present ? self.presentInterval : self.absentInterval)
            }
        }
    }

    private func reopen() async {
        closeDeviceSync()
        lastRing = nil
        lastKeys = [:]
        do {
            try device.open()
            deviceIsOpen = true
            statusAskedAt = .distantPast
            lastOpenLog = Log.changed("device open", last: lastOpenLog, to: "yes")
            await askStatus()
        } catch {
            deviceIsOpen = false
            // The distinction that matters: denied is a permission the user can grant,
            // anything else is the pad not being there.
            lastOpenLog = Log.changed("device open", last: lastOpenLog, to: "NO — \(error.localizedDescription)")
        }
    }

    /// One line a minute: how long paints took and how the pad answered. The `paint: ok`
    /// line cannot say this — a 200ms paint and a 4s one of timed-out acks read the same.
    private func logPaintStats() {
        guard Date().timeIntervalSince(statsSince) >= 60 else { return }
        let acks = device.ackStats
        let delta = acks - statsAcks
        defer {
            paintTimings = []
            for connection in t3Connections { connection.pollTimings = [] }
            paintRPCs = 0
            statsSince = Date()
            statsAcks = acks
        }
        for connection in t3Connections where !connection.pollTimings.isEmpty {
            let polls = connection.pollTimings.map { Int($0.seconds * 1000) }.sorted()
            Log.write("\(connection.logName) stats: \(polls.count) polls, median \(polls[polls.count / 2])ms, max \(polls.last!)ms")
        }
        guard !paintTimings.isEmpty else { return }
        let ms = paintTimings.map { Int($0.seconds * 1000) }.sorted()
        Log.write(
            "paint stats: \(ms.count) paints, median \(ms[ms.count / 2])ms, max \(ms.last!)ms, "
                + "\(paintRPCs) rpcs; acks \(delta.acked) ok, \(delta.timedOut) timed out, \(delta.late) late; "
                + "round trip \(delta.latencySummary); "
                + "\(delta.reportsWritten) reports took \(delta.writeMilliseconds)ms to hand over"
        )
    }

    private func closeDevice() async { closeDeviceSync() }

    /// Drop a handle that is no longer working, so the next cycle reopens it.
    ///
    /// Separate from `closeDeviceSync` only to log it: "the pad stopped responding and
    /// the app noticed" and "the pad went away" look identical afterwards, and the
    /// first is the one that used to never happen.
    private func invalidateHandle() {
        guard deviceIsOpen else { return }
        Log.write("device handle dropped after a failed write — will reopen")
        closeDeviceSync()
    }

    private func closeDeviceSync() {
        if deviceIsOpen {
            device.close()
            deviceIsOpen = false
        }
        model.apply(padStatus: nil)
    }

    private func publishDeviceStatus(present: Bool) async {
        if !present {
            guard Date().timeIntervalSince(presenceAskedAt) >= 30 else { return }
            presenceAskedAt = Date()
            let presence = await Task.detached(priority: .utility) {
                DeviceDiagnostics.presence()
            }.value
            guard !Task.isCancelled, !surveyPad().found else { return }
            lastPresenceReason = Log.changed("device missing", last: lastPresenceReason, to: String(describing: presence))
            switch presence {
            case .pairedButAsleep: model.apply(device: .bluetoothDisconnected)
            case .bluetoothOff: model.apply(device: .bluetoothOff)
            case .notPaired, .unknown, .connected: model.apply(device: .notFound)
            }
            return
        }
        presenceAskedAt = .distantPast
        if !deviceIsOpen {
            await reopen()
            // A handle dropped after a failed write comes back here. Paint now, or the
            // board stays wrong for another full resident interval.
            if deviceIsOpen { await paint() }
        }
        if deviceIsOpen {
            model.apply(device: .ready)
            return
        }
        // Do not guess. The pad being visible but unopenable was reported as
        // "Input Monitoring" regardless of whether that permission was actually the
        // problem, which sends people to a settings pane where the switch is already on.
        // Grant checked first: it is the durable problem, and the one with a settings
        // fix. Secure Keyboard Entry is checked next — it produces the identical
        // kIOReturnNotPermitted, but the remedy is whatever engaged it, not settings.
        let access = PermissionProbe.inputMonitoring()
        if !access.isGranted {
            model.apply(device: .permissionDenied(missing: ["Input Monitoring"]))
            return
        }
        let secure = PermissionProbe.secureInput()
        model.apply(device: secure.active
            ? .secureInputBlocked(holder: secure.holderDescription)
            : .inUseElsewhere)
    }

    // MARK: - painting

    /**
     Drop sessions whose process is gone, age what is left, and give waiting sessions the
     keys they are owed.

     `prune` existed with exactly the right reasoning in its own doc comment — "a dead
     session holding a key makes the board claim activity that does not exist" — and was
     never called from anywhere. So a closed Terminal tab kept its key until the 12h stale
     window, and the header counted it as live. `rebalance` runs here, not only on events,
     because a finished key's grace runs out with no event at all.
     */
    private func tidyRegistry() {
        var boardChanged = registry.prune() > 0
        if registry.decay(
            doneAfter: TimeInterval(model.preferences.doneDecaySeconds),
            holdAttention: model.preferences.holdAttention
        ) > 0 {
            boardChanged = true
        }
        if rebalanceBoard() { boardChanged = true }
        // A finished session's half hour on the off-board list ends with no event either.
        if boardChanged || model.offBoard.map(\.sessionID) != offBoard().map(\.sessionID) { publish() }
    }

    /// What the ring and auto-off read: every key, and any session waiting off the board
    /// that is asking for you — unless you took it off or dismissed it. The ring is the one
    /// place that session's orange can still show.
    private var signalledStates: [SessionState] {
        registry.entries.map(\.state)
            + registry.waiting.filter { $0.state.isAttention && !$0.held && !$0.dismissed }.map(\.state)
    }

    /// Auto-off has the lights down. Dictation's ring overrides it.
    private var lightsAreOut: Bool {
        !voiceIsActive && AutoOff.isDark(
            idleFor: Date().timeIntervalSince(lastActivity),
            after: model.preferences.autoOffSeconds,
            states: signalledStates
        )
    }

    /// The ring has nothing to show once a show hands it back — the same rule `paint()`
    /// uses to pick it.
    private var ringRestsDark: Bool { lightsAreOut || ambientSide().isDark }

    /// Push the whole board to the pad.
    ///
    /// Nothing paints without calibration: slot order is never assumed, and a
    /// confidently wrong light is worse than no light.
    func paint() async {
        var painted = (written: 0, skipped: 0)
        /*
         Never two at once.

         `paint` is async and every caller can trigger it — the resident loop, each
         hook, a settings edit, the battery refresh. `@MainActor` does not prevent
         reentrancy: it only means one runs at a time *between* suspension points, and
         `await device.write` is a suspension point right in the middle. A second paint
         then enters while the first is parked and mutates `registry` through `prune`
         and `decay`, which is overlapping exclusive access to a struct — a hard trap,
         not a race that merely produces a wrong light.

         It crashed the app with `swift_beginAccess` from the resident loop. Coalescing
         is also simply correct: two repaints of the same board are one repaint, and the
         second would only re-send what the first already sent.
         */
        guard !isPainting else {
            repaintWanted = true
            return
        }
        isPainting = true
        defer {
            isPainting = false
            // Anything that asked while this was in flight gets exactly one follow-up,
            // so a burst of hooks collapses into a single extra repaint.
            if repaintWanted {
                repaintWanted = false
                Task { await paint() }
            }
        }

        // Before any guard: the menu bar shows the board with the pad asleep or away, so
        // what it lists must stay true without one.
        tidyRegistry()

        guard deviceIsOpen else {
            lastPaintLog = Log.changed("paint", last: lastPaintLog, to: "skipped — device not open")
            return
        }
        let calibration = model.calibration
        // A capture owns the keys until it ends. Otherwise the re-assert loop repaints
        // the board over the legend a second after it appears, and the operator is
        // asked to name colors that are no longer there.
        guard calibrationTask == nil else {
            lastPaintLog = Log.changed("paint", last: lastPaintLog, to: "deferred — calibrating")
            return
        }

        let dark = lightsAreOut
        if dark != isDark {
            Log.write("auto-off: lights \(dark ? "off" : "on")")
            isDark = dark
        }
        let lit = !dark && !registry.entries.isEmpty

        do {
            // Build the whole repaint first, then write it under a single lock. A board
            // update is one logical operation; taking the cross-process lock once per
            // key gave seven chances to collide with another writer.
            var batch: [[Data]] = []
            var written = 0
            var skipped = 0

            // Silence the layer's own backlight, or it floods the pad and buries every
            // per-key color. rgbcfg needs a complete config — both sides, always.
            // Silence the key backlight, or it floods the pad and buries per-key
            // color. Skipped entirely while a show owns the ring: this call carries
            // the ring config too, so sending it mid-show cuts the animation off.
            //
            // Only when it changed, or every 30s in case another app took it: each send
            // restarts the ring's animation.
            var ringFrame: [Data]?
            var ringFirst = false
            if runningShow == nil, Date() >= ringBusyUntil {
                let ring = CodexProtocol.LightingConfig(keys: .off, ambient: dark ? .off : ambientSide())
                if ring != lastRing || Date().timeIntervalSince(lastRingAt) > 30 {
                    ringFrame = device.prepare(lighting: ring)
                    // After a reconnect, a wake or another writer the backlight may be on
                    // and burying the keys until this lands, so it goes first. Otherwise
                    // the key that changed does: the ring is three reports, ~0.8s.
                    ringFirst = lastRing == nil
                    lastRing = ring
                    lastRingAt = Date()
                }
            }

            var threads: [CodexProtocol.ThreadState] = []
            for (slot, entry) in registry.occupancy() {
                // A slot the calibration does not cover is skipped rather than guessed.
                // Counted, because "every key went dark" and "the app wrote every key
                // and the pad ignored it" look identical from the outside and have
                // completely different causes.
                guard let physical = calibration.physicalSlot(for: slot) else {
                    skipped += 1
                    continue
                }
                // A free slot takes `ended`'s look, only while a session is on the board.
                // `viewing` is applied here rather than stored — see Viewing.
                let viewing = entry.map { isFocused($0, name: name(of: $0)) } ?? false
                let state = entry.map { Viewing.display($0.state, isFocused: viewing) } ?? .ended
                let appearance = lit && !registry.reserved.contains(slot)
                    ? Viewing.appearance(state, isFocused: viewing, from: model.appearances)
                    : .off
                let effect = CodexProtocol.Effect(rawValue: appearance.effect.deviceCode) ?? .solid
                let thread = try CodexProtocol.ThreadState(
                    physicalSlot: physical,
                    color: appearance.color,
                    brightness: appearance.brightness,
                    effect: effect,
                    speed: appearance.speed
                )
                threads.append(thread)
                written += 1
            }
            /*
             Only the keys that changed, between full writes.

             Over Bluetooth each 64-byte report takes ~180ms to hand over, measured, and a
             key is two reports: six keys cost ~2s where the one that went green costs
             ~0.35s. Every key still goes out every `fullKeyInterval`.
             */
            let full = Date().timeIntervalSince(lastFullKeys) >= Self.fullKeyInterval
            let changed = full ? threads : threads.filter { lastKeys[$0.id] != $0 }
            batch += changed.map { device.prepare(threads: [$0]) }
            if let ringFrame {
                if ringFirst { batch.insert(ringFrame, at: 0) } else { batch.append(ringFrame) }
            }

            let voiceAtPaint = voiceIsActive
            batchAborted = false
            let timeoutsBefore = device.ackStats.timedOut
            let started = ContinuousClock.now
            defer {
                paintTimings.append(ContinuousClock.now - started)
                paintRPCs += batch.count
            }
            try await device.write(batch: batch, whileCurrent: { @MainActor [weak self] in
                guard let self else { return false }
                guard self.voiceIsActive == voiceAtPaint else {
                    self.repaintWanted = true
                    // Part of the batch never went out; the caches must not say it did.
                    self.lastRing = nil
                    self.batchAborted = true
                    return false
                }
                return true
            })
            if batchAborted {
                lastKeys = [:]
            } else if device.ackStats.timedOut > timeoutsBefore {
                // A timed-out acknowledgement resumes as success, but nothing says that
                // message landed. Send this paint's keys and ring again rather than
                // trusting them until the next full write. Over-counts if a lap's write
                // timed out meanwhile, which costs one extra paint.
                lastRing = nil
                for thread in changed { lastKeys[thread.id] = nil }
                // Once at once; a pad that keeps not answering is retried by the
                // resident loop, not in a tight loop of 600ms waits.
                if !retriedTimeout { repaintWanted = true }
                retriedTimeout = true
            } else {
                retriedTimeout = false
                for thread in changed { lastKeys[thread.id] = thread }
                if full { lastFullKeys = Date() }
            }
            painted = (written, skipped)
        } catch {
            // Never throw out of the loop: a failed repaint is a missed light, but a
            // dead loop is a board that stays wrong until someone restarts the app.
            // Logged, though — a silent swallow here is what made this undiagnosable.
            //
            // kIOReturnNotPermitted on an already-open handle is the Secure Keyboard
            // Entry signature — the periodic poll's disambiguation only covers the
            // *open* path, so a mid-session engage surfaces here first and used to be
            // logged as an Input Monitoring denial the settings pane would contradict.
            var failure = error.localizedDescription
            if case CodexError.accessDenied = error {
                let secure = PermissionProbe.secureInput()
                if secure.active {
                    failure += " — Secure Keyboard Entry is active (\(secure.holderDescription)), not an Input Monitoring problem"
                }
            }
            lastPaintLog = Log.changed("paint", last: lastPaintLog, to: "FAILED — \(failure)")
            // Recorded before the write, so after a failure it names a ring the pad may
            // never have received — and would suppress resending it for 30s.
            lastRing = nil
            lastKeys = [:]
            // Another writer holding the lock says nothing about this handle. Try again
            // rather than dropping a working connection and waiting out two resident ticks.
            // Only `busy`: it waited its timeout first, so retrying cannot spin.
            if case HIDWriteLock.LockError.busy = error {
                repaintWanted = true
                return
            }
            /*
             A failed write means this handle is dead, whatever the survey says.

             Plugging the pad into USB while it is on Bluetooth removes one HID device
             and adds another. The survey counts the *new* one, so `present` stays true
             and never *changes* — which is the only thing that triggered a reopen. The
             app went on writing to the old handle indefinitely: every report refused,
             the pad dark and unresponsive, and the header still saying "connected"
             because `deviceIsOpen` was never falsified.

             So the write is the authority on whether the handle works, not the count of
             devices that look like a pad. Dropping it here also corrects the header,
             which reads `deviceIsOpen` — one flag, so the status cannot claim a
             connection the writes are not getting.
             */
            invalidateHandle()
            return
        }
        // The key count, not just the session count: a board that goes dark while this
        // says "6 keys" is the device dropping them, and one that says "0 keys" is us.
        lastPaintLog = Log.changed(
            "paint",
            last: lastPaintLog,
            to: "ok — \(painted.written) keys written"
                + (painted.skipped > 0 ? ", \(painted.skipped) uncalibrated" : "")
                + " (\(registry.entries.count) sessions)"
        )
    }

    // MARK: - commands

    func sync() { Task { await paint() } }

    /// Any press wakes a dark pad, and still does its job.
    private func noteActivity() {
        let now = Date()
        // Firmware sleep need not disconnect HID. The first input after a gap
        // repairs its ring without restarting the animation on every press.
        let resync = isDark || now.timeIntervalSince(lastPadActivity) >= 10
        lastPadActivity = now
        lastActivity = now
        if resync {
            lastRing = nil
            lastKeys = [:]
            Task { await paint() }
        }
    }

    private func apply(_ status: PadStatus) {
        guard deviceIsOpen else { return }
        model.apply(padStatus: status)
        lastStatusLog = Log.changed(
            "pad", last: lastStatusLog,
            to: "firmware \(status.firmware), layer \(status.layer.map(String.init) ?? "?"), "
                + "battery \(status.battery.map { "\($0)%" } ?? "?")\(status.isCharging == true ? " charging" : "")"
        )
    }

    /// Battery, charging, firmware and layer, at most once a minute.
    private func askStatus() async {
        guard deviceIsOpen, Date().timeIntervalSince(statusAskedAt) >= 60 else { return }
        statusAskedAt = Date()
        let request = CodexProtocol.requestJSON(
            methodName: PadStatus.method, params: "{}", id: CodexProtocol.nextRequestID()
        )
        try? await device.write(batch: [CodexProtocol.frame(request)])
    }

    /**
     Play a ring animation.

     One at a time — overlapping shows fight over a single light. The board keeps
     painting underneath: the ring and the six keys are separate RPCs, so status is
     never suspended for a show, only the ring is borrowed.
     */
    func play(show: Show, sessionID: String? = nil) {
        guard runningShow == nil else {
            Log.write("show \(show.name): ignored, \(runningShow ?? "another") is playing")
            return
        }
        guard deviceIsOpen else { return }

        runningShow = show.name
        showSessionID = sessionID
        model.runningShow = show.name
        lastRing = nil
        ringBusyUntil = Date().addingTimeInterval(show.duration.seconds + 0.8)
        Log.write("show \(show.name): starting (\(Int(show.duration.seconds * 1000))ms)")

        let previousShow = showTask
        showTask = Task { [weak self] in
            // Let any cancelled write finish before a replacement takes the ring.
            await previousShow?.value
            guard let self else { return }
            /*
             On the clock, not one write per step.

             A ring write is three reports, ~750ms over Bluetooth, and the fade's steps are
             70ms apart: written in turn, a 5s lap took 15s. A step whose window passed
             while an earlier write was landing is skipped — never the last, which is where
             the show means to leave the ring.
             */
            let started = ContinuousClock.now
            var elapsed = Duration.zero
            for (index, step) in show.steps.enumerated() {
                guard !Task.isCancelled else { return }
                // A fade to dark only suits a ring that stays dark. Before a lit one it
                // dips to black and relights — a flicker — so hand the ring straight back.
                // Checked before the clock skip, so a late step cannot dodge it.
                if step.fadesToDark, !self.ringRestsDark {
                    Log.write("show \(show.name): ring stays lit, no fade")
                    break
                }
                elapsed += .milliseconds(step.milliseconds)
                if ContinuousClock.now - started >= elapsed, index < show.steps.count - 1 { continue }
                // Asserted once, then left alone for the step's duration.
                try? await self.device.send(
                    lighting: CodexProtocol.LightingConfig(keys: .off, ambient: step.side)
                )
                // A cancelled send may already have been waiting for the HID lock.
                // Repair it after it lands, without clearing a replacement show.
                guard !Task.isCancelled else {
                    self.lastRing = nil
                    await self.paint()
                    return
                }
                try? await Task.sleep(until: started + elapsed, clock: .continuous)
            }
            guard !Task.isCancelled else { return }
            // Paint the current state when the show hands the ring back.
            self.lastRing = nil
            self.runningShow = nil
            self.showSessionID = nil
            self.showTask = nil
            self.model.runningShow = nil
            self.ringBusyUntil = .distantPast
            Log.write("show \(show.name): done")
            await self.paint()
        }
    }

    /// Jump from a click in the popover, as opposed to a key press.
    func jumpFromUI(_ slot: Int) { jump(to: slot) }

    func stopShow() {
        if let runningShow { Log.write("show \(runningShow): stopped") }
        showTask?.cancel()
        runningShow = nil
        showSessionID = nil
        model.runningShow = nil
        ringBusyUntil = .distantPast
        lastRing = nil
        Task { await paint() }
    }

    /// Put every session where T3's sidebar has it. Returns whether anything moved, on the
    /// board or in the list.
    @discardableResult
    private func followSidebar() -> Bool {
        let before = t3Sidebar.map(\.threadID)
        let now = Date()
        let merged = T3Code.SidebarSnapshot(merging: t3Connections.map(\.sidebar))
        t3Sidebar = t3Moves.reduce(merged) { $0.applying($1.move, at: now) }.rows()
        let boardMoved = registry.arrange(by: t3Sidebar.map(\.sessionID))
        return boardMoved || before != t3Sidebar.map(\.threadID)
    }

    /**
     Move a session directly above or below another, by hand.

     A T3 thread moves in T3 itself, so the menu bar, the pad and T3's sidebar stay one
     order. Shown at once, and put back if T3 refuses. Anything else moves only here.
     */
    func place(sessionID: String, beside target: String, below: Bool) {
        let side = below ? "below" : "above"
        let what = "moved \(sessionID.prefix(8)) \(side) \(target.prefix(8))"
        guard let threadID = T3Code.threadID(fromSession: sessionID),
              t3Sidebar.contains(where: { $0.threadID == threadID })
        else {
            guard registry.place(sessionID: sessionID, beside: target, below: below) else { return }
            Log.write(what)
            publish()
            Task { await paint() }
            return
        }
        let moves = T3Code.threadID(fromSession: target).map {
            T3Code.sidebarMoves(moving: threadID, beside: $0, below: below, in: t3Sidebar, now: Date())
        } ?? []
        guard !moves.isEmpty else {
            Log.write("\(what): refused, T3 has no place there")
            return
        }
        let moved = Set(moves.map(\.threadID))
        t3Moves.removeAll { moved.contains($0.move.threadID) }
        t3Moves += moves.map { ($0, Date().addingTimeInterval(30)) }
        followSidebar()
        publish()
        Task { await paint() }
        Task {
            // One after another, each to the server its thread is on: a group can have
            // members on several. Stops at the first refused.
            for move in moves {
                let result = await t3Connection(forSession: T3Code.sessionPrefix + move.threadID)?
                    .client.reorder(move) ?? .failed("its machine was removed")
                guard case let .failed(detail) = result else { continue }
                Log.write("\(what): T3 refused it (\(detail)) — put back")
                // Only these: it may have been dragged again since.
                t3Moves.removeAll { moves.contains($0.move) }
                followSidebar()
                publish()
                await paint()
                return
            }
            Log.write("\(what), in T3 too")
        }
    }

    /**
     Take a session off its key, by hand — or, while the pad is away, out of the menu bar.

     The session keeps running and stays listed off the board, where it can be put back.
     It is not put back by itself until it next asks for attention — you took it off for
     a reason. The freed key goes to whoever is waiting for one. A session whose process
     died is dropped from the list by `prune` as before.
     */
    func takeOff(sessionID: String) {
        if !registry.isKnown(sessionID) { enlistListed(sessionID) }
        guard registry.bench(sessionID: sessionID) != nil || registry.hold(sessionID: sessionID)
        else { return }
        Log.write("took \(sessionID.prefix(8)) off the board — stays off until put back")
        rebalanceBoard()
        publish()
        Task { await paint() }
    }

    /// Show a session from the off-board list with the others again: on a free key if
    /// there is one, and without one while the pad is away. Nobody loses a key for it.
    func putBack(sessionID: String) {
        if !registry.isKnown(sessionID) { enlistListed(sessionID) }
        guard registry.putBack(sessionID: sessionID) else { return }
        Log.write("put \(sessionID.prefix(8)) back by hand")
        rebalanceBoard()
        publish()
        Task { await paint() }
    }

    /**
     Put a session from the off-board list on a key, by hand, and pin it there.

     One only ever seen listed — a T3 thread, a desktop or Cursor chat — is made known
     first, and a T3 thread starts being tracked, so its key follows it from here on.
     */
    func assign(sessionID: String, toSlot slot: Int) {
        if !registry.isKnown(sessionID) { enlistListed(sessionID) }
        guard let placed = registry.assign(sessionID: sessionID, toSlot: slot) else {
            Log.write("put \(sessionID.prefix(8)) on slot \(slot): refused")
            return
        }
        let replaced = placed.displaced
            .map { ", replacing \($0.sessionID.prefix(8)), which stays off until put back" } ?? ""
        Log.write("put \(sessionID.prefix(8)) on slot \(placed.entry.slot) by hand\(replaced)")
        publish()
        Task { await paint() }
    }

    private func enlistListed(_ sessionID: String) {
        if let connection = t3Connection(forSession: sessionID),
           let listing = connection.listed.first(where: { $0.sessionID == sessionID }) {
            // Not in the last snapshot: nothing would ever update or release its key.
            guard let phase = connection.state.track(sessionID: sessionID) else { return }
            registry.enlist(
                sessionID: sessionID,
                cwd: listing.cwd,
                entrypoint: T3Code.entrypoint,
                state: EventMapper.state(for: phase.eventName) ?? .idle
            )
            // Named now rather than at the next poll, which only names tracked threads.
            if let title = listing.title { connection.titles[sessionID] = title }
            if let project = listing.project { connection.projects[sessionID] = project }
        } else if let chat = desktopRecent.first(where: { $0.sessionID == sessionID }) {
            registry.enlist(
                sessionID: sessionID,
                cwd: chat.cwd,
                transcriptPath: SessionTranscript.locate(sessionID: sessionID),
                entrypoint: "claude-desktop",
                claudeDesktopSession: chat.hostSessionID
            )
        } else if let chat = cursorRecent.first(where: { $0.sessionID == sessionID }) {
            registry.enlist(sessionID: sessionID, cwd: chat.cwd, entrypoint: Cursor.entrypoint)
            if let name = chat.name { cursorTitles[sessionID] = name }
        }
    }

    /// Hide a session from the off-board list until it starts a new turn or asks for you.
    func dismiss(sessionID: String) {
        if !registry.dismiss(sessionID: sessionID) { dismissedListed.insert(sessionID) }
        Log.write("dismissed \(sessionID.prefix(8)) from the off-board list — back on its next turn")
        publish()
    }

    /// Bring up a session from the off-board list, as its key would.
    func jump(toSession sessionID: String) {
        guard let view = model.offBoard.first(where: { $0.sessionID == sessionID }) else { return }
        let here = Focus.here()
        let outcome = Focus.raise(view)
        if case .raised = outcome, let here { backHistory.record(here) }
        Log.write("jump to \(sessionID.prefix(8)) (off the board) -> \(outcome)")
    }

    func forgetAllSessions() {
        registry.reset()
        // The pollers' baselines go too. Otherwise every thread T3 still tracks stays off
        // the board until its phase next changes — the stuck key the off-board list ended.
        for connection in t3Connections {
            connection.state = T3Code.State()
            connection.forget()
        }
        t3Moves = []
        followSidebar()
        cursor = Cursor.State()
        publish()
        Task { await paint() }
    }

    // MARK: - publishing

    private func publish() {
        t3Places = Dictionary(
            t3Sidebar.enumerated().map {
                ($0.element.sessionID, SidebarPlace(index: $0.offset, row: $0.element))
            },
            uniquingKeysWith: { first, _ in first }
        )
        let slots = registry.occupancy().map { slot, entry -> SlotView in
            guard let entry else { return SlotView(slot: slot) }
            return view(of: entry, slot: slot)
        }
        model.apply(slots: slots)
        model.apply(offBoard: offBoard())
        RegistryStore.save(registry)
    }

    /**
     Every active session without a key, most urgent first: those waiting for one, then
     those only seen listed. A listed session already known to the registry is shown once,
     as the registry has it.
     */
    private func offBoard() -> [SlotView] {
        let now = Date()
        let known = Set(registry.allEntries.map(\.sessionID))
        dismissedListed.subtract(known)
        let hidden = known.union(dismissedListed)
        // A desktop chat's `claude` session id can change under it; the app's own id cannot.
        let knownChats = Set(registry.allEntries.compactMap(\.claudeDesktopSession))
        var rows: [(view: SlotView, state: SessionState, at: Date)] = registry.listedWaiting(now: now)
            .map { (view(of: $0, slot: 0), $0.state, $0.updatedAt) }
        for thread in t3Connections.flatMap(\.listed) where !hidden.contains(thread.sessionID) {
            let state = EventMapper.state(for: thread.phase.eventName) ?? .idle
            let finished = thread.finishedAt ?? thread.updatedAt ?? .distantPast
            guard SessionRegistry.isWorthListing(state, since: finished, now: now) else { continue }
            rows.append((listed(
                sessionID: thread.sessionID, state: state, title: thread.title,
                project: thread.project, cwd: thread.cwd, at: finished,
                entrypoint: T3Code.entrypoint
            ), state, finished))
        }
        // No state on disk: active within `listedWindow` is what makes these worth listing.
        for chat in desktopRecent where !hidden.contains(chat.sessionID)
            && !knownChats.contains(chat.hostSessionID)
            && now.timeIntervalSince(chat.lastActivity) < Self.listedWindow {
            var view = listed(
                sessionID: chat.sessionID, state: .idle, title: chat.title,
                project: chat.cwd.map(Self.projectName), cwd: chat.cwd, at: chat.lastActivity,
                entrypoint: "claude-desktop"
            )
            view.claudeDesktopSession = chat.hostSessionID
            rows.append((view, .idle, chat.lastActivity))
        }
        for chat in cursorRecent where !hidden.contains(chat.sessionID)
            && now.timeIntervalSince(chat.updatedAt) < Self.listedWindow {
            rows.append((listed(
                sessionID: chat.sessionID, state: .idle, title: chat.name,
                project: chat.cwd.map(Self.projectName), cwd: chat.cwd, at: chat.updatedAt,
                entrypoint: Cursor.entrypoint
            ), .idle, chat.updatedAt))
        }
        return rows.sorted { a, b in
            let (x, y) = (SessionRegistry.Standing(a.state), SessionRegistry.Standing(b.state))
            if x != y { return x > y }
            if a.at != b.at { return a.at > b.at }
            return (a.view.sessionID ?? "") < (b.view.sessionID ?? "")
        }.map(\.view)
    }

    private func listed(
        sessionID: String, state: SessionState, title: String?, project: String?,
        cwd: String?, at: Date?, entrypoint: String
    ) -> SlotView {
        SlotView(
            slot: 0,
            state: state,
            title: title ?? cwd.map { URL(fileURLWithPath: $0).lastPathComponent },
            project: project,
            surface: entrypoint,
            since: at,
            sessionID: sessionID,
            origin: SessionOrigin.from(entrypoint: entrypoint, tty: nil, host: .unknown),
            entrypoint: entrypoint,
            isNamed: title != nil,
            cwd: cwd,
            emitting: Viewing.appearance(state, isFocused: false, from: model.appearances),
            sidebar: t3Places[sessionID],
            machine: t3Connection(forSession: sessionID)?.server?.name
        )
    }

    private func view(of entry: SessionRegistry.Entry, slot: Int) -> SlotView {
        // What you asked for, falling back to the folder. Two sessions in one repo
        // are otherwise identical rows.
        // The tab title first: Claude Code keeps it describing what the session
        // is *now*, where the first message describes what it was when it started.
        let name = self.name(of: entry)
        // Not `focused`: that is the property holding what is in front of you, and
        // shadowing it here reads as though the two are the same thing.
        let viewing = isFocused(entry, name: name)
        let shown = Viewing.display(entry.state, isFocused: viewing)
        return SlotView(
            slot: slot,
            state: shown,
            // What you asked for, falling back to the folder. Two sessions in one
            // repo are otherwise identical rows.
            title: name ?? entry.cwd.map { URL(fileURLWithPath: $0).lastPathComponent },
            project: t3Connection(forSession: entry.sessionID)?.projects[entry.sessionID]
                ?? entry.cwd.map(Self.projectName),
            surface: entry.tty.map { $0.replacingOccurrences(of: "/dev/", with: "") }
                ?? entry.entrypoint,
            since: entry.updatedAt,
            sessionID: entry.sessionID,
            pendingTool: entry.pendingTool,
            origin: SessionOrigin.from(
                entrypoint: entry.entrypoint, tty: entry.tty, host: entry.host
            ),
            pid: entry.pid,
            cmuxSurface: entry.pid.flatMap { cmuxSurfaces[$0] },
            entrypoint: entry.entrypoint,
            claudeDesktopSession: entry.claudeDesktopSession,
            isNamed: name != nil,
            cwd: entry.cwd,
            // The same resolution the pad gets, from the same configured colors, so
            // the dot and the swatch cannot drift from the key.
            emitting: Viewing.appearance(shown, isFocused: viewing, from: model.appearances),
            isFocused: viewing,
            isPinned: entry.pinned,
            isHeld: entry.held,
            sidebar: t3Places[entry.sessionID],
            machine: t3Connection(forSession: entry.sessionID)?.server?.name
        )
    }

    private static func projectName(_ path: String) -> String {
        ProjectName.of(path: path, home: FileManager.default.homeDirectoryForCurrentUser.path) {
            FileManager.default.fileExists(atPath: $0 + "/.git")
        }
    }
}
