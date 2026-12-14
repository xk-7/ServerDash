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

    func revision(of item: MachineCredentialItem) -> UInt64 {
        CredentialRevisionLedger.shared.revision(MachineDeletionCoordination.ledgerKey(item))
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
    /// The persisted identifier itself, compared by value. A record recreated
    /// with the same UUID gets a different identifier.
    static func entity(_ id: PersistentIdentifier) -> MachineEntityIdentity { MachineEntityIdentity(id) }

    static func ledgerKey(_ item: MachineCredentialItem) -> String {
        switch item {
        case .keychain(let account): CredentialRevisionLedger.keychainKey(account)
        case .rdp(let id): CredentialRevisionLedger.rdpKey(id)
        }
    }

    static func revisions(_ items: [MachineCredentialItem]) -> [MachineCredentialItem: UInt64] {
        Dictionary(items.map { ($0, CredentialRevisionLedger.shared.revision(ledgerKey($0))) }) { first, _ in first }
    }

    @MainActor
    static func sshContentToken(_ server: ServerRecord, rules: [PortForwardRuleRecord],
                                routes: [ConnectionRouteRecord]) -> String {
        let routeParts = routes.map { "\($0.id.uuidString):\($0.revision.uuidString):\($0.routeJSON)" }.sorted()
        return ([server.name, server.host, String(server.port), server.username, server.authenticationRawValue,
                 server.privateKeyPath, server.identityID?.uuidString ?? "-"]
                + rules.map(\.id.uuidString).sorted() + routeParts).joined(separator: "|")
    }

    @MainActor
    static func rdpContentToken(_ record: RDPConnectionRecord) -> String {
        [record.name, record.host, String(record.port), record.username, record.domain,
         record.credentialReference?.uuidString ?? "-"].joined(separator: "|")
    }

    @MainActor
    static func vncContentToken(_ record: VNCConnectionRecord) -> String {
        [record.name, record.host, String(record.port)].joined(separator: "|")
    }

    @MainActor
    static func serialContentToken(_ record: SerialConnectionRecord) -> String {
        [record.name, record.devicePath, String(record.baudRate), String(record.dataBits), record.parityRawValue,
         String(record.stopBits), record.flowControlRawValue].joined(separator: "|")
    }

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
        for record in routes {
            // An unreadable route may own a proxy secret we cannot name; refuse
            // rather than delete the host and silently orphan that secret.
            guard let route = record.route else { throw UnreadableRouteError(name: record.name) }
            if let secret = route.proxy?.secretAccount, !secret.isEmpty { owned.append(.keychain(account: secret)) }
        }
        return MachineDeletionTarget(
            id: id, kind: .ssh, name: server.displayName,
            portForwardRuleIDs: rules.map(\.id),
            ownedCredentials: owned,
            coordinationKeys: [
                ConnectionConfigurationCoordination.serverRecord(id),
                ConnectionConfigurationCoordination.routeRecords(for: id),
                id.uuidString,
                passphrase
            ] + owned.compactMap { if case .keychain(let account) = $0 { account } else { nil } },
            entity: MachineDeletionCoordination.entity(server.persistentModelID),
            contentToken: MachineDeletionCoordination.sshContentToken(server, rules: rules, routes: routes),
            credentialRevisions: MachineDeletionCoordination.revisions(owned)
        )
    }

    @MainActor
    static func rdp(_ record: RDPConnectionRecord) -> MachineDeletionTarget {
        let owned: [MachineCredentialItem] = record.credentialReference.map { [.rdp($0)] } ?? []
        return MachineDeletionTarget(
            id: record.id, kind: .rdp, name: record.displayName,
            ownedCredentials: owned,
            coordinationKeys: [MachineDeletionCoordination.rdpRecord(record.id)],
            entity: MachineDeletionCoordination.entity(record.persistentModelID),
            contentToken: MachineDeletionCoordination.rdpContentToken(record),
            credentialRevisions: MachineDeletionCoordination.revisions(owned)
        )
    }

    @MainActor
    static func vnc(_ record: VNCConnectionRecord) -> MachineDeletionTarget {
        MachineDeletionTarget(id: record.id, kind: .vnc, name: record.displayName,
                              coordinationKeys: [MachineDeletionCoordination.vncRecord(record.id)],
                              entity: MachineDeletionCoordination.entity(record.persistentModelID),
                              contentToken: MachineDeletionCoordination.vncContentToken(record))
    }

    @MainActor
    static func serial(_ record: SerialConnectionRecord) -> MachineDeletionTarget {
        MachineDeletionTarget(id: record.id, kind: .serial, name: record.displayName,
                              coordinationKeys: [MachineDeletionCoordination.serialRecord(record.id)],
                              entity: MachineDeletionCoordination.entity(record.persistentModelID),
                              contentToken: MachineDeletionCoordination.serialContentToken(record))
    }
}

