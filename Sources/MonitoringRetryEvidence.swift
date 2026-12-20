import Foundation
import SwiftData

/// One transient receipt per submitted row. The submitting task and its
/// reservation share it until the coordinator settles that row. No retained
/// error, address or credential is needed to explain the outcome.
@MainActor
final class MonitoringRetryEvidence {
    let generation: UInt64?
    var outcome: DashboardRetryOutcome = .skipped(.unconfirmed)

    init(generation: UInt64?) {
        self.generation = generation
    }
}

/// A validated sample can retire a scheduler generation without changing
/// which machine a window may open. Keep that identity independent of the
/// scheduler, and observe in-process credential writes without reading secrets.
struct MonitoringRetryTargetVersion {
    let generation: UInt64
    let wasPersisted: Bool
    let credentialRevisions: [UInt64]

    static func revisions(for config: ServerConnectionConfig) -> [UInt64] {
        func revision(_ account: String) -> UInt64 {
            CredentialRevisionLedger.shared.revision(CredentialRevisionLedger.keychainKey(account))
        }
        let key = config.sshKeyID ?? config.id
        var revisions = [
            revision(config.credentialID.uuidString),
            revision(KeychainService.passphraseAccount(for: key)),
            revision(KeychainService.importedKeyAccount(for: key))
        ]
        if let route = config.route {
            for hop in route.hops {
                switch hop.credential {
                case .password(let account):
                    revisions.append(revision(account.uuidString))
                case .importedPrivateKey(let key, _):
                    revisions.append(revision(KeychainService.importedKeyAccount(for: key)))
                    revisions.append(revision(KeychainService.passphraseAccount(for: key)))
                case .externalPrivateKey, .sshAgent:
                    break
                }
            }
            if let account = route.proxy?.secretAccount { revisions.append(revision(account)) }
        }
        return revisions
    }
}

extension ServerConnectionConfig {
    /// A SwiftData edit may be visible before the resolved configuration is
    /// installed. Never navigate to, or submit, an unconfirmed replacement.
    func matchesMonitoringRecord(_ server: ServerRecord) -> Bool {
        id == server.id && credentialID == (server.identityID ?? server.id)
            && host == server.host.trimmingCharacters(in: .whitespacesAndNewlines)
            && port == server.port && username == server.username.trimmingCharacters(in: .whitespacesAndNewlines)
            && authentication == server.authentication && privateKeyPath == server.privateKeyPath
    }

    /// A local key's implicit account and the editor's explicit host UUID
    /// designate the same account. Similarly a legacy host can acquire an
    /// explicit copy of its existing SSH settings on save.
    func matchesSavedMonitoringConfig(_ saved: ServerConnectionConfig) -> Bool {
        var previous = self
        var next = saved
        if previous.credentialID == previous.id, previous.sshKeyID == nil { previous.sshKeyID = previous.id }
        if next.credentialID == next.id, next.sshKeyID == nil { next.sshKeyID = next.id }
        if previous.advancedSettings == nil { previous.advancedSettings = .legacyDefault }
        if next.advancedSettings == nil { next.advancedSettings = .legacyDefault }
        return previous == next
    }
}

/// A synchronous read for one click, reservation pass or details presentation.
/// No model, credential or configuration is retained by the window's record.
@MainActor
struct MonitoringRetryTargets {
    private let context: ModelContext
    private let hosts: [UUID: [ServerRecord]]
    private let identities: [UUID: [IdentityRecord]]
    private let keys: [UUID: [SSHKeyRecord]]
    private let routes: [UUID?: [ConnectionRouteRecord]]
    private let settings: [UUID: [SSHAdvancedSettingsRecord]]

