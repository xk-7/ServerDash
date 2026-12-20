import Combine
import Foundation
import SwiftData
import XCTest
@testable import ServerDashMobile

@MainActor
final class MobileMonitorConfigurationTests: XCTestCase {
    func testFleetVersionTracksSharedKeysPassphrasesAndRecordReplacementButNotSamples() throws {
        let key = SSHKeyRecord(name: "test", filePath: "", algorithm: "test", fingerprint: "one",
                               storageMode: .imported, hasPassphrase: true)
        let identities = ["first", "second"].map {
            IdentityRecord(name: $0, username: "tester", authentication: .privateKey, sshKeyID: key.id)
        }
        let servers = identities.map {
            ServerRecord(name: $0.name, host: "example.test", username: "tester", identityID: $0.id)
        } + [ServerRecord(name: "other", host: "other.test", username: "tester")]
        func versions() -> [MobileMonitorConfiguration] {
            MobileMonitorConfiguration.fleet(servers: servers, identities: identities, keys: [key], routes: [])
        }
        var previous = versions()
        servers[0].lastSuccessfulMonitorAt = .now
        servers[0].lastConnectedAt = .now
        servers[0].verificationStatus = .monitorReady
        servers[0].notes = "changed"
        XCTAssertEqual(versions(), previous)
        for account in [KeychainService.importedKeyAccount(for: key.id), KeychainService.passphraseAccount(for: key.id)] {
            CredentialRevisionLedger.shared.bump(CredentialRevisionLedger.keychainKey(account))
            let current = versions()
            XCTAssertNotEqual(previous[0], current[0])
            XCTAssertNotEqual(previous[1], current[1])
            XCTAssertEqual(previous[2], current[2])
            XCTAssertEqual(previous.map(\.config), current.map(\.config))
            previous = current
        }
        key.fingerprint = "two"
        XCTAssertNotEqual(versions()[0], previous[0])
        let replacement = ServerRecord(id: servers[2].id, name: "other", host: "other.test",
                                       username: "tester", createdAt: servers[2].createdAt)
        let fresh = MobileMonitorConfiguration(server: replacement, identities: [], keys: [], routes: [])
        XCTAssertEqual(fresh.config, previous[2].config)
        XCTAssertNotEqual(fresh, previous[2])
    }

    func testServerEditorDropsQueuedAddressAndLateSuccessWithoutRemovingNewRequest() async throws {
        let f = try fixture()
        f.start(f.first)
        try await f.command(0).finish()
        try await waitUntil { f.runtime.refreshingServerIDs.isEmpty }
        XCTAssertNotNil(f.runtime.snapshots[f.first.id])
        let old = try XCTUnwrap(f.start(f.first))
        f.start(f.second)
        f.start(f.other)
        let running = try await f.command(1)
        for server in [f.first, f.second] {
            var draft = MobileServerDraft(server)
            draft.host = "new-" + server.host
            draft.port = 2200
            try draft.save(server, in: f.context, runtime: f.runtime, storage: f.storage)
            f.assertCleared(server)
        }
        let replacement = try XCTUnwrap(f.start(f.first))
        XCTAssertNotEqual(old, replacement)
        await running.finish()
        let other = try await f.command(2)
        XCTAssertEqual(other.config.id, f.other.id)
        XCTAssertEqual(f.start(f.first), replacement)
        XCTAssertNil(f.first.lastSuccessfulMonitorAt)
        XCTAssertNil(f.runtime.snapshots[f.first.id])
        await other.finish()
        let latest = try await f.command(3)
        XCTAssertEqual(latest.config.host, "new-first.test")
        XCTAssertEqual(latest.config.port, 2200)
        await latest.finish()
        try await waitUntil { f.runtime.refreshingServerIDs.isEmpty }
        XCTAssertEqual(f.runtime.statuses[f.first.id], .online)
        XCTAssertEqual(f.runtime.statuses[f.other.id], .online)
        f.assertCleared(f.second)
        let attempts = await f.engine.attempts
        XCTAssertEqual(attempts.map(\.config.id), [f.first.id, f.first.id, f.other.id, f.first.id])
    }

    func testSharedIdentitySaveRevokesRunningAndQueuedConsumersOnly() async throws {
        let f = try fixture(shared: true)
        f.start(f.first)
        f.start(f.second)
        f.start(f.other)
        let old = try await f.command(0)
        let key = SSHKeyRecord(name: "key", filePath: "", algorithm: "test", fingerprint: "test", storageMode: .imported)
        f.context.insert(key)
        try f.context.save()
        var edit = MobileIdentityDraft(f.identity)
        edit.username = "updated"
        edit.authentication = .privateKey
        edit.keyID = key.id
        try edit.save(f.identity, in: f.context, runtime: f.runtime, storage: f.storage)
        XCTAssertEqual(f.runtime.refreshingServerIDs, [f.other.id])
        f.assertCleared(f.first)
        f.assertCleared(f.second)
        XCTAssertEqual(f.second.username, "updated")
        XCTAssertEqual(f.other.username, "tester")
        await old.finish(.authentication)
        let unaffected = try await f.command(1)
        XCTAssertEqual(unaffected.config.id, f.other.id)
        // The discarded rejection must not install a manual hold or backoff.
        XCTAssertNotNil(f.start(f.first, automatic: true, keys: [key]))
        await unaffected.finish()
        let next = try await f.command(2)
        XCTAssertEqual(next.config.username, "updated")
        XCTAssertEqual(next.config.sshKeyID, key.id)
        XCTAssertTrue(next.config.usesImportedKey)
        await next.finish()
        try await waitUntil { f.runtime.refreshingServerIDs.isEmpty }
        XCTAssertEqual(f.runtime.statuses[f.first.id], .online)
        f.assertCleared(f.second)
    }

