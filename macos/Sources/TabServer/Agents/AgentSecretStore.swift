import Foundation
import Security

/// Where provider secrets live, so an API key needn't sit in plain text in
/// `agent-providers.json`: a variable whose value is `keychain:<key>` is filled in from here
/// when the provider starts.
protocol AgentSecretStore: Sendable {
    /// The secrets of `keys` that exist, read together: a locked keychain asks to unlock once.
    /// Throws `AgentSecretStoreLocked` while the store can't be read without the user.
    func secrets(_ keys: Set<String>) throws -> [String: String]
    func set(_ value: String, for key: String) throws
    func remove(_ key: String) throws
}

/// The store can't be read now, such as a keychain that is locked while no one can unlock it.
struct AgentSecretStoreLocked: LocalizedError {
    var errorDescription: String? { "The keychain is locked. Unlock your Mac to use the API keys Tab keeps there." }
}

/// A failure of the store itself.
struct AgentSecretStoreError: LocalizedError {
    var status: OSStatus
    var errorDescription: String? {
        let text = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
        return "The keychain refused: \(text)."
    }
}

/// What resolving a provider's variables did.
struct AgentSecretResolution: Sendable, Equatable {
    /// The variables with every reference that resolved filled in, and the rest left out.
    var environment: [String: String]
    /// Variables whose secret isn't in the store; left out rather than passed as the reference.
    var missing: [String] = []
    /// Variables left out because the store is locked; they resolve once it is unlocked.
    var deferred: [String] = []
}

enum AgentSecrets {
    static let prefix = "keychain:"

    /// The key a value refers to, such as `openrouter` in `keychain:openrouter`; nil for a plain value.
    static func reference(_ value: String) -> String? {
        guard value.hasPrefix(prefix) else { return nil }
        let key = value.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        return key.isEmpty || key.utf8.count > 256 ? nil : key
    }

    /// Fills in `environment`'s references from `store` in one read. A variable whose secret is
    /// missing, or can't be read while the store is locked, is left out: a CLI given the literal
    /// reference would send it as the key. An environment without references never reads the store.
    static func resolve(_ environment: [String: String], store: AgentSecretStore) -> AgentSecretResolution {
        let references = environment.compactMapValues(reference)
        guard !references.isEmpty else { return AgentSecretResolution(environment: environment) }
        var resolution = AgentSecretResolution(environment: environment.filter { references[$0.key] == nil })
        let found: [String: String]
        do {
            found = try store.secrets(Set(references.values))
        } catch {
            resolution.deferred = references.keys.sorted()
            return resolution
        }
        for (variable, key) in references.sorted(by: { $0.key < $1.key }) {
            if let value = found[key] { resolution.environment[variable] = value } else { resolution.missing.append(variable) }
        }
        return resolution
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var store: AgentSecretStore = AgentKeychainStore()

    /// The store references resolve from: the login keychain, unless a test set another.
    static var current: AgentSecretStore {
        get { lock.withLock { store } }
        set { lock.withLock { store = newValue } }
    }
}

/// Generic passwords in the login keychain, under one service, so they never mix with other
/// apps' items. Reads every key asked for in one query, so a locked keychain asks once.
struct AgentKeychainStore: AgentSecretStore {
    var service = "com.hugocxl.tab.agent-secrets"

    func secrets(_ keys: Set<String>) throws -> [String: String] {
        guard !keys.isEmpty else { return [:] }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess: break
        case errSecItemNotFound: return [:]
        case errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled: throw AgentSecretStoreLocked()
        default: throw AgentSecretStoreError(status: status)
        }
        var found: [String: String] = [:]
        for item in (result as? [[String: Any]]) ?? [] {
            guard let account = item[kSecAttrAccount as String] as? String, keys.contains(account),
                  let data = item[kSecValueData as String] as? Data else { continue }
            found[account] = String(decoding: data, as: UTF8.self)
        }
        return found
    }

    func set(_ value: String, for key: String) throws {
        let match: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: key]
        let update = SecItemUpdate(match as CFDictionary, [kSecValueData as String: Data(value.utf8)] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw AgentSecretStoreError(status: update) }
        var item = match
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecAttrLabel as String] = "Tab agent secret: \(key)"
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw AgentSecretStoreError(status: status) }
    }

    func remove(_ key: String) throws {
        let match: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: key]
        let status = SecItemDelete(match as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AgentSecretStoreError(status: status) }
    }
}

/// Secrets in memory, for tests and previews: never the real keychain.
final class AgentMemorySecretStore: AgentSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String]
    /// While true, reads throw `AgentSecretStoreLocked`, as a locked keychain does.
    var locked = false
    /// How many reads the store served, so tests can see reads are batched.
    private(set) var reads = 0

    init(_ values: [String: String] = [:]) { self.values = values }

    func secrets(_ keys: Set<String>) throws -> [String: String] {
        try lock.withLock {
            reads += 1
            if locked { throw AgentSecretStoreLocked() }
            return values.filter { keys.contains($0.key) }
        }
    }

    func set(_ value: String, for key: String) throws { lock.withLock { values[key] = value } }
    func remove(_ key: String) throws { _ = lock.withLock { values.removeValue(forKey: key) } }
}
