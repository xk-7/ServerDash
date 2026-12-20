import Foundation
import SwiftUI

struct MobileFleetSummary {
    private(set) var online = 0
    private(set) var issues = 0
    private(set) var pending = 0
    private(set) var paused = 0

    init(servers: [ServerRecord], statuses: [UUID: ServerConnectionStatus]) {
        for server in servers {
            guard server.enableDashboardMonitor else { paused += 1; continue }
            switch statuses[server.id] ?? .unknown {
            case .online: online += 1
            case .failed, .offline: issues += 1
            case .unknown, .connecting: pending += 1
            }
        }
    }
}

@MainActor
final class MobileRuntime: ObservableObject {
    @Published var destination: MobileDestination = .dashboard
    @Published private(set) var snapshots: [UUID: ServerSnapshot] = [:]
    @Published private(set) var statuses: [UUID: ServerConnectionStatus] = [:]
    @Published private(set) var errors: [UUID: MobileMonitoringFailure] = [:]
    // A later timeout is a new error but does not lift an earlier manual hold.
    @Published private(set) var manualFailures: [UUID: MobileMonitoringFailure] = [:]
    @Published private(set) var terminalControllers: [UUID: MobileTerminalController] = [:]
    let terminalWorkspace = TerminalWorkspace()
    @Published private(set) var isBackgrounded = false
    @Published private(set) var foregroundedAt: Date?
    @Published private(set) var refreshingServerIDs: Set<UUID> = []

    let engine: any RemoteConnectionEngine
    let trustBroker: MobileHostTrustBroker

    private enum MonitorOrigin {
        case automatic, batch, single
    }

    private struct MonitorRequest {
        let id = UUID()
        let source: MobileMonitorSource
        let configuration: MobileMonitorConfiguration
        let origin: MonitorOrigin
    }

    // A cancelled transport still owns its slot until close(), even if a
    // replacement request for the same server has already joined the queue.
    private var monitorTasks: [UUID: Task<Void, Never>] = [:]
    private var monitorQueue: [UUID] = []
    private var requests: [UUID: MonitorRequest] = [:]
    private var configurations: [UUID: MobileMonitorConfiguration] = [:]
    private var completionWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    private var failureCounts: [UUID: Int] = [:]
    private var retryAfter: [UUID: Date] = [:]
    private let maxConcurrentMonitors: Int
    private let now: @MainActor @Sendable () -> Date

    init(
        engine: any RemoteConnectionEngine,
        trustBroker: MobileHostTrustBroker,
        maxConcurrentMonitors: Int = 3,
        now: @escaping @MainActor @Sendable () -> Date = { .now }
    ) {
        self.engine = engine
        self.trustBroker = trustBroker
        self.maxConcurrentMonitors = min(3, max(1, maxConcurrentMonitors))
        self.now = now
    }

    convenience init() {
        self.init(
            engine: CitadelRemoteConnectionEngine(),
            trustBroker: MobileHostTrustBroker()
        )
    }

    func canRetryMonitor(_ server: ServerRecord) -> Bool {
        let id = server.id
        return !isBackgrounded && server.enableDashboardMonitor
            && requests[id] == nil && manualFailures[id] == nil
            && (statuses[id] == .failed || statuses[id] == .offline)
    }

    @discardableResult
    func refresh(
        server: ServerRecord,
        identities: [IdentityRecord],
        keys: [SSHKeyRecord],
        routes: [ConnectionRouteRecord],
        automatic: Bool = false
    ) -> UUID? {
        guard !isBackgrounded else { return nil }
        let source = MobileMonitorSource(server: server, identities: identities, keys: keys, routes: routes)
        return enqueue(source, origin: automatic ? .automatic : .single)
    }

    func refreshAll(
        servers: [ServerRecord], identities: [IdentityRecord], keys: [SSHKeyRecord],
        routes: [ConnectionRouteRecord], failedOnly: Bool = false, automatic: Bool = false
    ) async {
        guard !Task.isCancelled, !isBackgrounded else { return }
        let sources = MobileMonitorSource.fleet(servers: servers, identities: identities, keys: keys, routes: routes)
        var submitted: [(UUID, UUID)] = []
        var seen: Set<UUID> = []
        for source in sources where seen.insert(source.server.id).inserted {
            if let id = enqueue(source, origin: automatic ? .automatic : .batch, failedOnly: failedOnly) {
                submitted.append((source.server.id, id))
            }
        }
        for (serverID, id) in submitted {
            guard requests[serverID]?.id == id else { continue }
            await withCheckedContinuation { completionWaiters[id, default: []].append($0) }
        }
    }

