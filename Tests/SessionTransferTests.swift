import SwiftData
import XCTest
import ZIPFoundation
#if os(macOS)
@testable import ServerDash
#else
@testable import ServerDashMobile
#endif

final class SessionTransferAdapterTests: XCTestCase {
    func testXShellSanitizedFixtureMapsCoreFieldsAndIgnoresEncryptedPassword() throws {
        let fixture = """
        [CONNECTION]
        Host=prod.example.com
        Port=22022
        Protocol=SSH

        [CONNECTION:AUTHENTICATION]
        UserName=deploy
        Method=PublicKey,Password
        UserKey=/Users/example/.ssh/id_ed25519
        PasswordV2=encrypted-value

        [SESSION_INFO]
        Name=生产网关
        """

        let inspection = try XShellSessionAdapter().inspect([
            .init(path: "XShell/生产环境/生产网关.xsh", data: Data(fixture.utf8))
        ])
        let candidate = try XCTUnwrap(inspection.candidates.first)

        XCTAssertEqual(inspection.candidates.count, 1)
        XCTAssertEqual(candidate.record.name, "生产网关")
        XCTAssertEqual(candidate.record.group, "生产环境")
        XCTAssertEqual(candidate.record.host, "prod.example.com")
        XCTAssertEqual(candidate.record.port, 22_022)
        XCTAssertEqual(candidate.record.username, "deploy")
        XCTAssertEqual(candidate.record.authentication, .keyThenPassword)
        XCTAssertEqual(candidate.record.externalPrivateKeyPath, "/Users/example/.ssh/id_ed25519")
        XCTAssertFalse(candidate.hasPlaintextPassword)
        XCTAssertTrue(candidate.warnings.contains { $0.contains("加密密码") })
    }

    func testSecureCRTINISanitizedFixtureParsesHexPortAndChinesePath() throws {
        let fixture = """
        S:"Hostname"=db.internal.example
        D:"[SSH2] Port"=000056CE
        S:"Username"=数据库用户
        S:"Protocol Name"=SSH2
        S:"Identity Filename V2"=/Users/example/.ssh/db_key
        """

        let inspection = try SecureCRTSessionAdapter().inspect([
            .init(path: "Config/Sessions/数据库/主库.ini", data: Data(fixture.utf8))
        ])
        let candidate = try XCTUnwrap(inspection.candidates.first)

        XCTAssertEqual(candidate.record.name, "主库")
        XCTAssertEqual(candidate.record.group, "数据库")
        XCTAssertEqual(candidate.record.host, "db.internal.example")
        XCTAssertEqual(candidate.record.port, 22_222)
        XCTAssertEqual(candidate.record.username, "数据库用户")
        XCTAssertEqual(candidate.record.authentication, .privateKey)
        XCTAssertTrue(candidate.isValid)
    }

    func testSecureCRTXMLCompatibilityRendererRoundTripsOneSessionWithoutDuplicate() throws {
        let adapter = SecureCRTSessionAdapter()
        let artifact = try adapter.render([sampleRecord], options: fixedOptions)
        let inspection = try adapter.inspect([
            .init(path: "SecureCRT.xml", data: artifact.data)
        ])
        let candidate = try XCTUnwrap(inspection.candidates.first)

        XCTAssertEqual(inspection.candidates.count, 1)
        XCTAssertEqual(candidate.record.name, sampleRecord.name)
        XCTAssertEqual(candidate.record.host, sampleRecord.host)
        XCTAssertEqual(candidate.record.port, sampleRecord.port)
        XCTAssertEqual(candidate.record.username, sampleRecord.username)
    }

    func testSecureCRTTextWizardAcceptsSemicolonDelimiterAndPlaintextPassword() throws {
        let fixture = """
        Hostname;Folder;Session Name;Username;Password;Protocol;Description
        secure.example.com;生产;Secure 主机;operator;temporary-secret;SSH2;脱敏样本
        """
        let inspection = try SecureCRTSessionAdapter().inspect([
            .init(path: "securecrt.csv", data: Data(fixture.utf8))
        ])
        let candidate = try XCTUnwrap(inspection.candidates.first)

        XCTAssertEqual(candidate.record.name, "Secure 主机")
        XCTAssertEqual(candidate.record.group, "生产")
        XCTAssertEqual(candidate.record.host, "secure.example.com")
        XCTAssertEqual(candidate.record.username, "operator")
        XCTAssertTrue(candidate.hasPlaintextPassword)
    }

    func testMobaXtermSanitizedFixtureMapsBookmark() throws {
        let fixture = """
        [MobaXterm sessions]
        ImgNum=42

        [Bookmarks]
        SubRep=生产环境
        ImgNum=42
        API 网关=#109#0%api.example.com%2022%deployer%%-1%-1%%%%%0%0%0%%%-1%0%0%0%%1080%%0%0%1#
        """

        let inspection = try MobaXtermSessionAdapter().inspect([
            .init(path: "sessions.mxtsessions", data: Data(fixture.utf8))
        ])
        let candidate = try XCTUnwrap(inspection.candidates.first)

        XCTAssertEqual(candidate.record.name, "API 网关")
        XCTAssertEqual(candidate.record.group, "生产环境")
        XCTAssertEqual(candidate.record.host, "api.example.com")
        XCTAssertEqual(candidate.record.port, 2_022)
        XCTAssertEqual(candidate.record.username, "deployer")
    }

    func testMobaXtermNonSSHBookmarkIsReportedAsSkipped() async throws {
        let fixture = """
        [Bookmarks]
        SubRep=桌面
        Windows RDP=#91#0%rdp.example.com%3389%administrator#
        """

        let preview = try await SessionMigrationService().preview(
            source: .mobaXterm,
            input: .files([.init(path: "sessions.mxtsessions", data: Data(fixture.utf8))]),
            existing: []
        )

        XCTAssertTrue(preview.candidates.isEmpty)
        XCTAssertTrue(preview.warnings.contains { $0.contains("非 SSH/SFTP") })
    }

    func testFinalShellSanitizedFixtureMapsCoreFieldsButNeverDecryptsPassword() throws {
        let fixture = """
        {
          "name": "边缘节点",
          "host": "edge.example.com",
          "port": 10022,
          "user_name": "ops",
          "authentication_type": 0,
          "password": "ENC:not-plaintext",
          "remark": "脱敏样本"
        }
        """

        let inspection = try FinalShellSessionAdapter().inspect([
            .init(path: "conn/edge.json", data: Data(fixture.utf8))
        ])
        let candidate = try XCTUnwrap(inspection.candidates.first)

        XCTAssertEqual(candidate.record.name, "边缘节点")
        XCTAssertEqual(candidate.record.host, "edge.example.com")
        XCTAssertEqual(candidate.record.port, 10_022)
        XCTAssertEqual(candidate.record.username, "ops")
        XCTAssertEqual(candidate.record.authentication, .password)
        XCTAssertFalse(candidate.hasPlaintextPassword)
        XCTAssertTrue(candidate.warnings.contains { $0.contains("不会被解密") })
    }

