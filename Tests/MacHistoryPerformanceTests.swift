#if os(macOS)
import Foundation
import SwiftData
import XCTest
@testable import ServerDash

@MainActor
final class MacHistoryMaintenanceTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 36_000)

    func testPagesWithIdenticalTimestampsProduceCompleteIdempotentBuckets() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        let server = UUID()
        try seed(1_003, server: server, context: context, date: start)
        let repository = MonitoringHistoryRepository(context: context)
        let now = start.addingTimeInterval(3_600)
        let policy = retainedPolicy
        _ = try await repository.performBatchedMaintenance(policy: policy, now: now, batchSize: 17)
        let first = try cpuAggregate(context: context, server: server, resolution: .minute)
        XCTAssertEqual(first.sampleCount, 1_003)
        XCTAssertEqual(first.minimum, 0)
        XCTAssertEqual(first.maximum, 99)
        _ = try await repository.performBatchedMaintenance(policy: policy, now: now, batchSize: 17)
        XCTAssertEqual(try cpuAggregate(context: context, server: server, resolution: .minute), first)
        XCTAssertEqual(try cpuAggregate(context: context, server: server, resolution: .quarterHour).sampleCount, 1_003)
    }

    func testIncompleteMinuteWaitsForFixedCutoff() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        let server = UUID()
        try seed(3, server: server, context: context, date: start.addingTimeInterval(20))
        let repository = MonitoringHistoryRepository(context: context)
        _ = try await repository.performBatchedMaintenance(policy: retainedPolicy, now: start.addingTimeInterval(59))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MonitoringAggregateRecord>()), 0)
        _ = try await repository.performBatchedMaintenance(policy: retainedPolicy, now: start.addingTimeInterval(61))
        XCTAssertEqual(try cpuAggregate(context: context, server: server, resolution: .minute).sampleCount, 3)
    }

    func testRetentionRetiresWholeBucketAndKeepsOpenGap() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        let server = UUID()
        try seed(519, server: server, context: context, date: start)
        context.insert(MonitoringGapRecord(serverID: server, startedAt: start,
            reason: .collectorStopped, collectorID: "fixture", collectorVersion: "1"))
        try context.save()
        let repository = MonitoringHistoryRepository(context: context)
        var policy = retainedPolicy
        policy.rawRetention = 60
        let report = try await repository.performBatchedMaintenance(policy: policy,
            now: start.addingTimeInterval(3_600), batchSize: 13)
        XCTAssertEqual(report.rawSamplesRemoved, 519)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MonitoringSampleRecord>()), 0)
        XCTAssertEqual(try cpuAggregate(context: context, server: server, resolution: .minute).sampleCount, 519)
        XCTAssertEqual(try repository.storageSummary().gapCount, 1)
        XCTAssertNil(try context.fetch(FetchDescriptor<MonitoringGapRecord>()).first?.endedAt)
    }

    func testSaveFailurePreservesSourcesAndCachedSummaryThenRetrySucceeds() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        let server = UUID()
        try seed(40, server: server, context: context, date: start)
        let repository = MonitoringHistoryRepository(context: context)
        try await repository.prepareStorageSummary(batchSize: 7)
        let before = try repository.storageSummary()
        repository.beforeSave = { throw CocoaError(.fileWriteNoPermission) }
        do {
            _ = try await repository.performBatchedMaintenance(policy: retainedPolicy,
                now: start.addingTimeInterval(3_600), batchSize: 7)
            XCTFail("A failed commit must be reported")
        } catch { }
        XCTAssertEqual(try repository.storageSummary(), before)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MonitoringSampleRecord>()), 40)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MonitoringAggregateRecord>()), 0)
        repository.beforeSave = nil
        _ = try await repository.performBatchedMaintenance(policy: retainedPolicy,
            now: start.addingTimeInterval(3_600), batchSize: 7)
        XCTAssertEqual(try cpuAggregate(context: context, server: server, resolution: .minute).sampleCount, 40)
    }

    func testCancellationAfterCommittedBucketCanRetryWithoutLosingHistory() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        let server = UUID()
        for bucket in 0..<8 { try seed(50, server: server, context: context, date: start.addingTimeInterval(Double(bucket * 60))) }
        let repository = MonitoringHistoryRepository(context: context)
        let policy = retainedPolicy
        let now = start.addingTimeInterval(3_600)
        let task = Task { try await repository.performBatchedMaintenance(policy: policy, now: now, batchSize: 7) }
        let firstCommitDeadline = ContinuousClock.now.advanced(by: .seconds(15))
        while repository.maintenanceBatchCount == 0, ContinuousClock.now < firstCommitDeadline { await Task.yield() }
        if repository.maintenanceBatchCount == 0 {
            task.cancel()
            _ = try await task.value
            XCTFail("Maintenance did not reach its first bounded commit")
        }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancellation should interrupt between batches") }
        catch is CancellationError { }
        _ = try await repository.performBatchedMaintenance(policy: policy, now: now, batchSize: 7)
        XCTAssertEqual(try cpuAggregate(context: context, server: server, resolution: .quarterHour).sampleCount, 400)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MonitoringSampleRecord>()), 400)
    }

    func testLateSampleAfterRawRetirementMergesWithoutReplacingAggregate() async throws {
        try await assertLateSample(minuteRetention: 20_000, expectedResolution: .minute)
    }

    func testLateSampleAfterMinuteRetirementMergesIntoRetainedQuarter() async throws {
        try await assertLateSample(minuteRetention: 60, expectedResolution: .quarterHour)
    }

    func testLatePreviouslyUnseenMinuteSurvivesParentRecomputation() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        let server = UUID()
        try seed(2, server: server, context: context, date: start)
        let clock = ManualMonitoringClock(now: start.addingTimeInterval(3_600))
        let repository = MonitoringHistoryRepository(context: context, clock: clock)
        _ = try await repository.performBatchedMaintenance(policy: retainedPolicy, now: clock.now())
        try repository.recordSnapshot(snapshot(at: start.addingTimeInterval(120), cpu: 99), serverID: server)
        _ = try await repository.performBatchedMaintenance(policy: retainedPolicy, now: clock.now())
        let aggregate = try cpuAggregate(context: context, server: server, resolution: .quarterHour)
        XCTAssertEqual(aggregate.sampleCount, 3)
        XCTAssertEqual(aggregate.last, 99)
        XCTAssertEqual(try repository.storageSummary().rawSampleCount, 3)
    }

    func testLateWriteBetweenPagesRestartsBucketProjection() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        let server = UUID()
        try seed(100, server: server, context: context, date: start)
        let clock = ManualMonitoringClock(now: start.addingTimeInterval(3_600))
        let repository = MonitoringHistoryRepository(context: context, clock: clock)
        try await repository.prepareStorageSummary()
        let policy = retainedPolicy
        let task = Task { try await repository.performBatchedMaintenance(policy: policy, now: clock.now(), batchSize: 1) }
        await Task.yield()
        try repository.recordSnapshot(snapshot(at: start.addingTimeInterval(1), cpu: 100), serverID: server)
        _ = try await task.value
        let aggregate = try cpuAggregate(context: context, server: server, resolution: .minute)
        XCTAssertEqual(aggregate.sampleCount, 101)
        XCTAssertEqual(aggregate.last, 100)
        XCTAssertEqual(try repository.storageSummary().rawSampleCount, 101)
    }

    func testSummaryPreparationReconcilesConcurrentSnapshotWithoutMixedCounts() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        let server = UUID()
        try seed(50, server: server, context: context, date: start)
        let repository = MonitoringHistoryRepository(context: context)
        let task = Task { try await repository.prepareStorageSummary(batchSize: 1) }
        await Task.yield()
        try repository.recordSnapshot(snapshot(at: start.addingTimeInterval(1), cpu: 20), serverID: server)
        try await task.value
        XCTAssertEqual(try repository.storageSummary().rawSampleCount, 51)
        XCTAssertEqual(repository.summaryScanCount, 1)
    }

    func testCachedSummaryChangesOnlyAfterSuccessfulCommit() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        let clock = ManualMonitoringClock(now: start)
        let repository = MonitoringHistoryRepository(context: context, clock: clock)
        try await repository.prepareStorageSummary()
        let server = UUID()
        try repository.recordSnapshot(snapshot(at: start, cpu: 20), serverID: server)
        let after = try repository.storageSummary()
        for _ in 0..<30 { XCTAssertEqual(try repository.storageSummary(), after) }
        XCTAssertEqual(repository.summaryScanCount, 1)
        XCTAssertEqual(after.rawSampleCount, 1)
        repository.beforeSave = { throw CocoaError(.fileWriteNoPermission) }
        XCTAssertThrowsError(try repository.recordSnapshot(snapshot(at: start, cpu: 40), serverID: server))
        XCTAssertEqual(try repository.storageSummary(), after)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MonitoringSampleRecord>()), 1)
    }

    func testAutomaticAndManualMaintenanceCoalesceAndShutdownRejectsNewWork() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let clock = ManualMonitoringClock(now: start.addingTimeInterval(3_600))
        let service = MacMonitoringHistoryService(container: container, clock: clock)
        service.requestMaintenance()
        let one = Task { try await service.performMaintenance(now: clock.now()) }
        let two = Task { try await service.performMaintenance(now: clock.now()) }
        _ = try await one.value
        _ = try await two.value
        XCTAssertEqual(service.maintenanceRunCount, 1)
        let drained = await service.stopAndDrain(until: .now.advanced(by: .seconds(8)))
        XCTAssertTrue(drained)
        service.requestMaintenance()
        do { _ = try await service.performMaintenance(); XCTFail("Stopped service must not start a new round") }
        catch is CancellationError { }
        XCTAssertEqual(service.maintenanceRunCount, 1)
    }

    func testAutomaticFailureBackoffDoesNotDelayExplicitRetry() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        let server = UUID()
        try seed(40, server: server, context: context, date: start)
        let clock = ManualMonitoringClock(now: start.addingTimeInterval(3_600))
        let repository = MonitoringHistoryRepository(context: context, clock: clock)
        let service = MacMonitoringHistoryService(repository: repository, clock: clock)
        repository.beforeAggregateEncoding = { throw CocoaError(.coderInvalidValue) }
        service.requestMaintenance()
        do { _ = try await service.performMaintenance(); XCTFail("Fixture should fail maintenance") }
        catch { }
        XCTAssertEqual(service.maintenanceRunCount, 1)
        for _ in 0..<50 {
            try repository.recordSnapshot(snapshot(at: clock.now(), cpu: 50), serverID: server)
        }
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(service.maintenanceRunCount, 1, "Successful snapshots must not restart a persistent failure")
        clock.advance(by: 59)
        service.requestMaintenance()
        await Task.yield()
        XCTAssertEqual(service.maintenanceRunCount, 1)
        clock.advance(by: 1)
        service.requestMaintenance()
        do { _ = try await service.performMaintenance(); XCTFail("Fixture should still fail") }
        catch { }
        XCTAssertEqual(service.maintenanceRunCount, 2)
        repository.beforeAggregateEncoding = nil
        _ = try await service.performMaintenance()
        XCTAssertEqual(service.maintenanceRunCount, 3, "Manual retry must be immediate during the automatic backoff")
        service.requestMaintenance()
        await Task.yield()
        XCTAssertEqual(service.maintenanceRunCount, 3, "A successful run retains the normal fifteen-minute schedule")
        service.cancelImmediately()
    }

    func testDedicatedContextDoesNotSavePendingServerFormEdits() throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let formContext = ModelContext(container)
        formContext.autosaveEnabled = false
        let server = ServerRecord(name: "Unsaved form", host: "192.0.2.1", username: "fixture")
        formContext.insert(server)
        let service = MacMonitoringHistoryService(container: container)
        try service.repository.recordSnapshot(snapshot(at: Date(), cpu: 12), serverID: server.id)
        service.cancelImmediately()
        let observer = ModelContext(container)
        XCTAssertEqual(try observer.fetchCount(FetchDescriptor<ServerRecord>()), 0)
        XCTAssertEqual(try observer.fetchCount(FetchDescriptor<MonitoringSampleRecord>()), 1)
        XCTAssertTrue(formContext.hasChanges)
    }

    func testDenseThousandHostBucketYieldsAndDrainsBeforeDeadline() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        context.autosaveEnabled = false
        for _ in 0..<1_000 {
            let server = UUID()
            for value in 0..<12 {
                context.insert(try MonitoringSampleRecord(serverID: server, capturedAt: start,
                    collectorID: "fixture", collectorVersion: "1", quality: .normal, sourceDataAge: 0,
                    metricValues: [MonitoringMetric.cpuUsage.rawValue: Double(value)]))
            }
        }
        try context.save()
        let clock = ManualMonitoringClock(now: start.addingTimeInterval(3_600))
        let repository = MonitoringHistoryRepository(context: context, clock: clock)
        let service = MacMonitoringHistoryService(repository: repository, clock: clock)
        var policy = retainedPolicy
        policy.rawRetention = 60
        let task = Task { try await service.performMaintenance(policy: policy, now: clock.now()) }
        var heartbeats = 0
        let firstRetirementDeadline = ContinuousClock.now.advanced(by: .seconds(20))
        while repository.largestAtomicRetirement == 0, ContinuousClock.now < firstRetirementDeadline {
            heartbeats += 1
            await Task.yield()
        }
        if repository.largestAtomicRetirement == 0 {
            service.cancelImmediately()
            _ = try await task.value
            XCTFail("Dense fixture did not reach its first per-host transaction")
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        let drained = await service.stopAndDrain(until: deadline)
        XCTAssertTrue(drained)
        do { _ = try await task.value; XCTFail("Shutdown must cancel remaining hosts") }
        catch is CancellationError { }
        XCTAssertGreaterThan(heartbeats, 1)
        XCTAssertEqual(repository.largestAtomicRetirement, 12)
        XCTAssertFalse(context.hasChanges)
        let remaining = try context.fetchCount(FetchDescriptor<MonitoringSampleRecord>())
        XCTAssertGreaterThan(remaining, 0)
        XCTAssertLessThan(remaining, 12_000)

        let resumed = MonitoringHistoryRepository(context: context, clock: clock)
        _ = try await resumed.performBatchedMaintenance(policy: policy, now: clock.now())
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MonitoringSampleRecord>()), 0)
        let quarter = MonitoringResolution.quarterHour.rawValue
        let aggregates = try context.fetch(FetchDescriptor<MonitoringAggregateRecord>(predicate: #Predicate {
            $0.resolutionSeconds == quarter
        }))
        XCTAssertEqual(aggregates.count, 1_000)
        XCTAssertEqual(aggregates.reduce(0) { $0 + ($1.statistics[MonitoringMetric.cpuUsage.rawValue]?.sampleCount ?? 0) }, 12_000)
        print("Dense history fixture: heartbeat=\(heartbeats), max atomic main-thread unit=\(resumed.maximumAtomicUnitMilliseconds) ms, max commit=\(resumed.maximumCommittedBatchMilliseconds) ms")
    }

    func testPathologicalSingleHostBucketFailsWithoutPartialRetirement() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        let server = UUID()
        let count = MonitoringHistoryRepository.maximumAtomicBucketRows + 1
        try seed(count, server: server, context: context, date: start)
        let repository = MonitoringHistoryRepository(context: context)
        var policy = retainedPolicy
        policy.rawRetention = 60
        do {
            _ = try await repository.performBatchedMaintenance(policy: policy, now: start.addingTimeInterval(3_600))
            XCTFail("Pathological bucket must report a safe maintenance failure")
        } catch { }
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MonitoringSampleRecord>()), count)
        XCTAssertEqual(try repository.storageSummary().rawSampleCount, count)
        XCTAssertEqual(repository.largestAtomicRetirement, 0)
        XCTAssertFalse(context.hasChanges)
    }

    func testSecondRetirementReadFailureRollsBackBeforeNextSnapshot() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        let server = UUID()
        try seed(40, server: server, context: context, date: start)
        let clock = ManualMonitoringClock(now: start.addingTimeInterval(3_600))
        let repository = MonitoringHistoryRepository(context: context, clock: clock)
        var policy = retainedPolicy
        policy.rawRetention = 60
        repository.beforeFetch = {
            if !context.deletedModelsArray.isEmpty { throw CocoaError(.fileReadCorruptFile) }
        }
        do {
            _ = try await repository.performBatchedMaintenance(policy: policy, now: clock.now(), batchSize: 7)
            XCTFail("The second retirement fetch should fail")
        } catch { }
        repository.beforeFetch = nil
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MonitoringSampleRecord>()), 40)
        XCTAssertEqual(try cpuAggregate(context: context, server: server, resolution: .minute).sampleCount, 40)
        try repository.recordSnapshot(snapshot(at: clock.now(), cpu: 50), serverID: server)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MonitoringSampleRecord>()), 41)
        XCTAssertEqual(try repository.storageSummary().rawSampleCount, 41)
        _ = try await repository.performBatchedMaintenance(policy: policy, now: clock.now(), batchSize: 7)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MonitoringSampleRecord>()), 1)
        XCTAssertEqual(try cpuAggregate(context: context, server: server, resolution: .minute).sampleCount, 40)
    }

    func testEncodingFailureLeavesNoPendingAggregateForNextSnapshot() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        let server = UUID()
        try seed(40, server: server, context: context, date: start)
        let clock = ManualMonitoringClock(now: start.addingTimeInterval(3_600))
        let repository = MonitoringHistoryRepository(context: context, clock: clock)
        repository.beforeAggregateEncoding = { throw CocoaError(.coderInvalidValue) }
        do {
            _ = try await repository.performBatchedMaintenance(policy: retainedPolicy, now: clock.now(), batchSize: 7)
            XCTFail("Encoding failure must be reported")
        } catch { }
        repository.beforeAggregateEncoding = nil
        XCTAssertFalse(context.hasChanges)
        try repository.recordSnapshot(snapshot(at: clock.now(), cpu: 50), serverID: server)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MonitoringSampleRecord>()), 41)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MonitoringAggregateRecord>()), 0)
        XCTAssertEqual(try repository.storageSummary().rawSampleCount, 41)
    }

    func testSummaryCompletesWhileSnapshotsContinueAtEveryYield() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        let server = UUID()
        try seed(1_000, server: server, context: context, date: start)
        let clock = ManualMonitoringClock(now: start.addingTimeInterval(3_600))
        let repository = MonitoringHistoryRepository(context: context, clock: clock)
        let task = Task { try await repository.prepareStorageSummary(batchSize: 17) }
        var writes = 0
        while repository.summaryScanCount == 0, writes < 2_000 {
            try repository.recordSnapshot(snapshot(at: clock.now(), cpu: Double(writes % 100)), serverID: server)
            writes += 1
            await Task.yield()
        }
        XCTAssertEqual(repository.summaryScanCount, 1, "Accounting must finish before continuous writes stop")
        try await task.value
        XCTAssertGreaterThan(writes, 1)
        XCTAssertLessThan(writes, 2_000)
        let summary = try repository.storageSummary()
        XCTAssertEqual(summary.rawSampleCount, 1_000 + writes)
        let records = try context.fetch(FetchDescriptor<MonitoringSampleRecord>())
        let bytes = records.reduce(0) { $0 + 192 + $1.metricValuesData.count + $1.collectorID.utf8.count + $1.collectorVersion.utf8.count }
        XCTAssertEqual(summary.estimatedBytes, bytes)
    }

    private func assertLateSample(minuteRetention: TimeInterval, expectedResolution: MonitoringResolution) async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        let server = UUID()
        try seed(2, server: server, context: context, date: start)
        let clock = ManualMonitoringClock(now: start.addingTimeInterval(3_600))
        let repository = MonitoringHistoryRepository(context: context, clock: clock)
        var policy = retainedPolicy
        policy.rawRetention = 60
        policy.minuteRetention = minuteRetention
        _ = try await repository.performBatchedMaintenance(policy: policy, now: clock.now(), batchSize: 1)
        try repository.recordSnapshot(snapshot(at: start.addingTimeInterval(1), cpu: 99), serverID: server)
        _ = try await repository.performBatchedMaintenance(policy: policy, now: clock.now(), batchSize: 1)
        let stats = try cpuAggregate(context: context, server: server, resolution: expectedResolution)
        XCTAssertEqual(stats.sampleCount, 3)
        XCTAssertEqual(stats.average, 100.0 / 3, accuracy: 0.001)
        XCTAssertEqual(stats.last, 99)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MonitoringSampleRecord>()), 0)
        // A new service/repository must also understand the persisted compacted bucket.
        let reopened = MonitoringHistoryRepository(context: ModelContext(container), clock: clock)
        try reopened.recordSnapshot(snapshot(at: start.addingTimeInterval(-0.0), cpu: 20), serverID: server)
        _ = try await reopened.performBatchedMaintenance(policy: policy, now: clock.now(), batchSize: 1)
        let freshContext = ModelContext(container)
        let reopenedStats = try cpuAggregate(context: freshContext, server: server, resolution: expectedResolution)
        XCTAssertEqual(reopenedStats.sampleCount, 4)
        XCTAssertEqual(reopenedStats.last, 99)
    }

    private var retainedPolicy: MonitoringRetentionPolicy {
        MonitoringRetentionPolicy(rawRetention: 20_000, minuteRetention: 20_000,
                                  quarterHourRetention: 20_000, diskQuotaBytes: 100_000_000)
    }

    private func seed(_ count: Int, server: UUID, context: ModelContext, date: Date) throws {
        for index in 0..<count {
            context.insert(try MonitoringSampleRecord(serverID: server, capturedAt: date,
                collectorID: "fixture", collectorVersion: "1", quality: .normal, sourceDataAge: 0,
                metricValues: [MonitoringMetric.cpuUsage.rawValue: Double(index % 100)]))
        }
        try context.save()
    }

    private func cpuAggregate(context: ModelContext, server: UUID, resolution: MonitoringResolution) throws -> MonitoringAggregateStatistics {
        let seconds = resolution.rawValue
        let records = try context.fetch(FetchDescriptor<MonitoringAggregateRecord>(predicate: #Predicate {
            $0.serverID == server && $0.resolutionSeconds == seconds
        }, sortBy: [SortDescriptor(\.bucketStart)]))
        return try XCTUnwrap(records.first?.statistics[MonitoringMetric.cpuUsage.rawValue])
    }

    private func snapshot(at date: Date, cpu: Double) -> ServerSnapshot {
        var snapshot = ServerSnapshot.empty
        snapshot.capturedAt = date
        snapshot.cpuUsage = cpu
        return snapshot
    }
}

