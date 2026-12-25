import Combine
import Foundation
import OpenBoardKit
import SwiftUI

/**
 What the UI reads.

 One observable object shared by the status item, the popover and the settings
 window, so the three can never disagree about the state of the board. Everything
 here is display state derived from the registry — the registry itself is owned by
 the session store and rebuilt from hooks.

 Deliberately holds no device handle: the UI must keep rendering, and keep saying
 *why*, when the pad is unreachable.
 */
@MainActor
final class BoardModel: ObservableObject {
    @Published private(set) var slots: [SlotView] = SlotView.emptyBoard
    /// Active sessions without a key, most urgent first: those waiting for one, then those
    /// only seen listed. `slot` is 0 throughout.
    @Published private(set) var offBoard: [SlotView] = []
    @Published private(set) var device: DeviceStatus = .unknown
    /// Attached by cable; that alone does not mean the battery is charging.
    @Published private(set) var isWired = false
    /// The attached pad's hardware serial, or nil when nothing is attached. The key a
    /// custom name is filed under — see `Preferences.deviceNames`.
    @Published private(set) var deviceSerial: String?
    /// The pad's own report. Battery here works on USB too, unlike `BatteryMonitor`.
    @Published private(set) var padStatus: PadStatus?
    /// Whether T3 Code's server is being read. Its harness has no hooks to audit, so this
    /// is what "connected" means for it.
    @Published private(set) var t3Status: T3Code.Status = .noToken
    /// The same for the other machines added in Settings.
    @Published private(set) var t3Servers: [T3ServerView] = []

    /// Any one machine is enough: T3 can run on another and not here.
    var isT3Connected: Bool { t3Status.isConnected || t3Servers.contains { $0.status.isConnected } }

    /**
     What to call the pad on screen.

     The name you gave this one, or the plain product name. Never the pairing suffix
     macOS appends — "Codex Micro #3" describes this Mac's pairing history, not the
     object, and reads as a version number.
     */
    var deviceName: String {
        if let deviceSerial, let named = preferences.deviceNames[deviceSerial],
           !named.trimmingCharacters(in: .whitespaces).isEmpty {
            return named
        }
        return "Codex Micro"
    }
    @Published var appearances: [SessionState: Appearance] = [:]
    @Published var actions: [String: KeyAction] = [:]
    @Published var caps: [String: String] = [:]
    /// Per-key snippet text. `snippet` is the fallback for a key with none set.
    @Published var snippets: [String: String] = [:]
    @Published var snippet: String = "/start-ticket"
    /// Never nil: an un-recorded pad runs on the assumed layout rather than staying
    /// dark. See `Calibration` for the evidence behind that default.
    @Published var calibration: Calibration = Calibration.loadDefault()

    /// Which hooks may repaint. Absent means enabled — muting is opt-in.
    @Published var events: [String: Bool] = [:]
    /// Which surfaces the board listens to, by host raw value. Absent means listening,
    /// the same rule as `events` — see `Preferences.surfaces`.
    @Published var surfaces: [String: Bool] = [:]
    /// Notification subtype → state. `idle_prompt` is deliberately absent.
    @Published var notifications: [String: SessionState] = [:]
    /// The show currently owning the ring, if any.
    @Published var runningShow: String?

    /**
     What the menu bar shows, in order.

     With the pad, its six keys. Without it there are no keys to run out of, so every
     session is here: those on the board and those waiting for a key, in T3's order.
     */
    var shown: [SlotView] {
        guard !device.isUsable else { return slots }
        let all = slots.filter(\.isLive) + offBoard.filter(\.isShownWithoutPad)
        return all.enumerated().sorted { a, b in
            let (x, y) = (a.element.sidebar?.index ?? .max, b.element.sidebar?.index ?? .max)
            return x != y ? x < y : a.offset < b.offset
        }.map(\.element)
    }

    /// What the menu bar lists below those.
    var notShown: [SlotView] {
        device.isUsable ? offBoard : offBoard.filter { !$0.isShownWithoutPad }
    }

    /// One per mark on the menu bar icon: never fewer than six, so a quiet board does not
    /// shrink, and more only without the pad.
    var marks: [SlotView] {
        let shown = shown
        let free = max(0, BoardLayout.slotCount - shown.count)
        return shown + Array(repeating: SlotView(slot: 0), count: free)
    }

    /// Sessions blocked on a human, in the order shown. Drives the popover's orange row.
    var blocked: [SlotView] { shown.filter { $0.state?.isAttention == true } }

    /// Whether a person has actually confirmed the key order, as opposed to the board
    /// running on the layout every pad so far has reported.
    var isCalibrationConfirmed: Bool { !calibration.isAssumed }

    /// The whole configuration, so callers that need a value the model does not
    /// surface (decay timings, ambient mode) can reach it in one place.
    @Published private(set) var preferences: Preferences = .default