/// Deletes in a private, non-autosaving context. A failed save is simply
/// discarded, so the shared main context never holds pending deletions that
/// a later, unrelated save could commit, and other editors' unsaved changes
/// are never rolled back.
struct UnreadableRouteError: LocalizedError {
    let name: String
    var errorDescription: String? { "连接路线“\(name)”无法读取，不能确认凭据是否仍被使用" }
}

@MainActor
struct SwiftDataMachineDeletionStore: MachineDeletionStore {
    let container: ModelContainer
    /// Test seam for save failures; production saves the private context.
    var save: (ModelContext) throws -> Void = { try $0.save() }

    func liveCredentialReferences(excluding machines: Set<MachineKey>) throws -> Set<MachineCredentialItem> {
        let context = ModelContext(container)
        let excludedSSH = Set(machines.filter { $0.kind == .ssh }.map(\.id))
        let excludedRDP = Set(machines.filter { $0.kind == .rdp }.map(\.id))
        var references = Set<MachineCredentialItem>()
        func account(_ value: String) { references.insert(.keychain(account: value)) }
        for server in try context.fetch(FetchDescriptor<ServerRecord>()) where !excludedSSH.contains(server.id) {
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
            if let serverID = record.serverID, excludedSSH.contains(serverID) { continue }
            // A route that cannot be decoded may still reference a secret;
            // an incomplete snapshot must not justify deleting anything.
            guard let route = record.route else { throw UnreadableRouteError(name: record.name) }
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
        for record in try context.fetch(FetchDescriptor<RDPConnectionRecord>()) where !excludedRDP.contains(record.id) {
            if let credential = record.credentialReference { references.insert(.rdp(credential)) }
        }
        return references
    }

    func liveMachineKeys() throws -> Set<MachineKey> {
        let context = ModelContext(container)
        var keys = Set(try context.fetch(FetchDescriptor<ServerRecord>()).map { MachineKey(kind: .ssh, id: $0.id) })
        keys.formUnion(try context.fetch(FetchDescriptor<RDPConnectionRecord>()).map { MachineKey(kind: .rdp, id: $0.id) })
        keys.formUnion(try context.fetch(FetchDescriptor<VNCConnectionRecord>()).map { MachineKey(kind: .vnc, id: $0.id) })
        keys.formUnion(try context.fetch(FetchDescriptor<SerialConnectionRecord>()).map { MachineKey(kind: .serial, id: $0.id) })
        return keys
    }

    func verifyUnchanged(_ targets: [MachineDeletionTarget]) throws {
        _ = try resolve(targets, in: ModelContext(container))
    }

    /// Re-reads every target from the store and binds it to the confirmed
    /// entity and content. A missing, recreated or edited record throws.
    private func resolve(_ targets: [MachineDeletionTarget], in context: ModelContext) throws -> [any PersistentModel] {
        let servers = try context.fetch(FetchDescriptor<ServerRecord>())
        let rules = try context.fetch(FetchDescriptor<PortForwardRuleRecord>())
        let routes = try context.fetch(FetchDescriptor<ConnectionRouteRecord>())
        let rdp = try context.fetch(FetchDescriptor<RDPConnectionRecord>())
        let vnc = try context.fetch(FetchDescriptor<VNCConnectionRecord>())
        let serial = try context.fetch(FetchDescriptor<SerialConnectionRecord>())
        var resolved: [any PersistentModel] = []
        for target in targets {
            let stale = MachineDeletionStaleTargetError(machine: target.key, name: target.name)
            func same(_ id: PersistentIdentifier) -> Bool {
                target.entity == MachineDeletionCoordination.entity(id)
            }
            switch target.kind {
            case .ssh:
                guard let server = servers.first(where: { $0.id == target.id }), same(server.persistentModelID),
                      MachineDeletionCoordination.sshContentToken(
                        server, rules: rules.filter { $0.serverID == target.id },
                        routes: routes.filter { $0.serverID == target.id }) == target.contentToken
                else { throw stale }
                resolved.append(server)
            case .rdp:
                guard let record = rdp.first(where: { $0.id == target.id }), same(record.persistentModelID),
                      MachineDeletionCoordination.rdpContentToken(record) == target.contentToken
                else { throw stale }
                resolved.append(record)
            case .vnc:
                guard let record = vnc.first(where: { $0.id == target.id }), same(record.persistentModelID),
                      MachineDeletionCoordination.vncContentToken(record) == target.contentToken
                else { throw stale }
                resolved.append(record)
            case .serial:
                guard let record = serial.first(where: { $0.id == target.id }), same(record.persistentModelID),
                      MachineDeletionCoordination.serialContentToken(record) == target.contentToken
                else { throw stale }
                resolved.append(record)
            }
        }
        return resolved
    }

    func commitDeletion(of targets: [MachineDeletionTarget]) throws {
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        // Bind again inside the writer: only the confirmed entities are deleted.
        let records = try resolve(targets, in: writer)
        let sshIDs = Set(targets.filter { $0.kind == .ssh }.map(\.id))
        if !sshIDs.isEmpty {
            for rule in try writer.fetch(FetchDescriptor<PortForwardRuleRecord>()) where sshIDs.contains(rule.serverID) {
                writer.delete(rule)
            }
            for route in try writer.fetch(FetchDescriptor<ConnectionRouteRecord>()) {
                if let serverID = route.serverID, sshIDs.contains(serverID) { writer.delete(route) }
            }
            for advanced in try writer.fetch(FetchDescriptor<SSHAdvancedSettingsRecord>()) where sshIDs.contains(advanced.serverID) {
                writer.delete(advanced)
            }
        }
        for record in records { writer.delete(record) }
        try save(writer)
    }
}

@MainActor
struct AppStateMachineDeletionRuntime: MachineDeletionRuntime {
    let appState: AppState

