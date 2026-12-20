@preconcurrency import Citadel
import Foundation
import XCTest
@testable import ServerDashMobile

final class MobileMonitorAdapterTests: XCTestCase {
    func testTypedAuthenticationFailuresAreProtectedButHandshakeTimeoutIsRetryable() {
        let errors: [SSHClientError] = [
            .unsupportedPasswordAuthentication,
            .unsupportedPrivateKeyAuthentication,
            .unsupportedHostBasedAuthentication,
            .allAuthenticationOptionsFailed
        ]
        for error in errors {
            let mapped = CitadelRemoteConnectionEngine.map(error)
            XCTAssertEqual(MobileMonitoringFailure.classify(mapped), .authentication)
        }
        let timeout = CitadelRemoteConnectionEngine.map(AuthenticationTimeout())
        XCTAssertEqual(MobileMonitoringFailure.classify(timeout), .timeout)
        XCTAssertFalse(MobileMonitoringFailure.classify(timeout).requiresManualAction)
    }

    func testLocalizedErrorTextCannotImpersonateHostKeyOrCredentialFailure() {
        for text in ["host key", "host key changed", "authentication failed", "timeout", "timed out"] {
            let error = NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
            let mapped = CitadelRemoteConnectionEngine.map(error)
            XCTAssertEqual(mapped, .transport(text))
            XCTAssertFalse(MobileMonitoringFailure.classify(mapped).requiresManualAction)
        }
    }

    func testInvalidEndpointDoesNotImplyMissingCredentials() async {
        let config = ServerConnectionConfig(
            id: UUID(), credentialID: UUID(), name: "Fixture", host: " ", port: 22,
            username: "tester", authentication: .password, privateKeyPath: ""
        )
        do {
            _ = try await CitadelRemoteConnectionEngine().connect(config) { _ in
                XCTFail("Invalid configuration reached host-key negotiation")
                return .reject
            }
            XCTFail("Invalid configuration connected")
        } catch {
            XCTAssertEqual(error as? ConnectionRouteError, .invalidEndpoint("服务器"))
            XCTAssertFalse(MobileMonitoringFailure.classify(error).requiresManualAction)
        }
    }
}
