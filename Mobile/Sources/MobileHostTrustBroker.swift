import Combine
import Foundation
import os

/// The SSH delegate is synchronous, but confirming a key can suspend. Keep
/// these independent tasks tied to their original handshake, including when
/// authentication times out while a sheet is on screen.
final class MobileHostKeyValidation: Sendable {
    private struct State: Sendable {
        var cancelled = false
        var tasks: [UUID: Task<Void, Never>] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let trustHandler: RemoteHostTrustHandler

    init(trustHandler: @escaping RemoteHostTrustHandler) {
        self.trustHandler = trustHandler
    }

    func validate(
        _ presentation: RemoteHostKeyPresentation,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        let id = UUID()
        let started = state.withLock { active in
            guard !active.cancelled else { return false }
            active.tasks[id] = Task {
                let result: Result<Void, Error>
                do {
                    try Task.checkCancellation()
                    let decision = try await self.trustHandler(presentation)
                    guard decision != .reject else { throw RemoteConnectionFailure.hostKeyRejected }
                    result = .success(())
                } catch {
                    result = .failure(error)
                }
                let cancelled = self.state.withLock { current in
                    current.tasks[id] = nil
                    return current.cancelled
                }
                completion(cancelled ? .failure(CancellationError()) : result)
            }
            return true
        }
        if !started { completion(.failure(CancellationError())) }
    }

    func cancel() {
        let tasks = state.withLock { active in
            active.cancelled = true
            return Array(active.tasks.values)
        }
        for task in tasks { task.cancel() }
    }
}

@MainActor
final class MobileHostTrustBroker: ObservableObject {
    struct PendingRequest: Identifiable {
        let id: UUID
        let presentation: RemoteHostKeyPresentation
        let oldFingerprint: String?

        var changed: Bool { oldFingerprint != nil }
        fileprivate var failure: MobileMonitoringFailure {
            changed ? .hostKeyChanged : .untrustedHost
        }
    }

    @Published private(set) var pending: PendingRequest?

    private struct QueueItem {
        let id: UUID
        let monitorID: UUID?
        let presentation: RemoteHostKeyPresentation
        let isCurrent: @MainActor @Sendable () -> Bool
        let continuation: CheckedContinuation<RemoteHostTrustDecision, Error>
    }

    private var queue: [QueueItem] = []
    private var current: QueueItem?
    private let store: TrustedHostFileStore

    init(store: TrustedHostFileStore = .production) {
        self.store = store
    }

    // Terminal and SFTP connections are explicitly initiated by the user.
    func evaluate(_ presentation: RemoteHostKeyPresentation) async throws -> RemoteHostTrustDecision {
        try await evaluate(presentation, requestID: nil, interactive: true, isCurrent: { true })
    }

    // The validator can run in a separate task after its owner has been
    // cancelled. Recheck ownership even for keys already in known_hosts.
    func evaluate(
        _ presentation: RemoteHostKeyPresentation,
        requestID: UUID?,
        interactive: Bool,
        isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> RemoteHostTrustDecision {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        let id = UUID()
        guard let request = try prompt(for: presentation, id: id) else { return .trustOnce }
        guard interactive else { throw request.failure }

        // Cancellation can arrive off the main actor. Invalidate the answer
        // synchronously, before the main-actor task can dismiss the sheet.
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let isValid: @MainActor @Sendable () -> Bool = {
            !cancelled.withLock { $0 } && isCurrent()
        }
        let decision: RemoteHostTrustDecision = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            guard isValid() else { throw CancellationError() }
            return try await withCheckedThrowingContinuation { continuation in
                queue.append(QueueItem(
                    id: id, monitorID: requestID, presentation: presentation,
                    isCurrent: isValid, continuation: continuation
                ))
                presentNextIfNeeded()
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
            Task { @MainActor in self.cancel { $0.id == id } }
        }
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        return decision
    }

    /// A nil prompt means the exact key from this handshake is already trusted.
    private func prompt(for presentation: RemoteHostKeyPresentation, id: UUID) throws -> PendingRequest? {
        guard let stored = try? store.keysForValidation(host: presentation.host, port: presentation.port) else {
            throw MobileMonitoringFailure.trustStore
        }
        let fingerprint = presentation.fingerprint
        if stored.contains(where: {
            $0.algorithm == presentation.algorithm && $0.fingerprint == fingerprint
        }) {
            return nil
        }
        let old = stored.first { $0.algorithm == presentation.algorithm } ?? stored.first
        return PendingRequest(id: id, presentation: presentation, oldFingerprint: old?.fingerprint)
    }

    func cancelMonitoring(requestID: UUID) {
        cancel { $0.monitorID == requestID }
    }

    private func cancel(where matches: (QueueItem) -> Bool) {
        queue.removeAll { item in
            guard matches(item) else { return false }
            item.continuation.resume(throwing: CancellationError())
            return true
        }
        if let current, matches(current) {
            self.current = nil
            pending = nil
            current.continuation.resume(throwing: CancellationError())
            presentNextIfNeeded()
        }
    }

    // Unscoped callers must never be able to answer a monitoring prompt.
    func respond(_ decision: RemoteHostTrustDecision) {
        guard let current, current.monitorID == nil else { return }
        respond(decision, requestID: current.id)
    }

    func respond(_ decision: RemoteHostTrustDecision, requestID: UUID) {
        guard let current, let pending, current.id == requestID else { return }
        self.current = nil
        self.pending = nil
        defer { presentNextIfNeeded() }
        guard current.isCurrent() else {
            current.continuation.resume(throwing: CancellationError())
            return
        }
        if decision == .reject {
            if current.monitorID != nil {
                current.continuation.resume(throwing: pending.failure)
            } else {
                current.continuation.resume(returning: .reject)
            }
            return
        }

        // Another prompt or the trusted-hosts editor may have changed this
        // record. Never apply a "save" answer as an implicit replacement.
        do {
            guard let latest = try prompt(for: current.presentation, id: current.id) else {
                current.continuation.resume(returning: .trustOnce)
                return
            }
            guard latest.oldFingerprint == pending.oldFingerprint else {
                current.continuation.resume(throwing: latest.failure)
                return
            }
            if decision == .trustAndStore {
                try store.trust(
                    current.presentation.probe, replacing: pending.changed, expectedFingerprint: pending.oldFingerprint
                )
            }
            current.continuation.resume(returning: decision)
        } catch {
            current.continuation.resume(throwing: MobileMonitoringFailure.trustStore)
        }
    }

    func rejectAll() {
        current?.continuation.resume(returning: .reject)
        for item in queue { item.continuation.resume(returning: .reject) }
        current = nil
        queue.removeAll()
        pending = nil
    }

    private func presentNextIfNeeded() {
        while current == nil, !queue.isEmpty {
            let next = queue.removeFirst()
            guard next.isCurrent() else {
                next.continuation.resume(throwing: CancellationError())
                continue
            }
            // A preceding decision for the same host can change this prompt
            // from first use to replacement, or make it unnecessary.
            do {
                guard let request = try prompt(for: next.presentation, id: next.id) else {
                    next.continuation.resume(returning: .trustOnce)
                    continue
                }
                current = next
                pending = request
            } catch {
                next.continuation.resume(throwing: error)
            }
        }
    }
}
