import XCTest
@testable import ServerDash

final class MonitoringRetryCoordinatorTests: XCTestCase {
    func testDashboardReservationCannotAdoptAnAutomaticResultThatWasAlreadyRunning() async throws {
        let id = UUID()
        let probe = RetryCoordinatorProbe()
        let coordinator = MonitoringCoordinator(jitter: { _ in 0 }) { serverID, origin, generation in
            await probe.hold(serverID, origin, generation)
        }
        addTeardownBlock {
            await coordinator.stop()
            await probe.finishAll()
        }
        await coordinator.configure(targets: [.init(serverID: id, enabled: true, generation: 1)], interval: 5)
        try await Self.wait { await probe.origins == [.automatic] }
        let result = await coordinator.refreshOutcomes(
            serverIDs: [id], generations: [id: 1], reservationID: UUID()
        )
        XCTAssertEqual(result, [id: .busy])
        XCTAssertNil(result[id]?.retryResult)
        let joined = await coordinator.waiterCount(for: id)
        XCTAssertEqual(joined, 0)
        await probe.finish(1, outcome: .success)
        try await Self.wait { await coordinator.activeCount == 0 }
        let starts = await probe.origins
        XCTAssertEqual(starts, [.automatic])
    }

    func testPromotionOfQueuedAutomaticRefreshDeliversTheSubmittingReservation() async throws {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let id = UUID(), owner = UUID()
        let coordinator = MonitoringCoordinator(clock: clock, jitter: { $0.upperBound }) {
            serverID, origin, generation, reservationID in
            XCTAssertEqual(serverID, id)
            XCTAssertEqual(origin, .manual)
            XCTAssertEqual(generation, 7)
            XCTAssertEqual(reservationID, owner)
            return .success
        }
        addTeardownBlock { await coordinator.stop() }
        await coordinator.configure(targets: [.init(serverID: id, enabled: true, generation: 7)], interval: 5)
        let queued = await coordinator.queuedCount
        XCTAssertEqual(queued, 1)
        let result = await coordinator.refreshOutcomes(
            serverIDs: [id, id], generations: [id: 7], reservationID: owner
        )
        XCTAssertEqual(result, [id: .success])
    }

    func testProtectedHostsReleaseSlotsAndStayStoppedThroughReconfigureWakeAndNetworkRecovery() async throws {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let protected = (0..<6).map { _ in UUID() }
        let healthy = UUID()
        let targets = (protected + [healthy]).map { MonitoringScheduleTarget(serverID: $0, enabled: true) }
        let probe = RetryCoordinatorProbe()
        let coordinator = MonitoringCoordinator(maximumConcurrency: 1, clock: clock, jitter: { _ in 0 }) {
            id, origin, generation in
            await probe.record(id, origin, generation)
            return id == healthy || origin == .manual ? .success : .requiresAction
        }
        addTeardownBlock { await coordinator.stop() }

        await coordinator.configure(targets: targets, interval: 5)
        for count in 1...targets.count {
            if count > 1 {
                clock.advance(by: 1)
                await coordinator.setLowPowerMode(false)
            }
            try await Self.wait {
                guard await probe.ids.count == count else { return false }
                return await coordinator.activeCount == 0
            }
        }
        await coordinator.configure(targets: targets, interval: 5)
        await coordinator.setSleeping(true)
        await coordinator.setNetworkAvailable(false)
        await coordinator.setSleeping(false)
        clock.advance(by: 3_600)
        await coordinator.setNetworkAvailable(true)
        try await Self.wait { await probe.ids.count == targets.count + 1 }
        let starts = await probe.ids
        XCTAssertEqual(starts, protected + [healthy, healthy])
        try await Self.wait { await coordinator.queuedCount == 1 }

        let repaired = protected[0]
        clock.advance(by: 1)
        let result = await coordinator.refresh(serverIDs: [repaired])
        XCTAssertEqual(result, [repaired: true])
        let queued = await coordinator.queuedCount
        XCTAssertEqual(queued, 2, "An explicit successful check resumes only the repaired host.")
    }

