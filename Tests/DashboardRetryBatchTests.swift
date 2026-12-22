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

    func testZeroReservationsKeepCompletedRecordAndItsSummaryVisibility() throws {
        let a = UUID(), b = UUID()
        var state = DashboardRetryState()
        let first = try XCTUnwrap(state.begin(selection([a]), suspended: false) { _ in self.target() })
        state.finish(first, outcomes: [a: .success])
        let original = try XCTUnwrap(state.latest)
        let exclusions: [DashboardRetrySkip] = [.suspended, .ineligible, .busy, .targetChanged]
        for reason in exclusions {
            let next = try XCTUnwrap(state.prepare(selection([b]), suspended: false) { _ in self.target() })
            XCTAssertEqual(state.latest?.id, original.id)
            XCTAssertEqual(state.availableIDs(in: selection([a, b])), [a])
            XCTAssertNil(state.prepare(selection([b]), suspended: false))
            state.finish(next, outcomes: [b: .skipped(reason)])
            state.accept(next)
            XCTAssertEqual(state.latest?.id, original.id)
            XCTAssertEqual(state.summary, original.summary)
            XCTAssertEqual(state.availableIDs(in: selection([a, b])), [a, b])
        }
        state.dismissSummary()
        let cancelled = try XCTUnwrap(state.prepare(selection([b]), suspended: false) { _ in self.target() })
        state.finish(cancelled, outcomes: [:])
        XCTAssertEqual(state.latest, original)
        XCTAssertNil(state.summary)
    }

    func testFirstReservationCommitsFrozenRowsEvenIfAllAreWithdrawnBeforeDispatch() throws {
        let a = UUID(), b = UUID(), held = UUID(), moved = UUID()
        var state = DashboardRetryState()
        let first = try XCTUnwrap(state.begin(selection([a]), suspended: false))
        state.finish(first, outcomes: [a: .success])
        state.dismissSummary()
        let scope = selection([b, held, moved], protected: [held])
        let click = Date(timeIntervalSince1970: 42)
        let next = try XCTUnwrap(state.prepare(scope, suspended: false, now: click) { id in
            self.target(id == held ? .failed(.hostKeyChanged) : .stale, generation: 8)
        })
        XCTAssertEqual(state.latest?.id, first.id)
        XCTAssertEqual(next.serverIDs, [b, moved])
        state.accept(next)
        state.accept(next)
        state.reject(next)
        XCTAssertEqual(state.latest?.id, next.id)
        XCTAssertEqual(state.latest?.startedAt, click)
        XCTAssertEqual(state.latest?.rows.map(\.id), [b, held, moved])
        XCTAssertEqual(state.latest?.rows.map(\.generation), [8, 8, 8])
        XCTAssertTrue(state.latest?.isRunning == true)
        XCTAssertTrue(state.availableIDs(in: scope).isEmpty)
        state.finish(next, outcomes: [b: .skipped(.suspended), moved: .skipped(.targetChanged)])
        let record = try XCTUnwrap(state.latest)
        XCTAssertEqual(record.rows.map(\.outcome), [
            .skipped(.suspended), .skipped(.protected(.hostKeyChanged)), .skipped(.targetChanged)
        ])
        XCTAssertEqual(record.rows.map(\.attempted), [false, false, false])
        XCTAssertEqual(state.summary, .init(succeeded: 0, unsuccessful: 0, skipped: 3))
        XCTAssertEqual(state.availableIDs(in: scope), [b, moved])
        state.accept(next)
        XCTAssertEqual(state.latest, record)
    }

    func testPendingSubmissionDoesNotLoseCompletionOfAnEarlierRunningBatch() throws {
        let a = UUID(), b = UUID()
        let all = selection([a, b])
        var state = DashboardRetryState()
        let first = try XCTUnwrap(state.prepare(selection([a]), suspended: false))
        XCTAssertNil(state.latest)
        state.accept(first)
        let pending = try XCTUnwrap(state.prepare(all, suspended: false))
        XCTAssertEqual(pending.serverIDs, [b])
        XCTAssertEqual(state.latest?.id, first.id)
        state.finish(first, outcomes: [a: .failure(.timeout)])
        let completed = try XCTUnwrap(state.latest)
        XCTAssertEqual(completed.summary, .init(succeeded: 0, unsuccessful: 1, skipped: 0))
        XCTAssertEqual(state.availableIDs(in: all), [a])
        state.reject(pending)
        XCTAssertEqual(state.availableIDs(in: all), [a, b])
        state.accept(pending)
        state.finish(pending, outcomes: [b: .success])
        XCTAssertEqual(state.latest, completed)
    }

    func testOutOfOrderReservationsCannotReplaceANewerAcceptedClickOrReleaseItsHosts() throws {
        let a = UUID(), b = UUID(), c = UUID()
        let all = selection([a, b, c])
        var state = DashboardRetryState()
        let running = try XCTUnwrap(state.begin(selection([a]), suspended: false))
        let older = try XCTUnwrap(state.prepare(selection([b]), suspended: false, now: .distantFuture))
        let newest = try XCTUnwrap(state.prepare(all, suspended: false, now: .distantPast))
        XCTAssertEqual(newest.serverIDs, [c])
        state.accept(newest)
        state.finish(newest, outcomes: [c: .success])
        state.dismissSummary()
        let record = try XCTUnwrap(state.latest)
        XCTAssertEqual(record.id, newest.id)
        XCTAssertEqual(record.rows.map(\.outcome), [.skipped(.busy), .skipped(.busy), .success])
        state.accept(older)
        XCTAssertEqual(state.latest, record)
        XCTAssertEqual(state.availableIDs(in: all), [c])
        state.finish(running, outcomes: [a: .failure(.network)])
        state.finish(older, outcomes: [b: .success])
        XCTAssertEqual(state.latest, record)
        XCTAssertNil(state.summary)
        XCTAssertEqual(state.availableIDs(in: all), [a, b, c])
    }

    func testPendingNewerClickDoesNotSuppressAnEarlierAcceptance() throws {
        let b = UUID(), c = UUID()
        var state = DashboardRetryState()
        let earlier = try XCTUnwrap(state.prepare(selection([b]), suspended: false))
        let later = try XCTUnwrap(state.prepare(selection([c]), suspended: false))
        state.accept(earlier)
        XCTAssertEqual(state.latest?.id, earlier.id)
        state.finish(earlier, outcomes: [b: .success])
        state.reject(later)
        XCTAssertEqual(state.latest?.id, earlier.id)
        XCTAssertEqual(state.summary, .init(succeeded: 1, unsuccessful: 0, skipped: 0))
    }

    func testClearAndIndependentWindowIgnoreOldAcceptanceRejectionAndCompletion() throws {
        let id = UUID()
        let scope = selection([id])
        var left = DashboardRetryState(), right = DashboardRetryState()
        let old = try XCTUnwrap(left.prepare(scope, suspended: false))
        left.clear()
        left.accept(old)
        XCTAssertNil(left.latest)
        let replacement = try XCTUnwrap(left.prepare(scope, suspended: false))
        let other = try XCTUnwrap(right.prepare(scope, suspended: false))
        left.accept(old)
        left.reject(old)
        left.finish(old, outcomes: [id: .success])
        left.accept(other)
        right.reject(replacement)
        right.finish(replacement, outcomes: [id: .success])
        XCTAssertNil(left.latest)
        XCTAssertNil(right.latest)
        XCTAssertTrue(left.availableIDs(in: scope).isEmpty)
        XCTAssertTrue(right.availableIDs(in: scope).isEmpty)
        left.accept(replacement)
        right.accept(other)
        XCTAssertEqual(left.latest?.id, replacement.id)
        XCTAssertEqual(right.latest?.id, other.id)
        left.clear()
        left.finish(replacement, outcomes: [id: .success])
        XCTAssertNil(left.latest)
        XCTAssertEqual(right.latest?.id, other.id)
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
