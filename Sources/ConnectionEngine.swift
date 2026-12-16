import Foundation
import os

/// A lock-protected bridge for callback APIs that may report completion from
/// multiple racing paths. The continuation is removed before it is resumed, so
/// every caller after the winner is a no-op.
final class OneShotContinuation<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = continuation
    }

    @discardableResult
    func resume(returning value: Value) -> Bool {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()

        guard let pending else { return false }
        pending.resume(returning: value)
        return true
    }
}

enum ConnectionPhase: String, Sendable {
    case idle
    case resolving
    case connecting
    case awaitingTrust
    case authenticating
    case ready
    case reconnecting
    case disconnected
    case failed
    case cancelled

    var title: String {
        switch self {
        case .idle: "尚未连接"
        case .resolving: "正在解析地址"
        case .connecting: "正在连接"
        case .awaitingTrust: "等待确认主机指纹"
        case .authenticating: "正在认证"
        case .ready: "已连接"
        case .reconnecting: "正在重连"
        case .disconnected: "已断开"
        case .failed: "连接失败"
        case .cancelled: "已取消"
        }
    }
}

enum ConnectionError: LocalizedError, Sendable, Equatable {
    case dnsFailed
    case connectionRefused
    case networkUnreachable
    case timeout
    case queueTimeout
    case authenticationFailed
    case privateKeyOrPassphraseFailed
    case hostKeyChanged(oldFingerprint: String?, newFingerprint: String?)
    case hostKeyUntrusted
    case keyboardInteractiveRequired
    case remoteCommandMissing
    case incompatibleMonitor(String)
    case identityReferenceMissing
    case privateKeyMissing
    case credentialMissing
    case cancelled
    case outputLimitExceeded
    case commandFailed(String)

    var code: String {
        switch self {
        case .dnsFailed: "SSH_DNS"
        case .connectionRefused: "SSH_REFUSED"
        case .networkUnreachable: "SSH_UNREACHABLE"
        case .timeout: "SSH_TIMEOUT"
        case .queueTimeout: "SSH_QUEUE_TIMEOUT"
        case .authenticationFailed: "SSH_AUTH"
        case .privateKeyOrPassphraseFailed: "SSH_KEY"
        case .hostKeyChanged: "SSH_HOSTKEY_CHANGED"
        case .hostKeyUntrusted: "SSH_HOSTKEY_UNTRUSTED"
        case .keyboardInteractiveRequired: "SSH_KBDINT"
        case .remoteCommandMissing: "SSH_CMD_MISSING"
        case .incompatibleMonitor: "MON_INCOMPATIBLE"
        case .identityReferenceMissing: "CFG_IDENTITY_MISSING"
        case .privateKeyMissing: "CFG_KEY_MISSING"
        case .credentialMissing: "CRED_SECRET_MISSING"
        case .cancelled: "SSH_CANCELLED"
        case .outputLimitExceeded: "SSH_OUTPUT_LIMIT"
        case .commandFailed: "SSH_FAILED"
        }
    }

    var phase: ConnectionPhase {
        switch self {
        case .dnsFailed: .resolving
        case .connectionRefused, .networkUnreachable, .timeout, .queueTimeout: .connecting
        case .hostKeyChanged, .hostKeyUntrusted: .awaitingTrust
        case .authenticationFailed, .privateKeyOrPassphraseFailed, .keyboardInteractiveRequired:
            .authenticating
        case .identityReferenceMissing, .privateKeyMissing, .credentialMissing: .failed
        case .cancelled: .cancelled
        default: .failed
        }
    }

