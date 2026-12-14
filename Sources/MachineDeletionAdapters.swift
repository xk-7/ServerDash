import Foundation
import SwiftData

// Production bindings for MachineDeletionCoordinator. Tests replace each of
// these with in-memory doubles; none of them is used by the test suites.

struct KeychainMachineCredentialVault: MachineCredentialVault {
    func value(of item: MachineCredentialItem) throws -> String? {
        switch item {
        case .keychain(let account): try KeychainService.secret(account: account)
        case .rdp(let id): try RDPCredentials.read(id)
        }
    }

    func delete(_ item: MachineCredentialItem) throws {
        switch item {
        case .keychain(let account): try KeychainService.deleteSecret(account: account)
        case .rdp(let id): try RDPCredentials.delete(id)
        }
    }
}

struct EditorLeaseMachineDeletionLeasing: MachineDeletionLeasing {
    func acquire(_ keys: [String]) throws -> () -> Void {
        try KeychainMutationTransaction.acquireExclusiveLease(keys)
    }
}

extension MachineDeletionCoordinator {
    /// One queue per process so every entry point shows the same pending cleanups.
    static let shared = MachineDeletionCoordinator(
        vault: KeychainMachineCredentialVault(),
        leasing: EditorLeaseMachineDeletionLeasing()
    )
}

enum MachineDeletionCoordination {
    static func rdpRecord(_ id: UUID) -> String { "connection-model.rdp.\(id.uuidString)" }
    static func vncRecord(_ id: UUID) -> String { "connection-model.vnc.\(id.uuidString)" }
    static func serialRecord(_ id: UUID) -> String { "connection-model.serial.\(id.uuidString)" }
}

extension MachineDeletionTarget {
    /// Captures what an SSH host owns from the live model. Shared identities,
    /// imported keys and hop credentials are references, never owned.
    @MainActor
    static func ssh(_ server: ServerRecord, context: ModelContext) throws -> MachineDeletionTarget {
        let id = server.id
        let rules = try context.fetch(FetchDescriptor<PortForwardRuleRecord>()).filter { $0.serverID == id }
        let routes = try context.fetch(FetchDescriptor<ConnectionRouteRecord>()).filter { $0.serverID == id }
        let passphrase = KeychainService.passphraseAccount(for: id)
        var owned: [MachineCredentialItem] = [.keychain(account: id.uuidString), .keychain(account: passphrase)]
        owned += routes.compactMap { $0.route?.proxy?.secretAccount }.filter { !$0.isEmpty }.map { .keychain(account: $0) }
        return MachineDeletionTarget(
            id: id, kind: .ssh, name: server.displayName,
            portForwardRuleIDs: rules.map(\.id),
            ownedCredentials: owned,
            coordinationKeys: [
                ConnectionConfigurationCoordination.serverRecord(id),
                ConnectionConfigurationCoordination.routeRecords(for: id),
                id.uuidString,
                passphrase
            ] + owned.compactMap { if case .keychain(let account) = $0 { account } else { nil } }
        )
    }

    static func rdp(_ record: RDPConnectionRecord) -> MachineDeletionTarget {
        MachineDeletionTarget(
            id: record.id, kind: .rdp, name: record.displayName,
            ownedCredentials: record.credentialReference.map { [.rdp($0)] } ?? [],
            coordinationKeys: [MachineDeletionCoordination.rdpRecord(record.id)]
        )
    }

    static func vnc(_ record: VNCConnectionRecord) -> MachineDeletionTarget {
        MachineDeletionTarget(id: record.id, kind: .vnc, name: record.displayName,
                              coordinationKeys: [MachineDeletionCoordination.vncRecord(record.id)])
    }

    static func serial(_ record: SerialConnectionRecord) -> MachineDeletionTarget {
        MachineDeletionTarget(id: record.id, kind: .serial, name: record.displayName,
                              coordinationKeys: [MachineDeletionCoordination.serialRecord(record.id)])
    }
}

/// Deletes in a private, non-autosaving context. A failed save is simply
/// discarded, so the shared main context never holds pending deletions that
/// a later, unrelated save could commit, and other editors' unsaved changes
/// are never rolled back.
@MainActor
struct SwiftDataMachineDeletionStore: MachineDeletionStore {
    let container: ModelContainer
    /// Test seam for save failures; production saves the private context.
    var save: (ModelContext) throws -> Void = { try $0.save() }

    func liveCredentialReferences(excluding machineIDs: Set<UUID>) throws -> Set<MachineCredentialItem> {
        let context = ModelContext(container)
        var references = Set<MachineCredentialItem>()
        func account(_ value: String) { references.insert(.keychain(account: value)) }
        for server in try context.fetch(FetchDescriptor<ServerRecord>()) where !machineIDs.contains(server.id) {
            account(server.id.uuidString)
            account(KeychainService.passphraseAccount(for: server.id))
            if let identityID = server.identityID { account(identityID.uuidString) }
        }
        for identity in try context.fetch(FetchDescriptor<IdentityRecord>()) {
            account(identity.id.uuidString)
        }
        for key in try context.fetch(FetchDescriptor<SSHKeyRecord>()) {
            account(KeychainService.importedKeyAccount(for: key.id))
            account(KeychainService.passphraseAccount(for: key.id))
        }
        for record in try context.fetch(FetchDescriptor<ConnectionRouteRecord>()) {
            if let serverID = record.serverID, machineIDs.contains(serverID) { continue }
            guard let route = record.route else { continue }
            if let secret = route.proxy?.secretAccount, !secret.isEmpty { account(secret) }
            for hop in route.hops {
                switch hop.credential {
                case .password(let accountID):
                    account(accountID.uuidString)
                case .importedPrivateKey(let keyID, _):
                    account(KeychainService.importedKeyAccount(for: keyID))
                    account(KeychainService.passphraseAccount(for: keyID))
                case .sshAgent, .externalPrivateKey:
                    break
                }
            }
        }
        for record in try context.fetch(FetchDescriptor<RDPConnectionRecord>()) where !machineIDs.contains(record.id) {
            if let credential = record.credentialReference { references.insert(.rdp(credential)) }
        }
        return references
    }

