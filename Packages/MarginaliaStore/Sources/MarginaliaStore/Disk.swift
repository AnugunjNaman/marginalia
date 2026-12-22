import Foundation
import MarginaliaCore
import Synchronization

/// Serial actor backed by a dedicated dispatch queue so blocking I/O stays off the cooperative thread pool.
actor Worker {
    private let queue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    init(_ label: String, qos: DispatchQoS = .userInitiated) { queue = DispatchSerialQueue(label: "marginalia." + label, qos: qos) }
    func run<T: Sendable>(_ work: @Sendable () throws -> T) rethrows -> T { try work() }
}

func offPool<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { done in
        DispatchQueue.global(qos: .userInitiated).async { done.resume(with: Result { try work() }) }
    }
}

func parallelMap<A: Sendable, B: Sendable>(_ items: [A], _ transform: @Sendable (A) -> B) -> [B] {
    let results = Mutex([B?](repeating: nil, count: items.count))
    DispatchQueue.concurrentPerform(iterations: items.count) { i in
        let value = autoreleasepool { transform(items[i]) }
        results.withLock { $0[i] = value }
    }
    return results.withLock { $0.map { $0! } }
}

struct FileInfo: Sendable {
    /// Combined size and mtime hash; 0 means missing.
    var stamp: Int64
    var size: Int64
    var onDisk: Int64
    var modified: Date
    var isLocal: Bool
}

/// Injectable iCloud Drive operations for testing.
struct Cloud: Sendable {
    struct Conflict: Sendable {
        var read: @Sendable () throws -> Data
        var resolve: @Sendable () throws -> Void
        var modified = Date.distantPast
    }
    var isPlaceholder: @Sendable (_ path: String, _ flags: UInt32) -> Bool = { _, flags in flags & UInt32(SF_DATALESS) != 0 }
    var isInCloud: @Sendable (URL) -> Bool = { FileManager.default.isUbiquitousItem(at: $0) }
    var requestDownload: @Sendable (URL) -> Void = { try? FileManager.default.startDownloadingUbiquitousItem(at: $0) }
    var waitForDownload: @Sendable (URL) async throws -> Void = { try await Cloud.coordinatedDownload($0) }
    var isUploaded: @Sendable (URL) -> Bool = { url in
        var url = url
        url.removeAllCachedResourceValues()
        let values = try? url.resourceValues(forKeys: [.ubiquitousItemIsUploadedKey, .ubiquitousItemIsUploadingKey, .ubiquitousItemHasUnresolvedConflictsKey])
        return values?.ubiquitousItemIsUploaded == true && values?.ubiquitousItemIsUploading != true
            && values?.ubiquitousItemHasUnresolvedConflicts != true
    }
    var evict: @Sendable (URL) throws -> Void = { try FileManager.default.evictUbiquitousItem(at: $0) }
    var conflicts: @Sendable (URL) -> [Conflict] = { url in
        (NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []).map { version in
            nonisolated(unsafe) let version = version
            return Conflict(read: { try Data(contentsOf: version.url) }, resolve: { version.isResolved = true; try version.remove() },
                            modified: version.modificationDate ?? .distantPast)
        }
    }

    private static func coordinatedDownload(_ url: URL) async throws {
        nonisolated(unsafe) let coordinator = NSFileCoordinator()
        let intent = NSFileAccessIntent.readingIntent(with: url, options: .withoutChanges)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                coordinator.coordinate(with: [intent], queue: Disk.queue) { error in
                    if let error { return done.resume(throwing: error) }
                    // Reading 1 byte forces materialization if coordination granted access to a dataless placeholder.
                    done.resume(with: Result { let file = try FileHandle(forReadingFrom: intent.url); defer { try? file.close() }; _ = try file.read(upToCount: 1) })
                }
            }
        } onCancel: { coordinator.cancel() }
    }
}

