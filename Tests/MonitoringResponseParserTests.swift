import XCTest
@testable import ServerDash

final class MonitoringResponseParserTests: XCTestCase {
    func testNumberFormattingSafelyHandlesUnrepresentableSamples() {
        for value in [Double.nan, .infinity, -.infinity, Double(Int64.max), .greatestFiniteMagnitude] {
            XCTAssertEqual(DisplayFormat.percent(value), "—")
            XCTAssertEqual(DisplayFormat.bytes(value), "—")
        }
        XCTAssertNotEqual(DisplayFormat.bytes(Double(Int64.max).nextDown), "—")
        XCTAssertEqual(DisplayFormat.bytes(-1), DisplayFormat.bytes(0))
        XCTAssertEqual(DisplayFormat.bytes(1024.8), DisplayFormat.bytes(1024))
        XCTAssertEqual(DisplayFormat.percent(82.5), "\(DisplayFormat.integer(83))%")
    }

    func testInvalidOptionalHistoryNumbersCannotTrapOrDiscardOtherEntries() throws {
        let vnStat = """
        {"interfaces":[{"traffic":{"day":[
          {"date":{"year":"NaN"},"rx":10,"tx":30},
          {"date":{"year":"9223372036854775808"},"rx":10,"tx":30},
          {"timestamp":1720000000,"rx":"inf","tx":30},
          {"timestamp":1720000000,"rx":15,"tx":25}
        ]}}]}
        """
        let geo = #"{"ip":"192.0.2.20","loc":"NaN,1.0"}"#
        let snapshot = try MonitoringResponseParser.parse("""
        mem_total_kb=1024
        vnstat_available=1
        vnstat_json=\(Data(vnStat.utf8).base64EncodedString())
        geo_json=\(Data(geo.utf8).base64EncodedString())
        """)
        XCTAssertEqual(snapshot.vnStatHistory.filter { $0.period == .daily }.map(\.totalBytes), [40])
        XCTAssertEqual(snapshot.vnStatHistory.filter { $0.period == .weekly }.map(\.totalBytes), [40])
        XCTAssertNil(snapshot.geoLocation?.latitude)
        XCTAssertNil(snapshot.geoLocation?.longitude)
    }

    func testRejectsUnsafeNumericMetricsWithoutRequiringOptionalSensors() throws {
        let valid = "mem_total_kb=1024\n"
        for line in [
            "cpu=NaN", "cpu=inf", "cpu=-inf", "cpu=1e300", "cpu=bad", "cpu=",
            "cpu_user=NaN", "cpu_temp=inf", "load1=NaN", "load5=bad", "load15=inf",
            "mem_free_kb=NaN", "mem_available_kb=inf", "swap_total_kb=9007199254740992",
            "disk_total=9223372036854775808", "disk_used=NaN", "net_rx=inf", "net_tx=bad",
            "proc=1|example|inf|1", "proc=1|user|example|12|NaN|1|test",
            "core=0|0|NaN|0|0|0", "iface=eth0|NaN|0", "fs=disk|ext4|0|inf|/",
            "diskio=disk|0|0|0|0|NaN|0|0|0", "gpu=0|id|name|0|0|1e300|0|0|0|0",
            "gproc=id|1|example|inf", "cores=NaN", "socket_total=inf",
            "file_handles_used=9223372036854775808", "disk_used=1\ndisk_total=1e-300",
            "mem_cached_kb=9007199254740991\nmem_buffers_kb=1"
        ] {
            XCTAssertThrowsError(try MonitoringResponseParser.parse(valid + line), line) { error in
                guard case MonitoringError.invalidResponse = error else {
                    return XCTFail("Malformed metrics must use the compatibility fallback.")
                }
            }
        }
        let compatible = try MonitoringResponseParser.parse(valid + """
        cpu_temp=
        mem_available_kb=
        disk_total=
        gpu=0|id|name|0|0|2048|N/A|-5|[Not Supported]|[N/A]
        proc=1|example|261.5|10
        """)
        XCTAssertEqual(compatible.cpuUsage, 0)
        XCTAssertNil(compatible.cpuTemperatureCelsius)
        XCTAssertNil(compatible.gpus.first?.fanPercent)
        XCTAssertEqual(compatible.gpus.first?.temperatureCelsius, -5)
        XCTAssertNil(compatible.gpus.first?.powerWatts)
        XCTAssertNil(compatible.gpus.first?.powerLimitWatts)
        XCTAssertEqual(compatible.processes.first?.cpu, 261.5)
    }

