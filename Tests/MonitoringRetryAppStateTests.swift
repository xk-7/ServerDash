import Combine
import SwiftData
import XCTest
@testable import ServerDash

extension AppState {
    /// Synchronous fixture samples describe the currently registered target.
    /// Delayed deliveries must pass the version taken before the edit.
    func applyValidatedSnapshot(_ snapshot: ServerSnapshot, to server: ServerRecord) {
        applyValidatedSnapshot(snapshot, to: server, generation: monitoringGeneration(for: server))
    }
}

#if DEBUG
@MainActor
final class MonitoringRetryAppStateTests: XCTestCase {
    func testWindowReplacesResultsOnlyAfterTheSchedulerMakesItsFirstReservation() async throws {
        enum Boundary: CaseIterable { case suspended, cancelled, noLongerEligible, suspendedAfterReservation }
        for boundary in Boundary.allCases {
            let host = server()
            let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
            let probe = RetryAppProbe()
            let app = await makeApp(probe, servers: [host], clock: clock)
            defer { probe.close(); _ = app.beginShutdownStateTransition() }
            probe.results[host.id] = .failure(.timeout)
            await app.refresh(host)
            let scope = DashboardAttentionScope(inputs: [DashboardServerMetadataInput(server: host)], indices: [0])
            var window = DashboardRetryState()
            func prepare() throws -> DashboardRetryState.Batch {
                try XCTUnwrap(window.prepare(
                    scope: scope, monitoring: "all", servers: [host], clock: app.attentionClock,
                    generation: { app.monitoringGeneration(for: $0) }
                ))
            }
            clock.advance(by: 1)
            let first = try prepare()
            let firstResults = await app.retryMonitoring(batch: first) { window.accept(first) }
            window.finish(first, outcomes: firstResults)
            let completed = try XCTUnwrap(window.latest)
            XCTAssertEqual(completed.rows.first?.outcome, .failure(.timeout))
            let next = try prepare()
            XCTAssertEqual(window.latest, completed)
            if boundary == .suspended { app.setMonitoringSleeping(true) }
            if boundary == .noLongerEligible { host.enableDashboardMonitor = false }
            var accepted = 0
            let task = Task {
                if boundary == .cancelled { withUnsafeCurrentTask { $0?.cancel() } }
                return await app.retryMonitoring(batch: next) {
                    accepted += 1
                    window.accept(next)
                }
            }
            defer { task.cancel() }
            if boundary == .suspendedAfterReservation {
                try await wait { app.isRefreshing(host) }
                XCTAssertEqual(window.latest?.id, next.id)
                XCTAssertTrue(window.latest?.isRunning == true)
                app.setMonitoringSleeping(true)
            }
            let outcomes = await task.value
            window.finish(next, outcomes: outcomes)
            if boundary == .suspendedAfterReservation {
                XCTAssertEqual(accepted, 1)
                XCTAssertEqual(window.latest?.id, next.id)
                XCTAssertEqual(window.latest?.rows.first?.outcome, .skipped(.suspended))
                XCTAssertEqual(window.summary, .init(succeeded: 0, unsuccessful: 0, skipped: 1))
            } else {
                XCTAssertEqual(accepted, 0, "\(boundary)")
                XCTAssertEqual(window.latest, completed, "\(boundary)")
                XCTAssertEqual(window.summary, completed.summary)
            }
            XCTAssertEqual(probe.ids, [host.id, host.id])
            XCTAssertFalse(app.isRefreshing(host))
        }
    }

    func testFiveHostRetryCapturesActualAttemptsClickExclusionsAndQueuedRecovery() async throws {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let success = server(), authentication = server(), busy = server(), key = server(), recovered = server()
        let hosts = [success, authentication, busy, key, recovered]
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: hosts, clock: clock)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        for host in hosts {
            probe.results[host.id] = host === key
                ? .failure(.hostKeyChanged(oldFingerprint: "private-old", newFingerprint: "private-new"))
                : .failure(.timeout)
            clock.advance(by: 1)
            await app.refresh(host)
        }

