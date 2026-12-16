import XCTest
@testable import ServerDash

@MainActor
private final class MonitoringTrustWriteSpy {
    private(set) var calls: [(probe: SSHHostKeyProbe, replacing: Bool)] = []

    func record(_ probe: SSHHostKeyProbe, replacing: Bool) {
        calls.append((probe, replacing))
    }
}

@MainActor
final class MonitoringNoninteractiveTrustTests: XCTestCase {
    func testLegacyAliasAndHashedEntriesCannotProveAChangedFingerprint() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = TrustedHostFileStore(knownHostsURL: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let target = config("legacy.invalid")
        let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
        // Synthetic, deterministic OpenSSH hash for legacy.invalid.
        let hashed = "|1|AAECAwQFBgcICQoLDA0ODxAREhM=|XsqBH27miVpqaB1tqlL/8Iw45TQ="
        for alias in ["[legacy.invalid]:22", hashed] {
            let contents = "\(alias) \(key)\n"
            try contents.write(to: url, atomically: true, encoding: .utf8)
            let stored = try XCTUnwrap(store.existingFingerprint(host: target.host, port: target.port))
            XCTAssertFalse(store.hasUsableHostName(host: target.host, port: target.port))
            let writes = MonitoringTrustWriteSpy()
            let coordinator = backgroundCoordinator(writes: writes) { config, forceScan in
                try await store.inspect(config, forceScan: forceScan) { _, _, _ in
                    XCTFail("The fixture already provides a matching key")
                    throw SSHValidationError.invalidHostKey
                }
            }
            try await coordinator.authorize(target, source: .monitoring, interactive: false)
            XCTAssertTrue(writes.calls.isEmpty)
            XCTAssertNil(coordinator.current)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), contents)
            func classify(_ text: String) -> ConnectionError {
                ConnectionError.classify(text, host: target.host, port: target.port, trustedHostStore: store)
            }
            XCTAssertEqual(classify("Host key verification failed."), .hostKeyUntrusted)
            XCTAssertEqual(ConnectionError.classify(
                "Host key verification failed. \(stored)",
                host: target.host, port: target.port, trustedHostStore: store, monitoring: true
            ), .hostKeyUntrusted)
            XCTAssertEqual(
                classify("Host key verification failed. SHA256:other"),
                .hostKeyChanged(oldFingerprint: stored, newFingerprint: "SHA256:other")
            )
            XCTAssertEqual(
                classify("WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!"),
                .hostKeyChanged(oldFingerprint: stored, newFingerprint: nil)
            )
        }
    }

    func testUnknownHostsCannotQueuePromptsOrBlockTheNextTrustedHost() async throws {
        let writes = MonitoringTrustWriteSpy()
        let trusted = config("trusted.invalid")
        let coordinator = backgroundCoordinator(writes: writes) { config, forceScan in
            XCTAssertFalse(forceScan)
            let probe = Self.probe(for: config)
            return config.id == trusted.id ? .trusted(probe) : .unknown(probe)
        }

        for index in 0..<6 {
            do {
                try await coordinator.authorize(
                    config("unknown-\(index).invalid"), source: .monitoring, interactive: false
                )
                XCTFail("An unknown key must block the connection")
            } catch {
                XCTAssertEqual(error as? ConnectionError, .hostKeyUntrusted)
                XCTAssertEqual(MonitoringFailure.classify(error), .hostKeyUntrusted)
            }
        }
        try await coordinator.authorize(trusted, source: .monitoring, interactive: false)
        XCTAssertNil(coordinator.current)
        XCTAssertEqual(coordinator.queuedCount, 0)
        XCTAssertTrue(writes.calls.isEmpty)
    }

    func testChangedFingerprintsFailClosedForTargetsAndJumpHostsEvenOnRescan() async {
        let writes = MonitoringTrustWriteSpy()
        let target = config("changed.invalid")
        let probe = Self.probe(for: target)
        for source in [HostTrustSource.monitoring, .connectionRoute] {
            for rescan in [false, true] {
                let coordinator = backgroundCoordinator(writes: writes) { _, forceScan in
                    XCTAssertEqual(forceScan, rescan)
                    return .changed(oldFingerprint: "SHA256:previous", probe: probe)
                }
                do {
                    try await coordinator.authorize(
                        target, source: source, forceScan: rescan, interactive: false
                    )
                    XCTFail("A changed key must block the connection")
                } catch {
                    XCTAssertEqual(error as? ConnectionError, .hostKeyChanged(
                        oldFingerprint: "SHA256:previous", newFingerprint: probe.fingerprint
                    ))
                    XCTAssertEqual(MonitoringFailure.classify(error), .hostKeyChanged)
                }
                XCTAssertNil(coordinator.current)
                XCTAssertEqual(coordinator.queuedCount, 0)
                XCTAssertTrue(writes.calls.isEmpty)
            }
        }
    }

    func testExplicitCheckRequiresConsentBeforeReplacingTrust() async throws {
        let writes = MonitoringTrustWriteSpy()
        let target = config("explicit.invalid")
        let probe = Self.probe(for: target)
        let coordinator = HostTrustCoordinator(
            inspector: { _, _ in .changed(oldFingerprint: "SHA256:previous", probe: probe) },
            truster: { probe, replacing in await writes.record(probe, replacing: replacing) }
        )
        let operation = Task { @MainActor in
            try await coordinator.authorize(target, source: .monitoring)
        }
        defer { operation.cancel() }
        let request = try await waitForRequest(in: coordinator)
        XCTAssertEqual(request.serverID, target.id)
        XCTAssertEqual(request.probe, probe)
        XCTAssertTrue(request.replacing)
        XCTAssertTrue(writes.calls.isEmpty)

        _ = try await coordinator.accept(request.id)
        try await operation.value
        XCTAssertEqual(writes.calls.count, 1)
        XCTAssertEqual(writes.calls.first?.probe, probe)
        XCTAssertEqual(writes.calls.first?.replacing, true)
        XCTAssertNil(coordinator.current)
        XCTAssertEqual(coordinator.queuedCount, 0)
    }

    func testBackgroundCheckDoesNotJoinOrResolveAnExistingPrompt() async throws {
        let writes = MonitoringTrustWriteSpy()
        let target = config("pending.invalid")
        let coordinator = HostTrustCoordinator(
            inspector: { config, _ in .unknown(Self.probe(for: config)) },
            truster: { probe, replacing in await writes.record(probe, replacing: replacing) }
        )
        let explicit = Task { @MainActor in
            try await coordinator.authorize(target, source: .sshTest)
        }
        defer { explicit.cancel() }
        let request = try await waitForRequest(in: coordinator)

        let background = Task { @MainActor in
            try await coordinator.authorize(target, source: .monitoring, forceScan: true, interactive: false)
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(2))
            background.cancel()
        }
        defer { timeout.cancel() }
        do {
            try await background.value
            XCTFail("A pending prompt cannot authorize background monitoring")
        } catch {
            XCTAssertEqual(error as? ConnectionError, .hostKeyUntrusted)
        }
        XCTAssertEqual(coordinator.queuedCount, 1)
        XCTAssertEqual(coordinator.current?.id, request.id)
        coordinator.reject(request.id)
        do {
            try await explicit.value
            XCTFail("Rejection must leave the host untrusted")
        } catch {
            XCTAssertEqual(error as? ConnectionError, .cancelled)
            XCTAssertNil(MonitoringFailure.classify(error))
        }
        XCTAssertTrue(writes.calls.isEmpty)
        XCTAssertNil(coordinator.current)
        XCTAssertEqual(coordinator.queuedCount, 0)
    }

    private func waitForRequest(in coordinator: HostTrustCoordinator) async throws -> HostTrustRequest {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while coordinator.current == nil, clock.now < deadline { await Task.yield() }
        return try XCTUnwrap(coordinator.current)
    }

    private func backgroundCoordinator(
        writes: MonitoringTrustWriteSpy,
        inspector: @escaping HostTrustCoordinator.Inspector
    ) -> HostTrustCoordinator {
        let coordinator = HostTrustCoordinator(
            inspector: inspector,
            truster: { probe, replacing in await writes.record(probe, replacing: replacing) }
        )
        // A regression must fail the test immediately instead of waiting for a
        // prompt that no user can answer on CI.
        coordinator.currentDidChange = { [weak coordinator] request in
            guard let request else { return }
            XCTFail("A noninteractive check entered the trust queue")
            coordinator?.reject(request.id)
        }
        return coordinator
    }

    private func config(_ host: String) -> ServerConnectionConfig {
        ServerConnectionConfig(
            id: UUID(), credentialID: UUID(), name: "Test", host: host,
            port: 22, username: "tester", authentication: .privateKey,
            privateKeyPath: "", connectTimeout: 8
        )
    }

    private nonisolated static func probe(for config: ServerConnectionConfig) -> SSHHostKeyProbe {
        SSHHostKeyProbe(
            host: config.host, port: config.port, algorithm: "ED25519",
            fingerprint: "SHA256:presented", keyLine: "\(config.host) ssh-ed25519 AAAA"
        )
    }
}
