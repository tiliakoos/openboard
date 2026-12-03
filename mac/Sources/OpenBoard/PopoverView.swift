import OpenBoardKit
import SwiftUI

/**
 The menu bar popover.

 Section order is an order of urgency: anything blocked on you, then the six sessions,
 then the sessions without a key, then the commands. 376pt wide; a long chat title
 truncates rather than widening it, and only the off-board list scrolls.

 The action keys are not drawn here. What a key does is in Settings, on the picture of
 the pad, and repeating it in a menu opened a hundred times a day was space spent on
 something looked up twice a year.

 ## Without the pad

 The sessions are not the board: they come from hooks and the process table, jumping to
 one is AppleScript or the cmux socket, and none of that needs the pad. So when the pad
 is away or asleep this is a plain list of sessions — no key numbers, no free keys, and
 nothing said about hardware, because being away is the pad's ordinary state and not a
 fault. Only a real fault (`DeviceStatus.isFault`) gets a banner.
 */
struct PopoverView: View {
    @EnvironmentObject private var board: BoardModel
    @EnvironmentObject private var battery: BatteryMonitor
    @EnvironmentObject private var setup: SetupState
    @Environment(\.boardCommands) private var commands

    private let width: CGFloat = 376

    var body: some View {
        VStack(spacing: 0) {
            header
            if isCollapsed { collapsedBanner }

            // Setup first, then the hardware. An install missing hooks has a working
            // pad and six keys that will never change — showing that board is showing
            // something that looks live and is not, which is worse than showing
            // nothing. The device states below are for a set-up install whose pad has
            // gone away.
            //
            // Every section brings its own divider, so an empty one leaves no doubled
            // rule behind: with no pad and no sessions the header sits straight on the
            // commands.
            if !setup.hasSettled {
                divider
                CheckingView()
            } else if !setup.isReady, !setup.isSkipped {
                divider
                SetupNeededView(
                    progress: setup.progress,
                    sessions: board.slots.filter(\.isLive).count,
                    startSetup: {
                        commands.dismissMenu()
                        commands.openSetup()
                    },
                    skipSetup: { setup.skip() }
                )
            } else {
                // Deliberately *not* a ScrollView. Inside a MenuBarExtra window it is
                // proposed no height and collapses to nothing — which is exactly how the
                // session list came to be invisible while the commands below it rendered
                // fine. The content is at most six rows plus a capped list, so it has a
                // known height and never needs to scroll.
                if board.device.isFault {
                    divider
                    DeviceDownBanner(
                        status: board.device,
                        name: board.deviceName,
                        retry: { commands.sync() },
                        startSetup: {
                            commands.dismissMenu()
                            commands.openSetup()
                        }
                    )
                }
                if !rows.isEmpty {
                    divider
                    if !board.blocked.isEmpty { blockedRow }
                    sessions
                }
                if !board.offBoard.isEmpty {
                    divider
                    offBoardSessions
                }
            }

            divider
            commandRows
        }
        .frame(width: width)
        // Cheap, and this is the only moment anyone is looking. A popover that opened
        // with a stale answer would keep offering setup after it was finished.
        .onAppear { setup.refresh() }
    }

    private var divider: some View { Divider().opacity(0.6) }

    /// Whether the pad is there to press. Decides between a board of keys and a list
    /// of sessions, everywhere below.
    private var padLive: Bool { board.device.isUsable }

    // MARK: header

