import AppKit

let arguments = CommandLine.arguments
if let index = arguments.firstIndex(of: "--log"), index + 1 < arguments.count {
    Log.configure(path: arguments[index + 1])
} else {
    Log.configureDefault()
}
Log.info("launch args=\(arguments.dropFirst().joined(separator: " "))")

if arguments.contains("--security-selftest") {
    // 失败时返回非零退出码，避免 CI / make security 把失败当成通过
    exit(SelfTest.runSecuritySelftest())
}

if let index = arguments.firstIndex(of: "--quality"), index + 1 < arguments.count {
    SelfTest.runQualityCompare(path: arguments[index + 1])
    exit(0)
}

if let index = arguments.firstIndex(of: "--llmtest"), index + 1 < arguments.count {
    SelfTest.runLLMTest(path: arguments[index + 1])
    exit(0)
}

if arguments.contains("--llm-purge-legacy") {
    let deleted = LLMStore.purgeLegacyKeys()
    print("已删除 \(deleted) 个旧 service 条目（若系统弹出授权框，点「允许」后才会真正删除）")
    exit(0)
}

if arguments.contains("--llm-clear-key") {
    LLMStore.clearKey()
    print("已清除 LLM API Key（仅当前 service；旧 service 的历史条目用 --llm-purge-legacy）")
    exit(0)
}

if arguments.contains("--llmkey") {
    let line = (readLine() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if line.isEmpty {
        print("stdin 没有读到 Key")
    } else if LLMStore.saveKey(line) {
        print("Key 已写入钥匙串：\(SecurityPolicy.redact(line))")
    } else {
        print("写入钥匙串失败 status=\(Keychain.lastStatus)")
    }
    exit(0)
}

if let index = arguments.firstIndex(of: "--llm-selftest") {
    let path = index + 1 < arguments.count ? arguments[index + 1] : "/tmp/llm-selftest.txt"
    SelfTest.runLLMSelftest(report: path)
    exit(0)
}

if arguments.contains("--selftest") {
    SelfTest.runTranslationCLI()
    exit(0)
}

if arguments.contains("--request-ax") {
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    let trusted = AXIsProcessTrustedWithOptions(options)
    print("ax trusted=\(trusted)")
    exit(0)
}

if arguments.contains("--request-screen") {
    let granted = ScreenRecordingPermission.request()
    print("screen recording granted=\(granted) (需重启 App 生效)")
    exit(0)
}

if arguments.contains("--permissions") {
    SelfTest.runPermissionReport()
    exit(0)
}

if let index = arguments.firstIndex(of: "--ocr"), index + 1 < arguments.count {
    SelfTest.runOCRTest(path: arguments[index + 1])
    exit(0)
}

if let index = arguments.firstIndex(of: "--capture"), index + 4 < arguments.count {
    SelfTest.runCaptureTest(x: Double(arguments[index + 1]) ?? 0,
                            y: Double(arguments[index + 2]) ?? 0,
                            width: Double(arguments[index + 3]) ?? 0,
                            height: Double(arguments[index + 4]) ?? 0,
                            output: index + 5 < arguments.count ? arguments[index + 5] : "/tmp/capture.png")
    exit(0)
}

if arguments.contains("--axtest") {
    SelfTest.runAccessibilityProbe()
    exit(0)
}

#if !NO_APPLE_TRANSLATION
if arguments.contains("--appletest") {
    SelfTest.runAppleTranslationTest()
    exit(0)
}
#endif

if let index = arguments.firstIndex(of: "--icon"), index + 1 < arguments.count {
    let path = arguments[index + 1]
    let ok = SelfTest.renderAppIcon(to: path)
    print(ok ? "icon written: \(path)" : "icon failed")
    exit(ok ? 0 : 1)
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
