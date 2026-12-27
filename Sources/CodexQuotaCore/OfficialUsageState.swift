import Foundation
import CryptoKit

public enum UsageFetchState: String, Codable, Equatable, Sendable {
    case notRequested, loading, live, methodUnsupported, authenticationUnsupported
    case signedOut, permissionDenied, timedOut, temporarilyUnavailable, invalidResponse, offline

    public var label: String {
        switch self {
        case .notRequested, .loading: return "正在读取"
        case .live: return "已更新"
        case .methodUnsupported: return "此 CLI 版本不支持"
        case .authenticationUnsupported: return "此认证模式不支持"
        case .signedOut: return "未登录"
        case .permissionDenied: return "无权读取"
        case .timedOut: return "读取超时"
        case .temporarilyUnavailable: return "服务暂不可用"
        case .invalidResponse: return "返回格式不可用"
        case .offline: return "离线"
        }
    }

    public static func failure(code: Int?, message: String?) -> Self {
        let text = (message ?? "").lowercased()
        if code == -32601 || text.contains("method not found") { return .methodUnsupported }
        if text.contains("chatgpt authentication required") || text.contains("api key") || text.contains("api-key") {
            return .authenticationUnsupported
        }
        if text.contains("403") || text.contains("forbidden") || text.contains("permission") { return .permissionDenied }
        if text.contains("401") || text.contains("unauthorized") || text.contains("authentication required") || text.contains("login required") {
            return .signedOut
        }
        if text.contains("timed out") || text.contains("timeout") { return .timedOut }
        return .temporarilyUnavailable
    }
}

/// No email, credentials, or invented workspace IDs. Only a server-supplied routing ID can verify routing.
/// Even verified routing is bounded to a connection/auth generation; it does not authorize persistent reuse.
public struct OfficialIdentityContext: Codable, Equatable, Sendable {
    public var configurationHome: String
    public var executablePath: String
    public var sourceVersion: String
    public var connectionGeneration: Int
    public var authGeneration: Int
    public var authenticationMode: String?
    public var routingFingerprint: String?
    public var identityVerified: Bool { routingFingerprint != nil }

    public init(configurationHome: String, executablePath: String, sourceVersion: String,
                connectionGeneration: Int, authGeneration: Int, authenticationMode: String? = nil,
                routingFingerprint: String? = nil) {
        self.configurationHome = configurationHome
        self.executablePath = executablePath
        self.sourceVersion = sourceVersion
        self.connectionGeneration = connectionGeneration
        self.authGeneration = authGeneration
        self.authenticationMode = authenticationMode
        self.routingFingerprint = routingFingerprint
    }
}

public struct OfficialAccountRead: Sendable {
    public let mode: String?
    public let routingFingerprint: String?
    /// Used only to detect changes. An unchanged email/plan does not verify a workspace.
    public let changeFingerprint: String

    public static func decodeResponse(_ data: Data) throws -> Self {
        guard let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = envelope["result"] as? [String: Any], result.keys.contains("account") else {
            throw RateLimitDecodeError.invalidEnvelope
        }
        let account = result["account"] as? [String: Any]
        let mode = account?["type"] as? String
        if account != nil && mode == nil { throw RateLimitDecodeError.invalidEnvelope }
        let routing = result["workspaceRouting"] as? [String: Any]
        let id = routing?["chatgptAccountId"] as? String
        func hash(_ text: String) -> String {
            SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let fingerprint = [mode ?? "signed-out", account?["email"] as? String ?? "",
                           account?["planType"] as? String ?? "", id ?? "",
                           routing?["backendOrigin"] as? String ?? ""].joined(separator: "\u{1f}")
        return Self(mode: mode, routingFingerprint: id.flatMap { $0.isEmpty ? nil : hash($0) },
                    changeFingerprint: hash(fingerprint))
    }
}
