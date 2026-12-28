import AppKit
import ApplicationServices

// 驱动「LLM 翻译设置」窗口：填地址/模型/Key → 保存 → 测试连接。
// 通过 LaunchServices(open) 启动，确保不继承终端沙箱，钥匙串可用。

func appKitHeight() -> CGFloat { NSScreen.screens.first?.frame.height ?? 1117 }

func axValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
    return value
}

func axString(_ element: AXUIElement, _ attribute: String) -> String? {
    axValue(element, attribute) as? String
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    (axValue(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
}

func walk(_ element: AXUIElement, depth: Int = 0, _ visit: (AXUIElement) -> Bool) -> Bool {
    if depth > 12 { return false }
    if visit(element) { return true }
    for child in children(element) {
        if walk(child, depth: depth + 1, visit) { return true }
    }
    return false
}

func findWindow(_ pid: pid_t, title: String) -> AXUIElement? {
    let app = AXUIElementCreateApplication(pid)
    guard let windows = axValue(app, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
    return windows.first { axString($0, kAXTitleAttribute) == title }
}

func collect(_ root: AXUIElement, role: String) -> [AXUIElement] {
    var result: [AXUIElement] = []
    _ = walk(root) { element in
        if axString(element, kAXRoleAttribute) == role { result.append(element) }
        return false
    }
    return result
}

func press(_ button: AXUIElement) -> Bool {
    AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
}

func typeText(_ text: String) {
    let source = CGEventSource(stateID: .combinedSessionState)
    for scalar in text.unicodeScalars {
        var unit = UniChar(scalar.value)
        let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
        down?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit)
        down?.post(tap: .cghidEventTap)
        let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
        up?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit)
        up?.post(tap: .cghidEventTap)
        usleep(12_000)
    }
}

@discardableResult
func fill(_ field: AXUIElement, with text: String) -> Bool {
    // 优先直接写 AXValue（不依赖前台焦点/键盘事件）；NSSecureTextField 可能拒绝，则回退键盘输入。
    if AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, text as CFString) == .success {
        usleep(120_000)
        if axString(field, kAXValueAttribute) == text { return true }
    }
    if AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success {
        usleep(160_000)
        // ⌘A 全选后输入，覆盖占位内容
        let source = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
        down?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
        up?.flags = .maskCommand
        up?.post(tap: .cghidEventTap)
        usleep(80_000)
        typeText(text)
        usleep(160_000)
        if let read = axString(field, kAXValueAttribute), read == text { return true }
    }
    return false
}

let appPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : NSString(string: "~/Applications/SelectTranslate.app").expandingTildeInPath
let bundleID = "com.maxion.selecttranslate"

func appBinaryPath(_ appPath: String) -> String {
    appPath.hasSuffix("/") ? appPath + "Contents/MacOS/SelectTranslate" : appPath + "/Contents/MacOS/SelectTranslate"
}

func runAppCLI(_ args: [String]) -> (Int32, String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: appBinaryPath(appPath))
    process.arguments = args
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do { try process.run() } catch { return (1, "FAIL \(error)") }
    process.waitUntilExit()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return (process.terminationStatus, output)
}

/// 读取/恢复被测 App 的 LLM 配置（UserDefaults suite = App bundle id）。
struct LLMConfigSnapshot {
    static let keys = ["llmPreset", "llmEndpoint", "llmModel", "llmEnabled", "llmHasKey"]
    let defaults: UserDefaults
    let values: [String: Any]

    init() {
        let store = UserDefaults(suiteName: bundleID) ?? .standard
        defaults = store
        var snapshot: [String: Any] = [:]
        for key in Self.keys {
            if let value = store.object(forKey: key) { snapshot[key] = value }
        }
        values = snapshot
    }

