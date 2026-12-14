import Foundation
import XCTest
#if canImport(ServerDash)
@testable import ServerDash
#endif

// Pure tests for the deletion engine. Every store is an in-memory double:
// no Keychain, SwiftData container, AppState, tunnel or network is touched.

private enum FixtureError: Error, LocalizedError {
    case stop, save, keychainLocked, read
    var errorDescription: String? { "\(self)" }
}

@MainActor
private final class Ledger {
    var events: [String] = []
}

@MainActor
private final class FakeStore: MachineDeletionStore {
    struct Record { var name: String; var references: Set<MachineCredentialItem> }
    let ledger: Ledger
    var records: [MachineKey: Record] = [:]
    var failSave = false
    var failSnapshot = false

    init(ledger: Ledger) { self.ledger = ledger }

    func liveCredentialReferences(excluding machineIDs: Set<MachineKey>) throws -> Set<MachineCredentialItem> {
        if failSnapshot { throw FixtureError.read }
        return records.filter { !machineIDs.contains($0.key) }.values.reduce(into: Set()) { $0.formUnion($1.references) }
    }

    func liveMachineKeys() throws -> Set<MachineKey> { Set(records.keys) }

    /// Content tokens of live records; a test changes one to model an edit or a re-creation.
    var tokens: [MachineKey: String] = [:]

    func verifyUnchanged(_ targets: [MachineDeletionTarget]) throws {
        for target in targets where records[target.key] == nil || (tokens[target.key] ?? "") != target.contentToken {
            throw MachineDeletionStaleTargetError(machine: target.key, name: target.name)
        }
    }

    var onCommit: (() -> Void)?

    func commitDeletion(of targets: [MachineDeletionTarget]) throws {
        if failSave { ledger.events.append("save-failed"); throw FixtureError.save }
        for target in targets { records[target.key] = nil }
        onCommit?()
        ledger.events.append("commit:" + targets.map(\.name).joined(separator: ","))
    }
}

@MainActor
private final class FakeRuntime: MachineDeletionRuntime {
    let ledger: Ledger
    var stopFailures: Set<UUID> = []
    var gates: [CheckedContinuation<Void, Never>] = []
    var holdStops = false
    /// Runs inside each stop, modelling an editor saving while tunnels stop.
    var onStop: (() -> Void)?

    func releaseStops() {
        holdStops = false
        let pending = gates
        gates = []
        pending.forEach { $0.resume() }
    }

    init(ledger: Ledger) { self.ledger = ledger }

    func stopPortForwards(ruleIDs: [UUID], serverID: UUID) async throws {
        if holdStops { await withCheckedContinuation { gates.append($0) } }
        onStop?()
        if stopFailures.contains(serverID) { ledger.events.append("stop-failed"); throw FixtureError.stop }
        ledger.events.append("stop")
    }

    func closeRuntime(for target: MachineDeletionTarget) { ledger.events.append("close:\(target.name)") }

    var deleting: Set<UUID> = []
    /// Hosts whose tunnel restarts after the stop (a late authorization).
    var restartedAfterStop: Set<UUID> = []
    func beginDeletion(of ids: [UUID]) { deleting.formUnion(ids) }
    func endDeletion(of ids: [UUID]) { deleting.subtract(ids) }
    func verifyStopped(ruleIDs: [UUID], serverID: UUID) async throws {
        if restartedAfterStop.contains(serverID) { throw FixtureError.stop }
    }
}

@MainActor
private final class FakeVault: MachineCredentialVault {
    let ledger: Ledger
    var values: [MachineCredentialItem: String] = [:]
    var failingDeletes: Set<MachineCredentialItem> = []
    var failingReads: Set<MachineCredentialItem> = []
    /// In-app write revisions; tests bump these to model an editor saving.
    var revisions: [MachineCredentialItem: UInt64] = [:]

    init(ledger: Ledger) { self.ledger = ledger }

    nonisolated func revision(of item: MachineCredentialItem) -> UInt64 {
        MainActor.assumeIsolated { revisions[item, default: 0] }
    }

    nonisolated func value(of item: MachineCredentialItem) throws -> String? {
        try MainActor.assumeIsolated {
            if failingReads.contains(item) { throw FixtureError.read }
            return values[item]
        }
    }

    nonisolated func delete(_ item: MachineCredentialItem) throws {
        try MainActor.assumeIsolated {
            if failingDeletes.contains(item) { ledger.events.append("delete-failed:\(item.label)"); throw FixtureError.keychainLocked }
            values[item] = nil
            ledger.events.append("delete:\(item.label)")
        }
    }
}

