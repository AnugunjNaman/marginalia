import Foundation

/// App-group inbox shared between Marginalia-iOS and Marginalia-Share (compiled into both targets).
enum SharedInbox {
    static let group = Bundle.main.object(forInfoDictionaryKey: "AppGroup") as? String ?? ""

    static var directory: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?.appending(path: "Inbox", directoryHint: .isDirectory)
    }

    static func write(_ text: String) throws {
        guard let directory else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let entry = ["text": text, "addedAt": ISO8601DateFormatter().string(from: .now)]
        try JSONEncoder().encode(entry).write(to: directory.appending(path: UUID().uuidString + ".json"), options: .atomic)
    }
}
