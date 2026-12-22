import Foundation
import MarginaliaCore
import SwiftSoup

enum ArticlePage {
    struct Reading: Sendable {
        var markdown: String
        var bibliography: [String]
        var metadata: SourceMetadata
        var looksUnrendered: Bool
        var words: Int
    }

    /// Set `rendered` when HTML came from a web view, so live DOM beats stale `<head>` tags.
    static func read(_ data: Data, url: URL, charset: String? = nil, rendered: Bool = false) throws -> Reading {
        let trimmed = HTMLTrimmer.page(PageText.utf8(data, charset: charset))
        let document = try SwiftSoup.parse(Data(trimmed.html), url.absoluteString)
        guard let body = document.body() else { throw AppFailure(.unreadable, "The page is empty.") }
        var base = url
        if let href = document.head()?.descendants(["base"]).first?.attribute("href"), let given = URL(string: href, relativeTo: url)?.absoluteURL { base = given }

        var facts = PageFacts(document, url: url, rendered: rendered)
        var scorer = ArticleScorer(body)
        let root = scorer.articleRoot()
        let dialect = MarkdownWriter.Dialect.web(base: base, texInText: trimmed.hasTeXScript)
        var blocks = MarkdownWriter.markdown(root, dialect, skipping: scorer.junk)
        if facts.title.isEmpty, let heading = blocks.prefix(5).first(where: { $0.hasPrefix("## ") }) { facts.title = String(heading.dropFirst(3)) }
        if facts.publishedAt == nil {
            // Prefer an exact path date, then a date line on the page, then a month-only path date.
            let path = PageDate.inPath(url), line = PageDate.nearTop(of: blocks)
            facts.publishedAt = path?.exact == true ? path?.date : line ?? path?.date
        }
        tidy(&blocks, title: facts.title, site: facts.siteName ?? "")
        let bibliography = References.section(from: &blocks)
        let markdown = blocks.joined(separator: "\n\n")
        let words = markdown.wordCount
        let head = markdown.prefix(600).lowercased()
        let asksForScript = words < 250 && head.contains("javascript") && head.contains(/enable|requires?|must|turn on|need/)
        return Reading(markdown: markdown, bibliography: bibliography, metadata: facts.metadata, looksUnrendered: asksForScript || (words < 250 && data.count > 20_000 && scorer.isAppShell), words: words)
    }

    static func tidy(_ blocks: inout [String], title: String, site: String) {
        let title = title.lettersOnly, site = site.lettersOnly
        // Drop lone numeric counters (likes, comments, footnote badges).
        blocks.removeAll { $0.count < 5 && $0.allSatisfy(\.isNumber) }
        for index in blocks.indices.prefix(6).reversed() {
            let words = blocks[index].replacing(/\[([^\]]*)\]\([^)]*\)/) { $0.1 }.lettersOnly
            if words == title || words == site || (blocks[index].hasPrefix("#") && words.count > 12 && title.hasPrefix(words)) { blocks.remove(at: index) }
        }
        if let end = blocks.indices.dropFirst(blocks.count / 3).first(where: { isEnd(blocks[$0]) }) { blocks.removeSubrange(end...) }
        let lead = blocks.prefix(while: isLabel).count
        if lead >= 3, lead < blocks.count { blocks.removeFirst(lead) }
        let tail = blocks.reversed().prefix(while: isLabel).count
        if tail >= 3, tail < blocks.count { blocks.removeLast(tail) }
        while let last = blocks.last, last.count < 60 && (last.lettersOnly.isEmpty || last.hasPrefix("#")) || last.wholeMatch(of: /\[[^\]]{1,40}\]\(\S+\)/) != nil { blocks.removeLast() }
    }
}

