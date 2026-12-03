import Foundation

func workBarTests() {
    // Three chips of 100, 120 and 80 with 8 between them: 316 wide in all.
    let ideal: [CGFloat] = [100, 120, 80]
    let minimum: [CGFloat] = [60, 70, 80]

    test("every chip fits at its own width: no menu, nothing shrunk") {
        expectEqual(WorkBarFit.fit(ideal: ideal, minimum: minimum, available: 316, spacing: 8, overflow: 30),
                    WorkBarFit(shown: 3, width: nil))
        expectEqual(WorkBarFit.fit(ideal: ideal, minimum: minimum, available: 900, spacing: 8, overflow: 30),
                    WorkBarFit(shown: 3, width: nil))
    }

    test("no chips: nothing shown, nothing hidden") {
        let fit = WorkBarFit.fit(ideal: [], minimum: [], available: 100, spacing: 8, overflow: 30)
        expectEqual(fit, WorkBarFit(shown: 0, width: nil))
        expectEqual(fit.hidden(of: 0), 0)
    }

    test("the last chip alone doesn't fit: it shrinks rather than going into a menu of one") {
        // 100 + 8 + 120 + 8 = 236, leaving 64 for the third: below its minimum of 80, so it goes.
        expectEqual(WorkBarFit.fit(ideal: ideal, minimum: minimum, available: 300, spacing: 8, overflow: 30),
                    WorkBarFit(shown: 2, width: nil))
        // With a third chip that can shrink to 50, it stays at 64.
        expectEqual(WorkBarFit.fit(ideal: ideal, minimum: [60, 70, 50], available: 300, spacing: 8, overflow: 30),
                    WorkBarFit(shown: 3, width: 64))
    }

    test("chips that don't fit go into the menu, whose room is kept free") {
        // 260 wide: the menu takes 30 + 8, so 222 for chips: 100 + 8 + 120 = 228 is too much,
        // but the second can shrink to 114 (above its 70).
        let fit = WorkBarFit.fit(ideal: ideal, minimum: minimum, available: 260, spacing: 8, overflow: 30)
        expectEqual(fit, WorkBarFit(shown: 2, width: 114))
        expectEqual(fit.hidden(of: 3), 1)
        // 180 wide: 142 for chips. The first fits (100); 34 left is under the second's 70, so it goes too.
        let narrow = WorkBarFit.fit(ideal: ideal, minimum: minimum, available: 180, spacing: 8, overflow: 30)
        expectEqual(narrow, WorkBarFit(shown: 1, width: nil))
        expectEqual(narrow.hidden(of: 3), 2)
    }

    test("a chip is never drawn narrower than its minimum: too narrow, everything goes into the menu") {
        expectEqual(WorkBarFit.fit(ideal: ideal, minimum: minimum, available: 80, spacing: 8, overflow: 30),
                    WorkBarFit(shown: 0, width: nil))
        // The first chip, shrunk, when it's the only one left that fits.
        expectEqual(WorkBarFit.fit(ideal: ideal, minimum: minimum, available: 110, spacing: 8, overflow: 30),
                    WorkBarFit(shown: 1, width: 72))
    }

    test("a single chip shrinks to the whole width, down to its minimum") {
        expectEqual(WorkBarFit.fit(ideal: [200], minimum: [90], available: 150, spacing: 8, overflow: 30),
                    WorkBarFit(shown: 1, width: 150))
        expectEqual(WorkBarFit.fit(ideal: [200], minimum: [90], available: 60, spacing: 8, overflow: 30),
                    WorkBarFit(shown: 0, width: nil))
    }

    test("the row above the message box: Claude's turn, and what's running in the background") {
        func row(_ status: SessionStatus, sending: Bool = false, processes: Bool = false, tasks: Bool = false) -> InputRow {
            InputRow(status: status, sending: sending, processes: processes, tasks: tasks)
        }
        // Working: the turn, plus a session Deck runs' tasks in the background beside it.
        expectEqual(row(.busy), InputRow(status: .busy, sending: false, processes: false, tasks: false))
        let busy = row(.busy, tasks: true)
        expect(busy.turn && busy.tasks && !busy.processes && busy.active)
        // A message on its way counts as working.
        let sending = row(.idle, sending: true, processes: true)
        expect(sending.turn && !sending.processes && sending.active)
        // Idle with tasks in the background: only they show, without Stop or Background.
        let idle = row(.idle, tasks: true)
        expect(!idle.turn && idle.tasks && idle.active)
        // Waiting on you: the tasks still show.
        let waiting = row(.waiting, tasks: true)
        expect(!waiting.turn && waiting.tasks && waiting.active)
        // Nothing going on: hidden, the turn kept underneath so Stop doesn't pop in.
        let quiet = row(.idle)
        expect(quiet.turn && !quiet.tasks && !quiet.processes && !quiet.active)
        // A terminal session at its prompt with commands running: their pill, not the turn.
        let shell = row(.idle, processes: true)
        expect(shell.processes && !shell.turn && shell.active)
        expect(row(.background).processes)
        expect(!row(.busy, processes: true).processes) // only at its prompt
    }
}
