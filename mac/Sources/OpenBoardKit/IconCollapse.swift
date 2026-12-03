import Foundation

/**
 The menu bar icon folded by hand, for a while or until expanded again.

 Only the icon. The pad, the popover and the registry carry on exactly as before — this
 is for a menu bar that should stay quiet, not for sessions that should.

 Saved in `config.json`, so a snooze survives a relaunch. A deadline that passed while
 the app was not running reads as expanded (`isActive`), so nothing has to clean it up.
 */
public enum IconCollapse: Equatable, Sendable {
    case expanded
    case until(Date)
    case untilExpanded

    public func isActive(at now: Date) -> Bool {
        switch self {
        case .expanded: false
        case .until(let deadline): now < deadline
        case .untilExpanded: true
        }
    }

    public var deadline: Date? {
        if case .until(let deadline) = self { return deadline }
        return nil
    }

    /// On disk: a deadline as epoch seconds, or `"untilExpanded"`. Expanded is absent.
    public init(json: Any?) {
        if let seconds = json as? NSNumber, !(json is Bool) {
            self = .until(Date(timeIntervalSince1970: seconds.doubleValue))
        } else if json as? String == "untilExpanded" {
            self = .untilExpanded
        } else {
            self = .expanded
        }
    }

    public var json: Any? {
        switch self {
        case .expanded: nil
        case .until(let deadline): deadline.timeIntervalSince1970
        case .untilExpanded: "untilExpanded"
        }
    }

    /// Custom lengths, in minutes: 5-minute steps up to 23 h 55 m.
    public static let stepMinutes = 5
    public static let maxMinutes = 23 * 60 + 55
    public static let defaultCustomMinutes = 90

    /// A typed or stepped length brought onto the grid the picker offers.
    public static func clampMinutes(_ minutes: Int) -> Int {
        let stepped = (minutes + stepMinutes / 2) / stepMinutes * stepMinutes
        return min(max(stepped, stepMinutes), maxMinutes)
    }
}

/**
 What the status item draws. Decided here so the rule is testable without AppKit.

 Collapsing hides running sessions, not their absence: with nothing running the icon is
 the ordinary folded mark either way. One thing breaks through a collapse — a session
 waiting on you — and only as long as it waits.
 */
public enum StatusIcon: Equatable, Sendable {
    /// One mark per slot.
    case row
    /// Nothing running: the filled mark.
    case folded
    /// Folded by hand over running sessions: the hollow mark.
    case collapsed
    /// Folded by hand, and a session is waiting on you: the mark in that session's colour.
    case collapsedAttention

    public static func resolve(
        hasLive: Bool, hasAttention: Bool, collapse: IconCollapse, now: Date
    ) -> StatusIcon {
        guard hasLive else { return .folded }
        guard collapse.isActive(at: now) else { return .row }
        return hasAttention ? .collapsedAttention : .collapsed
    }
}