extension ArticlePage {
    private static func isEnd(_ block: String) -> Bool {
        guard block.count < 80 else { return false }
        let text = block.replacing("*", with: "")
        if text.wholeMatch(of: /(?i)(?:#+\s*)?(?:related|recommended|similar|more|other|latest|recent|popular)\s(?:posts?|articles?|reading|stories|content|from\s.*)(?:\s+from\s.*)?:?/) != nil { return true }
        return text.wholeMatch(of: /(?i)#+\s*(?:read next|keep reading|up next|you might also (?:like|enjoy).*|leave a (?:reply|comment).*|comments?|\d+ comments?|discussion about this post|share this.*|subscribe.*|sign up.*|ready for more\?|responses?)\s*:?/) != nil
    }

    private static func isLabel(_ block: String) -> Bool {
        if block.isListBlock || block.contains("```") || ["#", ">", "|", "$"].contains(where: block.hasPrefix) { return false }
        let text = block.replacing(/\[([^\]]*)\]\([^)]*\)/) { $0.1 }.replacing("*", with: "").trimmingCharacters(in: .whitespaces)
        return text.count < 60 && !(text.last.map { ".!?:;”\"$".contains($0) } ?? false)
    }
}

// MARK: - Article Scoring

struct ArticleScorer {
    private struct Weight { var text = 0, link = 0, prose = 0 }

    private let body: Element
    private var weights: [ObjectIdentifier: Weight] = [:]
    private(set) var junk: Set<ObjectIdentifier> = []
    private var total = Weight()
    private var runText = 0, runLink = 0

    init(_ body: Element) {
        self.body = body
        measure(body, inLink: false)
        closeRun()
        weights[ObjectIdentifier(body)] = total
        markJunk(body)
        // Re-score after pruning junk so long comment threads cannot outweigh the article.
        weights = [:]; total = Weight()
        measure(body, inLink: false)
        closeRun()
        weights[ObjectIdentifier(body)] = total
    }

    var isAppShell: Bool { total.prose < 1200 }

    private mutating func closeRun() {
        total.text += runText
        total.link += runLink
        if runText >= 40, runLink * 2 < runText { total.prose += runText }
        runText = 0; runLink = 0
    }

    private mutating func measure(_ element: Element, inLink: Bool) {
        for node in element.getChildNodes() {
            if let text = node as? TextNode {
                let count = text.getWholeTextUTF8().reduce(0) { $0 + ($1 > 32 && $1 & 0xC0 != 0x80 ? 1 : 0) }
                runText += count
                if inLink { runLink += count }
                continue
            }
            guard let child = node as? Element, !junk.contains(ObjectIdentifier(child)) else { continue }
            let tag = child.tagNameNormal()
            if Self.neverText.contains(tag) || child.isHidden { continue }
            if tag == "br" { continue }
            let isBlock = (MarkdownWriter.blockTags.contains(tag) || Self.moreBlocks.contains(tag) || tag.contains("-")) && !child.isInlineBox
            guard isBlock else { measure(child, inLink: inLink || tag == "a"); continue }
            closeRun()
            let before = total
            measure(child, inLink: inLink)
            closeRun()
            weights[ObjectIdentifier(child)] = Weight(text: total.text - before.text, link: total.link - before.link, prose: total.prose - before.prose)
        }
    }

    private static let neverText: Set<String> = ["script", "style", "noscript", "svg", "nav", "button", "select", "option", "input", "textarea", "dialog", "head"]
    private static let moreBlocks: Set<String> = ["main", "td", "th", "tr", "tbody", "thead", "center", "address", "form", "body", "hgroup", "figcaption", "dt", "dd"]

    private static let junkWords: Set<String> = [
        "nav", "navbar", "navigation", "menu", "sidebar", "breadcrumb", "breadcrumbs", "comments", "disqus", "share", "sharing", "sharedaddy",
        "social", "related", "relatedposts", "recommended", "recommendations", "newsletter", "subscribe", "subscription", "signup", "cookie", "cookies", "consent",
        "popup", "modal", "promo", "advert", "advertisement", "ad", "ads", "sponsor", "sponsored", "pagination", "pager", "toc", "tableofcontents", "footer",
        "toolbar", "paywall", "masthead", "upvote", "reactions", "webmentions", "backlinks", "skip", "sr", "screenreader",
    ]
    private static let bylineWords: Set<String> = ["byline", "author", "authors", "avatar", "meta", "metadata", "date", "published", "timestamp", "readtime", "reading", "tags", "copyright"]

