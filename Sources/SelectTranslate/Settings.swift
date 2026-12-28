import Foundation

enum ProviderChoice: String, CaseIterable {
    case auto
    case apple
    case tencent
    case mymemory
    case google
    case llm

    var displayName: String {
        switch self {
        case .auto: return "自动（推荐）"
        case .apple: return "Apple 本地翻译（离线）"
        case .tencent: return "腾讯翻译"
        case .mymemory: return "MyMemory"
        case .google: return "Google（需代理）"
        case .llm: return "LLM 翻译（DeepSeek 等，慢但更准）"
        }
    }

    var shortName: String {
        switch self {
        case .auto: return "自动"
        case .apple: return "Apple 本地"
        case .tencent: return "腾讯翻译"
        case .mymemory: return "MyMemory"
        case .google: return "Google"
        case .llm: return "LLM"
        }
    }

    /// 当前系统 + 构建是否真的能用 Apple 本地翻译。
    /// 仅看编译宏不够：用 SDK≥26 构建的包仍可能运行在 macOS 13–25 上。
    var isSupportedInThisBuild: Bool {
        switch self {
        case .apple:
#if NO_APPLE_TRANSLATION
            return false
#else
            if #available(macOS 26.0, *) { return true }
            return false
#endif
        default:
            return true
        }
    }
}

/// 翻译方向。`.auto` 会根据选中的文字自动判断是中译英还是英译中。
enum TranslationDirection: String, CaseIterable {
    case auto
    case enToZh
    case zhToEn

    var displayName: String {
        switch self {
        case .auto: return "自动检测（推荐）"
        case .enToZh: return "英译中"
        case .zhToEn: return "中译英"
        }
    }

    var shortName: String {
        switch self {
        case .auto: return "自动"
        case .enToZh: return "英译中"
        case .zhToEn: return "中译英"
        }
    }

    /// 结果卡片上的方向标记。
    var badge: String {
        switch self {
        case .auto: return ""
        case .enToZh: return "英 → 中"
        case .zhToEn: return "中 → 英"
        }
    }

    var sourceLanguageCode: String {
        self == .zhToEn ? "zh" : "en"
    }

    var targetLanguageCode: String {
        self == .zhToEn ? "en" : "zh"
    }

    var myMemoryPair: String {
        self == .zhToEn ? "zh-CN|en" : "en|zh-CN"
    }

    /// 简单语言猜测：只区分中文 / 英文 / 其他（假名、纯数字符号等）。
    /// 中英混排时中文一个字信息量更大，按 3:1 加权，避免「使用 URLSession 的 delegate 回调」被误判成英文。
    static func detectLanguage(_ text: String) -> LanguageGuess {
        var han = 0
        var latin = 0
        var kana = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0xF900...0xFAFF:
                han += 1
            case 0x41...0x5A, 0x61...0x7A, 0xFF21...0xFF3A, 0xFF41...0xFF5A:
                latin += 1
            case 0x3040...0x30FF, 0x31F0...0x31FF:
                kana += 1
            default:
                break
            }
        }
        // 假名占优：日文，不在本工具支持的中英范围内
        if kana > 0, kana * 2 >= han + latin { return .other }
        if han == 0, latin == 0 { return .other }
        if han == 0 { return .english }
        if latin == 0 { return .chinese }
        return han * 3 >= latin ? .chinese : .english
    }

    /// 兼容旧调用点；无法判断语言时保持旧行为（按英译中）。
    static func detect(_ text: String) -> TranslationDirection {
        switch detectLanguage(text) {
        case .chinese: return .zhToEn
        case .english, .other: return .enToZh
        }
    }
}

/// 语言猜测结果：只支持中英互译，其余语言/纯符号归为 `.other`。
enum LanguageGuess: Equatable {
    case chinese
    case english
    case other
}

enum Settings {
    private static let defaults = UserDefaults.standard

    static var enabled: Bool {
        get { defaults.object(forKey: "enabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "enabled") }
    }

    /// AX 读不到文字时，用模拟 ⌘C 的方式兜底（会自动还原剪贴板）。
    static var clipboardFallback: Bool {
        get { defaults.object(forKey: "clipboardFallback") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "clipboardFallback") }
    }

    static var provider: ProviderChoice {
        get {
            guard let raw = defaults.string(forKey: "provider") else { return .auto }
            return ProviderChoice(rawValue: raw) ?? .auto
        }
        set { defaults.set(newValue.rawValue, forKey: "provider") }
    }

    static var direction: TranslationDirection {
        get {
            guard let raw = defaults.string(forKey: "direction") else { return .auto }
            return TranslationDirection(rawValue: raw) ?? .auto
        }
        set { defaults.set(newValue.rawValue, forKey: "direction") }
    }

    /// 只使用本机翻译（Apple 本地 / 离线），关闭后绝不把文字发到网络。
    static var networkTranslation: Bool {
        get { defaults.object(forKey: "networkTranslation") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "networkTranslation") }
    }


    /// 是否写诊断日志（只记长度、服务商等元数据，不记选中文本）。
    static var diagnosticLogging: Bool {
        get { defaults.object(forKey: "diagnosticLogging") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "diagnosticLogging") }
    }

    /// 单次最多翻译多少字符，防止误选整篇文档。
    static let maxCharacters = 5000
}