    func restore() {
        for key in Self.keys {
            if let value = values[key] {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        defaults.synchronize()
    }
}

func stopRunningApp() {
    NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).forEach { $0.terminate() }
    usleep(600_000)
}

func run() -> Int32 {
    guard FileManager.default.isExecutableFile(atPath: appBinaryPath(appPath)) else {
        print("FAIL 找不到 \(appBinaryPath(appPath))，请先 make install")
        return 1
    }

    // 先保护用户已有的真实 Key：默认拒绝运行，显式允许时先备份到独立钥匙串账户，结束恢复。
    let snapshot = LLMConfigSnapshot()
    let hadSavedKey = snapshot.defaults.bool(forKey: "llmHasKey")
    let allowOverwrite = ProcessInfo.processInfo.environment["E2E_ALLOW_KEY_OVERWRITE"] == "1"
    if hadSavedKey && !allowOverwrite {
        print("REFUSE 检测到已保存的真实 LLM API Key：e2e-llm 会临时改写 Key 与 LLM 配置。")
        print("       确认风险后运行：E2E_ALLOW_KEY_OVERWRITE=1 make e2e-llm（结束会自动恢复）")
        return 2
    }
    if hadSavedKey {
        let (code, output) = runAppCLI(["--llm-key-backup"])
        print("Key 备份：\(output)")
        guard code == 0, output.contains("backup=OK") else {
            print("FAIL 无法备份现有 Key，已中止（不会覆盖）")
            return 1
        }
    }

    var cleaned = false
    func cleanup() {
        guard !cleaned else { return }
        cleaned = true
        stopRunningApp()
        let (code, output) = runAppCLI(["--llm-key-restore"])
        print("Key 恢复：\(output)（exit \(code)）")
        if hadSavedKey && (code != 0 || !output.contains("restore=OK")) {
            print("WARN 未能自动恢复原 Key，请在「LLM 翻译设置」里重新填写")
        }
        snapshot.restore()
        print("LLM 配置已恢复")
    }
    defer { cleanup() }

    // 先退出旧实例，确保带参数重启
    stopRunningApp()

    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    task.arguments = ["-n", appPath, "--args", "--llm-settings"]
    try? task.run()
    task.waitUntilExit()
    usleep(2_500_000)

    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
        print("FAIL 没有启动 App"); return 1
    }
    app.activate(options: [.activateAllWindows])
    let pid = app.processIdentifier
    print("被测试 App pid=\(pid)")

    var window: AXUIElement?
    for _ in 0..<20 {
        window = findWindow(pid, title: "LLM 翻译设置")
        if window != nil { break }
        usleep(300_000)
    }
    guard let window else { print("FAIL 没找到 LLM 翻译设置窗口"); return 1 }
    print("  ✅ 设置窗口已打开")

    var allFields = collect(window, role: kAXTextFieldRole)
    // macOS 27 上 NSSecureTextField 的 AX role 是 AXTextField，靠 subrole 区分。
    var secureFields = collect(window, role: "AXSecureTextField")
    if secureFields.isEmpty {
        secureFields = allFields.filter { axString($0, kAXSubroleAttribute) == "AXSecureTextField" }
    }
    var fields = allFields.filter { axString($0, kAXSubroleAttribute) != "AXSecureTextField" }
    print("  文本框=\(fields.count) 安全框=\(secureFields.count)")
    guard fields.count >= 2, secureFields.count >= 1 else { print("FAIL 控件数量不对"); return 1 }

    if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
        app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        for _ in 0..<20 {
            usleep(150_000)
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { break }
        }
    }
    print("  frontmost=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")

    fill(fields[0], with: "http://127.0.0.1:18080/v1")
    fill(fields[1], with: "test-model")
    let secureFilled = fill(secureFields[0], with: "sk-test-123456")
    usleep(200_000)
    let endpointReadback = axString(fields[0], kAXValueAttribute) ?? ""
    let modelReadback = axString(fields[1], kAXValueAttribute) ?? ""
    print("  字段回读：endpoint=\(endpointReadback) model=\(modelReadback) secure-filled=\(secureFilled)")
    guard endpointReadback.contains("127.0.0.1:18080"), modelReadback == "test-model" else {
        print("FAIL 输入框填充未生效（不会继续，以免误用真实 LLM 配置）")
        return 1
    }

    let buttons = collect(window, role: kAXButtonRole)
    func button(_ title: String) -> AXUIElement? {
        buttons.first { (axString($0, kAXTitleAttribute) ?? "").contains(title) }
    }
    guard let save = button("保存") else { print("FAIL 没找到保存按钮"); return 1 }
    _ = press(save)
    usleep(700_000)

    var status = ""
    let labels = collect(window, role: kAXStaticTextRole)
    for label in labels {
        let value = axString(label, kAXValueAttribute) ?? ""
        if value.contains("已保存：") || value.contains("不合法") || value.contains("尚未配置") || value.contains("保存 API Key 失败") {
            status = value
            break
        }
    }
    print("保存后状态：\(status)")
    guard status.contains("已保存") else { print("FAIL 保存失败"); return 1 }
    print("  ✅ 地址/模型/Key 已保存（Key 进钥匙串）")

    guard let test = button("测试连接") else { print("FAIL 没找到测试按钮"); return 1 }
    _ = press(test)

    var outcome = ""
    for _ in 0..<40 {
        usleep(250_000)
        for label in collect(window, role: kAXStaticTextRole) {
            let value = axString(label, kAXValueAttribute) ?? ""
            if value.contains("测试成功") || value.contains("测试失败") { outcome = value }
        }
        if !outcome.isEmpty { break }
    }
    print("测试结果：\(outcome)")
    guard outcome.contains("测试成功") else { print("FAIL 连接测试失败"); return 1 }
    guard outcome.contains("[mock]") else { print("FAIL 没有打到本地 mock（可能误用了真实 LLM 配置）"); return 1 }
    print("  ✅ 经钥匙串 Key 访问本地 LLM 服务成功（mock 已应答）")
    return 0
}

exit(run())
