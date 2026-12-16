import Foundation
import Security

/// These values may reach the dashboard and its accessibility labels.
/// Never retain command output, credentials, paths or fingerprints here.
enum MonitoringFailure: Hashable, Sendable {
    case authentication
    case keychainUnavailable
    case keychainCancelled
    case hostKeyChanged
    case hostKeyUntrusted
    case network
    case timeout
    case collection
    case invalidResponse

    static func requireStoredPassword(status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecItemNotFound: throw ConnectionError.credentialMissing
        default: throw KeychainError.unexpectedStatus(status)
        }
    }

    /// Cancelling a collection does not tell us anything about the remote host.
    static func classify(_ error: Error) -> Self? {
        switch error {
        case is CancellationError:
            return nil
        case let error as ConnectionError:
            switch error {
            case .cancelled:
                return nil
            case .hostKeyChanged:
                return .hostKeyChanged
            case .hostKeyUntrusted:
                return .hostKeyUntrusted
            case .authenticationFailed, .privateKeyOrPassphraseFailed, .keyboardInteractiveRequired,
                 .identityReferenceMissing, .privateKeyMissing, .credentialMissing:
                return .authentication
            case .dnsFailed, .connectionRefused, .networkUnreachable:
                return .network
            case .timeout, .queueTimeout:
                return .timeout
            case .commandFailed(let output):
                return protectedFailure(in: output) ?? .collection
            case .remoteCommandMissing, .incompatibleMonitor, .outputLimitExceeded:
                return .collection
            }
        case let error as MonitoringError:
            switch error {
            case .invalidResponse:
                return .invalidResponse
            case .commandFailed(let output):
                return protectedFailure(in: output) ?? .collection
            }
        case let error as KeychainError:
            switch error {
            case .unexpectedStatus(errSecUserCanceled):
                return .keychainCancelled
            case .unexpectedStatus(let status) where [
                errSecInteractionNotAllowed, errSecInteractionRequired, errSecNotAvailable, errSecAuthFailed
            ].contains(status):
                return .keychainUnavailable
            default:
                return .authentication
            }
        case is SSHKeyInspectionError:
            return .authentication
        case let error as SSHValidationError:
            switch error {
            case .invalidHostKey, .cannotSaveHostKey:
                return .hostKeyUntrusted
            case .hostKeyUnavailable(let output):
                // A failed key scan may just mean the host cannot be reached.
                return protectedFailure(in: output) ?? .network
            }
        case let error as ConnectionRouteError:
            switch error {
            case .credentialUnavailable, .proxyCredentialMissing, .proxyCredentialsRequireLoopback,
                 .multipleInteractiveCredentialsUnsupported, .invalidInteractiveCredentialSelector:
                return .authentication
            default:
                return .collection
            }
        case let failure as ConnectionRouteFailure:
            switch failure.stage {
            case .trust:
                return protectedFailure(in: failure.detail) == .hostKeyChanged ? .hostKeyChanged : .hostKeyUntrusted
            case .authentication:
                return .authentication
            case .proxyNegotiation, .resolving, .connecting, .openingChannel:
                return protectedFailure(in: failure.detail) ?? .network
            }
        case let error as RemoteConnectionFailure:
            switch error {
            case .hostKeyRejected:
                return .hostKeyUntrusted
            case .missingCredential, .invalidPrivateKey, .authenticationTimedOut,
                 .authenticationFailed, .passwordAuthenticationUnsupported:
                return .authentication
            case .timedOut:
                return .timeout
            case .transport(let output):
                return protectedFailure(in: output) ?? .network
            case .unsupported, .indirectRouteUnsupported, .sessionClosed, .outputLimitExceeded:
                return .collection
            }
        default:
            // URL loading also delivers NSError directly through Objective-C.
            let underlying = error as NSError
            guard underlying.domain == NSURLErrorDomain else { return .collection }
            switch URLError.Code(rawValue: underlying.code) {
            case .cancelled:
                return nil
            case .userAuthenticationRequired, .userCancelledAuthentication:
                return .authentication
            case .timedOut:
                return .timeout
            default:
                return .network
            }
        }
    }

    /// Jump-host key scans and proxy failures can wrap stderr instead of a
    /// typed connection error. These markers can only restrict retries.
    private static func protectedFailure(in output: String) -> Self? {
        let text = output.lowercased()
        if text.contains("remote host identification has changed") ||
            text.contains("offending ed25519 key") || text.contains("offending ecdsa key") ||
            text.contains("offending rsa key") ||
            (text.contains("host key") && text.contains("has changed")) {
            return .hostKeyChanged
        }
        if text.contains("host key verification failed") {
            return .hostKeyUntrusted
        }
        let authenticationMarkers = [
            "permission denied (", "authentication failed", "authentication required",
            "too many authentication failures", "no more authentication methods to try",
            "incorrect passphrase", "enter passphrase for key", "unprotected private key", "keyboard-interactive",
            "proxy credential unavailable", "socks5 credentials unavailable"
        ]
        if authenticationMarkers.contains(where: { text.contains($0) }) {
            return .authentication
        }
        return nil
    }

    /// An ordinary failure during a manual check cannot release a protective
    /// hold. Only a validated new sample clears the stored failure.
    func preservingProtection(over previous: Self?) -> Self {
        if let previous, !previous.allowsAutomaticRetry, allowsAutomaticRetry {
            return previous
        }
        return self
    }

    var allowsAutomaticRetry: Bool { action == .retry }

    var action: MonitoringAttentionAction {
        switch self {
        // Do not reopen a cancelled or locked local prompt on a timer.
        case .authentication, .keychainUnavailable, .keychainCancelled: .checkCredentials
        case .hostKeyChanged, .hostKeyUntrusted: .trustedHosts
        case .network, .timeout, .collection, .invalidResponse: .retry
        }
    }

    var summary: String {
        switch self {
        case .authentication: "认证失败"
        case .keychainUnavailable: "钥匙串暂不可用"
        case .keychainCancelled: "已取消钥匙串访问"
        case .hostKeyChanged: "主机指纹已变化"
        case .hostKeyUntrusted: "主机指纹未受信任"
        case .network: "网络连接失败"
        case .timeout: "采集超时"
        case .collection: "采集失败"
        case .invalidResponse: "采集数据无效"
        }
    }
}

