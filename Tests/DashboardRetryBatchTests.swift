import Foundation
import XCTest
@testable import ServerDash

final class DashboardRetryBatchTests: XCTestCase {
    private func selection(
        _ ids: [UUID], protected: Set<UUID> = [], busy: Set<UUID> = [],
        healthy: Set<UUID> = [], paused: Set<UUID> = []
    ) -> DashboardAttentionSelection {
        let inputs = ids.map { id in
            DashboardServerMetadataInput(
                id: id, name: "DB", address: "192.0.2.1", username: "fixture",
                group: "", tagsText: "", notes: "", createdAt: .distantPast,
                monitoringEnabled: !paused.contains(id)
            )
        }
        let attention = Set(ids).subtracting(healthy)
        return DashboardAttentionScope(inputs: inputs, indices: Array(inputs.indices)).resolve(
            monitoring: "attention", attentionIDs: attention, retryableIDs: attention.subtracting(protected),
            busyIDs: busy
        )
    }

    private func target(
        _ attention: MonitoringAttention = .stale, name: String = "DB",
        generation: UInt64 = 1, busy: Bool = false
    ) -> DashboardRetryTarget {
        DashboardRetryTarget(
            name: name, host: "192.0.2.1", generation: generation, attention: attention, isBusy: busy
        )
    }

    func testClickFreezesFourRowsAcrossFilterChangesRecoveryAndSummaryDismissal() throws {
        let a = UUID(), b = UUID(), login = UUID(), key = UUID(), paused = UUID(), healthy = UUID()
        let scope = selection(
            [b, b, login, paused, healthy, a, key], protected: [login, key], healthy: [healthy], paused: [paused]
        )
        var targets = [
            a: target(.failed(.timeout), name: "A", generation: 2),
            b: target(.failed(.network), name: "B", generation: 3),
            login: target(.failed(.authentication), name: "C"),
            key: target(.failed(.hostKeyChanged), name: "D")
        ]
        var lookups: [UUID] = []
        var state = DashboardRetryState()
        let now = Date(timeIntervalSince1970: 100)
        let batch = try XCTUnwrap(state.begin(scope, suspended: false, now: now) { id in
            lookups.append(id)
            return targets[id]
        })
        XCTAssertEqual(lookups, [b, login, a, key])
        XCTAssertEqual(batch.serverIDs, [b, a])
        XCTAssertEqual(batch.generations, [b: 3, a: 2])
        XCTAssertEqual(batch.attentionCount, 4)
        let running = try XCTUnwrap(state.latest)
        XCTAssertTrue(running.isRunning)
        XCTAssertEqual(running.id, batch.id)
        XCTAssertEqual(running.startedAt, now)
        XCTAssertEqual(running.rows.map(\.id), lookups)
        XCTAssertEqual(running.rows.map(\.statusText), ["重试中", "跳过", "重试中", "跳过"])
        XCTAssertNil(state.summary)

        targets.removeAll()
        XCTAssertEqual(state.availableIDs(in: selection([healthy])), [healthy])
        state.finish(batch, outcomes: [b: .success, a: .success, login: .success, key: .failure(.network)])
        let record = try XCTUnwrap(state.latest)
        XCTAssertFalse(record.isRunning)
        XCTAssertEqual(record.rows.map(\.name), ["B", "C", "A", "D"])
        XCTAssertEqual(record.rows.map(\.reasonText), ["收到有效新样本", "认证失败", "收到有效新样本", "主机指纹已变化"])
        XCTAssertEqual(record.rows.map(\.action), [nil, .checkCredentials, nil, .trustedHosts])
        XCTAssertEqual(record.summary, .init(succeeded: 2, unsuccessful: 0, skipped: 2))
        XCTAssertEqual(state.summary, record.summary)
        state.dismissSummary()
        XCTAssertNil(state.summary)
        XCTAssertEqual(state.latest, record)
        XCTAssertTrue(state.latest?.rows.first?.matches(generation: 3) == true)
        XCTAssertFalse(record.rows[0].matches(generation: 4))
        XCTAssertFalse(record.rows[0].matches(generation: nil))
        XCTAssertEqual(lookups.count, 4)
    }

