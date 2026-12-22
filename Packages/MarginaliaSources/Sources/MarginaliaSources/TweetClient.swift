import Foundation
import MarginaliaCore
import NaturalLanguage

struct TweetClient: Sendable {
    let fetcher: Fetcher
    let resolver: Resolver

    struct Reading: Sendable {
        var metadata: SourceMetadata
        var markdown: String
    }

    func read(id: String, handle: String?) async throws -> Reading {
        var refusal: AppFailure?
        var posts: [FxPost] = []
        var target: FxPost?
        for path in ["2/thread/\(id)", "2/status/\(id)", "\(handle ?? "i")/status/\(id)"] {
            do {
                let answer = try await ask(path)
                if let post = answer.post, post.reason == nil {
                    target = post
                    posts = (answer.thread ?? []).filter { $0.reason == nil }
                    break
                }
                refusal = Self.refusal(answer)
                // Explicit tombstone/401 is final; retry older endpoints on generic 404.
                if answer.post?.reason != nil || answer.code == 401 { break }
            } catch let failure as AppFailure {
                refusal = failure
                if failure.kind == .offline { break }
            }
        }
        guard let target else { throw refusal ?? AppFailure(.notFound, "This post doesn’t exist any more, or it’s private.") }
        return await reading(target, thread: posts)
    }

    private func ask(_ path: String) async throws -> FxAnswer {
        // FxTwitter puts structured status codes and tombstone reasons in non-2xx JSON bodies.
        let (data, response) = try await fetcher.data(URL(string: "https://api.fxtwitter.com/" + path)!, accept: "application/json", anyStatus: true)
        if let answer = try? JSONDecoder().decode(FxAnswer.self, from: data), answer.code != nil {
            if (500...599).contains(answer.code ?? 0) || answer.code == 429 { throw AppFailure(.temporary, "The service that reads posts from X is busy right now.") }
            return answer
        }
        if var failure = Failures.from(response, host: "FxTwitter") {
            if failure.kind != .temporary { failure = AppFailure(.temporary, "The service that reads posts from X isn’t working right now.") }
            throw failure
        }
        throw AppFailure(.temporary, "The service that reads posts from X sent an answer that couldn’t be read.")
    }

    static func refusal(_ answer: FxAnswer) -> AppFailure {
        switch (answer.post?.reason, answer.code) {
        case ("deleted", _): AppFailure(.notFound, "This post was deleted.")
        case ("suspended", _): AppFailure(.notFound, "This post is gone because X suspended the account.")
        case ("private", _), (nil, 401): AppFailure(.notFound, "This account is private, so its posts can’t be read.")
        case ("blocked", _), ("unavailable", _): AppFailure(.notFound, "X doesn’t show this post without signing in. It may be age-restricted.")
        default: AppFailure(.notFound, "This post doesn’t exist any more, or it’s private.")
        }
    }

    private func reading(_ target: FxPost, thread: [FxPost]) async -> Reading {
        let author = target.author ?? thread.first?.author ?? FxPost.Author(name: nil, screenName: nil, avatar: nil)
        let handle = author.screenName ?? ""
        var posts = thread.filter { $0.author?.screenName?.lowercased() == handle.lowercased() }
        if !posts.contains(where: { $0.id == target.id }) { posts.append(target) }
        // Twitter snowflake IDs are monotonic, so numeric sort gives thread order.
        posts = posts.uniqued.sorted { ($0.id.count, $0.id) < ($1.id.count, $1.id) }

        let links = await links(in: posts)
        let info = TweetInfo(authorName: author.name ?? handle, handle: handle, avatarURL: author.avatar.flatMap { URL(string: $0) },
                             posts: posts.map(\.info), links: links)
        let metadata = SourceMetadata(title: Self.title(posts, author: info), authors: [info.authorName], publishedAt: posts.first?.createdAt,
                                      siteName: "X", tweet: info)
        return Reading(metadata: metadata, markdown: Self.markdown(posts, author: info))
    }

    /// Extracts external URLs from the thread, expanding shorteners and excluding self-links.
    private func links(in posts: [FxPost]) async -> [URL] {
        let own = Set(posts.map(\.id) + posts.compactMap(\.quote?.id))
        let raw = (posts.flatMap(\.links) + posts.compactMap(\.quote).flatMap(\.links)).uniqued.compactMap { URL(string: $0) }.prefix(60)
        let expanded = await withTaskGroup(of: (Int, URL?).self) { group in
            for (index, url) in raw.enumerated() {
                group.addTask {
                    guard Link.isShortener(url) else { return (index, url) }
                    return (index, try? await resolver.resolve(url))
                }
            }
            return await group.reduce(into: [Int: URL]()) { $0[$1.0] = $1.1 }
        }
        return raw.indices.compactMap { expanded[$0] }.filter { url in
            guard ["http", "https"].contains(url.scheme?.lowercased()), url.host()?.lowercased() != "t.co" else { return false }
            // Skip X's self-link to the post's embedded article.
            if case .tweet(let id, _)? = Link(url.absoluteString) { return !own.contains(id) && !url.path().contains("/article/") }
            return true
        }.uniqued
    }