enum MonitoringAttentionAction: Hashable, Sendable {
    case retry
    case checkCredentials
    case trustedHosts

    var title: String {
        switch self {
        case .retry: "重试"
        case .checkCredentials: "检查凭据"
        case .trustedHosts: "可信主机"
        }
    }
}

/// The same decision drives card labels, filter membership and retry selection.
/// Refreshing is orthogonal: starting a request cannot make a problem disappear.
enum MonitoringAttention: Hashable, Sendable {
    case paused
    case waiting
    case healthy
    case stale
    case failed(MonitoringFailure)

    static func resolve(
        monitoringEnabled: Bool,
        failure: MonitoringFailure?,
        hasSample: Bool,
        isStale: Bool
    ) -> Self {
        guard monitoringEnabled else { return .paused }
        if let failure { return .failed(failure) }
        if isStale { return .stale }
        return hasSample ? .healthy : .waiting
    }

    var needsAttention: Bool { action != nil }
    var canRetry: Bool { action == .retry }

    var action: MonitoringAttentionAction? {
        switch self {
        case .paused, .waiting, .healthy: nil
        case .stale: .retry
        case .failed(let failure): failure.action
        }
    }

    var summary: String {
        switch self {
        case .paused: "自动监控已暂停"
        case .waiting: "等待首次采集"
        case .healthy: "采集正常"
        case .stale: "数据已过期"
        case .failed(let failure): failure.summary
        }
    }
}