    func testFirstAuthenticationFailureIsAnAttemptWhileEarlierHoldsAndOtherRecoveryAreSkipped() throws {
        let a = UUID(), b = UUID(), busy = UUID(), key = UUID(), recovered = UUID()
        let ids = [a, b, busy, key, recovered]
        let scope = selection(ids, protected: [key], busy: [busy])
        var state = DashboardRetryState()
        let batch = try XCTUnwrap(state.begin(scope, suspended: false) { id in
            self.target(id == key ? .failed(.hostKeyChanged) : .stale, busy: id == busy)
        })
        XCTAssertEqual(batch.serverIDs, [a, b, recovered])
        state.finish(batch, outcomes: [
            a: .success, b: .failure(.authentication), recovered: .skipped(.recoveredElsewhere)
        ])
        let rows = try XCTUnwrap(state.latest?.rows)
        XCTAssertEqual(rows.map(\.id), ids)
        XCTAssertEqual(rows.map(\.attempted), [true, true, false, false, false])
        XCTAssertEqual(rows.map(\.statusText), ["成功", "未成功", "跳过", "跳过", "跳过"])
        XCTAssertEqual(rows.map(\.reasonText), [
            "收到有效新样本", "认证失败", "正在刷新，本次未执行", "主机指纹已变化", "其他检查已恢复，本次未执行"
        ])
        XCTAssertEqual(rows.map(\.action), [nil, .checkCredentials, nil, .trustedHosts, nil])
        XCTAssertEqual(state.summary, .init(succeeded: 1, unsuccessful: 1, skipped: 3))
    }

    func testInvalidResultsPreserveAttemptEvidenceAndMissingResultsDoNotInventIt() throws {
        let ids = (0..<6).map { _ in UUID() }
        var state = DashboardRetryState()
        let batch = try XCTUnwrap(state.begin(selection(ids), suspended: false) { _ in self.target() })
        state.finish(batch, outcomes: [
            ids[0]: .skipped(.discarded), ids[1]: .skipped(.suspended), ids[2]: .skipped(.targetChanged),
            ids[3]: .skipped(.ineligible), ids[4]: .skipped(.protected(.hostKeyUntrusted))
        ])
        let rows = try XCTUnwrap(state.latest?.rows)
        XCTAssertEqual(rows.map(\.attempted), [true, false, false, false, false, nil])
        XCTAssertEqual(rows[0].reasonText, "已执行，结果未采用")
        XCTAssertFalse(rows[2].matches(generation: 1))
        XCTAssertEqual(rows[4].action, .trustedHosts)
        XCTAssertEqual(rows[5].outcome, .skipped(.unconfirmed))
        XCTAssertFalse(rows.contains { $0.reasonText.contains("已恢复") })
        XCTAssertEqual(state.summary, .init(succeeded: 0, unsuccessful: 0, skipped: 6))
    }

    func testClickRechecksMembershipWithoutExpandingAStaleSelection() throws {
        let paused = UUID(), healthy = UUID(), waiting = UUID(), busy = UUID(), held = UUID()
        let missing = UUID(), excluded = UUID(), eligible = UUID()
        let scope = selection([paused, healthy, waiting, busy, held, missing, excluded, eligible], busy: [excluded])
        let current = [
            paused: target(.paused), healthy: target(.healthy), waiting: target(.waiting),
            busy: target(busy: true), held: target(.failed(.keychainUnavailable)),
            excluded: target(), eligible: target()
        ]
        var state = DashboardRetryState()
        let batch = try XCTUnwrap(state.begin(scope, suspended: false) { current[$0] })
        XCTAssertEqual(batch.serverIDs, [eligible])
        XCTAssertEqual(batch.generations, [eligible: 1])
        let rows = try XCTUnwrap(state.latest?.rows)
        XCTAssertEqual(rows.map(\.id), [busy, held, missing, excluded, eligible])
        XCTAssertEqual(rows.map(\.outcome), [
            .skipped(.busy), .skipped(.protected(.keychainUnavailable)), .skipped(.targetChanged),
            .skipped(.ineligible), nil
        ])
        XCTAssertFalse(rows[2].matches(generation: nil))
        XCTAssertFalse(rows[2].matches(generation: 1))
        XCTAssertEqual(rows[2].name, "原服务器")
        state.finish(batch, outcomes: [eligible: .failure(.timeout)])
        XCTAssertEqual(state.summary, .init(succeeded: 0, unsuccessful: 1, skipped: 4))
        XCTAssertEqual(state.latest?.rows.last?.reasonText, "采集超时")
        XCTAssertNil(state.latest?.rows.last?.action)
    }