    func liveMachineIDs() throws -> Set<UUID> {
        let context = ModelContext(container)
        var ids = Set(try context.fetch(FetchDescriptor<ServerRecord>()).map(\.id))
        ids.formUnion(try context.fetch(FetchDescriptor<RDPConnectionRecord>()).map(\.id))
        ids.formUnion(try context.fetch(FetchDescriptor<VNCConnectionRecord>()).map(\.id))
        ids.formUnion(try context.fetch(FetchDescriptor<SerialConnectionRecord>()).map(\.id))
        return ids
    }

    func commitDeletion(of targets: [MachineDeletionTarget]) throws {
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        let byKind = Dictionary(grouping: targets, by: \.kind).mapValues { Set($0.map(\.id)) }
        if let ids = byKind[.ssh] {
            for rule in try writer.fetch(FetchDescriptor<PortForwardRuleRecord>()) where ids.contains(rule.serverID) {
                writer.delete(rule)
            }
            for route in try writer.fetch(FetchDescriptor<ConnectionRouteRecord>()) {
                if let serverID = route.serverID, ids.contains(serverID) { writer.delete(route) }
            }
            for advanced in try writer.fetch(FetchDescriptor<SSHAdvancedSettingsRecord>()) where ids.contains(advanced.serverID) {
                writer.delete(advanced)
            }
            for server in try writer.fetch(FetchDescriptor<ServerRecord>()) where ids.contains(server.id) {
                writer.delete(server)
            }
        }
        if let ids = byKind[.rdp] {
            for record in try writer.fetch(FetchDescriptor<RDPConnectionRecord>()) where ids.contains(record.id) {
                writer.delete(record)
            }
        }
        if let ids = byKind[.vnc] {
            for record in try writer.fetch(FetchDescriptor<VNCConnectionRecord>()) where ids.contains(record.id) {
                writer.delete(record)
            }
        }
        if let ids = byKind[.serial] {
            for record in try writer.fetch(FetchDescriptor<SerialConnectionRecord>()) where ids.contains(record.id) {
                writer.delete(record)
            }
        }
        try save(writer)
    }
}

@MainActor
struct AppStateMachineDeletionRuntime: MachineDeletionRuntime {
    let appState: AppState

    func stopPortForwards(ruleIDs: [UUID], serverID: UUID) async throws {
        try await appState.stopPortForwards(ruleIDs: ruleIDs, serverID: serverID)
    }

    func closeRuntime(for target: MachineDeletionTarget) {
        switch target.kind {
        case .ssh:
            appState.removeRuntimeData(for: target.id)
        case .rdp:
            appState.removeRDP(target.id)
        case .serial:
            appState.closeWorkspaceTabs(appState.terminalRegistry.workspace.tabs.filter { $0.serverID == target.id })
        case .vnc:
            break
        }
    }
}

#if os(macOS)
import SwiftUI

/// Persistent notice for credentials whose records are already deleted.
/// Shown wherever deletion can start, until the user retries or dismisses.
struct PendingCredentialCleanupBanner: View {
    @ObservedObject var coordinator: MachineDeletionCoordinator = .shared
    @Environment(\.modelContext) private var context
    @State private var lastRetry: String?

    var body: some View {
        if !coordinator.pendingCleanups.isEmpty || lastRetry != nil {
            HStack(alignment: .top, spacing: AppleDesign.Spacing.xs) {
                Image(systemName: coordinator.pendingCleanups.isEmpty ? "checkmark.circle" : "exclamationmark.triangle")
                    .foregroundStyle(coordinator.pendingCleanups.isEmpty ? Color.secondary : Color.orange)
                VStack(alignment: .leading, spacing: 2) {
                    if !coordinator.pendingCleanups.isEmpty {
                        Text("主机配置已删除，但 \(coordinator.pendingCleanups.count) 项本机凭据清理失败。")
                        Text(coordinator.pendingCleanups.map { "\($0.machineName) · \($0.item.label)" }
                            .joined(separator: "、"))
                            .foregroundStyle(.secondary).lineLimit(2).truncationMode(.tail)
                    }
                    if let lastRetry { Text(lastRetry).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !coordinator.pendingCleanups.isEmpty {
                    Button("重试清理") {
                        let store = SwiftDataMachineDeletionStore(container: context.container)
                        lastRetry = coordinator.retryPendingCleanups(store: store).summary
                    }
                    .disabled(coordinator.isRetryingCleanup)
                    .help("仅清理仍无任何主机引用且未被替换的凭据")
                }
                Button {
                    lastRetry = nil
                    coordinator.discardPendingCleanups()
                } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭凭据清理提示")
                    .help("不再提示；凭据仍保留在钥匙串中")
            }
            .font(.caption)
            .accessibilityIdentifier("machines.credentialCleanup")
        }
    }
}
#endif
