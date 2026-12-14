import AppKit
import SwiftData
import SwiftUI

struct DashboardOverviewView: View {
    @EnvironmentObject private var appState: AppState
    @SceneStorage("dashboard.filter.search") private var searchText = ""
    @SceneStorage("dashboard.filter.group.id") private var selectedGroupID = ""
    @SceneStorage("dashboard.filter.tag.id") private var selectedTagID = ""
    @SceneStorage("dashboard.filter.group") private var legacySelectedGroup = ""
    @SceneStorage("dashboard.filter.tag") private var legacySelectedTag = ""
    @SceneStorage("dashboard.sort") private var sortRawValue = ServerBrowserSort.name.rawValue
    @SceneStorage("dashboard.filter.monitoring") private var monitoringRawValue = ServerMonitorFilter.all.rawValue
    @Query(sort: \MachineGroupRecord.name) private var groups: [MachineGroupRecord]
    @Query(sort: \MachineTagRecord.name) private var tags: [MachineTagRecord]
    @State private var projectionCache = MachineBrowserProjectionCache()
    @FocusState private var searchFocused: Bool

    let servers: [ServerRecord]
    @Binding var scrollAnchor: UUID?
    let onSelect: (ServerRecord) -> Void
    let onOpenTerminal: (ServerRecord) -> Void
    let onAdd: () -> Void

    private func query(catalog: DashboardFilterCatalog) -> MachineBrowserQuery {
        MachineBrowserQuery(
            search: searchText,
            group: catalog.group(id: selectedGroupID)?.name ?? "",
            tag: catalog.tag(id: selectedTagID)?.name ?? "",
            monitoring: ServerMonitorFilter(rawValue: monitoringRawValue)?.rawValue
                ?? ServerMonitorFilter.all.rawValue,
            sort: ServerBrowserSort(rawValue: sortRawValue)?.rawValue
                ?? ServerBrowserSort.name.rawValue
        )
    }

    private func reconcileStoredFilters(with catalog: DashboardFilterCatalog) {
        let groupID = catalog.resolvedGroupID(selectedGroupID, legacyName: legacySelectedGroup)
        let tagID = catalog.resolvedTagID(selectedTagID, legacyName: legacySelectedTag)
        if selectedGroupID != groupID { selectedGroupID = groupID }
        if selectedTagID != tagID { selectedTagID = tagID }
        if !legacySelectedGroup.isEmpty { legacySelectedGroup = "" }
        if !legacySelectedTag.isEmpty { legacySelectedTag = "" }
    }

