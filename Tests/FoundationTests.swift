import Combine
import SwiftData
import XCTest
@testable import ServerDash

final class DisplayFormatTests: XCTestCase {
    private let locale = Locale(identifier: "en_US")

    func testIntegerUsesThousandsGrouping() {
        XCTAssertEqual(DisplayFormat.integer(999, locale: locale), "999")
        XCTAssertEqual(DisplayFormat.integer(1_000, locale: locale), "1,000")
        XCTAssertEqual(DisplayFormat.integer(1_234_567, locale: locale), "1,234,567")
        XCTAssertEqual(DisplayFormat.integer(-1_000, locale: locale), "-1,000")
    }

    func testDecimalUsesThousandsGroupingAndRequestedPrecision() {
        XCTAssertEqual(
            DisplayFormat.decimal(12_345.67, fractionLength: 1, locale: locale),
            "12,345.7"
        )
    }
}

final class ConnectionErrorClassificationTests: XCTestCase {
    func testClassifiesDNSTimeoutAuthAndHostKeyErrors() {
        XCTAssertEqual(
            ConnectionError.classify("ssh: Could not resolve hostname example.test"),
            .dnsFailed
        )
        XCTAssertEqual(
            ConnectionError.classify("Connection refused"),
            .connectionRefused
        )
        XCTAssertEqual(
            ConnectionError.classify("Operation timed out"),
            .timeout
        )
        XCTAssertEqual(
            ConnectionError.classify("Permission denied (publickey,password)"),
            .authenticationFailed
        )
        XCTAssertEqual(
            ConnectionError.classify("WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!"),
            .hostKeyChanged(oldFingerprint: nil, newFingerprint: nil)
        )
        XCTAssertEqual(
            ConnectionError.classify(
                """
                WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!
                The fingerprint for the ED25519 key sent by the remote host is
                SHA256:abc+DEF/123.
                Host key verification failed.
                """
            ),
            .hostKeyChanged(oldFingerprint: nil, newFingerprint: "SHA256:abc+DEF/123")
        )
        XCTAssertEqual(
            ConnectionError.classify("Host key verification failed."),
            .hostKeyUntrusted
        )
        XCTAssertEqual(
            ConnectionError.classify("Enter passphrase for key"),
            .privateKeyOrPassphraseFailed
        )
    }

    func testKnownHostsPathIsQuotedForOpenSSHConfigurationParser() {
        let config = ServerConnectionConfig(
            id: UUID(),
            credentialID: UUID(),
            name: "Test",
            host: "example.com",
            port: 22,
            username: "root",
            authentication: .privateKey,
            privateKeyPath: ""
        )
        let arguments = SSHSupport.arguments(
            for: config,
            strictHostChecking: "yes"
        )
        let option = arguments.first { $0.hasPrefix("UserKnownHostsFile=") }

        XCTAssertEqual(option, SSHSupport.userKnownHostsOption)
        XCTAssertTrue(option?.contains("\"/") == true)
        XCTAssertTrue(option?.contains("Application Support") == true)
        XCTAssertTrue(option?.hasSuffix("\"") == true)
    }
}

final class SSHSupportAuthenticationTests: XCTestCase {
    func testPasswordAuthenticationOverridesSSHConfigForCommandAndSFTP() throws {
        let config = makeConfig(authentication: .password)

        let command = try SSHSupport.directArguments(
            for: config,
            strictHostChecking: "yes"
        )
        let sftp = try SSHSupport.directArgumentsForSFTP(config: config)

        for arguments in [command, sftp] {
            XCTAssertEqual(Array(arguments.prefix(2)), ["-F", "none"])
            XCTAssertTrue(arguments.contains("BatchMode=no"))
            XCTAssertTrue(arguments.contains("PreferredAuthentications=password,keyboard-interactive"))
            XCTAssertTrue(arguments.contains("PubkeyAuthentication=no"))
            XCTAssertTrue(arguments.contains("PasswordAuthentication=yes"))
            XCTAssertTrue(arguments.contains("KbdInteractiveAuthentication=yes"))
        }
    }

    func testKeyThenPasswordIncludesKeyboardInteractiveFallback() throws {
        let config = makeConfig(authentication: .keyThenPassword)

        let arguments = try SSHSupport.directArguments(
            for: config,
            strictHostChecking: "yes"
        )

        XCTAssertTrue(arguments.contains("PreferredAuthentications=publickey,password,keyboard-interactive"))
        XCTAssertTrue(arguments.contains("PasswordAuthentication=yes"))
        XCTAssertTrue(arguments.contains("KbdInteractiveAuthentication=yes"))
    }

    func testPrivateKeyAuthenticationDoesNotFallBackToPasswordMethods() throws {
        let config = ServerConnectionConfig(
            id: UUID(),
            credentialID: UUID(),
            name: "Test",
            host: "example.test",
            port: 2_222,
            username: "deploy",
            authentication: .privateKey,
            privateKeyPath: "/dev/null"
        )

        let command = try SSHSupport.directArguments(
            for: config,
            strictHostChecking: "yes"
        )
        let sftp = try SSHSupport.directArgumentsForSFTP(config: config)

        for arguments in [command, sftp] {
            XCTAssertTrue(arguments.contains("PreferredAuthentications=publickey"))
            XCTAssertTrue(arguments.contains("PasswordAuthentication=no"))
            XCTAssertTrue(arguments.contains("KbdInteractiveAuthentication=no"))
        }
    }

    func testMalformedPersistedRouteCannotReachDirectSSHCompatibilityPath() {
        var config = makeConfig(authentication: .password)
        config.route = nil

        XCTAssertThrowsError(
            try SSHSupport.directArguments(
                for: config,
                strictHostChecking: "yes"
            )
        ) { error in
            XCTAssertEqual(error as? ConnectionRouteError, .invalidPersistedRoute)
        }
        XCTAssertThrowsError(try SSHSupport.directArgumentsForSFTP(config: config)) { error in
            XCTAssertEqual(error as? ConnectionRouteError, .invalidPersistedRoute)
        }

        let compatibilityArguments = SSHSupport.arguments(
            for: config,
            strictHostChecking: "yes"
        )
        XCTAssertTrue(compatibilityArguments.contains("ProxyCommand=/usr/bin/false"))
        XCTAssertEqual(Array(compatibilityArguments.prefix(2)), ["-F", "none"])
    }

    func testAskPassKeepsPasswordAndKeyPassphraseAccountsSeparate() throws {
        let credentialID = UUID()
        let keyID = UUID()
        let passphraseAccount = KeychainService.passphraseAccount(for: keyID)
        try KeychainService.savePassword("login-secret", for: credentialID)
        try KeychainService.saveSecret("key-secret", account: passphraseAccount)
        defer {
            try? KeychainService.deletePassword(for: credentialID)
            try? KeychainService.deleteSecret(account: passphraseAccount)
        }
        var config = ServerConnectionConfig(
            id: UUID(),
            credentialID: credentialID,
            name: "Test",
            host: "example.test",
            port: 2_222,
            username: "deploy",
            authentication: .keyThenPassword,
            privateKeyPath: ""
        )
        config.sshKeyID = keyID
        config.hasPassphrase = true

        let environment = SSHSupport.environment(for: config)

        XCTAssertEqual(environment["SERVERDASH_PASSWORD_ACCOUNT"], credentialID.uuidString)
        XCTAssertEqual(environment["SERVERDASH_PASSPHRASE_ACCOUNT"], passphraseAccount)
        XCTAssertNil(environment["SERVERDASH_KEYCHAIN_ACCOUNT"])
        XCTAssertFalse(environment["SSH_ASKPASS", default: ""].isEmpty)
        XCTAssertEqual(environment["SSH_ASKPASS_REQUIRE"], "force")
    }

    private func makeConfig(authentication: AuthenticationMethod) -> ServerConnectionConfig {
        ServerConnectionConfig(
            id: UUID(),
            credentialID: UUID(),
            name: "Test",
            host: "example.test",
            port: 2_222,
            username: "deploy",
            authentication: authentication,
            privateKeyPath: ""
        )
    }
}

final class DiagnosticRedactorTests: XCTestCase {
    func testRedactsSecretsAndIPByDefault() {
        let text = "password=super-secret host=203.0.113.10 peer=[2001:db8::42]:22 link=[fe80::1%en0] at 12:34:56 mac AA:BB:CC:DD:EE:FF"
        XCTAssertTrue(DiagnosticRedactor.redact(text).contains("[REDACTED]"))
        XCTAssertFalse(DiagnosticRedactor.redact(text).contains("203.0.113.10"))
        XCTAssertFalse(DiagnosticRedactor.redact(text).contains("2001:db8::42"))
        XCTAssertFalse(DiagnosticRedactor.redact(text).contains("fe80::1"))
        XCTAssertTrue(DiagnosticRedactor.redact(text, hideIP: true).contains("[IP]"))
        XCTAssertTrue(DiagnosticRedactor.redact(text).contains("12:34:56"))
        XCTAssertTrue(DiagnosticRedactor.redact(text).contains("AA:BB:CC:DD:EE:FF"))
        XCTAssertFalse(
            DiagnosticRedactor.redact(
                "-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----"
            ).contains("abc")
        )
        XCTAssertFalse(
            DiagnosticRedactor.redact("Authorization: Bearer top-secret-value")
                .contains("top-secret-value")
        )
    }

    func testSSHReportDoesNotRecordConnectionIdentifiersOrFingerprints() {
        let config = ServerConnectionConfig(
            id: UUID(),
            credentialID: UUID(),
            name: "Sensitive",
            host: "private.example.test",
            port: 2222,
            username: "private-user",
            authentication: .privateKey,
            privateKeyPath: "/private/key/path"
        )
        let report = SSHDiagnostics.report(
            config: config,
            error: ConnectionError.hostKeyChanged(
                oldFingerprint: "SHA256:old-sensitive",
                newFingerprint: "SHA256:new-sensitive"
            )
        )

        for sensitiveValue in [
            config.host,
            config.username,
            config.privateKeyPath,
            "SHA256:old-sensitive",
            "SHA256:new-sensitive"
        ] {
            XCTAssertFalse(report.contains(sensitiveValue))
        }
        XCTAssertTrue(report.contains(ConnectionError.hostKeyChanged(
            oldFingerprint: nil,
            newFingerprint: nil
        ).code))
    }
}

final class TrustedHostStoreTests: XCTestCase {
    private var temporaryURL: URL!
    private var store: TrustedHostFileStore!

