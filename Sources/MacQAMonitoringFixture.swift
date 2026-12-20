#if SERVERDASH_MAC_QA
import AppKit
import Foundation
import SwiftData
import SwiftUI

extension MacUIFixture {
    @MainActor static func monitoringSnapshot(
        serverID: UUID, origin: MonitoringRequestOrigin
    ) async throws -> ServerSnapshot {
        if let fixture = MacQAMonitoringFixture.active {
            return try await fixture.collect(serverID: serverID, origin: origin)
        }
        // A QA launch without a script must never fall through to SSH.
        throw URLError(.notConnectedToInternet)
    }
}

/// QA scripts the offline collector, clock and initial fleet. The dashboard,
/// retry submission, result ownership and navigation run normally.
@MainActor
final class MacQAMonitoringFixture: ObservableObject {
    private enum Scenario: String { case mixed, held, time, five, privacy, scale }

    static let active: MacQAMonitoringFixture? = {
        guard MacUIFixture.isEnabled,
              MacUIFixture.argument("--fixture-page") == "dashboard",
              let raw = MacUIFixture.argument("--fixture-attention"),
              let scenario = Scenario(rawValue: raw) else { return nil }
        return MacQAMonitoringFixture(scenario)
    }()

    private let scenario: Scenario
    let clock: any MonitoringClock
    private weak var app: AppState?
    private weak var queuedHost: ServerRecord?
    private weak var editableHost: ServerRecord?
    private var numbers: [UUID: Int] = [:]
    private var holdReplies: Bool
    private var replies: [UUID: AsyncStream<ServerSnapshot>.Continuation] = [:]
    @Published private var manual = Array(repeating: 0, count: 8)
    @Published private var automatic = Array(repeating: 0, count: 8)
    @Published private var elapsed = 0
    @Published private var evaluation = ""
    @Published private var displayedCount: Int?

    private init(_ scenario: Scenario) {
        self.scenario = scenario
        holdReplies = scenario == .held || scenario == .five
        if scenario == .time {
            clock = MacQAMonitoringClock()
        } else {
            clock = SystemMonitoringClock()
        }
        if scenario == .scale {
            manual = Array(repeating: 0, count: 1_000)
            automatic = Array(repeating: 0, count: 1_000)
        }
    }

    func populate(_ context: ModelContext, app: AppState) throws {
        self.app = app
        if scenario == .scale {
            try populateScale(context, app: app)
            return
        }
        // The duplicate tag and a nested group exercise the dashboard's ID
        // projection. In the regular script 7 is paused and 8 has no sample.
        let hosts = [
            (scenario == .privacy ? "01 alpha-primary 198.51.100.41" : "01 alpha-primary", "核心数据库", "生产,生产"),
            ("02 alpha-replica", "生产环境", "生产"),
            ("03 alpha-login", "生产环境", "开发"),
            ("04 alpha-keys", "开发测试", "生产"),
            ("05 beta-worker", "核心数据库", "生产"),
            ("06 alpha-ready", "生产环境", "生产"),
            ("07 alpha-paused", "生产环境", "生产"),
            ("08 alpha-waiting", "开发测试", "开发"),
        ]
        let included = scenario == .time ? [1, 8] : Array(1...hosts.count)
        let servers = included.map { number in
            let (name, group, tags) = hosts[number - 1]
            let id = UUID(uuidString: "00000000-0000-4000-8000-00000000000\(number)")!
            let server = ServerRecord(
                id: id, name: name, host: "192.0.2.\(10 + number)", username: "fixture",
                groupName: group, tagsText: tags, enableDashboardMonitor: number != 7 || scenario == .five
            )
            numbers[id] = number
            context.insert(server)
            return server
        }
        try context.save()
        app.route = .section(.dashboard)
        app.bootstrap(servers: servers, context: context)
        let initialGeneration = app.monitoringGeneration(for: servers[0])
        app.applyValidatedSnapshot(sample(at: clock.now()), to: servers[0], generation: initialGeneration)
        if scenario == .time {
            observeEvaluations(app.attentionClock)
            app.updateRefreshInterval(20)
        } else if scenario == .five {
            queuedHost = servers[4]
            Task { @MainActor in
                await app.refreshAll(servers)
                // One busy failure and three healthy hosts occupy four real
                // slots, leaving just one for this window's three retries.
                await app.refreshAll([servers[2]] + servers.suffix(3))
            }
        } else {
            if scenario == .privacy { editableHost = servers[1] }
            Task { @MainActor in
                await app.refreshAll(Array(servers.prefix(6)))
            }
        }
    }

