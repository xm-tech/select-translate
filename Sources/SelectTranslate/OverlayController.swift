import AppKit

/// 无边框浮层窗口：不抢焦点、可跨 Space / 全屏 App 显示。
final class FloatingPanel: NSPanel {
    private let wantsKey: Bool

    init(wantsKey: Bool) {
        self.wantsKey = wantsKey
        super.init(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered,
                   defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        appearance = NSAppearance(named: .darkAqua)
        ignoresMouseEvents = false
    }

    override var canBecomeKey: Bool { wantsKey }
    override var canBecomeMain: Bool { false }
}

/// 划词交互的中枢：轮询选区 → 浮出按钮 → 点击翻译 → 展示结果卡片 → 点击别处关闭。
final class OverlayController {
    static let shared = OverlayController()

    private let shadowMargin: CGFloat = 12
    private let buttonMargin: CGFloat = 7
    private let buttonSize = NSSize(width: 44, height: 28)

    private let selectionService = SelectionService.shared
    private let buttonPanel = FloatingPanel(wantsKey: false)
    private let resultPanel = FloatingPanel(wantsKey: false)
    private let resultContainer = NSView()
    private let buttonHost = NSView()
    private let translateButton: PillView
    private let resultCard = ResultCardView()

    private var lastSelection: SelectionInfo?
    private var activeSelection: SelectionInfo?
    private enum ActiveRequest {
        case selection(SelectionInfo)
        case screenshot(image: CGImage, rect: CGRect, ocrText: String?)
    }
    private var activeRequest: ActiveRequest?
    private var dismissedSignature: String?
    private var dismissedAt: Date?
    private var pollTimer: Timer?
    /// 签名校验失败时的受限模式：没有读过选区、也不监听鼠标。
    private(set) var isBlockedForIntegrity = false
    private var lastMouseDownPoint: CGPoint?
    private var lastMouseDownClickCount = 0
    private var selectionCheckWork: DispatchWorkItem?
    private var translateTask: Task<Void, Never>?
    private var translationID = UUID()
    private var monitors: [Any] = []
    private var started = false
    private var translating = false
    private let selectionQueue = DispatchQueue(label: "com.maxion.selecttranslate.selection", qos: .userInitiated)
    private var pollInFlight = false

    private init() {
        translateButton = PillView(title: "译",
                                   fontSize: 14,
                                   background: NSColor(calibratedWhite: 0.10, alpha: 0.98),
                                   hoverBackground: NSColor(calibratedWhite: 0.22, alpha: 0.98))
        translateButton.borderColor = NSColor(calibratedWhite: 1, alpha: 0.28)
        translateButton.wantsLayer = true
        translateButton.layer?.shadowColor = NSColor.black.cgColor
        translateButton.layer?.shadowOpacity = 0.35
        translateButton.layer?.shadowRadius = 5
        translateButton.layer?.shadowOffset = CGSize(width: 0, height: -1)

        buttonPanel.contentView = buttonHost
        buttonHost.addSubview(translateButton)
        buttonPanel.hasShadow = false

        resultPanel.contentView = resultContainer
        resultContainer.addSubview(resultCard)

        translateButton.onClick = { [weak self] in self?.translateTapped() }
        resultCard.onClose = { [weak self] in self?.closeResult(remember: true) }
        resultCard.onRetry = { [weak self] in self?.retryTapped() }
    }

    // MARK: - 生命周期

