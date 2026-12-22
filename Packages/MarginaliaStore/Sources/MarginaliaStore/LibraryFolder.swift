import Foundation
import MarginaliaCore
import Synchronization

public enum LibraryFolder {
    public static let name = "Research"

    #if os(macOS)
    /// Default iCloud Drive location; parent directory does not exist when iCloud Drive is disabled.
    public static var defaultURL: URL {
        URL.homeDirectory.appending(path: "Library/Mobile Documents/com~apple~CloudDocs/\(name)", directoryHint: .isDirectory)
    }
    #endif

    private static let accessed = Mutex<URL?>(nil)
    /// `bookmark` targets the user-picked folder (holding the security scope); `inside` is the child library folder name if nested.
    private struct Place { let bookmark = "library.folder.bookmark", path = "library.folder.path", inside = "library.folder.inside" }

    @discardableResult
    public static func create(at url: URL) throws -> URL {
        let files = FileManager.default
        // On iOS the parent of a picked folder isn't visible, so accept an existing target without checking its parent.
        guard files.fileExists(atPath: url.path) || files.fileExists(atPath: url.deletingLastPathComponent().path) else {
            throw AppFailure(.notFound, "iCloud Drive isn't available on this device. Turn it on in System Settings, or choose another folder.")
        }
        do {
            for category in Category.allCases {
                try files.createDirectory(at: url.appending(path: category.folderName, directoryHint: .isDirectory), withIntermediateDirectories: true)
            }
        } catch { throw AppFailure.from(error) }
        mark(url)
        return url
    }

    /// Marker file distinguishing a Marginalia library from an arbitrary "Research" folder.
    static func mark(_ url: URL) {
        let folder = url.appending(path: ".marginalia", directoryHint: .isDirectory), file = folder.appending(path: "library.json", directoryHint: .notDirectory)
        guard !FileManager.default.fileExists(atPath: file.path), !FileManager.default.fileExists(atPath: folder.appending(path: ".library.json.icloud").path) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try? Data("{\n  \"schema\" : 1\n}\n".utf8).write(to: file, options: .atomic)
    }
    #if os(macOS)
    @discardableResult public static func create() throws -> URL { try create(at: defaultURL) }
    #endif

    public static func library(in picked: URL) -> URL {
        let isLibrary = picked.lastPathComponent == name || FileManager.default.fileExists(atPath: picked.appending(path: ".marginalia").path)
        return isLibrary ? picked : picked.appending(path: name, directoryHint: .isDirectory)
    }

    public static func choose(_ picked: URL, defaults: UserDefaults = .standard) throws -> URL {
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        let folder = try create(at: library(in: picked))
        try remember(picked, library: folder, defaults: defaults)
        guard let resolved = resolve(defaults: defaults) else { throw AppFailure.folderMissing }
        return resolved
    }

    private static func remember(_ picked: URL, library: URL, defaults: UserDefaults) throws {
        do { defaults.set(try picked.bookmarkData(), forKey: Place().bookmark) } catch { throw AppFailure.from(error) }
        defaults.set(picked == library ? nil : library.lastPathComponent, forKey: Place().inside)
        defaults.set(library.path, forKey: Place().path)
    }

    public static func resolve(defaults: UserDefaults = .standard) -> URL? {
        var folder: URL?
        if let data = defaults.data(forKey: Place().bookmark) {
            var isStale = false
            if let picked = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &isStale) {
                open(picked)
                let library = defaults.string(forKey: Place().inside).map { picked.appending(path: $0, directoryHint: .isDirectory) } ?? picked
                if isStale { try? remember(picked, library: library, defaults: defaults) }
                folder = library
            }
        }
        #if os(macOS)
        folder = folder ?? defaults.string(forKey: Place().path).map { URL(filePath: $0, directoryHint: .isDirectory) } ?? defaultURL
        #endif
        guard let folder, FileManager.default.fileExists(atPath: folder.path) else { return nil }
        return folder
    }

    private static func open(_ folder: URL) {
        accessed.withLock { current in
            guard current != folder else { return }
            current?.stopAccessingSecurityScopedResource()
            current = folder.startAccessingSecurityScopedResource() ? folder : nil
        }
    }
    public static func stopAccess() {
        accessed.withLock { $0?.stopAccessingSecurityScopedResource(); $0 = nil }
    }
    public static func forget(defaults: UserDefaults = .standard) {
        stopAccess()
        for key in [Place().bookmark, Place().path, Place().inside] { defaults.removeObject(forKey: key) }
    }
}