@MainActor
final class MacHistoryPerformanceTests: XCTestCase {
    func testHistorySummaryAndMaintenanceBenchmarks() async throws {
        guard ProcessInfo.processInfo.environment["SERVERDASH_RUN_LARGE_BENCHMARKS"] == "1" else {
            throw XCTSkip("Opt-in Release benchmark: SERVERDASH_RUN_LARGE_BENCHMARKS=1")
        }
        var results: [[String: Any]] = []
        for count in [10_000, 100_000] {
            let container = try PersistenceController.makeInMemoryContainer()
            let context = ModelContext(container)
            context.autosaveEnabled = false
            let server = UUID()
            let start = Date(timeIntervalSince1970: 36_000)
            for index in 0..<count {
                context.insert(try MonitoringSampleRecord(serverID: server,
                    capturedAt: start.addingTimeInterval(Double(index % 3_600)),
                    collectorID: "fixture", collectorVersion: "1", quality: .normal, sourceDataAge: 0,
                    metricValues: [MonitoringMetric.cpuUsage.rawValue: Double(index % 100)]))
                if index % 1_000 == 999 { try context.save() }
            }
            try context.save()
            let repository = MonitoringHistoryRepository(context: context)
            let preparation = ContinuousClock.now
            let prepareTask = Task { try await repository.prepareStorageSummary() }
            var concurrentWrites = 0
            let liveDate = start.addingTimeInterval(7_200)
            while repository.summaryScanCount == 0, concurrentWrites < 10_000 {
                var snapshot = ServerSnapshot.empty
                snapshot.capturedAt = liveDate
                snapshot.cpuUsage = Double(concurrentWrites % 100)
                try repository.recordSnapshot(snapshot, serverID: server)
                concurrentWrites += 1
                await Task.yield()
            }
            XCTAssertEqual(repository.summaryScanCount, 1, "100k accounting must progress during sustained writes")
            try await prepareTask.value
            let measuredCount = count + concurrentWrites
            let preparationMS = elapsedMS(since: preparation)
            var baseline: [Double] = [], optimized: [Double] = []
            for iteration in 0..<33 {
                let before = ContinuousClock.now
                // The previous history view rebuilt this full accounting pass on every chart refresh.
                let rows = try context.fetch(FetchDescriptor<MonitoringSampleRecord>())
                let bytes = rows.reduce(0) { $0 + 192 + $1.metricValuesData.count + $1.collectorID.utf8.count + $1.collectorVersion.utf8.count }
                let baselineMS = elapsedMS(since: before)
                let after = ContinuousClock.now
                let summary = try repository.storageSummary()
                let optimizedMS = elapsedMS(since: after)
                XCTAssertEqual(summary.rawSampleCount, measuredCount)
                XCTAssertEqual(summary.estimatedBytes, bytes)
                if iteration >= 3 { baseline.append(baselineMS); optimized.append(optimizedMS) }
                await Task.yield()
            }
            let maintenancePolicy = MonitoringRetentionPolicy(
                rawRetention: 100_000, minuteRetention: 100_000, quarterHourRetention: 100_000,
                diskQuotaBytes: 512 * 1_024 * 1_024)
            let maintenanceNow = start.addingTimeInterval(7_200)
            let maintenanceStart = ContinuousClock.now
            _ = try await repository.performBatchedMaintenance(policy: maintenancePolicy, now: maintenanceNow)
            let maintenanceMS = elapsedMS(since: maintenanceStart)
            let maintenanceComparison = try await compareQuietMaintenance(
                sourceContext: context, optimized: repository, policy: maintenancePolicy, now: maintenanceNow)
            var result: [String: Any] = [
                "seedSamples": count, "samples": measuredCount, "concurrentWritesDuringPreparation": concurrentWrites,
                "warmups": 3, "iterations": 30,
                "baselineSummaryMedianMS": percentile(baseline, fraction: 0.5),
                "baselineSummaryP95MS": percentile(baseline, fraction: 0.95),
                "cachedSummaryMedianMS": percentile(optimized, fraction: 0.5),
                "cachedSummaryP95MS": percentile(optimized, fraction: 0.95),
                "initialChunkedSummaryMS": preparationMS,
                "coldBatchedMaintenanceMS": maintenanceMS,
                "committedBatches": repository.maintenanceBatchCount,
                "maximumAtomicUnitMS": repository.maximumAtomicUnitMilliseconds,
                "maximumCommitMS": repository.maximumCommittedBatchMilliseconds,
                "notes": "Summary operations are synchronous MainActor occupied time; async preparation/maintenance are end-to-end elapsed time including yields. In-memory fixture; no UI, network or disk startup claim."
            ]
            result.merge(maintenanceComparison) { _, comparison in comparison }
            result["testHostResourceUsage"] = MacPerformanceResourceMetrics.cumulativeTestHostSnapshot()
            results.append(result)
            XCTAssertLessThan(percentile(optimized, fraction: 0.95), percentile(baseline, fraction: 0.95) * 0.7)
        }
        let output = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("serverdash-history-performance-benchmark.json")
        try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys]).write(to: output)
        print("History performance benchmark: \(output.path)")
    }

    /// Replay the retained synchronous algorithm against a separate store. The source fixture
    /// is copied once per size, not reconstructed for each sample; neither repository can update
    /// the other's cache or aggregate objects. All rounds use the same fixed retention cutoff.
    private func compareQuietMaintenance(
        sourceContext: ModelContext,
        optimized: MonitoringHistoryRepository,
        policy: MonitoringRetentionPolicy,
        now: Date
    ) async throws -> [String: Any] {
        let baselineContainer = try PersistenceController.makeInMemoryContainer()
        let baselineContext = ModelContext(baselineContainer)
        baselineContext.autosaveEnabled = false
        var cursor: UUID?
        var copied = 0
        while true {
            var descriptor: FetchDescriptor<MonitoringSampleRecord>
            if let cursor {
                descriptor = FetchDescriptor(predicate: #Predicate { $0.id > cursor }, sortBy: [SortDescriptor(\.id)])
            } else {
                descriptor = FetchDescriptor(sortBy: [SortDescriptor(\.id)])
            }
            descriptor.fetchLimit = 512
            let page = try sourceContext.fetch(descriptor)
            for source in page {
                baselineContext.insert(try MonitoringSampleRecord(
                    id: source.id, serverID: source.serverID, capturedAt: source.capturedAt,
                    collectorID: source.collectorID, collectorVersion: source.collectorVersion,
                    quality: source.quality, sourceDataAge: source.sourceDataAge,
                    metricValues: source.metricValues))
            }
            copied += page.count
            try baselineContext.save()
            cursor = page.last?.id ?? cursor
            if page.count < 512 { break }
            await Task.yield()
        }
        let baseline = MonitoringHistoryRepository(context: baselineContext)
        let initial = ContinuousClock.now
        _ = try baseline.performMaintenance(policy: policy, now: now)
        let baselineInitialMS = elapsedMS(since: initial)
        var legacyTimes: [Double] = [], batchedTimes: [Double] = []
        for iteration in 0..<33 {
            // This entire legacy call is one uninterrupted MainActor work unit.
            let legacyStart = ContinuousClock.now
            let legacyReport = try baseline.performMaintenance(policy: policy, now: now)
            let legacyMS = elapsedMS(since: legacyStart)
            await Task.yield()
            let batchedStart = ContinuousClock.now
            let batchedReport = try await optimized.performBatchedMaintenance(policy: policy, now: now)
            let batchedMS = elapsedMS(since: batchedStart)
            XCTAssertEqual(legacyReport.rawSamplesRemoved, 0)
            XCTAssertEqual(legacyReport.aggregatesRemoved, 0)
            XCTAssertEqual(batchedReport.rawSamplesRemoved, 0)
            XCTAssertEqual(batchedReport.aggregatesRemoved, 0)
            if iteration >= 3 {
                legacyTimes.append(legacyMS)
                batchedTimes.append(batchedMS)
            }
            await Task.yield()
        }
        let legacySummary = try baseline.storageSummary(policy: policy)
        let optimizedSummary = try optimized.storageSummary(policy: policy)
        XCTAssertEqual(legacySummary.rawSampleCount, copied)
        XCTAssertEqual(optimizedSummary.rawSampleCount, copied)
        XCTAssertEqual(legacySummary.aggregateCount, optimizedSummary.aggregateCount)
        XCTAssertEqual(legacySummary.gapCount, optimizedSummary.gapCount)
        let legacyP95 = percentile(legacyTimes, fraction: 0.95)
        let batchedP95 = percentile(batchedTimes, fraction: 0.95)
        XCTAssertLessThan(batchedP95, legacyP95 * 0.7, "Quiet maintenance should meet the thirty-percent hotspot target")
        return [
            "maintenanceWarmups": 3,
            "maintenanceIterations": 30,
            "maintenanceFixtureCopies": 1,
            "legacyInitialMaintenanceMS": baselineInitialMS,
            "legacyQuietMaintenanceMedianMS": percentile(legacyTimes, fraction: 0.5),
            "legacyQuietMaintenanceP95MS": legacyP95,
            "legacyQuietMaximumUninterruptedMainActorMS": legacyTimes.max() ?? 0,
            "batchedQuietMaintenanceMedianMS": percentile(batchedTimes, fraction: 0.5),
            "batchedQuietMaintenanceP95MS": batchedP95,
            "batchedQuietMaximumElapsedMS": batchedTimes.max() ?? 0,
            "batchedObservedMaximumAtomicUnitMS": optimized.maximumAtomicUnitMilliseconds,
            "batchedObservedMaximumCommitMS": optimized.maximumCommittedBatchMilliseconds,
            "maintenanceComparisonScope": "Separate in-memory stores and repositories, identical committed source frames, fixed cutoff, no new data or deletions during 3 warmups plus 30 measured rounds. The synchronous baseline replays the retained old maintenance API inside the same Release binary; it already benefits from the new summary cache and linear quota loop, so this is a conservative algorithm comparison, not a prior-binary measurement. Legacy call time is uninterrupted MainActor occupancy; batched elapsed can include async scheduling. Batched atomic-unit/commit maxima include initial compaction and these quiet rounds, not frame latency or total main-thread CPU."
        ]
    }

    func testHistoryQueryResponsivenessBenchmark() async throws {
        guard ProcessInfo.processInfo.environment["SERVERDASH_RUN_LARGE_BENCHMARKS"] == "1" else {
            throw XCTSkip("Opt-in Release query benchmark: SERVERDASH_RUN_LARGE_BENCHMARKS=1")
        }
        var reports: [[String: Any]] = []
        var comparisons: [(Double, Double, Double)] = []
        for count in [10_000, 100_000] {
            let container = try PersistenceController.makeInMemoryContainer()
            let context = ModelContext(container)
            context.autosaveEnabled = false
            let server = UUID(), start = Date(timeIntervalSince1970: 80_000)
            let end = start.addingTimeInterval(3_600)
            for index in 0..<count {
                context.insert(try MonitoringSampleRecord(serverID: server,
                    capturedAt: start.addingTimeInterval(Double(index) * 3_600 / Double(count - 1)),
                    collectorID: "fixture", collectorVersion: "1", quality: .normal, sourceDataAge: 0,
                    metricValues: [MonitoringMetric.cpuUsage.rawValue: Double(index % 100)]))
                if index % 1_000 == 999 { try context.save() }
            }
            for index in 0..<1_000 {
                let began = start.addingTimeInterval(Double(index) * 3.6 + 0.013)
                context.insert(MonitoringGapRecord(serverID: server, startedAt: began,
                    endedAt: began.addingTimeInterval(0.003), reason: .timeout,
                    collectorID: "fixture", collectorVersion: "1"))
            }
            try context.save()
            let repository = MonitoringHistoryRepository(context: context)
            let service = MacMonitoringHistoryService(repository: repository)
            var legacy: [Double] = [], optimized: [Double] = [], units: [Double] = []
            var samples: [[String: Any]] = []
            for iteration in 0..<33 {
                let baselineStart = ContinuousClock.now
                // Retained synchronous API replays the exact prior fetch/decode/segmentation algorithm.
                let expected = try repository.query(serverID: server, metric: .cpuUsage,
                    from: start, to: end, pixelWidth: 900)
                let baselineMS = elapsedMS(since: baselineStart)
                let optimizedStart = ContinuousClock.now
                let actual = try await service.query(serverID: server, metric: .cpuUsage,
                    from: start, to: end, pixelWidth: 900)
                let optimizedMS = elapsedMS(since: optimizedStart)
                let metrics = service.lastQueryMetrics
                XCTAssertEqual(actual.points, expected.points)
                XCTAssertEqual(actual.segments, expected.segments)
                XCTAssertEqual(actual.gaps, expected.gaps)
                XCTAssertLessThanOrEqual(metrics.largestPageRows, 256)
                XCTAssertEqual(repository.summaryScanCount, 0, "A chart query must not wait for storage accounting")
                if iteration >= 3 {
                    legacy.append(baselineMS); optimized.append(optimizedMS)
                    units.append(metrics.maximumMainActorUnitMilliseconds)
                    samples.append(["legacyMainActorUnitMS": baselineMS, "legacyEndToEndMS": baselineMS,
                        "optimizedMaximumMainActorUnitMS": metrics.maximumMainActorUnitMilliseconds,
                        "optimizedTotalMainActorMS": metrics.totalMainActorMilliseconds,
                        "optimizedEndToEndMS": optimizedMS, "pages": metrics.pageCount])
                }
                await Task.yield()
            }
            let beforeP95 = percentile(legacy, fraction: 0.95)
            let afterP95 = percentile(optimized, fraction: 0.95)
            let unitP95 = percentile(units, fraction: 0.95)
            comparisons.append((beforeP95, unitP95, afterP95))
            reports.append(["samples": count, "gaps": 1_000, "warmups": 3, "iterations": 30,
                "legacyMaximumMainActorUnitP95MS": beforeP95, "legacyEndToEndP95MS": beforeP95,
                "optimizedMaximumMainActorUnitP95MS": unitP95, "optimizedEndToEndP95MS": afterP95,
                "rawSamples": samples, "testHostResourceUsage": MacPerformanceResourceMetrics.cumulativeTestHostSnapshot(),
                "scope": "Same Release binary, in-memory committed data, old synchronous chart query versus bounded MainActor value reads plus background computation. Each optimized unit measures a fetch and DTO accumulation without an await; upper-bound reads are separate yielded units. End-to-end includes task scheduling. These are not window event-to-frame times or per-operation memory peaks."])
            let drained = await service.stopAndDrain(until: .now.advanced(by: .seconds(8)))
            XCTAssertTrue(drained)
        }
        let data = try JSONSerialization.data(withJSONObject: reports, options: [.prettyPrinted, .sortedKeys])
        let output = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("serverdash-history-query-benchmark.json")
        try data.write(to: output, options: .atomic)
        for (before, unit, endToEnd) in comparisons {
            XCTAssertLessThanOrEqual(unit, before * 0.7, "Maximum continuous MainActor P95 must improve by at least thirty percent")
            XCTAssertLessThanOrEqual(endToEnd, before * 1.1, "End-to-end P95 must stay within the ten-percent regression allowance")
        }
        print("History query benchmark: \(output.path)")
    }

    private func elapsedMS(since start: ContinuousClock.Instant) -> Double {
        let parts = start.duration(to: .now).components
        return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
    }

    private func percentile(_ values: [Double], fraction: Double) -> Double {
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(ceil(Double(sorted.count) * fraction)) - 1)]
    }
}
@MainActor
private final class HistoryQueryTestGate {
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    var waitingCount: Int { waiters.count }

