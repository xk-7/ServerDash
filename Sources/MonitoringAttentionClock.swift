import Combine
import Foundation

/// A single alarm for the fleet. Only collect the inputs needed for attention;
/// neither a clock wake nor a sample needs to fetch records or rebuild the dashboard.
@MainActor
final class MonitoringAttentionClock: ObservableObject {
    private struct Target {
        var enabled: Bool
        var baseline: Date
        var snapshotAt: Date?
        var hasCurrentSample = false
        var failure: MonitoringFailure?
        var refreshing = false

        mutating func beginGrace(at now: Date) {
            baseline = now
            hasCurrentSample = false
        }

        mutating func read(
            _ state: ServerRenderState, at now: Date, suspended: Bool, sampleArrived: Bool = false
        ) {
            refreshing = state.isRefreshing
            // Cancellation during a local outage is not a remote observation.
            guard !suspended else { return }
            let capturedAt = state.hasSnapshot ? state.snapshot.capturedAt : nil
            if sampleArrived || capturedAt != snapshotAt {
                snapshotAt = capturedAt
                hasCurrentSample = capturedAt != nil
                // Wall timestamps are for display and may even repeat after a
                // clock adjustment. Measure elapsed time from receipt instead.
                if hasCurrentSample { baseline = now }
            }
            failure = state.monitoringFailure
        }
    }

    private(set) var stateByID: [UUID: MonitoringAttention] = [:]
    private(set) var attentionIDs: Set<UUID> = []
    private(set) var retryableIDs: Set<UUID> = []
    private(set) var busyAttentionIDs: Set<UUID> = []
    private(set) var isOffline = false
    private var sleeping = false
    var isSuspended: Bool { isOffline || sleeping }

    private let clock: any MonitoringClock
    private var lastScheduleDate: Date?
    private var targets: [UUID: Target] = [:]
    private var threshold: TimeInterval?
    private var deadlines: [UUID: Date] = [:]
    private var nextCheck: Date?
    private var scheduledAt: Date?
    private var alarm: Task<Void, Never>?
    private var stopped = false
    private var announced = false

    #if SERVERDASH_MAC_QA
    // Observing this clock must not trigger an extra tick or a grid redraw.
    // A due alarm has to finish on its normal scheduling path before the
    // fixture can acknowledge the new instant to the UI test.
    var didEvaluateForQA: (() -> Void)?
    var evaluatedModeForQA: String? {
        if isOffline { return "离线" }
        if sleeping { return "睡眠" }
        guard threshold != nil else { return "手动" }
        if let nextCheck, nextCheck <= clock.scheduleNow() { return nil }
        return "自动"
    }
    #endif

    init(clock: any MonitoringClock) {
        self.clock = clock
    }

    deinit { alarm?.cancel() }

    private nonisolated static func staleThreshold(for interval: TimeInterval) -> TimeInterval? {
        guard interval > 0, (3 * interval).isFinite else { return nil }
        return max(60, 3 * interval)
    }

    /// Snapshot-only consumers have no activation time to use for an absent sample.
    nonisolated static func isStale(
        lastSuccessfulAt: Date?,
        interval: TimeInterval,
        now: Date
    ) -> Bool {
        guard let lastSuccessfulAt, let threshold = staleThreshold(for: interval) else { return false }
        return now >= lastSuccessfulAt.addingTimeInterval(threshold)
    }

    func attention(for serverID: UUID) -> MonitoringAttention {
        stateByID[serverID] ?? .waiting
    }

    /// Local connectivity and in-flight work are separate from reason eligibility.
    func isRetryable(_ serverID: UUID) -> Bool {
        retryableIDs.contains(serverID)
    }

    private func scheduleNow() -> Date {
        let now = clock.scheduleNow()
        // SystemMonitoringClock is monotonic. A custom clock may use calendar
        // time for both purposes; retain already elapsed grace on a rollback.
        if let previous = lastScheduleDate, now < previous {
            let correction = now.timeIntervalSince(previous)
            for id in targets.keys { targets[id]?.baseline.addTimeInterval(correction) }
            for id in deadlines.keys { deadlines[id]?.addTimeInterval(correction) }
            nextCheck?.addTimeInterval(correction)
        }
        lastScheduleDate = now
        return now
    }

    func configure(
        targets schedule: [MonitoringScheduleTarget],
        interval: TimeInterval,
        states: [UUID: ServerRuntimeState]
    ) {
        guard !stopped else { return }
        defer { finishBatch() }
        let now = scheduleNow()
        let wasManual = threshold == nil
        threshold = Self.staleThreshold(for: interval)
        let ids = Set(schedule.map(\.serverID))
        for id in targets.keys where !ids.contains(id) { discard(id) }
        for item in schedule {
            let id = item.serverID
            var target = targets[id] ?? Target(enabled: item.enabled, baseline: now)
            if item.enabled && (!target.enabled || (wasManual && threshold != nil)) {
                target.beginGrace(at: now)
            }
            target.enabled = item.enabled
            if let state = states[id]?.renderState {
                target.read(state, at: now, suspended: isSuspended)
            }
            reconcile(id, target, at: now)
        }
    }

