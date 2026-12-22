import AppKit

final class MacDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // Commit active text editing and wait for debounced note saves before quitting.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard sender.keyWindow?.firstResponder is NSText else { return .terminateNow }
        sender.keyWindow?.makeFirstResponder(nil)
        Task { try? await Task.sleep(for: .milliseconds(400)); sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}