    func testCollectorChecksByteBoundaryAndNonfiniteCPUOnAllCommandPaths() async throws {
        let valid = "mem_total_kb=9007199254740991\n"
        let fallback = "serverdash_protocol=1\n"
        for invalid in ["mem_total_kb=9007199254740992\n", "mem_total_kb=1024\ncpu=NaN\n"] {
            let id = UUID()
            let script = CollectorReplies([valid, invalid, fallback + invalid, fallback + invalid, fallback + valid])
            let primary = try await SSHMonitoringService.collect(serverID: id) { try await script.next($0) }
            XCTAssertEqual(primary.memoryTotalBytes, Double(Int64.max).nextDown)
            XCTAssertEqual(primary.cpuUsage, 0)
            for _ in 0..<2 {
                do {
                    _ = try await SSHMonitoringService.collect(serverID: id) { try await script.next($0) }
                    XCTFail("An unsafe sample must fail on the initial and cached fallback.")
                } catch MonitoringError.invalidResponse {}
            }
            let recovered = try await SSHMonitoringService.collect(serverID: id) { try await script.next($0) }
            XCTAssertEqual(recovered.memoryTotalBytes, Double(Int64.max).nextDown)
            XCTAssertEqual(recovered.cpuUsage, 0)
            let calls = await script.commands
            XCTAssertEqual(calls, [.primary, .primary, .fallback, .fallback, .fallback])
        }
    }

    func testRejectsInvalidRequiredMemoryInBothCollectorPayloads() {
        for total in ["", "  ", "bad", "0", "-1", "NaN", "inf", "-inf", "1e308"] {
            for prefix in ["cpu=12\n", "serverdash_protocol=1\n"] {
                let output = "\(prefix)mem_total_kb=\(total)\nmem_available_kb=512\n"
                XCTAssertThrowsError(try MonitoringResponseParser.parse(output), "Invalid total: \(total)") { error in
                    guard case MonitoringError.invalidResponse = error else {
                        return XCTFail("An invalid total must trigger the existing compatibility fallback.")
                    }
                }
            }
        }
    }

    func testCollectorVerifiesBothInitialAndCachedFallbackWithoutRequiringCPU() async throws {
        let id = UUID()
        let script = CollectorReplies([
            "cpu=12\nmem_total_kb=bad\n",
            "serverdash_protocol=1\nmem_total_kb=1024\n",
            "serverdash_protocol=1\nmem_total_kb=0\n"
        ])
        let sample = try await SSHMonitoringService.collect(serverID: id) { try await script.next($0) }
        XCTAssertEqual(sample.memoryTotalBytes, 1_048_576)
        XCTAssertEqual(sample.cpuUsage, 0)
        do {
            _ = try await SSHMonitoringService.collect(serverID: id) { try await script.next($0) }
            XCTFail("The cached compatibility path must also reject a zero total.")
        } catch MonitoringError.invalidResponse {}
        let calls = await script.commands
        XCTAssertEqual(calls, [.primary, .fallback, .fallback])
    }

