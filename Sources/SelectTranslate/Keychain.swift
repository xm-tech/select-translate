import Foundation
import Security

/// 极小的 Keychain 封装：只做「一条密码的读写删」。
/// 存的是 LLM 的 API Key，绝不落 UserDefaults / 日志 / plist。
enum Keychain {
    /// 最近一次操作的 OSStatus，仅用于诊断输出。
    private(set) static var lastStatus: OSStatus = errSecSuccess
    private static let service = "com.maxion.selecttranslate.llm"

    private static func query(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    @discardableResult
    static func set(_ value: String, account: String) -> Bool {
        let data = Data(value.utf8)
        let base = query(account: account)
        // 先删后写，避免 duplicate item。
        SecItemDelete(base as CFDictionary)
        var attributes = base
        attributes[kSecValueData as String] = data
        // 只在本机、解锁后可用；不参与 iCloud 钥匙串同步。
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        lastStatus = status
        return status == errSecSuccess
    }

    static func get(account: String) -> String? {
        var attributes = query(account: account)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func delete(account: String) -> Bool {
        let status = SecItemDelete(query(account: account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
