import PhotoApplication
import PhotoDomain
import SwiftUI

/// Keywording (S19c; S19 brief section 4): one field that adds keywords to the selection, and the
/// selection's keywords as text.
///
/// Entry syntax: names separated by commas; `Parent > Child` names a place in the hierarchy,
/// parent first, and creates what does not exist yet. Return adds the keywords to every selected
/// photo as one step; Escape leaves the field. While the field has focus, plain keys (P, 0–9, G,
/// D, `\`) type text: the key router never acts on a text editor (document 33).
struct KeywordingPanelView: View {
    let panel: MetadataPanelController
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionHeader(title: "Keywording")
            VStack(alignment: .leading, spacing: 6) {
                TextField(
                    "Add keywords",
                    text: Binding(get: { panel.keywordText }, set: { panel.setKeywordText($0) }),
                    prompt: Text(panel.selectionCount == 0 ? "Select photos to add keywords" : "Travel, Places > Japan > Kyoto")
                )
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .writingToolsBehavior(.disabled)
                .disabled(!panel.canEdit)
                .onSubmit { panel.commitKeywordText() }
                .onExitCommand { focused = false }
                .help("Keywords separated by commas. Parent > Child puts a keyword inside another. Return adds them to the selected photos (⌘K).")
                .accessibilityIdentifier("keywording.field")
                .accessibilityLabel("Add keywords")
                if !panel.suggestions.isEmpty {
                    suggestions
                }
                Text(panel.keywordSummaryText.isEmpty ? "No keywords" : panel.keywordSummaryText)
                    .foregroundStyle(panel.keywordSummaryText.isEmpty ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("keywording.text")
                    .accessibilityLabel("Keywords of the selected photos")
                    .accessibilityValue(panel.keywordSummaryText.isEmpty ? "none" : panel.keywordSummaryText)
                if panel.keywordSummaryText.contains("*") {
                    Text("* on some of the selected photos")
                        .foregroundStyle(.tertiary)
                }
                if let notice = panel.notice {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(notice)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("metadata.notice")
                            .accessibilityValue(notice)
                        Button("Dismiss") { panel.dismissNotice() }
                            .buttonStyle(.link)
                            .accessibilityIdentifier("metadata.notice.dismiss")
                    }
                }
            }
            .font(Theme.secondaryFont)
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            Divider()
        }
        .onChange(of: panel.keywordFocusRequest) { _, _ in
            focused = true
        }
    }

    /// Existing keywords that start with the name being typed. A click completes the name.
    private var suggestions: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(panel.suggestions.enumerated()), id: \.element.id) { index, keyword in
                    Button(panel.tree.displayPath(of: keyword.id)) { panel.accept(keyword) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityIdentifier("keywording.suggestion.\(index)")
                        .accessibilityLabel("Complete with \(panel.tree.displayPath(of: keyword.id))")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("keywording.suggestions")
        .accessibilityLabel("Keyword suggestions")
    }
}
