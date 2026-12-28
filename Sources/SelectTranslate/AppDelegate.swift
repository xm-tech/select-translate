import AppKit
import Carbon.HIToolbox

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var onboarding: OnboardingWindow?
    private var llmSettingsWindow: LLMSettingsWindowController?
#if !NO_APPLE_TRANSLATION
    private var appleLanguageWindow: NSWindow?
#endif
    private var permissionTimer: Timer?
    private let selectionService = SelectionService.shared
    /// 最近一次激活的非自身 App：菜单/诊断读取选区时使用，避免先激活自身后读不到。
    private var lastExternalApp: NSRunningApplication?
    private let menu = NSMenu()
    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandlerRef: EventHandlerRef?

    // MARK: - 启动

    func applicationDidFinishLaunching(_ notification: Notification) {
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--snapshot"), index + 1 < arguments.count {
            let directory = arguments[index + 1]
            SelfTest.renderSnapshots(into: directory) {
                NSApplication.shared.terminate(nil)
            }
            return
        }

        // 只允许一个实例：两个实例会同时监听选区、互相抢按钮点击。
        if let other = NSRunningApplication
            .runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "com.maxion.selecttranslate")
            .first(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            other.activate(options: [.activateAllWindows])
            NSApp.terminate(nil)
            return
        }

        NSApp.setActivationPolicy(.accessory)
        setupStatusItem()

        // macOS 13–25 上 Apple 翻译不可用：若旧配置里选了 Apple，回退到自动，避免每次都失败。
        if !Settings.provider.isSupportedInThisBuild {
            Settings.provider = .auto
        }

        lastExternalApp = NSWorkspace.shared.frontmostApplication.flatMap {
            $0.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : $0
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(externalAppActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )

        // 签名自检：bundle 被替换/重签就进入受限模式，不读选区、不读屏幕。
        // 本地调试如需绕过，用 ALLOW_UNSIGNED=1 ./scripts/build.sh 做专用调试构建，不再开放公开 CLI 后门。
#if DEV_ALLOW_UNSIGNED
        let allowUnsigned = true
#else
        let allowUnsigned = false
#endif
        let integrity = SecurityCheck.integrity()
        if SecurityCheck.isBundled, integrity != .signedByExpectedCert, !allowUnsigned {
            OverlayController.shared.blockForIntegrity(reason: integrity.rawValue)
            presentSimpleAlert(
                title: "已进入受限模式",
                message: "这个 App 的签名与预期不一致（\(SecurityCheck.signingSummary())），为防止它被替换后借用辅助功能权限，已停止读取选区和截图。\n\n请从项目重新构建安装：make setup。"
            )
        } else {
            OverlayController.shared.start()
        }
        registerScreenshotHotKey()

        if CommandLine.arguments.contains("--llm-settings") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.openLLMSettings()
            }
        }

        if !selectionService.isTrusted {
            showOnboarding()
            startPermissionWatch()
            // 未授权时主动向系统登记一次，让「辅助功能」列表里立刻出现本 App，
            // 用户只需在弹出的系统对话框里点「打开系统设置」再打开开关即可。
            selectionService.promptForPermission()
        }
#if !NO_APPLE_TRANSLATION
        if CommandLine.arguments.contains("--applepack") {
            showAppleLanguagePack()
        }