    #if DEBUG
    @MainActor
    func testUnsafeCollectorRepliesPreserveLastSampleHistoryAndProtectionAndFailRetry() async throws {
        let app = AppState(
            trustCoordinator: HostTrustCoordinator(
                inspector: { _, _ in XCTFail("Unexpected host probe"); throw CancellationError() },
                truster: { _, _ in XCTFail("Unexpected trust write") }
            ),
            monitoringClock: SystemMonitoringClock(),
            terminalRegistry: TerminalSessionRegistry(attachProcess: false),
            fileServicesEnabled: false, initialRefreshInterval: 0, observeNetwork: false
        )
        defer { _ = app.beginShutdownStateTransition() }
        let held = ServerRecord(name: "Held", host: "held.example.test", username: "test")
        let retry = ServerRecord(name: "Retry", host: "retry.example.test", username: "test")
        let hosts = [held, retry]
        for host in hosts { app.initializeRuntime(for: host, synchronizeMonitoring: false) }
        await app.reconcileMonitoringMembership()
        app.testMonitoringCollector = { _, _, _ in
            try MonitoringResponseParser.parse("mem_total_kb=1024\ncpu=17")
        }
        await app.refreshAll(hosts)
        let samples = hosts.map { app.snapshot(for: $0) }
        let histories = hosts.map { app.history(for: $0) }
        let connected = hosts.map(\.lastConnectedAt)
        XCTAssertEqual(samples.map(\.cpuUsage), [17, 17])
        XCTAssertEqual(histories.map(\.count), [1, 1])
        app.testMonitoringCollector = { id, _, _ in
            throw id == held.id ? ConnectionError.authenticationFailed : ConnectionError.timeout
        }
        await app.refreshAll(hosts)
        XCTAssertEqual(app.attentionClock.attention(for: held.id), .failed(.authentication))
        let overflow = "mem_total_kb=9007199254740992\n"
        let notANumber = "mem_total_kb=1024\ncpu=NaN\n"
        let fallback = "serverdash_protocol=1\n"
        let script = CollectorReplies([
            overflow, fallback + notANumber, notANumber, fallback + overflow,
            fallback + "mem_total_kb=2048\n"
        ])
        app.testMonitoringCollector = { id, _, _ in
            try await SSHMonitoringService.collect(serverID: id) { try await script.next($0) }
        }
        await app.refresh(held)
        let generation = try XCTUnwrap(app.monitoringGeneration(for: retry))
        let outcomes = await app.retryMonitoring(batch: .init(serverIDs: [retry.id], generations: [retry.id: generation]))
        XCTAssertEqual(outcomes, [retry.id: .failure(.invalidResponse)])
        XCTAssertEqual(app.attentionClock.attention(for: held.id), .failed(.authentication))
        XCTAssertEqual(app.attentionClock.attention(for: retry.id), .failed(.invalidResponse))
        for (index, host) in hosts.enumerated() {
            XCTAssertEqual(app.snapshot(for: host), samples[index])
            XCTAssertEqual(app.history(for: host), histories[index])
            XCTAssertEqual(host.lastSuccessfulMonitorAt, samples[index].capturedAt)
            XCTAssertEqual(host.lastConnectedAt, connected[index])
        }
        await app.refresh(held)
        XCTAssertEqual(app.status(for: held), .online)
        XCTAssertEqual(app.snapshot(for: held).memoryTotalBytes, 2_097_152)
        XCTAssertEqual(app.history(for: held).count, 2)
        let calls = await script.commands
        XCTAssertEqual(calls, [.primary, .fallback, .primary, .fallback, .fallback])
    }

    @MainActor
    func testInvalidCollectorPairCannotRecoverProtectionOrProduceASuccessfulRetryReceipt() async throws {
        let app = AppState(
            trustCoordinator: HostTrustCoordinator(
                inspector: { _, _ in XCTFail("Unexpected host probe"); throw CancellationError() },
                truster: { _, _ in XCTFail("Unexpected trust write") }
            ),
            monitoringClock: SystemMonitoringClock(),
            terminalRegistry: TerminalSessionRegistry(attachProcess: false),
            fileServicesEnabled: false, initialRefreshInterval: 0, observeNetwork: false
        )
        defer { _ = app.beginShutdownStateTransition() }
        let held = ServerRecord(name: "Held", host: "held.example.test", username: "test")
        let retry = ServerRecord(name: "Retry", host: "retry.example.test", username: "test")
        let hosts = [held, retry]
        for host in hosts { app.initializeRuntime(for: host, synchronizeMonitoring: false) }
        await app.reconcileMonitoringMembership()
        app.testMonitoringCollector = { id, _, _ in
            throw id == held.id ? ConnectionError.authenticationFailed : ConnectionError.timeout
        }
        await app.refreshAll(hosts)
        XCTAssertEqual(app.attentionClock.attention(for: held.id), .failed(.authentication))
        let invalid = ["mem_total_kb=bad\n", "serverdash_protocol=1\nmem_total_kb=0\n"]
        let script = CollectorReplies(invalid + invalid)
        app.testMonitoringCollector = { id, _, _ in
            try await SSHMonitoringService.collect(serverID: id) { try await script.next($0) }
        }
        await app.refresh(held)
        XCTAssertEqual(app.attentionClock.attention(for: held.id), .failed(.authentication))
        let generation = try XCTUnwrap(app.monitoringGeneration(for: retry))
        let outcomes = await app.retryMonitoring(batch: .init(serverIDs: [retry.id], generations: [retry.id: generation]))
        XCTAssertEqual(outcomes, [retry.id: .failure(.invalidResponse)])
        let calls = await script.commands
        XCTAssertEqual(calls, [.primary, .fallback, .primary, .fallback])
        for host in hosts {
            XCTAssertFalse(app.runtime(for: host).renderState.hasSnapshot)
            XCTAssertNil(host.lastSuccessfulMonitorAt)
            XCTAssertNil(host.lastConnectedAt)
        }
    }
    #endif

