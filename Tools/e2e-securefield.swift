import AppKit
import ApplicationServices
import CoreGraphics

/// e2e-securefield：验证密码框（NSSecureTextField）场景下：
/// 1) 被测 App 识别到 AXSecureTextField 后不弹「译」按钮、不触发 ⌘C 兜底、不碰剪贴板；
/// 2) 同一宿主里的普通文本框仍能正常弹出按钮并翻译（证明驱动与主流程有效）。
///
/// 宿主 App 见 Tools/SecureFieldHost.swift（bundle id com.maxion.e2e.securefieldhost，
/// 不在被测 App 的密码类黑名单里，因此靠的是 AXSecureTextField 判定）。
enum SecureFieldE2E {
    static let workdir: String = {
        if let override = ProcessInfo.processInfo.environment["E2E_WORKDIR"], !override.isEmpty { return override }
        return FileManager.default.currentDirectoryPath + "/.tmp/e2e-securefield-out"
    }()
    static var logPath: String { (workdir as NSString).appendingPathComponent("app.log") }
    static let hostBundleID = "com.maxion.e2e.securefieldhost"
    static let sentinel = "CLIP-SENTINEL-SECUREFIELD"

    // MARK: - AX 工具

    static func axValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }
    static func axString(_ element: AXUIElement, _ attribute: String) -> String {
        (axValue(element, attribute) as? String) ?? ""
    }
    static func axChildren(_ element: AXUIElement) -> [AXUIElement] {
        (axValue(element, kAXChildrenAttribute as String) as? [AXUIElement]) ?? []
    }
    static func findFirst(_ element: AXUIElement, depth: Int = 0, _ pred: (AXUIElement) -> Bool) -> AXUIElement? {
        if pred(element) { return element }
        guard depth < 16 else { return nil }
        for child in axChildren(element) {
            if let hit = findFirst(child, depth: depth + 1, pred) { return hit }
        }
        return nil
    }
    /// AX 的 position/size 与 CGEvent 鼠标坐标同为「左上角原点」全局坐标，无需转换。
    static func rawFrame(_ element: AXUIElement) -> CGRect? {
        guard let p = axValue(element, kAXPositionAttribute as String),
              let s = axValue(element, kAXSizeAttribute as String) else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(p, to: AXValue.self), .cgPoint, &point),
              AXValueGetValue(unsafeBitCast(s, to: AXValue.self), .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }
    static func windowFrames(pid: pid_t) -> [CGRect] {
        let app = AXUIElementCreateApplication(pid)
        let windows = (axValue(app, kAXWindowsAttribute as String) as? [AXUIElement]) ?? []
        return windows.compactMap { rawFrame($0) }
    }

    // MARK: - 鼠标 / 剪贴板 / 日志

    static func postMouse(_ type: CGEventType, _ point: CGPoint) {
        CGEvent(mouseEventSource: CGEventSource(stateID: .combinedSessionState),
                mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    }
    static func drag(from: CGPoint, to: CGPoint) {
        postMouse(.mouseMoved, from); usleep(120_000)
        postMouse(.leftMouseDown, from); usleep(100_000)
        for i in 1...18 {
            let t = CGFloat(i) / 18
            postMouse(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
            usleep(14_000)
        }
        postMouse(.leftMouseUp, to)
    }
    static func click(_ point: CGPoint) {
        postMouse(.mouseMoved, point); usleep(100_000)
        postMouse(.leftMouseDown, point); usleep(90_000)
        postMouse(.leftMouseUp, point)
    }
    static func logText() -> String {
        (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
    }

    // MARK: - 主流程

    static func run() -> Int32 {
        let args = CommandLine.arguments
        guard args.count > 1 else {
            print("用法：e2e-securefield <App 可执行文件路径>")
            return 2
        }
        let appBinary = args[1]
        try? FileManager.default.createDirectory(atPath: workdir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(atPath: logPath)
        var failures = 0
        func check(_ condition: Bool, _ message: String) {
            print(condition ? "  ✅ \(message)" : "  ❌ \(message)")
            if !condition { failures += 1 }
        }

        let hostPath = FileManager.default.currentDirectoryPath + "/.tmp/E2ESecureFieldHost.app"
        guard FileManager.default.fileExists(atPath: hostPath) else {
            print("FAIL 找不到宿主 App：\(hostPath)（先 make tools）")
            return 1
        }

        // 1. 启动被测 App
        let watcher = Process()
        watcher.executableURL = URL(fileURLWithPath: appBinary)
        watcher.arguments = ["--log", logPath]
        do { try watcher.run() } catch { print("FAIL 启动被测 App：\(error)"); return 1 }
        let appPID = watcher.processIdentifier
        print("被测试 App pid=\(appPID)")
        sleep(2)

        // 2. 启动并激活宿主 App
        let opener = Process()
        opener.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        opener.arguments = ["-n", hostPath]
        try? opener.run()
        opener.waitUntilExit()
        sleep(2)

        guard let host = NSRunningApplication.runningApplications(withBundleIdentifier: hostBundleID).first else {
            print("FAIL 找不到宿主 App（\(hostBundleID)）")
            watcher.terminate(); return 1
        }
        host.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        usleep(900_000)
        check(NSWorkspace.shared.frontmostApplication?.bundleIdentifier == hostBundleID, "前台是 SecureFieldHost")

        let hostAX = AXUIElementCreateApplication(host.processIdentifier)
        guard let window = axValue(hostAX, kAXFocusedWindowAttribute as String).map({ unsafeBitCast($0, to: AXUIElement.self) }) else {
            print("FAIL 读不到宿主窗口"); watcher.terminate(); host.terminate(); return 1
        }
        let secureField = findFirst(window) {
            axString($0, kAXRoleAttribute as String) == "AXTextField" && axString($0, kAXSubroleAttribute as String) == "AXSecureTextField"
        } ?? findFirst(window) { axString($0, kAXRoleAttribute as String) == "AXSecureTextField" }
        let normalField = findFirst(window) {
            axString($0, kAXRoleAttribute as String) == "AXTextField" && axString($0, kAXSubroleAttribute as String) != "AXSecureTextField"
        }
        guard let secureField, let normalField,
              let secureFrame = rawFrame(secureField), let normalFrame = rawFrame(normalField) else {
            print("FAIL 找不到宿主里的安全/普通输入框")
            watcher.terminate(); host.terminate(); return 1
        }
        print("安全框=\(Int(secureFrame.minX)),\(Int(secureFrame.minY)) \(Int(secureFrame.width))×\(Int(secureFrame.height))")
        print("普通框=\(Int(normalFrame.minX)),\(Int(normalFrame.minY)) \(Int(normalFrame.width))×\(Int(normalFrame.height))")

        // 3. 剪贴板哨兵 + 在安全框内拖选
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(sentinel, forType: .string)
        let secureStart = CGPoint(x: secureFrame.minX + 12, y: secureFrame.midY)
        let secureEnd = CGPoint(x: secureFrame.maxX - 12, y: secureFrame.midY)
        drag(from: secureStart, to: secureEnd)
        usleep(2_200_000)

        // 4. 断言：无按钮/卡片、剪贴板未变、日志为跳过安全字段而非兜底
        let panelsAfterSecure = windowFrames(pid: appPID)
        let buttonPanels = panelsAfterSecure.filter { $0.width < 140 && $0.height < 100 }
        let cardPanels = panelsAfterSecure.filter { $0.width > 300 }
        check(buttonPanels.isEmpty, "安全输入框拖选后不出现「译」按钮")
        check(cardPanels.isEmpty, "安全输入框拖选后不出现结果卡片")
        check((pasteboard.string(forType: .string) ?? "") == sentinel, "剪贴板哨兵未被改动")
        var secureLogged = false
        for _ in 0..<10 {
            if logText().contains("skip secure field") { secureLogged = true; break }
            usleep(150_000)
        }
        check(secureLogged, "App 日志记录 skip secure field（AXSecureTextField 判定生效）")
        check(!logText().contains("clipboard fallback copied"), "未触发 ⌘C 剪贴板兜底")

        // 5. 对照组：普通文本框拖选 → 出现按钮并能翻译
        let normalStart = CGPoint(x: normalFrame.minX + 10, y: normalFrame.midY)
        let normalEnd = CGPoint(x: normalFrame.minX + min(normalFrame.width - 12, 300), y: normalFrame.midY)
        drag(from: normalStart, to: normalEnd)
        var buttonPanel: CGRect?
        for _ in 0..<20 {
            usleep(250_000)
            if let hit = windowFrames(pid: appPID).first(where: { $0.width < 140 && $0.height < 100 }) { buttonPanel = hit; break }
        }
        check(buttonPanel != nil, "普通文本框拖选后出现「译」按钮（对照）")
        if let buttonPanel {
            click(CGPoint(x: buttonPanel.midX, y: buttonPanel.midY))
            var shown = false
            for _ in 0..<24 {
                usleep(250_000)
                if logText().contains("translate shown") { shown = true; break }
            }
            check(shown, "普通文本框可正常翻译并展示结果（对照）")
        }

        watcher.terminate()
        host.terminate()
        print(failures == 0 ? "== 安全输入框全部通过 ==" : "== 安全输入框有 \(failures) 项失败 ==")
        return failures == 0 ? 0 : 1
    }
}

exit(SecureFieldE2E.run())
