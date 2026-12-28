import AppKit

/// e2e-nontext 的宿主视图：
/// - 通过 AX 暴露 AXSelectedTextRange（长度 5）但不暴露 AXSelectedText（nil/空）→ 强制被测 App 走 ⌘C 兜底；
/// - 响应 ⌘C 时往剪贴板写入非文本数据（TIFF，无 .string）→ 覆盖「复制到非文本后还原」路径。
final class NonTextCopyView: NSView {
    private var lastCopyAt = Date.distantPast

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .textArea }
    override func accessibilitySelectedTextRange() -> NSRange { NSRange(location: 0, length: 5) }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "c" {
            copyNonText()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "c" {
            copyNonText()
            return
        }
        super.keyDown(with: event)
    }

    private func copyNonText() {
        let now = Date()
        guard now.timeIntervalSince(lastCopyAt) > 0.15 else { return }
        lastCopyAt = now
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let image = NSImage(size: NSSize(width: 8, height: 8))
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 8, height: 8).fill()
        image.unlockFocus()
        if let tiff = image.tiffRepresentation {
            pasteboard.setData(tiff, forType: .tiff)
        } else {
            pasteboard.setData(Data([0x00, 0x01, 0x02]),
                               forType: NSPasteboard.PasteboardType("com.maxion.e2e.nontext"))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        let text = "Non-text copy host: AX selected range without selected text"
        text.draw(at: NSPoint(x: 24, y: bounds.midY),
                  withAttributes: [.font: NSFont.systemFont(ofSize: 16),
                                   .foregroundColor: NSColor.labelColor])
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 200))
        let view = NonTextCopyView(frame: NSRect(x: 0, y: 0, width: 520, height: 200))
        content.addSubview(view)
        let window = NSWindow(contentRect: NSRect(x: 600, y: 520, width: 520, height: 200),
                              styleMask: [.titled, .closable],
                              backing: .buffered,
                              defer: false)
        window.title = "NonTextCopyHost"
        window.isReleasedWhenClosed = false
        window.contentView = content
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)
        self.window = window
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