    static func title(_ posts: [FxPost], author: TweetInfo) -> String {
        if let article = posts.lazy.compactMap(\.article?.title).first(where: { !$0.isEmpty }) { return article }
        for post in posts {
            let title = firstSentence(post.text)
            if !title.isEmpty { return title }
        }
        return author.handle.isEmpty ? "Post on X" : "Post by @\(author.handle)"
    }

    static func firstSentence(_ text: String, limit: Int = 80) -> String {
        let lines = text.replacing(/https?:\/\/\S+/, with: "").split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces).replacing(/^#+\s+|^\(?\d+\s?[\/.)]\s?(?:\d+|n)?\)?\s*|^🧵\s*/, with: "") }
            .filter { $0.contains(where: \.isLetter) }
        guard let line = lines.first else { return "" }
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = line
        var title = ""
        tokenizer.enumerateTokens(in: line.startIndex..<line.endIndex) { range, _ in
            title += line[range]
            // Include a second sentence when the first is very short.
            return title.count < 20
        }
        title = title.collapsed.trimmingCharacters(in: CharacterSet(charactersIn: " :🧵👇⬇️→-–—"))
        if title.hasSuffix("."), !title.hasSuffix("...") { title.removeLast() }
        guard title.count > limit else { return title }
        let cut = title.prefix(limit - 1)
        let words = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return words.trimmingCharacters(in: CharacterSet(charactersIn: " ,;:-–—(")) + "…"
    }

    static func markdown(_ posts: [FxPost], author: TweetInfo) -> String {
        var blocks = ["**\(author.authorName)** (@\(author.handle)) on X" + (posts.count > 1 ? ", a thread of \(posts.count) posts" : "")]
        if let context = posts.first?.replyingTo, context.lowercased() != author.handle.lowercased() { blocks.append("Replying to @\(context)") }
        for post in posts {
            if let article = post.article { blocks += article.blocks }
            if !post.text.isEmpty { blocks.append(escape(post.text)) }
            if let poll = post.pollLines { blocks.append(poll.map { "- " + escape($0) }.joined(separator: "\n")) }
            blocks += post.imageNotes.map { "Image: " + escape($0) }
            if post.hasVideo { blocks.append("(The post includes a video.)") }
            if let quote = post.quote {
                let who = "Quoting **\(quote.author?.name ?? "someone")**" + (quote.author?.screenName.map { " (@\($0))" } ?? "") + ":"
                let text = ([who, escape(quote.fullText)] + quote.imageNotes.map { "Image: " + escape($0) }).filter { !$0.isEmpty }.joined(separator: "\n\n")
                blocks.append(text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? ">" : "> " + $0 }.joined(separator: "\n"))
            }
            if let note = post.communityNote { blocks.append("Community note: " + escape(note)) }
        }
        return blocks.joined(separator: "\n\n")
    }

    private static func escape(_ text: String) -> String { text.replacing("$", with: "\\$") }
}

// MARK: - FxTwitter Models

struct FxAnswer: Decodable, Sendable {
    var code: Int?
    var post: FxPost?
    var thread: [FxPost]?

    private enum Key: String, CodingKey { case code, status, tweet, thread }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        code = try? c.decode(Int.self, forKey: .code)
        post = (try? c.decode(FxPost.self, forKey: .status)) ?? (try? c.decode(FxPost.self, forKey: .tweet))
        thread = (try? c.decode([Maybe<FxPost>].self, forKey: .thread))?.compactMap(\.value)
    }
}

/// Lossy decoding wrapper so one malformed item doesn't fail the array.
struct Maybe<T: Decodable & Sendable>: Decodable, Sendable {
    var value: T?
    init(from decoder: any Decoder) throws { value = try? T(from: decoder) }
}