    private mutating func markJunk(_ element: Element) {
        let whole = max(total.prose, 1)
        for child in element.childElements {
            let id = ObjectIdentifier(child), tag = child.tagNameNormal()
            let weight = weights[id] ?? Weight()
            let role = child.attribute("role")
            if ["nav", "aside", "form"].contains(tag) || ["navigation", "complementary", "contentinfo", "search", "dialog", "menu", "banner"].contains(role)
                || (tag == "footer" && !child.isInside(["blockquote", "figure"])) {
                // Keep asides with real prose (sidenotes) and forms wrapping the whole page.
                if weight.prose * 4 < whole, tag != "aside" || weight.link * 3 > weight.text || weight.prose == 0 { junk.insert(id); continue }
            }
            let words = child.nameWords
            if !words.isEmpty, tag != "article", tag != "main", !["h1", "h2", "h3", "code", "pre", "math"].contains(tag) {
                if !words.isDisjoint(with: Self.junkWords), weight.prose * 4 < whole, !holdsArticle(child) { junk.insert(id); continue }
                if !words.isDisjoint(with: Self.bylineWords), tag != "a", MarkdownWriter.blockTags.contains(tag) || tag == "time", weight.text < 160, weight.prose < 80 { junk.insert(id); continue }
            }
            // Table of contents: list composed almost entirely of fragment links.
            if ["ul", "ol", "div"].contains(tag), weight.text > 0, weight.link * 10 >= weight.text * 7 {
                let links = child.descendants(["a"])
                if links.count >= 3, links.allSatisfy({ $0.attribute("href").contains("#") }) { junk.insert(id); continue }
            }
            markJunk(child)
        }
    }

    /// Protects article containers when a large comment thread dominates page prose.
    private func holdsArticle(_ element: Element) -> Bool {
        func matches(_ element: Element) -> Bool {
            let name = (element.attribute("class") + " " + element.id()).lowercased().filter { $0.isLetter || $0 == " " }
            return ["postcontent", "articlebody", "articlecontent", "entrycontent", "postbody", "storybody", "blogcontent", "markdownbody"].contains(where: name.contains)
        }
        func search(_ element: Element) -> Bool {
            guard (weights[ObjectIdentifier(element)]?.prose ?? 0) > 800 else { return false }
            return matches(element) || element.childElements.contains(where: search)
        }
        return search(element)
    }

    mutating func articleRoot() -> Element {
        func prose(_ element: Element) -> Int { weights[ObjectIdentifier(element)]?.prose ?? 0 }
        var root = body
        var marked: [Element] = []
        collect(body) { marked.append($0) }
        // Require >50% of page prose since blog listings and comments also use <article>.
        if let best = marked.max(by: { prose($0) < prose($1) }), prose(best) * 2 > total.prose { root = best }
        while true {
            let current = prose(root)
            guard current > 0, let child = root.childElements.first(where: { !junk.contains(ObjectIdentifier($0)) && prose($0) * 100 >= current * 97 }),
                  !["p", "ul", "ol", "table", "blockquote", "pre", "figure", "tr", "li"].contains(child.tagNameNormal()) else { return root }
            root = child
        }
    }

    private func collect(_ element: Element, _ found: (Element) -> Void) {
        for child in element.childElements where !junk.contains(ObjectIdentifier(child)) {
            if ["article", "main"].contains(child.tagNameNormal()) || child.attribute("role") == "main" || child.attribute("itemprop") == "articleBody" { found(child) }
            collect(child, found)
        }
    }
}

private extension Element {
    func isInside(_ tags: Set<String>) -> Bool {
        var node = parent()
        while let current = node { if tags.contains(current.tagNameNormal()) { return true }; node = current.parent() }
        return false
    }

    /// "SocialShare-module__box" → social, share, module, box.
    var nameWords: Set<String> {
        // Skip Tailwind/utility variant classes (e.g. "toc-visible:md:grid-cols-10").
        let name = attribute("class").split(separator: " ").filter { !$0.contains(where: { ":[(/!".contains($0) }) }.joined(separator: " ") + " " + id()
        guard name.count > 1 else { return [] }
        var words: Set<String> = []
        var word = ""
        var wasLower = false
        for c in name.unicodeScalars {
            let isLetter = (c.value | 32) >= 97 && (c.value | 32) <= 122
            let isUpper = c.value >= 65 && c.value <= 90
            if !isLetter || (isUpper && wasLower) { if !word.isEmpty { words.insert(word); word = "" } }
            if isLetter { word.unicodeScalars.append(Unicode.Scalar(c.value | 32)!) }
            wasLower = isLetter && !isUpper
        }
        if !word.isEmpty { words.insert(word) }
        return words
    }
}

extension StringProtocol {
    var lettersOnly: String { String(String.UnicodeScalarView(unicodeScalars.filter { $0.properties.isAlphabetic || $0.properties.numericType != nil })).lowercased() }
}

// MARK: - Metadata

struct PageFacts {
    var title = ""
    var authors: [String] = []
    var publishedAt: Date?
    var updatedAt: Date?
    var siteName: String?
    var summary: String?