    func wait() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                waiters[id] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
    }

    func release() {
        let pending = Array(waiters.values); waiters.removeAll()
        for continuation in pending { continuation.resume() }
    }
}

@MainActor
final class MacHistoryQueryTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 200_000)

    func testUUIDPagesKeepEveryEqualTimestampIncludingZeroUUID() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container), server = UUID()
        context.autosaveEnabled = false
        var ids: [String] = []
        for index in 0..<777 {
            let id = UUID(uuidString: String(format: "00000000-0000-0000-0000-%012x", index))!
            ids.append(id.uuidString)
            context.insert(try MonitoringSampleRecord(id: id, serverID: server, capturedAt: start,
                collectorID: "fixture", collectorVersion: "1", quality: .normal, sourceDataAge: 0,
                metricValues: [MonitoringMetric.cpuUsage.rawValue: Double(index)]))
        }
        context.insert(try MonitoringSampleRecord(serverID: UUID(), capturedAt: start,
            collectorID: "fixture", collectorVersion: "1", quality: .normal, sourceDataAge: 0,
            metricValues: [MonitoringMetric.cpuUsage.rawValue: 999]))
        try context.save()
        let service = MacMonitoringHistoryService(repository: MonitoringHistoryRepository(context: context))
        defer { service.cancelImmediately() }
        let series = try await service.query(serverID: server, metric: .cpuUsage,
            from: start.addingTimeInterval(-1), to: start.addingTimeInterval(1), pixelWidth: 10_000)
        XCTAssertEqual(series.points.map(\.id), ids)
        XCTAssertEqual(Set(series.points.map(\.id)).count, 777)
        XCTAssertEqual(series.points.map(\.average), (0..<777).map(Double.init))
        XCTAssertEqual(service.lastQueryMetrics.pageCount, 4)
        XCTAssertEqual(service.lastQueryMetrics.largestPageRows, 256)
        XCTAssertEqual(service.activeQueryReadCount, 0)
        XCTAssertEqual(service.activeQueryCount, 0)
    }

    func testMissingOrCorruptAggregateMetricFallsBackToRawButPartialCoverageDoesNot() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container), server = UUID()
        let repository = MonitoringHistoryRepository(context: context)
        let service = MacMonitoringHistoryService(repository: repository)
        defer { service.cancelImmediately() }
        context.insert(try raw(server: server, date: start.addingTimeInterval(10), value: 25))
        let aggregate = try MonitoringAggregateRecord(serverID: server, bucketStart: start,
            bucketEnd: start.addingTimeInterval(59), resolution: .minute,
            collectorID: "fixture", collectorVersion: "1", maximumSourceDataAge: 0,
            statistics: [MonitoringMetric.memoryUsage.rawValue: statistics(70)])
        context.insert(aggregate)
        let corrupt = try MonitoringAggregateRecord(serverID: server, bucketStart: start.addingTimeInterval(60),
            bucketEnd: start.addingTimeInterval(119), resolution: .minute,
            collectorID: "fixture", collectorVersion: "1", maximumSourceDataAge: 0, statistics: [:])
        corrupt.statisticsData = Data("corrupt-json".utf8); context.insert(corrupt)
        try context.save()
        let end = start.addingTimeInterval(86_400)
        let rawResult = try await service.query(serverID: server, metric: .cpuUsage,
                                               from: start, to: end, pixelWidth: 900)
        XCTAssertEqual(rawResult.resolution, .raw)
        XCTAssertEqual(rawResult.points.map(\.average), [25])
        assertEqual(rawResult, try repository.query(serverID: server, metric: .cpuUsage,
                                                    from: start, to: end, pixelWidth: 900))
        try aggregate.replace(bucketEnd: aggregate.bucketEnd, collectorID: "fixture", collectorVersion: "1",
                              maximumSourceDataAge: 0, statistics: [MonitoringMetric.cpuUsage.rawValue: statistics(90)])
        try context.save()
        let aggregateResult = try await service.query(serverID: server, metric: .cpuUsage,
                                                      from: end, to: start, pixelWidth: 900)
        XCTAssertEqual(aggregateResult.resolution, .minute)
        XCTAssertEqual(aggregateResult.points.map(\.average), [90])
        assertEqual(aggregateResult, try repository.query(serverID: server, metric: .cpuUsage,
                                                          from: start, to: end, pixelWidth: 900))
    }

    func testGapSweepAndDownsamplingMatchSynchronousBoundaryAndOverlapSemantics() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container), server = UUID()
        for index in 0..<1_000 {
            context.insert(try raw(server: server, date: start.addingTimeInterval(Double(index)), value: Double(index % 97)))
        }
        let intervals: [(Double, Double?)] = [(-30, -10), (-20, 0), (-5, 2), (1, 5),
            (2, 3), (20, 20), (40, 60), (45, 50), (500, 505), (998, nil), (1_000, 1_005), (1_001, nil)]
        for (index, interval) in intervals.enumerated() {
            context.insert(MonitoringGapRecord(serverID: server, startedAt: start.addingTimeInterval(interval.0),
                endedAt: interval.1.map { start.addingTimeInterval($0) },
                reason: index.isMultiple(of: 2) ? .sleeping : .timeout, collectorID: "fixture", collectorVersion: "1"))
        }
        try context.save()
        let repository = MonitoringHistoryRepository(context: context)
        let service = MacMonitoringHistoryService(repository: repository)
        defer { service.cancelImmediately() }
        let end = start.addingTimeInterval(1_000)
        for pixels in [1, 100, 2_000] {
            let expected = try repository.query(serverID: server, metric: .cpuUsage, from: start, to: end, pixelWidth: pixels)
            let actual = try await service.query(serverID: server, metric: .cpuUsage, from: start, to: end, pixelWidth: pixels)
            assertEqual(actual, expected)
            XCTAssertTrue(actual.gaps.contains { $0.end == start })
            XCTAssertTrue(actual.gaps.contains { $0.start == end && $0.end == end })
            XCTAssertFalse(actual.gaps.contains { $0.end < start || $0.start > end })
        }
    }

    func testAggregatePagesKeepWeightedStatisticsAndExtrema() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container), server = UUID()
        for index in 0..<700 {
            let began = start.addingTimeInterval(Double(index * 60))
            let value = Double(index)
            context.insert(try MonitoringAggregateRecord(serverID: server, bucketStart: began,
                bucketEnd: began.addingTimeInterval(59), resolution: .minute,
                collectorID: "fixture", collectorVersion: "1", maximumSourceDataAge: 0,
                statistics: [MonitoringMetric.cpuUsage.rawValue: MonitoringAggregateStatistics(
                    minimum: value - 1, maximum: value + 2, average: value + 0.5,
                    last: value + 0.25, sampleCount: index % 7 + 1)]))
        }
        try context.save()
        let repository = MonitoringHistoryRepository(context: context)
        let service = MacMonitoringHistoryService(repository: repository)
        defer { service.cancelImmediately() }
        let end = start.addingTimeInterval(86_400)
        let expected = try repository.query(serverID: server, metric: .cpuUsage, from: start, to: end, pixelWidth: 900)
        let actual = try await service.query(serverID: server, metric: .cpuUsage, from: start, to: end, pixelWidth: 900)
        assertEqual(actual, expected)
        XCTAssertEqual(actual.resolution, .minute)
        XCTAssertEqual(actual.points.first?.minimum, -1)
        XCTAssertEqual(actual.points.last?.maximum, 701)
        XCTAssertEqual(actual.points.reduce(0) { $0 + $1.sampleCount }, (0..<700).reduce(0) { $0 + $1 % 7 + 1 })
        XCTAssertEqual(service.lastQueryMetrics.pageCount, 3)
    }

    func testFixedUUIDUpperBoundDoesNotChaseNewArrivalsAndNextQuerySeesThem() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container), server = UUID()
        for index in 0..<600 {
            let id = UUID(uuidString: String(format: "00000000-0000-0000-0000-%012x", index))!
            context.insert(try MonitoringSampleRecord(id: id, serverID: server, capturedAt: start,
                collectorID: "fixture", collectorVersion: "1", quality: .normal, sourceDataAge: 0,
                metricValues: [MonitoringMetric.cpuUsage.rawValue: Double(index)]))
        }
        try context.save()
        let service = MacMonitoringHistoryService(repository: MonitoringHistoryRepository(context: context))
        defer { service.cancelImmediately() }
        var inserted = false
        service.afterQueryPage = {
            guard !inserted else { return }
            inserted = true
            context.insert(try MonitoringSampleRecord(id: UUID(uuidString: "ffffffff-ffff-ffff-ffff-ffffffffffff")!,
                serverID: server, capturedAt: self.start, collectorID: "fixture", collectorVersion: "1",
                quality: .normal, sourceDataAge: 0, metricValues: [MonitoringMetric.cpuUsage.rawValue: 999]))
            try context.save()
        }
        let first = try await service.query(serverID: server, metric: .cpuUsage,
            from: start, to: start, pixelWidth: 10_000)
        XCTAssertEqual(first.points.count, 600)
        XCTAssertEqual(service.lastQueryMetrics.pageCount, 3)
        let next = try await service.query(serverID: server, metric: .cpuUsage,
            from: start, to: start, pixelWidth: 10_000)
        XCTAssertEqual(next.points.count, 601)
        XCTAssertEqual(next.points.last?.average, 999)
    }

    func testCancelledPageReleasesLeaseAndStoppedServiceRejectsQueries() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container), server = UUID()
        for index in 0..<600 { context.insert(try raw(server: server, date: start, value: Double(index))) }
        try context.save()
        let service = MacMonitoringHistoryService(repository: MonitoringHistoryRepository(context: context))
        let gate = HistoryQueryTestGate()
        service.afterQueryPage = { try await gate.wait() }
        let task = Task { try await service.query(serverID: server, metric: .cpuUsage,
                                                  from: start, to: start, pixelWidth: 10_000) }
        await waitUntil { gate.waitingCount == 1 }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled query must throw") }
        catch is CancellationError { }
        XCTAssertEqual(service.lastQueryMetrics.pageCount, 1)
        XCTAssertEqual(service.activeQueryReadCount, 0)
        XCTAssertEqual(service.activeQueryCount, 0)
        XCTAssertFalse(context.hasChanges)
        let drained = await service.stopAndDrain(until: .now.advanced(by: .seconds(8)))
        XCTAssertTrue(drained)
        do { _ = try await service.query(serverID: server, metric: .cpuUsage, from: start, to: start, pixelWidth: 900)
            XCTFail("A stopped service cannot read") }
        catch is CancellationError { }
    }

    func testReservedMaintenanceRunsAfterCurrentReadAndBeforeLaterRead() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container), server = UUID()
        for index in 0..<600 {
            context.insert(try raw(server: server, date: start.addingTimeInterval(Double(index)), value: Double(index % 100)))
        }
        try context.save()
        let clock = ManualMonitoringClock(now: start.addingTimeInterval(3_600))
        let service = MacMonitoringHistoryService(repository: MonitoringHistoryRepository(context: context, clock: clock), clock: clock)
        let gate = HistoryQueryTestGate()
        var pauseFirstPage = true
        var runsAtPage: [Int] = []
        service.afterQueryPage = {
            runsAtPage.append(service.maintenanceRunCount)
            if pauseFirstPage {
                pauseFirstPage = false
                service.requestMaintenance()
                try await gate.wait()
            }
        }
        let first = Task { try await service.query(serverID: server, metric: .cpuUsage,
            from: start, to: start.addingTimeInterval(600), pixelWidth: 10_000) }
        await waitUntil { gate.waitingCount == 1 }
        let second = Task { try await service.query(serverID: server, metric: .cpuUsage,
            from: start, to: start.addingTimeInterval(600), pixelWidth: 10_000) }
        await waitUntil { service.activeQueryCount == 2 }
        XCTAssertEqual(service.activeQueryReadCount, 1)
        XCTAssertEqual(service.maintenanceRunCount, 0)
        let cancelledWaiter = Task { try await service.query(serverID: server, metric: .cpuUsage,
            from: start, to: start.addingTimeInterval(600), pixelWidth: 10_000) }
        await waitUntil { service.activeQueryCount == 3 }
        cancelledWaiter.cancel()
        do { _ = try await cancelledWaiter.value; XCTFail("Queued query must be individually cancellable") }
        catch is CancellationError { }
        XCTAssertEqual(service.activeQueryReadCount, 1)
        XCTAssertEqual(service.maintenanceRunCount, 0, "Cancelling a queued query must preserve the maintenance reservation")
        gate.release()
        let beforeMaintenance = try await first.value
        let afterMaintenance = try await second.value
        XCTAssertEqual(beforeMaintenance.points.count, 600)
        XCTAssertEqual(afterMaintenance.points, beforeMaintenance.points)
        XCTAssertEqual(service.maintenanceRunCount, 1)
        XCTAssertEqual(runsAtPage, [0, 0, 0, 1, 1, 1])
        XCTAssertEqual(service.activeQueryReadCount, 0)
        let drained = await service.stopAndDrain(until: .now.advanced(by: .seconds(8)))
        XCTAssertTrue(drained)
    }

    func testShutdownCancelsReaderMaintenanceAndWaitingReaderWithoutLeakingLeases() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container), server = UUID()
        for index in 0..<600 { context.insert(try raw(server: server, date: start, value: Double(index))) }
        try context.save()
        let service = MacMonitoringHistoryService(repository: MonitoringHistoryRepository(context: context))
        let gate = HistoryQueryTestGate()
        service.afterQueryPage = { try await gate.wait() }
        let first = Task { try await service.query(serverID: server, metric: .cpuUsage, from: start, to: start, pixelWidth: 900) }
        await waitUntil { gate.waitingCount == 1 }
        service.requestMaintenance()
        let second = Task { try await service.query(serverID: server, metric: .cpuUsage, from: start, to: start, pixelWidth: 900) }
        await waitUntil { service.activeQueryCount == 2 }
        let drained = await service.stopAndDrain(until: .now.advanced(by: .seconds(8)))
        XCTAssertTrue(drained)
        for task in [first, second] {
            do { _ = try await task.value; XCTFail("Shutdown must cancel both active and queued queries") }
            catch is CancellationError { }
        }
        XCTAssertEqual(service.activeQueryCount, 0)
        XCTAssertEqual(service.activeQueryReadCount, 0)
        XCTAssertEqual(gate.waitingCount, 0)
    }

    private func raw(server: UUID, date: Date, value: Double) throws -> MonitoringSampleRecord {
        try MonitoringSampleRecord(serverID: server, capturedAt: date, collectorID: "fixture", collectorVersion: "1",
            quality: .normal, sourceDataAge: 0, metricValues: [MonitoringMetric.cpuUsage.rawValue: value])
    }

    private func statistics(_ value: Double) -> MonitoringAggregateStatistics {
        MonitoringAggregateStatistics(minimum: value, maximum: value, average: value, last: value, sampleCount: 12)
    }

    private func assertEqual(_ actual: MonitoringHistorySeries, _ expected: MonitoringHistorySeries,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.metric, expected.metric, file: file, line: line)
        XCTAssertEqual(actual.resolution, expected.resolution, file: file, line: line)
        XCTAssertEqual(actual.points, expected.points, file: file, line: line)
        XCTAssertEqual(actual.segments, expected.segments, file: file, line: line)
        // Clipping can collapse distinct original starts; compare interval contents independently of tie order.
        XCTAssertEqual(actual.gaps.sorted { $0.id < $1.id }, expected.gaps.sorted { $0.id < $1.id }, file: file, line: line)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(condition(), "Expected query state was not reached", file: file, line: line)
    }
}

