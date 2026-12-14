import CryptoKit
import Foundation

// Machine deletion crosses three stores that cannot share one transaction:
// running tunnels/sessions, the SwiftData database and the Keychain. This file
// holds the ordering and bookkeeping, with every side effect injected, so the
// same engine drives the machine page (single and batch), the SSH detail and
// the RDP detail, and can be verified with test doubles only.
//
// Order, per batch:
//   1. Lease every target's coordination keys (rejects editors and duplicates).
//   2. Preflight the whole batch: stop each SSH host's tunnels, build a
//      complete snapshot of surviving references, and fingerprint every
//      credential the targets own (excluding anything still referenced).
//      If any step fails for any target, nothing is deleted, no credential
//      is touched and no runtime is closed; the report names the failing
//      host and which hosts' tunnels were already stopped.
//   3. Commit all record deletions in one isolated save. On failure nothing
//      is deleted and no credential is touched.
//   4. Only after a successful save: close runtime state, then delete each
//      credential whose current value still matches its fingerprint. A
//      credential that cannot be read or verified is never deleted blindly;
//      it is kept and listed for a retry, which re-verifies ownership and
//      the fingerprint first.
//
// Identity: records of different protocols live in separate tables, so every
// lease, reference exclusion, staleness check and report entry is keyed by
// protocol + UUID (MachineKey). A surviving route that cannot be decoded is
// never treated as "no references": the snapshot fails and the batch is kept.
//
// Known boundaries (documented, not defended further):
//   * Pending cleanups live only in memory for this run. Quitting the app
//     drops them; the credentials then stay in the Keychain. No persistent
//     copy of any secret is kept to make retries survive a relaunch.
//   * The fingerprint/verify/delete sequence for one Keychain item is not
//     atomic against a different process writing the same item between the
//     final read and the delete. Within ServerDash every writer holds the same
//     lease, so this window is reachable only by injected callbacks in tests
//     or by an external Keychain client.
//   * The engine does not observe task cancellation; the UI starts it in an
//     unstructured Task that is never cancelled. Tunnels stopped during a
//     preflight that later aborts are not restarted; the report names them
//     and the records are kept.

enum MachineDeletionKind: String, Hashable, Sendable {
    case ssh = "SSH", rdp = "RDP", vnc = "VNC", serial = "SERIAL"
}

/// Records of different protocols live in separate tables and may share a
/// UUID, so a machine is always identified by protocol and UUID together.
struct MachineKey: Hashable, Sendable {
    let kind: MachineDeletionKind
    let id: UUID
}

/// A secret that a machine record owns. Shared identities and imported keys
/// are never listed here; they belong to their own resource pages.
enum MachineCredentialItem: Hashable, Sendable {
    /// A `KeychainService` generic-password account (SSH password,
    /// private-key passphrase or proxy secret).
    case keychain(account: String)
    /// An `RDPCredentials` entry.
    case rdp(UUID)

    var label: String {
        switch self {
        case .keychain(let account):
            if account.hasPrefix("proxy.") { return "代理凭据" }
            if account.hasPrefix("passphrase.") { return "私钥口令" }
            return "SSH 密码"
        case .rdp: return "RDP 密码"
        }
    }
}

/// Typed identity of a persisted record, compared by value (never through an
/// encoded form whose field order may vary between contexts or launches).
struct MachineEntityIdentity: Hashable, @unchecked Sendable {
    private let value: AnyHashable
    init<Value: Hashable & Sendable>(_ value: Value) { self.value = AnyHashable(value) }
}

struct MachineDeletionTarget: Identifiable, Hashable, Sendable {
    let id: UUID
    let kind: MachineDeletionKind
    let name: String
    /// SSH port-forward rules that must be stopped before deletion.
    var portForwardRuleIDs: [UUID] = []
    /// Credentials this record owns; shared ones are filtered at deletion time.
    var ownedCredentials: [MachineCredentialItem] = []
    /// Process-local lease keys shared with editors and other deletions.
    var coordinationKeys: [String] = []
    /// Identity of the persisted entity the user confirmed (not just its UUID),
    /// and a digest of its connection-relevant content at that moment. The
    /// store rejects the batch if either differs when it is about to delete.
    /// Both are captured when the confirmation is first shown.
    var entity: MachineEntityIdentity?
    var contentToken = ""
    /// In-process write revision of each owned credential when the
    /// confirmation was shown; any in-app write since then makes it stale.
    var credentialRevisions: [MachineCredentialItem: UInt64] = [:]

    var key: MachineKey { MachineKey(kind: kind, id: id) }

