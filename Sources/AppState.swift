import Foundation
import Network
import os
import SwiftData

enum MonitoringRequestPriority: Int, Comparable, Sendable {
    case retry = 0
    case background = 1
    case visible = 2
    case selected = 3
    case manual = 4

    static func < (lhs: MonitoringRequestPriority, rhs: MonitoringRequestPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

enum MonitoringRequestOrigin: Sendable, Equatable {
    case automatic
    case manual
}

struct MonitoringScheduleTarget: Sendable, Equatable {
    let serverID: UUID
    /// Controls periodic scheduling; an explicit manual refresh remains available.
    let enabled: Bool
    /// A new connection configuration is a different owner, even for the same UUID.
    var generation: UInt64 = 0
    var allowsAutomaticRetry = true

    static func effectiveInterval(_ interval: TimeInterval, lowPowerMode: Bool) -> TimeInterval {
        max(0, interval) * (lowPowerMode ? 2 : 1)
    }
}

enum MonitoringCollectionOutcome: Sendable, Equatable {
    case success
    case failure
    case requiresAction
    case skippedProtected
    case busy
    case discarded

    // Unattempted entries are counted as skipped by DashboardRetryState.
    var retryResult: Bool? {
        switch self {
        case .success: true
        case .failure, .requiresAction: false
        case .discarded, .skippedProtected, .busy: nil
        }
    }
}

struct MonitoringSchedule: Sendable {
    let targets: [MonitoringScheduleTarget]
    let interval: TimeInterval
    let revision: UInt64
}

enum MonitoringBackoff {
    static let delays: [TimeInterval] = [5, 15, 30, 60, 300]

    static func delay(after failureCount: Int) -> TimeInterval {
        guard failureCount > 0 else { return 0 }
        return delays[min(failureCount - 1, delays.count - 1)]
    }
}

private enum MonitoringSuspensionReason: Hashable {
    case sleep
    case network
}

actor MonitoringCoordinator {
    static let maximumDispatchesPerSecond: Double = 24

    typealias Operation = @Sendable (UUID, MonitoringRequestOrigin) async -> Bool
    typealias Collection = @Sendable (UUID, MonitoringRequestOrigin, UInt64) async -> MonitoringCollectionOutcome
    typealias ReservedCollection = @Sendable (UUID, MonitoringRequestOrigin, UInt64, UUID?) async -> MonitoringCollectionOutcome
    typealias Jitter = @Sendable (ClosedRange<TimeInterval>) -> TimeInterval

    private struct TargetState {
        var target: MonitoringScheduleTarget
        var failureCount = 0
        var retryNotBefore: Date?
        var canSchedule: Bool { target.enabled && target.allowsAutomaticRetry }
    }

    private struct QueueEntry {
        let serverID: UUID
        var priority: MonitoringRequestPriority
        var notBefore: Date
        let sequence: UInt64
        var automatic: Bool
        var reservationID: UUID?
    }

    /// Owned only by this actor. All rows in a dashboard selection share a
    /// continuation and a single scheduling pass.
    private final class RefreshBatch {
        private var remaining: Set<UUID>
        private var results: [UUID: MonitoringCollectionOutcome] = [:]
        private let continuation: CheckedContinuation<[UUID: MonitoringCollectionOutcome], Never>

        init(serverIDs: [UUID], continuation: CheckedContinuation<[UUID: MonitoringCollectionOutcome], Never>) {
            remaining = Set(serverIDs)
            self.continuation = continuation
        }

        func finish(_ serverID: UUID, outcome: MonitoringCollectionOutcome) {
            guard remaining.remove(serverID) != nil else { return }
            results[serverID] = outcome
            if remaining.isEmpty { continuation.resume(returning: results) }
        }
    }

    private let baseMaximumConcurrency: Int
    private let collection: ReservedCollection
    private let jitter: Jitter
    private let clock: any MonitoringClock
    private var targets: [UUID: TargetState] = [:]
    private var queue: [UUID: QueueEntry] = [:]
    private var running: [UUID: Task<Void, Never>] = [:]
    private var waiters: [UUID: [UUID: RefreshBatch]] = [:]
    private var visibleServerIDs: Set<UUID> = []
    private var selectedServerID: UUID?
    private var wakeTask: Task<Void, Never>?
    private var suspensionReasons: Set<MonitoringSuspensionReason> = []
    private var configuredInterval: TimeInterval = 5
    private var lowPowerMode = false
    private var sequence: UInt64 = 0
    private var stopped = false
    private var nextDispatchDate = Date.distantPast
    private var lastScheduleDate: Date?
    private var scheduleRevision: UInt64 = 0

    init(
        maximumConcurrency: Int = 5,
        clock: any MonitoringClock = SystemMonitoringClock(),
        jitter: @escaping Jitter = { range in Double.random(in: range) },
        operation: @escaping Operation
    ) {
        self.init(maximumConcurrency: maximumConcurrency, clock: clock, jitter: jitter) { id, origin, _ in
            await operation(id, origin) ? .success : .failure
        }
    }

    init(
        maximumConcurrency: Int = 5,
        clock: any MonitoringClock = SystemMonitoringClock(),
        jitter: @escaping Jitter = { range in Double.random(in: range) },
        collection: @escaping Collection
    ) {
        self.init(maximumConcurrency: maximumConcurrency, clock: clock, jitter: jitter) { id, origin, generation, _ in
            await collection(id, origin, generation)
        }
    }

    init(
        maximumConcurrency: Int = 5,
        clock: any MonitoringClock = SystemMonitoringClock(),
        jitter: @escaping Jitter = { range in Double.random(in: range) },
        reservedCollection: @escaping ReservedCollection
    ) {
        baseMaximumConcurrency = max(1, maximumConcurrency)
        self.clock = clock
        self.jitter = jitter
        self.collection = reservedCollection
    }

    var activeCount: Int { running.count }
    var queuedCount: Int { queue.count }
    func queuedPriority(for serverID: UUID) -> MonitoringRequestPriority? {
        queue[serverID]?.priority
    }
    func waiterCount(for serverID: UUID) -> Int {
        waiters[serverID]?.count ?? 0
    }

    func configure(
        targets newTargets: [MonitoringScheduleTarget],
        interval: TimeInterval,
        revision: UInt64? = nil,
        dispatchImmediately: Bool = true
    ) {
        if let revision {
            guard revision > scheduleRevision, !stopped else { return }
            scheduleRevision = revision
        }
        stopped = false
        configuredInterval = max(0, interval)
        let newIDs = Set(newTargets.map(\.serverID))
        let removedIDs = Set(targets.keys).subtracting(newIDs)
        for serverID in removedIDs {
            discardTarget(serverID)
        }

        for target in newTargets {
            if let old = targets[target.serverID], old.target.generation != target.generation {
                discardTarget(target.serverID)
            }
            let wasEnabled = targets[target.serverID]?.target.enabled
            var state = targets[target.serverID] ?? TargetState(target: target)
            let wasProtected = !state.target.allowsAutomaticRetry
            state.target = target
            // Unrelated reconfiguration can carry a snapshot taken before a
            // credential or key failure. Only a fresh sample may lift its hold.
            if wasProtected { state.target.allowsAutomaticRetry = false }
            targets[target.serverID] = state
            if !state.canSchedule || configuredInterval == 0 {
                if queue[target.serverID]?.automatic == true {
                    queue[target.serverID] = nil
                }
                // Pausing stops the host's in-flight collection. A host that was
                // already paused keeps its explicit manual refresh when an
                // unrelated host's setting triggers a full reconfiguration.
                if !target.enabled, wasEnabled == true, let active = running[target.serverID],
                   !active.isCancelled {
                    active.cancel()
                    resumeWaiters(for: target.serverID, outcome: .discarded)
                }
                continue
            }
            if !isSuspended, queue[target.serverID] == nil, running[target.serverID]?.isCancelled != false {
                enqueueAutomatic(
                    target.serverID,
                    priority: basePriority(for: target.serverID),
                    delay: initialStagger()
                )
            }
        }
        if dispatchImmediately { pump() }
    }

    func refresh(
        serverIDs: [UUID],
        priority: MonitoringRequestPriority = .manual,
        generations: [UUID: UInt64]? = nil,
        schedule: MonitoringSchedule? = nil
    ) async -> [UUID: Bool] {
        let outcomes = await refreshOutcomes(
            serverIDs: serverIDs, priority: priority, generations: generations, schedule: schedule
        )
        return outcomes.mapValues { $0 == .success }
    }

    /// The dashboard needs to distinguish an attempted failure from a
    /// reservation dropped before dispatch. Keep the existing Bool API intact.
    func refreshOutcomes(
        serverIDs: [UUID],
        priority: MonitoringRequestPriority = .manual,
        generations: [UUID: UInt64]? = nil,
        schedule: MonitoringSchedule? = nil,
        reservationID: UUID? = nil
    ) async -> [UUID: MonitoringCollectionOutcome] {
        guard !serverIDs.isEmpty else { return [:] }
        let batchID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Reconcile and promote in the same actor turn. No automatic
                // collection can slip in between a user's click and this batch.
                if let schedule {
                    configure(
                        targets: schedule.targets, interval: schedule.interval,
                        revision: schedule.revision, dispatchImmediately: false
                    )
                }
                let batch = RefreshBatch(serverIDs: serverIDs, continuation: continuation)
                let now = scheduleNow()
                var seen = Set<UUID>()
                for serverID in serverIDs where seen.insert(serverID).inserted {
                    guard !Task.isCancelled, !isSuspended, !stopped,
                          let target = targets[serverID]?.target,
                          generations == nil || generations?[serverID] == target.generation else {
                        batch.finish(serverID, outcome: .discarded)
                        continue
                    }
                    // The actor can have dispatched work that has not yet set
                    // the main actor's busy flag. A dashboard click cannot take
                    // credit for that work, or take over another reservation.
                    if reservationID != nil,
                       running[serverID]?.isCancelled == false || queue[serverID]?.automatic == false {
                        batch.finish(serverID, outcome: .busy)
                        continue
                    }
                    waiters[serverID, default: [:]][batchID] = batch
                    enqueue(serverID, priority: priority, notBefore: now, automatic: false, reservationID: reservationID)
                }
                pump()
            }
        } onCancel: {
            Task {
                await self.cancelBatch(
                    batchID, serverIDs: serverIDs, ownsCollection: reservationID != nil
                )
            }
        }
    }

    func setSelectedServerID(_ serverID: UUID?) {
        selectedServerID = serverID
        if let serverID {
            promote(serverID: serverID, to: .selected)
        }
    }

    func setVisible(_ visible: Bool, serverID: UUID) {
        if visible {
            visibleServerIDs.insert(serverID)
            promote(serverID: serverID, to: .visible)
        } else {
            visibleServerIDs.remove(serverID)
        }
    }

    func setSleeping(_ sleeping: Bool) {
        setSuspended(sleeping, reason: .sleep)
    }

    func setNetworkAvailable(_ available: Bool) {
        setSuspended(!available, reason: .network)
    }

    func setLowPowerMode(_ enabled: Bool) {
        lowPowerMode = enabled
        pump()
    }

    func remove(serverID: UUID) {
        discardTarget(serverID)
        scheduleWake()
    }

    private func discardTarget(_ serverID: UUID) {
        targets[serverID] = nil
        queue[serverID] = nil
        running[serverID]?.cancel()
        resumeWaiters(for: serverID, outcome: .discarded)
    }

    func stop() {
        stopped = true
        wakeTask?.cancel()
        wakeTask = nil
        queue.removeAll()
        for task in running.values {
            task.cancel()
        }
        for serverID in Array(waiters.keys) {
            resumeWaiters(for: serverID, outcome: .discarded)
        }
    }

    func stopAndDrain() async {
        _ = await stopAndDrain(until: ContinuousClock().now.advanced(by: .seconds(8)))
    }

