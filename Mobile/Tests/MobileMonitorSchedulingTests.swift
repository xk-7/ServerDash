import Combine
@preconcurrency import Citadel
import Foundation
import NIOCore
import XCTest
@testable import ServerDashMobile

@MainActor
final class MobileMonitorSchedulingTests: XCTestCase {
    func testRejectedHostKeyRetainsOneOrThreeSlotsUntilTransportClose() async throws {
        for limit in [1, 3] { try await verifyHeldChannels(limit: limit, reason: .rejected) }
    }

    func testAuthenticationTimeoutRetainsOneOrThreeSlotsUntilTransportClose() async throws {
        for limit in [1, 3] { try await verifyHeldChannels(limit: limit, reason: .timeout) }
    }

    func testBackgroundCancellationRetainsOneOrThreeSlotsUntilTransportClose() async throws {
        for limit in [1, 3] { try await verifyHeldChannels(limit: limit, reason: .background) }
    }

    private func verifyHeldChannels(limit: Int, reason: HandshakeEngine.Reason) async throws {
        let first = (0..<limit).map { server("held-\($0)") }
        let next = server("queued")
        let channels = first.map { _ in HeldHandshakeChannel() }
        let engine = HandshakeEngine(reason: reason, channels: Dictionary(uniqueKeysWithValues: zip(first.map(\.id), channels)))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("held-handshake-\(UUID())")
        let broker = MobileHostTrustBroker(store: TrustedHostFileStore(knownHostsURL: url))
        let runtime = MobileRuntime(engine: engine, trustBroker: broker, maxConcurrentMonitors: limit)
        defer {
            channels.forEach { $0.release() }
            runtime.suspendForBackground()
            try? FileManager.default.removeItem(at: url)
        }
        func submit(_ host: ServerRecord) {
            XCTAssertNotNil(runtime.refresh(server: host, identities: [], keys: [], routes: [], automatic: true))
        }
        for host in first + [next] { submit(host) }
        for _ in 0..<400 {
            if await engine.attempts.count >= limit { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        if reason == .background {
            // The peer never completes authentication. Cancellation must start
            // closing immediately and a foreground replacement must still wait.
            runtime.suspendForBackground()
            XCTAssertTrue(runtime.refreshingServerIDs.isEmpty)
            runtime.resumeFromBackground()
            submit(next)
        }
        for _ in 0..<400 {
            if channels.allSatisfy({ $0.closeRequests > 0 }) { break }
            if await engine.attempts.contains(next.id) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let waiting = await engine.attempts
        XCTAssertEqual(Set(waiting), Set(first.map(\.id)))
        XCTAssertEqual(waiting.count, limit)
        XCTAssertEqual(channels.map(\.closeRequests), Array(repeating: 1, count: limit))
        XCTAssertTrue(runtime.refreshingServerIDs.contains(next.id))
        XCTAssertNil(runtime.statuses[next.id])
        XCTAssertNil(broker.pending)
        channels[0].release()
        for _ in 0..<400 {
            if runtime.statuses[next.id] == .online { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let outstanding = await engine.heldAtNextConnect
        XCTAssertEqual(outstanding, limit - 1)
        XCTAssertEqual(runtime.statuses[next.id], .online)
        for channel in channels.dropFirst() { channel.release() }
        for _ in 0..<400 where !runtime.refreshingServerIDs.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(runtime.refreshingServerIDs.isEmpty)
        for host in first {
            XCTAssertNil(host.lastSuccessfulMonitorAt)
            switch reason {
            case .rejected: XCTAssertEqual(runtime.manualFailures[host.id], .untrustedHost)
            case .timeout: XCTAssertEqual(runtime.errors[host.id], .timeout)
            case .background: XCTAssertNil(runtime.errors[host.id])
            }
        }
        let finalAttempts = await engine.attempts
        XCTAssertEqual(finalAttempts.count, limit + 1)
        XCTAssertEqual(finalAttempts.last, next.id)
    }

    func testTenAutomaticRoundsAndBatchesKeepManualHoldsAcrossBackground() async throws {
        let fixture = ScheduleFixture()
        defer { fixture.cleanUp() }
        let first = server("first"), changed = server("changed"), auth = server("auth")
        let locked = server("locked"), timeout = server("timeout"), healthy = server("healthy")
        let fleet = [first, changed, auth, locked, timeout, healthy]
        let runtime = fixture.runtime
        let engine = fixture.engine
        try fixture.store.trust(ScheduleEngine.presentation(changed.connectionConfig, key: "old").probe)
        try fixture.store.trust(ScheduleEngine.presentation(healthy.connectionConfig).probe)
        let original = try Data(contentsOf: fixture.store.knownHostsURL)
        await engine.plan(.handshake, for: first.id)
        await engine.plan(.handshake, for: changed.id)
        await engine.plan(.authentication, for: auth.id)
        await engine.plan(.keychain, for: locked.id)
        await engine.plan(.timeout, for: timeout.id)
        await engine.plan(.handshake, for: healthy.id)

        await fixture.batch(fleet, automatic: true)
        let holds: [UUID: MobileMonitoringFailure] = [
            first.id: .untrustedHost, changed.id: .hostKeyChanged, auth.id: .authentication, locked.id: .keychain
        ]
        XCTAssertEqual(runtime.manualFailures, holds)
        XCTAssertEqual(runtime.statuses[healthy.id], .online)
        XCTAssertEqual(runtime.errors[timeout.id], .timeout)
        XCTAssertEqual(fleet.filter { runtime.canRetryMonitor($0) }.map(\.id), [timeout.id])
        for _ in 0..<10 {
            runtime.suspendForBackground()
            fixture.advance(301)
            let before = await engine.metrics
            await fixture.batch(fleet, automatic: true)
            let during = await engine.metrics
            XCTAssertEqual(before.attempts, during.attempts)
            runtime.resumeFromBackground()
            await fixture.batch(fleet, automatic: true)
            XCTAssertEqual(runtime.manualFailures, holds)
            XCTAssertEqual(runtime.snapshots[healthy.id]?.capturedAt, fixture.time)
            XCTAssertEqual(healthy.lastSuccessfulMonitorAt, fixture.time)
            XCTAssertEqual(healthy.lastConnectedAt, fixture.time)
        }
        await fixture.batch([auth], failedOnly: true)
        await fixture.batch(fleet, failedOnly: true)
        await fixture.batch(fleet + [healthy])
        let metrics = await engine.metrics
        for protected in [first, changed, auth, locked] {
            XCTAssertEqual(metrics.attempts[protected.id], 1)
            XCTAssertNil(metrics.commands[protected.id])
            XCTAssertNil(protected.lastSuccessfulMonitorAt)
            XCTAssertNil(runtime.refresh(server: protected, identities: [], keys: [], routes: [], automatic: true))
        }
        XCTAssertEqual(metrics.attempts[timeout.id], 13)
        XCTAssertEqual(metrics.attempts[healthy.id], 12)
        XCTAssertEqual(metrics.commands[healthy.id], 12)
        XCTAssertEqual(metrics.handshakes, [first.id: 1, changed.id: 1, healthy.id: 12])
        XCTAssertLessThanOrEqual(metrics.peak, 3)
        XCTAssertEqual(metrics.active, 0)
        XCTAssertEqual(fixture.prompts, 0)
        XCTAssertNil(runtime.trustBroker.pending)
        XCTAssertEqual(try Data(contentsOf: fixture.store.knownHostsURL), original)
    }

    func testExactAutomaticBackoffSurvivesForegroundAndResetsOnlyOnSuccess() async {
        let fixture = ScheduleFixture()
        defer { fixture.cleanUp() }
        let host = server("timeout")
        let runtime = fixture.runtime
        await fixture.engine.plan(.timeout, for: host.id)
        await fixture.batch([host], automatic: true)
        XCTAssertNil(runtime.foregroundedAt)
        for (index, delay) in [15, 30, 60, 120, 240, 300, 300].enumerated() {
            runtime.suspendForBackground()
            fixture.advance(TimeInterval(delay - 1))
            runtime.resumeFromBackground()
            let resumedAt = fixture.time
            XCTAssertEqual(runtime.foregroundedAt, resumedAt)
            await fixture.batch([host], automatic: true)
            let early = await fixture.engine.metrics
            XCTAssertEqual(early.attempts[host.id], index + 1)
            fixture.advance(1)
            runtime.resumeFromBackground() // .active after transient inactivity is not a new grace period.
            XCTAssertEqual(runtime.foregroundedAt, resumedAt)
            await fixture.batch([host], automatic: true)
            let due = await fixture.engine.metrics
            XCTAssertEqual(due.attempts[host.id], index + 2)
        }
        await fixture.engine.plan(.valid, for: host.id)
        await fixture.batch([host], failedOnly: true)
        XCTAssertEqual(runtime.statuses[host.id], .online)
        XCTAssertNil(runtime.errors[host.id])
        XCTAssertFalse(runtime.canRetryMonitor(host))
        await fixture.engine.plan(.timeout, for: host.id)
        await fixture.batch([host], automatic: true)
        XCTAssertEqual(runtime.statuses[host.id], .failed)
        fixture.advance(15)
        await fixture.batch([host], automatic: true)
        let metrics = await fixture.engine.metrics
        XCTAssertEqual(metrics.attempts[host.id], 11)
    }

    func testOnlyAValidSingleSampleClearsAHoldAndDoesNotEnableAPausedHost() async throws {
        let fixture = ScheduleFixture()
        defer { fixture.cleanUp() }
        let host = server("protected")
        let runtime = fixture.runtime
        await fixture.batch([host], automatic: true)
        let original = try XCTUnwrap(runtime.snapshots[host.id])
        fixture.advance(1)
        await fixture.engine.plan(.authentication, for: host.id)
        await fixture.batch([host], automatic: true)
        XCTAssertEqual(runtime.manualFailures[host.id], .authentication)
        XCTAssertNotNil(runtime.refresh(server: host, identities: [], keys: [], routes: []))
        runtime.suspendForBackground()
        runtime.resumeFromBackground()
        XCTAssertEqual(runtime.manualFailures[host.id], .authentication)
        XCTAssertEqual(runtime.statuses[host.id], .failed)
        XCTAssertEqual(runtime.snapshots[host.id], original)
        for outcome in [ScheduleEngine.Outcome.timeout, .malformed, .failedCommand] {
            fixture.advance(1)
            await fixture.engine.plan(outcome, for: host.id)
            try await fixture.single(host)
            XCTAssertEqual(runtime.errors[host.id], outcome == .timeout ? .timeout : .collection)
            XCTAssertEqual(runtime.manualFailures[host.id], .authentication)
            XCTAssertFalse(runtime.canRetryMonitor(host))
            XCTAssertEqual(runtime.statuses[host.id], .failed)
            XCTAssertEqual(runtime.snapshots[host.id], original)
            XCTAssertEqual(host.lastSuccessfulMonitorAt, original.capturedAt)
            XCTAssertEqual(host.lastConnectedAt, original.capturedAt)
            runtime.suspendForBackground()
            fixture.advance(360)
            runtime.resumeFromBackground()
            await fixture.batch([host], automatic: true)
            await fixture.batch([host])
            await fixture.batch([host], failedOnly: true)
        }
        let held = await fixture.engine.metrics
        XCTAssertEqual(held.attempts[host.id], 5)
        XCTAssertEqual(held.commands[host.id], 5) // Original plus two invalid primary/fallback pairs.
        host.enableDashboardMonitor = false
        await fixture.engine.plan(.validFallback, for: host.id)
        try await fixture.single(host)
        XCTAssertNil(runtime.manualFailures[host.id])
        XCTAssertNil(runtime.errors[host.id])
        XCTAssertEqual(runtime.statuses[host.id], .online)
        XCTAssertEqual(host.verificationStatus, .monitorReady)
        XCTAssertEqual(host.lastSuccessfulMonitorAt, fixture.time)
        XCTAssertFalse(host.enableDashboardMonitor)
        await fixture.batch([host], automatic: true)
        await fixture.batch([host])
        let paused = await fixture.engine.metrics
        XCTAssertEqual(paused.attempts[host.id], 6)
        XCTAssertEqual(paused.commands[host.id], 7)
        XCTAssertNil(runtime.refresh(server: host, identities: [], keys: [], routes: [], automatic: true))
        host.enableDashboardMonitor = true
        await fixture.batch([host], automatic: true)
        let resumed = await fixture.engine.metrics
        XCTAssertEqual(resumed.attempts[host.id], 7)
    }

    func testAValidKeyForAnotherEndpointCannotAuthorizeThisMonitor() async throws {
        let fixture = ScheduleFixture()
        defer { fixture.cleanUp() }
        let host = server("endpoint")
        try fixture.store.trust(ScheduleEngine.presentation(host.connectionConfig, port: 2222).probe)
        await fixture.engine.plan(.wrongPort, for: host.id)
        try await fixture.single(host)
        let metrics = await fixture.engine.metrics
        XCTAssertEqual(metrics.handshakes[host.id], 1)
        XCTAssertNil(metrics.commands[host.id])
        XCTAssertEqual(fixture.prompts, 0)
        XCTAssertEqual(fixture.runtime.manualFailures[host.id], .untrustedHost)
        XCTAssertNil(host.lastSuccessfulMonitorAt)
    }

    func testChangedConfigurationRetainsOnlyTheManualRequirementUntilVerified() async throws {
        let fixture = ScheduleFixture()
        defer { fixture.cleanUp() }
        let host = server("locked")
        let runtime = fixture.runtime
        await fixture.engine.plan(.keychain, for: host.id)
        await fixture.batch([host])
        XCTAssertEqual(runtime.manualFailures[host.id], .keychain)
        host.host = "updated.example.test"
        runtime.reconcileServers([host])
        XCTAssertEqual(runtime.manualFailures[host.id], .configurationChanged)
        XCTAssertNil(runtime.errors[host.id])
        XCTAssertNil(runtime.statuses[host.id])
        XCTAssertNil(runtime.snapshots[host.id])
        await fixture.engine.plan(.valid, for: host.id)
        await fixture.batch([host], automatic: true)
        await fixture.batch([host])
        await fixture.batch([host], failedOnly: true)
        let held = await fixture.engine.metrics
        XCTAssertEqual(held.attempts[host.id], 1)
        try await fixture.single(host)
        XCTAssertNil(runtime.manualFailures[host.id])
        XCTAssertEqual(runtime.statuses[host.id], .online)
        await fixture.batch([host], automatic: true)
        let verified = await fixture.engine.metrics
        XCTAssertEqual(verified.attempts[host.id], 3)
        XCTAssertEqual(verified.hosts[host.id], ["locked.example.test", host.host, host.host])
    }

    func testOpaqueFailuresStayRetryableAndFailedOnlyExcludesHealthyPausedAndPending() async {
        let fixture = ScheduleFixture()
        defer { fixture.cleanUp() }
        let opaque = server("opaque"), transport = server("transport"), healthy = server("healthy")
        let paused = server("paused"), pending = server("pending")
        let runtime = fixture.runtime
        await fixture.engine.plan(.opaque, for: opaque.id)
        await fixture.engine.plan(.transport, for: transport.id)
        await fixture.engine.plan(.timeout, for: paused.id)
        await fixture.batch([opaque, transport, healthy, paused])
        paused.enableDashboardMonitor = false
        XCTAssertEqual(runtime.errors[opaque.id], .collection)
        XCTAssertEqual(runtime.errors[transport.id], .connection)
        XCTAssertTrue(runtime.manualFailures.isEmpty)
        fixture.advance(180)
        XCTAssertEqual(runtime.statuses[healthy.id], .online)
        XCTAssertFalse(runtime.canRetryMonitor(healthy))
        let fleet = [opaque, transport, healthy, paused, pending]
        XCTAssertEqual(fleet.filter { runtime.canRetryMonitor($0) }.map(\.id), [opaque.id, transport.id])
        await fixture.batch(fleet + [opaque], failedOnly: true)
        let metrics = await fixture.engine.metrics
        XCTAssertEqual(metrics.attempts, [opaque.id: 2, transport.id: 2, healthy.id: 1, paused.id: 1])
        XCTAssertNil(runtime.statuses[pending.id])
    }

    private func server(_ name: String) -> ServerRecord {
        ServerRecord(name: name, host: "\(name).example.test", username: "tester", authentication: .password)
    }
}

private actor HandshakeEngine: RemoteConnectionEngine {
    enum Reason: Sendable { case rejected, timeout, background }

    nonisolated let capabilities = PlatformCapabilities.mobile
    private let reason: Reason
    private let channels: [UUID: HeldHandshakeChannel]
    private(set) var attempts: [UUID] = []
    private(set) var heldAtNextConnect: Int?

    init(reason: Reason, channels: [UUID: HeldHandshakeChannel]) {
        self.reason = reason
        self.channels = channels
    }

    func connect(_ config: ServerConnectionConfig, trustHandler: @escaping RemoteHostTrustHandler) async throws -> any RemoteSession {
        attempts.append(config.id)
        guard let channel = channels[config.id] else {
            heldAtNextConnect = channels.values.filter { !$0.released }.count
            return try await ScheduleEngine().connect(config, trustHandler: trustHandler)
        }
        switch reason {
        case .rejected:
            do {
                _ = try await trustHandler(ScheduleEngine.presentation(config))
                XCTFail("An unknown key was accepted")
                channel.authentication.fail(RemoteConnectionFailure.hostKeyRejected)
            } catch {
                channel.authentication.fail(error)
            }
        case .timeout: channel.authentication.fail(AuthenticationTimeout())
        case .background: break
        }
        do {
            try await channel.authenticate()
            XCTFail("A failed handshake produced a session")
            throw RemoteConnectionFailure.sessionClosed
        } catch let error as AuthenticationTimeout {
            throw CitadelRemoteConnectionEngine.map(error)
        }
    }
}

@MainActor
private final class ScheduleFixture {
    @MainActor private final class Clock {
        var time = Date(timeIntervalSince1970: 1_700_000_000)
    }

    private let clock = Clock()
    private var observer: AnyCancellable?
    private(set) var prompts = 0
    let engine = ScheduleEngine()
    let store = TrustedHostFileStore(
        knownHostsURL: FileManager.default.temporaryDirectory.appendingPathComponent("schedule-\(UUID())")
    )
    let runtime: MobileRuntime
    var time: Date { clock.time }

    init() {
        let broker = MobileHostTrustBroker(store: store)
        runtime = MobileRuntime(engine: engine, trustBroker: broker, now: { [clock] in clock.time })
        observer = broker.$pending.compactMap { $0 }.sink { [weak self] request in
            self?.prompts += 1
            XCTFail("Non-interactive monitoring queued a trust prompt")
            Task { @MainActor in broker.respond(.reject, requestID: request.id) }
        }
    }

    func cleanUp() {
        observer?.cancel()
        runtime.suspendForBackground()
        try? FileManager.default.removeItem(at: store.knownHostsURL)
    }

    func advance(_ interval: TimeInterval) { clock.time.addTimeInterval(interval) }

    func batch(_ hosts: [ServerRecord], failedOnly: Bool = false, automatic: Bool = false) async {
        await runtime.refreshAll(
            servers: hosts, identities: [], keys: [], routes: [], failedOnly: failedOnly, automatic: automatic
        )
        XCTAssertTrue(runtime.refreshingServerIDs.isEmpty)
    }

    func single(_ host: ServerRecord) async throws {
        XCTAssertNotNil(runtime.refresh(server: host, identities: [], keys: [], routes: []))
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while runtime.refreshingServerIDs.contains(host.id), ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(runtime.refreshingServerIDs.contains(host.id))
    }
}

private actor ScheduleEngine: RemoteConnectionEngine {
    enum Outcome: Sendable {
        case handshake, wrongPort, authentication, keychain, timeout, transport, opaque
        case valid, malformed, failedCommand, validFallback
    }

    struct Metrics: Sendable {
        var attempts: [UUID: Int] = [:]
        var hosts: [UUID: [String]] = [:]
        var handshakes: [UUID: Int] = [:]
        var commands: [UUID: Int] = [:]
        var active = 0
        var peak = 0
    }

    nonisolated let capabilities = PlatformCapabilities.mobile
    private(set) var metrics = Metrics()
    private var outcomes: [UUID: Outcome] = [:]

    static func presentation(
        _ config: ServerConnectionConfig, key: String = "fixture", port: Int? = nil
    ) -> RemoteHostKeyPresentation {
        RemoteHostKeyPresentation(host: config.host, port: port ?? config.port, algorithm: "ssh-ed25519", keyBlob: Data(key.utf8))
    }

    func plan(_ outcome: Outcome, for id: UUID) { outcomes[id] = outcome }

    func connect(_ config: ServerConnectionConfig, trustHandler: @escaping RemoteHostTrustHandler) async throws -> any RemoteSession {
        let id = config.id
        let outcome = outcomes[id] ?? .valid
        metrics.attempts[id, default: 0] += 1
        metrics.hosts[id, default: []].append(config.host)
        metrics.active += 1
        metrics.peak = max(metrics.peak, metrics.active)
        do {
            switch outcome {
            case .handshake, .wrongPort:
                metrics.handshakes[id, default: 0] += 1
                let decision = try await trustHandler(Self.presentation(config, port: outcome == .wrongPort ? 2222 : nil))
                guard decision != .reject else { throw RemoteConnectionFailure.hostKeyRejected }
            case .authentication: throw RemoteConnectionFailure.authenticationFailed
            case .keychain: throw KeychainError.invalidData
            case .timeout: throw RemoteConnectionFailure.timedOut
            case .transport: throw RemoteConnectionFailure.transport("authentication failed")
            case .opaque: throw MonitoringError.commandFailed("host key changed")
            default: break
            }
            return ScheduleSession(id: id, outcome: outcome, engine: self)
        } catch {
            metrics.active -= 1
            throw error
        }
    }

    func execute(id: UUID, command: String, outcome: Outcome) -> RemoteCommandResult {
        metrics.commands[id, default: 0] += 1
        let invalid = outcome == .malformed || (outcome == .validFallback && command != SSHMonitoringService.fallbackRemoteCommand)
        let output = invalid ? "mem_total_kb=NaN\n" : "cpu=12\nmem_total_kb=1024\n"
        return RemoteCommandResult(stdout: Data(output.utf8), stderr: Data(), exitCode: outcome == .failedCommand ? 1 : 0)
    }

    func closed() { metrics.active -= 1 }
}

private struct ScheduleSession: RemoteSession {
    let id: UUID
    let outcome: ScheduleEngine.Outcome
    let engine: ScheduleEngine

    func execute(_ command: String, timeout: TimeInterval, maxOutputBytes: Int) async throws -> RemoteCommandResult {
        await engine.execute(id: id, command: command, outcome: outcome)
    }

    func openShell(dimensions: RemoteShellDimensions) async throws -> any RemoteShellSession {
        throw RemoteConnectionFailure.unsupported("Fixture shell")
    }

    func openSFTP() async throws -> any RemoteFileClient {
        throw RemoteConnectionFailure.unsupported("Fixture SFTP")
    }

    func close() async { await engine.closed() }
}