    func testXTerminalJSONKeepsPlaintextPasswordOnlyInEphemeralCredential() throws {
        let secret = "correct-but-temporary-password"
        let fixture = """
        [{
          "title": "测试机",
          "folder": "开发",
          "host": "test.example.com",
          "port": 3022,
          "username": "tester",
          "auth": "password",
          "password": "\(secret)"
        }]
        """

        let inspection = try XTerminalSessionAdapter().inspect([
            .init(path: "xterminal.json", data: Data(fixture.utf8))
        ])
        let candidate = try XCTUnwrap(inspection.candidates.first)
        let encodedRecord = try JSONEncoder().encode(candidate.record)

        XCTAssertTrue(candidate.hasPlaintextPassword)
        XCTAssertEqual(candidate.credential?.password(), secret)
        XCTAssertEqual(candidate.record.authentication, .password)
        XCTAssertNil(String(data: encodedRecord, encoding: .utf8)?.range(of: secret))
    }

    func testXTerminalOfficialTextFormatsParseEndpointQuotesAndComments() throws {
        let fixture = """
        # comment
        user@10.0.0.3:2222 |  | temporary | 测试机 | 临时环境
        host=key.example.com user=deploy port=3022 auth=privateKey privateKey="/Users/me/.ssh/prod key" title="Key Login" passphrase=ignored
        """
        let inspection = try XTerminalSessionAdapter().inspect([
            .init(path: "xterminal.txt", data: Data(fixture.utf8))
        ])

        XCTAssertEqual(inspection.candidates.count, 2)
        XCTAssertEqual(inspection.candidates[0].record.host, "10.0.0.3")
        XCTAssertEqual(inspection.candidates[0].record.port, 2_222)
        XCTAssertEqual(inspection.candidates[0].record.username, "user")
        XCTAssertEqual(inspection.candidates[0].record.name, "测试机")
        XCTAssertTrue(inspection.candidates[0].hasPlaintextPassword)
        XCTAssertEqual(inspection.candidates[1].record.externalPrivateKeyPath, "/Users/me/.ssh/prod key")
        XCTAssertEqual(inspection.candidates[1].record.name, "Key Login")
        XCTAssertTrue(inspection.candidates[1].warnings.contains { $0.contains("私钥口令") })
    }

    func testPuTTYUTF16RegistryFixtureParsesNonDefaultPortAndUnicodeName() throws {
        let text = """
        Windows Registry Editor Version 5.00

        [HKEY_CURRENT_USER\\Software\\SimonTatham\\PuTTY\\Sessions\\%E4%B8%AD%E6%96%87%E4%B8%BB%E6%9C%BA]
        "HostName"="putty.example.com"
        "PortNumber"=dword:000061A8
        "UserName"="putty-user"
        "Protocol"="ssh"
        """
        var data = Data([0xFF, 0xFE])
        data.append(try XCTUnwrap(text.data(using: .utf16LittleEndian)))

        let inspection = try PuTTYSessionAdapter().inspect([
            .init(path: "putty.reg", data: data)
        ])
        let candidate = try XCTUnwrap(inspection.candidates.first)

        XCTAssertEqual(candidate.record.name, "中文主机")
        XCTAssertEqual(candidate.record.host, "putty.example.com")
        XCTAssertEqual(candidate.record.port, 25_000)
        XCTAssertEqual(candidate.record.username, "putty-user")
    }

    func testUTF16WithoutBOMIsDetectedBeforeUTF8Fallback() throws {
        let value = "HostName=utf16.example.com\nPortNumber=2222\nUserName=测试用户\n"
        let data = try XCTUnwrap(value.data(using: .utf16LittleEndian))

        XCTAssertEqual(SessionTextDecoder.decode(data), value)
    }

    func testWindows1252IsNotMisdetectedAsUTF16() throws {
        let data = Data([0x4E, 0x61, 0x6D, 0x65, 0x3D, 0x43, 0x61, 0x66, 0xE9])
        XCTAssertEqual(SessionTextDecoder.decode(data), "Name=Café")
    }

    func testOpenSSHConfigImportsConcreteHostsAndReportsSkippedFeatures() throws {
        let fixture = """
        Include conf.d/*.conf
        Host *.wildcard
            User ignored
        Host gateway gateway-alias
            HostName gateway.example.com
            Port 6022
            User deploy
            IdentityFile "~/.ssh/prod key"
            ProxyJump bastion
            LocalForward 8080 localhost:80
        """

        let inspection = try OpenSSHSessionAdapter().inspect([
            .init(path: ".ssh/config", data: Data(fixture.utf8))
        ])

        XCTAssertEqual(inspection.candidates.count, 2)
        XCTAssertEqual(Set(inspection.candidates.map(\.record.name)), ["gateway", "gateway-alias"])
        XCTAssertTrue(inspection.candidates.allSatisfy { $0.record.port == 6_022 })
        XCTAssertTrue(inspection.candidates.allSatisfy { $0.warnings.contains(where: { $0.contains("跳板机") }) })
        XCTAssertTrue(inspection.warnings.contains { $0.contains("Include") })
    }

    func testOpenSSHMatchBlockDoesNotMutatePreviousHost() throws {
        let fixture = """
        Host first
            HostName first.example.com
            User deploy
        Match host first
            User should-not-apply
        Host second
            HostName second.example.com
            User operator
        """

        let inspection = try OpenSSHSessionAdapter().inspect([
            .init(path: "config", data: Data(fixture.utf8))
        ])

        XCTAssertEqual(inspection.candidates.count, 2)
        XCTAssertEqual(inspection.candidates[0].record.username, "deploy")
        XCTAssertEqual(inspection.candidates[1].record.username, "operator")
        XCTAssertTrue(inspection.warnings.contains { $0.contains("Match") })
    }

    func testInvalidExplicitPortIsReportedInsteadOfSilentlyBecoming22() throws {
        let fixture = "host=bad.example.com port=not-a-number username=root"
        let inspection = try XTerminalSessionAdapter().inspect([
            .init(path: "invalid.txt", data: Data(fixture.utf8))
        ])
        let candidate = try XCTUnwrap(inspection.candidates.first)

        XCTAssertFalse(candidate.isValid)
        XCTAssertTrue(candidate.errors.contains { $0.contains("not-a-number") })
    }

    func testXTerminalOfficialTextAllowsHostOnlyEntry() throws {
        let inspection = try XTerminalSessionAdapter().inspect([
            .init(path: "minimal.txt", data: Data("host=minimal.example.com".utf8))
        ])

        let candidate = try XCTUnwrap(inspection.candidates.first)
        XCTAssertEqual(candidate.record.host, "minimal.example.com")
        XCTAssertEqual(candidate.record.port, 22)
        XCTAssertFalse(candidate.isValid)
        XCTAssertTrue(candidate.errors.contains { $0.contains("用户名") })
    }

    func testStableExportersNeverContainPasswordOrPrivateKeyBody() async throws {
        var unsafe = sampleRecord
        unsafe.authentication = .keyThenPassword
        unsafe.externalPrivateKeyPath = "-----BEGIN OPENSSH PRIVATE KEY-----\nprivate-material\n-----END OPENSSH PRIVATE KEY-----"
        let service = SessionMigrationService()

        for target in SessionTransferTarget.allCases where target.exportAvailability == .available {
            let artifact = try await service.export(records: [unsafe], target: target, options: fixedOptions)
            XCTAssertNil(artifact.data.range(of: Data("private-material".utf8)), "Leaked key body for \(target)")
            XCTAssertNil(artifact.data.range(of: Data("correct-but-temporary-password".utf8)))
            XCTAssertTrue(artifact.warnings.contains { $0.contains("私钥正文") })
        }
    }

