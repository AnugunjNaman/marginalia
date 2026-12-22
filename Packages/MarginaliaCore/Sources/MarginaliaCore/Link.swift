import CryptoKit
import Foundation

/// URL classification computed offline without network requests.
public enum Link: Sendable, Hashable {
    case arxiv(id: String, version: Int?)
    case tweet(id: String, handle: String?)
    case web(URL)

    public var category: Category {
        switch self {
        case .arxiv: .arxiv
        case .tweet: .tweets
        case .web: .blogs
        }
    }

    public var itemID: ItemID {
        switch self {
        case .arxiv(let id, _): "arxiv-" + id.replacingOccurrences(of: "/", with: "-")
        case .tweet(let id, _): "tweet-" + id
        case .web(let url): "blog-" + Self.webKey(url)
        }
    }

    public var url: URL {
        switch self {
        case .arxiv(let id, let version):
            URL(string: "https://arxiv.org/abs/\(id)" + (version.map { "v\($0)" } ?? ""))!
        case .tweet(let id, let handle): URL(string: "https://x.com/\(handle ?? "i")/status/\(id)")!
        case .web(let url): url
        }
    }

    public var placeholderTitle: String {
        switch self {
        case .arxiv(let id, _): return "arXiv \(id)"
        case .tweet(_, let handle): return handle.map { "Post by @\($0)" } ?? "Post on X"
        case .web(let url):
            let host = url.host()?.replacing(/^www\./, with: "") ?? "Link"
            let slug = url.pathComponents.last(where: { $0 != "/" })?
                .replacing(/\.[a-zA-Z]{2,5}$/, with: "")
                .replacing(/[-_]+/, with: " ")
                .trimmingCharacters(in: .whitespaces) ?? ""
            return slug.count > 3 ? slug.prefix(1).uppercased() + slug.dropFirst() : host
        }
    }

    /// Accepts a full URL, a URL without a scheme, "arXiv:1706.03762", or a bare arXiv number.
    public init?(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "<>\"'")))
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }

        if let match = text.wholeMatch(of: /(?i:arxiv:)?(\d{4}\.\d{4,5})(?:v(\d+))?/) {
            self = .arxiv(id: String(match.1), version: match.2.flatMap { Int($0) }); return
        }
        if let match = text.wholeMatch(of: /(?i:arxiv:)?([a-z\-]+(?:\.[A-Z]{2})?\/\d{7})(?:v(\d+))?/) {
            self = .arxiv(id: String(match.1), version: match.2.flatMap { Int($0) }); return
        }

        let hasScheme = text.range(of: "://") != nil
        guard let url = URL(string: hasScheme ? text : "https://" + text),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.user() == nil, let host = url.host()?.lowercased(),
              host.wholeMatch(of: /[^.]+(\.[^.]+)+/) != nil,
              host.wholeMatch(of: /[\d.]+/) == nil || hasScheme
        else { return nil }

        let bare = host.replacing(/^(www|mobile|m|export|browse|api)\./, with: "")
        let path = url.path()

        let arxivHosts: Set = ["arxiv.org", "ar5iv.org", "ar5iv.labs.arxiv.org", "alphaxiv.org"]
        if arxivHosts.contains(bare) || (bare == "huggingface.co" && path.hasPrefix("/papers/"))
            || (bare == "doi.org" && path.lowercased().contains("arxiv.")) {
            if let match = path.firstMatch(of: /(\d{4}\.\d{4,5})(?:v(\d+))?(?!\d)/) {
                self = .arxiv(id: String(match.1), version: match.2.flatMap { Int($0) }); return
            }
            if let match = path.firstMatch(of: /\/([a-z\-]+(?:\.[A-Z]{2})?\/\d{7})(?:v(\d+))?/) {
                self = .arxiv(id: String(match.1), version: match.2.flatMap { Int($0) }); return
            }
        }

        let tweetHosts: Set = ["x.com", "twitter.com", "fxtwitter.com", "vxtwitter.com", "fixupx.com", "fixvx.com",
                               "twittpr.com", "nitter.net", "xcancel.com"]
        if tweetHosts.contains(bare), let match = path.firstMatch(of: /^\/(?:([A-Za-z0-9_]{1,20})|i\/web|i)\/(?:status|statuses|article)\/(\d+)/) {
            let handle = match.1.map(String.init)
            // x.com/i/article/<id> uses the article's own number, which is not a post ID.
            if handle == nil || handle == "i", path.contains("/article/") { self = .web(url); return }
            self = .tweet(id: String(match.2), handle: handle == "i" ? nil : handle); return
        }

        self = .web(url)
    }

    public static func first(in text: String) -> Link? {
        if let whole = Link(text) { return whole }
        guard let match = text.firstMatch(of: /https?:\/\/[^\s<>"']+/) else { return nil }
        return Link(String(match.0).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)]}")))
    }

    public static func isShortener(_ url: URL) -> Bool {
        ["t.co", "bit.ly", "tinyurl.com", "goo.gl", "ow.ly", "buff.ly", "lnkd.in", "is.gd", "dub.sh"]
            .contains(url.host()?.lowercased() ?? "")
    }

    /// Normalizes scheme, `www.`, trailing slashes, fragments, and tracking params into a stable key.
    static func webKey(_ url: URL) -> String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) ?? URLComponents()
        let host = (parts.host ?? "").lowercased().replacing(/^www\./, with: "")
        parts.fragment = nil
        let dropped: Set = ["fbclid", "gclid", "igshid", "mc_cid", "mc_eid", "ref", "ref_src", "ref_url", "source",
                            "s", "si", "share", "triedredirect", "_hsenc", "_hsmi"]
        let query = (parts.queryItems ?? [])
            .filter { !$0.name.lowercased().hasPrefix("utm_") && !dropped.contains($0.name.lowercased()) }
            .sorted { ($0.name, $0.value ?? "") < ($1.name, $1.value ?? "") }
            .map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
        var path = parts.percentEncodedPath
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        if path == "/" { path = "" }
        let digest = SHA256.hash(data: Data("\(host)\(path)?\(query)".utf8))
        let short = digest.prefix(6).map { String(format: "%02x", $0) }.joined()
        let slug = host.replacing(/[^a-z0-9]+/, with: "-").trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return slug + "-" + short
    }
}
