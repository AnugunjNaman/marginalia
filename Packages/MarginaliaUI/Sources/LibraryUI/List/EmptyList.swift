import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

struct EmptyList: View {
    let filter: LibraryFilter
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: Space.l) {
            GhostPage(category: category)
            VStack(spacing: 6) {
                Text(title).type(.heading).foregroundStyle(Theme.text)
                Text(message).type(.body).foregroundStyle(Theme.secondary)
            }
            .multilineTextAlignment(.center)
            actions
        }
        .frame(maxWidth: 280)
        .padding(Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var category: ItemCategory? { if case .category(let c) = filter { c } else { nil } }

    private var title: String {
        switch category {
        case .arxiv: "Papers Go Here"
        case .blogs: "Blog Posts Go Here"
        case .tweets: "Tweets Go Here"
        case .ideas: "Ideas Go Here"
        case .research: "Your Own Work Goes Here"
        case nil: if case .tag = filter { "Nothing with This Tag" } else { "Nothing in This Project" }
        }
    }
    private var message: String {
        switch category {
        case .arxiv: "Paste an arXiv link. The title, summary and main results fill in by themselves."
        case .blogs: "Paste a link to any post or article to get its summary and main points."
        case .tweets: "Paste a link from X. The whole thread is saved with its images."
        case .ideas: "Talk an idea through or type it. It gets written up with related papers."
        case .research: "Add your papers, drafts and notes. Summaries use them to say what could help you."
        case nil: "Open an item and press the plus under its title. Everything you add to “\(Words.title(filter))” is listed here."
        }
    }

    @ViewBuilder private var actions: some View {
        switch category {
        case .arxiv, .blogs, .tweets: Button("Add a Link") { model.showsAdd = true }.buttonStyle(.primary)
        case .ideas:
            HStack(spacing: Space.s) {
                Button("Record") { model.recordingTarget = nil; model.showsRecorder = true }.buttonStyle(.primary)
                Button("Type It") { model.showsAdd = true }.buttonStyle(.quiet)
            }
        case .research: Button("Add Files") { model.showsAdd = true }.buttonStyle(.primary)
        case nil: EmptyView()
        }
    }
}

struct GhostPage: View {
    let category: ItemCategory?
    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            VStack(alignment: .leading, spacing: 7) {
                ForEach([1, 0.86, 0.94, 0.6], id: \.self) { width in
                    Capsule().fill(Theme.pressed).frame(width: 50 * width, height: 4)
                }
            }
            Rectangle().fill(Theme.line).frame(width: 1)
            Group { if let category { CategoryMark(category, size: 22) } else { Color.clear.frame(width: 22) } }
        }
        .frame(height: 48)
        .padding(13)
        .surface(Theme.card, radius: Radius.tile, shadow: true)
        .accessibilityHidden(true)
    }
}