@MainActor
private final class HistoryLoaderTestQueries {
    var selections: [MonitoringHistorySelection] = []
    var pending: [Int: CheckedContinuation<MonitoringHistorySeries, Error>] = [:]
    func query(_ selection: MonitoringHistorySelection) async throws -> MonitoringHistorySeries {
        let index = selections.count
        selections.append(selection)
        // Intentionally allow a cancelled operation to finish, exercising the loader's generation guard.
        return try await withCheckedThrowingContinuation { pending[index] = $0 }
    }
    func finish(_ index: Int, value: Double) {
        guard let continuation = pending.removeValue(forKey: index) else { return }
        let point = MonitoringHistoryPoint(id: "\(value)", date: Date(timeIntervalSince1970: value),
            minimum: value, maximum: value, average: value, last: value, sampleCount: 1)
        continuation.resume(returning: MonitoringHistorySeries(metric: selections[index].metric,
            resolution: .raw, points: [point], segments: [[point]], gaps: []))
    }
}

@MainActor
final class MacHistoryLoaderTests: XCTestCase {
    func testImmediateSelectionChangeDoesNotStartCancelledQuery() async {
        let loader = MonitoringHistoryLoader(), queries = HistoryLoaderTestQueries()
        let first = selection(), second = selection()
        loader.select(first) { try await queries.query($0) }
        loader.select(second) { try await queries.query($0) }
        await waitUntil { queries.selections.count == 1 }
        XCTAssertEqual(queries.selections, [second])
        queries.finish(0, value: 2)
        await waitUntil { !loader.isLoading }
        loader.cancel()
    }

