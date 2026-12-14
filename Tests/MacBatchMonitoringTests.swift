import SwiftData
import XCTest
@testable import ServerDash

final class MacBatchMonitoringTests: XCTestCase {
    func testContextActionScopePreservesSelectedBatchAndIsolatesUnselectedHost() {
        let selectedIDs: Set<String> = ["SSH/first", "RDP/second"]
        XCTAssertEqual(MachineBatchActionScope.targets(clickedID: "SSH/first", selection: selectedIDs), selectedIDs)
        XCTAssertEqual(MachineBatchActionScope.targets(clickedID: "VNC/third", selection: selectedIDs), ["VNC/third"])
        XCTAssertEqual(MachineBatchActionScope.targets(clickedID: "SERIAL/fourth", selection: []), ["SERIAL/fourth"])
    }

    private enum SaveFailure: Error { case fixture }
    private enum ScheduleFailure: Error { case timedOut }

    @MainActor func testMixedProtocolsChangeOnlySelectedSSHAndSaveBeforeOneReconcile() throws {
        let enabled = server("Enabled", enabled: true)
        let paused = server("Paused", enabled: false)
        let unselected = server("Unselected", enabled: true)
        let rdp = try RDPConnectionRecord(name: "RDP", host: "192.0.2.11", username: "fixture")
        let vnc = VNCConnectionRecord(name: "VNC", host: "192.0.2.12")
        let serial = SerialConnectionRecord(name: "Serial")
        let selected: [WorkbenchMachine] = [.ssh(enabled), .ssh(paused), .rdp(rdp), .vnc(vnc), .serial(serial)]
        let batch = MachineBatchMonitoring(
            machines: selected + [.ssh(enabled), .ssh(unselected)],
            selectedIDs: Set(selected.map(\.id)).union(["SSH/removed-record"])
        )
        var calls: [String] = []

        let changedCount = try batch.apply(enabled: false, save: {
            XCTAssertFalse(enabled.enableDashboardMonitor)
            XCTAssertFalse(paused.enableDashboardMonitor)
            calls.append("save")
        }, reconcile: { calls.append("reconcile") })

        XCTAssertEqual(batch.count, 2, "Repeated rows and unsupported protocols must not inflate the SSH count.")
        XCTAssertEqual(changedCount, 1)
        XCTAssertEqual(calls, ["save", "reconcile"])
        XCTAssertTrue(unselected.enableDashboardMonitor)
        XCTAssertEqual(rdp.name, "RDP")
        XCTAssertEqual(vnc.name, "VNC")
        XCTAssertEqual(serial.name, "Serial")
    }

    @MainActor func testSaveFailureRestoresOnlyMonitoringFieldsAndSkipsReconcile() throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let enabled = server("Enabled", enabled: true)
        let paused = server("Paused", enabled: false)
        let unrelated = server("Unrelated", enabled: true)
        [enabled, paused, unrelated].forEach { context.insert($0) }
        try context.save()
        enabled.notes = "Pending note owned by another editor"
        unrelated.name = "Pending unrelated rename"
        let rows: [WorkbenchMachine] = [.ssh(enabled), .ssh(paused)]
        let batch = MachineBatchMonitoring(machines: rows, selectedIDs: Set(rows.map(\.id)))
        var saves = 0, reconciles = 0

        XCTAssertThrowsError(try batch.apply(enabled: false, save: {
            saves += 1
            throw SaveFailure.fixture
        }, reconcile: { reconciles += 1 }))

