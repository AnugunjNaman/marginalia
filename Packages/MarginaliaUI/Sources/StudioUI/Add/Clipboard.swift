import MarginaliaCore
import SwiftUI

/// Checks for a clipboard URL without triggering the system paste prompt.
enum Clipboard {
    enum Offer: Equatable {
        /// URL detected via pattern matching; requires PasteButton to read without prompting.
        case unread
        case link(SourceLink)
    }

    @MainActor static func offer() async -> Offer? {
        #if os(macOS)
        let board = NSPasteboard.general
        if board.accessBehavior == .alwaysAllow {
            return board.string(forType: .string).flatMap { SourceLink.first(in: $0) }.map(Offer.link)
        }
        guard board.accessBehavior != .alwaysDeny else { return nil }
        #else
        let board = UIPasteboard.general
        guard board.hasStrings || board.hasURLs else { return nil }
        #endif
        let found = try? await board.detectedPatterns(for: [\.probableWebURL])
        return found?.contains(\.probableWebURL) == true ? .unread : nil
    }
}