    func testImmediateCloseDoesNotStartCancelledQuery() async {
        let loader = MonitoringHistoryLoader(), queries = HistoryLoaderTestQueries()
        loader.select(selection()) { try await queries.query($0) }
        loader.cancel()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(queries.selections.isEmpty)
        XCTAssertFalse(loader.isLoading)
    }

    func testServerChangeSuppressesOldServerResult() async {
        let loader = MonitoringHistoryLoader(), queries = HistoryLoaderTestQueries()
        let first = selection(), second = selection()
        XCTAssertNotEqual(first.serverID, second.serverID)
        loader.select(first) { try await queries.query($0) }
        await waitUntil { queries.selections.count == 1 }
        loader.select(second) { try await queries.query($0) }
        await waitUntil { queries.selections.count == 2 }
        queries.finish(1, value: 2)
        await waitUntil { !loader.isLoading }
        queries.finish(0, value: 1)
        await Task.yield()
        XCTAssertEqual(queries.selections, [first, second])
        XCTAssertEqual(loader.series?.points.first?.average, 2)
        loader.cancel()
    }

    func testLiveRefreshesCoalesceAndPublishBeforeFollowingQuery() async {
        let loader = MonitoringHistoryLoader(), queries = HistoryLoaderTestQueries()
        loader.select(selection()) { try await queries.query($0) }
        await waitUntil { queries.selections.count == 1 }
        for _ in 0..<50 { loader.refresh() }
        XCTAssertEqual(queries.selections.count, 1)
        queries.finish(0, value: 1)
        await waitUntil { queries.selections.count == 2 }
        XCTAssertEqual(loader.series?.points.first?.average, 1)
        XCTAssertTrue(loader.isLoading)
        XCTAssertFalse(loader.isDisplayingPreviousSelection, "Live refreshes keep the same query conditions.")
        queries.finish(1, value: 2)
        await waitUntil { !loader.isLoading }
        XCTAssertEqual(queries.selections.count, 2)
        XCTAssertEqual(loader.series?.points.first?.average, 2)
        loader.cancel()
    }

