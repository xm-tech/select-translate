import AppKit
import ApplicationServices
import Carbon.HIToolbox

struct SelectionInfo {
    let text: String
    /// AppKit 全局坐标（原点在主屏左下角）。
    let rect: CGRect?
    let pid: pid_t
    let appName: String
    let bundleID: String?
    let usedClipboard: Bool
}

/// 剪贴板兜底的纯函数决策，便于离线自测直接覆盖。
enum ClipboardFallbackPolicy {
    /// 备份超出预算时放弃兜底（不发送 ⌘C、不触碰剪贴板）。
    static func canAttemptBackup(savedBytes: Int, limit: Int = SecurityPolicy.maxPasteboardBytes) -> Bool {
        savedBytes <= limit
    }

    /// 本次 ⌘C 是否改动了剪贴板：改动即需要还原，哪怕复制到的是非文本（string 为 nil）。
    static func shouldRestore(changeCountBefore: Int, changeCountAfter: Int) -> Bool {
        changeCountAfter != changeCountBefore
    }

    /// 文本场景下粘贴板是否仍是本次写入的内容（非文本场景由 shouldRestore 单独判断）。
    static func isStillOurText(currentString: String?, copied: String?) -> Bool {
        guard let copied else { return false }
        return currentString == copied
    }

    /// 兜底是否允许：开关、受保护 App、安全输入字段、选区范围、0.7s 节流均需满足。
    static func allowsFallback(useClipboardFallback: Bool,
                               settingsClipboardFallback: Bool,
                               isProtectedApp: Bool,
                               isSecureField: Bool,
                               hasSelectionRange: Bool,
                               secondsSinceLastAttempt: TimeInterval,
                               throttle: TimeInterval = 0.7) -> Bool {
        useClipboardFallback
            && settingsClipboardFallback
            && !isProtectedApp
            && !isSecureField
            && hasSelectionRange
            && secondsSinceLastAttempt > throttle
    }
}

/// 通过 macOS 辅助功能（AX）API 读取“全系统当前选区”。
final class SelectionService {
    /// 全局共享实例：菜单、轮询、诊断共用同一份节流/缓存状态。
    static let shared = SelectionService()

    private var cachedApp: (pid: pid_t, element: AXUIElement)?
    private var lastClipboardAttempt = Date.distantPast
    private var lastSecureFieldLogAt = Date.distantPast
    /// 轮询在后台队列、菜单/诊断在主线程：用锁串行化共享状态（AX 缓存/剪贴板节流）。
    private let stateLock = NSLock()

