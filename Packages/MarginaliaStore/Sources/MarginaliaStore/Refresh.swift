import Foundation
import GRDB
import MarginaliaCore
import Synchronization

extension LibraryStore {
    enum Scope: Sendable {
        case all
        case some(Set<Spot>, categories: Set<Category>)
    }

    public func refresh() async throws { try await refresh(.all) }

    func refresh(_ scope: Scope) async throws {
        let ticket = state.withLock { $0.ticket += 1; return $0.ticket }
        do {
            let left = try await scanner.run { () -> Leftovers in
                if case .all = scope {
                    // Coalesce queued full refreshes superseded by a newer scan.
                    guard state.withLock({ if $0.scanned >= ticket { return false }; $0.scanned = $0.ticket; return true }) else { return Leftovers() }
                }
                return try scan(scope)
            }
            fetch(left.downloads)
            for (category, name) in left.copies { await settle { adopt(name, in: category) } }
            for spot in left.conflicts { await settle { settleConflicts(spot) } }
            if left.isWhole {
                await writer.run {
                    if left.checksBrief { settleBrief() }
                    settleBriefHold()
                    lookAgain(at: layout.brief)
                    lookAgain(at: layout.briefHold)
                    settlePrompts()
                    settleDigest()
                }
            }
            await meaning.update()
        } catch { throw AppFailure.from(error) }
    }

    private struct Leftovers: Sendable {
        var downloads: [URL] = []
        var copies: [(Category, String)] = []
        var conflicts: [Spot] = []
        var checksBrief = false
        var isWhole = false
    }

    private func settle(_ work: @Sendable () -> ItemID?) async {
        let (id, missing) = await writer.run { let id = work(); return (id, id.map(reindex) ?? []) }
        fetch(missing)
        if let id { announce(.items([id])) }
    }

    func changedOutside(_ paths: Set<String>?) {
        var spots: Set<Spot> = [], categories: Set<Category> = [], all = paths == nil, settingsChanged = false, briefTouched = false
        for path in paths ?? [] {
            guard let parts = relative(path) else { all = true; continue }
            guard let first = parts.first else { categories = Set(Category.allCases); continue }
            guard let category = Category.allCases.first(where: { $0.folderName == first }) else {
                let name = Layout.original(ofDuplicate: first) ?? first
                if name == layout.brief.lastPathComponent { briefTouched = true }
                if name == layout.settings.lastPathComponent || name == layout.readableDigest.lastPathComponent { settingsChanged = true }
                continue
            }
            if parts.count > 1, Layout.isValid(parts[1]) { spots.insert(Spot(id: parts[1], category: category)) } else { categories.insert(category) }
        }
        // No-op unless a conflict/duplicate exists, preventing feedback loops on local saves.
        if settingsChanged || briefTouched {
            Task(priority: .utility) { [weak self, settingsChanged] in
                await self?.writer.run { [weak self] in
                    guard let self else { return }
                    // Settle brief and hold together since each can unblock the other.
                    settleBrief()
                    settleBriefHold()
                    lookAgain(at: layout.brief)
                    lookAgain(at: layout.briefHold)
                    if settingsChanged { settlePrompts(); settleDigest() }
                }
            }
        }
        if spots.count > 200 { all = true }
        guard all || !spots.isEmpty || !categories.isEmpty else { return }
        let scope = all ? Scope.all : .some(spots, categories: categories)
        Task(priority: .utility) { [weak self] in try? await self?.refresh(scope) }
    }

    private func relative(_ path: String) -> [String]? {
        for root in [folder.path, folder.resolvingSymlinksInPath().path, "/private" + folder.path] where path.hasPrefix(root) {
            return path.dropFirst(root.count).split(separator: "/").map(String.init)
        }
        return nil
    }

    private func settleBrief() {
        // Wait for brief-hold to download before merging, since merging changes the brief hash.
        guard disk.info(layout.briefHold.path)?.isLocal != false else { return fetch([layout.briefHold]) }
        _ = settle(layout.brief, .notes, in: folder, Spot(id: "", category: .research))
    }

