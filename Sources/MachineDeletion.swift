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
//   2. Stop each SSH host's tunnels. A host whose tunnels do not stop is kept,
//      untouched, and reported; the rest continue.
//   3. Fingerprint the credentials each remaining target owns, skipping any
//      credential a surviving record still references.
//   4. Commit all remaining record deletions in one isolated save. On failure
//      nothing is deleted and no credential is touched.
//   5. Only after a successful save: close runtime state, then delete the
//      fingerprinted credentials. Failures become visible pending cleanups
//      that can be retried; a retry never deletes a credential that a live
//      record references again or whose value has been replaced.

enum MachineDeletionKind: String, Hashable, Sendable {
    case ssh = "SSH", rdp = "RDP", vnc = "VNC", serial = "SERIAL"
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

    static func leaseKey(for id: UUID) -> String { "machine-deletion.\(id.uuidString)" }
}

enum MachineDeletionOutcome: Equatable, Sendable {
    /// Record and every owned credential that needed cleanup are gone.
    case deleted
    /// Record deleted; these credentials still exist and are queued for retry.
    case deletedCleanupPending([MachineCredentialItem])
    /// Nothing changed for this machine because its tunnels did not stop.
    case keptTunnelStopFailed(String)
    /// The database save failed; record and credentials are intact.
    case keptSaveFailed(message: String, tunnelsStopped: Bool)
    /// Another editor, test or deletion holds this machine.
    case rejectedBusy(String)

    var isDeleted: Bool {
        switch self {
        case .deleted, .deletedCleanupPending: true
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

    var deletedIDs: Set<UUID> { Set(entries.filter { $0.outcome.isDeleted }.map(\.target.id)) }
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
        let deleted = deletedIDs.count
        var parts: [String] = []
        if deleted > 0 { parts.append("已删除 \(deleted) 台主机") }
        if keptCount > 0 { parts.append("\(keptCount) 台未删除") }
        if pendingCredentialCount > 0 { parts.append("\(pendingCredentialCount) 项本机凭据待清理") }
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
                return "\(name)：配置已删除，但\(labels)清理失败，可在机器页重试清理。"
            case .keptTunnelStopFailed(let message):
                return "\(name)：端口转发未能停止（\(message)），主机及凭据均已保留。"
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
    let machineID: UUID
    let machineName: String
    let item: MachineCredentialItem
    /// SHA-256 of the value seen before the save; nil when it was unreadable.
    let fingerprint: Data?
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
        if failed > 0 { parts.append("\(failed) 项仍清理失败") }
        return parts.isEmpty ? "没有待清理的凭据。" : parts.joined(separator: "，") + "。"
    }
}

/// Database side: reads references and commits record deletions atomically.
@MainActor
protocol MachineDeletionStore {
    /// Every credential referenced by a live record outside `excluding`,
    /// including shared identities, keys, routes, hops and RDP records.
    func liveCredentialReferences(excluding machineIDs: Set<UUID>) throws -> Set<MachineCredentialItem>
    /// Identifiers of every live machine record.
    func liveMachineIDs() throws -> Set<UUID>
    /// Deletes the targets and their dependent rows in one save. Must leave
    /// no pending change behind when it throws.
    func commitDeletion(of targets: [MachineDeletionTarget]) throws
}

/// Runtime side: tunnels, sessions, tabs and monitoring.
@MainActor
protocol MachineDeletionRuntime {
    func stopPortForwards(ruleIDs: [UUID], serverID: UUID) async throws
    /// Called only after the deletion has been saved.
    func closeRuntime(for target: MachineDeletionTarget)
}

/// Keychain side.
protocol MachineCredentialVault {
    /// Current value of the credential, nil when absent.
    func value(of item: MachineCredentialItem) throws -> String?
    func delete(_ item: MachineCredentialItem) throws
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

    static func fingerprint(_ value: String) -> Data {
        Data(SHA256.hash(data: Data(value.utf8)))
    }

