import Security
import XCTest
@testable import ServerDash

final class MonitoringProcessFailureTests: XCTestCase {
    func testMonitoringPreservesKeychainStatusUntilClassification() {
        XCTAssertNoThrow(try MonitoringFailure.requireStoredPassword(status: errSecSuccess))
        XCTAssertThrowsError(try MonitoringFailure.requireStoredPassword(status: errSecItemNotFound)) { error in
            XCTAssertEqual(error as? ConnectionError, .credentialMissing)
        }
        for code in [errSecInteractionRequired, errSecInteractionNotAllowed, errSecNotAvailable,
                     errSecAuthFailed, errSecUserCanceled] {
            XCTAssertThrowsError(try MonitoringFailure.requireStoredPassword(status: code)) { error in
                guard case KeychainError.unexpectedStatus(let status) = error else {
                    return XCTFail("Expected the original local status")
                }
                XCTAssertEqual(status, code)
            }
        }
    }

    func testLocalCredentialAccessIsDistinctFromRejectedSSHAuthentication() throws {
        for status in [errSecInteractionNotAllowed, errSecNotAvailable, errSecAuthFailed] {
            let failure = try XCTUnwrap(MonitoringFailure.classify(KeychainError.unexpectedStatus(status)))
            XCTAssertEqual(failure.summary, "钥匙串暂不可用")
            XCTAssertEqual(failure.action, .checkCredentials)
            XCTAssertFalse(failure.allowsAutomaticRetry)
        }
        let cancelled = try XCTUnwrap(MonitoringFailure.classify(KeychainError.unexpectedStatus(errSecUserCanceled)))
        XCTAssertEqual(cancelled.summary, "已取消钥匙串访问")
        XCTAssertFalse(cancelled.allowsAutomaticRetry)
        XCTAssertEqual(cancelled.action, .checkCredentials)
        XCTAssertEqual(MonitoringFailure.classify(ConnectionError.authenticationFailed)?.summary, "认证失败")
    }

    func testRemoteCommandExitDoesNotReclassifyScriptOutputAsLoginFailure() async throws {
        for status: Int32 in [1, 2, 126, 127] {
            let failure = try await monitorFailure(
                status: status,
                stderr: "cat: /proc/x: Permission denied\nunknown passphrase format",
                stdout: "Host key verification failed."
            )
            XCTAssertEqual(failure, .collection)
            XCTAssertTrue(failure.allowsAutomaticRetry)
        }
    }

    func testOpenSSHFailureProtectsAuthenticationAndTrustWithoutParsingRemoteStdout() async throws {
        for (message, expected) in [
            ("example@server.invalid: Permission denied (publickey,password).", MonitoringFailure.authentication),
            ("Received disconnect: Too many authentication failures", .authentication),
            ("Load key \"test\": incorrect passphrase supplied to decrypt private key", .authentication),
            ("Host key verification failed.", .hostKeyUntrusted),
            ("cat: /proc/x: Permission denied", .collection),
            ("WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!", .hostKeyChanged),
            ("ssh: connect to host server.invalid port 22: Connection refused", .network)
        ] {
            let failure = try await monitorFailure(
                status: 255, stderr: message,
                stdout: "ssh: Could not resolve hostname test.invalid\nPermission denied (publickey)."
            )
            XCTAssertEqual(failure, expected)
            XCTAssertEqual(failure.allowsAutomaticRetry, expected == .network || expected == .collection)
        }
    }

    /// Exercise the production exit-status handling with fixed local output.
    /// No SSH program, credentials, host or production trust file are involved.
    private func monitorFailure(status: Int32, stderr: String, stdout: String) async throws -> MonitoringFailure {
        let request = ProcessRunRequest(
            executable: "/bin/sh",
            arguments: ["-c", #"printf '%s\n' "$1" >&2; printf '%s\n' "$2"; exit "$3""#,
                        "fixture", stderr, stdout, String(status)],
            environment: [:], totalTimeout: 5, module: .monitoring
        )
        do {
            _ = try await ConnectionProcessController().run(request)
            XCTFail("Expected a failing command")
            throw ConnectionError.cancelled
        } catch {
            return try XCTUnwrap(MonitoringFailure.classify(error))
        }
    }
}