    func testIndependentPasswordEditWithUnchangedAccountDropsQueueAndLateTimeout() async throws {
        let f = try fixture()
        // A session imported in key-then-password mode must keep its mode.
        f.second.authentication = .keyThenPassword
        try f.context.save()
        f.start(f.first)
        f.start(f.second)
        let current = try await f.command(0)
        for server in [f.first, f.second] {
            let source = MobileMonitorSource(server: server, identities: [], keys: [], routes: [])
            let previous = source.configuration
            var edit = MobileServerDraft(server)
            edit.password = "replacement"
            try edit.save(server, in: f.context, runtime: f.runtime, storage: f.storage)
            XCTAssertEqual(f.passwords[server.id], "replacement")
            XCTAssertEqual(previous.config, source.configuration.config)
            XCTAssertNotEqual(previous, source.configuration)
            f.assertCleared(server)
        }
        await current.finish(.timeout)
        try await waitUntil { await current.closed }
        XCTAssertNotNil(f.start(f.first, automatic: true))
        let latest = try await f.command(1)
        XCTAssertEqual(latest.config.id, f.first.id)
        XCTAssertEqual(latest.config.credentialID, current.config.credentialID)
        await latest.finish()
        try await waitUntil { f.runtime.refreshingServerIDs.isEmpty }
        f.assertCleared(f.second)
        let count = await f.engine.attempts.count
        XCTAssertEqual(count, 2)
    }

    func testSharedPasswordEditRevokesTrustQueueAndStaleConsentCannotAnswerAnotherHost() async throws {
        let f = try fixture(shared: true, verifyHost: true)
        let broker = f.runtime.trustBroker
        var prompts: [String] = []
        let token = broker.$pending.sink { if let request = $0 { prompts.append(request.presentation.host) } }
        defer { token.cancel() }
        f.start(f.first)
        try await waitUntil { broker.pending != nil }
        let oldID = try XCTUnwrap(broker.pending?.id)
        f.start(f.second)
        f.start(f.other)
        try await waitUntil { await f.engine.attempts.count == 3 }
        var edit = MobileIdentityDraft(f.identity)
        edit.password = "replacement"
        try edit.save(f.identity, in: f.context, runtime: f.runtime, storage: f.storage)
        try await waitUntil { broker.pending?.presentation.host == f.other.host }
        let nextID = try XCTUnwrap(broker.pending?.id)
        broker.respond(.trustAndStore, requestID: oldID)
        XCTAssertEqual(broker.pending?.id, nextID)
        XCTAssertEqual(prompts, [f.first.host, f.other.host])
        XCTAssertTrue(f.store.allKeys().isEmpty)
        broker.respond(.trustOnce, requestID: nextID)
        let attempts = await f.engine.attempts
        for attempt in attempts {
            if attempt.config.id == f.other.id {
                try await waitUntil { await attempt.executing }
                await attempt.finish()
            } else {
                let executing = await attempt.executing
                XCTAssertFalse(executing)
            }
        }
        try await waitUntil { f.runtime.refreshingServerIDs.isEmpty }
        XCTAssertEqual(f.runtime.statuses[f.other.id], .online)
        XCTAssertNil(broker.pending)
        XCTAssertTrue(f.store.allKeys().isEmpty)
        f.assertCleared(f.first)
        f.assertCleared(f.second)
    }

    func testDequeueAndCompletionRecheckDependenciesBeforeViewReconciliation() async throws {
        let f = try fixture(shared: true)
        let batch = Task {
            await f.runtime.refreshAll(servers: [f.first, f.second, f.other], identities: [f.identity],
                                       keys: [], routes: [], automatic: true)
        }
        let old = try await f.command(0)
        // Bypass the editor: SwiftData and an in-app same-account write can
        // change while a delayed response still owns the only transport slot.
        f.second.host = "replacement.test"
        CredentialRevisionLedger.shared.bump(CredentialRevisionLedger.keychainKey(f.identity.id.uuidString))
        await old.finish()
        let unaffected = try await f.command(1)
        XCTAssertEqual(unaffected.config.id, f.other.id)
        await unaffected.finish()
        try await waitUntil { f.runtime.refreshingServerIDs.isEmpty }
        await batch.value
        f.assertCleared(f.first)
        f.assertCleared(f.second)
        XCTAssertEqual(f.runtime.statuses[f.other.id], .online)
    }

    func testSameReferenceKeyAndPassphraseChangesInvalidateAllConsumersOnly() async throws {
        let f = try fixture(shared: true)
        let key = SSHKeyRecord(name: "key", filePath: "", algorithm: "test", fingerprint: "test",
                               storageMode: .imported, hasPassphrase: true)
        f.context.insert(key)
        try f.context.save()
        var edit = MobileIdentityDraft(f.identity)
        edit.authentication = .privateKey
        edit.keyID = key.id
        try edit.save(f.identity, in: f.context, runtime: f.runtime, storage: f.storage)
        for account in [KeychainService.importedKeyAccount(for: key.id), KeychainService.passphraseAccount(for: key.id)] {
            let index = await f.engine.attempts.count
            f.start(f.first, keys: [key])
            f.start(f.second, keys: [key])
            f.start(f.other, keys: [key])
            let old = try await f.command(index)
            CredentialRevisionLedger.shared.bump(CredentialRevisionLedger.keychainKey(account))
            f.runtime.reconcileServers([f.first, f.second, f.other], identities: [f.identity], keys: [key], routes: [])
            XCTAssertEqual(f.runtime.refreshingServerIDs, [f.other.id])
            await old.finish(.authentication)
            let remaining = try await f.command(index + 1)
            XCTAssertEqual(remaining.config.id, f.other.id)
            await remaining.finish()
            try await waitUntil { f.runtime.refreshingServerIDs.isEmpty }
            f.assertCleared(f.first)
            f.assertCleared(f.second)
            XCTAssertEqual(f.runtime.statuses[f.other.id], .online)
        }
    }

