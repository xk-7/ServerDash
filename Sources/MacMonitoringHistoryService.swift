#if os(macOS)
import Foundation
import SwiftData

struct MonitoringHistoryQueryMetrics: Sendable {
    var maximumMainActorUnitMilliseconds = 0.0
    var totalMainActorMilliseconds = 0.0
    var pageCount = 0
    var largestPageRows = 0
}

/// This worker owns only immutable values; no SwiftData model or context crosses actors.
enum MacMonitoringHistoryQueryWorker {
    static func decode(_ payloads: [MonitoringHistoryQueryPayload], metric: MonitoringMetric,
                       resolution: MonitoringResolution) throws -> [MonitoringHistoryPoint] {
        let decoder = JSONDecoder()
        var points: [MonitoringHistoryPoint] = []
        points.reserveCapacity(payloads.count)
        for (index, payload) in payloads.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            let statistics: MonitoringAggregateStatistics
            if resolution == .raw {
                guard let values = try? decoder.decode([String: Double].self, from: payload.data),
                      let value = values[metric.rawValue] else { continue }
                statistics = MonitoringAggregateStatistics(minimum: value, maximum: value,
                                                           average: value, last: value, sampleCount: 1)
            } else {
                guard let values = try? decoder.decode([String: MonitoringAggregateStatistics].self, from: payload.data),
                      let value = values[metric.rawValue] else { continue }
                statistics = value
            }
            points.append(MonitoringHistoryPoint(id: payload.id.uuidString, date: payload.date,
                minimum: statistics.minimum, maximum: statistics.maximum, average: statistics.average,
                last: statistics.last, sampleCount: statistics.sampleCount))
        }
        try Task.checkCancellation()
        points.sort { $0.date == $1.date ? $0.id < $1.id : $0.date < $1.date }
        try Task.checkCancellation()
        return points
    }

    static func series(points: [MonitoringHistoryPoint], gaps: [MonitoringGapInterval],
                       metric: MonitoringMetric, resolution: MonitoringResolution,
                       from start: Date, to end: Date, pixelWidth: Int) throws -> MonitoringHistorySeries {
        try Task.checkCancellation()
        let orderedGaps = gaps.sorted { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
        var segments: [[MonitoringHistoryPoint]] = []
        var gapIndex = 0
        var maximumGapEnd = Date.distantPast
        var segment: [MonitoringHistoryPoint] = []
        for (index, point) in points.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            while gapIndex < orderedGaps.count, orderedGaps[gapIndex].start < point.date {
                if gapIndex.isMultiple(of: 256) { try Task.checkCancellation() }
                maximumGapEnd = max(maximumGapEnd, orderedGaps[gapIndex].end)
                gapIndex += 1
            }
            if let previous = segment.last, maximumGapEnd > previous.date {
                segments.append(try downsample(segment, from: start, to: end, pixelWidth: pixelWidth))
                segment.removeAll(keepingCapacity: true)
            }
            segment.append(point)
        }
        if !segment.isEmpty {
            segments.append(try downsample(segment, from: start, to: end, pixelWidth: pixelWidth))
        }
        try Task.checkCancellation()
        return MonitoringHistorySeries(metric: metric, resolution: resolution,
                                       points: segments.flatMap { $0 }, segments: segments, gaps: orderedGaps)
    }

    private static func downsample(_ points: [MonitoringHistoryPoint], from start: Date,
                                   to end: Date, pixelWidth: Int) throws -> [MonitoringHistoryPoint] {
        let rangeDuration = max(1, end.timeIntervalSince(start))
        let segmentDuration = max(1, (points.last?.date ?? end).timeIntervalSince(points.first?.date ?? start))
        let count = max(1, Int(Double(max(1, pixelWidth)) * segmentDuration / rangeDuration))
        guard points.count > count else { return points }
        let duration = rangeDuration / Double(count)
        var result: [MonitoringHistoryPoint] = []
        var bucket = -1
        var minimum = 0.0, maximum = 0.0, weightedTotal = 0.0
        var samples = 0
        var last: MonitoringHistoryPoint?
        func finishBucket() {
            guard let last else { return }
            result.append(MonitoringHistoryPoint(id: "pixel-\(bucket)-\(last.date.timeIntervalSince1970)",
                date: last.date, minimum: minimum, maximum: maximum,
                average: samples == 0 ? last.average : weightedTotal / Double(samples),
                last: last.last, sampleCount: samples))
        }
        for (index, point) in points.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            let next = max(0, min(count - 1, Int(point.date.timeIntervalSince(start) / duration)))
            if next != bucket {
                finishBucket()
                bucket = next; minimum = point.minimum; maximum = point.maximum
                weightedTotal = 0; samples = 0
            }
            minimum = min(minimum, point.minimum); maximum = max(maximum, point.maximum)
            weightedTotal += point.average * Double(point.sampleCount)
            samples += point.sampleCount
            last = point
        }
        finishBucket()
        return result
    }
}