    func testLateSuccessCannotResolveNewWaitersOrRecreateOldGeneration() async throws {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let id = UUID()
        let probe = RetryCoordinatorProbe()
        let coordinator = MonitoringCoordinator(clock: clock, jitter: { _ in 0 }) { id, origin, generation in
            await probe.hold(id, origin, generation)
        }
        addTeardownBlock {
            await coordinator.stop()
            await probe.finishAll()
        }
        let old = MonitoringScheduleTarget(serverID: id, enabled: true, generation: 1)
        let replacement = MonitoringScheduleTarget(serverID: id, enabled: true, generation: 2)
        await coordinator.configure(targets: [old], interval: 0, revision: 1)
        let first = Task { await coordinator.refresh(serverIDs: [id], generations: [id: 1]) }
        try await Self.wait { await probe.generations == [1] }
        await coordinator.configure(targets: [replacement], interval: 0, revision: 3)
        await coordinator.configure(targets: [old], interval: 0, revision: 2)
        let discarded = await first.value
        XCTAssertEqual(discarded, [id: false])
        let rejected = await coordinator.refresh(serverIDs: [id], generations: [id: 1])
        XCTAssertEqual(rejected, [id: false])

        let second = Task { await coordinator.refresh(serverIDs: [id, id], generations: [id: 2]) }
        try await Self.wait { await coordinator.waiterCount(for: id) == 1 }
        let queued = await coordinator.queuedCount
        XCTAssertEqual(queued, 1)
        clock.advance(by: 1)
        await probe.finish(1, outcome: .success)
        try await Self.wait { await probe.generations == [1, 2] }
        let stillWaiting = await coordinator.waiterCount(for: id)
        XCTAssertEqual(stillWaiting, 1)
        await probe.finish(2, outcome: .failure)
        let result = await second.value
        XCTAssertEqual(result, [id: false])
        let starts = await probe.ids
        XCTAssertEqual(starts, [id, id])
    }

    func testOverlappingBatchesDeduplicateAndCancellingOneWaiterLeavesTheOtherIntact() async throws {
        let id = UUID(), missing = UUID()
        let probe = RetryCoordinatorProbe()
        let coordinator = MonitoringCoordinator { id, origin, generation in
            await probe.hold(id, origin, generation)
        }
        addTeardownBlock {
            await coordinator.stop()
            await probe.finishAll()
        }
        await coordinator.configure(targets: [.init(serverID: id, enabled: true)], interval: 0)
        let first = Task { await coordinator.refresh(serverIDs: [id, id, missing]) }
        try await Self.wait { await probe.ids == [id] }
        let second = Task { await coordinator.refresh(serverIDs: [id, id]) }
        try await Self.wait { await coordinator.waiterCount(for: id) == 2 }
        first.cancel()
        let cancelled = await first.value
        XCTAssertEqual(cancelled, [id: false, missing: false])
        let stillWaiting = await coordinator.waiterCount(for: id)
        XCTAssertEqual(stillWaiting, 1)
        await probe.finish(0, outcome: .success)
        let result = await second.value
        let starts = await probe.ids
        XCTAssertEqual(result, [id: true])
        XCTAssertEqual(starts, [id])
    }

