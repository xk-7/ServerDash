import Foundation
import XCTest
@testable import ServerDashMobile

final class MobileMonitoringPresentationTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 765_432_100)

    func testExpiryStartsAtTheInclusiveDeadlineForEveryRefreshSetting() {
        for (interval, seconds) in [(5, 60.0), (15, 60.0), (30, 90.0), (60, 180.0)] {
            let card = presentation(sample: start, interval: interval)
            let deadline = start.addingTimeInterval(seconds)
            XCTAssertEqual(card.expiresAt, deadline)
            XCTAssertEqual(card.state(at: deadline.addingTimeInterval(-0.001)), .current)
            XCTAssertEqual(card.state(at: deadline), .stale)
            XCTAssertEqual(card.state(at: deadline.addingTimeInterval(1)), .stale)
            XCTAssertNil(card.reason)
            XCTAssertNil(card.openDetailText)
        }
    }

    func testForegroundGraceUsesTheSameInclusiveDeadlineAndSurvivesAgedSamples() {
        let foreground = start.addingTimeInterval(86_400)
        for (interval, seconds) in [(5, 60.0), (15, 60.0), (30, 90.0), (60, 180.0)] {
            let card = presentation(sample: start, interval: interval, foreground: foreground)
            let deadline = foreground.addingTimeInterval(seconds)
            XCTAssertEqual(card.expiresAt, deadline)
            XCTAssertEqual(card.state(at: foreground), .updating)
            XCTAssertEqual(card.state(at: deadline.addingTimeInterval(-0.001)), .updating)
            XCTAssertEqual(card.state(at: deadline), .stale)
            XCTAssertEqual(card.lastSuccessText, "上次成功 \(start.formatted(date: .numeric, time: .standard))")
        }
    }

    func testSampleReceivedAfterResumeReplacesGraceWithItsOwnDeadline() {
        let sample = start.addingTimeInterval(45)
        let card = presentation(sample: sample, foreground: start)
        XCTAssertEqual(card.state(at: sample), .current)
        XCTAssertEqual(card.state(at: start.addingTimeInterval(60)), .current)
        XCTAssertEqual(card.state(at: sample.addingTimeInterval(60)), .stale)
        XCTAssertEqual(presentation(sample: start, foreground: start).state(at: start), .current)
    }

    func testChangingTheIntervalRecomputesAgeWithoutChangingTheLastSuccess() {
        let now = start.addingTimeInterval(90)
        let fast = presentation(sample: start, interval: 30)
        let slow = presentation(sample: start, interval: 60)
        let manual = presentation(sample: start, interval: 0)
        XCTAssertEqual(fast.state(at: now), .stale)
        XCTAssertEqual(slow.state(at: now), .current)
        XCTAssertEqual(manual.state(at: now), .current)
        XCTAssertEqual(fast.lastSuccessText, slow.lastSuccessText)
        XCTAssertEqual(fast.lastSuccessText, manual.lastSuccessText)
    }

    func testFailuresDuringGraceKeepTheLastSuccessAndBypassAgeWarnings() {
        let foreground = start.addingTimeInterval(100)
        for status in [ServerConnectionStatus.failed, .offline] {
            let card = presentation(status: status, sample: start, foreground: foreground, error: .timeout)
            XCTAssertEqual(card.state(at: foreground), status == .offline ? .offline : .failed)
            XCTAssertEqual(card.reason, MobileMonitoringFailure.timeout.message)
            XCTAssertEqual(card.lastSuccessText, "上次成功 \(start.formatted(date: .numeric, time: .standard))")
            XCTAssertNil(card.expiresAt)
            XCTAssertNil(card.openDetailText)
        }
    }

    func testManualModeAndPausedMachinesNeverAgeIntoAnIssue() {
        for interval in [0, -1] {
            let card = presentation(sample: start, interval: interval, foreground: start.addingTimeInterval(120))
            XCTAssertEqual(card.state(at: .distantFuture), .current)
            XCTAssertNotNil(card.lastSuccessText)
            XCTAssertNil(card.expiresAt)
            XCTAssertNil(card.reason)
            let failed = presentation(status: .failed, sample: start, interval: interval, error: .timeout)
            XCTAssertEqual(failed.state(at: .distantFuture), .failed)
            XCTAssertEqual(failed.reason, MobileMonitoringFailure.timeout.message)
            XCTAssertEqual(failed.lastSuccessText, card.lastSuccessText)
            XCTAssertNil(failed.expiresAt)
        }
        let paused = presentation(enabled: false, sample: start)
        XCTAssertEqual(paused.state(at: .distantFuture), .paused)
        XCTAssertNil(paused.expiresAt)
        XCTAssertNotNil(paused.lastSuccessText)
        let pausedFailure = presentation(enabled: false, status: .failed, sample: nil, manual: .authentication)
        XCTAssertEqual(pausedFailure.state(at: .distantFuture), .paused)
        XCTAssertNotNil(pausedFailure.reason)
        XCTAssertNotNil(pausedFailure.openDetailText)
    }

    func testPendingAndPersistedTimestampsAreNotLiveSamples() {
        let waiting = presentation(status: .unknown, sample: nil)
        XCTAssertEqual(waiting.state(at: .distantFuture), .pending)
        XCTAssertNil(waiting.expiresAt)
        XCTAssertNil(waiting.lastSuccessText)
        let pending = presentation(status: .connecting, sample: nil, persistedSuccess: start, foreground: start)
        XCTAssertEqual(pending.state(at: .distantFuture), .pending)
        XCTAssertNil(pending.expiresAt)
        XCTAssertEqual(pending.lastSuccessText, "上次成功 \(start.formatted(date: .numeric, time: .standard))")
        let failed = presentation(status: .failed, sample: nil, manual: .hostKeyChanged)
        XCTAssertEqual(failed.state(at: .distantFuture), .failed)
        XCTAssertNotNil(failed.reason)
        XCTAssertNil(failed.lastSuccessText)
    }

    func testEditedAndUnverifiedTargetsDoNotLookOnlineOrInheritTheOldFailure() {
        let edited = presentation(status: .unknown, sample: nil, manual: .configurationChanged)
        XCTAssertEqual(edited.state(at: .distantFuture), .pending)
        XCTAssertNil(edited.lastSuccessText)
        XCTAssertEqual(edited.reason, "\(MobileMonitoringFailure.configurationChanged.message) · 已暂停自动重试")
        XCTAssertNil(edited.latestAttemptText)
        XCTAssertNotNil(edited.openDetailText)
        for status in [ServerConnectionStatus.unknown, .connecting] {
            let card = presentation(status: status, sample: start)
            XCTAssertEqual(card.state(at: start), .pending)
            XCTAssertNil(card.expiresAt)
        }
    }

    func testManualRecoveryTextDistinguishesTheLatestFailureFromTheOriginalHold() {
        for failure in [MobileMonitoringFailure.hostKeyChanged, .untrustedHost, .authentication,
                        .keychain, .missingCredential, .invalidPrivateKey, .trustStore, .configurationChanged] {
            let card = presentation(status: .failed, sample: start, manual: failure, error: failure)
            XCTAssertEqual(card.reason, "\(failure.message) · 已暂停自动重试")
            XCTAssertNil(card.latestAttemptText)
            XCTAssertEqual(card.openDetailText, "前往详情，刷新这台服务器")
            let later = presentation(status: .failed, sample: start, manual: failure, error: .timeout)
            XCTAssertEqual(later.reason, card.reason)
            XCTAssertEqual(later.latestAttemptText, "最近一次刷新 · \(MobileMonitoringFailure.timeout.message)")
            XCTAssertEqual(later.openDetailText, card.openDetailText)
        }
    }

    func testEffectiveIntervalMatchesTheForegroundScheduler() {
        XCTAssertNil(MobileMonitoringPresentation.effectiveInterval(-1))
        XCTAssertNil(MobileMonitoringPresentation.effectiveInterval(0))
        XCTAssertEqual(MobileMonitoringPresentation.effectiveInterval(1), 5)
        for interval in [5, 15, 30, 60, 120] {
            XCTAssertEqual(MobileMonitoringPresentation.effectiveInterval(interval), interval)
        }
    }

    func testPrivacyKeepsActionableReasonsAndRedactsNamesAndUnclassifiedMessages() {
        let host = "192.0.2.1"
        XCTAssertEqual(MobileMonitoringPresentation.displayName(name: "", host: host, hideIP: false), host)
        XCTAssertEqual(MobileMonitoringPresentation.displayName(name: " ", host: host, hideIP: true), "未命名服务器")
        XCTAssertFalse(MobileMonitoringPresentation.displayName(name: host, host: host, hideIP: true).contains(host))
        XCTAssertFalse(MobileMonitoringPresentation.displayName(name: "服务 \(host)", host: host, hideIP: true).contains(host))
        let error = NSError(domain: "monitor", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "password=example \(host)"
        ])
        let failure = MobileMonitoringFailure.classify(error)
        let card = presentation(status: .failed, sample: start, error: failure)
        XCTAssertEqual(card.reason, MobileMonitoringFailure.collection.message)
        let held = presentation(status: .failed, sample: start, manual: .keychain, error: failure)
        XCTAssertEqual(held.reason, "\(MobileMonitoringFailure.keychain.message) · 已暂停自动重试")
        XCTAssertEqual(held.latestAttemptText, "最近一次刷新 · \(MobileMonitoringFailure.collection.message)")
    }

    private func presentation(
        enabled: Bool = true,
        status: ServerConnectionStatus = .online,
        sample: Date?,
        persistedSuccess: Date? = nil,
        interval: Int = 15,
        foreground: Date? = nil,
        manual: MobileMonitoringFailure? = nil,
        error: MobileMonitoringFailure? = nil
    ) -> MobileMonitoringPresentation {
        MobileMonitoringPresentation(enabled: enabled, status: status, sample: sample,
                                     persistedSuccess: persistedSuccess, interval: interval,
                                     foregroundedAt: foreground, manualFailure: manual, error: error)
    }
}
