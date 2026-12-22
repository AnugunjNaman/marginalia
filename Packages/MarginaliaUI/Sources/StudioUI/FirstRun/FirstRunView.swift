import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

/// Pass `nil` for `folderStep` once the research folder is configured to advance to the next step.
public struct FirstRunView: View {
    enum Step: Int, CaseIterable { case folder, key, link }

    let folderStep: AnyView?
    let onDone: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var keyDone: Bool
    @State private var folderName: String?
    @State private var savedProvider: Provider?

    public init(folderStep: AnyView?, onDone: @escaping () -> Void) { self.init(folderStep: folderStep, keyDone: false, onDone: onDone) }
    init(folderStep: AnyView?, keyDone: Bool, onDone: @escaping () -> Void) {
        self.folderStep = folderStep; self.onDone = onDone
        _keyDone = State(initialValue: keyDone)
    }

    private var current: Step { folderStep != nil ? .folder : keyDone ? .link : .key }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.xxl) {
                VStack(alignment: .leading, spacing: Space.s) {
                    LogoMark(size: 76, animated: true).accessibilityHidden(true).padding(.bottom, Space.m)
                    Text("Marginalia").type(.title).foregroundStyle(Theme.text).accessibilityAddTraits(.isHeader)
                    Text("Papers, posts and your own ideas in one place, each with a note on how it could help your research.")
                        .type(.reading).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 0) {
                    step(.folder, "Your Research Folder", done: folderName) { folderStep }
                    step(.key, "A Key for the AI", done: savedProvider.map { String(localized: "\($0.title) works") } ?? String(localized: "Later, in Settings")) {
                        FirstKey { savedProvider = $0; withAnimation(motion) { keyDone = true } }
                    }
                    step(.link, "Your First Link", done: nil) { FirstLink(finish: onDone) }
                }
            }
            .padding(.horizontal, Metrics.page + 4).padding(.vertical, Space.xxl + Space.s)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background { Theme.app.ignoresSafeArea() }
        #if os(macOS)
        .background { AllowsQuitting() }
        #endif
        .animation(motion, value: current)
        .task(id: folderStep == nil) { if folderStep == nil { folderName = await model.backend.storage().folder ?? String(localized: "Ready") } }
    }

    private var motion: Animation { Motion.respecting(reduceMotion, Motion.soft) }

    private func step(_ step: Step, _ title: LocalizedStringKey, done: String?, @ViewBuilder content: () -> some View) -> some View {
        let isDone = step.rawValue < current.rawValue, isCurrent = step == current
        return HStack(alignment: .top, spacing: Space.l) {
            VStack(spacing: Space.s) {
                StepMark(number: step.rawValue + 1, state: isCurrent ? .current : !isDone ? .ahead : step == .key && savedProvider == nil ? .skipped : .done)
                if step != .link { Rectangle().fill(Theme.line).frame(width: 1).frame(maxHeight: .infinity) }
            }
            VStack(alignment: .leading, spacing: Space.m) {
                let name = Text(title).type(.heading).foregroundStyle(isCurrent ? Theme.text : Theme.muted).accessibilityAddTraits(.isHeader)
                let result = isDone ? done.map { Text($0).type(.body).foregroundStyle(Theme.muted) } : nil
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: Space.s) { name; result }.lineLimit(1)
                    VStack(alignment: .leading, spacing: 1) { name; result }
                }
                .frame(minHeight: StepMark.size)
                if isCurrent { content().transition(.opacity) }
            }
            .padding(.bottom, step == .link ? 0 : isCurrent ? Space.xl : Space.l)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

#if os(macOS)
// Allow Cmd+Q while the modal setup sheet is open.
private struct AllowsQuitting: NSViewRepresentable {
    final class Finder: NSView {
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); window?.preventsApplicationTerminationWhenModal = false }
    }
    func makeNSView(context: Context) -> Finder { Finder() }
    func updateNSView(_ view: Finder, context: Context) {}
}
#endif

private struct StepMark: View {
    enum State: Equatable { case ahead, current, done, skipped }
    let number: Int, state: State
    static let size: CGFloat = 26
    var body: some View {
        ZStack {
            Circle().fill(state == .current ? Theme.text : Theme.hover)
            if state == .done { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.success).transition(.scale(scale: 0.4).combined(with: .opacity)) }
            else { Text(number, format: .number).type(.caption, weight: .semibold).monospacedDigit().foregroundStyle(state == .current ? Theme.inverse : Theme.muted) }
        }
        .frame(width: Self.size, height: Self.size)
        .accessibilityLabel(state == .done ? "Done" : state == .skipped ? "Skipped" : "Step \(number)")
    }
}

private struct FirstKey: View {
    let finish: (Provider?) -> Void
    @Environment(AppModel.self) private var model
    @State private var provider = Provider.anthropic
    @State private var check = KeyCheck()

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            Text("It reads and summarizes what you add, using your own account. One key is enough. Without one, links are still saved and wait for their summaries.")
                .type(.body).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            Picker("Provider", selection: $provider) { ForEach(Provider.allCases) { Text($0.title).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().disabled(check.state == .checking)
            KeyEntry(provider: provider, check: check) { finish(provider) }
            Button("Add One Later") { finish(nil) }.buttonStyle(.inline).padding(.leading, -8)
        }
        .onChange(of: provider) { check.state = .idle }
        .onAppear { if let ready = Provider.allCases.first(where: model.backend.hasKey) { finish(ready) } }
    }
}

private struct FirstLink: View {
    let finish: () -> Void
    @Environment(AppModel.self) private var model
    @State private var text = ""
    @State private var problem: String?
    @State private var isAdding = false
    @FocusState private var focused: Bool

    var body: some View {
        let plan = AddPlan(text)
        VStack(alignment: .leading, spacing: Space.m) {
            VStack(alignment: .leading, spacing: Space.s) {
                TextField("First Link", text: $text, prompt: Text("Paste an arXiv, blog or X link").foregroundStyle(Theme.muted))
                    .type(.reading).bareField().focused($focused).onSubmit { add(plan) }
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never).keyboardType(.URL)
                    #endif
                    .padding(.horizontal, 12).frame(minHeight: Metrics.control + 8)
                    .fieldSurface(focused: focused, radius: Radius.row)
                if problem != nil || !plan.isEmpty { DestinationLine(plan: plan, existing: nil, added: [], problem: problem).padding(.leading, 12) }
            }
            FlowRow {
                Button("Add and Start") { add(plan) }.buttonStyle(.primary).disabled(plan.isEmpty || isAdding)
                Button("Start Without One", action: finish).buttonStyle(.quiet)
            }
        }
        .onAppear { focused = true }
        .onChange(of: text) { problem = nil }
    }

    private func add(_ plan: AddPlan) {
        guard !plan.isEmpty, !isAdding else { return }
        isAdding = true
        Task {
            do { for entry in plan.entries { try await model.tryAdd(entry.input) }; finish() }
            catch { problem = (error as? AppFailure)?.message ?? error.localizedDescription }
            isAdding = false
        }
    }
}
