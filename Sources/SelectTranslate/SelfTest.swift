import AppKit
import ApplicationServices

enum SelfTest {
    // MARK: - 翻译链路自测（命令行）

    static func runTranslationCLI() -> Int32 {
        print("== 划词翻译 · 链路自测 ==")
        var failures = 0

        let samples = [
            "Hello world, this is a test.",
            "Select any text anywhere on your Mac and translate it into Chinese."
        ]
        for sample in samples {
            for choice in [ProviderChoice.tencent, .mymemory, .google] {
                print("[\(choice.shortName) · 英译中] \(sample)")
                let outcome = runSync(timeout: 25) { try await Translator.shared.translate(sample, preferred: choice, direction: .enToZh) }
                print("    → \(outcome)")
                if !outcome.hasPrefix("OK(") { failures += 1 }
            }
        }

        let chineseSamples = [
            "选中任意文字就能翻译，这个工具默认会自动判断中英文方向。",
            "请确保发票在开具之日起 30 天内结清。"
        ]
        for sample in chineseSamples {
            for choice in [ProviderChoice.tencent, .mymemory, .google] {
                print("[\(choice.shortName) · 中译英] \(sample)")
                let outcome = runSync(timeout: 25) { try await Translator.shared.translate(sample, preferred: choice, direction: .zhToEn) }
                print("    → \(outcome)")
                if !outcome.hasPrefix("OK(") { failures += 1 }
            }
        }

        print("[自动方向检测] ")
        for probe in ["Hello world, this is a test.", "这是一个自动检测方向的测试。", "用 Swift 写一个 macOS App"] {
            print("    \(probe) → \(TranslationDirection.detect(probe).shortName)")
        }

        let longText = String(repeating: "This is a long sentence used for chunk testing. ", count: 60)
        print("[长文 \(longText.count) 字符 · 腾讯]")
        let longOutcome = runSync(timeout: 45) { try await Translator.shared.translate(longText, preferred: .tencent, direction: .enToZh) }
        print("    → \(longOutcome)")
        if !longOutcome.hasPrefix("OK(") { failures += 1 }
        print("== 自测结束（失败 \(failures) 项） ==")
        return failures == 0 ? 0 : 1
    }

    /// 在主线程上跑异步翻译：用 RunLoop 泵转，避免 @MainActor 的 Apple 翻译与信号量互锁。
    private static func runSync(timeout: TimeInterval,
                                _ work: @escaping () async throws -> TranslationResult) -> String {
        let box = ResultBox()
        Task {
            do {
                let result = try await work()
                box.value = "OK(\(result.provider)) \(trimmed(result.translated))"
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                box.value = "FAIL \(message)"
            }
            box.done = true
        }
        let deadline = Date().addingTimeInterval(timeout)
        while !box.done, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        return box.done ? box.value : "TIMEOUT(\(Int(timeout))s)"
    }

    private static func trimmed(_ text: String) -> String {
        let single = text.replacingOccurrences(of: "\n", with: " ")
        return single.count > 100 ? String(single.prefix(100)) + "…" : single
    }

    private final class ResultBox {
        var value = "UNKNOWN"
        var done = false
    }

    // MARK: - 翻译质量对比（命令行）

    /// 对同一段文本分别调用各服务商，打印译文与耗时，用于判断「是不是某一家更差」。
    static func runQualityCompare(path: String) -> Int32 {
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else {
            print("无法读取文件：\(path)")
            return 1
        }
        let text = SecurityPolicy.clamp(raw.trimmingCharacters(in: .whitespacesAndNewlines),
                                        to: Settings.maxCharacters)
        let direction = TranslationDirection.detect(text)
        print("== 翻译质量对比 ==")
        print("文本：\(path)（\(text.count) 字，方向 \(direction.badge)）")
        print("原文：\(text.prefix(120))…")
        print("")
        var failures = 0

        let providers: [ProviderKind] = [.apple, .tencent, .google, .mymemory]
        for provider in providers {
#if NO_APPLE_TRANSLATION
            if provider == .apple {
                print("-- Apple 本地翻译：当前构建未包含，跳过")
                continue
            }
#endif
            let start = Date()
            let outcome = runQualityTranslate(text: text,
                                              provider: ProviderChoice(rawValue: providerKey(provider)) ?? .auto,
                                              direction: direction,
                                              timeout: 45)
            let elapsed = Int(Date().timeIntervalSince(start) * 1000)
            if outcome.hasPrefix("OK("), let body = outcome.split(separator: ")", maxSplits: 1).last {
                let translated = body.trimmingCharacters(in: .whitespacesAndNewlines)
                print("-- \(provider.displayName)（\(elapsed)ms，\(translated.count) 字）")
                print(translated)
            } else {
                print("-- \(provider.displayName)：失败 \(outcome)")
                failures += 1
            }
            print("")
        }
        return failures == 0 ? 0 : 1
    }

    /// 在主线程上跑异步翻译：用 RunLoop 泵转，避免 @MainActor 的 Apple 翻译与信号量互锁。
    private static func runQualityTranslate(text: String,
                                            provider: ProviderChoice,
                                            direction: TranslationDirection,
                                            timeout: TimeInterval) -> String {
        final class Box {
            var value = "FAIL 超时"
            var done = false
        }
        let box = Box()
        Task {
            do {
                let result = try await Translator.shared.translate(text, preferred: provider, direction: direction)
                box.value = "OK(\(result.provider)) \(result.translated)"
            } catch {
                box.value = "FAIL \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)"
            }
            box.done = true
        }
        let deadline = Date().addingTimeInterval(timeout)
        while !box.done, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return box.value
    }

    private static func providerKey(_ kind: ProviderKind) -> String {
        switch kind {
        case .apple: return "apple"
        case .llm: return "llm"
        case .tencent: return "tencent"
        case .mymemory: return "mymemory"
        case .google: return "google"
        }
    }

