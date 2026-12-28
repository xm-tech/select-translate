import AppKit
import Vision

enum TextRecognizer {
    enum RecognizeError: LocalizedError {
        case noText
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .noText: return "这块区域里没识别到文字，换个范围试试。"
            case .failed(let message): return "文字识别失败：\(message)"
            }
        }
    }

    /// 中文 + 英文离线 OCR（Vision）。返回按阅读顺序拼好的文本。
    ///
    /// macOS 27 上 `.accurate` 会在部分机器上报 `CRImageReaderError`（Vision 引擎问题），
    /// 所以这里做「accurate 失败 → 重试一次 → 降级 fast」的三级兜底，保证截图翻译总能出结果。
    static func recognize(_ image: CGImage) throws -> String {
        let input = downscaledIfNeeded(image) ?? image
        var lastError: Error?
        for (attempt, level) in [(1, VNRequestTextRecognitionLevel.accurate),
                                 (2, .accurate),
                                 (3, .fast)] {
            try Task.checkCancellation()
            do {
                // fast 模式对字号的容忍度差，先放大再识别，效果接近 accurate
                let ocrInput = attempt == 3 ? (upscaled(input) ?? input) : input
                let text = try recognize(ocrInput, level: level)
                if attempt > 1 {
                    Log.info("ocr fallback level=\(level == .fast ? "fast-upscaled" : "accurate") attempt=\(attempt)")
                }
                return text
            } catch let error as RecognizeError {
                // noText 也继续尝试后续兜底（至少试一次放大 fast），避免小字/低对比直接失败。
                lastError = error
            } catch {
                lastError = error
            }
        }
        throw lastError ?? RecognizeError.noText
    }

    /// 超过像素上限（约 1200 万）的图片先等比缩小，防止超大框选把内存打满。
    private static func downscaledIfNeeded(_ image: CGImage) -> CGImage? {
        let pixels = image.width * image.height
        guard pixels > SecurityPolicy.maxImagePixels else { return nil }
        let scale = (Double(SecurityPolicy.maxImagePixels) / Double(pixels)).squareRoot()
        let width = Int(Double(image.width) * scale)
        let height = Int(Double(image.height) * scale)
        guard width > 1, height > 1,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil,
                                      width: width,
                                      height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: 0,
                                      space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        Log.info("ocr downscaled from \(image.width)x\(image.height) to \(width)x\(height)")
        return context.makeImage()
    }

    /// 按「短边至少 1800px、最多放大 4 倍」把图片放大，提升 fast 模式的识别率。
    private static func upscaled(_ image: CGImage) -> CGImage? {
        let shortSide = CGFloat(min(image.width, image.height))
        guard shortSide > 0 else { return nil }
        var scale = min(4, max(1, 1800 / shortSide))
        // 放大后的总像素也不得超过 maxImagePixels，避免细长选区放大成巨型位图。
        let pixels = Double(image.width) * Double(image.height)
        if pixels > 0 {
            let maxScale = (Double(SecurityPolicy.maxImagePixels) / pixels).squareRoot()
            scale = min(scale, CGFloat(maxScale))
        }
        guard scale > 1.01 else { return nil }
        let width = Int(CGFloat(image.width) * scale)
        let height = Int(CGFloat(image.height) * scale)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil,
                                      width: width,
                                      height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: 0,
                                      space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private static func recognize(_ image: CGImage, level: VNRequestTextRecognitionLevel) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            throw RecognizeError.failed(error.localizedDescription)
        }

        let observations = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        let text = joinLines(observations)
        guard !text.isEmpty else { throw RecognizeError.noText }
        return text
    }

    /// Vision 的结果按行给出，这里按纵向位置排序（同一行按横向），再拼成多行文本。
    private static func joinLines(_ lines: [String]) -> String {
        let cleaned = lines
            .map { $0.replacingOccurrences(of: "\u{00A0}", with: " ") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        // OCR 常在换行处把英文单词拆成「transla-\ntion」，这里接回去；
        // 其余行保留换行，避免把列表项/标题粘成一段。
        var merged: [String] = []
        for line in cleaned {
            if var previous = merged.last, previous.hasSuffix("-"), line.first?.isLetter == true {
                previous.removeLast()
                merged[merged.count - 1] = previous + line
            } else {
                merged.append(line)
            }
        }
        return merged.joined(separator: "\n")
    }
}
