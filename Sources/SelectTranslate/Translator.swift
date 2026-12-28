import CryptoKit
import Foundation

struct TranslationResult {
    let translated: String
    let provider: String
    /// 实际使用的方向（`.auto` 会在翻译前解析成具体方向）。
    let direction: TranslationDirection
    /// true = 文本没有离开本机（Apple 本地翻译）。
    let isLocal: Bool
}

enum TranslationError: LocalizedError {
    case emptyInput
    case unsupportedInput
    case allProvidersFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyInput:
            return "没有可翻译的文本"
        case .unsupportedInput:
            return "没有检测到中文或英文，已跳过翻译"
        case .allProvidersFailed(let detail):
            return "翻译失败：\(detail)"
        }
    }
}

struct ProviderError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// 英 → 中翻译。默认自动串联多个免费服务，单点不可用时会自动降级。
final class Translator {
    static let shared = Translator()

    private let session: URLSession
    private var cache: [String: TranslationResult] = [:]
    private let cacheLock = NSLock()

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        // 不落盘、不带身份：翻译请求不共享 cookie/缓存/凭据。
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.httpAdditionalHeaders = ["Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8"]
        session = URLSession(configuration: config)
    }

    func translate(_ raw: String,
                   preferred: ProviderChoice,
                   direction requested: TranslationDirection = .auto) async throws -> TranslationResult {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranslationError.emptyInput }
        // 上限：误选整篇文档时也只翻译前 5000 字。
        let text = SecurityPolicy.clamp(trimmed, to: Settings.maxCharacters)
        if requested == .auto, TranslationDirection.detectLanguage(text) == .other {
            throw TranslationError.unsupportedInput
        }
        let direction: TranslationDirection = requested == .auto ? TranslationDirection.detect(text) : requested
        let appleAvailable = await appleAvailabilityIfNeeded(preferred: preferred, direction: direction)
        // 缓存键必须带上「是否允许联网」、LLM 配置指纹（完整 endpoint/开关/Key 版本）与 Apple 可用状态：
        // 否则切模式、换模型/端点/Key、装语言包后会命中旧结果或不该命中的缓存。
        let cacheKey = Self.cacheKey(preferred: preferred,
                                     direction: direction,
                                     text: text,
                                     networkAllowed: Settings.networkTranslation,
                                     llmFingerprint: Self.llmFingerprint(),
                                     appleAvailable: appleAvailable)
        let order = try await providerOrder(preferred: preferred,
                                            direction: direction,
                                            textLength: text.count,
                                            appleAvailable: appleAvailable)
        if let hit = cached(for: cacheKey) { return hit }

        var failures: [String] = []
        for kind in order {
            do {
                let output = try await kind.translate(text, session: session, direction: direction)
                let result = TranslationResult(translated: output,
                                               provider: kind.displayName,
                                               direction: direction,
                                               isLocal: kind.isLocal)
                // 只缓存首选服务商的结果：降级结果不固化，避免高优先级服务恢复后仍命中低优先级旧结果。
                if kind == order.first {
                    store(result, for: cacheKey)
                }
                Log.info("translate ok provider=\(kind.displayName) direction=\(direction.rawValue) chars=\(text.count)")
                return result
            } catch {
                // 任务被取消（Esc/✕/新翻译）时立即终止整条 provider 链，不要继续尝试下一家。
                if error is CancellationError || Task.isCancelled {
                    throw CancellationError()
                }
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                failures.append("\(kind.displayName)：\(message)")
                Log.info("translate failed provider=\(kind.displayName) error=\(message)")
            }
        }
        throw TranslationError.allProvidersFailed(failures.joined(separator: "；"))
    }


    /// 只有「自动」「指定 Apple」或「仅本地」需要查询 Apple 语言包状态；
    /// 显式指定网络服务商时跳过，避免无谓的 MainActor 跳转（也避免死锁）。
    private func appleAvailabilityIfNeeded(preferred: ProviderChoice,
                                           direction: TranslationDirection) async -> Bool {
        var appleAvailable = false
#if !NO_APPLE_TRANSLATION
        if #available(macOS 26.0, *),
           preferred == .auto || preferred == .apple || !Settings.networkTranslation {
            appleAvailable = await AppleTranslator.isInstalled(for: direction)
        }
#endif
        return appleAvailable
    }

    /// 决定这一次翻译允许走哪些服务商。
    /// - 「仅本地翻译」开启时，网络服务商一律不参与；
    /// - 显式选了网络服务商但处于仅本地模式时，能降级到 Apple 就降级，否则明确报错。
    private func providerOrder(preferred: ProviderChoice,
                               direction: TranslationDirection,
                               textLength: Int,
                               appleAvailable: Bool) async throws -> [ProviderKind] {
        switch ProviderPlan.plan(preferred: preferred,
                                 appleAvailable: appleAvailable,
                                 networkAllowed: Settings.networkTranslation,
                                 textLength: textLength,
                                 llmReady: LLMTranslator.isReady()) {
        case .success(let kinds):
            if !Settings.networkTranslation, preferred != .auto, preferred != .apple {
                Log.info("network disabled, fallback to apple for provider=\(preferred.rawValue)")
            }
            return kinds
        case .failure(let error):
            throw ProviderError(message: error.message)
        }
    }

    /// 纯函数：拼缓存键（自测直接覆盖各类配置变化必须得到不同键）。
    static func cacheKey(preferred: ProviderChoice,
                         direction: TranslationDirection,
                         text: String,
                         networkAllowed: Bool,
                         llmFingerprint: String,
                         appleAvailable: Bool = true) -> String {
        "\(preferred.rawValue)|\(direction.rawValue)|\(networkAllowed ? "net" : "local")|\(appleAvailable ? "apple" : "noapple")|\(llmFingerprint)|\(text)"
    }

    /// LLM 当前配置的指纹：
    /// - endpoint 完整 URL 的 SHA-256 前缀（含端口/路径，但不落明文，路径里可能带 key）；
    /// - 模型名、是否启用、是否有 Key 及其版本号（不读钥匙串）。
    static func llmFingerprint() -> String {
        "\(endpointFingerprint(LLMStore.endpoint))|\(LLMStore.model)|\(LLMStore.enabled ? "on" : "off")|\(LLMStore.hasSavedKey ? "key\(LLMStore.keyRevision)" : "nokey")"
    }

    static func endpointFingerprint(_ endpoint: String) -> String {
        let digest = SHA256.hash(data: Data(endpoint.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// 配置变更（保存 LLM 设置/语言包安装/切换仅本地）时清空进程内缓存。
    func clearCache() {
        cacheLock.lock()
        cache.removeAll()
        cacheLock.unlock()
    }

    private func cached(for text: String) -> TranslationResult? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        return cache[text]
    }

    private func store(_ result: TranslationResult, for text: String) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if cache.count > 80 { cache.removeAll() }
        cache[text] = result
    }
}