    func testServerDashVersionedJSONRoundTripsAllCoreFields() throws {
        let adapter = ServerDashSessionAdapter()
        let artifact = try adapter.render([sampleRecord], options: fixedOptions)
        let inspection = try adapter.inspect([
            .init(path: "ServerDash-Sessions.json", data: artifact.data)
        ])

        XCTAssertEqual(inspection.candidates.map(\.record), [sampleRecord])
        let json = try XCTUnwrap(String(data: artifact.data, encoding: .utf8))
        XCTAssertTrue(json.contains("com.serverdash.sessions"))
        XCTAssertFalse(json.localizedCaseInsensitiveContains("password"))
        XCTAssertFalse(json.contains("privateKeyText"))
    }

    func testServerDashImportStripsPrivateKeyBodyDisguisedAsPath() throws {
        var unsafe = sampleRecord
        unsafe.externalPrivateKeyPath = "-----BEGIN OPENSSH PRIVATE KEY-----\nprivate-material"
        let document = ServerDashSessionDocument(
            exportedAt: Date(timeIntervalSince1970: 1_700_000_000),
            generator: .init(version: "fixture"),
            sessions: [unsafe]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        let inspection = try ServerDashSessionAdapter().inspect([
            .init(path: "ServerDash-Sessions.json", data: try encoder.encode(document))
        ])
        let candidate = try XCTUnwrap(inspection.candidates.first)

        XCTAssertNil(candidate.record.externalPrivateKeyPath)
        XCTAssertTrue(candidate.warnings.contains { $0.contains("私钥正文") })
    }

    func testXShellZipExportCanBeSafelyExpandedAndReimported() throws {
        let adapter = XShellSessionAdapter()
        let artifact = try adapter.render([sampleRecord], options: fixedOptions)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("zip")
        try artifact.data.write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }

        let files = try SessionImportFileLoader.load(.urls([url]))
        let inspection = try adapter.inspect(files)

        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(inspection.candidates.first?.record.host, sampleRecord.host)
        XCTAssertEqual(inspection.candidates.first?.record.port, sampleRecord.port)
    }

    func testStableNativeFormatsRoundTripCoreConnectionFields() throws {
        let checks: [(SessionTransferTarget, any SessionImportAdapter, any SessionExportAdapter)] = [
            (.mobaXterm, MobaXtermSessionAdapter(), MobaXtermSessionAdapter()),
            (.xTerminal, XTerminalSessionAdapter(), XTerminalSessionAdapter()),
            (.putty, PuTTYSessionAdapter(), PuTTYSessionAdapter()),
            (.openSSH, OpenSSHSessionAdapter(), OpenSSHSessionAdapter())
        ]

        for (target, importer, exporter) in checks {
            let artifact = try exporter.render([sampleRecord], options: fixedOptions)
            let file = SessionSourceFile(path: artifact.suggestedFileName, data: artifact.data)
            let inspection = try importer.inspect([file])
            let candidate = try XCTUnwrap(inspection.candidates.first, "No round-trip candidate for \(target)")
            XCTAssertEqual(candidate.record.host, sampleRecord.host, "Host mismatch for \(target)")
            XCTAssertEqual(candidate.record.port, sampleRecord.port, "Port mismatch for \(target)")
            XCTAssertEqual(candidate.record.username, sampleRecord.username, "User mismatch for \(target)")
        }
    }