    /// One line: how many sessions, and how many are waiting on you. The pad is drawn
    /// at the right while it is live and simply absent otherwise — see `PadBadge`.
    private var header: some View {
        HStack(spacing: 10) {
            summary
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)

            Spacer(minLength: 0)

            if board.device.isUsable {
                PadBadge(
                    percent: board.padStatus?.battery ?? (board.isWired ? nil : battery.percent),
                    isCharging: board.padStatus?.isCharging ?? board.isWired
                )
            }
        }
        // As tall as the badge either way, so the header does not shift when the pad
        // wakes or sleeps with the popover open.
        .frame(minHeight: 18)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        // Read when the popover opens, which is the only moment anyone is looking at
        // it. The background poll is deliberately slow.
        .onAppear { battery.refresh() }
    }

    private var summary: Text {
        // `isOccupied` means "holds a session record", which stays true after the
        // session ends — so this counted five with three of them closed. It is the
        // running ones.
        let live = board.slots.filter(\.isLive).count
        let blocked = board.blocked.count
        guard live > 0 else { return Text("No sessions") }
        let count = Text("\(live) session\(live == 1 ? "" : "s")")
        guard blocked > 0 else { return count }
        return Text("\(count) \(Text("· \(blocked) blocked").fontWeight(.regular).foregroundStyle(.secondary))")
    }

    // MARK: icon collapse

    private var isCollapsed: Bool { board.preferences.iconCollapse.isActive(at: Date()) }

    /// Closes the panel first, so the change is seen on the icon it is about. Closing is
    /// a click on the status item, which has to land before the item changes width.
    private func setCollapse(_ collapse: IconCollapse, customMinutes: Int?) {
        commands.dismissMenu()
        board.setIconCollapse(collapse, customMinutes: customMinutes)
    }

    /// Says the icon was folded by hand, and until when — the icon alone looks like a
    /// quiet board, and a collapse forgotten about would be read as one.
    private var collapsedBanner: some View {
        HStack(spacing: 8) {
            Image(nsImage: StatusItemImage.collapsedMark(padLive: padLive))
            Text(IconCollapseRows.describe(board.preferences.iconCollapse, now: Date()))
                .font(.system(size: 12))
                .lineLimit(1)
            Spacer(minLength: 0)
            Button("Expand") { setCollapse(.expanded, customMinutes: nil) }
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.5))
    }

    // MARK: blocked

    /**
     The one thing worth doing the moment the popover opens.

     `blocked` is filtered from `slots`, which `occupancy()` builds in slot order — so
     `first` is the lowest-numbered blocked key, and with several waiting this goes to
     the one whose key is furthest left rather than to whichever asked most recently.
     Pressing again gets the next one, because answering the first drops it off the list.

     The row has drawn a ⏎ since it existed and nothing was bound to it: an affordance
     that names a key it does not honour is worse than no affordance, because it is a
     promise you only find out about by trying.
     */
    private var blockedRow: some View {
        Button {
            if let first = board.blocked.first { commands.jump(first.slot) }
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(Color(RGB(0xFF6A00)))
                    .frame(width: 9, height: 9)
                    .shadow(color: Color(RGB(0xFF6A00)), radius: 5)
                blockedLabel
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text("⏎").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .glassAccent(Color(RGB(0xFF6A00)))
        }
        .buttonStyle(.plain)
        // Return, while the popover has focus. Safe to make the default action because
        // the row only exists when something is blocked — there is no state where this
        // binds Return to nothing, and none where it competes with another default.
        .keyboardShortcut(.defaultAction)
        .padding(.horizontal, 10)
        .padding(.top, 10)
    }

    /// With two or more blocked, the pad's approve key refuses to guess between
    /// them — so the row says which, rather than implying a single target.
    ///
    /// Without the pad there are no slot numbers to name, so one waiting session is
    /// called by its title. The title is what truncates; what it is waiting on is the
    /// part worth reading and never does.
    @ViewBuilder
    private var blockedLabel: some View {
        let blocked = board.blocked
        if blocked.count == 1, let only = blocked.first {
            let tool = only.pendingTool.map { " on \($0)" } ?? ""
            if padLive {
                Text("Slot \(only.slot) is waiting\(tool)")
            } else {
                HStack(spacing: 4) {
                    Text("“\(only.title ?? "Untitled chat")”")
                        .truncationMode(.tail)
                    Text("is waiting\(tool)")
                        .fixedSize()
                }
            }
        } else if padLive {
            Text("Slots \(blocked.map { String($0.slot) }.joined(separator: " and ")) are waiting"
                + " — press one of those keys")
        } else {
            Text("\(blocked.count) sessions are waiting")
        }
    }

    /// The agent keys a session can be on — every one not bound to an action.
    private var agentKeys: [SlotView] { board.slots.filter { board.actions[$0.key] == nil } }

    /// What the list shows. With the pad, every agent key, free ones included: a free
    /// key is a real thing on the desk. Without it there are no keys, only sessions —
    /// the running ones, which is what the header counts and the icon folds on.
    private var rows: [SlotView] { padLive ? agentKeys : agentKeys.filter(\.isLive) }

    private var sessions: some View {
        let rows = rows
        return VStack(alignment: .leading, spacing: 0) {
            SectionLabel(padLive ? "Agent keys" : "Sessions")
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, slot in
                SessionRow(
                    slot: slot,
                    capID: board.caps[slot.key],
                    padLive: padLive,
                    jump: { commands.jump(slot.slot) },
                    release: { commands.release(slot.slot) },
                    moveUp: step(from: slot, to: index > 0 ? rows[index - 1] : nil, by: -1),
                    moveDown: step(from: slot, to: index < rows.count - 1 ? rows[index + 1] : nil, by: 1)
                )
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    /**
     Moving a session one place, or nil when there is nowhere to go.

     With the pad it is one key, into a free one if that is what is there. Without it
     the free keys are not listed, so a move has to land on the neighbouring *row*:
     stepping into a hidden free key would look like nothing happened.
     */
    private func step(from slot: SlotView, to neighbour: SlotView?, by direction: Int) -> (() -> Void)? {
        if padLive {
            let inRange = direction < 0 ? slot.slot > 1 : slot.slot < BoardLayout.slotCount
            return inRange ? { commands.move(slot.slot, direction) } : nil
        }
        return neighbour.map { neighbour in { commands.move(slot.slot, neighbour.slot - slot.slot) } }
    }

    // MARK: off the board

    /**
     Every active session without a key, across every harness: running, asking for you,
     or finished in the last half hour (`SessionRegistry.isWorthListing`), plus any taken
     off by hand (`SessionRegistry.listedWaiting`) — those waiting for a key, and those only
     seen listed. Put one on a key from here, and whatever held
     the key comes off; or dismiss it until its next turn.

     The one ScrollView in this window, and given an explicit height for exactly the reason
     the rest of it has none: proposed no height inside a MenuBarExtra window, it collapses
     to nothing. Four rows show; more scroll.
     */
    private var offBoardSessions: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel("\(padLive ? "Not on a key" : "More") · \(board.offBoard.count)")
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(board.offBoard, id: \.sessionID) { session in
                        OffBoardRow(
                            session: session,
                            keys: agentKeys,
                            padLive: padLive,
                            jump: { session.sessionID.map(commands.jumpToSession) },
                            assign: { slot in session.sessionID.map { commands.assign($0, slot) } },
                            dismiss: { session.sessionID.map(commands.dismiss) }
                        )
                    }
                }
            }
            .frame(height: CGFloat(min(board.offBoard.count, 4)) * OffBoardRow.height)
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    // MARK: commands

    private var commandRows: some View {
        VStack(spacing: 1) {
            IconCollapseRows(
                collapse: board.preferences.iconCollapse,
                customMinutes: board.preferences.iconCollapseCustomMinutes,
                set: setCollapse
            )
            MenuRow("Find running sessions") { commands.reconnect() }
            // Close first, then open. The panel's dismissal is a click on the status
            // item, and doing it *after* activating our own window would land the click
            // while focus is already moving — which is how this reads as ignored.
            MenuRow("Settings") {
                commands.dismissMenu()
                commands.openSettings()
            }
            MenuRow("Quit OpenBoard", shortcut: "⌘Q") { NSApplication.shared.terminate(nil) }
        }
        .padding(.horizontal, 8)
        .padding(.top, 7)
        .padding(.bottom, 9)
    }
}

