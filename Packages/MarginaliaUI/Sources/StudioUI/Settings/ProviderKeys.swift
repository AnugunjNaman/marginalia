import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

extension Provider {
    var note: LocalizedStringKey? {
        switch self {
        case .gemini: "On Google’s free tier, Google may use what you send to improve its products. The paid tier doesn’t."
        case .openCode: "Works with a Go plan or with Console credit. With Go, recordings are turned into text on this device."
        case .anthropic, .openAI: nil
        }
    }
    var keyPage: URL {
        switch self {
        case .anthropic: URL(string: "https://console.anthropic.com/settings/keys")!
        case .openAI: URL(string: "https://platform.openai.com/api-keys")!
        case .gemini: URL(string: "https://aistudio.google.com/apikey")!
        case .openCode: URL(string: "https://opencode.ai/auth")!
        }
    }
}

@MainActor @Observable final class KeyCheck {
    enum State: Equatable { case idle, checking, works, problem(String) }
    var state = State.idle

    /// Validates before saving. On non-auth errors (e.g. offline), saves a first key unchecked but preserves an existing key.
    func save(_ raw: String, for provider: Provider, _ backend: any LibraryBackend) async -> Bool {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, state != .checking else { return false }
        state = .checking
        do {
            var doubt: String?
            do { try await backend.checkKey(key, for: provider) } catch let failure as AppFailure where failure.kind != .badKey { doubt = failure.message }
            if let doubt, backend.hasKey(provider) {
                state = .problem(String(localized: "The new key couldn’t be checked, so your current one stays. \(doubt)"))
                return false
            }
            try await backend.setKey(key, for: provider)
            state = doubt.map { .problem(String(localized: "The key is saved but couldn’t be checked. \($0)")) } ?? .works
            return true
        } catch { state = .problem(Self.words(error)); return false }
    }

    func check(_ provider: Provider, _ backend: any LibraryBackend) async {
        state = .checking
        do { _ = try await backend.models(for: provider); state = .works } catch { state = .problem(Self.words(error)) }
    }
    static func words(_ error: any Error) -> String { (error as? AppFailure)?.message ?? error.localizedDescription }
}

struct KeyRow: View {
    let provider: Provider
    var changed: () -> Void = {}
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var hasKey = false
    @State private var isEditing = false
    @State private var check = KeyCheck()
    @State private var asksToRemove = false

    init(provider: Provider, isEditing: Bool = false, state: KeyCheck.State = .idle, changed: @escaping () -> Void = {}) {
        self.provider = provider; self.changed = changed
        _isEditing = State(initialValue: isEditing)
        let check = KeyCheck(); check.state = state
        _check = State(initialValue: check)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: Space.s) {
                Text(provider.title).type(.body, weight: .medium).foregroundStyle(Theme.text).lineLimit(1).minimumScaleFactor(0.7)
                Spacer(minLength: Space.s)
                if hasKey, !isEditing {
                    Label(check.state == .works ? "Works" : "Saved", systemImage: "checkmark.circle.fill").type(.body).foregroundStyle(Theme.success).labelIconToTitleSpacing(5).lineLimit(1).labelStyle(StatusLabelStyle(iconOnly: typeSize.isAccessibilitySize)).contentTransition(.opacity)
                    Menu("More", systemImage: "ellipsis") {
                        Button("Check Key") { Task { await check.check(provider, model.backend); refresh() } }
                        Button("Replace Key") { isEditing = true }
                        SwiftUI.Link("Manage Keys at \(provider.title)", destination: provider.keyPage)
                        Divider()
                        Button("Remove Key", role: .destructive) { asksToRemove = true }
                    }
                    .labelStyle(.iconOnly).menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).foregroundStyle(Theme.secondary).fixedSize()
                } else if !isEditing { Button(typeSize.isAccessibilitySize ? "Add" : "Add Key") { isEditing = true }.buttonStyle(.inlineFilled).accessibilityLabel("Add \(provider.title) Key") }
                else { Button("Cancel") { isEditing = false; check.state = .idle }.buttonStyle(.inline).padding(.trailing, -8) }
            }
            .frame(minHeight: Metrics.inline)
            if isEditing { KeyEntry(provider: provider, check: check) { isEditing = false; refresh() }.transition(.opacity) }
            else if case .problem(let message) = check.state { Text(message).type(.caption).foregroundStyle(Theme.danger) }
            else if check.state == .checking { Text("Checking the key").type(.caption).foregroundStyle(Theme.muted).shimmer() }
        }
        .animation(Motion.respecting(reduceMotion, Motion.soft), value: isEditing)
        .animation(Motion.respecting(reduceMotion, Motion.soft), value: hasKey)
        .onAppear { hasKey = model.backend.hasKey(provider) }
        .confirmationDialog("Remove \(provider.title) Key?", isPresented: $asksToRemove) {
            Button("Remove Key", role: .destructive) { remove() }
        } message: { Text("Anything that uses \(provider.title) waits until you add a key again.") }
    }

    private func refresh() { hasKey = model.backend.hasKey(provider); changed() }

    private func remove() {
        Task {
            do { try await model.backend.setKey(nil, for: provider); check.state = .idle } catch { check.state = .problem(KeyCheck.words(error)) }
            refresh()
        }
    }
}

struct KeyEntry: View {
    let provider: Provider
    let check: KeyCheck
    let saved: () -> Void
    @Environment(AppModel.self) private var model
    @State private var key = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            AdaptiveRow {
                SecureField("\(provider.title) API Key", text: $key, prompt: Text("Paste your key").foregroundStyle(Theme.muted))
                    .labelsHidden().type(.body).bareField().focused($focused).onSubmit(save)
                    .textContentType(nil).autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .padding(.horizontal, 10).frame(minHeight: Metrics.control)
                    .fieldSurface(focused: focused)
                WorkButton(title: "Save", working: "Checking", done: "Works", phase: phase, action: save).buttonStyle(.primary).disabled(key.isEmpty)
            }
            if case .problem(let message) = check.state { Text(message).type(.caption).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true) }
            if let note = provider.note { Text(note).type(.caption).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true) }
            SwiftUI.Link(destination: provider.keyPage) { Label("Get a Key from \(provider.title)", systemImage: "arrow.up.right").labelStyle(TrailingIconLabelStyle()) }
                .type(.caption, weight: .medium).foregroundStyle(Theme.signal)
        }
        .onAppear { focused = true }
        .onChange(of: key) { if case .problem = check.state { check.state = .idle } }
    }

    private var phase: WorkButton.Phase { switch check.state { case .checking: .working; case .works: .done; default: .idle } }

    private func save() {
        Task {
            guard await check.save(key, for: provider, model.backend) else { return }
            key = ""
            if check.state == .works { try? await Task.sleep(for: .seconds(0.8)) }
            saved()
        }
    }
}

private struct StatusLabelStyle: LabelStyle {
    let iconOnly: Bool
    func makeBody(configuration: Configuration) -> some View {
        if iconOnly { configuration.icon.accessibilityLabel(Text("Key Saved")) } else { HStack(spacing: 5) { configuration.icon; configuration.title } }
    }
}

struct TrailingIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View { HStack(spacing: 3) { configuration.title; configuration.icon.imageScale(.small) } }
}