    static func leaseKey(for key: MachineKey) -> String { "machine-deletion.\(key.kind.rawValue).\(key.id.uuidString)" }
}

enum MachineDeletionOutcome: Equatable, Sendable {
    /// Record and every owned credential that needed cleanup are gone.
    case deleted
    /// Record deleted; these credentials still exist and are queued for retry.
    case deletedCleanupPending([MachineCredentialItem])
    /// Record deleted; these credentials were left in place because their
    /// value changed after confirmation (another writer owns them now).
    case deletedCredentialRetained([MachineCredentialItem])
    /// Nothing changed for this machine because its tunnels did not stop.
    case keptTunnelStopFailed(String)
    /// Its credentials could not be read or references could not be
    /// verified, so the whole batch was kept.
    case keptPreflightFailed(String)
    /// Another machine in the batch failed preflight; nothing was deleted.
    case keptBatchAborted(tunnelsStopped: Bool)
    /// The database save failed; record and credentials are intact.
    case keptSaveFailed(message: String, tunnelsStopped: Bool)
    /// Another editor, test or deletion holds this machine.
    case rejectedBusy(String)

    var isDeleted: Bool {
        switch self {
        case .deleted, .deletedCleanupPending, .deletedCredentialRetained: true
        default: false
        }
    }
}

struct MachineDeletionReport: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let target: MachineDeletionTarget
        let outcome: MachineDeletionOutcome
    }

    var entries: [Entry] = []

    var deletedKeys: Set<MachineKey> { Set(entries.filter { $0.outcome.isDeleted }.map(\.target.key)) }
    var keptCount: Int { entries.filter { !$0.outcome.isDeleted }.count }
    var pendingCredentialCount: Int {
        entries.reduce(0) { total, entry in
            if case .deletedCleanupPending(let items) = entry.outcome { return total + items.count }
            return total
        }
    }
    var isCompleteSuccess: Bool { !entries.isEmpty && entries.allSatisfy { $0.outcome == .deleted } }

    /// One-line result for the toolbar feedback.
    var summary: String {
        let deleted = deletedKeys.count
        var parts: [String] = []
        if deleted > 0 { parts.append("已删除 \(deleted) 台主机") }
        if keptCount > 0 { parts.append("\(keptCount) 台未删除") }
        if pendingCredentialCount > 0 { parts.append("\(pendingCredentialCount) 项本机凭据待清理") }
        let retained = entries.reduce(0) { total, entry in
            if case .deletedCredentialRetained(let items) = entry.outcome { return total + items.count }
            return total
        }
        if retained > 0 { parts.append("\(retained) 项凭据已被更改而保留") }
        return parts.isEmpty ? "未删除任何主机。" : parts.joined(separator: "，") + "。"
    }

    /// Per-machine explanation shown when anything did not fully succeed.
    var details: String {
        entries.compactMap { entry -> String? in
            let name = entry.target.name
            switch entry.outcome {
            case .deleted:
                return nil
            case .deletedCleanupPending(let items):
                let labels = items.map(\.label).joined(separator: "、")
                return "\(name)：配置已删除，但\(labels)清理失败，可在机器页重试清理（仅限本次运行）。"
            case .deletedCredentialRetained(let items):
                let labels = items.map(\.label).joined(separator: "、")
                return "\(name)：配置已删除；\(labels)在删除期间被更改，为避免误删新值已保留在钥匙串中。"
            case .keptTunnelStopFailed(let message):
                return "\(name)：端口转发未能停止（\(message)），本批次未删除任何主机，凭据均已保留。"
            case .keptPreflightFailed(let message):
                return "\(name)：无法确认本机凭据或共享引用（\(message)），本批次未删除任何主机，凭据均已保留。"
            case .keptBatchAborted(let stopped):
                return "\(name)：因同批其他主机预检失败而未删除，凭据已保留。"
                    + (stopped ? "端口转发已停止，可在主机详情中重新启动。" : "")
            case .keptSaveFailed(let message, let stopped):
                return "\(name)：保存失败（\(message)），主机及凭据均已保留。"
                    + (stopped ? "端口转发已停止，可在主机详情中重新启动。" : "")
            case .rejectedBusy(let message):
                return "\(name)：\(message)"
            }
        }.joined(separator: "\n")
    }
}

/// A credential that survived its record's deletion and may be retried.
struct PendingCredentialCleanup: Identifiable, Hashable, Sendable {
    let id: UUID
    let machine: MachineKey
    let machineName: String
    let item: MachineCredentialItem
    /// SHA-256 of the value seen before the save.
    let fingerprint: Data
    var lastError: String
}