    @discardableResult
    func stopAndDrain(until deadline: ContinuousClock.Instant) async -> Bool {
        stop()
        let activeTasks = Array(running.values)
        guard !activeTasks.isEmpty else { return true }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let completion = OneShotContinuation<Bool>(continuation)
            let timeoutTask = Task.detached(priority: .utility) {
                let clock = ContinuousClock()
                if clock.now < deadline {
                    do { try await clock.sleep(until: deadline) }
                    catch { return }
                }
                guard !Task.isCancelled else { return }
                completion.resume(returning: false)
            }
            Task {
                for task in activeTasks {
                    await task.value
                }
                timeoutTask.cancel()
                completion.resume(returning: true)
            }
        }
    }

    private var maximumConcurrency: Int {
        lowPowerMode ? min(2, baseMaximumConcurrency) : baseMaximumConcurrency
    }

    private var effectiveRefreshInterval: TimeInterval {
        MonitoringScheduleTarget.effectiveInterval(configuredInterval, lowPowerMode: lowPowerMode)
    }

    private func scheduleNow() -> Date {
        let now = clock.scheduleNow()
        // The system clock is monotonic. Keep relative deadlines valid for an
        // injected clock that instead follows a corrected wall time.
        if let previous = lastScheduleDate, now < previous {
            let correction = now.timeIntervalSince(previous)
            for id in queue.keys { queue[id]?.notBefore.addTimeInterval(correction) }
            for id in targets.keys { targets[id]?.retryNotBefore?.addTimeInterval(correction) }
            nextDispatchDate = now
        }
        lastScheduleDate = now
        return now
    }

    private var isSuspended: Bool {
        !suspensionReasons.isEmpty
    }

    private func cancelBatch(_ batchID: UUID, serverIDs: [UUID], ownsCollection: Bool) {
        for serverID in serverIDs {
            guard let batch = waiters[serverID]?.removeValue(forKey: batchID) else { continue }
            batch.finish(serverID, outcome: .discarded)
            guard waiters[serverID]?.isEmpty == true else { continue }
            waiters[serverID] = nil
            if queue[serverID]?.automatic == false {
                queue[serverID] = nil
            } else if ownsCollection, let active = running[serverID], !active.isCancelled {
                // The last owner withdrew. Reject its late sample, but keep
                // the slot occupied until transport cleanup has finished.
                active.cancel()
            } else {
                continue
            }
            enqueueAutomatic(serverID, priority: basePriority(for: serverID), delay: initialStagger())
        }
        pump()
    }

    private func enqueue(
        _ serverID: UUID,
        priority: MonitoringRequestPriority,
        notBefore: Date,
        automatic: Bool,
        reservationID: UUID? = nil
    ) {
        guard let target = targets[serverID],
              (!automatic || target.canSchedule),
              !stopped else { return }
        // A cancelled collector still occupies a concurrency slot until it exits.
        // A replacement may queue behind it, but must never join its old result.
        if running[serverID]?.isCancelled == false {
            return
        }
        if var existing = queue[serverID] {
            existing.priority = max(existing.priority, priority)
            existing.notBefore = min(existing.notBefore, notBefore)
            existing.automatic = existing.automatic && automatic
            if let reservationID { existing.reservationID = reservationID }
            queue[serverID] = existing
            return
        }
        sequence &+= 1
        queue[serverID] = QueueEntry(
            serverID: serverID,
            priority: priority,
            notBefore: notBefore,
            sequence: sequence,
            automatic: automatic,
            reservationID: reservationID
        )
    }

    private func enqueueAutomatic(
        _ serverID: UUID,
        priority: MonitoringRequestPriority,
        delay: TimeInterval
    ) {
        guard configuredInterval > 0, !isSuspended else { return }
        let deadline = scheduleNow().addingTimeInterval(max(0, delay))
        enqueue(
            serverID,
            priority: priority,
            notBefore: max(deadline, targets[serverID]?.retryNotBefore ?? .distantPast),
            automatic: true
        )
    }

    private func promote(serverID: UUID, to priority: MonitoringRequestPriority) {
        guard var entry = queue[serverID], entry.priority < priority else { return }
        entry.priority = priority
        queue[serverID] = entry
        pump()
    }

    private func pump() {
        guard !stopped, !isSuspended else {
            scheduleWake()
            return
        }
        while running.count < maximumConcurrency,
              scheduleNow() >= nextDispatchDate,
              let entry = nextReadyEntry(now: scheduleNow()) {
            queue[entry.serverID] = nil
            let serverID = entry.serverID
            guard let generation = targets[serverID]?.target.generation else { continue }
            let collection = self.collection
            let origin: MonitoringRequestOrigin = entry.automatic ? .automatic : .manual
            PerformanceTrace.event(.monitorSchedulerDispatch)
            nextDispatchDate = scheduleNow().addingTimeInterval(
                1 / Self.maximumDispatchesPerSecond
            )
            running[serverID] = Task {
                let outcome = await collection(serverID, origin, generation, entry.reservationID)
                self.finished(
                    serverID: serverID,
                    generation: generation,
                    outcome: outcome,
                    cancelled: Task.isCancelled
                )
            }
        }
        scheduleWake()
    }

    private func nextReadyEntry(now: Date) -> QueueEntry? {
        var best: QueueEntry?
        for entry in queue.values where entry.notBefore <= now && running[entry.serverID] == nil {
            if let current = best {
                if entry.priority != current.priority {
                    guard entry.priority > current.priority else { continue }
                } else if entry.notBefore != current.notBefore {
                    guard entry.notBefore < current.notBefore else { continue }
                } else {
                    // Keep the first encountered entry on a complete tie, as
                    // the previous stable sort did for this dictionary order.
                    guard entry.sequence < current.sequence else { continue }
                }
            }
            best = entry
        }
        return best
    }

    private func finished(
        serverID: UUID, generation: UInt64, outcome: MonitoringCollectionOutcome, cancelled: Bool
    ) {
        running[serverID] = nil
        defer { pump() }
        // Cancellation already settled the old waiters. A waiter now in the
        // dictionary can belong to a re-added host or to a post-wake request.
        guard !cancelled, !stopped, var state = targets[serverID],
              state.target.generation == generation else { return }
        resumeWaiters(for: serverID, outcome: outcome)
        switch outcome {
        case .success:
            state.failureCount = 0
            state.retryNotBefore = nil
            state.target.allowsAutomaticRetry = true
        case .failure:
            state.failureCount += 1
        case .requiresAction, .skippedProtected:
            state.target.allowsAutomaticRetry = false
        case .discarded, .busy:
            break
        }
        targets[serverID] = state
        guard state.canSchedule, configuredInterval > 0, !isSuspended else { return }
        let baseDelay = outcome == .failure
            ? MonitoringBackoff.delay(after: state.failureCount)
            : effectiveRefreshInterval
        let delay = baseDelay + jitter(0...max(0, baseDelay * 0.2))
        if outcome == .failure {
            let deadline = scheduleNow().addingTimeInterval(delay)
            targets[serverID]?.retryNotBefore = deadline
        }
        enqueueAutomatic(
            serverID,
            priority: outcome == .failure ? .retry : basePriority(for: serverID),
            delay: delay
        )
    }

    private func resumeWaiters(for serverID: UUID, outcome: MonitoringCollectionOutcome) {
        guard let batches = waiters.removeValue(forKey: serverID) else { return }
        for batch in batches.values {
            batch.finish(serverID, outcome: outcome)
        }
    }

    private func basePriority(for serverID: UUID) -> MonitoringRequestPriority {
        if selectedServerID == serverID { return .selected }
        if visibleServerIDs.contains(serverID) { return .visible }
        return .background
    }

    private func initialStagger() -> TimeInterval {
        let ceiling = min(5, max(0.25, effectiveRefreshInterval * 0.2))
        return jitter(0...ceiling)
    }

    private func setSuspended(_ suspended: Bool, reason: MonitoringSuspensionReason) {
        let wasSuspended = isSuspended
        if suspended {
            suspensionReasons.insert(reason)
        } else {
            suspensionReasons.remove(reason)
        }
        guard wasSuspended != isSuspended else { return }

        if isSuspended {
            PerformanceTrace.event(.monitorSchedulerCancel)
            wakeTask?.cancel()
            wakeTask = nil
            queue.removeAll()
            for task in running.values {
                task.cancel()
            }
            for serverID in Array(waiters.keys) {
                resumeWaiters(for: serverID, outcome: .discarded)
            }
        } else {
            for (serverID, state) in targets where state.canSchedule && configuredInterval > 0 {
                if running[serverID]?.isCancelled != false {
                    enqueueAutomatic(
                        serverID,
                        priority: basePriority(for: serverID),
                        delay: initialStagger()
                    )
                }
            }
            pump()
        }
    }

    private func scheduleWake() {
        wakeTask?.cancel()
        wakeTask = nil
        guard !stopped, !isSuspended, running.count < maximumConcurrency else { return }
        let now = scheduleNow()
        var nextDate: Date?
        for entry in queue.values where running[entry.serverID] == nil {
            nextDate = min(nextDate ?? entry.notBefore, entry.notBefore)
        }
        guard let nextDate else { return }
        let rateLimitedDate = max(nextDate, nextDispatchDate)
        let delay = max(0, rateLimitedDate.timeIntervalSince(now))
        let clock = self.clock
        wakeTask = Task {
            do {
                try await clock.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self.wake()
        }
    }

    private func wake() {
        wakeTask = nil
        pump()
    }
}

enum DetailMode: String, CaseIterable, Identifiable {
    case monitor
    case terminal
    case sftp

    var id: String { rawValue }

    var title: String {
        switch self {
        case .monitor: "监控"
        case .terminal: "终端"
        case .sftp: "SFTP"
        }
    }
}

struct ServerRenderState: Hashable, Sendable {
    var status: ServerConnectionStatus = .unknown
    var snapshot: ServerSnapshot = .empty
    var history: [MetricPoint] = []
    var error: String?
    var diagnostics: String?
    var capabilities: ServerCapabilities?
    var isRefreshing = false
    var lastSuccessfulMonitorAt: Date?
    /// SSH tests, terminal failures and history hydration are not monitor samples.
    var monitoringFailure: MonitoringFailure?

    var hasSnapshot: Bool {
        snapshot.capturedAt != .distantPast
    }

    func isStale(refreshInterval: TimeInterval, now: Date = .now) -> Bool {
        let last = lastSuccessfulMonitorAt ?? (
            snapshot.capturedAt == .distantPast ? nil : snapshot.capturedAt
        )
        return MonitoringAttentionClock.isStale(lastSuccessfulAt: last, interval: refreshInterval, now: now)
    }
}

@MainActor
final class ServerRuntimeState: ObservableObject, Identifiable {
    let id: UUID
    @Published private(set) var renderState: ServerRenderState
    private(set) var publicationCount = 0

    init(serverID: UUID, initial: ServerRenderState = ServerRenderState()) {
        id = serverID
        renderState = initial
    }

    func publish(_ state: ServerRenderState) {
        guard state != renderState else { return }
        publicationCount += 1
        renderState = state
    }
}

struct FleetMonitoringSummary: Equatable, Sendable {
    private(set) var onlineCount = 0
    private(set) var issueCount = 0
    private(set) var refreshingCount = 0
    private(set) var onlineCPUTotal = 0.0

    var averageCPU: Double {
        onlineCount == 0 ? 0 : onlineCPUTotal / Double(onlineCount)
    }

    mutating func replace(old: ServerRenderState?, with new: ServerRenderState?) {
        if let old { apply(old, multiplier: -1) }
        if let new { apply(new, multiplier: 1) }
    }

    private mutating func apply(_ state: ServerRenderState, multiplier: Int) {
        if state.status == .online {
            onlineCount += multiplier
            onlineCPUTotal += Double(multiplier) * state.snapshot.cpuUsage
        }
        if state.status == .failed || state.status == .offline {
            issueCount += multiplier
        }
        if state.isRefreshing {
            refreshingCount += multiplier
        }
    }
}

@MainActor
final class FleetMonitoringSummaryState: ObservableObject {
    @Published private(set) var value = FleetMonitoringSummary()
    private(set) var publicationCount = 0

    func replace(old: ServerRenderState?, with new: ServerRenderState?) {
        var updated = value
        updated.replace(old: old, with: new)
        guard updated != value else { return }
        publicationCount += 1
        value = updated
    }
}

enum ShutdownComponent: String, CaseIterable, Sendable {
    case interactiveSessions = "interactive_sessions"
    case fileTransfers = "file_transfers"
    case directorySync = "directory_sync"
    case monitoring
    case tunnels
    case processes
    case recordings
    case temporaryKeyMaterial = "temporary_key_material"
}

enum ShutdownOutcome: String, Sendable {
    case completed
    case timedOut = "timed_out"
    case forced
    case skipped
}

struct ShutdownComponentResult: Sendable {
    let component: ShutdownComponent
    let outcome: ShutdownOutcome
    let duration: Duration
}

struct AppShutdownReport: Sendable {
    let startedAt: Date
    let finishedAt: Date
    let results: [ShutdownComponentResult]

    var reachedDeadline: Bool {
        results.contains { $0.outcome == .timedOut || $0.outcome == .forced }
    }
}

struct AppShutdownOperation: Sendable {
    let component: ShutdownComponent
    let drain: @Sendable (ContinuousClock.Instant) async -> ShutdownOutcome
}

/// Collects unstructured drain operations behind one lock so the application
/// can honor its absolute deadline even if a component accidentally ignores
/// cancellation. Late component completions are discarded after expiration.
private final class ShutdownResultCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: Set<ShutdownComponent>
    private var results: [ShutdownComponentResult] = []
    private var completion: OneShotContinuation<[ShutdownComponentResult]>?
    private var operationTasks: [Task<Void, Never>] = []
    private var timeoutTask: Task<Void, Never>?
    private var finished = false

    init(components: [ShutdownComponent]) {
        pending = Set(components)
    }

    func installCompletion(_ value: OneShotContinuation<[ShutdownComponentResult]>) {
        lock.lock()
        completion = value
        let shouldFinish = pending.isEmpty && !finished
        if shouldFinish { finished = true }
        let output = results
        lock.unlock()
        if shouldFinish { value.resume(returning: output) }
    }

    func installTasks(_ tasks: [Task<Void, Never>], timeout: Task<Void, Never>) {
        lock.lock()
        let alreadyFinished = finished
        if !alreadyFinished {
            operationTasks = tasks
            timeoutTask = timeout
        }
        lock.unlock()
        if alreadyFinished {
            tasks.forEach { $0.cancel() }
            timeout.cancel()
        }
    }

    func record(_ result: ShutdownComponentResult) {
        lock.lock()
        guard !finished, pending.remove(result.component) != nil else {
            lock.unlock()
            return
        }
        results.append(result)
        let shouldFinish = pending.isEmpty
        if shouldFinish { finished = true }
        let completion = shouldFinish ? self.completion : nil
        let output = results
        let timeout = shouldFinish ? timeoutTask : nil
        if shouldFinish {
            self.completion = nil
            timeoutTask = nil
            operationTasks.removeAll()
        }
        lock.unlock()
        timeout?.cancel()
        completion?.resume(returning: output)
    }

    func expire(after duration: Duration) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        results.append(contentsOf: pending.map {
            ShutdownComponentResult(component: $0, outcome: .timedOut, duration: duration)
        })
        pending.removeAll()
        let completion = self.completion
        let output = results
        let tasks = operationTasks
        self.completion = nil
        timeoutTask = nil
        operationTasks.removeAll()
        lock.unlock()
        tasks.forEach { $0.cancel() }
        completion?.resume(returning: output)
    }
}

