import Foundation
import MarginaliaCore

/// Synced JSON settings in `.marginalia`: preserves newer schemas, backs up corrupt files, and never treats dataless placeholders as missing.
extension LibraryStore {
    struct Cached<T: Document>: Sendable where T: Sendable { var stamp: Int64; var value: T? }
    typealias CachePath<T: Document & Sendable> = WritableKeyPath<State, Cached<T>?> & Sendable

    func readSetting<T: Document & Sendable>(_ url: URL, _ cache: CachePath<T>, newer: AppFailure, damaged: AppFailure? = nil) async throws -> T? {
        let present: FileInfo?
        do { present = try disk.present(url) } catch { throw AppFailure.from(error) }
        guard let info = present else {
            guard disk.exists(folder) else { throw AppFailure.folderMissing }
            state.withLock { $0[keyPath: cache] = Cached(stamp: 0, value: nil) }
            return nil
        }
        let last = state.withLock { $0[keyPath: cache] }
        if let last, last.stamp == info.stamp { return last.value }
        do {
            try await fetchSetting(url)
            let stamp = disk.info(url.path)?.stamp ?? 0
            let value: T?
            switch Decoded<T>(try await disk.read([url])[0]) {
            case .missing: return nil
            case .current(let found), .newer(let found?): value = found
            case .newer(nil): throw newer
            // Return cached value on corruption unless `damaged` is specified; next write repairs and backs up the file.
            case .damaged: if let damaged { throw damaged }; value = last?.value
            }
            state.withLock { $0[keyPath: cache] = Cached(stamp: stamp, value: value) }
            return value
        } catch { throw AppFailure.from(error) }
    }

    /// Coordinated read-modify-write on `writer`; returning `nil` deletes the file. `after` runs on `writer` after caching.
    func writeSetting<T: Document & Sendable>(_ url: URL, _ cache: CachePath<T>, newer: AppFailure, after: @Sendable () throws -> Void = {},
                                              _ change: @Sendable (_ old: T?, _ lastRead: Cached<T>?) throws -> T?) async throws {
        do {
            try await fetchSetting(url)
            try await writer.run {
                guard disk.exists(folder) else { throw AppFailure.folderMissing }
                try FileManager.default.createDirectory(at: layout.settings, withIntermediateDirectories: true)
                let value: T? = try disk.write(url) { url in
                    let info = try disk.present(url)
                    guard info?.isLocal != false else { throw AppFailure.stillInCloud }
                    let old = info == nil ? nil : try Data(contentsOf: url), decoded = Decoded<T>(old)
                    guard !decoded.isNewer else { throw newer }
                    if decoded.isDamaged, let old { try setAside(old, url.lastPathComponent, in: layout.settings) }
                    let lastRead = state.withLock { $0[keyPath: cache] }
                    guard let new = try change(decoded.isDamaged ? lastRead?.value : decoded.value, lastRead) else {
                        if old != nil { try FileManager.default.removeItem(at: url) }
                        return nil
                    }
                    guard new != decoded.value else { return new }
                    let data = try new.data
                    try data.write(to: url, options: .atomic)
                    // Re-decode so cached value matches serialized precision (whole-second dates).
                    return Decoded<T>(data).value
                }
                state.withLock { $0[keyPath: cache] = Cached(stamp: disk.info(url.path)?.stamp ?? 0, value: value) }
                try after()
            }
        } catch { throw AppFailure.from(error) }
    }

    /// Waits up to `settingWait` for an iCloud download; leaves the download running if it times out.
    private func fetchSetting(_ url: URL) async throws {
        guard disk.info(url.path)?.isLocal == false else { return }
        let arrived = await within(options.settingWait) { [disk] in (try? await disk.download([url])) != nil }
        guard arrived == true, disk.info(url.path)?.isLocal != false else { throw AppFailure.stillInCloud }
    }

    /// Runs on `writer`. Merges conflict versions and duplicate copies, backing up any version where `drops` is true.
    func settleSetting<T: Document>(_ url: URL, newer: AppFailure, drops: (T, T) -> Bool = { _, _ in false }, _ merge: ([(file: T, date: Date)]) -> T) -> Bool {
        let copies = copies(of: url), conflicts = conflicts(of: url)
        guard !copies.isEmpty || !conflicts.isEmpty else { return false }
        // Wait until all versions are local since mtimes break ties and merging updates them.
        let away = (copies + [url]).filter { disk.info($0.path)?.isLocal == false }
        guard away.isEmpty else { away.forEach(disk.cloud.requestDownload); return false }
        do {
            let others = try conflicts.map { (try $0.read(), $0.modified) } + copies.map { (try Data(contentsOf: $0), disk.info($0.path)?.modified ?? .distantPast) }
            try disk.update(url) { current in
                let all = (current.map { [($0, disk.info(url.path)?.modified ?? .distantPast)] } ?? []) + others
                var readable: [(file: T, date: Date)] = []
                for (data, date) in all {
                    switch Decoded<T>(data) {
                    case .current(let file): readable.append((file, date))
                    case .newer: throw newer
                    case .damaged, .missing: try setAside(data, url.lastPathComponent, in: layout.settings)
                    }
                }
                guard !readable.isEmpty else { return current }
                let merged = merge(readable)
                for (file, _) in readable where drops(file, merged) { try setAside(file.data, url.lastPathComponent, in: layout.settings, as: "replaced") }
                return try merged.data
            }
            for conflict in conflicts { try conflict.resolve() }
            for copy in copies { try disk.remove(copy) }
            return true
        } catch { return false } // Retry on next refresh.
    }

    func copies(of url: URL) -> [URL] {
        let folder = url.deletingLastPathComponent()
        return (disk.names(in: folder.path) ?? []).filter { Layout.original(ofDuplicate: $0) == url.lastPathComponent }
            .map { folder.appending(path: $0, directoryHint: .notDirectory) }
    }
    func conflicts(of url: URL) -> [Cloud.Conflict] {
        disk.exists(url) && disk.cloud.isInCloud(folder) ? disk.cloud.conflicts(url) : []
    }
}
