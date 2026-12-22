import OpenBoardKit
import SwiftUI

/**
 The menu bar popover.

 Section order is an order of urgency: anything blocked on you, then the sessions,
 then the sessions without a key, then the commands. 376pt wide; a long chat title
 truncates rather than widening it. The off-board list scrolls, and so do the sessions
 past `scrollsPast`.

 The action keys are not drawn here. What a key does is in Settings, on the picture of
 the pad, and repeating it in a menu opened a hundred times a day was space spent on
 something looked up twice a year.

 ## Without the pad

 The sessions are not the board: they come from hooks and the process table, jumping to
 one is AppleScript or the cmux socket, and none of that needs the pad. So when the pad
 is away or asleep this is a plain list of every session, however many — no key numbers,
 no free keys, and nothing said about hardware, because being away is the pad's ordinary
 state and not a fault. Only a real fault (`DeviceStatus.isFault`) gets a banner.
 */
struct PopoverView: View {
    @EnvironmentObject private var board: BoardModel
    @EnvironmentObject private var battery: BatteryMonitor
    @EnvironmentObject private var setup: SetupState
    @Environment(\.boardCommands) private var commands

    private let width: CGFloat = 376

    /// Rows the session list shows at once. Only the padless list can be longer.
    private static let scrollsPast = 10

