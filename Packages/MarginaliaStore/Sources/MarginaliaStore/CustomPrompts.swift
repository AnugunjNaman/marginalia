import Foundation
import MarginaliaCore

/// Stored in `.marginalia/prompts.json`. String keys preserve unknown prompts from newer app versions.
struct PromptsFile: Document {
    static var supported: Int { 1 }
    var schema = 1
    var prompts: [String: String] = [:]

    init(_ prompts: [String: String] = [:]) { self.prompts = prompts }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schema = try container.decodeIfPresent(Int.self, forKey: .schema) ?? 1
        prompts = try container.decode([String: String].self, forKey: .prompts)
    }

    var known: [PromptKind: String] {
        Dictionary(uniqueKeysWithValues: prompts.compactMap { key, text in PromptKind(rawValue: key).map { ($0, text) } })
    }

    /// Deterministic per-key merge: latest modification date wins; ties break by serialized content.
    static func merge(_ versions: [(file: PromptsFile, date: Date)]) -> PromptsFile {
        let order = versions.map { (file: $0.file, key: ($0.date, (try? $0.file.data).map { String(decoding: $0, as: UTF8.self) } ?? "")) }.sorted { $0.key < $1.key }
        return PromptsFile(order.reduce(into: [:]) { $0.merge($1.file.prompts) { _, newer in newer } })
    }
}

extension LibraryStore {
    public func customPrompts() async throws -> [PromptKind: String] {
        try await readSetting(layout.prompts, \.prompts, newer: .newerPrompts)?.known ?? [:]
    }

    /// Three-way merges known prompts against last read; backs up overwritten remote edits and deletes the file when empty.
    public func saveCustomPrompts(_ prompts: [PromptKind: String]) async throws {
        try await writeSetting(layout.prompts, \.prompts, newer: .newerPrompts) { old, lastRead in
            var file = old ?? PromptsFile()
            var loses = false
            for kind in PromptKind.allCases {
                let mine = prompts[kind], theirs = file.prompts[kind.rawValue], base = lastRead == nil ? theirs : lastRead?.value?.prompts[kind.rawValue]
                if mine == base { continue }
                loses = loses || (theirs != nil && theirs != base && theirs != mine)
                file.prompts[kind.rawValue] = mine
            }
            if loses, let old { try setAside(old.data, layout.prompts.lastPathComponent, in: layout.settings, as: "replaced") }
            return file.prompts.isEmpty ? nil : file
        }
    }

    func settlePrompts() {
        _ = settleSetting(layout.prompts, newer: .newerPrompts, drops: { old, merged in old.prompts.contains { merged.prompts[$0.key] != $0.value } }, PromptsFile.merge)
    }
}

extension AppFailure {
    static let newerPrompts = AppFailure(.other, "Your prompts were saved by a newer version of Marginalia. Update the app on this device to change them.")
}
