import Foundation
import MarginaliaCore

/// File size and whole-second mtime (matching persisted date precision).
struct Fingerprint: Sendable, Hashable {
    var bytes: Int64
    var seconds: Int
    var date: Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }
}

/// Read-only directory scan for supported documents (reads only `.tex` headers to detect main files).
struct FolderScan: Sendable {
    struct File: Sendable, Hashable {
        var path: String
        var url: URL
        var fingerprint: Fingerprint
    }
    static let types: Set = ["pdf", "md", "markdown", "txt", "tex", "bib"]
    static let maxFiles = 5000
    private static let maxBytes: Int64 = 50_000_000
    private static let skipped: Set = ["node_modules", "build", "dist", "out", "target", "deriveddata", "pods", "carthage", "__pycache__",
                                       "venv", "site-packages", "_build", "_minted"]
    private static let figures: Set = ["fig", "figs", "figure", "figures", "img", "imgs", "images", "graphics", "plots"]

    var files: [File]
    // False if enumeration hit errors or the 300k entry cap.
    var isComplete: Bool
    var mainTex: [String: (Fingerprint, Bool)]

    static func list(_ root: URL, mainTex known: [String: (Fingerprint, Bool)] = [:]) async -> FolderScan? {
        guard (try? FileManager.default.contentsOfDirectory(atPath: root.path)) != nil else { return nil }
        var scan = FolderScan(files: [], isComplete: true, mainTex: [:])
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        let problem = Flag()
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                                          errorHandler: { _, _ in problem.isSet = true; return true }) else { return nil }
        var visited = 0, isDone = false
        while !isDone {
            autoreleasepool {
                for _ in 0..<500 {
                    guard let url = walker.nextObject() as? URL else { isDone = true; return }
                    visited += 1
                    guard let values = try? url.resourceValues(forKeys: Set(keys)) else { problem.isSet = true; continue }
                    if values.isDirectory == true {
                        let name = url.lastPathComponent.lowercased()
                        let isLibrary = FileManager.default.fileExists(atPath: url.appending(path: ".marginalia").path)
                        if skipped.contains(name) || name.hasPrefix("_minted-") || isLibrary { walker.skipDescendants() }
                        continue
                    }
                    guard values.isRegularFile == true, types.contains(url.pathExtension.lowercased()) else { continue }
                    let bytes = Int64(values.fileSize ?? 0)
                    guard bytes > 0, bytes <= maxBytes else { continue }
                    let path = url.pathComponents.suffix(walker.level).joined(separator: "/")
                    let seconds = Int((values.contentModificationDate ?? .distantPast).timeIntervalSince1970.rounded(.down))
                    scan.files.append(File(path: path, url: url, fingerprint: Fingerprint(bytes: bytes, seconds: seconds)))
                }
            }
            if Task.isCancelled || visited > 300_000 { problem.isSet = true; isDone = true }
        }
        scan.isComplete = !problem.isSet
        scan.foldLaTeX(known: known)
        scan.files.sort { $0.path < $1.path }
        return scan
    }

    struct Place: Sendable { var id: ItemID; var path: String; var fingerprint: Fingerprint }

    /// Matches new files to removed files by fingerprint (newID -> oldID), preferring matching basenames.
    static func pairs(_ gone: [Place], _ new: [Place]) -> [ItemID: ItemID] {
        func name(_ path: String) -> Substring { path.split(separator: "/").last ?? "" }
        var pairs: [ItemID: ItemID] = [:]
        let candidates = Dictionary(grouping: new.sorted { $0.path < $1.path }, by: \.fingerprint)
        for (fingerprint, places) in Dictionary(grouping: gone.sorted { $0.path < $1.path }, by: \.fingerprint) {
            guard var left = candidates[fingerprint] else { continue }
            var unnamed: [Place] = []
            for place in places {
                if let index = left.firstIndex(where: { name($0.path) == name(place.path) }) { pairs[left.remove(at: index).id] = place.id }
                else { unnamed.append(place) }
            }
            for (place, match) in zip(unnamed, left) { pairs[match.id] = place.id }
        }
        return pairs
    }

    /// Used after incomplete scans: confirms absence only if the nearest existing ancestor is readable.
    static func isGone(_ file: URL, in root: URL) -> Bool {
        guard !FileManager.default.fileExists(atPath: file.path) else { return false }
        var place = file.deletingLastPathComponent()
        while place.path.count > root.path.count, !FileManager.default.fileExists(atPath: place.path) { place.deleteLastPathComponent() }
        return (try? FileManager.default.contentsOfDirectory(atPath: place.path)) != nil
    }

    // Collapse LaTeX sub-files, figure PDFs, and compiled PDFs into their main .tex file's fingerprint.
    private mutating func foldLaTeX(known: [String: (Fingerprint, Bool)]) {
        func folder(_ path: String) -> String { path.lastIndex(of: "/").map { String(path[..<$0]) } ?? "" }
        var mains: [String: [Int]] = [:]
        for (index, file) in files.enumerated() where file.url.pathExtension.lowercased() == "tex" {
            let isMain = if let (old, answer) = known[file.url.path], old == file.fingerprint { answer } else { Self.isMainTex(file.url) }
            mainTex[file.url.path] = (file.fingerprint, isMain)
            if isMain { mains[folder(file.path), default: []].append(index) }
        }
        guard !mains.isEmpty else { return }
        let mainIndexes = Set(mains.values.joined())
        var dropped: Set<Int> = []
        for (index, file) in files.enumerated() where !mainIndexes.contains(index) {
            // Nearest ancestor containing a main .tex file.
            var place = folder(file.path)
            while mains[place] == nil, !place.isEmpty { place = folder(place) }
            guard let owners = mains[place] else { continue }
            switch file.url.pathExtension.lowercased() {
            case "tex":
                dropped.insert(index)
                for owner in owners {
                    files[owner].fingerprint.bytes += file.fingerprint.bytes
                    files[owner].fingerprint.seconds = max(files[owner].fingerprint.seconds, file.fingerprint.seconds)
                }
            case "pdf":
                let isCompiled = owners.contains { files[$0].url.deletingPathExtension() == file.url.deletingPathExtension() }
                let inside = file.path.dropFirst(place.isEmpty ? 0 : place.count + 1).split(separator: "/").dropLast()
                if isCompiled || inside.contains(where: { Self.figures.contains($0.lowercased()) }) { dropped.insert(index) }
            default: break
            }
        }
        files = files.enumerated().filter { !dropped.contains($0.offset) }.map(\.element)
    }

    // Exclude `standalone` class files (figures, not papers).
    private static func isMainTex(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = String(decoding: (try? handle.read(upToCount: 1 << 17)) ?? Data(), as: UTF8.self)
        guard let match = head.firstMatch(of: /(?m)^[^%\n]*\\documentclass\s*(?:\[[^\]]*\])?\s*\{([^}]*)\}/) else { return false }
        return match.1.trimmingCharacters(in: .whitespaces) != "standalone"
    }

    private final class Flag { var isSet = false }
}
