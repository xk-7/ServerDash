import XCTest
@testable import ServerDash

final class MonitoringAttentionTests: XCTestCase {
    func testCredentialsAndAuthenticationRequireUserAction() {
        let errors: [Error] = [
            ConnectionError.authenticationFailed,
            ConnectionError.privateKeyOrPassphraseFailed,
            ConnectionError.keyboardInteractiveRequired,
            ConnectionError.identityReferenceMissing,
            ConnectionError.privateKeyMissing,
            ConnectionError.credentialMissing,
            KeychainError.invalidData,
            KeychainError.unexpectedStatus(-1),
            SSHKeyInspectionError.invalidFile("sensitive"),
            ConnectionRouteError.credentialUnavailable(hopID: UUID(), reason: "sensitive"),
            ConnectionRouteError.proxyCredentialMissing,
            ConnectionRouteError.multipleInteractiveCredentialsUnsupported,
            RemoteConnectionFailure.invalidPrivateKey,
            RemoteConnectionFailure.authenticationFailed,
            URLError(.userAuthenticationRequired),
            NSError(domain: NSURLErrorDomain, code: NSURLErrorUserAuthenticationRequired)
        ]
        for error in errors {
            XCTAssertEqual(MonitoringFailure.classify(error), .authentication)
        }
        let issue = MonitoringAttention.failed(.authentication)
        XCTAssertEqual(issue.summary, "认证失败")
        XCTAssertEqual(issue.action, .checkCredentials)
        XCTAssertEqual(issue.action?.title, "检查凭据")
    }

    func testFingerprintProblemsNeverOfferRetryOrImplicitTrust() {
        let changed = ConnectionError.hostKeyChanged(oldFingerprint: "old-secret", newFingerprint: "new-secret")
        XCTAssertEqual(MonitoringFailure.classify(changed), .hostKeyChanged)
        XCTAssertEqual(MonitoringFailure.classify(ConnectionError.hostKeyUntrusted), .hostKeyUntrusted)
        XCTAssertEqual(MonitoringFailure.classify(SSHValidationError.invalidHostKey), .hostKeyUntrusted)
        XCTAssertEqual(MonitoringFailure.classify(SSHValidationError.cannotSaveHostKey("path")), .hostKeyUntrusted)
        XCTAssertEqual(MonitoringFailure.classify(RemoteConnectionFailure.hostKeyRejected), .hostKeyUntrusted)
        for failure in [MonitoringFailure.hostKeyChanged, .hostKeyUntrusted] {
            let issue = MonitoringAttention.failed(failure)
            XCTAssertEqual(issue.action, .trustedHosts)
            XCTAssertEqual(issue.action?.title, "可信主机")
            XCTAssertFalse(issue.canRetry)
            XCTAssertFalse(failure.allowsAutomaticRetry)
        }
    }

    func testWrappedOpenSSHFailuresOnJumpHostsPreserveProtection() {
        let changed = SSHValidationError.hostKeyUnavailable(
            "WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!\nHost key verification failed."
        )
        XCTAssertEqual(MonitoringFailure.classify(changed), .hostKeyChanged)
        let denied = SSHValidationError.hostKeyUnavailable("user@jump: Permission denied (publickey).")
        XCTAssertEqual(MonitoringFailure.classify(denied), .authentication)
        for output in [
            "Too many authentication failures", "SOCKS5 authentication required",
            "proxy credential unavailable", "SOCKS5 credentials unavailable"
        ] {
            XCTAssertEqual(MonitoringFailure.classify(ConnectionError.commandFailed(output)), .authentication)
        }
        let truncated = ConnectionError.commandFailed("Offending ED25519 key in /private/known_hosts")
        XCTAssertEqual(MonitoringFailure.classify(truncated), .hostKeyChanged)
        let endpoint = ConnectionEndpoint(host: "jump.invalid", port: 22, username: "sensitive")
        var failure = ConnectionRouteFailure(
            hopIndex: 0, hopID: UUID(), endpoint: endpoint, stage: .trust,
            diagnosticCode: "SSH_ROUTE_TRUST", detail: "Host key verification failed."
        )
        XCTAssertEqual(MonitoringFailure.classify(failure), .hostKeyUntrusted)
        failure.stage = .authentication
        failure.detail = "sensitive"
        XCTAssertEqual(MonitoringFailure.classify(failure), .authentication)
    }

