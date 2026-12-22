import Foundation
import MarginaliaCore

extension Coordinator {
    // MARK: - Adding

    func addLinks(_ text: String, at date: Date, level: Scheduler.Level) async throws -> [AddResult] {
        let found = Self.links(in: text)
        guard !found.isEmpty else { throw AppFailure(.other, "That doesn't look like a link.") }
        let links = await concurrently(found) { await self.followed($0) }
        var results: [AddResult] = []
        for link in links where !results.contains(where: { $0.id == link.itemID }) {
            // Offset timestamps by 1s to preserve pasted order.
            results.append(try await file(link, at: date.addingTimeInterval(-Double(results.count)), level: level))
        }
        return results
    }

    // One link per line; single-line input may include surrounding text.
    static func links(in text: String) -> [Link] {
        let lines = text.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isBlank }
        guard lines.count > 1 else { return Link.first(in: text).map { [$0] } ?? [] }
        let found = lines.map { ($0, Link.first(in: $0)) }
        let areAllLinks = found.allSatisfy { $0.1 != nil }
        return found.compactMap { line, link in
            // In mixed prose, require an explicit scheme to avoid matching strings like "v2.0".
            if case .web = link, !areAllLinks, !line.contains("://") { return nil }
            return link
        }
    }

    private func followed(_ link: Link) async -> Link {
        guard case .web(let url) = link, Link.isShortener(url),
              let target = try? await limited(4, clock, { [sources] in try await sources.resolve(url) }) else { return link }
        return Link(target.absoluteString) ?? link
    }

    func file(_ link: Link, at date: Date, level: Scheduler.Level, title: String? = nil, authors: [String] = [],
              from origin: ItemID? = nil) async throws -> AddResult {
        let id = link.itemID
        return try await lock.run(id) {
            if await self.store.exists(id) {
                if let origin { try await self.connect(id, to: origin) }
                if let item = try? await self.store.detail(id)?.item, await !self.scheduler.isBusy(id) {
                    let hasFailed = item.stages.values.contains { $0.status == .failed }
                    if hasFailed { try await self.retryUnlocked(id) } else { await self.dispatch(item, level: level) }
                }
                return AddResult(id: id, category: link.category, existed: true)
            }
            var stages: [Stage] = [.metadata, .text, .summary, .relevance]
            if link.category == .arxiv || Self.isPDF(link.url) { stages.append(.pdf) }
            let pending = StageState(.pending, device: self.device, at: self.clock.now())
            let item = Item(id: id, category: link.category, url: link.url, title: title?.nonBlank ?? link.placeholderTitle, authors: authors,
                            addedAt: date, updatedAt: self.clock.now(), stages: Dictionary(uniqueKeysWithValues: stages.map { ($0, pending) }),
                            linkedItemIDs: origin.map { [$0] } ?? [])
            try await self.store.create(item)
            await self.changed([id])
            await self.dispatch(item, level: level)
            return AddResult(id: id, category: link.category, existed: false)
        }
    }

    /// Adds a one-way link from `id` to `other`.
    func connect(_ id: ItemID, to other: ItemID) async throws {
        guard id != other, let item = try await store.detail(id)?.item, !item.linkedItemIDs.contains(other) else { return }
        try await store.updateItem(id) { if !$0.linkedItemIDs.contains(other) { $0.linkedItemIDs.append(other) } }
        changed([id])
    }

    static func isPDF(_ url: URL) -> Bool { url.pathExtension.lowercased() == "pdf" }

    // MARK: - Pipeline

    func runLink(_ item: Item, _ ticket: Ticket) async throws {
        guard let link = item.url.flatMap({ Link($0.absoluteString) }) else { return }
        try await readMetadata(link, ticket)
        // arXiv PDFs download in parallel; for other links, readText may yield a PDF directly.
        let isPaper = link.category == .arxiv
        async let early: Void = isPaper ? savePDF(link, ticket) : ()
        async let photos: Void = savePhotos(ticket)
        let spare = try await readText(link, ticket)
        async let late: Void = isPaper ? () : savePDF(link, ticket, spare: spare)
        try await summarize(ticket)
        try await judge(ticket)
        _ = try await (early, late, photos)
        if isPaper, let spare { try await savePDF(link, ticket, spare: spare) }
    }

    private func readMetadata(_ link: Link, _ ticket: Ticket) async throws {
        guard isReady(.metadata, try await current(ticket).item) else { return }
        try await perform(.metadata, ticket, limit: 120) { [sources] in
            try await sources.metadata(for: link)
        } save: { found in
            if let tweet = found.tweet {
                // Persist tweet metadata before filing its linked items.
                try await self.update(ticket) { $0.merge(found, placeholder: link.placeholderTitle, isBest: true) }
                try await self.fileLinks(in: tweet, ticket)
            }
            return { item in
                // Don't overwrite blog metadata already extracted from the page body.
                let hasRead = link.category == .blogs && item.stages[.text]?.status == .done
                item.merge(found, placeholder: link.placeholderTitle, isBest: !hasRead)
            }
        }
    }

    private func readText(_ link: Link, _ ticket: Ticket) async throws -> URL? {
        var item = try await current(ticket).item
        // Re-run text extraction if stage is marked done but text file is missing.
        if item.stages[.text]?.status == .done, isReady(.summary, item), (try? await store.text(item.id)) == nil {
            item = try await update(ticket) { $0.stages[.text] = StageState(.pending) }
        }
        guard isReady(.text, item) else { return nil }
        var pdf: URL?
        try await perform(.text, ticket, limit: 300, discard: { Self.discard($0.pdf) }) { [sources] in
            try await sources.text(for: link)
        } save: { text in
            pdf = text.pdf
            guard !text.markdown.isBlank else { throw AppFailure(.unreadable, "No readable text was found on this page.") }
            try await self.write(ticket) { try await $0.saveText(ticket.id, text) }
            let words = text.wordCount
            return { item in
                item.sourceKind = text.kind
                item.wordCount = words
                // Invalidate abstract-only summary now that full text is available.
                if item.stages[.summary]?.status == .done {
                    for stage in [Stage.summary, .relevance] { item.stages[stage] = StageState(.pending) }
                }
                guard let found = text.metadata else { return }
                item.merge(found, placeholder: link.placeholderTitle, isBest: link.category == .blogs)
                // Clear non-retryable metadata failure if page extraction yielded a title.
                if let state = item.stages[.metadata], state.status == .failed, state.failure?.retriesAutomatically != true, found.title.nonBlank != nil {
                    item.stages[.metadata] = StageState(.done)
                }
            }
        }
        return pdf
    }

    private func savePDF(_ link: Link, _ ticket: Ticket, spare: URL? = nil) async throws {
        let item = try await current(ticket).item
        if let spare {
            if item.stages[.pdf]?.status == .done { return Self.discard(spare) }
            try await attachPDF(spare, ticket)
            try await update(ticket) { [device, now = clock.now()] in $0.stages[.pdf] = StageState(.done, device: device, at: now) }
            return
        }
        guard isReady(.pdf, item) else { return }
        try await perform(.pdf, ticket, limit: 900, discard: { Self.discard($0) }) { [sources] in
            try await sources.pdf(for: link)
        } save: { file in
            try await self.attachPDF(file, ticket)
            return { _ in }
        }
    }

    private func attachPDF(_ file: URL, _ ticket: Ticket) async throws {
        let detail = try await current(ticket)
        let name = detail.item.attachments.first { $0.kind == .pdf }?.fileName ?? FileName.make(detail.item.title, "pdf")
        do { try await write(ticket) { _ = try await $0.attach(file, to: ticket.id, as: name, kind: .pdf) } }
        catch { Self.discard(file); throw error }
    }

    static func discard(_ file: URL?) { if let file { try? FileManager.default.removeItem(at: file) } }

    func summarize(_ ticket: Ticket) async throws {
        var detail = try await current(ticket)
        if detail.item.stages[.summary]?.status == .done, detail.ai.summary == nil, isReady(.relevance, detail.item) {
            detail.item = try await update(ticket) { $0.stages[.summary] = StageState(.pending) }
        }
        let item = detail.item, title = detail.title, saved = detail.ai.summary
        guard isReady(.summary, item) else { return }
        guard await ai.maySend(item) else { return try await skip(.summary, ticket, AIGate.refusal.message) }
        let gate = PartialGate(hub, ticket.id)
        defer { gate.close() }
        try await perform(.summary, ticket, limit: 3600, isSaved: { Self.isSaved(saved?.provenance, since: $0) }) { [ai, store] in
            var text = item.stages[.text]?.status == .done ? try await store.text(ticket.id) : nil
            if text == nil, let abstract = item.abstract?.nonBlank { text = SourceText(markdown: abstract, kind: .abstractOnly) }
            guard let text, !text.markdown.isBlank else { throw AppFailure(.unreadable, "There is no text to summarize.") }
            return try await ai.summarize(item, title: title, text: text) { gate.send(.partialSummary(ticket.id, $0)) }
        } save: { summary in
            gate.close()
            try await self.write(ticket) { try await $0.updateAI(ticket.id) { $0.summary = summary } }
            return { _ in }
        }
    }

    func judge(_ ticket: Ticket) async throws {
        let detail = try await current(ticket)
        let item = detail.item, title = detail.title, saved = detail.ai.relevance
        guard isReady(.relevance, item) else { return }
        let brief: String, isHeld: Bool
        do { (brief, isHeld) = try await readBrief() } catch let failure as AppFailure {
            return try await fail(.relevance, ticket, failure, attempts: item.stages[.relevance]?.attempts ?? 0)
        }
        guard !brief.isBlank else { return try await skip(.relevance, ticket, "Add your research brief to see how this could help your work.") }
        guard !isHeld else { return try await waitForBrief(ticket) }
        guard await ai.maySend(item) else { return try await skip(.relevance, ticket, AIGate.refusal.message) }
        try await perform(.relevance, ticket, limit: 3600, isSaved: { Self.isSaved(saved?.provenance, since: $0) }) { [ai, contexts] in
            guard let summary = detail.ai.summary else { throw AppFailure(.unreadable, "There is no summary to compare with your research.") }
            let context = await contexts.relevance(for: detail, summary: summary, brief: brief)
            return try await ai.relevance(item, title: title, summary: summary, context: context)
        } save: { relevance in
            try await self.write(ticket) { try await $0.updateAI(ticket.id) { $0.relevance = relevance } }
            return { _ in }
        }
    }

    // Compare whole seconds since persisted dates truncate sub-second precision.
    static func isSaved(_ provenance: Provenance?, since start: Date) -> Bool {
        guard let provenance else { return false }
        return provenance.at.timeIntervalSince1970.rounded(.down) >= start.timeIntervalSince1970.rounded(.down)
    }

    // MARK: - Tweets

    private func fileLinks(in tweet: TweetInfo, _ ticket: Ticket) async throws {
        let parent = try await current(ticket).item
        var filed = 0
        for url in tweet.links where filed < 5 {
            guard let first = Link(url.absoluteString) else { continue }
            let link = await followed(first)
            guard TweetLinks.isWorthFiling(link), link.itemID != parent.id else { continue }
            filed += 1
            // Skip previously linked IDs so deleted items aren't re-added.
            guard !parent.linkedItemIDs.contains(link.itemID) else { continue }
            try Task.checkCancellation()
            guard let child = try? await file(link, at: clock.now(), level: .normal, from: parent.id) else { continue }
            try await update(ticket) { if !$0.linkedItemIDs.contains(child.id) { $0.linkedItemIDs.append(child.id) } }
        }
    }

    // Best-effort photo caching; failures never fail the tweet.
    private func savePhotos(_ ticket: Ticket) async throws {
        guard let posts = try await current(ticket).item.tweet?.posts else { return }
        var left = 12 - posts.reduce(0) { $0 + $1.imageFiles.count }
        var number = 12 - left
        for post in posts where post.imageFiles.isEmpty {
            let urls = Array(post.mediaURLs.filter(TweetLinks.isPhoto).prefix(max(0, left)))
            guard !urls.isEmpty else { continue }
            left -= urls.count
            let images = await concurrently(urls) { [sources, clock] url in try? await limited(60, clock) { try await sources.image(at: url) } }
            var names: [String] = []
            for case let data? in images where !data.isEmpty {
                number += 1
                let name = "Photo \(number).\(FileName.imageExtension(data))"
                let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
                do {
                    try data.write(to: file)
                    names.append(try await write(ticket) { try await $0.attach(file, to: ticket.id, as: name, kind: .image) }.fileName)
                } catch {
                    Self.discard(file)
                    if error is CancellationError { throw error }
                }
            }
            if !names.isEmpty {
                try await update(ticket) { [names] item in
                    if let index = item.tweet?.posts.firstIndex(where: { $0.id == post.id }) { item.tweet?.posts[index].imageFiles = names }
                }
            }
        }
    }
}