    func testConditionChangesAndCloseSuppressObsoleteResultsWhileKeepingOldChart() async {
        let loader = MonitoringHistoryLoader(), queries = HistoryLoaderTestQueries()
        let serverID = UUID()
        let initial = selection(serverID: serverID)
        let changed = selection(serverID: serverID, metric: .memoryUsage)
        loader.select(initial) { try await queries.query($0) }
        await waitUntil { queries.selections.count == 1 }
        queries.finish(0, value: 1)
        await waitUntil { !loader.isLoading }
        loader.refresh()
        await waitUntil { queries.selections.count == 2 }
        loader.select(changed) { try await queries.query($0) }
        await waitUntil { queries.selections.count == 3 }
        XCTAssertEqual(loader.series?.points.first?.average, 1)
        XCTAssertEqual(loader.displayedSelection, initial)
        XCTAssertTrue(loader.isDisplayingPreviousSelection)
        queries.finish(2, value: 3)
        await waitUntil { !loader.isLoading }
        queries.finish(1, value: 2)
        await Task.yield()
        XCTAssertEqual(loader.series?.metric, .memoryUsage)
        XCTAssertEqual(loader.series?.points.first?.average, 3)
        XCTAssertEqual(loader.displayedSelection, changed)
        XCTAssertFalse(loader.isDisplayingPreviousSelection)
        loader.refresh()
        await waitUntil { queries.selections.count == 4 }
        loader.cancel()
        queries.finish(3, value: 4)
        await Task.yield()
        XCTAssertEqual(loader.series?.points.first?.average, 3)
        XCTAssertFalse(loader.isLoading)
    }