enum CredentialCleanupRetryOutcome: Equatable, Sendable {
    case cleaned
    case alreadyAbsent
    /// A live record references the credential again (for example a host
    /// re-imported with the same identifier); it was left alone.
    case protectedInUse
    /// The value changed since deletion; the newer secret was left alone.
    case protectedReplaced
    /// The current value or the references could not be read; nothing deleted.
    case unverifiable(String)
    case failed(String)
}

struct CredentialCleanupRetryReport: Equatable, Sendable {
    var results: [(PendingCredentialCleanup, CredentialCleanupRetryOutcome)] = []

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.results.map(\.0) == rhs.results.map(\.0) && lhs.results.map(\.1) == rhs.results.map(\.1)
    }

    var summary: String {
        let cleaned = results.filter { [.cleaned, .alreadyAbsent].contains($0.1) }.count
        let kept = results.filter { [.protectedInUse, .protectedReplaced].contains($0.1) }.count
        let failed = results.count - cleaned - kept
        var parts: [String] = []
        if cleaned > 0 { parts.append("已清理 \(cleaned) 项凭据") }
        if kept > 0 { parts.append("\(kept) 项已被重新使用或替换，已保留") }
        if failed > 0 { parts.append("\(failed) 项仍未清理（失败或无法核验，凭据保留）") }
        return parts.isEmpty ? "没有待清理的凭据。" : parts.joined(separator: "，") + "。"
    }
}

struct MachineDeletionStaleTargetError: LocalizedError, Equatable, Sendable {
    let machine: MachineKey
    let name: String
    var errorDescription: String? { "“\(name)”在确认删除后已被删除、重建、修改或更换了凭据，未删除任何内容。请刷新后重新选择" }
}

/// Database side: reads references and commits record deletions atomically.
@MainActor
protocol MachineDeletionStore {
    /// Every credential referenced by a live record outside `excluding`,
    /// including shared identities, keys, routes, hops and RDP records.
    func liveCredentialReferences(excluding machines: Set<MachineKey>) throws -> Set<MachineCredentialItem>
    /// Protocol and identifier of every live machine record.
    func liveMachineKeys() throws -> Set<MachineKey>
    /// Throws when a target's record is gone, was recreated under the same
    /// UUID, or its credential-relevant content changed since confirmation.
    func verifyUnchanged(_ targets: [MachineDeletionTarget]) throws
    /// Deletes the targets and their dependent rows in one save. Must leave
    /// no pending change behind when it throws.
    func commitDeletion(of targets: [MachineDeletionTarget]) throws
}

/// Runtime side: tunnels, sessions, tabs and monitoring.
@MainActor
protocol MachineDeletionRuntime {
    func stopPortForwards(ruleIDs: [UUID], serverID: UUID) async throws
    /// Marks machines as being deleted so late tunnel starts are refused.
    func beginDeletion(of ids: [UUID])
    func endDeletion(of ids: [UUID])
    /// Re-checks, right before commit, that no tunnel of the target runs.
    func verifyStopped(ruleIDs: [UUID], serverID: UUID) async throws
    /// Called only after the deletion has been saved.
    func closeRuntime(for target: MachineDeletionTarget)
}

/// Keychain side.
protocol MachineCredentialVault {
    /// Current value of the credential, nil when absent.
    func value(of item: MachineCredentialItem) throws -> String?
    func delete(_ item: MachineCredentialItem) throws
    /// Process-local count of in-app writes to this credential. Reading it
    /// never touches the Keychain.
    func revision(of item: MachineCredentialItem) -> UInt64
}

/// Exclusive process-local leases shared with credential editors.
protocol MachineDeletionLeasing {
    /// Returns a release closure, or throws when any key is already held.
    func acquire(_ keys: [String]) throws -> () -> Void
}

@MainActor
final class MachineDeletionCoordinator: ObservableObject {
    @Published private(set) var pendingCleanups: [PendingCredentialCleanup] = []
    @Published private(set) var isRetryingCleanup = false

    private let vault: any MachineCredentialVault
    private let leasing: any MachineDeletionLeasing

    init(vault: any MachineCredentialVault, leasing: any MachineDeletionLeasing) {
        self.vault = vault
        self.leasing = leasing
    }

    /// Records unchanged in the store and no in-app credential write since
    /// the confirmation was shown; otherwise the failing machine and reason.
    private func confirmedStateError(_ targets: [MachineDeletionTarget],
                                     store: any MachineDeletionStore) -> (machine: MachineKey, message: String)? {
        do {
            try store.verifyUnchanged(targets)
        } catch let error as MachineDeletionStaleTargetError {
            return (error.machine, error.localizedDescription)
        } catch {
            return (targets[0].key, error.localizedDescription)
        }
        for target in targets {
            for item in target.ownedCredentials
            where vault.revision(of: item) != target.credentialRevisions[item, default: 0] {
                let error = MachineDeletionStaleTargetError(machine: target.key, name: target.name)
                return (target.key, error.localizedDescription)
            }
        }
        return nil
    }