    func testSavingPasswordDoesNotLiftManualHoldUntilSingleServerSampleSucceeds() async throws {
        let f = try fixture(shared: true)
        f.start(f.first, automatic: true)
        try await f.command(0).finish(.authentication)
        try await waitUntil { f.runtime.refreshingServerIDs.isEmpty }
        XCTAssertEqual(f.runtime.manualFailures[f.first.id], .authentication)
        var edit = MobileIdentityDraft(f.identity)
        edit.password = "replacement"
        try edit.save(f.identity, in: f.context, runtime: f.runtime, storage: f.storage)
        XCTAssertEqual(f.runtime.manualFailures[f.first.id], .configurationChanged)
        XCTAssertNil(f.start(f.first, automatic: true))
        var returned = false
        let batch = Task {
            await f.runtime.refreshAll(servers: [f.first], identities: [f.identity], keys: [], routes: [])
            returned = true
        }
        defer { batch.cancel() }
        try await waitUntil { returned }
        let attempts = await f.engine.attempts.count
        XCTAssertEqual(attempts, 1)
        f.start(f.first)
        try await f.command(1).finish(.timeout)
        try await waitUntil { f.runtime.refreshingServerIDs.isEmpty }
        XCTAssertEqual(f.runtime.manualFailures[f.first.id], .configurationChanged)
        XCTAssertEqual(f.runtime.errors[f.first.id], .timeout)
        XCTAssertNil(f.start(f.first, automatic: true))
        f.start(f.first)
        try await f.command(2).finish()
        try await waitUntil { f.runtime.refreshingServerIDs.isEmpty }
        XCTAssertNil(f.runtime.manualFailures[f.first.id])
        XCTAssertEqual(f.runtime.statuses[f.first.id], .online)
    }

    func testIdentitySwitchDiscardsOldTargetAndNeverWritesHiddenIndependentPassword() async throws {
        let f = try fixture()
        f.start(f.first)
        let running = try await f.command(0)
        var draft = MobileServerDraft(f.first)
        draft.password = "unused"
        draft.identityID = UUID()
        XCTAssertThrowsError(try draft.save(f.first, in: f.context, runtime: f.runtime, storage: f.storage))
        XCTAssertTrue(f.runtime.refreshingServerIDs.contains(f.first.id))
        draft.identityID = f.identity.id
        try draft.save(f.first, in: f.context, runtime: f.runtime, storage: f.storage)
        XCTAssertTrue(f.passwords.isEmpty)
        XCTAssertEqual(f.first.identityID, f.identity.id)
        f.assertCleared(f.first)
        await running.finish(.authentication)
        XCTAssertNotNil(f.start(f.first, automatic: true))
        let replacement = try await f.command(1)
        XCTAssertEqual(replacement.config.credentialID, f.identity.id)
        await replacement.finish()
        try await waitUntil { f.runtime.refreshingServerIDs.isEmpty }
        XCTAssertNil(f.runtime.manualFailures[f.first.id])
        XCTAssertEqual(f.runtime.statuses[f.first.id], .online)
    }

    func testMetadataAndPausingPreserveSingleServerRefreshAndExistingIdentity() async throws {
        let f = try fixture(shared: true)
        let original = try XCTUnwrap(f.start(f.first))
        let current = try await f.command(0)
        var server = MobileServerDraft(f.first)
        server.enableDashboardMonitor = false
        server.name = "renamed"
        try server.save(f.first, in: f.context, runtime: f.runtime, storage: f.storage)
        var identity = MobileIdentityDraft(f.identity)
        identity.notes = "metadata only"
        try identity.save(f.identity, in: f.context, runtime: f.runtime, storage: f.storage)
        f.runtime.reconcileServers([f.first, f.second, f.other], identities: [f.identity], keys: [], routes: [])
        XCTAssertEqual(f.start(f.first), original)
        await current.finish()
        try await waitUntil { f.runtime.refreshingServerIDs.isEmpty }
        XCTAssertFalse(f.first.enableDashboardMonitor)
        XCTAssertNotNil(f.first.lastSuccessfulMonitorAt)
        XCTAssertEqual(f.runtime.statuses[f.first.id], .online)
        XCTAssertNil(f.start(f.first, automatic: true))
    }

    func testFailedIdentityEditRestoresEveryConsumerAndRemovesNewPassword() throws {
        let f = try fixture(shared: true)
        let revision = f.identity.updatedAt
        let time = Date(timeIntervalSince1970: 300)
        for server in [f.first, f.second] {
            server.lastSuccessfulMonitorAt = time
            server.verificationStatus = .monitorReady
        }
        var edit = MobileIdentityDraft(f.identity)
        edit.username = "replacement"
        edit.password = "new"
        var storage = f.storage
        storage.save = { _ in throw EditTestError.rejected }
        XCTAssertThrowsError(try edit.save(f.identity, in: f.context, runtime: f.runtime, storage: storage))
        XCTAssertTrue(f.passwords.isEmpty)
        XCTAssertEqual(f.identity.username, "tester")
        XCTAssertEqual(f.identity.updatedAt, revision)
        for server in [f.first, f.second] {
            XCTAssertEqual(server.username, "tester")
            XCTAssertEqual(server.lastSuccessfulMonitorAt, time)
            XCTAssertEqual(server.verificationStatus, .monitorReady)
            XCTAssertNil(f.runtime.manualFailures[server.id])
        }
        XCTAssertFalse(f.context.hasChanges)
    }

    func testFailedEditorSaveRestoresPasswordAndPreservesUnrelatedPendingSample() throws {
        let f = try fixture()
        let original = f.first.host
        let time = Date(timeIntervalSince1970: 200)
        f.other.lastSuccessfulMonitorAt = time
        f.passwords[f.first.id] = "original"
        var edit = MobileServerDraft(f.first)
        edit.host = "edited.test"
        edit.password = "replacement"
        var storage = f.storage
        storage.save = { _ in throw EditTestError.rejected }
        XCTAssertThrowsError(try edit.save(f.first, in: f.context, runtime: f.runtime, storage: storage))
        XCTAssertEqual(f.first.host, original)
        XCTAssertEqual(f.passwords[f.first.id], "original")
        XCTAssertEqual(f.other.lastSuccessfulMonitorAt, time)
        XCTAssertNil(f.runtime.manualFailures[f.first.id])
        XCTAssertFalse(f.context.hasChanges)
    }

    func testModelAndPasswordRestoreFailureNeverExposeReplacementToOriginalServer() async throws {
        try await checkDoubleFailure(shared: false)
    }

    func testSharedIdentityDoubleFailureProtectsEveryConsumerAcrossReload() async throws {
        try await checkDoubleFailure(shared: true)
    }