struct FxPost: Decodable, Sendable, Hashable {
    struct Author: Decodable, Sendable, Hashable {
        var name: String?, screenName: String?, avatar: String?
        enum CodingKeys: String, CodingKey { case name, screenName = "screen_name", avatar = "avatar_url" }
    }
    struct Facet: Decodable, Sendable { var type: String?, original: String?, replacement: String? }
    private struct RawText: Decodable { var facets: [Maybe<Facet>]? }
    private struct Media: Decodable {
        struct Photo: Decodable, Sendable { var url: String?, altText: String? }
        struct Video: Decodable, Sendable { var url: String? }
        var photos: Maybe<[Maybe<Photo>]>?, videos: Maybe<[Maybe<Video>]>?, external: Maybe<Video>?
    }
    private struct Poll: Decodable {
        struct Choice: Decodable { var label: String, percentage: Double? }
        var choices: [Choice]
    }
    private struct ReplyTo: Decodable { var screen_name: String? }
    private struct Note: Decodable { var text: String? }
    private final class Box: Sendable, Hashable {
        let post: FxPost
        init(_ post: FxPost) { self.post = post }
        static func == (a: Box, b: Box) -> Bool { a.post == b.post }
        func hash(into hasher: inout Hasher) { hasher.combine(post.id) }
    }

    var id: String
    var text = ""
    var author: Author?
    var createdAt: Date?
    var links: [String] = []
    var images: [String] = []
    var videos: [String] = []
    var imageNotes: [String] = []
    var pollLines: [String]?
    var article: FxArticle?
    var replyingTo: String?
    var communityNote: String?
    /// Tombstone reason: deleted, suspended, private, blocked, or unavailable.
    var reason: String?
    private var quoted: Box?

    var quote: FxPost? { quoted?.post }
    var hasVideo: Bool { !videos.isEmpty }

    private enum Key: String, CodingKey {
        case id, text, author, media, poll, article, quote, reason, type, raw_text, created_timestamp, replying_to, community_note
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        func get<T: Decodable>(_ key: Key, _ type: T.Type = T.self) -> T? { try? c.decodeIfPresent(T.self, forKey: key) }
        id = get(.id) ?? get(.id, Int.self).map(String.init) ?? ""
        author = get(.author)
        if get(.type, String.self) == "tombstone" { reason = get(.reason) ?? "unavailable"; return }
        guard !id.isEmpty else { throw DecodingError.valueNotFound(String.self, .init(codingPath: c.codingPath, debugDescription: "id")) }
        text = (get(.text, String.self) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        createdAt = get(.created_timestamp, Double.self).map { Date(timeIntervalSince1970: $0) }
        let facets = get(.raw_text, RawText.self)?.facets?.compactMap(\.value) ?? []
        links = facets.filter { $0.type == "url" }.compactMap { $0.replacement ?? $0.original }
        if facets.isEmpty { links = text.webAddresses }
        if let media = get(.media, Media.self) {
            let photos = media.photos?.value?.compactMap(\.value) ?? []
            // Downsize "orig" images to "large" (max 2048px).
            images = photos.compactMap { $0.url?.replacing(/name=orig$/, with: "name=large") }
            imageNotes = photos.compactMap { $0.altText?.collapsed.nonEmpty }
            videos = ((media.videos?.value ?? []) + [media.external].compactMap { $0 }).compactMap { $0.value?.url }
        }
        pollLines = get(.poll, Poll.self).map { $0.choices.map { choice in choice.label + (choice.percentage.map { " (\($0.formatted(.number.precision(.fractionLength(0...1))))%)" } ?? "") } }
        article = get(.article)
        if let article { links += article.links }
        replyingTo = get(.replying_to, ReplyTo.self)?.screen_name ?? get(.replying_to, String.self)
        communityNote = get(.community_note, Note.self)?.text?.collapsed.nonEmpty
        if let quote = get(.quote, FxPost.self), quote.reason == nil { quoted = Box(quote) }
    }

    /// Combined post text including article preview and poll choices.
    var fullText: String {
        var parts = [text]
        if let article { parts = [article.title, article.preview + (article.preview.isEmpty ? "" : "…"), text] }
        if let pollLines { parts.append(pollLines.map { "• " + $0 }.joined(separator: "\n")) }
        return parts.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    var info: TweetInfo.Post {
        TweetInfo.Post(id: id, text: fullText, createdAt: createdAt, mediaURLs: (images + (article?.images ?? []) + videos).compactMap { URL(string: $0) },
                       quoted: quote.map {
                           let handle = $0.author?.screenName ?? ""
                           return TweetInfo.Quoted(authorName: $0.author?.name ?? handle, handle: handle, text: $0.fullText,
                                                   url: URL(string: "https://x.com/\(handle.isEmpty ? "i" : handle)/status/\($0.id)"))
                       })
    }
}

extension String {
    var webAddresses: [String] {
        matches(of: #/https?://[^\s"<>)]+/#).map { $0.0.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?]}…")) }
    }
}

/// X long-form article encoded as Draft.js blocks.
struct FxArticle: Decodable, Sendable, Hashable {
    var title = ""
    var preview = ""
    var blocks: [String] = []
    var links: [String] = []
    var images: [String] = []

