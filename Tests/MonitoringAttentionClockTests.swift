import Combine
import Foundation
import XCTest
@testable import ServerDash

@MainActor
final class MonitoringAttentionClockTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 30_000)
    private let id = UUID()
    private var enabled: MonitoringScheduleTarget { .init(serverID: id, enabled: true) }
    private var paused: MonitoringScheduleTarget { .init(serverID: id, enabled: false) }

    private func makeClock() -> (ManualMonitoringClock, MonitoringAttentionClock) {
        let clock = ManualMonitoringClock(now: start)
        return (clock, MonitoringAttentionClock(clock: clock))
    }

    private func sample(at date: Date) -> ServerRenderState {
        var state = ServerRenderState()
        state.status = .online
        state.lastSuccessfulMonitorAt = date
        state.snapshot.capturedAt = date
        return state
    }

    func testNoFirstSampleGetsStartupGraceEvenWithOldPersistedSuccess() {
        let (clock, attention) = makeClock()
        var initial = ServerRenderState()
        initial.lastSuccessfulMonitorAt = start.addingTimeInterval(-86_400)
        let states = [id: ServerRuntimeState(serverID: id, initial: initial)]
        attention.configure(targets: [enabled], interval: 5, states: states)
        XCTAssertEqual(attention.attention(for: id), .waiting)
        clock.advance(by: 59)
        attention.tick()
        XCTAssertEqual(attention.attention(for: id), .waiting)
        XCTAssertTrue(attention.attentionIDs.isEmpty)

        // Saving an unrelated host or reconfiguring before a retry cannot extend grace.
        let other = MonitoringScheduleTarget(serverID: UUID(), enabled: true)
        attention.configure(targets: [other, enabled, enabled], interval: 5, states: states)
        clock.advance(by: 1)
        attention.tick()
        XCTAssertEqual(attention.attention(for: id), .stale)
        XCTAssertEqual(attention.attentionIDs, [id])
        XCTAssertEqual(attention.retryableIDs, [id])
        XCTAssertEqual(attention.attention(for: other.serverID), .waiting)
    }

    func testTripleIntervalBoundaryAndNewSampleMovesDeadline() {
        let (clock, attention) = makeClock()
        attention.configure(targets: [enabled], interval: 30, states: [:])
        clock.advance(by: 89)
        attention.tick()
        XCTAssertEqual(attention.attention(for: id), .waiting)
        let snapshot = sample(at: clock.now())
        attention.update(serverID: id, state: snapshot)
        clock.advance(by: 1)
        attention.tick()
        XCTAssertEqual(attention.attention(for: id), .healthy)
        clock.advance(by: 88)
        attention.tick()
        XCTAssertFalse(snapshot.isStale(refreshInterval: 30, now: clock.now()))
        XCTAssertEqual(attention.attention(for: id), .healthy)
        clock.advance(by: 1)
        attention.tick()
        XCTAssertTrue(snapshot.isStale(refreshInterval: 30, now: clock.now()))
        XCTAssertEqual(attention.attention(for: id), .stale)
    }

    func testSnapshotThresholdIsInclusiveAndManualDoesNotAge() {
        let snapshot = sample(at: start)
        XCTAssertFalse(snapshot.isStale(refreshInterval: 1, now: start.addingTimeInterval(59.9)))
        XCTAssertTrue(snapshot.isStale(refreshInterval: 1, now: start.addingTimeInterval(60)))
        for interval in [0.0, -1, .infinity, .nan] {
            XCTAssertFalse(snapshot.isStale(refreshInterval: interval, now: start.addingTimeInterval(86_400)))
        }
    }

    func testLowPowerUsesTwiceTheEffectivePeriodWithoutResettingLastSample() {
        let (clock, attention) = makeClock()
        let normal = MonitoringScheduleTarget.effectiveInterval(30, lowPowerMode: false)
        let lowPower = MonitoringScheduleTarget.effectiveInterval(30, lowPowerMode: true)
        XCTAssertEqual(normal, 30)
        XCTAssertEqual(lowPower, 60)
        attention.configure(targets: [enabled], interval: normal, states: [:])
        attention.update(serverID: id, state: sample(at: clock.now()))
        clock.advance(by: 89)
        attention.configure(targets: [enabled], interval: lowPower, states: [:])
        clock.advance(by: 90)
        attention.tick()
        XCTAssertEqual(attention.attention(for: id), .healthy)
        clock.advance(by: 1)
        attention.tick()
        XCTAssertEqual(attention.attention(for: id), .stale)
    }

    func testElapsedTimeSurvivesWallClockJumpsAndRepeatedSampleTimestamp() async throws {
        let wall = ManualMonitoringClock(now: start)
        let elapsed = ManualMonitoringClock(now: start)
        let clock = AttentionSplitClock(wall: wall, elapsed: elapsed)
        let attention = MonitoringAttentionClock(clock: clock)
        defer { attention.stop() }
        attention.configure(targets: [enabled], interval: 5, states: [:])
        let original = sample(at: wall.now())
        attention.update(serverID: id, state: original)
        try await waitUntil { elapsed.pendingSleepCount == 1 }
        wall.advance(by: 3_600)
        elapsed.advance(by: 59)
        attention.tick()
        XCTAssertEqual(attention.attention(for: id), .healthy)
        wall.advance(by: -7_200)
        elapsed.advance(by: 1)
        try await waitUntil { attention.attention(for: self.id) == .stale }

        // A successful collection can have an older or even identical wall timestamp.
        let corrected = sample(at: wall.now())
        attention.update(serverID: id, state: corrected, sampleArrived: true)
        elapsed.advance(by: 59)
        attention.tick()
        XCTAssertEqual(attention.attention(for: id), .healthy)
        elapsed.advance(by: 1)
        attention.tick()
        XCTAssertEqual(attention.attention(for: id), .stale)
        attention.update(serverID: id, state: corrected, sampleArrived: true)
        XCTAssertEqual(attention.attention(for: id), .healthy)
    }

    func testInjectedClockRollbackPreservesAlreadyElapsedGrace() {
        let (clock, attention) = makeClock()
        attention.configure(targets: [enabled], interval: 5, states: [:])
        clock.advance(by: 59)
        attention.tick()
        clock.advance(by: -3_600)
        attention.tick()
        XCTAssertEqual(attention.attention(for: id), .waiting)
        clock.advance(by: 1)
        attention.tick()
        XCTAssertEqual(attention.attention(for: id), .stale)
    }

    func testGlobalManualDisablesExpiryButNotFailuresAndAutoRestartsGrace() {
        let (clock, attention) = makeClock()
        let failed = UUID()
        let schedule = [enabled, .init(serverID: failed, enabled: true)]
        attention.configure(targets: schedule, interval: 5, states: [:])
        var failure = ServerRenderState()
        failure.monitoringFailure = .timeout
        attention.update(serverID: failed, state: failure)
        clock.advance(by: 60)
        attention.tick()
        XCTAssertEqual(attention.attentionIDs, [id, failed])
        attention.configure(targets: schedule, interval: 0, states: [:])
        clock.advance(by: 86_400)
        attention.tick()
        XCTAssertEqual(attention.attentionIDs, [failed])
        XCTAssertEqual(attention.attention(for: failed), .failed(.timeout))
        attention.configure(targets: schedule, interval: 5, states: [:])
        clock.advance(by: 59)
        attention.tick()
        XCTAssertEqual(attention.attentionIDs, [failed])
        clock.advance(by: 1)
        attention.tick()
        XCTAssertEqual(attention.attentionIDs, [id, failed])
    }

    func testPausedHostIsExcludedThroughManualFailureAndSuccessAndGetsGraceOnEnable() {
        let (clock, attention) = makeClock()
        attention.configure(targets: [paused], interval: 5, states: [:])
        var failure = ServerRenderState()
        failure.monitoringFailure = .authentication
        attention.update(serverID: id, state: failure)
        XCTAssertEqual(attention.attention(for: id), .paused)
        XCTAssertTrue(attention.attentionIDs.isEmpty)
        attention.update(serverID: id, state: sample(at: clock.now()))
        clock.advance(by: 120)
        attention.tick()
        XCTAssertEqual(attention.attention(for: id), .paused)
        attention.configure(targets: [enabled], interval: 5, states: [:])
        clock.advance(by: 59)
        attention.tick()
        XCTAssertEqual(attention.attention(for: id), .waiting)
        clock.advance(by: 1)
        attention.tick()
        XCTAssertEqual(attention.attention(for: id), .stale)
    }

    func testOfflineDoesNotCreateFailuresOrExpiryAndRetainsExistingProblemsUntilSuccess() {
        let (clock, attention) = makeClock()
        let stale = UUID(), protected = UUID()
        let schedule = [id, stale, protected].map { MonitoringScheduleTarget(serverID: $0, enabled: true) }
        attention.configure(targets: schedule, interval: 5, states: [:])
        var failure = ServerRenderState()
        failure.monitoringFailure = .hostKeyChanged
        attention.update(serverID: protected, state: failure)
        clock.advance(by: 59)
        attention.update(serverID: id, state: sample(at: clock.now()))
        clock.advance(by: 1)
        attention.tick()
        XCTAssertEqual(attention.attentionIDs, [stale, protected])
        attention.setNetworkAvailable(false)
        XCTAssertTrue(attention.isOffline)
        XCTAssertTrue(attention.isSuspended)
        clock.advance(by: 3_600)
        failure.monitoringFailure = .network
        attention.update(serverID: id, state: failure)
        attention.update(serverID: protected, state: failure)
        attention.tick()
        XCTAssertEqual(attention.attentionIDs, [stale, protected])
        XCTAssertEqual(attention.attention(for: protected), .failed(.hostKeyChanged))
        attention.setNetworkAvailable(true)
        XCTAssertFalse(attention.isOffline)
        XCTAssertEqual(attention.attention(for: id), .waiting)
        XCTAssertEqual(attention.attention(for: stale), .stale)
        XCTAssertEqual(attention.retryableIDs, [stale])
        attention.update(serverID: stale, state: sample(at: clock.now()))
        attention.update(serverID: protected, state: sample(at: clock.now()))
        XCTAssertTrue(attention.attentionIDs.isEmpty)
        clock.advance(by: 59)
        attention.tick()
        XCTAssertTrue(attention.attentionIDs.isEmpty)
        clock.advance(by: 1)
        attention.tick()
        XCTAssertEqual(attention.attentionIDs, [id, stale, protected])
    }

    func testOverlappingSleepAndOutageRestartGraceOnlyOnceWhenBothEnd() {
        for wakeLast in [true, false] {
            let (clock, attention) = makeClock()
            attention.configure(targets: [enabled], interval: 5, states: [:])
            clock.advance(by: 58)
            attention.setSleeping(true)
            attention.setNetworkAvailable(false)
            if wakeLast { attention.setNetworkAvailable(true) } else { attention.setSleeping(false) }
            XCTAssertTrue(attention.isSuspended)
            clock.advance(by: 600)
            attention.tick()
            XCTAssertTrue(attention.attentionIDs.isEmpty)
            if wakeLast { attention.setSleeping(false) } else { attention.setNetworkAvailable(true) }
            XCTAssertFalse(attention.isSuspended)
            clock.advance(by: 59)
            attention.tick()
            XCTAssertTrue(attention.attentionIDs.isEmpty)
            attention.setNetworkAvailable(true)
            attention.setSleeping(false)
            clock.advance(by: 1)
            attention.tick()
            XCTAssertEqual(attention.attention(for: id), .stale)
        }
    }

    func testRefreshingKeepsMembershipAndProtectedReasonsOverrideStale() {
        let (clock, attention) = makeClock()
        attention.configure(targets: [enabled], interval: 5, states: [:])
        var state = sample(at: clock.now())
        attention.update(serverID: id, state: state)
        clock.advance(by: 60)
        attention.tick()
        state.isRefreshing = true
        attention.update(serverID: id, state: state)
        XCTAssertEqual(attention.attention(for: id), .stale)
        XCTAssertEqual(attention.busyAttentionIDs, [id])
        XCTAssertTrue(attention.isRetryable(id))
        state.isRefreshing = false
        state.monitoringFailure = .authentication
        attention.update(serverID: id, state: state)
        XCTAssertEqual(attention.attention(for: id), .failed(.authentication))
        XCTAssertEqual(attention.attentionIDs, [id])
        XCTAssertFalse(attention.isRetryable(id))
        XCTAssertTrue(attention.busyAttentionIDs.isEmpty)
        attention.update(serverID: id, state: sample(at: clock.now()))
        XCTAssertEqual(attention.attention(for: id), .healthy)
        XCTAssertTrue(attention.attentionIDs.isEmpty)
    }

    func testRemovedTargetsIgnoreLateUpdatesAndReadmissionHasFreshGrace() {
        let (clock, attention) = makeClock()
        attention.configure(targets: [enabled], interval: 5, states: [:])
        clock.advance(by: 60)
        attention.tick()
        attention.remove(serverID: id)
        var failure = ServerRenderState()
        failure.monitoringFailure = .timeout
        attention.update(serverID: id, state: failure)
        XCTAssertTrue(attention.stateByID.isEmpty)
        XCTAssertTrue(attention.retryableIDs.isEmpty)
        attention.configure(targets: [enabled], interval: 5, states: [:])
        XCTAssertEqual(attention.attention(for: id), .waiting)
        attention.configure(targets: [], interval: 5, states: [:])
        clock.advance(by: 60)
        attention.tick()
        XCTAssertTrue(attention.stateByID.isEmpty)
    }

    func testOneAlarmAndOnePublicationForOneThousandExpirations() async throws {
        let (clock, attention) = makeClock()
        defer { attention.stop() }
        let schedule = (0..<1_000).map { _ in MonitoringScheduleTarget(serverID: UUID(), enabled: true) }
        var changes = 0
        let observer = attention.objectWillChange.sink { changes += 1 }
        defer { observer.cancel() }
        attention.configure(targets: schedule, interval: 5, states: [:])
        XCTAssertEqual(changes, 1)
        try await waitUntil { clock.pendingSleepCount == 1 }
        clock.advance(by: 59)
        attention.tick()
        var refreshing = ServerRenderState()
        refreshing.isRefreshing = true
        attention.update(serverID: schedule[0].serverID, state: refreshing)
        XCTAssertEqual(changes, 1, "An ordinary refresh must not invalidate the dashboard projection.")
        clock.advance(by: 1)
        // No explicit tick. The real alarm must expire the entire batch.
        try await waitUntil { attention.attentionIDs.count == schedule.count }
        XCTAssertEqual(changes, 2)
        XCTAssertEqual(attention.busyAttentionIDs, [schedule[0].serverID])
        XCTAssertEqual(clock.pendingSleepCount, 0)
    }

    func testAlarmRearmsAfterSuccessButMetadataAndRefreshActivityDoNotExtendDeadline() async throws {
        let (clock, attention) = makeClock()
        defer { attention.stop() }
        attention.configure(targets: [enabled], interval: 5, states: [:])
        attention.update(serverID: id, state: sample(at: clock.now()))
        try await waitUntil { clock.pendingSleepCount == 1 }
        var changes = 0
        let observer = attention.objectWillChange.sink { changes += 1 }
        defer { observer.cancel() }

        clock.advance(by: 40)
        var next = sample(at: clock.now())
        attention.update(serverID: id, state: next, sampleArrived: true)
        clock.advance(by: 20)
        try await waitUntil { clock.pendingSleepCount == 1 }
        clock.advance(by: 39)
        next.isRefreshing = true
        next.capabilities = ServerCapabilities()
        attention.update(serverID: id, state: next)
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(attention.attention(for: id), .healthy)

        clock.advance(by: 1)
        try await waitUntil { attention.attention(for: self.id) == .stale }
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(attention.busyAttentionIDs, [id])
    }

    func testShutdownCancelsTheAlarmAndRejectsSubsequentUpdates() async throws {
        let (clock, attention) = makeClock()
        attention.configure(targets: [enabled], interval: 5, states: [:])
        try await waitUntil { clock.pendingSleepCount == 1 }
        attention.stop()
        try await waitUntil { clock.pendingSleepCount == 0 }
        clock.advance(by: 600)
        attention.tick()
        attention.setNetworkAvailable(false)
        attention.update(serverID: id, state: sample(at: clock.now()))
        XCTAssertFalse(attention.isOffline)
        XCTAssertEqual(attention.attention(for: id), .waiting)
    }

    private func waitUntil(
        file: StaticString = #filePath, line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for the attention alarm.", file: file, line: line)
    }
}

private struct AttentionSplitClock: MonitoringClock {
    let wall: ManualMonitoringClock
    let elapsed: ManualMonitoringClock

    func now() -> Date { wall.now() }
    func scheduleNow() -> Date { elapsed.now() }
    func sleep(for duration: TimeInterval) async throws {
        try await elapsed.sleep(for: duration)
    }
}
