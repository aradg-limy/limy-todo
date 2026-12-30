import Foundation
import Security
import TodoCore

nonisolated struct Secrets: Codable, Sendable {
    var linear: String?
    var slack: SlackTokens?
}

nonisolated struct KeychainError: Error {
    let status: OSStatus
}

enum Keychain {
    @concurrent static func load() async throws -> Secrets {
        var query = item
        query[kSecReturnData as String] = true
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return Secrets() }
        guard status == errSecSuccess, let data = found as? Data else {
            throw KeychainError(status: status)
        }
        return try JSONDecoder().decode(Secrets.self, from: data)
    }

    @concurrent static func save(_ secrets: Secrets) async throws {
        let data = try JSONEncoder().encode(secrets)
        var status = SecItemUpdate(
            item as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var new = item
            new[kSecValueData as String] = data
            new[kSecAttrLabel as String] = "Todobar"
            status = SecItemAdd(new as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    private nonisolated static var item: [String: Any] {
        let isDevelopment = ProcessInfo.processInfo.environment["TODOBAR_HOME"] != nil
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: isDevelopment ? "local.todobar.dev" : "local.todobar.app",
            kSecAttrAccount as String: "tokens",
        ]
    }
}
