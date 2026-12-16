import XCTest
@testable import ServerDash

final class DashboardAttentionCardTests: XCTestCase {
    func testRetriedFailureKeepsReasonAndSnapshotUntilSuccess() {
        var state = ServerRenderState()
        let previous = Date(timeIntervalSince1970: 100)
        state.snapshot.capturedAt = previous
        state.status = .connecting
        state.isRefreshing = true
        let retrying = DashboardMonitoringPresentation(attention: .failed(.timeout), state: state)
        XCTAssertEqual(retrying.activity, .refreshing)
        XCTAssertEqual(retrying.statusText, "采集超时")
        XCTAssertEqual(retrying.action, .retry)
        XCTAssertFalse(retrying.canRequestSample)
        XCTAssertEqual(retrying.retainedDataLabel, "旧数据")
        XCTAssertEqual(retrying.lastSuccess, previous)

        state.isRefreshing = false
        state.status = .online
        state.snapshot.capturedAt = Date(timeIntervalSince1970: 200)
        let recovered = DashboardMonitoringPresentation(attention: .healthy, state: state)
        XCTAssertNil(recovered.retainedDataLabel)
        XCTAssertNil(recovered.action)
        XCTAssertFalse(recovered.showsManualRefresh)
        XCTAssertEqual(recovered.lastSuccess, Date(timeIntervalSince1970: 200))
    }

    func testStoredSuccessDoesNotCreateReadingsBeforeFirstSample() {
        var state = ServerRenderState()
        state.lastSuccessfulMonitorAt = Date(timeIntervalSince1970: 50)
        let waiting = DashboardMonitoringPresentation(attention: .waiting, state: state)
        XCTAssertFalse(waiting.hasSnapshot)
        XCTAssertNil(waiting.retainedDataLabel)
        XCTAssertEqual(waiting.lastSuccess, Date(timeIntervalSince1970: 50))
        XCTAssertNil(waiting.action)

        state.lastSuccessfulMonitorAt = nil
        let overdue = DashboardMonitoringPresentation(attention: .stale, state: state)
        XCTAssertNil(overdue.lastSuccess)
        XCTAssertNil(overdue.retainedDataLabel)
        XCTAssertEqual(overdue.statusText, "数据已过期")
        XCTAssertEqual(overdue.action, .retry)
        XCTAssertTrue(overdue.canRequestSample)
    }

    func testClockRollbackDistinguishesAnUnknownTimeFromNoSuccessfulSample() {
        let now = Date(timeIntervalSince1970: 100)
        var state = ServerRenderState()
        let empty = DashboardMonitoringPresentation(attention: .waiting, state: state)
        XCTAssertEqual(empty.lastSuccessText(now: now), "尚无成功记录")

        state.lastSuccessfulMonitorAt = now.addingTimeInterval(1)
        let future = DashboardMonitoringPresentation(attention: .waiting, state: state)
        XCTAssertTrue(future.lastSuccessText(now: now).contains("时间未知"))
        XCTAssertFalse(future.lastSuccessText(now: now.addingTimeInterval(1)).contains("时间未知"))
        XCTAssertNil(future.retainedDataLabel)
    }

    func testHiddenAddressesCannotReturnThroughTheNameOrAnAccessibilityLabel() {
        let host = "192.0.2.7"
        for name in ["", "  \n", host, " \(host) ", "生产 \(host)"] {
            let title = DashboardMonitoringPresentation.displayName(
                name: name, host: host, hideIPInformation: true
            )
            XCTAssertFalse(title.isEmpty)
            XCTAssertFalse(title.contains(host))
        }
        XCTAssertEqual(DashboardMonitoringPresentation.displayName(
            name: "", host: host, hideIPInformation: false
        ), host)
        XCTAssertEqual(DashboardMonitoringPresentation.displayName(
            name: "  生产  ", host: host, hideIPInformation: true
        ), "生产")
    }

    func testSuspensionDisablesSamplingAndPreservesExistingAttention() {
        var state = ServerRenderState()
        state.snapshot.capturedAt = Date(timeIntervalSince1970: 100)
        for attention in [MonitoringAttention.stale, .failed(.network)] {
            let suspended = DashboardMonitoringPresentation(
                attention: attention, state: state, isSuspended: true
            )
            XCTAssertEqual(suspended.action, .retry)
            XCTAssertFalse(suspended.canRequestSample)
            XCTAssertEqual(suspended.retainedDataLabel, "旧数据")
        }
        let resuming = DashboardMonitoringPresentation(attention: .waiting, state: state)
        XCTAssertEqual(resuming.retainedDataLabel, "旧数据")
        XCTAssertEqual(resuming.statusText, "等待新采集")
        XCTAssertNil(resuming.action)
    }

