import Foundation
import SwiftData

/// An immutable connection and its dependencies, without reading any secrets.
/// Monitor output (including verification and success timestamps) is deliberately
/// excluded so that publishing a sample never restarts the foreground schedule.
struct MobileMonitorConfiguration: Hashable, Sendable {
    // A display-name change is not a different SSH connection. Pass the real
    // label to the engine but exclude it from request ownership checks.
    private struct Target: Hashable, Sendable {
        let value: ServerConnectionConfig

        private var connection: ServerConnectionConfig {
            ServerConnectionConfig(
                id: value.id, credentialID: value.credentialID, name: "", host: value.host, port: value.port,
                username: value.username, authentication: value.authentication, privateKeyPath: value.privateKeyPath,
                sshKeyID: value.sshKeyID, usesImportedKey: value.usesImportedKey, hasPassphrase: value.hasPassphrase,
                connectTimeout: value.connectTimeout, route: value.route,
                identityReferenceMissing: value.identityReferenceMissing, advancedSettings: value.advancedSettings
            )
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.value.name == rhs.value.name ? lhs.value == rhs.value : lhs.connection == rhs.connection
        }

        func hash(into hasher: inout Hasher) { hasher.combine(connection) }
    }

    var config: ServerConnectionConfig { target.value }
    private let target: Target
    // Heap addresses can be reused as soon as a request releases its model.
    // SwiftData gives a replacement a distinct ID, including unsaved records.
    private let record: PersistentIdentifier
    private let createdAt: Date
    private let identityID: UUID?
    private let identityRecord: PersistentIdentifier?
    private let keyRecord: PersistentIdentifier?
    private let keyID: UUID?
    private let keyFingerprint: String?
    private let passwordRevision: UInt64
    private let keyRevision: UInt64?
    private let passphraseRevision: UInt64?

    @MainActor
    init(
        server: ServerRecord, identities: [IdentityRecord], keys: [SSHKeyRecord],
        routes: [ConnectionRouteRecord]
    ) {
        let config = ConnectionConfigResolver.resolve(
            server: server, identities: identities, keys: keys, routes: routes
        )
        let identity = identities.first { $0.id == server.identityID }
        let key = keys.first { $0.id == identity?.sshKeyID }
        target = Target(value: config)
        record = server.persistentModelID
        createdAt = server.createdAt
        identityID = server.identityID
        identityRecord = identity?.persistentModelID
        keyRecord = key?.persistentModelID
        keyID = identity?.sshKeyID
        keyFingerprint = key?.fingerprint
        func revision(_ account: String) -> UInt64 {
            CredentialRevisionLedger.shared.revision(CredentialRevisionLedger.keychainKey(account))
        }
        passwordRevision = revision(config.credentialID.uuidString)
        keyRevision = keyID.map { revision(KeychainService.importedKeyAccount(for: $0)) }
        passphraseRevision = keyID.map { revision(KeychainService.passphraseAccount(for: $0)) }
    }

    @MainActor
    static func fleet(
        servers: [ServerRecord], identities: [IdentityRecord], keys: [SSHKeyRecord],
        routes: [ConnectionRouteRecord]
    ) -> [Self] {
        MobileMonitorSource.fleet(servers: servers, identities: identities, keys: keys, routes: routes)
            .map { $0.configuration }
    }
}

/// Keep the relevant SwiftData objects on the main actor. A queued request or
/// delayed trust reply can re-resolve them even before SwiftUI reconciles its query.
@MainActor
struct MobileMonitorSource {
    let server: ServerRecord
    private let identities: [IdentityRecord]
    private let keys: [SSHKeyRecord]
    private let routes: [ConnectionRouteRecord]

    init(
        server: ServerRecord, identities: [IdentityRecord], keys: [SSHKeyRecord],
        routes: [ConnectionRouteRecord]
    ) {
        let identity = server.identityID.flatMap { id in identities.first { $0.id == id } }
        let key = identity?.sshKeyID.flatMap { id in keys.first { $0.id == id } }
        self.init(server: server, identity: identity, key: key, routes: routes.filter { $0.serverID == server.id })
    }

