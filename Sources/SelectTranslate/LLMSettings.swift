import Foundation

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

    static var apiKey: String? {
        get { Keychain.get(account: keyAccount) }
        set {
            if let value = newValue, !value.isEmpty {
                Keychain.set(value, account: keyAccount)
            } else {
                Keychain.delete(account: keyAccount)
            }
        }
    }

    static var hasKey: Bool { !(apiKey?.isEmpty ?? true) }

    static func isConfigured() -> Bool {
        hasKey && SecurityPolicy.isAllowedEndpoint(URL(string: endpoint))
    }

    /// 只暴露 host，便于诊断日志/设置页确认地址，不泄露路径里的密钥（有些网关把 key 放路径）。
    static var hostDescription: String {
        guard let url = URL(string: endpoint), let host = url.host else { return "未配置" }
        let scheme = url.scheme ?? "?"
        return "\(scheme)://\(host)"
    }
}
