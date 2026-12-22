import SwiftUI

/// Presentation only. An old sample never changes connection status, failure
/// counts, or whether a machine belongs in a retry batch.
struct MobileMonitoringPresentation {
    enum State: Equatable, Sendable {
        case paused, pending, current, updating, stale, failed, offline
    }

    let enabled: Bool
    let status: ServerConnectionStatus
    let sample: Date?
    let persistedSuccess: Date?
    let interval: Int
    let foregroundedAt: Date?
    let manualFailure: MobileMonitoringFailure?
    let error: MobileMonitoringFailure?

    static func effectiveInterval(_ preference: Int) -> Int? {
        preference > 0 ? max(5, preference) : nil
    }

    var expiresAt: Date? {
        guard enabled, let sample, let seconds = Self.effectiveInterval(interval),
              status == .online, manualFailure == nil, error == nil else { return nil }
        let baseline = max(sample, foregroundedAt ?? sample)
        return baseline.addingTimeInterval(max(60, 3 * TimeInterval(seconds)))
    }

    func state(at now: Date) -> State {
        guard enabled else { return .paused }
        if status == .offline { return .offline }
        if status == .failed || error != nil { return .failed }
        // A timestamp persisted by an earlier session is useful context, but
        // it does not mean we have a live sample for this machine.
        guard status == .online, let sample, manualFailure == nil else { return .pending }
        if let expiresAt {
            if now >= expiresAt { return .stale }
            if let foregroundedAt, foregroundedAt > sample { return .updating }
        }
        return .current
    }

    var lastSuccessText: String? {
        guard let date = sample ?? persistedSuccess else { return nil }
        return "上次成功 \(date.formatted(date: .numeric, time: .standard))"
    }

    var reason: String? {
        if let manualFailure { return "\(manualFailure.message) · 已暂停自动重试" }
        if let error { return error.message }
        return status == .failed ? MobileMonitoringFailure.collection.message : nil
    }

    var latestAttemptText: String? {
        guard let manualFailure, let error, error != manualFailure else { return nil }
        return "最近一次刷新 · \(error.message)"
    }

    var openDetailText: String? {
        manualFailure == nil ? nil : "前往详情，刷新这台服务器"
    }

    static func displayName(name: String, host: String, hideIP: Bool) -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hideIP else { return name.isEmpty ? host : name }
        guard !name.isEmpty else { return "未命名服务器" }
        guard name != host.trimmingCharacters(in: .whitespacesAndNewlines) else { return "[地址已隐藏]" }
        return DiagnosticRedactor.redact(name, hideIP: true)
    }
}

// An isolated hosting test can measure the actual text laid out by SwiftUI.
// Production does not enable the preference or insert any geometry readers.
private struct MeasureMobileMonitoringLayout: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var measureMobileMonitoringLayout: Bool {
        get { self[MeasureMobileMonitoringLayout.self] }
        set { self[MeasureMobileMonitoringLayout.self] = newValue }
    }
}

enum MobileMonitoringLayoutPart: Hashable, Sendable {
    case lastSuccess, reason, openDetail, refresh
}

struct MobileMonitoringLayoutValue: Equatable, Sendable {
    let frame: CGRect
    let localSize: CGSize
    let text: String
    let isEnabled: Bool
}

struct MobileMonitoringLayoutKey: PreferenceKey {
    static let coordinateSpace = "mobile.monitor.layout"
    static let defaultValue: [MobileMonitoringLayoutPart: MobileMonitoringLayoutValue] = [:]

    static func reduce(value: inout [MobileMonitoringLayoutPart: MobileMonitoringLayoutValue],
                       nextValue: () -> [MobileMonitoringLayoutPart: MobileMonitoringLayoutValue]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private struct MobileMonitoringLayoutProbe: ViewModifier {
    @Environment(\.measureMobileMonitoringLayout) private var measure
    @Environment(\.isEnabled) private var enabled
    let part: MobileMonitoringLayoutPart
    let text: String

    func body(content: Content) -> some View {
        content.background {
            if measure {
                GeometryReader { geometry in
                    let frame = geometry.frame(in: .named(MobileMonitoringLayoutKey.coordinateSpace))
                    Color.clear.preference(key: MobileMonitoringLayoutKey.self, value: [
                        part: MobileMonitoringLayoutValue(
                            frame: frame, localSize: geometry.size, text: text, isEnabled: enabled
                        )
                    ])
                }
            }
        }
    }
}

extension View {
    func monitoringLayoutProbe(_ part: MobileMonitoringLayoutPart, text: String) -> some View {
        modifier(MobileMonitoringLayoutProbe(part: part, text: text))
    }
}