    private init(
        server: ServerRecord, identity: IdentityRecord?, key: SSHKeyRecord?, routes: [ConnectionRouteRecord]
    ) {
        self.server = server
        // An unrelated identity can be deleted while this request is waiting.
        // Do not retain or dereference it during a later ownership check.
        self.identities = identity.map { [$0] } ?? []
        self.keys = key.map { [$0] } ?? []
        self.routes = routes
    }

    var configuration: MobileMonitorConfiguration {
        MobileMonitorConfiguration(server: server, identities: identities, keys: keys, routes: routes)
    }

    static func fleet(
        servers: [ServerRecord], identities: [IdentityRecord], keys: [SSHKeyRecord],
        routes: [ConnectionRouteRecord]
    ) -> [Self] {
        // Preserve resolver semantics (first matching identity/key, all matching routes)
        // without scanning the entire catalog again for every monitored host.
        let identityIndex = Dictionary(identities.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let keyIndex = Dictionary(keys.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let routeIndex = Dictionary(grouping: routes, by: \.serverID)
        return servers.map { server in
            let identity = server.identityID.flatMap { identityIndex[$0] }
            let key = identity?.sshKeyID.flatMap { keyIndex[$0] }
            return Self(server: server, identity: identity, key: key, routes: routeIndex[server.id] ?? [])
        }
    }
}

private enum MobileEditorError: LocalizedError {
    case invalidEndpoint, missingUsername, missingIdentity, missingIdentityName, missingKey
    case removed, changed, passwordPreparationFailed, passwordRestoreFailed, passwordCommitUnconfirmed

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint: "请输入有效的主机和端口。"
        case .missingUsername: "请输入用户名或选择共享身份。"
        case .missingIdentity: "所选共享身份已不存在，请重新选择。"
        case .missingIdentityName: "请输入名称和用户名。"
        case .missingKey: "请选择已导入的私钥。"
        case .removed: "此配置已删除，请关闭编辑器后重试。"
        case .passwordPreparationFailed: "未能更新本机密码，请检查钥匙串后重试。"
        case .passwordRestoreFailed: "无法恢复本机密码。请检查钥匙串，重新打开编辑器填写密码并保存，再单台刷新。"
        case .changed: "连接配置正在保存或已更改，请重新打开编辑器后确认。"
        case .passwordCommitUnconfirmed: "连接配置已保存，但无法确认本机密码。请重新打开编辑器设置密码后单台刷新。"
        }
    }
}

/// Bind a draft to the destination it was opened for. A second window must
/// not write an older address back onto a newly rotated credential.
private enum MobileEditorTarget: Equatable {
    case server(PersistentIdentifier, String, Int, String, AuthenticationMethod, UUID?)
    case identity(PersistentIdentifier, String, AuthenticationMethod, UUID?)

    init(_ server: ServerRecord) {
        self = .server(server.persistentModelID, server.host, server.port, server.username,
                       server.authentication, server.identityID)
    }

    init(_ identity: IdentityRecord) {
        self = .identity(identity.persistentModelID, identity.username, identity.authentication, identity.sshKeyID)
    }

