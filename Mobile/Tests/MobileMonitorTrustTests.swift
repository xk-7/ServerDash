import Combine
import Foundation
import XCTest
@testable import ServerDashMobile

@MainActor
final class MobileMonitorTrustTests: XCTestCase {
    func testOnlyTypedTrustAndCredentialErrorsRequireAUserDecision() {
        let protected: [(Error, MobileMonitoringFailure)] = [
            (RemoteConnectionFailure.authenticationFailed, .authentication),
            (RemoteConnectionFailure.passwordAuthenticationUnsupported, .authentication),
            (RemoteConnectionFailure.invalidPrivateKey, .invalidPrivateKey),
            (RemoteConnectionFailure.missingCredential, .missingCredential),
            (RemoteConnectionFailure.hostKeyRejected, .untrustedHost),
            (KeychainError.invalidData, .keychain),
            (KeychainError.unexpectedStatus(-25308), .keychain),
            (MobileMonitoringFailure.hostKeyChanged, .hostKeyChanged),
            (ConnectionError.hostKeyChanged(oldFingerprint: "one", newFingerprint: "two"), .hostKeyChanged)
        ]
        for (error, expected) in protected {
            let failure = MobileMonitoringFailure.classify(error)
            XCTAssertEqual(failure, expected)
            XCTAssertTrue(failure.requiresManualAction)
        }

        let text = "host key changed authentication failed timeout private-detail"
        let retryable: [(Error, MobileMonitoringFailure)] = [
            (RemoteConnectionFailure.transport(text), .connection),
            (RemoteConnectionFailure.authenticationTimedOut, .timeout),
            (RemoteConnectionFailure.timedOut, .timeout),
            (RemoteConnectionFailure.unsupported(text), .collection),
            (MonitoringError.invalidResponse(text), .collection),
            (NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: text]), .collection)
        ]
        for (error, expected) in retryable {
            let failure = MobileMonitoringFailure.classify(error)
            XCTAssertEqual(failure, expected)
            XCTAssertFalse(failure.requiresManualAction)
            XCTAssertFalse(failure.message.contains("private-detail"))
        }
    }

    func testAutomaticBatchAndSingleMemberRetryFailSilentlyAtTheHandshake() async throws {
        for changed in [false, true] {
            for source in [Batch.automatic, .all, .failed] {
                let fixture = makeFixture(first: source == .failed ? .timeout : .normal)
                if changed { try fixture.store.trust(fixture.key("previous").probe) }
                let before = try? Data(contentsOf: fixture.store.knownHostsURL)
                if source == .failed {
                    try await fixture.batch(.all)
                    XCTAssertTrue(fixture.runtime.canRetryMonitor(fixture.server))
                }
                try await fixture.batch(source)
                XCTAssertEqual(fixture.runtime.errors[fixture.server.id], changed ? .hostKeyChanged : .untrustedHost)
                XCTAssertFalse(fixture.runtime.canRetryMonitor(fixture.server))
                fixture.runtime.suspendForBackground()
                fixture.runtime.resumeFromBackground()
                try await fixture.batch(.automatic)
                try await fixture.batch(.all)
                try await fixture.batch(.failed)
                XCTAssertNil(fixture.broker.pending)
                XCTAssertEqual(fixture.prompts, 0)
                XCTAssertEqual(try? Data(contentsOf: fixture.store.knownHostsURL), before)
                await fixture.assertActivity(connects: source == .failed ? 2 : 1, callbacks: 1, commands: 0)
            }
        }
    }

    func testMatchingFingerprintOnAnotherPortOrAlgorithmIsNotTrusted() async throws {
        for differentPort in [true, false] {
            let fixture = makeFixture()
            let wire = fixture.key("wire")
            let unrelated = RemoteHostKeyPresentation(
                host: wire.host, port: differentPort ? 22 : wire.port,
                algorithm: differentPort ? wire.algorithm : "ssh-rsa", keyBlob: wire.keyBlob
            )
            try fixture.store.trust(unrelated.probe)
            let original = try Data(contentsOf: fixture.store.knownHostsURL)
            try await fixture.batch(.all)
            XCTAssertEqual(fixture.runtime.errors[fixture.server.id], differentPort ? .untrustedHost : .hostKeyChanged)
            XCTAssertEqual(try Data(contentsOf: fixture.store.knownHostsURL), original)
            XCTAssertEqual(fixture.prompts, 0)
            await fixture.assertActivity(connects: 1, callbacks: 1, commands: 0)
        }
    }

    func testTrustedHostRemovalUsesSelectedTabSeparatedPortAndKeepsUnrelatedRows() async throws {
        let store = makeFixture().store
        let header = "# header\r\n\r\n"
        let selected = "[a]:2222\tssh-ed25519\tbmV3\r\n"
        let others = "a,[a]:22 ssh-rsa b2xk\n[a]:2222 ssh-rsa bmV3\n[a]:2222 \tssh-ed25519 b2xk\nb\tssh-ed25519\tbmV3"
        try Data((header + selected + others).utf8).write(to: store.knownHostsURL)
        let originalDefault = try XCTUnwrap(store.existingFingerprint(host: "a", port: 22))
        let rows = store.rows()
        XCTAssertEqual(rows.count, 5)
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
        XCTAssertEqual(rows.last?.lookupHost, "b")
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.host, "a")
        XCTAssertEqual(row.port, 2222)
        XCTAssertEqual(row.lookupHost, "[a]:2222")
        XCTAssertEqual(row.algorithm, "ED25519")
        XCTAssertEqual(row.fingerprint, TrustedHostStore.fingerprint(for: selected))
        try store.remove(row)
        let expected = Data((header + others).utf8)
        XCTAssertEqual(try Data(contentsOf: store.knownHostsURL), expected)
        XCTAssertEqual(store.existingFingerprint(host: "a", port: 22), originalDefault)
        XCTAssertThrowsError(try store.remove(row))
        XCTAssertEqual(try Data(contentsOf: store.knownHostsURL), expected)

        let defaultLine = "a,[a]:22 ssh-rsa b2xk\n"
        try Data((selected + defaultLine).utf8).write(to: store.knownHostsURL)
        try store.remove(XCTUnwrap(store.rows().first))
        XCTAssertEqual(store.rows().map(\.port), [22])
        XCTAssertEqual(store.rows().first?.fingerprint, originalDefault)
        XCTAssertEqual(try Data(contentsOf: store.knownHostsURL), Data(defaultLine.utf8))
    }

    func testExplicitReplacementAndRemovalPreserveCoLocatedAliasKeyAndComment() async throws {
        for separator in [" ", "\t"] {
            let fixture = makeFixture()
            let store = fixture.store
            let previous = fixture.key("previous")
            let fields = "\(separator)ssh-ed25519\(separator)\(previous.keyBlob.base64EncodedString()) note for B\r\n"
            let initial = Data(("b.example,[\(previous.host)]:\(previous.port)" + fields).utf8)
            let other = Data(("b.example" + fields).utf8)
            try initial.write(to: store.knownHostsURL)
            try await fixture.answer(.trustAndStore, previous: previous.fingerprint)
            XCTAssertEqual(fixture.storedFingerprint, fixture.key("wire").fingerprint)
            XCTAssertEqual(store.existingKeys(host: "b.example", port: 22).map(\.fingerprint), [previous.fingerprint])
            XCTAssertTrue(try Data(contentsOf: store.knownHostsURL).starts(with: other))
            await fixture.assertActivity(connects: 1, callbacks: 1, commands: 1)

            try initial.write(to: store.knownHostsURL)
            let row = try XCTUnwrap(store.rows().first { $0.host == previous.host })
            try store.remove(row)
            XCTAssertEqual(try Data(contentsOf: store.knownHostsURL), other)
            XCTAssertEqual(store.existingKeys(host: "b.example", port: 22).map(\.fingerprint), [previous.fingerprint])

            let unsafe = Data(("b.example,[bad]:oops,[\(previous.host)]:\(previous.port)" + fields).utf8)
            try unsafe.write(to: store.knownHostsURL)
            XCTAssertTrue(store.rows().isEmpty)
            try await fixture.answer(.trustAndStore, previous: previous.fingerprint)
            XCTAssertEqual(fixture.runtime.manualFailures[fixture.server.id], .trustStore)
            XCTAssertEqual(try Data(contentsOf: store.knownHostsURL), unsafe)
            await fixture.assertActivity(connects: 2, callbacks: 2, commands: 1)
        }
    }

    func testTrustedHostRemovalSkipsMalformedTargetsAndPreservesOtherAliases() async throws {
        let store = makeFixture().store
        let invalid = [
            "[a]", "[a]:", "[a]:0", "[a]:65536", "[a]:bad", "[a]:22x", "[]:22", "a:2222",
            "[a]:bad,a", "a,,b", "|1|hash|host", "*.test", "!a,b"
        ].map { "\($0) ssh-ed25519 bmV3\n" }.joined()
        let prefix = invalid + "a ssh-rsa b2xk\n2001:db8::1 ssh-ed25519 bmV3\n"
        let original = prefix + "[a]:2222,[2001:db8::1]:2222\tssh-ed25519\tbmV3 # alias"
        try Data(original.utf8).write(to: store.knownHostsURL)
        let rows = store.rows()
        XCTAssertEqual(rows.map(\.lookupHost), ["a", "2001:db8::1", "[a]:2222", "[2001:db8::1]:2222"])
        let row = try XCTUnwrap(rows.last)
        try store.remove(row)
        let remaining = Data((prefix + "[a]:2222\tssh-ed25519\tbmV3 # alias").utf8)
        XCTAssertEqual(try Data(contentsOf: store.knownHostsURL), remaining)
        let stale = try XCTUnwrap(store.rows().last)
        let corrupted = remaining + Data([0xff])
        try corrupted.write(to: store.knownHostsURL)
        XCTAssertThrowsError(try store.remove(stale))
        XCTAssertEqual(try Data(contentsOf: store.knownHostsURL), corrupted)
    }

    func testPausedSingleHostCanRejectTrustOnceThenSaveWithoutEnablingMonitoring() async throws {
        let fixture = makeFixture()
        let server = fixture.server
        server.enableDashboardMonitor = false
        try await fixture.answer(.reject)
        XCTAssertEqual(fixture.runtime.manualFailures[server.id], .untrustedHost)
        XCTAssertNil(server.lastSuccessfulMonitorAt)
        try await fixture.answer(.trustOnce)
        XCTAssertEqual(fixture.runtime.statuses[server.id], .online)
        XCTAssertNil(fixture.runtime.manualFailures[server.id])
        XCTAssertNotNil(server.lastSuccessfulMonitorAt)
        XCTAssertFalse(server.enableDashboardMonitor)
        try await fixture.batch(.all)
        await fixture.assertActivity(connects: 2, callbacks: 2, commands: 1)
        XCTAssertTrue(fixture.store.allKeys().isEmpty)

        server.enableDashboardMonitor = true
        try await fixture.batch(.automatic)
        XCTAssertEqual(fixture.runtime.manualFailures[server.id], .untrustedHost)
        XCTAssertEqual(fixture.prompts, 2)
        try await fixture.answer(.trustAndStore)
        XCTAssertEqual(fixture.storedFingerprint, fixture.key("wire").fingerprint)
        try await fixture.batch(.automatic)
        XCTAssertEqual(fixture.runtime.statuses[server.id], .online)
        XCTAssertEqual(fixture.prompts, 3)
        await fixture.assertActivity(connects: 5, callbacks: 5, commands: 3)
    }

    func testChangedKeyRequiresExplicitReplacementEvenAfterTrustOnce() async throws {
        let fixture = makeFixture()
        let original = fixture.key("previous")
        try fixture.store.trust(original.probe)
        try await fixture.batch(.automatic)
        XCTAssertEqual(fixture.runtime.manualFailures[fixture.server.id], .hostKeyChanged)
        try await fixture.answer(.reject, previous: original.fingerprint)
        XCTAssertEqual(fixture.storedFingerprint, original.fingerprint)
        XCTAssertEqual(fixture.runtime.manualFailures[fixture.server.id], .hostKeyChanged)
        try await fixture.answer(.trustOnce, previous: original.fingerprint)
        XCTAssertEqual(fixture.storedFingerprint, original.fingerprint)
        XCTAssertEqual(fixture.runtime.statuses[fixture.server.id], .online)
        try await fixture.batch(.automatic)
        XCTAssertEqual(fixture.runtime.manualFailures[fixture.server.id], .hostKeyChanged)
        try await fixture.answer(.trustAndStore, previous: original.fingerprint)
        XCTAssertEqual(fixture.storedFingerprint, fixture.key("wire").fingerprint)
        try await fixture.batch(.automatic)
        XCTAssertEqual(fixture.prompts, 3)
        XCTAssertEqual(fixture.runtime.statuses[fixture.server.id], .online)
        await fixture.assertActivity(connects: 6, callbacks: 6, commands: 3)
    }

    func testSingleTapCannotUpgradeAnAutomaticHandshake() async throws {
        let fixture = makeFixture(first: .delayed)
        let automatic = try XCTUnwrap(fixture.start(automatic: true))
        try await until { await fixture.engine.waiting }
        XCTAssertEqual(fixture.start(), automatic)
        await fixture.engine.release()
        try await until { fixture.runtime.refreshingServerIDs.isEmpty }
        XCTAssertEqual(fixture.runtime.manualFailures[fixture.server.id], .untrustedHost)
        XCTAssertEqual(fixture.prompts, 0)
        await fixture.assertActivity(connects: 1, callbacks: 1, commands: 0)
    }

    func testSingleTapCannotUpgradeAQueuedAutomaticRequest() async throws {
        let fixture = makeFixture(first: .delayed, limit: 1)
        let other = ServerRecord(name: "First", host: "first.example.test", username: "tester")
        XCTAssertNotNil(fixture.runtime.refresh(
            server: other, identities: [], keys: [], routes: [], automatic: true
        ))
        try await until { await fixture.engine.waiting }
        let queued = try XCTUnwrap(fixture.start(automatic: true))
        XCTAssertEqual(fixture.start(), queued)
        await fixture.assertActivity(connects: 1, callbacks: 0, commands: 0)
        await fixture.engine.release()
        try await until { fixture.runtime.refreshingServerIDs.isEmpty }
        XCTAssertEqual(fixture.runtime.manualFailures[other.id], .untrustedHost)
        XCTAssertEqual(fixture.runtime.manualFailures[fixture.server.id], .untrustedHost)
        XCTAssertEqual(fixture.prompts, 0)
        await fixture.assertActivity(connects: 2, callbacks: 2, commands: 0)
    }

    func testBatchCannotAnswerAPendingSingleHostPrompt() async throws {
        let fixture = makeFixture()
        XCTAssertNotNil(fixture.start())
        let pending = try await fixture.waitForPrompt()
        try await fixture.batch(.all)
        try await fixture.batch(.failed)
        try await fixture.batch(.automatic)
        XCTAssertEqual(fixture.broker.pending?.id, pending.id)
        XCTAssertEqual(fixture.prompts, 1)
        await fixture.assertActivity(connects: 1, callbacks: 1, commands: 0)
        fixture.broker.respond(.trustOnce, requestID: pending.id)
        try await until { fixture.runtime.refreshingServerIDs.isEmpty }
        XCTAssertEqual(fixture.runtime.statuses[fixture.server.id], .online)
        await fixture.assertActivity(connects: 1, callbacks: 1, commands: 1)
    }

    func testLateHandshakeAfterBackgroundCannotOpenAPromptOrAffectReplacement() async throws {
        let fixture = makeFixture(first: .delayed)
        let original = try XCTUnwrap(fixture.start())
        try await until { await fixture.engine.waiting }
        fixture.runtime.suspendForBackground()
        fixture.runtime.resumeFromBackground()
        let replacement = try XCTUnwrap(fixture.start())
        XCTAssertNotEqual(original, replacement)
        await fixture.engine.release()
        try await until { await fixture.engine.callbacks == 2 }
        let pending = try await fixture.waitForPrompt()
        XCTAssertEqual(fixture.prompts, 1)
        XCTAssertEqual(fixture.start(), replacement)
        XCTAssertTrue(fixture.store.allKeys().isEmpty)
        fixture.broker.respond(.trustOnce, requestID: pending.id)
        try await until { fixture.runtime.refreshingServerIDs.isEmpty }
        XCTAssertEqual(fixture.runtime.statuses[fixture.server.id], .online)
        await fixture.assertActivity(connects: 2, callbacks: 2, commands: 1)
    }

    func testLateBackgroundCallbackRejectsEvenAPreviouslyTrustedKey() async throws {
        for trusted in [false, true] {
            let fixture = makeFixture(first: .delayed)
            if trusted { try fixture.store.trust(fixture.key("wire").probe) }
            let before = try? Data(contentsOf: fixture.store.knownHostsURL)
            XCTAssertNotNil(fixture.start())
            try await until { await fixture.engine.waiting }
            fixture.runtime.suspendForBackground()
            await fixture.engine.release()
            try await until { await fixture.engine.finishedCallbacks == 1 }
            let accepted = await fixture.engine.accepted
            XCTAssertEqual(accepted, 0)
            XCTAssertEqual(fixture.prompts, 0)
            XCTAssertNil(fixture.broker.pending)
            XCTAssertNil(fixture.server.lastSuccessfulMonitorAt)
            XCTAssertEqual(try? Data(contentsOf: fixture.store.knownHostsURL), before)
            await fixture.assertActivity(connects: 1, callbacks: 1, commands: 0)
        }
    }

    func testBackgroundDismissesAPendingPromptAndAnOldButtonCannotAnswerItsReplacement() async throws {
        let fixture = makeFixture()
        XCTAssertNotNil(fixture.start())
        let old = try await fixture.waitForPrompt()
        fixture.runtime.suspendForBackground()
        XCTAssertNil(fixture.broker.pending)
        fixture.runtime.resumeFromBackground()
        XCTAssertNotNil(fixture.start())
        let new = try await fixture.waitForPrompt()
        XCTAssertNotEqual(old.id, new.id)
        fixture.broker.respond(.trustAndStore, requestID: old.id)
        fixture.broker.respond(.reject, requestID: old.id)
        XCTAssertEqual(fixture.broker.pending?.id, new.id)
        XCTAssertTrue(fixture.store.allKeys().isEmpty)
        fixture.broker.respond(.trustOnce, requestID: new.id)
        try await until { fixture.runtime.refreshingServerIDs.isEmpty }
        XCTAssertTrue(fixture.store.allKeys().isEmpty)
        await fixture.assertActivity(connects: 2, callbacks: 2, commands: 1)
    }

    func testDeletingOneHostPreservesAnUnrelatedQueuedHandshake() async throws {
        let fixture = makeFixture()
        XCTAssertNotNil(fixture.start())
        let old = try await fixture.waitForPrompt()
        let other = ServerRecord(name: "Other", host: "other.example.test", username: "tester")
        XCTAssertNotNil(fixture.runtime.refresh(server: other, identities: [], keys: [], routes: []))
        try await until { await fixture.engine.callbacks == 2 }
        fixture.runtime.removeServer(serverID: fixture.server.id)
        let next = try await fixture.waitForPrompt()
        XCTAssertEqual(next.presentation.host, other.host)
        fixture.broker.respond(.trustAndStore, requestID: old.id)
        XCTAssertEqual(fixture.broker.pending?.id, next.id)
        fixture.broker.respond(.trustOnce, requestID: next.id)
        try await until { fixture.runtime.refreshingServerIDs.isEmpty }
        XCTAssertNil(fixture.runtime.statuses[fixture.server.id])
        XCTAssertEqual(fixture.runtime.statuses[other.id], .online)
        XCTAssertTrue(fixture.store.allKeys().isEmpty)
        await fixture.assertActivity(connects: 2, callbacks: 2, commands: 1)
    }

    func testAnswerRechecksCurrentConfigurationBeforePersisting() async throws {
        let fixture = makeFixture()
        XCTAssertNotNil(fixture.start())
        let old = try await fixture.waitForPrompt()
        fixture.server.host = "edited.example.test"
        fixture.broker.respond(.trustAndStore, requestID: old.id)
        try await until { fixture.runtime.refreshingServerIDs.isEmpty }
        XCTAssertTrue(fixture.store.allKeys().isEmpty)
        XCTAssertNil(fixture.runtime.statuses[fixture.server.id])
        XCTAssertNil(fixture.server.lastSuccessfulMonitorAt)
        await fixture.assertActivity(connects: 1, callbacks: 1, commands: 0)
    }

    func testQueuedReplacementRechecksStoredKeyAtPresentationAndAtAnswer() async throws {
        let fixture = makeFixture()
        let first = fixture.key("first")
        let terminal = Task { try await fixture.broker.evaluate(first) }
        defer { terminal.cancel() }
        let initial = try await fixture.waitForPrompt()
        let check = TrustCheck()
        let monitor = Task {
            try await fixture.broker.evaluate(
                fixture.key("wire"), requestID: UUID(), interactive: true, isCurrent: { check.isCurrent() }
            )
        }
        defer { monitor.cancel() }
        try await until { check.calls > 0 }
        fixture.broker.respond(.trustAndStore, requestID: initial.id)
        let saved = try await terminal.value
        XCTAssertEqual(saved, .trustAndStore)
        let next = try await fixture.waitForPrompt()
        XCTAssertEqual(next.oldFingerprint, first.fingerprint)
        let intervening = fixture.key("intervening")
        try fixture.store.trust(intervening.probe, replacing: true)
        fixture.broker.respond(.trustAndStore, requestID: next.id)
        do {
            _ = try await monitor.value
            XCTFail("An answer for a superseded fingerprint must not overwrite a newer key")
        } catch {
            XCTAssertEqual(error as? MobileMonitoringFailure, .hostKeyChanged)
        }
        XCTAssertEqual(fixture.storedFingerprint, intervening.fingerprint)
    }

    func testFailedExplicitSaveDoesNotAuthorizeTheHandshake() async throws {
        let missingDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID())")
        let store = TrustedHostFileStore(knownHostsURL: missingDirectory.appendingPathComponent("known_hosts"))
        let broker = MobileHostTrustBroker(store: store)
        let key = RemoteHostKeyPresentation(
            host: "fixture.example.test", port: 22, algorithm: "ssh-ed25519", keyBlob: Data("wire".utf8)
        )
        let monitor = Task {
            try await broker.evaluate(key, requestID: UUID(), interactive: true, isCurrent: { true })
        }
        defer { monitor.cancel() }
        try await until { broker.pending != nil }
        let id = try XCTUnwrap(broker.pending?.id)
        broker.respond(.trustAndStore, requestID: id)
        do {
            _ = try await monitor.value
            XCTFail("The trust write failed")
        } catch {
            XCTAssertEqual(error as? MobileMonitoringFailure, .trustStore)
            XCTAssertTrue(MobileMonitoringFailure.classify(error).requiresManualAction)
        }
        XCTAssertNil(broker.pending)
        XCTAssertTrue(store.allKeys().isEmpty)
    }

    func testDamagedTrustFileIsNeverPresentedAsFirstUse() async throws {
        let other = "other.example.test ssh-ed25519 b3RoZXI=\n"
        let previous = "[monitor.example.test]:2222 ssh-ed25519 b2xk\n"
        for bytes in [
            Data((other + previous).utf8) + Data([0xff]),
            Data((other + "[monitor.example.test]:2222 ssh-ed25519 !broken!\n").utf8)
        ] {
            let fixture = makeFixture()
            let url = fixture.store.knownHostsURL
            try bytes.write(to: url)
            try await fixture.batch(.automatic)
            XCTAssertEqual(fixture.runtime.manualFailures[fixture.server.id], .trustStore)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            XCTAssertNotNil(fixture.start())
            try await until { fixture.broker.pending != nil || fixture.runtime.refreshingServerIDs.isEmpty }
            if let unexpected = fixture.broker.pending {
                XCTFail("An unreadable trust record must not offer first-use approval")
                fixture.broker.respond(.trustAndStore, requestID: unexpected.id)
            }
            try await until { fixture.runtime.refreshingServerIDs.isEmpty }
            XCTAssertEqual(fixture.prompts, 0)
            XCTAssertEqual(fixture.runtime.errors[fixture.server.id], .trustStore)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            await fixture.assertActivity(connects: 2, callbacks: 2, commands: 0)
        }
    }

    func testTrustFileBecomingUnreadableBeforeAnswerBlocksOnceAndSave() async throws {
        for decision in [RemoteHostTrustDecision.trustOnce, .trustAndStore] {
            let fixture = makeFixture()
            XCTAssertNotNil(fixture.start())
            let request = try await fixture.waitForPrompt()
            let bytes = Data([0xc3, 0x28])
            try bytes.write(to: fixture.store.knownHostsURL)
            fixture.broker.respond(decision, requestID: request.id)
            try await until { fixture.runtime.refreshingServerIDs.isEmpty }
            XCTAssertEqual(fixture.runtime.manualFailures[fixture.server.id], .trustStore)
            XCTAssertEqual(try Data(contentsOf: fixture.store.knownHostsURL), bytes)
            await fixture.assertActivity(connects: 1, callbacks: 1, commands: 0)
        }
    }

    func testUnreadableFileAtQueueHeadCannotBecomeAFirstUsePrompt() async throws {
        let fixture = makeFixture()
        let first = Task { try await fixture.broker.evaluate(fixture.key("first")) }
        defer { first.cancel() }
        let visible = try await fixture.waitForPrompt()
        let check = TrustCheck()
        let waiting = Task {
            try await fixture.broker.evaluate(
                fixture.key("wire"), requestID: UUID(), interactive: true, isCurrent: { check.isCurrent() }
            )
        }
        defer { waiting.cancel() }
        try await until { check.calls > 0 }
        // A directory predictably fails a file read even on privileged test hosts.
        try FileManager.default.createDirectory(at: fixture.store.knownHostsURL, withIntermediateDirectories: false)
        fixture.broker.respond(.reject, requestID: visible.id)
        let rejected = try await first.value
        XCTAssertEqual(rejected, .reject)
        XCTAssertNil(fixture.broker.pending)
        if fixture.broker.pending != nil { fixture.broker.rejectAll() }
        do {
            _ = try await waiting.value
            XCTFail("Unreadable storage cannot be treated as an empty trust file")
        } catch {
            XCTAssertEqual(error as? MobileMonitoringFailure, .trustStore)
        }
        XCTAssertEqual(fixture.prompts, 1)
    }

    func testRestoredOldKeyRequiresNewExplicitReplacementAndPreservesOtherRows() async throws {
        let fixture = makeFixture()
        XCTAssertNotNil(fixture.start())
        let firstUse = try await fixture.waitForPrompt()
        XCTAssertFalse(firstUse.changed)
        let previous = fixture.key("previous")
        let other = "other.example.test ssh-ed25519 b3RoZXI=\nunrelated.example.test ssh-ed25519 !broken!\n"
        let restored = Data((other + previous.keyLine + "\n").utf8)
        try restored.write(to: fixture.store.knownHostsURL)
        fixture.broker.respond(.trustAndStore, requestID: firstUse.id)
        try await until { fixture.runtime.refreshingServerIDs.isEmpty }
        XCTAssertEqual(fixture.runtime.manualFailures[fixture.server.id], .hostKeyChanged)
        XCTAssertEqual(try Data(contentsOf: fixture.store.knownHostsURL), restored)
        await fixture.assertActivity(connects: 1, callbacks: 1, commands: 0)
        try await fixture.answer(.trustAndStore, previous: previous.fingerprint)
        XCTAssertEqual(fixture.storedFingerprint, fixture.key("wire").fingerprint)
        XCTAssertTrue(try Data(contentsOf: fixture.store.knownHostsURL).starts(with: other.utf8))
        await fixture.assertActivity(connects: 2, callbacks: 2, commands: 1)
    }

    func testRetiredValidatorCancelsItsPendingPromptAndRejectsFutureCallbacks() async throws {
        let fixture = makeFixture()
        let key = fixture.key("wire")
        let validation = MobileHostKeyValidation { [broker = fixture.broker] presentation in
            try await broker.evaluate(presentation)
        }
        let pending = Task { try await validation.check(key) }
        defer { validation.cancel() }
        let visible = try await fixture.waitForPrompt()
        validation.cancel()
        // Race the old button with the main-actor hop that removes the prompt.
        fixture.broker.respond(.trustAndStore, requestID: visible.id)
        try await until { fixture.broker.pending == nil }
        do {
            try await pending.value
            XCTFail("A retired validator must cancel its independent task")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertTrue(fixture.store.allKeys().isEmpty)
        try fixture.store.trust(key.probe)
        do {
            try await validation.check(key)
            XCTFail("Even a matching key belongs to an expired handshake")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(fixture.prompts, 1)
    }

    func testExpiredQueuedRequestNeverBecomesVisibleOrAnswersATerminalPrompt() async throws {
        let fixture = makeFixture()
        let terminal = Task { try await fixture.broker.evaluate(fixture.key("terminal")) }
        defer { terminal.cancel() }
        let visible = try await fixture.waitForPrompt()
        let check = TrustCheck()
        let monitor = Task {
            try await fixture.broker.evaluate(
                fixture.key("wire"), requestID: UUID(), interactive: true, isCurrent: { check.isCurrent() }
            )
        }
        defer { monitor.cancel() }
        try await until { check.calls > 0 }
        check.valid = false
        XCTAssertEqual(fixture.broker.pending?.id, visible.id)
        fixture.broker.respond(.trustOnce, requestID: visible.id)
        let accepted = try await terminal.value
        XCTAssertEqual(accepted, .trustOnce)
        XCTAssertNil(fixture.broker.pending)
        if fixture.broker.pending != nil { fixture.broker.rejectAll() }
        do {
            _ = try await monitor.value
            XCTFail("The queued monitor has lost ownership")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(fixture.prompts, 1)
        XCTAssertTrue(fixture.store.allKeys().isEmpty)
    }

    private func makeFixture(first: TrustEngine.First = .normal, limit: Int = 3) -> TrustFixture {
        let fixture = TrustFixture(first: first, limit: limit)
        addTeardownBlock { await fixture.cleanUp() }
        return fixture
    }
}

@MainActor
private final class TrustCheck {
    var valid = true
    var calls = 0
    func isCurrent() -> Bool {
        calls += 1
        return valid
    }
}

private enum Batch { case automatic, all, failed }

@MainActor
private func until(_ condition: () async -> Bool) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(3))
    while !(await condition()) {
        guard clock.now < deadline else { throw NSError(domain: "MobileMonitorTrustTests.timeout", code: 1) }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@MainActor
private final class TrustFixture {
    let server = ServerRecord(name: "Monitor", host: "monitor.example.test", port: 2222, username: "tester")
    let store: TrustedHostFileStore
    let broker: MobileHostTrustBroker
    let engine: TrustEngine
    let runtime: MobileRuntime
    private var observation: AnyCancellable?
    private(set) var prompts = 0

    init(first: TrustEngine.First, limit: Int) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("monitor-trust-\(UUID())")
        store = TrustedHostFileStore(knownHostsURL: url)
        broker = MobileHostTrustBroker(store: store)
        engine = TrustEngine(first: first)
        runtime = MobileRuntime(engine: engine, trustBroker: broker, maxConcurrentMonitors: limit)
        observation = broker.$pending.sink { [weak self] request in
            if request != nil { self?.prompts += 1 }
        }
    }

    func cleanUp() async {
        runtime.suspendForBackground()
        await engine.release()
        try? FileManager.default.removeItem(at: store.knownHostsURL)
    }

    func key(_ blob: String) -> RemoteHostKeyPresentation {
        RemoteHostKeyPresentation(
            host: server.host, port: server.port, algorithm: "ssh-ed25519", keyBlob: Data(blob.utf8)
        )
    }

    var storedFingerprint: String? { store.existingFingerprint(host: server.host, port: server.port) }

    func start(automatic: Bool = false) -> UUID? {
        runtime.refresh(server: server, identities: [], keys: [], routes: [], automatic: automatic)
    }

    func waitForPrompt() async throws -> MobileHostTrustBroker.PendingRequest {
        try await until { self.broker.pending != nil }
        return try XCTUnwrap(broker.pending)
    }

    func answer(_ decision: RemoteHostTrustDecision, previous: String? = nil) async throws {
        XCTAssertNotNil(start())
        let prompt = try await waitForPrompt()
        XCTAssertEqual(prompt.oldFingerprint, previous)
        XCTAssertEqual(prompt.presentation, key("wire"))
        broker.respond(decision, requestID: prompt.id)
        try await until { self.runtime.refreshingServerIDs.isEmpty }
    }

    func batch(_ source: Batch) async throws {
        var completed = false
        let task = Task {
            await runtime.refreshAll(
                servers: [server], identities: [], keys: [], routes: [],
                failedOnly: source == .failed, automatic: source == .automatic
            )
            completed = true
        }
        defer { task.cancel() }
        try await until { completed }
    }

    func assertActivity(
        connects: Int, callbacks: Int, commands: Int, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let activity = await engine.activity
        XCTAssertEqual(activity.connects, connects, file: file, line: line)
        XCTAssertEqual(activity.callbacks, callbacks, file: file, line: line)
        XCTAssertEqual(activity.commands, commands, file: file, line: line)
        XCTAssertEqual(activity.closes, commands, file: file, line: line)
    }
}

private extension MobileHostKeyValidation {
    func check(_ presentation: RemoteHostKeyPresentation) async throws {
        try await withCheckedThrowingContinuation { continuation in
            validate(presentation) { continuation.resume(with: $0) }
        }
    }
}

/// Use the production callback bridge without credentials or a network.
/// The delayed case deliberately delivers a key after the owner has gone.
private actor TrustEngine: RemoteConnectionEngine, RemoteSession {
    enum First { case normal, timeout, delayed }
    nonisolated let capabilities = PlatformCapabilities.mobile
    private let first: First
    private var gate: CheckedContinuation<Void, Never>?
    private var connects = 0
    private(set) var callbacks = 0
    private(set) var finishedCallbacks = 0
    private(set) var accepted = 0
    private var commands = 0
    private var closes = 0
    var waiting: Bool { gate != nil }
    var activity: (connects: Int, callbacks: Int, commands: Int, closes: Int) {
        (connects, callbacks, commands, closes)
    }

    init(first: First) { self.first = first }

    func release() {
        gate?.resume()
        gate = nil
    }

    func connect(
        _ config: ServerConnectionConfig, trustHandler: @escaping RemoteHostTrustHandler
    ) async throws -> any RemoteSession {
        connects += 1
        if connects == 1 {
            switch first {
            case .timeout: throw RemoteConnectionFailure.timedOut
            case .delayed: await withCheckedContinuation { gate = $0 }
            case .normal: break
            }
        }
        let key = RemoteHostKeyPresentation(
            host: config.host, port: config.port, algorithm: "ssh-ed25519", keyBlob: Data("wire".utf8)
        )
        callbacks += 1
        defer { finishedCallbacks += 1 }
        try await MobileHostKeyValidation(trustHandler: trustHandler).check(key)
        accepted += 1
        return self
    }

    func execute(_ command: String, timeout: TimeInterval, maxOutputBytes: Int) async throws -> RemoteCommandResult {
        commands += 1
        return RemoteCommandResult(stdout: Data("cpu=12\nmem_total_kb=1024\n".utf8), stderr: Data(), exitCode: 0)
    }

    func openShell(dimensions: RemoteShellDimensions) async throws -> any RemoteShellSession { throw CancellationError() }
    func openSFTP() async throws -> any RemoteFileClient { throw CancellationError() }
    func close() async { closes += 1 }
}