    // MARK: - Scanning

    private struct Found: Sendable { var spot: Spot; var contents: Disk.Contents }

    private func scan(_ scope: Scope) throws -> Leftovers {
        guard disk.names(in: folder.path) != nil, disk.exists(folder) else { throw AppFailure.folderMissing }
        state.withLock { if case .all = scope { $0.scans.whole += 1 } else { $0.scans.partial += 1 } }

        var left = Leftovers(), spots: [Spot] = [], gone: Set<ItemID> = []
        let known: [ItemID: Known]
        func list(_ category: Category) -> [Spot]? {
            disk.names(in: layout.folder(category).path)?.compactMap { name in
                if Layout.isValid(name) { return Spot(id: name, category: category) }
                if let original = Layout.original(ofDuplicate: name), Layout.isValid(original) { left.copies.append((category, name)) }
                return nil
            }
        }
        switch scope {
        case .all:
            known = try index.known()
            var unreadable: Set<Category> = []
            for category in Category.allCases { if let found = list(category) { spots += found } else { unreadable.insert(category) } }
            let linked = disk.names(in: layout.linked.path)?.filter(Layout.isValid).map { Spot(id: $0, category: .research, linked: true) }
            spots += linked ?? []
            // Preserve indexed entries for unreadable category folders.
            gone = Set(known.values.filter { $0.spot.linked ? linked != nil : !unreadable.contains($0.spot.category) }.map(\.spot.id))
        case .some(let some, let categories):
            var wanted = some
            if !categories.isEmpty {
                let everything = try index.known()
                for category in categories {
                    guard let found = list(category) else { continue }
                    let names = Set(found.map(\.id)), indexed = Set(everything.values.filter { $0.spot.category == category && !$0.spot.linked }.map(\.spot.id))
                    wanted.formUnion(names.symmetricDifference(indexed).map { Spot(id: $0, category: category) })
                }
            }
            known = try index.known(Set(wanted.map(\.id)))
            spots = wanted.filter { disk.exists(layout.folder($0)) }
            gone = Set(wanted.filter { spot in known[spot.id].map { $0.spot.category == spot.category && !$0.spot.linked } ?? false }.map(\.id))
        }

        var changed: [Found] = [], seen: Set<ItemID> = []
        // iCloud conflicts don't alter file mtime; check reported spots and do one full pass per launch.
        var checksConflicts = disk.cloud.isInCloud(folder)
        if checksConflicts, case .all = scope {
            checksConflicts = state.withLock { defer { $0.checkedConflicts = true }; return !$0.checkedConflicts }
            left.checksBrief = checksConflicts
        }
        let looked = parallelMap(spots) { [disk, layout] in disk.contents(of: layout.folder($0).path) }
        for (spot, contents) in zip(spots, looked) {
            guard let contents else { gone.remove(spot.id); continue }
            for name in contents.leftovers { removeLeftover(layout.folder(spot).appending(path: name)) }
            if !contents.duplicates.isEmpty || (checksConflicts && !spot.linked) { left.conflicts.append(spot) }
            guard let main = contents[.item] else { continue }
            guard seen.insert(spot.id).inserted else { continue }
            gone.remove(spot.id)
            let old = known[spot.id]
            guard old?.stamps != contents.stamps || old?.spot != spot else { continue }
            let missing = ItemFile.allCases.filter { file in
                guard let info = contents[file], !info.isLocal else { return false }
                return file != .source || old?.stamps[file.position] != info.stamp
            }
            left.downloads += missing.map { layout.file(spot, $0) }
            if !main.isLocal || (old != nil && missing.contains { $0 != .source }) { continue }
            changed.append(Found(spot: spot, contents: contents))
        }

        changed.sort { ($0.contents[.item]?.modified ?? .distantPast) > ($1.contents[.item]?.modified ?? .distantPast) }
        let batches = stride(from: 0, to: changed.count, by: 128).map { Array(changed[$0..<min($0 + 128, changed.count)]) }
        for batch in batches {
            let records = parallelMap(batch) { load($0.spot, $0.contents, known[$0.spot.id]) }.compactMap { $0 }
            let saved = try index.save(records) { disk.contents(of: layout.folder($0.spot).path)?.stamps == $0.stampsOnDisk }
            announce(batches.count > 1 ? .everything : .items(Set(saved)))
        }

        if !gone.isEmpty {
            let missing = gone.filter { id in known[id].map { !disk.exists(layout.file($0.spot, .item)) } ?? true }
            try index.remove(Array(missing))
            announce(missing.count > 100 ? .everything : .items(missing))
        }
        if changed.count > 500 { try? index.compact() }
        if case .all = scope { emptyTrash(); LibraryFolder.mark(folder); left.isWhole = true }
        return left
    }

