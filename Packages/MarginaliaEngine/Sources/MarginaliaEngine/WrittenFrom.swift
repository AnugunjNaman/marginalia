import Foundation
import MarginaliaCore

/// Device-local map from content hash to source IDs (linked folders, and brief hash for digests) used to detect when generated text becomes private.
struct WrittenFrom: Sendable {
    enum Kind: String { case brief, digest }
    let store: any LibraryStoring

    // Sentinel for digests built on an unknown-origin base.
    static let unknown = "?"
    static func brief(_ hash: String) -> String { "brief:" + hash }

    func sources(of text: String, _ kind: Kind) async -> Set<String>? { await load(kind)[Self.key(text)].map(Set.init) }

    // Preserves `old`'s entry alongside `text` in case saving `text` fails.
    func remember(_ sources: Set<String>, behind text: String, keeping old: String? = nil, _ kind: Kind) async {
        let before = await load(kind)
        var now: [String: [String]] = [:]
        if let old { now[Self.key(old)] = before[Self.key(old)] }
        now[Self.key(text)] = sources.sorted()
        guard now != before else { return }
        let data = now.isEmpty ? nil : try? Coding.encoder().encode(now)
        await store.setDeviceValue(data.map { String(decoding: $0, as: UTF8.self) }, for: "writtenFrom." + kind.rawValue)
    }

    private static func key(_ text: String) -> String { Coding.hash(text.trimmed) }

    private func load(_ kind: Kind) async -> [String: [String]] {
        guard let text = await store.deviceValue("writtenFrom." + kind.rawValue) else { return [:] }
        return (try? Coding.decoder().decode([String: [String]].self, from: Data(text.utf8))) ?? [:]
    }
}
