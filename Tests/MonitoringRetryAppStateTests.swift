import Combine
import SwiftData
import XCTest
@testable import ServerDash

#if DEBUG
@MainActor
final class MonitoringRetryAppStateTests: XCTestCase {
    func testRetryFreezesScopeDeduplicatesAndRetainsLastGoodSampleUntilSuccess() async throws {
        let first = server(), outside = server(), paused = server(enabled: false), healthy = server()
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: [first, outside, paused, healthy])
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        let previous = sample(1, cpu: 12)
        app.applyValidatedSnapshot(previous, to: first)
        probe.results[first.id] = .failure(.timeout)
        probe.results[outside.id] = .failure(.connectionRefused)
        probe.results[paused.id] = .failure(.networkUnreachable)
        probe.results[healthy.id] = .success(sample(1))
        await app.refreshAll([first, outside, paused, healthy])
        XCTAssertEqual(app.attentionClock.attentionIDs, [first.id, outside.id])
        XCTAssertEqual(app.attentionClock.attention(for: paused.id), .paused)
        let empty = await app.retryMonitoring(serverIDs: [])
        XCTAssertTrue(empty.isEmpty)

        probe.hold.insert(first.id)
        let selected = [first.id, first.id, paused.id, healthy.id, UUID()]
        let retry = Task { await app.retryMonitoring(serverIDs: selected) }
        try await wait { probe.isWaiting(first.id) }
        app.select(outside)
        XCTAssertEqual(app.attentionClock.attention(for: first.id), .failed(.timeout))
        XCTAssertEqual(app.attentionClock.busyAttentionIDs, [first.id])
        XCTAssertEqual(app.snapshot(for: first), previous)
        XCTAssertEqual(first.lastSuccessfulMonitorAt, previous.capturedAt)