    /// Uses uncoordinated reads for speed; safe because writers replace files atomically and `index.save` re-verifies stamps.
    private func load(_ spot: Spot, _ contents: Disk.Contents, _ old: Known?) -> Record? {
        func data(_ file: ItemFile) -> Data? {
            guard contents[file]?.isLocal == true else { return nil }
            return try? Data(contentsOf: layout.file(spot, file))
        }
        let parts = ItemFile.small.map(data)
        guard parts[0] != nil else { return nil }
        let (detail, isReadOnly) = Self.detail(spot, parts, title: old?.title, added: contents[.item]?.modified ?? .now)
        var stamps = contents.stamps
        for file in ItemFile.allCases where contents[file]?.isLocal == false { stamps[file.position] = old?.stamps[file.position] ?? 0 }
        let place = ItemFile.source.position
        var body: String?
        if stamps[place] != old?.stamps[place] ?? 0 { body = data(.source).map { SourceFile.parse(String(decoding: $0, as: UTF8.self)).markdown } ?? "" }
        return Record(spot: spot, detail: detail, stamps: stamps, stampsOnDisk: contents.stamps, body: body, isReadOnly: isReadOnly)
    }

    /// Runs on `writer`. Returns any dataless files that must be downloaded before reindexing.
    func reindex(_ id: ItemID) -> [URL] {
        guard let spot = try? find(id), let contents = disk.contents(of: layout.folder(spot).path) else { return [] }
        let old = try? index.known([id])[id]
        let missing = ItemFile.small.filter { contents[$0]?.isLocal == false }
        guard old == nil || missing.isEmpty else { return missing.map { layout.file(spot, $0) } }
        if let record = load(spot, contents, old) { _ = try? index.save([record]) }
        return []
    }

    // MARK: - Downloads

    /// Downloads dataless files in priority order (metadata before source text), capped at 8 concurrent downloads.
    func fetch(_ urls: [URL]) {
        let place = { (url: URL) in ItemFile(rawValue: url.lastPathComponent)?.position ?? 0 }
        let new = state.withLock { state in urls.filter { state.fetching.insert($0.path).inserted } }.sorted { place($0) < place($1) }
        guard !new.isEmpty else { return }
        Task(priority: .utility) { [weak self, disk] in
            await withTaskGroup(of: Void.self) { group in
                for (i, url) in new.enumerated() {
                    if i >= 8 { await group.next() }
                    group.addTask {
                        let arrived = (try? await disk.download([url])) != nil && disk.info(url.path)?.isLocal == true
                        guard let self else { return }
                        self.state.withLock { _ = $0.fetching.remove(url.path) }
                        if arrived { self.watcher.note(url) }
                    }
                }
            }
        }
    }

    // MARK: - Conflicts

    func settleConflicts(_ spot: Spot) -> ItemID? {
        let folder = layout.folder(spot)
        return ItemFile.allCases.reduce(false) { settle(layout.file(spot, $1), $1, in: folder, spot) || $0 } ? spot.id : nil
    }