private final class FakeLeasing: MachineDeletionLeasing, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: Set<String> = []

    var held: Set<String> {
        get { lock.withLock { keys } }
        set { lock.withLock { keys = newValue } }
    }

    func acquire(_ requested: [String]) throws -> () -> Void {
        let wanted = Set(requested)
        try lock.withLock {
            guard keys.isDisjoint(with: wanted) else { throw FixtureError.keychainLocked }
            keys.formUnion(wanted)
        }
        return { [self] in lock.withLock { keys.subtract(wanted) } }
    }
}

@MainActor
final class MachineDeletionTests: XCTestCase {
    private var ledger: Ledger!
    private var store: FakeStore!
    private var runtime: FakeRuntime!
    private var vault: FakeVault!
    private var leasing: FakeLeasing!
    private var engine: MachineDeletionCoordinator!

    override func setUp() async throws {
        ledger = Ledger()
        store = FakeStore(ledger: ledger)
        runtime = FakeRuntime(ledger: ledger)
        vault = FakeVault(ledger: ledger)
        leasing = FakeLeasing()
        engine = MachineDeletionCoordinator(vault: vault, leasing: leasing)
    }

    private func password(_ id: UUID) -> MachineCredentialItem { .keychain(account: id.uuidString) }
    private func passphrase(_ id: UUID) -> MachineCredentialItem { .keychain(account: "passphrase.\(id.uuidString)") }

    /// Adds an SSH host that owns a password, a passphrase and optionally a proxy secret.
    private func ssh(_ name: String, proxy: String? = nil, rules: Int = 1) -> MachineDeletionTarget {
        let id = UUID()
        var owned = [password(id), passphrase(id)]
        if let proxy { owned.append(.keychain(account: proxy)) }
        for item in owned { vault.values[item] = "\(name)-secret-\(item.label)" }
        store.records[MachineKey(kind: .ssh, id: id)] = .init(name: name, references: Set(owned))
        return MachineDeletionTarget(id: id, kind: .ssh, name: name,
                                     portForwardRuleIDs: (0..<rules).map { _ in UUID() },
                                     ownedCredentials: owned,
                                     coordinationKeys: ["connection-model.server.\(id.uuidString)", id.uuidString])
    }

    private func rdp(_ name: String, credential: UUID = UUID()) -> MachineDeletionTarget {
        let id = UUID()
        vault.values[.rdp(credential)] = "\(name)-rdp"
        store.records[MachineKey(kind: .rdp, id: id)] = .init(name: name, references: [.rdp(credential)])
        return MachineDeletionTarget(id: id, kind: .rdp, name: name, ownedCredentials: [.rdp(credential)])
    }

    private func plain(_ name: String, kind: MachineDeletionKind) -> MachineDeletionTarget {
        let id = UUID()
        store.records[MachineKey(kind: kind, id: id)] = .init(name: name, references: [])
        return MachineDeletionTarget(id: id, kind: kind, name: name)
    }

    func testSingleHostIsSavedBeforeAnyCredentialIsDeleted() async {
        let a = ssh("A")
        let report = await engine.delete([a], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.map(\.outcome), [.deleted])
        XCTAssertEqual(ledger.events, ["stop", "commit:A", "close:A", "delete:SSH 密码", "delete:私钥口令"])
        XCTAssertNil(store.records[a.key])
        XCTAssertNil(vault.values[password(a.id)])
        XCTAssertTrue(engine.pendingCleanups.isEmpty)
        XCTAssertTrue(report.isCompleteSuccess)
    }

    func testPasswordReplacedAfterConfirmationKeepsTheBatchBeforeStoppingAnyTunnel() async {
        // The confirmation captured revision 0; an editor then saved a new
        // password for A without changing any record field.
        let a = ssh("A"), r = rdp("R")
        vault.revisions[password(a.id)] = 1
        vault.values[password(a.id)] = "new password"
        let report = await engine.delete([a, r], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.map(\.outcome), [
            .keptPreflightFailed("“A”在确认删除后已被删除、重建、修改或更换了凭据，未删除任何内容。请刷新后重新选择"),
            .keptBatchAborted(tunnelsStopped: false)
        ])
        XCTAssertTrue(ledger.events.isEmpty, "no tunnel stopped, nothing committed or deleted")
        XCTAssertEqual(vault.values[password(a.id)], "new password")
        XCTAssertNotNil(store.records[a.key])
        XCTAssertNotNil(store.records[r.key])
    }

