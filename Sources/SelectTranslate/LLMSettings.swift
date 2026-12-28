import Foundation
import Security

/// 内置的常见「OpenAI 兼容」服务商预设。
struct LLMPreset: Identifiable {
    let id: String
    let name: String
    let defaultEndpoint: String
    let defaultModel: String
}

enum LLMPresets {
    static let all: [LLMPreset] = [
        LLMPreset(id: "deepseek", name: "DeepSeek", defaultEndpoint: "https://api.deepseek.com/v1", defaultModel: "deepseek-chat"),
        LLMPreset(id: "openai", name: "OpenAI", defaultEndpoint: "https://api.openai.com/v1", defaultModel: "gpt-4o-mini"),
        LLMPreset(id: "custom", name: "自定义 / 本地（Ollama、LM Studio…）", defaultEndpoint: "http://127.0.0.1:11434/v1", defaultModel: "qwen2.5:7b"),
    ]

    static func preset(id: String) -> LLMPreset {
        all.first { $0.id == id } ?? all[0]
    }
}

/// LLM 的非敏感配置（地址、模型）放 UserDefaults；API Key 只放 Keychain。
enum LLMStore {
    private static let defaults = UserDefaults.standard
    private static let keyAccount = "apiKey"

    static var enabled: Bool {
        get { defaults.object(forKey: "llmEnabled") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "llmEnabled") }
    }

    static var presetID: String {
        get { defaults.string(forKey: "llmPreset") ?? "deepseek" }
        set { defaults.set(newValue, forKey: "llmPreset") }
    }

    /// 用户填的地址；为空时回退到预设默认值。
    static var endpoint: String {
        get {
            if let value = defaults.string(forKey: "llmEndpoint"), !value.isEmpty { return value }
            return LLMPresets.preset(id: presetID).defaultEndpoint
        }
        set { defaults.set(newValue, forKey: "llmEndpoint") }
    }

    static var model: String {
        get {
            if let value = defaults.string(forKey: "llmModel"), !value.isEmpty { return value }
            return LLMPresets.preset(id: presetID).defaultModel
        }
        set { defaults.set(newValue, forKey: "llmModel") }
    }

    /// 非敏感标记：用户是否保存过 Key。菜单/诊断/设置页只读它，绝不触发钥匙串读取
    /// （旧实现打开菜单就 SecItemCopyMatching，会弹「输入钥匙串密码」并卡住主线程）。
    private static let hasKeyFlagKey = "llmHasKey"
    private static let keyRevisionKey = "llmKeyRevision"
    private static let keyLock = NSLock()

    static var hasSavedKey: Bool { defaults.bool(forKey: hasKeyFlagKey) }

    /// Key 版本号：保存/清除 Key 时递增，供缓存指纹使用（不读钥匙串、不暴露 Key）。
    static var keyRevision: Int { defaults.integer(forKey: keyRevisionKey) }

    private static func bumpKeyRevision() {
        defaults.set(keyRevision + 1, forKey: keyRevisionKey)
    }

    /// 兼容旧调用点：等价于 hasSavedKey，不读钥匙串。
    static var hasKey: Bool { hasSavedKey }

    private static var cachedKey: String?

    /// 兼容旧调用点；真正需要 Key 时会读钥匙串，因此只在翻译/测试连接时使用。
    static var apiKey: String? {
        get { loadKey() }
        set {
            if let value = newValue, !value.isEmpty {
                _ = saveKey(value)
            } else {
                clearKey()
            }
        }
    }

    @discardableResult
    static func saveKey(_ key: String) -> Bool {
        keyLock.lock()
        defer { keyLock.unlock() }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let ok = Keychain.set(trimmed, account: keyAccount) == errSecSuccess
        if ok {
            cachedKey = trimmed
            defaults.set(true, forKey: hasKeyFlagKey)
            bumpKeyRevision()
        }
        return ok
    }

    /// 只在明确需要 Key 时调用（翻译、测试连接）；成功后缓存，避免反复读钥匙串。
    /// 读取失败（用户拒绝授权等）不重试、不阻塞，返回 nil 由调用方给出明确提示。
    static func loadKey() -> String? {
        keyLock.lock()
        defer { keyLock.unlock() }
        if let cachedKey, !cachedKey.isEmpty { return cachedKey }
        guard hasSavedKey else { return nil }
        switch Keychain.read(account: keyAccount) {
        case .success(let key):
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            cachedKey = trimmed
            return trimmed
        case .notFound:
            cachedKey = nil
            defaults.set(false, forKey: hasKeyFlagKey)
            return nil
        case .failed(let status):
            Log.error("keychain read failed status=\(status)")
            return nil
        }
    }

    /// 删除旧 service（`com.maxion.selecttranslate.llm`）里的历史条目。
    /// 新代码不再读取它们；删除操作本身可能触发一次系统授权框，属正常现象。
    @discardableResult
    static func purgeLegacyKeys() -> Int {
        var deleted = 0
        for service in Keychain.legacyServices where Keychain.delete(account: keyAccount, service: service) {
            deleted += 1
        }
        return deleted
    }

    static func clearKey() {
        keyLock.lock()
        defer { keyLock.unlock() }
        Keychain.clearAll(account: keyAccount)
        cachedKey = nil
        defaults.set(false, forKey: hasKeyFlagKey)
        bumpKeyRevision()
    }

    /// 是否「看起来已配置」：只看非敏感标记与地址，绝不读钥匙串。
    static func isConfigured() -> Bool {
        hasSavedKey && SecurityPolicy.isAllowedEndpoint(URL(string: endpoint))
    }

    /// 只暴露 host，便于诊断日志/设置页确认地址，不泄露路径里的密钥（有些网关把 key 放路径）。
    static var hostDescription: String {
        guard let url = URL(string: endpoint), let host = url.host else { return "未配置" }
        let scheme = url.scheme ?? "?"
        return "\(scheme)://\(host)"
    }
}