    var metadata: SourceMetadata {
        SourceMetadata(title: title, authors: authors, publishedAt: publishedAt, updatedAt: updatedAt, abstract: summary, siteName: siteName)
    }

    init(_ document: Document, url: URL, rendered: Bool) {
        var meta: [String: [String]] = [:]
        for tag in document.descendants(["meta"]) {
            let content = tag.attribute("content").collapsed
            guard !content.isEmpty else { continue }
            for key in ["property", "name", "itemprop"] {
                let name = tag.attribute(key).lowercased()
                if !name.isEmpty { meta[name, default: []].append(content) }
            }
        }
        func first(_ names: String...) -> String? { names.lazy.compactMap { meta[$0]?.first }.first }

        let ld = LinkedData(document)
        let pageTitle = ((try? document.title()) ?? "").collapsed
        let headings = document.descendants(["h1"]).map { MarkdownWriter.inline($0, .web(base: url, texInText: false)).collapsed }.filter { !$0.isEmpty }
        let host = (url.host() ?? "").replacing(/^www\./, with: "")

        siteName = first("og:site_name") ?? first("citation_journal_title")
        // Prefer metadata titles that match an <h1> or <title>; og:title is sometimes the site name.
        let stated = [ld.headline, first("og:title"), first("citation_title"), first("twitter:title"), first("dc.title")].compactMap { $0 }
        let shown = pageTitle.lettersOnly
        let heading = headings.first { $0.lettersOnly.count > 3 && shown.contains($0.lettersOnly) && $0.lettersOnly != siteName?.lettersOnly }
        let printed = Set(headings.map(\.lettersOnly))
        var found = stated.first { printed.contains($0.lettersOnly) && $0.lettersOnly != siteName?.lettersOnly }
            ?? stated.first { !$0.lettersOnly.isEmpty && shown.contains($0.lettersOnly) } ?? heading ?? stated.first ?? ""
        // SPAs update DOM/document.title without updating <head> meta tags.
        if rendered, !pageTitle.isEmpty || headings.count == 1 { found = headings.count == 1 ? headings[0] : pageTitle }
        let headIsStale = rendered && !stated.isEmpty && !stated.contains { $0.lettersOnly.contains(found.lettersOnly) || found.lettersOnly.contains($0.lettersOnly) }
        if found.isEmpty { found = headings.count == 1 ? headings[0] : pageTitle.isEmpty ? headings.first ?? "" : pageTitle }
        if let heading, found.count > heading.count, found.hasPrefix(heading), let rest = Self.suffix(found.dropFirst(heading.count)) {
            found = heading
            siteName = siteName ?? rest
        }
        (title, siteName) = Self.separate(title: found, site: siteName, pageTitle: pageTitle)
        siteName = siteName ?? ld.publisher ?? first("application-name")
        // Some generators set every page's title to the site name.
        if let siteName, title.lettersOnly == siteName.lettersOnly, let heading = headings.first(where: { $0.lettersOnly != siteName.lettersOnly }) { title = heading }
        siteName = siteName ?? (host.isEmpty ? nil : host)

        authors = ld.authors
        if authors.isEmpty { authors = (meta["citation_author"] ?? []).map(Self.naturalOrder) }
        for key in ["author", "article:author", "dc.creator", "parsely-author", "twitter:creator"] where authors.isEmpty {
            authors = (meta[key] ?? []).filter { !$0.hasPrefix("http") && !$0.hasPrefix("@") }.flatMap(Self.names)
        }
        if authors.isEmpty {
            let marked = (try? document.select("[rel=author], [itemprop=author], .byline, .author, .post-author, .p-author, .entry-author"))?.array() ?? []
            // Cap at 40 to reject pages listing authors of other posts.
            authors = marked.map { $0.ownPlainText.collapsed.replacing(/^(?i:(written\s)?by)[:\s]+/, with: "") }
                .filter { (3...80).contains($0.count) && !$0.contains(/\d{2}|http|@/) }.flatMap(Self.names)
            if authors.count > 40 { authors = [] }
        }
        authors = authors.map { $0.collapsed.replacing(/[\s∗†‡§*,.;\d]+$/, with: "") }.filter { (2...100).contains($0.count) }.uniqued

        let published = [ld.published, first("article:published_time", "article:published", "og:article:published_time", "datepublished", "citation_publication_date",
                                             "citation_online_date", "citation_date", "dc.date", "dc.date.issued", "date", "pubdate", "publishdate", "parsely-pub-date")]
        publishedAt = published.lazy.compactMap { $0.flatMap(PageDate.parse) }.first
        if publishedAt == nil {
            let times = document.descendants(["time"])
            publishedAt = (times.first { $0.attribute("itemprop") == "datePublished" || $0.hasAttr("pubdate") } ?? times.first)
                .flatMap { PageDate.parse($0.attribute("datetime")) ?? PageDate.parse($0.ownPlainText) }
        }
        updatedAt = [ld.modified, first("article:modified_time", "datemodified", "og:updated_time")].lazy.compactMap { $0.flatMap(PageDate.parse) }.first
        if !headIsStale, let summary = first("og:description", "description", "twitter:description") ?? ld.summary { self.summary = String(summary.prefix(600)) }
    }