    func testFreshOneShotResultIsDistinctFromDataRetainedAfterAFailure() {
        var state = ServerRenderState()
        state.snapshot.capturedAt = Date(timeIntervalSince1970: 100)
        let paused = DashboardMonitoringPresentation(attention: .paused, state: state)
        XCTAssertEqual(paused.retainedDataLabel, "上次结果")
        XCTAssertTrue(paused.showsManualRefresh)
        let offline = DashboardMonitoringPresentation(attention: .paused, state: state, isSuspended: true)
        XCTAssertEqual(offline.retainedDataLabel, "旧数据")
        XCTAssertFalse(offline.canRequestSample)

        state.monitoringFailure = .network
        let failed = DashboardMonitoringPresentation(attention: .paused, state: state)
        XCTAssertEqual(failed.retainedDataLabel, "旧数据")
        XCTAssertEqual(failed.failureSummary, "网络连接失败")
        XCTAssertTrue(failed.showsManualRefresh)
        XCTAssertNil(failed.action)

        state.monitoringFailure = nil
        let manual = DashboardMonitoringPresentation(attention: .healthy, state: state, manualOnly: true)
        XCTAssertNil(manual.retainedDataLabel)
        XCTAssertTrue(manual.showsManualRefresh)
    }

    func testProtectedFailuresOfferReviewAndNeverNetworkRetry() {
        let failures: [(MonitoringFailure, MonitoringAttentionAction, String)] = [
            (.authentication, .checkCredentials, "认证失败"),
            (.keychainCancelled, .checkCredentials, "已取消钥匙串访问"),
            (.keychainUnavailable, .checkCredentials, "钥匙串暂不可用"),
            (.hostKeyChanged, .trustedHosts, "主机指纹已变化"),
            (.hostKeyUntrusted, .trustedHosts, "主机指纹未受信任")
        ]
        for (failure, expectedAction, reason) in failures {
            var state = ServerRenderState()
            state.monitoringFailure = failure
            state.error = "private-error-marker user@192.0.2.7 /Users/fixture/.ssh/private-key"
            for attention in [MonitoringAttention.failed(failure), .paused] {
                let card = DashboardMonitoringPresentation(
                    attention: attention, state: state, manualOnly: true
                )
                XCTAssertEqual(card.action, expectedAction)
                XCTAssertFalse(card.showsManualRefresh)
                XCTAssertFalse(card.canRequestSample)
                XCTAssertTrue(card.reviewTitle?.contains("打开详情") == true)
                XCTAssertTrue(card.reviewTitle?.contains("手动刷新") == true)
                XCTAssertEqual(card.reviewTitle?.contains("核对指纹"), expectedAction == .trustedHosts)
                XCTAssertFalse(card.reviewTitle?.contains("private-error-marker") ?? false)
                XCTAssertEqual(card.statusText, attention == .paused ? "自动监控已暂停" : reason)
                XCTAssertEqual(card.pausedFailureText, attention == .paused ? "上次采集失败 · \(reason)" : nil)
                XCTAssertFalse(card.footerText?.contains("private-error-marker") ?? false)
            }
        }
    }

    func testUnclassifiedDiagnosticsNeverReachCardText() {
        var state = ServerRenderState()
        state.error = "private-error-marker"
        state.diagnostics = "private-diagnostic-marker"
        let paused = DashboardMonitoringPresentation(attention: .paused, state: state)
        XCTAssertNil(paused.failureSummary)
        XCTAssertEqual(paused.footerText, "自动监控已暂停")
        let failed = DashboardMonitoringPresentation(attention: .failed(.collection), state: state)
        XCTAssertEqual(failed.statusText, "采集失败")
        XCTAssertEqual(failed.action, .retry)
    }

    func testPausedOrManualMonitorOffersOneShotRefreshWithoutRetry() {
        var state = ServerRenderState()
        state.status = .connecting
        let paused = DashboardMonitoringPresentation(attention: .paused, state: state)
        XCTAssertEqual(paused.activity, .paused)
        XCTAssertTrue(paused.showsManualRefresh)
        XCTAssertTrue(paused.canRequestSample)
        XCTAssertNil(paused.action)

        state.monitoringFailure = .timeout
        state.isRefreshing = true
        let busy = DashboardMonitoringPresentation(attention: .paused, state: state)
        XCTAssertEqual(busy.activity, .refreshing)
        XCTAssertTrue(busy.showsManualRefresh)
        XCTAssertFalse(busy.canRequestSample)
        XCTAssertEqual(busy.failureSummary, "采集超时")
        XCTAssertNil(busy.action)

        let manual = DashboardMonitoringPresentation(
            attention: .waiting, state: ServerRenderState(), manualOnly: true
        )
        XCTAssertTrue(manual.showsManualRefresh)
        XCTAssertTrue(manual.canRequestSample)
    }
}
