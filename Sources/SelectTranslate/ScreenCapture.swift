import AppKit
import CoreGraphics

/// 屏幕录制（Screen Recording）权限。截图翻译需要它，授权后必须重启 App 才生效。
enum ScreenRecordingPermission {
    static var isGranted: Bool { CGPreflightScreenCaptureAccess() }

    /// 首次调用会弹出系统授权框；返回值是「此刻」的状态，真正生效要重启 App。
    @discardableResult
    static func request() -> Bool { CGRequestScreenCaptureAccess() }

    static func openSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") else { return }
        NSWorkspace.shared.open(url)
    }
}

enum ScreenCaptureError: LocalizedError {
    case permissionDenied
    case emptySelection
    case captureFailed

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "需要「屏幕录制」权限才能截图。请在系统设置里授权后重新打开 App。"
        case .emptySelection:
            return "选中的区域太小了，重新框选一次试试。"
        case .captureFailed:
            return "截图失败，请重试。"
        }
    }
}

enum ScreenCapture {
    /// 抓取一块屏幕区域。`rect` 用 CG 全局坐标（左上角原点、单位 point）。
    static func capture(_ rect: CGRect) throws -> CGImage {
        guard ScreenRecordingPermission.isGranted else { throw ScreenCaptureError.permissionDenied }
        let clamped = SecurityPolicy.clampedCaptureRect(rect)
        guard clamped.width >= 2, clamped.height >= 2 else { throw ScreenCaptureError.emptySelection }
        guard let image = CGWindowListCreateImage(clamped,
                                                  .optionOnScreenOnly,
                                                  kCGNullWindowID,
                                                  [.bestResolution]) else {
            throw ScreenCaptureError.captureFailed
        }
        return image
    }

    /// AppKit 全局坐标（原点在主屏左下角）→ CG 全局坐标（原点在主屏左上角）。
    static func cgRect(fromAppKit rect: CGRect) -> CGRect {
        let mainHeight = NSScreen.screens.first?.frame.maxY ?? NSScreen.main?.frame.maxY ?? 0
        return CGRect(x: rect.minX,
                      y: mainHeight - rect.maxY,
                      width: rect.width,
                      height: rect.height)
    }
}