    private func enqueue(_ source: MobileMonitorSource, origin: MonitorOrigin, failedOnly: Bool = false) -> UUID? {
        let configuration = source.configuration
        let serverID = configuration.config.id
        reconcileConfiguration(configuration)
        if origin != .single {
            guard source.server.enableDashboardMonitor, manualFailures[serverID] == nil else { return nil }
            if failedOnly, !canRetryMonitor(source.server) { return nil }
            if origin == .automatic, let retry = retryAfter[serverID], retry > now() { return nil }
        }
        // An explicit tap can observe an existing request, never promote it to interactive.
        if let existing = requests[serverID] { return origin == .single ? existing.id : nil }
        let request = MonitorRequest(source: source, configuration: configuration, origin: origin)
        configurations[serverID] = configuration
        requests[serverID] = request
        refreshingServerIDs.insert(serverID)
        monitorQueue.append(serverID)
        startNextMonitors()
        return request.id
    }

    private func isCurrent(serverID: UUID, requestID: UUID) -> Bool {
        // Check ownership before touching SwiftData objects that may have been deleted.
        guard !isBackgrounded, let request = requests[serverID], request.id == requestID else { return false }
        guard request.origin == .single || request.source.server.enableDashboardMonitor else { return false }
        return request.source.configuration == request.configuration
    }

    private func startNextMonitors() {
        while !isBackgrounded, monitorTasks.count < maxConcurrentMonitors,
              let index = monitorQueue.firstIndex(where: { monitorTasks[$0] == nil }) {
            let serverID = monitorQueue.remove(at: index)
            guard let request = requests[serverID] else { continue }
            guard isCurrent(serverID: serverID, requestID: request.id) else {
                finishMonitor(serverID: serverID, requestID: request.id)
                continue
            }
            // Keep previous successes and failures visible while retrying.
            if (statuses[serverID] ?? .unknown) == .unknown { statuses[serverID] = .connecting }
            monitorTasks[serverID] = Task { [weak self] in
                await self?.collect(request)
            }
        }
    }

    private func collect(_ request: MonitorRequest) async {
        let config = request.configuration.config
        let serverID = config.id
        let requestID = request.id
        let interactive = request.origin == .single
        let isCurrent: @MainActor @Sendable () -> Bool = { [weak self] in
            self?.isCurrent(serverID: serverID, requestID: requestID) == true
        }
        defer {
            monitorTasks[serverID] = nil
            finishMonitor(serverID: serverID, requestID: requestID)
            startNextMonitors()
        }
        let broker = trustBroker
        do {
            var snapshot = try await Self.fetchSnapshot(
                config: config, engine: engine, now: now, isCurrent: isCurrent
            ) { presentation in
                guard presentation.host == config.host, presentation.port == config.port else {
                    throw RemoteConnectionFailure.hostKeyRejected
                }
                return try await broker.evaluate(
                    presentation, requestID: requestID, interactive: interactive, isCurrent: isCurrent
                )
            }
            guard !Task.isCancelled, isCurrent() else { return }
            if let previous = snapshots[serverID] {
                let elapsed = snapshot.capturedAt.timeIntervalSince(previous.capturedAt)
                if elapsed > 0, snapshot.activeNetworkInterface == previous.activeNetworkInterface {
                    snapshot.downloadBytesPerSecond = max(0, snapshot.networkReceivedBytes - previous.networkReceivedBytes) / elapsed
                    snapshot.uploadBytesPerSecond = max(0, snapshot.networkSentBytes - previous.networkSentBytes) / elapsed
                }
            }
            snapshots[serverID] = snapshot
            statuses[serverID] = .online
            errors[serverID] = nil
            if interactive { manualFailures[serverID] = nil }
            failureCounts[serverID] = nil
            retryAfter[serverID] = nil
            let server = request.source.server
            server.lastSuccessfulMonitorAt = snapshot.capturedAt
            server.lastConnectedAt = now()
            server.verificationStatus = .monitorReady
        } catch {
            guard !Task.isCancelled, isCurrent() else { return }
            let failure = MobileMonitoringFailure.classify(error)
            statuses[serverID] = .failed
            errors[serverID] = failure
            if failure.requiresManualAction { manualFailures[serverID] = failure }
            if manualFailures[serverID] == nil {
                let failures = min(6, (failureCounts[serverID] ?? 0) + 1)
                failureCounts[serverID] = failures
                retryAfter[serverID] = now().addingTimeInterval(min(300, 15 * pow(2, Double(failures - 1))))
            }
        }
    }