    func testFailedRangeChangeKeepsOriginalChartConditionsUntilRetrySucceeds() async {
        let loader = MonitoringHistoryLoader(), queries = HistoryLoaderTestQueries()
        let serverID = UUID()
        let original = selection(serverID: serverID)
        let changed = selection(serverID: serverID, range: .week)
        loader.select(original) { try await queries.query($0) }
        await waitUntil { queries.selections.count == 1 }
        queries.finish(0, value: 1)
        await waitUntil { !loader.isLoading }

        loader.select(changed) { try await queries.query($0) }
        await waitUntil { queries.selections.count == 2 }
        queries.pending.removeValue(forKey: 1)?.resume(throwing: CocoaError(.fileReadCorruptFile))
        await waitUntil { !loader.isLoading }
        XCTAssertNotNil(loader.loadError)
        XCTAssertEqual(loader.series?.points.first?.average, 1)
        XCTAssertEqual(loader.displayedSelection, original)
        XCTAssertTrue(loader.isDisplayingPreviousSelection)
        XCTAssertTrue(loader.displayedSelection?.displayTitle.contains("24 小时") == true)

        loader.retry()
        await waitUntil { queries.selections.count == 3 }
        XCTAssertEqual(loader.displayedSelection, original)
        queries.finish(2, value: 3)
        await waitUntil { !loader.isLoading }
        XCTAssertNil(loader.loadError)
        XCTAssertEqual(loader.displayedSelection, changed)
        XCTAssertFalse(loader.isDisplayingPreviousSelection)
        loader.cancel()
    }