    init() {
        apply(PreferencesStore.shared.load())
        scheduleCollapseExpiry()
    }

    // MARK: menu bar icon collapse

    /// The pending end of a snooze. On the wall clock, so a deadline that passes while
    /// the Mac sleeps fires on wake rather than hours late.
    private var collapseExpiry: DispatchWorkItem?

    /// Fold the menu bar icon, or open it again. Saved at once, so a relaunch keeps it.
    func setIconCollapse(_ collapse: IconCollapse) {
        updatePreferences { $0.iconCollapse = collapse }
        persist()
        scheduleCollapseExpiry()
        switch collapse {
        case .expanded: Log.write("menu bar: icon expanded")
        case .untilExpanded: Log.write("menu bar: icon collapsed until expanded")
        case .until(let deadline): Log.write("menu bar: icon collapsed until \(deadline)")
        }
    }

    private func scheduleCollapseExpiry() {
        collapseExpiry?.cancel()
        collapseExpiry = nil
        guard let deadline = preferences.iconCollapse.deadline else { return }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.preferences.iconCollapse.deadline == deadline else { return }
                self.setIconCollapse(.expanded)
            }
        }
        collapseExpiry = work
        DispatchQueue.main.asyncAfter(
            wallDeadline: .now() + max(0, deadline.timeIntervalSinceNow), execute: work
        )
    }

    /// Adopt a settings document. The single path by which stored preferences reach
    /// the UI, so there is one place to look when a setting does not take effect.
    func apply(_ settings: Preferences) {
        preferences = settings
        appearances = Dictionary(
            uniqueKeysWithValues: SessionState.allCases.map { ($0, settings.appearance(for: $0)) }
        )
        actions = settings.keyActions
        caps = settings.caps
        snippets = settings.snippets
        events = settings.events
        surfaces = settings.surfaces
        notifications = settings.notificationStates
    }

    /// Fold the current UI state back into a settings document.
    var settings: Preferences {
        var next = preferences
        for (state, appearance) in appearances { next.setAppearance(appearance, for: state) }
        // Every action key, including ones explicitly cleared — an unassigned key must
        // persist *as* unassigned or it reverts to its default on the next launch.
        var keys: [String: KeyAction?] = [:]
        for cell in BoardLayout.cells where cell.isAction || cell.isAgent { keys[cell.id] = actions[cell.id] }
        next.actionKeys = keys
        next.caps = caps
        next.snippets = snippets
        next.events = events
        next.surfaces = surfaces
        var mapped: [String: SessionState?] = [:]
        for kind in ["permission_prompt", "agent_needs_input", "elicitation_dialog", "idle_prompt"] {
            mapped[kind] = notifications[kind]
        }
        next.notifications = mapped
        return next
    }

    func persist() { PreferencesStore.shared.save(settings) }

    /// Edit a field the UI does not mirror into its own `@Published` state.
    ///
    /// `settings` rebuilds the document from the mirrored properties, so a direct write
    /// to `preferences` would be overwritten by the next fold-back. Everything not
    /// mirrored — encoder, ambient, timings — goes through here.
    func updatePreferences(_ change: (inout Preferences) -> Void) {
        var next = settings
        change(&next)
        apply(next)
    }

    func resetColors() {
        updatePreferences { $0.states = Preferences.default.states }
    }

    /// Replace the visible board. Called from the session store as hooks arrive.
    func apply(slots: [SlotView]) { self.slots = slots }

    func apply(offBoard: [SlotView]) {
        if self.offBoard != offBoard { self.offBoard = offBoard }
    }

    func apply(device: DeviceStatus) { self.device = device }

    func apply(t3Status: T3Code.Status) {
        if self.t3Status != t3Status { self.t3Status = t3Status }
    }

    func apply(t3Servers: [T3ServerView]) {
        if self.t3Servers != t3Servers { self.t3Servers = t3Servers }
    }

    func apply(isWired: Bool) { self.isWired = isWired }

    func apply(deviceSerial: String?) { self.deviceSerial = deviceSerial }

    func apply(padStatus: PadStatus?) { self.padStatus = padStatus }
}

/// Another machine T3 Code runs on, as Settings lists it. Without its token.
struct T3ServerView: Identifiable, Equatable {
    let id: String
    let name: String
    let address: String
    let status: T3Code.Status
}

/// Where T3 Code's sidebar lists a thread.
struct SidebarPlace: Equatable {
    /// From the top, across every section.
    let index: Int
    let row: T3Code.SidebarRow
}

