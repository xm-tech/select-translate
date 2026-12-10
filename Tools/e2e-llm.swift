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
    let source = CGEventSource(stateID: .hidSystemState)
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

func fill(_ field: AXUIElement, with text: String) {
    if AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success {
        usleep(120_000)
        // ⌘A 全选后输入，覆盖占位内容
        let source = CGEventSource(stateID: .hidSystemState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
        down?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
        up?.flags = .maskCommand
        up?.post(tap: .cghidEventTap)
        usleep(80_000)
        typeText(text)
        usleep(120_000)
    }
}

let appPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : NSString(string: "~/Applications/SelectTranslate.app").expandingTildeInPath
let bundleID = "com.maxion.selecttranslate"

// 先退出旧实例，确保带参数重启
NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).forEach { $0.terminate() }
usleep(600_000)

let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
task.arguments = ["-n", appPath, "--args", "--llm-settings"]
try? task.run()
task.waitUntilExit()
usleep(2_500_000)

guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
    print("FAIL 没有启动 App"); exit(1)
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
guard let window else { print("FAIL 没找到 LLM 翻译设置窗口"); exit(1) }
print("  ✅ 设置窗口已打开")

var fields = collect(window, role: kAXTextFieldRole)
var secureFields = collect(window, role: "AXSecureTextField")
print("  文本框=\(fields.count) 安全框=\(secureFields.count)")
guard fields.count >= 2, secureFields.count >= 1 else { print("FAIL 控件数量不对"); exit(1) }

fill(fields[0], with: "http://127.0.0.1:18080/v1")
fill(fields[1], with: "test-model")
fill(secureFields[0], with: "sk-test-123456")
usleep(200_000)

let buttons = collect(window, role: kAXButtonRole)
func button(_ title: String) -> AXUIElement? {
    buttons.first { (axString($0, kAXTitleAttribute) ?? "").contains(title) }
}
guard let save = button("保存") else { print("FAIL 没找到保存按钮"); exit(1) }
_ = press(save)
usleep(700_000)

var status = ""
let labels = collect(window, role: kAXStaticTextRole)
for label in labels {
    let value = axString(label, kAXValueAttribute) ?? ""
    if value.contains("已保存") || value.contains("不合法") || value.contains("尚未配置") {
        status = value
        break
    }
}
print("保存后状态：\(status)")
guard status.contains("已保存") else { print("FAIL 保存失败"); exit(1) }
print("  ✅ 地址/模型/Key 已保存（Key 进钥匙串）")

guard let test = button("测试连接") else { print("FAIL 没找到测试按钮"); exit(1) }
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
guard outcome.contains("测试成功") else { print("FAIL 连接测试失败"); exit(1) }
print("  ✅ 经钥匙串 Key 访问本地 LLM 服务成功")