    private func checkDoubleFailure(shared: Bool) async throws {
        let f = try fixture(shared: shared)
        let account = shared ? f.identity.id : f.first.id
        let consumers = shared ? [f.first, f.second] : [f.first]
        let time = Date(timeIntervalSince1970: 100)
        f.passwords[account] = "original"
        if shared {
            let key = SSHKeyRecord(name: "fixture", filePath: "", algorithm: "test", fingerprint: "test",
                                   storageMode: .imported)
            f.context.insert(key)
            f.identity.authentication = .keyThenPassword
            f.identity.sshKeyID = key.id
        }
        let keys = try f.context.fetch(FetchDescriptor<SSHKeyRecord>())
        for server in consumers {
            server.authentication = f.identity.authentication
            server.lastSuccessfulMonitorAt = time
            server.verificationStatus = .monitorReady
        }
        try f.context.save()
        for server in consumers { f.start(server, automatic: true, keys: keys) }
        f.start(f.other)
        let running = try await f.command(0)
        var storage = f.storage
        let write = storage.writePassword
        var sawReplacement = false
        var attemptedRestore = false
        storage.writePassword = { value, id in
            if value == "original" {
                attemptedRestore = true
                throw EditTestError.rejected
            }
            if value == "replacement" { sawReplacement = true }
            try write(value, id)
        }
        storage.save = { _ in throw EditTestError.rejected }
        if shared {
            var edit = MobileIdentityDraft(f.identity)
            edit.username = "new-login"
            edit.password = "replacement"
            XCTAssertThrowsError(try edit.save(f.identity, in: f.context, runtime: f.runtime, storage: storage))
        } else {
            var edit = MobileServerDraft(f.first)
            edit.host = "new.test"
            edit.password = "replacement"
            XCTAssertThrowsError(try edit.save(f.first, in: f.context, runtime: f.runtime, storage: storage))
        }
        XCTAssertTrue(attemptedRestore)
        XCTAssertFalse(sawReplacement)
        XCTAssertTrue(f.passwords[account]?.isEmpty == true)
        XCTAssertEqual(f.runtime.refreshingServerIDs, [f.other.id])
        await running.finish(shared ? .authentication : .sample)
        let unaffected = try await f.command(1)
        XCTAssertEqual(unaffected.config.id, f.other.id)
        await unaffected.finish()
        try await waitUntil { f.runtime.refreshingServerIDs.isEmpty }
        XCTAssertEqual(f.runtime.statuses[f.other.id], .online)
        for server in consumers {
            XCTAssertEqual(server.lastSuccessfulMonitorAt, time)
            XCTAssertEqual(server.verificationStatus, .monitorReady)
            XCTAssertNil(f.runtime.statuses[server.id])
            XCTAssertNil(f.runtime.errors[server.id])
            XCTAssertNil(f.runtime.snapshots[server.id])
            XCTAssertEqual(f.runtime.manualFailures[server.id], .configurationChanged)
        }
        let reloaded = ModelContext(f.container)
        let records = try reloaded.fetch(FetchDescriptor<ServerRecord>()).filter { $0.id != f.other.id }
        let identity = try XCTUnwrap(reloaded.fetch(FetchDescriptor<IdentityRecord>()).first)
        let reloadedKeys = try reloaded.fetch(FetchDescriptor<SSHKeyRecord>())
        XCTAssertEqual(identity.username, "tester")
        XCTAssertEqual(records.first { $0.id == f.first.id }?.host, "first.test")
        XCTAssertTrue(records.allSatisfy { $0.username == "tester" })

        // New runtimes have no in-memory hold. Each origin must independently
        // stop at the production credential gate before a transport starts.
        let targets = records.filter { ($0.identityID ?? $0.id) == account }
        XCTAssertEqual(targets.count, consumers.count)
        let engine = EditorCredentialEngine { f.passwords[$0] }
        let runtime = MobileRuntime(engine: engine, trustBroker: MobileHostTrustBroker(store: f.store))
        for automatic in [true, false] {
            let fresh = MobileRuntime(engine: engine, trustBroker: MobileHostTrustBroker(store: f.store))
            await fresh.refreshAll(servers: targets, identities: [identity], keys: reloadedKeys, routes: [], automatic: automatic)
            for server in targets { XCTAssertEqual(fresh.manualFailures[server.id], .missingCredential) }
        }
        for server in targets {
            XCTAssertNotNil(runtime.refresh(server: server, identities: [identity], keys: reloadedKeys, routes: []))
        }
        try await waitUntil { runtime.refreshingServerIDs.isEmpty }
        for server in targets { XCTAssertEqual(runtime.manualFailures[server.id], .missingCredential) }
        let attempts = await engine.attempts
        let connected = await engine.connected
        XCTAssertEqual(attempts, targets.count * 3)
        XCTAssertTrue(connected.isEmpty)

        if shared {
            var repair = MobileIdentityDraft(identity)
            repair.password = "repaired"
            try repair.save(identity, in: reloaded, runtime: runtime, storage: f.storage)
        } else {
            let server = try XCTUnwrap(targets.first)
            var repair = MobileServerDraft(server)
            repair.password = "repaired"
            try repair.save(server, in: reloaded, runtime: runtime, storage: f.storage)
        }
        await runtime.refreshAll(servers: targets, identities: [identity], keys: reloadedKeys, routes: [], automatic: true)
        let beforeConfirmation = await engine.attempts
        XCTAssertEqual(beforeConfirmation, attempts)
        for server in targets {
            XCTAssertEqual(runtime.manualFailures[server.id], .configurationChanged)
            XCTAssertNotNil(runtime.refresh(server: server, identities: [identity], keys: reloadedKeys, routes: []))
        }
        try await waitUntil { runtime.refreshingServerIDs.isEmpty }
        for server in targets {
            XCTAssertNil(runtime.manualFailures[server.id])
            XCTAssertEqual(runtime.statuses[server.id], .online)
        }
        let repaired = await engine.connected
        XCTAssertEqual(Set(repaired), Set(targets.map(\.id)))
    }

    func testFailedPasswordRestoreBlocksImmediateRepairUntilSingleServerSample() async throws {
        for shared in [false, true] {
            try await checkPasswordRecovery(shared: shared, finalWriteApplied: false)
        }
    }