enum AppShutdownCoordinator {
    /// Every operation receives the same absolute deadline. The collector also
    /// owns a final deadline race, cancels unfinished operations, and returns
    /// without retaining cancellation-insensitive work.
    static func run(
        operations: [AppShutdownOperation],
        timeout: Duration = .seconds(8),
        initialResults: [ShutdownComponentResult] = [],
        startedAt: Date = Date(),
        deadline suppliedDeadline: ContinuousClock.Instant? = nil
    ) async -> AppShutdownReport {
        let clock = ContinuousClock()
        let started = clock.now
        let deadline = suppliedDeadline ?? started.advanced(by: timeout)
        let drained: [ShutdownComponentResult]
        if operations.isEmpty {
            drained = []
        } else {
            drained = await withCheckedContinuation { continuation in
                let collector = ShutdownResultCollector(components: operations.map(\.component))
                collector.installCompletion(OneShotContinuation(continuation))
                let tasks = operations.map { operation in
                    Task.detached(priority: .utility) {
                        let componentStart = clock.now
                        let outcome = await operation.drain(deadline)
                        collector.record(ShutdownComponentResult(
                            component: operation.component,
                            outcome: outcome,
                            duration: componentStart.duration(to: clock.now)
                        ))
                    }
                }
                let timeoutTask = Task.detached(priority: .utility) {
                    if clock.now < deadline {
                        do { try await clock.sleep(until: deadline) }
                        catch { return }
                    }
                    guard !Task.isCancelled else { return }
                    collector.expire(after: started.duration(to: clock.now))
                }
                collector.installTasks(tasks, timeout: timeoutTask)
            }
        }
        let order = Dictionary(uniqueKeysWithValues: ShutdownComponent.allCases.enumerated().map { ($1, $0) })
        let results = (initialResults + drained).sorted {
            order[$0.component, default: .max] < order[$1.component, default: .max]
        }
        return AppShutdownReport(startedAt: startedAt, finishedAt: Date(), results: results)
    }
}

@MainActor
private struct AppStartupConnectionCatalog {
    private let routesByServerID: [UUID: [ConnectionRouteRecord]]?
    private let advancedByServerID: [UUID: SSHAdvancedSettingsDraft]

    init(context: ModelContext) {
        do {
            var grouped: [UUID: [ConnectionRouteRecord]] = [:]
            for record in try context.fetch(FetchDescriptor<ConnectionRouteRecord>()) {
                guard let serverID = record.serverID else { continue }
                grouped[serverID, default: []].append(record)
            }
            routesByServerID = grouped
        } catch {
            routesByServerID = nil
        }
        do {
            advancedByServerID = Dictionary(
                try context.fetch(FetchDescriptor<SSHAdvancedSettingsRecord>()).map {
                    ($0.serverID, $0.settings)
                },
                uniquingKeysWith: { first, _ in first }
            )
        } catch {
            advancedByServerID = [:]
        }
    }

    func config(
        for server: ServerRecord,
        cached: ServerConnectionConfig?
    ) -> ServerConnectionConfig {
        var config = cached ?? server.connectionConfig
        if let routesByServerID {
            config.route = ConnectionConfigResolver.persistedRoute(
                for: server.id,
                routes: routesByServerID[server.id] ?? []
            )
        } else {
            // Preserve the existing fail-closed behavior when route storage cannot be read.
            config.route = nil
        }
        if let advanced = advancedByServerID[server.id] {
            config.advancedSettings = advanced
            config.connectTimeout = TimeInterval(advanced.connectTimeout)
        }
        return config
    }
}

enum HistoryHydrationPriority: Int {
    case background
    case visible
    case selected
}

struct HistoryHydrationQueue {
    private var priorities: [UUID: HistoryHydrationPriority] = [:]
    private var order: [UUID: Int] = [:]
    private var inFlight: Set<UUID> = []
    private var deferredAfterFailure: Set<UUID> = []
    private(set) var hydrated: Set<UUID> = []
    private var nextOrder = 0

    var hasPending: Bool { !priorities.isEmpty }

    mutating func enqueue(
        serverIDs: [UUID],
        priority: HistoryHydrationPriority
    ) {
        for serverID in serverIDs where
            !hydrated.contains(serverID) && !inFlight.contains(serverID) {
            if order[serverID] == nil {
                order[serverID] = nextOrder
                nextOrder += 1
            }
            if priorities[serverID]
                .map({ $0.rawValue < priority.rawValue }) ?? true {
                priorities[serverID] = priority
            }
        }
    }

    mutating func nextBatch(limit: Int) -> [UUID] {
        let available = priorities.keys.filter { !inFlight.contains($0) }
        let ready = available.filter { !deferredAfterFailure.contains($0) }
        let retryingFailures = ready.isEmpty
        let sorted = (retryingFailures ? available : ready)
            .sorted { lhs, rhs in
                if retryingFailures {
                    return order[lhs, default: .max] < order[rhs, default: .max]
                }
                let leftPriority = priorities[lhs] ?? .background
                let rightPriority = priorities[rhs] ?? .background
                if leftPriority != rightPriority {
                    return leftPriority.rawValue > rightPriority.rawValue
                }
                return order[lhs, default: .max] < order[rhs, default: .max]
            }
        // A failed batch is retried one host at a time. One unreadable host can
        // then rotate behind the others instead of poisoning the same batch.
        let batch = Array(sorted.prefix(retryingFailures ? 1 : max(1, limit)))
        inFlight.formUnion(batch)
        return batch
    }

    mutating func complete(_ serverIDs: [UUID], succeeded: Bool) {
        inFlight.subtract(serverIDs)
        if succeeded {
            for serverID in serverIDs {
                priorities[serverID] = nil
                order[serverID] = nil
                deferredAfterFailure.remove(serverID)
            }
            hydrated.formUnion(serverIDs)
        } else {
            for serverID in serverIDs where priorities[serverID] != nil {
                deferredAfterFailure.insert(serverID)
                order[serverID] = nextOrder
                nextOrder += 1
            }
        }
    }

    mutating func remove(_ serverID: UUID) {
        priorities[serverID] = nil
        order[serverID] = nil
        inFlight.remove(serverID)
        deferredAfterFailure.remove(serverID)
        hydrated.remove(serverID)
    }

