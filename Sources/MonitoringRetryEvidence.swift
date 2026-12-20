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

    /// Imported keys share an empty path. Selecting another existing key
    /// changes neither the server fields nor either keychain revision.
    @MainActor
    func matchesStoredMonitoringIdentity(_ server: ServerRecord) -> Bool {
        guard let identityID = server.identityID, let context = server.modelContext else { return true }
        do {
            let identities = try context.fetch(FetchDescriptor<IdentityRecord>(
                predicate: #Predicate { $0.id == identityID }
            ))
            guard identities.count == 1, let identity = identities.first, !identity.isDeleted,
                  !identityReferenceMissing, identity.sshKeyID == sshKeyID else { return false }
            var keys: [SSHKeyRecord] = []
            if let keyID = identity.sshKeyID {
                keys = try context.fetch(FetchDescriptor<SSHKeyRecord>(predicate: #Predicate { $0.id == keyID }))
                guard keys.count == 1, keys.first?.isDeleted == false else { return false }
            }
            let current = ConnectionConfigResolver.resolve(server: server, identities: identities, keys: keys)
            return current.username == username && current.authentication == authentication
                && current.privateKeyPath == privateKeyPath && current.usesImportedKey == usesImportedKey
                && current.hasPassphrase == hasPassphrase
        } catch {
            return false
        }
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