    var errorDescription: String? {
        switch self {
        case .dnsFailed:
            "无法解析主机名。"
        case .connectionRefused:
            "连接被拒绝，请检查地址和端口。"
        case .networkUnreachable:
            "网络不可达。"
        case .timeout:
            "连接超时。"
        case .queueTimeout:
            "等待可用连接名额超时，请稍后重试。"
        case .authenticationFailed:
            "服务器未接受当前用户名或凭据，请核对认证方式和服务器 SSH 策略。"
        case .privateKeyOrPassphraseFailed:
            "私钥或口令不正确。"
        case .hostKeyChanged(let oldFingerprint, let newFingerprint):
            "主机密钥已变化，可能存在中间人风险。旧指纹：\(oldFingerprint ?? "未知")；新指纹：\(newFingerprint ?? "未知")。"
        case .hostKeyUntrusted:
            "尚未信任该主机指纹。"
        case .keyboardInteractiveRequired:
            "此服务器需要交互式二次验证，无法进行无人值守监控。"
        case .remoteCommandMissing:
            "远程命令不存在或不可执行。"
        case .incompatibleMonitor(let detail):
            detail.isEmpty ? "当前主机不支持监控采集。" : detail
        case .identityReferenceMissing:
            "连接引用的共享身份已不存在，请重新选择身份后再连接。"
        case .privateKeyMissing:
            "连接需要 SSH 私钥，但私钥引用或文件路径缺失。"
        case .credentialMissing:
            "连接需要的本地凭据缺失，请重新保存凭据。"
        case .cancelled:
            "连接已取消。"
        case .outputLimitExceeded:
            "远程输出超过上限，已终止采集。"
        case .commandFailed(let message):
            message.isEmpty ? "SSH 命令失败。" : message
        }
    }

    static func classify(
        _ text: String,
        fallback: String = "",
        host: String? = nil,
        port: Int? = nil,
        trustedHostStore: TrustedHostFileStore? = nil,
        monitoring: Bool = false
    ) -> ConnectionError {
        let lowered = text.lowercased()
        if lowered.contains("could not resolve hostname") || lowered.contains("nodename nor servname") {
            return .dnsFailed
        }
        if lowered.contains("connection refused") {
            return .connectionRefused
        }
        if lowered.contains("network is unreachable") || lowered.contains("no route to host") {
            return .networkUnreachable
        }
        if lowered.contains("operation timed out") || lowered.contains("connection timed out") {
            return .timeout
        }
        if lowered.contains("remote host identification has changed") ||
            (lowered.contains("host key") && lowered.contains("has changed")) {
            let oldFingerprint = host.flatMap {
                (trustedHostStore ?? .production).existingFingerprint(host: $0, port: port ?? 22)
            }
            return .hostKeyChanged(
                oldFingerprint: oldFingerprint,
                newFingerprint: extractedFingerprint(from: text)
            )
        }
        if lowered.contains("host key verification failed") {
            if let host {
                let resolvedPort = port ?? 22
                let existing = (trustedHostStore ?? .production).existingFingerprint(
                    host: host,
                    port: resolvedPort
                )
                if let existing {
                    // An unreadable alias or a missing key is not evidence of
                    // a replacement. Verification must still fail closed.
                    guard let newFingerprint = extractedFingerprint(from: text) else {
                        return .hostKeyUntrusted
                    }
                    if newFingerprint == existing {
                        if monitoring { return .hostKeyUntrusted }
                        return .commandFailed(
                            "主机指纹一致，但 OpenSSH 无法读取应用信任文件。"
                        )
                    }
                    return .hostKeyChanged(
                        oldFingerprint: existing,
                        newFingerprint: newFingerprint
                    )
                }
            }
            return .hostKeyUntrusted
        }
        if monitoring {
            if lowered.contains("unprotected private key") ||
                lowered.contains("enter passphrase for key") ||
                lowered.contains("incorrect passphrase") {
                return .privateKeyOrPassphraseFailed
            }
            if lowered.contains("permission denied (") ||
                lowered.contains("permission denied, please try again") ||
                lowered.contains("too many authentication failures") ||
                lowered.contains("no more authentication methods to try") {
                return .authenticationFailed
            }
        } else if lowered.contains("passphrase") || lowered.contains("unprotected private key") {
            return .privateKeyOrPassphraseFailed
        } else if lowered.contains("permission denied") {
            return .authenticationFailed
        }
        if lowered.contains("keyboard-interactive") {
            return .keyboardInteractiveRequired
        }
        if lowered.contains("not found") && lowered.contains("command") {
            return .remoteCommandMissing
        }
        return .commandFailed(text.isEmpty ? fallback : text)
    }