    func testCancellationDoesNotCreateAFailure() {
        XCTAssertNil(MonitoringFailure.classify(CancellationError()))
        XCTAssertNil(MonitoringFailure.classify(ConnectionError.cancelled))
        XCTAssertNil(MonitoringFailure.classify(URLError(.cancelled)))
        XCTAssertNil(MonitoringFailure.classify(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)))
    }

    func testOrdinaryFailuresAreRetryableWithoutLeakingRawDetails() throws {
        let secret = "sensitive-user@example.invalid password=sensitive\n/private/key/path SHA256:secret"
        let cases: [(Error, MonitoringFailure)] = [
            (ConnectionError.dnsFailed, .network),
            (ConnectionError.connectionRefused, .network),
            (ConnectionError.networkUnreachable, .network),
            (SSHValidationError.hostKeyUnavailable(secret), .network),
            (ConnectionError.timeout, .timeout),
            (ConnectionError.queueTimeout, .timeout),
            (URLError(.timedOut), .timeout),
            (NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost), .network),
            (ConnectionError.commandFailed(secret), .collection),
            (ConnectionError.incompatibleMonitor(secret), .collection),
            (ConnectionError.outputLimitExceeded, .collection),
            (MonitoringError.commandFailed(secret), .collection),
            (MonitoringError.invalidResponse(secret), .invalidResponse),
            (NSError(domain: secret, code: 1, userInfo: [NSLocalizedDescriptionKey: secret]), .collection)
        ]
        for (error, expected) in cases {
            let failure = try XCTUnwrap(MonitoringFailure.classify(error))
            XCTAssertEqual(failure, expected)
            XCTAssertTrue(failure.allowsAutomaticRetry)
            let issue = MonitoringAttention.failed(failure)
            XCTAssertTrue(issue.needsAttention)
            XCTAssertTrue(issue.canRetry)
            XCTAssertEqual(issue.action, .retry)
            XCTAssertEqual(issue.action?.title, "重试")
            XCTAssertFalse(issue.summary.isEmpty)
            for token in ["sensitive", "example.invalid", "password", "/private", "SHA256:", "\n"] {
                XCTAssertFalse(issue.summary.contains(token))
            }
        }
    }

    func testWaitingIsDistinctFromHealthyAndBothCanBecomeStale() {
        for hasSample in [false, true] {
            let fresh = MonitoringAttention.resolve(
                monitoringEnabled: true, failure: nil, hasSample: hasSample, isStale: false
            )
            XCTAssertEqual(fresh, hasSample ? .healthy : .waiting)
            XCTAssertFalse(fresh.needsAttention)
            XCTAssertFalse(fresh.canRetry)
            XCTAssertNil(fresh.action)
            let stale = MonitoringAttention.resolve(
                monitoringEnabled: true, failure: nil, hasSample: hasSample, isStale: true
            )
            XCTAssertEqual(stale, .stale)
            XCTAssertTrue(stale.needsAttention)
            XCTAssertTrue(stale.canRetry)
            XCTAssertEqual(stale.action, .retry)
        }
    }

    func testFailuresTakePrecedenceOverStalenessAndPauseExcludesAllHosts() {
        let failures: [MonitoringFailure] = [
            .authentication, .hostKeyChanged, .hostKeyUntrusted, .timeout, .network, .collection, .invalidResponse
        ]
        for failure in failures {
            for hasSample in [false, true] {
                for isStale in [false, true] {
                    let issue = MonitoringAttention.resolve(
                        monitoringEnabled: true, failure: failure, hasSample: hasSample, isStale: isStale
                    )
                    XCTAssertEqual(issue, .failed(failure))
                    XCTAssertTrue(issue.needsAttention)
                    XCTAssertEqual(issue.canRetry, failure.allowsAutomaticRetry)
                    let paused = MonitoringAttention.resolve(
                        monitoringEnabled: false, failure: failure, hasSample: hasSample, isStale: isStale
                    )
                    XCTAssertEqual(paused, .paused)
                    XCTAssertFalse(paused.needsAttention)
                    XCTAssertFalse(paused.canRetry)
                    XCTAssertNil(paused.action)
                }
            }
        }
    }

    func testOrdinaryFailureDoesNotReenableRetriesAfterAProtectedFailure() {
        for protected in [MonitoringFailure.authentication, .hostKeyChanged, .hostKeyUntrusted] {
            XCTAssertFalse(protected.allowsAutomaticRetry)
            XCTAssertFalse(MonitoringAttention.failed(protected).canRetry)
            for ordinary in [MonitoringFailure.network, .timeout, .collection, .invalidResponse] {
                XCTAssertEqual(ordinary.preservingProtection(over: protected), protected)
                XCTAssertEqual(protected.preservingProtection(over: ordinary), protected)
                XCTAssertEqual(ordinary.preservingProtection(over: nil), ordinary)
            }
        }
    }
}