    func testSuspendedAndEmptyBatchesReturnImmediatelyAndRollbackCannotStrandManualWork() async throws {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 10_000))
        let id = UUID()
        let probe = RetryCoordinatorProbe()
        let coordinator = MonitoringCoordinator(clock: clock) { id, origin, generation in
            await probe.record(id, origin, generation)
            return .success
        }
        addTeardownBlock { await coordinator.stop() }
        await coordinator.configure(targets: [.init(serverID: id, enabled: false)], interval: 5)
        let empty = await coordinator.refresh(serverIDs: [])
        XCTAssertTrue(empty.isEmpty)
        await coordinator.setNetworkAvailable(false)
        await coordinator.setSleeping(true)
        let offline = await coordinator.refresh(serverIDs: [id])
        await coordinator.setNetworkAvailable(true)
        let asleep = await coordinator.refresh(serverIDs: [id, id])
        let waiting = await coordinator.waiterCount(for: id)
        let starts = await probe.ids
        XCTAssertEqual(offline, [id: false])
        XCTAssertEqual(asleep, [id: false])
        XCTAssertEqual(waiting, 0)
        XCTAssertTrue(starts.isEmpty)
        await coordinator.setSleeping(false)
        let beforeRollback = await coordinator.refresh(serverIDs: [id])
        XCTAssertEqual(beforeRollback, [id: true])
        clock.advance(by: -3_600)
        let afterRollback = Task { await coordinator.refresh(serverIDs: [id]) }
        try await Self.wait { await probe.ids == [id, id] }
        let result = await afterRollback.value
        XCTAssertEqual(result, [id: true])
    }

    func testOnlyAttemptedOutcomesContributeToDashboardSuccessAndFailureCounts() {
        XCTAssertNil(MonitoringCollectionOutcome.skippedProtected.retryResult)
        XCTAssertNil(MonitoringCollectionOutcome.discarded.retryResult)
        XCTAssertEqual(MonitoringCollectionOutcome.requiresAction.retryResult, false)
        XCTAssertEqual(MonitoringCollectionOutcome.failure.retryResult, false)
        XCTAssertEqual(MonitoringCollectionOutcome.success.retryResult, true)
    }

    func testExplicitRetryPreservesFailureCountAndBackoffAcrossNetworkRecovery() async throws {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let id = UUID()
        let probe = RetryCoordinatorProbe()
        let coordinator = MonitoringCoordinator(clock: clock, jitter: { _ in 0 }) { id, origin, generation in
            await probe.record(id, origin, generation)
            return .failure
        }
        addTeardownBlock { await coordinator.stop() }
        await coordinator.configure(targets: [.init(serverID: id, enabled: true)], interval: 5)
        try await Self.wait {
            guard await probe.ids.count == 1 else { return false }
            return await coordinator.queuedCount == 1
        }
        clock.advance(by: 1)
        let result = await coordinator.refresh(serverIDs: [id, id])
        XCTAssertEqual(result, [id: false])
        await coordinator.setNetworkAvailable(false)
        clock.advance(by: 14)
        await coordinator.setNetworkAvailable(true)
        let origins = await probe.origins
        XCTAssertEqual(origins, [.automatic, .manual])
        clock.advance(by: 1)
        await coordinator.setLowPowerMode(false)
        try await Self.wait { await probe.origins == [.automatic, .manual, .automatic] }
    }

    private enum Timeout: Error { case schedule }

    private static func wait(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @Sendable () async -> Bool
    ) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("The controlled collection did not reach the expected state.", file: file, line: line)
        throw Timeout.schedule
    }
}

private actor RetryCoordinatorProbe {
    private(set) var ids: [UUID] = []
    private(set) var origins: [MonitoringRequestOrigin] = []
    private(set) var generations: [UInt64] = []
    private var pending: [UInt64: CheckedContinuation<MonitoringCollectionOutcome, Never>] = [:]
    private var closed = false

    func record(_ id: UUID, _ origin: MonitoringRequestOrigin, _ generation: UInt64) {
        ids.append(id)
        origins.append(origin)
        generations.append(generation)
    }

    func hold(_ id: UUID, _ origin: MonitoringRequestOrigin, _ generation: UInt64) async -> MonitoringCollectionOutcome {
        guard !closed else { return .discarded }
        record(id, origin, generation)
        return await withCheckedContinuation { pending[generation] = $0 }
    }

    func finish(_ generation: UInt64, outcome: MonitoringCollectionOutcome) {
        pending.removeValue(forKey: generation)?.resume(returning: outcome)
    }

    func finishAll() {
        closed = true
        for generation in pending.keys { finish(generation, outcome: .discarded) }
    }
}
