import AppKit

/// 截图翻译的框选浮层：每个屏幕盖一层半透明窗口，拖动选出区域，Esc 取消。
final class RegionCaptureController {
    static let shared = RegionCaptureController()

    private var windows: [RegionCaptureWindow] = []
    private var completion: ((CGRect?) -> Void)?
    private var active = false
    private var previousApp: NSRunningApplication?

    var isActive: Bool { active }

    /// 开始框选。回调返回 AppKit 全局坐标（原点在主屏左下角）；取消时传 nil。
    func begin(completion: @escaping (CGRect?) -> Void) {
        guard !active else { return }
        active = true
        self.completion = completion

        previousApp = NSWorkspace.shared.frontmostApplication
        NSApp.activate(ignoringOtherApps: true)
        NSCursor.crosshair.push()

        for screen in NSScreen.screens {
            let window = RegionCaptureWindow(screen: screen)
            window.onFinish = { [weak self] rect in self?.finish(rect) }
            window.onCancel = { [weak self] in self?.finish(nil) }
            windows.append(window)
            window.makeKeyAndOrderFront(nil)
        }
        guard !windows.isEmpty else {
            // 无屏环境（锁屏/显示服务异常）：必须复位，否则截图翻译会永久卡在 active。
            active = false
            self.completion = nil
            previousApp = nil
            NSCursor.pop()
            Log.info("region capture aborted: no screens")
            return
        }
        windows.first?.makeKey()
        Log.info("region capture begin screens=\(windows.count)")
    }

    func cancel() {
        finish(nil)
    }

    private func finish(_ rect: CGRect?) {
        guard active else { return }
        active = false
        NSCursor.pop()
        for window in windows {
            window.orderOut(nil)
            window.close()
        }
        windows.removeAll()

        let callback = completion
        completion = nil
        previousApp?.activate()
        previousApp = nil
        Log.info("region capture end rect=\(rect.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))×\(Int($0.height))" } ?? "nil")")
        DispatchQueue.main.async { callback?(rect) }
    }
}

final class RegionCaptureWindow: NSWindow {
    var onFinish: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?

    init(screen: NSScreen) {
        super.init(contentRect: screen.frame,
                   styleMask: .borderless,
                   backing: .buffered,
                   defer: false)
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let view = RegionSelectionView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.onFinish = { [weak self] rect in self?.onFinish?(rect) }
        view.onCancel = { [weak self] in self?.onCancel?() }
        contentView = view
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
        } else {
            super.keyDown(with: event)
        }
    }
}

final class RegionSelectionView: NSView {
    var onFinish: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?

    private var startPoint: CGPoint?
    private var selection: CGRect = .zero
    private var tracking: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                  owner: self,
                                  userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    // MARK: - 鼠标

    /// 仅供截图预览：直接画一个选区（不经过鼠标）。
    func setPreviewSelection(_ rect: CGRect) {
        selection = rect
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        startPoint = convert(event.locationInWindow, from: nil)
        selection = .zero
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = startPoint else { return }
        let current = convert(event.locationInWindow, from: nil)
        selection = CGRect(x: min(start.x, current.x),
                           y: min(start.y, current.y),
                           width: abs(current.x - start.x),
                           height: abs(current.y - start.y))
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let start = startPoint else { return }
        let current = convert(event.locationInWindow, from: nil)
        startPoint = nil
        let rect = CGRect(x: min(start.x, current.x),
                          y: min(start.y, current.y),
                          width: abs(current.x - start.x),
                          height: abs(current.y - start.y))
        guard rect.width >= 4, rect.height >= 4 else {
            onCancel?()
            return
        }
        guard let window else { return }
        let inWindow = convert(rect, to: nil)
        let onScreen = window.convertToScreen(inWindow)
        onFinish?(onScreen)
    }

    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        // 半透明遮罩 + 挖空选区
        context.saveGState()
        context.setFillColor(NSColor(calibratedWhite: 0, alpha: 0.34).cgColor)
        context.fill(bounds)
        context.restoreGState()

        if selection.width >= 1, selection.height >= 1 {
            context.clear(selection)
            NSColor(calibratedWhite: 1, alpha: 0.96).setStroke()
            let border = NSBezierPath(rect: selection)
            border.lineWidth = 1.5
            border.stroke()

            drawHandles(in: selection)
            drawSizeLabel(for: selection)
        }

        drawHint()
    }

    private func drawHandles(in rect: CGRect) {
        NSColor(calibratedWhite: 1, alpha: 0.95).setFill()
        let size: CGFloat = 5
        let points = [
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.minX, y: rect.maxY),
            CGPoint(x: rect.maxX, y: rect.maxY)
        ]
        for point in points {
            let handle = CGRect(x: point.x - size / 2,
                                y: point.y - size / 2,
                                width: size,
                                height: size)
            NSBezierPath(roundedRect: handle, xRadius: 1.5, yRadius: 1.5).fill()
        }
    }

    private func drawSizeLabel(for rect: CGRect) {
        let text = "\(Int(rect.width)) × \(Int(rect.height))"
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        let padding = NSSize(width: 7, height: 4)
        var origin = CGPoint(x: rect.maxX - size.width - padding.width * 2,
                             y: rect.minY - size.height - padding.height * 2 - 6)
        if origin.y < 4 { origin.y = rect.maxY + 6 }
        let box = CGRect(x: origin.x, y: origin.y,
                         width: size.width + padding.width * 2,
                         height: size.height + padding.height * 2)
        NSColor(calibratedWhite: 0, alpha: 0.72).setFill()
        NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
        (text as NSString).draw(at: CGPoint(x: box.minX + padding.width, y: box.minY + padding.height),
                                withAttributes: attributes)
    }

    private func drawHint() {
        let text = "拖动框选要翻译的文字    ·    Esc 取消"
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        let box = CGRect(x: bounds.midX - size.width / 2 - 16,
                         y: bounds.maxY - size.height - 44,
                         width: size.width + 32,
                         height: size.height + 14)
        NSColor(calibratedWhite: 0, alpha: 0.66).setFill()
        NSBezierPath(roundedRect: box, xRadius: 12, yRadius: 12).fill()
        (text as NSString).draw(at: CGPoint(x: box.minX + 16, y: box.minY + 7),
                                withAttributes: attributes)
    }
}
