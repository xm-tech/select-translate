import Foundation
import Security

enum KeychainRead: Equatable {
    case success(String)
    case notFound
    case failed(OSStatus)
}

/// 极小的 Keychain 封装：只做「一条密码的读写删」。
/// 存的是 LLM 的 API Key，绝不落 UserDefaults / 日志 / plist。
///
/// 2026-12 起使用新 service（`llm.v2`）：旧 service 里的条目可能来自不同签名/测试二进制，
/// 一旦被读取就会触发系统「输入钥匙串密码」的模态框，因此新版本不再查询旧条目。
enum Keychain {
    static let currentService = "com.maxion.selecttranslate.llm.v2"
    static let legacyServices = ["com.maxion.selecttranslate.llm"]

    private static let stateLock = NSLock()
    private static var _lastStatus: OSStatus = errSecSuccess
    private static var _readCount = 0

    /// 最近一次操作的 OSStatus，仅用于诊断输出。
    static var lastStatus: OSStatus {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lastStatus
    }

    /// 测试用：累计读取次数，用来断言「打开菜单/诊断不会读钥匙串」。
    static var readCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _readCount
    }

    static func resetReadCountForTesting() {
        stateLock.lock()
        _readCount = 0
        stateLock.unlock()
    }

    private static func baseQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    // MARK: - 读

    /// 读取。只有调用方明确需要 Key 时才应该调用（保存后的翻译、测试连接）。
    static func read(account: String, service: String = currentService) -> KeychainRead {
        stateLock.lock()
        _readCount += 1
        stateLock.unlock()
        var attributes = baseQuery(service: service, account: account)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &item)
        stateLock.lock()
        _lastStatus = status
        stateLock.unlock()
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, let text = String(data: data, encoding: .utf8) else {
                return .failed(errSecDecode)
            }
            return .success(text)
        case errSecItemNotFound:
            return .notFound
        default:
            return .failed(status)
        }
    }

    // MARK: - 写

    @discardableResult
    static func set(_ value: String, account: String, service: String = currentService) -> OSStatus {
        let base = baseQuery(service: service, account: account)
        // 先删后写，避免 duplicate item。
        SecItemDelete(base as CFDictionary)

        var attributes = base
        attributes[kSecValueData as String] = Data(value.utf8)

        if let access = trustedAccess(account: account, service: service) {
            // 显式把「当前 App」写进条目的 ACL：稳定签名下重建后仍然信任，避免再次弹授权框。
            attributes[kSecAttrAccess as String] = access
        } else {
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }

        var status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecParam, attributes[kSecAttrAccess as String] != nil {
            // 某些系统上 kSecAttrAccess 与 kSecAttrAccessible 组合不被接受，退回普通写法。
            attributes.removeValue(forKey: kSecAttrAccess as String)
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        stateLock.lock()
        _lastStatus = status
        stateLock.unlock()
        return status
    }

    /// 构造只信任当前 App 的 ACL；API 不可用时返回 nil（调用方退回默认行为）。
    private static func trustedAccess(account: String, service: String) -> SecAccess? {
        var appRef: SecTrustedApplication?
        guard SecTrustedApplicationCreateFromPath(nil, &appRef) == errSecSuccess,
              let app = appRef else { return nil }
        var accessRef: SecAccess?
        let trusted = [app] as CFArray
        guard SecAccessCreate(service as CFString, trusted, &accessRef) == errSecSuccess else { return nil }
        return accessRef
    }

    // MARK: - 删

    @discardableResult
    static func delete(account: String, service: String = currentService) -> Bool {
        let status = SecItemDelete(baseQuery(service: service, account: account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// 只清理当前 service。
    /// 历史条目（legacyServices）刻意不碰：删除它们同样可能触发系统授权框，
    /// 新代码已经不再读取旧 service，留着不影响安全性，也不会再弹框。
    static func clearAll(account: String) {
        SecItemDelete(baseQuery(service: currentService, account: account) as CFDictionary)
        stateLock.lock()
        _lastStatus = errSecSuccess
        stateLock.unlock()
    }
}