    static func extractedFingerprint(from text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"SHA256:[A-Za-z0-9+/=]+"#) else {
            return nil
        }
        func firstMatch(in value: String) -> String? {
            let nsValue = value as NSString
            guard let match = regex.firstMatch(
                in: value,
                range: NSRange(location: 0, length: nsValue.length)
            ) else {
                return nil
            }
            return nsValue.substring(with: match.range)
        }
        if let marker = text.range(of: "sent by the remote host", options: .caseInsensitive) {
            if let fingerprint = firstMatch(in: String(text[marker.upperBound...])) {
                return fingerprint
            }
        }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        return matches.last.map { nsText.substring(with: $0.range) }
    }
}

#if os(macOS)
struct ProcessRunRequest: Sendable {
    let executable: String
    let arguments: [String]
    let environment: [String: String]
    var stdin: Data?
    var connectTimeout: TimeInterval
    var totalTimeout: TimeInterval
    var maxOutputBytes: Int
    var serverID: UUID?
    var module: DiagnosticModule
    var host: String?
    var port: Int?
    var cleanupPaths: [String]

    init(
        executable: String,
        arguments: [String],
        environment: [String: String],
        stdin: Data? = nil,
        connectTimeout: TimeInterval = 8,
        totalTimeout: TimeInterval = 45,
        maxOutputBytes: Int = 2_000_000,
        serverID: UUID? = nil,
        module: DiagnosticModule = .ssh,
        host: String? = nil,
        port: Int? = nil,
        cleanupPaths: [String] = []
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.stdin = stdin
        self.connectTimeout = connectTimeout
        self.totalTimeout = totalTimeout
        self.maxOutputBytes = maxOutputBytes
        self.serverID = serverID
        self.module = module
        self.host = host
        self.port = port
        self.cleanupPaths = cleanupPaths
    }
}

struct ProcessRunResult: Sendable {
    let status: Int32
    let output: String
    let error: String
    let elapsed: TimeInterval
}

enum ProcessTerminationReason: String, Sendable, Equatable {
    case running
    case exited
    case cancelled
    case timeout
    case outputLimitExceeded
    case scopedTermination
}

struct ProcessRunSummary: Sendable, Equatable {
    let runID: UUID
    let serverID: UUID?
    let module: DiagnosticModule
    let processIdentifier: Int32
    let processGroupIdentifier: Int32?
    let startedAt: Date
    var terminationReason: ProcessTerminationReason
}