// MARK: - pieces

struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 11, weight: .semibold))
            .kerning(0.4)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 8)
            .padding(.bottom, 6)
    }
}

/**
 One key's row.

 Two lines: what you asked this session for, and where it is running. The name matters
 because six rows of the same repo name is not a board — it tells you which *project*
 is busy, never which *chat*.

 The remove control replaces the state badge on hover rather than appearing beside it.
 Adding a control on hover shifts everything left of it, so the row you are pointing at
 moves out from under the cursor at the moment you decide to click.
 */
struct SessionRow: View {
    let slot: SlotView
    let capID: String?
    /// Whether this row is a key on the desk or just a session in a list.
    let padLive: Bool
    var jump: () -> Void = {}
    var release: () -> Void = {}
    /// Nil when there is nowhere to move to, which hides the control.
    var moveUp: (() -> Void)?
    var moveDown: (() -> Void)?
    @State private var hovering = false

    private var showsControls: Bool { slot.isOccupied && hovering }

    var body: some View {
        // The hover controls are *siblings* of the row button, not children. Nested
        // buttons on macOS can deliver the click to both, which here would free the key
        // and jump to the session at the same time.
        ZStack(alignment: .trailing) {
            Button(action: jump) { rowContent }
                .buttonStyle(HoverRowStyle())
                .help(slot.path ?? "")
                // Not `.disabled`: a disabled button stops reporting hover, and the
                // controls' visibility depends on it.
                .allowsHitTesting(slot.isOccupied)

            if showsControls {
                // Hover sits on the row *position* — `SlotView.id` is the slot — so after
                // a move the pointer is over whatever now occupies this row. Moving two
                // keys is two hovers, not two clicks in place; with six keys that is fine.
                HStack(spacing: 0) {
                    if let moveUp {
                        control("chevron.up", action: moveUp, help: padLive
                            ? "Move this session up one key. Whatever is on that key swaps places."
                            : "Move this session up. It swaps places with the one above.")
                    }
                    if let moveDown {
                        control("chevron.down", action: moveDown, help: padLive
                            ? "Move this session down one key. Whatever is on that key swaps places."
                            : "Move this session down. It swaps places with the one below.")
                    }
                    control("xmark.circle.fill", action: {
                        // The next session slides up into this row, under the pointer: hide
                        // the controls so a second click cannot take that one off too.
                        hovering = false
                        release()
                    }, help: "Take this session \(padLive ? "off the board" : "out of the menu bar"). "
                        + "It keeps running and stays listed below, "
                        + "and comes back when you put it back or it asks for you.")
                }
                .padding(.trailing, 3)
            }
        }
        .onHover { hovering = $0 }
    }