        let duplicate = await app.retryMonitoring(serverIDs: [first.id])
        XCTAssertTrue(duplicate.isEmpty)
        XCTAssertTrue(app.isRefreshing(first))
        XCTAssertEqual(probe.ids, [first.id, outside.id, paused.id, healthy.id, first.id])
        let fresh = sample(2, cpu: 83)
        probe.finish(first.id, with: .success(fresh))
        let results = await retry.value
        XCTAssertEqual(results, [first.id: true])
        XCTAssertEqual(app.attentionClock.attentionIDs, [outside.id])
        XCTAssertTrue(app.attentionClock.busyAttentionIDs.isEmpty)
        XCTAssertEqual(app.snapshot(for: first).cpuUsage, 83)
        XCTAssertEqual(first.lastSuccessfulMonitorAt, fresh.capturedAt)
        XCTAssertEqual(app.history(for: first).map(\.date), [previous.capturedAt, fresh.capturedAt])
        XCTAssertNil(app.runtime(for: first).renderState.monitoringFailure)
    }

    func testGlobalCommandsSkipProtectedHostsAndExplicitRepairRequiresAValidSample() async {
        let auth = server(), changed = server(), unknown = server(), transient = server(), paused = server(enabled: false)
        let hosts = [auth, changed, unknown, transient, paused]
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: hosts)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        probe.results[auth.id] = .failure(.authenticationFailed)
        probe.results[changed.id] = .failure(.hostKeyChanged(oldFingerprint: "old-private", newFingerprint: "new-private"))
        probe.results[unknown.id] = .failure(.hostKeyUntrusted)
        probe.results[transient.id] = .failure(.commandFailed("alice@example.invalid /Users/alice/key token=secret"))
        probe.results[paused.id] = .failure(.timeout)
        await app.refreshAll(hosts)
        XCTAssertEqual(app.attentionClock.attentionIDs, [auth.id, changed.id, unknown.id, transient.id])
        XCTAssertEqual(app.attentionClock.retryableIDs, [transient.id])
        XCTAssertEqual(app.attentionClock.attention(for: changed.id), .failed(.hostKeyChanged))
        for host in hosts {
            let state = app.runtime(for: host).renderState
            let displayed = [state.error, state.diagnostics].compactMap { $0 }.joined()
                + app.eventLog.events(for: host.id).map(\.message).joined()
            for forbidden in ["alice", "example.invalid", "secret", "/Users/", "old-private", "new-private"] {
                XCTAssertFalse(displayed.contains(forbidden))
            }
        }

        probe.ids.removeAll()
        let filtered = await app.retryMonitoring(serverIDs: hosts.map(\.id))
        XCTAssertEqual(filtered, [transient.id: false])
        await app.refreshAll(hosts, failedOnly: true)
        await app.refreshAll(hosts)
        XCTAssertEqual(probe.ids, [transient.id, transient.id, transient.id, paused.id])
        XCTAssertNil(app.pendingTrust)
        XCTAssertFalse(paused.enableDashboardMonitor)

        probe.results[auth.id] = .failure(.networkUnreachable)
        await app.refresh(auth)
        XCTAssertEqual(app.attentionClock.attention(for: auth.id), .failed(.authentication))
        probe.results[auth.id] = .success(.empty)
        await app.refresh(auth)
        XCTAssertEqual(app.attentionClock.attention(for: auth.id), .failed(.authentication))
        probe.results[auth.id] = .success(sample(3))
        await app.refresh(auth)
        XCTAssertEqual(app.attentionClock.attention(for: auth.id), .healthy)
        XCTAssertEqual(app.attentionClock.attentionIDs, [changed.id, unknown.id, transient.id])
        XCTAssertTrue(probe.interactive.dropLast(3).allSatisfy { !$0 })
        XCTAssertEqual(Array(probe.interactive.suffix(3)), [true, true, true])
    }

    func testBulkTrustCheckNeverPromptsAndRejectingASingleCheckPreservesProtection() async throws {
        let host = server()
        let config = host.connectionConfig
        let probe = RetryAppProbe()
        let key = SSHHostKeyProbe(
            host: config.host, port: 22, algorithm: "ssh-ed25519",
            fingerprint: "test-new-fingerprint", keyLine: "fixture"
        )
        let trust = HostTrustCoordinator(
            inspector: { _, _ in .changed(oldFingerprint: "test-old-fingerprint", probe: key) },
            truster: { _, _ in XCTFail("Rejected fingerprints must never be persisted.") }
        )
        let app = await makeApp(probe, servers: [host], trust: trust)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        var interactiveChecks: [Bool] = []
        app.testMonitoringCollector = { id, _, interactive in
            XCTAssertEqual(id, config.id)
            interactiveChecks.append(interactive)
            try await trust.authorize(config, source: .monitoring, interactive: interactive)
            XCTFail("An unconfirmed changed key must not be used for collection.")
            throw CancellationError()
        }
        let bulk = Task { await app.refreshAll([host]) }
        try await wait { app.pendingTrust != nil || app.attentionClock.attentionIDs.contains(host.id) }
        if let prompt = app.pendingTrust {
            XCTFail("A global refresh must not prompt for trust.")
            app.cancelTrust(prompt.id)
        }
        await bulk.value
        XCTAssertEqual(trust.queuedCount, 0)
        XCTAssertEqual(app.attentionClock.attention(for: host.id), .failed(.hostKeyChanged))
        XCTAssertFalse(app.isRefreshing(host))
        let single = Task { await app.refresh(host) }
        try await wait { app.pendingTrust != nil }
        let prompt = try XCTUnwrap(app.pendingTrust)
        XCTAssertTrue(prompt.replacing)
        app.cancelTrust(prompt.id)
        await single.value
        let retry = await app.retryMonitoring(serverIDs: [host.id])
        XCTAssertTrue(retry.isEmpty)
        XCTAssertEqual(interactiveChecks, [false, true])
        XCTAssertNil(app.pendingTrust)
        XCTAssertEqual(trust.queuedCount, 0)
        XCTAssertFalse(app.isRefreshing(host))
        XCTAssertEqual(app.attentionClock.attention(for: host.id), .failed(.hostKeyChanged))
    }

    func testStaleWithoutFailureIsEligibleForFilteredRetryButNotTheLegacyFailureCommand() async throws {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let host = server()
        let probe = RetryAppProbe()
        probe.results[host.id] = .failure(.cancelled)
        let app = await makeApp(probe, servers: [host], clock: clock, interval: 5)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        clock.advance(by: 60)
        app.attentionClock.tick()
        XCTAssertTrue(app.isStale(host))
        await app.refreshAll([host], failedOnly: true)
        try await wait { !probe.origins.isEmpty && !app.isRefreshing(host) }
        XCTAssertTrue(probe.origins.allSatisfy { $0 == .automatic })
        XCTAssertEqual(app.attentionClock.attention(for: host.id), .stale)
        XCTAssertEqual(app.status(for: host), .unknown)
        clock.advance(by: 1)
        probe.results[host.id] = .success(sample(61))
        let result = await app.retryMonitoring(serverIDs: [host.id])
        XCTAssertEqual(result, [host.id: true])
        XCTAssertEqual(probe.origins.last, .manual)
        XCTAssertTrue(probe.interactive.allSatisfy { !$0 })
        XCTAssertEqual(app.attentionClock.attention(for: host.id), .healthy)
        host.enableDashboardMonitor = false
        await app.reconcileMonitoringMembership()
    }

    func testValidatedEditorSampleReleasesProtectedHostAndResumesAutomaticScheduling() async throws {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let host = server(enabled: false)
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: [host], clock: clock, interval: 5)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        probe.results[host.id] = .failure(.credentialMissing)
        await app.refresh(host)
        host.enableDashboardMonitor = true
        await app.reconcileMonitoringMembership()
        clock.advance(by: 3_600)
        await app.reconcileMonitoringMembership()
        XCTAssertEqual(app.attentionClock.attention(for: host.id), .failed(.authentication))
        XCTAssertEqual(probe.origins, [.manual])

        probe.results[host.id] = .success(sample(4, cpu: 92))
        app.applyValidatedSnapshot(.empty, to: host)
        XCTAssertEqual(app.attentionClock.attention(for: host.id), .failed(.authentication))
        app.applyValidatedSnapshot(sample(3), to: host)
        XCTAssertEqual(app.attentionClock.attention(for: host.id), .healthy)
        await app.reconcileMonitoringMembership()
        clock.advance(by: 5)
        await app.reconcileMonitoringMembership()
        try await wait { probe.origins.count == 2 && !app.isRefreshing(host) }
        XCTAssertEqual(probe.origins, [.manual, .automatic])
        XCTAssertEqual(app.snapshot(for: host).cpuUsage, 92)
        host.enableDashboardMonitor = false
        await app.reconcileMonitoringMembership()
    }

    func testRecoveryWhileWaitingForDispatchIsSkippedInTheDashboardSummary() async throws {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let host = server()
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: [host], clock: clock)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        probe.results[host.id] = .failure(.timeout)
        await app.refresh(host)
        XCTAssertTrue(app.attentionClock.isRetryable(host.id))

        // Hold the limiter inside the last dispatch interval. A separate
        // successful check in the editor makes the queued retry unnecessary.
        let request = Task { await app.retryMonitoring(serverIDs: [host.id]) }
        defer { request.cancel() }
        try await wait { app.isRefreshing(host) }
        app.applyValidatedSnapshot(sample(3), to: host)
        await app.reconcileMonitoringMembership()
        clock.advance(by: 1)
        await app.reconcileMonitoringMembership()
        let results = await request.value
        XCTAssertTrue(results.isEmpty, "An unattempted retry must count as skipped")
        XCTAssertEqual(probe.ids, [host.id])
        XCTAssertEqual(app.attentionClock.attention(for: host.id), .healthy)
        XCTAssertFalse(app.isRefreshing(host))
    }

    func testQueuedRefreshCannotMoveToAnEditedConfiguration() async throws {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let first = server(), queued = server()
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: [first, queued], clock: clock)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        probe.results[first.id] = .success(sample(1))
        await app.refresh(first)
        // The clock is fixed inside the dispatch limiter's first interval.
        let request = Task { await app.refresh(queued) }
        defer { request.cancel() }
        try await wait { app.isRefreshing(queued) }
        queued.host = "192.0.2.21"
        app.cacheConfig(queued.connectionConfig)
        await app.reconcileMonitoringMembership()
        clock.advance(by: 1)
        await app.reconcileMonitoringMembership()
        await request.value
        XCTAssertEqual(probe.ids, [first.id])
        XCTAssertFalse(app.isRefreshing(queued))
        XCTAssertNil(queued.lastSuccessfulMonitorAt)
        probe.results[queued.id] = .success(sample(2))
        await app.refresh(queued)
        XCTAssertEqual(probe.ids, [first.id, queued.id])
        XCTAssertEqual(queued.lastSuccessfulMonitorAt, sample(2).capturedAt)
    }

    func testReconfigurationDiscardsLateResultWithoutResettingBusyStateOfReplacement() async throws {
        let host = server()
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: [host])
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        let previous = sample(1)
        app.applyValidatedSnapshot(previous, to: host)
        probe.hold.insert(host.id)
        let old = Task { await app.refresh(host) }
        try await wait { probe.isWaiting(host.id) }
        host.host = "192.0.2.20"
        app.cacheConfig(host.connectionConfig)
        await app.reconcileMonitoringMembership()
        await old.value
        let replacement = Task { await app.refresh(host) }
        try await wait { app.isRefreshing(host) }
        probe.finish(host.id, with: .success(sample(2, cpu: 77)))
        try await wait { probe.ids.count == 2 && probe.isWaiting(host.id) }
        XCTAssertTrue(app.isRefreshing(host))
        XCTAssertEqual(app.snapshot(for: host), previous)
        XCTAssertEqual(host.lastSuccessfulMonitorAt, previous.capturedAt)
        XCTAssertEqual(app.history(for: host).map(\.date), [previous.capturedAt])
        probe.finish(host.id, with: .failure(.timeout))
        await replacement.value
        XCTAssertEqual(app.attentionClock.attention(for: host.id), .failed(.timeout))
        XCTAssertFalse(app.isRefreshing(host))
    }

    func testCredentialRotationWithSameReferenceInvalidatesOnlyItsOwnRequests() async throws {
        let changed = server(), unaffected = server()
        let identity = UUID()
        changed.identityID = identity
        unaffected.identityID = UUID()
        let probe = RetryAppProbe()
        probe.hold = [changed.id, unaffected.id]
        let app = await makeApp(probe, servers: [changed, unaffected])
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        let old = Task { await app.refreshAll([changed, unaffected]) }
        try await wait { probe.isWaiting(changed.id) && probe.isWaiting(unaffected.id) }
        app.applyResolvedConfigs(app.configs, changedIdentityIDs: [identity])
        await app.reconcileMonitoringMembership()
        XCTAssertFalse(app.isRefreshing(changed))
        XCTAssertTrue(app.isRefreshing(unaffected))
        probe.finish(changed.id, with: .failure(.credentialMissing))
        probe.finish(unaffected.id, with: .success(sample(1)))
        await old.value
        let next = Task { await app.refresh(changed) }
        try await wait { probe.isWaiting(changed.id) }
        XCTAssertNil(app.runtime(for: changed).renderState.monitoringFailure)
        XCTAssertEqual(app.attentionClock.attention(for: unaffected.id), .healthy)
        probe.finish(changed.id, with: .success(sample(2)))
        await next.value
        XCTAssertEqual(app.attentionClock.attention(for: changed.id), .healthy)
    }

    func testDeleteThenReaddSameIDRejectsOldErrorAndDoesNotReviveDeletedRecord() async throws {
        let original = server()
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: [original])
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        let id = original.id
        probe.hold.insert(id)
        let old = Task { await app.refresh(original) }
        try await wait { probe.isWaiting(id) }
        app.removeRuntimeData(for: id)
        await app.reconcileMonitoringMembership()
        await old.value
        XCTAssertNil(app.attentionClock.stateByID[id])
        XCTAssertNil(app.configs[id])
        _ = app.runtime(for: original)
        app.applyValidatedSnapshot(sample(4), to: original)
        await app.refresh(original)
        await app.reconcileMonitoringMembership()
        XCTAssertNil(app.attentionClock.stateByID[id])
        XCTAssertNil(original.lastSuccessfulMonitorAt)
        XCTAssertEqual(probe.ids, [id])

        let replacement = ServerRecord(id: id, name: "Replacement", host: "192.0.2.21", username: "fixture")
        app.initializeRuntime(for: replacement, synchronizeMonitoring: false)
        await app.reconcileMonitoringMembership()
        probe.finish(id, with: .failure(.authenticationFailed))
        let next = Task { await app.refresh(replacement) }
        try await wait { probe.ids.count == 2 && probe.isWaiting(id) }
        XCTAssertFalse(app.attentionClock.attentionIDs.contains(id))
        XCTAssertNil(app.runtime(for: replacement).renderState.monitoringFailure)
        XCTAssertNil(original.lastSuccessfulMonitorAt)
        probe.finish(id, with: .success(sample(5)))
        await next.value
        XCTAssertEqual(app.attentionClock.attention(for: id), .healthy)
        XCTAssertEqual(app.configs[id]?.host, replacement.host)
    }

    func testLocalOutageNeverCreatesRemoteFailureOrClearsExistingAttention() async throws {
        let host = server(), failed = server()
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: [host, failed])
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        probe.results[failed.id] = .failure(.timeout)
        await app.refresh(failed)
        probe.hold.insert(host.id)
        let active = Task { await app.refresh(host) }
        try await wait { probe.isWaiting(host.id) }
        app.setMonitoringNetworkAvailable(false)
        app.setMonitoringSleeping(true)
        probe.finish(host.id, with: .failure(.connectionRefused))
        await active.value
        try await wait { !app.isRefreshing(host) }
        XCTAssertEqual(app.status(for: host), .unknown)
        XCTAssertEqual(app.attentionClock.attentionIDs, [failed.id])
        let offline = await app.retryMonitoring(serverIDs: [failed.id])
        XCTAssertTrue(offline.isEmpty)
        app.setMonitoringNetworkAvailable(true)
        let sleeping = await app.retryMonitoring(serverIDs: [failed.id])
        XCTAssertTrue(sleeping.isEmpty)
        XCTAssertEqual(probe.ids, [failed.id, host.id])
        app.setMonitoringSleeping(false)
        await app.reconcileMonitoringMembership()
        XCTAssertEqual(app.attentionClock.attention(for: failed.id), .failed(.timeout))
        XCTAssertTrue(app.attentionClock.busyAttentionIDs.isEmpty)
    }

    func testGlobalRefreshCommandsAreInvalidatedOnlyWhenSuspensionChanges() async {
        let probe = RetryAppProbe()
        let host = server()
        let app = await makeApp(probe, servers: [host])
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        var publications = 0
        let observation = app.objectWillChange.sink { publications += 1 }
        defer { observation.cancel() }

        app.applyValidatedSnapshot(sample(1), to: host)
        XCTAssertEqual(publications, 0)
        app.setMonitoringNetworkAvailable(false)
        XCTAssertTrue(app.attentionClock.isSuspended)
        XCTAssertEqual(publications, 1)
        app.setMonitoringSleeping(true)
        app.setMonitoringNetworkAvailable(true)
        XCTAssertTrue(app.attentionClock.isSuspended)
        XCTAssertEqual(publications, 1)
        app.setMonitoringSleeping(false)
        XCTAssertFalse(app.attentionClock.isSuspended)
        XCTAssertEqual(publications, 2)
    }

    func testRapidReconnectDoesNotLetAnInterruptedSampleClearANewRequest() async throws {
        let host = server()
        let probe = RetryAppProbe()
        probe.hold.insert(host.id)
        let app = await makeApp(probe, servers: [host])
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        let old = Task { await app.refresh(host) }
        try await wait { probe.isWaiting(host.id) }
        app.setMonitoringNetworkAvailable(false)
        XCTAssertFalse(app.isRefreshing(host))
        app.setMonitoringNetworkAvailable(true)
        let replacement = Task { await app.refresh(host) }
        try await wait { app.isRefreshing(host) }
        probe.finish(host.id, with: .success(sample(1)))
        await old.value
        try await wait { probe.ids.count == 2 && probe.isWaiting(host.id) }
        XCTAssertTrue(app.isRefreshing(host))
        XCTAssertNil(host.lastSuccessfulMonitorAt)
        probe.finish(host.id, with: .success(sample(2)))
        await replacement.value
        XCTAssertEqual(host.lastSuccessfulMonitorAt, sample(2).capturedAt)
        XCTAssertFalse(app.isRefreshing(host))
    }

    private func makeApp(
        _ probe: RetryAppProbe,
        servers: [ServerRecord],
        clock: any MonitoringClock = SystemMonitoringClock(),
        interval: TimeInterval = 0,
        trust: HostTrustCoordinator? = nil
    ) async -> AppState {
        let app = AppState(
            trustCoordinator: trust ?? HostTrustCoordinator(
                inspector: { _, _ in XCTFail("Fixture must not inspect a real host."); throw CancellationError() },
                truster: { _, _ in XCTFail("A monitor retry must never trust a host automatically.") }
            ),
            monitoringClock: clock,
            terminalRegistry: TerminalSessionRegistry(attachProcess: false),
            fileServicesEnabled: false,
            initialRefreshInterval: interval,
            observeNetwork: false
        )
        app.testMonitoringCollector = { try await probe.collect($0, origin: $1, interactive: $2) }
        for server in servers { app.initializeRuntime(for: server, synchronizeMonitoring: false) }
        await app.reconcileMonitoringMembership()
        return app
    }

    private func server(enabled: Bool = true) -> ServerRecord {
        ServerRecord(name: "Local test", host: "192.0.2.10", username: "fixture", enableDashboardMonitor: enabled)
    }

    private func sample(_ second: TimeInterval, cpu: Double = 42) -> ServerSnapshot {
        var snapshot = ServerSnapshot.empty
        snapshot.capturedAt = Date(timeIntervalSince1970: 1_000 + second)
        snapshot.cpuUsage = cpu
        return snapshot
    }

    private enum Timeout: Error { case collection }

    private func wait(
        file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool
    ) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("A controlled monitor request did not reach its expected state.", file: file, line: line)
        throw Timeout.collection
    }
}

