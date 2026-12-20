@_spi(ServerDash) @preconcurrency import Citadel
import Foundation
import NIOCore
import os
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

    func testSuccessfulAuthenticationTransfersOwnershipWithoutClosing() async throws {
        let channel = HeldHandshakeChannel()
        defer { channel.release() }
        channel.authentication.succeed(())
        try await channel.authenticate(onFailure: { XCTFail("Successful authentication was retired") })
        XCTAssertEqual(channel.closeRequests, 0)
    }

    func testAlreadyClosedTransportPreservesOriginalAuthenticationError() async {
        let channel = HeldHandshakeChannel()
        channel.authentication.fail(SSHClientError.allAuthenticationOptionsFailed)
        channel.release()
        do {
            try await channel.authenticate()
            XCTFail("Failed handshake returned a session")
        } catch {
            XCTAssertEqual(CitadelRemoteConnectionEngine.map(error), .authenticationFailed)
        }
        XCTAssertEqual(channel.closeRequests, 1)
    }

    func testCancellationDuringCloseCannotReleaseASlotOrReplaceTheHandshakeError() async throws {
        let channel = HeldHandshakeChannel()
        defer { channel.release() }
        let task = Task {
            defer { XCTAssertTrue(channel.released) }
            try await channel.authenticate()
        }
        channel.authentication.fail(SSHClientError.allAuthenticationOptionsFailed)
        for _ in 0..<200 where channel.closeRequests == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(channel.closeRequests, 1)
        task.cancel()
        await Task.yield()
        channel.release()
        do {
            try await task.value
            XCTFail("Failed authentication unexpectedly succeeded")
        } catch {
            XCTAssertEqual(CitadelRemoteConnectionEngine.map(error), .authenticationFailed)
        }
        XCTAssertEqual(channel.closeRequests, 1)
    }

    @MainActor
    func testAuthenticationTimeoutRetiresPromptBeforeCloseCanComplete() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("held-trust-\(UUID())")
        defer { try? FileManager.default.removeItem(at: url) }
        let broker = MobileHostTrustBroker(store: TrustedHostFileStore(knownHostsURL: url))
        let validator = MobileHostKeyValidation { key in
            try await broker.evaluate(key, requestID: UUID(), interactive: true, isCurrent: { true })
        }
        defer { validator.cancel() }
        let key = RemoteHostKeyPresentation(host: "held.example.test", port: 22,
                                            algorithm: "ssh-ed25519", keyBlob: Data("test".utf8))
        validator.validate(key) { result in
            if case .success = result { XCTFail("An expired validation was accepted") }
        }
        for _ in 0..<200 where broker.pending == nil { try await Task.sleep(for: .milliseconds(5)) }
        let prompt = try XCTUnwrap(broker.pending)
        let channel = HeldHandshakeChannel()
        defer { channel.release() }
        let handshake = Task { try await channel.authenticate(onFailure: { validator.cancel() }) }
        channel.authentication.fail(AuthenticationTimeout())
        for _ in 0..<200 where channel.closeRequests == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(channel.closeRequests, 1)
        XCTAssertFalse(channel.released)
        broker.respond(.trustAndStore, requestID: prompt.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(broker.pending)
        channel.release()
        do {
            try await handshake.value
            XCTFail("Timed-out handshake returned a session")
        } catch {
            XCTAssertTrue(error is AuthenticationTimeout)
        }
    }
}

/// Separate the close request from closeFuture completion without sockets,
/// credentials or an SSH peer. Both futures run on Citadel's usual NIO group.
final class HeldHandshakeChannel: Sendable {
    private struct State: Sendable {
        var closeRequests = 0
        var released = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let settings: SSHClientSettings
    let authentication: EventLoopPromise<Void>
    private let closed: EventLoopPromise<Void>

    init() {
        settings = SSHClientSettings(
            host: "in-memory.example.test",
            authenticationMethod: { fatalError("No SSH credentials in this fixture") },
            hostKeyValidator: .trustedKeys([])
        )
        let loop = settings.group.next()
        authentication = loop.makePromise(of: Void.self)
        closed = loop.makePromise(of: Void.self)
    }

    var closeRequests: Int { state.withLock { $0.closeRequests } }
    var released: Bool { state.withLock { $0.released } }

    func authenticate(onFailure: (@Sendable () -> Void)? = nil) async throws {
        var settings = self.settings
        settings.onAuthenticationFailure = onFailure
        try await settings.awaitAuthentication(
            authentication.futureResult,
            close: { self.state.withLock { $0.closeRequests += 1 } },
            closeFuture: closed.futureResult
        )
    }

    func release() {
        let first = state.withLock { state in
            guard !state.released else { return false }
            state.released = true
            return true
        }
        guard first else { return }
        // As in a real pipeline, tearing down the handler also releases
        // a still-pending authentication promise on cancellation.
        authentication.fail(ChannelError.eof)
        closed.succeed(())
    }
}
