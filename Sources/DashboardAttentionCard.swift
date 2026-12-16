import SwiftUI

struct DashboardMonitoringPresentation: Equatable {
    enum Activity: Equatable {
        case scheduled, paused, refreshing
    }

    let activity: Activity
    let hasSnapshot: Bool
    let attention: MonitoringAttention
    let action: MonitoringAttentionAction?
    let lastSuccess: Date?
    let retainedDataLabel: String?
    let showsManualRefresh: Bool
    let canRequestSample: Bool
    private(set) var failureSummary: String?

    /// Preserve the pre-attention activity/placeholder contract for legacy callers.
    /// Dashboard cards use the typed initializer below, never an error string.
    init(monitoringEnabled: Bool, state: ServerRenderState) {
        let attention = MonitoringAttention.resolve(
            monitoringEnabled: monitoringEnabled, failure: state.monitoringFailure,
            hasSample: state.hasSnapshot, isStale: false
        )
        self.init(attention: attention, state: state)
        if failureSummary == nil {
            failureSummary = MachineStatusPresentation.failureSummary(state.error)
        }
    }

    init(
        attention: MonitoringAttention,
        state: ServerRenderState,
        manualOnly: Bool = false,
        isSuspended: Bool = false
    ) {
        self.attention = attention
        hasSnapshot = state.hasSnapshot
        lastSuccess = state.lastSuccessfulMonitorAt ?? (hasSnapshot ? state.snapshot.capturedAt : nil)
        if hasSnapshot && (attention != .healthy || isSuspended) {
            let pausedResult = attention == .paused && state.monitoringFailure == nil && !isSuspended
            retainedDataLabel = pausedResult ? "上次结果" : "旧数据"
        } else {
            retainedDataLabel = nil
        }
        if state.isRefreshing || (attention != .paused && state.status == .connecting) {
            activity = .refreshing
        } else {
            activity = attention == .paused ? .paused : .scheduled
        }
        // A paused monitor is outside the filter. A failed one-shot sample can
        // still require a credential or trust review before another attempt.
        if case .failed(let failure) = attention {
            failureSummary = failure.summary
        } else if attention == .paused {
            failureSummary = state.monitoringFailure?.summary
        }
        if attention == .paused, let failure = state.monitoringFailure, !failure.allowsAutomaticRetry {
            action = failure.action
        } else {
            action = attention.action
        }
        showsManualRefresh = action == nil && (attention == .paused || manualOnly)
        canRequestSample = !isSuspended && activity != .refreshing && (showsManualRefresh || action == .retry)
    }

    var statusText: String {
        attention == .waiting && hasSnapshot ? "等待新采集" : attention.summary
    }

    var pausedFailureText: String? {
        guard attention == .paused, let failureSummary else { return nil }
        return "上次采集失败 · \(failureSummary)"
    }

    var reviewTitle: String? {
        switch action {
        case .trustedHosts: "打开详情，手动刷新并核对指纹"
        case .checkCredentials: "核实凭据后，打开详情手动刷新"
        case .retry, nil: nil
        }
    }

    func lastSuccessText(now: Date = .now) -> String {
        guard let lastSuccess else { return "尚无成功记录" }
        guard lastSuccess > .distantPast, lastSuccess <= now else { return "上次成功 · 时间未知" }
        return "上次成功 \(lastSuccess.formatted(date: .numeric, time: .standard))"
    }

    /// A blank name normally falls back to the host. Apply the same privacy
    /// rule to the title, tooltips, VoiceOver actions and history sheet.
    static func displayName(name: String, host: String, hideIPInformation: Bool) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hideIPInformation else { return trimmed.isEmpty ? host : trimmed }
        guard !trimmed.isEmpty, trimmed != host.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return "[IP]"
        }
        return DiagnosticRedactor.redact(trimmed, hideIP: true)
    }

    var placeholderTitle: String? {
        switch activity {
        case .refreshing: "正在刷新资源"
        case .paused: "自动监控已暂停"
        case .scheduled: nil
        }
    }

    var placeholderDetail: String? {
        switch activity {
        case .refreshing: "采集完成后显示资源使用情况"
        case .paused: "可手动刷新，或在机器页启用监控"
        case .scheduled: nil
        }
    }

    var footerText: String? {
        let text: String
        switch activity {
        case .refreshing: text = "正在刷新"
        case .paused:
            text = "自动监控已暂停" + (failureSummary.map { " · 最近采集失败：\($0)" } ?? "")
        case .scheduled: return nil
        }
        return hasSnapshot ? "\(text) · 保留上次结果" : text
    }

    var showsFailure: Bool { activity != .refreshing && failureSummary != nil }
}

