import XCTest
@testable import ServerDash

@MainActor
final class DashboardRetryDetailsTests: XCTestCase {
    private let startedAt = Date(timeIntervalSince1970: 100_000)

    private func server(_ name: String = "网关", host: String = "192.0.2.7") -> ServerRecord {
        ServerRecord(name: name, host: host, username: "fixture")
    }

    private func scope(_ servers: [ServerRecord]) -> DashboardAttentionScope {
        DashboardAttentionScope(
            inputs: servers.map { DashboardServerMetadataInput(server: $0) },
            indices: Array(servers.indices)
        )
    }

    private func record(
        _ server: ServerRecord, outcome: DashboardRetryOutcome = .success
    ) throws -> DashboardRetryState.Record {
        var state = DashboardRetryState()
        let selection = scope([server]).resolve(
            monitoring: "attention", attentionIDs: [server.id], retryableIDs: [server.id], busyIDs: []
        )
        let batch = try XCTUnwrap(state.begin(selection, suspended: false, now: startedAt) { _ in
            DashboardRetryTarget(name: server.name, host: server.host, generation: 17, attention: .stale)
        })
        state.finish(batch, outcomes: [server.id: outcome])
        return try XCTUnwrap(state.latest)
    }

    func testClickCapturesLiveProblemsAfterThrottledDisplayAndKeepsOriginalFourRows() throws {
        let servers = [server("网关 A"), server("网关 B"), server("数据库 C"), server("缓存 D"), server("已恢复")]
        let ids = servers.map(\.id)
        let clock = MonitoringAttentionClock(clock: ManualMonitoringClock(now: startedAt))
        defer { clock.stop() }
        clock.configure(
            targets: ids.map { MonitoringScheduleTarget(serverID: $0, enabled: true) },
            interval: 0, states: [:]
        )
        let scope = scope(servers)
        var failure = ServerRenderState()
        failure.monitoringFailure = .network
        clock.update(serverID: ids[4], state: failure)
        XCTAssertEqual(scope.selection(monitoring: "attention", clock: clock).retryIDs, [ids[4]])

        // All updates below fit into one UI throttle interval. The button must
        // freeze current membership without waiting for the next grid render.
        clock.update(serverID: ids[4], state: ServerRenderState())
        clock.update(serverID: ids[0], state: failure)
        clock.update(serverID: ids[1], state: failure)
        failure.monitoringFailure = .authentication
        clock.update(serverID: ids[2], state: failure)
        failure.monitoringFailure = .hostKeyChanged
        clock.update(serverID: ids[3], state: failure)

        var state = DashboardRetryState()
        let batch = try XCTUnwrap(state.begin(
            scope: scope, monitoring: "attention", servers: servers.reversed(), clock: clock, now: startedAt,
            generation: { _ in 17 }
        ))
        XCTAssertEqual(batch.serverIDs, Array(ids.prefix(2)))
        XCTAssertEqual(state.latest?.resultText, "重试中")
        XCTAssertEqual(state.latest?.rows.map(\.statusText), ["重试中", "重试中", "跳过", "跳过"])
        clock.remove(serverID: ids[0])
        clock.remove(serverID: ids[1])
        state.finish(batch, outcomes: [ids[0]: .success, ids[1]: .success])
        state.dismissSummary()
        XCTAssertNil(state.summary)
        let record = try XCTUnwrap(state.latest)
        XCTAssertEqual(record.rows.map(\.id), Array(ids.prefix(4)))
        XCTAssertEqual(record.scopeText, "操作时间 \(startedAt.formatted(date: .numeric, time: .standard)) · 原范围 4 台")
        XCTAssertEqual(record.resultText, "成功 2 台 · 未成功 0 台 · 跳过 2 台")
        let rows = zip(record.rows, servers).map { row, server in
            DashboardRetryRowPresentation(row: row, server: server, generation: 17, hideIPInformation: true)
        }
        XCTAssertEqual(rows.map(\.name), ["网关 A", "网关 B", "数据库 C", "缓存 D"])
        XCTAssertEqual(rows.map(\.reason), ["收到有效新样本", "收到有效新样本", "认证失败", "主机指纹已变化"])
        XCTAssertEqual(rows[0].actions, [.detail, .history])
        XCTAssertEqual(rows[2].actions, [.credentials, .detail, .history])
        XCTAssertEqual(rows[3].actions, [.trustedHosts, .detail, .history])
        XCTAssertEqual(rows[3].accessibilityLabel, "缓存 D，跳过，主机指纹已变化")
        XCTAssertEqual(rows[3].actionLabel(.trustedHosts, number: 4), "查看可信主机，第 4 台，缓存 D")
    }