    override func setUp() {
        super.setUp()
        temporaryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ServerDash-known-hosts-\(UUID().uuidString)")
        store = TrustedHostFileStore(knownHostsURL: temporaryURL)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: temporaryURL)
        store = nil
        super.tearDown()
    }

    func testTrustReplaceKeepsLatestFingerprint() throws {
        let old = SSHHostKeyProbe(
            host: "vps.example.com",
            port: 22,
            algorithm: "ED25519",
            fingerprint: "SHA256:old",
            keyLine: "vps.example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl old"
        )
        let new = SSHHostKeyProbe(
            host: "vps.example.com",
            port: 22,
            algorithm: "ED25519",
            fingerprint: "SHA256:new",
            keyLine: "vps.example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9NEW1 new"
        )

        try store.trust(old)
        try store.trust(new, replacing: true)
        let contents = try String(contentsOf: temporaryURL, encoding: .utf8)
        XCTAssertFalse(contents.contains("old"))
        XCTAssertTrue(contents.contains("NEW1"))
        XCTAssertNotNil(TrustedHostStore.fingerprint(for: old.keyLine))
        XCTAssertEqual(
            store.existingFingerprint(host: "vps.example.com", port: 22),
            TrustedHostStore.fingerprint(for: new.keyLine)
        )
    }

    func testDamagedKnownHostsCannotBeScannedAsNewOrRewritten() async throws {
        let config = makeConfig(host: "fixture.example.test", port: 22)
        let new = SSHHostKeyProbe(
            host: config.host, port: config.port, algorithm: "ED25519", fingerprint: "unused-by-store",
            keyLine: "\(config.host) ssh-ed25519 bmV3"
        )
        let other = "other.example.test ssh-ed25519 b3RoZXI=\n"
        for bytes in [
            Data((other + "\(config.host) ssh-ed25519 b2xk\n").utf8) + Data([0xff]),
            Data((other + "\(config.host) ssh-ed25519 !broken!\n").utf8)
        ] {
            try bytes.write(to: temporaryURL)
            do {
                _ = try await store.inspect(config, forceScan: false) { _, _, _ in
                    XCTFail("Local trust could not be read")
                    return new
                }
                XCTFail("A damaged trust file cannot establish first use")
            } catch SSHValidationError.hostKeyUnavailable {}
            for replacing in [false, true] {
                try bytes.write(to: temporaryURL)
                XCTAssertThrowsError(try store.trust(new, replacing: replacing))
                XCTAssertEqual(try Data(contentsOf: temporaryURL), bytes)
            }
        }
    }

    func testTrustWriterRechecksRestoredKeyAndAllowsIdenticalAliasRepair() throws {
        let host = "fixture.example.test"
        let initial = Data("[\(host)]:22\tssh-ed25519\tb2xk\n".utf8)
        try initial.write(to: temporaryURL)
        let previous = try XCTUnwrap(store.existingFingerprint(host: host, port: 22))
        let new = SSHHostKeyProbe(
            host: host, port: 22, algorithm: "ED25519", fingerprint: "unused-by-store",
            keyLine: "\(host) ssh-ed25519 bmV3"
        )
        XCTAssertThrowsError(try store.trust(new))
        XCTAssertThrowsError(try store.trust(new, replacing: true, expectedFingerprint: "stale"))
        XCTAssertEqual(try Data(contentsOf: temporaryURL), initial)
        try store.trust(SSHHostKeyProbe(
            host: host, port: 22, algorithm: "ED25519", fingerprint: previous,
            keyLine: "\(host) ssh-ed25519 b2xk"
        ))
        XCTAssertTrue(store.hasUsableHostName(host: host, port: 22))
        try store.trust(new, replacing: true, expectedFingerprint: previous)
        XCTAssertEqual(store.existingFingerprint(host: host, port: 22), TrustedHostStore.fingerprint(for: new.keyLine))
    }

    func testCatalogDeletionKeepsOtherAliasesPortsAlgorithmsAndFingerprints() throws {
        let context = try makeCatalogContext()
        let keyLine = "a ssh-ed25519 bmV3"
        let record = TrustedHostKey(
            host: "a", port: 22, algorithm: "ED25519",
            fingerprint: try XCTUnwrap(TrustedHostStore.fingerprint(for: keyLine)), keyLine: keyLine
        )
        context.insert(record)
        try context.save()
        let prefix = "# header\r\n\r\n[a]:2222\tssh-ed25519\tbmV3\r\n"
        let suffix = "\tssh-ed25519\tbmV3 note\r\na ssh-rsa bmV3\na ssh-ed25519 b2xk\nb ssh-rsa b2xk"
        try Data((prefix + "  alias,A,[a]:22,[a]:2223" + suffix).utf8).write(to: temporaryURL)

        let deletion = try TrustedHostCatalog.Deletion(record, store: store)
        try deletion.confirm(in: context)

        XCTAssertEqual(try Data(contentsOf: temporaryURL), Data((prefix + "  alias,[a]:2223" + suffix).utf8))
        XCTAssertTrue(try context.fetch(FetchDescriptor<TrustedHostKey>()).isEmpty)
    }

    func testCatalogDeletionRejectsUnresolvedAmbiguousOrChangedSelectionWithoutDeletingRecord() throws {
        let context = try makeCatalogContext()
        let keyLine = "[a]:2222\tssh-ed25519\tbmV3"
        let record = TrustedHostKey(
            host: "a", port: 2222, algorithm: "ED25519",
            fingerprint: try XCTUnwrap(TrustedHostStore.fingerprint(for: keyLine)), keyLine: keyLine
        )
        context.insert(record)
        try context.save()
        let other = "a ssh-rsa b2xk\n"
        for candidate in [
            "[a]:bad ssh-ed25519 bmV3", "[b]:2222 ssh-ed25519 bmV3", "[a]:2222 ssh-rsa bmV3",
            "[a]:2222 ssh-ed25519 b2xk", "\(keyLine)\n\(keyLine)"
        ] {
            let bytes = Data((other + candidate).utf8)
            try bytes.write(to: temporaryURL)
            XCTAssertThrowsError(try TrustedHostCatalog.Deletion(record, store: store))
            XCTAssertEqual(try Data(contentsOf: temporaryURL), bytes)
        }
        let original = Data((other + keyLine).utf8)
        try original.write(to: temporaryURL)
        let deletion = try TrustedHostCatalog.Deletion(record, store: store)
        record.port = 22
        XCTAssertThrowsError(try deletion.confirm(in: context))
        XCTAssertEqual(try Data(contentsOf: temporaryURL), original)
        record.port = 2222
        let changed = Data((other + "[a]:2222 ssh-ed25519 b2xk").utf8)
        try changed.write(to: temporaryURL)
        XCTAssertThrowsError(try deletion.confirm(in: context))
        XCTAssertEqual(try Data(contentsOf: temporaryURL), changed)
        XCTAssertEqual(try context.fetch(FetchDescriptor<TrustedHostKey>()).map(\.id), [record.id])

        try original.write(to: temporaryURL)
        try TrustedHostCatalog.Deletion(record, store: store).confirm(in: context)
        XCTAssertEqual(try Data(contentsOf: temporaryURL), Data(other.utf8))
        XCTAssertTrue(try context.fetch(FetchDescriptor<TrustedHostKey>()).isEmpty)
    }

    @MainActor
    func testCatalogListsAndRevokesAdditionalScannedKeysAfterReopening() async throws {
        let context = try makeCatalogContext()
        let probe = try TrustedHostStore.parseScanOutput(
            output: "a ssh-rsa b2xk\na ssh-ed25519 bmV3\n",
            error: "", host: "a", port: 22, preferredAlgorithm: nil
        )
        try store.trust(probe)
        TrustedHostCatalog.upsert(probe: probe, in: context)
        let records = try context.fetch(FetchDescriptor<TrustedHostKey>(sortBy: [SortDescriptor(\.host)]))
        XCTAssertEqual(records.map(\.fingerprint), [probe.fingerprint])
        let initial = try catalogListing(in: context)
        XCTAssertTrue(initial.isComplete)
        XCTAssertEqual(initial.keys.map(\.row.algorithm), ["ED25519", "RSA"])
        XCTAssertEqual(initial.keys.compactMap(\.record), records)
        try TrustedHostCatalog.Deletion(try XCTUnwrap(initial.keys.first), store: store).confirm(in: context)
        XCTAssertTrue(try context.fetch(FetchDescriptor<TrustedHostKey>()).isEmpty)
        XCTAssertEqual(try catalogListing(in: context).keys.map(\.row.algorithm), ["RSA"])
        let decision = try await store.inspect(makeConfig(host: "a", port: 22), forceScan: false) { _, _, _ in
            XCTFail("An additional saved key should still be trusted without scanning")
            return probe
        }
        guard case let .trusted(remaining) = decision else { return XCTFail("Expected the RSA key") }
        XCTAssertEqual(remaining.algorithm, "RSA")
        let reopened = ModelContext(context.container)
        let listed = try catalogListing(in: reopened)
        XCTAssertEqual(listed.keys.map(\.row.fingerprint), [remaining.fingerprint])
        let key = try XCTUnwrap(listed.keys.first)
        XCTAssertNil(key.record)
        try TrustedHostCatalog.Deletion(key, store: store).confirm(in: reopened)
        XCTAssertTrue(try catalogListing(in: ModelContext(context.container)).isEmpty)
        let afterRemoval = try await store.inspect(makeConfig(host: "a", port: 22), forceScan: false) { _, _, _ in
            remaining
        }
        guard case .unknown = afterRemoval else { return XCTFail("No key should still be trusted") }
    }

    func testCatalogFileOnlyRevocationConfirmsOneFingerprintAndPreservesAliasesAndPorts() throws {
        let context = try makeCatalogContext()
        let host = "private.example.test"
        let prefix = "# preserved\r\n[\(host)]:2222\tssh-rsa\tb2xk\r\n"
        let suffix = "\tssh-rsa\tb2xk note\r\n\(host) ssh-ed25519 bmV3\n"
        try Data((prefix + "alias,\(host),[\(host)]:22" + suffix).utf8).write(to: temporaryURL)
        let primary = try TrustedHostStore.parseScanOutput(
            output: "\(host) ssh-ed25519 bmV3", error: "", host: host, port: 22, preferredAlgorithm: nil
        )
        TrustedHostCatalog.upsert(probe: primary, in: context)
        let listing = try catalogListing(in: context)
        let selected = try XCTUnwrap(listing.keys.first { $0.row.lookupHost == host && $0.row.algorithm == "RSA" })
        XCTAssertNil(selected.record)
        let deletion = TrustedHostCatalog.Deletion(selected, store: store)
        let visible = deletion.message(hideIPInformation: false)
        XCTAssertTrue(visible.contains("\(host):22"))
        let masked = deletion.message(hideIPInformation: true)
        XCTAssertFalse(masked.contains(host))
        XCTAssertTrue(masked.contains("[IP]:22"))
        for message in [visible, masked] {
            XCTAssertTrue(message.contains("RSA"))
            XCTAssertTrue(message.contains(selected.row.fingerprint))
            XCTAssertFalse(message.contains("alias"))
        }
        try deletion.confirm(in: context)
        XCTAssertEqual(try Data(contentsOf: temporaryURL), Data((prefix + "alias" + suffix).utf8))
        let reopened = try catalogListing(in: ModelContext(context.container))
        XCTAssertEqual(reopened.keys.compactMap { $0.record?.fingerprint }, [primary.fingerprint])
        XCTAssertEqual(reopened.keys.map(\.row.lookupHost), ["alias", host, "[\(host)]:2222"])
        XCTAssertEqual(reopened.keys.map(\.row.algorithm), ["RSA", "ED25519", "RSA"])
    }

    func testCatalogRejectsStaleSelectionsAndListsOnlyCurrentScannedKeysAfterReplacement() throws {
        let context = try makeCatalogContext()
        let first = try TrustedHostStore.parseScanOutput(
            output: "a ssh-ed25519 bmV3\na ssh-rsa b2xk", error: "", host: "a", port: 22, preferredAlgorithm: nil
        )
        try store.trust(first)
        TrustedHostCatalog.upsert(probe: first, in: context)
        let pending = try catalogListing(in: context).keys.map { TrustedHostCatalog.Deletion($0, store: store) }
        XCTAssertEqual(pending.count, 2)
        let next = try TrustedHostStore.parseScanOutput(
            output: "a ssh-ed25519 YQ==\na ssh-rsa Yg==", error: "", host: "a", port: 22, preferredAlgorithm: nil
        )
        try store.trust(next, replacing: true, expectedFingerprint: first.fingerprint)
        TrustedHostCatalog.upsert(probe: next, in: context)
        let changed = try Data(contentsOf: temporaryURL)
        for deletion in pending {
            XCTAssertThrowsError(try deletion.confirm(in: context))
            XCTAssertEqual(try Data(contentsOf: temporaryURL), changed)
        }
        let current = try catalogListing(in: ModelContext(context.container))
        XCTAssertTrue(current.isComplete)
        XCTAssertEqual(current.keys.map(\.row.fingerprint), [
            next.fingerprint, try XCTUnwrap(TrustedHostStore.fingerprint(for: "a ssh-rsa Yg=="))
        ])
        XCTAssertEqual(current.keys.compactMap { $0.record?.fingerprint }, [next.fingerprint])
    }

    func testCatalogDoesNotReportEmptyForUnreadableMalformedOrUnmatchedKeys() throws {
        let context = try makeCatalogContext()
        XCTAssertTrue(try catalogListing(in: context).isEmpty)
        for bytes in [Data([0xff]), Data("a ssh-rsa !broken!".utf8)] {
            try bytes.write(to: temporaryURL)
            let listing = try catalogListing(in: context)
            XCTAssertFalse(listing.isComplete)
            XCTAssertFalse(listing.isEmpty)
            XCTAssertTrue(listing.keys.isEmpty)
            XCTAssertEqual(try Data(contentsOf: temporaryURL), bytes)
        }
        try Data("# preserved\n \na ssh-rsa !broken!\nb ssh-ed25519 bmV3\n".utf8).write(to: temporaryURL)
        let mixed = try catalogListing(in: context)
        XCTAssertFalse(mixed.isComplete)
        XCTAssertEqual(mixed.keys.map(\.row.host), ["b"])
        try Data("# preserved\n \n".utf8).write(to: temporaryURL)
        XCTAssertTrue(try catalogListing(in: context).isEmpty)
        let probe = try TrustedHostStore.parseScanOutput(
            output: "a ssh-rsa b2xk", error: "", host: "a", port: 22, preferredAlgorithm: nil
        )
        TrustedHostCatalog.upsert(probe: probe, in: context)
        let unmatched = try catalogListing(in: context)
        XCTAssertFalse(unmatched.isEmpty)
        XCTAssertEqual(unmatched.unverified.map(\.fingerprint), [probe.fingerprint])
        XCTAssertTrue(unmatched.keys.isEmpty)
    }

    private func catalogListing(in context: ModelContext) throws -> TrustedHostCatalog.Listing {
        let records = try context.fetch(FetchDescriptor<TrustedHostKey>(sortBy: [SortDescriptor(\.host)]))
        return TrustedHostCatalog.Listing(records: records, snapshot: store.snapshot())
    }

    private func makeCatalogContext() throws -> ModelContext {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return ModelContext(try ModelContainer(for: TrustedHostKey.self, configurations: configuration))
    }

    func testClassifyUsesStoredFingerprintAsOldValue() throws {
        let old = SSHHostKeyProbe(
            host: "changed.example.com",
            port: 22,
            algorithm: "ED25519",
            fingerprint: "SHA256:old",
            keyLine: "changed.example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
        )
        try store.trust(old)
        let stored = store.existingFingerprint(host: "changed.example.com", port: 22)
        XCTAssertEqual(
            ConnectionError.classify(
                """
                WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!
                The fingerprint for the ED25519 key sent by the remote host is
                SHA256:newFingerprintValue
                """,
                host: "changed.example.com",
                port: 22,
                trustedHostStore: store
            ),
            .hostKeyChanged(oldFingerprint: stored, newFingerprint: "SHA256:newFingerprintValue")
        )
        XCTAssertNotNil(stored)
    }

    func testTrustRewritesKeyLineToConnectionHost() throws {
        let probe = SSHHostKeyProbe(
            host: "10.0.0.8",
            port: 22,
            algorithm: "ED25519",
            fingerprint: "SHA256:test",
            keyLine: "other.example ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
        )
        try store.trust(probe)
        XCTAssertNotNil(store.existingFingerprint(host: "10.0.0.8", port: 22))
        let contents = try String(contentsOf: temporaryURL, encoding: .utf8)
        XCTAssertTrue(contents.contains("10.0.0.8"))
    }

    func testTrustIsScopedToPortForSameHost() throws {
        let key = Data("port-scoped-host-key".utf8).base64EncodedString()
        let probe = SSHHostKeyProbe(
            host: "ports.example.test",
            port: 2222,
            algorithm: "ED25519",
            fingerprint: "unused-by-store",
            keyLine: "ports.example.test ssh-ed25519 \(key)"
        )

        try store.trust(probe)

        XCTAssertTrue(store.hasUsableHostName(host: probe.host, port: 2222))
        XCTAssertFalse(store.hasUsableHostName(host: probe.host, port: 22))
        let contents = try String(contentsOf: temporaryURL, encoding: .utf8)
        XCTAssertTrue(contents.contains("[ports.example.test]:2222"))
        XCTAssertFalse(contents.contains("[ports.example.test]:22,"))
    }

    func testTrustedInspectOneHundredTimesNeverInvokesKeyscanProvider() async throws {
        let key = Data("steady-state-host-key".utf8).base64EncodedString()
        let probe = SSHHostKeyProbe(
            host: "trusted.example.test",
            port: 22,
            algorithm: "ED25519",
            fingerprint: "unused-by-store",
            keyLine: "trusted.example.test ssh-ed25519 \(key)"
        )
        try store.trust(probe)
        let config = makeConfig(host: probe.host, port: probe.port)

        for _ in 0..<100 {
            let decision = try await store.inspect(
                config,
                forceScan: false
            ) { _, _, _ in
                throw UnexpectedScan.invoked
            }
            guard case .trusted(let storedProbe) = decision else {
                return XCTFail("Stored host must take the trusted fast path")
            }
            XCTAssertEqual(storedProbe.host, probe.host)
        }
    }

    func testForcedInspectScansAndBlocksChangedKey() async throws {
        let oldKey = Data("old-host-key".utf8).base64EncodedString()
        let newKey = Data("new-host-key".utf8).base64EncodedString()
        let oldProbe = SSHHostKeyProbe(
            host: "changed.example.test",
            port: 2222,
            algorithm: "ED25519",
            fingerprint: "unused-by-store",
            keyLine: "[changed.example.test]:2222 ssh-ed25519 \(oldKey)"
        )
        let newLine = "[changed.example.test]:2222 ssh-ed25519 \(newKey)"
        let newFingerprint = try XCTUnwrap(TrustedHostStore.fingerprint(for: newLine))
        try store.trust(oldProbe)
        let config = makeConfig(host: oldProbe.host, port: oldProbe.port)

        let decision = try await store.inspect(
            config,
            forceScan: true
        ) { host, port, _ in
            SSHHostKeyProbe(
                host: host,
                port: port,
                algorithm: "ED25519",
                fingerprint: newFingerprint,
                keyLine: newLine
            )
        }

        guard case .changed(let oldFingerprint, let scannedProbe) = decision else {
            return XCTFail("A forced scan must block a changed key")
        }
        XCTAssertNotEqual(oldFingerprint, scannedProbe.fingerprint)
        XCTAssertEqual(scannedProbe.fingerprint, newFingerprint)
    }

    func testSameFingerprintOnDifferentHostStillRequiresExplicitTrust() async throws {
        let key = Data("shared-host-key".utf8).base64EncodedString()
        try store.trust(
            SSHHostKeyProbe(
                host: "first.example.test",
                port: 22,
                algorithm: "ED25519",
                fingerprint: "unused-by-store",
                keyLine: "first.example.test ssh-ed25519 \(key)"
            )
        )
        let second = makeConfig(host: "second.example.test", port: 22)
        let decision = try await store.inspect(
            second,
            forceScan: true
        ) { host, port, _ in
            SSHHostKeyProbe(
                host: host,
                port: port,
                algorithm: "ED25519",
                fingerprint: TrustedHostStore.fingerprint(
                    for: "\(host) ssh-ed25519 \(key)"
                ) ?? "",
                keyLine: "\(host) ssh-ed25519 \(key)"
            )
        }

        guard case .unknown(let probe) = decision else {
            return XCTFail("Trust must remain scoped to host and port")
        }
        XCTAssertEqual(probe.host, "second.example.test")
        XCTAssertFalse(store.hasUsableHostName(host: probe.host, port: probe.port))
    }

    func testInjectedStoresDoNotShareKnownHostFiles() throws {
        let secondURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ServerDash-known-hosts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: secondURL) }
        let secondStore = TrustedHostFileStore(knownHostsURL: secondURL)
        let host = "isolated.example.test"
        let firstKey = Data("first-key".utf8).base64EncodedString()
        let secondKey = Data("second-key".utf8).base64EncodedString()

        try store.trust(
            SSHHostKeyProbe(
                host: host,
                port: 22,
                algorithm: "ED25519",
                fingerprint: "unused-by-store",
                keyLine: "\(host) ssh-ed25519 \(firstKey)"
            )
        )
        try secondStore.trust(
            SSHHostKeyProbe(
                host: host,
                port: 22,
                algorithm: "ED25519",
                fingerprint: "unused-by-store",
                keyLine: "\(host) ssh-ed25519 \(secondKey)"
            )
        )

        XCTAssertNotEqual(
            store.existingFingerprint(host: host, port: 22),
            secondStore.existingFingerprint(host: host, port: 22)
        )
    }

    func testConcurrentTrustUpdatesPreserveEveryHost() async throws {
        let isolatedStore = try XCTUnwrap(store)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<24 {
                group.addTask {
                    let host = "host-\(index).example.test"
                    let key = Data("host-key-\(index)".utf8).base64EncodedString()
                    try isolatedStore.trust(
                        SSHHostKeyProbe(
                            host: host,
                            port: 22,
                            algorithm: "ED25519",
                            fingerprint: "unused-by-store",
                            keyLine: "\(host) ssh-ed25519 \(key)"
                        )
                    )
                }
            }
            try await group.waitForAll()
        }

        XCTAssertEqual(store.allKeys().count, 24)
    }

    func testHopScanProviderIsUsedForUnknownHostAndMatchesHostKeyAlias() async throws {
        let config = makeConfig(host: "10.0.0.5", port: 2222)
        let key = Data("hop-key".utf8).base64EncodedString()
        let scanned = LockedHostPortRecorder()
        let decision = try await store.inspect(config, forceScan: false) { host, port, _ in
            scanned.record(host: host, port: port)
            let alias = OpenSSHHostKeyNaming.alias(host: host, port: port)
            let line = "\(alias) ssh-ed25519 \(key)"
            return SSHHostKeyProbe(
                host: host,
                port: port,
                algorithm: "ED25519",
                fingerprint: TrustedHostStore.fingerprint(for: line) ?? "",
                keyLine: line
            )
        }

        guard case .unknown(let probe) = decision else {
            return XCTFail("Unknown hop must use the injected scan provider")
        }
        XCTAssertEqual(scanned.value?.0, "10.0.0.5")
        XCTAssertEqual(scanned.value?.1, 2222)
        XCTAssertEqual(probe.host, "10.0.0.5")
        XCTAssertEqual(probe.port, 2222)
        XCTAssertEqual(OpenSSHHostKeyNaming.alias(host: probe.host, port: probe.port), "[10.0.0.5]:2222")
    }

    func testHopScanProviderFailureDoesNotSkipVerification() async throws {
        let config = makeConfig(host: "missing-keyscan.internal", port: 22)
        do {
            _ = try await store.inspect(config, forceScan: false) { _, _, _ in
                throw SSHValidationError.hostKeyUnavailable(
                    HopHostKeyScanner.missingKeyscanMessage
                )
            }
            XCTFail("Missing ssh-keyscan must fail closed")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("ssh-keyscan"))
        }
    }

    private func makeConfig(host: String, port: Int) -> ServerConnectionConfig {
        ServerConnectionConfig(
            id: UUID(),
            credentialID: UUID(),
            name: "Test",
            host: host,
            port: port,
            username: "tester",
            authentication: .privateKey,
            privateKeyPath: ""
        )
    }

    private enum UnexpectedScan: Error {
        case invoked
    }
}

