import Foundation

/// Which of a session's "Working on" chips (task, ticket, PR, checks) the bar has room for.
/// Chips are shown in order at their own width; when they don't all fit, the room for a "+N"
/// menu is kept free and the rest go into it. The last chip shown may be narrowed (its title
/// truncated) down to its minimum, never below: a chip squeezed further says nothing.
struct WorkBarFit: Equatable {
    /// How many chips, from the first, the bar shows.
    let shown: Int
    /// The width of the last chip shown, when it's narrower than it wants to be.
    let width: CGFloat?

    /// How many of `count` chips go into the menu.
    func hidden(of count: Int) -> Int { count - shown }

    static func fit(ideal: [CGFloat], minimum: [CGFloat], available: CGFloat, spacing: CGFloat, overflow: CGFloat) -> WorkBarFit {
        var used: CGFloat = 0
        for i in ideal.indices {
            let gap = i == 0 ? 0 : spacing
            // The last chip needs no menu after it; any other leaves room for one.
            let room = (i == ideal.count - 1 ? available : available - overflow - spacing) - used - gap
            if ideal[i] <= room {
                used += gap + ideal[i]
                continue
            }
            return minimum[i] <= room ? WorkBarFit(shown: i + 1, width: room) : WorkBarFit(shown: i, width: nil)
        }
        return WorkBarFit(shown: ideal.count, width: nil)
    }
}