    // MARK: - 离线自测（不依赖网络 / 钥匙串 / GUI）

    @discardableResult
    static func runOfflineSelftest() -> Int32 {
        print("== 划词翻译 · 离线自测 ==")
        var failures = 0
        func check(_ name: String, _ condition: Bool, _ detail: String = "") {
            if condition {
                print("  PASS  \(name)")
            } else {
                failures += 1
                print("  FAIL  \(name) \(detail)")
            }
        }

        // 1. 并发回归：runSync 在主线程泵转 RunLoop，不能与 @MainActor 的 Apple 状态查询互锁
#if !NO_APPLE_TRANSLATION
        if #available(macOS 26.0, *) {
            let outcome = runSync(timeout: 3) {
                _ = await AppleTranslator.isInstalled(for: .enToZh)
                return TranslationResult(translated: "ok", provider: "offline", direction: .enToZh, isLocal: true)
            }
            check("runSync 不与 @MainActor 死锁", !outcome.hasPrefix("TIMEOUT"), outcome)
        }
#endif

        // 2. 方向/语言检测
        check("方向：中文技术句含英文标识符",
              TranslationDirection.detect("使用 URLSession 的 delegate 回调处理 JSON 数据") == .zhToEn)
        check("方向：英文句子含中文词",
              TranslationDirection.detect("The 中文 translation") == .enToZh)
        check("方向：中文全角标点不计入中文权重",
              TranslationDirection.detect("hello！world？") == .enToZh)
        check("语言：纯中文", TranslationDirection.detectLanguage("你好世界") == .chinese)
        check("语言：纯英文", TranslationDirection.detectLanguage("Hello world") == .english)
        check("语言：假名 → 其他", TranslationDirection.detectLanguage("こんにちは") == .other)
        check("语言：假名 + 汉字 → 其他", TranslationDirection.detectLanguage("こんにちは世界") == .other)
        check("语言：纯数字/符号 → 其他",
              TranslationDirection.detectLanguage("12345") == .other
              && TranslationDirection.detectLanguage("！？") == .other)

        // 3. 切块与拼接
        let chunks = TextChunker.chunks(String(repeating: "word. ", count: 830), limit: 420)
        check("5000 字内的分块数 ≤ 20", chunks.count <= SecurityPolicy.maxChunks, "实际 \(chunks.count)")
        check("切块不超过上限",
              TextChunker.chunks(String(repeating: "alpha beta gamma delta epsilon ", count: 200), limit: 100)
                  .allSatisfy { $0.count <= 100 })
        check("中译英块间补空格",
              ProviderKind.joinParts(["Hello.", "World."], source: "你好。世界。", direction: .zhToEn) == "Hello. World.")
        check("英译中块间不补空格",
              ProviderKind.joinParts(["你好。", "世界。"], source: "Hello. World.", direction: .enToZh) == "你好。世界。")
        check("块尾有换行时用换行拼接",
              ProviderKind.joinParts(["Hello.\n", "World."], source: "你好。\n世界。", direction: .zhToEn) == "Hello.\nWorld.")
        check("源文本含换行但块尾无换行时不在句中插换行",
              ProviderKind.joinParts(["Hello", "world."], source: "Title\nHello world.", direction: .enToZh) == "Helloworld.")

        // 4. 缓存键与配置隔离
        let onlineKey = Translator.cacheKey(preferred: .auto, direction: .enToZh, text: "hello",
                                            networkAllowed: true, llmFingerprint: "host|m1|key")
        let offlineKey = Translator.cacheKey(preferred: .auto, direction: .enToZh, text: "hello",
                                             networkAllowed: false, llmFingerprint: "host|m1|key")
        check("缓存键区分仅本地/联网", onlineKey != offlineKey)
        check("缓存键区分 LLM 配置",
              onlineKey != Translator.cacheKey(preferred: .auto, direction: .enToZh, text: "hello",
                                               networkAllowed: true, llmFingerprint: "host|m2|key")
              && onlineKey != Translator.cacheKey(preferred: .auto, direction: .enToZh, text: "hello",
                                                  networkAllowed: true, llmFingerprint: "host|m1|nokey"))

        // 5. 剪贴板兜底策略（P1-1/P1-2 回归）
        check("剪贴板备份超预算时放弃兜底",
              ClipboardFallbackPolicy.canAttemptBackup(savedBytes: SecurityPolicy.maxPasteboardBytes + 1) == false
              && ClipboardFallbackPolicy.canAttemptBackup(savedBytes: 1024))
        check("⌘C 改动了剪贴板（含非文本）就需要还原",
              ClipboardFallbackPolicy.shouldRestore(changeCountBefore: 1, changeCountAfter: 2)
              && !ClipboardFallbackPolicy.shouldRestore(changeCountBefore: 1, changeCountAfter: 1))
        check("只认本次写入的文本为我们的内容",
              ClipboardFallbackPolicy.isStillOurText(currentString: "abc", copied: "abc")
              && !ClipboardFallbackPolicy.isStillOurText(currentString: "other", copied: "abc")
              && !ClipboardFallbackPolicy.isStillOurText(currentString: nil, copied: "abc"))
        check("安全字段/受保护 App/开关关闭时禁止兜底",
              !ClipboardFallbackPolicy.allowsFallback(useClipboardFallback: true, settingsClipboardFallback: true,
                                                      isProtectedApp: false, isSecureField: true, hasSelectionRange: true,
                                                      secondsSinceLastAttempt: 10)
              && !ClipboardFallbackPolicy.allowsFallback(useClipboardFallback: true, settingsClipboardFallback: true,
                                                         isProtectedApp: true, isSecureField: false, hasSelectionRange: true,
                                                         secondsSinceLastAttempt: 10)
              && !ClipboardFallbackPolicy.allowsFallback(useClipboardFallback: true, settingsClipboardFallback: false,
                                                         isProtectedApp: false, isSecureField: false, hasSelectionRange: true,
                                                         secondsSinceLastAttempt: 10)
              && ClipboardFallbackPolicy.allowsFallback(useClipboardFallback: true, settingsClipboardFallback: true,
                                                        isProtectedApp: false, isSecureField: false, hasSelectionRange: true,
                                                        secondsSinceLastAttempt: 10))