        probe.hold.insert(busy.id)
        clock.advance(by: 1)
        let existing = Task { await app.refresh(busy) }
        try await wait { probe.isWaiting(busy.id) }
        let inputs = hosts.map { DashboardServerMetadataInput(server: $0) }
        let selection = DashboardAttentionScope(inputs: inputs, indices: Array(inputs.indices)).resolve(
            monitoring: "attention", attentionIDs: app.attentionClock.attentionIDs,
            retryableIDs: app.attentionClock.retryableIDs, busyIDs: app.attentionClock.busyAttentionIDs
        )
        var state = DashboardRetryState()
        let batch = try XCTUnwrap(state.begin(selection, suspended: false, now: clock.now()) { id in
            guard let host = hosts.first(where: { $0.id == id }),
                  let generation = app.monitoringGeneration(for: host) else { return nil }
            return DashboardRetryTarget(
                name: host.name, host: host.host, generation: generation,
                attention: app.attentionClock.attention(for: id), isBusy: app.isRefreshing(host)
            )
        })
        XCTAssertEqual(batch.serverIDs, [success.id, authentication.id, recovered.id])
        probe.results[success.id] = .success(sample(20))
        probe.results[authentication.id] = .failure(.authenticationFailed)
        let task = Task { await app.retryMonitoring(batch: batch) }
        defer { task.cancel() }
        try await wait { app.isRefreshing(recovered) }
        // The limiter still holds all three requests. A real, independently
        // validated sample for the same target arrives before dispatch.
        app.applyValidatedSnapshot(sample(21), to: recovered)
        await app.reconcileMonitoringMembership()
        clock.advance(by: 1)
        await app.reconcileMonitoringMembership()
        try await wait { app.status(for: success) == .online }
        clock.advance(by: 1)
        await app.reconcileMonitoringMembership()
        let results = await task.value
        state.finish(batch, outcomes: results)
        let record = try XCTUnwrap(state.latest)
        XCTAssertEqual(record.rows.map(\.id), hosts.map(\.id))
        XCTAssertEqual(record.rows.map(\.outcome), [
            .success, .failure(.authentication), .skipped(.busy),
            .skipped(.protected(.hostKeyChanged)), .skipped(.recoveredElsewhere)
        ])
        XCTAssertEqual(record.rows.map(\.attempted), [true, true, false, false, false])
        XCTAssertEqual(record.summary, .init(succeeded: 1, unsuccessful: 1, skipped: 3))
        XCTAssertEqual(probe.ids, hosts.map(\.id) + [busy.id, success.id, authentication.id])
        XCTAssertEqual(probe.interactive.suffix(2), [false, false])
        XCTAssertTrue(app.isRefreshing(busy))
        XCTAssertEqual(app.monitoringGeneration(for: recovered), batch.generations[recovered.id])
        probe.finish(busy.id, with: .success(sample(22)))
        await existing.value
        XCTAssertEqual(state.latest, record)
    }

    func testSavedEditorAndSSHOnlyValidationCannotRecoverAQueuedMonitorRetry() async throws {
        for status in [ServerVerificationStatus.unverified, .sshReady] {
            let container = try PersistenceController.makeInMemoryContainer()
            let context = container.mainContext
            let host = server()
            context.insert(host)
            try context.save()
            let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
            let probe = RetryAppProbe()
            let app = await makeApp(probe, servers: [host], clock: clock)
            defer { probe.close(); _ = app.beginShutdownStateTransition() }
            if status == .sshReady { app.applyValidatedSnapshot(sample(1), to: host) }
            probe.results[host.id] = .failure(.timeout)
            await app.refresh(host)
            let previous = host.lastSuccessfulMonitorAt
            let batch = try detailedBatch([host], in: app)
            let retry = Task { await app.retryMonitoring(batch: batch) }
            defer { retry.cancel() }
            try await wait { app.isRefreshing(host) }

            host.notes = "Saved without collecting a sample"
            let advanced = SSHAdvancedSettingsDraft.legacyDefault
            var config = host.connectionConfig
            config.advancedSettings = advanced
            config.connectTimeout = TimeInterval(advanced.connectTimeout)
            config.sshKeyID = host.id
            try ServerEditorPersistence.saveEditor(
                host, status: status, advanced: advanced, config: config, credentialsChanged: false,
                context: context, appState: app
            )
            clock.advance(by: 1)
            await app.reconcileMonitoringMembership()
            let results = await retry.value
            let persisted = try XCTUnwrap(ModelContext(container).fetch(FetchDescriptor<ServerRecord>()).first)
            XCTAssertEqual(persisted.notes, host.notes)
            XCTAssertEqual(persisted.verificationStatus, status)
            XCTAssertEqual(persisted.lastSuccessfulMonitorAt, previous)
            XCTAssertEqual(previous, status == .sshReady ? sample(1).capturedAt : nil)
            XCTAssertEqual(results, [host.id: .skipped(.targetChanged)])
            XCTAssertEqual(app.attentionClock.attention(for: host.id), .failed(.timeout))
            XCTAssertFalse(app.isRefreshing(host))
            XCTAssertEqual(probe.ids, [host.id])
        }
    }

    // Inject samples only here to exercise attribution independently of editor actions.
    func testEditorPersistenceAttributesOnlyAValidatedSampleForTheOriginalQueuedTarget() async throws {
        enum Edit: CaseIterable { case matching, moved, rotated, alteredSettings, sshOnly, invalid }
        for edit in Edit.allCases {
            let container = try PersistenceController.makeInMemoryContainer()
            let context = container.mainContext
            let host = server()
            context.insert(host)
            try context.save()
            let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
            let probe = RetryAppProbe()
            let app = await makeApp(probe, servers: [host], clock: clock)
            defer { probe.close(); _ = app.beginShutdownStateTransition() }
            probe.results[host.id] = .failure(.timeout)
            await app.refresh(host)
            let batch = try detailedBatch([host], in: app)
            let task = Task { await app.retryMonitoring(batch: batch) }
            defer { task.cancel() }
            try await wait { app.isRefreshing(host) }

            host.notes = "Persisted by the editor"
            if edit == .moved { host.host = "192.0.2.222" }
            var advanced = SSHAdvancedSettingsDraft.legacyDefault
            if edit == .alteredSettings { advanced.authenticationTimeout += 1 }
            var config = host.connectionConfig
            config.advancedSettings = advanced
            config.connectTimeout = TimeInterval(advanced.connectTimeout)
            config.sshKeyID = host.id
            let snapshot: ServerSnapshot? = edit == .sshOnly ? nil : (edit == .invalid ? .empty : sample(4))
            try ServerEditorPersistence.save(
                host, advanced: advanced, config: config,
                credentialsChanged: edit == .rotated, snapshot: snapshot, generation: batch.generations[host.id],
                context: context, appState: app
            )
            await app.reconcileMonitoringMembership()
            clock.advance(by: 1)
            await app.reconcileMonitoringMembership()
            let results = await task.value
            XCTAssertEqual(probe.ids, [host.id])
            XCTAssertFalse(app.isRefreshing(host))
            let savedContext = ModelContext(container)
            let persisted = try XCTUnwrap(savedContext.fetch(FetchDescriptor<ServerRecord>()).first)
            XCTAssertEqual(persisted.notes, "Persisted by the editor")
            if edit == .matching {
                XCTAssertEqual(results, [host.id: .skipped(.recoveredElsewhere)])
                XCTAssertEqual(app.monitoringGeneration(for: host), batch.generations[host.id])
                XCTAssertEqual(persisted.lastSuccessfulMonitorAt, sample(4).capturedAt)
                XCTAssertEqual(app.attentionClock.attention(for: host.id), .healthy)
            } else {
                XCTAssertEqual(results, [host.id: .skipped(.targetChanged)], "\(edit)")
                XCTAssertNotEqual(app.monitoringGeneration(for: host), batch.generations[host.id])
                XCTAssertNil(persisted.lastSuccessfulMonitorAt, "\(edit)")
                XCTAssertNil(persisted.lastConnectedAt, "\(edit)")
                XCTAssertTrue(app.history(for: host).isEmpty, "\(edit)")
                XCTAssertNotEqual(app.status(for: host), .online, "\(edit)")
            }
            if edit == .sshOnly || edit == .invalid {
                XCTAssertNil(persisted.lastSuccessfulMonitorAt)
                XCTAssertEqual(app.attentionClock.attention(for: host.id), .failed(.timeout))
            }
        }
    }

    func testRetryRejectsUnknownEditedAndRecreatedTargetsBetweenClickAndSubmission() async throws {
        let changed = server(), rotated = server(), original = server(), other = server(), missing = server()
        let hosts = [changed, rotated, original, other, missing]
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: hosts)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        for host in hosts { probe.results[host.id] = .failure(.timeout) }
        await app.refreshAll(hosts)
        let click = try detailedBatch(hosts, in: app)
        let batch = DashboardRetryState.Batch(
            serverIDs: click.serverIDs + [other.id], generations: click.generations.filter { $0.key != missing.id }
        )
        changed.host = "192.0.2.44"
        XCTAssertNil(app.monitoringGeneration(for: changed))
        app.cacheConfig(changed.connectionConfig)
        CredentialRevisionLedger.shared.bump(CredentialRevisionLedger.keychainKey(rotated.id.uuidString))
        app.removeRuntimeData(for: original.id)
        let replacement = ServerRecord(
            id: original.id, name: original.name, host: original.host, username: original.username
        )
        app.initializeRuntime(for: replacement, synchronizeMonitoring: false)
        await app.reconcileMonitoringMembership()
        XCTAssertNil(app.monitoringGeneration(for: original))
        for host in [changed, rotated, replacement] {
            XCTAssertNotEqual(app.monitoringGeneration(for: host), click.generations[host.id])
        }
        XCTAssertEqual(app.monitoringGeneration(for: other), click.generations[other.id])
        probe.results[other.id] = .success(sample(4))
        let outcomes = await app.retryMonitoring(batch: batch)
        XCTAssertEqual(outcomes, [
            changed.id: .skipped(.targetChanged), rotated.id: .skipped(.targetChanged),
            original.id: .skipped(.targetChanged), missing.id: .skipped(.targetChanged), other.id: .success
        ])
        XCTAssertEqual(probe.ids, hosts.map(\.id) + [other.id])
        XCTAssertNil(replacement.lastSuccessfulMonitorAt)
    }

    func testDispatchedRetryCannotClaimAnotherSampleOrRewriteAnEarlierResult() async throws {
        let failed = server(), superseded = server(), invalid = server()
        let hosts = [failed, superseded, invalid]
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: hosts)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        for host in hosts { probe.results[host.id] = .failure(.timeout) }
        await app.refreshAll(hosts)
        let batch = try detailedBatch(hosts, in: app)
        probe.results[failed.id] = .failure(.authenticationFailed)
        probe.results[invalid.id] = .success(.empty)
        probe.hold.insert(superseded.id)
        let task = Task { await app.retryMonitoring(batch: batch) }
        defer { task.cancel() }
        try await wait {
            probe.isWaiting(superseded.id)
                && app.attentionClock.attention(for: invalid.id) == .failed(.invalidResponse)
        }
        app.applyValidatedSnapshot(sample(8), to: failed)
        app.applyValidatedSnapshot(sample(9), to: superseded)
        await app.reconcileMonitoringMembership()
        let outcomes = await task.value
        XCTAssertEqual(outcomes, [
            failed.id: .failure(.authentication), superseded.id: .skipped(.discarded),
            invalid.id: .failure(.invalidResponse)
        ])
        XCTAssertEqual(app.attentionClock.attention(for: failed.id), .healthy)
        XCTAssertEqual(app.attentionClock.attention(for: superseded.id), .healthy)
        probe.finish(superseded.id, with: .success(sample(10)))
        await app.reconcileMonitoringMembership()
        XCTAssertEqual(superseded.lastSuccessfulMonitorAt, sample(9).capturedAt)
    }

    func testOverlappingBatchesNeverJoinAnotherOwnersAttemptOrAdoptItsFailure() async throws {
        let busy = server(), free = server(), protected = server()
        let probe = RetryAppProbe()
        let hosts = [busy, free, protected]
        let app = await makeApp(probe, servers: hosts)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        for host in hosts { probe.results[host.id] = .failure(.timeout) }
        await app.refreshAll(hosts)
        let original = try detailedBatch([busy], in: app)
        let next = try detailedBatch(hosts, in: app)
        probe.hold.insert(busy.id)
        let task = Task { await app.retryMonitoring(batch: original) }
        defer { task.cancel() }
        try await wait { probe.isWaiting(busy.id) }
        // This credential error was unknown when the second click froze its
        // members. Re-check it on submission without attempting that host.
        probe.results[protected.id] = .failure(.credentialMissing)
        await app.refresh(protected)
        probe.results[free.id] = .success(sample(5))
        let simultaneous = await app.retryMonitoring(batch: next)
        XCTAssertEqual(simultaneous, [
            busy.id: .skipped(.busy), free.id: .success, protected.id: .skipped(.protected(.authentication))
        ])
        XCTAssertTrue(app.isRefreshing(busy))
        XCTAssertTrue(probe.isWaiting(busy.id))
        probe.finish(busy.id, with: .failure(.connectionRefused))
        let first = await task.value
        XCTAssertEqual(first, [busy.id: .failure(.network)])
        XCTAssertEqual(simultaneous[busy.id], .skipped(.busy))
        XCTAssertEqual(probe.ids, hosts.map(\.id) + [busy.id, protected.id, free.id])
    }

    func testSharedIdentityAndJumpCredentialRotationRetireOnlyTheMatchingRows() async throws {
        let identity = IdentityRecord(name: "test", username: "operator", authentication: .password)
        let first = server(), second = server(), jump = server(), other = server()
        let hosts = [first, second, jump, other]
        first.identityID = identity.id
        second.identityID = identity.id
        ConnectionConfigResolver.synchronize(servers: hosts, identities: [identity], keys: [])
        let route = ConnectionRoute(name: "Fixture route", hops: [
            ConnectionHop(
                name: "Fixture hop", endpoint: .init(host: "192.0.2.77", port: 22, username: "operator"),
                credential: .password(accountID: identity.id)
            )
        ])
        let persisted = try ConnectionRouteRecord(route: route, serverID: jump.id)
        let resolved = Dictionary(uniqueKeysWithValues: hosts.map { host in
            (host.id, ConnectionConfigResolver.resolve(
                server: host, identities: [identity], keys: [], routes: [persisted]
            ))
        })
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: hosts, clock: clock)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        app.applyResolvedConfigs(resolved)
        for host in hosts {
            probe.results[host.id] = .failure(.timeout)
            await app.refresh(host)
            clock.advance(by: 1)
        }
        let batch = try detailedBatch(hosts, in: app)
        probe.hold.insert(first.id)
        probe.results[other.id] = .success(sample(7))
        let task = Task { await app.retryMonitoring(batch: batch) }
        defer { task.cancel() }
        try await wait { probe.isWaiting(first.id) && app.isRefreshing(other) }
        // Replacing the password retains both the model references and every
        // resolved field. A subsequent sample cannot revive the old receipt.
        app.applyResolvedConfigs(resolved, changedIdentityIDs: [identity.id])
        app.applyValidatedSnapshot(sample(6), to: second)
        await app.reconcileMonitoringMembership()
        XCTAssertFalse(app.isRefreshing(first))
        XCTAssertFalse(app.isRefreshing(second))
        XCTAssertFalse(app.isRefreshing(jump))
        XCTAssertTrue(app.isRefreshing(other))
        for host in [first, second, jump] {
            XCTAssertNotEqual(app.monitoringGeneration(for: host), batch.generations[host.id])
        }
        XCTAssertEqual(app.monitoringGeneration(for: other), batch.generations[other.id])
        clock.advance(by: 1)
        await app.reconcileMonitoringMembership()
        let results = await task.value
        XCTAssertEqual(results, [
            first.id: .skipped(.discarded), second.id: .skipped(.targetChanged),
            jump.id: .skipped(.targetChanged), other.id: .success
        ])
        probe.finish(first.id, with: .failure(.authenticationFailed))
        await app.reconcileMonitoringMembership()
        XCTAssertEqual(app.attentionClock.attention(for: first.id), .failed(.timeout))
        XCTAssertEqual(probe.ids, hosts.map(\.id) + [first.id, other.id])
    }

    func testPersistedSharedKeySelectionRejectsQueuedAndRunningRetriesBeforeObserver() async throws {
        let running = server(), queued = server()
        let hosts = [running, queued]
        let selection = try SavedKeySelection(hosts)
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: hosts, clock: clock)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        app.applyResolvedConfigs(selection.resolved)
        for host in hosts {
            probe.results[host.id] = .failure(.timeout)
            await app.refresh(host)
            clock.advance(by: 1)
        }
        let batch = try detailedBatch(hosts, in: app)
        probe.hold.insert(running.id)
        let retry = Task { await app.retryMonitoring(batch: batch) }
        defer { retry.cancel() }
        try await wait { probe.isWaiting(running.id) && app.isRefreshing(queued) }
        XCTAssertEqual(probe.ids, [running.id, queued.id, running.id])

        // Neither key account changes. The identity editor has saved the new
        // selection, but the window's onChange has not delivered its configs.
        try selection.replaceKey()
        probe.finish(running.id, with: .success(sample(9)))
        clock.advance(by: 1)
        await app.reconcileMonitoringMembership()
        let outcomes = await retry.value
        XCTAssertEqual(outcomes[running.id], .skipped(.discarded))
        XCTAssertEqual(outcomes[queued.id], .skipped(.targetChanged))
        XCTAssertEqual(probe.ids, [running.id, queued.id, running.id])
        for host in hosts {
            XCTAssertNil(host.lastSuccessfulMonitorAt)
            XCTAssertEqual(app.attentionClock.attention(for: host.id), .failed(.timeout))
            XCTAssertFalse(app.isRefreshing(host))
        }
    }

    func testCardRetryConfirmsSharedKeyAtDispatchAndBeforeWritingHistory() async throws {
        enum Change: CaseIterable { case beforeRetry, afterClick, queued, returningSample, returningFailure, unchanged }
        for change in Change.allCases {
            let host = server()
            let selection = try SavedKeySelection([host])
            let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
            let probe = RetryAppProbe()
            let history = MacMonitoringHistoryService(container: selection.container, clock: clock)
            let app = await makeApp(probe, servers: [host], clock: clock, history: history)
            defer { probe.close(); _ = app.beginShutdownStateTransition() }
            app.applyResolvedConfigs(selection.resolved)
            let prior = sample(1, cpu: 13)
            app.applyValidatedSnapshot(prior, to: host)
            probe.results[host.id] = .failure(.timeout)
            await app.refresh(host)
            XCTAssertEqual(app.attentionClock.attention(for: host.id), .failed(.timeout))
            let connected = host.lastConnectedAt
            let fresh = sample(9, cpu: 79)
            probe.results[host.id] = .success(fresh)
            if change == .beforeRetry { try selection.replaceKey() }
            let captured: [UUID: UInt64]
            if change == .afterClick || change == .unchanged {
                captured = [host.id: try XCTUnwrap(app.monitoringGeneration(for: host))]
                if change == .afterClick {
                    try selection.replaceKey()
                    app.applyResolvedConfigs(selection.resolved)
                }
            } else {
                captured = [:]
            }
            if change != .queued { clock.advance(by: 1) }
            if change == .returningSample || change == .returningFailure { probe.hold.insert(host.id) }

            // Leave observation pending except when testing an observer that
            // ran between the button press and the start of its async task.
            let retry = Task {
                if captured.isEmpty { return await app.retryMonitoring(serverIDs: [host.id]) }
                return await app.retryMonitoring(serverIDs: [host.id], generations: captured)
            }
            defer { retry.cancel() }
            switch change {
            case .queued:
                try await wait { app.isRefreshing(host) }
                try selection.replaceKey()
                clock.advance(by: 1)
                await app.reconcileMonitoringMembership()
            case .returningSample, .returningFailure:
                try await wait { probe.isWaiting(host.id) }
                try selection.replaceKey()
                probe.finish(host.id, with: change == .returningSample ? .success(fresh) : .failure(.authenticationFailed))
            case .beforeRetry, .afterClick, .unchanged:
                break
            }
            let results = await retry.value
            let unchanged = change == .unchanged
            let dispatched = change != .beforeRetry && change != .afterClick && change != .queued
            XCTAssertEqual(probe.ids, Array(repeating: host.id, count: dispatched ? 2 : 1), "\(change)")
            XCTAssertEqual(results, unchanged ? [host.id: true] : [:], "\(change)")
            XCTAssertFalse(app.isRefreshing(host))
            XCTAssertEqual(app.attentionClock.attention(for: host.id), unchanged ? .healthy : .failed(.timeout))
            XCTAssertEqual(app.snapshot(for: host).cpuUsage, unchanged ? fresh.cpuUsage : prior.cpuUsage)
            let expected = unchanged ? [prior.capturedAt, fresh.capturedAt] : [prior.capturedAt]
            XCTAssertEqual(app.history(for: host).map(\.date), expected, "\(change)")
            try selection.container.mainContext.save()
            let reader = ModelContext(selection.container)
            let saved = try XCTUnwrap(reader.fetch(FetchDescriptor<ServerRecord>()).first)
            XCTAssertEqual(saved.lastSuccessfulMonitorAt, expected.last)
            if !unchanged { XCTAssertEqual(saved.lastConnectedAt, connected) }
            let samples = try reader.fetch(FetchDescriptor<MonitoringSampleRecord>())
            XCTAssertEqual(samples.map(\.capturedAt).sorted(), expected, "\(change)")
        }
    }

    func testReopenedRetryCannotOfferActionsForASavedSharedKeyChangeBeforeObserver() async throws {
        let host = server()
        let selection = try SavedKeySelection([host])
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: [host])
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        app.applyResolvedConfigs(selection.resolved)
        probe.results[host.id] = .failure(.timeout)
        await app.refresh(host)
        let scope = DashboardAttentionScope(inputs: [DashboardServerMetadataInput(server: host)], indices: [0])
        var state = DashboardRetryState()
        let batch = try XCTUnwrap(state.begin(
            scope: scope, monitoring: "all", servers: [host], clock: app.attentionClock,
            generation: { app.monitoringGeneration(for: $0) }
        ))
        probe.results[host.id] = .success(sample(2))
        state.finish(batch, outcomes: await app.retryMonitoring(batch: batch))
        state.dismissSummary()
        let row = try XCTUnwrap(state.latest?.rows.first)
        XCTAssertEqual(row.outcome, .success)
        let destination = DashboardRetryDestination(batchID: batch.id, serverID: host.id, action: .history)
        XCTAssertNotNil(destination.resolve(
            in: state.latest, server: host, generation: app.confirmedMonitoringGeneration(for: host),
            hideIPInformation: false
        ))

        try selection.replaceKey()
        let reopened = DashboardRetryRowPresentation(
            row: row, server: host, generation: app.monitoringGeneration(for: host), hideIPInformation: false
        )
        XCTAssertTrue(reopened.actions.isEmpty)
        XCTAssertNil(destination.resolve(
            in: state.latest, server: host, generation: app.confirmedMonitoringGeneration(for: host),
            hideIPInformation: false
        ))
        XCTAssertFalse(selection.container.mainContext.hasChanges)
        XCTAssertEqual(probe.ids, [host.id, host.id])
        app.applyResolvedConfigs(selection.resolved)
        let newGeneration = try XCTUnwrap(app.monitoringGeneration(for: host))
        XCTAssertNotEqual(newGeneration, batch.generations[host.id])
        XCTAssertFalse(row.matches(generation: newGeneration))
    }

    @MainActor private struct SavedKeySelection {
        let container: ModelContainer
        let hosts: [ServerRecord]
        let keys: [SSHKeyRecord]
        let identity: IdentityRecord

        init(_ hosts: [ServerRecord]) throws {
            container = try PersistenceController.makeInMemoryContainer()
            self.hosts = hosts
            keys = ["K1", "K2"].map {
                SSHKeyRecord(name: $0, filePath: "", algorithm: "ssh-ed25519",
                             fingerprint: $0, storageMode: .imported, hasPassphrase: false)
            }
            identity = IdentityRecord(name: "Shared", username: "operator", authentication: .privateKey,
                                      sshKeyID: keys[0].id)
            let context = container.mainContext
            for key in keys { context.insert(key) }
            context.insert(identity)
            for host in hosts {
                host.identityID = identity.id
                context.insert(host)
            }
            ConnectionConfigResolver.synchronize(servers: hosts, identities: [identity], keys: keys)
            try context.save()
        }

        var resolved: [UUID: ServerConnectionConfig] {
            Dictionary(uniqueKeysWithValues: hosts.map { host in
                (host.id, ConnectionConfigResolver.resolve(server: host, identities: [identity], keys: keys))
            })
        }

        func replaceKey() throws {
            let before = hosts.map(\.connectionConfig)
            let revisions = resolved.mapValues(MonitoringRetryTargetVersion.revisions)
            identity.sshKeyID = keys[1].id
            identity.updatedAt = .now
            ConnectionConfigResolver.synchronize(servers: hosts, identities: [identity], keys: keys)
            try container.mainContext.save()
            let saved = try ModelContext(container).fetch(FetchDescriptor<IdentityRecord>())
            XCTAssertEqual(saved.first?.sshKeyID, keys[1].id)
            XCTAssertEqual(hosts.map(\.connectionConfig), before)
            XCTAssertEqual(resolved.mapValues(MonitoringRetryTargetVersion.revisions), revisions)
        }
    }

    func testKeyMaterialChangedAfterReservationIsCheckedBeforeDispatchAndAtCommit() async throws {
        let key = SSHKeyRecord(
            name: "test", filePath: "", algorithm: "ssh-ed25519",
            fingerprint: "test only", storageMode: .imported, hasPassphrase: true
        )
        let identity = IdentityRecord(
            name: "test", username: "operator", authentication: .privateKey, sshKeyID: key.id
        )
        let active = server(), queued = server()
        let hosts = [active, queued]
        for host in hosts { host.identityID = identity.id }
        ConnectionConfigResolver.synchronize(servers: hosts, identities: [identity], keys: [key])
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: hosts, clock: clock)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        app.applyResolvedConfigs(Dictionary(uniqueKeysWithValues: hosts.map { host in
            (host.id, ConnectionConfigResolver.resolve(server: host, identities: [identity], keys: [key]))
        }))
        for host in hosts {
            probe.results[host.id] = .failure(.timeout)
            await app.refresh(host)
            clock.advance(by: 1)
        }
        let batch = try detailedBatch(hosts, in: app)
        probe.hold.insert(active.id)
        let task = Task { await app.retryMonitoring(batch: batch) }
        defer { task.cancel() }
        try await wait { probe.isWaiting(active.id) && app.isRefreshing(queued) }
        // Model notifications can lag the actual write. The process-local
        // ledger is sufficient to reject the old work without reading a key.
        let account = KeychainService.importedKeyAccount(for: key.id)
        CredentialRevisionLedger.shared.bump(CredentialRevisionLedger.keychainKey(account))
        probe.finish(active.id, with: .success(sample(8)))
        clock.advance(by: 1)
        await app.reconcileMonitoringMembership()
        let results = await task.value
        XCTAssertEqual(results, [active.id: .skipped(.discarded), queued.id: .skipped(.targetChanged)])
        XCTAssertEqual(probe.ids, [active.id, queued.id, active.id])
        XCTAssertNil(active.lastSuccessfulMonitorAt)
        XCTAssertEqual(app.attentionClock.attention(for: active.id), .failed(.timeout))
        XCTAssertFalse(app.isRefreshing(queued))
    }

    func testSleepAndOfflineDistinguishRunningDiscardedAndQueuedUnattemptedRequests() async throws {
        for sleep in [true, false] {
            let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
            let running = server(), queued = server()
            let probe = RetryAppProbe()
            let app = await makeApp(probe, servers: [running, queued], clock: clock)
            defer { probe.close(); _ = app.beginShutdownStateTransition() }
            for host in [running, queued] {
                probe.results[host.id] = .failure(.timeout)
                await app.refresh(host)
                clock.advance(by: 1)
            }
            probe.hold.insert(running.id)
            let batch = try detailedBatch([running, queued], in: app)
            let task = Task { await app.retryMonitoring(batch: batch) }
            defer { task.cancel() }
            try await wait { probe.isWaiting(running.id) && app.isRefreshing(queued) }
            if sleep { app.setMonitoringSleeping(true) } else { app.setMonitoringNetworkAvailable(false) }
            let outcomes = await task.value
            XCTAssertEqual(outcomes, [running.id: .skipped(.discarded), queued.id: .skipped(.suspended)])
            XCTAssertFalse(app.isRefreshing(running))
            XCTAssertFalse(app.isRefreshing(queued))
            let blocked = await app.retryMonitoring(batch: batch)
            XCTAssertEqual(blocked, [running.id: .skipped(.suspended), queued.id: .skipped(.suspended)])
            if sleep { app.setMonitoringSleeping(false) } else { app.setMonitoringNetworkAvailable(true) }
            await app.reconcileMonitoringMembership()
            clock.advance(by: 1)
            let next = try detailedBatch([running], in: app)
            let second = Task { await app.retryMonitoring(batch: next) }
            defer { second.cancel() }
            try await wait { app.isRefreshing(running) }
            probe.finish(running.id, with: .success(sample(6)))
            try await wait { probe.ids.count == 4 && probe.isWaiting(running.id) }
            XCTAssertTrue(app.isRefreshing(running))
            XCTAssertNil(running.lastSuccessfulMonitorAt)
            probe.finish(running.id, with: .success(sample(7)))
            let accepted = await second.value
            XCTAssertEqual(accepted, [running.id: .success])
            XCTAssertEqual(running.lastSuccessfulMonitorAt, sample(7).capturedAt)
            XCTAssertEqual(probe.ids, [running.id, queued.id, running.id, running.id])
        }
    }

    func testCancelledBatchReleasesQueuedReservationAndRejectsLateRunningSample() async throws {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let running = server(), queued = server()
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: [running, queued], clock: clock)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        for host in [running, queued] {
            probe.results[host.id] = .failure(.timeout)
            await app.refresh(host)
            clock.advance(by: 1)
        }
        probe.hold.insert(running.id)
        let batch = try detailedBatch([running, queued], in: app)
        let task = Task { await app.retryMonitoring(batch: batch) }
        defer { task.cancel() }
        try await wait { probe.isWaiting(running.id) && app.isRefreshing(queued) }
        task.cancel()
        let outcomes = await task.value
        XCTAssertEqual(outcomes, [running.id: .skipped(.discarded), queued.id: .skipped(.ineligible)])
        XCTAssertFalse(app.isRefreshing(queued))
        probe.finish(running.id, with: .success(sample(8)))
        try await wait { !app.isRefreshing(running) }
        XCTAssertNil(running.lastSuccessfulMonitorAt)
        XCTAssertEqual(app.attentionClock.attention(for: running.id), .failed(.timeout))
        clock.advance(by: 1)
        let next = try detailedBatch([queued], in: app)
        probe.results[queued.id] = .success(sample(9))
        let accepted = await app.retryMonitoring(batch: next)
        XCTAssertEqual(accepted, [queued.id: .success])
        XCTAssertEqual(probe.ids, [running.id, queued.id, running.id, queued.id])
    }

    func testOldAddressSampleCannotChangeNewTargetStatusOrStoredHistory() async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = container.mainContext
        let host = server()
        context.insert(host)
        try context.save()
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let history = MacMonitoringHistoryService(container: container, clock: clock)
        let app = AppState(
            trustCoordinator: HostTrustCoordinator(
                inspector: { _, _ in XCTFail("Unexpected host probe"); throw CancellationError() },
                truster: { _, _ in XCTFail("Unexpected trust write") }
            ),
            monitoringClock: clock, terminalRegistry: TerminalSessionRegistry(attachProcess: false),
            fileServicesEnabled: false, monitoringHistoryService: history,
            initialRefreshInterval: 0, observeNetwork: false
        )
        defer { _ = app.beginShutdownStateTransition() }
        app.initializeRuntime(for: host, synchronizeMonitoring: false)
        let previous = try XCTUnwrap(app.monitoringGeneration(for: host))
        host.host = "192.0.2.222"
        try context.save()
        app.cacheConfig(host.connectionConfig)
        let current = try XCTUnwrap(app.monitoringGeneration(for: host))
        XCTAssertNotEqual(current, previous)
        let before = app.runtime(for: host).publicationCount
        app.applyValidatedSnapshot(sample(4), to: host, generation: previous)
        try context.save()
        let check = ModelContext(container)
        let persisted = try XCTUnwrap(check.fetch(FetchDescriptor<ServerRecord>()).first)
        XCTAssertNil(persisted.lastSuccessfulMonitorAt)
        XCTAssertNil(persisted.lastConnectedAt)
        XCTAssertEqual(persisted.verificationStatus, .unverified)
        XCTAssertEqual(app.runtime(for: host).publicationCount, before)
        XCTAssertNotEqual(app.status(for: host), .online)
        XCTAssertFalse(app.runtime(for: host).renderState.hasSnapshot)
        XCTAssertTrue(app.history(for: host).isEmpty)
        XCTAssertEqual(try check.fetchCount(FetchDescriptor<MonitoringSampleRecord>()), 0)
        XCTAssertEqual(app.confirmedMonitoringGeneration(for: host), current)

        app.applyValidatedSnapshot(sample(5), to: host, generation: current)
        XCTAssertEqual(app.status(for: host), .online)
        XCTAssertEqual(host.lastSuccessfulMonitorAt, sample(5).capturedAt)
        XCTAssertEqual(app.history(for: host).map(\.date), [sample(5).capturedAt])
        let samples = try ModelContext(container).fetch(FetchDescriptor<MonitoringSampleRecord>())
        XCTAssertEqual(samples.map(\.capturedAt), [sample(5).capturedAt])
    }

    func testReconciliationReportsPausedAndDeletedRowsBeforeAnotherCheckCanClaimRecovery() async throws {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let paused = server(), removed = server(), changed = server()
        let hosts = [paused, removed, changed]
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: hosts, clock: clock)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        for host in hosts {
            probe.results[host.id] = .failure(.timeout)
            clock.advance(by: 1)
            await app.refresh(host)
        }
        let batch = try detailedBatch(hosts, in: app)
        let task = Task { await app.retryMonitoring(batch: batch) }
        defer { task.cancel() }
        try await wait { hosts.allSatisfy { app.isRefreshing($0) } }
        paused.enableDashboardMonitor = false
        app.removeRuntimeData(for: removed.id)
        changed.host = "192.0.2.123"
        app.applyValidatedSnapshot(sample(7), to: changed, generation: batch.generations[changed.id])
        XCTAssertNil(changed.lastSuccessfulMonitorAt)
        XCTAssertNil(changed.lastConnectedAt)
        XCTAssertNotEqual(app.status(for: changed), .online)
        XCTAssertTrue(app.history(for: changed).isEmpty)
        await app.reconcileMonitoringMembership()
        let outcomes = await task.value
        XCTAssertEqual(outcomes, [
            paused.id: .skipped(.ineligible), removed.id: .skipped(.targetChanged),
            changed.id: .skipped(.targetChanged)
        ])
        XCTAssertEqual(probe.ids, hosts.map(\.id))
        XCTAssertNil(app.monitoringGeneration(for: removed))
        XCTAssertNil(app.monitoringGeneration(for: changed))
        XCTAssertEqual(app.attentionClock.attention(for: paused.id), .paused)
    }

    func testUnannouncedPersistedRouteAndSettingsChangesBlockActionsAndDispatch() async throws {
        enum Change: CaseIterable { case route, damagedRoute, deletedSettings, damagedSettings }
        for change in Change.allCases {
            let container = try PersistenceController.makeInMemoryContainer()
            let context = container.mainContext
            let host = server()
            let settings = SSHAdvancedSettingsRecord(serverID: host.id)
            let route = try ConnectionRouteRecord(route: .init(name: "Original"), serverID: host.id)
            context.insert(host)
            context.insert(settings)
            context.insert(route)
            try context.save()
            let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
            let probe = RetryAppProbe()
            let app = await makeApp(probe, servers: [host], clock: clock)
            defer { probe.close(); _ = app.beginShutdownStateTransition() }
            probe.results[host.id] = .failure(.timeout)
            await app.refresh(host)
            let batch = try detailedBatch([host], in: app)
            XCTAssertEqual(app.confirmedMonitoringGeneration(for: host), batch.generations[host.id])
            let task = Task { await app.retryMonitoring(batch: batch) }
            defer { task.cancel() }
            try await wait { app.isRefreshing(host) }

            switch change {
            case .route:
                route.routeJSON = String(decoding: try JSONEncoder().encode(ConnectionRoute(name: "New")), as: UTF8.self)
            case .damagedRoute: route.routeJSON = "{"
            case .deletedSettings: context.delete(settings)
            case .damagedSettings: settings.settingsData = Data([0])
            }
            try context.save()
            if change != .route {
                // An action checks these records even if the configuration
                // observer has not yet invalidated the scheduler's snapshot.
                XCTAssertNil(app.confirmedMonitoringGeneration(for: host))
                XCTAssertNotEqual(app.monitoringGeneration(for: host), batch.generations[host.id])
                XCTAssertTrue(app.isRefreshing(host), "Inspecting a result must not cancel a reservation.")
                XCTAssertFalse(context.hasChanges)
            }
            clock.advance(by: 1)
            await app.reconcileMonitoringMembership()
            let outcomes = await task.value
            XCTAssertEqual(outcomes, [host.id: .skipped(.targetChanged)], "\(change)")
            XCTAssertEqual(probe.ids, [host.id])
            XCTAssertFalse(app.isRefreshing(host))
            XCTAssertNil(app.confirmedMonitoringGeneration(for: host))
        }
    }

    func testRetryInspectionRechecksRelevantSavesButSkipsUnrelatedWrites() throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        var checks: [Bool] = []
        let subscriber = NotificationCenter.default.publisher(for: ModelContext.didSave, object: context)
            .map(MonitoringRetryInspection.mayChangeTargets)
            .sink { checks.append($0) }
        defer { subscriber.cancel() }
        let host = server()
        let group = MachineGroupRecord(name: "Test")
        context.insert(group)
        try context.save()
        context.insert(host)
        try context.save()
        host.host = "updated.example.test"
        try context.save()
        context.delete(host)
        try context.save()
        XCTAssertEqual(checks, [false, true, true, true])
        XCTAssertTrue(MonitoringRetryInspection.mayChangeTargets(Notification(name: ModelContext.didSave)))
    }

    func testReopenedRowsRejectPersistedRouteSettingsAndReplacementBeforeAnAction() async throws {
        enum Change: CaseIterable {
            case route, movedRoute, brokenRoute, settings, missingSettings, brokenSettings, removed, replaced
        }
        for change in Change.allCases {
            let container = try PersistenceController.makeInMemoryContainer()
            let context = container.mainContext
            let first = server(), other = server()
            let hosts = [first, other]
            let id = first.id
            let route = try ConnectionRouteRecord(route: .init(name: "Original"), serverID: id)
            let settings = SSHAdvancedSettingsRecord(serverID: id)
            for host in hosts { context.insert(host) }
            context.insert(route)
            context.insert(settings)
            try context.save()
            let probe = RetryAppProbe()
            let app = await makeApp(probe, servers: hosts)
            defer { probe.close(); _ = app.beginShutdownStateTransition() }
            let record = try finishedRecord(hosts, app: app)
            let initial = record.verifiedGenerations(servers: hosts, appState: app)
            XCTAssertEqual(initial.count, 2)
            let destination = DashboardRetryDestination(batchID: record.id, serverID: id, action: .history)

            // A draft may be cancelled. Looking at a pending setting must not
            // permanently invalidate a committed host or save the draft.
            settings.settingsData = Data([0])
            XCTAssertEqual(record.verifiedGenerations(servers: hosts, appState: app), initial)
            XCTAssertTrue(context.hasChanges)
            context.rollback()
            XCTAssertEqual(record.verifiedGenerations(servers: hosts, appState: app), initial)

            // Save in a second window, leaving the original window's cache
            // untouched. Reopen before calling any individual action check.
            let editor = ModelContext(container)
            let savedRoute = try XCTUnwrap(editor.fetch(FetchDescriptor<ConnectionRouteRecord>()).first)
            let savedSettings = try XCTUnwrap(editor.fetch(FetchDescriptor<SSHAdvancedSettingsRecord>()).first)
            switch change {
            case .route:
                savedRoute.routeJSON = String(decoding: try JSONEncoder().encode(ConnectionRoute(name: "New")), as: UTF8.self)
            case .movedRoute: savedRoute.serverID = UUID()
            case .brokenRoute: savedRoute.routeJSON = "{"
            case .settings: savedSettings.settings.authenticationTimeout += 1
            case .missingSettings: editor.delete(savedSettings)
            case .brokenSettings: savedSettings.settingsData = Data([0])
            case .removed, .replaced:
                let host = try XCTUnwrap(editor.fetch(FetchDescriptor<ServerRecord>(predicate: #Predicate { $0.id == id })).first)
                editor.delete(host)
                try editor.save()
                if change == .replaced {
                    editor.insert(ServerRecord(id: id, name: first.name, host: first.host, username: first.username))
                }
            }
            try editor.save()
            let checked = record.verifiedGenerations(servers: hosts, appState: app)
            XCTAssertNil(checked[id], "\(change)")
            XCTAssertEqual(checked[other.id], initial[other.id])
            let row = try XCTUnwrap(record.rows.first { $0.id == id })
            let display = DashboardRetryRowPresentation(
                row: row, server: first, generation: checked[id], hideIPInformation: false
            )
            XCTAssertTrue(display.actions.isEmpty, "\(change)")
            XCTAssertNil(destination.resolve(
                in: record, server: first, generation: app.confirmedMonitoringGeneration(for: first),
                hideIPInformation: false
            ))
            XCTAssertTrue(probe.ids.isEmpty)
            XCTAssertFalse(context.hasChanges)
        }
    }

    func testReopenedRowsLoadSharedIdentityOnceAndRecheckOnPress() async throws {
        let hosts = (0..<400).map { _ in server() }
        let selection = try SavedKeySelection(hosts)
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: hosts)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        app.applyResolvedConfigs(selection.resolved)
        var loads = 0
        func inspection() -> MonitoringRetryInspection {
            MonitoringRetryInspection { context in
                loads += 1
                return try MonitoringRetryTargets(in: context)
            }
        }
        let record = try finishedRecord(hosts, app: app, inspection: inspection())
        XCTAssertEqual(loads, 1)
        let visible = record.verifiedGenerations(servers: hosts, appState: app, inspecting: inspection())
        XCTAssertEqual(visible.count, 400)
        XCTAssertEqual(loads, 2)
        for (row, host) in zip(record.rows, hosts) {
            let presentation = DashboardRetryRowPresentation(
                row: row, server: host, generation: visible[row.id], hideIPInformation: true
            )
            XCTAssertEqual(presentation.actions, [.detail, .history])
        }
        XCTAssertEqual(loads, 2)
        let first = try XCTUnwrap(hosts.first)
        let action = DashboardRetryDestination(batchID: record.id, serverID: first.id, action: .detail)
        XCTAssertNotNil(action.resolve(
            in: record, server: first, generation: visible[first.id], hideIPInformation: true
        ))
        try selection.replaceKey()
        XCTAssertNil(action.resolve(
            in: record, server: first, generation: app.confirmedMonitoringGeneration(for: first), hideIPInformation: true
        ))
        XCTAssertTrue(record.verifiedGenerations(servers: hosts, appState: app, inspecting: inspection()).isEmpty)
        XCTAssertEqual(loads, 3)
        XCTAssertTrue(probe.ids.isEmpty)
    }

    private func finishedRecord(
        _ hosts: [ServerRecord], app: AppState, inspection: MonitoringRetryInspection? = nil
    ) throws -> DashboardRetryState.Record {
        let scope = DashboardAttentionScope(
            inputs: hosts.map { DashboardServerMetadataInput(server: $0) }, indices: Array(hosts.indices)
        )
        var failure = ServerRenderState()
        failure.monitoringFailure = .timeout
        for host in hosts { app.attentionClock.update(serverID: host.id, state: failure) }
        var state = DashboardRetryState()
        let batch = try XCTUnwrap(state.prepare(
            scope: scope, monitoring: "all", servers: hosts, clock: app.attentionClock,
            generation: { app.monitoringGeneration(for: $0, inspecting: inspection) }
        ))
        state.accept(batch)
        state.finish(batch, outcomes: Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, .success) }))
        state.dismissSummary()
        return try XCTUnwrap(state.latest)
    }

    func testDeletionAfterDispatchDiscardsTheAttemptAndNeverAuthorizesAnIdenticalReplacement() async throws {
        let host = server()
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: [host])
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        probe.results[host.id] = .failure(.timeout)
        await app.refresh(host)
        let batch = try detailedBatch([host], in: app)
        probe.hold.insert(host.id)
        let task = Task { await app.retryMonitoring(batch: batch) }
        defer { task.cancel() }
        try await wait { probe.isWaiting(host.id) }
        app.removeRuntimeData(for: host.id)
        let replacement = ServerRecord(id: host.id, name: host.name, host: host.host, username: host.username)
        app.initializeRuntime(for: replacement, synchronizeMonitoring: false)
        await app.reconcileMonitoringMembership()
        let results = await task.value
        XCTAssertEqual(results, [host.id: .skipped(.discarded)])
        XCTAssertNil(app.monitoringGeneration(for: host))
        XCTAssertNotEqual(app.monitoringGeneration(for: replacement), batch.generations[host.id])
        let stale = await app.retryMonitoring(batch: batch)
        XCTAssertEqual(stale, [host.id: .skipped(.targetChanged)])
        let next = Task { await app.refresh(replacement) }
        defer { next.cancel() }
        try await wait { app.isRefreshing(replacement) }
        probe.finish(host.id, with: .success(sample(10)))
        try await wait { probe.ids.count == 3 && probe.isWaiting(host.id) }
        XCTAssertNil(replacement.lastSuccessfulMonitorAt)
        XCTAssertTrue(app.isRefreshing(replacement))
        probe.finish(host.id, with: .success(sample(11)))
        await next.value
        XCTAssertEqual(replacement.lastSuccessfulMonitorAt, sample(11).capturedAt)
    }

    private func detailedBatch(_ hosts: [ServerRecord], in app: AppState) throws -> DashboardRetryState.Batch {
        var generations: [UUID: UInt64] = [:]
        for host in hosts { generations[host.id] = try XCTUnwrap(app.monitoringGeneration(for: host)) }
        return DashboardRetryState.Batch(serverIDs: hosts.map(\.id), generations: generations)
    }

    func testRetryFreezesScopeDeduplicatesAndRetainsLastGoodSampleUntilSuccess() async throws {
        let first = server(), outside = server(), paused = server(enabled: false), healthy = server()
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: [first, outside, paused, healthy])
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        let previous = sample(1, cpu: 12)
        app.applyValidatedSnapshot(previous, to: first)
        probe.results[first.id] = .failure(.timeout)
        probe.results[outside.id] = .failure(.connectionRefused)
        probe.results[paused.id] = .failure(.networkUnreachable)
        probe.results[healthy.id] = .success(sample(1))
        await app.refreshAll([first, outside, paused, healthy])
        XCTAssertEqual(app.attentionClock.attentionIDs, [first.id, outside.id])
        XCTAssertEqual(app.attentionClock.attention(for: paused.id), .paused)
        let empty = await app.retryMonitoring(serverIDs: [])
        XCTAssertTrue(empty.isEmpty)

        probe.hold.insert(first.id)
        let selected = [first.id, first.id, paused.id, healthy.id, UUID()]
        let retry = Task { await app.retryMonitoring(serverIDs: selected) }
        try await wait { probe.isWaiting(first.id) }
        app.select(outside)
        XCTAssertEqual(app.attentionClock.attention(for: first.id), .failed(.timeout))
        XCTAssertEqual(app.attentionClock.busyAttentionIDs, [first.id])
        XCTAssertEqual(app.snapshot(for: first), previous)
        XCTAssertEqual(first.lastSuccessfulMonitorAt, previous.capturedAt)

        let duplicate = await app.retryMonitoring(serverIDs: [first.id])
        XCTAssertTrue(duplicate.isEmpty)
        XCTAssertTrue(app.isRefreshing(first))
        XCTAssertEqual(probe.ids, [first.id, outside.id, paused.id, healthy.id, first.id])
        let fresh = sample(2, cpu: 83)
        probe.finish(first.id, with: .success(fresh))
        let results = await retry.value
        XCTAssertEqual(results, [first.id: true])
        XCTAssertEqual(app.attentionClock.attentionIDs, [outside.id])
        XCTAssertTrue(app.attentionClock.busyAttentionIDs.isEmpty)
        XCTAssertEqual(app.snapshot(for: first).cpuUsage, 83)
        XCTAssertEqual(first.lastSuccessfulMonitorAt, fresh.capturedAt)
        XCTAssertEqual(app.history(for: first).map(\.date), [previous.capturedAt, fresh.capturedAt])
        XCTAssertNil(app.runtime(for: first).renderState.monitoringFailure)
    }

    func testGlobalCommandsSkipProtectedHostsAndExplicitRepairRequiresAValidSample() async {
        let auth = server(), changed = server(), unknown = server(), transient = server(), paused = server(enabled: false)
        let hosts = [auth, changed, unknown, transient, paused]
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: hosts)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        probe.results[auth.id] = .failure(.authenticationFailed)
        probe.results[changed.id] = .failure(.hostKeyChanged(oldFingerprint: "old-private", newFingerprint: "new-private"))
        probe.results[unknown.id] = .failure(.hostKeyUntrusted)
        probe.results[transient.id] = .failure(.commandFailed("alice@example.invalid /Users/alice/key token=secret"))
        probe.results[paused.id] = .failure(.timeout)
        await app.refreshAll(hosts)
        XCTAssertEqual(app.attentionClock.attentionIDs, [auth.id, changed.id, unknown.id, transient.id])
        XCTAssertEqual(app.attentionClock.retryableIDs, [transient.id])
        XCTAssertEqual(app.attentionClock.attention(for: changed.id), .failed(.hostKeyChanged))
        for host in hosts {
            let state = app.runtime(for: host).renderState
            let displayed = [state.error, state.diagnostics].compactMap { $0 }.joined()
                + app.eventLog.events(for: host.id).map(\.message).joined()
            for forbidden in ["alice", "example.invalid", "secret", "/Users/", "old-private", "new-private"] {
                XCTAssertFalse(displayed.contains(forbidden))
            }
        }

        probe.ids.removeAll()
        let filtered = await app.retryMonitoring(serverIDs: hosts.map(\.id))
        XCTAssertEqual(filtered, [transient.id: false])
        await app.refreshAll(hosts, failedOnly: true)
        await app.refreshAll(hosts)
        XCTAssertEqual(probe.ids, [transient.id, transient.id, transient.id, paused.id])
        XCTAssertNil(app.pendingTrust)
        XCTAssertFalse(paused.enableDashboardMonitor)

        probe.results[auth.id] = .failure(.networkUnreachable)
        await app.refresh(auth)
        XCTAssertEqual(app.attentionClock.attention(for: auth.id), .failed(.authentication))
        probe.results[auth.id] = .success(.empty)
        await app.refresh(auth)
        XCTAssertEqual(app.attentionClock.attention(for: auth.id), .failed(.authentication))
        probe.results[auth.id] = .success(sample(3))
        await app.refresh(auth)
        XCTAssertEqual(app.attentionClock.attention(for: auth.id), .healthy)
        XCTAssertEqual(app.attentionClock.attentionIDs, [changed.id, unknown.id, transient.id])
        XCTAssertTrue(probe.interactive.dropLast(3).allSatisfy { !$0 })
        XCTAssertEqual(Array(probe.interactive.suffix(3)), [true, true, true])
    }

    func testBulkTrustCheckNeverPromptsAndRejectingASingleCheckPreservesProtection() async throws {
        let host = server()
        let config = host.connectionConfig
        let probe = RetryAppProbe()
        let key = SSHHostKeyProbe(
            host: config.host, port: 22, algorithm: "ssh-ed25519",
            fingerprint: "test-new-fingerprint", keyLine: "fixture"
        )
        let trust = HostTrustCoordinator(
            inspector: { _, _ in .changed(oldFingerprint: "test-old-fingerprint", probe: key) },
            truster: { _, _ in XCTFail("Rejected fingerprints must never be persisted.") }
        )
        let app = await makeApp(probe, servers: [host], trust: trust)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        var interactiveChecks: [Bool] = []
        app.testMonitoringCollector = { id, _, interactive in
            XCTAssertEqual(id, config.id)
            interactiveChecks.append(interactive)
            try await trust.authorize(config, source: .monitoring, interactive: interactive)
            XCTFail("An unconfirmed changed key must not be used for collection.")
            throw CancellationError()
        }
        let bulk = Task { await app.refreshAll([host]) }
        try await wait { app.pendingTrust != nil || app.attentionClock.attentionIDs.contains(host.id) }
        if let prompt = app.pendingTrust {
            XCTFail("A global refresh must not prompt for trust.")
            app.cancelTrust(prompt.id)
        }
        await bulk.value
        XCTAssertEqual(trust.queuedCount, 0)
        XCTAssertEqual(app.attentionClock.attention(for: host.id), .failed(.hostKeyChanged))
        XCTAssertFalse(app.isRefreshing(host))
        let single = Task { await app.refresh(host) }
        try await wait { app.pendingTrust != nil }
        let prompt = try XCTUnwrap(app.pendingTrust)
        XCTAssertTrue(prompt.replacing)
        app.cancelTrust(prompt.id)
        await single.value
        let retry = await app.retryMonitoring(serverIDs: [host.id])
        XCTAssertTrue(retry.isEmpty)
        XCTAssertEqual(interactiveChecks, [false, true])
        XCTAssertNil(app.pendingTrust)
        XCTAssertEqual(trust.queuedCount, 0)
        XCTAssertFalse(app.isRefreshing(host))
        XCTAssertEqual(app.attentionClock.attention(for: host.id), .failed(.hostKeyChanged))
    }

    func testStaleWithoutFailureIsEligibleForFilteredRetryButNotTheLegacyFailureCommand() async throws {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let host = server()
        let probe = RetryAppProbe()
        probe.results[host.id] = .failure(.cancelled)
        let app = await makeApp(probe, servers: [host], clock: clock, interval: 5)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        clock.advance(by: 60)
        app.attentionClock.tick()
        XCTAssertTrue(app.isStale(host))
        await app.refreshAll([host], failedOnly: true)
        try await wait { !probe.origins.isEmpty && !app.isRefreshing(host) }
        XCTAssertTrue(probe.origins.allSatisfy { $0 == .automatic })
        XCTAssertEqual(app.attentionClock.attention(for: host.id), .stale)
        XCTAssertEqual(app.status(for: host), .unknown)
        clock.advance(by: 1)
        probe.results[host.id] = .success(sample(61))
        let result = await app.retryMonitoring(serverIDs: [host.id])
        XCTAssertEqual(result, [host.id: true])
        XCTAssertEqual(probe.origins.last, .manual)
        XCTAssertTrue(probe.interactive.allSatisfy { !$0 })
        XCTAssertEqual(app.attentionClock.attention(for: host.id), .healthy)
        host.enableDashboardMonitor = false
        await app.reconcileMonitoringMembership()
    }

    func testValidatedEditorSampleReleasesProtectedHostAndResumesAutomaticScheduling() async throws {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let host = server(enabled: false)
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: [host], clock: clock, interval: 5)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        probe.results[host.id] = .failure(.credentialMissing)
        await app.refresh(host)
        host.enableDashboardMonitor = true
        await app.reconcileMonitoringMembership()
        clock.advance(by: 3_600)
        await app.reconcileMonitoringMembership()
        XCTAssertEqual(app.attentionClock.attention(for: host.id), .failed(.authentication))
        XCTAssertEqual(probe.origins, [.manual])

        probe.results[host.id] = .success(sample(4, cpu: 92))
        app.applyValidatedSnapshot(.empty, to: host)
        XCTAssertEqual(app.attentionClock.attention(for: host.id), .failed(.authentication))
        app.applyValidatedSnapshot(sample(3), to: host)
        XCTAssertEqual(app.attentionClock.attention(for: host.id), .healthy)
        await app.reconcileMonitoringMembership()
        clock.advance(by: 5)
        await app.reconcileMonitoringMembership()
        try await wait { probe.origins.count == 2 && !app.isRefreshing(host) }
        XCTAssertEqual(probe.origins, [.manual, .automatic])
        XCTAssertEqual(app.snapshot(for: host).cpuUsage, 92)
        host.enableDashboardMonitor = false
        await app.reconcileMonitoringMembership()
    }

    func testRecoveryWhileWaitingForDispatchIsSkippedInTheDashboardSummary() async throws {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let host = server()
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: [host], clock: clock)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        probe.results[host.id] = .failure(.timeout)
        await app.refresh(host)
        XCTAssertTrue(app.attentionClock.isRetryable(host.id))

        // Hold the limiter inside the last dispatch interval. A separate
        // successful check in the editor makes the queued retry unnecessary.
        let request = Task { await app.retryMonitoring(serverIDs: [host.id]) }
        defer { request.cancel() }
        try await wait { app.isRefreshing(host) }
        app.applyValidatedSnapshot(sample(3), to: host)
        await app.reconcileMonitoringMembership()
        clock.advance(by: 1)
        await app.reconcileMonitoringMembership()
        let results = await request.value
        XCTAssertTrue(results.isEmpty, "An unattempted retry must count as skipped")
        XCTAssertEqual(probe.ids, [host.id])
        XCTAssertEqual(app.attentionClock.attention(for: host.id), .healthy)
        XCTAssertFalse(app.isRefreshing(host))
    }

    func testQueuedRefreshCannotMoveToAnEditedConfiguration() async throws {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 1_000))
        let first = server(), queued = server()
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: [first, queued], clock: clock)
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        probe.results[first.id] = .success(sample(1))
        await app.refresh(first)
        // The clock is fixed inside the dispatch limiter's first interval.
        let request = Task { await app.refresh(queued) }
        defer { request.cancel() }
        try await wait { app.isRefreshing(queued) }
        queued.host = "192.0.2.21"
        app.cacheConfig(queued.connectionConfig)
        await app.reconcileMonitoringMembership()
        clock.advance(by: 1)
        await app.reconcileMonitoringMembership()
        await request.value
        XCTAssertEqual(probe.ids, [first.id])
        XCTAssertFalse(app.isRefreshing(queued))
        XCTAssertNil(queued.lastSuccessfulMonitorAt)
        probe.results[queued.id] = .success(sample(2))
        await app.refresh(queued)
        XCTAssertEqual(probe.ids, [first.id, queued.id])
        XCTAssertEqual(queued.lastSuccessfulMonitorAt, sample(2).capturedAt)
    }

    func testReconfigurationDiscardsLateResultWithoutResettingBusyStateOfReplacement() async throws {
        let host = server()
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: [host])
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        let previous = sample(1)
        app.applyValidatedSnapshot(previous, to: host)
        probe.hold.insert(host.id)
        let old = Task { await app.refresh(host) }
        try await wait { probe.isWaiting(host.id) }
        host.host = "192.0.2.20"
        app.cacheConfig(host.connectionConfig)
        await app.reconcileMonitoringMembership()
        await old.value
        let replacement = Task { await app.refresh(host) }
        try await wait { app.isRefreshing(host) }
        probe.finish(host.id, with: .success(sample(2, cpu: 77)))
        try await wait { probe.ids.count == 2 && probe.isWaiting(host.id) }
        XCTAssertTrue(app.isRefreshing(host))
        XCTAssertEqual(app.snapshot(for: host), previous)
        XCTAssertEqual(host.lastSuccessfulMonitorAt, previous.capturedAt)
        XCTAssertEqual(app.history(for: host).map(\.date), [previous.capturedAt])
        probe.finish(host.id, with: .failure(.timeout))
        await replacement.value
        XCTAssertEqual(app.attentionClock.attention(for: host.id), .failed(.timeout))
        XCTAssertFalse(app.isRefreshing(host))
    }

    func testCredentialRotationWithSameReferenceInvalidatesOnlyItsOwnRequests() async throws {
        let changed = server(), unaffected = server()
        let identity = UUID()
        changed.identityID = identity
        unaffected.identityID = UUID()
        let probe = RetryAppProbe()
        probe.hold = [changed.id, unaffected.id]
        let app = await makeApp(probe, servers: [changed, unaffected])
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        let old = Task { await app.refreshAll([changed, unaffected]) }
        try await wait { probe.isWaiting(changed.id) && probe.isWaiting(unaffected.id) }
        app.applyResolvedConfigs(app.configs, changedIdentityIDs: [identity])
        await app.reconcileMonitoringMembership()
        XCTAssertFalse(app.isRefreshing(changed))
        XCTAssertTrue(app.isRefreshing(unaffected))
        probe.finish(changed.id, with: .failure(.credentialMissing))
        probe.finish(unaffected.id, with: .success(sample(1)))
        await old.value
        let next = Task { await app.refresh(changed) }
        try await wait { probe.isWaiting(changed.id) }
        XCTAssertNil(app.runtime(for: changed).renderState.monitoringFailure)
        XCTAssertEqual(app.attentionClock.attention(for: unaffected.id), .healthy)
        probe.finish(changed.id, with: .success(sample(2)))
        await next.value
        XCTAssertEqual(app.attentionClock.attention(for: changed.id), .healthy)
    }

    func testDeleteThenReaddSameIDRejectsOldErrorAndDoesNotReviveDeletedRecord() async throws {
        let original = server()
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: [original])
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        let id = original.id
        probe.hold.insert(id)
        let old = Task { await app.refresh(original) }
        try await wait { probe.isWaiting(id) }
        app.removeRuntimeData(for: id)
        await app.reconcileMonitoringMembership()
        await old.value
        XCTAssertNil(app.attentionClock.stateByID[id])
        XCTAssertNil(app.configs[id])
        _ = app.runtime(for: original)
        app.applyValidatedSnapshot(sample(4), to: original)
        await app.refresh(original)
        await app.reconcileMonitoringMembership()
        XCTAssertNil(app.attentionClock.stateByID[id])
        XCTAssertNil(original.lastSuccessfulMonitorAt)
        XCTAssertEqual(probe.ids, [id])

        let replacement = ServerRecord(id: id, name: "Replacement", host: "192.0.2.21", username: "fixture")
        app.initializeRuntime(for: replacement, synchronizeMonitoring: false)
        await app.reconcileMonitoringMembership()
        probe.finish(id, with: .failure(.authenticationFailed))
        let next = Task { await app.refresh(replacement) }
        try await wait { probe.ids.count == 2 && probe.isWaiting(id) }
        XCTAssertFalse(app.attentionClock.attentionIDs.contains(id))
        XCTAssertNil(app.runtime(for: replacement).renderState.monitoringFailure)
        XCTAssertNil(original.lastSuccessfulMonitorAt)
        probe.finish(id, with: .success(sample(5)))
        await next.value
        XCTAssertEqual(app.attentionClock.attention(for: id), .healthy)
        XCTAssertEqual(app.configs[id]?.host, replacement.host)
    }

    func testLocalOutageNeverCreatesRemoteFailureOrClearsExistingAttention() async throws {
        let host = server(), failed = server()
        let probe = RetryAppProbe()
        let app = await makeApp(probe, servers: [host, failed])
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        probe.results[failed.id] = .failure(.timeout)
        await app.refresh(failed)
        probe.hold.insert(host.id)
        let active = Task { await app.refresh(host) }
        try await wait { probe.isWaiting(host.id) }
        app.setMonitoringNetworkAvailable(false)
        app.setMonitoringSleeping(true)
        probe.finish(host.id, with: .failure(.connectionRefused))
        await active.value
        try await wait { !app.isRefreshing(host) }
        XCTAssertEqual(app.status(for: host), .unknown)
        XCTAssertEqual(app.attentionClock.attentionIDs, [failed.id])
        let offline = await app.retryMonitoring(serverIDs: [failed.id])
        XCTAssertTrue(offline.isEmpty)
        app.setMonitoringNetworkAvailable(true)
        let sleeping = await app.retryMonitoring(serverIDs: [failed.id])
        XCTAssertTrue(sleeping.isEmpty)
        XCTAssertEqual(probe.ids, [failed.id, host.id])
        app.setMonitoringSleeping(false)
        await app.reconcileMonitoringMembership()
        XCTAssertEqual(app.attentionClock.attention(for: failed.id), .failed(.timeout))
        XCTAssertTrue(app.attentionClock.busyAttentionIDs.isEmpty)
    }

    func testGlobalRefreshCommandsAreInvalidatedOnlyWhenSuspensionChanges() async {
        let probe = RetryAppProbe()
        let host = server()
        let app = await makeApp(probe, servers: [host])
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        var publications = 0
        let observation = app.objectWillChange.sink { publications += 1 }
        defer { observation.cancel() }

        app.applyValidatedSnapshot(sample(1), to: host)
        XCTAssertEqual(publications, 0)
        app.setMonitoringNetworkAvailable(false)
        XCTAssertTrue(app.attentionClock.isSuspended)
        XCTAssertEqual(publications, 1)
        app.setMonitoringSleeping(true)
        app.setMonitoringNetworkAvailable(true)
        XCTAssertTrue(app.attentionClock.isSuspended)
        XCTAssertEqual(publications, 1)
        app.setMonitoringSleeping(false)
        XCTAssertFalse(app.attentionClock.isSuspended)
        XCTAssertEqual(publications, 2)
    }

    func testRapidReconnectDoesNotLetAnInterruptedSampleClearANewRequest() async throws {
        let host = server()
        let probe = RetryAppProbe()
        probe.hold.insert(host.id)
        let app = await makeApp(probe, servers: [host])
        defer { probe.close(); _ = app.beginShutdownStateTransition() }
        let old = Task { await app.refresh(host) }
        try await wait { probe.isWaiting(host.id) }
        app.setMonitoringNetworkAvailable(false)
        XCTAssertFalse(app.isRefreshing(host))
        app.setMonitoringNetworkAvailable(true)
        let replacement = Task { await app.refresh(host) }
        try await wait { app.isRefreshing(host) }
        probe.finish(host.id, with: .success(sample(1)))
        await old.value
        try await wait { probe.ids.count == 2 && probe.isWaiting(host.id) }
        XCTAssertTrue(app.isRefreshing(host))
        XCTAssertNil(host.lastSuccessfulMonitorAt)
        probe.finish(host.id, with: .success(sample(2)))
        await replacement.value
        XCTAssertEqual(host.lastSuccessfulMonitorAt, sample(2).capturedAt)
        XCTAssertFalse(app.isRefreshing(host))
    }

    private func makeApp(
        _ probe: RetryAppProbe,
        servers: [ServerRecord],
        clock: any MonitoringClock = SystemMonitoringClock(),
        interval: TimeInterval = 0,
        trust: HostTrustCoordinator? = nil,
        history: MacMonitoringHistoryService? = nil
    ) async -> AppState {
        let app = AppState(
            trustCoordinator: trust ?? HostTrustCoordinator(
                inspector: { _, _ in XCTFail("Fixture must not inspect a real host."); throw CancellationError() },
                truster: { _, _ in XCTFail("A monitor retry must never trust a host automatically.") }
            ),
            monitoringClock: clock,
            terminalRegistry: TerminalSessionRegistry(attachProcess: false),
            fileServicesEnabled: false,
            monitoringHistoryService: history,
            initialRefreshInterval: interval,
            observeNetwork: false
        )
        app.testMonitoringCollector = { try await probe.collect($0, origin: $1, interactive: $2) }
        for server in servers { app.initializeRuntime(for: server, synchronizeMonitoring: false) }
        await app.reconcileMonitoringMembership()
        return app
    }

    private func server(enabled: Bool = true) -> ServerRecord {
        ServerRecord(name: "Local test", host: "192.0.2.10", username: "fixture", enableDashboardMonitor: enabled)
    }

    private func sample(_ second: TimeInterval, cpu: Double = 42) -> ServerSnapshot {
        var snapshot = ServerSnapshot.empty
        snapshot.capturedAt = Date(timeIntervalSince1970: 1_000 + second)
        snapshot.cpuUsage = cpu
        return snapshot
    }

    private enum Timeout: Error { case collection }

    private func wait(
        file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool
    ) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("A controlled monitor request did not reach its expected state.", file: file, line: line)
        throw Timeout.collection
    }
}

