import Foundation
import MarginaliaCore
import Security
import Synchronization

/// Keychain storage for API keys; prefers iCloud Keychain, falling back to local keychains when unsigned.
public final class KeyStore: Sendable {
    private enum Place: CaseIterable {
        case synced, device
        #if os(macOS)
        case login          // legacy macOS keychain fallback for unsigned builds
        #endif

        var isProtected: Bool { self == .synced || self == .device }
    }

    private struct Known {
        var key: String?
        var at: ContinuousClock.Instant
    }

    private let service: String
    private let known = Mutex<[Provider: Known]>([:])

    public init(service: String = "com.marginalia.api-keys") { self.service = service }

    /// Memoizes Keychain lookups; rechecks missing keys every 15s in case one syncs via iCloud.
    func key(_ provider: Provider) -> String? {
        known.withLock { known in
            if let entry = known[provider], entry.key != nil || entry.at.duration(to: .now) < .seconds(15) { return entry.key }
            let key = Place.allCases.lazy.compactMap { self.read(provider, $0) }.first
            known[provider] = Known(key: key, at: .now)
            return key
        }
    }

    /// Clears cached key after auth failure so a rotated synced key can be reloaded.
    func recheck(_ provider: Provider) { known.withLock { $0[provider] = nil } }

    /// In-memory override for tests.
    func remember(_ key: String, for provider: Provider) { known.withLock { $0[provider] = Known(key: key, at: .now) } }

    /// Trims whitespace and rejects non-printable/non-ASCII bytes unsafe for HTTP headers.
    static func clean(_ key: String, for provider: Provider) throws -> String {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
            throw AppFailure(.badKey, "That doesn't look like an API key. Copy it again from \(provider.title).")
        }
        return key
    }

    func set(_ key: String?, for provider: Provider) throws {
        let key = try key.flatMap { $0.isBlank ? nil : try Self.clean($0, for: provider) }
        try known.withLock { known in
            known[provider] = nil
            guard let key else {
                for place in Place.allCases { SecItemDelete(query(provider, place) as CFDictionary) }
                return
            }
            let content: [CFString: Any] = [kSecValueData: Data(key.utf8), kSecAttrLabel: "Marginalia: \(provider.title) API key"]
            var status = errSecSuccess
            for place in Place.allCases {
                let query = query(provider, place)
                status = SecItemUpdate(query as CFDictionary, content as CFDictionary)
                if status == errSecItemNotFound {
                    var item = query.merging(content) { $1 }
                    if place.isProtected { item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock }
                    status = SecItemAdd(item as CFDictionary, nil)
                }
                guard status == errSecSuccess else { continue }
                // Remove copies from other keychains to prevent stale keys.
                for other in Place.allCases where other != place { SecItemDelete(self.query(provider, other) as CFDictionary) }
                break
            }
            guard status == errSecSuccess else {
                throw AppFailure(.other, "The Keychain couldn't save the key (error \(status)). Unlock your keychain and try again.")
            }
            known[provider] = Known(key: key, at: .now)
        }
    }

    private func query(_ provider: Provider, _ place: Place) -> [CFString: Any] {
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: provider.rawValue]
        switch place {
        case .synced: query[kSecUseDataProtectionKeychain] = true; query[kSecAttrSynchronizable] = true
        case .device: query[kSecUseDataProtectionKeychain] = true
        #if os(macOS)
        case .login: break
        #endif
        }
        return query
    }

    private func read(_ provider: Provider, _ place: Place) -> String? {
        var query = query(provider, place)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