#endif
        Log.info("launched trusted=\(selectionService.isTrusted) log=\(Log.path ?? "nil")")
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionTimer?.invalidate()
        OverlayController.shared.stop()
        Log.info("terminated")
    }

    // MARK: - 菜单栏

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        if let button = item.button {
            if let image = NSImage(systemSymbolName: "character.bubble", accessibilityDescription: "划词翻译") {
                image.isTemplate = true
                button.image = image
            } else {
                button.title = "译"
            }
            button.toolTip = "划词翻译：选中文字（中文或英文）后点击「译」按钮"
        }
        menu.delegate = self
        item.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu()
    }

    @objc private func externalAppActivated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        lastExternalApp = app
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        let translateItem = NSMenuItem(title: "翻译当前选中的内容",
                                       action: #selector(translateSelectionFromMenu),
                                       keyEquivalent: "")
        translateItem.target = self
        menu.addItem(translateItem)

        let shotItem = NSMenuItem(title: "截图翻译…",
                                  action: #selector(startScreenshotTranslation),
                                  keyEquivalent: "t")
        shotItem.keyEquivalentModifierMask = [.command, .option, .control]
        shotItem.target = self
        menu.addItem(shotItem)
        menu.addItem(.separator())

        let enableItem = NSMenuItem(title: "启用划词按钮",
                                    action: #selector(toggleEnabled),
                                    keyEquivalent: "")
        enableItem.target = self
        enableItem.state = Settings.enabled ? .on : .off
        menu.addItem(enableItem)

        let clipboardItem = NSMenuItem(title: "读不到文字时模拟 ⌘C（兜底）",
                                       action: #selector(toggleClipboardFallback),
                                       keyEquivalent: "")
        clipboardItem.target = self
        clipboardItem.state = Settings.clipboardFallback ? .on : .off
        menu.addItem(clipboardItem)

        let directionRoot = NSMenuItem(title: "翻译方向", action: nil, keyEquivalent: "")
        let directionMenu = NSMenu()
        for direction in TranslationDirection.allCases {
            let item = NSMenuItem(title: direction.displayName,
                                  action: #selector(selectDirection(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = direction.rawValue
            item.state = Settings.direction == direction ? .on : .off
            directionMenu.addItem(item)
        }
        directionRoot.submenu = directionMenu
        menu.addItem(directionRoot)

        let providerRoot = NSMenuItem(title: "翻译服务", action: nil, keyEquivalent: "")
        let providerMenu = NSMenu()
        // 逐项控制可用性：置灰必须关掉自动使能。
        providerMenu.autoenablesItems = false
        let routeItem = NSMenuItem(title: "当前生效：\(ProviderPlan.effectiveRoute(preferred: Settings.provider, networkAllowed: Settings.networkTranslation, llmReady: LLMTranslator.isReady()))",
                                   action: nil,
                                   keyEquivalent: "")
        routeItem.isEnabled = false
        providerMenu.addItem(routeItem)
        providerMenu.addItem(.separator())
        let offlineItem = NSMenuItem(title: "仅本地翻译（禁止联网）",
                                     action: #selector(toggleNetworkTranslation),
                                     keyEquivalent: "")
        offlineItem.target = self
        offlineItem.state = Settings.networkTranslation ? .off : .on
        offlineItem.isEnabled = true
        providerMenu.addItem(offlineItem)
        providerMenu.addItem(.separator())

        let llmSettings = NSMenuItem(title: "LLM 翻译设置…",
                                     action: #selector(openLLMSettings),
                                     keyEquivalent: "")
        llmSettings.target = self
        llmSettings.isEnabled = true
        providerMenu.addItem(llmSettings)
        providerMenu.addItem(.separator())
        for choice in ProviderChoice.allCases where choice.isSupportedInThisBuild {
            let item = NSMenuItem(title: choice.displayName,
                                  action: #selector(selectProvider(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = choice.rawValue
            item.state = Settings.provider == choice ? .on : .off
            let networkChoice = choice == .tencent || choice == .mymemory || choice == .google || choice == .llm
            let blockedByLocalOnly = !Settings.networkTranslation && networkChoice
            item.isEnabled = !blockedByLocalOnly
            if blockedByLocalOnly {
                item.title += "（仅本地已禁用）"
            }
            providerMenu.addItem(item)
        }
#if !NO_APPLE_TRANSLATION
        providerMenu.addItem(.separator())
        let applePackItem = NSMenuItem(title: "下载 Apple 本地语言包…",
                                       action: #selector(showAppleLanguagePack),
                                       keyEquivalent: "")
        applePackItem.target = self
        providerMenu.addItem(applePackItem)
#endif
        providerRoot.submenu = providerMenu
        menu.addItem(providerRoot)

        menu.addItem(.separator())

        let trusted = selectionService.isTrusted
        let permissionItem = NSMenuItem(title: trusted ? "辅助功能权限：已授权" : "开启辅助功能权限…",
                                        action: #selector(permissionAction),
                                        keyEquivalent: "")
        permissionItem.target = self
        menu.addItem(permissionItem)

        let diagnoseItem = NSMenuItem(title: "运行诊断…", action: #selector(runDiagnostics), keyEquivalent: "")
        diagnoseItem.target = self
        menu.addItem(diagnoseItem)

        let testItem = NSMenuItem(title: "测试翻译…", action: #selector(testTranslation), keyEquivalent: "")
        testItem.target = self
        menu.addItem(testItem)

        let logItem = NSMenuItem(title: "打开日志", action: #selector(openLog), keyEquivalent: "")
        logItem.target = self
        menu.addItem(logItem)

        let clearLogItem = NSMenuItem(title: "清除日志", action: #selector(clearLog), keyEquivalent: "")
        clearLogItem.target = self
        menu.addItem(clearLogItem)

        menu.addItem(.separator())

        let aboutItem = NSMenuItem(title: "关于划词翻译", action: #selector(showAbout), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)

        let quitItem = NSMenuItem(title: "退出划词翻译", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - 菜单动作

    @objc private func translateSelectionFromMenu() {
        // 不能先激活自身：选区读取依赖目标 App（最近一次的非自身前台 App）。
        let target = lastExternalApp ?? NSWorkspace.shared.frontmostApplication
        OverlayController.shared.translateCurrentSelectionForMenu(targetApp: target)
    }

    @objc private func toggleEnabled() {
        Settings.enabled.toggle()
        if !Settings.enabled { OverlayController.shared.dismissAll(remember: false) }
        Log.info("enabled=\(Settings.enabled)")
    }

    @objc private func toggleNetworkTranslation() {
        Settings.networkTranslation.toggle()
        // 打开「仅本地」时，如果当前指定的是联网服务，直接切回 Apple，避免「显示腾讯、实际用 Apple」。
        if !Settings.networkTranslation {
            switch Settings.provider {
            case .tencent, .mymemory, .google, .llm:
                Settings.provider = .apple
                Log.info("local only: provider switched to apple")
            default:
                break
            }
        }
        Log.info("networkTranslation=\(Settings.networkTranslation)")
    }

    @objc private func openLLMSettings() {
        Log.info("open llm settings")
        if llmSettingsWindow == nil {
            llmSettingsWindow = LLMSettingsWindowController()
        }
        llmSettingsWindow?.show()
        Log.info("llm settings visible=\(llmSettingsWindow?.isVisible ?? false) windows=\(NSApp.windows.count)")
    }

    @objc private func clearLog() {
        Log.clear()
        presentSimpleAlert(title: "日志已清除", message: "诊断日志已清空。")
    }

    @objc private func toggleClipboardFallback() {
        Settings.clipboardFallback.toggle()
        Log.info("clipboardFallback=\(Settings.clipboardFallback)")
    }

    @objc private func selectProvider(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let choice = ProviderChoice(rawValue: raw) else { return }
        Settings.provider = choice
        Log.info("provider=\(choice.rawValue)")
    }

    @objc private func selectDirection(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let direction = TranslationDirection(rawValue: raw) else { return }
        Settings.direction = direction
        Log.info("direction=\(direction.rawValue)")
    }

    @objc private func permissionAction() {
        if selectionService.isTrusted {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
            return
        }
        showOnboarding()
        startPermissionWatch()
        selectionService.promptForPermission()
    }

#if !NO_APPLE_TRANSLATION
    @objc private func showAppleLanguagePack() {
        guard #available(macOS 26.0, *) else {
            presentAlert(title: "系统版本过低", message: "Apple 本地翻译需要 macOS 26 及以上系统。")
            return
        }
        let window = appleLanguageWindow as? AppleLanguagePackWindow ?? AppleLanguagePackWindow()
        appleLanguageWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
#endif

    @objc private func openLog() {
        Log.configureDefault()
        guard let path = Log.path else { return }
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path,
                                           contents: "（暂无日志）\n".data(using: .utf8),
                                           attributes: [.posixPermissions: 0o600])
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    @objc private func showAbout() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
        presentAlert(title: "划词翻译",
                     message: """
                     版本 \(version)

                     在任意 App 中选中文字，点「译」即可翻译：
                     · 选中英文 → 中文
                     · 选中中文 → 英文
                     方向默认自动判断，可在菜单栏「翻译方向」里锁定。

                     截图翻译：按 ⌃⌥⌘T 框选图片上的文字 → OCR → 翻译（首次使用需授予「屏幕录制」权限）。

                     翻译服务（菜单栏「翻译服务」）：Apple 本地（离线）→ 腾讯 → MyMemory → Google，前一个失败自动降级。
                     日志：\(Log.path ?? "unknown")
                     """)
    }

    @objc private func testTranslation() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "测试翻译"
        alert.informativeText = "输入一段文字（英文→中文，或中文→英文），用当前翻译服务（\(Settings.provider.shortName)、方向：\(Settings.direction.shortName)）试一次。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = "The quick brown fox jumps over the lazy dog."
        alert.accessoryView = field
        alert.addButton(withTitle: "翻译")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let text = field.stringValue
        Task { [weak self] in
            do {
                let result = try await Translator.shared.translate(text, preferred: Settings.provider)
                DispatchQueue.main.async {
                    self?.presentAlert(title: "翻译完成（\(result.provider)）", message: result.translated)
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                DispatchQueue.main.async {
                    self?.presentAlert(title: "翻译失败", message: message)
                }
            }
        }
    }

    @objc private func runDiagnostics() {
        // 先记录目标 App 再激活自身，否则诊断只会看到自己。
        let targetPID: pid_t? = (lastExternalApp ?? NSWorkspace.shared.frontmostApplication)?.processIdentifier
        NSApp.activate(ignoringOtherApps: true)

        Task { [weak self] in
            let targetApp = targetPID.flatMap { NSRunningApplication(processIdentifier: $0) }
            var lines: [String] = []
            let trusted = AXIsProcessTrusted()
            lines.append("辅助功能权限：\(trusted ? "已授权" : "未授权（读不到选区）")")
            lines.append("屏幕录制权限：\(ScreenRecordingPermission.isGranted ? "已授权" : "未授权（截图翻译不可用）")")
            lines.append("日志文件：\(Log.path ?? "unknown")（\(Log.sizeBytes) 字节，权限 \(Log.permissionsOctal)）")
            lines.append("联网翻译：\(Settings.networkTranslation ? "允许（仅本地开关未开启）" : "已禁止（仅本地）")")
            lines.append("LLM：\(LLMStore.hostDescription) · \(LLMStore.model) · 开关\(LLMStore.enabled ? "开" : "关") · Key\(LLMStore.hasKey ? "已保存" : "未配置")")
            lines.append("生效路由：\(ProviderPlan.effectiveRoute(preferred: Settings.provider, networkAllowed: Settings.networkTranslation, llmReady: LLMTranslator.isReady()))")
            lines.append("签名状态：\(SecurityCheck.signingSummary())")
            lines.append("运行模式：\(OverlayController.shared.isBlockedForIntegrity ? "受限（签名不符）" : "正常")")

            if let app = targetApp {
                lines.append("前台 App：\(app.localizedName ?? "?") (\(app.bundleIdentifier ?? "?"))")
            }

            let selection = SelectionService.shared.currentSelection(useClipboardFallback: false, targetApp: targetApp)
            if let selection {
                lines.append("当前选区：\(selection.text.count) 字符（\(selection.appName)）")
                if let rect = selection.rect {
                    lines.append("选区位置：\(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))×\(Int(rect.height))")
                } else {
                    lines.append("选区位置：未取到（会退化为鼠标位置附近）")
                }
            } else {
                lines.append("当前选区：未检测到")
            }

#if NO_APPLE_TRANSLATION
            lines.append("Apple 本地翻译：当前构建未包含（编译时 SDK 低于 macOS 26）")
#else
            if #available(macOS 26.0, *) {
                lines.append("Apple 本地翻译 英→中：\(await AppleTranslator.statusDescription(for: .enToZh))")
                lines.append("Apple 本地翻译 中→英：\(await AppleTranslator.statusDescription(for: .zhToEn))")
            } else {
                lines.append("Apple 本地翻译：需要 macOS 26 及以上")
            }
#endif

            if !Settings.networkTranslation {
                lines.append("腾讯翻译：已禁用（仅本地模式）")
                lines.append("MyMemory：已禁用（仅本地模式）")
                lines.append("Google：已禁用（仅本地模式）")
                lines.append("LLM：已禁用（仅本地模式）")
            } else {
                for kind in [ProviderChoice.tencent, .mymemory, .google] {
                    do {
                        let result = try await Translator.shared.translate("Hello, world.", preferred: kind)
                        if result.provider == kind.displayName {
                            lines.append("\(kind.shortName)：可用（\(result.translated)）")
                        } else {
                            lines.append("\(kind.shortName)：被降级为 \(result.provider)（\(result.translated)）")
                        }
                    } catch {
                        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        lines.append("\(kind.shortName)：不可用（\(message)）")
                    }
                }
                if LLMStore.hasKey {
                    lines.append("LLM：\(LLMTranslator.isReady() ? "已启用" : "未启用或未配置完整")（\(LLMStore.hostDescription) · \(LLMStore.model)）")
                } else {
                    lines.append("LLM：未配置 Key")
                }
            }

            let text = lines.joined(separator: "\n")
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = "诊断结果"
                alert.informativeText = text
                alert.addButton(withTitle: "好")
                alert.addButton(withTitle: "复制")
                let response = alert.runModal()
                if response == .alertSecondButtonReturn {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(text, forType: .string)
                }
            }
        }
    }

    // MARK: - 授权引导

    // MARK: - 截图翻译

    /// 全局快捷键 ⌃⌥⌘T：任意 App 前台都能唤起框选。
    private func registerScreenshotHotKey() {
        var hotKeyID = EventHotKeyID(signature: OSType(0x53545253), id: 1) // 'STRS'
        let modifiers = UInt32(cmdKey | optionKey | controlKey)
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_T), modifiers, hotKeyID,
                                         GetApplicationEventTarget(), 0, &hotKeyRef)
        if status != noErr {
            Log.info("hotkey register failed status=\(status)")
        } else {
            Log.info("hotkey registered ⌃⌥⌘T")
        }

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        let userData = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, _, data -> OSStatus in
            guard let data else { return noErr }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(data).takeUnretainedValue()
            DispatchQueue.main.async { delegate.startScreenshotTranslation() }
            return noErr
        }, 1, &eventType, userData, &hotKeyHandlerRef)
    }

    @objc func startScreenshotTranslation() {
        guard !RegionCaptureController.shared.isActive else { return }
        guard !OverlayController.shared.isBlockedForIntegrity else {
            presentSimpleAlert(title: "受限模式",
                               message: "签名校验未通过，截图翻译已停用。请重新构建安装后再试。")
            return
        }
        guard ScreenRecordingPermission.isGranted else {
            _ = ScreenRecordingPermission.request()
            presentScreenRecordingGuide()
            return
        }
        RegionCaptureController.shared.begin { [weak self] rect in
            guard let rect, let self else { return }
            self.captureAndTranslate(rect: rect)
        }
    }

    private func captureAndTranslate(rect: CGRect) {
        let cgRect = ScreenCapture.cgRect(fromAppKit: rect)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let image = try ScreenCapture.capture(cgRect)
                DispatchQueue.main.async {
                    OverlayController.shared.translateScreenshot(image: image, rect: rect)
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                DispatchQueue.main.async {
                    self?.presentSimpleAlert(title: "截图翻译失败", message: message)
                }
            }
        }
    }

    private func presentScreenRecordingGuide() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "需要「屏幕录制」权限"
        alert.informativeText = """
        截图翻译要读取屏幕内容，需要你在系统设置里允许一次：

        1. 系统设置 → 隐私与安全性 → 屏幕录制与系统录音
        2. 勾选「划词翻译」
        3. 重启 App（macOS 要求）后，按 ⌃⌥⌘T 或菜单栏「截图翻译…」即可
        """
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "重启 App")
        alert.addButton(withTitle: "稍后")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            ScreenRecordingPermission.openSettings()
        case .alertSecondButtonReturn:
            relaunchApp()
        default:
            break
        }
    }

    private func presentSimpleAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    private func relaunchApp() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-n", Bundle.main.bundleURL.path]
        try? task.run()
        NSApp.terminate(nil)
    }

    private func showOnboarding() {
        let window = onboarding ?? OnboardingWindow()
        onboarding = window
        window.refresh()
        window.onOpenSettings = { Log.info("open accessibility settings") }
        window.level = .floating
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func startPermissionWatch() {
        permissionTimer?.invalidate()
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.onboarding?.refresh()
            let trusted = AXIsProcessTrusted()
            if trusted {
                self.permissionTimer?.invalidate()
                self.permissionTimer = nil
                self.onboarding?.orderOut(nil)
                Log.info("accessibility granted")
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        permissionTimer = timer
    }

    // MARK: - 工具

    private func presentAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}
