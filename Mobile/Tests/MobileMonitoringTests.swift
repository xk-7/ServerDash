import Foundation
import XCTest
@testable import ServerDashMobile

@MainActor
final class MobileMonitoringTests: XCTestCase {
    func testSpacedProcessNamesOnPrimaryAndFallbackKeepMobileMetricsAndCommandOrder() async throws {
        let engine = ControlledMonitorEngine()
        let runtime = MobileRuntime(engine: engine, trustBroker: isolatedBroker())
        let host = makeServers(1)[0]
        // The Mac formatter tests also assert these exact wire rows from the shared commands.
        let primary = "mem_total_kb=1024\ncpu=12\nproc=125|app|worker 99a|12.5|4.5|8|/bin/demo\n"
        let fallback = "serverdash_protocol=1\nmem_total_kb=1024\ncpu=12\nproc=130|服务 / 99a|261.5|4.5\n"
        for index in 0..<3 {
            let needsFallback = index == 1
            XCTAssertNotNil(refresh(host, runtime))
            let attempt = try await session(index, from: engine)
            await attempt.reply(.success(needsFallback ? "mem_total_kb=bad\n" : primary), fallback: fallback)
            await eventually { runtime.refreshingServerIDs.isEmpty }
            let commands = await attempt.commands
            XCTAssertEqual(commands, needsFallback
                ? [SSHMonitoringService.remoteCommand, SSHMonitoringService.fallbackRemoteCommand]
                : [SSHMonitoringService.remoteCommand])
            let process = try XCTUnwrap(runtime.snapshots[host.id]?.processes.first)
            XCTAssertEqual(process.name, needsFallback ? "服务 / 99a" : "worker 99a")
            XCTAssertEqual(process.cpu, needsFallback ? 261.5 : 12.5)
            XCTAssertEqual(process.memory, 4.5)
            XCTAssertEqual(process.threadCount, needsFallback ? 0 : 8)
            XCTAssertEqual(runtime.statuses[host.id], .online)
        }
    }

    func testUnsafeNumbersCannotReplaceAGoodSampleOrReleaseManualProtection() async throws {
        let engine = ControlledMonitorEngine()
        let runtime = MobileRuntime(engine: engine, trustBroker: isolatedBroker())
        let host = makeServers(1)[0]
        let commands = [SSHMonitoringService.remoteCommand, SSHMonitoringService.fallbackRemoteCommand]
        XCTAssertNotNil(refresh(host, runtime))
        try await session(0, from: engine).finish()
        await eventually { runtime.refreshingServerIDs.isEmpty }
        let sample = try XCTUnwrap(runtime.snapshots[host.id])
        let connected = try XCTUnwrap(host.lastConnectedAt)
        XCTAssertEqual(sample.cpuUsage, 12)

        XCTAssertNotNil(refresh(host, runtime))
        try await session(1, from: engine).reply(.failure(.authenticationFailed))
        await eventually { runtime.refreshingServerIDs.isEmpty }
        XCTAssertEqual(runtime.manualFailures[host.id], .authentication)
        let overflow = "mem_total_kb=9007199254740992\n"
        let notANumber = "mem_total_kb=1024\ncpu=NaN\n"
        let fallback = "serverdash_protocol=1\n"
        for (index, pair) in [(overflow, notANumber), (notANumber, overflow)].enumerated() {
            XCTAssertNotNil(refresh(host, runtime))
            let invalid = try await session(index + 2, from: engine)
            await invalid.reply(.success(pair.0), fallback: fallback + pair.1)
            await eventually { runtime.refreshingServerIDs.isEmpty }
            let attempts = await invalid.commands
            XCTAssertEqual(attempts, commands)
            XCTAssertEqual(runtime.snapshots[host.id], sample)
            XCTAssertEqual(host.lastSuccessfulMonitorAt, sample.capturedAt)
            XCTAssertEqual(host.lastConnectedAt, connected)
            XCTAssertEqual(runtime.statuses[host.id], .failed)
            XCTAssertEqual(runtime.errors[host.id], .collection)
            XCTAssertEqual(runtime.manualFailures[host.id], .authentication)
            XCTAssertFalse(runtime.canRetryMonitor(host))
            XCTAssertNil(runtime.refresh(server: host, identities: [], keys: [], routes: [], automatic: true))
        }
        XCTAssertNotNil(refresh(host, runtime))
        let repaired = try await session(4, from: engine)
        await repaired.reply(.success(notANumber), fallback: fallback + "mem_total_kb=9007199254740991\n")
        await eventually { runtime.refreshingServerIDs.isEmpty }
        let attempts = await repaired.commands
        XCTAssertEqual(attempts, commands)
        XCTAssertEqual(runtime.statuses[host.id], .online)
        XCTAssertNil(runtime.manualFailures[host.id])
        XCTAssertNil(runtime.errors[host.id])
        XCTAssertEqual(runtime.snapshots[host.id]?.memoryTotalBytes, Double(Int64.max).nextDown)
        XCTAssertEqual(runtime.snapshots[host.id]?.cpuUsage, 0)
        XCTAssertEqual(host.lastSuccessfulMonitorAt, runtime.snapshots[host.id]?.capturedAt)
    }