/// One owner for history I/O. Its context never contains ServerRecord edits from a form.
/// SwiftData and all mutable state remain on MainActor; work yields between committed batches.
@MainActor
final class MacMonitoringHistoryService {
    let repository: MonitoringHistoryRepository
    var onError: (@MainActor (Error) -> Void)?
    private let clock: any MonitoringClock
    private var maintenance: Task<MonitoringMaintenanceReport, Error>?
    private var summaryPreparation: Task<Void, Error>?
    private var lastCompletedAt: Date?
    private var automaticRetryAfter: Date?
    private static let automaticFailureBackoff: TimeInterval = 60
    private var stopped = false
    private(set) var maintenanceRunCount = 0
    private var queries: [UUID: Task<MonitoringHistorySeries, Error>] = [:]
    private var maintenanceWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var readerWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private(set) var activeQueryReadCount = 0
    var activeQueryCount: Int { queries.count }
    private(set) var lastQueryMetrics = MonitoringHistoryQueryMetrics()
    // Deterministic query/maintenance and cancellation probes; nil in production.
    var afterQueryPage: (@MainActor () async throws -> Void)?

    convenience init(container: ModelContainer, clock: any MonitoringClock = SystemMonitoringClock()) {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        self.init(repository: MonitoringHistoryRepository(context: context, clock: clock), clock: clock)
    }

    init(repository: MonitoringHistoryRepository, clock: any MonitoringClock = SystemMonitoringClock()) {
        self.repository = repository
        self.clock = clock
        repository.maintenanceRequested = { [weak self] in self?.requestMaintenance() }
    }

    func requestMaintenance() {
        guard !stopped, maintenance == nil,
              automaticRetryAfter.map({ clock.now() >= $0 }) ?? true,
              lastCompletedAt.map({ clock.now().timeIntervalSince($0) >= 15 * 60 }) ?? true else { return }
        let task = startMaintenance(policy: .default, now: clock.now())
        Task { @MainActor [weak self] in
            do { _ = try await task.value }
            catch is CancellationError { }
            catch { self?.onError?(error) }
        }
    }

    /// Concurrent manual and automatic requests share the already running transaction sequence.
    /// Cancellation of a view's waiter does not cancel the app-owned maintenance task.
    func performMaintenance(
        policy: MonitoringRetentionPolicy = .default,
        now: Date? = nil
    ) async throws -> MonitoringMaintenanceReport {
        guard !stopped else { throw CancellationError() }
        return try await (maintenance ?? startMaintenance(policy: policy, now: now ?? clock.now())).value
    }

