import AppKit
import ApplicationServices
import CoreGraphics

/// e2e-nontext：验证「⌘C 兜底复制到非文本（如 Finder 文件 / 图片）后仍能还原原剪贴板」。
/// 宿主 App 见 Tools/NonTextCopyHost.swift：AX 暴露选区范围但不暴露选中文字，⌘C 写 TIFF 非文本。
enum NonTextE2E {
    static let workdir: String = {
        if let override = ProcessInfo.processInfo.environment["E2E_WORKDIR"], !override.isEmpty { return override }
        return FileManager.default.currentDirectoryPath + "/.tmp/e2e-nontext-out"
    }()
    static var logPath: String { (workdir as NSString).appendingPathComponent("app.log") }
    static let hostBundleID = "com.maxion.e2e.nontexthost"
    static let sentinel = "CLIP-SENTINEL-NONTEXT"

    static func axValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }
    static func axFrame(_ element: AXUIElement) -> CGRect? {
        guard let p = axValue(element, kAXPositionAttribute as String),
              let s = axValue(element, kAXSizeAttribute as String) else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(p, to: AXValue.self), .cgPoint, &point),
              AXValueGetValue(unsafeBitCast(s, to: AXValue.self), .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }
    static func appWindowFrames(pid: pid_t) -> [CGRect] {
        let app = AXUIElementCreateApplication(pid)
        let windows = (axValue(app, kAXWindowsAttribute as String) as? [AXUIElement]) ?? []
        return windows.compactMap { axFrame($0) }
    }
    static func postMouse(_ type: CGEventType, _ point: CGPoint) {
        CGEvent(mouseEventSource: CGEventSource(stateID: .combinedSessionState),
                mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    }
    static func drag(from: CGPoint, to: CGPoint) {
        postMouse(.mouseMoved, from); usleep(140_000)
        postMouse(.leftMouseDown, from); usleep(120_000)
        for i in 1...16 {
            let t = CGFloat(i) / 16
            postMouse(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
            usleep(15_000)
        }
        postMouse(.leftMouseUp, to)
    }
    static func logText() -> String {
        (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
    }

    static func run() -> Int32 {
        let args = CommandLine.arguments
        guard args.count > 1 else { print("用法：e2e-nontext <App 可执行文件路径>"); return 2 }
        let appBinary = args[1]
        try? FileManager.default.createDirectory(atPath: workdir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(atPath: logPath)
        var failures = 0
        func check(_ condition: Bool, _ message: String) {
            print(condition ? "  ✅ \(message)" : "  ❌ \(message)")
            if !condition { failures += 1 }
        }

        let hostPath = FileManager.default.currentDirectoryPath + "/.tmp/E2ENonTextCopyHost.app"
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

        // 2. 启动并激活宿主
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
        check(NSWorkspace.shared.frontmostApplication?.bundleIdentifier == hostBundleID, "前台是 NonTextCopyHost")

        let hostAX = AXUIElementCreateApplication(host.processIdentifier)
        guard let window = axValue(hostAX, kAXFocusedWindowAttribute as String).map({ unsafeBitCast($0, to: AXUIElement.self) }),
              let frame = axFrame(window) else {
            print("FAIL 读不到宿主窗口"); watcher.terminate(); host.terminate(); return 1
        }
        print("宿主窗口=\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))×\(Int(frame.height))")

        // 3. 剪贴板哨兵文本
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(sentinel, forType: .string)

        // 4. 在宿主视图上拖选（松手触发 mouseUp 兜底检查；视图 AX 有选区范围但没有选中文字）
        let start = CGPoint(x: frame.minX + 60, y: frame.midY + 20)
        let end = CGPoint(x: frame.minX + 260, y: frame.midY + 20)
        drag(from: start, to: end)

        // 5. 等待兜底发生并还原（最多 4s）
        var restoredLogged = false
        for _ in 0..<16 {
            usleep(250_000)
            if logText().contains("clipboard fallback restored after non-text copy") { restoredLogged = true; break }
        }
        let log = logText()
        print("  app 日志片段：\(log.split(separator: "\n").filter { $0.contains("clipboard") }.suffix(3).joined(separator: " | "))")
        check(restoredLogged, "日志出现 clipboard fallback restored after non-text copy")
        check(!log.contains("changed by another app"), "没有误报 changed by another app")
        check((pasteboard.string(forType: .string) ?? "") == sentinel, "剪贴板已还原为原哨兵文本")
        let panels = appWindowFrames(pid: appPID)
        check(panels.isEmpty, "非文本复制后不弹「译」按钮/卡片（copied == nil）")

        watcher.terminate()
        host.terminate()
        print(failures == 0 ? "== 非文本复制还原全部通过 ==" : "== 非文本复制还原有 \(failures) 项失败 ==")
        return failures == 0 ? 0 : 1
    }
}

exit(NonTextE2E.run())