    /// 绝不在这些 App 里尝试“模拟复制”，避免把密码写进剪贴板。
    private static let protectedBundleIDs: Set<String> = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.apple.keychainaccess",
        "com.bitwarden.desktop",
        "com.dashlane.dashlanephonefinal",
        "com.lastpass.LastPass",
        "me.proton.pass.electron",
        "com.apple.Passwords",
        "org.keepassxc.keepassxc",
        "com.enpassapp.Enpass",
        "com.nordpass.macos"
    ]

    private enum ProbeResult {
        case found(SelectionInfo)
        case secureField
        case unavailable
    }

    var isTrusted: Bool { AXIsProcessTrusted() }

    func promptForPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    // MARK: - 读取选区

    func currentSelection(useClipboardFallback: Bool,
                          targetApp: NSRunningApplication? = nil) -> SelectionInfo? {
        stateLock.lock()
        defer { stateLock.unlock() }
        if case .found(let info) = probeSelection(useClipboardFallback: useClipboardFallback, targetApp: targetApp) {
            return info
        }
        return nil
    }

    /// 内部探测：明确区分「安全输入字段」与「没选到文字」，前者绝不进入 ⌘C 兜底。
    private func probeSelection(useClipboardFallback: Bool,
                                targetApp: NSRunningApplication? = nil) -> ProbeResult {
        guard let app = targetApp ?? NSWorkspace.shared.frontmostApplication else { return .unavailable }
        let myPID = ProcessInfo.processInfo.processIdentifier
        guard app.processIdentifier != myPID else { return .unavailable }

        let bundleID = app.bundleIdentifier
        if let bundleID, Self.protectedBundleIDs.contains(bundleID) {
            Log.info("skip protected app \(bundleID)")
            return .unavailable
        }

        guard let focused = focusedElement(for: app) else { return .unavailable }

        var element = focused
        var text: String?
        var rangeValue: CFTypeRef?
        var usedClipboard = false
        var sawSecureField = false

        // 焦点元素可能不是真正承载文字的那个，向上找最多 4 层。
        for _ in 0..<4 {
            if isSecureField(element) {
                sawSecureField = true
                break
            }

            let candidate = copyValue(element, kAXSelectedTextAttribute as CFString) as? String
            let range = copyValue(element, kAXSelectedTextRangeAttribute as CFString)

            if let candidate, !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                text = candidate
                rangeValue = range
                break
            }
            if let range, let parsed = cfRange(range), parsed.length > 0 {
                // 有选区但没有文字：交给 ⌘C 兜底。
                rangeValue = range
                break
            }
            guard let parent = copyValue(element, kAXParentAttribute as CFString) else { break }
            guard CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            element = unsafeBitCast(parent, to: AXUIElement.self)
        }

        // 安全输入字段（密码框）一律不读、不兜底。
        if sawSecureField {
            // 轮询会反复命中安全字段：节流记录（2s 一次），只记元数据，不读取内容。
            if Date().timeIntervalSince(lastSecureFieldLogAt) > 2 {
                lastSecureFieldLogAt = Date()
                Log.info("skip secure field app=\(bundleID ?? "?")（内容不读取）")
            }
            return .secureField
        }

        let hasRange = rangeValue.flatMap { cfRange($0) }.map { $0.length > 0 } ?? false
        let allowFallback = ClipboardFallbackPolicy.allowsFallback(
            useClipboardFallback: useClipboardFallback,
            settingsClipboardFallback: Settings.clipboardFallback,
            isProtectedApp: bundleID.map { Self.protectedBundleIDs.contains($0) } ?? false,
            isSecureField: false,
            hasSelectionRange: hasRange,
            secondsSinceLastAttempt: Date().timeIntervalSince(lastClipboardAttempt)
        )
        if text == nil, allowFallback {
            lastClipboardAttempt = Date()
            // 只有真的从剪贴板兜底拿到文字时才算「剪贴板选区」；
            // AX 直接拿到文字时 usedClipboard 必须保持 false。
            if let copied = copySelectionViaPasteboard() {
                text = copied
                usedClipboard = true
            }
        }

        guard var selected = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !selected.isEmpty else { return .unavailable }

        if selected.count > Settings.maxCharacters {
            selected = String(selected.prefix(Settings.maxCharacters))
        }

        let rect = selectionBounds(element: element, rangeValue: rangeValue)
        let info = SelectionInfo(
            text: selected,
            rect: rect,
            pid: app.processIdentifier,
            appName: app.localizedName ?? "未知应用",
            bundleID: bundleID,
            usedClipboard: usedClipboard
        )
        return .found(info)
    }

    /// 鼠标松开后调用：原生 App 直接读 AX；AX 读不到选区时（浏览器、Electron、终端等）
    /// 退化为模拟一次 ⌘C 探测——没选中内容时 ⌘C 不会改变剪贴板，所以不会误弹。
    /// 此时拿不到选区坐标，rect 交给上层用鼠标位置兜底。
    func currentSelectionAfterMouseUp(useClipboardFallback: Bool,
                                      targetApp: NSRunningApplication? = nil) -> SelectionInfo? {
        stateLock.lock()
        defer { stateLock.unlock() }
        switch probeSelection(useClipboardFallback: false, targetApp: targetApp) {
        case .found(let info):
            return info
        case .secureField:
            // 密码框等安全字段：绝不模拟 ⌘C。
            return nil
        case .unavailable:
            break
        }

        guard let app = targetApp ?? NSWorkspace.shared.frontmostApplication else { return nil }
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let bundleID = app.bundleIdentifier
        let isProtected = bundleID.map { Self.protectedBundleIDs.contains($0) } ?? false
        let allow = ClipboardFallbackPolicy.allowsFallback(
            useClipboardFallback: useClipboardFallback,
            settingsClipboardFallback: Settings.clipboardFallback,
            isProtectedApp: isProtected,
            isSecureField: false,
            hasSelectionRange: true,
            secondsSinceLastAttempt: Date().timeIntervalSince(lastClipboardAttempt)
        )
        guard allow else { return nil }
        lastClipboardAttempt = Date()

        guard let copied = copySelectionViaPasteboard() else { return nil }
        var text = copied
        if text.count > Settings.maxCharacters {
            text = String(text.prefix(Settings.maxCharacters))
        }
        return SelectionInfo(
            text: text,
            rect: nil,
            pid: app.processIdentifier,
            appName: app.localizedName ?? "未知应用",
            bundleID: bundleID,
            usedClipboard: true
        )
    }

    private func focusedElement(for app: NSRunningApplication) -> AXUIElement? {        let appElement = axApplication(pid: app.processIdentifier)

        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
           let value = ref,
           CFGetTypeID(value) == AXUIElementGetTypeID() {
            return unsafeBitCast(value, to: AXUIElement.self)
        }

        let systemWide = AXUIElementCreateSystemWide()
        var systemRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &systemRef) == .success,
           let value = systemRef,
           CFGetTypeID(value) == AXUIElementGetTypeID() {
            return unsafeBitCast(value, to: AXUIElement.self)
        }
        return nil
    }

    private func axApplication(pid: pid_t) -> AXUIElement {
        if let cached = cachedApp, cached.pid == pid { return cached.element }
        let element = AXUIElementCreateApplication(pid)
        // 单个 AX IPC 最多等 0.2s，避免前台 App 无响应时把本 App 卡住。
        AXUIElementSetMessagingTimeout(element, 0.2)
        // Chromium / Electron 默认不构建完整 AX 树；这个私有属性可以强制打开。
        _ = AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        cachedApp = (pid, element)
        return element
    }

    private func copyValue(_ element: AXUIElement, _ attribute: CFString) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        return value
    }

    private func isSecureField(_ element: AXUIElement) -> Bool {
        if let subrole = copyValue(element, kAXSubroleAttribute as CFString) as? String,
           subrole == "AXSecureTextField" {
            return true
        }
        if let role = copyValue(element, kAXRoleAttribute as CFString) as? String,
           role == "AXSecureTextField" {
            return true
        }
        return false
    }

    private func cfRange(_ value: CFTypeRef) -> CFRange? {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(unsafeBitCast(value, to: AXValue.self), .cfRange, &range) else { return nil }
        return range
    }

    private func selectionBounds(element: AXUIElement, rangeValue: CFTypeRef?) -> CGRect? {
        if let rangeValue {
            var output: CFTypeRef?
            let error = AXUIElementCopyParameterizedAttributeValue(
                element,
                kAXBoundsForRangeParameterizedAttribute as CFString,
                rangeValue,
                &output
            )
            if error == .success,
               let output,
               CFGetTypeID(output) == AXValueGetTypeID() {
                var axRect = CGRect.zero
                if AXValueGetValue(unsafeBitCast(output, to: AXValue.self), .cgRect, &axRect),
                   axRect.width > 0 || axRect.height > 0 {
                    return Self.axRectToAppKit(axRect)
                }
            }
        }

        // 退路：元素自身的 frame。只对“输入框类”元素可信——网页（AXWebArea）、
        // 文档视图的 frame 往往覆盖整个窗口，会把按钮丢到离选区很远的地方。
        let role = copyValue(element, kAXRoleAttribute as CFString) as? String ?? ""
        let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
        guard textRoles.contains(role) else { return nil }
        guard let positionValue = copyValue(element, kAXPositionAttribute as CFString),
              let sizeValue = copyValue(element, kAXSizeAttribute as CFString) else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(positionValue, to: AXValue.self), .cgPoint, &point),
              AXValueGetValue(unsafeBitCast(sizeValue, to: AXValue.self), .cgSize, &size),
              size.width > 1, size.height > 1 else { return nil }
        return Self.axRectToAppKit(CGRect(origin: point, size: size))
    }

    static func axRectToAppKit(_ rect: CGRect) -> CGRect {
        guard let main = NSScreen.screens.first else { return rect }
        let height = main.frame.height
        return CGRect(
            x: rect.origin.x,
            y: height - rect.origin.y - rect.size.height,
            width: rect.size.width,
            height: rect.size.height
        )
    }

    // MARK: - ⌘C 兜底

    /// 暂存剪贴板 → 模拟 ⌘C → 读取文字 → 还原剪贴板。
    private func copySelectionViaPasteboard() -> String? {
        // 密码框等「安全输入」场景下不模拟 ⌘C、不碰剪贴板。
        if IsSecureEventInputEnabled() {
            Log.info("clipboard fallback skipped: secure input active")
            return nil
        }

        let pasteboard = NSPasteboard.general
        let changeCountBefore = pasteboard.changeCount

        // 先完整备份，超出预算则直接放弃本次兜底：
        // 不能在无法还原的情况下发送 ⌘C / clearContents，否则会丢失用户剪贴板。
        var savedBytes = 0
        var saved: [[NSPasteboard.PasteboardType: Data]] = []
        var backupOversized = false
        outer: for item in pasteboard.pasteboardItems ?? [] {
            var entry: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                guard let value = item.data(forType: type) else { continue }
                savedBytes += value.count
                if !ClipboardFallbackPolicy.canAttemptBackup(savedBytes: savedBytes) {
                    backupOversized = true
                    break outer
                }
                entry[type] = value
            }
            saved.append(entry)
        }
        guard !backupOversized else {
            Log.info("pasteboard too large to back up, skip clipboard fallback")
            return nil
        }

        sendCopyKeystroke()

        var copied: String?
        for _ in 0..<25 {
            usleep(20_000)
            if pasteboard.changeCount != changeCountBefore {
                if Self.isSensitivePasteboard(pasteboard) {
                    Log.info("clipboard fallback skipped: concealed pasteboard")
                } else {
                    copied = pasteboard.string(forType: .string)
                }
                break
            }
        }

        let afterCopy = pasteboard.changeCount
        if ClipboardFallbackPolicy.shouldRestore(changeCountBefore: changeCountBefore, changeCountAfter: afterCopy) {
            // 文本场景：若别的 App 在我们之后又改写了剪贴板则不覆盖；
            // 非文本场景（copied == nil，如 Finder 文件 / 图片）也必须还原原剪贴板。
            let currentString = pasteboard.string(forType: .string)
            let ourTextStillThere = ClipboardFallbackPolicy.isStillOurText(currentString: currentString, copied: copied)
            if ourTextStillThere || copied == nil {
                pasteboard.clearContents()
                if !saved.isEmpty {
                    let items = saved.map { entry -> NSPasteboardItem in
                        let item = NSPasteboardItem()
                        for (type, data) in entry { item.setData(data, forType: type) }
                        return item
                    }
                    pasteboard.writeObjects(items)
                }
                if copied == nil {
                    Log.info("clipboard fallback restored after non-text copy")
                }
            } else {
                Log.info("pasteboard changed by another app, skip restore")
            }
        }

        let result = copied?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let result, !result.isEmpty {
            Log.info("clipboard fallback copied chars=\(result.count)")
            return result
        }
        return nil
    }

    /// 密码管理器/系统隐私标记：出现这些类型时不读取内容。
    private static func isSensitivePasteboard(_ pasteboard: NSPasteboard) -> Bool {
        let types = Set(pasteboard.types ?? [])
        let sensitive: Set<NSPasteboard.PasteboardType> = [
            NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
            NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
            NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"),
            NSPasteboard.PasteboardType("com.agilebits.onepassword")
        ]
        return !types.isDisjoint(with: sensitive)
    }

    private func sendCopyKeystroke() {
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return }
        let keyC: CGKeyCode = 0x08
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyC, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyC, keyDown: false) else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        usleep(12_000)
        up.post(tap: .cghidEventTap)
    }
}