@MainActor
final class HostTrustCoordinatorTests: XCTestCase {
    func testInteractiveAliasRepairPreservesOtherHostKeyAndCommentAndRefusesUnsafeSplits() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = TrustedHostFileStore(knownHostsURL: url)
        let config = makeConfig("a.example")
        let coordinator = HostTrustCoordinator(
            hasUsableHostName: { store.hasUsableHostName(host: $0, port: $1) },
            inspector: { config, forceScan in
                try await store.inspect(config, forceScan: forceScan) { _, _, _ in
                    XCTFail("The existing key should be used without scanning")
                    throw SSHValidationError.invalidHostKey
                }
            },
            truster: { probe, replacing in
                XCTAssertFalse(replacing)
                try store.trust(probe, replacing: replacing)
            }
        )
        for separator in [" ", "\t"] {
            let fields = "\(separator)ssh-ed25519\(separator)b2xk note for B\r\n"
            let initial = Data(("b.example,[a.example]:22" + fields).utf8)
            try initial.write(to: url)
            let old = try XCTUnwrap(store.existingFingerprint(host: "b.example", port: 22))
            try await coordinator.authorize(config, source: .monitoring, interactive: false)
            XCTAssertEqual(try Data(contentsOf: url), initial)
            try await coordinator.authorize(config, source: .terminal)
            XCTAssertNil(coordinator.current)
            XCTAssertTrue(store.hasUsableHostName(host: config.host, port: config.port))
            XCTAssertEqual(store.existingFingerprint(host: config.host, port: config.port), old)
            XCTAssertEqual(store.existingKeys(host: "b.example", port: 22).map(\.fingerprint), [old])
            XCTAssertTrue(try Data(contentsOf: url).starts(with: ("b.example" + fields).utf8))

            let unsafe = Data(("b.example,[bad]:oops,[a.example]:22" + fields).utf8)
            try unsafe.write(to: url)
            do {
                try await coordinator.authorize(config, source: .terminal)
                XCTFail("An unresolved alias cannot be rewritten")
            } catch SSHValidationError.hostKeyUnavailable {}
            XCTAssertEqual(try Data(contentsOf: url), unsafe)
        }
    }

    func testConcurrentRequestsStayFIFOAndResumeTheirOwnOperations() async throws {
        let configs = ["first.test", "second.test", "third.test"].map(makeConfig)
        let coordinator = HostTrustCoordinator(
            inspector: { config, _ in
                .unknown(Self.probe(for: config))
            },
            truster: { _, _ in }
        )

        let first = Task { @MainActor in
            try await coordinator.authorize(configs[0], source: .monitoring)
            return configs[0].id
        }
        await waitForCurrent(configs[0].id, in: coordinator)
        let second = Task { @MainActor in
            try await coordinator.authorize(configs[1], source: .sftp)
            return configs[1].id
        }
        await waitForQueueCount(2, in: coordinator)
        let third = Task { @MainActor in
            try await coordinator.authorize(configs[2], source: .terminal)
            return configs[2].id
        }
        await waitForQueueCount(3, in: coordinator)

        XCTAssertEqual(coordinator.current?.serverID, configs[0].id)
        XCTAssertEqual(coordinator.current?.source, .monitoring)
        let firstRequestID = try XCTUnwrap(coordinator.current?.id)
        _ = try await coordinator.accept(firstRequestID)
        let firstServerID = try await first.value
        XCTAssertEqual(firstServerID, configs[0].id)

        XCTAssertEqual(coordinator.current?.serverID, configs[1].id)
        XCTAssertEqual(coordinator.current?.source, .sftp)
        let secondRequestID = try XCTUnwrap(coordinator.current?.id)
        coordinator.reject(secondRequestID)
        do {
            _ = try await second.value
            XCTFail("Rejected operation must not resume as successful")
        } catch {
            XCTAssertEqual(error as? ConnectionError, .cancelled)
        }

        XCTAssertEqual(coordinator.current?.serverID, configs[2].id)
        XCTAssertEqual(coordinator.current?.source, .terminal)
        let thirdRequestID = try XCTUnwrap(coordinator.current?.id)
        _ = try await coordinator.accept(thirdRequestID)
        let thirdServerID = try await third.value
        XCTAssertEqual(thirdServerID, configs[2].id)
        XCTAssertNil(coordinator.current)
        XCTAssertEqual(coordinator.queuedCount, 0)
    }

    func testChangedRequestKeepsOldAndNewFingerprintBoundToSource() async throws {
        let config = makeConfig("changed.test")
        let probe = Self.probe(for: config)
        let coordinator = HostTrustCoordinator(
            inspector: { _, _ in
                .changed(oldFingerprint: "SHA256:old", probe: probe)
            },
            truster: { _, _ in }
        )
        let operation = Task { @MainActor in
            try await coordinator.authorize(config, source: .sshTest)
        }
        await waitForCurrent(config.id, in: coordinator)

        XCTAssertTrue(coordinator.current?.replacing == true)
        XCTAssertEqual(coordinator.current?.oldFingerprint, "SHA256:old")
        XCTAssertEqual(coordinator.current?.probe.fingerprint, probe.fingerprint)
        XCTAssertEqual(coordinator.current?.source, .sshTest)

        let requestID = try XCTUnwrap(coordinator.current?.id)
        _ = try await coordinator.accept(requestID)
        try await operation.value
    }

    private func waitForCurrent(
        _ serverID: UUID,
        in coordinator: HostTrustCoordinator
    ) async {
        for _ in 0..<100 {
            if coordinator.current?.serverID == serverID { return }
            await Task.yield()
        }
        XCTFail("Trust request did not become current")
    }

    private func waitForQueueCount(
        _ count: Int,
        in coordinator: HostTrustCoordinator
    ) async {
        for _ in 0..<100 {
            if coordinator.queuedCount == count { return }
            await Task.yield()
        }
        XCTFail("Trust queue did not reach expected count")
    }

    private func makeConfig(_ host: String) -> ServerConnectionConfig {
        ServerConnectionConfig(
            id: UUID(),
            credentialID: UUID(),
            name: "Test",
            host: host,
            port: 22,
            username: "tester",
            authentication: .privateKey,
            privateKeyPath: ""
        )
    }

    nonisolated private static func probe(for config: ServerConnectionConfig) -> SSHHostKeyProbe {
        SSHHostKeyProbe(
            host: config.host,
            port: config.port,
            algorithm: "ED25519",
            fingerprint: "SHA256:\(config.id.uuidString)",
            keyLine: "\(config.host) ssh-ed25519 AAAA"
        )
    }
}