    func testInvalidPrimaryAndFallbackMemoryCannotClearAnAuthenticationHold() async throws {
        let engine = ControlledMonitorEngine()
        let runtime = MobileRuntime(engine: engine, trustBroker: isolatedBroker())
        let host = makeServers(1)[0]
        let commands = [SSHMonitoringService.remoteCommand, SSHMonitoringService.fallbackRemoteCommand]
        XCTAssertNotNil(refresh(host, runtime))
        try await session(0, from: engine).reply(.failure(.authenticationFailed))
        await eventually { runtime.refreshingServerIDs.isEmpty }
        XCTAssertEqual(runtime.manualFailures[host.id], .authentication)

        XCTAssertNotNil(refresh(host, runtime))
        let invalid = try await session(1, from: engine)
        await invalid.reply(.success("cpu=12\nmem_total_kb=bad\n"), fallback: "serverdash_protocol=1\nmem_total_kb=0\n")
        await eventually { runtime.refreshingServerIDs.isEmpty }
        let attempts = await invalid.commands
        XCTAssertEqual(attempts, commands)
        XCTAssertEqual(runtime.manualFailures[host.id], .authentication)
        XCTAssertEqual(runtime.errors[host.id], .collection)
        XCTAssertEqual(runtime.statuses[host.id], .failed)
        XCTAssertNil(runtime.snapshots[host.id])
        XCTAssertNil(host.lastSuccessfulMonitorAt)
        XCTAssertNil(host.lastConnectedAt)
        XCTAssertEqual(host.verificationStatus, .unverified)
        XCTAssertFalse(runtime.canRetryMonitor(host))
        XCTAssertNil(runtime.refresh(server: host, identities: [], keys: [], routes: [], automatic: true))

        XCTAssertNotNil(refresh(host, runtime))
        let repaired = try await session(2, from: engine)
        await repaired.reply(.success("mem_total_kb=bad\n"), fallback: "serverdash_protocol=1\nmem_total_kb=1024\n")
        await eventually { runtime.refreshingServerIDs.isEmpty }
        let recovery = await repaired.commands
        XCTAssertEqual(recovery, commands)
        XCTAssertEqual(runtime.snapshots[host.id]?.memoryTotalBytes, 1_048_576)
        XCTAssertEqual(runtime.snapshots[host.id]?.cpuUsage, 0)
        XCTAssertEqual(runtime.statuses[host.id], .online)
        XCTAssertNil(runtime.manualFailures[host.id])
        XCTAssertNotNil(host.lastSuccessfulMonitorAt)
    }

    func testConcurrencyLimitDeduplicationAndQueueDrain() async throws {
        let engine = ControlledMonitorEngine()
        let runtime = MobileRuntime(engine: engine, trustBroker: isolatedBroker(), maxConcurrentMonitors: 2)
        let servers = makeServers(5)
        let first = refresh(servers[0], runtime)
        XCTAssertEqual(first, refresh(servers[0], runtime))
        for server in servers.dropFirst() { refresh(server, runtime) }
        await eventually { await engine.count == 2 }
        XCTAssertEqual(runtime.refreshingServerIDs.count, 5)
        let initial = await engine.sessions
        await initial[0].finish()
        await eventually { await engine.count == 3 }
        let firstClosed = await initial[0].closed
        XCTAssertTrue(firstClosed)
        for _ in 0..<5 {
            for session in await engine.sessions { await session.finish() }
            try await Task.sleep(for: .milliseconds(10))
        }
        await eventually { runtime.refreshingServerIDs.isEmpty }
        let count = await engine.count
        let maximumActive = await engine.maximumActive
        XCTAssertEqual(count, 5)
        XCTAssertLessThanOrEqual(maximumActive, 2)
        XCTAssertEqual(runtime.statuses.values.filter { $0 == .online }.count, 5)
    }