    private func populateScale(_ context: ModelContext, app: AppState) throws {
        let servers = (1...1_000).map { number in
            let id = UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", number))!
            let server = ServerRecord(
                id: id, name: String(format: "QA %04d", number),
                host: "qa-\(number).example.test", username: "fixture"
            )
            numbers[id] = number
            context.insert(server)
            return server
        }
        try context.save()
        app.route = .section(.dashboard)
        app.bootstrap(servers: servers, context: context)
        // Seed existing protection, never the batch or its results. One
        // timeout runs through the real scheduler. The other 600 are waiting.
        for server in servers[1..<400] {
            let runtime = app.runtime(for: server)
            let previous = runtime.renderState
            var protected = previous
            protected.status = .failed
            protected.monitoringFailure = .hostKeyChanged
            protected.error = MonitoringFailure.hostKeyChanged.summary
            runtime.publish(protected)
            app.fleetSummaryState.replace(old: previous, with: protected)
        }
        Task { @MainActor in
            await app.reconcileMonitoringMembership()
            await app.refreshAll([servers[0]])
        }
    }

    private func sample(at date: Date) -> ServerSnapshot {
        var snapshot = ServerSnapshot.empty
        snapshot.capturedAt = date
        snapshot.distribution = "Ubuntu 24.04 LTS"
        snapshot.cpuUsage = 12.5
        snapshot.coreCount = 8
        snapshot.memoryUsedBytes = 2 * 1_073_741_824
        snapshot.memoryTotalBytes = 8 * 1_073_741_824
        return snapshot
    }

    fileprivate func collect(serverID: UUID, origin: MonitoringRequestOrigin) async throws -> ServerSnapshot {
        guard let number = numbers[serverID] else { throw URLError(.notConnectedToInternet) }
        let index = number - 1
        if origin == .automatic {
            automatic[index] += 1
        } else {
            manual[index] += 1
        }
        if scenario == .time {
            // No new samples arrive on the scheduled path. Cancellation is
            // deliberately distinct from a server failure or an empty result.
            if origin == .automatic { throw ConnectionError.cancelled }
            return sample(at: clock.now())
        }
        let first = manual[index] + automatic[index] == 1
        if scenario == .five {
            if first && number == 3 { throw ConnectionError.timeout }
            if !first && number == 1 {
                // The first retry is inside the collector. The fifth host is
                // still reserved, so only the independent check can recover it.
                if let app, let queuedHost {
                    let generation = app.monitoringGeneration(for: queuedHost)
                    app.applyValidatedSnapshot(sample(at: clock.now()), to: queuedHost, generation: generation)
                }
                return sample(at: clock.now())
            }
            if !first && number == 2 { throw ConnectionError.timeout }
        }
        switch number {
        case 1 where first: throw ConnectionError.timeout
        case 2 where first: throw ConnectionError.networkUnreachable
        case 3 where scenario != .five: throw ConnectionError.authenticationFailed
        case 4:
            throw ConnectionError.hostKeyChanged(
                oldFingerprint: "qa-private-old", newFingerprint: "qa-private-new"
            )
        case 5 where first: throw ConnectionError.commandFailed("qa-private-output")
        default: break
        }
        if holdReplies && !first {
            let (stream, continuation) = AsyncStream<ServerSnapshot>.makeStream()
            let request = UUID()
            replies[request] = continuation
            let timeout = Task {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                continuation.finish()
            }
            defer {
                timeout.cancel()
                replies[request] = nil
            }
            for await response in stream {
                try Task.checkCancellation()
                return response
            }
            try Task.checkCancellation()
            throw ConnectionError.timeout
        }
        return sample(at: clock.now())
    }

    fileprivate var trace: String {
        if scenario == .scale {
            return "手动：\(manual.reduce(0, +))；自动：\(automatic.reduce(0, +))"
        }
        let manualCounts = manual.map(String.init).joined(separator: ",")
        let automaticCounts = automatic.map(String.init).joined(separator: ",")
        let transport = "手动：\(manualCounts)；自动：\(automaticCounts)；时钟：\(elapsed)"
        guard controlledTime, let displayedCount else { return transport }
        return "\(transport)；\(evaluation)；网格：\(displayedCount)"
    }

    // Observe the real clock and the last rendered dashboard independently.
    // In particular, a clock advance cannot force a missing alarm to fire.
    private weak var observedClock: MonitoringAttentionClock?

    private func observeEvaluations(_ attention: MonitoringAttentionClock) {
        observedClock = attention
        attention.didEvaluateForQA = { [weak self] in self?.recordEvaluation() }
        recordEvaluation()
    }

    private func recordEvaluation() {
        guard let attention = observedClock, let mode = attention.evaluatedModeForQA else { return }
        let current = "判定：\(elapsed)/\(mode)/\(attention.attentionIDs.count)"
        if evaluation != current { evaluation = current }
    }

    func recordDisplayedAttention(_ count: Int) {
        guard controlledTime, displayedCount != count else { return }
        displayedCount = count
    }