enum TweetLinks {
    private static let ignored: Set = [
        "x.com", "twitter.com", "t.co", "youtube.com", "youtu.be", "tiktok.com", "instagram.com", "facebook.com", "fb.com", "threads.net",
        "threads.com", "linkedin.com", "bsky.app", "t.me", "discord.gg", "discord.com", "twitch.tv", "linktr.ee", "bento.me", "about.me",
        "apps.apple.com", "itunes.apple.com", "testflight.apple.com", "play.google.com", "chromewebstore.google.com",
        "amzn.to", "etsy.com", "gumroad.com", "ebay.com", "patreon.com", "ko-fi.com", "buymeacoffee.com", "buy.stripe.com",
    ]
    // Single-segment paths on these hosts are user/org profiles, not articles.
    private static let profileHosts: Set = ["github.com", "gitlab.com", "huggingface.co", "medium.com", "kaggle.com", "scholar.google.com"]

    static func isWorthFiling(_ link: Link) -> Bool {
        switch link {
        case .arxiv: return true
        case .tweet: return false
        case .web(let url):
            let host = (url.host()?.lowercased() ?? "").replacing(/^(www|m|mobile)\./, with: "")
            if ignored.contains(host) || ignored.contains(where: { host.hasSuffix("." + $0) }) { return false }
            if host.contains(/^(shop|store)\./) || host.contains(/(^|\.)amazon\.[a-z.]+$/) || host.hasSuffix(".myshopify.com") { return false }
            let parts = url.pathComponents.filter { $0 != "/" }
            if parts.count == 1, parts[0].hasPrefix("@") { return false }
            return !(profileHosts.contains(host) && parts.count <= 1)
        }
    }