/// One of the six keys, as the UI needs it — or, with `slot` 0, a session without one.
struct SlotView: Identifiable, Equatable {
    let slot: Int
    var state: SessionState?
    var title: String?
    var project: String?
    var surface: String?
    /// When it last reported. Its age is worked out as the row is drawn, or an open menu
    /// would go on showing the age it had at the last event.
    var since: Date?
    var sessionID: String?
    var pendingTool: String?
    /// Terminal, cmux, VS Code, or a CLI with no tty.
    var origin: SessionOrigin?
    /// The session's process, for the one host that is addressed by pid: cmux knows
    /// which surface a pid is running in, so this is what resolves a jump when the
    /// cached `cmuxSurface` is not there yet.
    var pid: Int?
    /// The cmux surface holding this session, with the workspace and window a focus
    /// request has to name. Nil for every other host, and for a cmux session claimed
    /// since the last read.
    var cmuxSurface: Cmux.Surface?
    /// The raw entry point, kept alongside `origin` because the two answer different
    /// questions. `origin` is `.vscode` for both an extension-hosted chat and a session
    /// in VS Code's integrated terminal; only the first has a panel that can be revealed
    /// by session id, and asking for one that does not exist *creates* it.
    var entrypoint: String?
    /// The Claude desktop app's id for this session (`local_…`), which its
    /// `claude://code/continue` link takes. Nil for every other surface, and for a
    /// desktop session whose hooks predate the helper forwarding it.
    var claudeDesktopSession: String?
    /// Whether `title` is the session's own name or a fallback to its folder.
    var isNamed: Bool = false
    /// The real working directory. `project` is only the repo's name, which is not a
    /// path anything can open.
    var cwd: String?

    /// The session, so a row keeps its identity as it moves between keys.
    var id: String { sessionID ?? "slot \(slot)" }

    var key: String { BoardLayout.key(forSlot: slot) ?? "AG\(slot - 1)" }
    /// Holds a session record — including one that has ended and not yet been pruned.
    var isOccupied: Bool { sessionID != nil }

    /// Actually running. What "N live" in the header means, and not the same thing:
    /// an ended session still holds its record until its process is reaped.
    var isLive: Bool { isOccupied && state != .ended }

    /// The color this key is emitting. An empty slot is not a color — it is the
    /// absence of one, and must look different from a slot deliberately turned off.
    /// What this key is emitting, including the focus pulse — so the dot in the menu
    /// bar and the swatch in the popover agree with the pad rather than describing a
    /// state the hardware is not showing.
    var appearance: Appearance? {
        // Resolved by the controller from the *configured* colors. Computing it here
        // from the shipped defaults was its own quiet lie: a customised idle showed the
        // user's white on the pad and the stock blue in the popover.
        if let emitting { return emitting }
        guard let state else { return nil }
        return Viewing.appearance(state, isFocused: isFocused)
    }

    /// What the pad was told to emit for this slot, colors and all.
    var emitting: Appearance?

    /// Whether this is the session in front of you. Set by the controller, which is the
    /// only thing that knows what the focus watcher last reported.
    var isFocused: Bool = false
    /// Put on this key by hand, so nothing automatic will take it.
    var isPinned: Bool = false
    /// Off the board: taken off by hand, and not put back by itself.
    var isHeld: Bool = false
    /// Nil for a session that is not a T3 thread.
    var sidebar: SidebarPlace?
    /// The other machine it runs on. Nil for this Mac.
    var machine: String?

    /// Off the board, but shown with the rest while the pad is away.
    var isShownWithoutPad: Bool {
        state.map { SessionRegistry.isShownWithoutPad($0, held: isHeld, pinned: isPinned) } ?? false
    }

    /// Where a drag can take this row. A session T3 does not list only has an order while
    /// it is on a key.
    var dragRow: RowDrag.Row {
        if let row = sidebar?.row {
            // A group is listed whole, and only its own threads move within it.
            return .init(lane: "\(row.section)", block: row.groupID, isMovable: row.isMovable)
        }
        return .init(lane: isOccupied && slot > 0 ? "other" : nil)
    }

    var isDraggable: Bool { dragRow.lane != nil && dragRow.isMovable }

    var swatch: Color {
        guard let appearance, appearance.effect != .off else { return Color.secondary.opacity(0.28) }
        return Color(appearance.color)
    }

    /// The second line, beside the origin badge: the project, brighter than the rest
    /// because it is what tells rows apart, then the machine if it is not this one, then
    /// `SessionDetail`.
    func detail(at now: Date) -> Text? {
        let line = SessionDetail.line(
            terminal: surface, age: since.map { SessionDetail.age(since: $0, now: now) },
            isNamed: isNamed
        )
        let rest = [machine, line].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        guard let project, !project.isEmpty else { return rest.isEmpty ? nil : Text(rest) }
        let name = Text(project).foregroundStyle(.secondary)
        return rest.isEmpty ? name : Text("\(name) · \(rest)")
    }