    private func settle(_ url: URL, _ file: ItemFile, in folder: URL, _ spot: Spot) -> Bool {
        var changed = false
        if let info = disk.info(url.path), info.isLocal, !spot.linked {
            for conflict in disk.cloud.conflicts(url) {
                guard let other = try? conflict.read(), (try? combine(other, into: url, file, spot)) == true else { continue }
                changed = (try? conflict.resolve()) != nil || changed
            }
        }
        for name in disk.names(in: folder.path) ?? [] {
            guard let original = Layout.original(ofDuplicate: name), original == url.lastPathComponent || (file == .ai && original == ItemFile.summary) else { continue }
            let copy = folder.appending(path: name, directoryHint: .notDirectory)
            guard disk.info(copy.path)?.isLocal == true else { disk.cloud.requestDownload(copy); continue }
            if original == url.lastPathComponent {
                guard let other = try? Data(contentsOf: copy), (try? combine(other, into: url, file, spot)) == true else { continue }
            } else if (try? Data(contentsOf: copy)).map(GeneratedFile.isEdited) ?? true {
                changed = (try? discard(copy)) != nil || changed
                continue
            }
            changed = (try? disk.remove(copy)) != nil || changed
        }
        return changed
    }

    /// Merges `other` into `url`; returns `false` if a newer schema prevents safe removal of `other`.
    private func combine(_ other: Data, into url: URL, _ file: ItemFile, _ spot: Spot) throws -> Bool {
        var isSafe = true
        try disk.update(url) { data in
            guard let data else { return other }
            guard let merged = try Merge.data(file, data, other, in: spot) else { isSafe = false; return data }
            try keepLosers([data, other], of: url, against: merged, file, spot)
            if url == layout.brief { try moveHold(from: [data, other], to: merged) }
            return merged
        }
        return isSafe
    }

    /// Merges an iCloud duplicate item folder (`"<id> 2"`) back into `"<id>"`.
    private func adopt(_ name: String, in category: Category) -> ItemID? {
        guard let id = Layout.original(ofDuplicate: name) else { return nil }
        let spot = Spot(id: id, category: category)
        let copy = layout.folder(category).appending(path: name, directoryHint: .isDirectory), target = layout.folder(spot)
        guard let names = disk.names(in: copy.path), !names.isEmpty else { return nil }
        let files = names.filter { !$0.hasPrefix(".") }.map { copy.appending(path: $0, directoryHint: .notDirectory) }
        guard names.contains(ItemFile.item.rawValue), files.allSatisfy({ disk.info($0.path)?.isLocal == true }) else { files.forEach(disk.cloud.requestDownload); return nil }
        guard disk.exists(target) else { return (try? disk.move(copy, to: target)) != nil ? id : nil }
        for file in files {
            let destination = target.appending(path: file.lastPathComponent, directoryHint: .notDirectory)
            if let known = ItemFile(rawValue: file.lastPathComponent) {
                guard let other = try? Data(contentsOf: file), (try? combine(other, into: destination, known, spot)) == true else { return id }
            } else if !disk.exists(destination) {
                guard (try? disk.move(file, to: destination)) != nil else { return id }
            } else if file.lastPathComponent != ItemFile.summary, !FileManager.default.contentsEqual(atPath: file.path, andPath: destination.path) {
                let other = Layout.fileName("\(file.deletingPathExtension().lastPathComponent) (other device).\(file.pathExtension)")
                guard (try? disk.move(file, to: target.appending(path: other, directoryHint: .notDirectory))) != nil else { return id }
            }
        }
        try? discard(copy)
        return id
    }

    // MARK: - Cleanup

    private func removeLeftover(_ url: URL) {
        guard let info = disk.info(url.path), info.modified < .now.addingTimeInterval(-86_400) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Purges trash entries older than 30 days using the leading `YYYY-MM-DD` name prefix.
    private func emptyTrash() {
        let oldest = Date.now.addingTimeInterval(-30 * 86_400)
        for trash in [layout.trash, layout.linkedTrash] {
            for name in disk.names(in: trash.path) ?? [] {
                guard let date = try? Date(String(name.prefix(10)), strategy: .iso8601.year().month().day().dateSeparator(.dash)), date < oldest else { continue }
                try? disk.remove(trash.appending(path: name, directoryHint: .isDirectory), coordinated: trash == layout.trash)
            }
        }
    }
}