    func testOlderOrDuplicateCompletionCannotReleaseAnotherOwnersReservation() throws {
        let a = UUID(), b = UUID()
        let all = selection([b, a])
        var state = DashboardRetryState()
        let first = try XCTUnwrap(state.begin(selection([a]), suspended: false) { _ in self.target() })
        let next = try XCTUnwrap(state.begin(all, suspended: false) { _ in self.target() })
        XCTAssertEqual(next.serverIDs, [b])
        XCTAssertEqual(state.latest?.rows.last?.outcome, .skipped(.busy))
        let running = state.latest
        state.finish(first, outcomes: [a: .success])
        XCTAssertEqual(state.latest, running)
        XCTAssertEqual(state.availableIDs(in: all), [a])
        let newest = try XCTUnwrap(state.begin(all, suspended: false) { _ in self.target() })
        XCTAssertEqual(newest.serverIDs, [a])
        state.finish(first, outcomes: [a: .failure(.timeout)])
        XCTAssertTrue(state.availableIDs(in: all).isEmpty)
        state.finish(newest, outcomes: [a: .success])
        let record = state.latest
        state.finish(newest, outcomes: [a: .failure(.timeout)])
        state.finish(next, outcomes: [b: .success])
        XCTAssertEqual(state.latest, record)
        XCTAssertEqual(state.summary, .init(succeeded: 1, unsuccessful: 0, skipped: 1))
        XCTAssertEqual(state.availableIDs(in: all), [b, a])
    }

    func testWindowsAreIndependentAndRejectedSubmissionsDoNotReplaceRecords() throws {
        let id = UUID()
        let scope = selection([id])
        var left = DashboardRetryState(), right = DashboardRetryState()
        let first = try XCTUnwrap(left.begin(scope, suspended: false) { _ in self.target() })
        XCTAssertNil(right.latest)
        let second = try XCTUnwrap(right.begin(scope, suspended: false) { _ in self.target() })
        XCTAssertNotEqual(first.id, second.id)
        right.dismissSummary()
        right.finish(second, outcomes: [id: .success])
        XCTAssertEqual(right.summary, .init(succeeded: 1, unsuccessful: 0, skipped: 0))
        let kept = right.latest
        XCTAssertNil(right.begin(scope, suspended: true))
        XCTAssertNil(right.begin(selection([]), suspended: false))
        XCTAssertNil(right.begin(scope, suspended: false) { _ in nil })
        XCTAssertNil(right.begin(scope, suspended: false) { _ in self.target(.failed(.authentication)) })
        XCTAssertEqual(right.latest, kept)
        left.clear()
        left.finish(first, outcomes: [id: .success])
        XCTAssertNil(left.latest)
        XCTAssertNil(left.summary)
        XCTAssertEqual(left.availableIDs(in: scope), [id])
        XCTAssertEqual(right.latest, kept)
        right.clear()
        XCTAssertNil(right.latest)
    }