    private static let separators = [" | ", " – ", " — ", " - ", " · ", " :: ", " » ", " \\ ", " -- ", " • "]

    private static func suffix(_ rest: Substring) -> String? {
        guard let separator = separators.first(where: rest.hasPrefix), rest.count < 60 else { return nil }
        let name = rest.dropFirst(separator.count).trimmingCharacters(in: .whitespaces)
        return name.isEmpty || name.lowercased().hasPrefix("by ") ? nil : name
    }

    static func separate(title: String, site: String?, pageTitle: String) -> (String, String?) {
        var title = title, site = site
        if site == nil, pageTitle.hasPrefix(title) { site = suffix(pageTitle.dropFirst(title.count)) }
        for separator in separators {
            if let site, title.lowercased().hasSuffix((separator + site).lowercased()) { title = String(title.dropLast(separator.count + site.count)) }
            if let site, title.lowercased().hasPrefix((site + separator).lowercased()) { title = String(title.dropFirst(separator.count + site.count)) }
        }
        if site == nil, let separator = separators.prefix(4).first(where: { title.contains($0) }), title == pageTitle {
            let parts = title.components(separatedBy: separator)
            if parts.count == 2, parts[1].count < 40, parts[0].count > parts[1].count { return (parts[0], parts[1]) }
        }
        return (title.trimmingCharacters(in: .whitespaces), site)
    }

    static func names(_ text: String) -> [String] {
        text.replacing(/,?\s+(?:and|&)\s+/, with: ", ").components(separatedBy: ", ").flatMap { $0.components(separatedBy: "; ") }
            .reduce(into: []) { list, part in
                // Keep credential/generational suffixes attached to the preceding name.
                if let last = list.last, part.wholeMatch(of: /(?i)(ph\.?\s?d|m\.?d|jr|sr|iii?|msc|mba|esq)\.?/) != nil { list[list.count - 1] = last + ", " + part } else { list.append(part) }
            }
    }

    static func naturalOrder(_ name: String) -> String {
        let parts = name.components(separatedBy: ", ")
        return parts.count == 2 ? parts[1] + " " + parts[0] : name
    }
}

private struct LinkedData {
    var headline: String?
    var authors: [String] = []
    var published: String?
    var modified: String?
    var publisher: String?
    var summary: String?

    init(_ document: Document) {
        for script in document.descendants(["script"]) where script.attribute("type") == "application/ld+json" {
            guard let json = try? JSONSerialization.jsonObject(with: Data(script.data().utf8), options: .fragmentsAllowed) else { continue }
            visit(json)
        }
    }

    private mutating func visit(_ json: Any) {
        if let list = json as? [Any] { list.forEach { visit($0) }; return }
        guard let object = json as? [String: Any] else { return }
        if let graph = object["@graph"] { visit(graph) }
        if let entity = object["mainEntity"] as? [String: Any] { visit(entity) }
        let types = (object["@type"] as? [String]) ?? (object["@type"] as? String).map { [$0] } ?? []
        guard headline == nil, types.contains(where: { $0.hasSuffix("Article") || ["BlogPosting", "Report", "TechArticle", "SocialMediaPosting"].contains($0) }) else { return }
        headline = text(object["headline"]) ?? text(object["name"])
        authors = names(object["author"])
        published = text(object["datePublished"])
        modified = text(object["dateModified"])
        publisher = names(object["publisher"]).first ?? names(object["isPartOf"]).first
        summary = text(object["description"])
    }

