import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI
import UniformTypeIdentifiers

struct CitationPicking: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Retained until `fileExporter`'s completion callback reads its counts.
    @State private var file: BibFile?
    @State private var isSaving = false
    @State private var isPreparing = false

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if model.picked != nil {
                    PickingBar(isPreparing: isPreparing).transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(Motion.respecting(reduceMotion, Motion.soft), value: model.picked != nil)
            .onChange(of: model.exportsBibTeX) { if model.exportsBibTeX { prepare() } }
            .fileExporter(isPresented: $isSaving, document: file, contentType: .bibTeX, defaultFilename: "References.bib") { result in
                switch result {
                case .success: finish()
                case .failure(let error): model.report(error)
                }
            }
            .onChange(of: isSaving) { if !isSaving { model.exportsBibTeX = false } }
            .onChange(of: model.picked?.count ?? 0) { _, count in if count > 0 { AccessibilityNotification.Announcement(Words.picked(count)).post() } }
    }

    private func prepare() {
        guard !isPreparing, let ids = model.picked, !ids.isEmpty else { model.exportsBibTeX = false; return }
        isPreparing = true
        Task {
            defer { isPreparing = false }
            var details: [ItemDetail] = []
            for id in ids { if let detail = try? await model.backend.detail(id) { details.append(detail) } }
            // Cancelled while loading details.
            guard model.exportsBibTeX else { return }
            let (text, count) = Citation.file(details)
            guard count > 0 else {
                model.exportsBibTeX = false
                model.show("Those haven\u{2019}t been read yet. Try again when their titles appear.", tone: .problem)
                return
            }
            file = BibFile(text: text, count: count, skipped: ids.count - count)
            isSaving = true
        }
    }

    private func finish() {
        guard let file else { return }
        let saved = file.count == 1 ? "1 reference saved" : "\(file.count.formatted()) references saved"
        model.show(file.skipped == 0 ? saved : "\(saved). \(file.skipped.formatted()) left out, not read yet.", tone: file.skipped == 0 ? .success : .plain)
        model.stopPicking()
    }
}

struct BibFile: FileDocument {
    static let readableContentTypes = [UTType.bibTeX]
    var text: String, count = 0, skipped = 0
    init(text: String, count: Int, skipped: Int) { self.text = text; self.count = count; self.skipped = skipped }
    init(configuration: ReadConfiguration) throws { text = String(decoding: configuration.file.regularFileContents ?? Data(), as: UTF8.self) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: Data(text.utf8)) }
}

extension UTType {
    static let bibTeX = UTType(filenameExtension: "bib", conformingTo: .text) ?? .plainText
}

private struct PickingBar: View {
    let isPreparing: Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        let count = model.picked?.count ?? 0, canPick = model.rows.contains(where: \.canBeCited)
        VStack(spacing: Space.m) {
            HStack(spacing: Space.s) {
                Text(Words.picked(count)).type(.rowTitle).foregroundStyle(Theme.text).monospacedDigit().contentTransition(.numericText())
                    .animation(Motion.fade, value: count)
                Spacer(minLength: 0)
                Button(model.hasPickedAll ? "Select None" : "Select All") { model.pickAll(!model.hasPickedAll) }
                    .buttonStyle(.plain).type(.body, weight: .medium).foregroundStyle(canPick ? Theme.secondary : Theme.muted)
                    .contentShape(.rect.inset(by: -10)).disabled(!canPick)
            }
            .lineLimit(1)
            HStack(spacing: Space.s) {
                Button("Cancel") { model.stopPicking() }.buttonStyle(.quiet).keyboardShortcut(.cancelAction)
                Button { model.exportsBibTeX = true } label: {
                    Text("Export BibTeX").opacity(isPreparing ? 0 : 1).overlay { if isPreparing { ProgressView().controlSize(.small) } }
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.primary).disabled(count == 0 || isPreparing).help("Save a .bib File (⇧⌘E)")
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Space.l)
        .background(Theme.raised)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
        .accessibilityElement(children: .contain).accessibilityLabel("Export References")
    }
}

struct PickMark: View {
    let isPicked: Bool, isAvailable: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 17, weight: isPicked ? .semibold : .regular))
            .foregroundStyle(isPicked ? Theme.text : Theme.muted.opacity(0.7))
            .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace.offUp))
            .animation(Motion.respecting(reduceMotion, Motion.pop), value: isPicked)
            .opacity(isAvailable ? 1 : 0).frame(width: 20).padding(.top, 1)
            .accessibilityHidden(true)
    }
}

struct PickButton: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Button("Select", systemImage: model.picked == nil ? "checkmark.circle" : "checkmark.circle.fill") {
            if model.picked == nil { model.startPicking() } else { model.stopPicking() }
        }
        .help(model.picked == nil ? "Select Papers for a BibTeX File (⇧⌘E)" : "Stop Selecting")
        .disabled(model.picked == nil && !model.rows.contains(where: \.canBeCited))
    }
}
