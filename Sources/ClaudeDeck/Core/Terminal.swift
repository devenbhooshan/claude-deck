import Foundation

// The terminal under each session: your login zsh in a PTY, which you (and, with your OK, Claude)
// run commands in. This file is everything about it that isn't the PTY or the view, so it can be
// tested: the shell hooks, reading commands and their output back out of the stream, spotting a
// prompt that's waiting for you (a password above all), and checking a command Claude asks to run.

/// Who ran a command in the terminal.
enum TerminalAuthor: String, Equatable {
    case you, claude
}

/// One command and what it printed, as the shell hooks mark them.
struct TerminalBlock: Equatable, Identifiable {
    let id: Int
    let command: String
    let by: TerminalAuthor
    var output = ""
    /// Set once it has finished.
    var exitCode: Int32?
    /// Something was typed at a hidden prompt (a password) while it ran.
    var hadSecret = false
    let startedAt: Date
    var endedAt: Date?

    var finished: Bool { endedAt != nil }
}

/// The zsh Deck starts: your own config first (.zshenv, .zprofile, .zshrc, .zlogin, from your
/// ZDOTDIR or home), then hooks that mark where each command starts and ends.
enum ShellIntegration {
    /// The private escape sequence the hooks print (OSC 6973). Never shown: the terminal ignores
    /// sequences it doesn't know, and Deck reads them out of the stream first.
    static let osc = "6973"
    /// The key sequence that runs the command Deck put in the command file (Claude's, once you've
    /// said yes): it sets aside anything you'd half-typed, runs it, and gives your text back.
    static let runKey = "\u{1B}[5973~"

    /// File name → contents for the folder zsh starts in (as its ZDOTDIR).
    static func files() -> [String: String] {
        func load(_ name: String) -> String {
            """
            __deck_dir=$ZDOTDIR
            ZDOTDIR=${__DECK_USER_ZDOTDIR:-$HOME}
            [[ -r "$ZDOTDIR/\(name)" ]] && source "$ZDOTDIR/\(name)"
            __DECK_USER_ZDOTDIR=$ZDOTDIR
            ZDOTDIR=$__deck_dir

            """
        }
        return [
            ".zshenv": load(".zshenv"),
            ".zprofile": load(".zprofile"),
            ".zlogin": load(".zlogin") + "ZDOTDIR=$__DECK_USER_ZDOTDIR\n",
            ".zshrc": load(".zshrc") + hooks,
        ]
    }