    init(in source: ModelContext, only server: ServerRecord? = nil) throws {
        // A cancelled form must not revoke the committed target. Look through
        // the observer delay using a fresh reader, even in another window.
        let reader: ModelContext
        if let server, source.insertedModelsArray.contains(where: { $0 === server }) {
            // An individual synchronous sample can seed a newly inserted host.
            reader = source
        } else {
            reader = ModelContext(source.container)
        }
        context = reader
        if let server {
            let id = server.id
            hosts = [id: try reader.fetch(FetchDescriptor<ServerRecord>(predicate: #Predicate { $0.id == id }))]
            routes = [id: try reader.fetch(FetchDescriptor<ConnectionRouteRecord>(predicate: #Predicate { $0.serverID == id }))]
            settings = [id: try reader.fetch(FetchDescriptor<SSHAdvancedSettingsRecord>(predicate: #Predicate { $0.serverID == id }))]
            if let identityID = server.identityID {
                let records = try reader.fetch(FetchDescriptor<IdentityRecord>(predicate: #Predicate { $0.id == identityID }))
                identities = [identityID: records]
                if let keyID = records.first?.sshKeyID {
                    keys = [keyID: try reader.fetch(FetchDescriptor<SSHKeyRecord>(predicate: #Predicate { $0.id == keyID }))]
                } else {
                    keys = [:]
                }
            } else {
                identities = [:]
                keys = [:]
            }
        } else {
            hosts = Dictionary(grouping: try reader.fetch(FetchDescriptor<ServerRecord>()), by: \.id)
            routes = Dictionary(grouping: try reader.fetch(FetchDescriptor<ConnectionRouteRecord>()), by: \.serverID)
            settings = Dictionary(grouping: try reader.fetch(FetchDescriptor<SSHAdvancedSettingsRecord>()), by: \.serverID)
            identities = Dictionary(grouping: try reader.fetch(FetchDescriptor<IdentityRecord>()), by: \.id)
            keys = Dictionary(grouping: try reader.fetch(FetchDescriptor<SSHKeyRecord>()), by: \.id)
        }
    }

    func matches(_ server: ServerRecord, config: ServerConnectionConfig) -> Bool {
        let id = server.id
        guard server.modelContext?.container === context.container,
              let records = hosts[id], records.count == 1, let saved = records.first,
              saved.persistentModelID == server.persistentModelID, config.matchesMonitoringRecord(saved),
              let route = ConnectionConfigResolver.persistedRoute(for: id, routes: routes[id] ?? []),
              route == config.route else { return false }
        // The editor's defaults are not proof that a malformed setting matches.
        let advanced = settings[id] ?? []
        guard advanced.count <= 1 else { return false }
        if let record = advanced.first {
            guard let decoded = try? JSONDecoder().decode(SSHAdvancedSettingsDraft.self, from: record.settingsData),
                  decoded == config.advancedSettings else { return false }
        } else if config.advancedSettings != nil { return false }
        guard let identityID = saved.identityID else { return true }
        // Switching between imported keys can leave both the server's empty
        // path and every keychain revision unchanged.
        guard let matches = identities[identityID], matches.count == 1, let identity = matches.first,
              !config.identityReferenceMissing, identity.sshKeyID == config.sshKeyID else { return false }
        let selected = identity.sshKeyID.flatMap { keys[$0] } ?? []
        guard identity.sshKeyID == nil || selected.count == 1 else { return false }
        let live = ConnectionConfigResolver.resolve(server: saved, identities: matches, keys: selected)
        return live.username == config.username && live.authentication == config.authentication
            && live.privateKeyPath == config.privateKeyPath && live.usesImportedKey == config.usesImportedKey
            && live.hasPassphrase == config.hasPassphrase
    }
}

/// Load at most one catalog per store in this synchronous pass. Never reuse
/// the result for a later dispatch, a returned sample, or a button press.
@MainActor
final class MonitoringRetryInspection {
    private var stores: [ObjectIdentifier: Result<MonitoringRetryTargets, Error>] = [:]
    private let read: (ModelContext) throws -> MonitoringRetryTargets

    init(read: @escaping (ModelContext) throws -> MonitoringRetryTargets = { try MonitoringRetryTargets(in: $0) }) {
        self.read = read
    }

    /// History is written independently while the sheet is open. Only skip
    /// a refresh when every changed identifier is known to be unrelated.
    nonisolated static func mayChangeTargets(_ notification: Notification) -> Bool {
        guard let info = notification.userInfo,
              info[ModelContext.NotificationKey.invalidatedAllIdentifiers.rawValue] == nil else { return true }
        let targets = [
            String(describing: ServerRecord.self), String(describing: IdentityRecord.self),
            String(describing: SSHKeyRecord.self), String(describing: ConnectionRouteRecord.self),
            String(describing: SSHAdvancedSettingsRecord.self)
        ]
        for key in [ModelContext.NotificationKey.insertedIdentifiers, .updatedIdentifiers, .deletedIdentifiers] {
            guard let ids = info[key.rawValue] as? [PersistentIdentifier] else { return true }
            if ids.contains(where: { targets.contains($0.entityName) }) { return true }
        }
        return false
    }

    func targets(in context: ModelContext) -> MonitoringRetryTargets? {
        let key = ObjectIdentifier(context.container)
        if let saved = stores[key] { return try? saved.get() }
        let result = Result { try read(context) }
        stores[key] = result
        return try? result.get()
    }
}