actor ConnectionLimiter {
    static let shared = ConnectionLimiter()

    private struct Waiter {
        let id: UUID
        let serverID: UUID?
        let continuation: CheckedContinuation<Void, Error>
    }

    private var globalCount = 0
    private var perServer: [UUID: Int] = [:]
    private var waiters: [Waiter] = []
    private var timeoutTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingWaiterIDs: Set<UUID> = []
    private var cancelledWaiterIDs: Set<UUID> = []
    private let maxGlobal: Int
    private let maxPerServer: Int
    private let waitTimeout: TimeInterval

    init(maxGlobal: Int = 6, maxPerServer: Int = 2, waitTimeout: TimeInterval = 20) {
        self.maxGlobal = max(1, maxGlobal)
        self.maxPerServer = max(1, maxPerServer)
        self.waitTimeout = max(0.1, waitTimeout)
    }

    func acquire(serverID: UUID?) async throws {
        let interval = PerformanceTrace.begin(.processQueueWait)
        defer { PerformanceTrace.end(interval) }

        try Task.checkCancellation()
        if waiters.isEmpty, canAcquire(serverID: serverID) {
            grant(serverID: serverID)
            return
        }

        let waiterID = UUID()
        let timeout = waitTimeout
        pendingWaiterIDs.insert(waiterID)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                pendingWaiterIDs.remove(waiterID)
                if cancelledWaiterIDs.remove(waiterID) != nil {
                    continuation.resume(throwing: ConnectionError.cancelled)
                    return
                }
                waiters.append(
                    Waiter(id: waiterID, serverID: serverID, continuation: continuation)
                )
                timeoutTasks[waiterID] = Task { [weak self] in
                    do {
                        try await Task.sleep(for: .seconds(timeout))
                    } catch {
                        return
                    }
                    await self?.expire(waiterID: waiterID)
                }
                drainWaiters()
            }
        } onCancel: {
            Task { await self.cancel(waiterID: waiterID) }
        }
    }

    func release(serverID: UUID?) {
        globalCount = max(0, globalCount - 1)
        if let serverID {
            let next = max(0, (perServer[serverID] ?? 1) - 1)
            if next == 0 {
                perServer.removeValue(forKey: serverID)
            } else {
                perServer[serverID] = next
            }
        }
        drainWaiters()
    }

    func waitingCount() -> Int {
        waiters.count
    }

    private func canAcquire(serverID: UUID?) -> Bool {
        let serverCount = serverID.flatMap { perServer[$0] } ?? 0
        return globalCount < maxGlobal && serverCount < maxPerServer
    }

    private func grant(serverID: UUID?) {
        globalCount += 1
        if let serverID {
            perServer[serverID, default: 0] += 1
        }
    }

    private func drainWaiters() {
        var index = waiters.startIndex
        while index < waiters.endIndex {
            let waiter = waiters[index]
            guard canAcquire(serverID: waiter.serverID) else {
                index = waiters.index(after: index)
                continue
            }
            waiters.remove(at: index)
            timeoutTasks.removeValue(forKey: waiter.id)?.cancel()
            grant(serverID: waiter.serverID)
            waiter.continuation.resume()
        }
    }

    private func cancel(waiterID: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == waiterID }) else {
            if pendingWaiterIDs.contains(waiterID) {
                cancelledWaiterIDs.insert(waiterID)
            }
            return
        }
        let waiter = waiters.remove(at: index)
        timeoutTasks.removeValue(forKey: waiterID)?.cancel()
        waiter.continuation.resume(throwing: ConnectionError.cancelled)
        drainWaiters()
    }

    private func expire(waiterID: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == waiterID }) else { return }
        let waiter = waiters.remove(at: index)
        timeoutTasks[waiterID] = nil
        waiter.continuation.resume(throwing: ConnectionError.queueTimeout)
        drainWaiters()
    }
}