    // Parsing runs off the main actor. A slot remains occupied until its SSH session closes.
    nonisolated private static func fetchSnapshot(
        config: ServerConnectionConfig, engine: any RemoteConnectionEngine,
        now: @MainActor @Sendable () -> Date,
        isCurrent: @MainActor @Sendable () -> Bool,
        trustHandler: @escaping RemoteHostTrustHandler
    ) async throws -> ServerSnapshot {
        guard await isCurrent() else { throw CancellationError() }
        try Task.checkCancellation()
        let session = try await engine.connect(config, trustHandler: trustHandler)
        do {
            guard await isCurrent() else { throw CancellationError() }
            try Task.checkCancellation()
            let result = try await session.execute(SSHMonitoringService.remoteCommand, timeout: 60, maxOutputBytes: 512_000)
            var snapshot: ServerSnapshot
            do {
                snapshot = try parseSnapshot(result)
            } catch MonitoringError.invalidResponse {
                guard await isCurrent() else { throw CancellationError() }
                try Task.checkCancellation()
                let fallback = try await session.execute(SSHMonitoringService.fallbackRemoteCommand, timeout: 60, maxOutputBytes: 512_000)
                snapshot = try parseSnapshot(fallback)
            }
            snapshot.capturedAt = await now()
            await session.close()
            return snapshot
        } catch {
            await session.close()
            throw error
        }
    }

    nonisolated private static func parseSnapshot(_ result: RemoteCommandResult) throws -> ServerSnapshot {
        guard (result.exitCode ?? 0) == 0 else { throw MonitoringError.invalidResponse("") }
        let snapshot = try MonitoringResponseParser.parse(result.output)
        guard snapshot.memoryTotalBytes.isFinite, snapshot.memoryTotalBytes > 0 else {
            throw MonitoringError.invalidResponse("")
        }
        return snapshot
    }

    private func complete(_ id: UUID) {
        trustBroker.cancelMonitoring(requestID: id)
        for waiter in completionWaiters.removeValue(forKey: id) ?? [] { waiter.resume() }
    }

    private func finishMonitor(serverID: UUID, requestID: UUID) {
        guard let request = requests[serverID], request.id == requestID else { return }
        if request.source.configuration != request.configuration {
            invalidateMonitorConfiguration(serverIDs: [serverID])
            return
        }
        requests[serverID] = nil
        refreshingServerIDs.remove(serverID)
        if statuses[serverID] == .connecting { statuses[serverID] = .unknown }
        complete(requestID)
    }

    func cancelMonitor(serverID: UUID) {
        cancelMonitors(serverIDs: [serverID])
    }

    func pauseAutomaticMonitor(serverID: UUID) {
        guard requests[serverID]?.origin != .single else { return }
        cancelMonitor(serverID: serverID)
    }

    private func cancelMonitors(serverIDs: Set<UUID>) {
        // Removing one prompt can synchronously present the next. Revoke all
        // affected requests first, including other users of a shared identity.
        var cancelled: [UUID: UUID] = [:]
        for id in serverIDs { cancelled[id] = requests.removeValue(forKey: id)?.id }
        guard !cancelled.isEmpty else { return }
        monitorQueue.removeAll { serverIDs.contains($0) }
        refreshingServerIDs.subtract(serverIDs)
        for (id, requestID) in cancelled {
            monitorTasks[id]?.cancel()
            if statuses[id] == .connecting { statuses[id] = .unknown }
            complete(requestID)
        }
    }

    func invalidateMonitorConfiguration(serverIDs: Set<UUID>, requireManualRecovery: Bool = false) {
        cancelMonitors(serverIDs: serverIDs)
        for id in serverIDs {
            configurations[id] = nil
            snapshots[id] = nil
            statuses[id] = nil
            errors[id] = nil
            failureCounts[id] = nil
            retryAfter[id] = nil
            // A credential transaction can require confirmation before any
            // connection was attempted. Leave attempt status and errors empty.
            if requireManualRecovery || manualFailures[id] != nil { manualFailures[id] = .configurationChanged }
        }
    }

    func removeServer(serverID: UUID) {
        manualFailures[serverID] = nil
        invalidateMonitorConfiguration(serverIDs: [serverID])
        closeTerminal(serverID: serverID)
    }

    private func reconcileConfiguration(_ configuration: MobileMonitorConfiguration) {
        let id = configuration.config.id
        if let previous = configurations[id], previous != configuration {
            invalidateMonitorConfiguration(serverIDs: [id])
        }
    }

