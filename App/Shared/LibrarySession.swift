import AppState
import DesignSystem
import MarginaliaCore
import MarginaliaStore
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable final class LibrarySession {
    let backend: LiveBackend
    private(set) var isOpen = false
    private(set) var isOpening = false
    var problem: String?

    init(backend: LiveBackend) { self.backend = backend }

    func start() async -> Bool {
        isOpen = await backend.openSaved()
        return isOpen
    }

    #if os(macOS)
    func useICloudDrive() async { await open { try LibraryFolder.create() } }
    #endif

    func use(_ picked: URL) async { await open { try LibraryFolder.choose(picked) } }

    private func open(_ folder: () throws -> URL) async {
        isOpening = true
        defer { isOpening = false }
        do {
            problem = nil
            try await backend.open(folder())
            withAnimation(Motion.soft) { isOpen = true }
        } catch { problem = (error as? AppFailure)?.message ?? error.localizedDescription }
    }
}

struct FolderStep: View {
    @Environment(LibrarySession.self) private var session
    @State private var picks = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            #if os(macOS)
            Text(exists ? "There is already a Research folder in your iCloud Drive. Marginalia can keep your papers, notes and ideas there, next to what is in it now."
                        : "Your papers, notes and ideas go in a Research folder in iCloud Drive. You can open it in Finder, and your iPhone uses the same one.")
                .type(.body).foregroundStyle(Theme.secondary)
            HStack(spacing: Space.s) {
                Button("Use iCloud Drive") { Task { await session.useICloudDrive() } }
                    .buttonStyle(.primary).keyboardShortcut(.defaultAction)
                Button("Choose Another Folder…") { picks = true }.buttonStyle(.quiet)
            }
            .lineLimit(1)
            #else
            Text("Your papers, notes and ideas go in a folder named Research. If your Mac already made one, choose it. If not, choose iCloud Drive.")
                .type(.body).foregroundStyle(Theme.secondary)
            Button { picks = true } label: { Text("Choose Folder").frame(maxWidth: .infinity) }.buttonStyle(.primary)
            #endif
            if let problem = session.problem { Label(problem, systemImage: "exclamationmark.triangle").labelIconToTitleSpacing(6).type(.body).foregroundStyle(Theme.danger) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .disabled(session.isOpening)
        .fileImporter(isPresented: $picks, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url): Task { await session.use(url) }
            case .failure(let error): session.problem = error.localizedDescription
            }
        }
    }

    #if os(macOS)
    private var exists: Bool { FileManager.default.fileExists(atPath: LibraryFolder.defaultURL.path) }
    #endif
}
