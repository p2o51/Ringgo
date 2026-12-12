import Foundation
import Security

/// 翻译引擎 API key 的存取。key 只进钥匙串(登录钥匙串的通用密码项),
/// 绝不写 UserDefaults、绝不进日志。测试用内存实现替身。
protocol SecretStore: AnyObject {
    func secret(for account: String) -> String?
    /// 空串 / nil = 删除。返回是否成功。
    @discardableResult func setSecret(_ value: String?, for account: String) -> Bool
}

final class KeychainSecretStore: SecretStore {
    static let shared = KeychainSecretStore()
    static let defaultService = "dev.ringgo.Ringgo.translation"

    let service: String

    init(service: String = KeychainSecretStore.defaultService) {
        self.service = service
    }

    private func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func secret(for account: String) -> String? {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else { return nil }
        return value
    }

    @discardableResult
    func setSecret(_ value: String?, for account: String) -> Bool {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            let status = SecItemDelete(baseQuery(account) as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let data = Data(trimmed.utf8)
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(baseQuery(account) as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var add = baseQuery(account)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        add[kSecAttrLabel as String] = "Ringgo translation (\(account))"
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}

/// 单测 / 预览用。
final class InMemorySecretStore: SecretStore {
    private var storage: [String: String] = [:]
    func secret(for account: String) -> String? { storage[account] }
    @discardableResult func setSecret(_ value: String?, for account: String) -> Bool {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        storage[account] = trimmed.isEmpty ? nil : trimmed
        return true
    }
}