    static func fingerprint(_ value: String) -> Data {
        Data(SHA256.hash(data: Data(value.utf8)))
    }

    func delete(
        _ requested: [MachineDeletionTarget],
        store: any MachineDeletionStore,
        runtime: any MachineDeletionRuntime
    ) async -> MachineDeletionReport {
        var seen = Set<MachineKey>()
        let targets = requested.filter { seen.insert($0.key).inserted }
        guard !targets.isEmpty else { return MachineDeletionReport() }

        let release: () -> Void
        do {
            release = try leasing.acquire(targets.flatMap { $0.coordinationKeys + [MachineDeletionTarget.leaseKey(for: $0.key)] })
        } catch {
            return MachineDeletionReport(entries: targets.map {
                .init(target: $0, outcome: .rejectedBusy(error.localizedDescription))
            })
        }
        defer { release() }
        // Only SSH hosts own tunnels; marks are per SSH host.
        let ids = targets.filter { $0.kind == .ssh }.map(\.id)
        runtime.beginDeletion(of: ids)
        defer { runtime.endDeletion(of: ids) }

        // Preflight 0: the records and credentials are still the ones shown
        // in the confirmation. Checked before any tunnel is stopped.
        if let stale = confirmedStateError(targets, store: store) {
            return Self.aborted(targets, failing: stale.machine,
                                outcome: .keptPreflightFailed(stale.message), stopped: [])
        }

        // Preflight 1: tunnels. Any failure aborts the whole batch.
        var stoppedTunnels = Set<MachineKey>()
        for target in targets where target.kind == .ssh {
            do {
                try await runtime.stopPortForwards(ruleIDs: target.portForwardRuleIDs, serverID: target.id)
                if !target.portForwardRuleIDs.isEmpty { stoppedTunnels.insert(target.key) }
            } catch {
                return Self.aborted(targets, failing: target.key,
                                    outcome: .keptTunnelStopFailed(error.localizedDescription), stopped: stoppedTunnels)
            }
        }

        // Every host's tunnels are re-read after the last stop finished: a
        // start that was already authorizing cannot slip in between.
        for target in targets where target.kind == .ssh {
            do {
                try await runtime.verifyStopped(ruleIDs: target.portForwardRuleIDs, serverID: target.id)
            } catch {
                return Self.aborted(targets, failing: target.key,
                                    outcome: .keptTunnelStopFailed(error.localizedDescription), stopped: stoppedTunnels)
            }
        }
        // No suspension point follows: verification, fingerprints and the
        // commit run in one main-actor turn.

        // Preflight 2: the records are still the confirmed ones (tunnel stops
        // can wait; an editor or a re-import may have run meanwhile).
        if let stale = confirmedStateError(targets, store: store) {
            return Self.aborted(targets, failing: stale.machine,
                                outcome: .keptPreflightFailed(stale.message), stopped: stoppedTunnels)
        }

        // Preflight 3: a complete reference snapshot and a fingerprint for
        // every credential to clean. An unreadable credential is never
        // deleted blindly, so it also aborts the batch.
        var planned: [PendingCredentialCleanup] = []
        let live: Set<MachineCredentialItem>
        do {
            live = try store.liveCredentialReferences(excluding: Set(targets.map(\.key)))
        } catch {
            return Self.aborted(targets, failing: targets[0].key,
                                outcome: .keptPreflightFailed(error.localizedDescription), stopped: stoppedTunnels)
        }
        var claimed = Set<MachineCredentialItem>()
        for target in targets {
            for item in target.ownedCredentials where !live.contains(item) && claimed.insert(item).inserted {
                do {
                    guard let value = try vault.value(of: item) else { continue }
                    planned.append(PendingCredentialCleanup(
                        id: UUID(), machine: target.key, machineName: target.name,
                        item: item, fingerprint: Self.fingerprint(value), lastError: ""
                    ))
                } catch {
                    return Self.aborted(targets, failing: target.key,
                                        outcome: .keptPreflightFailed("\(item.label)：\(error.localizedDescription)"),
                                        stopped: stoppedTunnels)
                }
            }
        }

        do {
            try store.commitDeletion(of: targets)
        } catch {
            return MachineDeletionReport(entries: targets.map {
                .init(target: $0, outcome: .keptSaveFailed(message: error.localizedDescription,
                                                           tunnelsStopped: stoppedTunnels.contains($0.key)))
            })
        }

        for target in targets { runtime.closeRuntime(for: target) }

        var leftovers: [MachineKey: [MachineCredentialItem]] = [:]
        var retained: [MachineKey: [MachineCredentialItem]] = [:]
        for cleanup in planned {
            var failure: String?
            do {
                if let current = try vault.value(of: cleanup.item) {
                    if Self.fingerprint(current) == cleanup.fingerprint {
                        try vault.delete(cleanup.item)
                    } else {
                        // A different value was written meanwhile: keep the newer secret.
                        retained[cleanup.machine, default: []].append(cleanup.item)
                    }
                }
            } catch {
                failure = error.localizedDescription
            }
            if let failure {
                var failed = cleanup
                failed.lastError = failure
                pendingCleanups.removeAll { $0.item == cleanup.item }
                pendingCleanups.append(failed)
                leftovers[cleanup.machine, default: []].append(cleanup.item)
            }
        }
        return MachineDeletionReport(entries: targets.map { target in
            let outcome: MachineDeletionOutcome
            if let pending = leftovers[target.key] { outcome = .deletedCleanupPending(pending) }
            else if let kept = retained[target.key] { outcome = .deletedCredentialRetained(kept) }
            else { outcome = .deleted }
            return .init(target: target, outcome: outcome)
        })
    }