    func testRevisionCapturedAtConfirmationStillDeletesNormally() async {
        let a = ssh("A")
        vault.revisions[password(a.id)] = 3
        var confirmed = a
        confirmed.credentialRevisions = [password(a.id): 3]
        let report = await engine.delete([confirmed], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.map(\.outcome), [.deleted])
    }

    func testRecordEditedBeforeExecutionIsRejectedBeforeAnyTunnelStops() async {
        let a = ssh("A"), v = plain("V", kind: .vnc)
        store.tokens[v.key] = "edited address"
        let report = await engine.delete([a, v], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.map(\.outcome).last, .keptPreflightFailed(
            "“V”在确认删除后已被删除、重建、修改或更换了凭据，未删除任何内容。请刷新后重新选择"))
        XCTAssertEqual(report.entries.first?.outcome, .keptBatchAborted(tunnelsStopped: false))
        XCTAssertTrue(ledger.events.isEmpty)
    }

    func testPasswordReplacedWhileTunnelsStopKeepsTheBatch() async {
        let a = ssh("A"), b = ssh("B")
        let vault = self.vault!, account = password(b.id)
        runtime.onStop = { vault.revisions[account] = 1; vault.values[account] = "new" }
        let report = await engine.delete([a, b], store: store, runtime: runtime)
        XCTAssertTrue(report.deletedKeys.isEmpty)
        XCTAssertFalse(ledger.events.contains { $0.hasPrefix("commit") })
        XCTAssertEqual(vault.values[account], "new")
    }

    func testSecondHostTunnelFailureKeepsTheWholeBatchAndEveryCredential() async {
        let a = ssh("A"), b = ssh("B"), c = ssh("C")
        let before = vault.values
        runtime.stopFailures = [b.id]
        let report = await engine.delete([a, b, c], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.map(\.outcome), [
            .keptBatchAborted(tunnelsStopped: true), .keptTunnelStopFailed("stop"), .keptBatchAborted(tunnelsStopped: false)
        ])
        XCTAssertTrue(report.deletedKeys.isEmpty)
        XCTAssertEqual(Set(store.records.keys), [a.key, b.key, c.key], "nothing is committed")
        XCTAssertEqual(vault.values, before, "no credential is touched")
        XCTAssertFalse(ledger.events.contains { $0.hasPrefix("close:") || $0.hasPrefix("commit") })
        XCTAssertTrue(report.details.contains("B：端口转发未能停止"))
        XCTAssertTrue(report.details.contains("A：因同批其他主机预检失败而未删除，凭据已保留。端口转发已停止"))
        XCTAssertEqual(report.summary, "3 台未删除。")
    }

    func testUnreadableCredentialKeepsTheWholeBatch() async {
        let a = ssh("A"), b = ssh("B")
        let before = vault.values
        vault.failingReads = [password(b.id)]
        let report = await engine.delete([a, b], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.map(\.outcome), [
            .keptBatchAborted(tunnelsStopped: true), .keptPreflightFailed("SSH 密码：read")
        ])
        XCTAssertEqual(vault.values, before)
        XCTAssertEqual(Set(store.records.keys), [a.key, b.key])
    }

    func testIncompleteReferenceSnapshotKeepsTheWholeBatch() async {
        let a = ssh("A")
        let before = vault.values
        store.failSnapshot = true
        let report = await engine.delete([a], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.map(\.outcome), [.keptPreflightFailed("read")])
        XCTAssertEqual(vault.values, before)
        XCTAssertNotNil(store.records[a.key])
    }

    func testSaveFailureDeletesNothingAndKeepsEveryCredential() async {
        let a = ssh("A", proxy: "proxy.a"), r = rdp("R")
        let before = vault.values
        store.failSave = true
        let report = await engine.delete([a, r], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.map(\.outcome), [
            .keptSaveFailed(message: "save", tunnelsStopped: true),
            .keptSaveFailed(message: "save", tunnelsStopped: false)
        ])
        XCTAssertEqual(vault.values, before, "no irreversible deletion before a successful save")
        XCTAssertEqual(Set(store.records.keys), [a.key, r.key])
        XCTAssertFalse(ledger.events.contains { $0.hasPrefix("close:") || $0.hasPrefix("delete") })
        XCTAssertTrue(engine.pendingCleanups.isEmpty, "nothing queued for a later save to commit")
        XCTAssertTrue(report.details.contains("端口转发已停止，可在主机详情中重新启动"))
    }

