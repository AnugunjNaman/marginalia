import AppState
import DesignSystem
import ImageIO
import MarginaliaCore
import QuickLook
import SwiftUI

struct ThreadView: View {
    let id: ItemID, tweet: TweetInfo
    @State private var preview: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(tweet.posts.enumerated()), id: \.element.id) { index, post in
                let isLast = index == tweet.posts.count - 1
                HStack(alignment: .top, spacing: 12) {
                    VStack(spacing: 6) {
                        if index == 0 { Avatar(tweet: tweet) } else { Circle().fill(Theme.lineStrong).frame(width: 7, height: 7).padding(.top, 7) }
                        if !isLast { Rectangle().fill(Theme.line).frame(width: 1.5) }
                    }
                    .frame(width: 34)
                    PostView(id: id, post: post, preview: $preview).padding(.top, index == 0 ? 6 : 0).padding(.bottom, isLast ? 0 : 20)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .quickLookPreview($preview)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(tweet.posts.count > 1 ? "Thread of \(tweet.posts.count) posts" : "Post")
    }
}

private struct PostView: View {
    let id: ItemID, post: TweetInfo.Post
    @Binding var preview: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !post.text.isEmpty { Text(Self.linked(post.text)).type(.reading).foregroundStyle(Theme.text).tint(Theme.signal).textSelection(.enabled) }
            if !post.imageFiles.isEmpty {
                let isSingle = post.imageFiles.count == 1
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: isSingle ? 1 : 2), spacing: 6) {
                    ForEach(post.imageFiles, id: \.self) { SavedImage(id: id, fileName: $0, isSingle: isSingle, preview: $preview) }
                }
            }
            if let quoted = post.quoted { QuotedPost(quoted: quoted) }
            if let date = post.createdAt { Text(date.formatted(date: .abbreviated, time: .shortened)).type(.caption).foregroundStyle(Theme.muted) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func linked(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        for match in detector?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? [] {
            guard let url = match.url, let range = Range(match.range, in: text), let place = Range(range, in: result) else { continue }
            result[place].link = url
        }
        return result
    }
}

private struct QuotedPost: View {
    let quoted: TweetInfo.Quoted
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) { Text(quoted.authorName).fontWeight(.semibold).foregroundStyle(Theme.text); Text("@" + quoted.handle).foregroundStyle(Theme.muted) }.lineLimit(1)
            Text(PostView.linked(quoted.text)).foregroundStyle(Theme.secondary).tint(Theme.signal)
        }
        .type(.body)
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.hover, in: .rect(cornerRadius: Radius.row, style: .continuous))
    }
}

private struct Avatar: View {
    let tweet: TweetInfo
    var body: some View {
        AsyncImage(url: tweet.avatarURL) { image in image.resizable().scaledToFill() } placeholder: {
            Text(tweet.authorName.prefix(1).uppercased()).font(.system(size: 14, weight: .semibold)).foregroundStyle(ItemCategory.tweets.accent)
        }
        .frame(width: 34, height: 34)
        .background(ItemCategory.tweets.accent.opacity(0.13))
        .clipShape(.circle)
        .accessibilityHidden(true)
    }
}

private struct SavedImage: View {
    let id: ItemID, fileName: String, isSingle: Bool
    @Binding var preview: URL?
    @Environment(AppModel.self) private var model
    @Environment(\.displayScale) private var scale
    @State private var loaded: (image: CGImage, url: URL)?
    @State private var isMissing = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
        ZStack {
            if let loaded {
                Button { preview = loaded.url } label: {
                    let image = Image(decorative: loaded.image, scale: scale).resizable()
                    if isSingle { image.scaledToFit() }
                    else { Color.clear.aspectRatio(4 / 3, contentMode: .fit).overlay { image.scaledToFill() } }
                }
                .buttonStyle(.plain).transition(.opacity)
            } else {
                Theme.field.aspectRatio(isSingle ? 16 / 9 : 4 / 3, contentMode: .fit)
                    .overlay { if isMissing { Image(systemName: "photo").foregroundStyle(Theme.muted) } }
            }
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(Theme.line).allowsHitTesting(false))
        .frame(maxHeight: isSingle ? 340 : nil, alignment: .leading)
        .accessibilityLabel("Image")
        .task(id: fileName) {
            guard let url = try? await model.backend.fileURL(id, fileName), let image = await Self.decode(url, side: 700 * scale) else { isMissing = true; return }
            withAnimation(Motion.fade) { loaded = (image, url) }
        }
    }

    @concurrent private static func decode(_ url: URL, side: CGFloat) async -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                               kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary)
    }
}