    mutating func cancel() {
        priorities.removeAll()
        order.removeAll()
        inFlight.removeAll()
        deferredAfterFailure.removeAll()
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published var selectedServerID: UUID? {
        didSet {
            if let selectedServerID {
                enqueueHistoryHydration(
                    serverIDs: [selectedServerID],
                    priority: .selected
                )
            }
            Task {
                await monitoringCoordinator.setSelectedServerID(selectedServerID)
            }
        }
    }
    @Published var route: MainContentRoute = .section(.dashboard)
    @Published var detailMode: DetailMode = .monitor
    @Published private(set) var configs: [UUID: ServerConnectionConfig] = [:]
    var selectedTerminalID: UUID? {
        guard terminalRegistry.workspace.selectedTab?.kind == .terminal else { return nil }
        return terminalRegistry.workspace.activePane
    }
    @Published private(set) var pendingTrust: HostTrustRequest?
    @Published private(set) var monitoringHistoryError: String?
    @Published private(set) var portForwardSnapshots: [UUID: PortForwardSnapshot] = [:]
    @Published var refreshInterval: TimeInterval {
        didSet {
            UserDefaults.standard.set(refreshInterval, forKey: "refreshInterval")
            synchronizeMonitoringSchedule()
        }
    }

    let terminalRegistry: TerminalSessionRegistry
    let eventLog = EventLogStore.shared
    let fleetSummaryState = FleetMonitoringSummaryState()
    let attentionClock: MonitoringAttentionClock

    var fleetSummary: FleetMonitoringSummary {
        fleetSummaryState.value
    }

    var terminalSessions: [TerminalSession] {
        terminalRegistry.sessions
    }

    private var selectedConfig: ServerConnectionConfig?
    private var serverRecords: [UUID: ServerRecord] = [:]
    private var runtimeStates: [UUID: ServerRuntimeState] = [:]
    /// A retained card or sheet can outlive its SwiftData row. Only explicit
    /// registration can make a removed ID a monitoring target again.
    private var removedServerIDs: Set<UUID> = []
    private var historyBootstrappedServerIDs: Set<UUID> = []
    private var historyHydrationQueue = HistoryHydrationQueue()
    private var historyHydrationTask: Task<Void, Never>?
    private var historyHydrationFailureCount = 0
    private let trustCoordinator: HostTrustCoordinator
    private let portForwardSupervisor: PortForwardSupervisor
    private let monitoringClock: any MonitoringClock
    private(set) var monitoringHistoryService: MacMonitoringHistoryService?
    private var monitoringHistory: MonitoringHistoryRepository? {
        monitoringHistoryService?.repository
    }
    private let connectivityMonitor = NWPathMonitor()
    private lazy var monitoringCoordinator = MonitoringCoordinator(
        clock: monitoringClock
    ) { [weak self] serverID, origin, generation, reservationID in
        guard let self else { return .discarded }
        return await self.collectMonitoringRequest(
            serverID: serverID, origin: origin, generation: generation, reservationID: reservationID
        )
    }

    private enum RefreshScope {
        case single, all, failed, attention
    }

    private struct MonitoringReservation {
        let batch: UUID
        let scope: RefreshScope
        let evidence: MonitoringRetryEvidence?
    }

    private var monitoringReservations: [UUID: MonitoringReservation] = [:]
    private var collectingMonitors: Set<UUID> = []
    private var authorizingMonitors: [UUID: ServerConnectionConfig] = [:]
    private var monitoringGenerations: [UUID: UInt64] = [:]
    private var retryTargetVersions: [UUID: MonitoringRetryTargetVersion] = [:]
    private var nextRetryTargetVersion: UInt64 = 0
    private var monitoringMembership: [UUID: Bool] = [:]
    private var monitoringConfigurationTask: Task<Void, Never>?
    private var monitoringSuspensionTask: Task<Void, Never>?
    private var nextMonitoringGeneration: UInt64 = 0
    private var monitoringScheduleRevision: UInt64 = 0
    // Invalidate the global refresh commands only at suspension boundaries.
    // Per-host status and clock changes stay local to the monitoring views.
    @Published private var monitoringSuspensionRevision: UInt64 = 0
    private var monitoringLowPowerMode = !MacUIFixture.isEnabled && ProcessInfo.processInfo.isLowPowerModeEnabled

    #if DEBUG
    /// Only for isolated unit-test hosts. No runtime flag selects this transport.
    var testMonitoringCollector: (@MainActor (UUID, MonitoringRequestOrigin, Bool) async throws -> ServerSnapshot)?
    #endif

    private let fileServicesEnabled: Bool
    private var didShutdown = false
    private var shutdownTask: Task<AppShutdownReport, Never>?
    private var shutdownGeneration: UUID?
    private(set) var lastShutdownReport: AppShutdownReport?

    convenience init() {
        self.init(
            trustCoordinator: HostTrustCoordinator(),
            monitoringClock: SystemMonitoringClock(),
            portForwardSupervisor: .shared
        )
        KeyMaterialStore.cleanupAll()
        RouteKeyMaterialStore.cleanupAll()
    }

    init(
        trustCoordinator: HostTrustCoordinator,
        monitoringClock: any MonitoringClock = SystemMonitoringClock(),
        portForwardSupervisor: PortForwardSupervisor = .shared,
        terminalRegistry: TerminalSessionRegistry? = nil,
        fileServicesEnabled: Bool = true,
        monitoringHistoryService: MacMonitoringHistoryService? = nil,
        initialRefreshInterval: TimeInterval? = nil,
        observeNetwork: Bool = true
    ) {
        self.terminalRegistry = terminalRegistry ?? TerminalSessionRegistry()
        self.fileServicesEnabled = fileServicesEnabled
        self.trustCoordinator = trustCoordinator
        self.monitoringClock = monitoringClock
        self.attentionClock = MonitoringAttentionClock(clock: monitoringClock)
        self.portForwardSupervisor = portForwardSupervisor
        self.monitoringHistoryService = monitoringHistoryService
        let savedInterval = UserDefaults.standard.double(forKey: "refreshInterval")
        refreshInterval = initialRefreshInterval ?? (savedInterval == 0 && !UserDefaults.standard.bool(forKey: "refreshIntervalConfigured")
            ? 5
            : savedInterval)
        trustCoordinator.currentDidChange = { [weak self] request in
            self?.pendingTrust = request
            if let request { self?.noteMonitoringTrustChallenge(request) }
        }
        if observeNetwork, !MacUIFixture.isEnabled {
            connectivityMonitor.pathUpdateHandler = { [weak self] path in
                Task { @MainActor in
                    self?.setMonitoringNetworkAvailable(path.status == .satisfied)
                }
            }
            connectivityMonitor.start(
                queue: DispatchQueue(label: "com.serverdash.monitoring.connectivity")
            )
        }
        monitoringHistoryService?.onError = { [weak self] _ in
            self?.reportHistoryFailure()
        }
        Task { [weak self] in
            guard let self else { return }
            await self.monitoringCoordinator.setLowPowerMode(self.monitoringLowPowerMode)
        }
    }

    deinit {
        connectivityMonitor.cancel()
    }

    func bootstrap(servers: [ServerRecord], context: ModelContext) {
        let interval = PerformanceTrace.begin(.appBootstrap)
        defer { PerformanceTrace.end(interval) }
        guard !didShutdown else { return }
        if fileServicesEnabled { DirectorySyncStore.shared.configure(container: context.container) }
        if monitoringHistoryService == nil {
            monitoringHistoryService = MacMonitoringHistoryService(
                container: context.container,
                clock: monitoringClock
            )
            monitoringHistoryService?.onError = { [weak self] _ in
                self?.reportHistoryFailure()
            }
        }
        let connectionCatalog = AppStartupConnectionCatalog(context: context)
        var startupGaps: [MonitoringStartupGapRequest] = []
        var startupGapServerIDs: Set<UUID> = []
        for server in servers {
            guard !server.isDeleted else { continue }
            removedServerIDs.remove(server.id)
            let replaced = serverRecords[server.id].map { $0 !== server } ?? false
            let config = connectionCatalog.config(
                for: server,
                cached: replaced ? nil : configs[server.id]
            )
            if runtimeStates[server.id] == nil {
                initializeRuntime(
                    for: server,
                    resolvedConfig: config,
                    synchronizeMonitoring: false
                )
            } else {
                if replaced || configs[server.id] != config {
                    invalidateMonitoring(for: server.id)
                }
                serverRecords[server.id] = server
                configs[server.id] = config
            }
            if !historyBootstrappedServerIDs.contains(server.id),
               startupGapServerIDs.insert(server.id).inserted {
                startupGaps.append(
                    MonitoringStartupGapRequest(
                        serverID: server.id,
                        lastSuccessfulAt: server.lastSuccessfulMonitorAt,
                        refreshInterval: refreshInterval
                    )
                )
            }
        }
        if !startupGaps.isEmpty {
            do {
                try monitoringHistory?.reconcileStartupGaps(
                    startupGaps,
                    at: monitoringClock.now()
                )
                historyBootstrappedServerIDs.formUnion(startupGapServerIDs)
            } catch {
                reportHistoryFailure()
            }
        }
        enqueueHistoryHydration(
            serverIDs: servers.map(\.id),
            priority: .background
        )
        if let selectedServerID {
            enqueueHistoryHydration(
                serverIDs: [selectedServerID],
                priority: .selected
            )
        }
        synchronizeMonitoringSchedule()
    }

    func initializeRuntime(
        for server: ServerRecord,
        synchronizeMonitoring: Bool = true
    ) {
        initializeRuntime(
            for: server,
            resolvedConfig: connectionConfig(for: server),
            synchronizeMonitoring: synchronizeMonitoring
        )
        enqueueHistoryHydration(
            serverIDs: [server.id],
            priority: .background
        )
    }

    private func initializeRuntime(
        for server: ServerRecord,
        resolvedConfig: ServerConnectionConfig,
        synchronizeMonitoring: Bool
    ) {
        guard !server.isDeleted else { return }
        removedServerIDs.remove(server.id)
        if fileServicesEnabled {
            let fileAccess = DesktopFileAccess(server: server, appState: self)
            DirectorySyncStore.shared.register(fileAccess)
            RemoteEditorStore.shared.register(fileAccess)
        }
        if let previous = serverRecords[server.id],
           previous !== server || configs[server.id] != resolvedConfig {
            invalidateMonitoring(for: server.id)
        }
        serverRecords[server.id] = server
        configs[server.id] = resolvedConfig
        if runtimeStates[server.id] == nil {
            runtimeStates[server.id] = ServerRuntimeState(
                serverID: server.id,
                initial: initialRenderState(for: server)
            )
        }
        if synchronizeMonitoring {
            synchronizeMonitoringSchedule()
        }
    }

    /*
     Startup history is intentionally hydrated after the first frame. The old
     implementation synchronously fetched recent points once per host here,
     which made bootstrap time grow with both host count and history size.
     */
    private func initialRenderState(for server: ServerRecord) -> ServerRenderState {
        var initial = ServerRenderState()
        initial.lastSuccessfulMonitorAt = server.lastSuccessfulMonitorAt
        if let data = server.capabilitiesJSON.data(using: .utf8) {
            initial.capabilities = try? JSONDecoder().decode(
                ServerCapabilities.self,
                from: data
            )
        }
        return initial
    }

    private func enqueueHistoryHydration(
        serverIDs: [UUID],
        priority: HistoryHydrationPriority
    ) {
        guard !didShutdown else { return }
        historyHydrationQueue.enqueue(
            serverIDs: serverIDs,
            priority: priority
        )
        startHistoryHydrationIfNeeded()
    }

    private func startHistoryHydrationIfNeeded() {
        guard monitoringHistory != nil,
              historyHydrationTask == nil,
              historyHydrationQueue.hasPending,
              !didShutdown else { return }
        historyHydrationTask = Task { @MainActor [weak self] in
            await Task.yield()
            let shouldRestart = await self?.drainHistoryHydrationQueue() ?? false
            guard let self else { return }
            historyHydrationTask = nil
            if shouldRestart {
                startHistoryHydrationIfNeeded()
            }
        }
    }

    /// A failed read keeps its original priority and waits before the caller
    /// restarts the drain, avoiding both dropped work and a persistent-store spin.
    private func drainHistoryHydrationQueue() async -> Bool {
        while !Task.isCancelled, !didShutdown,
              let repository = monitoringHistory,
              historyHydrationQueue.hasPending {
            let batch = historyHydrationQueue.nextBatch(limit: 12)
            guard !batch.isEmpty else { break }
            let owners = Dictionary(
                uniqueKeysWithValues: batch.compactMap { serverID in
                    runtimeStates[serverID].map { (serverID, $0) }
                }
            )
            let loaded: [UUID: [MetricPoint]]
            do {
                loaded = try repository.recentMetricPoints(
                    serverIDs: batch,
                    limitPerServer: 120
                )
                historyHydrationQueue.complete(batch, succeeded: true)
                historyHydrationFailureCount = 0
                if monitoringHistoryError != nil {
                    monitoringHistoryError = nil
                }
            } catch {
                historyHydrationQueue.complete(batch, succeeded: false)
                historyHydrationFailureCount += 1
                if historyHydrationFailureCount == 1 {
                    reportHistoryFailure()
                }
                let exponent = min(historyHydrationFailureCount - 1, 5)
                let delaySeconds = min(30, 1 << exponent)
                do {
                    try await Task.sleep(for: .seconds(Double(delaySeconds)))
                } catch {
                    return false
                }
                return !Task.isCancelled && !didShutdown
            }
            guard !Task.isCancelled, !didShutdown else { return false }
            for serverID in batch {
                guard let owner = owners[serverID],
                      runtimeStates[serverID] === owner else { continue }
                var state = owner.renderState
                let merged = Self.mergeHistory(
                    persisted: loaded[serverID] ?? [],
                    current: state.history,
                    limit: 120
                )
                guard merged != state.history else { continue }
                state.history = merged
                publish(state, for: serverID)
            }
            await Task.yield()
        }
        return !Task.isCancelled && !didShutdown
    }

    private static func mergeHistory(
        persisted: [MetricPoint],
        current: [MetricPoint],
        limit: Int
    ) -> [MetricPoint] {
        var byDate: [Date: MetricPoint] = [:]
        for point in persisted { byDate[point.date] = point }
        // Live points always win when a load races with a fresh monitor sample.
        for point in current { byDate[point.date] = point }
        return Array(
            byDate.values.sorted { $0.date < $1.date }.suffix(max(1, limit))
        )
    }

    func waitForHistoryHydration() async {
        while let task = historyHydrationTask {
            await task.value
        }
    }

    func cacheConfig(
        _ value: ServerConnectionConfig,
        validating server: ServerRecord? = nil,
        credentialsChanged: Bool = true
    ) {
        var config = value
        if let record = serverRecords[value.id] {
            config.route = connectionConfig(for: record).route
        } else if let existing = configs[value.id] {
            config.route = existing.route
        }
        // An editor committing a validated sample publishes it in this same
        // main-actor turn. Keep that reservation until the sample is accepted
        // only when the original target and credentials are still provable.
        let validatingOriginal = server != nil && serverRecords[value.id] === server
            && !credentialsChanged && configs[value.id]?.matchesSavedMonitoringConfig(config) == true
        configs[value.id] = config
        // A saved credential can have changed without changing its reference.
        if serverRecords[value.id] != nil, !validatingOriginal {
            invalidateMonitoring(for: value.id)
            synchronizeMonitoringSchedule()
        }
    }

    func applyResolvedConfigs(
        _ resolved: [UUID: ServerConnectionConfig],
        changedIdentityIDs: Set<UUID> = [],
        changedKeyIDs: Set<UUID> = []
    ) {
        var updated = configs
        var scheduleChanged = false
        for (id, new) in resolved {
            var config = new
            if config.advancedSettings == nil, let advanced = configs[id]?.advancedSettings {
                config.advancedSettings = advanced
                config.connectTimeout = TimeInterval(advanced.connectTimeout)
            }
            // Replacing a password or key can leave all resolved fields equal.
            // Invalidate only the hosts that reference the changed material.
            let identityChanged = serverRecords[id]?.identityID == config.credentialID
                && changedIdentityIDs.contains(config.credentialID)
            let keyChanged = config.sshKeyID.map(changedKeyIDs.contains) == true
            let hopChanged = config.route?.hops.contains { hop in
                switch hop.credential {
                case .password(let accountID): changedIdentityIDs.contains(accountID)
                case .importedPrivateKey(let keyID, _): changedKeyIDs.contains(keyID)
                case .externalPrivateKey, .sshAgent: false
                }
            } == true
            if serverRecords[id] != nil, configs[id] != config || identityChanged || keyChanged || hopChanged {
                invalidateMonitoring(for: id)
                scheduleChanged = true
            }
            updated[id] = config
        }
        configs = updated
        if scheduleChanged { synchronizeMonitoringSchedule() }
        if let selectedServerID, let config = configs[selectedServerID] {
            selectedConfig = config
        }
    }

    func connectionConfig(for server: ServerRecord) -> ServerConnectionConfig {
        var config = configs[server.id] ?? server.connectionConfig
        if let context = server.modelContext {
            let serverID = server.id
            do {
                let routes = try context.fetch(
                    FetchDescriptor<ConnectionRouteRecord>(
                        predicate: #Predicate { $0.serverID == serverID }
                    )
                )
                config.route = ConnectionConfigResolver.persistedRoute(
                    for: serverID,
                    routes: routes
                )
            } catch {
                config.route = nil
            }
            if let advanced = try? context.fetch(FetchDescriptor<SSHAdvancedSettingsRecord>(predicate: #Predicate { $0.serverID == serverID })).first {
                config.advancedSettings = advanced.settings
                config.connectTimeout = TimeInterval(advanced.settings.connectTimeout)
            }
        }
        return config
    }

    func select(_ server: ServerRecord?) {
        selectedServerID = server?.id
        selectedConfig = server.flatMap { configs[$0.id] } ?? server?.connectionConfig
        if let server {
            configs[server.id] = selectedConfig ?? server.connectionConfig
        }
        if server != nil {
            detailMode = .monitor
        }
    }

    func runtime(for server: ServerRecord) -> ServerRuntimeState {
        guard !removedServerIDs.contains(server.id), !server.isDeleted,
              serverRecords[server.id].map({ $0 === server }) ?? true else {
            return ServerRuntimeState(serverID: server.id)
        }
        if let runtime = runtimeStates[server.id] { return runtime }
        serverRecords[server.id] = server
        let runtime = ServerRuntimeState(
            serverID: server.id,
            initial: initialRenderState(for: server)
        )
        runtimeStates[server.id] = runtime
        enqueueHistoryHydration(
            serverIDs: [server.id],
            priority: .background
        )
        return runtime
    }

    func status(for server: ServerRecord) -> ServerConnectionStatus {
        runtime(for: server).renderState.status
    }

    func snapshot(for server: ServerRecord) -> ServerSnapshot {
        runtime(for: server).renderState.snapshot
    }

    func history(for server: ServerRecord) -> [MetricPoint] {
        runtime(for: server).renderState.history
    }

    func isRefreshing(_ server: ServerRecord) -> Bool {
        runtime(for: server).renderState.isRefreshing
    }

    func isStale(_ server: ServerRecord) -> Bool {
        attentionClock.attention(for: server.id) == .stale
    }

    private func publish(_ state: ServerRenderState, for serverID: UUID, sampleArrived: Bool = false) {
        guard let runtime = runtimeStates[serverID] else { return }
        let old = runtime.renderState
        guard old != state || sampleArrived else { return }
        runtime.publish(state)
        attentionClock.update(serverID: serverID, state: state, sampleArrived: sampleArrived)
        fleetSummaryState.replace(old: old, with: state)
    }

    private func setRefreshing(_ refreshing: Bool, serverID: UUID) {
        guard var state = runtimeStates[serverID]?.renderState,
              state.isRefreshing != refreshing else { return }
        state.isRefreshing = refreshing
        if !refreshing, state.status == .connecting { state.status = .unknown }
        publish(state, for: serverID)
    }

    func applyValidatedSnapshot(_ snapshot: ServerSnapshot, to server: ServerRecord, generation: UInt64?) {
        guard !didShutdown, !Task.isCancelled, !server.isDeleted,
              snapshot.capturedAt != .distantPast,
              !machinesBeingDeleted.contains(server.id), !removedServerIDs.contains(server.id),
              serverRecords[server.id] === server else { return }
        // An independent collector owns the generation captured before it
        // started. Check that proof before touching the runtime or history.
        let current = confirmedMonitoringGeneration(for: server)
        guard let generation, generation == current else {
            if let receipt = monitoringReservations[server.id]?.evidence, receipt.generation != current {
                invalidateMonitoring(for: server.id)
                synchronizeMonitoringSchedule()
            }
            return
        }
        let interval = PerformanceTrace.begin(.monitorPublish)
        defer { PerformanceTrace.end(interval) }
        var state = runtime(for: server).renderState
        let replacesRequest = state.isRefreshing || state.monitoringFailure != nil
        state.snapshot = snapshot
        state.history = [metricPoint(from: snapshot)]
        state.status = .online
        state.error = nil
        state.diagnostics = nil
        state.monitoringFailure = nil
        state.isRefreshing = false
        state.lastSuccessfulMonitorAt = snapshot.capturedAt
        do {
            try monitoringHistory?.recordSnapshot(snapshot, serverID: server.id)
            if monitoringHistoryError != nil {
                monitoringHistoryError = nil
            }
        } catch {
            reportHistoryFailure()
        }
        publish(state, for: server.id, sampleArrived: true)
        if replacesRequest {
            // Only an undispatched reservation can be recovered by another
            // check. A dispatched collector already owns a discarded receipt.
            var reason: DashboardRetrySkip = .recoveredElsewhere
            if let evidence = monitoringReservations[server.id]?.evidence {
                if let current = confirmedMonitoringGeneration(for: server), evidence.generation == current {
                    if !server.enableDashboardMonitor { reason = .ineligible }
                } else {
                    reason = .targetChanged
                }
            }
            invalidateMonitoring(for: server.id, reason: reason)
            synchronizeMonitoringSchedule()
        }
        server.lastConnectedAt = snapshot.capturedAt
        server.lastSuccessfulMonitorAt = snapshot.capturedAt
        server.verificationStatus = .monitorReady
        if selectedServerID == server.id {
            selectedConfig = server.connectionConfig
        }
    }

    func refresh(_ server: ServerRecord) async {
        guard serverRecords[server.id] === server else { return }
        _ = await submitMonitoring([server.id], scope: .single)
    }

    func refreshAll(_ servers: [ServerRecord], failedOnly: Bool = false) async {
        let ids = servers.compactMap { server in
            serverRecords[server.id] === server ? server.id : nil
        }
        _ = await submitMonitoring(ids, scope: failedOnly ? .failed : .all)
    }

    /// A card retry has no dashboard batch to display, but it needs the same
    /// target proof at reservation, dispatch and completion as a range retry.
    @discardableResult
    func retryMonitoring(serverIDs: [UUID], generations: [UUID: UInt64] = [:]) async -> [UUID: Bool] {
        let inspection = serverIDs.count > 1 ? MonitoringRetryInspection() : nil
        var evidence: [UUID: MonitoringRetryEvidence] = [:]
        for id in serverIDs where evidence[id] == nil {
            let version = generations[id] ?? monitoringGeneration(for: id, inspecting: inspection)
            evidence[id] = MonitoringRetryEvidence(generation: version)
        }
        return await submitMonitoring(serverIDs, scope: .attention, evidence: evidence)
    }

    /// Identity tokens are created only for hosts participating in a retry.
    /// A shared identity can change before its observer updates the cache.
    /// Checking it here also protects rows reopened during that interval.
    func monitoringGeneration(
        for server: ServerRecord, inspecting inspection: MonitoringRetryInspection? = nil
    ) -> UInt64? {
        guard !server.isDeleted, serverRecords[server.id] === server else { return nil }
        return monitoringGeneration(for: server.id, inspecting: inspection)
    }

    func monitoringGeneration(
        for serverID: UUID, inspecting inspection: MonitoringRetryInspection? = nil
    ) -> UInt64? {
        guard let (server, config) = currentRetryTarget(for: serverID, inspecting: inspection) else { return nil }
        let revisions = MonitoringRetryTargetVersion.revisions(for: config)
        if let existing = retryTargetVersions[serverID] {
            guard !existing.wasPersisted || server.modelContext != nil else { return nil }
            if existing.credentialRevisions == revisions { return existing.generation }
        }
        nextRetryTargetVersion &+= 1
        retryTargetVersions[serverID] = MonitoringRetryTargetVersion(
            generation: nextRetryTargetVersion, wasPersisted: server.modelContext != nil,
            credentialRevisions: revisions
        )
        return nextRetryTargetVersion
    }

    /// Check the stored route and advanced settings again at the action
    /// boundary. Only the in-memory token is retired on mismatch. These reads
    /// never start a connection or publish configuration to the scheduler.
    func confirmedMonitoringGeneration(
        for server: ServerRecord, inspecting inspection: MonitoringRetryInspection? = nil
    ) -> UInt64? {
        guard !server.isDeleted,
              let (registered, config) = currentRetryTarget(for: server.id, inspecting: inspection),
              registered === server, let version = retryTargetVersions[server.id],
              !version.wasPersisted || server.modelContext != nil,
              version.credentialRevisions == MonitoringRetryTargetVersion.revisions(for: config) else { return nil }
        return version.generation
    }

    private func currentRetryTarget(
        for id: UUID, inspecting inspection: MonitoringRetryInspection?
    ) -> (ServerRecord, ServerConnectionConfig)? {
        guard !didShutdown, !removedServerIDs.contains(id), !machinesBeingDeleted.contains(id),
              let server = serverRecords[id], !server.isDeleted,
              let config = configs[id], config.matchesMonitoringRecord(server) else { return nil }
        if let context = server.modelContext {
            let targets: MonitoringRetryTargets?
            if let inspection {
                targets = inspection.targets(in: context)
            } else {
                targets = try? MonitoringRetryTargets(in: context, only: server)
            }
            guard let targets else { return nil }
            guard targets.matches(server, config: config) else {
                retryTargetVersions[id] = nil
                return nil
            }
        }
        return (server, config)
    }

    func retryMonitoring(
        batch: DashboardRetryState.Batch, onFirstReservation: () -> Void = {}
    ) async -> [UUID: DashboardRetryOutcome] {
        var evidence: [UUID: MonitoringRetryEvidence] = [:]
        for id in batch.serverIDs where evidence[id] == nil {
            evidence[id] = MonitoringRetryEvidence(generation: batch.generations[id])
        }
        _ = await submitMonitoring(
            batch.serverIDs, scope: .attention, batch: batch.id, evidence: evidence,
            onFirstReservation: onFirstReservation
        )
        return evidence.mapValues { $0.outcome }
    }

    private func canRefresh(_ server: ServerRecord, state: ServerRenderState, scope: RefreshScope) -> Bool {
        guard !server.isDeleted, !machinesBeingDeleted.contains(server.id),
              !removedServerIDs.contains(server.id) else { return false }
        switch scope {
        case .single:
            // An explicit single-host refresh can confirm trust or test a repair.
            return true
        case .all:
            // Keep the global refresh command's one-shot behavior for paused hosts.
            return state.monitoringFailure?.allowsAutomaticRetry != false
        case .failed:
            // The existing menu command targets failures, not an otherwise stale sample.
            return server.enableDashboardMonitor && state.monitoringFailure?.allowsAutomaticRetry == true
        case .attention:
            return server.enableDashboardMonitor && attentionClock.isRetryable(server.id)
                && state.monitoringFailure?.allowsAutomaticRetry != false
        }
    }

    private func submitMonitoring(
        _ requested: [UUID], scope: RefreshScope, batch: UUID = UUID(),
        evidence: [UUID: MonitoringRetryEvidence] = [:], onFirstReservation: () -> Void = {}
    ) async -> [UUID: Bool] {
        guard !requested.isEmpty else { return [:] }
        guard !didShutdown, !attentionClock.isSuspended else {
            for receipt in evidence.values { receipt.outcome = .skipped(.suspended) }
            return [:]
        }
        guard !Task.isCancelled else {
            for receipt in evidence.values { receipt.outcome = .skipped(.ineligible) }
            return [:]
        }
        let suspension = monitoringSuspensionRevision
        // Reserve the exact configurations before the first suspension. A
        // replacement using the same UUID must never inherit this click.
        let schedule = currentMonitoringSchedule()
        var generations: [UUID: UInt64] = [:]
        var ids: [UUID] = []
        let inspection = evidence.count > 1 ? MonitoringRetryInspection() : nil
        for id in requested {
            guard generations[id] == nil else { continue }
            let receipt = evidence[id]
            guard let generation = monitoringGenerations[id], let server = serverRecords[id],
                  let state = runtimeStates[id]?.renderState else {
                receipt?.outcome = .skipped(.targetChanged)
                continue
            }
            if let receipt {
                guard let expected = receipt.generation,
                      monitoringGeneration(for: server, inspecting: inspection) == expected else {
                    receipt.outcome = .skipped(.targetChanged)
                    continue
                }
            }
            guard !state.isRefreshing, monitoringReservations[id] == nil else {
                receipt?.outcome = .skipped(.busy)
                continue
            }
            guard canRefresh(server, state: state, scope: scope) else {
                receipt?.outcome = .skipped(retryExclusion(for: state))
                continue
            }
            generations[id] = generation
            ids.append(id)
            monitoringReservations[id] = MonitoringReservation(batch: batch, scope: scope, evidence: receipt)
            if ids.count == 1 { onFirstReservation() }
            setRefreshing(true, serverID: id)
        }
        guard !ids.isEmpty else {
            // Reconciliation may have invalidated a disabled/deleted target.
            await monitoringCoordinator.configure(
                targets: schedule.targets, interval: schedule.interval, revision: schedule.revision
            )
            return [:]
        }
        defer {
            // A collector takes ownership of its own busy flag on dispatch. Only
            // release cancelled/rejected reservations still belonging to us.
            let cleanup = evidence.count > 1 ? MonitoringRetryInspection() : nil
            for id in ids where monitoringReservations[id]?.batch == batch {
                if let receipt = evidence[id], receipt.outcome == .skipped(.unconfirmed) {
                    // A reservation that has never left this map did not run.
                    receipt.outcome = .skipped(monitoringGeneration(for: id, inspecting: cleanup) == receipt.generation
                        ? .ineligible : .targetChanged)
                }
                monitoringReservations[id] = nil
                if !collectingMonitors.contains(id) { setRefreshing(false, serverID: id) }
            }
        }
        await monitoringSuspensionTask?.value
        guard !didShutdown, !Task.isCancelled, suspension == monitoringSuspensionRevision else { return [:] }
        let outcomes = await monitoringCoordinator.refreshOutcomes(
            serverIDs: ids, generations: generations, schedule: schedule, reservationID: batch
        )
        for (id, result) in outcomes where result == .busy {
            evidence[id]?.outcome = .skipped(.busy)
        }
        return outcomes.compactMapValues(\.retryResult)
    }

    private func retryExclusion(for state: ServerRenderState) -> DashboardRetrySkip {
        if let failure = state.monitoringFailure, !failure.allowsAutomaticRetry { return .protected(failure) }
        return .ineligible
    }

    func testSSH(_ server: ServerRecord) async {
        do {
            let config = connectionConfig(for: server)
            let elapsed = try await performTrustedConnection(
                config,
                source: .sshTest
            ) {
                try await SSHConnectionTester.test(config)
            }
            server.lastLatencyMS = elapsed * 1000
            server.lastConnectedAt = .now
            if server.verificationStatus == .unverified {
                server.verificationStatus = .sshReady
            }
            var state = runtime(for: server).renderState
            if state.monitoringFailure == nil {
                state.status = state.status == .online ? .online : .unknown
                state.error = nil
            }
            publish(state, for: server.id)
            eventLog.append(serverID: server.id, module: .ssh, message: "SSH 测试成功")
        } catch {
            applyFailure(error, to: server.id)
        }
    }

    func probeMonitor(_ server: ServerRecord) async {
        do {
            let config = connectionConfig(for: server)
            let capabilities = try await performTrustedConnection(
                config,
                source: .monitoring
            ) {
                try await SSHMonitoringService.probeCapabilities(config)
            }
            var state = runtime(for: server).renderState
            state.capabilities = capabilities
            publish(state, for: server.id)
            if let data = try? JSONEncoder().encode(capabilities),
               let json = String(data: data, encoding: .utf8) {
                server.capabilitiesJSON = json
            }
            await refresh(server)
            if runtime(for: server).renderState.status == .online {
                server.verificationStatus = .monitorReady
            }
        } catch {
            if server.verificationStatus == .sshReady {
                server.verificationStatus = .monitorUnsupported
            }
            applyFailure(error, to: server.id)
        }
    }

    func openSession(_ request: SessionOpenRequest, for server: ServerRecord) {
        guard request.serverID == server.id else { return }
        let workspace = terminalRegistry.workspace
        if case .split(let pane, _) = request.policy, !workspace.canSplit(pane) { return }
        route = .section(.terminal)
        serverRecords[server.id] = server
        if request.policy == .reuseRecent,
           let id = workspace.mostRecentTerminal(for: server.id),
           let controller = terminalRegistry.controller(for: id) {
            selectTerminal(controller.session)
            return
        }
        let controller = terminalRegistry.open(for: server, forceNew: true,
            config: connectionConfig(for: server), startImmediately: false)
        if case .split(let pane, let axis) = request.policy,
           !workspace.split(pane, inserting: controller.id, axis: axis) {
            terminalRegistry.close(controller.id)
            return
        }
        selectTerminal(controller.session)
        connectTerminal(controller, server: server)
    }

    @Published private(set) var fileControllers: [UUID: MacSFTPController] = [:]
    private var inspectorFileControllers: [UUID: MacSFTPController] = [:]

    func inspectorFileController(for server: ServerRecord) -> MacSFTPController {
        if let existing = inspectorFileControllers[server.id] { return existing }
        let controller = fileControllers.values.first { $0.server.id == server.id }
            ?? MacSFTPController(server: server, appState: self)
        inspectorFileControllers[server.id] = controller
        return controller
    }
    @Published private(set) var rdpControllers: [UUID: RDPSessionController] = [:]
    let workbenchSessions = WorkbenchSessionRegistry()
    @Published var rdpError: String?

    func openRDP(_ record: RDPConnectionRecord, newTab: Bool = false, password: String? = nil) {
        if MacUIFixture.isEnabled { rdpError = "隔离验收不建立真实 RDP 连接。"; return }
        let workspace = terminalRegistry.workspace
        if !newTab, let existing = workspace.mostRecentRDP(for: record.id), rdpControllers[existing.activePane] != nil {
            route = .section(.terminal); workspace.select(tab: existing.id); return
        }
        do {
            let configuration = try record.configuration()
            let container = record.modelContext?.container
            let machineID = record.id
            let controller = RDPSessionController(configuration: configuration, password: password,
                configurationProvider: {
                    guard let container else { return try record.configuration() }
                    let reader = ModelContext(container)
                    guard let latest = try reader.fetch(FetchDescriptor<RDPConnectionRecord>(predicate: #Predicate { $0.id == machineID })).first else {
                        throw RDPValidationError.invalidAddress
                    }
                    return try latest.configuration()
                })
            rdpControllers[controller.id] = controller
            workspace.add(sessionID: controller.id, serverID: record.id, title: record.displayName, kind: .rdp)
            route = .section(.terminal)
            controller.connect()
        } catch { rdpError = error.localizedDescription }
    }

    func removeRDP(_ machineID: UUID) {
        let tabs = terminalRegistry.workspace.tabs.filter { $0.kind == .rdp && $0.serverID == machineID }
        closeWorkspaceTabs(tabs)
        RDPConnectionActivityStore.shared.remove(machineID)
    }

    func openSFTP(for server: ServerRecord) {
        route = .section(.terminal)
        if let existing = terminalRegistry.workspace.tabs.first(where: { $0.kind == .sftp && $0.serverID == server.id }) {
            terminalRegistry.workspace.select(tab: existing.id)
            return
        }
        let id = UUID()
        let controller = inspectorFileController(for: server)
        fileControllers[id] = controller
        terminalRegistry.workspace.add(sessionID: id, serverID: server.id, title: server.displayName, kind: .sftp)
        controller.beginIfNeeded()
    }

    func closeWorkspaceTabs(_ tabs: [WorkspaceTab]) {
        for tab in tabs {
            for id in tab.layout.panes {
                workbenchSessions.close(id)
                rdpControllers.removeValue(forKey: id)?.close()
                // The file inspector and standalone tab share a controller.
                // Closing a presentation does not interrupt an owned transfer.
                fileControllers.removeValue(forKey: id)
                if let controller = terminalRegistry.controller(for: id) { closeTerminal(controller.session) }
            }
            terminalRegistry.workspace.remove(tab: tab.id)
        }
    }

    func showDetailMode(_ mode: DetailMode) {
        let serverID = terminalRegistry.workspace.selectedTab?.kind == .terminal && route == .section(.terminal)
            ? terminalRegistry.controller(for: terminalRegistry.workspace.activePane ?? UUID())?.serverID
            : route.serverID
        guard let serverID, let server = serverRecords[serverID] else {
            if mode == .terminal { route = .section(.terminal) }
            return
        }
        switch mode {
        case .terminal: openTerminal(for: server)
        case .sftp: openSFTP(for: server)
        case .monitor:
            select(server)
            route = .server(id: server.id, origin: .machines, mode: .monitor)
        }
    }

    func openTerminal(for server: ServerRecord) {
        openSession(SessionOpenRequest(serverID: server.id), for: server)
    }

    func newTerminal(for server: ServerRecord) {
        openSession(SessionOpenRequest(serverID: server.id, policy: .newTab), for: server)
    }

    func splitTerminal(for server: ServerRecord, pane: UUID, axis: TerminalSplitAxis) {
        openSession(SessionOpenRequest(serverID: server.id, policy: .split(pane: pane, axis: axis)), for: server)
    }

    func selectTerminal(_ session: TerminalSession) {
        terminalRegistry.workspace.select(pane: session.id)
        // Monitor selection and the main route are deliberately not changed by panel focus.
    }

    func closeTerminal(_ session: TerminalSession, context: ModelContext? = nil) {
        terminalRegistry.close(session.id)
        if let context {
            context.insert(TerminalSessionHistory(serverID: session.serverID, serverName: session.serverName,
                startedAt: session.createdAt, endedAt: .now, result: session.status == .failed ? "failed" : "closed"))
            try? context.save()
        }
    }

    func reconnectTerminal(_ session: TerminalSession) {
        guard let controller = terminalRegistry.controller(for: session.id),
              let server = serverRecords[session.serverID] else { return }
        controller.recording.stop(reason: "reconnect")
        connectTerminal(controller, server: server)
    }

    func removeRuntimeData(for serverID: UUID) {
        removedServerIDs.insert(serverID)
        if fileServicesEnabled {
            RemoteEditorStore.shared.unregister(serverID: serverID)
            DirectorySyncStore.shared.unregister(serverID: serverID)
        }
        inspectorFileControllers.removeValue(forKey: serverID)?.close()
        if let old = runtimeStates.removeValue(forKey: serverID)?.renderState {
            fleetSummaryState.replace(old: old, with: nil)
        }
        configs[serverID] = nil
        serverRecords[serverID] = nil
        invalidateMonitoring(for: serverID)
        monitoringMembership[serverID] = nil
        attentionClock.remove(serverID: serverID)
        historyBootstrappedServerIDs.remove(serverID)
        historyHydrationQueue.remove(serverID)
        for (id, controller) in fileControllers where controller.server.id == serverID {
            controller.close(); fileControllers[id] = nil
        }
        terminalRegistry.closeAll(for: serverID)
        // Reconcile from live membership. A delayed remove must not cancel a
        // replacement which has been inserted with the same UUID.
        synchronizeMonitoringSchedule()
        Task {
            await ConnectionProcessController.shared.terminateAll(for: serverID)
        }
        if selectedServerID == serverID {
            selectedServerID = nil
            selectedConfig = nil
            detailMode = .monitor
        }
    }

    @discardableResult
    func beginShutdownStateTransition() -> Bool {
        guard !didShutdown else { return false }
        didShutdown = true
        attentionClock.stop()
        monitoringConfigurationTask?.cancel()
        monitoringConfigurationTask = nil
        monitoringSuspensionTask?.cancel()
        monitoringSuspensionTask = nil
        for reservation in monitoringReservations.values { reservation.evidence?.outcome = .skipped(.suspended) }
        monitoringReservations.removeAll()
        retryTargetVersions.removeAll()
        collectingMonitors.removeAll()
        authorizingMonitors.removeAll()
        historyHydrationTask?.cancel()
        historyHydrationTask = nil
        historyHydrationQueue.cancel()
        historyHydrationFailureCount = 0
        return true
    }

    @discardableResult
    private func beginShutdown() -> Bool {
        guard beginShutdownStateTransition() else { return false }
        RemoteEditorStore.shared.commitApplicationTermination()
        AIWorkspace.shared.stopAll()
        connectivityMonitor.cancel()
        guard !MacUIFixture.isEnabled else { return true }
        do {
            try monitoringHistory?.beginLifecycleGap(
                .collectorStopped,
                serverIDs: Array(serverRecords.keys),
                at: monitoringClock.now()
            )
        } catch {
            reportHistoryFailure()
        }
        return true
    }

    func shutdownAndDrain(timeout: Duration = .seconds(8)) async -> AppShutdownReport {
        if let shutdownTask { return await shutdownTask.value }

        let generation = UUID()
        shutdownGeneration = generation
        let task = Task { @MainActor [self] in
            let draftsSaved = await RemoteEditorStore.shared.prepareForApplicationTermination()
            guard draftsSaved else {
                return AppShutdownReport(startedAt: Date(), finishedAt: Date(), results: [])
            }
            guard beginShutdown() else {
                return lastShutdownReport ?? AppShutdownReport(startedAt: Date(), finishedAt: Date(), results: [])
            }
            return await performShutdownDrain(timeout: timeout)
        }
        shutdownTask = task
        let report = await task.value
        guard shutdownGeneration == generation else { return report }
        if didShutdown {
            if lastShutdownReport == nil {
                lastShutdownReport = report
                logShutdownReport(report)
            }
        } else {
            // Draft persistence failed before the irreversible phase. Let a
            // retry create a fresh operation while all services remain live.
            shutdownTask = nil
            shutdownGeneration = nil
        }
        return report
    }

    private func performShutdownDrain(timeout: Duration) async -> AppShutdownReport {
        let clock = ContinuousClock()
        let started = clock.now
        let startedAt = Date()
        let deadline = started.advanced(by: timeout)

        monitoringHistoryService?.cancelImmediately()
        workbenchSessions.beginShutdown()
        var shutdownFileControllers: [ObjectIdentifier: MacSFTPController] = [:]
        for controller in inspectorFileControllers.values {
            shutdownFileControllers[ObjectIdentifier(controller)] = controller
        }
        for controller in fileControllers.values {
            shutdownFileControllers[ObjectIdentifier(controller)] = controller
        }
        let fileTransferTasks = shutdownFileControllers.values.flatMap { $0.beginShutdown() }
        inspectorFileControllers.removeAll()
        rdpControllers.values.forEach { $0.close() }
        rdpControllers.removeAll()
        fileControllers.removeAll()
        let terminalProcesses = terminalRegistry.terminateAll(recordingReason: "interrupted")
        // Recording controllers synchronously enqueue their last frame and end
        // marker from terminateAll(). Seal only after those submissions exist.
        RecordingWriter.sealPendingWritesForShutdown()

        guard !MacUIFixture.isEnabled else {
            let skipped = ShutdownComponent.allCases
                .filter { $0 != .interactiveSessions }
                .map { ShutdownComponentResult(component: $0, outcome: .skipped, duration: .zero) }
            let interactive = ShutdownComponentResult(
                component: .interactiveSessions,
                outcome: .completed,
                duration: started.duration(to: clock.now)
            )
            return AppShutdownReport(startedAt: startedAt, finishedAt: Date(), results: [interactive] + skipped)
        }

        let workbenchSessions = self.workbenchSessions
        let directorySync = DirectorySyncStore.shared
        let monitoring = monitoringCoordinator
        let history = monitoringHistoryService
        let tunnels = portForwardSupervisor
        let operations = [
            AppShutdownOperation(component: .interactiveSessions) { deadline in
                var outcome = await workbenchSessions.stopAndDrain(until: deadline)
                for process in terminalProcesses {
                    let result = await process.stopAndDrain(until: deadline)
                    if result == .timedOut { outcome = .timedOut }
                    else if result == .forced, outcome == .completed { outcome = .forced }
                }
                return outcome
            },
            AppShutdownOperation(component: .fileTransfers) { deadline in
                let clock = ContinuousClock()
                for task in fileTransferTasks {
                    guard clock.now < deadline else { return .timedOut }
                    await task.value
                }
                return clock.now < deadline ? .completed : .timedOut
            },
            AppShutdownOperation(component: .directorySync) { deadline in
                await directorySync.shutdownAndDrain(until: deadline) ? .completed : .timedOut
            },
            AppShutdownOperation(component: .monitoring) { deadline in
                async let collectorStopped = monitoring.stopAndDrain(until: deadline)
                let historyStopped = await history?.stopAndDrain(until: deadline) ?? true
                let stopped = await collectorStopped
                return stopped && historyStopped ? .completed : .timedOut
            },
            AppShutdownOperation(component: .tunnels) { deadline in
                await tunnels.shutdownAndDrain(until: deadline)
            },
            AppShutdownOperation(component: .processes) { deadline in
                await ConnectionProcessController.shared.shutdownAndDrain(until: deadline)
            },
            AppShutdownOperation(component: .recordings) { deadline in
                await RecordingWriter.drainPendingWrites(until: deadline) ? .completed : .timedOut
            }
        ]
        var report = await AppShutdownCoordinator.run(
            operations: operations,
            timeout: timeout,
            startedAt: startedAt,
            deadline: deadline
        )

        let cleanupStart = clock.now
        monitoringHistoryService?.cancelImmediately()
        KeyMaterialStore.cleanupAll()
        RouteKeyMaterialStore.cleanupAll()
        let cleanup = ShutdownComponentResult(
            component: .temporaryKeyMaterial,
            outcome: .completed,
            duration: cleanupStart.duration(to: clock.now)
        )
        report = AppShutdownReport(
            startedAt: report.startedAt,
            finishedAt: Date(),
            results: (report.results + [cleanup]).sorted {
                let order = Dictionary(uniqueKeysWithValues: ShutdownComponent.allCases.enumerated().map { ($1, $0) })
                return order[$0.component, default: .max] < order[$1.component, default: .max]
            }
        )
        return report
    }

    private func logShutdownReport(_ report: AppShutdownReport) {
        let logger = DiagnosticLog.logger(for: .app)
        for result in report.results {
            let components = result.duration.components
            let milliseconds = components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000
            logger.info(
                "shutdown component=\(result.component.rawValue, privacy: .public) outcome=\(result.outcome.rawValue, privacy: .public) elapsed_ms=\(milliseconds, privacy: .public)"
            )
        }
    }

    func updateRefreshInterval(_ interval: TimeInterval) {
        UserDefaults.standard.set(true, forKey: "refreshIntervalConfigured")
        refreshInterval = interval
    }

    func clearCachedServerLocations() {
        for serverID in Array(runtimeStates.keys) {
            guard var state = runtimeStates[serverID]?.renderState, state.snapshot.geoLocation != nil else { continue }
            state.snapshot.geoLocation = nil
            publish(state, for: serverID)
        }
        Task { await ServerLocationService.shared.clearCache() }
    }

    func setMonitoringSleeping(_ sleeping: Bool) {
        guard !didShutdown else { return }
        let suspended = attentionClock.isSuspended
        attentionClock.setSleeping(sleeping)
        synchronizeSuspension(.sleep, active: sleeping, wasSuspended: suspended)
        do {
            if sleeping {
                try monitoringHistory?.beginLifecycleGap(
                    .sleeping,
                    serverIDs: Array(serverRecords.keys),
                    at: monitoringClock.now()
                )
            } else {
                try monitoringHistory?.endLifecycleGap(
                    .sleeping,
                    serverIDs: Array(serverRecords.keys),
                    at: monitoringClock.now()
                )
            }
        } catch {
            reportHistoryFailure()
        }
    }

    func setMonitoringNetworkAvailable(_ available: Bool) {
        guard !didShutdown else { return }
        let suspended = attentionClock.isSuspended
        attentionClock.setNetworkAvailable(available)
        synchronizeSuspension(.network, active: !available, wasSuspended: suspended)
        do {
            if available {
                try monitoringHistory?.endLifecycleGap(
                    .networkInterrupted,
                    serverIDs: Array(serverRecords.keys),
                    at: monitoringClock.now()
                )
            } else {
                try monitoringHistory?.beginLifecycleGap(
                    .networkInterrupted,
                    serverIDs: Array(serverRecords.keys),
                    at: monitoringClock.now()
                )
            }
        } catch {
            reportHistoryFailure()
        }
    }

    private func synchronizeSuspension(
        _ reason: MonitoringSuspensionReason, active: Bool, wasSuspended: Bool
    ) {
        if attentionClock.isSuspended != wasSuspended {
            monitoringSuspensionRevision &+= 1
            if attentionClock.isSuspended {
                let interrupted = collectingMonitors.union(monitoringReservations.keys)
                for reservation in monitoringReservations.values { reservation.evidence?.outcome = .skipped(.suspended) }
                monitoringReservations.removeAll()
                collectingMonitors.removeAll()
                authorizingMonitors.removeAll()
                for id in interrupted { setRefreshing(false, serverID: id) }
            }
        }
        // Serialize rapid offline/online and sleep/wake transitions. A click
        // after recovery must not join a collector from before the interruption.
        let previous = monitoringSuspensionTask
        monitoringSuspensionTask = Task { [weak self] in
            await previous?.value
            guard let self, !self.didShutdown else { return }
            switch reason {
            case .sleep: await self.monitoringCoordinator.setSleeping(active)
            case .network: await self.monitoringCoordinator.setNetworkAvailable(!active)
            }
        }
    }

    func refreshMonitoringPowerMode() {
        guard !didShutdown, !MacUIFixture.isEnabled else { return }
        monitoringLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        Task { [weak self] in
            guard let self, !self.didShutdown else { return }
            await self.monitoringCoordinator.setLowPowerMode(self.monitoringLowPowerMode)
            await self.configureMonitoringSchedule()
        }
    }

    func setMonitorVisible(_ visible: Bool, serverID: UUID) {
        if visible {
            enqueueHistoryHydration(
                serverIDs: [serverID],
                priority: .visible
            )
        }
        Task {
            await monitoringCoordinator.setVisible(visible, serverID: serverID)
        }
    }

    func resolveTrust(_ requestID: UUID) async -> SSHHostKeyProbe? {
        let request = pendingTrust.flatMap { $0.id == requestID ? $0 : nil }
        do {
            if let probe = try await trustCoordinator.accept(requestID) {
                if let request, var state = runtimeStates[request.serverID]?.renderState {
                    if state.monitoringFailure == nil {
                        state.error = nil
                        publish(state, for: request.serverID)
                    }
                    eventLog.append(
                        serverID: request.serverID,
                        module: .ssh,
                        message: "主机信任已确认"
                    )
                }
                return probe
            }
        } catch {
            if let request, runtimeStates[request.serverID] != nil {
                applyFailure(error, to: request.serverID)
            }
        }
        return nil
    }

    func cancelTrust(_ requestID: UUID) {
        trustCoordinator.reject(requestID)
    }

    private func synchronizeMonitoringSchedule() {
        guard !didShutdown, monitoringConfigurationTask == nil else { return }
        monitoringConfigurationTask = Task { [weak self] in
            guard let self else { return }
            self.monitoringConfigurationTask = nil
            await self.configureMonitoringSchedule()
        }
    }

    /// Apply a saved batch of monitor toggles without bootstrapping connections or history.
    func reconcileMonitoringMembership() async {
        guard !didShutdown else { return }
        await configureMonitoringSchedule()
    }

    private func invalidateMonitoring(for serverID: UUID, reason: DashboardRetrySkip = .targetChanged) {
        if reason == .targetChanged { retryTargetVersions[serverID] = nil }
        monitoringGenerations[serverID] = nil
        monitoringReservations.removeValue(forKey: serverID)?.evidence?.outcome = .skipped(reason)
        collectingMonitors.remove(serverID)
        authorizingMonitors[serverID] = nil
        setRefreshing(false, serverID: serverID)
    }

    private func currentMonitoringSchedule() -> MonitoringSchedule {
        let targets: [MonitoringScheduleTarget] = serverRecords.compactMap { id, server in
            guard !machinesBeingDeleted.contains(id), !removedServerIDs.contains(id), !server.isDeleted else { return nil }
            let enabled = server.enableDashboardMonitor
            if let wasEnabled = monitoringMembership[id], wasEnabled != enabled {
                invalidateMonitoring(for: id, reason: .ineligible)
            }
            monitoringMembership[id] = enabled
            if monitoringGenerations[id] == nil {
                nextMonitoringGeneration &+= 1
                monitoringGenerations[id] = nextMonitoringGeneration
            }
            return MonitoringScheduleTarget(
                serverID: id, enabled: enabled,
                generation: monitoringGenerations[id] ?? nextMonitoringGeneration,
                allowsAutomaticRetry: runtimeStates[id]?.renderState.monitoringFailure?.allowsAutomaticRetry != false
            )
        }
        attentionClock.configure(
            targets: targets,
            interval: MonitoringScheduleTarget.effectiveInterval(refreshInterval, lowPowerMode: monitoringLowPowerMode),
            states: runtimeStates
        )
        monitoringScheduleRevision &+= 1
        return MonitoringSchedule(targets: targets, interval: refreshInterval, revision: monitoringScheduleRevision)
    }

    private func configureMonitoringSchedule() async {
        await monitoringSuspensionTask?.value
        guard !didShutdown else { return }
        let schedule = currentMonitoringSchedule()
        await monitoringCoordinator.configure(
            targets: schedule.targets, interval: schedule.interval, revision: schedule.revision
        )
    }

    /// Only an explicitly requested, single-host refresh may bring up the existing
    /// trust dialog. Remember the reason even if that dialog is dismissed.
    private func noteMonitoringTrustChallenge(_ request: HostTrustRequest) {
        let id = request.serverID
        guard let config = authorizingMonitors[id], !attentionClock.isSuspended,
              var state = runtimeStates[id]?.renderState else { return }
        let isEndpoint = request.source == .monitoring && request.config == config
        let isHop = request.source == .connectionRoute && config.route?.hops.contains(where: {
            $0.endpoint.host == request.config.host && $0.endpoint.port == request.config.port
                && $0.endpoint.username == request.config.username
        }) == true
        guard isEndpoint || isHop else { return }
        let failure: MonitoringFailure = request.replacing ? .hostKeyChanged : .hostKeyUntrusted
        state.monitoringFailure = failure
        state.status = .failed
        state.error = failure.summary
        state.diagnostics = nil
        publish(state, for: id)
    }

    private func collectMonitoringRequest(
        serverID: UUID,
        origin: MonitoringRequestOrigin,
        generation: UInt64,
        reservationID: UUID?
    ) async -> MonitoringCollectionOutcome {
        guard !didShutdown, !Task.isCancelled, !attentionClock.isSuspended,
              monitoringGenerations[serverID] == generation,
              let server = serverRecords[serverID],
              let runtime = runtimeStates[serverID], !server.isDeleted,
              !machinesBeingDeleted.contains(serverID) else { return .discarded }

        let reservation: MonitoringReservation?
        if origin == .manual {
            guard let reservationID, let pending = monitoringReservations[serverID],
                  pending.batch == reservationID else { return .discarded }
            reservation = monitoringReservations.removeValue(forKey: serverID)
        } else {
            reservation = nil
        }
        let scope = reservation?.scope
        let receipt = reservation?.evidence
        var startingState = runtime.renderState
        let allowed: Bool
        switch origin {
        case .automatic:
            allowed = refreshInterval > 0 && server.enableDashboardMonitor
                && startingState.monitoringFailure?.allowsAutomaticRetry != false
        case .manual:
            allowed = scope.map { canRefresh(server, state: startingState, scope: $0) } ?? false
        }
        guard allowed else {
            receipt?.outcome = .skipped(retryExclusion(for: startingState))
            setRefreshing(false, serverID: serverID)
            return startingState.monitoringFailure?.allowsAutomaticRetry == false ? .skippedProtected : .discarded
        }

        let suspension = monitoringSuspensionRevision
        let wasPersisted = server.modelContext != nil
        let recordConfig = server.connectionConfig
        let config = connectionConfig(for: server)
        if let receipt {
            guard let expected = receipt.generation, confirmedMonitoringGeneration(for: server) == expected,
                  configs[serverID] == config else {
                receipt.outcome = .skipped(.targetChanged)
                setRefreshing(false, serverID: serverID)
                return .discarded
            }
            // This request now owns the attempt. An interruption or a late
            // result must keep that distinction even if the coordinator has
            // already resumed the batch and the transport has not yet exited.
            receipt.outcome = .skipped(.discarded)
        }
        let enabled = server.enableDashboardMonitor
        let interactive = origin == .manual && scope == .single
        collectingMonitors.insert(serverID)
        func isCurrent() -> Bool {
            !didShutdown && !Task.isCancelled && !attentionClock.isSuspended
                && suspension == monitoringSuspensionRevision
                && monitoringGenerations[serverID] == generation
                && runtimeStates[serverID] === runtime && serverRecords[serverID] === server
                && !machinesBeingDeleted.contains(serverID)
                && (!wasPersisted || server.modelContext != nil) && !server.isDeleted
                && server.enableDashboardMonitor == enabled && server.connectionConfig == recordConfig
                && (receipt == nil || confirmedMonitoringGeneration(for: server) == receipt?.generation)
        }
        defer {
            if !didShutdown, suspension == monitoringSuspensionRevision,
               monitoringGenerations[serverID] == generation,
               runtimeStates[serverID] === runtime {
                collectingMonitors.remove(serverID)
                authorizingMonitors[serverID] = nil
                setRefreshing(false, serverID: serverID)
            }
        }

        startingState.isRefreshing = true
        if startingState.status == .unknown {
            startingState.status = .connecting
        }
        publish(startingState, for: serverID)
        do {
            let started = monitoringClock.scheduleNow()
            var snapshot = try await monitoringSnapshot(
                config: config, origin: origin, interactive: interactive,
                forceScan: startingState.monitoringFailure?.action == .trustedHosts,
                isCurrent: isCurrent
            )
            guard isCurrent() else { return .discarded }
            guard snapshot.capturedAt != .distantPast else { throw MonitoringError.invalidResponse("") }
            if PrivacySettings.disableLocationLookup {
                snapshot.geoLocation = nil
            }
            let elapsed = max(0, monitoringClock.scheduleNow().timeIntervalSince(started))
            applyDerivedMetrics(
                to: &snapshot,
                previous: startingState.snapshot,
                serverID: serverID
            )
            let publishInterval = PerformanceTrace.begin(.monitorPublish)
            var completedState = runtime.renderState
            completedState.snapshot = snapshot
            completedState.history = appendingHistory(
                snapshot,
                to: completedState.history
            )
            completedState.status = .online
            completedState.error = nil
            completedState.diagnostics = nil
            completedState.monitoringFailure = nil
            completedState.isRefreshing = false
            completedState.lastSuccessfulMonitorAt = snapshot.capturedAt
            do {
                try monitoringHistory?.recordSnapshot(snapshot, serverID: serverID)
                if monitoringHistoryError != nil {
                    monitoringHistoryError = nil
                }
            } catch {
                reportHistoryFailure()
            }
            publish(completedState, for: serverID, sampleArrived: true)
            server.lastConnectedAt = .now
            server.lastSuccessfulMonitorAt = snapshot.capturedAt
            server.lastLatencyMS = elapsed * 1000
            PerformanceTrace.end(publishInterval)
            eventLog.append(serverID: serverID, module: .monitoring, message: "监控采集成功")
            receipt?.outcome = .success
            return .success
        } catch {
            guard isCurrent() else { return .discarded }
            var state = runtime.renderState
            guard let classified = MonitoringFailure.classify(error) else {
                return state.monitoringFailure?.allowsAutomaticRetry == false ? .requiresAction : .discarded
            }
            let failure = classified.preservingProtection(over: state.monitoringFailure)
            do {
                try monitoringHistory?.recordFailure(
                    error,
                    serverID: serverID,
                    at: monitoringClock.now()
                )
            } catch {
                reportHistoryFailure()
            }
            state.monitoringFailure = failure
            state.status = .failed
            state.error = failure.summary
            state.isRefreshing = false
            state.diagnostics = SSHDiagnostics.report(config: config, error: error)
            publish(state, for: serverID)
            eventLog.append(
                serverID: serverID, module: .monitoring, level: "error",
                message: "监控采集失败（\((error as? ConnectionError)?.code ?? "MON_FAILED")）"
            )
            receipt?.outcome = .failure(classified)
            return failure.allowsAutomaticRetry ? .failure : .requiresAction
        }
    }

    private func monitoringSnapshot(
        config: ServerConnectionConfig,
        origin: MonitoringRequestOrigin,
        interactive: Bool,
        forceScan: Bool,
        isCurrent: () -> Bool
    ) async throws -> ServerSnapshot {
        if interactive { authorizingMonitors[config.id] = config }
        #if SERVERDASH_MAC_QA
        if MacUIFixture.isEnabled {
            return try await MacUIFixture.monitoringSnapshot(serverID: config.id, origin: origin)
        }
        #endif
        #if DEBUG
        if !fileServicesEnabled, let testMonitoringCollector {
            return try await testMonitoringCollector(config.id, origin, interactive)
        }
        #endif
        // Check every hop and the endpoint before running the command. Do not
        // re-run a collector that reports a changed host key.
        try await authorizeConnection(
            config, source: .monitoring, forceScan: forceScan, interactive: interactive
        )
        authorizingMonitors[config.id] = nil
        guard isCurrent() else { throw CancellationError() }
        return try await SSHMonitoringService.collect(config)
    }

    func authorizeConnection(
        _ config: ServerConnectionConfig,
        source: HostTrustSource,
        forceScan: Bool = false,
        interactive: Bool = true
    ) async throws {
        if MacUIFixture.isEnabled { throw URLError(.notConnectedToInternet) }
        let route = try validateConnectionConfiguration(config, monitoring: source == .monitoring)
        var authorizedPrefix: [ConnectionHop] = []
        for hop in route.hops {
            let hopConfig = ServerConnectionConfig(
                id: config.id,
                credentialID: config.credentialID,
                name: hop.name,
                host: hop.endpoint.host,
                port: hop.endpoint.port,
                username: hop.endpoint.username,
                authentication: .privateKey,
                privateKeyPath: "",
                connectTimeout: hop.connectTimeout
            )
            if authorizedPrefix.isEmpty {
                try await trustCoordinator.authorize(
                    hopConfig,
                    source: .connectionRoute,
                    forceScan: forceScan,
                    interactive: interactive
                )
            } else {
                let prefix = authorizedPrefix
                try await trustCoordinator.authorize(
                    hopConfig,
                    source: .connectionRoute,
                    forceScan: forceScan,
                    interactive: interactive,
                    scanProvider: { host, port, preferred in
                        try HopHostKeyScanner.scan(
                            host: host,
                            port: port,
                            preferredAlgorithm: preferred,
                            via: prefix
                        )
                    }
                )
            }
            authorizedPrefix.append(hop)
        }
        if authorizedPrefix.isEmpty {
            try await trustCoordinator.authorize(
                config,
                source: source,
                forceScan: forceScan,
                interactive: interactive
            )
        } else {
            let prefix = authorizedPrefix
            try await trustCoordinator.authorize(
                config,
                source: source,
                forceScan: forceScan,
                interactive: interactive,
                scanProvider: { host, port, preferred in
                    try HopHostKeyScanner.scan(
                        host: host,
                        port: port,
                        preferredAlgorithm: preferred,
                        via: prefix
                    )
                }
            )
        }
    }

    private func validateConnectionConfiguration(
        _ config: ServerConnectionConfig, monitoring: Bool
    ) throws -> ConnectionRoute {
        guard let persistedRoute = config.route else {
            throw ConnectionRouteError.invalidPersistedRoute
        }
        let route = try persistedRoute.validated(
            finalEndpoint: ConnectionEndpoint(
                host: config.host,
                port: config.port,
                username: config.username
            )
        )
        let credentialProvider = SystemCredentialProvider()
        for hop in route.hops {
            _ = try credentialProvider.resolve(hop.credential, hopID: hop.id)
        }
        if config.identityReferenceMissing {
            throw ConnectionError.identityReferenceMissing
        }
        let requiresPassword = config.authentication == .password ||
            (config.authentication == .keyThenPassword && config.privateKeyPath.isEmpty && !config.usesImportedKey)
        if requiresPassword {
            if monitoring {
                let status = KeychainService.secretLookupStatus(account: config.credentialID.uuidString)
                try MonitoringFailure.requireStoredPassword(status: status)
            } else if !KeychainService.hasPassword(for: config.credentialID) {
                throw ConnectionError.credentialMissing
            }
        }
        if config.authentication == .privateKey {
            if config.usesImportedKey {
                guard let keyID = config.sshKeyID,
                      (try KeychainService.secret(
                          account: KeychainService.importedKeyAccount(for: keyID)
                      )) != nil else {
                    throw ConnectionError.credentialMissing
                }
            } else if config.privateKeyPath.isEmpty {
                throw ConnectionError.privateKeyMissing
            } else {
                let expanded = NSString(string: config.privateKeyPath).expandingTildeInPath
                guard FileManager.default.isReadableFile(atPath: expanded) else {
                    throw ConnectionRouteError.credentialUnavailable(
                        hopID: config.id,
                        reason: "目标私钥不可读"
                    )
                }
            }
        }
        return route
    }

    /// Machines whose deletion is in progress, and a per-machine generation
    /// that advances whenever a deletion starts, so an authorization that
    /// was already waiting cannot start a tunnel for a host being deleted.
    private var machinesBeingDeleted: Set<UUID> = []
    private var machineDeletionGenerations: [UUID: UInt64] = [:]

    func beginMachineDeletion(_ ids: [UUID]) {
        for id in ids {
            machinesBeingDeleted.insert(id)
            machineDeletionGenerations[id, default: 0] &+= 1
            invalidateMonitoring(for: id)
        }
        synchronizeMonitoringSchedule()
    }

    func endMachineDeletion(_ ids: [UUID]) {
        machinesBeingDeleted.subtract(ids)
        synchronizeMonitoringSchedule()
    }

    /// Re-reads the supervisor right before a deletion commits.
    func verifyPortForwardsStopped(ruleIDs: [UUID]) async throws {
        for ruleID in ruleIDs {
            if let snapshot = await portForwardSupervisor.snapshot(ruleID: ruleID), snapshot.state != .stopped {
                throw ConnectionRouteError.tunnelStopTimedOut
            }
        }
    }

    func startPortForward(
        rule: PortForwardRule,
        server: ServerRecord,
        exposureConfirmed: Bool = false,
        remoteForwardConfirmed: Bool = false
    ) async throws {
        let serverID = server.id
        guard !machinesBeingDeleted.contains(serverID) else { throw PortForwardDeletionInProgressError() }
        let deletionGeneration = machineDeletionGenerations[serverID]
        func deletionStarted() -> Bool {
            machinesBeingDeleted.contains(serverID) || machineDeletionGenerations[serverID] != deletionGeneration
        }
        let config = connectionConfig(for: server)
        eventLog.append(
            serverID: server.id,
            module: .ssh,
            message: "SSH 隧道启动请求（风险：\(rule.operationRisk)，规则级幂等）"
        )
        do {
            try await authorizeConnection(config, source: .tunnel)
            // A deletion that began while authorization waited wins.
            guard !deletionStarted() else { throw PortForwardDeletionInProgressError() }
            let snapshot = try await portForwardSupervisor.start(
                rule: rule,
                config: config,
                exposureConfirmed: exposureConfirmed,
                remoteForwardConfirmed: remoteForwardConfirmed
            )
            if deletionStarted() {
                if let stopped = try? await portForwardSupervisor.stop(ruleID: rule.id) {
                    portForwardSnapshots[rule.id] = stopped
                }
                throw PortForwardDeletionInProgressError()
            }
            portForwardSnapshots[rule.id] = snapshot
            eventLog.append(
                serverID: server.id,
                module: .ssh,
                message: "SSH 隧道启动后复查为 Ready"
            )
        } catch {
            eventLog.append(
                serverID: server.id,
                module: .ssh,
                level: "error",
                message: "SSH 隧道启动失败（已脱敏）"
            )
            throw error
        }
    }

    func stopPortForward(ruleID: UUID, serverID: UUID?) async throws {
        eventLog.append(
            serverID: serverID,
            module: .ssh,
            message: "SSH 隧道停止请求（规则级幂等）"
        )
        if let snapshot = try await portForwardSupervisor.stop(ruleID: ruleID) {
            portForwardSnapshots[ruleID] = snapshot
        }
        eventLog.append(
            serverID: serverID,
            module: .ssh,
            message: "SSH 隧道停止后复查为 Stopped"
        )
    }

    func stopPortForwards(ruleIDs: [UUID], serverID: UUID) async throws {
        for ruleID in ruleIDs {
            try await stopPortForward(ruleID: ruleID, serverID: serverID)
            if let snapshot = await portForwardSupervisor.snapshot(ruleID: ruleID),
               snapshot.state != .stopped {
                throw ConnectionRouteError.tunnelStopTimedOut
            }
        }
    }

    func refreshPortForwardSnapshots() async {
        let snapshots = await portForwardSupervisor.snapshots()
        portForwardSnapshots = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.ruleID, $0) })
    }