    func testParsesLinuxMonitoringPayload() throws {
        let payload = """
        cpu=17.50
        cores=8
        load1=1.70
        load5=1.60
        load15=1.50
        mem_total_kb=16777216
        mem_available_kb=8388608
        swap_total_kb=2097152
        swap_free_kb=1048576
        disk_used=48318382080
        disk_total=493921239040
        net_rx=1200000
        net_tx=240000
        uptime=6 days, 2 hours
        distro=Ubuntu 24.04 LTS
        kernel=Linux 6.8.0
        users=2
        processes=168
        proc=918|nginx|2.8|0.7
        """

        let snapshot = try MonitoringResponseParser.parse(payload)

        XCTAssertEqual(snapshot.cpuUsage, 17.5)
        XCTAssertEqual(snapshot.coreCount, 8)
        XCTAssertEqual(snapshot.memoryUsage, 50, accuracy: 0.01)
        XCTAssertEqual(snapshot.swapUsage, 50, accuracy: 0.01)
        XCTAssertEqual(snapshot.loggedInUsers, 2)
        XCTAssertEqual(snapshot.processCount, 168)
        XCTAssertEqual(snapshot.topProcesses.first?.name, "nginx")
    }

    func testRejectsIncompletePayload() {
        XCTAssertThrowsError(try MonitoringResponseParser.parse("kernel=Linux"))
    }

    func testAcceptsPayloadWhenOptionalCPUSampleIsUnavailable() throws {
        let snapshot = try MonitoringResponseParser.parse("mem_total_kb=1024")

        XCTAssertEqual(snapshot.cpuUsage, 0)
        XCTAssertEqual(snapshot.memoryTotalBytes, 1024 * 1024)
    }