final class TerminalHostKeyFailureDetectorTests: XCTestCase {
    private let warnings = [
        "REMOTE HOST IDENTIFICATION HAS CHANGED",
        "Offending ED25519 key",
        "Offending ECDSA key",
        "Offending RSA key"
    ]

    func testDetectsWarningsAtBeginningMiddleAndEndOfLargeOutputChunks() {
        let padding = Array(repeating: UInt8(ascii: "x"), count: 65_536)
        for warning in warnings {
            let bytes = Array(warning.utf8)
            for output in [bytes + padding, padding + bytes + padding, padding + bytes] {
                var detector = TerminalHostKeyFailureDetector()
                XCTAssertTrue(detector.ingest(output[...]), warning)
                XCTAssertFalse(detector.ingest(bytes[...]), "Report only once per connection")
            }
        }
    }

    func testDetectsEveryWarningAcrossEveryChunkBoundaryAndByteByByte() {
        for warning in warnings {
            let bytes = Array(warning.utf8)
            for boundary in 1..<bytes.count {
                var detector = TerminalHostKeyFailureDetector()
                XCTAssertFalse(detector.ingest(bytes[..<boundary]), warning)
                XCTAssertTrue(detector.ingest(bytes[boundary...]), warning)
            }

            var detector = TerminalHostKeyFailureDetector()
            for index in bytes.indices {
                XCTAssertEqual(detector.ingest(bytes[index...index]), index == bytes.count - 1, warning)
            }
        }
    }

    func testMatchesMixedCaseAndRecoversFromOverlappingPrefixes() {
        for warning in warnings {
            let mixedCase = warning.enumerated().map { index, character in
                index.isMultiple(of: 2) ? character.uppercased() : character.lowercased()
            }.joined()
            var detector = TerminalHostKeyFailureDetector()
            let output = Array(("remote host identificatiremote offending offend" + mixedCase).utf8)
            XCTAssertTrue(detector.ingest(output[...]), mixedCase)
        }
    }

    func testUnrelatedOutputAndInterruptedWarningsDoNotMatch() {
        var detector = TerminalHostKeyFailureDetector()
        let output = Array((
            "服务器日志 🖥️\n" +
            "remote host identification has not changed\n" +
            "offending rsa public keys are not present\n" +
            "offending ed25519\u{0} key\n" +
            "offending ecdsa 🔑key\n"
        ).utf8)
        XCTAssertFalse(detector.ingest(output[...]))
        XCTAssertFalse(detector.ingest([]))
        XCTAssertTrue(detector.ingest(Array("Offending RSA key".utf8)[...]))
    }

    func testResetDiscardsPartialMatchAndAllowsNewConnectionWarning() {
        var detector = TerminalHostKeyFailureDetector()
        XCTAssertFalse(detector.ingest(Array("remote host identification has ".utf8)[...]))
        detector.reset()
        XCTAssertFalse(detector.ingest(Array("changed".utf8)[...]))
        XCTAssertTrue(detector.ingest(Array("offending ecdsa key".utf8)[...]))
        detector.reset()
        XCTAssertTrue(detector.ingest(Array("offending rsa key".utf8)[...]))
    }

    func testDetectsFragmentedChangedKeyWarningOncePerConnection() {
        var detector = TerminalHostKeyFailureDetector()
        let first = Array("WARNING: REMOTE HOST IDENTIFI".utf8)
        let second = Array("CATION HAS CHANGED!".utf8)

        XCTAssertFalse(detector.ingest(first[...]))
        XCTAssertTrue(detector.ingest(second[...]))
        XCTAssertFalse(detector.ingest(second[...]))

        detector.reset()
        XCTAssertTrue(detector.ingest(Array("Offending ED25519 key".utf8)[...]))
    }
}

final class MonitoringCoordinatorTests: XCTestCase {
    func testEqualPriorityAndReadyTimeDispatchInEnqueueSequence() async {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 0))
        let probe = MonitoringOperationProbe()
        let coordinator = MonitoringCoordinator(
            maximumConcurrency: 1,
            clock: clock,
            jitter: { _ in 0 },
            operation: { serverID, _ in await probe.run(serverID) }
        )
        let serverIDs = (0..<4).map { _ in UUID() }
        await coordinator.configure(
            targets: serverIDs.map { MonitoringScheduleTarget(serverID: $0, enabled: true) },
            interval: 1_000
        )

        for (index, serverID) in serverIDs.enumerated() {
            await waitUntil { await probe.startedCount() == index + 1 }
            let starts = await probe.startedIDs()
            XCTAssertEqual(starts, Array(serverIDs.prefix(index + 1)))
            clock.advance(by: 1)
            await probe.complete(serverID, succeeded: true)
        }
        await waitUntil { await coordinator.activeCount == 0 }
        await coordinator.stop()
    }

    func testEqualPriorityPrefersEarlierReadyTimeOverEnqueueSequence() async {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 0))
        let probe = MonitoringOperationProbe()
        let coordinator = MonitoringCoordinator(
            maximumConcurrency: 1,
            clock: clock,
            jitter: { _ in 5 },
            operation: { serverID, _ in await probe.run(serverID) }
        )
        let blocker = UUID()
        let earlierSequence = UUID()
        let earlierReadyTime = UUID()
        await coordinator.configure(
            targets: [blocker, earlierSequence, earlierReadyTime].map {
                MonitoringScheduleTarget(serverID: $0, enabled: true)
            },
            interval: 1_000
        )
        let blockerRequest = Task { await coordinator.refresh(serverIDs: [blocker]) }
        await waitUntil { await probe.startedIDs() == [blocker] }
        clock.advance(by: 1)
        // Preserve background priority and sequence, but bring notBefore from
        // t=5 to t=1. Both candidates will be ready when the slot opens at t=6.
        let earlierRequest = Task {
            await coordinator.refresh(serverIDs: [earlierReadyTime], priority: .background)
        }
        await waitUntil { await coordinator.waiterCount(for: earlierReadyTime) == 1 }
        clock.advance(by: 5)
        await probe.complete(blocker, succeeded: true)
        _ = await blockerRequest.value
        await waitUntil { await probe.startedCount() == 2 }
        let starts = await probe.startedIDs()
        XCTAssertEqual(starts, [blocker, earlierReadyTime])

        clock.advance(by: 1)
        await probe.complete(earlierReadyTime, succeeded: true)
        _ = await earlierRequest.value
        await waitUntil { await probe.startedCount() == 3 }
        let finalStarts = await probe.startedIDs()
        XCTAssertEqual(finalStarts, [blocker, earlierReadyTime, earlierSequence])
        await probe.complete(earlierSequence, succeeded: true)
        await waitUntil { await coordinator.activeCount == 0 }
        await coordinator.stop()
    }

    func testFutureSelectedEntryWaitsWhileReadyBackgroundEntryDispatches() async {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 0))
        let probe = MonitoringOperationProbe()
        let coordinator = MonitoringCoordinator(
            maximumConcurrency: 2,
            clock: clock,
            jitter: { _ in 5 },
            operation: { serverID, _ in await probe.run(serverID) }
        )
        let future = UUID()
        let ready = UUID()
        await coordinator.configure(
            targets: [future, ready].map { MonitoringScheduleTarget(serverID: $0, enabled: true) },
            interval: 1_000
        )
        await coordinator.setSelectedServerID(future)
        let readyRequest = Task {
            await coordinator.refresh(serverIDs: [ready], priority: .background)
        }
        await waitUntil { await probe.startedCount() == 1 }
        let starts = await probe.startedIDs()
        XCTAssertEqual(starts, [ready])
        clock.advance(by: 4)
        // Explicitly pump at t=4, without relying on wall-clock sleeps.
        await coordinator.setLowPowerMode(false)
        let activeBeforeDeadline = await coordinator.activeCount
        let queuedBeforeDeadline = await coordinator.queuedPriority(for: future)
        XCTAssertEqual(activeBeforeDeadline, 1)
        XCTAssertEqual(queuedBeforeDeadline, .selected)
        clock.advance(by: 1)
        await coordinator.setLowPowerMode(false)
        await waitUntil { await probe.startedCount() == 2 }
        let finalStarts = await probe.startedIDs()
        XCTAssertEqual(finalStarts, [ready, future])
        await coordinator.stop()
        await probe.complete(ready, succeeded: true)
        await probe.complete(future, succeeded: true)
        _ = await readyRequest.value
        await coordinator.stopAndDrain()
    }

    func testRunningServerRefreshDoesNotBlockAnotherReadyServer() async {
        let clock = ManualMonitoringClock(now: Date(timeIntervalSince1970: 0))
        let probe = MonitoringOperationProbe()
        let coordinator = MonitoringCoordinator(
            maximumConcurrency: 2,
            clock: clock,
            jitter: { _ in 0 },
            operation: { serverID, _ in await probe.run(serverID) }
        )
        let running = UUID()
        let ready = UUID()
        await coordinator.configure(
            targets: [running, ready].map { MonitoringScheduleTarget(serverID: $0, enabled: true) },
            interval: 1_000
        )
        await waitUntil { await probe.startedIDs() == [running] }
        let duplicate = Task { await coordinator.refresh(serverIDs: [running]) }
        await waitUntil { await coordinator.waiterCount(for: running) == 1 }
        clock.advance(by: 1)
        await coordinator.setLowPowerMode(false)
        await waitUntil { await probe.startedCount() == 2 }
        let starts = await probe.startedIDs()
        let maximumActive = await probe.maximumActiveCount()
        XCTAssertEqual(starts, [running, ready])
        XCTAssertEqual(maximumActive, 2)
        let queuedRunningPriority = await coordinator.queuedPriority(for: running)
        XCTAssertNil(queuedRunningPriority)
        await probe.complete(running, succeeded: true)
        let duplicateResult = await duplicate.value
        XCTAssertEqual(duplicateResult[running], true)
        await probe.complete(ready, succeeded: true)
        await waitUntil { await coordinator.activeCount == 0 }
        await coordinator.stop()
    }

    func testCompletingOneOperationImmediatelyRefillsBoundedQueue() async {
        let probe = MonitoringOperationProbe()
        let coordinator = MonitoringCoordinator(
            maximumConcurrency: 2,
            jitter: { _ in 0 },
            operation: { serverID, _ in await probe.run(serverID) }
        )
        let serverIDs = (0..<4).map { _ in UUID() }
        await coordinator.configure(
            targets: serverIDs.map { MonitoringScheduleTarget(serverID: $0, enabled: true) },
            interval: 1_000
        )
        await waitUntil { await probe.startedCount() == 2 }
        let initiallyActive = await probe.pendingIDs()
        XCTAssertEqual(initiallyActive.count, 2)

        await probe.complete(initiallyActive[0], succeeded: true)
        await waitUntil { await probe.startedCount() == 3 }
        let afterRefill = await probe.pendingIDs()
        XCTAssertEqual(afterRefill.count, 2)
        XCTAssertTrue(afterRefill.contains(initiallyActive[1]))
        let maximumActiveAfterRefill = await probe.maximumActiveCount()
        XCTAssertEqual(maximumActiveAfterRefill, 2)

        await drain(serverIDs: serverIDs, coordinator: coordinator, probe: probe)
        await coordinator.stop()
    }

    func testManualRequestPromotesQueuedServerAndRunningServerIsDeduplicated() async throws {
        let probe = MonitoringOperationProbe()
        let coordinator = MonitoringCoordinator(
            maximumConcurrency: 1,
            jitter: { _ in 0 },
            operation: { serverID, _ in await probe.run(serverID) }
        )
        let first = UUID()
        let background = UUID()
        let promoted = UUID()
        await coordinator.configure(
            targets: [first, background, promoted].map {
                MonitoringScheduleTarget(serverID: $0, enabled: true)
            },
            interval: 1_000
        )
        await waitUntil { await probe.startedIDs() == [first] }

        let promotedRequest = Task {
            await coordinator.refresh(serverIDs: [promoted], priority: .manual)
        }
        await waitUntil {
            await coordinator.queuedPriority(for: promoted) == .manual
        }
        let duplicateRequest = Task {
            await coordinator.refresh(serverIDs: [first], priority: .manual)
        }
        await waitUntil { await coordinator.waiterCount(for: first) == 1 }

        await probe.complete(first, succeeded: true)
        let duplicateResult = await duplicateRequest.value
        XCTAssertEqual(duplicateResult[first], true)
        await waitUntil { await probe.startedCount() == 2 }
        let startsAfterPromotion = await probe.startedIDs()
        let firstStartCount = await probe.startCount(for: first)
        XCTAssertEqual(startsAfterPromotion[1], promoted)
        XCTAssertEqual(firstStartCount, 1)

        await probe.complete(promoted, succeeded: true)
        let promotedResult = await promotedRequest.value
        XCTAssertEqual(promotedResult[promoted], true)
        await waitUntil { await probe.startedCount() == 3 }
        let finalStarts = await probe.startedIDs()
        XCTAssertEqual(finalStarts[2], background)
        await probe.complete(background, succeeded: true)
        await waitUntil { await coordinator.activeCount == 0 }
        await coordinator.stop()
    }

    func testManualRefreshRunsDisabledConfiguredTargetOnceWithoutSchedulingAutomaticRefresh() async {
        let probe = MonitoringOperationProbe()
        let coordinator = MonitoringCoordinator(
            maximumConcurrency: 1,
            jitter: { _ in 0 },
            operation: { serverID, _ in await probe.run(serverID) }
        )
        let serverID = UUID()
        await coordinator.configure(
            targets: [MonitoringScheduleTarget(serverID: serverID, enabled: false)],
            interval: 5
        )

        let refresh = Task {
            await coordinator.refresh(serverIDs: [serverID], priority: .manual)
        }
        await waitUntil { await probe.startedCount() == 1 }
        await probe.complete(serverID, succeeded: true)

        let result = await refresh.value
        XCTAssertEqual(result[serverID], true)
        await waitUntil { await coordinator.activeCount == 0 }
        let startCount = await probe.startCount(for: serverID)
        let queuedCount = await coordinator.queuedCount
        XCTAssertEqual(startCount, 1)
        XCTAssertEqual(queuedCount, 0)
        await coordinator.stop()
    }

    func testLowPowerModeReducesNewMonitoringConcurrency() async {
        let probe = MonitoringOperationProbe()
        let coordinator = MonitoringCoordinator(
            maximumConcurrency: 5,
            jitter: { _ in 0 },
            operation: { serverID, _ in await probe.run(serverID) }
        )
        await coordinator.setLowPowerMode(true)
        let serverIDs = (0..<5).map { _ in UUID() }
        await coordinator.configure(
            targets: serverIDs.map { MonitoringScheduleTarget(serverID: $0, enabled: true) },
            interval: 1_000
        )
        await waitUntil { await probe.startedCount() == 2 }
        let lowPowerActiveCount = await coordinator.activeCount
        XCTAssertEqual(lowPowerActiveCount, 2)

        await drain(serverIDs: serverIDs, coordinator: coordinator, probe: probe)
        let lowPowerMaximumActive = await probe.maximumActiveCount()
        XCTAssertEqual(lowPowerMaximumActive, 2)
        await coordinator.stop()
    }

    func testSleepCancelsMonitoringAndWakeRestartsIt() async {
        let probe = CancellableMonitoringProbe()
        let serverID = UUID()
        let coordinator = MonitoringCoordinator(
            maximumConcurrency: 1,
            jitter: { _ in 0 },
            operation: { id, _ in await probe.run(id) }
        )
        await coordinator.configure(
            targets: [MonitoringScheduleTarget(serverID: serverID, enabled: true)],
            interval: 1_000
        )
        await waitUntil { await probe.startedCount() == 1 }

        await coordinator.setSleeping(true)
        await waitUntil { await probe.cancelledCount() == 1 }
        let sleepingQueueCount = await coordinator.queuedCount
        XCTAssertEqual(sleepingQueueCount, 0)

        await coordinator.setSleeping(false)
        await waitUntil { await probe.startedCount() == 2 }
        await coordinator.stop()
        await waitUntil { await probe.cancelledCount() == 2 }
    }

    func testNetworkAndSleepSuspensionsResumeOnlyAfterBothClear() async {
        let probe = CancellableMonitoringProbe()
        let serverID = UUID()
        let coordinator = MonitoringCoordinator(
            maximumConcurrency: 1,
            jitter: { _ in 0 },
            operation: { id, _ in await probe.run(id) }
        )
        await coordinator.configure(
            targets: [MonitoringScheduleTarget(serverID: serverID, enabled: true)],
            interval: 1_000
        )
        await waitUntil { await probe.startedCount() == 1 }

        await coordinator.setNetworkAvailable(false)
        await waitUntil { await probe.cancelledCount() == 1 }
        await coordinator.setSleeping(true)
        await coordinator.setNetworkAvailable(true)
        try? await Task.sleep(for: .milliseconds(100))
        let startsWhileSleeping = await probe.startedCount()
        XCTAssertEqual(startsWhileSleeping, 1)

        await coordinator.setSleeping(false)
        await waitUntil { await probe.startedCount() == 2 }
        await coordinator.stop()
        await waitUntil { await probe.cancelledCount() == 2 }
    }

    func testFailureBackoffSequenceAndCap() {
        XCTAssertEqual(
            (1...7).map { MonitoringBackoff.delay(after: $0) },
            [5, 15, 30, 60, 300, 300, 300]
        )
        XCTAssertLessThanOrEqual(MonitoringCoordinator.maximumDispatchesPerSecond, 25)
    }

    private func drain(
        serverIDs: [UUID],
        coordinator: MonitoringCoordinator,
        probe: MonitoringOperationProbe
    ) async {
        let initialPending = Set(await probe.pendingIDs())
        var completed = Set(
            (await probe.startedIDs()).filter { !initialPending.contains($0) }
        )
        while completed.count < serverIDs.count {
            await waitUntil {
                !(await probe.pendingIDs()).filter { !completed.contains($0) }.isEmpty
            }
            guard let next = (await probe.pendingIDs()).first(where: { !completed.contains($0) }) else {
                return
            }
            completed.insert(next)
            await probe.complete(next, succeeded: true)
        }
        await waitUntil { await coordinator.activeCount == 0 }
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        condition: @escaping () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Condition was not met before timeout")
    }
}