actor ConnectionProcessController {
    static let shared = ConnectionProcessController()

    private struct ActiveProcess {
        let process: Process
        var readers: [ProcessPipeReader] = []
        var summary: ProcessRunSummary
    }

    private var processes: [UUID: ActiveProcess] = [:]
    private var recentRuns: [ProcessRunSummary] = []
    private var cancellationIntervals: [UUID: PerformanceInterval] = [:]
    private var escalationTasks: [UUID: Task<Void, Never>] = [:]
    private var acceptingNewRuns = true
    private let limiter: ConnectionLimiter
    private let terminationGrace: TimeInterval

    init(
        limiter: ConnectionLimiter = .shared,
        terminationGrace: TimeInterval = 1
    ) {
        self.limiter = limiter
        self.terminationGrace = max(0.1, terminationGrace)
    }

    func run(_ request: ProcessRunRequest) async throws -> ProcessRunResult {
        let interval = PerformanceTrace.begin(.processRun)
        defer {
            TemporaryKeyMaterial.cleanup(request.cleanupPaths)
            PerformanceTrace.end(interval)
        }
        guard acceptingNewRuns, !Task.isCancelled else { throw ConnectionError.cancelled }
        do {
            try await limiter.acquire(serverID: request.serverID)
        } catch is CancellationError {
            throw ConnectionError.cancelled
        }
        guard acceptingNewRuns, !Task.isCancelled else {
            await limiter.release(serverID: request.serverID)
            throw ConnectionError.cancelled
        }

        let runID = UUID()
        let started = Date()
        DiagnosticLog.logger(for: request.module).debug(
            "启动子进程，参数 \(DisplayFormat.integer(request.arguments.count), privacy: .public) 个"
        )

        do {
            let result = try await withTaskCancellationHandler {
                try await execute(request, runID: runID, started: started)
            } onCancel: {
                Task { await self.requestTermination(runID: runID, reason: .cancelled) }
            }
            await limiter.release(serverID: request.serverID)
            return result
        } catch {
            await limiter.release(serverID: request.serverID)
            throw error
        }
    }

    func terminate(runID: UUID, escalate: Bool) {
        requestTermination(runID: runID, reason: .cancelled)
        _ = escalate
    }

    func terminateAll(for serverID: UUID? = nil) {
        let runIDs = processes.compactMap { runID, active in
            serverID == nil || active.summary.serverID == serverID ? runID : nil
        }
        for runID in runIDs {
            requestTermination(runID: runID, reason: .scopedTermination)
        }
    }

    @discardableResult
    func terminateAllAndWait(for serverID: UUID? = nil, timeout: TimeInterval = 3) async -> Bool {
        let clock = ContinuousClock()
        return await terminateAllAndWait(
            for: serverID,
            until: clock.now.advanced(by: .seconds(max(0.1, timeout)))
        )
    }

    /// Stops matching children without extending the caller's absolute shutdown
    /// budget. A short tail is reserved for SIGKILL and process reaping.
    @discardableResult
    func terminateAllAndWait(
        for serverID: UUID? = nil,
        until deadline: ContinuousClock.Instant
    ) async -> Bool {
        await drainProcesses(for: serverID, until: deadline) != .timedOut
    }

    /// Permanently closes the process admission gate before taking the active
    /// snapshot. The second check in `run` covers requests already waiting in
    /// the limiter when application shutdown begins.
    func shutdownAndDrain(until deadline: ContinuousClock.Instant) async -> ShutdownOutcome {
        acceptingNewRuns = false
        return await drainProcesses(for: nil, until: deadline)
    }

    private func drainProcesses(
        for serverID: UUID?,
        until deadline: ContinuousClock.Instant
    ) async -> ShutdownOutcome {
        terminateAll(for: serverID)
        let clock = ContinuousClock()
        let naturalEscalation = clock.now.advanced(by: .seconds(terminationGrace))
        let reservedForceWindow = deadline.advanced(by: .milliseconds(-250))
        let forceAt = min(naturalEscalation, reservedForceWindow)
        while activeProcessCount(for: serverID) > 0,
              clock.now < forceAt,
              !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard activeProcessCount(for: serverID) > 0 else { return .completed }
        let remaining = processes.compactMap { runID, active in
            serverID == nil || active.summary.serverID == serverID ? runID : nil
        }
        remaining.forEach { forceKill(runID: $0) }
        while activeProcessCount(for: serverID) > 0,
              clock.now < deadline,
              !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return activeProcessCount(for: serverID) == 0 ? .forced : .timedOut
    }

    func activeProcessSummaries() -> [ProcessRunSummary] {
        processes.values
            .map(\.summary)
            .sorted { $0.startedAt < $1.startedAt }
    }

    func activeProcessCount(for serverID: UUID? = nil) -> Int {
        guard let serverID else { return processes.count }
        return processes.values.count { $0.summary.serverID == serverID }
    }

    func recentProcessSummaries() -> [ProcessRunSummary] {
        recentRuns
    }

    private func execute(
        _ request: ProcessRunRequest,
        runID: UUID,
        started: Date
    ) async throws -> ProcessRunResult {
        let process = Process()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        let inputPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: request.executable)
        process.arguments = request.arguments
        process.environment = request.environment
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        process.standardInput = inputPipe

        do {
            try process.run()
        } catch {
            throw ConnectionError.commandFailed(error.localizedDescription)
        }
        let processID = process.processIdentifier
        let rawProcessGroupID = getpgid(processID)
        let processGroupID = rawProcessGroupID == processID ? rawProcessGroupID : nil
        processes[runID] = ActiveProcess(
            process: process,
            summary: ProcessRunSummary(
                runID: runID,
                serverID: request.serverID,
                module: request.module,
                processIdentifier: processID,
                processGroupIdentifier: processGroupID,
                startedAt: started,
                terminationReason: .running
            )
        )

        if let stdin = request.stdin {
            try? inputPipe.fileHandleForWriting.write(contentsOf: stdin)
        }
        try? inputPipe.fileHandleForWriting.close()

        let controller = self
        let onLimit: @Sendable () -> Void = {
            Task { await controller.requestTermination(runID: runID, reason: .outputLimitExceeded) }
        }
        let outputReader = ProcessPipeReader(outputPipe.fileHandleForReading, limit: request.maxOutputBytes, onLimit: onLimit)
        let errorReader = ProcessPipeReader(errorPipe.fileHandleForReading, limit: min(request.maxOutputBytes, 128_000), onLimit: onLimit)
        processes[runID]?.readers = [outputReader, errorReader]
        // No parent writer may keep EOF pending after the child exits.
        try? outputPipe.fileHandleForWriting.close()
        try? errorPipe.fileHandleForWriting.close()
        if Task.isCancelled { requestTermination(runID: runID, reason: .cancelled) }

        let timeoutTask = Task.detached(priority: .utility) { [weak self] in
            do {
                try await Task.sleep(for: .seconds(request.totalTimeout))
            } catch {
                return
            }
            await self?.requestTermination(runID: runID, reason: .timeout)
        }

        await waitForExit(process)
        if let cancellationInterval = cancellationIntervals.removeValue(forKey: runID) {
            PerformanceTrace.end(cancellationInterval)
        }

        var output = Data()
        var errorData = Data()
        var readFailure: Error?
        do {
            output = try await outputReader.value()
        } catch {
            readFailure = error
        }
        do {
            errorData = try await errorReader.value()
        } catch {
            if readFailure == nil {
                readFailure = error
            }
        }


        timeoutTask.cancel()
        var terminationReason = processes[runID]?.summary.terminationReason ?? .exited
        if terminationReason == .running {
            terminationReason = .exited
        }
        if (readFailure as? ConnectionError) == .outputLimitExceeded {
            terminationReason = .outputLimitExceeded
        } else if Task.isCancelled, terminationReason == .exited {
            terminationReason = .cancelled
        }
        if var summary = processes[runID]?.summary {
            summary.terminationReason = terminationReason
            recentRuns.append(summary)
            recentRuns = Array(recentRuns.suffix(100))
        }
        processes[runID] = nil
        escalationTasks.removeValue(forKey: runID)?.cancel()

        let outputText = String(decoding: output, as: UTF8.self)
        let errorText = String(decoding: errorData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let elapsed = Date().timeIntervalSince(started)

        switch terminationReason {
        case .timeout:
            throw ConnectionError.timeout
        case .outputLimitExceeded:
            throw ConnectionError.outputLimitExceeded
        case .cancelled, .scopedTermination:
            throw ConnectionError.cancelled
        case .running, .exited:
            break
        }
        if let connectionError = readFailure as? ConnectionError {
            throw connectionError
        }
        if readFailure is CancellationError || Task.isCancelled {
            throw ConnectionError.cancelled
        }
        if let readFailure {
            throw ConnectionError.commandFailed(readFailure.localizedDescription)
        }
        if process.terminationStatus != 0 {
            if request.module == .monitoring {
                // ssh returns the remote command's exit status, or 255 for
                // its own errors. Never infer login failure from the remote
                // script's output (for example a denied /proc read).
                guard process.terminationStatus == 255 else {
                    throw ConnectionError.commandFailed("远程监控命令执行失败。")
                }
                throw ConnectionError.classify(
                    errorText, host: request.host, port: request.port, monitoring: true
                )
            }
            throw ConnectionError.classify(
                errorText + "\n" + outputText,
                host: request.host,
                port: request.port
            )
        }
        return ProcessRunResult(
            status: process.terminationStatus,
            output: outputText,
            error: errorText,
            elapsed: elapsed
        )
    }

    private func requestTermination(runID: UUID, reason: ProcessTerminationReason) {
        guard var active = processes[runID] else { return }
        if active.summary.terminationReason == .running {
            active.summary.terminationReason = reason
            processes[runID] = active
        }
        if cancellationIntervals[runID] == nil {
            cancellationIntervals[runID] = PerformanceTrace.begin(.processCancelToExit)
        }
        active.readers.forEach { $0.cancel() }
        send(signal: SIGTERM, to: active)
        guard escalationTasks[runID] == nil else { return }
        let grace = terminationGrace
        escalationTasks[runID] = Task.detached(priority: .utility) { [weak self] in
            do {
                try await Task.sleep(for: .seconds(grace))
            } catch {
                return
            }
            await self?.forceKill(runID: runID)
        }
    }

    private func forceKill(runID: UUID) {
        guard let active = processes[runID] else { return }
        send(signal: SIGKILL, to: active)
    }

    private func send(signal: Int32, to active: ActiveProcess) {
        if let groupID = active.summary.processGroupIdentifier,
           kill(-groupID, signal) == 0 {
            return
        }
        if active.process.isRunning {
            _ = kill(active.summary.processIdentifier, signal)
        }
    }

    private func waitForExit(_ process: Process) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let completion = OneShotContinuation(continuation)
            process.terminationHandler = { terminatedProcess in
                completion.resume(returning: ())
            }
            if !process.isRunning {
                completion.resume(returning: ())
            }
        }
    }


}