    func testParsesExtendedMonitoringPayload() throws {
        let vnStatJSON = """
        {
          "interfaces": [{
            "name": "eth0",
            "traffic": {
              "hour": [{
                "date": {"year": 2026, "month": 8, "day": 24},
                "time": {"hour": 9, "minute": 0},
                "rx": 1200,
                "tx": 300
              }],
              "day": [{
                "date": {"year": 2026, "month": 8, "day": 24},
                "rx": 12000,
                "tx": 3000
              }],
              "month": [],
              "year": []
            }
          }]
        }
        """
        let geoJSON = """
        {
          "ip": "203.0.113.10",
          "city": "Singapore",
          "region": "Singapore",
          "country": "SG",
          "org": "AS64500 Example",
          "loc": "1.2903,103.8519"
        }
        """
        let payload = """
        cpu=42.5
        cores=2
        cpu_model=Example CPU
        cpu_temp=55.5
        core=0|20|10|1|2|3
        core=1|30|11|0|1|0
        load1=1.1
        load5=0.8
        load15=0.5
        mem_total_kb=1000
        mem_available_kb=500
        mem_free_kb=100
        mem_cached_kb=200
        mem_buffers_kb=50
        swap_total_kb=200
        swap_free_kb=150
        disk_used=400
        disk_total=1000
        iface=eth0|10000|20000
        active_iface=eth0
        net_rx=10000
        net_tx=20000
        fs=/dev/vda1|ext4|400|1000|/
        diskio=vda|1024|2048|3|4|1.2|1.5|100000|200000
        uptime=2 days
        distro=Example Linux
        kernel=Linux 6.8
        users=1
        processes=24
        proc=12|root|exampled|8.5|1.2|4|/usr/bin/exampled --serve
        gpu_driver=555.1
        cuda_version=12.5
        gpu=0|GPU-123|Example GPU|75|1024|8192|40|62|120|250
        gproc=GPU-123|99|python|512
        docker_available=1
        docker_version=27.0
        dcont=abcdef|web|nginx:latest|running|Up 2 hours
        vnstat_available=1
        vnstat_source=vnstat
        vnstat_json=\(Data(vnStatJSON.utf8).base64EncodedString())
        geo_json=\(Data(geoJSON.utf8).base64EncodedString())
        """

        let snapshot = try MonitoringResponseParser.parse(payload)

        XCTAssertEqual(snapshot.cpuModel, "Example CPU")
        XCTAssertEqual(snapshot.cpuTemperatureCelsius, 55.5)
        XCTAssertEqual(snapshot.cpuCores.count, 2)
        XCTAssertEqual(snapshot.cpuCores[0].usage, 36, accuracy: 0.01)
        XCTAssertEqual(snapshot.memoryUsedBytes, 650 * 1024)
        XCTAssertEqual(snapshot.memoryCachedBytes, 250 * 1024)
        XCTAssertEqual(snapshot.activeNetworkInterface, "eth0")
        XCTAssertTrue(snapshot.networkInterfaces[0].isActive)
        XCTAssertEqual(snapshot.filesystems.first?.mountPoint, "/")
        XCTAssertEqual(snapshot.diskIO.first?.readIOPS, 3)
        XCTAssertEqual(snapshot.processes.first?.user, "root")
        XCTAssertEqual(snapshot.processes.first?.threadCount, 4)
        XCTAssertEqual(snapshot.gpus.first?.uuid, "GPU-123")
        XCTAssertEqual(snapshot.gpuProcesses.first?.pid, 99)
        XCTAssertTrue(snapshot.dockerAvailable)
        XCTAssertEqual(snapshot.dockerContainers.first?.name, "web")
        XCTAssertEqual(snapshot.vnStatHistory.filter { $0.period == .hourly }.count, 1)
        XCTAssertEqual(snapshot.vnStatHistory.filter { $0.period == .weekly }.count, 1)
        XCTAssertEqual(snapshot.geoLocation?.country, "SG")
        XCTAssertEqual(snapshot.geoLocation?.latitude ?? 0, 1.2903, accuracy: 0.0001)
    }

    func testMarksEmptyVnStatDatabaseAsCollecting() throws {
        let json = """
        {"interfaces":[{"traffic":{"hour":[],"day":[],"month":[],"year":[]}}]}
        """
        let payload = """
        cpu=1
        mem_total_kb=100
        vnstat_available=1
        vnstat_json=\(Data(json.utf8).base64EncodedString())
        """

        let snapshot = try MonitoringResponseParser.parse(payload)

        XCTAssertTrue(snapshot.vnStatAvailable)
        XCTAssertTrue(snapshot.vnStatCollecting)
    }