    /// The full path, for the row's tooltip, with the home directory shortened to `~`.
    var path: String? {
        if let machine { return cwd.map { "\(machine): \($0)" } }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return cwd.map { $0.hasPrefix(home) ? "~" + $0.dropFirst(home.count) : $0 }
    }

    static let emptyBoard: [SlotView] = (1...BoardLayout.slotCount).map { SlotView(slot: $0) }
}

/**
 Why the pad is or is not usable.

 Modelled as a closed set rather than a boolean because the remedies differ
 completely, and the popover's job when things are broken is to say which one applies.
 */
enum DeviceStatus: Equatable {
    case unknown
    case ready
    /// Paired but not connected — press a key to wake it.
    case bluetoothDisconnected
    /// Bluetooth itself is off, so nothing can connect.
    case bluetoothOff
    /// Visible and permitted, but another process holds it.
    case inUseElsewhere
    /// Secure Keyboard Entry is engaged, blocking keyboard-class HID system-wide.
    /// Transient and not this app's grant — the remedy is whatever engaged it, not
    /// System Settings, which is why it is not folded into `permissionDenied`.
    case secureInputBlocked(holder: String)
    /// Found, but macOS refused access. Per-app, and needs a restart after granting.
    case permissionDenied(missing: [String])
    /// No vendor interface at all.
    case notFound

    var isUsable: Bool { self == .ready }

    /// Whether something is wrong, as opposed to the pad simply not being here. Away
    /// and asleep are the pad's ordinary resting states — it sleeps dozens of times a
    /// day — and the app carries on as a session list without comment. These are the
    /// states that need a person, so they are the only ones the popover interrupts for.
    var isFault: Bool {
        switch self {
        case .inUseElsewhere, .secureInputBlocked, .permissionDenied: true
        case .unknown, .ready, .bluetoothDisconnected, .bluetoothOff, .notFound: false
        }
    }

    /// Whether this is something guided setup can fix, rather than something about the
    /// hardware. "Try again" is the wrong offer for a missing permission — retrying
    /// asks macOS the same question and gets the same answer, so the button has to send
    /// people somewhere that changes it.
    var needsSetup: Bool {
        if case .permissionDenied = self { return true }
        return false
    }

    /// - Parameter name: what the user calls this pad. Threaded in rather than read
    ///   here, because a status enum has no business knowing about preferences.
    func headline(_ name: String = "Codex Micro") -> String {
        switch self {
        case .unknown: "Looking for the pad"
        case .ready: "Connected to \(name)"
        case .bluetoothDisconnected: "Not connected over Bluetooth"
        case .bluetoothOff: "Bluetooth is off"
        case .inUseElsewhere: "Something else is holding the pad"
        case .secureInputBlocked: "Secure Keyboard Entry is blocking the pad"
        case .permissionDenied: "macOS denied access"
        case .notFound: "No \(name) found"
        }
    }

    var message: String {
        switch self {
        case .unknown:
            "Checking the HID interface."
        case .ready:
            "Six keys, live."
        case .bluetoothDisconnected:
            "The Codex Micro is paired but not connected. Press any key on the pad to wake it — "
                + "until then every color here is the last thing OpenBoard asked for, not what the pad is showing."
        case let .permissionDenied(missing):
            "OpenBoard needs \(missing.joined(separator: " and ")). "
                + "These are granted per app, and only take effect after the app is restarted."
        case .notFound:
            "Connect the pad over USB or Bluetooth. If it is plugged in, check that it is on Layer 1."
        case .bluetoothOff:
            "Bluetooth is switched off, so the pad cannot connect at all."
        case .inUseElsewhere:
            "The pad is here and OpenBoard is allowed to read it, but something else has it open. "
                + "An older copy of OpenBoard still running is the usual cause."
        case let .secureInputBlocked(holder):
            "\(holder) has engaged Secure Keyboard Entry, which blocks keyboard HID for every app. "
                + "Your Input Monitoring grant is fine — finish or quit whatever engaged it and the pad comes back."
        }
    }
}

extension BoardModel {
    /**
     A control over one setting. Writing it announces the change too, which is what saves
     it and puts it to use — see `CapInspector.commands`.
     */
    func setting<Value>(
        _ commands: BoardCommands,
        get: @escaping (Preferences) -> Value,
        set: @escaping (inout Preferences, Value) -> Void
    ) -> Binding<Value> {
        Binding(
            get: { get(self.preferences) },
            set: { value in
                self.updatePreferences { set(&$0, value) }
                commands.bindingsChanged()
            }
        )
    }

    func setting<Value>(
        _ path: WritableKeyPath<Preferences, Value>, _ commands: BoardCommands
    ) -> Binding<Value> {
        setting(commands, get: { $0[keyPath: path] }, set: { $0[keyPath: path] = $1 })
    }
}