@MainActor
private final class RetryAppProbe {
    var ids: [UUID] = []
    var origins: [MonitoringRequestOrigin] = []
    var interactive: [Bool] = []
    var results: [UUID: Result<ServerSnapshot, ConnectionError>] = [:]
    var hold: Set<UUID> = []
    private var pending: [UUID: CheckedContinuation<ServerSnapshot, Error>] = [:]
    private var closed = false

    func collect(_ id: UUID, origin: MonitoringRequestOrigin, interactive: Bool) async throws -> ServerSnapshot {
        guard !closed else { throw CancellationError() }
        ids.append(id)
        origins.append(origin)
        self.interactive.append(interactive)
        if hold.contains(id) {
            // Deliberately ignore cancellation to exercise late completions.
            return try await withCheckedThrowingContinuation { pending[id] = $0 }
        }
        guard let result = results[id] else {
            XCTFail("Unexpected monitor request outside the chosen scope.")
            throw CancellationError()
        }
        return try result.get()
    }

    func isWaiting(_ id: UUID) -> Bool { pending[id] != nil }

    func finish(_ id: UUID, with result: Result<ServerSnapshot, ConnectionError>) {
        pending.removeValue(forKey: id)?.resume(with: result)
    }

    func close() {
        closed = true
        for continuation in pending.values { continuation.resume(throwing: CancellationError()) }
        pending.removeAll()
    }
}
#endif
