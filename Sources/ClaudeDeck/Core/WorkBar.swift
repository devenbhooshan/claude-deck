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

/// The row just above the message box: Claude's turn (what it's doing, Stop, Background) while it
/// works, and what's running in the background, busy or idle, as the CLI shows it by its prompt.
struct InputRow: Equatable {
    /// What Claude is doing, with Stop and Background. Also drawn (faded out) when the row is empty,
    /// so Stop doesn't pop in when a turn starts.
    let turn: Bool
    /// A terminal session at its prompt with commands still running (found in the process list).
    let processes: Bool
    /// A session Deck runs with commands or agents in the background (from Claude Code's task events).
    let tasks: Bool
    /// The row is on screen; its space is always kept, so the conversation never jumps.
    let active: Bool

    init(status: SessionStatus, sending: Bool, processes: Bool, tasks: Bool) {
        let working = status == .busy || sending
        self.processes = !sending && (status == .background || (status == .idle && processes))
        self.tasks = tasks
        turn = !self.processes && (working || !tasks)
        active = working || self.processes || tasks
    }
}