/// Coordinated atomic file I/O. Non-async methods block.
struct Disk: Sendable {
    static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "marginalia.read"
        queue.maxConcurrentOperationCount = 4
        return queue
    }()

    let watcher: Watcher?
    var cloud = Cloud()

    // MARK: - Metadata

    func info(_ path: String) -> FileInfo? {
        var status = stat()
        if lstat(path, &status) == 0 { return info(status, path) }
        return hasOldPlaceholder(path) ? FileInfo(stamp: 1, size: 0, onDisk: 0, modified: .distantPast, isLocal: false) : nil
    }

    private func info(_ s: stat, _ path: @autoclosure () -> String) -> FileInfo {
        let nanoseconds = Int64(s.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(s.st_mtimespec.tv_nsec)
        let stamp = nanoseconds ^ (Int64(s.st_size) &* 0x9E37_79B9_7F4A_7C1)
        return FileInfo(stamp: stamp == 0 ? 2 : stamp, size: Int64(s.st_size), onDisk: Int64(s.st_blocks) * 512,
                        modified: Date(timeIntervalSince1970: Double(nanoseconds) / 1e9), isLocal: !cloud.isPlaceholder(path(), s.st_flags))
    }

    /// Checks for legacy `.name.icloud` placeholders.
    private func hasOldPlaceholder(_ path: String) -> Bool {
        guard let slash = path.lastIndex(of: "/") else { return false }
        return access(path[...slash] + "." + path[path.index(after: slash)...] + ".icloud", F_OK) == 0
    }

    func exists(_ url: URL) -> Bool { info(url.path) != nil }

    /// Returns `nil` only for ENOENT/ENOTDIR; throws on other stat errors.
    func present(_ url: URL) throws -> FileInfo? {
        errno = 0
        if let info = info(url.path) { return info }
        var status = stat()
        guard lstat(url.path, &status) != 0, errno != ENOENT, errno != ENOTDIR else { return info(url.path) }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    /// Returns `nil` on read/permission errors (distinguished from `[]` for empty or missing directories).
    func names(in path: String) -> [String]? {
        errno = 0
        guard let directory = opendir(path) else { return errno == ENOENT ? [] : nil }
        defer { closedir(directory) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else { return errno == 0 ? names : nil }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self) }
            if name != ".", name != ".." { names.append(name) }
        }
    }

    struct Contents: Sendable {
        var files = [FileInfo?](repeating: nil, count: ItemFile.allCases.count)
        var duplicates: [String] = []
        var leftovers: [String] = []
        var stamps: [Int64] { files.map { $0?.stamp ?? 0 } }
        subscript(file: ItemFile) -> FileInfo? { files[file.position] }
    }

    func contents(of folder: String) -> Contents? {
        guard let names = names(in: folder) else { return nil }
        var contents = Contents()
        for name in names {
            var known = ItemFile(rawValue: name)
            if known == nil, name.hasPrefix("."), name.hasSuffix(".icloud") { known = ItemFile(rawValue: String(name.dropFirst().dropLast(7))) }
            if let known {
                contents.files[known.position] = info(folder + "/" + known.rawValue)
            } else if name.hasPrefix(Self.incoming) {
                contents.leftovers.append(name)
            } else if let original = Layout.original(ofDuplicate: name), ItemFile(rawValue: original) != nil || original == ItemFile.summary {
                contents.duplicates.append(name)
            }
        }
        return contents
    }

    // MARK: - Reading

    func read(_ urls: [URL], coordinated: Bool = true) async throws -> [Data?] {
        let present = try urls.map { try present($0) != nil }
        let found = zip(urls, present).filter(\.1).map(\.0)
        guard !found.isEmpty else { return urls.map { _ in nil } }
        let load: @Sendable ([URL]) throws -> [Data?] = { try $0.map { url in
            do { return try Data(contentsOf: url) } catch CocoaError.fileReadNoSuchFile { return nil }
        } }
        var data: [Data?]
        if coordinated {
            let intents = found.map { NSFileAccessIntent.readingIntent(with: $0, options: .withoutChanges) }
            data = try await withCheckedThrowingContinuation { done in
                NSFileCoordinator(filePresenter: watcher).coordinate(with: intents, queue: Self.queue) { error in
                    done.resume(with: Result { if let error { throw error }; return try load(intents.map(\.url)) })
                }
            }
        } else {
            data = try await offPool { try load(found) }
        }
        return present.map { $0 ? data.removeFirst() : nil }
    }

    func download(_ urls: [URL]) async throws {
        let missing = urls.filter { info($0.path)?.isLocal == false }
        missing.forEach(cloud.requestDownload)
        for url in missing { try await cloud.waitForDownload(url) }
    }

    // MARK: - Writing

    static let incoming = ".incoming-"

    func write<T>(_ url: URL, _ options: NSFileCoordinator.WritingOptions = [], coordinated: Bool = true, _ body: (URL) throws -> T) throws -> T {
        guard coordinated else { return try body(url) }
        var failure: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator(filePresenter: watcher).coordinate(writingItemAt: url, options: options, error: &failure) { url in
            result = Result { try body(url) }
        }
        if let failure { throw failure }
        return try result!.get()
    }

    /// Coordinated read-modify-write; throws `stillInCloud` for dataless files. Returns whether bytes changed.
    @discardableResult
    func update(_ url: URL, coordinated: Bool = true, _ change: (Data?) throws -> Data?) throws -> Bool {
        try write(url, coordinated: coordinated) { url in
            let info = try present(url)
            guard info?.isLocal != false else { throw AppFailure.stillInCloud }
            let old = info == nil ? nil : try Data(contentsOf: url)
            guard let new = try change(old), new != old else { return false }
            try new.write(to: url, options: .atomic)
            return true
        }
    }

    /// Stages `file` in the destination directory (`.nosync`) before atomic `rename`; calls `keep` if replacing different existing content.
    func moveIn(_ file: URL, to destination: URL, coordinated: Bool = true, keep: (URL) throws -> Void) throws {
        let staged = destination.deletingLastPathComponent().appending(path: Self.incoming + UUID().uuidString + ".nosync")
        do {
            try FileManager.default.moveItem(at: file, to: staged)
            if let old = info(destination.path), !old.isLocal || !FileManager.default.contentsEqual(atPath: staged.path, andPath: destination.path) { try keep(destination) }
            try write(destination, coordinated: coordinated) { url in
                guard rename(staged.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
        } catch {
            // Restore source file on failure.
            try? FileManager.default.moveItem(at: staged, to: file)
            throw error
        }
    }

    func move(_ source: URL, to destination: URL) throws {
        var failure: NSError?
        var result: Result<Void, Error>?
        let coordinator = NSFileCoordinator(filePresenter: watcher)
        coordinator.coordinate(writingItemAt: source, options: .forMoving, writingItemAt: destination, options: .forReplacing, error: &failure) { from, to in
            result = Result { try FileManager.default.moveItem(at: from, to: to) }
            if case .success = result { coordinator.item(at: from, didMoveTo: to) }
        }
        if let failure { throw failure }
        try result!.get()
    }

    func remove(_ url: URL, coordinated: Bool = true) throws {
        try write(url, .forDeleting, coordinated: coordinated) { url in
            do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile {}
        }
    }
}

extension AppFailure {
    static let notInLibrary = AppFailure(.notFound, "This item is no longer in the library.")
    static let folderMissing = AppFailure(.notFound, "Marginalia can't find the Research folder. Check that iCloud Drive is on, or choose the folder again in Settings.")
    static let stillInCloud = AppFailure(.offline, "This file is still in iCloud. It will open once this device is online.")
    static let newerVersion = AppFailure(.other, "This item was saved by a newer version of Marginalia. Update the app on this device to change it.")

    static func from(_ error: Error) -> Error {
        if error is AppFailure || error is CancellationError { return error }
        let error = error as NSError
        let codes = [error, error.userInfo[NSUnderlyingErrorKey] as? NSError].compactMap { $0 }
        if codes.contains(where: { $0.code == NSFileWriteOutOfSpaceError || ($0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOSPC)) }) {
            return AppFailure(.other, "There isn't enough free space to save this. Free some up and try again.")
        }
        if codes.contains(where: { $0.code == NSFileReadNoPermissionError || $0.code == NSFileWriteNoPermissionError
            || ($0.domain == NSPOSIXErrorDomain && [Int(EPERM), Int(EACCES)].contains($0.code)) }) {
            return AppFailure(.other, "Marginalia isn't allowed to use the Research folder. Choose it again in Settings.")
        }
        if codes.contains(where: { (NSUbiquitousFileErrorMinimum...NSUbiquitousFileErrorMaximum).contains($0.code) || $0.domain == NSURLErrorDomain
            || ($0.domain == NSPOSIXErrorDomain && [Int(ETIMEDOUT), Int(ENETDOWN), Int(ENETUNREACH), Int(EDEADLK)].contains($0.code)) }) { return stillInCloud }
        if error.domain == NSCocoaErrorDomain, error.code == NSUserCancelledError { return AppFailure(.temporary, "The file was busy. Try again.") }
        return AppFailure(.other, "The file couldn't be saved or opened: \(error.localizedDescription)")
    }
}
