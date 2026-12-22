import MarginaliaCore
import Observation
import SwiftUI

@MainActor @Observable final class BriefStore {
    private(set) var text: String?
    private(set) var isRewriting = false
    private(set) var outdated = 0
    private(set) var problem: String?
    private(set) var usesPrivateFolder = false
    // Last persisted text, used as the merge base for saves.
    @ObservationIgnored private var base: String?
    private(set) var beforeRewrite: String?
    let saver = Autosaver()

    var isEmpty: Bool { text?.allSatisfy(\.isWhitespace) ?? false }

    func load(_ backend: any LibraryBackend) async {
        // Do not overwrite unsaved local edits or an in-flight rewrite.
        if !saver.hasPending, !isRewriting {
            // Leave text nil on load failure so UI does not treat an unreadable brief as empty.
            do {
                let new = try await backend.brief()
                if !saver.hasPending { text = new; base = new }
                problem = nil
            } catch { problem = Self.words(error) }
        }
        await count(backend)
    }

    func count(_ backend: any LibraryBackend) async {
        outdated = (try? await backend.outdatedRelevanceCount()) ?? outdated
        usesPrivateFolder = await backend.briefUsesPrivateFolder()
    }

    func edit(_ new: String, _ backend: any LibraryBackend) {
        guard new != text else { return }
        text = new; problem = nil; beforeRewrite = nil
        saver.schedule { [weak self] in
            try await backend.saveBrief(new, basedOn: self?.base)
            self?.base = new
            await self?.count(backend)
        }
    }

    func rewrite(_ backend: any LibraryBackend) {
        guard !isRewriting else { return }
        saver.flush()
        isRewriting = true; problem = nil
        let old = text ?? ""
        Task {
            do {
                let new = try await backend.rewriteBrief()
                if !saver.hasPending {
                    text = new; base = new
                    beforeRewrite = old.isEmpty || old == new ? nil : old
                }
                await count(backend)
            } catch { problem = Self.words(error) }
            isRewriting = false
        }
    }

    func undoRewrite(_ backend: any LibraryBackend) { if let old = beforeRewrite { edit(old, backend) } }

    private static func words(_ error: any Error) -> String { (error as? AppFailure)?.message ?? error.localizedDescription }
}