private actor MonitoringOperationProbe {
    private var starts: [UUID] = []
    private var active = 0
    private var maximumActive = 0
    private var pending: [UUID: CheckedContinuation<Bool, Never>] = [:]

    func run(_ serverID: UUID) async -> Bool {
        starts.append(serverID)
        active += 1
        maximumActive = max(maximumActive, active)
        let succeeded = await withCheckedContinuation { continuation in
            pending[serverID] = continuation
        }
        active -= 1
        return succeeded
    }

    func complete(_ serverID: UUID, succeeded: Bool) {
        pending.removeValue(forKey: serverID)?.resume(returning: succeeded)
    }

    func startedIDs() -> [UUID] { starts }
    func startedCount() -> Int { starts.count }
    func pendingIDs() -> [UUID] { starts.filter { pending[$0] != nil } }
    func maximumActiveCount() -> Int { maximumActive }
    func startCount(for serverID: UUID) -> Int { starts.filter { $0 == serverID }.count }
}

private actor CancellableMonitoringProbe {
    private var started = 0
    private var cancelled = 0

    func run(_ serverID: UUID) async -> Bool {
        _ = serverID
        started += 1
        do {
            try await Task.sleep(for: .seconds(60))
            return true
        } catch {
            cancelled += 1
            return false
        }
    }

    func startedCount() -> Int { started }
    func cancelledCount() -> Int { cancelled }
}

final class SFTPPathTests: XCTestCase {
    func testQuotesSpecialCharactersAndNavigatesUnicodePaths() {
        XCTAssertEqual(
            SFTPService.quote(#"/var/www/发布 包/notes".txt"#),
            #""/var/www/发布 包/notes\".txt""#
        )
        XCTAssertEqual(
            RemotePath.child("日志 1.log", of: "/var/www"),
            "/var/www/日志 1.log"
        )
        XCTAssertEqual(
            RemotePath.uniquedName("index.html", existing: ["index.html", "index 2.html"]),
            "index 3.html"
        )
    }
}

final class MonitoringPrivacyTests: XCTestCase {
    func testParserOmitsGeoWhenPayloadMissing() throws {
        let output = """
        cpu=10
        cores=2
        load1=0.1
        load5=0.2
        load15=0.3
        mem_total_kb=1024
        mem_available_kb=512
        swap_total_kb=0
        swap_free_kb=0
        disk_used=1
        disk_total=2
        net_rx=0
        net_tx=0
        uptime=1 min
        distro=Debian
        kernel=Linux
        users=1
        processes=10
        """
        let snapshot = try MonitoringResponseParser.parse(output)
        XCTAssertNil(snapshot.geoLocation)
    }

    func testRemoteCommandHonorsDisableGeo() {
        XCTAssertTrue(SSHMonitoringService.remoteCommand.contains("SERVERDASH_DISABLE_GEO"))
        XCTAssertTrue(SSHMonitoringService.remoteCommand.contains("rm -f \"$geo_cache\""))
    }
}

final class PersistenceSchemaTests: XCTestCase {
    func testVersionedSchemaCreatesNewEntities() throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        context.insert(
            TrustedHostKey(
                host: "a.example",
                port: 22,
                algorithm: "ED25519",
                fingerprint: "SHA256:test",
                keyLine: "a.example ssh-ed25519 AAAA"
            )
        )
        context.insert(
            TerminalSessionHistory(
                serverID: UUID(),
                serverName: "a.example",
                result: "closed"
            )
        )
        try context.save()

        XCTAssertEqual(try context.fetch(FetchDescriptor<TrustedHostKey>()).count, 1)
        XCTAssertEqual(try context.fetch(FetchDescriptor<TerminalSessionHistory>()).count, 1)
        XCTAssertEqual(PersistenceController.currentSchemaVersion, 5)
    }
}

@MainActor
final class TerminalRegistryLifecycleTests: XCTestCase {
    func testClosingSelectedTabSelectsAdjacentSessionAndItsServer() {
        let appState = AppState()
        let controllers = (1...3).map { index in
            let server = ServerRecord(name: "Server \(index)", host: "192.0.2.\(index)", username: "root")
            let controller = TerminalSessionController(server: server, attachProcess: false)
            controller.status = .connected
            appState.terminalRegistry.registerForTesting(controller)
            return controller
        }
        appState.route = .section(.terminal)
        appState.selectTerminal(controllers[0].session)

        appState.closeTerminal(controllers[0].session)

        XCTAssertEqual(appState.selectedTerminalID, controllers[1].id)
        XCTAssertNil(appState.selectedServerID)
        XCTAssertEqual(appState.detailMode, .monitor)
        XCTAssertTrue(appState.terminalRegistry.controller(for: controllers[1].id) === controllers[1])
        XCTAssertEqual(controllers[1].status, .connected)
        XCTAssertEqual(controllers[2].status, .connected)

        appState.closeTerminal(controllers[1].session)
        appState.closeTerminal(controllers[2].session)
        XCTAssertNil(appState.selectedTerminalID)
        XCTAssertEqual(appState.route, .section(.terminal))
    }

    func testClosingBackgroundTabPreservesSelectedSession() {
        let appState = AppState()
        let server = ServerRecord(name: "Demo", host: "192.0.2.1", username: "root")
        let selected = TerminalSessionController(server: server, attachProcess: false)
        let background = TerminalSessionController(server: server, attachProcess: false)
        appState.terminalRegistry.registerForTesting(selected)
        appState.terminalRegistry.registerForTesting(background)
        appState.selectTerminal(selected.session)

        appState.closeTerminal(background.session)

        XCTAssertEqual(appState.selectedTerminalID, selected.id)
        XCTAssertNil(appState.selectedServerID)
        XCTAssertEqual(appState.terminalSessions.map(\.id), [selected.id])
        XCTAssertNotEqual(selected.status, .disconnected)
    }

    func testReselectingCurrentTerminalDoesNotBroadcastUnchangedNavigation() {
        let appState = AppState()
        let controller = TerminalSessionController(
            server: ServerRecord(name: "Demo", host: "192.0.2.1", username: "root"),
            attachProcess: false
        )
        appState.terminalRegistry.registerForTesting(controller)
        appState.selectTerminal(controller.session)
        var publications = 0
        let observation = appState.objectWillChange.sink { publications += 1 }

        appState.selectTerminal(controller.session)

        XCTAssertEqual(publications, 0)
        XCTAssertEqual(appState.selectedTerminalID, controller.id)
        XCTAssertNil(appState.selectedServerID)
        XCTAssertEqual(appState.detailMode, .monitor)
        withExtendedLifetime(observation) {}
    }