        XCTAssertEqual(saves, 1)
        XCTAssertEqual(reconciles, 0)
        XCTAssertTrue(enabled.enableDashboardMonitor)
        XCTAssertFalse(paused.enableDashboardMonitor)
        XCTAssertEqual(enabled.notes, "Pending note owned by another editor")
        XCTAssertEqual(unrelated.name, "Pending unrelated rename")
        XCTAssertTrue(context.hasChanges, "Failure must not roll back another editor's unsaved fields.")
    }

    @MainActor func testCapturedTargetsSurviveSelectionChangesDuringSave() throws {
        let first = server("First", enabled: true), second = server("Second", enabled: true)
        let rows: [WorkbenchMachine] = [.ssh(first), .ssh(second)]
        var selection: Set<String> = [rows[0].id]
        let batch = MachineBatchMonitoring(machines: rows, selectedIDs: selection)
        let count = try batch.apply(enabled: false, save: {
            selection = [rows[1].id]
        }, reconcile: {})

        XCTAssertEqual(count, 1)
        XCTAssertFalse(first.enableDashboardMonitor)
        XCTAssertTrue(second.enableDashboardMonitor)
        XCTAssertEqual(selection, [rows[1].id])
    }

    @MainActor func testAlreadyMatchingAndUnsupportedSelectionsDoNotSaveOrReconfigure() throws {
        let paused = server("Paused", enabled: false)
        let vnc = WorkbenchMachine.vnc(VNCConnectionRecord(name: "VNC", host: "192.0.2.12"))
        let rows: [WorkbenchMachine] = [.ssh(paused), vnc]
        let batches = [
            MachineBatchMonitoring(machines: rows, selectedIDs: Set(rows.map(\.id))),
            MachineBatchMonitoring(machines: rows, selectedIDs: [vnc.id]),
            MachineBatchMonitoring(machines: rows, selectedIDs: [])
        ]
        for batch in batches {
            XCTAssertEqual(try batch.apply(enabled: false, save: {
                XCTFail("A no-op must not save.")
            }, reconcile: { XCTFail("A no-op must not reconfigure monitoring.") }), 0)
        }
    }

    @MainActor func testSavedBatchInvalidatesMonitoringFiltersAndPersistsAllTargetsTogether() throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let first = server("First", enabled: true), second = server("Second", enabled: true)
        let records = [first, second]
        records.forEach { context.insert($0) }
        try context.save()
        let rows = records.map(WorkbenchMachine.ssh)
        let ids = Set(rows.map(\.id))
        let cache = MachineBrowserProjectionCache()
        func inputs() -> [MachineBrowserItem] {
            zip(rows, records).map { row, server in
                MachineBrowserItem(id: row.id, name: server.name, address: server.host,
                                   group: "默认分组", tags: [], notes: "", kind: "SSH",
                                   createdAt: server.createdAt, monitoringEnabled: server.enableDashboardMonitor)
            }
        }
        _ = cache.resolve(items: inputs(), groups: [])
        XCTAssertEqual(Set(cache.filteredIDs(.init(monitoring: "enabled"))), ids)
        let batch = MachineBatchMonitoring(machines: rows, selectedIDs: ids)
        XCTAssertEqual(try batch.apply(enabled: false, save: { try context.save() }, reconcile: {}), 2)

        _ = cache.resolve(items: inputs(), groups: [])
        XCTAssertTrue(cache.filteredIDs(.init(monitoring: "enabled")).isEmpty)
        XCTAssertEqual(Set(cache.filteredIDs(.init(monitoring: "disabled"))), ids)
        XCTAssertEqual(cache.buildCount, 2, "Changed membership must invalidate the existing projection cache.")
        let reloaded = try ModelContext(container).fetch(FetchDescriptor<ServerRecord>())
        XCTAssertEqual(reloaded.count, 2)
        XCTAssertTrue(reloaded.allSatisfy { !$0.enableDashboardMonitor })

        var reconciles = 0
        XCTAssertEqual(try batch.apply(enabled: true, save: { try context.save() }, reconcile: { reconciles += 1 }), 2)
        XCTAssertEqual(reconciles, 1)
        _ = cache.resolve(items: inputs(), groups: [])
        XCTAssertEqual(Set(cache.filteredIDs(.init(monitoring: "enabled"))), ids)
        XCTAssertTrue(cache.filteredIDs(.init(monitoring: "disabled")).isEmpty)
        let enabledAgain = try ModelContext(container).fetch(FetchDescriptor<ServerRecord>())
        XCTAssertTrue(enabledAgain.allSatisfy(\.enableDashboardMonitor))
    }

    func testDisablingBatchCancelsRunningAndAutomaticQueueButPreservesManualRefresh() async throws {
        let runningID = UUID(), automaticID = UUID(), manualID = UUID()
        let ids = [runningID, automaticID, manualID]
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let probe = BatchMonitoringOperationProbe()
        let coordinator = MonitoringCoordinator(maximumConcurrency: 1, clock: clock, jitter: { _ in 0 }) {
            await probe.run(serverID: $0, origin: $1)
        }
        addTeardownBlock {
            await coordinator.stop()
            await probe.finishAll()
        }
        await coordinator.configure(targets: ids.map { .init(serverID: $0, enabled: true) }, interval: 5)
        try await Self.waitForSchedule { await probe.startedIDs() == [runningID] }
        let initiallyQueued = await coordinator.queuedCount
        XCTAssertEqual(initiallyQueued, 2)

        let queuedManual = Task { await coordinator.refresh(serverIDs: [manualID]) }
        try await Self.waitForSchedule { await coordinator.waiterCount(for: manualID) == 1 }
        await coordinator.configure(targets: ids.map { .init(serverID: $0, enabled: false) }, interval: 5)
        try await Self.waitForSchedule { await probe.wasCancelled(serverID: runningID) }
        let queuedAfterDisable = await coordinator.queuedCount
        let automaticPriority = await coordinator.queuedPriority(for: automaticID)
        let manualPriority = await coordinator.queuedPriority(for: manualID)
        XCTAssertEqual(queuedAfterDisable, 1)
        XCTAssertNil(automaticPriority, "Pausing the batch must discard periodic work that has not started.")
        XCTAssertEqual(manualPriority, .manual, "An explicit refresh already waiting must remain available.")

        // Model a collector that reports success after cancellation instead of exiting immediately.
        clock.advance(by: 1)
        await probe.finish(serverID: runningID)
        try await Self.waitForSchedule { await probe.startedIDs() == [runningID, manualID] }
        await probe.finish(serverID: manualID)
        let queuedManualResult = await queuedManual.value
        XCTAssertEqual(queuedManualResult[manualID], true)
        try await Self.waitForSchedule { await coordinator.activeCount == 0 }
        clock.advance(by: 100)
        await coordinator.setLowPowerMode(false)
        let queuedAfterLateCompletion = await coordinator.queuedCount
        let activeAfterLateCompletion = await coordinator.activeCount
        XCTAssertEqual(queuedAfterLateCompletion, 0, "Late completion must not restore periodic work for paused targets.")
        XCTAssertEqual(activeAfterLateCompletion, 0)

        let newManual = Task { await coordinator.refresh(serverIDs: [automaticID]) }
        try await Self.waitForSchedule { await probe.startedIDs() == [runningID, manualID, automaticID] }
        await probe.finish(serverID: automaticID)
        let newManualResult = await newManual.value
        let origins = await probe.startedOrigins()
        let remainingQueue = await coordinator.queuedCount
        XCTAssertEqual(newManualResult[automaticID], true)
        XCTAssertEqual(origins, [.automatic, .manual, .manual])
        XCTAssertEqual(remainingQueue, 0)
    }

    func testReconfiguringAnotherHostDoesNotCancelARunningManualRefreshOfAPausedHost() async throws {
        let pausedID = UUID(), otherID = UUID()
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let probe = BatchMonitoringOperationProbe()
        let coordinator = MonitoringCoordinator(maximumConcurrency: 2, clock: clock, jitter: { _ in 0 }) {
            await probe.run(serverID: $0, origin: $1)
        }
        addTeardownBlock {
            await coordinator.stop()
            await probe.finishAll()
        }
        await coordinator.configure(targets: [.init(serverID: pausedID, enabled: false),
                                              .init(serverID: otherID, enabled: false)], interval: 5)
        let manual = Task { await coordinator.refresh(serverIDs: [pausedID]) }
        try await Self.waitForSchedule { await probe.startedIDs() == [pausedID] }

        // Batch-enable only the other host, then pause it again.
        await coordinator.configure(targets: [.init(serverID: pausedID, enabled: false),
                                              .init(serverID: otherID, enabled: true)], interval: 5)
        await coordinator.configure(targets: [.init(serverID: pausedID, enabled: false),
                                              .init(serverID: otherID, enabled: false)], interval: 5)
        let cancelled = await probe.wasCancelled(serverID: pausedID)
        XCTAssertFalse(cancelled, "an unrelated host's switch must not cancel B's manual refresh")

        await probe.finish(serverID: pausedID)
        let result = await manual.value
        XCTAssertEqual(result, [pausedID: true], "the waiter receives exactly one result")
        let waiters = await coordinator.waiterCount(for: pausedID)
        XCTAssertEqual(waiters, 0)
    }

    func testPausingAHostStillCancelsItsOwnRunningCollection() async throws {
        let serverID = UUID()
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let probe = BatchMonitoringOperationProbe()
        let coordinator = MonitoringCoordinator(maximumConcurrency: 1, clock: clock, jitter: { _ in 0 }) {
            await probe.run(serverID: $0, origin: $1)
        }
        addTeardownBlock {
            await coordinator.stop()
            await probe.finishAll()
        }
        await coordinator.configure(targets: [.init(serverID: serverID, enabled: true)], interval: 0)
        let manual = Task { await coordinator.refresh(serverIDs: [serverID]) }
        try await Self.waitForSchedule { await probe.startedIDs() == [serverID] }
        await coordinator.configure(targets: [.init(serverID: serverID, enabled: false)], interval: 0)
        try await Self.waitForSchedule { await probe.wasCancelled(serverID: serverID) }
        await probe.finish(serverID: serverID)
        _ = await manual.value
    }

    func testEnablingBatchWithZeroIntervalKeepsAutomaticCollectionOff() async throws {
        let serverID = UUID()
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let probe = BatchMonitoringOperationProbe()
        let coordinator = MonitoringCoordinator(maximumConcurrency: 1, clock: clock, jitter: { _ in 0 }) {
            await probe.run(serverID: $0, origin: $1)
        }
        addTeardownBlock {
            await coordinator.stop()
            await probe.finishAll()
        }
        await coordinator.configure(targets: [.init(serverID: serverID, enabled: false)], interval: 0)
        await coordinator.configure(targets: [.init(serverID: serverID, enabled: true)], interval: 0)
        clock.advance(by: 100)
        await coordinator.setLowPowerMode(false)
        let initiallyActive = await coordinator.activeCount
        let initiallyQueued = await coordinator.queuedCount
        let initialStarts = await probe.startedIDs()
        XCTAssertEqual(initiallyActive, 0)
        XCTAssertEqual(initiallyQueued, 0)
        XCTAssertTrue(initialStarts.isEmpty, "Enabling targets must respect the global automatic-refresh off setting.")

        let manual = Task { await coordinator.refresh(serverIDs: [serverID]) }
        try await Self.waitForSchedule { await probe.startedIDs() == [serverID] }
        await probe.finish(serverID: serverID)
        let result = await manual.value
        try await Self.waitForSchedule { await coordinator.activeCount == 0 }
        clock.advance(by: 100)
        await coordinator.setLowPowerMode(false)
        let finalQueue = await coordinator.queuedCount
        let finalActive = await coordinator.activeCount
        let origins = await probe.startedOrigins()
        XCTAssertEqual(result[serverID], true)
        XCTAssertEqual(origins, [.manual])
        XCTAssertEqual(finalQueue, 0, "Completing a manual refresh must not create a periodic follow-up when interval is zero.")
        XCTAssertEqual(finalActive, 0)
    }

    private static func waitForSchedule(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @Sendable () async -> Bool
    ) async throws {
        for _ in 0..<400 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for the controlled monitoring operation.", file: file, line: line)
        throw ScheduleFailure.timedOut
    }

    @MainActor private func server(_ name: String, enabled: Bool) -> ServerRecord {
        ServerRecord(name: name, host: "192.0.2.10", username: "fixture", enableDashboardMonitor: enabled)
    }
}

private actor BatchMonitoringOperationProbe {
    private var starts: [(UUID, MonitoringRequestOrigin)] = []
    private var pending: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var cancelledIDs: Set<UUID> = []
    private var closed = false

    func run(serverID: UUID, origin: MonitoringRequestOrigin) async -> Bool {
        guard !closed else { return false }
        starts.append((serverID, origin))
        return await withTaskCancellationHandler {
            await withCheckedContinuation { pending[serverID] = $0 }
        } onCancel: {
            Task { await self.recordCancellation(serverID: serverID) }
        }
    }

    func startedIDs() -> [UUID] { starts.map { $0.0 } }
    func startedOrigins() -> [MonitoringRequestOrigin] { starts.map { $0.1 } }
    func wasCancelled(serverID: UUID) -> Bool { cancelledIDs.contains(serverID) }

    func finish(serverID: UUID) {
        pending.removeValue(forKey: serverID)?.resume(returning: true)
    }

    func finishAll() {
        closed = true
        let continuations = Array(pending.values)
        pending.removeAll()
        continuations.forEach { $0.resume(returning: false) }
    }

    private func recordCancellation(serverID: UUID) {
        cancelledIDs.insert(serverID)
    }
}
