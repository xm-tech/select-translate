import AppKit

/// e2e-securefield 的宿主 App：提供一个普通输入框和一个 NSSecureTextField。
/// bundle id 为 com.maxion.e2e.securefieldhost（不在 App 的密码类黑名单里），
/// 确保被测 App 是靠 AXSecureTextField 判定而跳过，而不是靠黑名单。
final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 560, height: 220))

        let normalLabel = NSTextField(labelWithString: "Normal field:")
        normalLabel.frame = NSRect(x: 40, y: 178, width: 200, height: 18)
        content.addSubview(normalLabel)

        let normal = NSTextField(frame: NSRect(x: 40, y: 140, width: 480, height: 26))
        normal.stringValue = "Normal field text for translate button test."
        content.addSubview(normal)

        let secureLabel = NSTextField(labelWithString: "Secure field (password):")
        secureLabel.frame = NSRect(x: 40, y: 108, width: 240, height: 18)
        content.addSubview(secureLabel)

        let secure = NSSecureTextField(frame: NSRect(x: 40, y: 70, width: 480, height: 26))
        secure.stringValue = "PASSWORD-SENTINEL-1234567890"
        content.addSubview(secure)

        let window = NSWindow(contentRect: NSRect(x: 500, y: 500, width: 560, height: 220),
                              styleMask: [.titled, .closable],
                              backing: .buffered,
                              defer: false)
        window.title = "SecureFieldHost"
        window.isReleasedWhenClosed = false
        window.contentView = content
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(secure)
        NSApp.activate(ignoringOtherApps: true)
        self.window = window
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