    private func control(_ symbol: String, action: @escaping () -> Void, help: String) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 7)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var rowContent: some View {
        HStack(spacing: 9) {
            Circle()
                .fill(slot.swatch)
                .frame(width: 9, height: 9)
                .shadow(color: slot.swatch.opacity(slot.isOccupied ? 0.9 : 0), radius: 4)

            // The keycap and the key number say where to reach. Without the pad there
            // is nowhere to reach, and they would be a label for something not there.
            if padLive {
                if let capID, let icon = KeycapCatalog.icon(forCap: capID) {
                    KeycapIconView(icon: icon)
                        .frame(width: 13, height: 13)
                        .foregroundStyle(.secondary)
                }

                Text("\(slot.slot)")
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .frame(width: 9, alignment: .leading)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(slot.title ?? (slot.isOccupied ? "Untitled chat" : "Free"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(slot.isOccupied ? .primary : .tertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if slot.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.tertiary)
                            .help(padLive
                                ? "Put on the board by hand — nothing automatic will take its key. "
                                    + "Like every key, it moves up when an earlier one frees."
                                : "Put here by hand — nothing automatic will take its place.")
                    }
                }

                if slot.isOccupied {
                    HStack(spacing: 5) {
                        if let origin = slot.origin { OriginBadge(origin: origin) }
                        if let detail = slot.detail {
                            detail
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }
            }

            Spacer(minLength: 6)

            // Hidden rather than removed while the hover controls are showing, so the
            // row does not reflow under the pointer at the moment of clicking.
            if let state = slot.state {
                StateBadge(state: state).opacity(showsControls ? 0 : 1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .contentShape(.rect)
    }
}

/**
 A session without a key.

 The same two lines as a key's row, without the key number. On hover the state badge gives
 way to a menu of the keys to put it on, each naming what it would replace — the same
 "replace rather than reflow" rule as the key rows.
 */
struct OffBoardRow: View {
    let session: SlotView
    let keys: [SlotView]
    /// Whether the places it can be put are keys, or just the six the menu bar shows.
    let padLive: Bool
    var jump: () -> Void = {}
    var assign: (Int) -> Void = { _ in }
    var dismiss: () -> Void = {}
    @State private var hovering = false

    /// Fixed, because the list's ScrollView is sized from it — see `offBoardSessions`.
    static let height: CGFloat = 44

    var body: some View {
        ZStack(alignment: .trailing) {
            Button(action: jump) { rowContent }
                .buttonStyle(HoverRowStyle())
                .help(session.path ?? "")

            // Hidden rather than removed: opening the menu moves the pointer off the row,
            // and removing its button then would pull the menu out from under the click.
            HStack(spacing: 0) {
                Menu {
                    if let free = keys.first(where: { !$0.isOccupied }) {
                        Button(padLive ? "Key \(free.slot) (free)" : "Show in the menu bar") {
                            assign(free.slot)
                        }
                    }
                    ForEach(keys.filter(\.isOccupied)) { key in
                        let name = key.title ?? "Untitled chat"
                        Button(padLive ? "Key \(key.slot) · replace \(name)" : "Replace \(name)") {
                            assign(key.slot)
                        }
                    }
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .padding(.horizontal, 5)
                .help(padLive
                    ? "Put this session on a key. Whatever is on that key comes off the board."
                    : "Show this session in the menu bar. Whatever it replaces moves down here.")

                Button {
                    // The next row slides up under the pointer, as on the key rows.
                    hovering = false
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 7)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help("Dismiss from this list until it starts a new turn or asks for you.")
            }
            .padding(.trailing, 3)
            .opacity(hovering ? 1 : 0)
            .allowsHitTesting(hovering)
        }
        .frame(height: Self.height)
        .onHover { hovering = $0 }
    }

    private var rowContent: some View {
        HStack(spacing: 9) {
            Circle()
                .fill(session.swatch)
                .frame(width: 9, height: 9)

            VStack(alignment: .leading, spacing: 2) {
                Text(session.title ?? "Untitled chat")
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(spacing: 5) {
                    if let origin = session.origin { OriginBadge(origin: origin) }
                    if let detail = session.detail {
                        detail
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    if session.isHeld {
                        Text("taken off")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .help("Taken off by hand. Stays off until you put it back or it asks for you.")
                    }
                }
            }

            Spacer(minLength: 6)

            if let state = session.state {
                StateBadge(state: state).opacity(hovering ? 0 : 1)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: Self.height)
        .contentShape(.rect)
    }
}

/// Where a session is running, as a scannable pill rather than a word in a sentence.
///
/// It is the one attribute you cannot infer from the name, and it predicts what
/// pressing the key will do: a Terminal session is raised exactly, by tty, while
/// anything else is approximate.
struct OriginBadge: View {
    let origin: SessionOrigin

    var body: some View {
        Text(origin.rawValue)
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(.quaternary.opacity(0.55), in: .rect(cornerRadius: 4))
    }
}

struct StateBadge: View {
    let state: SessionState

    var body: some View {
        Text(state.label)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(tint.opacity(0.18), in: .capsule)
    }

    /// The badge borrows the hardware color so screen and pad agree, but `idle`
    /// stays neutral — most keys sit there most of the time, and a colored badge on
    /// all six would drown the one that matters.
    private var tint: Color {
        switch state {
        case .idle, .ended: .secondary
        default: Color(state.defaultAppearance.color)
        }
    }
}

struct MenuRow: View {
    let title: String
    var shortcut: String?
    let action: () -> Void

    init(_ title: String, shortcut: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.shortcut = shortcut
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title).font(.system(size: 13))
                Spacer(minLength: 0)
                if let shortcut {
                    Text(shortcut).font(.system(size: 13)).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(.rect)
        }
        .buttonStyle(HoverRowStyle(tint: SystemColors.hover))
    }
}

/**
 Collapse the menu bar icon for a while, or until expanded; or expand it again.

 Unfolds in place, because a MenuBarExtra window has no submenus. A custom length is
 hours and minutes in 5-minute steps, and the last one used is offered next time.
 */
struct IconCollapseRows: View {
    let collapse: IconCollapse
    let customMinutes: Int
    let set: (IconCollapse, Int?) -> Void

    @State private var isOpen = false
    @State private var isCustom = false
    @State private var hours = 0
    @State private var minutes = 0

    private var total: Int { hours * 60 + minutes }

    var body: some View {
        if collapse.isActive(at: Date()) {
            MenuRow("Expand menu bar icon") { set(.expanded, nil) }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    isOpen.toggle()
                    if !isOpen { isCustom = false }
                } label: {
                    HStack {
                        Text("Collapse menu bar icon").font(.system(size: 13))
                        Spacer(minLength: 0)
                        Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .contentShape(.rect)
                }
                .buttonStyle(HoverRowStyle(tint: SystemColors.hover))

                if isOpen { lengths }
                if isOpen, isCustom { custom }
            }
        }
    }

    private var lengths: some View {
        HStack(spacing: 6) {
            Button("1 hour") { set(.until(Date().addingTimeInterval(3600)), nil) }
            Button("3 hours") { set(.until(Date().addingTimeInterval(3 * 3600)), nil) }
            if isCustom {
                Button("Custom…") { isCustom = false }.buttonStyle(.borderedProminent)
            } else {
                Button("Custom…") {
                    let clamped = IconCollapse.clampMinutes(customMinutes)
                    hours = clamped / 60
                    minutes = clamped % 60
                    isCustom = true
                }
            }
            Button("Until I expand") { set(.untilExpanded, nil) }
        }
        .controlSize(.small)
        .padding(.horizontal, 8)
        .padding(.top, 2)
        .padding(.bottom, 6)
    }

    private var custom: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 14) {
                Stepper("\(hours) h", value: $hours, in: 0...23)
                Stepper("\(minutes) m", value: $minutes, in: 0...55, step: IconCollapse.stepMinutes)
            }
            .font(.system(size: 12).monospacedDigit())
            let length = TimeInterval(total * 60)
            Button("Collapse until \(Self.time(Date().addingTimeInterval(length), now: Date()))") {
                set(.until(Date().addingTimeInterval(length)), total)
            }
            .buttonStyle(.borderedProminent)
            .disabled(total < IconCollapse.stepMinutes)
        }
        .controlSize(.small)
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
    }

    /// "Icon collapsed until 5:40 pm", or with no time when it waits to be expanded.
    static func describe(_ collapse: IconCollapse, now: Date) -> String {
        guard let deadline = collapse.deadline else { return "Icon collapsed" }
        return "Icon collapsed until \(time(deadline, now: now))"
    }

    /// A custom length can run past midnight, so a time that is not today says so.
    static func time(_ date: Date, now: Date) -> String {
        let clock = date.formatted(date: .omitted, time: .shortened)
        return Calendar.current.isDate(date, inSameDayAs: now) ? clock : "tomorrow \(clock)"
    }
}

/// Something is wrong with the pad that a person has to fix — not merely away or
/// asleep, which gets no banner at all. Above the sessions rather than a wall in front
/// of them: the lights are down, the sessions are not.
struct DeviceDownBanner: View {
    let status: DeviceStatus
    var name: String = "Codex Micro"
    var retry: () -> Void = {}
    var startSetup: () -> Void = {}

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 14))
                .foregroundStyle(Color(RGB(0xFF9DB2)))
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                Text(status.headline(name))
                    .font(.system(size: 12, weight: .semibold))
                // The part that varies, and the only part that says what to do about
                // it — so it must never be the part that gets cut. fixedSize makes it
                // claim the height it needs and wrap; maxWidth alone truncated
                // "check that it is on Layer 1" to an ellipsis.
                Text(status.message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            // A permission is not fixed by asking again. Retrying puts the same
            // question to macOS and gets the same answer, so for that case the button
            // has to lead somewhere the answer can change.
            Button(status.needsSetup ? "Set up" : "Retry") {
                if status.needsSetup { startSetup() } else { retry() }
            }
            .glassButton()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }
}