    func testChangingHostDoesNotShowAnotherHostsLoadedChart() async {
        let loader = MonitoringHistoryLoader(), queries = HistoryLoaderTestQueries()
        loader.select(selection()) { try await queries.query($0) }
        await waitUntil { queries.selections.count == 1 }
        queries.finish(0, value: 1)
        await waitUntil { !loader.isLoading }
        XCTAssertNotNil(loader.series)

        loader.select(selection()) { try await queries.query($0) }
        XCTAssertNil(loader.series)
        XCTAssertNil(loader.displayedSelection)
        await waitUntil { queries.selections.count == 2 }
        queries.finish(1, value: 2)
        await waitUntil { !loader.isLoading }
        XCTAssertEqual(loader.displayedSelection, queries.selections[1])
        loader.cancel()
    }

    func testImmediateSummaryReplacementDoesNotStartObsoleteScan() async {
        let loader = MonitoringHistoryLoader()
        var calls: [String] = []
        let summary = MonitoringStorageSummary(rawSampleCount: 1, aggregateCount: 0,
            gapCount: 0, estimatedBytes: 100, quotaBytes: 1_000)
        loader.loadSummary { calls.append("old"); return summary }
        loader.loadSummary { calls.append("current"); return summary }
        await waitUntil { !loader.isSummaryLoading }
        XCTAssertEqual(calls, ["current"])
        XCTAssertEqual(loader.storageSummary, summary)
        loader.cancel()
    }

    func testImmediateCloseDoesNotStartSummaryScan() async {
        let loader = MonitoringHistoryLoader()
        var scanStarted = false
        loader.loadSummary {
            scanStarted = true
            throw CocoaError(.fileReadCorruptFile)
        }
        loader.cancel()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(scanStarted)
        XCTAssertFalse(loader.isSummaryLoading)
        XCTAssertNil(loader.storageError)
    }

    func testSlowAndFailedStorageSummaryDoNotBlockChartOrChangeQueryError() async {
        let loader = MonitoringHistoryLoader(), queries = HistoryLoaderTestQueries()
        let gate = HistoryQueryTestGate()
        loader.loadSummary {
            try await gate.wait()
            throw CocoaError(.fileReadCorruptFile)
        }
        loader.select(selection()) { try await queries.query($0) }
        await waitUntil { queries.selections.count == 1 && gate.waitingCount == 1 }
        queries.finish(0, value: 42)
        await waitUntil { !loader.isLoading }
        XCTAssertTrue(loader.isSummaryLoading)
        XCTAssertEqual(loader.series?.points.first?.average, 42)
        gate.release()
        await waitUntil { !loader.isSummaryLoading }
        XCTAssertNotNil(loader.storageError)
        XCTAssertNil(loader.loadError)
        XCTAssertEqual(loader.series?.points.first?.average, 42)
        loader.cancel()
    }

    private func selection(serverID: UUID = UUID(), metric: MonitoringMetric = .cpuUsage,
                           range: MonitoringHistoryRange = .day) -> MonitoringHistorySelection {
        MonitoringHistorySelection(serverID: serverID, metric: metric, range: range,
            customStart: Date(timeIntervalSince1970: 0), customEnd: Date(timeIntervalSince1970: 100))
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(condition(), "Expected loader state was not reached", file: file, line: line)
    }
}
#endif