    func reconcileServers(
        _ servers: [ServerRecord], identities: [IdentityRecord] = [],
        keys: [SSHKeyRecord] = [], routes: [ConnectionRouteRecord] = []
    ) {
        let existing = Set(servers.map(\.id))
        let known = Set(configurations.keys).union(manualFailures.keys).union(terminalWorkspace.tabs.map(\.serverID))
        let removed = known.subtracting(existing)
        cancelMonitors(serverIDs: removed)
        for id in removed { removeServer(serverID: id) }
        let sources = MobileMonitorSource.fleet(servers: servers, identities: identities, keys: keys, routes: routes)
        var changed: Set<UUID> = []
        var paused: Set<UUID> = []
        for source in sources {
            let id = source.server.id
            if let previous = configurations[id], previous != source.configuration { changed.insert(id) }
            if !source.server.enableDashboardMonitor, requests[id]?.origin != .single { paused.insert(id) }
        }
        invalidateMonitorConfiguration(serverIDs: changed)
        cancelMonitors(serverIDs: paused)
    }

    @discardableResult
    func openSession(_ request: SessionOpenRequest, config: ServerConnectionConfig) -> MobileTerminalController? {
        guard request.serverID == config.id else { return nil }
        if case .split(let pane, _) = request.policy, !terminalWorkspace.canSplit(pane) { return nil }
        destination = .sessions
        let controller = openTerminal(config: config, forceNew: request.policy != .reuseRecent)
        if case .split(let pane, let axis) = request.policy,
           !terminalWorkspace.split(pane, inserting: controller.id, axis: axis) {
            closeTerminal(sessionID: controller.id)
            return nil
        }
        // The controller owns the task, independent of whether the pane is on screen.
        controller.beginIfNeeded()
        return controller
    }

    func openTerminal(config: ServerConnectionConfig, forceNew: Bool = false) -> MobileTerminalController {
        if !forceNew, let id = terminalWorkspace.mostRecentTerminal(for: config.id), let existing = terminalControllers[id] {
            terminalWorkspace.select(pane: existing.id)
            return existing
        }
        let controller = MobileTerminalController(
            config: config,
            engine: engine,
            trustBroker: trustBroker
        )
        terminalControllers[controller.id] = controller
        terminalWorkspace.add(sessionID: controller.id, serverID: config.id, title: config.name)
        return controller
    }

    @Published private(set) var fileControllers: [UUID: MobileSFTPController] = [:]

    func openSFTP(config: ServerConnectionConfig, initialPath: String = ".") {
        destination = .sessions
        let id = UUID()
        let controller = MobileSFTPController(config: config, engine: engine, broker: trustBroker, initialPath: initialPath)
        fileControllers[id] = controller
        terminalWorkspace.add(sessionID: id, serverID: config.id, title: config.name, kind: .sftp)
        controller.beginIfNeeded()
    }

    func closeWorkspaceTabs(_ tabs: [WorkspaceTab]) {
        for tab in tabs {
            for id in tab.layout.panes {
                if let controller = fileControllers.removeValue(forKey: id) { Task { await controller.stop() } }
                closeTerminal(sessionID: id)
            }
            terminalWorkspace.remove(tab: tab.id)
        }
    }

    func closeTerminal(serverID: UUID) {
        for (id, controller) in fileControllers where controller.config.id == serverID {
            fileControllers[id] = nil
            Task { await controller.stop() }
        }
        for controller in terminalControllers.values where controller.config.id == serverID { closeTerminal(sessionID: controller.id) }
        for tab in terminalWorkspace.tabs where tab.serverID == serverID && tab.kind != .terminal { terminalWorkspace.remove(tab: tab.id) }
    }

    func closeTerminal(sessionID: UUID) {
        guard let controller = terminalControllers.removeValue(forKey: sessionID) else { return }
        terminalWorkspace.remove(pane: sessionID)
        Task { await controller.dispose() }
    }

    func suspendForBackground() {
        guard !isBackgrounded else { return }
        isBackgrounded = true
        cancelMonitors(serverIDs: Set(requests.keys))
        trustBroker.rejectAll()
        for controller in fileControllers.values { Task { await controller.stop(background: true) } }
        for controller in terminalControllers.values {
            Task { await controller.interruptForBackground() }
        }
    }

    func resumeFromBackground() {
        guard isBackgrounded else { return }
        foregroundedAt = now()
        isBackgrounded = false
    }
}

@MainActor
final class MobileTerminalController: ObservableObject, Identifiable {
    let id = UUID()
    private(set) var config: ServerConnectionConfig
    private var disposed = false
    lazy var surface = MobileTerminalSurface(controller: self)
    lazy var tools = TerminalTools(serverID: config.id)
    private var hasStarted = false
    private var initialConnectionTask: Task<Void, Never>?
    private var generation = UUID()
    private var dimensions = RemoteShellDimensions.standard
    private var writeTask: Task<Void, Never>?