    func testCleanupFailureAfterSaveIsVisibleAndCanBeRetried() async {
        let a = ssh("A")
        vault.failingDeletes = [password(a.id)]
        let report = await engine.delete([a], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.map(\.outcome), [.deletedCleanupPending([password(a.id)])])
        XCTAssertNil(store.records[a.key])
        XCTAssertEqual(engine.pendingCleanups.map(\.item), [password(a.id)])
        XCTAssertEqual(engine.pendingCleanups.first?.lastError, "keychainLocked")
        XCTAssertTrue(report.summary.contains("1 项本机凭据待清理"))

        let failedAgain = engine.retryPendingCleanups(store: store)
        XCTAssertEqual(failedAgain.results.map(\.1), [.failed("keychainLocked")])
        XCTAssertEqual(engine.pendingCleanups.count, 1, "a failed retry stays queued")

        vault.failingDeletes = []
        let retry = engine.retryPendingCleanups(store: store)
        XCTAssertEqual(retry.results.map(\.1), [.cleaned])
        XCTAssertNil(vault.values[password(a.id)])
        XCTAssertTrue(engine.pendingCleanups.isEmpty)
        XCTAssertEqual(retry.summary, "已清理 1 项凭据。")
    }

    func testRetryLeavesAReimportedHostWithTheSameIdentifierAlone() async {
        let a = ssh("A")
        vault.failingDeletes = [password(a.id)]
        _ = await engine.delete([a], store: store, runtime: runtime)
        // The host is imported again with the same ID and a fresh password.
        store.records[a.key] = .init(name: "A again", references: [password(a.id)])
        vault.values[password(a.id)] = "new password"
        vault.failingDeletes = []
        let retry = engine.retryPendingCleanups(store: store)
        XCTAssertEqual(retry.results.map(\.1), [.protectedInUse])
        XCTAssertEqual(vault.values[password(a.id)], "new password")
        XCTAssertTrue(engine.pendingCleanups.isEmpty)
    }

    func testRetryLeavesAReplacedCredentialAlone() async {
        let a = ssh("A")
        vault.failingDeletes = [password(a.id)]
        _ = await engine.delete([a], store: store, runtime: runtime)
        vault.values[password(a.id)] = "replaced by another tool"
        vault.failingDeletes = []
        let retry = engine.retryPendingCleanups(store: store)
        XCTAssertEqual(retry.results.map(\.1), [.protectedReplaced])
        XCTAssertEqual(vault.values[password(a.id)], "replaced by another tool")
    }

    func testSharedProxyRDPAndHopCredentialsSurvive() async {
        let shared = "proxy.shared"
        let a = ssh("A", proxy: shared)
        let sharedRDP = UUID()
        let r = rdp("R", credential: sharedRDP)
        // Surviving records: a route that reuses the proxy secret, an RDP
        // record with the same credential, and a hop that uses A's password.
        store.records[MachineKey(kind: .ssh, id: UUID())] = .init(name: "Other", references: [.keychain(account: shared), .rdp(sharedRDP),
                                                                  password(a.id)])
        let report = await engine.delete([a, r], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.map(\.outcome), [.deleted, .deleted])
        XCTAssertEqual(vault.values[.keychain(account: shared)], "A-secret-代理凭据")
        XCTAssertEqual(vault.values[.rdp(sharedRDP)], "R-rdp")
        XCTAssertEqual(vault.values[password(a.id)], "A-secret-SSH 密码")
        XCTAssertNil(vault.values[passphrase(a.id)], "A's own passphrase is still cleaned")
    }

    func testCredentialSharedInsideTheBatchIsDeletedOnce() async {
        let a = ssh("A", proxy: "proxy.shared"), b = ssh("B", proxy: "proxy.shared")
        let report = await engine.delete([a, b], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.map(\.outcome), [.deleted, .deleted])
        XCTAssertEqual(ledger.events.filter { $0 == "delete:代理凭据" }.count, 1)
    }

    func testBusyEditorLeaseRejectsBeforeAnySideEffect() async {
        let a = ssh("A")
        leasing.held = [a.id.uuidString]
        let report = await engine.delete([a], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.map(\.outcome), [.rejectedBusy("keychainLocked")])
        XCTAssertTrue(ledger.events.isEmpty)
        XCTAssertNotNil(store.records[a.key])
    }