    private struct Raw: Decodable {
        struct Range: Decodable { var offset: Int, length: Int, style: String?, key: Int? }
        struct Block: Decodable { var type: String?, text: String?, inlineStyleRanges: [Range]?, entityRanges: [Range]? }
        struct Entity: Decodable {
            struct Value: Decodable { var type: String?, data: Payload? }
            struct Payload: Decodable { var url: String?, markdown: String?, caption: String?, tweetId: String?, mediaItems: [Item]? }
            struct Item: Decodable { var mediaId: String? }
            var key: String?, value: Value?
        }
        struct Content: Decodable { var blocks: [Maybe<Block>]?, entityMap: [Maybe<Entity>]? }
        struct Media: Decodable {
            struct Info: Decodable { var original_img_url: String? }
            var media_id: String?, media_info: Info?
        }
        var title: String?, preview_text: String?, content: Content?, cover_media: Maybe<Media>?, media_entities: [Maybe<Media>]?
    }

    init(from decoder: any Decoder) throws {
        let raw = try Raw(from: decoder)
        title = raw.title?.collapsed ?? ""
        preview = raw.preview_text?.collapsed ?? ""
        images = ([raw.cover_media].compactMap { $0 } + (raw.media_entities ?? [])).compactMap { $0.value?.media_info?.original_img_url }
        var entities: [Int: Raw.Entity.Value] = [:]
        for entity in raw.content?.entityMap?.compactMap(\.value) ?? [] {
            guard let key = Int(entity.key ?? "") else { continue }
            entities[key] = entity.value
        }
        links = entities.sorted { $0.key < $1.key }.compactMap(\.value.data?.url)
        var number = 0
        for block in raw.content?.blocks?.compactMap(\.value) ?? [] {
            let type = block.type ?? "unstyled"
            number = type == "ordered-list-item" ? number + 1 : 0
            let entity = block.entityRanges?.first?.key.flatMap { entities[$0] }
            if type == "atomic" {
                if let markdown = entity?.data?.markdown {
                    blocks.append(markdown.trimmingCharacters(in: .whitespacesAndNewlines))
                } else if let caption = entity?.data?.caption?.collapsed.nonEmpty {
                    blocks.append("Figure: " + caption)
                    links += caption.webAddresses
                } else if let tweet = entity?.data?.tweetId {
                    blocks.append("https://x.com/i/status/" + tweet)
                }
                continue
            }
            let text = Self.styled(block, entities)
            guard !text.isEmpty else { continue }
            switch type {
            case "header-one", "header-two": blocks.append("## " + text)
            case "header-three", "header-four": blocks.append("### " + text)
            case "blockquote": blocks.append("> " + text)
            case "code-block": blocks.append("```\n" + (block.text ?? "") + "\n```")
            case "unordered-list-item", "ordered-list-item":
                let item = (type.hasPrefix("un") ? "- " : "\(number). ") + text
                if let last = blocks.last, last.isListBlock, last.hasPrefix("- ") == item.hasPrefix("- ") { blocks[blocks.count - 1] = last + "\n" + item } else { blocks.append(item) }
            default: blocks.append(text)
            }
        }
        if !title.isEmpty { blocks.insert("## " + title, at: 0) }
    }

    /// Draft.js range offsets are UTF-16 code units.
    private static func styled(_ block: Raw.Block, _ entities: [Int: Raw.Entity.Value]) -> String {
        let units = Array((block.text ?? "").utf16)
        var marks: [(at: Int, order: Int, text: String)] = []
        func wrap(_ range: Raw.Range, _ before: String, _ after: String) {
            let end = min(range.offset + range.length, units.count)
            guard range.offset >= 0, range.offset < end else { return }
            marks.append((range.offset, 1, before))
            marks.append((end, 0, after))
        }
        let isHeader = block.type?.hasPrefix("header") == true
        for range in block.inlineStyleRanges ?? [] where range.style?.lowercased() == "bold" && !isHeader { wrap(range, "**", "**") }
        for range in block.entityRanges ?? [] {
            guard let key = range.key, let url = entities[key]?.data?.url else { continue }
            wrap(range, "[", "](\(url))")
        }
        var out: [UInt16] = []
        var position = 0
        for mark in marks.sorted(by: { ($0.at, $0.order) < ($1.at, $1.order) }) {
            out += units[position..<mark.at]
            out += Array(mark.text.utf16)
            position = mark.at
        }
        out += units[position...]
        return String(decoding: out, as: UTF16.self).trimmingCharacters(in: .whitespacesAndNewlines).replacing("$", with: "\\$")
    }
}