    private func text(_ value: Any?) -> String? {
        guard let text = (value as? String)?.collapsed, !text.isEmpty else { return nil }
        // Some sites HTML-escape strings inside JSON-LD.
        return text.contains("&") ? (try? Entities.unescape(text)) ?? text : text
    }
    private func names(_ value: Any?) -> [String] {
        if let list = value as? [Any] { return list.flatMap { names($0) } }
        if let object = value as? [String: Any] { return text(object["name"]).map { [$0] } ?? [] }
        return text(value).map { $0.hasPrefix("http") ? [] : PageFacts.names($0) } ?? []
    }
}

enum PageDate {
    static func parse(_ raw: String) -> Date? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 6 else { return nil }
        if let date = (try? Date(text, strategy: .iso8601)) ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))) { return sane(date) }
        if text.count == 10, let seconds = TimeInterval(text) { return sane(Date(timeIntervalSince1970: seconds)) }
        if let match = text.prefixMatch(of: /(\d{4})[-\/.](\d{1,2})(?:[-\/.](\d{1,2}))?/) { return day(Int(match.1), Int(match.2), match.3.flatMap { Int($0) } ?? 1) }
        return written(text)
    }

    static func written(_ text: some StringProtocol) -> Date? {
        let text = String(text)
        if let match = text.firstMatch(of: /\b([A-Z][a-z]{2,8})\.?\s+(\d{1,2})(?:st|nd|rd|th)?,?\s+(\d{4})\b/), let month = month(match.1) { return day(Int(match.3), month, Int(match.2)) }
        if let match = text.firstMatch(of: /\b(\d{1,2})(?:st|nd|rd|th)?\s+([A-Z][a-z]{2,8})\.?,?\s+(\d{4})\b/), let month = month(match.2) { return day(Int(match.3), month, Int(match.1)) }
        if let match = text.wholeMatch(of: /\s*([A-Z][a-z]{2,8})\.?,?\s+(\d{4})\s*/), let month = month(match.1) { return day(Int(match.2), month, 1) }
        return nil
    }

    /// Extracts a date from the URL path; `exact` is false when the day component is omitted.
    static func inPath(_ url: URL) -> (date: Date, exact: Bool)? {
        guard let match = url.path().firstMatch(of: /\/((?:19|20)\d{2})[\/\-](\d{1,2}|[A-Za-z]{3,9})(?:[\/\-](\d{1,2}))?(?=[\/\-]|$)/) else { return nil }
        guard let date = day(Int(match.1), Int(match.2) ?? month(match.2), match.3.flatMap { Int($0) } ?? 1) else { return nil }
        return (date, match.3 != nil)
    }

    static func nearTop(of blocks: [String]) -> Date? {
        for block in blocks.prefix(6) {
            if block.count < 90, let date = written(block) { return date }
            if block.count > 300 { break }
        }
        return nil
    }

    private static func month(_ name: some StringProtocol) -> Int? {
        ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"].firstIndex(of: name.prefix(3).lowercased()).map { $0 + 1 }
            .flatMap { ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"][$0 - 1].hasPrefix(name.lowercased()) || name.lowercased() == "sept" ? $0 : nil }
    }

    private static func day(_ year: Int?, _ month: Int?, _ day: Int?) -> Date? {
        guard let year, let month, let day, (1...12).contains(month), (1...31).contains(day) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar.date(from: DateComponents(year: year, month: month, day: day)).flatMap(sane)
    }

    private static func sane(_ date: Date) -> Date? {
        date > Date(timeIntervalSince1970: 0) && date < Date(timeIntervalSinceNow: 7 * 86_400) ? date : nil
    }
}

extension String {
    var collapsed: String { split(whereSeparator: \.isWhitespace).joined(separator: " ") }
}
extension Array where Element: Hashable {
    var uniqued: [Element] { var seen: Set<Element> = []; return filter { seen.insert($0).inserted } }
}