// MARK: - button styles

struct GhostButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5, weight: .medium))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(.white.opacity(configuration.isPressed ? 0.2 : 0.1), in: .rect(cornerRadius: 6))
    }
}

// PrimaryButtonStyle drew its own filled capsule in the accent color. `.glassProminent`
// is the system's version of the same idea and picks up the material, the press state
// and the accent without reimplementing any of it.

struct HoverRowStyle: ButtonStyle {
    /// Follows the system highlight rather than a fixed grey. See `SystemColors`.
    var tint: Color = SystemColors.hover
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(hovering ? tint : .clear, in: .rect(cornerRadius: 7))
            .onHover { hovering = $0 }
    }
}

/**
 The board is not shown yet, and why.

 Distinct from `DisconnectedView`, which is about the hardware. This one is about the
 install: the pad may be sitting there connected and perfectly happy, and the six keys
 would still never change, because nothing is reporting. A board that looks live and is
 not is worse than no board — it is the difference between "my pad is broken" and "I
 have not finished".

 It names the remaining steps rather than saying "setup incomplete". The count is what
 turns an unknown obligation into a short errand.
 */
struct SetupNeededView: View {
    let progress: SetupProgress
    /// How many sessions are already running. Said out loud because the alternative
    /// reads as "nothing is working" — the app has found them, it simply cannot show a
    /// board worth trusting yet, and those are very different problems.
    var sessions: Int = 0
    var startSetup: () -> Void = {}
    var skipSetup: () -> Void = {}