    func testReviewActionsNeverOfferRetryFromAnOldList() throws {
        let reasons: [MonitoringFailure] = [
            .authentication, .keychainCancelled, .keychainUnavailable, .hostKeyChanged, .hostKeyUntrusted,
            .network, .timeout, .collection, .invalidResponse
        ]
        let ids = reasons.map { _ in UUID() }
        var state = DashboardRetryState()
        let batch = try XCTUnwrap(state.begin(selection(ids), suspended: false) { _ in self.target() })
        let outcomes = zip(ids, reasons.map(DashboardRetryOutcome.failure))
        state.finish(batch, outcomes: Dictionary(uniqueKeysWithValues: outcomes))
        let rows = try XCTUnwrap(state.latest?.rows)
        XCTAssertEqual(rows.map(\.reasonText), reasons.map(\.summary))
        XCTAssertEqual(rows.map(\.action), [
            .checkCredentials, .checkCredentials, .checkCredentials, .trustedHosts, .trustedHosts, nil, nil, nil, nil
        ])
        XCTAssertEqual(state.summary, .init(succeeded: 0, unsuccessful: reasons.count, skipped: 0))
    }

    func testRecordedNamesCannotRevealAddressesFingerprintsOrCredentialsAfterDeletion() throws {
        let samples: [(String, String, String)] = [
            ("", "192.0.2.7", "192.0.2.7"),
            ("生产 192.0.2.7", "192.0.2.7", "192.0.2.7"),
            ("[2001:db8::7]", "2001:db8::7", "db8"),
            ("DB.EXAMPLE.TEST", "db.example.test", "EXAMPLE"),
            ("另一个 db.example.test", "192.0.2.7", "example"),
            ("ssh://qa-marker@host", "192.0.2.7", "qa-marker"),
            ("password=qa-marker", "192.0.2.7", "qa-marker"),
            ("密码 qa-marker", "192.0.2.7", "qa-marker"),
            ("Bearer qa-marker", "192.0.2.7", "qa-marker"),
            ("SHA256:qa-marker", "192.0.2.7", "qa-marker"),
            ("ssh-ed25519 qa-marker", "192.0.2.7", "qa-marker")
        ]
        for (alias, host, marker) in samples {
            let id = UUID()
            var state = DashboardRetryState()
            let batch = try XCTUnwrap(state.begin(selection([id]), suspended: false) { _ in
                DashboardRetryTarget(name: alias, host: host, generation: 1, attention: .stale)
            })
            state.finish(batch, outcomes: [id: .failure(.collection)])
            let row = try XCTUnwrap(state.latest?.rows.first)
            XCTAssertFalse(row.name.isEmpty)
            XCTAssertFalse(row.matches(generation: nil))
            XCTAssertFalse(row.name.localizedCaseInsensitiveContains(marker))
            XCTAssertFalse(row.reasonText.localizedCaseInsensitiveContains(marker))
        }
        XCTAssertEqual(DashboardRetryTarget.displayName(
            name: "", host: "192.0.2.7", hideIPInformation: false
        ), "192.0.2.7")
        XCTAssertEqual(DashboardRetryTarget.displayName(
            name: "  网关 A  ", host: "192.0.2.7", hideIPInformation: true
        ), "网关 A")
        for name in ["密码 qa-marker", "SHA256:qa-marker", "ssh-ed25519 qa-marker"] {
            XCTAssertEqual(DashboardRetryTarget.displayName(
                name: name, host: "192.0.2.7", hideIPInformation: false
            ), "原服务器")
        }
    }

    func testThousandRowsKeepDirectoryOrderWithoutDispatchingProtectedTargets() throws {
        let ids = (0..<1_000).map { _ in UUID() }
        let first = ids[0]
        let scope = selection(ids, protected: Set(ids.dropFirst()))
        var state = DashboardRetryState()
        let batch = try XCTUnwrap(state.begin(scope, suspended: false) { id in
            self.target(id == first ? .failed(.timeout) : .failed(.hostKeyChanged))
        })
        XCTAssertEqual(batch.serverIDs, [first])
        XCTAssertEqual(batch.generations.count, 1)
        state.finish(batch, outcomes: [first: .success])
        XCTAssertEqual(state.latest?.rows.map(\.id), ids)
        XCTAssertEqual(state.latest?.rows.last?.outcome, .skipped(.protected(.hostKeyChanged)))
        XCTAssertEqual(state.summary, .init(succeeded: 1, unsuccessful: 0, skipped: 999))
    }
}
