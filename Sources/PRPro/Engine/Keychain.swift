import Foundation
import Security

/// GitHub tokens by ID, kept together in one login keychain item and read once per launch.
enum Keychain {
    private static let service = "app.prpro.PRPro"
    private static let account = "github-tokens"
    /// Earlier versions kept each token in its own item, with the token's ID as the account.
    private static let legacyService = "app.reviewdesk.ReviewDesk.github-token"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: String]?
    /// Set when reading the keychain failed, for example because access was denied.
    nonisolated(unsafe) private(set) static var readError: String?
    /// IDs of tokens that earlier versions stored in items of their own; set at launch from the settings.
    nonisolated(unsafe) static var legacyIDs: [String] = []

    static func read(_ id: String) -> String? {
        tokens()[id]
    }

    /// Stores the token, or removes it when the value is empty.
    @discardableResult
    static func write(_ value: String, account id: String) -> Bool {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        defer { lock.unlock() }
        var all = loadLocked()
        all[id] = value.isEmpty ? nil : value
        guard save(all) else { return false }
        cache = all
        return true
    }

    static func delete(_ id: String) {
        write("", account: id)
    }

    /// All tokens. The first call reads the keychain, bringing over tokens stored by earlier versions.
    static func tokens() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()
    }

    /// Forgets the tokens read, so the next use reads the keychain again.
    static func reload() {
        lock.lock()
        cache = nil
        lock.unlock()
    }

    private static func loadLocked() -> [String: String] {
        if let cache { return cache }
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            let data = result as? Data ?? Data()
            let tokens = (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
            cache = tokens
            readError = nil
            return tokens
        case errSecItemNotFound:
            var tokens: [String: String] = [:]
            for id in legacyIDs {
                if let token = readLegacy(id) { tokens[id] = token }
            }
            if !tokens.isEmpty { _ = save(tokens) }
            cache = tokens
            readError = nil
            return tokens
        default:
            // Not cached, so a later call can try again.
            readError = "PRPro couldn't read your GitHub tokens from the keychain (\(SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"))."
            return [:]
        }
    }

    private static var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func save(_ tokens: [String: String]) -> Bool {
        guard let data = try? JSONEncoder().encode(tokens) else { return false }
        let status = SecItemUpdate(baseQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        var item = baseQuery
        item[kSecValueData as String] = data
        item[kSecAttrLabel as String] = "PRPro GitHub tokens"
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    private static func readLegacy(_ id: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: legacyService,
                                    kSecAttrAccount as String: id,
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
