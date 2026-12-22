import DesignSystem
import SwiftUI

@MainActor final class EditorHandle {
    #if os(macOS)
    fileprivate weak var view: NSTextView?
    func find() {
        guard let view else { return }
        view.window?.makeFirstResponder(view)
        let item = NSMenuItem(); item.tag = NSTextFinder.Action.showFindInterface.rawValue
        view.performTextFinderAction(item)
    }
    #else
    fileprivate weak var view: UITextView?
    func find() { view?.findInteraction?.presentFindNavigator(showingReplace: false) }
    #endif
}

/// Monospaced plain-text editor with substitutions disabled, isolated undo, and find.
@MainActor struct PlainTextEditor {
    let label: String
    @Binding var text: String
    @Binding var isFocused: Bool
    let handle: EditorHandle
    static let inset: CGFloat = 12

    @MainActor final class Coordinator: NSObject {
        var parent: PlainTextEditor
        // Isolated UndoManager so edits do not share the window's undo stack.
        let undo = UndoManager()
        init(_ parent: PlainTextEditor) { self.parent = parent }

        #if os(macOS)
        // NSTextView undo/redo does not always fire textDidChange; sync the binding via UndoManager notifications.
        func followUndo(in view: NSTextView) {
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(readBack), name: name, object: undo)
            }
            self.view = view
        }
        private weak var view: NSTextView?
        @objc private func readBack() { if let view, parent.text != view.string { parent.text = view.string } }
        #endif
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
}

#if os(macOS)
extension PlainTextEditor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = PromptTextView.scrollableTextView()
        guard let view = scroll.documentView as? PromptTextView else { return scroll }
        scroll.drawsBackground = false; scroll.scrollerStyle = .overlay; scroll.autohidesScrollers = true
        view.delegate = context.coordinator
        view.drawsBackground = false
        view.isRichText = false; view.importsGraphics = false; view.allowsUndo = true
        view.usesFindBar = true; view.isIncrementalSearchingEnabled = true
        view.isAutomaticQuoteSubstitutionEnabled = false; view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false; view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticTextCompletionEnabled = false; view.inlinePredictionType = .no; view.smartInsertDeleteEnabled = false
        view.textContainerInset = NSSize(width: Self.inset - 5, height: Self.inset)
        let paragraph = NSMutableParagraphStyle(); paragraph.lineSpacing = 3
        view.defaultParagraphStyle = paragraph
        view.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        view.textColor = NSColor(Theme.text); view.insertionPointColor = NSColor(Theme.signal)
        view.typingAttributes = [.font: view.font!, .foregroundColor: view.textColor!, .paragraphStyle: paragraph]
        view.setAccessibilityLabel(label)
        view.focusChanged = { focused in context.coordinator.parent.isFocused = focused }
        handle.view = view
        context.coordinator.followUndo(in: view)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        // Reset undo history and scroll position on external text replacement.
        view.string = text
        view.textStorage?.setAttributes(view.typingAttributes, range: NSRange(location: 0, length: view.string.utf16.count))
        context.coordinator.undo.removeAllActions()
        view.setSelectedRange(NSRange(location: 0, length: 0)); view.scrollToBeginningOfDocument(nil)
    }
}
extension PlainTextEditor.Coordinator: NSTextViewDelegate {
    func undoManager(for view: NSTextView) -> UndoManager? { undo }
    func textDidChange(_ notification: Notification) { if let view = notification.object as? NSTextView { parent.text = view.string } }
}

final class PromptTextView: NSTextView {
    var focusChanged: ((Bool) -> Void)?
    override func becomeFirstResponder() -> Bool { let ok = super.becomeFirstResponder(); if ok { focusChanged?(true) }; return ok }
    override func resignFirstResponder() -> Bool { let ok = super.resignFirstResponder(); if ok { focusChanged?(false) }; return ok }

    // Intercept Cmd+F / Cmd+G so the text finder handles them instead of the app's global Find command.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard window?.firstResponder === self, let key = event.charactersIgnoringModifiers?.lowercased() else { return super.performKeyEquivalent(with: event) }
        let action: NSTextFinder.Action? = switch (key, flags) {
        case ("f", .command): .showFindInterface
        case ("g", .command): .nextMatch
        case ("g", [.command, .shift]): .previousMatch
        default: nil
        }
        guard let action else { return super.performKeyEquivalent(with: event) }
        let item = NSMenuItem(); item.tag = action.rawValue
        performTextFinderAction(item)
        return true
    }
}
#else
extension PlainTextEditor: UIViewRepresentable {
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .monospacedSystemFont(ofSize: 14, weight: .regular))
        view.adjustsFontForContentSizeCategory = true
        view.textColor = UIColor(Theme.text); view.tintColor = UIColor(Theme.signal)
        view.autocorrectionType = .no; view.spellCheckingType = .no; view.inlinePredictionType = .no
        view.smartQuotesType = .no; view.smartDashesType = .no; view.smartInsertDeleteType = .no
        view.textContentType = nil; view.allowsEditingTextAttributes = false
        view.isFindInteractionEnabled = true
        view.alwaysBounceVertical = true; view.keyboardDismissMode = .interactive
        view.textContainerInset = UIEdgeInsets(top: Self.inset, left: Self.inset - 5, bottom: Self.inset, right: Self.inset - 5)
        view.accessibilityLabel = label
        handle.view = view
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        if view.text != text { view.text = text; view.undoManager?.removeAllActions() }
    }
}
extension PlainTextEditor.Coordinator: UITextViewDelegate {
    func textViewDidChange(_ view: UITextView) { parent.text = view.text }
    func textViewDidBeginEditing(_ view: UITextView) { parent.isFocused = true }
    func textViewDidEndEditing(_ view: UITextView) { parent.isFocused = false }
}
#endif