    @MainActor
    func matchesSavedRecord(id: UUID, in context: ModelContext) throws -> Bool {
        let saved = ModelContext(context.container)
        switch self {
        case .server:
            let query = FetchDescriptor<ServerRecord>(predicate: #Predicate { $0.id == id })
            return try saved.fetch(query).first.map(Self.init) == self
        case .identity:
            let query = FetchDescriptor<IdentityRecord>(predicate: #Predicate { $0.id == id })
            return try saved.fetch(query).first.map(Self.init) == self
        }
    }
}

/// An empty Keychain value disables authentication during an account update.
/// Unlike an absent optional password, it must also block key-first login.
enum MobilePasswordCredential {
    static func read(
        for config: ServerConnectionConfig,
        using lookup: (UUID) throws -> String? = { try KeychainService.password(for: $0) }
    ) throws -> String? {
        guard config.authentication.usesPassword else { return nil }
        let value = try lookup(config.credentialID)
        guard value != "", value != nil || config.authentication == .keyThenPassword else {
            throw RemoteConnectionFailure.missingCredential
        }
        return value
    }
}

/// A password-only edit changes no destination fields. Capture the account
/// revisions when the form opens, including a server's shared identity.
/// Check them only before this save starts writing its own marker and secret.
private struct MobileDraftPasswordRevisions {
    private let values: [String: UInt64]

    init(account: UUID?, shared: UUID? = nil) {
        var versions: [String: UInt64] = [:]
        for case let id? in [account, shared] {
            let key = CredentialRevisionLedger.keychainKey(id.uuidString)
            versions[key] = CredentialRevisionLedger.shared.revision(key)
        }
        values = versions
    }

    func validate() throws {
        for (key, revision) in values where CredentialRevisionLedger.shared.revision(key) != revision {
            throw MobileEditorError.changed
        }
    }
}

/// SwiftData rollback can clear hasChanges while an already displayed model
/// still exposes the draft's values. Restore those exact objects as well.
@MainActor
private final class MobileEditorChanges {
    private var edits: [(undo: () -> Void, redo: () -> Void)] = []

    func set<Record: PersistentModel, Value: Equatable>(
        _ record: Record, _ key: ReferenceWritableKeyPath<Record, Value>, _ value: Value
    ) {
        let original = record[keyPath: key]
        guard value != original else { return }
        edits.append(({ record[keyPath: key] = original }, { record[keyPath: key] = value }))
        record[keyPath: key] = value
    }

    func restore() {
        for edit in edits.reversed() { edit.undo() }
    }

    func reapply() {
        for edit in edits { edit.redo() }
    }
}

/// Both editors use this synchronous main-actor path so a monitoring callback
/// cannot run between changing a credential and invalidating its consumers.
/// Tests supply an in-memory password store and a failing model save.
struct MobileEditorStorage {
    @MainActor private static var activeAccounts: Set<UUID> = []
    @MainActor private static var activeContexts: Set<ObjectIdentifier> = []

    var readPassword: (UUID) throws -> String? = { try KeychainService.password(for: $0) }
    var writePassword: (String, UUID) throws -> Void = { try KeychainService.savePassword($0, for: $1) }
    var removePassword: (UUID) throws -> Void = { try KeychainService.deletePassword(for: $0) }
    var save: @MainActor (ModelContext) throws -> Void = { try $0.save() }

    @MainActor
    fileprivate func commit(
        in context: ModelContext, runtime: MobileRuntime, affected: [ServerRecord],
        credentialID: UUID, original: MobileEditorTarget?, revisions: MobileDraftPasswordRevisions,
        password: String?, apply: (MobileEditorChanges) -> Void
    ) throws {
        // A synchronous save notification can re-enter another editor even
        // on the main actor. Keep both the account and model transaction private.
        let contextID = ObjectIdentifier(context)
        guard Self.activeAccounts.insert(credentialID).inserted else { throw MobileEditorError.changed }
        defer { Self.activeAccounts.remove(credentialID) }
        guard Self.activeContexts.insert(contextID).inserted else { throw MobileEditorError.changed }
        defer { Self.activeContexts.remove(contextID) }
        try revisions.validate()
        if let original, try !original.matchesSavedRecord(id: credentialID, in: context) {
            throw MobileEditorError.changed
        }
        let isNew = original == nil
        // A failed edit must not roll back an unrelated host's pending sample.
        if context.hasChanges { try context.save() }
        let previous = try password.flatMap { _ in try readPassword(credentialID) }
        guard !isNew || previous == nil else { throw MobileEditorError.passwordPreparationFailed }
        let affectedIDs = Set(affected.map(\.id))
        if !affectedIDs.isEmpty {
            runtime.invalidateMonitorConfiguration(serverIDs: affectedIDs)
        }
        // Saving pending edits or notifying observers can run synchronous callbacks.
        try revisions.validate()
        let changes = MobileEditorChanges()
        // New records have a fresh, unreferenced account. Populate it before
        // inserting the model so a failed write never leaves a partial record.
        // For a reused account, first remove the usable credential. Even if the
        // app stops between stores, neither destination can use the other's password.
        let staged = password.map { isNew ? $0 : "" }
        do {
            if let staged {
                try writePassword(staged, credentialID)
                guard let actual = try readPassword(credentialID), actual.utf8.elementsEqual(staged.utf8) else {
                    throw MobileEditorError.passwordPreparationFailed
                }
            }
            apply(changes)
            for server in affected {
                changes.set(server, \.lastSuccessfulMonitorAt, nil)
                changes.set(server, \.lastConnectedAt, nil)
                changes.set(server, \.verificationStatusRawValue, ServerVerificationStatus.unverified.rawValue)
                changes.set(server, \.capabilitiesJSON, "")
                changes.set(server, \.lastLatencyMS, 0)
            }
            try save(context)
        } catch {
            changes.restore()
            context.rollback()
            if let staged { try restoreOriginal(replacing: staged) }
            throw error
        }

        guard !isNew, let password else { return }
        guard (try? readPassword(credentialID)) == "" else {
            throw requireConfirmation(.passwordCommitUnconfirmed)
        }
        do {
            try writePassword(password, credentialID)
        } catch {
            // A failed write can have taken effect. Reverting the model could
            // now send the new password to the old endpoint. Only compensate
            // when the account is positively known to still be disabled.
            guard (try? readPassword(credentialID)) == "" else {
                throw requireConfirmation(.passwordCommitUnconfirmed)
            }
            changes.restore()
            do {
                try save(context)
            } catch {
                changes.reapply()
                context.rollback()
                throw requireConfirmation(.passwordCommitUnconfirmed)
            }
            try restoreOriginal(replacing: "")
            throw error
        }

        func requireConfirmation(_ error: MobileEditorError) -> MobileEditorError {
            // A repair can happen before monitoring ever sees the disabled
            // account. Hold every consumer now, until its own single refresh.
            runtime.invalidateMonitorConfiguration(serverIDs: affectedIDs, requireManualRecovery: true)
            return error
        }

        func restoreOriginal(replacing staged: String) throws {
            do {
                if let original, try !original.matchesSavedRecord(id: credentialID, in: context) {
                    throw MobileEditorError.passwordRestoreFailed
                }
                let current = try readPassword(credentialID)
                if current == nil && previous == nil { return }
                if let current, let previous, current.utf8.elementsEqual(previous.utf8) { return }
                // Never overwrite a subsequent change made by another writer.
                guard let current, current.utf8.elementsEqual(staged.utf8) else {
                    throw MobileEditorError.passwordRestoreFailed
                }
                if let previous { try writePassword(previous, credentialID) }
                else { try removePassword(credentialID) }
            } catch {
                throw requireConfirmation(.passwordRestoreFailed)
            }
        }
    }
}

struct MobileServerDraft {
    private let original: MobileEditorTarget?
    private let revisions: MobileDraftPasswordRevisions
    var name: String
    var host: String
    var port: Int
    var username: String
    var authentication: AuthenticationMethod
    var identityID: UUID?
    var password = ""
    var groupName: String
    var tags: String
    var notes: String
    var enableDashboardMonitor: Bool

    init(_ server: ServerRecord?) {
        original = server.map(MobileEditorTarget.init)
        revisions = MobileDraftPasswordRevisions(account: server?.id, shared: server?.identityID)
        name = server?.name ?? ""
        host = server?.host ?? ""
        port = server?.port ?? 22
        username = server?.username ?? ""
        // A shared key belongs to the identity. Unlinking it exposes the
        // independent password editor, without changing imported direct modes.
        authentication = server?.identityID == nil ? server?.authentication ?? .password : .password
        identityID = server?.identityID
        groupName = server?.groupName ?? "默认分组"
        tags = server?.tagsText ?? ""
        notes = server?.notes ?? ""
        enableDashboardMonitor = server?.enableDashboardMonitor ?? true
    }

    @MainActor
    func save(
        _ server: ServerRecord?, in context: ModelContext, runtime: MobileRuntime,
        storage: MobileEditorStorage = MobileEditorStorage()
    ) throws {
        if let server, server.isDeleted || server.modelContext !== context { throw MobileEditorError.removed }
        guard original == server.map(MobileEditorTarget.init) else { throw MobileEditorError.changed }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, (1...65_535).contains(port) else { throw MobileEditorError.invalidEndpoint }
        let identity: IdentityRecord?
        if let identityID {
            let query = FetchDescriptor<IdentityRecord>(predicate: #Predicate { $0.id == identityID })
            guard let current = try context.fetch(query).first else { throw MobileEditorError.missingIdentity }
            identity = current
        } else {
            identity = nil
        }
        let login = (identity?.username ?? username).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !login.isEmpty else { throw MobileEditorError.missingUsername }
        let replacement = identity == nil && authentication.usesPassword && !password.isEmpty ? password : nil
        let method = identity?.authentication ?? authentication
        let value = server ?? ServerRecord(name: cleanName, host: cleanHost, username: login)
        let changed = value.host != cleanHost || value.port != port || value.identityID != identityID
            || value.username != login || value.authentication != method || replacement != nil
        let pausing = value.enableDashboardMonitor && !enableDashboardMonitor
        try storage.commit(
            in: context, runtime: runtime, affected: server != nil && changed ? [value] : [],
            credentialID: value.id, original: original, revisions: revisions, password: replacement
        ) { changes in
            changes.set(value, \.name, cleanName)
            changes.set(value, \.host, cleanHost)
            changes.set(value, \.port, port)
            changes.set(value, \.username, login)
            changes.set(value, \.authenticationRawValue, method.rawValue)
            changes.set(value, \.identityID, identityID)
            changes.set(value, \.groupName, groupName.isEmpty ? "默认分组" : groupName)
            changes.set(value, \.tagsText, tags)
            changes.set(value, \.notes, notes)
            changes.set(value, \.enableDashboardMonitor, enableDashboardMonitor)
            if server == nil { context.insert(value) }
        }
        if pausing { runtime.pauseAutomaticMonitor(serverID: value.id) }
    }
}

struct MobileIdentityDraft {
    private let original: MobileEditorTarget?
    private let revisions: MobileDraftPasswordRevisions
    var name: String
    var username: String
    var authentication: AuthenticationMethod
    var keyID: UUID?
    var password = ""
    var notes: String

    init(_ identity: IdentityRecord?) {
        original = identity.map(MobileEditorTarget.init)
        revisions = MobileDraftPasswordRevisions(account: identity?.id)
        name = identity?.name ?? ""
        username = identity?.username ?? ""
        authentication = identity?.authentication ?? .password
        keyID = identity?.sshKeyID
        notes = identity?.notes ?? ""
    }

    @MainActor
    func save(
        _ identity: IdentityRecord?, in context: ModelContext, runtime: MobileRuntime,
        storage: MobileEditorStorage = MobileEditorStorage()
    ) throws {
        if let identity, identity.isDeleted || identity.modelContext !== context { throw MobileEditorError.removed }
        guard original == identity.map(MobileEditorTarget.init) else { throw MobileEditorError.changed }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let login = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, !login.isEmpty else { throw MobileEditorError.missingIdentityName }
        let selectedKey = authentication.usesPrivateKey ? keyID : nil
        if authentication.usesPrivateKey {
            guard let selectedKey else { throw MobileEditorError.missingKey }
            let query = FetchDescriptor<SSHKeyRecord>(predicate: #Predicate { $0.id == selectedKey })
            guard try !context.fetch(query).isEmpty else { throw MobileEditorError.missingKey }
        }
        let replacement = authentication.usesPassword && !password.isEmpty ? password : nil
        let value = identity ?? IdentityRecord(name: cleanName, username: login, authentication: authentication)
        let changed = identity == nil || value.username != login || value.authentication != authentication
            || value.sshKeyID != selectedKey || replacement != nil
        guard changed || value.name != cleanName || value.notes != notes else { return }
        let id = value.id
        let query = FetchDescriptor<ServerRecord>(predicate: #Predicate { $0.identityID == id })
        let affected = changed ? try context.fetch(query) : []
        try storage.commit(
            in: context, runtime: runtime, affected: affected, credentialID: id,
            original: original, revisions: revisions, password: replacement
        ) { changes in
            changes.set(value, \.name, cleanName)
            changes.set(value, \.username, login)
            changes.set(value, \.authenticationRawValue, authentication.rawValue)
            changes.set(value, \.sshKeyID, selectedKey)
            changes.set(value, \.notes, notes)
            changes.set(value, \.updatedAt, .now)
            if identity == nil { context.insert(value) }
            for server in affected {
                changes.set(server, \.username, login)
                changes.set(server, \.authenticationRawValue, authentication.rawValue)
            }
        }
    }
}
