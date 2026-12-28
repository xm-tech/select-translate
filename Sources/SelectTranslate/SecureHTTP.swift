import Foundation

/// 响应累积上限的纯逻辑（可离线自测）。
struct ResponseSizeLimiter {
    let limit: Int
    private(set) var received = 0

    init(limit: Int = SecurityPolicy.maxResponseBytes) {
        self.limit = limit
    }

    /// 追加一批字节；超过上限返回 false（调用方应立即中止请求）。
    mutating func append(byteCount: Int) -> Bool {
        received += byteCount
        return received <= limit
    }
}

/// 重定向策略（纯函数，可离线自测）：只允许 https 且同源。
enum RedirectPolicy {
    static func shouldFollow(from original: URL, to target: URL) -> Bool {
        guard SecurityPolicy.isHTTPS(target) else { return false }
        guard let os = original.scheme?.lowercased(),
              let ts = target.scheme?.lowercased(),
              os == ts else { return false }
        guard let oh = original.host?.lowercased(),
              let th = target.host?.lowercased(),
              !oh.isEmpty, oh == th else { return false }
        let op = original.port ?? defaultPort(os)
        let tp = target.port ?? defaultPort(ts)
        return op == tp
    }

    private static func defaultPort(_ scheme: String) -> Int {
        switch scheme {
        case "https": return 443
        case "http": return 80
        default: return -1
        }
    }
}

enum SecureHTTPError: LocalizedError {
    case timedOut
    case transport(String)
    case httpStatus(Int)
    case tooLarge
    case redirectRejected

    var errorDescription: String? {
        switch self {
        case .timedOut: return "请求超时"
        case .transport(let message): return message
        case .httpStatus(let code): return "HTTP \(code)"
        case .tooLarge: return "响应过大，已中止"
        case .redirectRejected: return "拒绝不安全的重定向（只允许 HTTPS 同源）"
        }
    }
}

/// 安全 HTTP 客户端：
/// - 接收阶段累计字节，超过上限立即取消任务（不等整包下载完）；
/// - 重定向只允许 HTTPS 同源，跨源/降级直接拒绝。
final class SecureHTTPClient: NSObject, URLSessionDataDelegate {
    private let originalURL: URL
    private let timeout: TimeInterval

    private var session: URLSession?
    private var continuation: CheckedContinuation<Data, Error>?
    private var buffer = Data()
    private var response: HTTPURLResponse?
    private var limiter: ResponseSizeLimiter
    private var redirectRejected = false
    private var finished = false

    init(originalURL: URL,
         maxBytes: Int = SecurityPolicy.maxResponseBytes,
         timeout: TimeInterval = 12) {
        self.originalURL = originalURL
        self.timeout = timeout
        self.limiter = ResponseSizeLimiter(limit: maxBytes)
        super.init()
    }

    func fetch(_ request: URLRequest) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            self.continuation = continuation
            let config = URLSessionConfiguration.ephemeral
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.timeoutIntervalForRequest = timeout
            config.timeoutIntervalForResource = max(timeout * 2, 30)
            config.urlCache = nil
            config.httpCookieStorage = nil
            config.httpShouldSetCookies = false
            config.urlCredentialStorage = nil
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
            self.session = session
            let task = session.dataTask(with: request)
            task.resume()
        }
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let target = request.url, RedirectPolicy.shouldFollow(from: originalURL, to: target) else {
            redirectRejected = true
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse { self.response = http }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !finished else { return }
        guard limiter.append(byteCount: data.count) else {
            dataTask.cancel()
            complete(.failure(SecureHTTPError.tooLarge))
            return
        }
        buffer.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !finished else { return }
        if let error {
            if let urlError = error as? URLError, urlError.code == .timedOut {
                complete(.failure(SecureHTTPError.timedOut))
            } else if (error as NSError).code == NSURLErrorCancelled {
                complete(.failure(SecureHTTPError.transport("请求已取消")))
            } else {
                complete(.failure(SecureHTTPError.transport(error.localizedDescription)))
            }
            return
        }
        if redirectRejected {
            complete(.failure(SecureHTTPError.redirectRejected))
            return
        }
        if let response, !(200..<300).contains(response.statusCode) {
            complete(.failure(SecureHTTPError.httpStatus(response.statusCode)))
            return
        }
        complete(.success(buffer))
    }

    private func complete(_ result: Result<Data, Error>) {
        guard !finished else { return }
        finished = true
        session?.finishTasksAndInvalidate()
        session = nil
        let continuation = self.continuation
        self.continuation = nil
        continuation?.resume(with: result)
    }
}