    func testDetailAndActionLabelsReadCurrentPrivacyWithoutPersistingTheAddress() throws {
        for host in ["192.0.2.7", "2001:db8::7", "edge.example.invalid"] {
            for alias in ["", "节点 \(host)"] {
                let server = server(alias, host: host)
                let record = try record(server)
                XCTAssertFalse(try XCTUnwrap(record.rows.first).name.contains(host))
                let destination = DashboardRetryDestination(batchID: record.id, serverID: server.id, action: .history)
                for hide in [false, true, false] {
                    let row = try XCTUnwrap(destination.resolve(
                        in: record, server: server, generation: 17, hideIPInformation: hide
                    ))
                    XCTAssertEqual(row.name.contains(host), !hide)
                    XCTAssertEqual(row.accessibilityLabel.contains(host), !hide)
                    for action in row.actions {
                        XCTAssertEqual(row.actionLabel(action, number: 1).contains(host), !hide)
                    }
                }
                server.name = "此后改名"
                let renamed = try XCTUnwrap(destination.resolve(
                    in: record, server: server, generation: 17, hideIPInformation: false
                ))
                XCTAssertEqual(renamed.name, record.rows.first?.name)
                XCTAssertFalse(renamed.accessibilityLabel.contains("此后改名"))
            }
        }
    }

    func testCredentialsAndFingerprintAliasesCannotLeakThroughVisibleOrSpokenText() throws {
        for alias in ["SHA256:private-marker", "password=private-marker", "fixture@private-marker",
                      "ssh-ed25519 private-marker", "/Users/private-marker/.ssh/key"] {
            let server = server(alias)
            let record = try record(server, outcome: .failure(.keychainUnavailable))
            let source = try XCTUnwrap(record.rows.first)
            XCTAssertFalse(source.name.contains("private-marker"))
            for hide in [false, true] {
                let row = DashboardRetryRowPresentation(row: source, server: server, generation: 17, hideIPInformation: hide)
                XCTAssertEqual(row.status, "未成功")
                XCTAssertEqual(row.reason, "钥匙串暂不可用")
                XCTAssertEqual(row.actions.first, .credentials)
                XCTAssertFalse(row.accessibilityLabel.contains("private-marker"))
                for action in row.actions {
                    XCTAssertFalse(row.actionLabel(action, number: 1).contains("private-marker"))
                }
            }
        }
    }

    func testMissingChangedOrRecreatedTargetCannotRevealCurrentNameOrOpenAnyAction() throws {
        let original = server("原网关 192.0.2.7")
        let record = try record(original, outcome: .skipped(.protected(.hostKeyChanged)))
        let source = try XCTUnwrap(record.rows.first)
        let replacement = ServerRecord(id: original.id, name: "替换目标", host: "192.0.2.8", username: "new")
        let cases: [(ServerRecord?, UInt64?)] = [
            (nil, nil), (original, nil), (replacement, 18), (server("无关目标"), 17)
        ]
        for (server, generation) in cases {
            let row = DashboardRetryRowPresentation(
                row: source, server: server, generation: generation, hideIPInformation: false
            )
            XCTAssertEqual(row.name, source.name)
            XCTAssertFalse(row.accessibilityLabel.contains("192.0.2."))
            XCTAssertTrue(row.accessibilityLabel.contains("无法确认原目标"))
            XCTAssertTrue(row.actions.isEmpty)
            for action in [DashboardRetryDestination.Action.history, .detail, .credentials, .trustedHosts] {
                let destination = DashboardRetryDestination(batchID: record.id, serverID: original.id, action: action)
                XCTAssertNil(destination.resolve(
                    in: record, server: server, generation: generation, hideIPInformation: false
                ))
            }
        }
    }

    func testNavigationRevalidatesBatchAndReasonAfterSheetDismissal() throws {
        let server = server()
        let previous = try record(server, outcome: .failure(.hostKeyChanged))
        let next = try record(server, outcome: .success)
        let review = DashboardRetryDestination(batchID: previous.id, serverID: server.id, action: .trustedHosts)
        XCTAssertNotNil(review.resolve(in: previous, server: server, generation: 17, hideIPInformation: true))
        XCTAssertNil(review.resolve(in: next, server: server, generation: 17, hideIPInformation: true))
        XCTAssertNil(review.resolve(in: nil, server: server, generation: 17, hideIPInformation: true))
        XCTAssertNil(review.resolve(in: previous, server: server, generation: 18, hideIPInformation: true))
        let wrongPage = DashboardRetryDestination(batchID: next.id, serverID: server.id, action: .credentials)
        XCTAssertNil(wrongPage.resolve(in: next, server: server, generation: 17, hideIPInformation: true))
    }

    func testExecutedDiscardAndQueuedRecoveryHaveDifferentSpokenEvidence() throws {
        let server = server()
        for (reason, expected) in [(DashboardRetrySkip.discarded, "已执行，结果未采用"),
                                   (.recoveredElsewhere, "其他检查已恢复，本次未执行"),
                                   (.targetChanged, "无法确认原目标，本次未执行")] {
            let record = try record(server, outcome: .skipped(reason))
            let row = DashboardRetryRowPresentation(
                row: try XCTUnwrap(record.rows.first), server: server, generation: 17, hideIPInformation: false
            )
            XCTAssertEqual(row.accessibilityLabel, "网关，跳过，\(expected)")
            XCTAssertEqual(row.actions.isEmpty, reason == .targetChanged)
            XCTAssertEqual(record.resultText, "成功 0 台 · 未成功 0 台 · 跳过 1 台")
        }
    }
}
