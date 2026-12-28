import CoreGraphics
import Foundation

/// 安全相关的硬性上限与判定集中放这里，方便 `--security-selftest` 直接覆盖。
enum SecurityPolicy {
    /// 单个翻译请求最多接受多少字节的响应体（防止超大响应打爆内存）。
    static let maxResponseBytes = 2 * 1024 * 1024

    /// 一次翻译最多切成多少块（下限），避免超长文本把第三方服务打成刷屏/被风控。
    static let maxChunks = 20

    /// 合法输入（≤ Settings.maxCharacters）用给定 limit 切块时最坏需要的块数：
    /// 每块至少能装下 limit/2 左右的内容（句子边界可能让单块只装半块）。
    /// 返回与 maxChunks 的较大值，避免 ≤5000 字合法文本被误报「文本过长」。
    static func allowedChunks(forTextLength length: Int, chunkLimit: Int) -> Int {
        guard chunkLimit > 2 else { return maxChunks }
        let half = chunkLimit / 2
        let worst = (length + half - 1) / half
        return max(maxChunks, worst)
    }
    /// OCR 结果最多保留多少字符。
    static let maxOCRCharacters = 5_000

    /// 交给 Vision 之前，图片像素总数不得超过这个值（超出先等比缩小）。
    static let maxImagePixels = 12_000_000

    /// 剪贴板兜底时最多暂存多少字节；超过就只拷贝、不还原，避免大剪贴板撑爆内存。
    static let maxPasteboardBytes = 4 * 1024 * 1024

    /// 截图 / 框选区域的最大边长（point）。
    static let maxCaptureSide: CGFloat = 8_192

    /// 只允许 https 且带 host 的地址。
    static func isHTTPS(_ url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "https" && !(url.host?.isEmpty ?? true)
    }


    /// LLM 等自建服务允许的地址：https 任意主机；或 http 但必须是本机回环。
    /// 本地推理（Ollama/LM Studio）常用 http://127.0.0.1:11434，放行它但不放行公网 http。
    static func isAllowedEndpoint(_ url: URL?) -> Bool {
        guard let url, let host = url.host?.lowercased(), !host.isEmpty else { return false }
        switch url.scheme?.lowercased() {
        case "https":
            return true
        case "http":
            return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
        default:
            return false
        }
    }

    /// 日志/错误里展示 Key 时只留头尾（最多各 2 位），避免整串泄露。
    static func redact(_ secret: String) -> String {
        guard secret.count > 8 else { return "***" }
        return "\(secret.prefix(2))…\(secret.suffix(2))"
    }

    static func clamp(_ text: String, to limit: Int) -> String {
        guard limit > 0, text.count > limit else { return text }
        return String(text.prefix(limit))
    }

    /// 响应体是否像网页（代理劫持 / 登录页），而不是我们期望的 JSON。
    static func looksLikeHTML(_ data: Data) -> Bool {
        guard let head = String(data: data.prefix(512), encoding: .utf8) else { return false }
        let trimmed = head.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.hasPrefix("<!doctype html") || trimmed.hasPrefix("<html")
    }

    /// 把超出上限的框选矩形等比缩到上限内（以左上角为锚点）。
    static func clampedCaptureRect(_ rect: CGRect) -> CGRect {
        var r = rect.integral
        let longest = max(r.width, r.height)
        guard longest > maxCaptureSide else { return r }
        let scale = maxCaptureSide / longest
        r.size = CGSize(width: (r.width * scale).rounded(.down),
                        height: (r.height * scale).rounded(.down))
        return r
    }
}
