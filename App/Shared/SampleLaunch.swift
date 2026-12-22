#if DEBUG
import AppState
import Foundation
import MarginaliaAI
import MarginaliaCore

@MainActor enum SampleLaunch {
    static func backend() -> SampleBackend? {
        let options = LaunchOptions.shared
        guard ["sample-data", "sample-files", "empty", "rows"].contains(where: options.has) else { return nil }
        SampleBackend.filesFolder = options["sample-files"].map { URL(filePath: $0) }
        return SampleBackend(empty: options.has("empty"), extraRows: options["rows"].flatMap(Int.init) ?? 0)
    }

    static func live() -> LiveBackend? {
        guard let path = LaunchOptions.shared["library"] else { return nil }
        let defaults = UserDefaults(suiteName: "me.anugunj.marginalia.debug")!
        let keys = KeyStore(service: "me.anugunj.marginalia.debug")
        let ai = AIWriter(keys: keys, defaults: defaults)
        if let key = ProcessInfo.processInfo.environment["MARGINALIA_OPENCODE_KEY"] { try? ai.setKey(key, for: .openCode) }
        let root = URL(filePath: path, directoryHint: .isDirectory)
        return LiveBackend(ai: ai, defaults: defaults, fixed: (root.appending(path: "Research"), root.appending(path: "Index")))
    }
}
#endif
