import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI
import UniformTypeIdentifiers

struct StorageSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var info: StorageInfo?
    @State private var freeing = WorkButton.Phase.idle
    @State private var freed: Int64?
    @State private var picksFolder = false
    @State private var problem: String?

    var body: some View {
        Section {
            Group {
                LabeledContent {
                    HStack(spacing: Space.s) {
                        Text(info?.folder ?? String(localized: "Not Chosen Yet")).truncationMode(.middle).lineLimit(1)
                        if model.chooseFolder != nil { Button("Change…") { picksFolder = true }.buttonStyle(.inlineFilled) }
                    }
                } label: { name("Folder") }
                if let problem { Text(problem).type(.caption).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true) }
                LabeledContent { Text(info?.itemCount ?? 0, format: .number).monospacedDigit().contentTransition(.numericText()) } label: { name("Items") }
                if let info, info.totalBytes > 0 { meter(info) }
            }
            .listRowBackground(Theme.card)
        } header: { Text("Library") } footer: {
            Text(info?.isInICloud == false ? "This folder isn’t in iCloud Drive, so it doesn’t sync to your other devices." : "Freeing up space removes local copies of PDFs and recordings that are safe in iCloud. They download again when you open them.")
                .foregroundStyle(Theme.muted)
        }
        .task { info = await model.backend.storage() }
        .fileImporter(isPresented: $picksFolder, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            Task { problem = await model.chooseFolder?(url); info = await model.backend.storage() }
        }
    }

    private func name(_ title: LocalizedStringKey) -> some View { Text(title).type(.body, weight: .medium).foregroundStyle(Theme.text) }

    private func meter(_ info: StorageInfo) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                name("On This Device")
                Spacer()
                Text("\(bytes(info.onDeviceBytes)) of \(bytes(info.totalBytes))").monospacedDigit().foregroundStyle(Theme.secondary).contentTransition(.numericText())
            }
            Capsule().fill(Theme.pressed).frame(height: 6).overlay(alignment: .leading) {
                GeometryReader { Capsule().fill(Theme.text).frame(width: max(6, $0.size.width * min(1, Double(info.onDeviceBytes) / Double(info.totalBytes)))) }
            }
            .accessibilityHidden(true)
            if info.isInICloud {
                HStack(spacing: Space.s) {
                    WorkButton(title: "Free Up Space", working: "Freeing Up Space", phase: freeing, action: free).buttonStyle(.quiet)
                    if let freed { Text(freed > 0 ? "Freed \(bytes(freed))" : "Nothing to free right now").type(.body).foregroundStyle(Theme.secondary).transition(.opacity) }
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
        .animation(Motion.respecting(reduceMotion, Motion.settle), value: info)
        .animation(Motion.respecting(reduceMotion, Motion.fade), value: freed)
    }

    private func bytes(_ count: Int64) -> String { count.formatted(.byteCount(style: .file)) }

    private func free() {
        freeing = .working; freed = nil
        Task {
            do { freed = try await model.backend.freeUpSpace(); info = await model.backend.storage(); freeing = .done }
            catch { model.report(error) }
            try? await Task.sleep(for: .seconds(1.6))
            freeing = .idle
        }
    }
}