    /// The session being dragged, and how far. A gesture state, so a drag that is
    /// cancelled rather than ended cannot leave a row hanging.
    @GestureState private var drag: SessionDrag?
    private struct SessionDrag: Equatable {
        let id: String
        let offset: CGFloat
    }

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
                // fine. Both lists that can grow are capped and scroll inside themselves,
                // so the content has a known height.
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
                if !board.notShown.isEmpty {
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
        let live = board.shown.filter(\.isLive).count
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
    private func setCollapse(_ collapse: IconCollapse) {
        commands.dismissMenu()
        board.setIconCollapse(collapse)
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
            Button("Expand") { setCollapse(.expanded) }
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.5))
    }

    // MARK: blocked

    /**
     The one thing worth doing the moment the popover opens.

     `blocked` is in the order the rows are — so with several waiting this goes to the
     topmost, the key furthest left, rather than to whichever asked most recently.
     Pressing again gets the next one, because answering the first drops it off the list.

     The row has drawn a ⏎ since it existed and nothing was bound to it: an affordance
     that names a key it does not honour is worse than no affordance, because it is a
     promise you only find out about by trying.
     */
    private var blockedRow: some View {
        Button {
            if let first = board.blocked.first { jump(to: first) }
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
    /// every running one, which is what the header counts and the icon draws.
    private var rows: [SlotView] { padLive ? agentKeys : board.shown }

    private var sessions: some View {
        let rows = rows
        return VStack(alignment: .leading, spacing: 0) {
            SectionLabel(padLive ? "Agent keys" : "Sessions")
            if rows.count > Self.scrollsPast {
                // The half row is what says there is more.
                ScrollView { sessionRows(rows) }
                    .frame(height: (CGFloat(Self.scrollsPast) + 0.5) * SessionRow.height)
            } else {
                sessionRows(rows)
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    /**
     The rows, draggable into another order.

     The dragged row follows the pointer and the others step aside by a row's height, all
     by offset: the order itself changes once, on the drop. On that drop the offsets go
     and the rows move by the same amount in one update, so neither may animate, or every
     row would jump and slide back.
     */
    private func sessionRows(_ rows: [SlotView]) -> some View {
        let dragRows = rows.map(\.dragRow)
        let from = drag.flatMap { drag in rows.firstIndex { $0.id == drag.id } }
        let to = from.map { dropTarget(of: $0, offset: drag?.offset ?? 0, in: dragRows) }
        return VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, slot in
                let isDragged = index == from
                let steps = from.flatMap { from in
                    to.map { RowDrag.shift(of: index, from: from, to: $0) }
                } ?? 0
                SessionRow(
                    slot: slot,
                    capID: board.caps[slot.key],
                    padLive: padLive,
                    isDragged: isDragged,
                    jump: { jump(to: slot) },
                    takeOff: { slot.sessionID.map(commands.takeOff) }
                )
                .offset(y: isDragged ? drag?.offset ?? 0 : CGFloat(steps) * SessionRow.height)
                .animation(from == nil || isDragged ? nil : .snappy(duration: 0.18), value: steps)
                .zIndex(isDragged ? 1 : 0)
                // Ahead of the row's own button, so letting go does not also open the chat.
                .highPriorityGesture(
                    DragGesture(minimumDistance: 4, coordinateSpace: .global)
                        .updating($drag) { value, drag, _ in
                            drag = SessionDrag(id: slot.id, offset: value.translation.height)
                        }
                        .onEnded { value in
                            drop(index, offset: value.translation.height, in: rows)
                        },
                    including: slot.isDraggable ? .all : .subviews
                )
            }
        }
    }

    private func dropTarget(of index: Int, offset: CGFloat, in rows: [RowDrag.Row]) -> Int {
        RowDrag.target(from: index, offset: offset, rowHeight: SessionRow.height, rows: rows)
    }

    private func drop(_ index: Int, offset: CGFloat, in rows: [SlotView]) {
        let target = dropTarget(of: index, offset: offset, in: rows.map(\.dragRow))
        guard target != index, let moved = rows[index].sessionID, let beside = rows[target].sessionID
        else { return }
        commands.place(moved, beside, target > index)
    }

    /// A session with a key is raised as its key would raise it; one without, by its id.
    private func jump(to session: SlotView) {
        if session.slot > 0 {
            commands.jump(session.slot)
        } else if let id = session.sessionID {
            commands.jumpToSession(id)
        }
    }

    // MARK: off the board

    /**
     Every active session without a key, across every harness: running, asking for you,
     or finished in the last half hour (`SessionRegistry.isWorthListing`), plus any taken
     off by hand (`SessionRegistry.listedWaiting`) — those waiting for a key, and those only
     seen listed. Put one on a key from here, in place of another if none is free; or
     dismiss it until its next turn. Without the pad most of these are in the list above,
     which leaves the ones taken off by hand.

     A ScrollView given an explicit height, like the one above, for exactly the reason
     the rest of it has none: proposed no height inside a MenuBarExtra window, it collapses
     to nothing. Four rows show; more scroll.
     */
    private var offBoardSessions: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel("\(padLive ? "Not on a key" : "More") · \(board.notShown.count)")
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(board.notShown) { session in
                        OffBoardRow(
                            session: session,
                            // Something has to come off only when there is a pad and it is full.
                            replaceable: padLive && !agentKeys.contains { !$0.isOccupied }
                                ? agentKeys : [],
                            padLive: padLive,
                            jump: { session.sessionID.map(commands.jumpToSession) },
                            putBack: { session.sessionID.map(commands.putBack) },
                            replace: { slot in session.sessionID.map { commands.assign($0, slot) } },
                            dismiss: { session.sessionID.map(commands.dismiss) }
                        )
                    }
                }
            }
            .frame(height: CGFloat(min(board.notShown.count, 4)) * OffBoardRow.height)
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
    /// Under the pointer, lifted off the list.
    var isDragged = false
    var jump: () -> Void = {}
    var takeOff: () -> Void = {}
    @State private var hovering = false

    /// Fixed for a session's row, because a drag counts in rows.
    static let height: CGFloat = 44
    private static let handleWidth: CGFloat = 14

    private var showsControls: Bool { slot.isOccupied && (hovering || isDragged) }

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
                HStack(spacing: 0) {
                    // Says the row can be dragged. The whole row is the handle.
                    if slot.isDraggable, !isDragged {
                        Image(systemName: "line.3.horizontal")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 5)
                            .help(slot.sidebar == nil
                                ? "Drag to reorder."
                                : "Drag to reorder. The thread moves in T3 Code too.")
                            .accessibilityHidden(true)
                    }
                    control("xmark.circle.fill", action: {
                        // The next session slides up into this row, under the pointer: hide
                        // the controls so a second click cannot take that one off too.
                        hovering = false
                        takeOff()
                    }, help: "Take this session \(padLive ? "off the board" : "out of the menu bar"). "
                        + "It keeps running and stays listed below, "
                        + "and comes back when you put it back or it asks for you.")
                }
                .padding(.trailing, 3)
            }
        }
        .frame(height: slot.isOccupied ? Self.height : nil)
        .overlay(alignment: .leading) {
            // Says which row is being moved, in the room `rowContent` makes for it.
            if isDragged {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(SystemColors.accent)
                    .frame(width: Self.handleWidth + 8)
                    .accessibilityHidden(true)
            }
        }
        .background {
            if isDragged {
                RoundedRectangle(cornerRadius: 7)
                    .fill(.regularMaterial)
                    .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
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
                    if slot.sidebar?.row.isPinned == true {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.tertiary)
                            .help("Pinned in T3 Code.")
                    }
                    if slot.isPinned, padLive {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.tertiary)
                            .help("Put on the board by hand — nothing automatic will take its key.")
                    }
                }

                if slot.isOccupied {
                    HStack(spacing: 5) {
                        if let origin = slot.origin { OriginBadge(origin: origin) }
                        RowDetail(session: slot)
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
        .padding(.leading, isDragged ? Self.handleWidth : 0)
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .contentShape(.rect)
    }
}

