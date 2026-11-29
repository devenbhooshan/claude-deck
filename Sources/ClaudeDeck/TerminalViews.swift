import AppKit
import SwiftUI
import SwiftTerm

/// The session's terminal, in a drawer under the conversation: your login zsh in its folder.
struct TerminalDrawer: View {
    @Environment(SessionStore.self) private var store
    let session: Session
    let terminal: SessionTerminal

    var body: some View {
        VStack(spacing: 0) {
            header
            TerminalHost(view: terminal.view)
                .frame(minHeight: 160, idealHeight: 260, maxHeight: 420)
                .background(Color(nsColor: .textBackgroundColor))
        }
        .overlay(alignment: .top) { Divider() }
    }

    private var header: some View {
        let log = terminal.log
        _ = terminal.revision
        let last = log.blocks.last
        return HStack(spacing: 8) {
            Image(systemName: "apple.terminal").foregroundStyle(.secondary)
            Text("Terminal").font(.callout.weight(.semibold))
            Text(Theme.shortPath(session.cwd)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            if terminal.waitingForYou, let current = log.current {
                Label("Your turn: \(current.command) is waiting for you", systemImage: "hand.point.down.fill")
                    .font(.caption.weight(.semibold)).foregroundStyle(Theme.waiting).lineLimit(1)
            } else if let current = log.current {
                Text("Running: \(current.command)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if let last, last.finished {
                Button {
                    store.sendTerminalOutput(last, to: session)
                } label: {
                    Label("Send to Claude", systemImage: "arrowshape.turn.up.right")
                }
                .buttonStyle(.deck(.secondary, size: .small))
                .help("Send \u{201C}\(last.command)\u{201D} and what it printed to Claude (anything typed at a hidden prompt stays hidden)")
            }
            Button {
                TerminalHub.shared.open.remove(session.sessionId)
            } label: {
                Image(systemName: "chevron.down")
            }
            .buttonStyle(.deck(.secondary, size: .small))
            .help("Hide the terminal (⌃`). It keeps running.")
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
        .background(.bar)
    }
}

/// SwiftTerm's view, kept alive by the session's terminal while the drawer comes and goes.
private struct TerminalHost: NSViewRepresentable {
    let view: TerminalView

    func makeNSView(context: Context) -> NSView {
        let box = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
            view.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
            view.topAnchor.constraint(equalTo: box.topAnchor, constant: 4),
            view.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -4),
        ])
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return box
    }

    func updateNSView(_ box: NSView, context: Context) {}

    static func dismantleNSView(_ box: NSView, coordinator: ()) {
        // The view belongs to the terminal: take it out, don't let it go.
        box.subviews.forEach { $0.removeFromSuperview() }
    }
}

/// Claude asks to run a command in your terminal. Nothing runs until you click Run.
struct TerminalAskCard: View {
    let ask: TerminalAsk

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                StatusIcon(status: .waiting, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Claude wants to run this in your terminal").font(.headline)
                    Text("It runs in this session's terminal, labelled as Claude's. You answer any prompt it shows; Claude never sees what you type there.")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
            ScrollView {
                Text(ask.command)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 140)
            .fixedSize(horizontal: false, vertical: true)
            .padding(10)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.medium, style: .continuous).fill(Color.primary.opacity(0.05)))
            if let note = ask.note {
                Label(note, systemImage: "shield.lefthalf.filled").font(.callout).foregroundStyle(Theme.waiting)
            }
            HStack {
                Spacer()
                Button("Don't Run") { TerminalHub.shared.decide(ask, run: false) }
                    .buttonStyle(.deck(.secondary))
                Button("Run in Terminal") { TerminalHub.shared.decide(ask, run: true) }
                    .buttonStyle(.deck(.primary))
            }
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                .fill(.regularMaterial)
                .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                .strokeBorder(Theme.waiting.opacity(0.45), lineWidth: 1)
        }
        .frame(maxWidth: 760)
    }
}
