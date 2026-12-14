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
    typealias Jitter = @Sendable (ClosedRange<TimeInterval>) -> TimeInterval

    private struct TargetState {
        var enabled: Bool
        var failureCount = 0
    }

    private struct QueueEntry {
        let serverID: UUID
        var priority: MonitoringRequestPriority
        var notBefore: Date
        let sequence: UInt64
        var automatic: Bool
    }

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let baseMaximumConcurrency: Int
    private let operation: Operation
    private let jitter: Jitter
    private let clock: any MonitoringClock
    private var targets: [UUID: TargetState] = [:]
    private var queue: [UUID: QueueEntry] = [:]
    private var running: [UUID: Task<Void, Never>] = [:]
    private var waiters: [UUID: [Waiter]] = [:]
    private var visibleServerIDs: Set<UUID> = []
    private var selectedServerID: UUID?
    private var wakeTask: Task<Void, Never>?
    private var suspensionReasons: Set<MonitoringSuspensionReason> = []
    private var configuredInterval: TimeInterval = 5
    private var lowPowerMode = false
    private var sequence: UInt64 = 0
    private var stopped = false
    private var nextDispatchDate = Date.distantPast

    init(
        maximumConcurrency: Int = 5,
        clock: any MonitoringClock = SystemMonitoringClock(),
        jitter: @escaping Jitter = { range in Double.random(in: range) },
        operation: @escaping Operation
    ) {
        baseMaximumConcurrency = max(1, maximumConcurrency)
        self.clock = clock
        self.jitter = jitter
        self.operation = operation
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
        interval: TimeInterval
    ) {
        stopped = false
        configuredInterval = max(0, interval)
        let newIDs = Set(newTargets.map(\.serverID))
        let removedIDs = Set(targets.keys).subtracting(newIDs)
        for serverID in removedIDs {
            remove(serverID: serverID)
        }

        for target in newTargets {
            let wasEnabled = targets[target.serverID]?.enabled
            var state = targets[target.serverID] ?? TargetState(enabled: target.enabled)
            state.enabled = target.enabled
            targets[target.serverID] = state
            if !target.enabled || configuredInterval == 0 {
                if queue[target.serverID]?.automatic == true {
                    queue[target.serverID] = nil
                }
                // Pausing stops the host's in-flight collection. A host that was
                // already paused keeps its explicit manual refresh when an
                // unrelated host's setting triggers a full reconfiguration.
                if !target.enabled, wasEnabled == true {
                    running[target.serverID]?.cancel()
                }
                continue
            }
            if queue[target.serverID] == nil, running[target.serverID] == nil {
                enqueueAutomatic(
                    target.serverID,
                    priority: basePriority(for: target.serverID),
                    delay: initialStagger()
                )
            }
        }
        pump()
    }

    func refresh(
        serverIDs: [UUID],
        priority: MonitoringRequestPriority = .manual
    ) async -> [UUID: Bool] {
        await withTaskGroup(of: (UUID, Bool).self, returning: [UUID: Bool].self) { group in
            for serverID in serverIDs {
                group.addTask {
                    (serverID, await self.enqueueAndWait(serverID: serverID, priority: priority))
                }
            }
            var results: [UUID: Bool] = [:]
            for await (serverID, succeeded) in group {
                results[serverID] = succeeded
            }
            return results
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
        targets[serverID] = nil
        queue[serverID] = nil
        running[serverID]?.cancel()
        resumeWaiters(for: serverID, succeeded: false)
        scheduleWake()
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
            resumeWaiters(for: serverID, succeeded: false)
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
        configuredInterval * (lowPowerMode ? 2 : 1)
    }

    private var isSuspended: Bool {
        !suspensionReasons.isEmpty
    }

    private func enqueueAndWait(
        serverID: UUID,
        priority: MonitoringRequestPriority
    ) async -> Bool {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                guard !Task.isCancelled,
                      targets[serverID] != nil,
                      !stopped else {
                    continuation.resume(returning: false)
                    return
                }
                waiters[serverID, default: []].append(
                    Waiter(id: waiterID, continuation: continuation)
                )
                enqueue(
                    serverID,
                    priority: priority,
                    notBefore: clock.now(),
                    automatic: false
                )
                pump()
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(waiterID, serverID: serverID)
            }
        }
    }

    private func cancelWaiter(_ waiterID: UUID, serverID: UUID) {
        guard var serverWaiters = waiters[serverID],
              let index = serverWaiters.firstIndex(where: { $0.id == waiterID }) else {
            return
        }
        let waiter = serverWaiters.remove(at: index)
        waiters[serverID] = serverWaiters.isEmpty ? nil : serverWaiters
        waiter.continuation.resume(returning: false)
    }

    private func enqueue(
        _ serverID: UUID,
        priority: MonitoringRequestPriority,
        notBefore: Date,
        automatic: Bool
    ) {
        guard let target = targets[serverID],
              (!automatic || target.enabled),
              !stopped else { return }
        if running[serverID] != nil {
            return
        }
        if var existing = queue[serverID] {
            existing.priority = max(existing.priority, priority)
            existing.notBefore = min(existing.notBefore, notBefore)
            existing.automatic = existing.automatic && automatic
            queue[serverID] = existing
            return
        }
        sequence &+= 1
        queue[serverID] = QueueEntry(
            serverID: serverID,
            priority: priority,
            notBefore: notBefore,
            sequence: sequence,
            automatic: automatic
        )
    }

    private func enqueueAutomatic(
        _ serverID: UUID,
        priority: MonitoringRequestPriority,
        delay: TimeInterval
    ) {
        guard configuredInterval > 0 else { return }
        enqueue(
            serverID,
            priority: priority,
            notBefore: clock.now().addingTimeInterval(max(0, delay)),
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
              clock.now() >= nextDispatchDate,
              let entry = nextReadyEntry(now: clock.now()) {
            queue[entry.serverID] = nil
            let serverID = entry.serverID
            let operation = self.operation
            let origin: MonitoringRequestOrigin = entry.automatic ? .automatic : .manual
            PerformanceTrace.event(.monitorSchedulerDispatch)
            nextDispatchDate = clock.now().addingTimeInterval(
                1 / Self.maximumDispatchesPerSecond
            )
            running[serverID] = Task {
                let succeeded = await operation(serverID, origin)
                self.finished(
                    serverID: serverID,
                    succeeded: succeeded,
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

    private func finished(serverID: UUID, succeeded: Bool, cancelled: Bool) {
        running[serverID] = nil
        resumeWaiters(for: serverID, succeeded: succeeded)
        guard !stopped, targets[serverID]?.enabled == true else {
            pump()
            return
        }

        if cancelled {
            // Sleep, network loss, and shutdown are lifecycle events, not failures.
        } else if succeeded {
            targets[serverID]?.failureCount = 0
        } else {
            targets[serverID]?.failureCount += 1
        }
        if configuredInterval > 0, !isSuspended {
            let failures = targets[serverID]?.failureCount ?? 0
            let baseDelay = succeeded
                ? effectiveRefreshInterval
                : MonitoringBackoff.delay(after: failures)
            let jitterAmount = jitter(0...max(0, baseDelay * 0.2))
            enqueueAutomatic(
                serverID,
                priority: succeeded ? basePriority(for: serverID) : .retry,
                delay: baseDelay + jitterAmount
            )
        }
        pump()
    }

    private func resumeWaiters(for serverID: UUID, succeeded: Bool) {
        let serverWaiters = waiters.removeValue(forKey: serverID) ?? []
        for waiter in serverWaiters {
            waiter.continuation.resume(returning: succeeded)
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
                resumeWaiters(for: serverID, succeeded: false)
            }
        } else {
            for (serverID, state) in targets where state.enabled && configuredInterval > 0 {
                if running[serverID] == nil {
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
        guard !stopped, !isSuspended, running.count < maximumConcurrency,
              let nextDate = queue.values.map(\.notBefore).min() else {
            return
        }
        let rateLimitedDate = max(nextDate, nextDispatchDate)
        let delay = max(0, rateLimitedDate.timeIntervalSince(clock.now()))
        let clock = self.clock
        wakeTask = Task {
            do {
                try await clock.sleep(for: delay)
            } catch {
                return
            }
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

    var hasSnapshot: Bool {
        snapshot.capturedAt != .distantPast
    }

    func isStale(refreshInterval: TimeInterval, now: Date = .now) -> Bool {
        let last = lastSuccessfulMonitorAt ?? (
            snapshot.capturedAt == .distantPast ? nil : snapshot.capturedAt
        )
        guard let last else { return false }
        return now.timeIntervalSince(last) > max(15, refreshInterval * 3)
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

    var fleetSummary: FleetMonitoringSummary {
        fleetSummaryState.value
    }

    var terminalSessions: [TerminalSession] {
        terminalRegistry.sessions
    }

    private var selectedConfig: ServerConnectionConfig?
    private var serverRecords: [UUID: ServerRecord] = [:]
    private var runtimeStates: [UUID: ServerRuntimeState] = [:]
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
    ) { [weak self] serverID, origin in
        guard let self else { return false }
        return await self.collectMonitoringRequest(serverID: serverID, origin: origin)
    }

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
        monitoringHistoryService: MacMonitoringHistoryService? = nil
    ) {
        self.terminalRegistry = terminalRegistry ?? TerminalSessionRegistry()
        self.fileServicesEnabled = fileServicesEnabled
        self.trustCoordinator = trustCoordinator
        self.monitoringClock = monitoringClock
        self.portForwardSupervisor = portForwardSupervisor
        self.monitoringHistoryService = monitoringHistoryService
        let savedInterval = UserDefaults.standard.double(forKey: "refreshInterval")
        refreshInterval = savedInterval == 0 && !UserDefaults.standard.bool(forKey: "refreshIntervalConfigured")
            ? 5
            : savedInterval
        trustCoordinator.currentDidChange = { [weak self] request in
            self?.pendingTrust = request
        }
        connectivityMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                self?.setMonitoringNetworkAvailable(path.status == .satisfied)
            }
        }
        connectivityMonitor.start(
            queue: DispatchQueue(label: "com.serverdash.monitoring.connectivity")
        )
        monitoringHistoryService?.onError = { [weak self] _ in
            self?.reportHistoryFailure()
        }
        Task { [weak self] in
            guard let self else { return }
            await self.monitoringCoordinator.setLowPowerMode(
                ProcessInfo.processInfo.isLowPowerModeEnabled
            )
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
            serverRecords[server.id] = server
            let config = connectionCatalog.config(
                for: server,
                cached: configs[server.id]
            )
            if runtimeStates[server.id] == nil {
                initializeRuntime(
                    for: server,
                    resolvedConfig: config,
                    synchronizeMonitoring: false
                )
            } else {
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
        if fileServicesEnabled {
            let fileAccess = DesktopFileAccess(server: server, appState: self)
            DirectorySyncStore.shared.register(fileAccess)
            RemoteEditorStore.shared.register(fileAccess)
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

    func cacheConfig(_ value: ServerConnectionConfig) {
        var config = value
        if let server = serverRecords[value.id] {
            config.route = connectionConfig(for: server).route
        } else if let existing = configs[value.id] {
            config.route = existing.route
        }
        configs[value.id] = config
    }

    func applyResolvedConfigs(_ resolved: [UUID: ServerConnectionConfig]) {
        configs.merge(resolved) { old, new in
            var config = new
            if config.advancedSettings == nil, let advanced = old.advancedSettings {
                config.advancedSettings = advanced
                config.connectTimeout = TimeInterval(advanced.connectTimeout)
            }
            return config
        }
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
        runtime(for: server).renderState.isStale(refreshInterval: refreshInterval)
    }

    private func runtimeState(for serverID: UUID) -> ServerRuntimeState {
        if let runtime = runtimeStates[serverID] { return runtime }
        let runtime = ServerRuntimeState(serverID: serverID)
        runtimeStates[serverID] = runtime
        return runtime
    }

    private func publish(_ state: ServerRenderState, for serverID: UUID) {
        let runtime = runtimeState(for: serverID)
        let old = runtime.renderState
        guard old != state else { return }
        runtime.publish(state)
        fleetSummaryState.replace(old: old, with: state)
    }

    private func setRefreshing(_ refreshing: Bool, serverID: UUID) {
        var state = runtimeState(for: serverID).renderState
        guard state.isRefreshing != refreshing else { return }
        state.isRefreshing = refreshing
        publish(state, for: serverID)
    }

    func applyValidatedSnapshot(_ snapshot: ServerSnapshot, to server: ServerRecord) {
        guard !didShutdown, !Task.isCancelled else { return }
        let interval = PerformanceTrace.begin(.monitorPublish)
        defer { PerformanceTrace.end(interval) }
        var state = runtime(for: server).renderState
        state.snapshot = snapshot
        state.history = [metricPoint(from: snapshot)]
        state.status = .online
        state.error = nil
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
        publish(state, for: server.id)
        server.lastConnectedAt = snapshot.capturedAt
        server.lastSuccessfulMonitorAt = snapshot.capturedAt
        server.verificationStatus = .monitorReady
        if selectedServerID == server.id {
            selectedConfig = server.connectionConfig
        }
    }

    func refresh(_ server: ServerRecord) async {
        serverRecords[server.id] = server
        await configureMonitoringSchedule()
        setRefreshing(true, serverID: server.id)
        defer { setRefreshing(false, serverID: server.id) }
        _ = await monitoringCoordinator.refresh(serverIDs: [server.id])
    }

    func refreshAll(_ servers: [ServerRecord], failedOnly: Bool = false) async {
        for server in servers {
            serverRecords[server.id] = server
        }
        await configureMonitoringSchedule()
        let targets = servers.filter { server in
            !failedOnly || runtime(for: server).renderState.status == .failed
        }
        guard !targets.isEmpty else { return }
        let serverIDs = targets.map(\.id)
        serverIDs.forEach { setRefreshing(true, serverID: $0) }
        defer { serverIDs.forEach { setRefreshing(false, serverID: $0) } }
        _ = await monitoringCoordinator.refresh(serverIDs: serverIDs)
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
            state.status = state.status == .online ? .online : .unknown
            state.error = nil
            publish(state, for: server.id)
            eventLog.append(serverID: server.id, module: .ssh, message: "SSH 测试成功")
        } catch {
            applyFailure(
                error,
                to: server.id,
                remoteOS: runtime(for: server).renderState.snapshot.distribution
            )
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
            applyFailure(
                error,
                to: server.id,
                remoteOS: runtime(for: server).renderState.snapshot.distribution
            )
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
        RemoteEditorStore.shared.unregister(serverID: serverID)
        DirectorySyncStore.shared.unregister(serverID: serverID)
        inspectorFileControllers.removeValue(forKey: serverID)?.close()
        if let old = runtimeStates.removeValue(forKey: serverID)?.renderState {
            fleetSummaryState.replace(old: old, with: nil)
        }
        configs[serverID] = nil
        serverRecords[serverID] = nil
        historyBootstrappedServerIDs.remove(serverID)
        historyHydrationQueue.remove(serverID)
        for (id, controller) in fileControllers where controller.server.id == serverID {
            controller.close(); fileControllers[id] = nil
        }
        terminalRegistry.closeAll(for: serverID)
        Task {
            await monitoringCoordinator.remove(serverID: serverID)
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
            var state = runtimeState(for: serverID).renderState
            guard state.snapshot.geoLocation != nil else { continue }
            state.snapshot.geoLocation = nil
            publish(state, for: serverID)
        }
        Task { await ServerLocationService.shared.clearCache() }
    }

    func setMonitoringSleeping(_ sleeping: Bool) {
        guard !didShutdown else { return }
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
        Task { [weak self] in
            guard let self, !self.didShutdown else { return }
            await self.monitoringCoordinator.setSleeping(sleeping)
        }
    }

    func setMonitoringNetworkAvailable(_ available: Bool) {
        guard !didShutdown else { return }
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
        Task { [weak self] in
            guard let self, !self.didShutdown else { return }
            await self.monitoringCoordinator.setNetworkAvailable(available)
        }
    }

    func refreshMonitoringPowerMode() {
        Task {
            await monitoringCoordinator.setLowPowerMode(
                ProcessInfo.processInfo.isLowPowerModeEnabled
            )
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
                if let request {
                    var state = runtimeState(for: request.serverID).renderState
                    state.error = nil
                    publish(state, for: request.serverID)
                    eventLog.append(
                        serverID: request.serverID,
                        module: .ssh,
                        message: "主机信任已确认"
                    )
                }
                return probe
            }
        } catch {
            if let request {
                applyFailure(error, to: request.serverID, remoteOS: nil)
            }
        }
        return nil
    }

    func cancelTrust(_ requestID: UUID) {
        trustCoordinator.reject(requestID)
    }

    private func synchronizeMonitoringSchedule() {
        Task { [weak self] in
            await self?.configureMonitoringSchedule()
        }
    }

    /// Apply a saved batch of monitor toggles without bootstrapping connections or history.
    func reconcileMonitoringMembership() async {
        guard !didShutdown else { return }
        await configureMonitoringSchedule()
    }

    private func configureMonitoringSchedule() async {
        let targets = serverRecords.values.map {
            MonitoringScheduleTarget(
                serverID: $0.id,
                enabled: $0.enableDashboardMonitor
            )
        }
        await monitoringCoordinator.configure(
            targets: targets,
            interval: refreshInterval
        )
    }

    private func collectMonitoringRequest(
        serverID: UUID,
        origin: MonitoringRequestOrigin
    ) async -> Bool {
        guard !didShutdown, !Task.isCancelled,
              let server = serverRecords[serverID],
              origin == .manual || server.enableDashboardMonitor else {
            return false
        }
        return await collect(server)
    }

    private func collect(_ server: ServerRecord) async -> Bool {
        guard !didShutdown, !Task.isCancelled else { return false }
        var startingState = runtime(for: server).renderState
        startingState.isRefreshing = true
        if startingState.status == .unknown {
            startingState.status = .connecting
        }
        publish(startingState, for: server.id)
        do {
            let config = connectionConfig(for: server)
            let started = Date()
            var snapshot = try await performTrustedConnection(
                config,
                source: .monitoring
            ) {
                try await SSHMonitoringService.collect(config)
            }
            guard !didShutdown else { return false }
            guard !Task.isCancelled else {
                setRefreshing(false, serverID: server.id)
                return false
            }
            if PrivacySettings.disableLocationLookup {
                snapshot.geoLocation = nil
            }
            let elapsed = Date().timeIntervalSince(started)
            applyDerivedMetrics(
                to: &snapshot,
                previous: startingState.snapshot,
                serverID: server.id
            )
            let publishInterval = PerformanceTrace.begin(.monitorPublish)
            var completedState = runtime(for: server).renderState
            completedState.snapshot = snapshot
            completedState.history = appendingHistory(
                snapshot,
                to: completedState.history
            )
            completedState.status = .online
            completedState.error = nil
            completedState.diagnostics = nil
            completedState.isRefreshing = false
            completedState.lastSuccessfulMonitorAt = snapshot.capturedAt
            do {
                try monitoringHistory?.recordSnapshot(snapshot, serverID: server.id)
                if monitoringHistoryError != nil {
                    monitoringHistoryError = nil
                }
            } catch {
                reportHistoryFailure()
            }
            publish(completedState, for: server.id)
            server.lastConnectedAt = .now
            server.lastSuccessfulMonitorAt = snapshot.capturedAt
            server.lastLatencyMS = elapsed * 1000
            PerformanceTrace.end(publishInterval)
            eventLog.append(serverID: server.id, module: .monitoring, message: "监控采集成功")
            return true
        } catch {
            guard !didShutdown else { return false }
            if Task.isCancelled || (error as? ConnectionError) == .cancelled {
                setRefreshing(false, serverID: server.id)
                return false
            }
            do {
                try monitoringHistory?.recordFailure(
                    error,
                    serverID: server.id,
                    at: monitoringClock.now()
                )
            } catch {
                reportHistoryFailure()
            }
            applyFailure(
                error,
                to: server.id,
                remoteOS: runtime(for: server).renderState.snapshot.distribution
            )
            return false
        }
    }

    func authorizeConnection(
        _ config: ServerConnectionConfig,
        source: HostTrustSource,
        forceScan: Bool = false
    ) async throws {
        if MacUIFixture.isEnabled { throw URLError(.notConnectedToInternet) }
        let route = try validateConnectionConfiguration(config)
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
                    forceScan: forceScan
                )
            } else {
                let prefix = authorizedPrefix
                try await trustCoordinator.authorize(
                    hopConfig,
                    source: .connectionRoute,
                    forceScan: forceScan,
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
                forceScan: forceScan
            )
        } else {
            let prefix = authorizedPrefix
            try await trustCoordinator.authorize(
                config,
                source: source,
                forceScan: forceScan,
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
        _ config: ServerConnectionConfig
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
        let hasPassword = KeychainService.hasPassword(for: config.credentialID)
        if config.authentication == .password, !hasPassword {
            throw ConnectionError.credentialMissing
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
        if config.authentication == .keyThenPassword,
           config.privateKeyPath.isEmpty,
           !config.usesImportedKey,
           !hasPassword {
            throw ConnectionError.credentialMissing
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
        }
    }

    func endMachineDeletion(_ ids: [UUID]) {
        machinesBeingDeleted.subtract(ids)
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

    private func applyFailure(_ error: Error, to serverID: UUID, remoteOS: String?) {
        let waitingForTrust: Bool = {
            switch error as? ConnectionError {
            case .hostKeyUntrusted, .hostKeyChanged:
                return true
            default:
                return false
            }
        }()
        var state = runtimeState(for: serverID).renderState
        state.status = waitingForTrust ? .unknown : .failed
        state.error = waitingForTrust
            ? (error as? ConnectionError == .hostKeyUntrusted
                ? "请先确认主机指纹。"
                : error.localizedDescription)
            : error.localizedDescription
        state.isRefreshing = false
        let config = configs[serverID] ?? ServerConnectionConfig(
            id: serverID,
            credentialID: serverID,
            name: "",
            host: "",
            port: 22,
            username: "",
            authentication: .privateKey,
            privateKeyPath: ""
        )
        state.diagnostics = SSHDiagnostics.report(
            config: config,
            error: error,
            remoteOS: remoteOS
        )
        publish(state, for: serverID)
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