    func testSwitchingTabsOnSameServerPublishesOnlySessionSelection() {
        let appState = AppState()
        let server = ServerRecord(name: "Demo", host: "192.0.2.1", username: "root")
        let first = TerminalSessionController(server: server, attachProcess: false)
        let second = TerminalSessionController(server: server, attachProcess: false)
        appState.terminalRegistry.registerForTesting(first)
        appState.terminalRegistry.registerForTesting(second)
        appState.selectTerminal(first.session)
        var sessionChanges: [UUID?] = []
        var serverChanges: [UUID?] = []
        var modeChanges: [DetailMode] = []
        let observations = [
            appState.terminalRegistry.workspace.$selectedTabID.dropFirst().sink { sessionChanges.append($0) },
            appState.$selectedServerID.dropFirst().sink { serverChanges.append($0) },
            appState.$detailMode.dropFirst().sink { modeChanges.append($0) }
        ]

        appState.selectTerminal(second.session)

        XCTAssertEqual(sessionChanges, [appState.terminalRegistry.workspace.selectedTabID])
        XCTAssertTrue(serverChanges.isEmpty)
        XCTAssertTrue(modeChanges.isEmpty)
        XCTAssertNil(appState.selectedServerID)
        XCTAssertEqual(appState.detailMode, .monitor)

        appState.detailMode = .sftp
        appState.selectTerminal(second.session)

        XCTAssertEqual(sessionChanges, [appState.terminalRegistry.workspace.selectedTabID])
        XCTAssertTrue(serverChanges.isEmpty)
        XCTAssertEqual(modeChanges, [.sftp])
        withExtendedLifetime(observations) {}
    }

    func testSwitchingSelectionDoesNotTerminateExistingSession() {
        let server = ServerRecord(
            name: "Demo",
            host: "127.0.0.1",
            username: "root"
        )
        let registry = TerminalSessionRegistry()
        let controller = TerminalSessionController(server: server, attachProcess: false)
        registry.registerForTesting(controller)

        let reused = registry.open(for: server, forceNew: false)
        XCTAssertTrue(reused === controller)
        XCTAssertEqual(registry.controllers.count, 1)
        XCTAssertNotEqual(controller.status, .disconnected)
    }
}

final class MainContentRouteTests: XCTestCase {
    func testServerDetailReturnsToItsEntrySection() {
        let serverID = UUID()
        let origins: [SidebarDestination] = [.dashboard, .machines, .terminal]

        for origin in origins {
            let detail = MainContentRoute.server(
                id: serverID,
                origin: origin,
                mode: origin == .terminal ? .terminal : .monitor
            )

            XCTAssertEqual(detail.sidebarDestination, origin)
            XCTAssertEqual(detail.serverID, serverID)
            XCTAssertEqual(detail.returningToOrigin, .section(origin))
        }
    }

    func testServerRouteKeepsModeIndependentFromOrigin() {
        let serverID = UUID()

        XCTAssertEqual(
            MainContentRoute.server(
                id: serverID,
                origin: .dashboard,
                mode: .terminal
            ).detailMode,
            .terminal
        )
        XCTAssertEqual(
            MainContentRoute.server(
                id: serverID,
                origin: .machines,
                mode: .sftp
            ).detailMode,
            .sftp
        )
    }

    func testSidebarSwitchAndDeletionResolveToSectionRoutes() {
        let detail = MainContentRoute.server(
            id: UUID(),
            origin: .dashboard,
            mode: .monitor
        )
        let switched = MainContentRoute.section(SidebarDestination.sshKeys)
        let afterDeletion = detail.returningToOrigin

        XCTAssertEqual(switched, .section(.sshKeys))
        XCTAssertNil(switched.serverID)
        XCTAssertEqual(afterDeletion, .section(.dashboard))
    }
}

@MainActor
final class ServerRuntimeStateTests: XCTestCase {
    func testSuccessfulSamplesDoNotBroadcastAppStateButHistoryErrorTransitionsDo() throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        let server = ServerRecord(name: "Publication Test", host: "192.0.2.1", username: "root")
        server.enableDashboardMonitor = false
        context.insert(server)
        let appState = AppState()
        appState.bootstrap(servers: [server], context: context)
        let runtime = appState.runtime(for: server)
        var publications = 0
        var errors: [String?] = []
        let observations = [
            appState.objectWillChange.sink { publications += 1 },
            appState.$monitoringHistoryError.dropFirst().sink { errors.append($0) }
        ]
        var snapshot = ServerSnapshot.empty
        snapshot.capturedAt = .now
        snapshot.cpuUsage = 42

        appState.applyValidatedSnapshot(snapshot, to: server)
        snapshot.capturedAt.addTimeInterval(1)
        appState.applyValidatedSnapshot(snapshot, to: server)

        XCTAssertEqual(publications, 0)
        XCTAssertTrue(errors.isEmpty)
        XCTAssertEqual(runtime.publicationCount, 2)

        // JSON history encoding rejects non-finite metrics before inserting a record.
        snapshot.load1 = .infinity
        snapshot.capturedAt.addTimeInterval(1)
        appState.applyValidatedSnapshot(snapshot, to: server)
        let historyError = appState.monitoringHistoryError
        XCTAssertNotNil(historyError)
        XCTAssertEqual(publications, 1)

        snapshot.capturedAt.addTimeInterval(1)
        appState.applyValidatedSnapshot(snapshot, to: server)
        XCTAssertEqual(publications, 1)

        snapshot.load1 = 0.5
        snapshot.capturedAt.addTimeInterval(1)
        appState.applyValidatedSnapshot(snapshot, to: server)
        snapshot.capturedAt.addTimeInterval(1)
        appState.applyValidatedSnapshot(snapshot, to: server)

        XCTAssertNil(appState.monitoringHistoryError)
        XCTAssertEqual(publications, 2)
        XCTAssertEqual(errors, [historyError, nil])
        XCTAssertEqual(runtime.publicationCount, 6)
        XCTAssertEqual(runtime.renderState.snapshot.load1, 0.5)
        XCTAssertEqual(try context.fetch(FetchDescriptor<MonitoringSampleRecord>()).count, 4)
        withExtendedLifetime(observations) {}
    }

    func testResultPublicationIsAtomic() {
        let runtime = ServerRuntimeState(serverID: UUID())
        var emissions: [ServerRenderState] = []
        let observation = runtime.$renderState
            .dropFirst()
            .sink { emissions.append($0) }
        var snapshot = ServerSnapshot.empty
        snapshot.capturedAt = Date(timeIntervalSince1970: 1_000)
        snapshot.cpuUsage = 42
        let point = MetricPoint(
            date: snapshot.capturedAt,
            cpu: snapshot.cpuUsage,
            memory: 25,
            download: 1,
            upload: 2
        )
        var result = runtime.renderState
        result.status = .online
        result.snapshot = snapshot
        result.history = [point]
        result.error = nil
        result.isRefreshing = false
        result.lastSuccessfulMonitorAt = snapshot.capturedAt

        runtime.publish(result)

        XCTAssertEqual(runtime.publicationCount, 1)
        XCTAssertEqual(emissions, [result])
        XCTAssertTrue(runtime.renderState.hasSnapshot)
        withExtendedLifetime(observation) {}
    }

    func testPublishingIdenticalStateDoesNotEmit() {
        let runtime = ServerRuntimeState(serverID: UUID())
        var emissionCount = 0
        let observation = runtime.$renderState
            .dropFirst()
            .sink { _ in emissionCount += 1 }

        runtime.publish(runtime.renderState)

        XCTAssertEqual(runtime.publicationCount, 0)
        XCTAssertEqual(emissionCount, 0)
        withExtendedLifetime(observation) {}
    }

    func testOneServerUpdateDoesNotPublishOtherRuntimeStates() {
        let runtimes = (0..<100).map { _ in ServerRuntimeState(serverID: UUID()) }
        var changed = runtimes[37].renderState
        changed.status = .connecting
        changed.isRefreshing = true

        runtimes[37].publish(changed)

        XCTAssertEqual(runtimes.map(\.publicationCount).filter { $0 > 0 }.count, 1)
        XCTAssertEqual(runtimes[37].publicationCount, 1)
        XCTAssertTrue(
            runtimes.enumerated().allSatisfy { index, runtime in
                index == 37 || runtime.publicationCount == 0
            }
        )
    }

    func testFleetSummaryUpdatesIncrementally() {
        let summary = FleetMonitoringSummaryState()
        var first = ServerRenderState()
        first.status = .online
        first.snapshot.cpuUsage = 40
        first.isRefreshing = true

        summary.replace(old: nil, with: first)

        XCTAssertEqual(summary.value.onlineCount, 1)
        XCTAssertEqual(summary.value.issueCount, 0)
        XCTAssertEqual(summary.value.refreshingCount, 1)
        XCTAssertEqual(summary.value.averageCPU, 40, accuracy: 0.001)

        var updated = first
        updated.snapshot.cpuUsage = 60
        updated.isRefreshing = false
        summary.replace(old: first, with: updated)

        XCTAssertEqual(summary.value.onlineCount, 1)
        XCTAssertEqual(summary.value.refreshingCount, 0)
        XCTAssertEqual(summary.value.averageCPU, 60, accuracy: 0.001)

        var failed = updated
        failed.status = .failed
        summary.replace(old: updated, with: failed)

        XCTAssertEqual(summary.value.onlineCount, 0)
        XCTAssertEqual(summary.value.issueCount, 1)
        XCTAssertEqual(summary.value.averageCPU, 0, accuracy: 0.001)

        let publicationsBeforeNoOp = summary.publicationCount
        summary.replace(old: failed, with: failed)
        XCTAssertEqual(summary.publicationCount, publicationsBeforeNoOp)

        summary.replace(old: failed, with: nil)
        XCTAssertEqual(summary.value.issueCount, 0)
    }

    func testFailureStateCanPreserveLastSuccessfulSnapshot() {
        let runtime = ServerRuntimeState(serverID: UUID())
        var successful = runtime.renderState
        successful.snapshot.capturedAt = Date(timeIntervalSince1970: 2_000)
        successful.snapshot.cpuUsage = 73
        successful.status = .online
        runtime.publish(successful)

        var failed = runtime.renderState
        failed.status = .failed
        failed.error = "连接失败"
        failed.isRefreshing = false
        runtime.publish(failed)

        XCTAssertEqual(runtime.renderState.snapshot, successful.snapshot)
        XCTAssertEqual(runtime.renderState.snapshot.cpuUsage, 73)
        XCTAssertTrue(runtime.renderState.hasSnapshot)
    }
}

final class MonitorPresentationTests: XCTestCase {
    func testSeverityThresholds() {
        XCTAssertEqual(MonitorSeverity.percentage(0), .normal)
        XCTAssertEqual(MonitorSeverity.percentage(74.9), .normal)
        XCTAssertEqual(MonitorSeverity.percentage(75), .warning)
        XCTAssertEqual(MonitorSeverity.percentage(89.9), .warning)
        XCTAssertEqual(MonitorSeverity.percentage(90), .critical)
    }

    func testMemoryBreakdownSeparatesCacheAndBuffers() {
        var snapshot = ServerSnapshot.empty
        snapshot.memoryUsedBytes = 4_000
        snapshot.memoryCachedBytes = 3_000
        snapshot.memoryBuffersBytes = 1_000
        snapshot.memoryFreeBytes = 2_000

        let breakdown = MonitorPresentation.memoryBreakdown(snapshot)

        XCTAssertEqual(breakdown.used, 4_000)
        XCTAssertEqual(breakdown.cached, 2_000)
        XCTAssertEqual(breakdown.buffers, 1_000)
        XCTAssertEqual(breakdown.free, 2_000)
    }

    func testPinnedFilesystemSortsBeforeRootAndOtherVolumes() {
        let root = FilesystemMetric(
            device: "/dev/vda1",
            mountPoint: "/",
            filesystemType: "ext4",
            usedBytes: 50,
            totalBytes: 100
        )
        let data = FilesystemMetric(
            device: "/dev/vdb1",
            mountPoint: "/data",
            filesystemType: "xfs",
            usedBytes: 20,
            totalBytes: 100
        )
        let backup = FilesystemMetric(
            device: "/dev/vdc1",
            mountPoint: "/backup",
            filesystemType: "ext4",
            usedBytes: 10,
            totalBytes: 100
        )

        let ordered = MonitorPresentation.orderedFilesystems(
            [backup, root, data],
            pinnedMountPoint: "/data"
        )

        XCTAssertEqual(ordered.map(\.mountPoint), ["/data", "/", "/backup"])
    }

    func testProcessSearchAndSorting() {
        let processes = [
            ProcessMetric(
                name: "nginx",
                pid: 20,
                cpu: 8,
                memory: 3,
                user: "www",
                arguments: "nginx worker",
                threadCount: 2
            ),
            ProcessMetric(
                name: "postgres",
                pid: 10,
                cpu: 2,
                memory: 12,
                user: "db",
                arguments: "postgres writer",
                threadCount: 4
            )
        ]

        let byCPU = MonitorPresentation.processes(
            processes,
            searchText: "",
            sortField: .cpu,
            descending: true
        )
        let search = MonitorPresentation.processes(
            processes,
            searchText: "writer",
            sortField: .pid,
            descending: false
        )

        XCTAssertEqual(byCPU.map(\.name), ["nginx", "postgres"])
        XCTAssertEqual(search.map(\.name), ["postgres"])
    }

