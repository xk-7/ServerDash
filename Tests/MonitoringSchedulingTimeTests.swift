import Foundation
import XCTest
@testable import ServerDash

final class MonitoringSchedulingTimeTests: XCTestCase {
    func testCalendarRollbackCannotDelayManualDispatchOrAutomaticBackoff() async throws {
        let clock = AdjustableCalendarClock()
        let host = UUID()
        let probe = DispatchProbe()
        let scheduler = MonitoringCoordinator(
            maximumConcurrency: 1,
            clock: clock,
            jitter: { _ in 0 },
            operation: { _, origin in await probe.collect(origin) }
        )
        addTeardownBlock { await scheduler.stop() }
        await scheduler.configure(targets: [.init(serverID: host, enabled: true)], interval: 30)
        try await waitForCompletion(1, probe: probe, scheduler: scheduler)

        let before = clock.now()
        clock.calendar.advance(by: -3_600)
        clock.elapsed.advance(by: 1)
        XCTAssertLessThan(clock.now(), before)
        let request = Task { await scheduler.refresh(serverIDs: [host]) }
        // Bound the wait even if a future regression compares the calendar to
        // the dispatch limiter and sleeps for the missing hour.
        try await waitForCompletion(2, probe: probe, scheduler: scheduler)
        let result = await request.value
        XCTAssertEqual(result, [host: false])

        clock.elapsed.advance(by: 4)
        await scheduler.setLowPowerMode(false)
        let beforeRetry = await probe.origins
        XCTAssertEqual(beforeRetry, [.automatic, .manual])

        clock.elapsed.advance(by: 1)
        await scheduler.setLowPowerMode(false)
        try await waitForCompletion(3, probe: probe, scheduler: scheduler)
        let afterRetry = await probe.origins
        XCTAssertEqual(afterRetry, [.automatic, .manual, .automatic])
    }

    private enum Failure: Error { case timedOut }

    private func waitForCompletion(
        _ count: Int, probe: DispatchProbe, scheduler: MonitoringCoordinator
    ) async throws {
        for _ in 0..<100 {
            if await probe.origins.count >= count {
                if await scheduler.activeCount == 0 { return }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw Failure.timedOut
    }
}

private actor DispatchProbe {
    private(set) var origins: [MonitoringRequestOrigin] = []

    func collect(_ origin: MonitoringRequestOrigin) -> Bool {
        origins.append(origin)
        return origin == .automatic
    }
}

private struct AdjustableCalendarClock: MonitoringClock {
    let calendar = ManualMonitoringClock(now: Date(timeIntervalSince1970: 10_000))
    let elapsed = ManualMonitoringClock(now: Date(timeIntervalSince1970: 10_000))

    func now() -> Date { calendar.now() }
    func scheduleNow() -> Date { elapsed.now() }
    func sleep(for duration: TimeInterval) async throws { try await elapsed.sleep(for: duration) }
}
