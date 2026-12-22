import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

public struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    enum Pane: Hashable { case ai, prompts, general }
    @State private var pane: Pane
    @State private var prompts: PromptStore
    private let openPrompt: PromptKind
    init(pane: Pane, prompts: PromptStore = PromptStore(), openPrompt: PromptKind = .paper) {
        _pane = State(initialValue: pane); _prompts = State(initialValue: prompts); self.openPrompt = openPrompt
    }
    public init() { self.init(pane: .ai) }

    public var body: some View {
        TabView(selection: $pane) {
            Tab("AI", systemImage: "key", value: .ai) { form { AISettings() } }
            Tab("Prompts", systemImage: "text.quote", value: .prompts) { PromptSettings(store: prompts, selection: openPrompt) }
            Tab("General", systemImage: "gearshape", value: .general) { form { AppearanceSection(); StorageSection() } }
        }
        .frame(width: pane == .prompts ? 820 : 540, height: pane == .general ? 420 : 600)
        .task { await prompts.load(model.backend) }
        .dismissalConfirmationDialog("Save Changes to Your Prompts?", shouldPresent: prompts.hasUnsaved) {
            Button("Save") { Task { if await prompts.saveAll(model.backend) { dismiss() } } }
            Button("Don’t Save", role: .destructive) { PromptKind.allCases.forEach(prompts.revert); dismiss() }
        } message: { Text("If you close Settings now, your changes are lost.") }
    }
    #else
    @State private var prompts = PromptStore()
    public init() {}
    public var body: some View {
        NavigationStack {
            form { AISettings(); promptsRow; AppearanceSection(); StorageSection() }
                .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task { await prompts.load(model.backend) }
        .interactiveDismissDisabled(prompts.hasUnsaved)
    }

    private var promptsRow: some View {
        Section {
            NavigationLink { PromptSettings(store: prompts) } label: {
                LabeledContent("Prompts") { if prompts.customCount > 0 { Text("\(prompts.customCount) Edited") } }.type(.body, weight: .medium)
            }
            .listRowBackground(Theme.card)
        } footer: { Text("Read and change the instructions sent to the AI.").foregroundStyle(Theme.muted) }
    }
    #endif

    private func form(@ViewBuilder _ content: () -> some View) -> some View {
        Form(content: content).formStyle(.grouped).scrollContentBackground(.hidden).background { Theme.app.ignoresSafeArea() }
    }
}

private struct AISettings: View {
    @Environment(AppModel.self) private var model
    @State private var catalog = ModelCatalog()

    var body: some View {
        Section {
            ForEach(Provider.allCases) { provider in KeyRow(provider: provider) { reload() }.alignmentGuide(.listRowSeparatorLeading) { $0[.leading] } }.listRowBackground(Theme.card)
        } header: { Text("API Keys") } footer: {
            Text("One key is enough. Most providers charge by use, separately from chat subscriptions such as ChatGPT or Claude. Keys stay in your Keychain, never in your Research folder.").foregroundStyle(Theme.muted)
        }
        Section {
            ForEach(AITask.allCases) { ModelRow(task: $0, catalog: catalog) }.listRowBackground(Theme.card)
            ForEach(catalog.problems, id: \.provider) { problem in
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    Text("\(problem.provider.title): \(problem.message)").type(.caption).foregroundStyle(Theme.danger)
                    Spacer(minLength: 0)
                    Button("Try Again") { reload() }.buttonStyle(.inlineFilled)
                }
                .listRowBackground(Theme.card)
            }
        } header: { Text("Models") } footer: {
            Text("To write summaries and ideas, Marginalia sends the text of a source, related parts of your research and your recordings to the provider you choose here. Folders you keep private are never sent.").foregroundStyle(Theme.muted)
        }
        .task { await catalog.load(model.backend) }
    }
    private func reload() { Task { await catalog.load(model.backend) } }
}

private struct AppearanceSection: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var model = model
        Section {
            Picker(selection: $model.appearance) {
                Text("System").tag(Appearance.system)
                Text("Light").tag(Appearance.light)
                Text("Dark").tag(Appearance.dark)
            } label: { Text("Appearance").type(.body, weight: .medium).foregroundStyle(Theme.text) }
            #if os(macOS)
            .pickerStyle(.segmented)
            #else
            // Use menu style on iOS so the segmented control doesn't crowd the label.
            .pickerStyle(.menu).tint(Theme.secondary)
            #endif
            .listRowBackground(Theme.card)
        }
    }
}