        // 6. 网络层：流式响应上限与重定向白名单（P1-8 / P2-3 回归）
        var limiter = ResponseSizeLimiter(limit: 10)
        check("响应累计超限时立即中止", limiter.append(byteCount: 6) && !limiter.append(byteCount: 5))
        var limiterExact = ResponseSizeLimiter(limit: 10)
        check("响应恰好等于上限时允许", limiterExact.append(byteCount: 10))
        check("同源 HTTPS 重定向允许",
              RedirectPolicy.shouldFollow(from: URL(string: "https://example.com/a")!,
                                          to: URL(string: "https://example.com/b")!))
        check("跨源重定向拒绝",
              !RedirectPolicy.shouldFollow(from: URL(string: "https://example.com/a")!,
                                           to: URL(string: "https://evil.example/b")!))
        check("HTTPS 降级为 http 的重定向拒绝",
              !RedirectPolicy.shouldFollow(from: URL(string: "https://example.com/a")!,
                                           to: URL(string: "http://example.com/b")!))
        check("同主机不同端口的重定向拒绝",
              !RedirectPolicy.shouldFollow(from: URL(string: "https://example.com/a")!,
                                           to: URL(string: "https://example.com:8443/b")!))

        // 7. 路由/缓存/文本处理一致性（P2-1/2/7/8/9/18 回归）
        let localLLMPlan = try? ProviderPlan.plan(preferred: .llm, appleAvailable: true, networkAllowed: false,
                                                  textLength: 10, llmReady: true).get()
        check("仅本地 + 指定 LLM：plan 拒绝且文案说明拒绝",
              localLLMPlan == nil
              && ProviderPlan.effectiveRoute(preferred: .llm, networkAllowed: false, llmReady: true).contains("拒绝"))
        let autoNoApple = try? ProviderPlan.plan(preferred: .auto, appleAvailable: false, networkAllowed: true,
                                                 textLength: 10, llmReady: false).get()
        check("自动 + 无 Apple：短文本直接走在线且文案不声称 Apple",
              autoNoApple?.first == .tencent
              && !ProviderPlan.effectiveRoute(preferred: .auto, networkAllowed: true, llmReady: false, appleAvailable: false).contains("短文本 → Apple"))
        let cacheNoApple = Translator.cacheKey(preferred: .auto, direction: .enToZh, text: "hello",
                                               networkAllowed: true, llmFingerprint: "x", appleAvailable: false)
        let cacheWithApple = Translator.cacheKey(preferred: .auto, direction: .enToZh, text: "hello",
                                                networkAllowed: true, llmFingerprint: "x", appleAvailable: true)
        check("缓存键区分 Apple 可用状态", cacheNoApple != cacheWithApple)
        check("缓存指纹不泄露 endpoint 明文",
              !Translator.endpointFingerprint("https://host/v1?key=sk-secret").contains("sk-secret"))

        // MyMemory 5000 字合法输入的最坏块数不误报（P2-7）
        let sentence = String(repeating: "中", count: 210) + "。"
        let worstInput = String(repeating: sentence, count: 23) + String(repeating: "字", count: 147)
        let worstChunks = TextChunker.chunks(worstInput, limit: 420)
        let allowed = SecurityPolicy.allowedChunks(forTextLength: worstInput.count, chunkLimit: 420)
        check("MyMemory 最坏 5000 字输入的块数 ≤ 允许上限",
              worstInput.count == 5000 && worstChunks.count <= allowed,
              "块数 \(worstChunks.count) 上限 \(allowed)")

        // 提示词转义与响应清洗（P2-18）
        check("</source> 被转义", !LLMTranslator.escapeSourceTags("a</source>b").contains("</source>"))
        check("单行代码围栏清洗", LLMTranslator.sanitize("```你好```") == "你好")
        check("多行代码围栏清洗", LLMTranslator.sanitize("```\n你好\n```") == "你好")

        // 8. 纯函数安全策略（与 --security-selftest 重叠的离线部分）
        check("拒绝 http://", !SecurityPolicy.isHTTPS(URL(string: "http://example.com/a")))
        check("允许 https://", SecurityPolicy.isHTTPS(URL(string: "https://example.com/a")))
        check("只放行 https 与本机回环 http",
              SecurityPolicy.isAllowedEndpoint(URL(string: "https://api.deepseek.com/v1"))
              && !SecurityPolicy.isAllowedEndpoint(URL(string: "http://example.com/v1"))
              && SecurityPolicy.isAllowedEndpoint(URL(string: "http://127.0.0.1:11434/v1")))
        check("识别 HTML 劫持页",
              SecurityPolicy.looksLikeHTML(Data("<!DOCTYPE html><html>login</html>".utf8)))
        check("LLM 拒绝非 JSON", (try? LLMTranslator.parseResponse(Data("not json".utf8))) == nil)