struct VPSSummaryCard: View {
    let server: ServerRecord
    @ObservedObject var runtime: ServerRuntimeState
    let refreshInterval: TimeInterval
    let metrics: MacWorkspaceMetrics
    let onVisibilityChange: (Bool) -> Void
    let onSelect: () -> Void
    let onOpenTerminal: () -> Void
    let onRetry: () -> Void
    let onCheckCredentials: () -> Void
    let onReviewTrustedHosts: () -> Void
    let onShowHistory: () -> Void
    let onRefresh: () -> Void
    let attention: MonitoringAttention
    let isSuspended: Bool
    @AppStorage("hideIPInformation") private var hideIPInformation = false

    private var snapshot: ServerSnapshot { runtime.renderState.snapshot }

    var body: some View {
        let _ = PerformanceTrace.event(.dashboardCardBodyUpdate)
        let displayName = DashboardMonitoringPresentation.displayName(
            name: server.name, host: server.host, hideIPInformation: hideIPInformation
        )
        let presentation = DashboardMonitoringPresentation(
            attention: attention, state: runtime.renderState,
            manualOnly: refreshInterval <= 0, isSuspended: isSuspended
        )
        let lastSuccess = presentation.lastSuccessText()
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: metrics.cardContentSpacing) {
                statusHeader(presentation)
                Button(action: onSelect) {
                    VStack(alignment: .leading, spacing: metrics.cardContentSpacing) {
                        hostDetails(displayName: displayName)
                        if presentation.hasSnapshot {
                            resourceReadings
                        } else {
                            placeholder(presentation)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityValue(
                    [presentation.statusText, presentation.pausedFailureText, presentation.retainedDataLabel, lastSuccess]
                        .compactMap { $0 }.joined(separator: "，")
                )
                .accessibilityHint("打开服务器监控详情")
                .accessibilityIdentifier(identifier("detail"))
                sampleInfo(presentation, lastSuccess: lastSuccess)
                if let title = presentation.reviewTitle {
                    Button(action: onSelect) {
                        Text(title)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.caption)
                    .buttonStyle(.link)
                    .help("仅打开这台服务器的监控详情。请在详情中手动刷新。")
                    .accessibilityHint("只打开详情，不会发起连接。")
                    .accessibilityIdentifier(identifier("review"))
                }
            }
            .padding(metrics.cardPadding)

            Divider().padding(.horizontal, metrics.cardPadding)
            HStack(spacing: AppleDesign.Spacing.xs) {
                monitorAction(presentation, displayName: displayName)
                    .fixedSize()
                Spacer(minLength: 0)
                navigationActions(displayName: displayName)
            }
            .controlSize(.small)
            .padding(.horizontal, metrics.cardPadding)
            .padding(.vertical, metrics.cardContentSpacing)
        }
        .applePanel(padding: 0, radius: AppleDesign.Radius.card)
        .appleInteractiveSurface()
        .onAppear { onVisibilityChange(true) }
        .onDisappear { onVisibilityChange(false) }
    }

    private var statusAppearance: (symbol: String, tint: Color) {
        switch attention {
        case .healthy: ("checkmark.circle.fill", .appLive)
        case .waiting: ("clock", .secondary)
        case .paused: ("pause.circle", .secondary)
        case .stale: ("clock.badge.exclamationmark", .appWarning)
        case .failed(.authentication), .failed(.keychainCancelled), .failed(.keychainUnavailable):
            ("key.fill", .appError)
        case .failed(.hostKeyChanged), .failed(.hostKeyUntrusted): ("exclamationmark.shield.fill", .appError)
        case .failed: ("exclamationmark.circle.fill", .appError)
        }
    }

    private func statusHeader(_ presentation: DashboardMonitoringPresentation) -> some View {
        VStack(alignment: .leading, spacing: AppleDesign.Spacing.xxs) {
            HStack(spacing: AppleDesign.Spacing.xxs) {
                Image(systemName: statusAppearance.symbol)
                    .foregroundStyle(statusAppearance.tint)
                    .accessibilityHidden(true)
                Text(presentation.statusText)
                    .font(.callout.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(presentation.statusText)
                    .accessibilityIdentifier(identifier("status"))
                Spacer(minLength: AppleDesign.Spacing.xxs)
                if let label = presentation.retainedDataLabel {
                    Text(label)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, AppleDesign.Spacing.xs)
                        .padding(.vertical, AppleDesign.Spacing.xxs)
                        .background(.quaternary, in: Capsule())
                        .fixedSize()
                        .help("下方资源读数来自上次成功采集")
                        .accessibilityLabel(label)
                        .accessibilityIdentifier(identifier("retained"))
                }
            }
            if let explanation = presentation.pausedFailureText {
                Text(explanation)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func hostDetails(displayName: String) -> some View {
        let group = metadata(ServerBrowserQuery.effectiveGroupName(server.groupName))
        let tags = metadata(server.tags.joined(separator: " · "))
        return VStack(alignment: .leading, spacing: AppleDesign.Spacing.xxs) {
            HStack(spacing: AppleDesign.Spacing.xs) {
                Text(displayName)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                    .help(displayName)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            HStack(spacing: AppleDesign.Spacing.xs) {
                Text(hideIPInformation ? "[IP]" : server.host)
                    .font(.caption.monospaced())
                    .truncationMode(.middle)
                if runtime.renderState.hasSnapshot {
                    let system = "\(metadata(snapshot.distribution)) · \(DisplayFormat.integer(snapshot.coreCount)) 核"
                    Spacer(minLength: 0)
                    Text(system)
                        .font(.caption)
                        .help(system)
                }
            }
            .lineLimit(1)
            .foregroundStyle(.secondary)
            HStack(spacing: AppleDesign.Spacing.sm) {
                Label(group, systemImage: "folder").help(group)
                if !tags.isEmpty {
                    Label(tags, systemImage: "tag").help(tags)
                }
            }
            .lineLimit(1)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var resourceReadings: some View {
        let download = DisplayFormat.speed(snapshot.downloadBytesPerSecond)
        let upload = DisplayFormat.speed(snapshot.uploadBytesPerSecond)
        return VStack(alignment: .leading, spacing: metrics.cardContentSpacing) {
            HStack(spacing: metrics.cardContentSpacing) {
                DashboardResourceMetric(title: "CPU", value: snapshot.cpuUsage)
                DashboardResourceMetric(title: "内存", value: snapshot.memoryUsage)
                DashboardResourceMetric(title: "磁盘", value: snapshot.diskUsage)
            }
            HStack(spacing: AppleDesign.Spacing.md) {
                Label(download, systemImage: "arrow.down")
                    .accessibilityLabel("下载 \(download)")
                Label(upload, systemImage: "arrow.up")
                    .accessibilityLabel("上传 \(upload)")
            }
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
    }

    private func placeholder(_ presentation: DashboardMonitoringPresentation) -> some View {
        HStack(spacing: AppleDesign.Spacing.xs) {
            Image(systemName: "chart.bar")
                .accessibilityHidden(true)
            if let detail = presentation.placeholderDetail,
               presentation.activity == .refreshing || presentation.showsManualRefresh {
                Text(detail)
            } else if presentation.showsManualRefresh {
                Text("手动刷新后显示资源使用情况")
            } else {
                Text("暂无资源快照")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(minHeight: metrics.isCompact ? 52 : 68, alignment: .leading)
        .help(presentation.placeholderTitle ?? presentation.statusText)
    }

    private func sampleInfo(_ presentation: DashboardMonitoringPresentation, lastSuccess: String) -> some View {
        HStack(spacing: AppleDesign.Spacing.xxs) {
            Text(lastSuccess)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .help(presentation.footerText ?? lastSuccess)
                .accessibilityLabel(lastSuccess)
                .accessibilityIdentifier(identifier("lastSuccess"))
            if presentation.activity == .refreshing {
                Spacer(minLength: 0)
                ProgressView().controlSize(.mini).accessibilityHidden(true)
                Text("正在刷新")
                    .fixedSize()
                    .accessibilityIdentifier(identifier("busy"))
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private func monitorAction(
        _ presentation: DashboardMonitoringPresentation, displayName: String
    ) -> some View {
        switch presentation.action {
        case .retry:
            Button(MonitoringAttentionAction.retry.title, systemImage: "arrow.clockwise", action: onRetry)
                .disabled(!presentation.canRequestSample)
                .help(isSuspended ? "本机监控已挂起，恢复后可重试" : "重试 \(displayName) 的监控")
                .accessibilityLabel("重试 \(displayName) 的监控")
                .accessibilityIdentifier(identifier("retry"))
        case .checkCredentials:
            Button(MonitoringAttentionAction.checkCredentials.title, systemImage: "key", action: onCheckCredentials)
                .help("编辑 \(displayName) 的连接与凭据")
                .accessibilityLabel("检查凭据，\(displayName)")
                .accessibilityIdentifier(identifier("credentials"))
        case .trustedHosts:
            Button(MonitoringAttentionAction.trustedHosts.title, systemImage: "shield", action: onReviewTrustedHosts)
                .help("查看已存的指纹。可在服务器详情中手动刷新，核对新指纹后再确认。")
                .accessibilityLabel("查看可信主机，核对 \(displayName) 的指纹")
                .accessibilityHint("可在服务器详情中手动刷新，核对新指纹后再确认。")
                .accessibilityIdentifier(identifier("trustedHosts"))
        case nil:
            if presentation.showsManualRefresh {
                Button("刷新一次", systemImage: "arrow.clockwise", action: onRefresh)
                    .disabled(!presentation.canRequestSample)
                    .help(isSuspended ? "本机监控已挂起，恢复后可刷新" : "仅刷新 \(displayName) 一次，保留当前监控设置")
                    .accessibilityLabel("手动刷新 \(displayName) 一次")
                    .accessibilityIdentifier(identifier("refresh"))
            }
        }
    }

    private func navigationActions(displayName: String) -> some View {
        HStack(spacing: AppleDesign.Spacing.sm) {
            Button(action: onShowHistory) {
                ViewThatFits(in: .horizontal) {
                    Label("历史", systemImage: "chart.xyaxis.line").fixedSize()
                    Text("历史").fixedSize()
                }
            }
            .help("查看 \(displayName) 的监控历史")
            .accessibilityLabel("查看 \(displayName) 的监控历史")
            .accessibilityIdentifier(identifier("history"))
            Button(action: onOpenTerminal) {
                ViewThatFits(in: .horizontal) {
                    Label("终端", systemImage: "terminal").fixedSize()
                    Text("终端").fixedSize()
                }
            }
            .help("打开 \(displayName) 的 SSH 终端")
            .accessibilityLabel("打开 \(displayName) 的 SSH 终端")
            .accessibilityIdentifier(identifier("terminal"))
        }
        .buttonStyle(.borderless)
        .font(.caption.weight(.medium))
    }

    private func identifier(_ component: String) -> String {
        "dashboard.card.\(component).\(server.id.uuidString)"
    }

    private func metadata(_ text: String) -> String {
        hideIPInformation ? DiagnosticRedactor.redact(text, hideIP: true) : text
    }
}

private struct DashboardResourceMetric: View {
    let title: String
    let value: Double

    var body: some View {
        VStack(alignment: .leading, spacing: AppleDesign.Spacing.xs) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(DisplayFormat.percent(value))
                .font(.title3.weight(.semibold))
                .monospacedDigit()
            MonitorLinearGauge(value: value)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