    fileprivate var controlledTime: Bool { scenario == .time }
    fileprivate var controlledReplies: Bool { scenario == .held || scenario == .five }
    fileprivate var controlledPrivacy: Bool { scenario == .privacy }

    fileprivate func hideAddresses() {
        guard controlledPrivacy else { return }
        UserDefaults.standard.set(true, forKey: "hideIPInformation")
    }

    fileprivate func replaceEndpoint() {
        guard controlledPrivacy, let editableHost, let app else { return }
        editableHost.host = "203.0.113.72"
        app.cacheConfig(editableHost.connectionConfig)
    }

    fileprivate func advance(by seconds: Int) {
        guard let clock = clock as? MacQAMonitoringClock else { return }
        // Wake the same scheduled tasks as the system clock. Do not ask the
        // dashboard to recompute, otherwise a broken alarm would go unnoticed.
        clock.advance(by: TimeInterval(seconds))
        elapsed += seconds
        recordEvaluation()
    }

    fileprivate func setNetwork(_ available: Bool) { app?.setMonitoringNetworkAvailable(available) }
    fileprivate func setSleeping(_ sleeping: Bool) { app?.setMonitoringSleeping(sleeping) }
    fileprivate func setAutomatic(_ enabled: Bool) {
        app?.updateRefreshInterval(enabled ? (controlledTime ? 20 : 1) : 0)
    }

    fileprivate func finishReplies(empty: Bool = false) {
        holdReplies = false
        let response = empty ? ServerSnapshot.empty : sample(at: clock.now())
        for reply in replies.values {
            reply.yield(response)
            reply.finish()
        }
    }
}

/// Steps the scheduling timeline for exact 59 s / 60 s UI checks. Recorded
/// samples keep calendar time so advancing cannot fabricate future timestamps.
/// Cancelling a scheduler task ends its AsyncStream wait without a clock tick.
private final class MacQAMonitoringClock: MonitoringClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date()
    private var sleeps: [UUID: (deadline: Date, wake: AsyncStream<Void>.Continuation)] = [:]

    func now() -> Date { Date() }
    func scheduleNow() -> Date { lock.withLock { current } }

    func sleep(for duration: TimeInterval) async throws {
        try Task.checkCancellation()
        guard duration > 0 else { return }
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        lock.withLock { sleeps[id] = (current.addingTimeInterval(duration), continuation) }
        defer { lock.withLock { sleeps[id] = nil } }
        for await _ in stream {}
        try Task.checkCancellation()
    }

    func advance(by duration: TimeInterval) {
        let ready = lock.withLock {
            current.addTimeInterval(duration)
            return sleeps.values.filter { $0.deadline <= current }.map(\.wake)
        }
        for wake in ready { wake.finish() }
    }
}

struct MacQAMonitoringMenu: View {
    let fixture: MacQAMonitoringFixture

    var body: some View {
        Menu("监控采集") {
            if fixture.controlledTime {
                Button("推进 1 秒") { fixture.advance(by: 1) }
                Button("推进 59 秒") { fixture.advance(by: 59) }
                Button("推进 60 秒") { fixture.advance(by: 60) }
            }
            Button("本机离线") { fixture.setNetwork(false) }
            Button("恢复联网") { fixture.setNetwork(true) }
            Button("模拟睡眠") { fixture.setSleeping(true) }
            Button("模拟唤醒") { fixture.setSleeping(false) }
            Button("手动刷新模式") { fixture.setAutomatic(false) }
            Button("自动刷新模式") { fixture.setAutomatic(true) }
            if fixture.controlledReplies {
                Button("完成采集") { fixture.finishReplies() }
                Button("返回空结果") { fixture.finishReplies(empty: true) }
            }
            if fixture.controlledPrivacy {
                Button("隐藏地址") { fixture.hideAddresses() }
                Button("更换第二台目标") { fixture.replaceEndpoint() }
            }
        }
    }
}

/// Counts actual calls to the offline transport, including calls for hidden
/// hosts. This opt-in trace intentionally contains no expected UI states.
struct MacQAMonitoringTrace: View {
    @ObservedObject var fixture: MacQAMonitoringFixture

    var body: some View {
        Text(fixture.trace)
            .font(.caption.monospacedDigit())
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
            .background(.bar)
            .accessibilityIdentifier("macqa.monitoring.trace")
            // A modal sheet can disable the QA menu. Let AppKit announce
            // presentation before releasing the held check, without a timer
            // or any dependency on the contents of the production sheet.
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
                guard fixture.controlledReplies, MacUIFixture.hasArgument("--fixture-finish-on-sheet"),
                      let window = note.object as? NSWindow, window.isSheet else { return }
                fixture.finishReplies()
            }
    }
}
#endif
