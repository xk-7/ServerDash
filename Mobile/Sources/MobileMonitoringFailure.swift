import Foundation

/// Only typed failures may put a monitor on hold. Remote output and localized
/// error text are neither reliable classifiers nor suitable dashboard labels.
enum MobileMonitoringFailure: LocalizedError, Hashable, Sendable {
    case untrustedHost
    case hostKeyChanged
    case trustStore
    case authentication
    case keychain
    case missingCredential
    case invalidPrivateKey
    case configurationChanged
    case timeout
    case connection
    case collection

    static func classify(_ error: Error) -> Self {
        switch error {
        case let failure as Self:
            return failure
        case is KeychainError:
            return .keychain
        case let failure as RemoteConnectionFailure:
            switch failure {
            case .hostKeyRejected: return .untrustedHost
            case .authenticationFailed, .passwordAuthenticationUnsupported: return .authentication
            case .missingCredential: return .missingCredential
            case .invalidPrivateKey: return .invalidPrivateKey
            // Citadel's authentication timeout also covers slow key exchange.
            // It does not establish that the server rejected any credentials.
            case .timedOut, .authenticationTimedOut: return .timeout
            case .transport, .sessionClosed: return .connection
            case .unsupported, .indirectRouteUnsupported, .outputLimitExceeded: return .collection
            }
        case let failure as ConnectionError:
            switch failure {
            case .hostKeyChanged: return .hostKeyChanged
            case .hostKeyUntrusted: return .untrustedHost
            case .authenticationFailed, .keyboardInteractiveRequired: return .authentication
            case .privateKeyOrPassphraseFailed: return .invalidPrivateKey
            case .credentialMissing, .identityReferenceMissing, .privateKeyMissing: return .missingCredential
            case .timeout, .queueTimeout: return .timeout
            case .dnsFailed, .connectionRefused, .networkUnreachable: return .connection
            default: return .collection
            }
        default:
            return .collection
        }
    }

    var requiresManualAction: Bool {
        switch self {
        case .untrustedHost, .hostKeyChanged, .trustStore, .authentication, .keychain,
             .missingCredential, .invalidPrivateKey, .configurationChanged:
            true
        case .timeout, .connection, .collection:
            false
        }
    }

    var message: String {
        switch self {
        case .untrustedHost: "需确认主机身份"
        case .hostKeyChanged: "主机指纹已变化"
        case .trustStore: "无法读取或保存可信主机记录"
        case .authentication: "凭据未通过认证"
        case .keychain: "钥匙串不可用"
        case .missingCredential: "缺少连接凭据"
        case .invalidPrivateKey: "私钥或口令无效"
        case .configurationChanged: "配置已更改，请单台刷新确认"
        case .timeout: "采集超时"
        case .connection: "连接失败"
        case .collection: "采集失败"
        }
    }

    var errorDescription: String? { message }
}