    func testBackgroundResultCannotOverwriteOrRemoveForegroundRequest() async throws {
        let engine = ControlledMonitorEngine()
        let runtime = MobileRuntime(engine: engine, trustBroker: isolatedBroker(), maxConcurrentMonitors: 1)
        let server = makeServers(1)[0]
        refresh(server, runtime)
        await eventually { await engine.count == 1 }
        let old = await engine.sessions[0]
        await eventually { await old.hasStartedCommand }
        runtime.suspendForBackground()
        XCTAssertEqual(runtime.statuses[server.id], .unknown)
        XCTAssertTrue(runtime.refreshingServerIDs.isEmpty)
        runtime.resumeFromBackground()
        let replacement = refresh(server, runtime)
        // The old transport deliberately ignores cancellation until its result arrives.
        let countBeforeClose = await engine.count
        XCTAssertEqual(countBeforeClose, 1)
        await old.finish(fail: true)
        await eventually { await engine.count == 2 }
        XCTAssertTrue(runtime.refreshingServerIDs.contains(server.id))
        XCTAssertNil(runtime.errors[server.id])
        XCTAssertEqual(replacement, refresh(server, runtime))
        let current = await engine.sessions[1]
        await current.finish()
        await eventually { runtime.refreshingServerIDs.isEmpty }
        XCTAssertEqual(runtime.statuses[server.id], .online)
        XCTAssertNil(runtime.errors[server.id])
    }

    func testDeletingRunningAndQueuedServersDoesNotResurrectState() async throws {
        let engine = ControlledMonitorEngine()
        let runtime = MobileRuntime(engine: engine, trustBroker: isolatedBroker(), maxConcurrentMonitors: 1)
        let servers = makeServers(2)
        let batch = Task { await runtime.refreshAll(servers: servers, identities: [], keys: [], routes: []) }
        await eventually { await engine.count == 1 }
        for server in servers { runtime.removeServer(serverID: server.id) }
        await batch.value
        let old = await engine.sessions[0]
        await old.finish()
        await eventually { await old.closed }
        XCTAssertTrue(runtime.statuses.isEmpty)
        XCTAssertTrue(runtime.snapshots.isEmpty)
        XCTAssertTrue(runtime.errors.isEmpty)
        XCTAssertTrue(runtime.refreshingServerIDs.isEmpty)
        let count = await engine.count
        XCTAssertEqual(count, 1)
    }

    func testAutomaticFailureBackoffAllowsImmediateManualRetry() async throws {
        let engine = ControlledMonitorEngine()
        let runtime = MobileRuntime(engine: engine, trustBroker: isolatedBroker())
        let server = makeServers(1)[0]
        refresh(server, runtime)
        await eventually { await engine.count == 1 }
        await engine.sessions[0].finish(fail: true)
        await eventually { runtime.refreshingServerIDs.isEmpty }
        XCTAssertEqual(runtime.statuses[server.id], .failed)
        XCTAssertNil(runtime.refresh(server: server, identities: [], keys: [], routes: [], automatic: true))
        XCTAssertNotNil(refresh(server, runtime))
        await eventually { await engine.count == 2 }
        await engine.sessions[1].finish()
        await eventually { runtime.refreshingServerIDs.isEmpty }
        XCTAssertEqual(runtime.statuses[server.id], .online)
    }

    func testRefreshAllSkipsPausedServersAndWaitsForCompletion() async throws {
        let engine = ControlledMonitorEngine()
        let runtime = MobileRuntime(engine: engine, trustBroker: isolatedBroker())
        let servers = makeServers(2)
        servers[1].enableDashboardMonitor = false
        var completed = false
        let batch = Task {
            await runtime.refreshAll(servers: servers, identities: [], keys: [], routes: [])
            completed = true
        }
        await eventually { await engine.count == 1 }
        XCTAssertFalse(completed)
        XCTAssertNil(runtime.statuses[servers[1].id])
        await engine.sessions[0].finish()
        await batch.value
        XCTAssertTrue(completed)
        let count = await engine.count
        XCTAssertEqual(count, 1)
    }