/**
 A session without a key.

 The same two lines as a key's row, without the key number. On hover the state badge gives
 way to a button that puts it back — with every key taken, a menu of what it could
 replace. The same "replace rather than reflow" rule as the key rows.
 */
struct OffBoardRow: View {
    let session: SlotView
    /// The keys it could take, when none is free. Empty when it can simply be put back.
    let replaceable: [SlotView]
    let padLive: Bool
    var jump: () -> Void = {}
    var putBack: () -> Void = {}
    var replace: (Int) -> Void = { _ in }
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
                if replaceable.isEmpty {
                    Button {
                        hovering = false
                        putBack()
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 7)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help(padLive
                        ? "Put this session on the free key."
                        : "Show this session in the menu bar.")
                } else {
                    Menu {
                        ForEach(replaceable) { key in
                            Button("Replace \(key.title ?? "Untitled chat")") { replace(key.slot) }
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
                    .help("Put this session on a key. The one you pick comes off the board.")
                }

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
                    RowDetail(session: session)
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

/// The rest of a row's second line, its age counting on while the menu is open.
struct RowDetail: View {
    let session: SlotView

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            if let detail = session.detail(at: context.date) {
                detail
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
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
    @EnvironmentObject private var board: BoardModel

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
        default: Color((board.appearances[state] ?? state.defaultAppearance).color)
        }
    }
}

struct MenuRow: View {
    let title: String
    var shortcut: String?
    var indent: CGFloat = 0
    let action: () -> Void

    init(_ title: String, shortcut: String? = nil, indent: CGFloat = 0, action: @escaping () -> Void) {
        self.title = title
        self.shortcut = shortcut
        self.indent = indent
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
            .padding(.leading, indent)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(.rect)
        }
        .buttonStyle(HoverRowStyle.menu)
    }
}

/**
 Collapse the menu bar icon for an hour or until expanded; or expand it again.

 Unfolds in place as indented rows, because a MenuBarExtra window has no submenus. Rows,
 not system buttons: the panel is never the key window, so system buttons draw in their
 faded inactive style and all but vanish on the glass.
 */
struct IconCollapseRows: View {
    let collapse: IconCollapse
    let set: (IconCollapse) -> Void

    @State private var isOpen = false

    var body: some View {
        if collapse.isActive(at: Date()) {
            MenuRow("Expand menu bar icon") { set(.expanded) }
        } else {
            VStack(alignment: .leading, spacing: 1) {
                Button { isOpen.toggle() } label: {
                    HStack {
                        Text("Collapse menu bar icon").font(.system(size: 13))
                        Spacer(minLength: 0)
                        Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .contentShape(.rect)
                }
                .buttonStyle(HoverRowStyle.menu)

                if isOpen {
                    MenuRow("For 1 hour", indent: 16) { set(.until(Date().addingTimeInterval(3600))) }
                    MenuRow("Until I expand", indent: 16) { set(.untilExpanded) }
                }
            }
        }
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
    /// A solid tint, with the label turned white on it.
    var filled = false
    @State private var hovering = false

    /// Command rows, hovered the way a native menu does: solid accent, white text. A
    /// faint tint vanished on the glass once the highlight colour was a light one.
    static var menu: HoverRowStyle { HoverRowStyle(tint: SystemColors.accent, filled: true) }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(filled && hovering ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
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