    func performTrustedConnection<T>(
        _ config: ServerConnectionConfig,
        source: HostTrustSource,
        operation: () async throws -> T
    ) async throws -> T {
        if MacUIFixture.isEnabled { throw URLError(.notConnectedToInternet) }
        try await authorizeConnection(config, source: source)
        do {
            return try await operation()
        } catch {
            let connectionError = (error as? ConnectionError) ?? ConnectionError.classify(
                error.localizedDescription,
                host: config.host,
                port: config.port
            )
            switch connectionError {
            case .hostKeyChanged, .hostKeyUntrusted:
                try await authorizeConnection(config, source: source, forceScan: true)
                return try await operation()
            default:
                throw error
            }
        }
    }

    private func applyFailure(_ error: Error, to serverID: UUID) {
        guard var state = runtimeStates[serverID]?.renderState,
              let failure = MonitoringFailure.classify(error) else { return }
        if state.monitoringFailure == nil {
            state.status = failure.action == .trustedHosts ? .unknown : .failed
            state.error = failure.summary
            state.diagnostics = configs[serverID].map { SSHDiagnostics.report(config: $0, error: error) }
            publish(state, for: serverID)
        }
        eventLog.append(
            serverID: serverID,
            module: .ssh,
            level: "error",
            message: "连接失败（\((error as? ConnectionError)?.code ?? "SSH_FAILED")）"
        )
    }

