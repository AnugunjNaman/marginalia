import MarginaliaCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        Task { await save() }
    }

    private func save() async {
        let shared = await sharedText()
        guard let shared, let link = Link.first(in: shared) else {
            return finish(ShareCard(symbol: "link", tint: Color(uiColor: .secondaryLabel), title: "No link to save",
                                    detail: "Share a page, paper or post."), after: 1.6)
        }
        do {
            try SharedInbox.write(link.url.absoluteString)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            finish(ShareCard(symbol: "checkmark", tint: Color(uiColor: .label), title: "Saved to \(link.category.title)",
                             detail: "It fills in when you open Marginalia."), after: 0.9)
        } catch {
            finish(ShareCard(symbol: "exclamationmark", tint: .red, title: "Couldn't save the link",
                             detail: "Open Marginalia and paste it there."), after: 2)
        }
    }

    // Prefer a web URL; fall back to plain text (e.g., X shares URLs as text).
    private func sharedText() async -> String? {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL, !url.isFileURL {
                return url.absoluteString
            }
        }
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            if let text = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String { return text }
        }
        return nil
    }

    private func finish(_ card: ShareCard, after seconds: Double) {
        let host = UIHostingController(rootView: card)
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor), host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor), host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        UIAccessibility.post(notification: .announcement, argument: "\(card.title). \(card.detail)")
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            extensionContext?.completeRequest(returningItems: nil)
        }
    }
}

private struct ShareCard: View {
    let symbol: String, tint: Color, title: String, detail: String
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack {
            Spacer()
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .bold)).foregroundStyle(tint)
                    .frame(width: 40, height: 40)
                    .background(Color(uiColor: .tertiarySystemFill), in: .rect(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(Color(uiColor: .separator).opacity(0.5)))
            .padding(.horizontal, 12).padding(.bottom, 8)
            .offset(y: shown || reduceMotion ? 0 : 120).opacity(shown ? 1 : 0)
        }
        .onAppear { withAnimation(reduceMotion ? .easeOut(duration: 0.12) : .interpolatingSpring(mass: 1, stiffness: 260, damping: 26)) { shown = true } }
    }
}