/// Nonblocking, event-driven pipe draining. All state and the fd lifetime belong
/// to one serial queue; cancellation never waits for a blocking FileHandle read.
private final class ProcessPipeReader: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.serverdash.process.pipe", qos: .utility)
    private let source: DispatchSourceRead
    private let handle: FileHandle
    private let limit: Int
    private let onLimit: @Sendable () -> Void
    private var bytes = Data()
    private var result: Result<Data, Error>?
    private var continuation: CheckedContinuation<Data, Error>?
    private var fileClosed = false

    init(_ handle: FileHandle, limit: Int, onLimit: @escaping @Sendable () -> Void) {
        self.handle = handle
        self.limit = max(0, limit)
        self.onLimit = onLimit
        let fd = handle.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.drain() }
        source.setCancelHandler { [self] in
            try? handle.close()
            fileClosed = true
            source.setEventHandler(handler: nil)
            source.setCancelHandler(handler: nil)
            if let result, let continuation {
                self.continuation = nil
                continuation.resume(with: result)
            }
        }
        source.resume()
    }

    func value() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                if fileClosed, let result { continuation.resume(with: result) }
                else { self.continuation = continuation }
            }
        }
    }

    func cancel() { queue.async { [self] in finish(.failure(CancellationError())) } }

    private func finish(_ value: Result<Data, Error>) {
        guard result == nil else { return }
        result = value
        source.cancel()
    }

    private func drain() {
        guard result == nil else { return }
        var buffer = [UInt8](repeating: 0, count: 32_768)
        while true {
            let count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
            if count > 0 {
                guard count <= limit - bytes.count else {
                    finish(.failure(ConnectionError.outputLimitExceeded))
                    onLimit()
                    return
                }
                bytes.append(contentsOf: buffer.prefix(count))
            } else if count == 0 {
                finish(.success(bytes))
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else {
                finish(.failure(ConnectionError.commandFailed("无法读取子进程输出。")))
                return
            }
        }
    }
}