    func testDockerSummaryAndFilter() {
        let containers = [
            DockerContainerMetric(
                id: "1",
                name: "web",
                image: "nginx:latest",
                state: "running",
                status: "Up"
            ),
            DockerContainerMetric(
                id: "2",
                name: "db",
                image: "postgres:16",
                state: "exited",
                status: "Exited"
            ),
            DockerContainerMetric(
                id: "3",
                name: "cache",
                image: "redis:7",
                state: "paused",
                status: "Paused"
            )
        ]

        XCTAssertEqual(
            MonitorPresentation.dockerSummary(containers),
            DockerStatusSummary(running: 1, stopped: 1, other: 1)
        )
        XCTAssertEqual(
            MonitorPresentation.dockerContainers(
                containers,
                searchText: "post",
                filter: .stopped
            ).map(\.name),
            ["db"]
        )
    }

    func testEmptyGPUSummary() {
        let summary = MonitorPresentation.gpuSummary(.empty)

        XCTAssertEqual(
            summary,
            GPUStatusSummary(
                deviceCount: 0,
                processCount: 0,
                peakUtilization: nil,
                peakTemperature: nil
            )
        )
    }

    func testSingleGPUWithoutTemperatureSummary() {
        var snapshot = ServerSnapshot.empty
        snapshot.gpus = [
            GPUMetric(
                index: 0,
                uuid: "gpu-0",
                name: "Test GPU",
                utilization: 42,
                memoryUsedBytes: 1_024,
                memoryTotalBytes: 4_096,
                fanPercent: nil,
                temperatureCelsius: nil,
                powerWatts: nil,
                powerLimitWatts: nil
            )
        ]

        let summary = MonitorPresentation.gpuSummary(snapshot)

        XCTAssertEqual(summary.deviceCount, 1)
        XCTAssertEqual(summary.peakUtilization, 42)
        XCTAssertNil(summary.peakTemperature)
    }

    func testMultipleGPUSummaryUsesPeakValuesAndProcessCount() {
        var snapshot = ServerSnapshot.empty
        snapshot.gpus = [
            GPUMetric(
                index: 0,
                uuid: "gpu-0",
                name: "GPU 0",
                utilization: 35,
                memoryUsedBytes: 1_024,
                memoryTotalBytes: 4_096,
                fanPercent: 30,
                temperatureCelsius: 62,
                powerWatts: 90,
                powerLimitWatts: 200
            ),
            GPUMetric(
                index: 1,
                uuid: "gpu-1",
                name: "GPU 1",
                utilization: 88,
                memoryUsedBytes: 2_048,
                memoryTotalBytes: 4_096,
                fanPercent: 60,
                temperatureCelsius: 79,
                powerWatts: 170,
                powerLimitWatts: 200
            )
        ]
        snapshot.gpuProcesses = [
            GPUProcessMetric(
                gpuID: "gpu-1",
                pid: 100,
                name: "worker",
                memoryBytes: 512
            ),
            GPUProcessMetric(
                gpuID: "gpu-1",
                pid: 101,
                name: "worker-2",
                memoryBytes: 256
            )
        ]

        let summary = MonitorPresentation.gpuSummary(snapshot)

        XCTAssertEqual(summary.deviceCount, 2)
        XCTAssertEqual(summary.processCount, 2)
        XCTAssertEqual(summary.peakUtilization, 88)
        XCTAssertEqual(summary.peakTemperature, 79)
    }
}

final class ConnectionProcessControllerTests: XCTestCase {
    func testOneShotContinuationResumesExactlyOnceAcrossConcurrentCallbacks() async {
        let attempts = LockedBooleanRecorder()
        let result: Int = await withCheckedContinuation { continuation in
            let oneShot = OneShotContinuation(continuation)
            DispatchQueue.concurrentPerform(iterations: 64) { value in
                attempts.append(oneShot.resume(returning: value))
            }
        }

        let outcomes = attempts.values
        XCTAssertTrue((0..<64).contains(result))
        XCTAssertEqual(outcomes.filter { $0 }.count, 1)
        XCTAssertEqual(outcomes.filter { !$0 }.count, 63)
    }

    func testTerminateAllAndWaitDrainsActiveProcessesBeforeReturning() async throws {
        let controller = ConnectionProcessController(
            limiter: ConnectionLimiter(maxGlobal: 2, maxPerServer: 2),
            terminationGrace: 0.1
        )
        let serverID = UUID()
        let task = longRunningTask(controller: controller, serverID: serverID)
        let started = await waitUntil { await controller.activeProcessCount() == 1 }
        XCTAssertTrue(started)

        let drained = await controller.terminateAllAndWait(timeout: 1)
        XCTAssertTrue(drained)
        await assertCancelled(task)
        let activeCount = await controller.activeProcessCount()
        XCTAssertEqual(activeCount, 0)
    }

    func testShutdownRejectsRunAlreadyWaitingForAdmission() async throws {
        let limiter = ConnectionLimiter(maxGlobal: 1, maxPerServer: 1)
        let controller = ConnectionProcessController(
            limiter: limiter,
            terminationGrace: 0.1
        )
        try await limiter.acquire(serverID: nil)
        let waiting = Task {
            try await controller.run(ProcessRunRequest(
                executable: "/usr/bin/printf",
                arguments: ["must-not-run"],
                environment: ProcessInfo.processInfo.environment,
                totalTimeout: 2,
                maxOutputBytes: 1_024,
                module: .ssh
            ))
        }
        let queued = await waitUntil {
            await limiter.waitingCount() == 1
        }
        XCTAssertTrue(queued)

        let outcome = await controller.shutdownAndDrain(
            until: ContinuousClock().now.advanced(by: .milliseconds(100))
        )
        XCTAssertEqual(outcome, .completed)
        await limiter.release(serverID: nil)
        await assertCancelled(waiting)
        let active = await controller.activeProcessCount()
        XCTAssertEqual(active, 0)
    }

    func testReturnsOutputBelowConfiguredLimit() async throws {
        let controller = ConnectionProcessController(
            limiter: ConnectionLimiter(maxGlobal: 1, maxPerServer: 1)
        )
        let result = try await controller.run(
            ProcessRunRequest(
                executable: "/usr/bin/printf",
                arguments: ["streamed-output"],
                environment: ProcessInfo.processInfo.environment,
                totalTimeout: 2,
                maxOutputBytes: 1_024,
                module: .monitoring
            )
        )

        XCTAssertEqual(result.output, "streamed-output")
        XCTAssertEqual(result.status, 0)
        let recent = await controller.recentProcessSummaries()
        XCTAssertEqual(recent.last?.terminationReason, .exited)
    }

    func testCancelTerminatesLongRunningProcess() async {
        let task = Task {
            try await ConnectionProcessController.shared.run(
                ProcessRunRequest(
                    executable: "/bin/sleep",
                    arguments: ["30"],
                    environment: ProcessInfo.processInfo.environment,
                    totalTimeout: 60,
                    maxOutputBytes: 1_024,
                    module: .ssh
                )
            )
        }
        try? await Task.sleep(for: .milliseconds(200))
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("取消后不应成功返回")
        } catch {
            XCTAssertTrue(
                error is CancellationError || (error as? ConnectionError) == .cancelled
            )
        }
    }

    func testStreamsOutputAndStopsAtLimitWithinOneSecond() async {
        let controller = ConnectionProcessController(
            limiter: ConnectionLimiter(maxGlobal: 1, maxPerServer: 1),
            terminationGrace: 0.2
        )
        let started = Date()

        do {
            _ = try await controller.run(
                ProcessRunRequest(
                    executable: "/usr/bin/yes",
                    arguments: [],
                    environment: ProcessInfo.processInfo.environment,
                    totalTimeout: 10,
                    maxOutputBytes: 65_536,
                    module: .monitoring
                )
            )
            XCTFail("无限输出应在达到上限时失败")
        } catch {
            XCTAssertEqual(error as? ConnectionError, .outputLimitExceeded)
        }

        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        let activeCount = await controller.activeProcessCount()
        XCTAssertEqual(activeCount, 0)
        let recent = await controller.recentProcessSummaries()
        XCTAssertEqual(recent.last?.terminationReason, .outputLimitExceeded)
    }

    func testStreamsStandardErrorAndStopsAtLimit() async {
        let controller = ConnectionProcessController(
            limiter: ConnectionLimiter(maxGlobal: 1, maxPerServer: 1),
            terminationGrace: 0.2
        )
        let started = Date()

        do {
            _ = try await controller.run(
                ProcessRunRequest(
                    executable: "/bin/sh",
                    arguments: ["-c", "while :; do printf x >&2; done"],
                    environment: ProcessInfo.processInfo.environment,
                    totalTimeout: 10,
                    maxOutputBytes: 65_536,
                    module: .monitoring
                )
            )
            XCTFail("无限错误输出应在达到上限时失败")
        } catch {
            XCTAssertEqual(error as? ConnectionError, .outputLimitExceeded)
        }

        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        let recent = await controller.recentProcessSummaries()
        XCTAssertEqual(recent.last?.terminationReason, .outputLimitExceeded)
    }

    func testTimeoutHasDistinctReasonAndStopsProcess() async {
        let controller = ConnectionProcessController(
            limiter: ConnectionLimiter(maxGlobal: 1, maxPerServer: 1),
            terminationGrace: 0.2
        )

        do {
            _ = try await controller.run(
                ProcessRunRequest(
                    executable: "/bin/sleep",
                    arguments: ["30"],
                    environment: ProcessInfo.processInfo.environment,
                    totalTimeout: 0.2,
                    maxOutputBytes: 1_024,
                    module: .ssh
                )
            )
            XCTFail("超时进程不应成功")
        } catch {
            XCTAssertEqual(error as? ConnectionError, .timeout)
        }

        let activeCount = await controller.activeProcessCount()
        XCTAssertEqual(activeCount, 0)
        let recent = await controller.recentProcessSummaries()
        XCTAssertEqual(recent.last?.terminationReason, .timeout)
    }

    func testServerScopedTerminationLeavesOtherServerRunning() async {
        let controller = ConnectionProcessController(
            limiter: ConnectionLimiter(maxGlobal: 2, maxPerServer: 1),
            terminationGrace: 0.2
        )
        let firstServerID = UUID()
        let secondServerID = UUID()
        let first = longRunningTask(controller: controller, serverID: firstServerID)
        let second = longRunningTask(controller: controller, serverID: secondServerID)

        let bothStarted = await waitUntil { await controller.activeProcessCount() == 2 }
        XCTAssertTrue(bothStarted)
        let summaries = await controller.activeProcessSummaries()
        XCTAssertEqual(Set(summaries.compactMap(\.serverID)), [firstServerID, secondServerID])
        XCTAssertTrue(summaries.allSatisfy { $0.processGroupIdentifier != nil })
        XCTAssertTrue(summaries.allSatisfy { $0.terminationReason == .running })
        XCTAssertTrue(summaries.allSatisfy { $0.module == .ssh })

        await controller.terminateAll(for: firstServerID)
        await assertCancelled(first)
        let firstStopped = await waitUntil {
            await controller.activeProcessCount(for: firstServerID) == 0
        }
        XCTAssertTrue(firstStopped)
        let secondActiveCount = await controller.activeProcessCount(for: secondServerID)
        XCTAssertEqual(secondActiveCount, 1)

        second.cancel()
        await assertCancelled(second)
        let allStopped = await waitUntil { await controller.activeProcessCount() == 0 }
        XCTAssertTrue(allStopped)
    }

    func testCancellationEscalatesAndLeavesNoChildProcess() async throws {
        let controller = ConnectionProcessController(
            limiter: ConnectionLimiter(maxGlobal: 1, maxPerServer: 1),
            terminationGrace: 0.2
        )
        let pidURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ServerDash-child-\(UUID().uuidString)")
        let temporaryPIDURL = pidURL.appendingPathExtension("tmp")
        defer {
            try? FileManager.default.removeItem(at: pidURL)
            try? FileManager.default.removeItem(at: temporaryPIDURL)
        }
        // Publish readiness only after the complete PID is written. Shell redirection
        // creates an empty file before printf runs, so file existence alone races.
        let script = "trap '' TERM; sleep 30 & child=$!; printf '%s' \"$child\" > \"$1.tmp\"; /bin/mv \"$1.tmp\" \"$1\"; wait"
        let task = Task {
            try await controller.run(
                ProcessRunRequest(
                    executable: "/bin/sh",
                    arguments: ["-c", script, "serverdash-test", pidURL.path],
                    environment: ProcessInfo.processInfo.environment,
                    totalTimeout: 30,
                    maxOutputBytes: 1_024,
                    module: .ssh
                )
            )
        }

        defer { task.cancel() }

        let childPIDWasWritten = await waitUntil {
            FileManager.default.fileExists(atPath: pidURL.path)
        }
        XCTAssertTrue(childPIDWasWritten)
        let childPIDText = try String(contentsOf: pidURL, encoding: .utf8)
        let childPID = try XCTUnwrap(Int32(childPIDText))
        XCTAssertGreaterThan(childPID, 1)
        let cancelledAt = Date()
        task.cancel()
        await assertCancelled(task)
        XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 1)

        let childExited = await waitUntil(timeout: 2) {
            kill(childPID, 0) == -1 && errno == ESRCH
        }
        XCTAssertTrue(childExited)
        let activeCount = await controller.activeProcessCount()
        XCTAssertEqual(activeCount, 0)
        let recent = await controller.recentProcessSummaries()
        XCTAssertEqual(recent.last?.terminationReason, .cancelled)
    }

    func testAbsoluteShutdownDeadlineEscalatesBeforeTheBudgetExpires() async throws {
        let controller = ConnectionProcessController(
            limiter: ConnectionLimiter(maxGlobal: 1, maxPerServer: 1),
            terminationGrace: 10
        )
        let serverID = UUID()
        let task = Task {
            try await controller.run(
                ProcessRunRequest(
                    executable: "/bin/sh",
                    arguments: ["-c", "trap '' TERM; sleep 30"],
                    environment: ProcessInfo.processInfo.environment,
                    totalTimeout: 60,
                    maxOutputBytes: 1_024,
                    serverID: serverID,
                    module: .ssh
                )
            )
        }
        let startedRunning = await waitUntil { await controller.activeProcessCount() == 1 }
        XCTAssertTrue(startedRunning)

        let clock = ContinuousClock()
        let started = clock.now
        let stopped = await controller.terminateAllAndWait(
            for: serverID,
            until: started.advanced(by: .milliseconds(650))
        )

        XCTAssertTrue(stopped)
        XCTAssertLessThan(started.duration(to: clock.now), .milliseconds(750))
        await assertCancelled(task)
    }

    private func longRunningTask(
        controller: ConnectionProcessController,
        serverID: UUID
    ) -> Task<ProcessRunResult, Error> {
        Task {
            try await controller.run(
                ProcessRunRequest(
                    executable: "/bin/sleep",
                    arguments: ["30"],
                    environment: ProcessInfo.processInfo.environment,
                    totalTimeout: 60,
                    maxOutputBytes: 1_024,
                    serverID: serverID,
                    module: .ssh
                )
            )
        }
    }

    private func assertCancelled(
        _ task: Task<ProcessRunResult, Error>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await task.value
            XCTFail("终止后的进程不应成功返回", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ConnectionError, .cancelled, file: file, line: line)
        }
    }

    private func waitUntil(
        timeout: TimeInterval = 1,
        condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }
}