    func start() {
        guard !started else { return }
        guard !isBlockedForIntegrity else { return }
        started = true
        installMonitors()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(applicationActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )

        let timer = Timer(timeInterval: 0.7, target: self, selector: #selector(pollTimerFired), userInfo: nil, repeats: true)
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        Log.info("overlay started")
    }

    /// 签名自检失败：停掉所有读选区/读屏幕的行为，只保留菜单。
    func blockForIntegrity(reason: String) {
        guard !isBlockedForIntegrity else { return }
        isBlockedForIntegrity = true
        pollTimer?.invalidate()
        pollTimer = nil
        hideButton(remember: false)
        closeResult(remember: false)
        Log.error("integrity check failed, interaction disabled: \(reason)")
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
        started = false
    }

    func dismissAll(remember: Bool) {
        selectionCheckWork?.cancel()
        selectionCheckWork = nil
        if resultPanel.isVisible { closeResult(remember: remember) }
        if buttonPanel.isVisible { hideButton(remember: remember) }
    }

    // MARK: - 事件监听

    private func installMonitors() {
        let globalClick = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            DispatchQueue.main.async {
                self?.lastMouseDownPoint = NSEvent.mouseLocation
                self?.lastMouseDownClickCount = event.clickCount
                self?.outsideMouseDown()
            }
        }
        let globalMouseUp = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
            DispatchQueue.main.async {
                guard let self else { return }
                // 只有“拖选 / 双击 / 三击”才值得用 ⌘C 探测选区：
                // 普通单击只是移动光标，某些编辑器（VS Code 的 emptySelectionClipboard）
                // 在空选区下 ⌘C 会复制整行，会误弹按钮。
                let dragged = self.lastMouseDownPoint.map { start in
                    hypot(NSEvent.mouseLocation.x - start.x, NSEvent.mouseLocation.y - start.y)
                } ?? 0
                let allowFallback = dragged > 4 || self.lastMouseDownClickCount >= 2 || event.clickCount >= 2
                if allowFallback {
                    // 用户重新拖选/双击：清掉上次关闭时的抑制，允许同一段文本重新弹按钮。
                    self.dismissedSignature = nil
                    self.dismissedAt = nil
                }
                self.scheduleSelectionCheck(after: 0.12, allowClipboardFallback: allowFallback)
            }
        }
        let globalKey = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard event.keyCode == 53 else { return }
            DispatchQueue.main.async { self?.dismissAll(remember: true) }
        }
        let localKey = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard event.keyCode == 53 else { return event }
            // 框选遮罩激活时，Esc 应先取消框选，而不是被卡片/按钮的 dismissAll 吞掉。
            if RegionCaptureController.shared.isActive {
                RegionCaptureController.shared.cancel()
                return nil
            }
            self?.dismissAll(remember: true)
            return nil
        }
        for monitor in [globalClick, globalMouseUp, globalKey, localKey].compactMap({ $0 }) {
            monitors.append(monitor)
        }
    }

    @objc private func applicationActivated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        dismissAll(remember: true)
    }

    @objc private func screenParametersChanged() {
        guard resultPanel.isVisible || buttonPanel.isVisible else { return }
        positionResultPanel()
    }

    private func outsideMouseDown() {
        if resultPanel.isVisible {
            closeResult(remember: true)
        } else if buttonPanel.isVisible {
            hideButton(remember: true)
        }
    }

    private func scheduleSelectionCheck(after delay: TimeInterval, allowClipboardFallback: Bool) {
        selectionCheckWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.poll(allowClipboardFallback: allowClipboardFallback)
        }
        selectionCheckWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - 轮询 & 按钮

    @objc private func pollTimerFired() {
        poll(allowClipboardFallback: false)
    }

    private func poll(allowClipboardFallback: Bool) {
        guard !isBlockedForIntegrity else { return }
        guard Settings.enabled else {
            dismissAll(remember: false)
            return
        }
        guard selectionService.isTrusted else {
            dismissAll(remember: false)
            return
        }
        guard !resultPanel.isVisible, !translating else { return }
        guard !pollInFlight else { return }
        pollInFlight = true

        // AX IPC / ⌘C 兜底可能阻塞几十到几百毫秒，放到后台队列，避免冻结菜单栏与浮层。
        let service = selectionService
        selectionQueue.async { [weak self] in
            let selection = service.currentSelectionAfterMouseUp(useClipboardFallback: allowClipboardFallback)
            DispatchQueue.main.async {
                guard let self else { return }
                self.pollInFlight = false
                guard !self.isBlockedForIntegrity, Settings.enabled,
                      !self.resultPanel.isVisible, !self.translating else { return }
                self.applyPollResult(selection)
            }
        }
    }

    private func applyPollResult(_ selection: SelectionInfo?) {
        guard let selection else {
            // ⌘C 兜底拿到的选区无法持续探测（AX 里没有选区信息），按钮已经弹出来了就留着，
            // 等用户点别处 / 按 Esc 再收起，否则按钮会在两次轮询之间闪一下就消失。
            if buttonPanel.isVisible, let last = lastSelection, last.usedClipboard {
                return
            }
            // 注意：这里**不**清 dismissedSignature —— AX 偶尔会有一两次探测不到选区，
            // 一清就等于把「刚被用户关掉」这件事忘了，下一轮轮询又会把按钮弹回来。
            hideButton(remember: false)
            lastSelection = nil
            return
        }

        let signature = Self.signature(for: selection)
        if signature == dismissedSignature, let at = dismissedAt, Date().timeIntervalSince(at) < 30 {
            return
        }
        if buttonPanel.isVisible,
           let current = lastSelection,
           Self.signature(for: current) == signature {
            return
        }
        lastSelection = selection
        showButton(for: selection)
    }

    private func showButton(for selection: SelectionInfo) {
        lastSelection = selection
        Log.info("show button rect=\(selection.rect.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))×\(Int($0.height))" } ?? "nil") clipboard=\(selection.usedClipboard)")
        let panelSize = NSSize(width: buttonSize.width + buttonMargin * 2,
                               height: buttonSize.height + buttonMargin * 2)
        let origin = buttonOrigin(for: selection, panelSize: panelSize)
        buttonPanel.setFrame(NSRect(origin: origin, size: panelSize), display: true)
        buttonHost.frame = NSRect(origin: .zero, size: panelSize)
        translateButton.frame = NSRect(x: buttonMargin,
                                       y: buttonMargin,
                                       width: buttonSize.width,
                                       height: buttonSize.height)
        buttonPanel.orderFrontRegardless()
    }

    private func hideButton(remember: Bool) {
        if remember, let selection = lastSelection {
            dismissedSignature = Self.signature(for: selection)
            dismissedAt = Date()
        }
        buttonPanel.orderOut(nil)
    }

    private func translateTapped() {
        guard let selection = lastSelection else { return }
        guard !translating else { return }
        // 结果卡片开着期间（以及关闭之后）都不应该再为同一段选区弹按钮，
        // 否则轮询会把「译」重新放出来，看着像关不掉。
        dismissedSignature = Self.signature(for: selection)
        dismissedAt = Date()
        buttonPanel.orderOut(nil)
        activeSelection = selection
        activeRequest = .selection(selection)
        startTranslation(for: selection)
    }

    private func retryTapped() {
        guard !translating else { return }
        guard !isBlockedForIntegrity else { return }
        switch activeRequest {
        case .selection(let selection):
            startTranslation(for: selection)
        case .screenshot(let image, let rect, let ocrText):
            if let ocrText, !ocrText.isEmpty {
                // OCR 已成功，只重跑翻译（不重复识别）
                let id = UUID()
                translationID = id
                resultCard.configureScreenshotLoading(appName: "截图")
                positionResultPanel()
                resultPanel.orderFrontRegardless()
                startScreenshotTranslation(text: ocrText, id: id)
            } else {
                // OCR 阶段失败：重跑 OCR
                startScreenshotOCR(image: image, rect: rect)
            }
        case .none:
            // 兼容无上下文的旧路径（理论上不会走到）
            if let selection = activeSelection, !selection.text.isEmpty {
                startTranslation(for: selection)
            }
        }
    }

    // MARK: - 截图翻译

    /// 截图翻译：识别图片里的文字再翻译，结果卡片锚定在框选区域下方。
    func translateScreenshot(image: CGImage, rect: CGRect) {
        guard !isBlockedForIntegrity else { return }
        guard !translating else { return }

        // 用一条「虚拟选区」复用现有的定位逻辑（卡片显示在框选区域下方）
        let anchor = SelectionInfo(text: "",
                                   rect: rect,
                                   pid: 0,
                                   appName: "截图",
                                   bundleID: nil,
                                   usedClipboard: false)
        activeSelection = anchor
        activeRequest = .screenshot(image: image, rect: rect, ocrText: nil)
        lastSelection = nil
        startScreenshotOCR(image: image, rect: rect)
    }

    private func startScreenshotOCR(image: CGImage, rect: CGRect) {
        guard !isBlockedForIntegrity else { return }
        guard !translating else { return }
        translating = true
        translateTask?.cancel()
        let id = UUID()
        translationID = id
        hideButton(remember: false)

        resultCard.configureScreenshotLoading(appName: "截图")
        positionResultPanel()
        resultPanel.orderFrontRegardless()
        Log.info("screenshot translate start rect=\(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))×\(Int(rect.height))")

        translateTask = Task { [weak self] in
            do {
                let recognized = try TextRecognizer.recognize(image)
                let text = SecurityPolicy.clamp(recognized, to: SecurityPolicy.maxOCRCharacters)
                guard !text.isEmpty else { throw TextRecognizer.RecognizeError.noText }
                DispatchQueue.main.async {
                    guard let self, self.translationID == id else { return }
                    self.activeRequest = .screenshot(image: image, rect: rect, ocrText: text)
                    self.translating = false
                    self.startScreenshotTranslation(text: text, id: id)
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                DispatchQueue.main.async {
                    guard let self, self.translationID == id else { return }
                    self.translating = false
                    self.resultCard.configureScreenshotFailure(message: message, appName: "截图")
                    self.positionResultPanel()
                    Log.info("screenshot translate error=\(message)")
                }
            }
        }
    }

    private func startScreenshotTranslation(text: String, id: UUID) {
        translating = true
        translateTask?.cancel()
        let preferred = Settings.provider
        let requested = Settings.direction == .auto ? nil : Settings.direction
        translateTask = Task { [weak self] in
            do {
                let result = try await Translator.shared.translate(text,
                                                                   preferred: preferred,
                                                                   direction: requested ?? .auto)
                DispatchQueue.main.async {
                    guard let self, self.translationID == id else { return }
                    self.translating = false
                    self.resultCard.configureScreenshotSuccess(result: result,
                                                               appName: "截图",
                                                               sourceText: text)
                    self.positionResultPanel()
                    Log.info("screenshot translate shown provider=\(result.provider) chars=\(result.translated.count) source=\(text.count)")
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                DispatchQueue.main.async {
                    guard let self, self.translationID == id else { return }
                    self.translating = false
                    self.resultCard.configureScreenshotFailure(message: message, appName: "截图")
                    self.positionResultPanel()
                    Log.info("screenshot translate error=\(message)")
                }
            }
        }
    }

    // MARK: - 翻译 & 结果卡片

    private func startTranslation(for selection: SelectionInfo) {
        guard !isBlockedForIntegrity else { return }
        translating = true
        translateTask?.cancel()
        let id = UUID()
        translationID = id
        activeRequest = .selection(selection)
        let requested = Settings.direction
        let effective: TranslationDirection = requested == .auto
            ? TranslationDirection.detect(selection.text)
            : requested
        resultCard.configureLoading(appName: selection.appName, direction: effective)
        positionResultPanel()
        resultPanel.orderFrontRegardless()
        Log.info("translate start chars=\(selection.text.count) direction=\(effective.rawValue) app=\(selection.bundleID ?? selection.appName)")

        let preferred = Settings.provider
        translateTask = Task { [weak self] in
            do {
                let result = try await Translator.shared.translate(selection.text,
                                                                   preferred: preferred,
                                                                   direction: requested)
                DispatchQueue.main.async {
                    guard let self, self.translationID == id else { return }
                    self.translating = false
                    self.resultCard.configureSuccess(result: result, appName: selection.appName)
                    self.positionResultPanel()
                    Log.info("translate shown provider=\(result.provider) chars=\(result.translated.count)")
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                DispatchQueue.main.async {
                    guard let self, self.translationID == id else { return }
                    self.translating = false
                    self.resultCard.configureFailure(message: message, appName: selection.appName, direction: effective)
                    self.positionResultPanel()
                    Log.info("translate show error=\(message)")
                }
            }
        }
    }

    private func closeResult(remember: Bool) {
        if remember, let selection = lastSelection ?? activeSelection {
            dismissedSignature = Self.signature(for: selection)
            dismissedAt = Date()
        }
        translationID = UUID()
        translateTask?.cancel()
        translateTask = nil
        translating = false
        resultPanel.orderOut(nil)
        buttonPanel.orderOut(nil)
        activeSelection = nil
        activeRequest = nil
    }

    private func positionResultPanel() {
        let cardSize = resultCard.preferredSize
        resultCard.frame = NSRect(x: shadowMargin,
                                  y: shadowMargin,
                                  width: cardSize.width,
                                  height: cardSize.height)
        let panelSize = NSSize(width: cardSize.width + shadowMargin * 2,
                               height: cardSize.height + shadowMargin * 2)
        let anchor = activeSelection
        let origin = cardOrigin(for: anchor, size: panelSize)
        resultPanel.setFrame(NSRect(origin: origin, size: panelSize), display: true)
        resultContainer.frame = NSRect(origin: .zero, size: panelSize)
        resultCard.frame = NSRect(x: shadowMargin,
                                  y: shadowMargin,
                                  width: cardSize.width,
                                  height: cardSize.height)
        resultCard.needsDisplay = true
    }

    // MARK: - 位置计算

    private func buttonOrigin(for selection: SelectionInfo, panelSize: NSSize) -> CGPoint {
        let visible = screen(for: selection)?.visibleFrame ?? Self.fallbackScreenFrame
        let target = selection.rect ?? CGRect(origin: NSEvent.mouseLocation, size: .zero)
        let gap: CGFloat = 8

        var x = target.midX - panelSize.width / 2
        var y = target.minY - gap - panelSize.height

        if y < visible.minY + 4 {
            let above = target.maxY + gap
            if above + panelSize.height <= visible.maxY - 4 {
                y = above
            } else {
                y = visible.minY + 4
            }
        }
        x = Self.clamp(x, visible.minX + 4, visible.maxX - 4 - panelSize.width)
        y = Self.clamp(y, visible.minY + 4, visible.maxY - 4 - panelSize.height)
        return CGPoint(x: x, y: y)
    }

    private func cardOrigin(for selection: SelectionInfo?, size: NSSize) -> CGPoint {
        let visible = screen(for: selection)?.visibleFrame ?? Self.fallbackScreenFrame
        let target = selection?.rect ?? CGRect(origin: NSEvent.mouseLocation, size: .zero)
        let gap: CGFloat = 10

        var x = target.midX - size.width / 2
        var y = target.minY - gap - size.height
        if y < visible.minY + 8 {
            let above = target.maxY + gap
            if above + size.height <= visible.maxY - 8 {
                y = above
            } else {
                y = visible.maxY - 8 - size.height
            }
        }
        x = Self.clamp(x, visible.minX + 8, visible.maxX - 8 - size.width)
        y = Self.clamp(y, visible.minY + 8, visible.maxY - 8 - size.height)
        return CGPoint(x: x, y: y)
    }

    /// 无屏环境（无头/极端情况）下的安全矩形，避免强解包崩溃。
    private static let fallbackScreenFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)

    private func screen(for selection: SelectionInfo?) -> NSScreen? {
        if let rect = selection?.rect,
           let screen = NSScreen.screens.first(where: { $0.frame.intersects(rect) }) {
            return screen
        }
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private static func clamp(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
        guard upper >= lower else { return lower }
        return min(max(value, lower), upper)
    }

    /// 「同一段选区」的判定键：pid + 字符数 + 全文 FNV-1a 哈希。
    /// 刻意不把选区矩形算进去：同一选区在两次 AX 查询之间常有一两像素抖动。
    private static func signature(for selection: SelectionInfo) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in selection.text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return "\(selection.pid)|\(selection.text.count)|\(String(hash, radix: 16))"
    }

    // MARK: - 菜单栏用

    func translateCurrentSelectionForMenu(targetApp: NSRunningApplication? = nil) {
        guard !isBlockedForIntegrity else { return }
        guard !translating else { return }
        guard let selection = selectionService.currentSelection(useClipboardFallback: true, targetApp: targetApp) else {
            NSSound.beep()
            return
        }
        activeSelection = selection
        lastSelection = selection
        activeRequest = .selection(selection)
        startTranslation(for: selection)
    }

    var isPanelVisible: Bool { resultPanel.isVisible || buttonPanel.isVisible }
}