    var body: some View {
        GeometryReader { geometry in
            let metrics = MacWorkspaceMetrics(size: geometry.size)
            let inputs = servers.map { DashboardServerMetadataInput(server: $0) }
            let groupItems = groups.map { MachineBrowserGroup(id: $0.id, name: $0.name, parentID: $0.parentID) }
            let result = projectionCache.resolveDashboard(
                inputs: inputs,
                groups: groupItems,
                tags: tags.map { DashboardCatalogTag(id: $0.id, name: $0.name) },
                query: { self.query(catalog: $0) }
            )
            let catalog = result.catalog
            let resolvedQuery = result.query
            let visibleServers = result.indices.compactMap { index in
                servers.indices.contains(index) ? servers[index] : nil
            }
            ScrollView {
                VStack(alignment: .leading, spacing: metrics.sectionSpacing) {
                    AppleWorkspaceHeader(
                        title: "仪表盘",
                        subtitle: "服务器运行状况，一目了然。",
                        symbol: "gauge.with.dots.needle.50percent"
                    ) { EmptyView() }

                    if servers.isEmpty {
                        ContentUnavailableView {
                            Label("连接你的第一台服务器", systemImage: "server.rack")
                        } description: {
                            Text("集中查看资源状态，打开 SSH 终端，或管理远程文件。")
                        } actions: {
                            Button("添加服务器", systemImage: "plus", action: onAdd)
                                .buttonStyle(.borderedProminent)
                        }
                        .frame(maxWidth: .infinity, minHeight: metrics.isCompact ? 280 : 360)
                        .applePanel()
                    } else {
                        DashboardFleetSummary(
                            serverCount: servers.count,
                            state: appState.fleetSummaryState,
                            metrics: metrics
                        )

                        ServerBrowserControls(
                            catalog: catalog, search: $searchText, group: $selectedGroupID,
                            tag: $selectedTagID, sortRawValue: $sortRawValue,
                            monitoringRawValue: $monitoringRawValue,
                            compact: metrics.isNarrow, focus: $searchFocused
                        )

                        HStack {
                            Text("服务器概览")
                                .font(.headline)
                                .accessibilityAddTraits(.isHeader)
                            if resolvedQuery.hasFilters {
                                Text("\(DisplayFormat.integer(visibleServers.count)) / \(DisplayFormat.integer(servers.count)) 台")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Label(
                                appState.refreshInterval > 0
                                    ? "每 \(DisplayFormat.integer(Int(appState.refreshInterval))) 秒刷新"
                                    : "手动刷新",
                                systemImage: appState.refreshInterval > 0 ? "arrow.clockwise" : "pause.circle"
                            )
                                .font(.caption).foregroundStyle(.secondary)
                        }

                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: metrics.gridMinimumWidth), spacing: AppleDesign.Spacing.md, alignment: .top)],
                            alignment: .leading,
                            spacing: AppleDesign.Spacing.md
                        ) {
                            ForEach(visibleServers) { server in
                                VPSSummaryCard(
                                    server: server,
                                    runtime: appState.runtime(for: server),
                                    refreshInterval: appState.refreshInterval,
                                    metrics: metrics,
                                    onVisibilityChange: { visible in
                                        appState.setMonitorVisible(visible, serverID: server.id)
                                    },
                                    onSelect: { onSelect(server) },
                                    onOpenTerminal: { onOpenTerminal(server) },
                                    onRetry: { Task { await appState.refresh(server) } }
                                )
                                .id(server.id)
                            }
                        }
                        .scrollTargetLayout()
                        if visibleServers.isEmpty {
                            ContentUnavailableView {
                                Label("没有匹配的服务器", systemImage: "line.3.horizontal.decrease.circle")
                            } description: {
                                Text("筛选只影响显示，后台监控仍按原设置运行。")
                            } actions: {
                                Button("清除筛选") {
                                    searchText = ""
                                    selectedGroupID = ""
                                    selectedTagID = ""
                                    legacySelectedGroup = ""
                                    legacySelectedTag = ""
                                    monitoringRawValue = ServerMonitorFilter.all.rawValue
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 240)
                            .applePanel()
                        }
                    }
                }
                .macPageContent(metrics: metrics)
            }
            .scrollPosition(id: $scrollAnchor, anchor: .center)
            .toolbar { dashboardToolbar(compact: metrics.isNarrow) }
            .onChange(of: visibleServers.map(\.id)) { _, ids in
                if let scrollAnchor, !ids.contains(scrollAnchor) { self.scrollAnchor = ids.first }
            }
            .onAppear { reconcileStoredFilters(with: catalog) }
            .onChange(of: catalog.groups.map(\.id) + catalog.tags.map(\.id)) { _, _ in
                reconcileStoredFilters(with: catalog)
            }
        }
        .focusedSceneValue(\.browserSearchActions, servers.isEmpty ? nil : BrowserSearchActions {
            searchFocused = true
        })
    }

    @ToolbarContentBuilder
    private func dashboardToolbar(compact: Bool) -> some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                Task { await appState.refreshAll(servers) }
            } label: {
                Label("刷新全部", systemImage: "arrow.clockwise")
            }
            .disabled(servers.isEmpty)
            .help("刷新全部服务器")
            .accessibilityLabel("刷新全部服务器")
            .accessibilityIdentifier("dashboard.refresh.all")

            Menu {
                Button("仅重试失败的监控", systemImage: "arrow.clockwise.circle") {
                    Task { await appState.refreshAll(servers, failedOnly: true) }
                }
                if compact {
                    Divider()
                    Button("添加服务器", systemImage: "plus", action: onAdd)
                }
            } label: {
                Label("更多刷新选项", systemImage: "ellipsis.circle")
            }
            .disabled(servers.isEmpty && !compact)
            .help("更多刷新选项")
            .accessibilityLabel("更多刷新选项")
            .accessibilityIdentifier("dashboard.refresh.options")

            if !compact {
                Button("添加服务器", systemImage: "plus", action: onAdd)
                    .accessibilityIdentifier("dashboard.server.add")
            }
        }
    }
}

