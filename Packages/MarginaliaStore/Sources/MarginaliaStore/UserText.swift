import Foundation
import MarginaliaCore
import Synchronization

extension LibraryStore {
    // MARK: - Brief

    /// Returns `""` only if the file does not exist; throws if dataless or unreadable.
    public func brief() async throws -> String {
        let url = layout.brief
        do {
            guard let info = try disk.present(url) else {
                guard disk.exists(folder) else { throw AppFailure.folderMissing }
                wasRead(url, 1)
                return ""
            }
            if !info.isLocal { try await fetchBrief() }
            // Capture stamp before read so concurrent modifications still trigger an announcement.
            let saves = state.withLock { $0.noteSaves }, stamp = stamp(of: url)
            guard let data = try await disk.read([url])[0] else { throw AppFailure.stillInCloud }
            let text = String(decoding: data, as: UTF8.self)
            state.withLock { if $0.noteSaves == saves { $0.briefTrail = $0.briefTrail ?? NotesTrail(text); $0.briefTrail?.read(text) } }
            wasRead(url, stamp)
            return text
        } catch {
            wasNotRead(url)
            throw AppFailure.from(error)
        }
    }

    public func saveBrief(_ text: String, basedOn: String? = nil) async throws {
        do {
            if try disk.present(layout.brief)?.isLocal == false { try await fetchBrief() }
            try await writer.run {
                guard disk.exists(folder) else { throw AppFailure.folderMissing }
                var trail = state.withLock { $0.briefTrail }, isMerged = false
                try disk.update(layout.brief) { data in
                    let old = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                    let saved = NotesTrail.save(text, over: old, basedOn: basedOn, &trail)
                    isMerged = saved != text
                    if let data, Data(saved.utf8) != data, Merge.isDamaged(.notes, data, in: Spot(id: "", category: .research)) {
                        try setAside(data, layout.brief.lastPathComponent, in: folder)
                    }
                    // Carry over any hold if unreviewed remote text was merged in.
                    if isMerged, let data { try moveHold(from: [data], to: Data(saved.utf8)) }
                    return data == nil && saved.isEmpty ? nil : Data(saved.utf8)
                }
                state.withLock { $0.briefTrail = trail; $0.noteSaves += 1 }
                isKnown(layout.brief)
                // Notify UI so it picks up the merged remote text.
                if isMerged { announce(.everything) }
            }
        } catch { throw AppFailure.from(error) }
    }

    private func fetchBrief() async throws {
        let url = layout.brief
        let arrived = await within(options.settingWait) { [disk, weak self] in
            guard (try? await disk.download([url])) != nil, disk.info(url.path)?.isLocal == true else { return false }
            self?.watcher.note(url)
            return true
        }
        guard arrived == true else { throw AppFailure.stillInCloud }
    }

    // MARK: - Brief hold

    /// Hash of a brief held back from AI requests; throws if unreadable so callers fail closed.
    public func heldBrief() async throws -> String? {
        let url = layout.briefHold
        do {
            let hold = try await readSetting(url, \.briefHold, newer: .newerBriefHold, damaged: .damagedBriefHold)
            wasRead(url, state.withLock { $0.briefHold.flatMap { $0.stamp == 0 ? nil : $0.stamp } } ?? 1)
            return hold?.hash
        } catch let error as AppFailure where error == .damagedBriefHold {
            // Fail closed on corrupt hold file: hold the current brief hash to repair it.
            let hash = Coding.hash(try await brief())
            try await holdBrief(hash)
            return hash
        } catch {
            wasNotRead(url)
            throw error
        }
    }

    public func holdBrief(_ hash: String?) async throws {
        try await writeSetting(layout.briefHold, \.briefHold, newer: .newerBriefHold, after: { isKnown(layout.briefHold) }) { _, _ in hash.map(BriefHold.init) }
    }

    /// Runs on `writer`. Transfers an active hold to the merged brief hash.
    func moveHold(from versions: [Data], to merged: Data) throws {
        let hash = { (data: Data) in Coding.hash(String(decoding: data, as: UTF8.self)) }
        guard disk.info(layout.briefHold.path)?.isLocal == true, case .current(let hold) = Decoded<BriefHold>(try Data(contentsOf: layout.briefHold)),
              versions.contains(where: { hash($0) == hold.hash }), hash(merged) != hold.hash else { return }
        // Write hold before the brief so a crash fails closed.
        try disk.update(layout.briefHold) { _ in try BriefHold(hash: hash(merged)).data }
        isKnown(layout.briefHold)
    }

    func settleBriefHold() {
        guard disk.info(layout.brief.path)?.isLocal != false else { return }
        _ = settleSetting(layout.briefHold, newer: .newerBriefHold) { (versions: [(file: BriefHold, date: Date)]) -> BriefHold in
            let current = (try? Data(contentsOf: layout.brief)).map { Coding.hash(String(decoding: $0, as: UTF8.self)) }
            return versions.first { $0.file.hash == current }?.file ?? versions.max { ($0.date, $0.file.hash) < ($1.date, $1.file.hash) }!.file
        }
    }