enum SSHConnectionTester {
    static func test(_ config: ServerConnectionConfig) async throws -> TimeInterval {
        let interval = PerformanceTrace.begin(.sshHandshake)
        defer { PerformanceTrace.end(interval) }
        let started = Date()
        let plan = try SystemOpenSSHConnectionProvider().launchPlan(
            for: config,
            purpose: .remoteCommand("printf serverdash-ok")
        )
        let result = try await ConnectionProcessController.shared.run(
            ProcessRunRequest(
                executable: plan.executable,
                arguments: plan.arguments,
                environment: plan.environment,
                connectTimeout: config.connectTimeout,
                // TCP connection timeout and SSH authentication timeout are different.
                // PAM/LDAP-backed password authentication can legitimately take longer
                // after the socket is connected, so do not report it as a network timeout.
                totalTimeout: config.advancedSettings.map { config.effectiveConnectTimeout + TimeInterval($0.authenticationTimeout) } ?? max(60, config.connectTimeout + 30),
                maxOutputBytes: 4_096,
                serverID: config.id,
                module: .ssh,
                host: config.host,
                port: config.port,
                cleanupPaths: plan.cleanupPaths
            )
        )
        guard result.output.contains("serverdash-ok") else {
            throw ConnectionError.commandFailed(result.error)
        }
        EventLogStore.append(
            serverID: config.id,
            module: .ssh,
            message: "SSH 测试成功"
        )
        return Date().timeIntervalSince(started)
    }
}
#endif
