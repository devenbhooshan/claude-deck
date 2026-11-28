import SwiftUI

/// A prompt in a session Deck runs that isn't Allow / Deny: Claude's questions (pick your answers)
/// or its plan (approve it, or keep planning). Nothing is sent until you click.
struct DeckRunPromptCard: View {
    @Environment(SessionStore.self) private var store
    let session: Session
    let ask: PermissionAsk

    /// Your picks, by question; several for a multiple-choice question.
    @State private var picks: [String: Set<String>] = [:]
    /// What you typed instead of an option, by question.
    @State private var other: [String: String] = [:]
    @State private var feedback = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                StatusIcon(status: .waiting, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.headline)
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
            }
            switch ask.kind {
            case .questions(let questions): questionsView(questions)
            case .plan(let plan): planView(plan)
            case .tool: EmptyView()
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

    private var title: String {
        switch ask.kind {
        case .questions(let qs): qs.count == 1 ? "Claude has a question" : "Claude has \(qs.count) questions"
        case .plan: "Claude has a plan"
        case .tool: "Claude wants to run a tool"
        }
    }

    private var subtitle: String {
        switch ask.kind {
        case .questions: "Pick an answer, or write your own"
        case .plan: "Approve it to let Claude start, or keep planning"
        case .tool: ""
        }
    }

    // MARK: Questions

    private func questionsView(_ questions: [PermissionAsk.Question]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(questions, id: \.question) { q in question(q) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Don't Answer") { store.answer(session, .deny(reason: nil)) }
                    .buttonStyle(.deck(.secondary))
                    .help("Decline: Claude stops and waits for you")
                Button("Send Answers") { store.answer(session, .answers(answers(questions))) }
                    .buttonStyle(.deck(.primary))
                    .disabled(answers(questions).count != questions.count)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func question(_ q: PermissionAsk.Question) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !q.header.isEmpty {
                Text(q.header.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
            Text(q.question).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            ForEach(q.options, id: \.label) { option in
                Button { toggle(option.label, in: q) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: symbol(selected: picks[q.question, default: []].contains(option.label), multi: q.multiSelect))
                            .foregroundStyle(Theme.accent)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(option.label).foregroundStyle(.primary)
                            if !option.description.isEmpty {
                                Text(option.description).font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointingHand()
            }
            TextField("Or write your own answer", text: Binding(get: { other[q.question, default: ""] },
                                                               set: { other[q.question] = $0 }))
                .textFieldStyle(.roundedBorder)
        }
    }

    private func symbol(selected: Bool, multi: Bool) -> String {
        multi ? (selected ? "checkmark.square.fill" : "square") : (selected ? "largecircle.fill.circle" : "circle")
    }

    private func toggle(_ label: String, in q: PermissionAsk.Question) {
        var set = picks[q.question, default: []]
        if q.multiSelect {
            if set.contains(label) { set.remove(label) } else { set.insert(label) }
        } else {
            set = set.contains(label) ? [] : [label]
        }
        picks[q.question] = set
        if !q.multiSelect { other[q.question] = "" }
    }

    /// One answer per question you've answered: your own words if you wrote some, else your picks
    /// (in the order they're offered, comma-separated, as Claude Code sends them).
    private func answers(_ questions: [PermissionAsk.Question]) -> [String: String] {
        var out: [String: String] = [:]
        for q in questions {
            let typed = other[q.question, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
            let chosen = q.options.map(\.label).filter { picks[q.question, default: []].contains($0) }
            if !typed.isEmpty {
                out[q.question] = (chosen + [typed]).joined(separator: ", ")
            } else if !chosen.isEmpty {
                out[q.question] = chosen.joined(separator: ", ")
            }
        }
        return out
    }

    // MARK: Plan

    private func planView(_ plan: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView {
                Text(LocalizedStringKey(plan))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(maxHeight: 280)
            .fixedSize(horizontal: false, vertical: true)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.medium, style: .continuous).fill(Color.primary.opacity(0.05)))
            TextField("What should change? (optional, for Keep Planning)", text: $feedback)
                .textFieldStyle(.roundedBorder)
            HStack {
                Text("Approving lets Claude start. It still asks before each edit or command your settings don't allow.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Keep Planning") { store.answer(session, .keepPlanning(feedback: feedback)) }
                    .buttonStyle(.deck(.secondary))
                Button("Approve Plan") { store.answer(session, .approvePlan) }
                    .buttonStyle(.deck(.primary))
            }
        }
    }
}

/// Under a tool prompt in a session Deck runs: deny it and tell Claude what to do instead (as
/// "No, and tell Claude what to do differently" in the terminal).
struct DenyWithReason: View {
    @Environment(SessionStore.self) private var store
    let session: Session
    @State private var reason = ""

    var body: some View {
        HStack(spacing: 6) {
            TextField("Or deny and tell Claude what to do instead", text: $reason)
                .textFieldStyle(.roundedBorder)
                .onSubmit(send)
            Button("Deny & Tell", action: send)
                .buttonStyle(.deck(.secondary, size: .small))
                .disabled(reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func send() {
        let text = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        store.answer(session, .deny(reason: text))
        reason = ""
    }
}

/// Offered once at launch: the sessions that were running in Deck when it quit.
struct ResumeOfferSheet: View {
    @Environment(SessionStore.self) private var store
    /// Off: each resumes in the mode it last ran in.
    @State private var sameMode = false
    @State private var mode: PermissionMode = .auto

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(store.resumeOffer.count == 1 ? "Resume the session that was running?" : "Resume the \(store.resumeOffer.count) sessions that were running?")
                .font(.title3.weight(.semibold))
            Text("They ran in Deck and ended when Deck quit. Their conversations are kept; resuming picks each one up where it stopped.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(store.resumeOffer, id: \.sessionId) { run in
                    HStack(spacing: 6) {
                        Image(systemName: "rectangle.stack").foregroundStyle(.secondary)
                        Text(run.name ?? (run.cwd as NSString).lastPathComponent)
                        Text(Theme.shortPath(run.cwd)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Toggle("Choose one mode for all (otherwise each keeps the mode it last ran in)", isOn: $sameMode)
                .toggleStyle(.checkbox)
            if sameMode { ModePicker(mode: $mode) }
            HStack {
                Spacer()
                Button("Not Now") { store.answerResumeOffer(resume: false) }
                    .buttonStyle(.deck(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button("Resume") { store.answerResumeOffer(resume: true, mode: sameMode ? mode : nil) }
                    .buttonStyle(.deck(.primary))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

/// Who approves what in a session Deck runs: the four modes, with what the chosen one means.
struct ModePicker: View {
    @Binding var mode: PermissionMode

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("", selection: $mode) {
                ForEach(PermissionMode.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(mode.explanation)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Asked before a session is resumed (or moved) into Deck: which mode to run it in, starting on
/// the one it last ran in.
struct ModeAskSheet: View {
    @Environment(SessionStore.self) private var store
    let ask: ModeAsk
    @State private var mode: PermissionMode

    init(ask: ModeAsk) {
        self.ask = ask
        _mode = State(initialValue: ask.suggested)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ask.moving ? "Move \u{201C}\(ask.session.displayTitle)\u{201D} into Deck" : "Resume \u{201C}\(ask.session.displayTitle)\u{201D} in Deck")
                .font(.title3.weight(.semibold)).lineLimit(2)
            Text(ask.moving
                 ? "Deck ends it in its terminal and picks the conversation up here. Which mode should it run in?"
                 : "Which mode should it run in? It starts on the one it last used.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ModePicker(mode: $mode)
            HStack {
                Spacer()
                Button("Cancel") { store.answerModeAsk(nil) }
                    .buttonStyle(.deck(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button(ask.moving ? "Move" : "Resume") { store.answerModeAsk(mode) }
                    .buttonStyle(.deck(.primary))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

/// A running Deck session's mode, in its header: switch it without restarting.
struct ModeMenu: View {
    @Environment(SessionStore.self) private var store
    let session: Session

    var body: some View {
        let current = PermissionMode(claudeCode: session.permissionMode)
        Menu {
            ForEach(PermissionMode.allCases) { mode in
                Button { store.setMode(session, mode) } label: {
                    if mode == current { Label(mode.label, systemImage: "checkmark") } else { Text(mode.label) }
                }
                .help(mode.explanation)
            }
        } label: {
            Label(current?.label ?? "Mode", systemImage: "hand.raised")
        }
        .help(current.map { "Mode: \($0.label). \($0.explanation)" } ?? "Who approves what in this session")
    }
}