    func testUnconfirmedPasswordCommitRequiresEachConsumerToProduceItsOwnSample() async throws {
        for shared in [false, true] {
            try await checkPasswordRecovery(shared: shared, finalWriteApplied: true)
        }
    }

    private func checkPasswordRecovery(shared: Bool, finalWriteApplied: Bool) async throws {
        let f = try fixture(shared: shared)
        let account = shared ? f.identity.id : f.first.id
        let consumers = shared ? [f.first, f.second] : [f.first]
        f.passwords[account] = "original"
        f.passwords[f.other.id] = "other"
        let engine = EditorCredentialEngine { f.passwords[$0] }
        let runtime = MobileRuntime(engine: engine, trustBroker: MobileHostTrustBroker(store: f.store))
        await runtime.refreshAll(servers: consumers + [f.other], identities: [f.identity], keys: [], routes: [], automatic: true)
        let initialAttempts = await engine.attempts
        XCTAssertEqual(initialAttempts, consumers.count + 1)
        for server in consumers + [f.other] { XCTAssertEqual(runtime.statuses[server.id], .online) }
        let otherSample = try XCTUnwrap(runtime.snapshots[f.other.id]?.capturedAt)

        func save(_ password: String, storage: MobileEditorStorage, changeDestination: Bool) throws {
            if shared {
                var edit = MobileIdentityDraft(f.identity)
                if changeDestination { edit.username = "new-login" }
                edit.password = password
                try edit.save(f.identity, in: f.context, runtime: runtime, storage: storage)
            } else {
                var edit = MobileServerDraft(f.first)
                if changeDestination { edit.host = "new.test" }
                edit.password = password
                try edit.save(f.first, in: f.context, runtime: runtime, storage: storage)
            }
        }

        var storage = f.storage
        let write = storage.writePassword
        storage.writePassword = { value, id in
            if !finalWriteApplied && value == "original" { throw EditTestError.rejected }
            try write(value, id)
            if finalWriteApplied && value == "replacement" { throw EditTestError.rejected }
        }
        if !finalWriteApplied { storage.save = { _ in throw EditTestError.rejected } }
        XCTAssertThrowsError(try save("replacement", storage: storage, changeDestination: true))
        XCTAssertEqual(f.passwords[account], finalWriteApplied ? "replacement" : "")
        for server in consumers {
            XCTAssertEqual(runtime.manualFailures[server.id], .configurationChanged)
            XCTAssertNil(runtime.errors[server.id])
            XCTAssertNil(runtime.statuses[server.id])
            XCTAssertNil(runtime.snapshots[server.id])
        }
        // A committed password is already usable. A failed restore is repaired
        // immediately, before the monitor can discover the empty marker.
        if finalWriteApplied {
            await runtime.refreshAll(servers: consumers, identities: [f.identity], keys: [], routes: [], automatic: true)
            let attempts = await engine.attempts
            XCTAssertEqual(attempts, initialAttempts)
        }
        try save("repaired", storage: f.storage, changeDestination: false)
        runtime.suspendForBackground()
        runtime.resumeFromBackground()
        runtime.reconcileServers(consumers + [f.other], identities: [f.identity])
        await runtime.refreshAll(servers: consumers, identities: [f.identity], keys: [], routes: [], automatic: true)
        await runtime.refreshAll(servers: consumers, identities: [f.identity], keys: [], routes: [])
        let beforeConfirmation = await engine.attempts
        XCTAssertEqual(beforeConfirmation, initialAttempts)
        for server in consumers { XCTAssertEqual(runtime.manualFailures[server.id], .configurationChanged) }
        XCTAssertNil(runtime.manualFailures[f.other.id])
        XCTAssertEqual(runtime.snapshots[f.other.id]?.capturedAt, otherSample)

        await engine.timeoutNextAttempt()
        XCTAssertNotNil(runtime.refresh(server: f.first, identities: [f.identity], keys: [], routes: []))
        try await waitUntil { runtime.refreshingServerIDs.isEmpty }
        XCTAssertEqual(runtime.errors[f.first.id], .timeout)
        XCTAssertEqual(runtime.manualFailures[f.first.id], .configurationChanged)
        await runtime.refreshAll(servers: consumers, identities: [f.identity], keys: [], routes: [], failedOnly: true)
        let afterTimeout = await engine.attempts
        XCTAssertEqual(afterTimeout, initialAttempts + 1)
        for server in consumers {
            XCTAssertEqual(runtime.manualFailures[server.id], .configurationChanged)
            XCTAssertNotNil(runtime.refresh(server: server, identities: [f.identity], keys: [], routes: []))
            try await waitUntil { runtime.refreshingServerIDs.isEmpty }
            XCTAssertEqual(runtime.statuses[server.id], .online)
            XCTAssertNotNil(runtime.snapshots[server.id])
            XCTAssertNil(runtime.manualFailures[server.id])
            if server.id == f.first.id {
                await runtime.refreshAll(servers: consumers, identities: [f.identity], keys: [], routes: [], automatic: true)
                let attempts = await engine.attempts
                XCTAssertEqual(attempts, initialAttempts + 3)
            }
        }
    }

    func testEmptyPasswordBlocksBothPasswordModesButDoesNotDisableKeyOnlyLogin() throws {
        let f = try fixture()
        for authentication in [AuthenticationMethod.password, .keyThenPassword] {
            f.first.authentication = authentication
            let config = f.first.connectionConfig
            XCTAssertThrowsError(try MobilePasswordCredential.read(for: config) { _ in "" }) { error in
                XCTAssertEqual(error as? RemoteConnectionFailure, .missingCredential)
            }
            XCTAssertThrowsError(try MobilePasswordCredential.read(for: config) { _ in throw EditTestError.rejected })
            XCTAssertEqual(try MobilePasswordCredential.read(for: config) { _ in "valid" }, "valid")
            if authentication == .keyThenPassword {
                XCTAssertNil(try MobilePasswordCredential.read(for: config) { _ in nil })
            } else {
                XCTAssertThrowsError(try MobilePasswordCredential.read(for: config) { _ in nil })
            }
        }
        f.first.authentication = .privateKey
        XCTAssertNil(try MobilePasswordCredential.read(for: f.first.connectionConfig) { _ in
            XCTFail("Private-key-only authentication must not look up a password")
            return nil
        })
    }