    func testAutomaticDetectionSeparatesXTerminalFromFinalShell() async throws {
        let xTerminal = SessionSourceFile(
            path: "xterminal.json",
            data: Data(#"[{"title":"XT","host":"xt.example.com","port":2022,"username":"xt","auth":"password"}]"#.utf8)
        )
        let finalShell = SessionSourceFile(
            path: "conn/final.json",
            data: Data(#"{"name":"FS","host":"fs.example.com","port":3022,"user_name":"fs","authentication_type":0}"#.utf8)
        )

        let preview = try await SessionMigrationService().preview(
            source: .automatic,
            input: .files([xTerminal, finalShell]),
            existing: []
        )

        XCTAssertEqual(Set(preview.detectedSources), [.xTerminal, .finalShell])
        XCTAssertEqual(Set(preview.candidates.map(\.source)), [.xTerminal, .finalShell])
    }

    func testAutomaticDetectionPreviewsUnknownFilesWithReason() async throws {
        let preview = try await SessionMigrationService().preview(
            source: .automatic,
            input: .files([.init(path: "unknown.bin", data: Data([0x00, 0x01, 0x02]))]),
            existing: []
        )

        XCTAssertTrue(preview.candidates.isEmpty)
        XCTAssertTrue(preview.warnings.contains { $0.contains("无法识别") })
    }

    func testMalformedJSONINIAndRegistryNeverEchoCredentialValues() async throws {
        let secret = "credential-must-stay-hidden"
        let malformedJSON = SessionSourceFile(
            path: "conn/broken.json",
            data: Data("{\"host\":\"broken.example.com\",\"password\":\"\(secret)\"".utf8)
        )
        do {
            _ = try await SessionMigrationService().preview(
                source: .finalShell,
                input: .files([malformedJSON]),
                existing: []
            )
            XCTFail("Expected malformed JSON to be rejected")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains(secret))
        }

        let malformedINI = """
        [CONNECTION]
        Host=ini.example.com
        Port=not-a-port
        [CONNECTION:AUTHENTICATION]
        PasswordV2=\(secret)
        """
        let iniInspection = try XShellSessionAdapter().inspect([
            .init(path: "broken.xsh", data: Data(malformedINI.utf8))
        ])

        let malformedRegistry = """
        Windows Registry Editor Version 5.00
        [HKEY_CURRENT_USER\\Software\\SimonTatham\\PuTTY\\Sessions\\Broken]
        "HostName"="reg.example.com"
        "PortNumber"="not-a-port"
        "UserName"="operator"
        "Password"="\(secret)"
        """
        var registryData = Data([0xFF, 0xFE])
        registryData.append(try XCTUnwrap(malformedRegistry.data(using: .utf16LittleEndian)))
        let registryInspection = try PuTTYSessionAdapter().inspect([
            .init(path: "broken.reg", data: registryData)
        ])

        let candidates = iniInspection.candidates + registryInspection.candidates
        XCTAssertEqual(candidates.count, 2)
        XCTAssertTrue(candidates.allSatisfy { !$0.isValid })
        XCTAssertTrue(candidates.allSatisfy { !$0.hasPlaintextPassword })
        let visibleMessages = candidates.flatMap { $0.warnings + $0.errors }.joined(separator: "\n")
        XCTAssertFalse(visibleMessages.contains(secret))
    }

    func testDuplicateKeyNormalizesHostCaseDotsAndWhitespace() async throws {
        let input = SessionSourceFile(
            path: "hosts.txt",
            data: Data("EXAMPLE.com. | deploy | pw | First\nexample.com | deploy | pw | Second".utf8)
        )
        let preview = try await SessionMigrationService().preview(
            source: .xTerminal,
            input: .files([input]),
            existing: []
        )

        XCTAssertFalse(preview.candidates[0].isDuplicate)
        XCTAssertTrue(preview.candidates[1].isDuplicate)
    }

    func testUnsupportedNativeExportsRemainGated() async throws {
        let service = SessionMigrationService()
        for target in [SessionTransferTarget.secureCRT, .finalShell] {
            do {
                _ = try await service.export(records: [sampleRecord], target: target, options: fixedOptions)
                XCTFail("Expected \(target) to remain gated")
            } catch let error as SessionMigrationError {
                guard case .exportRequiresValidation = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
        }
    }

    private var sampleRecord: SessionTransferRecord {
        SessionTransferRecord(
            name: "Production Gateway",
            group: "Production",
            host: "gateway.example.com",
            port: 22_222,
            username: "deploy",
            authentication: .privateKey,
            externalPrivateKeyPath: "/Users/example/.ssh/id_ed25519",
            notes: "Primary gateway",
            tags: ["production", "edge"],
            defaultRemotePath: "/srv/app"
        )
    }

    private var fixedOptions: SessionExportOptions {
        SessionExportOptions(
            appVersion: "1.0.0-test",
            generatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }
}

final class SessionTransferSafetyTests: XCTestCase {
    func testRejectsTraversalAbsoluteWindowsAndExcessivelyDeepArchivePaths() {
        for path in ["../secret", "/absolute/file", "C:\\secret", String(repeating: "a/", count: 33) + "file"] {
            XCTAssertThrowsError(try SessionImportFileLoader.validateArchivePath(path), "Accepted \(path)")
        }
    }

    func testRejectsOversizedInMemoryInput() {
        let data = Data(count: SessionImportFileLoader.maxFileBytes + 1)
        XCTAssertThrowsError(try SessionImportFileLoader.load(.files([
            .init(path: "oversized.json", data: data)
        ]))) { error in
            XCTAssertEqual(error as? SessionMigrationError, .fileTooLarge("oversized.json"))
        }
    }

    func testRejectsMoreThanTenThousandInMemoryItems() {
        let files = (0...SessionImportFileLoader.maxArchiveEntries).map {
            SessionSourceFile(path: "\($0).txt", data: Data())
        }
        XCTAssertThrowsError(try SessionImportFileLoader.load(.files(files))) { error in
            XCTAssertEqual(error as? SessionMigrationError, .archiveEntryLimit)
        }
    }

    func testCancelledExportStopsBeforeRendering() async {
        let task = Task {
            await Task.yield()
            return try await SessionMigrationService().export(
                records: [SessionTransferRecord(name: "Host", host: "host.example.com", username: "user")],
                target: .serverDash
            )
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testCancelledPreviewStopsBeforeParsing() async {
        let task = Task {
            await Task.yield()
            return try await SessionMigrationService().preview(
                source: .xTerminal,
                input: .files([
                    .init(
                        path: "cancelled.txt",
                        data: Data("host=cancelled.example.com user=tester".utf8)
                    )
                ]),
                existing: []
            )
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testRejectsSymbolicLinkInput() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let target = root.appendingPathComponent("target.xsh")
        let link = root.appendingPathComponent("link.xsh")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("Host=example.com".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertThrowsError(try SessionImportFileLoader.load(.urls([link]))) { error in
            XCTAssertEqual(error as? SessionMigrationError, .symbolicLink("link.xsh"))
        }
    }

    func testArchiveWriterRejectsTraversalBeforeCreatingFile() {
        XCTAssertThrowsError(try SessionArchiveWriter.makeArchive(entries: [
            (path: "../../escape.xsh", data: Data("content".utf8))
        ])) { error in
            XCTAssertEqual(error as? SessionMigrationError, .unsafeArchivePath("../../escape.xsh"))
        }
    }

    func testArchiveReaderRejectsTraversalEntry() throws {
        let url = try makeArchive(
            path: "../escape.xsh",
            type: .file,
            data: Data("Host=escape.example.com".utf8)
        )
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertThrowsError(try SessionImportFileLoader.load(.urls([url]))) { error in
            XCTAssertEqual(error as? SessionMigrationError, .unsafeArchivePath("../escape.xsh"))
        }
    }

    func testArchiveReaderRejectsSymbolicLinkEntry() throws {
        let url = try makeArchive(
            path: "sessions/link.xsh",
            type: .symlink,
            data: Data("../target.xsh".utf8)
        )
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertThrowsError(try SessionImportFileLoader.load(.urls([url]))) { error in
            XCTAssertEqual(error as? SessionMigrationError, .symbolicLink("sessions/link.xsh"))
        }
    }

    private func makeArchive(path: String, type: Entry.EntryType, data: Data) throws -> URL {
        let archive = try Archive(data: Data(), accessMode: .create)
        try archive.addEntry(
            with: path,
            type: type,
            uncompressedSize: Int64(data.count)
        ) { position, size in
            let start = Int(position)
            let end = min(data.count, start + size)
            return start < end ? data.subdata(in: start..<end) : Data()
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("zip")
        try XCTUnwrap(archive.data).write(to: url, options: .atomic)
        return url
    }
}

private func legacySessionImportAllocateName(_ base: String, usedNames: inout Set<String>) -> String {
    guard usedNames.contains(base.lowercased()) else {
        usedNames.insert(base.lowercased())
        return base
    }
    var suffix = 2
    while usedNames.contains("\(base) (\(suffix))".lowercased()) { suffix += 1 }
    let value = "\(base) (\(suffix))"
    usedNames.insert(value.lowercased())
    return value
}

final class SessionImportNameAllocatorTests: XCTestCase {
    func testNumberingPreservesHolesCaseAndExplicitNumberedBases() {
        var allocator = SessionImportNameAllocator(existingNames: ["HOST", "Host (2)", "Host (4)"])
        let names = ["Host", "host", "Host (2)", "HOST", "Host (2)"].map { allocator.allocate($0) }
        XCTAssertEqual(names, ["Host (3)", "host (5)", "Host (2) (2)", "HOST (6)", "Host (2) (3)"])
    }

    func testAllocatorMatchesLegacyResultsAcrossInterleavedNameFamilies() {
        let existing = ["Server", "server (2)", "Server (4)", "数据库", "数据库 (3)", "Server (2) (2)"]
        let bases = ["Server", "server", "SERVER", "Server (2)", "数据库", "数据库 (2)", "新主机", "", "İstanbul", "i̇stanbul"]
        var allocator = SessionImportNameAllocator(existingNames: existing)
        var legacyNames = Set(existing.map { $0.lowercased() })
        for index in 0..<1_024 {
            let base = bases[(index * 7) % bases.count]
            XCTAssertEqual(allocator.allocate(base), legacySessionImportAllocateName(base, usedNames: &legacyNames))
        }
    }

    func testRepeatedFamilyAdvancesSuffixWithoutRescanningOccupiedPrefix() {
        var allocator = SessionImportNameAllocator(existingNames: ["Host", "Host (2)", "Host (3)"])
        let names = (0..<1_000).map { _ in allocator.allocate("Host") }
        XCTAssertEqual(names.first, "Host (4)")
        XCTAssertEqual(names.last, "Host (1003)")
        XCTAssertEqual(Set(names).count, 1_000)
        XCTAssertEqual(allocator.suffixProbeCount, 1_002)
    }
}

@MainActor
final class SessionImportCommitterTests: XCTestCase {
    func testPlaintextPasswordIsNotPersistedWithoutExplicitAuthorization() throws {
        let credential = EphemeralSessionCredential(password: "must-not-be-saved")
        let candidate = makeCandidate(credential: credential)
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        let preview = makePreview(candidate)

        let result = try SessionImportCommitter.commit(
            .init(preview: preview, selectedIDs: [candidate.id]),
            importPlaintextPasswords: false,
            existingServers: [],
            context: context
        )
        let server = try XCTUnwrap(context.fetch(FetchDescriptor<ServerRecord>()).first)
        defer { try? KeychainService.deletePassword(for: server.id) }

        XCTAssertEqual(result.passwordCount, 0)
        XCTAssertNil(try KeychainService.password(for: server.id))
        XCTAssertEqual(server.credentialReadiness, .needsConfiguration)
        XCTAssertNil(credential.password())
    }

    func testAuthorizedPlaintextPasswordMovesToKeychainAndClearsTemporaryValue() throws {
        let password = "authorized-password"
        let credential = EphemeralSessionCredential(password: password)
        let candidate = makeCandidate(credential: credential)
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        let preview = makePreview(candidate)

        let result = try SessionImportCommitter.commit(
            .init(preview: preview, selectedIDs: [candidate.id]),
            importPlaintextPasswords: true,
            existingServers: [],
            context: context
        )
        let server = try XCTUnwrap(context.fetch(FetchDescriptor<ServerRecord>()).first)
        defer { try? KeychainService.deletePassword(for: server.id) }

        XCTAssertEqual(result.passwordCount, 1)
        XCTAssertEqual(try KeychainService.password(for: server.id), password)
        XCTAssertEqual(server.credentialReadiness, .ready)
        XCTAssertNil(credential.password())
    }

    func testDuplicateOverrideImportsCopyWithNumberedName() throws {
        let existing = ServerRecord(name: "Production", host: "existing.example.com", username: "root")
        let candidate = SessionImportCandidate(
            record: .init(name: "Production", host: "new.example.com", username: "root", authentication: .password),
            source: .serverDash,
            sourcePath: "sessions.json",
            isDuplicate: true
        )
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        context.insert(existing)
        try context.save()
        let preview = makePreview(candidate)

        let result = try SessionImportCommitter.commit(
            .init(preview: preview, selectedIDs: [candidate.id], duplicateOverrideIDs: [candidate.id]),
            importPlaintextPasswords: false,
            existingServers: [existing],
            context: context
        )
        let names = try context.fetch(FetchDescriptor<ServerRecord>()).map(\.displayName)

        XCTAssertEqual(result.importedCount, 1)
        XCTAssertEqual(Set(names), ["Production", "Production (2)"])
    }

    func testExplicitIdentityMappingUsesExistingCredentialsWithoutOverwritingThem() throws {
        let identity = IdentityRecord(
            name: "Existing identity",
            username: "identity-user",
            authentication: .privateKey,
            sshKeyID: UUID()
        )
        let credential = EphemeralSessionCredential(password: "must-not-overwrite-identity")
        let candidate = makeCandidate(credential: credential)
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        context.insert(identity)
        try context.save()
        let preview = makePreview(candidate)

        let result = try SessionImportCommitter.commit(
            .init(
                preview: preview,
                selectedIDs: [candidate.id],
                identityMappingIDs: [candidate.id: identity.id]
            ),
            importPlaintextPasswords: true,
            existingServers: [],
            existingIdentities: [identity],
            context: context
        )
        let server = try XCTUnwrap(context.fetch(FetchDescriptor<ServerRecord>()).first)
        defer { try? KeychainService.deletePassword(for: server.id) }

        XCTAssertEqual(result.passwordCount, 0)
        XCTAssertEqual(server.identityID, identity.id)
        XCTAssertEqual(server.username, "identity-user")
        XCTAssertEqual(server.authentication, .privateKey)
        XCTAssertTrue(server.privateKeyPath.isEmpty)
        XCTAssertNil(try KeychainService.password(for: server.id))
        XCTAssertNil(credential.password())
    }

    func testBatchNamesFollowPreviewOrderAndOnlyIncludedCandidatesConsumeSuffixes() throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        let existing = ["HOST", "Host (2)", "Host (4)"].enumerated().map { index, name in
            ServerRecord(name: name, host: "existing-\(index).example.com", username: "root")
        }
        existing.forEach { context.insert($0) }
        try context.save()
        let names = [" Host ", "host", "Host", "Host (2)", "HOST", "Host", " \n "]
        let candidates = names.enumerated().map { index, name in
            SessionImportCandidate(
                record: .init(name: name, host: "import-\(index).example.com", username: "root"),
                source: .serverDash,
                sourcePath: "sessions.json",
                errors: index == 4 ? ["Invalid fixture"] : [],
                isDuplicate: index == 2 || index == 3
            )
        }
        let preview = SessionImportPreview(requestedSource: .serverDash, detectedSources: [.serverDash],
                                           candidates: candidates, warnings: [])
        let result = try SessionImportCommitter.commit(
            .init(preview: preview, selectedIDs: Set(candidates.enumerated().filter { $0.offset != 5 }.map { $0.element.id }),
                  duplicateOverrideIDs: [candidates[3].id]),
            importPlaintextPasswords: false,
            existingServers: existing,
            context: context
        )
        let imported = try context.fetch(FetchDescriptor<ServerRecord>()).filter { $0.host.hasPrefix("import-") }
        let byHost = Dictionary(uniqueKeysWithValues: imported.map { ($0.host, $0.name) })
        XCTAssertEqual(result, .init(importedCount: 4, skippedCount: 3, passwordCount: 0))
        XCTAssertEqual(byHost, ["import-0.example.com": "Host (3)", "import-1.example.com": "host (5)",
                                "import-3.example.com": "Host (2) (2)", "import-6.example.com": "import-6.example.com"])
    }

    func testDuplicateIdentityIDsPreserveFirstMappedIdentity() throws {
        let sharedID = UUID()
        let first = IdentityRecord(id: sharedID, name: "First", username: " first-user ", authentication: .privateKey)
        let second = IdentityRecord(id: sharedID, name: "Second", username: "second-user", authentication: .password)
        let candidate = makeCandidate(credential: EphemeralSessionCredential(password: "must-not-save"))
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        context.insert(first)
        try context.save()
        let store = SessionImportCredentialStore(
            savePassword: { _, _ in XCTFail("A mapped identity must retain its credentials") },
            deletePassword: { _ in XCTFail("No credential should have been written") }
        )
        let result = try SessionImportCommitter.commit(
            .init(preview: makePreview(candidate), selectedIDs: [candidate.id], identityMappingIDs: [candidate.id: sharedID]),
            importPlaintextPasswords: true,
            existingServers: [],
            existingIdentities: [first, second, first],
            credentialStore: store,
            context: context
        )
        let server = try XCTUnwrap(context.fetch(FetchDescriptor<ServerRecord>()).first)
        XCTAssertEqual(server.identityID, sharedID)
        XCTAssertEqual(server.username, "first-user")
        XCTAssertEqual(server.authentication, .privateKey)
        XCTAssertEqual(result.passwordCount, 0)
        XCTAssertNil(candidate.credential?.password())
    }

    func testMissingMappedIdentityFallsBackToRecordAndAuthorizedCredential() throws {
        let candidate = makeCandidate(credential: EphemeralSessionCredential(password: "authorized-fixture"))
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        var writes: [(String, UUID)] = []
        let store = SessionImportCredentialStore(
            savePassword: { writes.append(($0, $1)) },
            deletePassword: { _ in XCTFail("A successful import must not delete credentials") }
        )
        let result = try SessionImportCommitter.commit(
            .init(preview: makePreview(candidate), selectedIDs: [candidate.id], identityMappingIDs: [candidate.id: UUID()]),
            importPlaintextPasswords: true,
            existingServers: [],
            existingIdentities: [],
            credentialStore: store,
            context: context
        )
        let server = try XCTUnwrap(context.fetch(FetchDescriptor<ServerRecord>()).first)
        XCTAssertNil(server.identityID)
        XCTAssertEqual(server.username, "tester")
        XCTAssertEqual(server.authentication, .password)
        XCTAssertEqual(result, .init(importedCount: 1, skippedCount: 0, passwordCount: 1))
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(writes.first?.0, "authorized-fixture")
        XCTAssertEqual(writes.first?.1, server.id)
        XCTAssertNil(candidate.credential?.password())
    }

    func testCredentialFailureRollsBackHostsDeletesWrittenSecretsAndClearsTemporaryValues() throws {
        enum StubFailure: Error { case rejected }

        let firstCredential = EphemeralSessionCredential(password: "first-secret")
        let secondCredential = EphemeralSessionCredential(password: "second-secret")
        let first = makeCandidate(credential: firstCredential)
        let second = SessionImportCandidate(
            record: .init(
                name: "Imported 2",
                host: "import-2.example.com",
                port: 2_223,
                username: "tester",
                authentication: .password
            ),
            source: .xTerminal,
            sourcePath: "fixture-2.json",
            credential: secondCredential
        )
        let preview = SessionImportPreview(
            requestedSource: .xTerminal,
            detectedSources: [.xTerminal],
            candidates: [first, second],
            warnings: []
        )
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        var savedIDs: [UUID] = []
        var deletedIDs: [UUID] = []
        let store = SessionImportCredentialStore(
            savePassword: { _, id in
                guard !savedIDs.isEmpty else {
                    savedIDs.append(id)
                    return
                }
                throw StubFailure.rejected
            },
            deletePassword: { deletedIDs.append($0) }
        )

        XCTAssertThrowsError(try SessionImportCommitter.commit(
            .init(preview: preview, selectedIDs: [first.id, second.id]),
            importPlaintextPasswords: true,
            existingServers: [],
            credentialStore: store,
            context: context
        ))

        XCTAssertEqual(deletedIDs, savedIDs)
        XCTAssertTrue(try context.fetch(FetchDescriptor<ServerRecord>()).isEmpty)
        XCTAssertNil(firstCredential.password())
        XCTAssertNil(secondCredential.password())
    }

    func testCredentialCleanupFailureIsSurfacedAfterDatabaseRollback() throws {
        enum StubFailure: Error { case saveRejected, cleanupRejected }

        let first = makeCandidate(credential: EphemeralSessionCredential(password: "first"))
        let second = makeCandidate(credential: EphemeralSessionCredential(password: "second"))
        let preview = SessionImportPreview(
            requestedSource: .xTerminal,
            detectedSources: [.xTerminal],
            candidates: [first, second],
            warnings: []
        )
        let container = try PersistenceController.makeInMemoryContainer()
        let context = ModelContext(container)
        var saves = 0
        let store = SessionImportCredentialStore(
            savePassword: { _, _ in
                saves += 1
                if saves == 2 { throw StubFailure.saveRejected }
            },
            deletePassword: { _ in throw StubFailure.cleanupRejected }
        )

        XCTAssertThrowsError(try SessionImportCommitter.commit(
            .init(preview: preview, selectedIDs: [first.id, second.id]),
            importPlaintextPasswords: true,
            existingServers: [],
            credentialStore: store,
            context: context
        )) { error in
            XCTAssertEqual(error as? SessionMigrationError, .credentialCleanupFailed)
        }
        XCTAssertTrue(try context.fetch(FetchDescriptor<ServerRecord>()).isEmpty)
        XCTAssertNil(first.credential?.password())
        XCTAssertNil(second.credential?.password())
    }

    private func makeCandidate(credential: EphemeralSessionCredential?) -> SessionImportCandidate {
        SessionImportCandidate(
            record: .init(
                name: "Imported",
                group: "Tests",
                host: "import.example.com",
                port: 2_222,
                username: "tester",
                authentication: .password
            ),
            source: .xTerminal,
            sourcePath: "fixture.json",
            credential: credential
        )
    }

    private func makePreview(_ candidate: SessionImportCandidate) -> SessionImportPreview {
        SessionImportPreview(
            requestedSource: candidate.source,
            detectedSources: [candidate.source],
            candidates: [candidate],
            warnings: []
        )
    }
}

#if os(macOS)
@MainActor
final class MacSessionImportPerformanceTests: XCTestCase {
    private struct Fixture {
        let existingNames: [String]
        let records: [SessionTransferRecord]
        let candidateIDs: [UUID]
        let identityIDs: [UUID]
        let mappingIDs: [UUID?]

        init(count: Int) {
            existingNames = (0..<32).flatMap { ["Host \($0)", "Host \($0) (2)", "Host \($0) (4)"] }
            records = (0..<count).map { index in
                let base = "Host \(index % 32)"
                let name = index % 11 == 0 ? "\(base) (2)" : (index % 2 == 0 ? base : base.lowercased())
                return SessionTransferRecord(
                    name: " \(name) ", group: " Group \(index % 8) ", host: "import-\(index).example.com",
                    port: 2_200 + index % 100, username: " record-user-\(index % 8) ",
                    authentication: index % 2 == 0 ? .password : .keyThenPassword,
                    notes: "Fixture \(index)", tags: ["tag-\(index % 8)", "shared"],
                    defaultRemotePath: index % 3 == 0 ? " " : " /srv/\(index % 8) "
                )
            }
            candidateIDs = (0..<count).map { _ in UUID() }
            let identities = (0..<min(count, 1_024)).map { _ in UUID() }
            identityIDs = identities + [identities[0]]
            let missingID = UUID()
            mappingIDs = (0..<count).map { index in
                switch index % 4 {
                case 0: nil
                case 1: missingID
                default: identities[(index * 37) % identities.count]
                }
            }
        }

        var bases: [String] { records.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) } }
    }

    private struct PureOutput: Equatable {
        let names: [String]
        let identityOffsets: [Int?]
    }

    private struct ServerOutput: Equatable {
        let name: String
        let host: String
        let port: Int
        let username: String
        let authentication: String
        let privateKeyPath: String
        let group: String
        let tags: String
        let notes: String
        let identityID: UUID?
        let remotePath: String

        init(_ server: ServerRecord) {
            name = server.name; host = server.host; port = server.port; username = server.username
            authentication = server.authenticationRawValue; privateKeyPath = server.privateKeyPath
            group = server.groupName; tags = server.tagsText; notes = server.notes
            identityID = server.identityID; remotePath = server.defaultSFTPPath
        }
    }

    private struct CommitOutput: Equatable {
        let result: SessionImportResult
        let servers: [ServerOutput]
        let groups: [String]
        let tags: [String]
        let passwordWrites: Int
        let credentialsCleared: Bool
    }

    private struct Sample {
        let iteration: Int
        let legacyFirst: Bool
        let legacyMS: Double
        let optimizedMS: Double

        var json: [String: Any] {
            ["iteration": iteration, "legacyFirst": legacyFirst,
             "legacyMilliseconds": legacyMS, "optimizedMilliseconds": optimizedMS]
        }
    }

    func testHostImportPerformanceBenchmark() throws {
        guard ProcessInfo.processInfo.environment["SERVERDASH_RUN_HOST_BENCHMARKS"] == "1" else {
            throw XCTSkip("Enable SERVERDASH_RUN_HOST_BENCHMARKS=1 for the optional Release benchmark")
        }
#if DEBUG
        throw XCTSkip("The host import benchmark requires a Release test host")
#else
        var reports: [[String: Any]] = []
        var gates: [(count: Int, pureReduction: Double, commitMedianChange: Double, commitP95Change: Double)] = []
        for count in [1_000, 10_000] {
            let fixture = Fixture(count: count)
            let bases = fixture.bases
            var pureSamples: [Sample] = []
            var commitSamples: [Sample] = []
            for iteration in -3..<30 {
                let legacyFirst = iteration % 2 == 0
                let firstPure = timed { pure(fixture: fixture, bases: bases, legacy: legacyFirst) }
                let secondPure = timed { pure(fixture: fixture, bases: bases, legacy: !legacyFirst) }
                XCTAssertEqual(firstPure.output, secondPure.output)
                let firstCommit = try measuredCommit(fixture: fixture, legacy: legacyFirst)
                let secondCommit = try measuredCommit(fixture: fixture, legacy: !legacyFirst)
                XCTAssertEqual(firstCommit.output, secondCommit.output)
                XCTAssertEqual(firstCommit.output.result.importedCount, count)
                XCTAssertTrue(firstCommit.output.credentialsCleared)
                XCTAssertTrue(secondCommit.output.credentialsCleared)
                if iteration >= 0 {
                    pureSamples.append(.init(iteration: iteration, legacyFirst: legacyFirst,
                                             legacyMS: legacyFirst ? firstPure.milliseconds : secondPure.milliseconds,
                                             optimizedMS: legacyFirst ? secondPure.milliseconds : firstPure.milliseconds))
                    commitSamples.append(.init(iteration: iteration, legacyFirst: legacyFirst,
                                               legacyMS: legacyFirst ? firstCommit.milliseconds : secondCommit.milliseconds,
                                               optimizedMS: legacyFirst ? secondCommit.milliseconds : firstCommit.milliseconds))
                }
            }
            let pureSummary = summary(pureSamples)
            let commitSummary = summary(commitSamples)
            let pureReduction = 100 * (1 - percentile(pureSamples.map(\.optimizedMS), 0.95) / percentile(pureSamples.map(\.legacyMS), 0.95))
            let commitMedianChange = 100 * (median(commitSamples.map(\.optimizedMS)) / median(commitSamples.map(\.legacyMS)) - 1)
            let commitP95Change = 100 * (percentile(commitSamples.map(\.optimizedMS), 0.95) / percentile(commitSamples.map(\.legacyMS), 0.95) - 1)
            gates.append((count, pureReduction, commitMedianChange, commitP95Change))
            reports.append([
                "candidateCount": count, "nameFamilyCount": 32, "existingServerCount": fixture.existingNames.count,
                "identityCount": fixture.identityIDs.count - 1, "duplicateIdentityReferenceCount": 1,
                "pureComputation": ["summary": pureSummary, "samples": pureSamples.map(\.json)],
                "completeCommit": ["summary": commitSummary, "samples": commitSamples.map(\.json)]
            ])
        }
        let report: [String: Any] = [
            "benchmark": "host-import", "configuration": "Release", "warmupIterations": 3, "sampleIterations": 30,
            "unit": "milliseconds", "percentileMethod": "Nearest rank: ceil(sampleCount * fraction) - 1; P95 is sorted sample 29 of 30",
            "medianMethod": "Mean of the two middle sorted samples", "alternatingOrder": true,
            "pureScope": "Timed name allocator or legacy suffix scan plus UUID index or legacy first-match scan over identical value fixtures. Includes set/index creation and output arrays; excludes fixture preparation and result comparison.",
            "commitScope": "Synchronous MainActor commit call including filtering, model insertion, injected credential writes, current organization catalog inclusion, context.save, and temporary credential cleanup. Fresh in-memory container/context and identical input fields per old/new run; setup, fetch, snapshots, and comparisons excluded. The legacy replay retains the former suffix scan and first-match identity lookup with the same field normalization, credential cleanup, and current organization transaction steps. Generated server UUIDs and creation timestamps are excluded from equality comparisons.",
            "limitations": "No import file parsing, real Keychain I/O, disk-backed store, network, UI layout, cancellation, or complete main-thread trace. Commit duration is this synchronous call's elapsed time; memory is the cumulative XCTest process peak.",
            "environment": ["operatingSystem": ProcessInfo.processInfo.operatingSystemVersionString,
                            "activeProcessorCount": ProcessInfo.processInfo.activeProcessorCount],
            "memory": MacPerformanceResourceMetrics.cumulativeTestHostSnapshot(), "fixtures": reports,
            "targets": ["pureP95ReductionPercentAtLeast": 30, "stableCommitRegressionPercentAtMost": 10,
                        "stableCommitRegressionDefinition": "Both median and P95 elapsed time increase by more than 10%"]
        ]
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("serverdash-host-import-benchmark.json")
        try data.write(to: url, options: .atomic)
        print("HOST_IMPORT_PERFORMANCE_JSON \(String(decoding: data, as: UTF8.self))")
        print("HOST_IMPORT_PERFORMANCE_PATH \(url.path)")
        for gate in gates {
            XCTAssertGreaterThanOrEqual(gate.pureReduction, 30, "Pure P95 target for \(gate.count) hosts")
            XCTAssertFalse(gate.commitMedianChange > 10 && gate.commitP95Change > 10,
                           "Stable commit regression exceeds 10% for \(gate.count) hosts: median \(gate.commitMedianChange)%, P95 \(gate.commitP95Change)%")
        }
#endif
    }

    private func pure(fixture: Fixture, bases: [String], legacy: Bool) -> PureOutput {
        if legacy {
            var usedNames = Set(fixture.existingNames.map { $0.lowercased() })
            let names = bases.map { legacySessionImportAllocateName($0, usedNames: &usedNames) }
            let offsets = fixture.mappingIDs.map { id in id.flatMap { fixture.identityIDs.firstIndex(of: $0) } }
            return .init(names: names, identityOffsets: offsets)
        }
        var allocator = SessionImportNameAllocator(existingNames: fixture.existingNames)
        let identities = Dictionary(fixture.identityIDs.enumerated().map { ($0.element, $0.offset) },
                                    uniquingKeysWith: { first, _ in first })
        return .init(names: bases.map { allocator.allocate($0) },
                     identityOffsets: fixture.mappingIDs.map { id in id.flatMap { identities[$0] } })
    }

    private func measuredCommit(fixture: Fixture, legacy: Bool) throws -> (milliseconds: Double, output: CommitOutput) {
        try autoreleasepool {
            let container = try PersistenceController.makeInMemoryContainer()
            let context = ModelContext(container)
            context.autosaveEnabled = false
            let existing = fixture.existingNames.enumerated().map { index, name in
                ServerRecord(name: name, host: "existing-\(index).example.com", username: "root")
            }
            let identities = fixture.identityIDs.dropLast().enumerated().map { index, id in
                IdentityRecord(id: id, name: "Identity \(index)", username: " identity-user-\(index) ",
                               authentication: index % 2 == 0 ? .privateKey : .password)
            }
            existing.forEach { context.insert($0) }
            identities.forEach { context.insert($0) }
            try context.save()
            let candidates = fixture.records.enumerated().map { index, record in
                SessionImportCandidate(id: fixture.candidateIDs[index], record: record, source: .serverDash,
                                       sourcePath: "fixture.json", credential: .init(password: "fixture-secret"))
            }
            let mapping: [UUID: UUID] = Dictionary(uniqueKeysWithValues: fixture.mappingIDs.enumerated().compactMap { index, id in
                id.map { (fixture.candidateIDs[index], $0) }
            })
            let selection = SessionImportSelection(
                preview: .init(requestedSource: .serverDash, detectedSources: [.serverDash], candidates: candidates, warnings: []),
                selectedIDs: Set(fixture.candidateIDs), identityMappingIDs: mapping
            )
            var writes = 0
            let store = SessionImportCredentialStore(savePassword: { _, _ in writes += 1 }, deletePassword: { _ in })
            let identityInputs = identities + [identities[0]]
            let measured = try timed {
                if legacy {
                    return try legacyCommit(selection, existingServers: existing, existingIdentities: identityInputs,
                                            credentialStore: store, context: context)
                }
                return try SessionImportCommitter.commit(selection, importPlaintextPasswords: true,
                                                         existingServers: existing, existingIdentities: identityInputs,
                                                         credentialStore: store, context: context)
            }
            let servers = try context.fetch(FetchDescriptor<ServerRecord>()).filter { $0.host.hasPrefix("import-") }
                .sorted { $0.host < $1.host }.map { ServerOutput($0) }
            let groups = try context.fetch(FetchDescriptor<MachineGroupRecord>()).map(\.name).sorted()
            let tags = try context.fetch(FetchDescriptor<MachineTagRecord>()).map(\.name).sorted()
            return (measured.milliseconds, .init(result: measured.output, servers: servers, groups: groups, tags: tags,
                                                 passwordWrites: writes, credentialsCleared: candidates.allSatisfy { $0.credential?.password() == nil }))
        }
    }

    private func legacyCommit(
        _ selection: SessionImportSelection,
        existingServers: [ServerRecord],
        existingIdentities: [IdentityRecord],
        credentialStore: SessionImportCredentialStore,
        context: ModelContext
    ) throws -> SessionImportResult {
        defer { selection.preview.candidates.forEach { $0.credential?.clear() } }
        let candidates = selection.preview.candidates.filter { candidate in
            selection.selectedIDs.contains(candidate.id) && candidate.isValid
                && (!candidate.isDuplicate || selection.duplicateOverrideIDs.contains(candidate.id))
        }
        guard !candidates.isEmpty else { throw SessionMigrationError.noSelection }
        var usedNames = Set(existingServers.map { $0.displayName.lowercased() })
        var inserted: [ServerRecord] = []
        var passwordIDs: [UUID] = []
        do {
            for candidate in candidates {
                let record = candidate.record
                let id = UUID()
                let mappedIdentity = selection.identityMappingIDs[candidate.id].flatMap { identityID in
                    existingIdentities.first(where: { $0.id == identityID })
                }
                let baseName = record.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? record.host : record.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let name = legacySessionImportAllocateName(baseName, usedNames: &usedNames)
                let keyPath: String
                if let value = SessionTransferSecurity.externalPrivateKeyPath(record.externalPrivateKeyPath),
                   FileManager.default.isReadableFile(atPath: NSString(string: value).expandingTildeInPath) {
                    keyPath = value
                } else { keyPath = "" }
                let group = record.group?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let remotePath = record.defaultRemotePath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let server = ServerRecord(
                    id: id, name: name, host: record.host.trimmingCharacters(in: .whitespacesAndNewlines), port: record.port,
                    username: mappedIdentity?.username.trimmingCharacters(in: .whitespacesAndNewlines)
                        ?? record.username.trimmingCharacters(in: .whitespacesAndNewlines),
                    authentication: mappedIdentity?.authentication ?? record.authentication.authenticationMethod,
                    privateKeyPath: mappedIdentity == nil ? keyPath : "", groupName: group.isEmpty ? "默认分组" : group,
                    tagsText: record.tags.joined(separator: ", "), notes: record.notes ?? "", identityID: mappedIdentity?.id,
                    defaultSFTPPath: remotePath.isEmpty ? "." : remotePath
                )
                context.insert(server)
                inserted.append(server)
                if mappedIdentity == nil, let password = candidate.credential?.password() {
                    try credentialStore.savePassword(password, id)
                    passwordIDs.append(id)
                }
            }
            try MachineOrganization.include(names: inserted.map(\.groupName), tags: inserted.flatMap(\.tags), context: context)
            try context.save()
        } catch {
            context.rollback()
            var cleanupFailed = false
            for id in passwordIDs {
                do { try credentialStore.deletePassword(id) }
                catch { cleanupFailed = true }
            }
            if cleanupFailed { throw SessionMigrationError.credentialCleanupFailed }
            throw error
        }
        return .init(importedCount: inserted.count, skippedCount: selection.preview.candidates.count - inserted.count,
                     passwordCount: passwordIDs.count)
    }

    private func timed<T>(_ operation: () throws -> T) rethrows -> (milliseconds: Double, output: T) {
        let started = DispatchTime.now().uptimeNanoseconds
        let output = try operation()
        return (Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000, output)
    }

    private func percentile(_ values: [Double], _ fraction: Double) -> Double {
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, max(0, Int(ceil(Double(sorted.count) * fraction)) - 1))]
    }

    private func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }

    private func summary(_ samples: [Sample]) -> [String: Double] {
        let legacy = samples.map(\.legacyMS), optimized = samples.map(\.optimizedMS)
        let legacyP95 = percentile(legacy, 0.95), optimizedP95 = percentile(optimized, 0.95)
        let legacyMedian = median(legacy), optimizedMedian = median(optimized)
        return ["legacyMedianMilliseconds": legacyMedian, "optimizedMedianMilliseconds": optimizedMedian,
                "legacyP95Milliseconds": legacyP95, "optimizedP95Milliseconds": optimizedP95,
                "medianChangePercent": 100 * (optimizedMedian / legacyMedian - 1),
                "p95ChangePercent": 100 * (optimizedP95 / legacyP95 - 1)]
    }
}
#endif