// MARK: - 链路决策（纯函数，可自测）

struct ProviderPlanError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum ProviderPlan {
    /// 根据「是否允许联网 / Apple 是否可用 / 用户选择」决定候选服务商。
    /// 仅本地模式下绝不返回任何网络服务商。
    /// 长文本阈值：超过它就认为「质量优先」应改用在线服务。
    static let qualityThreshold = 400

    /// 给人看的「当前生效」说明：菜单、诊断、自测共用，避免设置与行为不一致。
    /// `appleAvailable` 为 nil 时用中性描述（尚未查询语言包状态）。
    static func effectiveRoute(preferred: ProviderChoice,
                               networkAllowed: Bool,
                               llmReady: Bool,
                               appleAvailable: Bool? = nil) -> String {
        if !networkAllowed {
            if preferred == .llm {
                return "仅本地 → 拒绝（LLM 需要联网，已禁用）"
            }
            if appleAvailable == false {
                return "仅本地 → 不可用（Apple 语言包未安装）"
            }
            return "仅本地 → Apple 本地翻译"
        }
        switch preferred {
        case .auto:
            let online = llmReady ? "LLM → 腾讯 → Google → MyMemory → Apple" : "腾讯 → Google → MyMemory → Apple"
            switch appleAvailable {
            case .some(true):
                return "自动：短文本 → Apple 本地；长文本 → \(online)"
            case .some(false):
                return "自动：短文本 → 在线；长文本 → \(online)"
            case .none:
                return "自动：短文本 → Apple 本地（未装语言包时自动改走在线）；长文本 → \(online)"
            }
        case .apple:
            return appleAvailable == false ? "指定：Apple 本地翻译（语言包未安装）" : "指定：Apple 本地翻译（离线）"
        case .llm:
            return llmReady ? "指定：LLM 翻译（联网）" : "指定：LLM（未配置 Key，翻译时会报错）"
        case .tencent:
            return "指定：腾讯翻译（联网）"
        case .mymemory:
            return "指定：MyMemory（联网）"
        case .google:
            return "指定：Google（联网，通常需要代理）"
        }
    }