    func storageSummary(policy: MonitoringRetentionPolicy = .default) async throws -> MonitoringStorageSummary {
        guard !stopped else { throw CancellationError() }
        let task: Task<Void, Error>
        if let summaryPreparation { task = summaryPreparation }
        else {
            task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.summaryPreparation = nil }
                try await self.repository.prepareStorageSummary()
            }
            summaryPreparation = task
        }
        try await task.value
        return try repository.storageSummary(policy: policy)
    }

    func query(serverID: UUID, metric: MonitoringMetric, from start: Date, to end: Date,
               pixelWidth: Int) async throws -> MonitoringHistorySeries {
        guard !stopped else { throw CancellationError() }
        try Task.checkCancellation()
        let id = UUID()
        let task = Task { @MainActor [self] in
            defer { queries.removeValue(forKey: id) }
            return try await performQuery(serverID: serverID, metric: metric, from: min(start, end),
                                          to: max(start, end), pixelWidth: pixelWidth)
        }
        queries[id] = task
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await task.value
        } onCancel: { task.cancel() }
    }

    private func performQuery(serverID: UUID, metric: MonitoringMetric, from start: Date, to end: Date,
                              pixelWidth: Int) async throws -> MonitoringHistorySeries {
        var metrics = MonitoringHistoryQueryMetrics()
        defer { lastQueryMetrics = metrics }
        try await acquireQueryRead()
        let snapshot: ([MonitoringHistoryPoint], [MonitoringGapInterval], MonitoringResolution)
        do {
            defer { releaseQueryRead() }
            var resolution = MonitoringHistoryRepository.preferredResolution(
                duration: end.timeIntervalSince(start), pixelWidth: pixelWidth)
            var points = try await readPoints(serverID: serverID, metric: metric, from: start, to: end,
                                               resolution: resolution, metrics: &metrics)
            if points.isEmpty, resolution != .raw {
                resolution = .raw
                points = try await readPoints(serverID: serverID, metric: metric, from: start, to: end,
                                              resolution: resolution, metrics: &metrics)
            }
            let gaps = try await readGaps(serverID: serverID, from: start, to: end, metrics: &metrics)
            snapshot = (points, gaps, resolution)
        }
        let worker = Task.detached(priority: .userInitiated) {
            try MacMonitoringHistoryQueryWorker.series(points: snapshot.0, gaps: snapshot.1,
                metric: metric, resolution: snapshot.2, from: start, to: end, pixelWidth: pixelWidth)
        }
        let result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        try checkQueryCancellation()
        return result
    }

    private func readPoints(serverID: UUID, metric: MonitoringMetric, from start: Date, to end: Date,
                            resolution: MonitoringResolution,
                            metrics: inout MonitoringHistoryQueryMetrics) async throws -> [MonitoringHistoryPoint] {
        try checkQueryCancellation()
        let upper = try measureQueryUnit(metrics: &metrics) {
            try repository.queryPointUpperBound(serverID: serverID, from: start, to: end, resolution: resolution)
        }
        var payloads: [MonitoringHistoryQueryPayload] = []
        await Task.yield()
        if let upper {
            var after: UUID?
            while true {
                try checkQueryCancellation()
                let page = try measureQueryUnit(metrics: &metrics) {
                    let page = try repository.queryPointPage(serverID: serverID, from: start, to: end,
                                                              resolution: resolution, after: after, through: upper, limit: 256)
                    payloads.append(contentsOf: page.values)
                    return page
                }
                metrics.pageCount += 1
                metrics.largestPageRows = max(metrics.largestPageRows, page.values.count)
                after = page.lastID
                try await afterQueryPage?()
                try checkQueryCancellation()
                if page.values.count < 256 || after == upper { break }
                await Task.yield()
            }
        }
        let input = payloads
        let worker = Task.detached(priority: .userInitiated) {
            try MacMonitoringHistoryQueryWorker.decode(input, metric: metric, resolution: resolution)
        }
        let points = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        try checkQueryCancellation()
        return points
    }

    private func readGaps(serverID: UUID, from start: Date, to end: Date,
                          metrics: inout MonitoringHistoryQueryMetrics) async throws -> [MonitoringGapInterval] {
        try checkQueryCancellation()
        let upper = try measureQueryUnit(metrics: &metrics) {
            try repository.queryGapUpperBound(serverID: serverID, from: start, to: end)
        }
        await Task.yield()
        try checkQueryCancellation()
        guard let upper else { return [] }
        var result: [MonitoringGapInterval] = []
        var after: UUID?
        while true {
            try checkQueryCancellation()
            let page = try measureQueryUnit(metrics: &metrics) {
                let page = try repository.queryGapPage(serverID: serverID, from: start, to: end,
                                                        after: after, through: upper, limit: 256)
                result.append(contentsOf: page.values)
                return page
            }
            metrics.pageCount += 1
            metrics.largestPageRows = max(metrics.largestPageRows, page.values.count)
            after = page.lastID
            try await afterQueryPage?()
            try checkQueryCancellation()
            if page.values.count < 256 || after == upper { break }
            await Task.yield()
        }
        return result
    }

    private func measureQueryUnit<Value>(metrics: inout MonitoringHistoryQueryMetrics,
                                         _ body: () throws -> Value) rethrows -> Value {
        let start = ContinuousClock.now
        defer {
            let elapsed = start.duration(to: .now).components
            let milliseconds = Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
            metrics.maximumMainActorUnitMilliseconds = max(metrics.maximumMainActorUnitMilliseconds, milliseconds)
            metrics.totalMainActorMilliseconds += milliseconds
        }
        return try body()
    }

    private func checkQueryCancellation() throws {
        try Task.checkCancellation()
        if stopped { throw CancellationError() }
    }

    private func acquireQueryRead() async throws {
        try checkQueryCancellation()
        // Reserving maintenance closes admission to new readers, so a stream of refreshes cannot starve it.
        while maintenance != nil {
            try await waitForGate(maintenance: true)
            try checkQueryCancellation()
        }
        activeQueryReadCount += 1
    }

    private func releaseQueryRead() {
        activeQueryReadCount -= 1
        if activeQueryReadCount == 0 {
            let waiters = Array(readerWaiters.values)
            readerWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }

    private func waitForGate(maintenance waitingForMaintenance: Bool) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try checkQueryCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if waitingForMaintenance { maintenanceWaiters[id] = continuation }
                else { readerWaiters[id] = continuation }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.maintenanceWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
                self?.readerWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
    }

    private func finishMaintenance() {
        maintenance = nil
        let waiters = Array(maintenanceWaiters.values)
        maintenanceWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func startMaintenance(policy: MonitoringRetentionPolicy, now: Date) -> Task<MonitoringMaintenanceReport, Error> {
        let task = Task { @MainActor [weak self] () throws -> MonitoringMaintenanceReport in
            guard let self, !self.stopped else { throw CancellationError() }
            defer { self.finishMaintenance() }
            await Task.yield()
            try Task.checkCancellation()
            while self.activeQueryReadCount > 0 {
                try await self.waitForGate(maintenance: false)
                try Task.checkCancellation()
            }
            self.maintenanceRunCount += 1
            let interval = PerformanceTrace.begin(.historyMaintenance)
            defer { PerformanceTrace.end(interval) }
            do {
                _ = try await self.storageSummary(policy: policy)
                try Task.checkCancellation()
                let report = try await self.repository.performBatchedMaintenance(policy: policy, now: now)
                self.lastCompletedAt = now
                self.automaticRetryAfter = nil
                return report
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A malformed bucket or unavailable store must not start another full attempt
                // on every successful monitor frame. Explicit cleanup still bypasses this delay.
                self.automaticRetryAfter = self.clock.now().addingTimeInterval(Self.automaticFailureBackoff)
                throw error
            }
        }
        maintenance = task
        return task
    }

    func cancelImmediately() {
        stopped = true
        repository.maintenanceRequested = nil
        maintenance?.cancel()
        summaryPreparation?.cancel()
        for task in queries.values { task.cancel() }
        let waiters = Array(maintenanceWaiters.values) + Array(readerWaiters.values)
        maintenanceWaiters.removeAll(); readerWaiters.removeAll()
        for waiter in waiters { waiter.resume(throwing: CancellationError()) }
    }

    func stopAndDrain(until deadline: ContinuousClock.Instant) async -> Bool {
        cancelImmediately()
        let task = maintenance
        let summaryTask = summaryPreparation
        let queryTasks = Array(queries.values)
        // Each database commit is synchronous on MainActor. Cancellation is observed before the
        // next batch; nothing can mutate its context after this task has completed.
        _ = await task?.result
        _ = await summaryTask?.result
        for queryTask in queryTasks { _ = await queryTask.result }
        return ContinuousClock.now < deadline
    }
}
#endif