    func testClosingSessionHoldsOneOfThreeSlotsAndCannotPublishAfterReplacement() async throws {
        let engine = ControlledMonitorEngine()
        let runtime = MobileRuntime(engine: engine, trustBroker: isolatedBroker(), maxConcurrentMonitors: 8)
        let servers = makeServers(4)
        let batch = Task {
            await runtime.refreshAll(servers: servers, identities: [], keys: [], routes: [], automatic: true)
        }
        await eventually { await engine.count >= 3 }
        let initial = await engine.sessions
        XCTAssertEqual(initial.count, 3)
        let old = try XCTUnwrap(initial.first)
        let host = try XCTUnwrap(servers.first { $0.id == old.serverID })
        await old.holdClose()
        await old.finish()
        await eventually { await old.isClosing }
        XCTAssertNil(runtime.snapshots[host.id])
        runtime.cancelMonitor(serverID: host.id)
        let replacement = try XCTUnwrap(refresh(host, runtime))
        XCTAssertEqual(refresh(host, runtime), replacement)
        let countBeforeClose = await engine.count
        XCTAssertEqual(countBeforeClose, 3)
        await old.releaseClose()
        let fourth = try await session(3, from: engine)
        XCTAssertEqual(fourth.serverID, servers[3].id)
        XCTAssertEqual(runtime.statuses[host.id], .unknown)
        XCTAssertNil(host.lastSuccessfulMonitorAt)
        XCTAssertTrue(runtime.refreshingServerIDs.contains(host.id))
        await fourth.finish()
        let current = try await session(4, from: engine)
        XCTAssertEqual(current.serverID, host.id)
        XCTAssertEqual(refresh(host, runtime), replacement)
        for session in initial.dropFirst() { await session.finish() }
        await batch.value
        XCTAssertEqual(runtime.refreshingServerIDs, [host.id])
        await current.finish()
        await eventually { runtime.refreshingServerIDs.isEmpty }
        let peak = await engine.maximumActive
        XCTAssertEqual(peak, 3)
        XCTAssertEqual(runtime.statuses[host.id], .online)
        XCTAssertNotNil(host.lastSuccessfulMonitorAt)
    }

    func testPauseRevokesAutomaticWorkButReconciliationPreservesExplicitPausedRefresh() async throws {
        let engine = ControlledMonitorEngine()
        let runtime = MobileRuntime(engine: engine, trustBroker: isolatedBroker(), maxConcurrentMonitors: 1)
        let servers = makeServers(2)
        let batch = Task {
            await runtime.refreshAll(servers: servers, identities: [], keys: [], routes: [], automatic: true)
        }
        let old = try await session(0, from: engine)
        await eventually { await old.hasStartedCommand }
        for host in servers { host.enableDashboardMonitor = false }
        runtime.reconcileServers(servers)
        await batch.value
        XCTAssertTrue(runtime.refreshingServerIDs.isEmpty)
        XCTAssertNotNil(refresh(servers[1], runtime))
        runtime.pauseAutomaticMonitor(serverID: servers[1].id)
        runtime.reconcileServers(servers)
        XCTAssertEqual(runtime.refreshingServerIDs, [servers[1].id])
        await old.finish(fail: true)
        let manual = try await session(1, from: engine)
        XCTAssertEqual(manual.serverID, servers[1].id)
        await manual.finish()
        await eventually { runtime.refreshingServerIDs.isEmpty }
        XCTAssertNil(runtime.errors[servers[0].id])
        XCTAssertNil(servers[0].lastSuccessfulMonitorAt)
        XCTAssertEqual(runtime.statuses[servers[1].id], .online)
        XCTAssertFalse(servers[1].enableDashboardMonitor)
        XCTAssertNotNil(servers[1].lastSuccessfulMonitorAt)
    }

    func testBusySingleRetryIsNotCountedOrResubmittedByBatches() async throws {
        let engine = ControlledMonitorEngine()
        let runtime = MobileRuntime(engine: engine, trustBroker: isolatedBroker())
        let host = makeServers(1)[0]
        refresh(host, runtime)
        try await session(0, from: engine).finish(fail: true)
        await eventually { runtime.refreshingServerIDs.isEmpty }
        XCTAssertTrue(runtime.canRetryMonitor(host))
        let single = refresh(host, runtime)
        let manual = try await session(1, from: engine)
        XCTAssertFalse(runtime.canRetryMonitor(host))
        XCTAssertEqual(runtime.statuses[host.id], .failed)
        var completed = false
        let batches = Task {
            await runtime.refreshAll(servers: [host], identities: [], keys: [], routes: [], failedOnly: true)
            await runtime.refreshAll(servers: [host], identities: [], keys: [], routes: [])
            completed = true
        }
        await eventually { completed }
        XCTAssertEqual(single, refresh(host, runtime))
        let count = await engine.count
        XCTAssertEqual(count, 2)
        await manual.finish()
        await batches.value
        await eventually { runtime.refreshingServerIDs.isEmpty }
        XCTAssertEqual(runtime.statuses[host.id], .online)
    }