    func testMarkerWriteOrVerificationFailureCannotCommitANewDestination() throws {
        for failure in ["write", "partial", "unchanged", "read"] {
            let f = try fixture()
            let id = f.first.id
            f.passwords[id] = "original"
            var draft = MobileServerDraft(f.first)
            draft.host = "new.test"
            draft.password = "replacement"
            var storage = f.storage
            let write = storage.writePassword
            storage.writePassword = { value, account in
                if value.isEmpty {
                    if failure == "write" { throw EditTestError.rejected }
                    if failure == "unchanged" { return }
                    try write(value, account)
                    if failure == "partial" { throw EditTestError.rejected }
                } else {
                    XCTAssertEqual(value, "original")
                    try write(value, account)
                }
            }
            var reads = 0
            storage.readPassword = { account in
                reads += 1
                if failure == "read", reads == 2 { throw EditTestError.rejected }
                return f.passwords[account]
            }
            storage.save = { _ in XCTFail("Model saved without first disabling the credential") }
            XCTAssertThrowsError(try draft.save(f.first, in: f.context, runtime: f.runtime, storage: storage))
            XCTAssertEqual(f.first.host, "first.test")
            XCTAssertEqual(f.passwords[id], "original")
            XCTAssertNil(f.runtime.manualFailures[id])
            XCTAssertFalse(f.context.hasChanges)
        }
    }

    func testFinalWriteFailureCompensatesModelBeforeReenablingOriginalPassword() throws {
        let f = try fixture()
        let id = f.first.id
        f.passwords[id] = "original"
        let time = Date(timeIntervalSince1970: 100)
        f.first.lastSuccessfulMonitorAt = time
        var draft = MobileServerDraft(f.first)
        draft.host = "new.test"
        draft.password = "replacement"
        var saves = 0
        var storage = f.storage
        storage.save = { context in
            XCTAssertTrue(f.passwords[id]?.isEmpty == true)
            try context.save()
            saves += 1
        }
        let write = storage.writePassword
        storage.writePassword = { value, account in
            if value == "replacement" {
                XCTAssertEqual(saves, 1)
                throw EditTestError.rejected
            }
            if value == "original" { XCTAssertEqual(saves, 2) }
            try write(value, account)
        }
        XCTAssertThrowsError(try draft.save(f.first, in: f.context, runtime: f.runtime, storage: storage))
        XCTAssertEqual(saves, 2)
        XCTAssertEqual(f.first.host, "first.test")
        XCTAssertEqual(f.first.lastSuccessfulMonitorAt, time)
        XCTAssertEqual(f.passwords[id], "original")
        XCTAssertNil(f.runtime.manualFailures[id])
        let stored = try ModelContext(f.container).fetch(FetchDescriptor<ServerRecord>())
        XCTAssertEqual(stored.first { $0.id == id }?.host, "first.test")
    }

    func testUncertainFinalWriteAndFailedCompensationNeverRestoreOldDestination() throws {
        for failure in ["unreadable", "committed", "compensation"] {
            let f = try fixture(shared: true)
            let id = f.identity.id
            f.passwords[id] = "original"
            var draft = MobileIdentityDraft(f.identity)
            draft.username = "new-login"
            draft.password = "replacement"
            var storage = f.storage
            let write = storage.writePassword
            var attempted = false
            storage.writePassword = { value, account in
                XCTAssertNotEqual(value, "original")
                if value == "replacement" {
                    attempted = true
                    if failure != "compensation" { try write(value, account) }
                    throw EditTestError.rejected
                }
                try write(value, account)
            }
            storage.readPassword = { account in
                if attempted, failure == "unreadable" { throw EditTestError.rejected }
                return f.passwords[account]
            }
            storage.save = { context in
                if attempted { throw EditTestError.rejected }
                try context.save()
            }
            XCTAssertThrowsError(try draft.save(f.identity, in: f.context, runtime: f.runtime, storage: storage))
            XCTAssertTrue(attempted)
            XCTAssertEqual(f.identity.username, "new-login")
            XCTAssertEqual(f.first.username, "new-login")
            XCTAssertEqual(f.second.username, "new-login")
            XCTAssertEqual(f.other.username, "tester")
            XCTAssertEqual(f.passwords[id], failure == "compensation" ? "" : "replacement")
            XCTAssertEqual(f.runtime.manualFailures[f.first.id], .configurationChanged)
            XCTAssertEqual(f.runtime.manualFailures[f.second.id], .configurationChanged)
            XCTAssertNil(f.runtime.manualFailures[f.other.id])
            let reload = ModelContext(f.container)
            XCTAssertEqual(try reload.fetch(FetchDescriptor<IdentityRecord>()).first?.username, "new-login")
            let consumers = try reload.fetch(FetchDescriptor<ServerRecord>()).filter { $0.identityID == id }
            XCTAssertEqual(consumers.count, 2)
            XCTAssertTrue(consumers.allSatisfy { $0.username == "new-login" })
        }
    }

    func testNewServerAndIdentityNeverLeavePartialModelsAfterWriteOrSaveFailure() throws {
        let f = try fixture()
        var server = MobileServerDraft(nil)
        server.host = "new.test"
        server.username = "login"
        server.password = "new"
        var identity = MobileIdentityDraft(nil)
        identity.name = "New"
        identity.username = "login"
        identity.password = "new"
        for failDuringWrite in [true, false] {
            var storage = f.storage
            let write = storage.writePassword
            storage.writePassword = { value, id in
                try write(value, id)
                if failDuringWrite { throw EditTestError.rejected }
            }
            storage.save = { _ in throw EditTestError.rejected }
            XCTAssertThrowsError(try server.save(nil, in: f.context, runtime: f.runtime, storage: storage))
            XCTAssertThrowsError(try identity.save(nil, in: f.context, runtime: f.runtime, storage: storage))
            XCTAssertTrue(f.passwords.isEmpty)
            XCTAssertFalse(f.context.hasChanges)
            XCTAssertEqual(try f.context.fetchCount(FetchDescriptor<ServerRecord>()), 3)
            XCTAssertEqual(try f.context.fetchCount(FetchDescriptor<IdentityRecord>()), 1)
        }
    }

