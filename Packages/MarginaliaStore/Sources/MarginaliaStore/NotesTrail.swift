import Foundation

/// Tracks recent editor and disk versions to infer a merge base when saving without `basedOn`.
struct NotesTrail: Sendable, Equatable {
    /// Last text sent by the editor (or initially loaded).
    private(set) var typed: String
    /// Text actually written for `typed` (may include merged remote lines).
    private(set) var saved: String
    /// External versions observed since.
    private(set) var seen: [String] = []

    init(_ text: String) { typed = text; saved = text }

    mutating func read(_ text: String) {
        guard text != typed, text != saved, !seen.contains(text) else { return }
        seen = (seen + [text]).suffix(6)
    }

    static func save(_ new: String, over old: String, basedOn: String? = nil, _ trail: inout NotesTrail?) -> String {
        let result = basedOn.map { Merge.threeWay(base: $0, mine: new, theirs: old) } ?? resolve(new, old, trail)
        var next = NotesTrail(new)
        next.saved = result
        trail = next
        return result
    }

    private static func resolve(_ new: String, _ old: String, _ trail: NotesTrail?) -> String {
        guard !old.isBlank, old != new else { return new }
        guard let trail else { return Merge.keep(old, in: new) }
        if old == trail.typed { return new }
        // User saw the merged text and intentionally edited or removed the added section.
        if old == trail.saved, trimmed(new) == trimmed(trail.typed) || (new.contains(Merge.heading) && !trail.typed.contains(Merge.heading)) { return new }
        let versions = [trail.typed, trail.saved] + trail.seen + [old]
        let distances = versions.map { distance(new, $0) }
        // On a tie the earlier version wins, which keeps more.
        let base = versions[distances.firstIndex(of: distances.min()!)!]
        return base == old ? new : Merge.keep(old, in: new, base: base)
    }

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Edit distance approximated as bytes outside the common prefix and suffix.
    private static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a.utf8), b = Array(b.utf8), most = min(a.count, b.count)
        var start = 0, end = 0
        while start < most, a[start] == b[start] { start += 1 }
        while end < most - start, a[a.count - 1 - end] == b[b.count - 1 - end] { end += 1 }
        return a.count + b.count - 2 * (start + end)
    }
}