    static func isPhoto(_ url: URL) -> Bool {
        let type = url.pathExtension.lowercased().prefix { $0 != ":" } // e.g. "photo.jpg:large"
        if type.isEmpty { return url.host()?.lowercased() == "pbs.twimg.com" }
        return ["jpg", "jpeg", "png", "webp", "gif", "heic"].contains(String(type))
    }
}

enum FileName {
    static func make(_ title: String, _ type: String) -> String {
        var name = title.replacing(/[\/\\:*?"<>|\p{Cc}]+/, with: " ").replacing(/\s+/, with: " ")
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        while name.utf8.count > 180 { name.removeLast() }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return (name.isEmpty ? "Paper" : name) + "." + type
    }

    static func imageExtension(_ data: Data) -> String {
        switch Array(data.prefix(4)) {
        case [0x89, 0x50, 0x4E, 0x47]: "png"
        case [0x47, 0x49, 0x46, 0x38]: "gif"
        case [0x52, 0x49, 0x46, 0x46]: "webp"
        default: "jpg"
        }
    }
}

extension Item {
    /// Overwrites existing fields when `isBest` is true; otherwise only fills missing values.
    mutating func merge(_ new: SourceMetadata, placeholder: String, isBest: Bool) {
        if let better = new.title.nonBlank?.trimmed, better != placeholder, isBest || title == placeholder { title = better }
        if !new.authors.isEmpty, isBest || authors.isEmpty { authors = new.authors }
        if let date = new.publishedAt, isBest || publishedAt == nil { publishedAt = date }
        if let text = new.abstract?.nonBlank, isBest || abstract == nil { abstract = text }
        if let name = new.siteName?.nonBlank, isBest || siteName == nil { siteName = name }
        if let info = new.arxiv, isBest || arxiv == nil { arxiv = info }
        if var info = new.tweet, isBest || tweet == nil {
            for index in info.posts.indices where info.posts[index].imageFiles.isEmpty {
                info.posts[index].imageFiles = tweet?.posts.first { $0.id == info.posts[index].id }?.imageFiles ?? []
            }
            tweet = info
        }
    }
}
