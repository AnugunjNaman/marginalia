import Foundation
import MarginaliaCore

public final class SourceReader: SourceReading {
    private let fetcher: Fetcher
    private let resolver: Resolver
    private let arxiv: ArxivClient
    private let tweets: TweetClient
    private let useWebView: Bool
    /// Caches full readings fetched during `metadata(for:)` so `text(for:)` avoids refetching.
    private let recent = RecentReadings()

    public convenience init(session: URLSession? = nil) {
        self.init(session: session ?? Fetcher.defaultSession(), gate: .shared, useWebView: true)
    }

    init(session: URLSession, gate: ArxivGate, useWebView: Bool) {
        fetcher = Fetcher(session: session)
        resolver = Resolver(fetcher: fetcher)
        arxiv = ArxivClient(fetcher: fetcher, gate: gate)
        tweets = TweetClient(fetcher: fetcher, resolver: resolver)
        self.useWebView = useWebView
    }

    public func resolve(_ url: URL) async throws -> URL { try await resolver.resolve(url) }

    @concurrent public func metadata(for link: Link) async throws -> SourceMetadata {
        switch link {
        case .arxiv(let id, let version):
            let metadata = try await arxiv.entry(id: id, version: version).metadata
            await recent.put(SourceText(markdown: metadata.abstract ?? "", kind: .abstractOnly, metadata: metadata), for: link)
            return metadata
        case .tweet, .web:
            let text = try await read(link)
            await recent.put(text, for: link)
            return text.metadata ?? SourceMetadata(title: link.placeholderTitle)
        }
    }

    @concurrent public func text(for link: Link) async throws -> SourceText {
        if case .arxiv(let id, let version) = link { return try await paper(id: id, version: version, link: link) }
        if let ready = await recent.take(link) { return ready }
        return try await read(link)
    }

    @concurrent public func pdf(for link: Link) async throws -> URL {
        let url: URL
        switch link {
        case .arxiv(let id, let version): url = Self.arxivPDF(id, version)
        case .web(let link): url = link
        case .tweet: throw AppFailure(.notFound, "Posts on X have no PDF.")
        }
        let file = try await fetcher.download(url, accept: "application/pdf")
        guard Fetched.startsWithPDFMark(file.file.url) else {
            throw AppFailure(.unreadable, "\(Fetcher.host(url)) sent something that isn’t a PDF.")
        }
        return try Self.named(file.file, "pdf")
    }

    @concurrent public func image(at url: URL) async throws -> Data {
        guard ["http", "https"].contains(url.scheme?.lowercased()) else { throw AppFailure(.other, "Only http and https links can be opened.") }
        let (data, response) = try await fetcher.data(url, accept: "image/*", limit: Fetcher.imageLimit)
        guard response.mimeType?.lowercased().hasPrefix("image/") == true, !data.isEmpty else {
            throw AppFailure(.unreadable, "The picture on \(Fetcher.host(url)) couldn’t be read.")
        }
        return data
    }

    @concurrent public func searchArxiv(_ query: String, limit: Int) async throws -> [Reference] {
        try await arxiv.search(query, limit: limit).map(\.reference)
    }

    @concurrent public func arxivEntries(ids: [String]) async throws -> [Reference] {
        try await arxiv.entries(ids: ids).map(\.reference)
    }

    @concurrent public func text(ofFile url: URL) async throws -> SourceText { try LocalFile.read(url) }

    private static func arxivPDF(_ id: String, _ version: Int?) -> URL {
        URL(string: "https://arxiv.org/pdf/\(id)" + (version.map { "v\($0)" } ?? ""))!
    }

    /// Fallback order: arXiv HTML -> ar5iv -> PDF text -> abstract.
    private func paper(id: String, version: Int?, link: Link) async throws -> SourceText {
        let suffix = version.map { "v\($0)" } ?? ""
        var failures: [AppFailure] = []
        for (address, kind) in [("https://arxiv.org/html/\(id)\(suffix)", SourceKind.arxivHTML), ("https://ar5iv.labs.arxiv.org/html/\(id)", .ar5iv)] {
            do {
                let page = try await fetcher.download(URL(string: address)!, accept: "text/html")
                // ar5iv redirects missing HTML conversions back to arxiv.org/abs.
                guard page.url.host() == URL(string: address)!.host(), page.url.path().hasPrefix("/html/") else { continue }
                if let text = try? PaperPage.read(Data(contentsOf: page.file.url, options: .mappedIfSafe), kind: kind) { return text }
            } catch let failure as AppFailure {
                if failure.kind == .offline { throw failure }
                failures.append(failure)
            }
        }
        do {
            let pdf = try await fetcher.download(Self.arxivPDF(id, version), accept: "application/pdf")
            let text = try PDFText.read(pdf.file.url)
            // Trim title/authors above Abstract (already supplied by arXiv API).
            let start = text.markdown.prefix(2000).firstRange(of: "## Abstract\n")?.lowerBound ?? text.markdown.startIndex
            return SourceText(markdown: String(text.markdown[start...]), kind: .pdfText, bibliography: text.bibliography, pdf: try Self.named(pdf.file, "pdf"))
        } catch let failure as AppFailure {
            if failure.kind == .offline { throw failure }
            failures.append(failure)
        }
        // Propagate transient errors rather than silently degrading to abstract-only.
        if let busy = failures.first(where: { $0.kind == .temporary }) { throw busy }
        if let known = await recent.take(link), !known.markdown.isEmpty { return known.asAbstract }
        let metadata = try await arxiv.entry(id: id, version: version).metadata
        guard let abstract = metadata.abstract else { throw AppFailure(.unreadable, "arXiv has no readable text for this paper.") }
        return SourceText(markdown: abstract, kind: .abstractOnly, metadata: metadata).asAbstract
    }

