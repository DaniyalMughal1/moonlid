import SwiftUI

/// A paste the person started (the keyboard strip's Paste control, the system
/// Paste command or ⌘V), waiting for review. Nothing is typed until they tap
/// Type on Mac, and only one plain line ever is.
struct PasteToMacDraft: Identifiable {
    let id = UUID()
    var text: String
}

/// The preview: where the text goes, the text itself (editable), and why a
/// paste with line breaks, tabs or control characters isn't typed as is.
struct PasteToMacSheet: View {
    @State var text: String
    let macName: String
    /// This device may send input to the Mac right now.
    let canType: Bool
    /// The Unified Clipboard may send to the Mac (the person turned it on).
    let canUseMacClipboard: Bool
    let onType: (String) -> Void
    let onMacClipboard: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    private var verdict: PasteToMacPolicy.Verdict { PasteToMacPolicy.check(text) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label("Types into the focused field on \(macName). Nothing is pressed after it.", systemImage: "keyboard")
                        .accessibilityIdentifier("pasteToMacDestination")
                }
                Section {
                    TextEditor(text: $text)
                        .font(.body.monospaced())
                        .frame(minHeight: 120)
                        .accessibilityLabel("Text to type on the Mac")
                        .accessibilityIdentifier("pasteToMacText")
                } header: {
                    Text("Text")
                } footer: {
                    Text("\(text.count) of \(PasteToMacPolicy.maxCharacters) characters")
                }
                notes
            }
            .navigationTitle("Paste to Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("pasteToMacCancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Type on Mac") {
                        guard canType, case .typeable(let line) = PasteToMacPolicy.check(text) else { return }
                        onType(line)
                        dismiss()
                    }
                    .disabled(!canType || !isTypeable)
                    .accessibilityIdentifier("pasteToMacType")
                }
            }
        }
    }

    private var isTypeable: Bool { if case .typeable = verdict { true } else { false } }

    @ViewBuilder
    private var notes: some View {
        switch verdict {
        case .typeable:
            if !canType {
                Section { Text("This device doesn't have control of the Mac. Ask for control first.") }
            }
        case .empty:
            Section { Text("There's nothing to type.") }
        case .tooLong(let count):
            Section {
                Text("That's \(count) characters, too long to type. Put it on the Mac's clipboard instead.")
                macClipboardButton
            }
        case .review(_, let problems):
            Section {
                ForEach(problems, id: \.self) { problem in
                    Text(Self.explanation(problem))
                }
                Button("Make One Line") { text = PasteToMacPolicy.oneLine(text) }
                    .accessibilityHint("Joins the lines with spaces and removes tabs and control characters.")
                    .accessibilityIdentifier("pasteToMacOneLine")
                macClipboardButton
            } header: {
                Text("Review before typing")
            }
        }
    }

    @ViewBuilder
    private var macClipboardButton: some View {
        if canUseMacClipboard {
            Button("Put on the Mac's Clipboard Instead") {
                onMacClipboard(text)
                dismiss()
            }
            .accessibilityHint("Then paste it on the Mac yourself. Nothing is typed or pressed.")
            .accessibilityIdentifier("pasteToMacClipboard")
        }
    }

    static func explanation(_ problem: PasteToMacPolicy.Problem) -> String {
        switch problem {
        case .newline: "It has line breaks. Typed into a terminal, each one could run a command, so Moonlid never types them."
        case .tab: "It has tabs, which can move focus or complete commands on the Mac."
        case .control: "It has control or direction-changing characters that aren't shown as text."
        }
    }
}