    func testConcurrentSecondDeletionOfTheSameHostIsRejected() async throws {
        let a = ssh("A")
        runtime.holdStops = true
        let first = Task { await engine.delete([a], store: store, runtime: runtime) }
        for _ in 0..<200 where runtime.gates.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(runtime.gates.count, 1)
        let secondTask = Task { await engine.delete([a, a], store: store, runtime: runtime) }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(runtime.gates.count, 1, "the second deletion must not reach the tunnel stop")
        runtime.releaseStops()
        let second = await secondTask.value
        XCTAssertEqual(second.entries.count, 1, "duplicates collapse")
        if case .rejectedBusy = second.entries[0].outcome {} else { XCTFail("expected busy rejection") }
        let report = await first.value
        XCTAssertEqual(report.entries.map(\.outcome), [.deleted])
        XCTAssertEqual(ledger.events.filter { $0.hasPrefix("commit") }, ["commit:A"])
        XCTAssertTrue(leasing.held.isEmpty, "leases are released")
    }

    func testMixedProtocolBatchClosesRuntimeOnlyAfterSave() async {
        let s = ssh("S", rules: 0), r = rdp("R"), v = plain("V", kind: .vnc), c = plain("C", kind: .serial)
        let report = await engine.delete([s, r, v, c], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.map(\.outcome), [.deleted, .deleted, .deleted, .deleted])
        let commit = ledger.events.firstIndex(of: "commit:S,R,V,C")
        XCTAssertNotNil(commit)
        for name in ["S", "R", "V", "C"] {
            XCTAssertGreaterThan(ledger.events.firstIndex(of: "close:\(name)") ?? -1, commit ?? .max)
        }
        XCTAssertNil(vault.values[.rdp(r.ownedCredentials[0].rdpID!)])
    }

    func testReadFailureAfterSaveNeverDeletesBlindlyIncludingALaterValue() async {
        let a = ssh("A")
        // Readable during preflight, then both reads and deletes fail after the save.
        vault.failingDeletes = [password(a.id)]
        let report = await engine.delete([a], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.map(\.outcome), [.deletedCleanupPending([password(a.id)])])
        vault.failingReads = [password(a.id)]
        XCTAssertEqual(engine.retryPendingCleanups(store: store).results.map(\.1), [.unverifiable("read")])
        XCTAssertEqual(engine.pendingCleanups.count, 1, "kept for an informed retry")
        // Another writer stores a new value under the same account, reads recover.
        vault.failingReads = []
        vault.failingDeletes = []
        vault.values[password(a.id)] = "written later"
        XCTAssertEqual(engine.retryPendingCleanups(store: store).results.map(\.1), [.protectedReplaced])
        XCTAssertEqual(vault.values[password(a.id)], "written later")
    }

    func testLateReplacementBetweenSaveAndCleanupIsKept() async {
        let a = ssh("A")
        // The store's commit simulates another tool writing a new value right after the save.
        let account = password(a.id)
        let vault = self.vault!
        store.onCommit = { vault.values[account] = "replaced after save" }
        let report = await engine.delete([a], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.map(\.outcome), [.deletedCredentialRetained([account])])
        XCTAssertEqual(vault.values[account], "replaced after save")
    }

    func testRecordEditedOrRecreatedWhileTunnelsStopKeepsTheBatch() async {
        let a = ssh("A"), r = rdp("R")
        runtime.holdStops = true
        let task = Task { await engine.delete([a, r], store: store, runtime: runtime) }
        for _ in 0..<200 where runtime.gates.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
        // While A's tunnels stop, R's password is changed in its editor.
        let newCredential = UUID()
        store.records[r.key] = .init(name: "R", references: [.rdp(newCredential)])
        store.tokens[r.key] = "edited"
        vault.values[.rdp(newCredential)] = "new rdp password"
        let before = vault.values
        runtime.releaseStops()
        let report = await task.value
        XCTAssertEqual(report.entries.map(\.outcome), [
            .keptBatchAborted(tunnelsStopped: true),
            .keptPreflightFailed("“R”在确认删除后已被删除、重建、修改或更换了凭据，未删除任何内容。请刷新后重新选择")
        ])
        XCTAssertEqual(vault.values, before)
        XCTAssertNotNil(store.records[a.key])
        XCTAssertTrue(engine.pendingCleanups.isEmpty)
    }