    func stopPortForwards(ruleIDs: [UUID], serverID: UUID) async throws {
        try await appState.stopPortForwards(ruleIDs: ruleIDs, serverID: serverID)
    }

    func beginDeletion(of ids: [UUID]) { appState.beginMachineDeletion(ids) }
    func endDeletion(of ids: [UUID]) { appState.endMachineDeletion(ids) }

    func verifyStopped(ruleIDs: [UUID], serverID: UUID) async throws {
        try await appState.verifyPortForwardsStopped(ruleIDs: ruleIDs)
    }

    func closeRuntime(for target: MachineDeletionTarget) {
        switch target.kind {
        case .ssh:
            appState.removeRuntimeData(for: target.id)
        case .rdp:
            appState.removeRDP(target.id)
        case .serial:
            appState.closeWorkspaceTabs(appState.terminalRegistry.workspace.tabs.filter { $0.kind == .serial && $0.serverID == target.id })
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
    /// The × only hides the banner for the current set of pending items; it
    /// reappears if the set changes and never drops a retry opportunity.
    @State private var hiddenSnapshot: [PendingCredentialCleanup]?
    @State private var confirmAbandon = false

    private var isHidden: Bool { hiddenSnapshot == coordinator.pendingCleanups && lastRetry == nil }

    var body: some View {
        if isHidden && !coordinator.pendingCleanups.isEmpty {
            // Collapsed, not gone: the retry stays one click away on this page.
            Button {
                hiddenSnapshot = nil
            } label: {
                Label("\(coordinator.pendingCleanups.count) 项凭据待清理", systemImage: "exclamationmark.triangle")
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .foregroundStyle(.orange)
            .help("展开凭据清理提示以重试；仅在本次运行期间可重试")
            .accessibilityIdentifier("machines.credentialCleanup.reopen")
        } else if (!coordinator.pendingCleanups.isEmpty || lastRetry != nil) && !isHidden {
            HStack(alignment: .top, spacing: AppleDesign.Spacing.xs) {
                Image(systemName: coordinator.pendingCleanups.isEmpty ? "checkmark.circle" : "exclamationmark.triangle")
                    .foregroundStyle(coordinator.pendingCleanups.isEmpty ? Color.secondary : Color.orange)
                VStack(alignment: .leading, spacing: 2) {
                    if !coordinator.pendingCleanups.isEmpty {
                        Text("主机配置已删除，但 \(coordinator.pendingCleanups.count) 项本机凭据清理失败（仅在本次运行期间可重试）。")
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
                    .help("仅清理仍无任何主机引用且未被替换的凭据；退出应用后不再可重试")
                    Button("放弃清理") { confirmAbandon = true }
                        .disabled(coordinator.isRetryingCleanup)
                        .help("凭据将保留在钥匙串中，本次运行内也不再提供重试")
                }
                Button {
                    lastRetry = nil
                    hiddenSnapshot = coordinator.pendingCleanups
                } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("收起凭据清理提示")
                    .help("收起为小提示；待清理项保留，仍可在本次运行内重试")
            }
            .font(.caption)
            .accessibilityIdentifier("machines.credentialCleanup")
            .confirmationDialog("放弃凭据清理？", isPresented: $confirmAbandon) {
                Button("放弃清理", role: .destructive) {
                    lastRetry = nil
                    coordinator.discardPendingCleanups()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("\(coordinator.pendingCleanups.count) 项凭据将继续保留在钥匙串中，且本次运行内不再提供重试。之后只能在“钥匙串访问”中手动删除。")
            }
        }
    }
}
#endif
