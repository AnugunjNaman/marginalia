import DesignSystem
import SwiftUI

/// Auto-sizing multi-line editor; uses `TextEditor` so Return inserts a newline on macOS.
struct GrowingEditor: View {
    let label: LocalizedStringKey, prompt: LocalizedStringKey
    @Binding var text: String
    var style = TypeStyle.body
    var minLines = 1
    var focus: FocusState<Bool>.Binding

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Hidden Text views size the container so the outer scroll view scrolls instead of TextEditor.
            Text(text.isEmpty || text.hasSuffix("\n") ? text + " " : text).frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: String(repeating: "\n", count: minLines - 1) + " ")
        }
        .hidden().accessibilityHidden(true)
        .fixedSize(horizontal: false, vertical: true)
        .overlay(alignment: .topLeading) {
            TextEditor(text: $text)
                .scrollContentBackground(.hidden).scrollDisabled(true)
                .foregroundStyle(Theme.text).tint(Theme.signal)
                .focused(focus)
                .padding(Self.inset)
                .accessibilityLabel(label)
        }
        .overlay(alignment: .topLeading) { if text.isEmpty { Text(prompt).foregroundStyle(Theme.muted).allowsHitTesting(false).accessibilityHidden(true) } }
        .type(style)
    }

    // Counteract native text view insets so typed text aligns with the placeholder.
    private static var inset: EdgeInsets {
        #if os(macOS)
        .init(top: 0, leading: -5, bottom: 0, trailing: -5)
        #else
        .init(top: -8, leading: -5, bottom: -8, trailing: -5)
        #endif
    }
}