private struct DashboardFleetSummary: View {
    let serverCount: Int
    @ObservedObject var state: FleetMonitoringSummaryState
    let metrics: MacWorkspaceMetrics

    private var summary: FleetMonitoringSummary { state.value }
    private var pendingCount: Int { max(0, serverCount - summary.onlineCount - summary.issueCount) }

    var body: some View {
        AppleUnifiedPanel {
            HStack(alignment: .top, spacing: 0) {
                DashboardSummaryCard(
                    title: "全部服务器",
                    value: DisplayFormat.integer(serverCount),
                    subtitle: summary.onlineCount > 0
                        ? "在线平均 CPU \(DisplayFormat.percent(summary.averageCPU))"
                        : "等待资源采集",
                    icon: "server.rack", tint: .primary, metrics: metrics
                )
                Divider().padding(.vertical, metrics.cardPadding)
                DashboardSummaryCard(
                    title: "在线",
                    value: DisplayFormat.integer(summary.onlineCount),
                    subtitle: summary.refreshingCount > 0
                        ? "\(DisplayFormat.integer(summary.refreshingCount)) 台正在刷新"
                        : (pendingCount > 0 ? "\(DisplayFormat.integer(pendingCount)) 台等待检测" : "已完成状态检测"),
                    icon: "checkmark.circle", tint: .appLive, metrics: metrics
                )
                Divider().padding(.vertical, metrics.cardPadding)
                DashboardSummaryCard(
                    title: "需要关注",
                    value: DisplayFormat.integer(summary.issueCount),
                    subtitle: summary.issueCount > 0 ? "连接中断或认证异常" : "暂无已知连接异常",
                    icon: "exclamationmark.circle",
                    tint: summary.issueCount > 0 ? .appError : .secondary,
                    metrics: metrics
                )
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct DashboardSummaryCard: View {
    let title: String
    let value: String
    let subtitle: String
    let icon: String
    let tint: Color
    let metrics: MacWorkspaceMetrics

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.cardContentSpacing) {
            HStack(alignment: .firstTextBaseline, spacing: AppleDesign.Spacing.xs) {
                Label(title, systemImage: icon)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(title)
                Spacer(minLength: AppleDesign.Spacing.xs)
                Text(value)
                    .font((metrics.isCompact ? Font.title2 : .largeTitle).weight(.semibold))
                    .foregroundStyle(tint)
                    .monospacedDigit()
                    .fixedSize(horizontal: true, vertical: false)
            }
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(metrics.isCompact ? 1 : 2, reservesSpace: false)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(metrics.cardPadding)
        .accessibilityElement(children: .combine)
    }
}

struct DashboardMonitoringPresentation: Equatable {
    enum Activity: Equatable {
        case scheduled, paused, refreshing
    }

    let activity: Activity
    let hasSnapshot: Bool
    let failureSummary: String?

    init(monitoringEnabled: Bool, state: ServerRenderState) {
        hasSnapshot = state.hasSnapshot
        failureSummary = MachineStatusPresentation.failureSummary(state.error)
        if state.isRefreshing || (monitoringEnabled && state.status == .connecting) {
            activity = .refreshing
        } else {
            activity = monitoringEnabled ? .scheduled : .paused
        }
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

private struct VPSSummaryCard: View {
    let server: ServerRecord
    @ObservedObject var runtime: ServerRuntimeState
    let refreshInterval: TimeInterval
    let metrics: MacWorkspaceMetrics
    let onVisibilityChange: (Bool) -> Void
    let onSelect: () -> Void
    let onOpenTerminal: () -> Void
    let onRetry: () -> Void
    @AppStorage("hideIPInformation") private var hideIPInformation = false

    private var snapshot: ServerSnapshot { runtime.renderState.snapshot }
    private var status: ServerConnectionStatus { runtime.renderState.status }
    private var monitoringPresentation: DashboardMonitoringPresentation {
        .init(monitoringEnabled: server.enableDashboardMonitor, state: runtime.renderState)
    }

    var body: some View {
        let _ = PerformanceTrace.event(.dashboardCardBodyUpdate)
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onSelect) {
                VStack(alignment: .leading, spacing: metrics.cardContentSpacing) {
                    HStack {
                        Label(ServerBrowserQuery.effectiveGroupName(server.groupName), systemImage: "folder")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: AppleDesign.Spacing.xs)
                        ServerStatusBadge(status: status)
                    }
                    VStack(alignment: .leading, spacing: AppleDesign.Spacing.xxs) {
                        Text(server.displayName)
                            .font(.title3.weight(.semibold))
                            .lineLimit(1)
                            .help(server.displayName)
                        Text(hideIPInformation ? "[IP]" : server.host)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Label(server.tags.isEmpty ? " " : server.tags.joined(separator: " · "), systemImage: "tag")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            .opacity(server.tags.isEmpty ? 0 : 1)
                            .help(server.tags.joined(separator: " · "))
                            .accessibilityHidden(server.tags.isEmpty)
                    }

                    ZStack(alignment: .leading) {
                        VStack(alignment: .leading, spacing: metrics.cardContentSpacing) {
                            HStack(spacing: AppleDesign.Spacing.md) {
                                DashboardResourceMetric(title: "CPU", value: snapshot.cpuUsage)
                                DashboardResourceMetric(title: "内存", value: snapshot.memoryUsage)
                                DashboardResourceMetric(title: "磁盘", value: snapshot.diskUsage)
                            }
                            HStack(spacing: AppleDesign.Spacing.md) {
                                Label(DisplayFormat.speed(snapshot.downloadBytesPerSecond), systemImage: "arrow.down")
                                Label(DisplayFormat.speed(snapshot.uploadBytesPerSecond), systemImage: "arrow.up")
                            }
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        }
                        .opacity(runtime.renderState.hasSnapshot ? 1 : 0)
                        .accessibilityHidden(!runtime.renderState.hasSnapshot)
                        if !runtime.renderState.hasSnapshot {
                            HStack(spacing: AppleDesign.Spacing.sm) {
                                if monitoringPresentation.activity == .refreshing {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: monitoringPresentation.activity == .paused
                                          ? "pause.circle" : status == .failed ? "exclamationmark.circle" : "clock")
                                        .foregroundStyle(.secondary)
                                }
                                VStack(alignment: .leading, spacing: AppleDesign.Spacing.xxs) {
                                    Text(monitoringPresentation.placeholderTitle
                                         ?? (status == .failed ? "暂时无法采集" : "等待首次资源采集"))
                                        .font(.callout.weight(.medium))
                                        .lineLimit(1)
                                    if !metrics.isCompact {
                                        Text(monitoringPresentation.placeholderDetail ?? "采集完成后显示资源使用情况")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                        }
                    }
                }
                .padding(metrics.cardPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint("打开服务器监控详情")

            Divider().padding(.horizontal, metrics.cardPadding)

            HStack(spacing: AppleDesign.Spacing.xs) {
                Text(footerText)
                    .font(.caption)
                    .foregroundStyle(monitoringPresentation.showsFailure ||
                                     (monitoringPresentation.footerText == nil && (status == .failed || status == .offline))
                                     ? Color.appError : .secondary)
                    .lineLimit(1)
                    .help(footerText)
                if runtime.renderState.error != nil {
                    Button(action: onRetry) {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help("重试 \(server.displayName) 的监控")
                    .accessibilityLabel("重试 \(server.displayName) 的监控")
                }
                Spacer(minLength: AppleDesign.Spacing.xxs)
                Button(action: onOpenTerminal) {
                    Label("终端", systemImage: "terminal")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderless)
                .help("打开 \(server.displayName) 的 SSH 终端")
                .accessibilityLabel("打开 \(server.displayName) 的 SSH 终端")
            }
            .padding(metrics.cardPadding)
        }
        .applePanel(padding: 0, radius: AppleDesign.Radius.card)
        .appleInteractiveSurface()
        .onAppear { onVisibilityChange(true) }
        .onDisappear { onVisibilityChange(false) }
    }

    private var footerText: String {
        if let text = monitoringPresentation.footerText { return text }
        if let summary = MachineStatusPresentation.failureSummary(runtime.renderState.error) { return summary }
        if runtime.renderState.isStale(refreshInterval: refreshInterval) { return "数据已过期 · 保留上次结果" }
        guard runtime.renderState.hasSnapshot else { return server.verificationStatus.title }
        return "\(snapshot.distribution) · \(DisplayFormat.integer(snapshot.coreCount)) 核"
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

struct ServerDetailView: View {
    @EnvironmentObject private var appState: AppState

    let server: ServerRecord
    @ObservedObject var runtime: ServerRuntimeState
    @Binding var mode: DetailMode
    let backTitle: String
    let onBack: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void
    @State private var presentedOverlay: ServerDetailOverlay?

    private var snapshot: ServerSnapshot { runtime.renderState.snapshot }
    private var status: ServerConnectionStatus { runtime.renderState.status }

    var body: some View {
        VStack(spacing: 0) {
            ServerDetailHeader(
                server: server,
                runtime: runtime,
                status: status,
                mode: $mode,
                backTitle: backTitle,
                onBack: onBack,
                onEdit: onEdit,
                onDelete: onDelete,
                onEventLog: { presentedOverlay = .eventLog },
                onDiagnostics: { presentedOverlay = .diagnostics }
            )
            Divider().opacity(0.55)

            ServerMonitorLayoutView(server: server, runtime: runtime)
        }
        .background(Color.appGround)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .sheet(item: $presentedOverlay) { presentedOverlay in
            switch presentedOverlay {
            case .eventLog:
                EventLogView(
                    store: EventLogStore.shared,
                    serverID: server.id,
                    onDismiss: { self.presentedOverlay = nil }
                )
                .frame(minWidth: 560, idealWidth: 760, minHeight: 360, idealHeight: 500)
            case .diagnostics:
                DiagnosticsPreviewView(
                    text: runtime.renderState.diagnostics ?? "暂无诊断信息。",
                    onDismiss: { self.presentedOverlay = nil }
                ) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(
                        runtime.renderState.diagnostics ?? "",
                        forType: .string
                    )
                }
                .frame(minWidth: 420, idealWidth: 560, minHeight: 300, idealHeight: 420)
            }
        }
    }

}

private enum ServerDetailOverlay: String, Identifiable {
    case eventLog
    case diagnostics

    var id: String { rawValue }
}

private struct ServerDetailHeader: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.macWorkspaceMetrics) private var metrics

    let server: ServerRecord
    @ObservedObject var runtime: ServerRuntimeState
    let status: ServerConnectionStatus
    @Binding var mode: DetailMode
    let backTitle: String
    let onBack: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void
    let onEventLog: () -> Void
    let onDiagnostics: () -> Void

    private var headerSubtitle: String {
        let host = PrivacySettings.hideIPInformation ? "[IP]" : server.host
        var parts = ["\(server.username)@\(host):\(server.port)", server.verificationStatus.title]
        if server.lastLatencyMS > 0 {
            parts.append("\(DisplayFormat.integer(Int(server.lastLatencyMS))) ms")
        }
        if runtime.renderState.isStale(refreshInterval: appState.refreshInterval) {
            parts.append("数据已过期")
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    var body: some View {
        if mode == .terminal {
            terminalHeader
        } else {
            standardHeader
        }
    }

    private var terminalHeader: some View {
        HStack(spacing: AppleDesign.Spacing.sm) {
            Button(action: onBack) {
                Image(systemName: "chevron.backward")
            }
            .help("返回\(backTitle)")
            .accessibilityLabel("返回\(backTitle)")
            .keyboardShortcut("[", modifiers: .command)

            Text(server.displayName)
                .font(.headline)
                .lineLimit(1)
                .help(server.displayName)
                .frame(maxWidth: .infinity, alignment: .leading)

            Picker("视图", selection: $mode) {
                ForEach(DetailMode.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 190)

            Menu {
                Button("事件日志", systemImage: "list.bullet.rectangle", action: onEventLog)
                if runtime.renderState.diagnostics != nil {
                    Button("诊断", systemImage: "stethoscope", action: onDiagnostics)
                }
                Divider()
                Button("编辑服务器", systemImage: "pencil", action: onEdit)
                Button("删除服务器", systemImage: "trash", role: .destructive, action: onDelete)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("服务器操作")
            .accessibilityLabel("服务器操作")
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .padding(.horizontal, AppleDesign.Spacing.md)
        .padding(.vertical, AppleDesign.Spacing.xs)
        .background(Color.appGround)
    }

    private var standardHeader: some View {
        VStack(alignment: .leading, spacing: metrics.cardContentSpacing) {
            if metrics.isNarrow {
                HStack(spacing: AppleDesign.Spacing.sm) {
                    serverIdentity
                    ServerStatusBadge(status: status)
                }
                HStack(spacing: AppleDesign.Spacing.sm) {
                    modePicker
                    Spacer(minLength: AppleDesign.Spacing.xs)
                    serverActions
                }
            } else {
                HStack(spacing: AppleDesign.Spacing.sm) {
                    serverIdentity
                    ServerStatusBadge(status: status)
                    modePicker
                    serverActions
                }
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .padding(.horizontal, metrics.pagePadding)
        .padding(.vertical, metrics.pageHeaderPadding)
        .background(Color.appGround)
    }

    private var serverIdentity: some View {
        HStack(spacing: AppleDesign.Spacing.sm) {
            Button(action: onBack) {
                Image(systemName: "chevron.backward")
            }
            .help("返回\(backTitle)")
            .accessibilityLabel("返回\(backTitle)")
            .keyboardShortcut("[", modifiers: .command)

            VStack(alignment: .leading, spacing: AppleDesign.Spacing.xxs) {
                Text(server.displayName)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                    .help(server.displayName)
                Text(headerSubtitle)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(headerSubtitle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var modePicker: some View {
        Picker("视图", selection: $mode) {
            ForEach(DetailMode.allCases) { item in
                Text(item.title).tag(item)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 230)
    }

    private var serverActions: some View {
        Menu {
            Button("事件日志", systemImage: "list.bullet.rectangle", action: onEventLog)
            if runtime.renderState.diagnostics != nil {
                Button("诊断", systemImage: "stethoscope", action: onDiagnostics)
            }
            Divider()
            Button("编辑服务器", systemImage: "pencil", action: onEdit)
            Button("删除服务器", systemImage: "trash", role: .destructive, action: onDelete)
        } label: {
            Label("更多", systemImage: "ellipsis.circle")
        }
        .fixedSize()
        .help("服务器操作")
    }
}