    static func plan(preferred: ProviderChoice,
                     appleAvailable: Bool,
                     networkAllowed: Bool,
                     textLength: Int = 0,
                     llmReady: Bool = false) -> Result<[ProviderKind], ProviderPlanError> {
        if !networkAllowed {
            if preferred == .llm {
                return .failure(ProviderPlanError(message: "已开启「仅本地翻译」，LLM 属于联网服务，已拒绝"))
            }
            if preferred == .auto || preferred == .apple {
                guard appleAvailable else {
                    return .failure(ProviderPlanError(message: "已开启「仅本地翻译」，但 Apple 中文语言包还没装好"))
                }
                return .success([.apple])
            }
            guard appleAvailable else {
                return .failure(ProviderPlanError(message: "已开启「仅本地翻译」，不会把文本发送到网络；请先安装 Apple 语言包或关闭该开关"))
            }
            return .success([.apple])
        }

        switch preferred {
        case .auto:
            let longText = textLength > qualityThreshold
            if longText {
                // 长文本是「自动」的内置策略：质量优先，本地兜底。
                var chain: [ProviderKind] = []
                if llmReady { chain.append(.llm) }
                chain.append(contentsOf: [.tencent, .google, .mymemory])
                if appleAvailable { chain.append(.apple) }
                return .success(chain)
            }
            // 短文本：本地最快，失败再联网。
            var chain: [ProviderKind] = []
            if appleAvailable { chain.append(.apple) }
            chain.append(contentsOf: [.tencent, .mymemory, .google])
            return .success(chain)
        case .apple: return .success([.apple])
        case .llm:
            guard llmReady else {
                return .failure(ProviderPlanError(message: "还没配置好 LLM（菜单：翻译服务 → LLM 翻译设置…）"))
            }
            return .success([.llm])
        case .tencent: return .success([.tencent])
        case .mymemory: return .success([.mymemory])
        case .google: return .success([.google])
        }
    }
}

// MARK: - Providers

enum ProviderKind: Equatable {
    case apple
    case llm
    case tencent
    case mymemory
    case google

    var displayName: String {
        switch self {
        case .apple: return "Apple 本地翻译"
        case .llm: return "LLM 翻译"
        case .tencent: return "腾讯翻译"
        case .mymemory: return "MyMemory"
        case .google: return "Google"
        }
    }

    /// 本地翻译不会把文字发到网络；网络服务商会在卡片上明确标注。
    var isLocal: Bool { self == .apple }