    private func stamp(of url: URL) -> Int64 { disk.info(url.path)?.stamp ?? 1 }
    private func isKnown(_ url: URL) { let stamp = stamp(of: url); state.withLock { $0.known[url] = stamp } }

    private func wasRead(_ url: URL, _ stamp: Int64) {
        let isNews = state.withLock { state in
            if state.known[url] == nil { state.known[url] = stamp }
            return state.known[url] != stamp
        }
        if isNews { lookAgain(at: url) }
    }

    /// Records 0 for transient/cloud errors so recovery triggers an announcement; records current stamp for persistent local errors.
    private func wasNotRead(_ url: URL) {
        let isHere = disk.info(url.path)?.isLocal == true && access(url.path, R_OK) == 0, stamp = stamp(of: url)
        state.withLock { $0.known[url] = isHere ? stamp : 0 }
    }

    /// Announces `.everything` if `url`'s stamp changed since last read/write.
    func lookAgain(at url: URL) {
        let info = disk.info(url.path)
        if let info, !info.isLocal { return fetch([url]) }
        // Don't announce unreadable files to avoid retry loops.
        guard info == nil ? disk.exists(folder) : access(url.path, R_OK) == 0 else { return }
        let now = info?.stamp ?? 1
        let isNews = state.withLock { state in
            // Ignore files nobody has read yet.
            guard let known = state.known[url], known != now else { return false }
            state.known[url] = now
            return true
        }
        if isNews { announce(.everything) }
    }

    // MARK: - Carry over

    /// Idempotently merges notes and user metadata from `old` into `new`, removing source files.
    public func carryOver(from old: ItemID, to new: ItemID) async throws {
        guard old != new else { return }
        do {
            guard let source = try await offPool({ try self.find(old) }) else { return }
            guard let target = try await offPool({ try self.find(new) }) else { throw AppFailure.notInLibrary }
            let files: [ItemFile] = [.notes, .user]
            try await disk.download([source, target].flatMap { spot in files.map { layout.file(spot, $0) } })
            let moved = try await writer.run {
                var moved = false
                for file in files {
                    let from = layout.file(source, file), to = layout.file(target, file)
                    guard try disk.present(from) != nil else { continue }
                    guard disk.exists(layout.file(target, .item)) else { throw AppFailure.notInLibrary }
                    let theirs = try Data(contentsOf: from)
                    try disk.update(to, coordinated: !target.linked) { data in
                        guard let mine = data else { return theirs }
                        guard let both = try Self.carry(theirs, onto: mine, file, target) else { throw AppFailure.newerVersion }
                        try keepLosers([mine, theirs], of: to, against: both, file, target)
                        return both
                    }
                    try disk.remove(from, coordinated: !source.linked)
                    moved = true
                }
                guard moved else { return false }
                state.withLock { $0.notes[old] = nil }
                _ = reindex(old)
                _ = reindex(new)
                return true
            }
            if moved { announce(.items([old, new])); await meaning.update() }
        } catch { throw AppFailure.from(error) }
    }

    private static func carry(_ theirs: Data, onto mine: Data, _ file: ItemFile, _ spot: Spot) throws -> Data? {
        guard file == .notes else { return try Merge.data(file, mine, theirs, in: spot) }
        let text = String(decoding: mine, as: UTF8.self), old = String(decoding: theirs, as: UTF8.self)
        return text.isBlank ? theirs : Data(Merge.keep(old, in: text).utf8)
    }

    // MARK: - Device values

    public func deviceValue(_ key: String) async -> String? { device[key] }
    public func setDeviceValue(_ value: String?, for key: String) async { await writer.run { device.set(value, for: key) } }
}

struct BriefHold: Document {
    static var supported: Int { 1 }
    var schema = 1
    var hash: String
    init(hash: String) { self.hash = hash }
}

extension AppFailure {
    static let newerBriefHold = AppFailure(.other, "Your research brief was marked as private by a newer version of Marginalia. Update the app on this device to change that.")
    static let damagedBriefHold = AppFailure(.unreadable, "Marginalia can't tell whether your research brief may be sent. Open the brief and save it again.")
}

/// Local device key-value store kept separate from SQLite so index rebuilds preserve it.
final class DeviceValues: Sendable {
    private let file: URL
    private let values: Mutex<[String: String]>

    init(_ file: URL) {
        self.file = file
        values = Mutex((try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:])
    }

    subscript(key: String) -> String? { values.withLock { $0[key] } }

    /// Must be called on `writer` to serialize disk writes.
    func set(_ value: String?, for key: String) {
        let changed: [String: String]? = values.withLock { values in
            guard values[key] != value else { return nil }
            values[key] = value
            return values
        }
        if let changed { try? Coding.encoder().encode(changed).write(to: file, options: .atomic) }
    }
}