@MainActor
private final class RetryAppProbe {
    var ids: [UUID] = []
    var origins: [MonitoringRequestOrigin] = []
    var interactive: [Bool] = []
    var results: [UUID: Result<ServerSnapshot, ConnectionError>] = [:]
    var hold: Set<UUID> = []
    private var pending: [UUID: CheckedContinuation<ServerSnapshot, Error>] = [:]
    private var closed = false

    func collect(_ id: UUID, origin: MonitoringRequestOrigin, interactive: Bool) async throws -> ServerSnapshot {
        guard !closed else { throw CancellationError() }
        ids.append(id)
        origins.append(origin)
        self.interactive.append(interactive)
        if hold.contains(id) {
            // Deliberately ignore cancellation to exercise late completions.
            return try await withCheckedThrowingContinuation { pending[id] = $0 }
        }
        guard let result = results[id] else {
            XCTFail("Unexpected monitor request outside the chosen scope.")
            throw CancellationError()
        }
        return try result.get()
    }

    func isWaiting(_ id: UUID) -> Bool { pending[id] != nil }

    func finish(_ id: UUID, with result: Result<ServerSnapshot, ConnectionError>) {
        pending.removeValue(forKey: id)?.resume(with: result)
    }

    func close() {
        closed = true
        for continuation in pending.values { continuation.resume(throwing: CancellationError()) }
        pending.removeAll()
    }
}
#endif