    func translate(_ text: String, session: URLSession, direction: TranslationDirection) async throws -> String {
        switch self {
        case .llm:
            return try await LLMTranslator.translate(text, direction: direction)
        case .apple:
#if NO_APPLE_TRANSLATION
            throw ProviderError(message: "当前构建未包含 Apple 本地翻译（编译时 SDK 低于 macOS 26）")
#else
            if #available(macOS 26.0, *) {
                return try await AppleTranslator.translate(text, direction: direction)
            }
            throw ProviderError(message: "需要 macOS 26 及以上系统")
#endif
        case .tencent:
            return try await translateInChunks(text, limit: 1800, direction: direction) { chunk in
                try await Self.tencent(chunk, session: session, direction: direction)
            }
        case .mymemory:
            return try await translateInChunks(text, limit: 420, direction: direction) { chunk in
                try await Self.myMemory(chunk, session: session, direction: direction)
            }
        case .google:
            return try await translateInChunks(text, limit: 1500, direction: direction) { chunk in
                try await Self.google(chunk, session: session, direction: direction)
            }
        }
    }

    private func translateInChunks(_ text: String,
                                   limit: Int,
                                   direction: TranslationDirection,
                                   _ work: (String) async throws -> String) async throws -> String {
        let chunks = TextChunker.chunks(text, limit: limit)
        let allowedChunks = SecurityPolicy.allowedChunks(forTextLength: max(text.count, Settings.maxCharacters),
                                                         chunkLimit: limit)
        guard chunks.count <= allowedChunks else {
            throw ProviderError(message: "文本过长（切块 \(chunks.count) 块，上限 \(allowedChunks) 块），请分批翻译")
        }
        guard chunks.count > 1 else { return try await work(text) }
        var parts: [String] = []
        parts.reserveCapacity(chunks.count)
        for chunk in chunks {
            try Task.checkCancellation()
            parts.append(try await work(chunk))
        }
        return Self.joinParts(parts, source: text, direction: direction)
    }

    /// 拼接分块译文：块间分隔符只看**前一块原始文本**是否以换行结尾；
    /// 否则中译英补空格、英译中补空串，避免把同一句的译文从中间换行或粘连。
    static func joinParts(_ parts: [String],
                          source: String,
                          direction: TranslationDirection) -> String {
        guard parts.count > 1 else {
            return parts.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        var output = ""
        var pendingSeparator: String?
        for raw in parts {
            let part = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawEndsWithNewline = raw.hasSuffix("\n") || raw.hasSuffix("\r")
            if part.isEmpty {
                if rawEndsWithNewline { pendingSeparator = "\n" }
                continue
            }
            if !output.isEmpty {
                if let pendingSeparator {
                    output += pendingSeparator
                } else {
                    output += direction == .zhToEn ? " " : ""
                }
            }
            output += part
            pendingSeparator = rawEndsWithNewline ? "\n" : nil
        }
        return output
    }

    // 腾讯翻译（transmart）免费 Web 接口，国内直连可用。
    private static func tencent(_ text: String, session: URLSession, direction: TranslationDirection) async throws -> String {
        guard let url = URL(string: "https://transmart.qq.com/api/imt") else {
            throw ProviderError(message: "无效地址")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://transmart.qq.com/", forHTTPHeaderField: "Origin")
        request.setValue("https://transmart.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")

        let body: [String: Any] = [
            "header": [
                "fn": "auto_translation",
                "client_key": "browser-chrome-110.0.0-Mac OS"
            ],
            "type": "plain",
            "model_category": "normal",
            "source": ["lang": direction.sourceLanguageCode, "text_list": [text]],
            "target": ["lang": direction.targetLanguageCode]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data = try await send(request, session: session)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderError(message: "返回内容无法解析")
        }
        if let header = json["header"] as? [String: Any],
           let code = header["ret_code"] as? String,
           code != "succ" {
            throw ProviderError(message: "接口返回 \(code)")
        }
        guard let list = json["auto_translation"] as? [String],
              let first = list.first,
              !first.isEmpty else {
            throw ProviderError(message: "返回为空")
        }
        return first
    }

    // MyMemory 免费接口，作为备用。优先 POST（文本不进 URL / 代理日志），失败再回退 GET。
    private static func myMemory(_ text: String, session: URLSession, direction: TranslationDirection) async throws -> String {
        do {
            return try await myMemoryRequest(text, session: session, direction: direction, usePOST: true)
        } catch {
            Log.info("mymemory post failed, fallback to get")
            return try await myMemoryRequest(text, session: session, direction: direction, usePOST: false)
        }
    }

    private static func myMemoryRequest(_ text: String,
                                        session: URLSession,
                                        direction: TranslationDirection,
                                        usePOST: Bool) async throws -> String {
        var request: URLRequest
        if usePOST {
            guard let url = URL(string: "https://api.mymemory.translated.net/get") else {
                throw ProviderError(message: "无效地址")
            }
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = formBody([
                "q": text,
                "langpair": direction.myMemoryPair
            ])
        } else {
            guard var components = URLComponents(string: "https://api.mymemory.translated.net/get") else {
                throw ProviderError(message: "无效地址")
            }
            components.queryItems = [
                URLQueryItem(name: "q", value: text),
                URLQueryItem(name: "langpair", value: direction.myMemoryPair)
            ]
            guard let url = components.url else { throw ProviderError(message: "无效地址") }
            request = URLRequest(url: url)
        }
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", forHTTPHeaderField: "User-Agent")

        let data = try await send(request, session: session)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderError(message: "返回内容无法解析")
        }
        guard let payload = json["responseData"] as? [String: Any],
              let translated = payload["translatedText"] as? String else {
            throw ProviderError(message: "返回为空")
        }
        let trimmed = translated.trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = trimmed.uppercased()
        if upper.contains("MYMEMORY WARNING") || upper.contains("QUERY LENGTH LIMIT") || upper.contains("NO QUERY SPECIFIED") {
            throw ProviderError(message: "免费额度受限")
        }
        if trimmed.isEmpty { throw ProviderError(message: "返回为空") }
        return trimmed.decodingHTMLEntities
    }

    // Google 免费接口（国内通常不可达，留作可选项）。同样优先 POST，文本不进 URL。
    private static func google(_ text: String, session: URLSession, direction: TranslationDirection) async throws -> String {
        do {
            return try await googleRequest(text, session: session, direction: direction, usePOST: true)
        } catch {
            Log.info("google post failed, fallback to get")
            return try await googleRequest(text, session: session, direction: direction, usePOST: false)
        }
    }

    private static func googleRequest(_ text: String,
                                      session: URLSession,
                                      direction: TranslationDirection,
                                      usePOST: Bool) async throws -> String {
        let pairs: [(String, String)] = [
            ("client", "gtx"),
            ("sl", direction.sourceLanguageCode),
            ("tl", direction.targetLanguageCode),
            ("dt", "t"),
            ("q", text)
        ]
        var request: URLRequest
        if usePOST {
            guard let url = URL(string: "https://translate.googleapis.com/translate_a/single") else {
                throw ProviderError(message: "无效地址")
            }
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = formBody(Dictionary(uniqueKeysWithValues: pairs))
        } else {
            guard var components = URLComponents(string: "https://translate.googleapis.com/translate_a/single") else {
                throw ProviderError(message: "无效地址")
            }
            components.queryItems = pairs.map { URLQueryItem(name: $0.0, value: $0.1) }
            guard let url = components.url else { throw ProviderError(message: "无效地址") }
            request = URLRequest(url: url)
        }

        let data = try await send(request, session: session)
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let segments = array.first as? [Any] else {
            throw ProviderError(message: "返回内容无法解析")
        }
        var output = ""
        for segment in segments {
            if let pair = segment as? [Any], let piece = pair.first as? String {
                output += piece
            }
        }
        guard !output.isEmpty else { throw ProviderError(message: "返回为空") }
        return output
    }

    /// 统一的请求出口：HTTPS 断言、流式响应上限（接收阶段超限即中止）、重定向白名单、HTML 劫持页检测。
    private static func send(_ request: URLRequest, session: URLSession) async throws -> Data {
        guard let url = request.url, SecurityPolicy.isHTTPS(url) else {
            throw ProviderError(message: "拒绝非 HTTPS 请求")
        }
        let data: Data
        do {
            data = try await SecureHTTPClient(originalURL: url, timeout: 12).fetch(request)
        } catch let error as SecureHTTPError {
            switch error {
            case .httpStatus(let code):
                throw ProviderError(message: "HTTP \(code)")
            case .tooLarge:
                throw ProviderError(message: "响应过大，已中止")
            case .redirectRejected:
                throw ProviderError(message: "拒绝不安全的重定向（只允许 HTTPS 同源）")
            case .timedOut:
                throw ProviderError(message: "请求超时")
            case .transport(let message):
                throw ProviderError(message: message)
            }
        }
        guard !SecurityPolicy.looksLikeHTML(data) else {
            throw ProviderError(message: "响应不是预期格式（可能被网络劫持）")
        }
        return data
    }

    private static func formBody(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+")
        let encoded = fields
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&")
        return Data(encoded.utf8)
    }
}