    private func read(_ link: Link) async throws -> SourceText {
        switch link {
        case .tweet(let id, let handle):
            let post = try await tweets.read(id: id, handle: handle)
            return SourceText(markdown: post.markdown, kind: .fxTwitter, metadata: post.metadata)
        case .web(let url): return try await article(url, placeholder: link.placeholderTitle)
        case .arxiv: return try await text(for: link)
        }
    }

    private func article(_ url: URL, placeholder: String) async throws -> SourceText {
        let page = try await fetcher.download(url)
        let host = Fetcher.host(page.url)
        if page.isPDF {
            let pdf = try PDFText.read(page.file.url)
            return SourceText(markdown: pdf.markdown, kind: .pdfText, bibliography: pdf.bibliography,
                              metadata: SourceMetadata(title: pdf.title ?? placeholder, authors: pdf.authors, siteName: host), pdf: try Self.named(page.file, "pdf"))
        }
        let data = try Data(contentsOf: page.file.url, options: .mappedIfSafe)
        if page.mime == "text/plain" || page.mime == "text/markdown" {
            let (title, text) = LocalFile.markdown(String(decoding: PageText.utf8(data, charset: page.charset), as: UTF8.self))
            guard !text.isEmpty else { throw AppFailure(.unreadable, "The page on \(host) is empty.") }
            return SourceText(markdown: text, kind: .article, metadata: SourceMetadata(title: title ?? placeholder, siteName: host))
        }
        guard page.mime.contains("html") || page.mime.contains("xml") || page.mime.isEmpty else {
            throw AppFailure(.unreadable, "This link opens a file (\(page.mime)), not an article.")
        }

        let light = try ArticlePage.read(data, url: page.url, charset: page.charset)
        var best = light
        var kind = SourceKind.article
        var webFailure: (any Error)?
        if useWebView, light.looksUnrendered || light.words < 80 {
            do {
                let rendered = try await PageRenderer.render(page.url)
                var reading = try ArticlePage.read(rendered.html, url: rendered.url, rendered: true)
                // Drop generic site-wide description when SPA changed the title.
                if reading.metadata.abstract == light.metadata.abstract, reading.metadata.title != light.metadata.title { reading.metadata.abstract = nil }
                if reading.words > light.words { best = reading; kind = .webView }
            } catch is CancellationError { throw CancellationError() } catch { webFailure = error }
        }
        guard best.words >= 25, !(best.looksUnrendered && best.words < 60) else {
            if let failure = webFailure as? AppFailure, [.temporary, .offline, .unreadable].contains(failure.kind) { throw failure }
            throw AppFailure(.unreadable, "No readable text was found on \(host). The page may need a login, or hold only pictures or video.")
        }
        if best.metadata.title.isEmpty { best.metadata.title = placeholder }
        return SourceText(markdown: best.markdown, kind: kind, bibliography: best.bibliography, metadata: best.metadata)
    }

    private static func named(_ file: TemporaryFile, _ pathExtension: String) throws -> URL {
        let source = file.keep()
        let target = FileManager.default.temporaryDirectory.appending(path: "marginalia-\(UUID().uuidString).\(pathExtension)")
        do { try FileManager.default.moveItem(at: source, to: target) } catch {
            throw AppFailure(.other, "The download couldn’t be saved. Check that there is free space on this device.")
        }
        return target
    }
}

private extension SourceText {
    var asAbstract: SourceText {
        var copy = self
        if !copy.markdown.hasPrefix("## ") { copy.markdown = "## Abstract\n\n" + copy.markdown }
        return copy
    }
}

/// Short-lived single-use cache for recently fetched readings.
private actor RecentReadings {
    private var entries: [(link: Link, text: SourceText, at: ContinuousClock.Instant)] = []

    func put(_ text: SourceText, for link: Link) {
        remove { $0.link == link || .now - $0.at > .seconds(600) }
        entries.append((link, text, .now))
        if entries.count > 4 { let oldest = entries[0].link; remove { $0.link == oldest } }
    }

    func take(_ link: Link) -> SourceText? {
        guard let index = entries.firstIndex(where: { $0.link == link }) else { return nil }
        let entry = entries.remove(at: index)
        if let pdf = entry.text.pdf, !FileManager.default.fileExists(atPath: pdf.path) { return nil }
        return .now - entry.at < .seconds(600) ? entry.text : nil
    }

    private func remove(where matches: ((link: Link, text: SourceText, at: ContinuousClock.Instant)) -> Bool) {
        // Clean up unclaimed temporary PDF files on eviction.
        for entry in entries where matches(entry) { if let pdf = entry.text.pdf { try? FileManager.default.removeItem(at: pdf) } }
        entries.removeAll(where: matches)
    }
}