    func testTunnelRestartedByALateAuthorizationKeepsTheBatch() async {
        let a = ssh("A"), b = ssh("B")
        let before = vault.values
        runtime.restartedAfterStop = [a.id]
        let report = await engine.delete([a, b], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.map(\.outcome), [
            .keptTunnelStopFailed("stop"), .keptBatchAborted(tunnelsStopped: true)
        ])
        XCTAssertEqual(vault.values, before)
        XCTAssertTrue(runtime.deleting.isEmpty, "deletion marks are released")
    }

    func testDeletionMarksAreHeldOnlyWhileDeleting() async throws {
        let a = ssh("A")
        runtime.holdStops = true
        let task = Task { await engine.delete([a], store: store, runtime: runtime) }
        for _ in 0..<200 where runtime.gates.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(runtime.deleting, [a.id])
        runtime.releaseStops()
        _ = await task.value
        XCTAssertTrue(runtime.deleting.isEmpty)
    }

    func testSameUUIDAcrossProtocolsIsThreeMachinesAndProtectsTheSurvivorsHop() async {
        let shared = UUID()
        // Survivor: an SSH host with the same UUID whose jump hop uses B's password.
        let b = ssh("B")
        store.records[MachineKey(kind: .ssh, id: shared)] = .init(name: "Survivor", references: [password(b.id)])
        let r = MachineDeletionTarget(id: shared, kind: .rdp, name: "R")
        let v = MachineDeletionTarget(id: shared, kind: .vnc, name: "V")
        store.records[r.key] = .init(name: "R", references: [])
        store.records[v.key] = .init(name: "V", references: [])
        let report = await engine.delete([b, r, v], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.count, 3, "protocol and UUID together identify a machine")
        XCTAssertEqual(report.deletedKeys, [b.key, r.key, v.key])
        XCTAssertNotNil(store.records[MachineKey(kind: .ssh, id: shared)])
        XCTAssertEqual(vault.values[password(b.id)], "B-secret-SSH 密码", "the surviving hop still uses it")
        XCTAssertEqual(ledger.events.filter { $0.hasPrefix("close:") }, ["close:B", "close:R", "close:V"])
    }

    func testCredentialChangedAfterSaveIsReportedAsRetainedNotCompleteSuccess() async {
        let a = ssh("A")
        let account = password(a.id)
        let vault = self.vault!
        store.onCommit = { vault.values[account] = "changed" }
        let report = await engine.delete([a], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.map(\.outcome), [.deletedCredentialRetained([account])])
        XCTAssertFalse(report.isCompleteSuccess)
        XCTAssertTrue(report.summary.contains("1 项凭据已被更改而保留"))
    }

    func testSameIdentifierInDifferentServicesIsNotConfused() async {
        let shared = UUID()
        // An RDP record whose credential ID equals an SSH host's ID.
        let r = rdp("R", credential: shared)
        let sshID = shared
        vault.values[.keychain(account: sshID.uuidString)] = "ssh password of a surviving host"
        store.records[MachineKey(kind: .ssh, id: sshID)] = .init(name: "Survivor", references: [.keychain(account: sshID.uuidString)])
        let report = await engine.delete([r], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.map(\.outcome), [.deleted])
        XCTAssertNil(vault.values[.rdp(shared)])
        XCTAssertEqual(vault.values[.keychain(account: sshID.uuidString)], "ssh password of a surviving host")
    }

    func testSnapshotFailureDuringRetryKeepsEverything() async {
        let a = ssh("A")
        vault.failingDeletes = [password(a.id)]
        _ = await engine.delete([a], store: store, runtime: runtime)
        vault.failingDeletes = []
        store.failSnapshot = true
        XCTAssertEqual(engine.retryPendingCleanups(store: store).results.map(\.1), [.unverifiable("read")])
        XCTAssertNotNil(vault.values[password(a.id)])
        XCTAssertEqual(engine.pendingCleanups.count, 1)
    }

    func testAbsentCredentialsAreNotQueued() async {
        let a = ssh("A")
        vault.values = [:]
        let report = await engine.delete([a], store: store, runtime: runtime)
        XCTAssertEqual(report.entries.map(\.outcome), [.deleted])
        XCTAssertFalse(ledger.events.contains { $0.hasPrefix("delete") })
    }
}

private extension MachineCredentialItem {
    var rdpID: UUID? { if case .rdp(let id) = self { id } else { nil } }
}