    private static func aborted(
        _ targets: [MachineDeletionTarget],
        failing: MachineKey,
        outcome: MachineDeletionOutcome,
        stopped: Set<MachineKey>
    ) -> MachineDeletionReport {
        MachineDeletionReport(entries: targets.map {
            .init(target: $0, outcome: $0.key == failing ? outcome : .keptBatchAborted(tunnelsStopped: stopped.contains($0.key)))
        })
    }

    /// Retries queued cleanups. Each item is re-validated against live
    /// records and its recorded fingerprint before anything is deleted.
    func retryPendingCleanups(store: any MachineDeletionStore) -> CredentialCleanupRetryReport {
        guard !isRetryingCleanup, !pendingCleanups.isEmpty else { return CredentialCleanupRetryReport() }
        isRetryingCleanup = true
        defer { isRetryingCleanup = false }
        let batch = pendingCleanups
        let release: () -> Void
        do {
            release = try leasing.acquire(batch.flatMap { cleanup -> [String] in
                var keys = [MachineDeletionTarget.leaseKey(for: cleanup.machine)]
                if case .keychain(let account) = cleanup.item { keys.append(account) }
                return keys
            })
        } catch {
            return CredentialCleanupRetryReport(results: batch.map { ($0, .failed(error.localizedDescription)) })
        }
        defer { release() }

        let live: Set<MachineCredentialItem>
        let liveKeys: Set<MachineKey>
        do {
            live = try store.liveCredentialReferences(excluding: [])
            liveKeys = try store.liveMachineKeys()
        } catch {
            // An incomplete snapshot cannot prove a credential is unused.
            return CredentialCleanupRetryReport(results: batch.map { ($0, .unverifiable(error.localizedDescription)) })
        }

        var report = CredentialCleanupRetryReport()
        var remaining: [PendingCredentialCleanup] = []
        for cleanup in batch {
            let outcome: CredentialCleanupRetryOutcome
            if live.contains(cleanup.item) || liveKeys.contains(cleanup.machine) {
                outcome = .protectedInUse
            } else {
                let current: String?
                do {
                    current = try vault.value(of: cleanup.item)
                } catch {
                    current = nil
                    outcome = .unverifiable(error.localizedDescription)
                    report.results.append((cleanup, outcome))
                    var kept = cleanup
                    kept.lastError = error.localizedDescription
                    remaining.append(kept)
                    continue
                }
                if let current {
                    if Self.fingerprint(current) != cleanup.fingerprint {
                        outcome = .protectedReplaced
                    } else {
                        do {
                            try vault.delete(cleanup.item)
                            outcome = .cleaned
                        } catch {
                            outcome = .failed(error.localizedDescription)
                        }
                    }
                } else {
                    outcome = .alreadyAbsent
                }
            }
            if case .failed(let message) = outcome {
                var failed = cleanup
                failed.lastError = message
                remaining.append(failed)
            }
            report.results.append((cleanup, outcome))
        }
        // Keep any cleanup queued by a deletion that finished meanwhile.
        let retried = Set(batch.map(\.id))
        pendingCleanups = remaining + pendingCleanups.filter { !retried.contains($0.id) }
        return report
    }

    /// Drops the queue without touching the Keychain (user chose to keep them).
    func discardPendingCleanups() { pendingCleanups = [] }
}