    @Published private(set) var status: TerminalConnectionStatus = .connecting
    @Published private(set) var lastError: String?

    private let engine: any RemoteConnectionEngine
    private let trustBroker: MobileHostTrustBroker
    private var session: (any RemoteSession)?
    private var shell: (any RemoteShellSession)?
    private var readerTask: Task<Void, Never>?

    init(
        config: ServerConnectionConfig,
        engine: any RemoteConnectionEngine,
        trustBroker: MobileHostTrustBroker
    ) {
        self.config = config
        self.engine = engine
        self.trustBroker = trustBroker
    }

    func beginIfNeeded() {
        guard !hasStarted, !disposed else { return }
        hasStarted = true
        initialConnectionTask = Task { [weak self] in await self?.connect() }
    }

    func reconnect(config: ServerConnectionConfig) {
        guard !disposed else { return }
        self.config = config
        initialConnectionTask?.cancel()
        initialConnectionTask = Task { [weak self] in await self?.connect() }
    }

    func startIfNeeded() async {
        guard !hasStarted, !disposed else { return }
        hasStarted = true
        // The session owns initial connection work. Unmounting a tab must not cancel its handshake.
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.connect()
        }
        initialConnectionTask = task
        await task.value
        initialConnectionTask = nil
    }

    func connect(dimensions: RemoteShellDimensions? = nil) async {
        guard !disposed, !Task.isCancelled else { return }
        hasStarted = true
        let request = UUID()
        generation = request
        await detach()
        guard generation == request else { return }
        if let dimensions { self.dimensions = dimensions }
        tools.resetCommandBoundary()
        status = .connecting
        lastError = nil
        do {
            let engine = self.engine
            let broker = trustBroker
            let session = try await engine.connect(config) { presentation in
                try await broker.evaluate(presentation)
            }
            guard generation == request, !Task.isCancelled else { await session.close(); return }
            let shell: any RemoteShellSession
            do { shell = try await session.openShell(dimensions: self.dimensions) }
            catch { await session.close(); throw error }
            guard generation == request, !Task.isCancelled else { await shell.close(); await session.close(); return }
            self.session = session
            self.shell = shell
            status = .connected
            readerTask = Task { [weak self] in
                do {
                    for try await data in shell.events {
                        guard !Task.isCancelled, self?.generation == request else { return }
                        self?.surface.terminal.feed(byteArray: Array(data)[...])
                        self?.tools.refreshPrompt()
                    }
                    if self?.generation == request, self?.status == .connected {
                        self?.status = .disconnected
                    }
                } catch is CancellationError {
                } catch {
                    if self?.generation == request {
                        self?.status = .failed
                        self?.lastError = error.localizedDescription
                    }
                }
                if self?.generation == request { await self?.detach() }
            }
        } catch {
            guard generation == request else { return }
            status = .failed
            lastError = error.localizedDescription
        }
    }

    func send(_ data: Data) {
        guard let shell else { return }
        let request = generation, previous = writeTask
        writeTask = Task {
            await previous?.value
            guard !Task.isCancelled, generation == request else { return }
            do {
                try await shell.write(data)
            } catch {
                guard generation == request else { return }
                self.lastError = error.localizedDescription
                self.status = .failed
            }
        }
    }

    func resize(_ dimensions: RemoteShellDimensions) {
        self.dimensions = dimensions
        guard let shell else { return }
        Task { try? await shell.resize(dimensions) }
    }

    func interruptForBackground() async {
        guard status == .connecting || status == .connected else { return }
        initialConnectionTask?.cancel()
        let request = UUID()
        generation = request
        hasStarted = true
        await detach()
        guard generation == request else { return }
        status = .interrupted
        lastError = "iOS 已暂停后台 SSH；请返回终端后重新连接。"
    }

    func close() async {
        initialConnectionTask?.cancel()
        let request = UUID()
        generation = request
        hasStarted = true
        await detach()
        guard generation == request else { return }
        if status != .interrupted { status = .disconnected }
    }

    func dispose() async {
        disposed = true
        surface.terminal.onFocus = nil
        surface.terminal.onShortcut = nil
        surface.terminal.updateUiClosed()
        await close()
    }

    private func detach() async {
        writeTask?.cancel()
        writeTask = nil
        readerTask?.cancel()
        readerTask = nil
        let oldShell = shell, oldSession = session
        shell = nil
        session = nil
        if let oldShell { await oldShell.close() }
        if let oldSession { await oldSession.close() }
    }
}