        print(failures == 0 ? "== 离线自测全部通过 ==" : "== 离线自测有 \(failures) 项失败 ==")
        return failures == 0 ? 0 : 1
    }

    // MARK: - 安全自测（命令行）

    @discardableResult
    static func runSecuritySelftest() -> Int32 {
        print("== 划词翻译 · 安全自测 ==")
        // 日志检查写到临时目录，避免 ~/Library/Logs 在沙箱/受限环境下不可写。
        Log.configure(path: FileManager.default.temporaryDirectory
            .appendingPathComponent("SelectTranslate-security.log").path)
        var failures = 0
        func check(_ name: String, _ condition: Bool, _ detail: String = "") {
            if condition {
                print("  PASS  \(name)")
            } else {
                failures += 1
                print("  FAIL  \(name) \(detail)")
            }
        }

        // 1. 只允许 HTTPS
        let http = URL(string: "http://example.com/a")
        let https = URL(string: "https://example.com/a")
        check("拒绝 http://", !SecurityPolicy.isHTTPS(http))
        check("允许 https://", SecurityPolicy.isHTTPS(https))
        check("拒绝空地址", !SecurityPolicy.isHTTPS(nil))

        // 2. 输入上限
        let long = String(repeating: "a", count: 12_000)
        check("输入截断到 5000", SecurityPolicy.clamp(long, to: Settings.maxCharacters).count == Settings.maxCharacters)

        // 3. HTML 劫持页识别
        check("识别 HTML 劫持页",
              SecurityPolicy.looksLikeHTML(Data("<!DOCTYPE html><html>login</html>".utf8)))
        check("正常 JSON 不误判",
              !SecurityPolicy.looksLikeHTML(Data("{\"auto_translation\":[\"ok\"]}".utf8)))

        // 4. 框选区域上限且保持比例
        let clamped = SecurityPolicy.clampedCaptureRect(CGRect(x: 0, y: 0, width: 20_000, height: 1_000))
        check("框选宽度 ≤ 8192", clamped.width <= SecurityPolicy.maxCaptureSide)
        check("框选保持比例", abs(clamped.height - clamped.width / 20) < 2)

        // 5. 分块上限：正常 5000 字不会超，超长文本会被拦截
        let normalChunks = TextChunker.chunks(String(repeating: "word. ", count: 830), limit: 420).count
        check("5000 字内的分块数 ≤ 20", normalChunks <= SecurityPolicy.maxChunks, "实际 \(normalChunks)")

        // 6. 切块不在单词中间断开；拼接按目标语言补分隔符
        let words = String(repeating: "alpha beta gamma delta epsilon ", count: 200)
        let wordChunks = TextChunker.chunks(words, limit: 100)
        check("切块不超过上限", wordChunks.allSatisfy { $0.count <= 100 })
        check("切块以空格结尾（不切断单词）",
              wordChunks.dropLast().allSatisfy { $0.hasSuffix(" ") },
              "示例：\(wordChunks.first?.suffix(12) ?? "")")
        check("中译英块间补空格",
              ProviderKind.joinParts(["Hello.", "World."], source: "你好。世界。", direction: .zhToEn) == "Hello. World.")
        check("英译中块间不补空格",
              ProviderKind.joinParts(["你好。", "世界。"], source: "Hello. World.", direction: .enToZh) == "你好。世界。")
        check("自动：长文本先走在线",
              (try? ProviderPlan.plan(preferred: .auto, appleAvailable: true, networkAllowed: true,
                                      textLength: 2000).get())?.first == .tencent)
        check("自动：短文本先走本地",
              (try? ProviderPlan.plan(preferred: .auto, appleAvailable: true, networkAllowed: true,
                                      textLength: 100).get())?.first == .apple)
        check("自动：长文本 Apple 兜底在最后",
              (try? ProviderPlan.plan(preferred: .auto, appleAvailable: true, networkAllowed: true,
                                      textLength: 2000).get())?.last == .apple)
        check("指定服务商只看自己",
              (try? ProviderPlan.plan(preferred: .tencent, appleAvailable: true, networkAllowed: true,
                                      textLength: 2000).get()) == [.tencent])
        check("生效路由文案：自动/仅本地/指定",
              ProviderPlan.effectiveRoute(preferred: .auto, networkAllowed: true, llmReady: false).hasPrefix("自动")
              && ProviderPlan.effectiveRoute(preferred: .tencent, networkAllowed: true, llmReady: false) == "指定：腾讯翻译（联网）"
              && ProviderPlan.effectiveRoute(preferred: .tencent, networkAllowed: false, llmReady: false).contains("仅本地"))
        // 缓存键必须把「仅本地/联网」和 LLM 配置算进去（否则切换后命中旧结果）
        let onlineKey = Translator.cacheKey(preferred: .auto, direction: .enToZh, text: "hello",
                                            networkAllowed: true, llmFingerprint: "host|m1|key")
        let offlineKey = Translator.cacheKey(preferred: .auto, direction: .enToZh, text: "hello",
                                             networkAllowed: false, llmFingerprint: "host|m1|key")
        check("缓存键区分仅本地/联网", onlineKey != offlineKey)
        let otherModelKey = Translator.cacheKey(preferred: .auto, direction: .enToZh, text: "hello",
                                               networkAllowed: true, llmFingerprint: "host|m2|key")
        let clearedKeyKey = Translator.cacheKey(preferred: .auto, direction: .enToZh, text: "hello",
                                                networkAllowed: true, llmFingerprint: "host|m1|nokey")
        check("缓存键区分 LLM 配置", onlineKey != otherModelKey && onlineKey != clearedKeyKey)

        // 7. LLM：地址策略 / 脱敏 / 提示词包裹 / 响应解析 / 钥匙串
        check("只放行 https 与本机 http",
              SecurityPolicy.isAllowedEndpoint(URL(string: "https://api.deepseek.com/v1"))
              && !SecurityPolicy.isAllowedEndpoint(URL(string: "http://example.com/v1"))
              && !SecurityPolicy.isAllowedEndpoint(URL(string: "ftp://127.0.0.1/v1"))
              && SecurityPolicy.isAllowedEndpoint(URL(string: "http://127.0.0.1:11434/v1"))
              && SecurityPolicy.isAllowedEndpoint(URL(string: "http://localhost:1234/v1")))
        let redacted = SecurityPolicy.redact("sk-abcdef123456")
        check("API Key 脱敏", !redacted.contains("abcdef") && redacted.hasSuffix("56"), redacted)

        let llmBody = LLMTranslator.requestBody(text: "Hello, world.", direction: .enToZh, model: "deepseek-chat")
        let bodyText = String(data: llmBody, encoding: .utf8) ?? ""
        check("LLM 请求包裹 <source> 并带模型",
              bodyText.contains("<source>") && bodyText.contains("deepseek-chat") && bodyText.contains("Hello, world."))
        check("LLM 请求体不含任何 Key", !bodyText.lowercased().contains("authorization") && !bodyText.contains("sk-"))

        let okJSON = #"{"choices":[{"message":{"role":"assistant","content":"你好，世界。"}}]}"#.data(using: .utf8) ?? Data()
        check("LLM 解析 choices[0].message.content",
              (try? LLMTranslator.parseResponse(okJSON)) == "你好，世界。")
        check("LLM 拒绝非 JSON",
              (try? LLMTranslator.parseResponse(Data("not json".utf8))) == nil)
        check("LLM 拒绝网页响应",
              SecurityPolicy.looksLikeHTML(Data("<!DOCTYPE html><html>".utf8)))
        check("LLM 优先走在线链路（长文本）",
              (try? ProviderPlan.plan(preferred: .auto, appleAvailable: true, networkAllowed: true,
                                      textLength: 2000, llmReady: true).get())?.first == .llm)
        check("仅本地模式拒绝 LLM",
              (try? ProviderPlan.plan(preferred: .llm, appleAvailable: true, networkAllowed: false,
                                      textLength: 100, llmReady: true).get()) == nil)

        // 钥匙串读写删（沙箱/未解锁环境返回失败则跳过，不误报）
        let keychainAccount = "selftest-key"
        if Keychain.set("sk-selftest-123456", account: keychainAccount) == errSecSuccess {
            var readBack: String?
            if case .success(let value) = Keychain.read(account: keychainAccount) { readBack = value }
            Keychain.delete(account: keychainAccount)
            var afterDelete: KeychainRead = .failed(errSecSuccess)
            afterDelete = Keychain.read(account: keychainAccount)
            check("钥匙串可读写删", readBack == "sk-selftest-123456" && afterDelete == .notFound)
            Keychain.resetReadCountForTesting()
            _ = LLMStore.isConfigured()
            _ = LLMTranslator.isReady()
            _ = ProviderPlan.effectiveRoute(preferred: .auto, networkAllowed: true, llmReady: LLMTranslator.isReady())
            _ = LLMStore.hostDescription
            check("菜单/诊断/状态判断不读钥匙串", Keychain.readCount == 0, "读取 \(Keychain.readCount) 次")
            Keychain.set("v2-value", account: "cleanup-test")
            Keychain.clearAll(account: "cleanup-test")
            var v2Left: KeychainRead = .failed(errSecSuccess)
            v2Left = Keychain.read(account: "cleanup-test")
            check("清除 Key 后当前条目消失", v2Left == .notFound)
            Keychain.resetReadCountForTesting()
            let noFlagKey = LLMStore.hasSavedKey
            if !noFlagKey {
                check("没有保存标记时不读钥匙串", LLMStore.loadKey() == nil && Keychain.readCount == 0)
            }
        } else {
            print("  SKIP  钥匙串不可用（未解锁/沙箱），跳过读写测试（status=\(Keychain.lastStatus)）")
        }
        check("Key 不写 UserDefaults",
              UserDefaults.standard.string(forKey: "apiKey") == nil
              && UserDefaults.standard.string(forKey: "llmApiKey") == nil)

        // 8. 日志：0600、可清除、关闭诊断日志后不写 info
        Log.clear()
        Log.info("security-selftest-marker")
        Log.flush()
        let perms = (try? FileManager.default.attributesOfItem(atPath: Log.path ?? "")[.posixPermissions] as? NSNumber)?.intValue
        check("日志权限 0600", perms == 0o600, "实际 \(perms.map { String($0, radix: 8) } ?? "无文件")")
        let content = (try? String(contentsOfFile: Log.path ?? "", encoding: .utf8)) ?? ""
        check("日志可写入", content.contains("security-selftest-marker"))
        check("日志不含选中文本样例", !content.contains("Hello world, this is a test."))

        let originalDiagnosticLogging = Settings.diagnosticLogging
        Settings.diagnosticLogging = false
        Log.info("should-not-be-written")
        Log.flush()
        let muted = (try? String(contentsOfFile: Log.path ?? "", encoding: .utf8)) ?? ""
        check("关闭诊断日志后不写 info", !muted.contains("should-not-be-written"))
        Settings.diagnosticLogging = originalDiagnosticLogging
        Log.clear()

        // 7. 仅本地模式：绝不落到网络服务商（纯函数，不依赖网络/主线程）
        let offlineApple = ProviderPlan.plan(preferred: .tencent, appleAvailable: true, networkAllowed: false)
        let offlineNoApple = ProviderPlan.plan(preferred: .google, appleAvailable: false, networkAllowed: false)
        let offlineAuto = ProviderPlan.plan(preferred: .auto, appleAvailable: true, networkAllowed: false)
        let appleOnly: [ProviderKind]? = try? offlineApple.get()
        check("仅本地 + 已装语言包 → 只用 Apple", appleOnly == [ProviderKind.apple])
        check("仅本地 + 未装语言包 → 拒绝联网",
              (try? offlineNoApple.get()) == nil)
        let autoOnly: [ProviderKind]? = try? offlineAuto.get()
        check("仅本地 + 自动 → 只用 Apple", autoOnly == [ProviderKind.apple])

        // 8. 并发回归：runSync 必须在主线程泵转 RunLoop，不能与 @MainActor 的 Apple 状态查询互锁
#if !NO_APPLE_TRANSLATION
        if #available(macOS 26.0, *) {
            let outcome = runSync(timeout: 3) {
                _ = await AppleTranslator.isInstalled(for: .enToZh)
                return TranslationResult(translated: "ok", provider: "自测", direction: .enToZh, isLocal: true)
            }
            check("runSync 不与 @MainActor 死锁", !outcome.hasPrefix("TIMEOUT"), outcome)
        }
