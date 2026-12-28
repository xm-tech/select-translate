import AppKit
import Security

let arguments = CommandLine.arguments
if let index = arguments.firstIndex(of: "--log"), index + 1 < arguments.count {
    Log.configure(path: arguments[index + 1])
} else {
    Log.configureDefault()
}
Log.info("launch args=\(arguments.dropFirst().joined(separator: " "))")

/// 高权限 CLI 子命令（读选区/截图/OCR）在 .app 内也必须先通过完整性校验。
func requireIntegrityForBundledCLI() -> Bool {
    if SecurityCheck.isBundled, SecurityCheck.integrity() != .signedByExpectedCert {
        FileHandle.standardError.write(Data("签名校验未通过（\(SecurityCheck.signingSummary())），拒绝执行。\n".utf8))
        return false
    }
    return true
}

if arguments.contains("--security-selftest") {
    // 失败时返回非零退出码，避免 CI / make security 把失败当成通过
    exit(SelfTest.runSecuritySelftest())
}

if arguments.contains("--offline-selftest") {
    exit(SelfTest.runOfflineSelftest())
}

if let index = arguments.firstIndex(of: "--quality"), index + 1 < arguments.count {
    exit(SelfTest.runQualityCompare(path: arguments[index + 1]))
}

if let index = arguments.firstIndex(of: "--llmtest"), index + 1 < arguments.count {
    exit(SelfTest.runLLMTest(path: arguments[index + 1]))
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

// 供 E2E 工具保护用户真实 Key：先备份到独立 account，测试结束再恢复。
if arguments.contains("--llm-key-backup") {
    guard let key = LLMStore.loadKey(), !key.isEmpty else {
        print("backup=NONE")
        exit(0)
    }
    let ok = Keychain.set(key, account: "e2eBackupKey") == errSecSuccess
    print(ok ? "backup=OK" : "backup=FAIL")
    exit(ok ? 0 : 1)
}

if arguments.contains("--llm-key-restore") {
    var ok = true
    switch Keychain.read(account: "e2eBackupKey") {
    case .success(let key):
        ok = LLMStore.saveKey(key)
    case .notFound:
        LLMStore.clearKey()
    case .failed:
        ok = false
    }
    _ = Keychain.delete(account: "e2eBackupKey")
    print(ok ? "restore=OK" : "restore=FAIL")
    exit(ok ? 0 : 1)
}

if let index = arguments.firstIndex(of: "--llm-selftest") {
    let path = index + 1 < arguments.count ? arguments[index + 1] : "/tmp/llm-selftest.txt"
    exit(SelfTest.runLLMSelftest(report: path))
}

if arguments.contains("--selftest") {
    exit(SelfTest.runTranslationCLI())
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
    exit(SelfTest.runPermissionReport())
}

if let index = arguments.firstIndex(of: "--ocr"), index + 1 < arguments.count {
    guard requireIntegrityForBundledCLI() else { exit(1) }
    exit(SelfTest.runOCRTest(path: arguments[index + 1]))
}

if let index = arguments.firstIndex(of: "--capture"), index + 4 < arguments.count {
    guard requireIntegrityForBundledCLI() else { exit(1) }
    exit(SelfTest.runCaptureTest(x: Double(arguments[index + 1]) ?? 0,
                                 y: Double(arguments[index + 2]) ?? 0,
                                 width: Double(arguments[index + 3]) ?? 0,
                                 height: Double(arguments[index + 4]) ?? 0,
                                 output: index + 5 < arguments.count ? arguments[index + 5] : "/tmp/capture.png"))
}

if arguments.contains("--axtest") {
    guard requireIntegrityForBundledCLI() else { exit(1) }
    exit(SelfTest.runAccessibilityProbe())
}

#if !NO_APPLE_TRANSLATION
if arguments.contains("--appletest") {
    SelfTest.runAppleTranslationTest()
    exit(0)
}
#else
if arguments.contains("--appletest") {
    print("当前构建未包含 Apple 本地翻译（编译时 SDK 低于 macOS 26）")
    exit(2)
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
