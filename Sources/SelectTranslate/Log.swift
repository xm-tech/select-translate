import Foundation

/// 极简文件日志：菜单栏 App 没有终端，出问题时全靠这个文件排查。
///
/// 安全约定：
/// - 只记录长度、服务商、错误等元数据，**任何调用方都不允许把选中文本写进来**；
/// - 文件权限 0600，轮转上限 1 MB，只保留一份备份；
/// - `Settings.diagnosticLogging` 关闭后不再写 info（error 仍写，排障必需）。
enum Log {
    private static let queue = DispatchQueue(label: "com.maxion.selecttranslate.log")
    private static let stateLock = NSLock()
    private static var _fileURL: URL?
    /// 跨线程访问（主线程 configure / 后台队列 write）用锁保护。
    private static var fileURL: URL? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _fileURL
        }
        set {
            stateLock.lock()
            _fileURL = newValue
            stateLock.unlock()
        }
    }
    private static let maxBytes = 1_000_000

    static func configure(path: String?) {
        guard let path, !path.isEmpty else { return }
        let url = URL(fileURLWithPath: path)
        fileURL = url
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    static func configureDefault() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard _fileURL == nil else { return }
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs", isDirectory: true)
        _fileURL = base.appendingPathComponent("SelectTranslate.log")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    static var path: String? { fileURL?.path }

    /// 日志文件实际权限（八进制字符串），供诊断如实展示。
    static var permissionsOctal: String {
        guard let path = fileURL?.path,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let perms = attrs[.posixPermissions] as? NSNumber else { return "无文件" }
        return String(format: "%04o", perms.intValue)
    }

    static var sizeBytes: Int {
        guard let path = fileURL?.path,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return 0 }
        return (attrs[.size] as? NSNumber)?.intValue ?? 0
    }

    static func info(_ message: String) {
        guard Settings.diagnosticLogging else { return }
        write(message)
    }

    /// 错误日志不受「关闭诊断日志」影响。
    static func error(_ message: String) {
        write("ERROR " + message)
    }

    static func clear() {
        queue.sync {
            configureDefault()
            guard let path = fileURL?.path else { return }
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(atPath: path + ".1")
        }
    }

    /// 等待队列中的日志落盘（自测 / 退出前使用，替代固定 sleep）。
    static func flush() {
        queue.sync {}
    }

    private static func write(_ message: String) {
        queue.async {
            configureDefault()
            guard let url = fileURL else { return }
            rotateIfNeeded(url)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let line = "\(formatter.string(from: Date()))  \(message)\n"
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                FileManager.default.createFile(atPath: url.path, contents: data,
                                               attributes: [.posixPermissions: 0o600])
            }
            // 无论新建还是续写，都收敛到 0600：只有本用户可读。
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: url.path)
        }
    }

    private static func rotateIfNeeded(_ url: URL) {
        let path = url.path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size >= maxBytes else { return }
        let backup = path + ".1"
        try? FileManager.default.removeItem(atPath: backup)
        try? FileManager.default.moveItem(atPath: path, toPath: backup)
    }
}