    func testPrimaryProcessFormatterKeepsSpacedNamesAndUsersOutOfMetrics() async throws {
        let lines = try formatProcesses(SSHMonitoringService.remoteCommand, [
            processFields(130, "服务 | 99a", cpu: "261.5", user: "ops 组|A", arguments: "/bin/工具 --msg 99a|1"),
            processFields(125, "worker 99a", cpu: "12.5"),
            processFields(126, "nginx", cpu: "2.0", arguments: "nginx --port 443"),
            processFields(7, "worker 7 1.5", cpu: "1.5", user: "ops 7 1.5", arguments: "7 1.5 4.5 8"),
            processFields(1, "1 0.0 4.5 8", cpu: "0.0", user: "1 0.0 4.5 8", arguments: "1 0.0 4.5 8")
        ])
        XCTAssertEqual(lines, """
        proc=130|ops 组/A|服务 / 99a|261.5|4.5|8|/bin/工具 --msg 99a/1
        proc=125|app|worker 99a|12.5|4.5|8|/bin/demo
        proc=126|app|nginx|2.0|4.5|8|nginx --port 443
        proc=7|ops 7 1.5|worker 7 1.5|1.5|4.5|8|7 1.5 4.5 8
        proc=1|1 0.0 4.5 8|1 0.0 4.5 8|0.0|4.5|8|1 0.0 4.5 8

        """)
        let id = UUID()
        let primary = "mem_total_kb=1024\ncpu=12\n" + lines
        let script = CollectorReplies([primary, primary])
        for _ in 0..<2 {
            let sample = try await SSHMonitoringService.collect(serverID: id) { try await script.next($0) }
            XCTAssertEqual(sample.processes.map(\.name), ["服务 / 99a", "worker 99a", "nginx", "worker 7 1.5", "1 0.0 4.5 8"])
            XCTAssertEqual(sample.processes.map(\.cpu), [261.5, 12.5, 2, 1.5, 0])
            XCTAssertEqual(sample.processes.map(\.memory), [4.5, 4.5, 4.5, 4.5, 4.5])
            XCTAssertEqual(sample.processes.map(\.threadCount), [8, 8, 8, 8, 8])
            XCTAssertEqual(sample.processes.first?.user, "ops 组/A")
            XCTAssertEqual(sample.processes.first?.arguments, "/bin/工具 --msg 99a/1")
        }
        let calls = await script.commands
        XCTAssertEqual(calls, [.primary, .primary])
    }

    func testFallbackProcessFormatterSortsByCPUOnFirstAndCachedUse() async throws {
        var rows = (4...9).map { processFields($0, "ordinary", cpu: "\($0).0") }
        rows.append(processFields(125, "worker 99a", cpu: "12.5"))
        rows.append(processFields(126, "worker 9999", cpu: "0.5"))
        rows.append(processFields(130, "服务 | 99a", cpu: "261.5"))
        let lines = try formatProcesses(SSHMonitoringService.fallbackRemoteCommand, rows)
        XCTAssertEqual(lines, """
        proc=130|服务 / 99a|261.5|4.5
        proc=125|worker 99a|12.5|4.5
        proc=9|ordinary|9.0|4.5
        proc=8|ordinary|8.0|4.5
        proc=7|ordinary|7.0|4.5

        """)
        let fallback = "serverdash_protocol=1\nmem_total_kb=1024\ncpu=12\n" + lines
        let id = UUID()
        let script = CollectorReplies(["mem_total_kb=bad\n", fallback, fallback])
        for _ in 0..<2 {
            let sample = try await SSHMonitoringService.collect(serverID: id) { try await script.next($0) }
            XCTAssertEqual(sample.processes.map(\.pid), [130, 125, 9, 8, 7])
            XCTAssertEqual(sample.processes.map(\.cpu), [261.5, 12.5, 9, 8, 7])
            XCTAssertEqual(sample.processes.first?.name, "服务 / 99a")
            XCTAssertEqual(sample.processes.first?.memory, 4.5)
        }
        let calls = await script.commands
        XCTAssertEqual(calls, [.primary, .fallback, .fallback])
    }

    func testProcessFormattersPreserveInvalidNumericFieldsForRejection() throws {
        for command in [SSHMonitoringService.remoteCommand, SSHMonitoringService.fallbackRemoteCommand] {
            for value in ["99a", "NaN", "inf", "-inf", "1e30"] {
                let lines = try formatProcesses(command, [processFields(125, "worker 12", cpu: value)])
                XCTAssertThrowsError(try MonitoringResponseParser.parse("mem_total_kb=1024\ncpu=12\n" + lines)) {
                    guard case MonitoringError.invalidResponse = $0 else { return XCTFail("Expected invalid response") }
                }
            }
        }
    }

    private func processFields(
        _ pid: Int, _ name: String, cpu: String, user: String = "app", arguments: String = "/bin/demo"
    ) -> [String: String] {
        ["pid": String(pid), "user": user, "comm": name, "%cpu": cpu, "%mem": "4.5", "nlwp": "8", "args": arguments]
    }