#endif

        // 9. 签名自检：只有写入了预期证书根的构建才做强制比对。
        // ad-hoc / 未配置签名身份的构建（如 CI 的交叉编译验证）运行时本就进入受限模式，这里如实报 SKIP。
        print("  签名：\(SecurityCheck.signingSummary())")
        if SecurityCheck.isBundled {
            switch SecurityCheck.integrity() {
            case .signedByExpectedCert:
                check("bundle 签名符合预期", true)
            case .unsigned where SecurityCheck.expectedCertRoot == nil:
                print("  SKIP  bundle 未写入预期证书根（ad-hoc 构建），运行时将进入受限模式")
            case .invalidSignature:
                check("bundle 签名有效（未被篡改）", false, "资源被篡改或签名无效")
            default:
                check("bundle 签名符合预期", false, SecurityCheck.signingSummary())
            }
        } else {
            print("  SKIP  非 .app 运行，跳过签名校验")
        }

        print(failures == 0 ? "== 全部通过 ==" : "== 有 \(failures) 项失败 ==")
        return failures == 0 ? 0 : 1
    }

    // MARK: - LLM 命令行

    static func runLLMTest(path: String) -> Int32 {
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else {
            print("无法读取文件：\(path)")
            return 1
        }
        let text = SecurityPolicy.clamp(raw.trimmingCharacters(in: .whitespacesAndNewlines),
                                        to: Settings.maxCharacters)
        let direction = TranslationDirection.detect(text)
        print("== LLM 翻译测试 ==")
        print("配置：\(LLMStore.hostDescription) · \(LLMStore.model) · Key\(LLMStore.hasKey ? "已保存" : "未配置")")
        let start = Date()
        let outcome = runQualityTranslate(text: text, provider: .llm, direction: direction, timeout: 120)
        print("耗时 \(Int(Date().timeIntervalSince(start) * 1000))ms")
        print(outcome)
        return outcome.hasPrefix("OK(") ? 0 : 1
    }

    // MARK: - LLM 钥匙串 + 网络自测（必须用 .app 启动，终端子进程没有钥匙串权限）

    static func runLLMSelftest(report path: String) -> Int32 {
        var lines: [String] = []
        var failures = 0
        func say(_ line: String) { lines.append(line); print(line) }

        say("== LLM 自测 ==")
        let account = "selftest-key"
        let sample = "sk-selftest-123456"
        let saved = Keychain.set(sample, account: account)
        if saved != errSecSuccess { failures += 1 }
        say("keychain set=\(saved == errSecSuccess ? "OK" : "FAIL") status=\(saved)")
        var readBack: String?
        if case .success(let value) = Keychain.read(account: account) { readBack = value }
        if readBack != sample { failures += 1 }
        say("keychain read=\(readBack == sample ? "OK" : "MISMATCH")")
        let deleted = Keychain.delete(account: account)
        var afterDelete: KeychainRead = .failed(errSecSuccess)
        afterDelete = Keychain.read(account: account)
        if afterDelete != .notFound || !deleted { failures += 1 }
        say("keychain delete=\(deleted) read-after=\(afterDelete == .notFound ? "nil" : "still-there")")

        // 记录并恢复，自测不得污染用户配置。
        // 无论用户是否已有真实 Key，网络段一律使用假 Key：
        // 真实 Key 不得被发往本机 18080 的明文 HTTP 端口。
        let hadUserKey = LLMStore.hasSavedKey
        let previousPreset = LLMStore.presetID
        let previousEndpoint = LLMStore.endpoint
        let previousModel = LLMStore.model
        let previousEnabled = LLMStore.enabled
        var previousKey: String?
        if hadUserKey {
            switch Keychain.read(account: "apiKey") {
            case .success(let value): previousKey = value
            case .notFound, .failed: previousKey = nil
            }
        }
        guard !hadUserKey || previousKey != nil else {
            say("ABORT 无法备份现有 Key，跳过网络段（不会发送真实 Key）")
            try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
            return 1
        }
        guard LLMStore.saveKey("sk-test-123456") else {
            say("ABORT 无法写入测试 Key")
            try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
            return 1
        }
        LLMStore.presetID = "custom"
        LLMStore.endpoint = "http://127.0.0.1:18080/v1"
        LLMStore.model = "test-model"
        LLMStore.enabled = true
        say("configured=\(LLMStore.isConfigured()) host=\(LLMStore.hostDescription) key=TEST")

        let start = Date()
        let outcome = runQualityTranslate(text: "Hello, world.", provider: .llm, direction: .enToZh, timeout: 30)
        say("translate \(Int(Date().timeIntervalSince(start) * 1000))ms -> \(outcome)")
        if !outcome.hasPrefix("OK(") { failures += 1 }

        // 恢复用户原有 Key（没有就清掉测试 Key）
        if hadUserKey, let previousKey {
            if !LLMStore.saveKey(previousKey) {
                say("WARN 恢复用户 Key 失败，请手动重新保存")
                failures += 1
            }
        } else {
            LLMStore.clearKey()
        }
        LLMStore.presetID = previousPreset
        LLMStore.endpoint = previousEndpoint.isEmpty ? "" : previousEndpoint
        LLMStore.model = previousModel.isEmpty ? "" : previousModel
        LLMStore.enabled = previousEnabled
        if previousEndpoint.isEmpty { UserDefaults.standard.removeObject(forKey: "llmEndpoint") }
        if previousModel.isEmpty { UserDefaults.standard.removeObject(forKey: "llmModel") }
        try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
        return failures == 0 ? 0 : 1
    }

    // MARK: - 辅助功能探针（命令行）

    // MARK: - 截图翻译 / OCR

    static func runPermissionReport() -> Int32 {
        print("== 权限 ==")
        print("辅助功能：\(AXIsProcessTrusted() ? "已授权" : "未授权")")
        print("屏幕录制：\(ScreenRecordingPermission.isGranted ? "已授权" : "未授权")")
        return 0
    }

    static func runCaptureTest(x: Double, y: Double, width: Double, height: Double, output: String) -> Int32 {
        do {
            let image = try ScreenCapture.capture(CGRect(x: x, y: y, width: width, height: height))
            let path = output as NSString
            guard let destination = CGImageDestinationCreateWithURL(
                URL(fileURLWithPath: path.expandingTildeInPath) as CFURL,
                "public.png" as CFString, 1, nil
            ) else {
                print("FAIL 无法写文件")
                return 1
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else {
                print("FAIL 写 PNG 失败")
                return 1
            }
            print("OK captured \(image.width)x\(image.height) -> \(path.expandingTildeInPath)")
            return 0
        } catch {
            print("FAIL \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
            return 1
        }
    }

    /// --ocr <图片路径>：跑一次 OCR，再走一遍真实翻译链路，用于验证截图翻译的识别+翻译。
    static func runOCRTest(path: String) -> Int32 {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            print("FAIL 无法读取图片：\(path)")
            return 1
        }
        print("== OCR 测试 == 图片 \(image.width)x\(image.height)")

        let started = Date()
        let text: String
        do {
            text = try TextRecognizer.recognize(image)
        } catch {
            print("FAIL OCR：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
            return 1
        }
        let ocrMillis = Int(Date().timeIntervalSince(started) * 1000)
        print("识别耗时：\(ocrMillis)ms，\(text.count) 字符")
        print("识别原文：\(trimmed(text))")
        guard !text.isEmpty else { return 1 }

        let direction = TranslationDirection.detect(text)
        print("方向判定：\(direction.displayName)")

        let preferred = Settings.provider
        var translationLine = "翻译结果：TIMEOUT"
        var finished = false
        Task {
            do {
                let result = try await Translator.shared.translate(text, preferred: preferred, direction: .auto)
                translationLine = "翻译结果：[\(result.provider)] \(trimmed(result.translated))"
            } catch {
                translationLine = "翻译失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)"
            }
            finished = true
        }
        let deadline = Date().addingTimeInterval(40)
        while !finished, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        print(translationLine)
        return translationLine.hasPrefix("翻译结果：[") ? 0 : 1
    }

    static func runAccessibilityProbe() -> Int32 {
        print("== 辅助功能探针 ==")
        print("trusted=\(AXIsProcessTrusted())")
        if let app = NSWorkspace.shared.frontmostApplication {
            print("frontmost=\(app.localizedName ?? "?") (\(app.bundleIdentifier ?? "?")) pid=\(app.processIdentifier)")
        }
        let service = SelectionService()
        guard let selection = service.currentSelection(useClipboardFallback: true) else {
            print("selection=nil（没检测到选中文字）")
            return 1
        }
        print("selection chars=\(selection.text.count) app=\(selection.appName) pid=\(selection.pid) clipboard=\(selection.usedClipboard)")
        print("text=\(selection.text.prefix(200))")
        if let rect = selection.rect {
            print("rect=x\(Int(rect.minX)) y\(Int(rect.minY)) w\(Int(rect.width)) h\(Int(rect.height))")
        } else {
            print("rect=nil")
        }
        return 0
    }

    // MARK: - 生成 App 图标

    static func renderAppIcon(to path: String) -> Bool {
        let side: CGFloat = 1024
        let size = NSSize(width: side, height: side)
        let image = NSImage(size: size, flipped: false) { rect in
            let inset: CGFloat = 44
            let body = rect.insetBy(dx: inset, dy: inset)
            let radius = body.width * 0.225
            let shape = NSBezierPath(roundedRect: body, xRadius: radius, yRadius: radius)
            let gradient = NSGradient(starting: NSColor(calibratedRed: 0.29, green: 0.55, blue: 1.0, alpha: 1),
                                      ending: NSColor(calibratedRed: 0.09, green: 0.26, blue: 0.82, alpha: 1))
            gradient?.draw(in: shape, angle: -90)

            let glyph = NSAttributedString(string: "译", attributes: [
                .font: NSFont.systemFont(ofSize: 520, weight: .semibold),
                .foregroundColor: NSColor.white
            ])
            let glyphSize = glyph.size()
            glyph.draw(at: NSPoint(x: (rect.width - glyphSize.width) / 2,
                                   y: (rect.height - glyphSize.height) / 2 + 10))
            return true
        }
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: URL(fileURLWithPath: path))) != nil
    }

    // MARK: - 浮层截图（用来自检界面效果）

    static func renderSnapshots(into directory: String, completion: @escaping () -> Void) {
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)

        let card = ResultCardView(frame: .zero)
        let cardSize = card.preferredSize
        let canvasWidth = cardSize.width + 48
        let canvasHeight = cardSize.height + 150

        let canvas = NSView(frame: NSRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight))
        canvas.wantsLayer = true
        canvas.layer?.backgroundColor = NSColor(calibratedWhite: 0.93, alpha: 1).cgColor

        let button = PillView(title: "译",
                              fontSize: 14,
                              background: NSColor(calibratedWhite: 0.10, alpha: 0.98),
                              hoverBackground: NSColor(calibratedWhite: 0.22, alpha: 0.98))
        button.borderColor = NSColor(calibratedWhite: 1, alpha: 0.28)
        button.frame = NSRect(x: 24, y: canvasHeight - 66, width: 44, height: 28)
        canvas.addSubview(button)

        card.frame = NSRect(x: 24, y: 24, width: cardSize.width, height: cardSize.height)
        canvas.addSubview(card)

        let window = NSWindow(contentRect: canvas.frame,
                              styleMask: .borderless,
                              backing: .buffered,
                              defer: false)
        window.contentView = canvas
        window.backgroundColor = NSColor(calibratedWhite: 0.93, alpha: 1)
        window.isOpaque = true
        window.orderFrontRegardless()

        func capture(_ name: String, _ done: @escaping () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                canvas.displayIfNeeded()
                if let rep = canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds) {
                    canvas.cacheDisplay(in: canvas.bounds, to: rep)
                    if let data = rep.representation(using: .png, properties: [:]) {
                        let path = (directory as NSString).appendingPathComponent(name)
                        try? data.write(to: URL(fileURLWithPath: path))
                        print("snapshot: \(path)")
                    }
                }
                done()
            }
        }

        card.configureSuccess(
            result: TranslationResult(
                translated: "速度快、安全，而且随取随用。无论你是在浏览器里选中一段英文，还是在聊天窗口、邮件或终端里选中文字，都可以一键查看中文释义。",
                provider: "腾讯翻译",
                direction: .enToZh,
                isLocal: false
            ),
            appName: "Safari"
        )
        card.frame = NSRect(x: 24, y: 24, width: cardSize.width, height: card.preferredSize.height)
        capture("result-success.png") {
            card.configureLoading(appName: "Google Chrome")
            card.frame = NSRect(x: 24, y: 24, width: cardSize.width, height: card.preferredSize.height)
            capture("result-loading.png") {
                card.configureFailure(
                    message: "翻译失败：腾讯翻译：网络无响应；MyMemory：免费额度受限",
                    appName: "Notes"
                )
                card.frame = NSRect(x: 24, y: 24, width: cardSize.width, height: card.preferredSize.height)
                capture("result-error.png") {
                    card.configureScreenshotSuccess(
                        result: TranslationResult(
                            translated: "在任何地方选择文本，都足以获得翻译。这句话故意写得长一些，方便拖拽框选。",
                            provider: "Apple 本地翻译",
                            direction: .enToZh,
                            isLocal: true
                        ),
                        appName: "截图",
                        sourceText: "Selecting text anywhere on a Mac should be enough to get a translation. This sentence is intentionally long so that dragging across it produces a comfortable selection target."
                    )
                    canvas.setFrameSize(NSSize(width: canvasWidth, height: card.preferredSize.height + 200))
                    window.setContentSize(canvas.frame.size)
                    card.frame = NSRect(x: 24, y: 24, width: cardSize.width, height: card.preferredSize.height)
                    capture("result-screenshot.png") {
                        // 框选浮层预览：铺一层模拟「网页文字」，再叠加半透明遮罩和选区
                        let overlayCanvas = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 560))
                        overlayCanvas.wantsLayer = true
                        overlayCanvas.layer?.backgroundColor = NSColor.white.cgColor
                        for index in 0..<5 {
                            let line = NSView(frame: NSRect(x: 90, y: 430 - CGFloat(index) * 52, width: 720, height: 18))
                            line.wantsLayer = true
                            line.layer?.backgroundColor = NSColor(calibratedWhite: 0.80, alpha: 1).cgColor
                            line.layer?.cornerRadius = 3
                            overlayCanvas.addSubview(line)
                        }
                        let captureView = RegionSelectionView(frame: overlayCanvas.bounds)
                        captureView.setPreviewSelection(CGRect(x: 96, y: 372, width: 520, height: 118))
                        overlayCanvas.addSubview(captureView)

                        let overlayWindow = NSWindow(contentRect: overlayCanvas.frame,
                                                     styleMask: .borderless,
                                                     backing: .buffered,
                                                     defer: false)
                        overlayWindow.contentView = overlayCanvas
                        overlayWindow.orderFrontRegardless()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            overlayCanvas.displayIfNeeded()
                            if let rep = overlayCanvas.bitmapImageRepForCachingDisplay(in: overlayCanvas.bounds) {
                                overlayCanvas.cacheDisplay(in: overlayCanvas.bounds, to: rep)
                                if let data = rep.representation(using: .png, properties: [:]) {
                                    let path = (directory as NSString).appendingPathComponent("region-overlay.png")
                                    try? data.write(to: URL(fileURLWithPath: path))
                                    print("snapshot: \(path)")
                                }
                            }
                            overlayWindow.orderOut(nil)
                            window.orderOut(nil)
                            completion()
                        }
                    }
                }
            }
        }
    }
    // MARK: - Apple 本地翻译探针

    /// `--appletest`：打印 Apple 本地翻译的语言包状态，已安装则实测一句。
