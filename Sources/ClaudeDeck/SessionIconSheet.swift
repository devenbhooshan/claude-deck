import AppKit
import SwiftUI

/// Picks the emoji a session shows next to its name: click a suggestion, or type, paste or pick
/// any emoji from Emoji & Symbols.
struct SessionIconSheet: View {
    @Environment(SessionStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let session: Session
    @State private var typed = ""
    @FocusState private var fieldFocused: Bool

    private var picked: String? { SessionIcon.normalize(typed) }
    private var current: String? { store.icon(session) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Icon for \u{201C}\(session.displayTitle)\u{201D}").font(.headline)

            LazyVGrid(columns: Array(repeating: GridItem(.fixed(36), spacing: 6), count: 8), spacing: 6) {
                ForEach(SessionIcon.suggestions, id: \.self) { emoji in
                    Button { choose(emoji) } label: {
                        Text(emoji).font(.system(size: 22)).frame(width: 36, height: 36)
                            .background(RoundedRectangle(cornerRadius: 8)
                                .fill(emoji == current ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.05)))
                    }
                    .buttonStyle(.plain)
                    .help("Use \(emoji)")
                    .accessibilityLabel("Use \(emoji)")
                }
            }

            HStack(spacing: 8) {
                TextField("Or type or paste any emoji", text: $typed)
                    .textFieldStyle(.roundedBorder)
                    .focused($fieldFocused)
                    .onSubmit { if let picked { choose(picked) } }
                Button("Emoji & Symbols") {
                    fieldFocused = true
                    DispatchQueue.main.async { NSApp.orderFrontCharacterPalette(nil) }
                }
                .help("Opens the macOS emoji picker (⌃⌘Space); what you pick goes in the field")
            }
            if !typed.isEmpty && picked == nil {
                Text("That isn't an emoji.").font(.caption).foregroundStyle(.secondary)
            }

            HStack {
                if current != nil {
                    Button("Remove Icon") { store.setIcon(session, nil); dismiss() }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Use \(picked ?? "")") { if let picked { choose(picked) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(picked == nil)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onAppear { typed = current ?? "" }
    }

    private func choose(_ emoji: String) {
        store.setIcon(session, emoji)
        dismiss()
    }
}
