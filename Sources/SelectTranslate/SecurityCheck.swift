import CryptoKit
import Foundation
import Security

enum IntegrityStatus: String {
    case signedByExpectedCert
    case signedWithOtherIdentity
    case unsigned
}

/// 启动时校验自身签名：bundle 被替换或重签过，就不让 App 继续使用「读其它 App 选区」这类高权限能力。
enum SecurityCheck {
    /// 构建时由 scripts/build.sh 写入 Info.plist（证书根 SHA-1，小写十六进制）。
    static var expectedCertRoot: String? {
        (Bundle.main.object(forInfoDictionaryKey: "STExpectedCertRoot") as? String)?
            .lowercased()
            .filter { $0.isHexDigit }
    }

    /// 只有从 .app 启动时才做强制校验；`swiftc` 直跑 / `--selftest` 不校验。
    static var isBundled: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    static func integrity() -> IntegrityStatus {
        guard isBundled else { return .signedByExpectedCert }
        guard let code = staticCode() else { return .unsigned }
        guard let root = certificateRoot(of: code) else { return .unsigned }
        guard let expected = expectedCertRoot, !expected.isEmpty else {
            return .signedWithOtherIdentity
        }
        return root == expected ? .signedByExpectedCert : .signedWithOtherIdentity
    }

    /// 便于诊断输出：签名标识与证书根。
    static func signingSummary() -> String {
        guard isBundled else { return "开发构建（非 .app，跳过签名校验）" }
        switch integrity() {
        case .signedByExpectedCert:
            return "签名正常（证书根 \(expectedCertRoot ?? "?")）"
        case .signedWithOtherIdentity:
            return "签名与预期不符（期望 \(expectedCertRoot ?? "未配置")）"
        case .unsigned:
            return "未签名或签名无效"
        }
    }

    private static func staticCode() -> SecStaticCode? {
        var code: SecStaticCode?
        let status = SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &code)
        guard status == errSecSuccess else { return nil }
        return code
    }

    private static func certificateRoot(of code: SecStaticCode) -> String? {
        var information: CFDictionary?
        let status = SecCodeCopySigningInformation(code,
                                                   SecCSFlags(rawValue: kSecCSSigningInformation),
                                                   &information)
        guard status == errSecSuccess,
              let info = information as? [String: Any],
              let certificates = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certificates.first else { return nil }
        let der = SecCertificateCopyData(leaf) as Data
        let digest = Insecure.SHA1.hash(data: der)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