    private func connectTerminal(_ controller: TerminalSessionController, server: ServerRecord, forceScan: Bool = false) {
        if MacUIFixture.isEnabled {
            controller.status = .connected
            controller.hostView.feedLocalOutput("隔离会话：仅用于界面验收，不建立网络连接。\r\nfixture@server:~$ ")
            return
        }
        // Allocate the pane before authorization. Completion never navigates or changes focus.
        controller.terminate()
        let generation = UUID()
        controller.connectionGeneration = generation
        controller.status = .connecting
        controller.lastError = nil
        let config = connectionConfig(for: server)
        controller.updateConfig(config)
        controller.onHostKeyFailure = { [weak self, weak controller, weak server] _ in
            guard let self, let controller, let server,
                  self.terminalRegistry.controller(for: controller.id) === controller else { return }
            self.connectTerminal(controller, server: server, forceScan: true)
        }
        controller.connectionTask = Task { [weak self, weak controller] in
            guard let self, let controller else { return }
            do {
                try await authorizeConnection(config, source: .terminal, forceScan: forceScan)
                try Task.checkCancellation()
                guard controller.connectionGeneration == generation,
                      terminalRegistry.controller(for: controller.id) === controller else { return }
                controller.start()
            } catch {
                guard controller.connectionGeneration == generation,
                      terminalRegistry.controller(for: controller.id) === controller else { return }
                controller.status = (error is CancellationError || (error as? ConnectionError) == .cancelled) ? .disconnected : .failed
                controller.lastError = controller.status == .disconnected ? "连接已取消；可手动重试。" : error.localizedDescription
            }
            if controller.connectionGeneration == generation { controller.connectionTask = nil }
        }
    }

