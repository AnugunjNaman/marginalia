import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

@MainActor @Observable final class ModelCatalog {
    enum List: Equatable { case loading, loaded([ModelInfo]), failed(String) }
    private(set) var lists: [Provider: List] = [:]
    private(set) var choices: [AITask: ModelChoice] = [:]

    var providers: [Provider] { Provider.allCases.filter { lists[$0] != nil } }
    var isLoading: Bool { lists.values.contains(.loading) }
    var problems: [(provider: Provider, message: String)] {
        providers.compactMap { provider in if case .failed(let message) = lists[provider] { (provider, message) } else { nil } }
    }

    func load(_ backend: any LibraryBackend) async {
        readChoices(backend)
        let ready = Provider.allCases.filter(backend.hasKey)
        lists = Dictionary(uniqueKeysWithValues: ready.map { provider in
            if case .loaded? = lists[provider] { (provider, lists[provider]!) } else { (provider, .loading) }
        })
        await withTaskGroup(of: (Provider, List).self) { group in
            for provider in ready {
                group.addTask {
                    do { return (provider, .loaded(try await backend.models(for: provider))) }
                    catch { return (provider, .failed((error as? AppFailure)?.message ?? error.localizedDescription)) }
                }
            }
            for await (provider, list) in group where lists[provider] != nil { lists[provider] = list }
        }
        readChoices(backend)
    }

    func models(_ provider: Provider, for task: AITask) -> [ModelInfo] {
        guard case .loaded(let models) = lists[provider] else { return [] }
        return models.filter { $0.canTranscribe == (task == .transcription) }
    }

    func name(of choice: ModelChoice) -> String {
        if choice.isOnDevice { return String(localized: "On This Device") }
        if case .loaded(let models) = lists[choice.provider], let model = models.first(where: { $0.modelID == choice.modelID }) { return model.name }
        return choice.modelID
    }

    func choose(_ choice: ModelChoice?, for task: AITask, _ backend: any LibraryBackend) {
        Task { await backend.setChoice(choice, for: task); readChoices(backend) }
    }

    private func readChoices(_ backend: any LibraryBackend) {
        choices = AITask.allCases.reduce(into: [:]) { $0[$1] = backend.choice(for: $1) }
    }
}

extension AITask {
    var title: LocalizedStringKey {
        switch self { case .reading: "Reading"; case .research: "My Research"; case .ideas: "Ideas"; case .transcription: "Transcription" }
    }
    var explanation: LocalizedStringKey {
        switch self {
        case .reading: "Summaries of papers, blogs and tweets"
        case .research: "How a source helps your work, and your brief"
        case .ideas: "Writing up what you said"
        case .transcription: "Turning speech into text"
        }
    }
}

struct ModelRow: View {
    let task: AITask
    let catalog: ModelCatalog
    @Environment(AppModel.self) private var model

    var body: some View {
        AdaptiveRow(spacing: Space.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text(task.title).type(.body, weight: .medium).foregroundStyle(Theme.text)
                Text(task.explanation).type(.caption).foregroundStyle(Theme.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Menu {
                ForEach(catalog.providers) { provider in
                    let models = catalog.models(provider, for: task)
                    if !models.isEmpty {
                        Picker(provider.title, selection: selection) {
                            ForEach(models) { Text($0.name).tag(Optional(ModelChoice(provider: provider, modelID: $0.modelID))) }
                        }
                        .pickerStyle(.inline)
                    }
                }
                if task == .transcription {
                    Picker("Private", selection: selection) { Text("On This Device").tag(Optional(ModelChoice.onDevice)) }.pickerStyle(.inline)
                }
                Divider()
                Button("Choose for Me") { catalog.choose(nil, for: task, model.backend) }
            } label: {
                HStack(spacing: 5) {
                    Text(current).type(.body).lineLimit(1).truncationMode(.middle)
                    if !catalog.providers.isEmpty { Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold)) }
                }
                .foregroundStyle(Theme.secondary).contentShape(.rect)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .shimmer(catalog.isLoading && catalog.choices[task] != nil)
            .disabled(catalog.providers.isEmpty)
            .accessibilityLabel(Text(task.title)).accessibilityValue(current)
        }
        .frame(minHeight: Metrics.control)
    }

    private var selection: Binding<ModelChoice?> { Binding { catalog.choices[task] } set: { catalog.choose($0, for: task, model.backend) } }

    private var current: String {
        if let choice = catalog.choices[task] { return catalog.name(of: choice) }
        return task == .transcription ? String(localized: "On This Device") : String(localized: "Add a Key First")
    }
}