#if !NO_APPLE_TRANSLATION
    static func runAppleTranslationTest() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        DispatchQueue.main.asyncAfter(deadline: .now() + 90) {
            print("TIMEOUT")
            exit(2)
        }

        Task { @MainActor in
            guard #available(macOS 26.0, *) else {
                print("apple translation requires macOS 26 or newer")
                exit(1)
            }
            print("apple en→zh: \(await AppleTranslator.statusDescription(for: .enToZh))")
            print("apple zh→en: \(await AppleTranslator.statusDescription(for: .zhToEn))")
            guard await AppleTranslator.isInstalled(for: .enToZh),
                  await AppleTranslator.isInstalled(for: .zhToEn) else {
                print("apple language pack not installed")
                exit(0)
            }
            do {
                let sample = "The committee has not yet decided whether the proposal should be submitted before the end of the quarter."
                let start = Date()
                let output = try await AppleTranslator.translate(sample, direction: .enToZh)
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                print("apple en→zh in \(ms)ms: \(output)")

                let chinese = "这是一个用于测试中译英的句子。"
                let start2 = Date()
                let back = try await AppleTranslator.translate(chinese, direction: .zhToEn)
                let ms2 = Int(Date().timeIntervalSince(start2) * 1000)
                print("apple zh→en in \(ms2)ms: \(back)")

                let short = try await AppleTranslator.translate("你好，世界。", direction: .zhToEn)
                print("apple short zh→en: \(short)")
            } catch {
                print("apple failed: \(error)")
                exit(1)
            }
            exit(0)
        }

        app.run()
    }
#endif
}