    func delete(
        _ requested: [MachineDeletionTarget],
        store: any MachineDeletionStore,
        runtime: any MachineDeletionRuntime
    ) async -> MachineDeletionReport {
        var seen = Set<UUID>()
        let targets = requested.filter { seen.insert($0.id).inserted }
        guard !targets.isEmpty else { return MachineDeletionReport() }

        let release: () -> Void
        do {
            release = try leasing.acquire(targets.flatMap { $0.coordinationKeys + [MachineDeletionTarget.leaseKey(for: $0.id)] })
        } catch {
            return MachineDeletionReport(entries: targets.map {
                .init(target: $0, outcome: .rejectedBusy(error.localizedDescription))
            })
        }
        defer { release() }

        var outcomes: [UUID: MachineDeletionOutcome] = [:]
        var ready: [MachineDeletionTarget] = []
        for target in targets {
            if target.kind == .ssh {
                do {
                    try await runtime.stopPortForwards(ruleIDs: target.portForwardRuleIDs, serverID: target.id)
                } catch {
                    outcomes[target.id] = .keptTunnelStopFailed(error.localizedDescription)
                    continue
                }
            }
            ready.append(target)
        }

        var planned: [PendingCredentialCleanup] = []
        if !ready.isEmpty {
            do {
                let live = try store.liveCredentialReferences(excluding: Set(ready.map(\.id)))
                var claimed = Set<MachineCredentialItem>()
                for target in ready {
                    for item in target.ownedCredentials where !live.contains(item) && claimed.insert(item).inserted {
                        let fingerprint: Data?
                        do {
                            guard let value = try vault.value(of: item) else { continue }
                            fingerprint = Self.fingerprint(value)
                        } catch {
                            fingerprint = nil
                        }
                        planned.append(PendingCredentialCleanup(
                            id: UUID(), machineID: target.id, machineName: target.name,
                            item: item, fingerprint: fingerprint, lastError: ""
                        ))
                    }
                }
                try store.commitDeletion(of: ready)
            } catch {
                for target in ready {
                    outcomes[target.id] = .keptSaveFailed(
                        message: error.localizedDescription,
                        tunnelsStopped: target.kind == .ssh && !target.portForwardRuleIDs.isEmpty
                    )
                }
                ready = []
                planned = []
            }
        }

        for target in ready { runtime.closeRuntime(for: target) }

        var leftovers: [UUID: [MachineCredentialItem]] = [:]
        for cleanup in planned {
            do {
                if let fingerprint = cleanup.fingerprint,
                   let current = try vault.value(of: cleanup.item),
                   Self.fingerprint(current) != fingerprint {
                    continue // replaced while deleting: keep the newer secret
                }
                try vault.delete(cleanup.item)
            } catch {
                var failed = cleanup
                failed.lastError = error.localizedDescription
                pendingCleanups.removeAll { $0.item == cleanup.item }
                pendingCleanups.append(failed)
                leftovers[cleanup.machineID, default: []].append(cleanup.item)
            }
        }
        for target in ready {
            outcomes[target.id] = leftovers[target.id].map { .deletedCleanupPending($0) } ?? .deleted
        }
        return MachineDeletionReport(entries: targets.map { .init(target: $0, outcome: outcomes[$0.id]!) })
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
                var keys = [MachineDeletionTarget.leaseKey(for: cleanup.machineID)]
                if case .keychain(let account) = cleanup.item { keys.append(account) }
                return keys
            })
        } catch {
            return CredentialCleanupRetryReport(results: batch.map { ($0, .failed(error.localizedDescription)) })
        }
        defer { release() }

        let live: Set<MachineCredentialItem>
        let liveIDs: Set<UUID>
        do {
            live = try store.liveCredentialReferences(excluding: [])
            liveIDs = try store.liveMachineIDs()
        } catch {
            return CredentialCleanupRetryReport(results: batch.map { ($0, .failed(error.localizedDescription)) })
        }

        var report = CredentialCleanupRetryReport()
        var remaining: [PendingCredentialCleanup] = []
        for cleanup in batch {
            let outcome: CredentialCleanupRetryOutcome
            if live.contains(cleanup.item) || liveIDs.contains(cleanup.machineID) {
                outcome = .protectedInUse
            } else {
                do {
                    if let current = try vault.value(of: cleanup.item) {
                        if let fingerprint = cleanup.fingerprint, Self.fingerprint(current) != fingerprint {
                            outcome = .protectedReplaced
                        } else {
                            try vault.delete(cleanup.item)
                            outcome = .cleaned
                        }
                    } else {
                        outcome = .alreadyAbsent
                    }
                } catch {
                    outcome = .failed(error.localizedDescription)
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
