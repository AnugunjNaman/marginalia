import MarginaliaCore
import Observation

@MainActor @Observable final class PromptStore {
    private(set) var prompts: [PromptInfo]?
    private(set) var drafts: [PromptKind: String] = [:]
    private(set) var saving: PromptKind?
    private(set) var saved: PromptKind?
    var problem: String?

    var hasUnsaved: Bool { !drafts.isEmpty }
    var customCount: Int { prompts?.count(where: \.isCustom) ?? 0 }
    func info(_ kind: PromptKind) -> PromptInfo? { prompts?.first { $0.kind == kind } }
    func text(_ kind: PromptKind) -> String { drafts[kind] ?? info(kind)?.text ?? "" }
    func isUnsaved(_ kind: PromptKind) -> Bool { drafts[kind] != nil }
    func isEmpty(_ kind: PromptKind) -> Bool { text(kind).allSatisfy(\.isWhitespace) }
    func canSave(_ kind: PromptKind) -> Bool { isUnsaved(kind) && !isEmpty(kind) && saving == nil }

    func load(_ backend: any LibraryBackend) async {
        do { prompts = try await backend.prompts(); problem = nil } catch { problem = Self.words(error) }
    }

    func edit(_ kind: PromptKind, _ text: String) {
        guard let current = info(kind)?.text else { return }
        drafts[kind] = text == current ? nil : text
        saved = nil; problem = nil
    }

    func revert(_ kind: PromptKind) { drafts[kind] = nil; problem = nil }

    @discardableResult func save(_ kind: PromptKind, _ backend: any LibraryBackend) async -> Bool {
        guard canSave(kind), let info = info(kind) else { return false }
        let text = text(kind)
        // Store nil when text matches the default so future default updates still apply.
        return await store(text == info.defaultText ? nil : text, for: kind, backend)
    }

    func restoreDefault(_ kind: PromptKind, _ backend: any LibraryBackend) async { await store(nil, for: kind, backend) }

    func saveAll(_ backend: any LibraryBackend) async -> Bool {
        for kind in drafts.keys { guard await save(kind, backend) else { return false } }
        return true
    }

    @discardableResult private func store(_ text: String?, for kind: PromptKind, _ backend: any LibraryBackend) async -> Bool {
        saving = kind; problem = nil
        defer { saving = nil }
        let sent = drafts[kind]
        do {
            try await backend.setPrompt(text, for: kind)
            prompts = try await backend.prompts()
        } catch { problem = Self.words(error); return false }
        // Preserve edits made while the save request was in flight.
        if drafts[kind] == sent { drafts[kind] = nil }
        saved = kind
        return true
    }

    private static func words(_ error: any Error) -> String { (error as? AppFailure)?.message ?? error.localizedDescription }
}

extension PromptKind {
    var effect: String {
        switch self {
        case .paper, .article, .post: String(localized: "Changes apply to new items. To use them on an existing one, open it and choose Redo Summary.")
        case .relevance: String(localized: "Changes apply to new items. To use them on an existing one, open it and choose Redo Use for My Research.")
        case .idea, .queries: String(localized: "Changes apply to new ideas. To use them on an existing one, open it and choose Rewrite.")
        case .brief: String(localized: "Changes apply the next time you choose Rewrite from My Papers.")
        case .digest: String(localized: "Changes apply the next time the digest is written, which happens by itself as your library grows.")
        }
    }
}