    private func session(_ index: Int, from engine: ControlledMonitorEngine) async throws -> ControlledMonitorSession {
        await eventually { await engine.count > index }
        let sessions = await engine.sessions
        return try XCTUnwrap(sessions.dropFirst(index).first)
    }

    private func isolatedBroker() -> MobileHostTrustBroker {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("monitor-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return MobileHostTrustBroker(store: TrustedHostFileStore(knownHostsURL: url))
    }

    @discardableResult private func refresh(_ server: ServerRecord, _ runtime: MobileRuntime) -> UUID? {
        runtime.refresh(server: server, identities: [], keys: [], routes: [])
    }

    private func makeServers(_ count: Int) -> [ServerRecord] {
        (0..<count).map { ServerRecord(name: "Host \($0)", host: "monitor-\($0).example.test", username: "tester", authentication: .password) }
    }

    private func eventually(_ condition: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Condition did not become true", file: file, line: line)
    }

}

private actor ControlledMonitorEngine: RemoteConnectionEngine {
    nonisolated let capabilities = PlatformCapabilities.mobile
    private(set) var sessions: [ControlledMonitorSession] = []
    private(set) var maximumActive = 0
    private var active = 0
    var count: Int { sessions.count }

    func connect(_ config: ServerConnectionConfig, trustHandler: @escaping RemoteHostTrustHandler) async throws -> any RemoteSession {
        let session = ControlledMonitorSession(serverID: config.id) { await self.didClose() }
        sessions.append(session)
        active += 1
        maximumActive = max(maximumActive, active)
        return session
    }

    private func didClose() { active -= 1 }
}

private actor ControlledMonitorSession: RemoteSession {
    let serverID: UUID
    private(set) var commands: [String] = []
    private var fallback: String?
    private(set) var closed = false
    private(set) var hasStartedCommand = false
    private(set) var isClosing = false
    private var delayClose = false
    private var closeWaiter: CheckedContinuation<Void, Never>?
    private var result: Result<RemoteCommandResult, Error>?
    private var waiter: CheckedContinuation<RemoteCommandResult, Error>?
    private let onClose: @Sendable () async -> Void

    init(serverID: UUID, onClose: @escaping @Sendable () async -> Void) {
        self.serverID = serverID
        self.onClose = onClose
    }

    func holdClose() { delayClose = true }

    func releaseClose() {
        delayClose = false
        closeWaiter?.resume()
        closeWaiter = nil
    }

    func execute(_ command: String, timeout: TimeInterval, maxOutputBytes: Int) async throws -> RemoteCommandResult {
        hasStartedCommand = true
        commands.append(command)
        if command == SSHMonitoringService.fallbackRemoteCommand, let fallback {
            return RemoteCommandResult(stdout: Data(fallback.utf8), stderr: Data(), exitCode: 0)
        }
        if let result { return try result.get() }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func finish(fail: Bool = false) {
        guard result == nil else { return }
        let value: Result<RemoteCommandResult, Error> = fail
            ? .failure(RemoteConnectionFailure.unsupported("Fixture failure"))
            : .success(RemoteCommandResult(stdout: Data("cpu=12\nmem_total_kb=1024\n".utf8), stderr: Data(), exitCode: 0))
        complete(value)
    }

    func reply(_ first: Result<String, RemoteConnectionFailure>, fallback: String? = nil) {
        guard result == nil else { return }
        self.fallback = fallback
        complete(first.map { RemoteCommandResult(stdout: Data($0.utf8), stderr: Data(), exitCode: 0) }
            .mapError { $0 as Error })
    }

    private func complete(_ value: Result<RemoteCommandResult, Error>) {
        result = value
        waiter?.resume(with: value)
        waiter = nil
    }

    func openShell(dimensions: RemoteShellDimensions) async throws -> any RemoteShellSession {
        throw RemoteConnectionFailure.unsupported("Fixture shell")
    }
    func openSFTP() async throws -> any RemoteFileClient { throw RemoteConnectionFailure.unsupported("Fixture SFTP") }
    func close() async {
        guard !isClosing else { return }
        isClosing = true
        if delayClose { await withCheckedContinuation { closeWaiter = $0 } }
        closed = true
        await onClose()
    }
}