    var body: some View {
        VStack(spacing: 9) {
            ZStack {
                Circle().fill(Color(RGB(0x0C47E9)).opacity(0.18))
                Image(systemName: "checklist")
                    .font(.system(size: 17))
                    .foregroundStyle(Color(RGB(0x6C93FF)))
            }
            .frame(width: 38, height: 38)

            Text("\(progress.requiredDone) of \(progress.requiredTotal) set up")
                .font(.system(size: 13.5, weight: .semibold))

            if sessions > 0 {
                Text("\(sessions) session\(sessions == 1 ? "" : "s") found — "
                     + "the keys stay dark until this is finished.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 296)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(remaining)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 296)
                .fixedSize(horizontal: false, vertical: true)

            Button("Continue setup") { startSetup() }
                .glassButton(prominent: true)
                .padding(.top, 3)

            // The way out of the wall. Skipping is not finishing — the checklist
            // stays honest — but the sessions the app already found belong to the
            // user, not to the checklist.
            Button("Show sessions anyway") { skipSetup() }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.top, 16)
        .padding(.bottom, 18)
    }

    private var remaining: String {
        let missing = SetupProgress.Step.allCases
            .filter { $0.isRequired && !progress.isDone($0) }
        guard !missing.isEmpty else { return "Almost there." }
        return "Still needed: " + missing.map(label).joined(separator: ", ") + "."
    }

    private func label(_ step: SetupProgress.Step) -> String {
        switch step {
        case .inputMonitoring: "Input Monitoring"
        case .accessibility: "Accessibility"
        case .automation: "Automation"
        case .calibration: "key order"
        case .hooks: "Claude Code hooks"
        case .openAtLogin: "Open at login"
        }
    }
}


/**
 Reading the machine, for the moment that takes.

 Deliberately quiet: no spinner racing, no "Loading…" in bold. This is on screen for a
 fraction of a second in the ordinary case, and anything attention-seeking would be more
 disruptive than the flash it replaces. It exists so the window has a *neutral* thing to
 say while the answer is unknown, instead of guessing "not set up" and being wrong.
 */
struct CheckingView: View {
    var body: some View {
        VStack(spacing: 9) {
            ProgressView()
                .controlSize(.small)
            Text("Checking permissions…")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 14)
        .padding(.top, 22)
        .padding(.bottom, 24)
    }
}