    func testOldEditorCannotMoveANewerPasswordBackToItsOriginalTarget() throws {
        let f = try fixture()
        var sameContext = MobileServerDraft(f.first)
        sameContext.notes = "metadata"
        let secondContext = ModelContext(f.container)
        let old = try XCTUnwrap(secondContext.fetch(FetchDescriptor<ServerRecord>()).first { $0.id == f.first.id })
        var stale = MobileServerDraft(old)
        stale.password = "old"
        var updated = MobileServerDraft(f.first)
        updated.host = "replacement.test"
        updated.password = "current"
        try updated.save(f.first, in: f.context, runtime: f.runtime, storage: f.storage)
        XCTAssertThrowsError(try sameContext.save(f.first, in: f.context, runtime: f.runtime, storage: f.storage))
        XCTAssertThrowsError(try stale.save(old, in: secondContext, runtime: f.runtime, storage: f.storage))
        XCTAssertEqual(f.first.host, "replacement.test")
        XCTAssertEqual(f.passwords[f.first.id], "current")
    }

    func testServerDraftRejectsPasswordOnlyRotationBeforeMovingOrOverwritingCredential() throws {
        for separateContext in [false, true] {
            for overwrite in [false, true] {
                let f = try fixture()
                let context = separateContext ? ModelContext(f.container) : f.context
                let record = try XCTUnwrap(context.fetch(FetchDescriptor<ServerRecord>()).first { $0.id == f.first.id })
                var stale = MobileServerDraft(record)
                if overwrite { stale.password = "stale" }
                else { stale.host = "different.test" }
                var pendingOther = MobileServerDraft(f.other)
                var rotation = MobileServerDraft(f.first)
                rotation.password = "current"
                try rotation.save(f.first, in: f.context, runtime: f.runtime, storage: f.storage)
                XCTAssertThrowsError(try stale.save(record, in: context, runtime: f.runtime, storage: f.storage))
                XCTAssertEqual(f.passwords[f.first.id], "current")
                XCTAssertEqual(record.host, "first.test")
                let fresh = ModelContext(f.container)
                XCTAssertEqual(try fresh.fetch(FetchDescriptor<ServerRecord>()).first { $0.id == f.first.id }?.host, "first.test")
                pendingOther.notes = "unrelated"
                try pendingOther.save(f.other, in: f.context, runtime: f.runtime, storage: f.storage)
                XCTAssertEqual(f.other.notes, "unrelated")
            }
        }
    }

    func testSharedPasswordOnlyRotationRejectsOldIdentityAndConsumerDrafts() throws {
        for separateContext in [false, true] {
            for overwrite in [false, true] {
                let f = try fixture(shared: true)
                let context = separateContext ? ModelContext(f.container) : f.context
                let identity = try XCTUnwrap(context.fetch(FetchDescriptor<IdentityRecord>()).first)
                let consumer = try XCTUnwrap(context.fetch(FetchDescriptor<ServerRecord>()).first { $0.id == f.first.id })
                var stale = MobileIdentityDraft(identity)
                if overwrite { stale.password = "stale" }
                else { stale.username = "different-login" }
                var oldConsumer = MobileServerDraft(consumer)
                oldConsumer.host = "different.test"
                var rotation = MobileIdentityDraft(f.identity)
                rotation.password = "current"
                try rotation.save(f.identity, in: f.context, runtime: f.runtime, storage: f.storage)
                XCTAssertThrowsError(try stale.save(identity, in: context, runtime: f.runtime, storage: f.storage))
                XCTAssertThrowsError(try oldConsumer.save(consumer, in: context, runtime: f.runtime, storage: f.storage))
                XCTAssertEqual(f.passwords[f.identity.id], "current")
                let fresh = ModelContext(f.container)
                XCTAssertEqual(try fresh.fetch(FetchDescriptor<IdentityRecord>()).first?.username, "tester")
                let servers = try fresh.fetch(FetchDescriptor<ServerRecord>())
                XCTAssertTrue(servers.allSatisfy { $0.username == "tester" })
                XCTAssertEqual(servers.first { $0.id == f.first.id }?.host, "first.test")
                XCTAssertEqual(servers.first { $0.id == f.other.id }?.host, "other.test")
            }
        }
    }

    func testReentrantEditorAndNewerCredentialAreNeverOverwritten() throws {
        let f = try fixture(shared: true)
        let account = f.identity.id
        f.passwords[account] = "original"
        var draft = MobileIdentityDraft(f.identity)
        draft.username = "new-login"
        draft.password = "replacement"
        var storage = f.storage
        var reentered = false
        let write = storage.writePassword
        storage.writePassword = { value, id in
            if value.isEmpty {
                reentered = true
                var nested = MobileIdentityDraft(f.identity)
                nested.password = "other"
                XCTAssertThrowsError(try nested.save(f.identity, in: f.context, runtime: f.runtime, storage: f.storage))
            }
            try write(value, id)
        }
        storage.save = { context in
            try context.save()
            f.passwords[account] = "newer"
        }
        XCTAssertThrowsError(try draft.save(f.identity, in: f.context, runtime: f.runtime, storage: storage))
        XCTAssertTrue(reentered)
        XCTAssertEqual(f.passwords[account], "newer")
        XCTAssertEqual(f.identity.username, "new-login")
        XCTAssertEqual(f.runtime.manualFailures[f.first.id], .configurationChanged)
        XCTAssertEqual(f.runtime.manualFailures[f.second.id], .configurationChanged)
    }

    private func fixture(shared: Bool = false, verifyHost: Bool = false) throws -> EditorFixture {
        let fixture = try EditorFixture(shared: shared, verifyHost: verifyHost)
        addTeardownBlock { await fixture.close() }
        return fixture
    }
}

private enum EditTestError: Error { case rejected, timeout }

@MainActor
private func waitUntil(
    file: StaticString = #filePath, line: UInt = #line,
    _ condition: @MainActor () async -> Bool
) async throws {
    for _ in 0..<500 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("Timed out waiting for the monitor", file: file, line: line)
    throw EditTestError.timeout
}