private final class LockedHostPortRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: (String, Int)?

    var value: (String, Int)? {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func record(host: String, port: Int) {
        lock.lock()
        storage = (host, port)
        lock.unlock()
    }
}

private final class LockedBooleanRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Bool] = []

    var values: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ value: Bool) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }
}

final class ConnectionLimiterTests: XCTestCase {
    func testWaitersResumeInFIFOOrderWithoutPolling() async throws {
        let limiter = ConnectionLimiter(maxGlobal: 1, maxPerServer: 1, waitTimeout: 2)
        let recorder = IntegerRecorder()
        try await limiter.acquire(serverID: nil)

        let first = Task {
            try await limiter.acquire(serverID: nil)
            await recorder.append(1)
        }
        await waitForWaiterCount(1, limiter: limiter)
        let second = Task {
            try await limiter.acquire(serverID: nil)
            await recorder.append(2)
        }
        await waitForWaiterCount(2, limiter: limiter)

        await limiter.release(serverID: nil)
        try await first.value
        await limiter.release(serverID: nil)
        try await second.value
        await limiter.release(serverID: nil)

        let values = await recorder.values()
        let waitingCount = await limiter.waitingCount()
        XCTAssertEqual(values, [1, 2])
        XCTAssertEqual(waitingCount, 0)
    }

    func testCancelledWaiterIsRemoved() async throws {
        let limiter = ConnectionLimiter(maxGlobal: 1, maxPerServer: 1, waitTimeout: 2)
        try await limiter.acquire(serverID: nil)
        let waiter = Task { try await limiter.acquire(serverID: nil) }
        await waitForWaiterCount(1, limiter: limiter)

        waiter.cancel()
        do {
            try await waiter.value
            XCTFail("已取消的等待者不应获得名额")
        } catch {
            XCTAssertTrue(
                error is CancellationError || (error as? ConnectionError) == .cancelled
            )
        }

        await waitForWaiterCount(0, limiter: limiter)
        let waitingCount = await limiter.waitingCount()
        XCTAssertEqual(waitingCount, 0)
        await limiter.release(serverID: nil)
    }

    func testWaiterTimeoutIsDistinct() async throws {
        let limiter = ConnectionLimiter(maxGlobal: 1, maxPerServer: 1, waitTimeout: 0.1)
        try await limiter.acquire(serverID: nil)

        do {
            try await limiter.acquire(serverID: nil)
            XCTFail("等待名额超时后不应成功")
        } catch {
            XCTAssertEqual(error as? ConnectionError, .queueTimeout)
        }

        let waitingCount = await limiter.waitingCount()
        XCTAssertEqual(waitingCount, 0)
        await limiter.release(serverID: nil)
    }

    func testDifferentServerWaiterIsGrantedWhileHeadIsBlocked() async throws {
        let serverA = UUID()
        let serverB = UUID()
        let limiter = ConnectionLimiter(maxGlobal: 2, maxPerServer: 1, waitTimeout: 2)
        try await limiter.acquire(serverID: serverA)

        let blocked = Task {
            try await limiter.acquire(serverID: serverA)
        }
        await waitForWaiterCount(1, limiter: limiter)

        try await limiter.acquire(serverID: serverB)
        let waitingCount = await limiter.waitingCount()
        XCTAssertEqual(waitingCount, 1)

        blocked.cancel()
        do {
            try await blocked.value
        } catch {
            XCTAssertTrue(
                error is CancellationError || (error as? ConnectionError) == .cancelled
            )
        }
        await limiter.release(serverID: serverA)
        await limiter.release(serverID: serverB)
    }

    private func waitForWaiterCount(_ count: Int, limiter: ConnectionLimiter) async {
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline, await limiter.waitingCount() != count {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor IntegerRecorder {
    private var storage: [Int] = []

    func append(_ value: Int) {
        storage.append(value)
    }

    func values() -> [Int] {
        storage
    }
}

final class PerformanceInstrumentationTests: XCTestCase {
    func testPerformanceOperationNamesAreFixedAndPrivacySafe() {
        let expected: Set<String> = [
            "app.launch_to_first_frame",
            "app.launch_to_interactive",
            "database.open",
            "monitor.collect",
            "monitor.parse",
            "monitor.publish",
            "monitor.scheduler_dispatch",
            "monitor.scheduler_cancel",
            "hostkey.inspect",
            "hostkey.scan",
            "ssh.handshake",
            "ssh.remote_command",
            "process.queue_wait",
            "process.run",
            "process.cancel_to_exit",
            "dashboard.card_body_update",
            "terminal.open",
            "terminal.interactive",
            "terminal.tab_switch",
            "sftp.projection", "sftp.table_update", "editor.search", "history.maintenance",
            "history.batch", "app.bootstrap", "dashboard.filter",
            "sftp.list",
            "sftp.transfer",
            "sftp.progress_publish"
        ]
        let actual = PerformanceOperation.allCases.map(\.rawValue)

        XCTAssertEqual(Set(actual), expected)
        XCTAssertEqual(actual.count, expected.count)
        XCTAssertTrue(actual.allSatisfy {
            $0.range(of: #"^[a-z0-9_.]+$"#, options: .regularExpression) != nil
        })
    }

    func testMonitoringParserPerformanceBaseline() {
        let cores = (0..<16)
            .map { "core=\($0)|20|10|1|2|3" }
            .joined(separator: "\n")
        let processes = (0..<100)
            .map { "proc=\($0)|user|process-\($0)|2.5|1.5|4|synthetic" }
            .joined(separator: "\n")
        let payload = """
        cpu=42.5
        cores=16
        load1=1.1
        load5=0.8
        load15=0.5
        mem_total_kb=16777216
        mem_available_kb=8388608
        swap_total_kb=2097152
        swap_free_kb=1048576
        disk_used=48318382080
        disk_total=493921239040
        net_rx=1200000
        net_tx=240000
        \(cores)
        \(processes)
        """

        XCTAssertNoThrow(try MonitoringResponseParser.parse(payload))
        measure(metrics: [XCTClockMetric(), XCTCPUMetric(), XCTMemoryMetric()]) {
            for _ in 0..<100 {
                _ = try! MonitoringResponseParser.parse(payload)
            }
        }
    }
}

@MainActor
final class SessionNavigationRegressionTests: XCTestCase {
    func testMalformedPersistedRouteFailsBeforeHostKeyInspection() async {
        let scans = IntegerRecorder()
        let trust = HostTrustCoordinator(
            inspector: { _, _ in
                await scans.append(1)
                throw CancellationError()
            },
            truster: { _, _ in }
        )
        let app = AppState(
            trustCoordinator: trust,
            terminalRegistry: TerminalSessionRegistry(attachProcess: false),
            fileServicesEnabled: false
        )
        var config = ServerConnectionConfig(
            id: UUID(),
            credentialID: UUID(),
            name: "Damaged route",
            host: "target.example.com",
            port: 22,
            username: "deploy",
            authentication: .privateKey,
            privateKeyPath: "/tmp/not-used"
        )
        config.route = nil

        do {
            try await app.authorizeConnection(config, source: .sshTest)
            XCTFail("Expected invalidPersistedRoute")
        } catch {
            XCTAssertEqual(error as? ConnectionRouteError, .invalidPersistedRoute)
        }
        let recordedScans = await scans.values()
        XCTAssertTrue(recordedScans.isEmpty)
    }

    func testReuseDisconnectedMRUDoesNotAuthorizeOrChangeMonitorSelection() async {
        let scans = IntegerRecorder()
        let trust = HostTrustCoordinator(inspector: { _, _ in
            await scans.append(1)
            throw CancellationError()
        }, truster: { _, _ in })
        let app = AppState(trustCoordinator: trust, terminalRegistry: TerminalSessionRegistry(attachProcess: false))
        let monitor = ServerRecord(name: "Monitor", host: "monitor.test", username: "test")
        app.select(monitor)
        let server = ServerRecord(name: "SSH", host: "ssh.test", username: "test")
        let first = TerminalSessionController(server: server, attachProcess: false)
        let second = TerminalSessionController(server: server, attachProcess: false)
        for controller in [first, second] { controller.status = .disconnected; app.terminalRegistry.registerForTesting(controller) }
        app.selectTerminal(first.session)
        for _ in 0..<20 { app.openTerminal(for: server) }
        XCTAssertEqual(app.selectedTerminalID, first.id)
        XCTAssertEqual(app.terminalRegistry.controllers.count, 2)
        XCTAssertEqual(first.status, .disconnected)
        let recordedScans = await scans.values()
        XCTAssertEqual(recordedScans.count, 0)
        XCTAssertEqual(app.selectedServerID, monitor.id)
        XCTAssertEqual(app.route, .section(.terminal))
        app.closeTerminal(first.session)
        app.closeTerminal(second.session)
        XCTAssertEqual(app.route, .section(.terminal))
    }

    func testMissingCredentialFailureBelongsToPaneAndDoesNotNavigate() async throws {
        let app = AppState()
        let server = ServerRecord(name: "Missing credential", host: "fixture.invalid", username: "tester", authentication: .password)
        app.openTerminal(for: server)
        let controller = try XCTUnwrap(app.terminalRegistry.controllers.first)
        let request = controller.connectionTask
        app.route = .section(.machines)
        await request?.value
        XCTAssertEqual(controller.status, .failed)
        XCTAssertNotNil(controller.lastError)
        XCTAssertEqual(app.route, .section(.machines))
        XCTAssertEqual(app.status(for: server), .unknown)
        XCTAssertNil(app.runtime(for: server).renderState.error)
        app.closeTerminal(controller.session)
    }

    func testTrustCancelCloseDeleteAndReconnectNeverReviveOrNavigate() async throws {
        let key = FileManager.default.temporaryDirectory.appendingPathComponent("ServerDash-nav-key-\(UUID())")
        try Data("non-secret fixture; no process is launched".utf8).write(to: key)
        defer { try? FileManager.default.removeItem(at: key) }
        let trust = HostTrustCoordinator(inspector: { config, _ in
            .unknown(SSHHostKeyProbe(host: config.host, port: config.port, algorithm: "ssh-ed25519", fingerprint: "SHA256:fixture", keyLine: "\(config.host) ssh-ed25519 Zml4dHVyZQ=="))
        }, truster: { _, _ in })
        let app = AppState(trustCoordinator: trust, terminalRegistry: TerminalSessionRegistry(attachProcess: false))
        let server = ServerRecord(name: "Fixture", host: "fixture.invalid", username: "tester", authentication: .privateKey, privateKeyPath: key.path)
        app.openTerminal(for: server)
        let controller = try XCTUnwrap(app.terminalRegistry.controllers.first)
        for _ in 0..<1000 { if trust.current != nil { break }; await Task.yield() }
        let pending = try XCTUnwrap(trust.current)
        app.route = .section(.machines)
        trust.reject(pending.id)
        await controller.connectionTask?.value
        XCTAssertEqual(controller.status, .disconnected)
        XCTAssertEqual(app.route, .section(.machines))
        server.port = 2222
        app.cacheConfig(server.connectionConfig)
        app.reconnectTerminal(controller.session)
        for _ in 0..<1000 { if trust.current != nil { break }; await Task.yield() }
        XCTAssertEqual(trust.current?.probe.port, 2222)
        let request = controller.connectionTask
        app.removeRuntimeData(for: server.id)
        await request?.value
        XCTAssertNil(app.terminalRegistry.controller(for: controller.id))
        XCTAssertTrue(app.terminalRegistry.workspace.tabs.isEmpty)
        XCTAssertNil(trust.current)
        XCTAssertEqual(app.route, .section(.machines))
    }
}