    /// Project synthetic records in the collector's own column order. Execute
    /// only the sort/awk pipeline after the pipe, never ps or the full script.
    private func formatProcesses(_ command: String, _ rows: [[String: String]]) throws -> String {
        let start = try XCTUnwrap(command.range(of: "ps -eo ")).upperBound
        let end = try XCTUnwrap(command[start...].firstIndex(of: " "))
        let columns = command[start..<end].split(separator: ",").map { String($0.dropLast()) }
        let input = try rows.map { row in
            try columns.map { try XCTUnwrap(row[$0]) }.joined(separator: "  ")
        }.joined(separator: "\n") + "\n"
        let pipe = try XCTUnwrap(command[end...].range(of: " 2>/dev/null | ")).upperBound
        let last = try XCTUnwrap(command[pipe...].range(of: "}\"\n")).upperBound
        let pipeline = String(command[pipe..<last])
        guard pipeline.hasPrefix("awk ") || pipeline.hasPrefix("sort ") else {
            throw MonitoringError.commandFailed("Missing process formatter")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", pipeline]
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        try process.run()
        stdin.fileHandleForWriting.write(Data(input.utf8))
        stdin.fileHandleForWriting.closeFile()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return String(decoding: output, as: UTF8.self)
    }

    func testRemoteCollectorHasValidShellSyntax() throws {
        for command in [
            SSHMonitoringService.remoteCommand,
            SSHMonitoringService.fallbackRemoteCommand
        ] {
            let prefix = "sh -lc '\n"
            let suffix = "\n'"
            XCTAssertTrue(command.hasPrefix(prefix))
            XCTAssertTrue(command.hasSuffix(suffix))
            let script = String(command.dropFirst(prefix.count).dropLast(suffix.count))

            let process = Process()
            let errorPipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-n", "-c", script]
            process.standardError = errorPipe
            try process.run()
            process.waitUntilExit()

            let error = String(
                decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(),
                as: UTF8.self
            )
            XCTAssertEqual(process.terminationStatus, 0, error)
        }
    }

    func testEmbeddedCPUAwkProgramProducesOverallAndCoreMetrics() throws {
        let command = SSHMonitoringService.remoteCommand
        let marker = "cpu_metrics=$(awk \""
        let suffix = "\" \"$cpu_a\" \"$cpu_b\")"
        guard let start = command.range(of: marker),
              let end = command.range(
                of: suffix,
                range: start.upperBound..<command.endIndex
              ) else {
            return XCTFail("CPU awk collector was not found")
        }
        let escapedProgram = String(command[start.upperBound..<end.lowerBound])
        let program = escapedProgram
            .replacingOccurrences(of: "\\$", with: "$")
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("first")
        let second = directory.appendingPathComponent("second")
        try """
        cpu 100 20 30 1000 5 1 2 0 0 0
        cpu0 50 10 15 500 2 1 1 0 0 0
        """.write(to: first, atomically: true, encoding: .utf8)
        try """
        cpu 130 22 45 1060 7 2 4 1 0 0
        cpu0 65 11 22 530 3 2 2 1 0 0
        """.write(to: second, atomically: true, encoding: .utf8)

        let process = Process()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/awk")
        process.arguments = [program, first.path, second.path]
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        try process.run()
        process.waitUntilExit()
        let output = String(
            decoding: outputPipe.fileHandleForReading.readDataToEndOfFile(),
            as: UTF8.self
        )
        let error = String(
            decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(),
            as: UTF8.self
        )

        XCTAssertEqual(process.terminationStatus, 0, error)
        XCTAssertTrue(output.contains("cpu="), output)
        XCTAssertTrue(output.contains("core=0|"), output)
    }
}

private actor CollectorReplies {
    enum Command { case primary, fallback }
    private(set) var commands: [Command] = []
    private var outputs: [String]

    init(_ outputs: [String]) { self.outputs = outputs }

    func next(_ command: String) throws -> String {
        guard !outputs.isEmpty else { throw MonitoringError.commandFailed("Unexpected extra command") }
        switch command {
        case SSHMonitoringService.remoteCommand: commands.append(.primary)
        case SSHMonitoringService.fallbackRemoteCommand: commands.append(.fallback)
        default: throw MonitoringError.commandFailed("Unexpected collector command")
        }
        return outputs.removeFirst()
    }
}
