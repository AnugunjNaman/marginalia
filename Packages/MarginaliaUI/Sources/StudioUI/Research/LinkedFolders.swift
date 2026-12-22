#if os(macOS)
import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

struct LinkedFolders: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var folders: [LinkedFolder] = []
    @State private var unlinking: LinkedFolder?
    @State private var choosesFolder = false
    @State private var picked: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            ForEach(folders) { folder in
                row(folder)
                Hairline()
            }
            Text(folders.isEmpty ? "Working on a paper? Link its folder and it stays up to date here. The files stay where they are." : "Linked folders are read, never changed.")
                .type(.body).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Link a Folder") { choosesFolder = true }.buttonStyle(.quiet).padding(.top, Space.xs)
        }
        .animation(Motion.respecting(reduceMotion, Motion.soft), value: folders)
        .task(id: model.sidebar.counts) { await load() }
        .fileImporter(isPresented: $choosesFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url): picked = url
            case .failure(let error): model.report(error)
            }
        }
        // Prompt for AI access consent before linking or indexing the folder.
        .confirmationDialog("Can the AI Read “\(picked?.lastPathComponent ?? "")”?", isPresented: Binding { picked != nil } set: { if !$0 { picked = nil } }, presenting: picked) { url in
            Button("Let the AI Read It") { link(url, neverSend: false) }
            Button("Keep Private from AI") { link(url, neverSend: true) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Its text would be sent to your AI provider to write your brief and to find uses for what you save. If you keep it private, you can still search it here.")
        }
        .confirmationDialog("Unlink “\(unlinking?.name ?? "")”?", isPresented: Binding { unlinking != nil } set: { if !$0 { unlinking = nil } }, presenting: unlinking) { folder in
            Button("Unlink") { change { try await $0.unlinkFolder(folder.id) } }
        } message: { _ in
            Text("Its papers leave Marginalia, and notes you added to them move to the Trash. The original files aren’t touched.")
        }
    }

    private func row(_ folder: LinkedFolder) -> some View {
        HStack(alignment: .top, spacing: Space.m) {
            Image(systemName: "folder").font(.system(size: Metrics.icon, weight: .medium)).foregroundStyle(Theme.secondary).frame(width: 18).padding(.top, 1).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(folder.name).type(.rowTitle).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
                    Text(status(folder)).type(.caption).foregroundStyle(Theme.muted)
                }
                .help(folder.path)
                Toggle(isOn: Binding { folder.neverSend } set: { on in var new = folder; new.neverSend = on; change { [new] in try await $0.updateLinkedFolder(new) } }) {
                    Text("Keep Private from AI").type(.body).foregroundStyle(Theme.secondary).fixedSize()
                }
                .toggleStyle(.switch).controlSize(.mini)
                .help("You can still search it here, but its text is never sent to an AI provider.")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Menu("More", systemImage: "ellipsis") {
                Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: folder.path)]) }
                Button("Unlink", systemImage: "minus.circle") { unlinking = folder }
            }
            .labelStyle(.iconOnly).menuStyle(.button).menuIndicator(.hidden).buttonStyle(.icon).fixedSize()
            .padding(.trailing, (Metrics.icon - Metrics.control) / 2)
        }
        .padding(.vertical, Space.xs)
    }

    private func status(_ folder: LinkedFolder) -> String {
        let files = String(localized: "\(folder.fileCount) files")
        guard let read = folder.lastIndexed else { return files + String(localized: ", not read yet") }
        return files + String(localized: ", read \(read.ago)")
    }

    private func link(_ url: URL, neverSend: Bool) {
        change { backend in try await withAccess(to: [url]) { try await backend.linkFolder(url, neverSend: neverSend) } }
    }

    private func load() async { folders = await model.backend.linkedFolders() }

    private func change(_ work: @escaping @MainActor (any LibraryBackend) async throws -> Void) {
        Task {
            do { try await work(model.backend) } catch { model.report(error) }
            await load()
        }
    }
}
#endif