@MainActor
private final class EditorFixture {
    let container: ModelContainer
    let context: ModelContext
    let runtime: MobileRuntime
    let engine: EditorEngine
    let first: ServerRecord
    let second: ServerRecord
    let other: ServerRecord
    let identity = IdentityRecord(name: "Shared", username: "tester", authentication: .password)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("EditorTrust-\(UUID().uuidString)")
    let store: TrustedHostFileStore
    var passwords: [UUID: String] = [:]
    var storage: MobileEditorStorage {
        MobileEditorStorage(
            readPassword: { self.passwords[$0] },
            writePassword: { password, id in
                self.passwords[id] = password
                CredentialRevisionLedger.shared.bump(CredentialRevisionLedger.keychainKey(id.uuidString))
            },
            removePassword: { self.passwords[$0] = nil }
        )
    }

    init(shared: Bool, verifyHost: Bool) throws {
        container = try ModelContainer(
            for: ServerRecord.self, IdentityRecord.self, SSHKeyRecord.self, ConnectionRouteRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        )
        context = ModelContext(container)
        let id = shared ? identity.id : nil
        first = ServerRecord(name: "first", host: "first.test", username: "tester", authentication: .password, identityID: id)
        second = ServerRecord(name: "second", host: "second.test", username: "tester", authentication: .password, identityID: id)
        other = ServerRecord(name: "other", host: "other.test", username: "tester", authentication: .password)
        engine = EditorEngine(verifyHost: verifyHost)
        store = TrustedHostFileStore(knownHostsURL: url)
        runtime = MobileRuntime(engine: engine, trustBroker: MobileHostTrustBroker(store: store),
                                maxConcurrentMonitors: verifyHost ? 3 : 1)
        context.insert(identity)
        for server in [first, second, other] { context.insert(server) }
        try context.save()
    }

    @discardableResult
    func start(_ server: ServerRecord, automatic: Bool = false, keys: [SSHKeyRecord] = []) -> UUID? {
        runtime.refresh(server: server, identities: [identity], keys: keys, routes: [], automatic: automatic)
    }

    func command(_ index: Int) async throws -> EditorAttempt {
        try await waitUntil { await self.engine.attempts.count > index }
        let attempt = await engine.attempts[index]
        try await waitUntil { await attempt.executing }
        return attempt
    }

    func assertCleared(_ server: ServerRecord, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(runtime.snapshots[server.id], file: file, line: line)
        XCTAssertNil(runtime.statuses[server.id], file: file, line: line)
        XCTAssertNil(runtime.errors[server.id], file: file, line: line)
        XCTAssertNil(runtime.manualFailures[server.id], file: file, line: line)
        XCTAssertNil(server.lastSuccessfulMonitorAt, file: file, line: line)
        XCTAssertNil(server.lastConnectedAt, file: file, line: line)
        XCTAssertEqual(server.verificationStatus, .unverified, file: file, line: line)
    }

    func close() async {
        runtime.suspendForBackground()
        for attempt in await engine.attempts { await attempt.finish() }
        try? FileManager.default.removeItem(at: url)
    }
}

private actor EditorCredentialEngine: RemoteConnectionEngine {
    nonisolated let capabilities = PlatformCapabilities.mobile
    private let lookup: @MainActor @Sendable (UUID) -> String?
    private(set) var attempts = 0
    private(set) var connected: [UUID] = []
    private var nextResult = EditorAttempt.Result.sample

    init(lookup: @escaping @MainActor @Sendable (UUID) -> String?) { self.lookup = lookup }

    func timeoutNextAttempt() { nextResult = .timeout }

    func connect(_ config: ServerConnectionConfig, trustHandler: @escaping RemoteHostTrustHandler) async throws -> any RemoteSession {
        attempts += 1
        let value = await lookup(config.credentialID)
        _ = try MobilePasswordCredential.read(for: config) { _ in value }
        connected.append(config.id)
        let session = EditorAttempt(config)
        let result = nextResult
        nextResult = .sample
        await session.finish(result)
        return session
    }
}

private actor EditorEngine: RemoteConnectionEngine {
    nonisolated let capabilities = PlatformCapabilities.mobile
    let verifyHost: Bool
    private(set) var attempts: [EditorAttempt] = []

    init(verifyHost: Bool) { self.verifyHost = verifyHost }

    func connect(_ config: ServerConnectionConfig, trustHandler: @escaping RemoteHostTrustHandler) async throws -> any RemoteSession {
        let attempt = EditorAttempt(config)
        attempts.append(attempt)
        if verifyHost {
            let key = RemoteHostKeyPresentation(host: config.host, port: config.port, algorithm: "ssh-ed25519",
                                                keyBlob: Data(config.host.utf8))
            guard try await trustHandler(key) != .reject else { throw RemoteConnectionFailure.hostKeyRejected }
        }
        return attempt
    }
}

private actor EditorAttempt: RemoteSession {
    enum Result: Sendable { case sample, timeout, authentication }
    nonisolated let config: ServerConnectionConfig
    private(set) var executing = false
    private(set) var closed = false
    private var continuation: CheckedContinuation<Result, Never>?
    private var result: Result?

    init(_ config: ServerConnectionConfig) { self.config = config }

    // Deliberately ignore cancellation to deliver an old success or failure
    // after the editor has already replaced this request.
    func execute(_ command: String, timeout: TimeInterval, maxOutputBytes: Int) async throws -> RemoteCommandResult {
        executing = true
        let response: Result
        if let result { response = result }
        else { response = await withCheckedContinuation { continuation = $0 } }
        switch response {
        case .sample: return RemoteCommandResult(stdout: Data("cpu=12\nmem_total_kb=1024\n".utf8), stderr: Data(), exitCode: 0)
        case .timeout: throw RemoteConnectionFailure.timedOut
        case .authentication: throw RemoteConnectionFailure.authenticationFailed
        }
    }

    func finish(_ response: Result = .sample) {
        guard result == nil else { return }
        result = response
        continuation?.resume(returning: response)
        continuation = nil
    }

    func close() { closed = true }
    func openShell(dimensions: RemoteShellDimensions) async throws -> any RemoteShellSession {
        throw RemoteConnectionFailure.unsupported("test")
    }
    func openSFTP() async throws -> any RemoteFileClient { throw RemoteConnectionFailure.unsupported("test") }
}
