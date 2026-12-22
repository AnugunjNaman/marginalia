import CryptoKit
import Foundation
import MarginaliaCore

/// Disambiguates from Objective-C runtime's `Category`.
typealias Category = MarginaliaCore.Category

/// Case order matches the `s0`–`s5` stamp columns in SQLite.
enum ItemFile: String, CaseIterable, Sendable {
    case item = "item.json", ai = "ai.json", user = "user.json", idea = "idea.json", notes = "notes.md", source = "source.md"
    static let summary = "Summary.md"
    static let small: [ItemFile] = [.item, .ai, .user, .idea, .notes]

    var position: Int { Self.allCases.firstIndex(of: self)! }
}

/// `linked` items live in the local index directory rather than the synced library folder.
struct Spot: Hashable, Sendable {
    var id: ItemID
    var category: Category
    var linked = false
}

struct Layout: Sendable {
    let root: URL
    let linked: URL

    var brief: URL { root.appending(path: "Research Brief.md", directoryHint: .notDirectory) }
    var settings: URL { root.appending(path: ".marginalia", directoryHint: .isDirectory) }
    var prompts: URL { settings.appending(path: "prompts.json", directoryHint: .notDirectory) }
    var briefHold: URL { settings.appending(path: "brief-hold.json", directoryHint: .notDirectory) }
    var digest: URL { settings.appending(path: "digest.json", directoryHint: .notDirectory) }
    var readableDigest: URL { root.appending(path: "Library Digest.md", directoryHint: .notDirectory) }
    var trash: URL { root.appending(path: ".trash", directoryHint: .isDirectory) }
    /// Kept local so linked file content never syncs to iCloud.
    var linkedTrash: URL { linked.appending(path: ".trash", directoryHint: .isDirectory) }

    func folder(_ category: Category) -> URL { root.appending(path: category.folderName, directoryHint: .isDirectory) }
    func folder(_ spot: Spot) -> URL {
        (spot.linked ? linked : folder(spot.category)).appending(path: spot.id, directoryHint: .isDirectory)
    }
    func file(_ spot: Spot, _ file: ItemFile) -> URL { folder(spot).appending(path: file.rawValue, directoryHint: .notDirectory) }

    /// Restricts IDs to safe single-segment ASCII folder names.
    static func isValid(_ id: ItemID) -> Bool {
        guard let first = id.utf8.first, id.utf8.count <= 200 else { return false }
        let alphanumeric = { (c: UInt8) in (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c) }
        return alphanumeric(first) && id.utf8.allSatisfy { alphanumeric($0) || $0 == 45 || $0 == 46 || $0 == 95 }
    }

    static func check(_ id: ItemID) throws {
        guard isValid(id) else { throw AppFailure(.other, "This item has a name Marginalia can't use as a folder.") }
    }

    /// Sanitizes an attachment name to stay within the item folder without colliding with reserved files.
    static func fileName(_ raw: String) -> String {
        let bad = CharacterSet(charactersIn: "/:\\").union(.controlCharacters).union(.newlines).union(.illegalCharacters)
        let clean = raw.precomposedStringWithCanonicalMapping.components(separatedBy: bad).joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let name = String(clean.drop { $0 == "." || $0 == " " })
        let dot = name.lastIndex(of: ".").flatMap { i in name[i...].count <= 11 && i > name.startIndex ? i : nil }
        let ending = dot.map { String(name[$0...]) } ?? ""
        var stem = String(dot.map { name[..<$0] } ?? name[...]).trimmingCharacters(in: .whitespaces)
        while stem.utf8.count + ending.utf8.count > 180 { stem.removeLast() }
        stem = stem.trimmingCharacters(in: .whitespaces)
        if stem.isEmpty { stem = "File" }
        let reserved = (ItemFile.allCases.map(\.rawValue) + [ItemFile.summary]).contains { $0.caseInsensitiveCompare(stem + ending) == .orderedSame }
        return (reserved ? stem + " (file)" : stem) + ending
    }

    static func isSafe(fileName: String) -> Bool {
        !fileName.isEmpty && !fileName.hasPrefix(".") && !fileName.contains("/") && !fileName.contains("\0") && fileName.utf8.count <= 255
    }

    /// Strips iCloud's duplicate-creation suffix (e.g. `"name 2.md"` -> `"name.md"`).
    static func original(ofDuplicate name: String) -> String? {
        guard let match = name.wholeMatch(of: /(.+?) \d{1,2}(\.[A-Za-z]+)?/) else { return nil }
        return String(match.1) + (match.2.map(String.init) ?? "")
    }
}

extension String {
    /// Stable across launches, unlike `hashValue`.
    var stableHash: Int64 {
        SHA256.hash(data: Data(utf8)).withUnsafeBytes { Int64(littleEndian: $0.loadUnaligned(as: Int64.self)) }
    }
    var isBlank: Bool { allSatisfy(\.isWhitespace) }
    var nonBlank: String? { isBlank ? nil : self }
}