    private func appendingHistory(
        _ snapshot: ServerSnapshot,
        to history: [MetricPoint]
    ) -> [MetricPoint] {
        var points = history
        points.append(
            metricPoint(from: snapshot)
        )
        return Array(points.suffix(120))
    }

    private func metricPoint(from snapshot: ServerSnapshot) -> MetricPoint {
        MetricPoint(
            date: snapshot.capturedAt,
            cpu: snapshot.cpuUsage,
            memory: snapshot.memoryUsage,
            download: snapshot.downloadBytesPerSecond,
            upload: snapshot.uploadBytesPerSecond,
            load1: snapshot.load1,
            load5: snapshot.load5,
            load15: snapshot.load15,
            swapUsage: snapshot.swapUsage
        )
    }

    private func applyDerivedMetrics(
        to snapshot: inout ServerSnapshot,
        previous: ServerSnapshot?,
        serverID: UUID
    ) {
        guard let previous, previous.capturedAt != .distantPast else { return }
        let elapsed = max(0.1, snapshot.capturedAt.timeIntervalSince(previous.capturedAt))
        snapshot.networkInterfaces = snapshot.networkInterfaces.map { current in
            var updated = current
            if let prior = previous.networkInterfaces.first(where: { $0.name == current.name }) {
                updated.downloadBytesPerSecond = max(
                    0,
                    (current.receivedBytes - prior.receivedBytes) / elapsed
                )
                updated.uploadBytesPerSecond = max(
                    0,
                    (current.sentBytes - prior.sentBytes) / elapsed
                )
            }
            return updated
        }

        let pinnedName = UserDefaults.standard.string(
            forKey: "defaultNetworkInterface.\(serverID.uuidString)"
        )
        let selectedInterface = snapshot.networkInterfaces.first {
            $0.name == pinnedName
        } ?? snapshot.networkInterfaces.first {
            $0.name == snapshot.activeNetworkInterface
        } ?? snapshot.networkInterfaces.max {
            ($0.receivedBytes + $0.sentBytes) < ($1.receivedBytes + $1.sentBytes)
        }

        if let selectedInterface {
            snapshot.activeNetworkInterface = selectedInterface.name
            snapshot.networkReceivedBytes = selectedInterface.receivedBytes
            snapshot.networkSentBytes = selectedInterface.sentBytes
            snapshot.downloadBytesPerSecond = selectedInterface.downloadBytesPerSecond
            snapshot.uploadBytesPerSecond = selectedInterface.uploadBytesPerSecond
            snapshot.networkInterfaces = snapshot.networkInterfaces.map { item in
                var updated = item
                updated.isActive = item.name == selectedInterface.name
                return updated
            }
        } else {
            snapshot.downloadBytesPerSecond = max(
                0,
                (snapshot.networkReceivedBytes - previous.networkReceivedBytes) / elapsed
            )
            snapshot.uploadBytesPerSecond = max(
                0,
                (snapshot.networkSentBytes - previous.networkSentBytes) / elapsed
            )
        }
    }

    private func reportHistoryFailure() {
        let message = "监控历史写入失败；实时快照仍可用。"
        if monitoringHistoryError != message {
            monitoringHistoryError = message
        }
        eventLog.append(
            serverID: nil,
            module: .data,
            level: "error",
            message: "监控历史持久化失败（MON_HISTORY_STORE）"
        )
    }
}

struct PortForwardDeletionInProgressError: LocalizedError {
    var errorDescription: String? { "该主机正在删除，未启动端口转发。" }
}