    func update(serverID: UUID, state: ServerRenderState, sampleArrived: Bool = false) {
        guard !stopped else { return }
        defer { finishBatch() }
        let now = scheduleNow()
        guard var target = targets[serverID] else { return }
        target.read(state, at: now, suspended: isSuspended, sampleArrived: sampleArrived)
        reconcile(serverID, target, at: now)
    }

    func remove(serverID: UUID) {
        guard targets[serverID] != nil else { return }
        defer { finishBatch() }
        discard(serverID)
    }

    private func discard(_ id: UUID) {
        announceChange()
        targets[id] = nil
        deadlines[id] = nil
        stateByID[id] = nil
        attentionIDs.remove(id)
        retryableIDs.remove(id)
        busyAttentionIDs.remove(id)
    }

    func setSleeping(_ sleeping: Bool) {
        setSuspension(offline: isOffline, sleeping: sleeping)
    }

    func setNetworkAvailable(_ available: Bool) {
        setSuspension(offline: !available, sleeping: sleeping)
    }

    private func setSuspension(offline: Bool, sleeping: Bool) {
        guard !stopped, offline != isOffline || sleeping != self.sleeping else { return }
        defer { finishBatch() }
        announceChange()
        isOffline = offline
        self.sleeping = sleeping
        guard !isSuspended else { return }
        // Only the last overlapping suspension ending restarts grace. An outage
        // cannot repair a host that already needed attention before it started.
        let now = scheduleNow()
        for id in targets.keys {
            guard var target = targets[id], target.enabled else { continue }
            if stateByID[id] != .stale { target.beginGrace(at: now) }
            reconcile(id, target, at: now)
        }
    }

    private func reconcile(_ id: UUID, _ target: Target, at now: Date) {
        targets[id] = target
        var stale = false
        var deadline: Date?
        if target.enabled, target.failure == nil, let threshold {
            let due = target.baseline.addingTimeInterval(threshold)
            stale = isSuspended ? stateByID[id] == .stale : now >= due
            if !isSuspended && !stale {
                deadline = due
                nextCheck = min(nextCheck ?? due, due)
            }
        }
        deadlines[id] = deadline
        let result = MonitoringAttention.resolve(
            monitoringEnabled: target.enabled,
            failure: target.failure,
            hasSample: target.hasCurrentSample,
            isStale: stale
        )
        let busy = result.needsAttention && target.refreshing
        guard stateByID[id] != result || busyAttentionIDs.contains(id) != busy else { return }
        announceChange()
        stateByID[id] = result
        if result.needsAttention { attentionIDs.insert(id) } else { attentionIDs.remove(id) }
        if result.canRetry { retryableIDs.insert(id) } else { retryableIDs.remove(id) }
        if busy { busyAttentionIDs.insert(id) } else { busyAttentionIDs.remove(id) }
    }

    /// Also used with the injected clock for deterministic lifecycle tests.
    func tick() {
        guard !stopped, !isSuspended else { return }
        defer { finishBatch() }
        let now = scheduleNow()
        nextCheck = nil
        for (id, deadline) in deadlines {
            if deadline > now {
                nextCheck = min(nextCheck ?? deadline, deadline)
            } else if let target = targets[id] {
                reconcile(id, target, at: now)
            }
        }
    }

    /// A burst of simultaneous deadlines should cause just one UI invalidation.
    private func announceChange() {
        guard !announced else { return }
        announced = true
        objectWillChange.send()
    }

    private func finishBatch() {
        #if SERVERDASH_MAC_QA
        defer { didEvaluateForQA?() }
        #endif
        announced = false
        // A newer sample can push a deadline later. Keep an earlier wake in
        // that case, avoiding a task cancellation and re-arm on every sample.
        if deadlines.isEmpty || isSuspended || stopped { nextCheck = nil }
        guard nextCheck != scheduledAt else { return }
        alarm?.cancel()
        alarm = nil
        scheduledAt = nextCheck
        guard let nextCheck else { return }
        let clock = self.clock
        alarm = Task { [weak self] in
            let delay = nextCheck.timeIntervalSince(clock.scheduleNow())
            if delay > 0 {
                do { try await clock.sleep(for: min(delay, 86_400)) }
                catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            self.scheduledAt = nil
            self.tick()
        }
    }

    func stop() {
        stopped = true
        finishBatch()
    }
}