// MARK: - Text helpers

enum TextChunker {
    /// 按句子边界切块，避免把一个词切断。
    static func chunks(_ text: String, limit: Int) -> [String] {
        guard limit > 20, text.count > limit else { return [text] }

        var units: [String] = []
        var buffer = ""
        let terminators: Set<Character> = ["。", "！", "？", ".", "!", "?", "\n", "；", ";"]
        for character in text {
            buffer.append(character)
            if terminators.contains(character) {
                units.append(buffer)
                buffer = ""
            }
        }
        if !buffer.isEmpty { units.append(buffer) }

        var output: [String] = []
        var current = ""
        for unit in units {
            if !current.isEmpty && current.count + unit.count > limit {
                output.append(current)
                current = ""
            }
            if unit.count > limit {
                var rest = unit
                while rest.count > limit {
                    let index = TextChunker.splitIndex(in: rest, limit: limit)
                    let head = String(rest[..<index])
                    if !head.isEmpty { output.append(head) }
                    rest = String(rest[index...])
                }
                current += rest
            } else {
                current += unit
            }
        }
        if !current.isEmpty { output.append(current) }
        return output.isEmpty ? [text] : output
    }

    /// 超长句子的切分点：优先标点，其次空格，绝不从单词/汉字词中间切开。
    static func splitIndex(in text: String, limit: Int) -> String.Index {
        let hard = text.index(text.startIndex, offsetBy: min(limit, text.count))
        guard hard > text.startIndex else { return hard }
        let softLimit = text.index(text.startIndex, offsetBy: max(0, limit - 1))

        let punctuations: Set<Character> = ["，", ",", "、", "：", ":", "）", ")", "」", "”", " "]
        var index = softLimit
        while index > text.startIndex {
            let character = text[index]
            if punctuations.contains(character) {
                return text.index(after: index)
            }
            index = text.index(before: index)
        }

        // 没有标点/空格：退化为硬切（只能尽量不丢字）。
        return hard
    }
}

extension String {
    var decodingHTMLEntities: String {
        var result = self
        let replacements: [(String, String)] = [
            ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"),
            ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " "), ("&amp;", "&")
        ]
        for (needle, replacement) in replacements {
            result = result.replacingOccurrences(of: needle, with: replacement)
        }
        return result
    }
}
