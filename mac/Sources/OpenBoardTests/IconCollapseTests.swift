import Foundation
import OpenBoardKit

func runIconCollapseTests() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let later = now.addingTimeInterval(3 * 3600)

    test("a snooze is collapsed until its deadline, then expanded by itself") {
        let snooze = IconCollapse.until(later)
        expect(snooze.isActive(at: now))
        expect(!snooze.isActive(at: later))
        expect(IconCollapse.untilExpanded.isActive(at: .distantFuture))
        expect(!IconCollapse.expanded.isActive(at: now))
    }

    test("the icon folds over running sessions, and shows orange through a collapse") {
        let collapsed = IconCollapse.until(later)
        expectEqual(StatusIcon.resolve(hasLive: true, hasAttention: false, collapse: .expanded, now: now), .row)
        expectEqual(StatusIcon.resolve(hasLive: true, hasAttention: false, collapse: collapsed, now: now), .collapsed)
        expectEqual(
            StatusIcon.resolve(hasLive: true, hasAttention: true, collapse: collapsed, now: now),
            .collapsedAttention
        )
        expectEqual(StatusIcon.resolve(hasLive: true, hasAttention: true, collapse: collapsed, now: later), .row)
    }

    test("with nothing running the icon is the ordinary folded mark, collapsed or not") {
        for collapse in [IconCollapse.expanded, .untilExpanded, .until(later)] {
            expectEqual(StatusIcon.resolve(hasLive: false, hasAttention: false, collapse: collapse, now: now), .folded)
        }
    }

    test("a collapse survives the config file, and expanded writes nothing") {
        for collapse in [IconCollapse.untilExpanded, .until(later)] {
            var prefs = Preferences.default
            prefs.iconCollapse = collapse
            expectEqual(Preferences.merging(prefs.json).iconCollapse, collapse)
        }
        expect(Preferences.default.json["iconCollapse"] == nil)
        expectEqual(Preferences.merging([:]).iconCollapse, .expanded)
        expectEqual(Preferences.merging(["iconCollapse": true]).iconCollapse, .expanded)
        expectEqual(Preferences.merging(["iconCollapse": "nonsense"]).iconCollapse, .expanded)
    }
}
