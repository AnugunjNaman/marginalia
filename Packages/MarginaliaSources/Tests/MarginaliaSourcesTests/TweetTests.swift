import Foundation
import MarginaliaCore
import Testing
@testable import MarginaliaSources

@Suite struct TweetTests {
    static let link = Link("https://x.com/example_author_one/status/1000000000000000003")!

    @Test func thread() async throws {
        let (reader, _) = reader(["https://api.fxtwitter.com/2/thread/1000000000000000003": .json(try fixture("thread.json"))])
        let facts = try await reader.metadata(for: Self.link)
        #expect(facts.title == "The best way to learn a language is to be misunderstood in it")
        #expect(facts.authors == ["Ada Example"] && facts.siteName == "X")
        let info = try #require(facts.tweet)
        #expect(info.handle == "example_author_one" && info.posts.count == 4)
        #expect(info.posts.map(\.id) == info.posts.map(\.id).sorted(), "oldest first, whatever order the API used")
        #expect(info.links.map(\.absoluteString).prefix(3) == ["https://arxiv.org/abs/2005.14165", "https://arxiv.org/abs/2205.11916", "https://arxiv.org/abs/2211.01910"])
        #expect(!info.links.contains { $0.absoluteString.contains("t.co/") || $0.absoluteString.contains("/photo/") })
        #expect(info.posts[1].mediaURLs.first?.absoluteString.hasSuffix("name=large") == true)
        #expect(info.posts[3].quoted?.handle == "example_author_two")

        let text = try await reader.text(for: Self.link)
        #expect(text.kind == .fxTwitter)
        #expect(text.markdown.hasPrefix("**Ada Example** (@example_author_one) on X, a thread of 4 posts\n\nThe best way"))
        #expect(text.markdown.contains("> Quoting **Bo Example**"))
    }

    @Test func longFormArticle() async throws {
        let (reader, _) = reader(["https://api.fxtwitter.com/2/thread/": .json(try fixture("article-post.json"))])
        let text = try await reader.text(for: Link("https://x.com/example_author_one/status/2000000000000000010")!)
        #expect(text.metadata?.title == "Paper Maps and Phone Maps Compared")
        #expect(text.markdown.contains("## Paper Maps and Phone Maps Compared\n\nPeople keep asking me"))
        #expect(text.markdown.contains("Figure: Two maps of the same valley"))
        #expect(text.metadata?.tweet?.posts.first?.text.hasPrefix("Paper Maps and Phone Maps") == true)
        #expect(text.metadata?.tweet?.links.first?.host() == "maps.example.com")
    }

    @Test func pollsVideosAndOddShapes() throws {
        let json = #"{"code":200,"tweet":{"id":"5","text":"Which one? $TSLA","author":{"name":"A","screen_name":"a"},"created_timestamp":1142974214,"replying_to":"someone","media":{"videos":[{"url":"https://video.twimg.com/v.mp4"}],"photos":"broken"},"poll":{"choices":[{"label":"Yes","percentage":62.5},{"label":"No","percentage":37.5}]},"quote":{"type":"tombstone","reason":"deleted","id":"4"}}}"#
        let post = try #require(try JSONDecoder().decode(FxAnswer.self, from: Data(json.utf8)).post)
        #expect(post.info.text == "Which one? $TSLA\n\n• Yes (62.5%)\n• No (37.5%)")
        #expect(post.info.mediaURLs.map(\.absoluteString) == ["https://video.twimg.com/v.mp4"] && post.info.quoted == nil)
        let md = TweetClient.markdown([post], author: TweetInfo(authorName: "A", handle: "a"))
        #expect(md.contains("Replying to @someone") && md.contains("- Yes (62.5%)") && md.contains(#"\$TSLA"#) && md.contains("includes a video"))
    }

    @Test(arguments: [
        (#"{"status":{"type":"tombstone","reason":"suspended","id":"1"},"thread":null,"code":404}"#, "suspended"),
        (#"{"status":{"type":"tombstone","reason":"private","id":"1"},"thread":null,"code":404}"#, "private"),
        (#"{"status":{"type":"tombstone","reason":"unavailable","id":"1"},"thread":null,"code":404}"#, "age-restricted"),
        (#"{"status":null,"thread":null,"author":null,"code":404}"#, "doesn’t exist"),
        (#"{"code":401,"message":"PRIVATE_TWEET"}"#, "private"),
    ]) func gone(_ json: String, _ word: String) async {
        let (reader, _) = reader(["https://api.fxtwitter.com/": .json(Data(json.utf8), status: 404)])
        let failure = await #expect(throws: AppFailure.self) { try await reader.metadata(for: Link("https://x.com/a/status/1")!) }
        #expect(failure?.kind == .notFound && failure?.message.contains(word) == true)
    }

    @Test func serviceDown() async {
        let (reader, _) = reader(["https://api.fxtwitter.com/": .init(status: 502, body: Data("<html>".utf8))])
        let failure = await #expect(throws: AppFailure.self) { try await reader.metadata(for: Self.link) }
        #expect(failure?.kind == .temporary)
    }

    @Test(arguments: [
        ("just setting up my twttr", "just setting up my twttr"),
        ("New paper! We show that small models can plan. Here is how.", "New paper! We show that small models can plan"),
        ("1/ A model can pick up a task from examples in its prompt. More below", "A model can pick up a task from examples in its prompt"),
        ("https://example.com/only-a-link", ""),
        ("This sentence keeps going on and on well past the point where any reasonable list could still show the whole thing in one line", "This sentence keeps going on and on well past the point where any reasonable…"),
    ]) func titles(_ text: String, _ title: String) { #expect(TweetClient.firstSentence(text) == title) }
}