    static let hooks = #"""
    # Claude Deck: marks each command's start (who ran it, and what) and end (its exit code).
    __deck_osc() { printf '\e]6973;%s\a' "$1" }
    __deck_preexec() {
      local by=${__deck_by:-you}
      __deck_by=
      if [[ $by == claude ]]; then printf '\e[38;5;173m◆ Claude ran this\e[0m\n'; else printf '\e[2m◇ you\e[0m\n'; fi
      __deck_osc "C;$by;$(print -rn -- "$1" | base64 | tr -d '\n')"
    }
    __deck_precmd() { local s=$?; __deck_osc "D;$s"; __deck_osc "A" }
    autoload -Uz add-zsh-hook
    add-zsh-hook preexec __deck_preexec
    add-zsh-hook precmd __deck_precmd
    __deck_run() {
      [[ -r $__DECK_CMD_FILE ]] || return
      zle push-input
      BUFFER=$(<$__DECK_CMD_FILE)
      command rm -f -- $__DECK_CMD_FILE
      __deck_by=claude
      zle accept-line
    }
    zle -N __deck_run
    for __deck_map in emacs viins vicmd; do bindkey -M $__deck_map '\e[5973~' __deck_run; done
    unset __deck_map
    """#
}

/// Reads the shell's output stream: what each command printed, as plain text, and where each
/// starts and ends (from the hooks' marks).
struct TerminalLog {
    private(set) var blocks: [TerminalBlock] = []
    /// The shell is at its prompt (no command running).
    private(set) var atPrompt = false
    /// The last line printed, for spotting a prompt that waits for input.
    private(set) var lastLine = ""
    /// Output kept per command: the end of anything longer.
    static let keep = 64_000

    private var pending: [UInt8] = []
    private var line: [Character] = []
    private var cursor = 0
    private var nextId = 1
    private var secret = false

    var current: TerminalBlock? { blocks.last.flatMap { $0.finished ? nil : $0 } }

    /// Takes the next bytes from the shell.
    mutating func feed(_ bytes: [UInt8], now: Date = Date()) {
        pending += bytes
        var i = 0
        while i < pending.count {
            let b = pending[i]
            if b == 0x1B {
                guard let (length, osc) = Self.escape(in: pending, at: i) else { break } // incomplete: wait for more
                if let osc { mark(osc, now: now) }
                // Cursor moves and erases redraw a line in place (prompts that rewrite themselves).
                if pending[i + 1] == 0x5B {
                    csi(String(decoding: pending[(i + 2)..<(i + length - 1)], as: UTF8.self), final: pending[i + length - 1])
                }
                i += length
                continue
            }
            // A UTF-8 character, whole or not yet.
            // Bytes that can't start a character (0x80–0xBF, 0xF8–0xFF) are skipped alone.
            let size = b < 0x80 || b >= 0xF8 ? 1 : b >= 0xF0 ? 4 : b >= 0xE0 ? 3 : b >= 0xC0 ? 2 : 1
            guard i + size <= pending.count else { break }
            if size == 1 {
                control(b)
            } else if let s = String(bytes: pending[i..<i + size], encoding: .utf8) {
                put(Character(s))
            }
            i += size
        }
        pending.removeFirst(i)
    }

    /// A hidden prompt (a password) started or ended. While it's on, nothing that appears is kept.
    mutating func setSecret(_ on: Bool) {
        guard on != secret else { return }
        if on {
            // The prompt itself ("Password:") is kept; what follows isn't.
            finishLine()
            if let i = blocks.indices.last, !blocks[i].finished {
                blocks[i].hadSecret = true
                append("[hidden: typed by you]\n")
            }
        } else {
            // Whatever reached the line meanwhile (an echo, masking stars) goes.
            line = []
            cursor = 0
            lastLine = ""
        }
        secret = on
    }

    // MARK: Parsing

    /// The length of the escape sequence at `i` and, for one of the hooks' marks, its text.
    /// Nil if the sequence isn't complete yet.
    static func escape(in b: [UInt8], at i: Int) -> (Int, String?)? {
        guard i + 1 < b.count else { return nil }
        switch b[i + 1] {
        case 0x5D: // OSC: ends with BEL or ESC \
            var j = i + 2
            while j < b.count {
                if b[j] == 0x07 { return (j - i + 1, oscText(b[(i + 2)..<j])) }
                if b[j] == 0x1B {
                    guard j + 1 < b.count else { return nil }
                    if b[j + 1] == 0x5C { return (j - i + 2, oscText(b[(i + 2)..<j])) }
                }
                j += 1
            }
            return nil
        case 0x5B: // CSI: parameters, then a final byte from @ to ~
            var j = i + 2
            while j < b.count {
                if (0x40...0x7E).contains(b[j]) { return (j - i + 1, nil) }
                j += 1
            }
            return nil
        case 0x50, 0x58, 0x5E, 0x5F: // DCS, SOS, PM, APC: up to ESC \
            var j = i + 2
            while j + 1 < b.count {
                if b[j] == 0x1B && b[j + 1] == 0x5C { return (j - i + 2, nil) }
                j += 1
            }
            return nil
        case 0x28, 0x29, 0x2A, 0x2B: // character set: one more byte
            return i + 2 < b.count ? (3, nil) : nil
        default:
            return (2, nil)
        }
    }

    private static func oscText(_ bytes: ArraySlice<UInt8>) -> String? {
        let text = String(decoding: bytes, as: UTF8.self)
        guard text.hasPrefix(ShellIntegration.osc + ";") else { return nil }
        return String(text.dropFirst(ShellIntegration.osc.count + 1))
    }

    private mutating func mark(_ text: String, now: Date) {
        let parts = text.split(separator: ";", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        switch parts.first {
        case "A":
            atPrompt = true
        case "C":
            finishLine()
            let by = TerminalAuthor(rawValue: parts.count > 1 ? parts[1] : "") ?? .you
            let command = parts.count > 2 ? Data(base64Encoded: parts[2]).map { String(decoding: $0, as: UTF8.self) } ?? "" : ""
            // The hook printed its label line just before: that's not the command's output.
            blocks.append(TerminalBlock(id: nextId, command: command, by: by, startedAt: now))
            nextId += 1
            atPrompt = false
            secret = false
            lastLine = ""
        case "D":
            finishLine()
            if let i = blocks.indices.last, !blocks[i].finished {
                blocks[i].exitCode = Int32(parts.count > 1 ? parts[1] : "") ?? 0
                blocks[i].endedAt = now
                blocks[i].output = blocks[i].output.trimmingCharacters(in: .newlines)
            }
            secret = false
        default:
            break
        }
    }

    private mutating func control(_ b: UInt8) {
        switch b {
        case 0x0A: finishLine()
        case 0x0D: cursor = 0
        case 0x08: cursor = max(0, cursor - 1)
        case 0x09: put("\t")
        case 0x20...0x7E: put(Character(UnicodeScalar(b)))
        default: break
        }
    }

    /// The CSI sequences that change a line's text: cursor left/right/to a column, erase in line.
    private mutating func csi(_ params: String, final: UInt8) {
        let n = Int(params.split(separator: ";").first ?? "") ?? 0
        switch final {
        case 0x44: cursor = max(0, cursor - max(n, 1))      // D: left
        case 0x43: cursor += max(n, 1)                      // C: right
        case 0x47: cursor = max(n, 1) - 1                   // G: to column
        case 0x4B:                                          // K: erase in line
            switch n {
            case 1: for k in 0..<min(cursor + 1, line.count) { line[k] = " " }
            case 2: line = []
            default: line = Array(line.prefix(cursor))
            }
        default: return
        }
        lastLine = String(line)
    }

    private mutating func put(_ c: Character) {
        while line.count < cursor { line.append(" ") }
        if cursor < line.count { line[cursor] = c } else { line.append(c) }
        cursor += 1
        lastLine = String(line)
    }

    private mutating func finishLine() {
        guard !line.isEmpty || cursor > 0 || current != nil else { return }
        // Trailing spaces (padding, cleared cells) aren't output.
        var text = String(line)
        while let last = text.last, last == " " || last == "\t" { text.removeLast() }
        line = []
        cursor = 0
        lastLine = ""
        append(text + "\n")
    }

    private mutating func append(_ text: String) {
        guard let i = blocks.indices.last, !blocks[i].finished, !secret else { return }
        blocks[i].output += text
        if blocks[i].output.count > Self.keep {
            blocks[i].output = "… (earlier output cut)\n" + String(blocks[i].output.suffix(Self.keep))
        }
    }
}

/// Spotting a command that's waiting for you.
enum TerminalPrompt {
    /// A prompt for something secret, by how it's worded (for tools that draw their own masked
    /// prompt instead of turning the terminal's echo off).
    static func looksSecret(_ line: String) -> Bool {
        line.range(of: #"(?i)(password|passphrase|passcode|secret|token|one[- ]time|otp|2fa|verification code|\bpin\b)[^:?]*[:?]\s*\**\s*$"#,
                   options: .regularExpression) != nil
    }

    /// The last line reads like a question waiting for an answer.
    static func looksLikeQuestion(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return false }
        if t.range(of: #"(?i)(\(y/n\)|\[y/n\]|\(yes/no\)|press enter|enter to continue)"#, options: .regularExpression) != nil { return true }
        return [":", "?", ">", "›", "❯"].contains(String(t.last!))
    }

    /// From the terminal's line settings: echo off with line input on is how every password
    /// prompt reads a line (zsh's own editor and full-screen apps turn both off).
    static func isHiddenPrompt(echo: Bool, lineInput: Bool) -> Bool { !echo && lineInput }
}

/// What happens to a command Claude asks to run in your terminal. Never "run it": everything
/// that isn't refused waits for your click.
enum TerminalVerdict: Equatable {
    /// Refused, with why (a deny rule or one of Deck's deny policies).
    case deny(String)
    /// Shown to you to run or not, with what one of Deck's policies says about it, if anything.
    case ask(note: String?)
}

enum TerminalGuard {
    /// Claude Code's deny rules for Bash, from settings files' `permissions.deny`.
    static func bashDenyRules(_ settings: [Data]) -> [String] {
        settings.flatMap { data -> [String] in
            guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let deny = (obj["permissions"] as? [String: Any])?["deny"] as? [String] else { return [] }
            return deny.filter { $0 == "Bash" || $0.hasPrefix("Bash(") }
        }
    }

    /// The command line's separate commands (split on ; && || | and new lines), each also checked
    /// alone, so a denied one can't hide behind an allowed one.
    static func parts(_ command: String) -> [String] {
        let pieces = command.components(separatedBy: CharacterSet(charactersIn: ";|&\n"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return [command.trimmingCharacters(in: .whitespacesAndNewlines)] + pieces
    }

    /// Whether a Bash rule covers a command: `Bash` (everything), `Bash(git push:*)` (a prefix),
    /// `Bash(rm -rf *)` (a pattern) or the exact command. Errs towards matching: a rule that only
    /// might apply still refuses.
    static func matches(_ rule: String, _ command: String) -> Bool {
        if rule == "Bash" { return true }
        guard rule.hasPrefix("Bash("), rule.hasSuffix(")") else { return false }
        let body = String(rule.dropFirst(5).dropLast())
        if body.hasSuffix(":*") { return command.hasPrefix(String(body.dropLast(2))) }
        if body.contains("*") {
            let pattern = "^" + body.split(separator: "*", omittingEmptySubsequences: false)
                .map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: ".*") + "$"
            return command.range(of: pattern, options: .regularExpression) != nil
        }
        return command == body || command.hasPrefix(body + " ")
    }

    /// Your deny rules and Deck's policies, applied to every part of the command as a Bash call.
    static func check(_ command: String, denyRules: [String], policies: PolicySettings, cwd: String) -> TerminalVerdict {
        let parts = parts(command)
        for part in parts {
            if let rule = denyRules.first(where: { matches($0, part) }) {
                return .deny("Your Claude Code settings deny this (\(rule)).")
            }
        }
        var note: String?
        for part in parts {
            guard let rule = Policies.evaluate(tool: "Bash", input: ["command": part], cwd: cwd, settings: policies) else { continue }
            switch rule.decision {
            case .deny: return .deny("Claude Deck policy \u{201C}\(rule.name)\u{201D}: \(rule.message)")
            case .ask: note = note ?? "Deck policy \u{201C}\(rule.name)\u{201D}: \(rule.message)"
            case .allow: break // still yours to click
            }
        }
        return .ask(note: note)
    }
}

/// What Claude reads back about a command.
enum TerminalReport {
    /// Output Claude gets in one go: the end of anything longer.
    static let limit = 12_000

    /// `line`: the line being written now (a prompt waiting for an answer has no line end yet).
    static func text(_ b: TerminalBlock, waitingForYou: Bool, line: String = "") -> String {
        var out = "Command \(b.id) (\(b.by == .claude ? "run by Claude" : "run by the user")): \(b.command)\n"
        if let code = b.exitCode {
            out += "Finished, exit code \(code).\n"
        } else if waitingForYou {
            out += "Still running, waiting for the user to answer a prompt in the terminal. Don't try to answer it; check back with terminal_read.\n"
        } else {
            out += "Still running. Check back with terminal_read.\n"
        }
        var output = b.output.count > limit ? "… (earlier output cut)\n" + String(b.output.suffix(limit)) : b.output
        let now = line.trimmingCharacters(in: .whitespaces)
        if !b.finished && !now.isEmpty { output += (output.isEmpty ? "" : "\n") + now }
        out += output.isEmpty ? "(no output yet)" : "Output:\n" + output
        return out
    }
}
