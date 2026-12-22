import AppKit
import Combine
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
    @Query(sort: \MachineGroupRecord.name) private var groups: [MachineGroupRecord]
    @Query(sort: \MachineTagRecord.name) private var tags: [MachineTagRecord]
    @State private var projectionCache = MachineBrowserProjectionCache()
    @State private var historyTarget: DashboardHistoryTarget?
    @State private var showingRetryDetails = false
    @State private var retryDestination: DashboardRetryDestination?
    @FocusState private var searchFocused: Bool

    let servers: [ServerRecord]
    @Binding var scrollAnchor: UUID?
    @Binding var retries: DashboardRetryState
    let onSelect: (ServerRecord) -> Void
    let onOpenTerminal: (ServerRecord) -> Void
    let onCheckCredentials: (ServerRecord) -> Void
    let onReviewTrustedHosts: (ServerRecord) -> Void
    let onAdd: () -> Void

    private func query(catalog: DashboardFilterCatalog) -> MachineBrowserQuery {
        let groupID = catalog.resolvedGroupID(selectedGroupID, legacyName: legacySelectedGroup)
        let tagID = catalog.resolvedTagID(selectedTagID, legacyName: legacySelectedTag)
        return MachineBrowserQuery(
            search: searchText,
            group: catalog.group(id: groupID)?.name ?? "",
            tag: catalog.tag(id: tagID)?.name ?? "",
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
            let result = projectionCache.resolveDashboardScope(
                inputs: inputs,
                groups: groupItems,
                tags: tags.map { DashboardCatalogTag(id: $0.id, name: $0.name) },
                query: { self.query(catalog: $0) }
            )
            let catalog = result.projection.catalog
            DashboardLiveResults(
                clock: appState.attentionClock,
                scope: result.scope
            ) { selection, monitoring in
                page(
                    metrics: metrics,
                    catalog: catalog,
                    hasFilters: result.projection.query.hasFilters || monitoring.wrappedValue != ServerMonitorFilter.all.rawValue,
                    scope: result.scope,
                    selection: selection,
                    monitoring: monitoring
                )
            }
            .onAppear { reconcileStoredFilters(with: catalog) }
            .onChange(of: catalog.groups.map(\.id) + catalog.tags.map(\.id)) { _, _ in
                reconcileStoredFilters(with: catalog)
            }
            .onChange(of: inputs.map(\.id)) { _, ids in
                if let historyTarget, !ids.contains(historyTarget.id) { self.historyTarget = nil }
            }
        }
        // A recovered host can leave the filtered grid while its history is open.
        .sheet(item: $historyTarget) { target in
            MonitoringHistoryView(serverID: target.id, serverName: target.name, runtime: target.runtime)
                .environmentObject(appState)
        }
        .sheet(isPresented: $showingRetryDetails, onDismiss: followRetryDestination) {
            DashboardRetryDetails(retries: $retries, servers: servers) { destination in
                retryDestination = destination
                showingRetryDetails = false
            }
        }
        .focusedSceneValue(\.browserSearchActions, servers.isEmpty ? nil : BrowserSearchActions {
            searchFocused = true
        })
    }

    // Dismiss before opening an editor or history sheet. Check again here:
    // this window's batch or the target may have changed during dismissal.
    private func followRetryDestination() {
        guard let destination = retryDestination else { return }
        retryDestination = nil
        guard let record = retries.latest, record.id == destination.batchID,
              let server = servers.first(where: { !$0.isDeleted && $0.id == destination.serverID }),
              let generation = appState.confirmedMonitoringGeneration(for: server),
              let presentation = destination.resolve(
                in: record, server: server, generation: generation,
                hideIPInformation: PrivacySettings.hideIPInformation
              ) else { return }
        switch destination.action {
        case .detail: onSelect(server)
        case .history:
            historyTarget = DashboardHistoryTarget(
                id: server.id, name: presentation.name, runtime: appState.runtime(for: server)
            )
        case .credentials: onCheckCredentials(server)
        case .trustedHosts: onReviewTrustedHosts(server)
        }
    }

    private func page(
        metrics: MacWorkspaceMetrics,
        catalog: DashboardFilterCatalog,
        hasFilters: Bool,
        scope: DashboardAttentionScope,
        selection: DashboardAttentionSelection,
        monitoring: Binding<String>
    ) -> some View {
        let visibleServers = selection.indices.map { servers[$0] }
        let clock = appState.attentionClock
        return ScrollView {
            VStack(alignment: .leading, spacing: metrics.sectionSpacing) {
                AppleWorkspaceHeader(
                    title: "仪表盘",
                    subtitle: "服务器运行状况，一目了然。",
                    symbol: "gauge.with.dots.needle.50percent"
                ) { EmptyView() }

                if servers.isEmpty {
                    retrySummary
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
                    if clock.isOffline {
                        Label("本机网络不可用，监控和重试已暂停。已保留最近的监控状态。", systemImage: "wifi.slash")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("dashboard.attention.offline")
                    }
                    DashboardFleetSummary(
                        serverCount: servers.count,
                        attentionCount: clock.attentionIDs.count,
                        state: appState.fleetSummaryState,
                        metrics: metrics
                    )

                    ServerBrowserControls(
                        catalog: catalog, search: $searchText, group: $selectedGroupID,
                        tag: $selectedTagID, sortRawValue: $sortRawValue,
                        monitoringRawValue: monitoring,
                        compact: metrics.isNarrow, focus: $searchFocused
                    )

                    retrySummary

                    HStack {
                        Text("服务器概览")
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        if hasFilters {
                            Text("\(DisplayFormat.integer(visibleServers.count)) / \(DisplayFormat.integer(servers.count)) 台")
                                .font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("dashboard.visible.count")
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
                                onRetry: {
                                    guard let generation = appState.monitoringGeneration(for: server) else { return }
                                    let id = server.id
                                    Task { await appState.retryMonitoring(serverIDs: [id], generations: [id: generation]) }
                                },
                                onCheckCredentials: { onCheckCredentials(server) },
                                onReviewTrustedHosts: { onReviewTrustedHosts(server) },
                                onShowHistory: {
                                    historyTarget = DashboardHistoryTarget(
                                        id: server.id,
                                        name: DashboardMonitoringPresentation.displayName(
                                            name: server.name, host: server.host,
                                            hideIPInformation: PrivacySettings.hideIPInformation
                                        ),
                                        runtime: appState.runtime(for: server)
                                    )
                                },
                                onRefresh: { Task { await appState.refresh(server) } },
                                attention: clock.attention(for: server.id),
                                isSuspended: clock.isSuspended
                            )
                            .id(server.id)
                        }
                    }
                    .scrollTargetLayout()
                    if visibleServers.isEmpty {
                        let attentionOnly = DashboardMonitorFilter(monitoring.wrappedValue) == .attention
                        let emptyLabel = Group {
                            if attentionOnly {
                                Label("当前范围内没有需要处理的服务器", systemImage: "checkmark.circle")
                                    .accessibilityElement(children: .combine)
                                    .accessibilityIdentifier("dashboard.attention.empty")
                            } else {
                                Label("没有匹配的服务器", systemImage: "line.3.horizontal.decrease.circle")
                            }
                        }
                        let clear = Button("清除筛选") {
                            searchText = ""
                            selectedGroupID = ""
                            selectedTagID = ""
                            legacySelectedGroup = ""
                            legacySelectedTag = ""
                            monitoring.wrappedValue = ServerMonitorFilter.all.rawValue
                        }
                        .accessibilityIdentifier("dashboard.attention.clear")
                        if metrics.isCompact {
                            HStack {
                                emptyLabel.fixedSize(horizontal: false, vertical: true)
                                Spacer()
                                clear.fixedSize()
                            }
                            .applePanel()
                        } else {
                            ContentUnavailableView {
                                emptyLabel
                            } description: {
                                Text("筛选只影响显示，后台监控仍按原设置运行。")
                            } actions: {
                                clear
                            }
                            .frame(maxWidth: .infinity, minHeight: 240)
                            .applePanel()
                        }
                    }
                }
            }
            .macPageContent(metrics: metrics)
        }
        .scrollPosition(id: $scrollAnchor, anchor: .center)
        .toolbar {
            dashboardToolbar(compact: metrics.isCompact, scope: scope, selection: selection, monitoring: monitoring)
        }
        .onChange(of: selection.visibleIDs) { _, ids in
            if let scrollAnchor, !ids.contains(scrollAnchor) { self.scrollAnchor = ids.first }
        }
    }

    @ViewBuilder private var retrySummary: some View {
        if let record = retries.latest, record.isRunning || retries.summary != nil {
            HStack(spacing: AppleDesign.Spacing.sm) {
                Text(verbatim: "上次批量重试 · \(record.resultText)")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("dashboard.attention.result")
                Spacer(minLength: AppleDesign.Spacing.xs)
                Button("查看明细") { showingRetryDetails = true }
                    .fixedSize()
                    .accessibilityIdentifier("dashboard.retry.details.open")
                if !record.isRunning {
                    Button("关闭重试摘要", systemImage: "xmark") { retries.dismissSummary() }
                        .labelStyle(.iconOnly)
                        .help("关闭摘要，可在更多刷新选项中重看结果")
                        .accessibilityIdentifier("dashboard.retry.details.dismissSummary")
                }
            }
            .buttonStyle(.borderless)
            .font(.callout)
        }
    }

    @ToolbarContentBuilder
    private func dashboardToolbar(
        compact: Bool,
        scope: DashboardAttentionScope,
        selection: DashboardAttentionSelection,
        monitoring: Binding<String>
    ) -> some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if !servers.isEmpty {
                DashboardAttentionButton(count: selection.attentionIDs.count, compact: compact, monitoring: monitoring)
                DashboardRetryButton(
                    retries: $retries,
                    servers: servers,
                    scope: scope,
                    monitoring: monitoring.wrappedValue,
                    selection: selection,
                    compact: compact,
                    isSuspended: appState.attentionClock.isSuspended
                )
            }

            Button {
                Task { await appState.refreshAll(servers) }
            } label: {
                Label("刷新全部", systemImage: "arrow.clockwise")
            }
            .disabled(servers.isEmpty || appState.attentionClock.isSuspended)
            .labelStyle(.iconOnly)
            .help("刷新全部服务器")
            .accessibilityLabel("刷新全部服务器")
            .accessibilityIdentifier("dashboard.refresh.all")

            Menu {
                Button("仅重试失败的监控", systemImage: "arrow.clockwise.circle") {
                    Task { await appState.refreshAll(servers, failedOnly: true) }
                }
                .disabled(servers.isEmpty || appState.attentionClock.isSuspended)
                Button("上次重试结果", systemImage: "list.bullet.rectangle") { showingRetryDetails = true }
                    .disabled(retries.latest == nil)
                    .accessibilityIdentifier("dashboard.retry.details.reopen")
                if compact {
                    Divider()
                    Button("添加服务器", systemImage: "plus", action: onAdd)
                }
            } label: {
                Label("更多刷新选项", systemImage: "ellipsis.circle")
            }
            .disabled(servers.isEmpty && !compact && retries.latest == nil)
            .labelStyle(.iconOnly)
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

private struct DashboardHistoryTarget: Identifiable {
    let id: UUID
    let name: String
    let runtime: ServerRuntimeState
}

/// A burst of hosts can change together on wake or batch retry. Preserve the
/// trailing update while bounding grid invalidation, without delaying the clock
/// itself or individual runtime publications.
private final class DashboardGridUpdates: ObservableObject {
    let clock: MonitoringAttentionClock
    let objectWillChange: AnyPublisher<Void, Never>

    @MainActor init(clock: MonitoringAttentionClock) {
        self.clock = clock
        objectWillChange = clock.objectWillChange
            .throttle(for: .milliseconds(250), scheduler: RunLoop.main, latest: true)
            .eraseToAnyPublisher()
    }
}

/// Observe live status and switch monitoring filters below the SwiftData query.
private struct DashboardLiveResults<Content: View>: View {
    @StateObject private var updates: DashboardGridUpdates
    @SceneStorage("dashboard.filter.monitoring") private var monitoring = ServerMonitorFilter.all.rawValue
    let scope: DashboardAttentionScope
    let content: @MainActor (DashboardAttentionSelection, Binding<String>) -> Content

    init(
        clock: MonitoringAttentionClock,
        scope: DashboardAttentionScope,
        content: @escaping @MainActor (DashboardAttentionSelection, Binding<String>) -> Content
    ) {
        _updates = StateObject(wrappedValue: DashboardGridUpdates(clock: clock))
        self.scope = scope
        self.content = content
    }

    var body: some View {
        content(scope.selection(monitoring: monitoring, clock: updates.clock), $monitoring)
    }
}

private struct DashboardAttentionButton: View {
    let count: Int
    let compact: Bool
    @Binding var monitoring: String

    var body: some View {
        let filter = DashboardMonitorFilter(monitoring)
        let isSelected = filter == .attention
        let title = "需要处理（\(count)）"
        Button {
            monitoring = filter.togglingAttention.rawValue
        } label: {
            HStack(spacing: AppleDesign.Spacing.xs) {
                if !compact || isSelected {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "line.3.horizontal.decrease.circle")
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                }
                Text(verbatim: title).monospacedDigit()
            }
            .fixedSize()
        }
        .help(isSelected ? "退出需要处理筛选，保留分组、标签和搜索" : "仅显示当前分组、标签和搜索范围内需要处理的服务器")
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(verbatim: String(count)))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("dashboard.attention.toggle")
        #if SERVERDASH_MAC_QA
        .onChange(of: count, initial: true) { _, displayed in
            MacQAMonitoringFixture.active?.recordDisplayedAttention(displayed)
        }
        #endif
    }
}

private struct DashboardRetryButton: View {
    @EnvironmentObject private var appState: AppState
    @Binding var retries: DashboardRetryState
    let servers: [ServerRecord]
    let scope: DashboardAttentionScope
    let monitoring: String
    let selection: DashboardAttentionSelection
    let compact: Bool
    let isSuspended: Bool

    var body: some View {
        let targets = isSuspended ? [] : retries.availableIDs(in: selection)
        let busy = !isSuspended && (selection.busyRetryCount > 0 || targets.count < selection.retryIDs.count)
        let title = compact ? "范围重试" : "重试当前范围"
        Button(action: submit) {
            Text(verbatim: busy && targets.isEmpty ? "重试中" : "\(title)（\(targets.count)）")
                .monospacedDigit()
                .fixedSize()
        }
        .disabled(targets.isEmpty)
        .help("重试当前筛选范围内采集失败或数据过期的服务器，跳过正在刷新、认证异常和需核对指纹的主机")
        .accessibilityLabel(Text(verbatim: "重试当前范围（\(targets.count)）"))
        .accessibilityValue(Text(verbatim: String(targets.count)))
        .accessibilityIdentifier("dashboard.attention.retry")
    }

    private func submit() {
        let inspection = MonitoringRetryInspection()
        guard let batch = retries.prepare(
            scope: scope, monitoring: monitoring, servers: servers, clock: appState.attentionClock,
            generation: { appState.monitoringGeneration(for: $0, inspecting: inspection) }
        ) else { return }
        Task { [appState, state = $retries] in
            let outcomes = await appState.retryMonitoring(batch: batch) {
                state.wrappedValue.accept(batch)
            }
            state.wrappedValue.finish(batch, outcomes: outcomes)
        }
    }
}

private struct DashboardFleetSummary: View {
    let serverCount: Int
    let attentionCount: Int
    @ObservedObject var state: FleetMonitoringSummaryState
    let metrics: MacWorkspaceMetrics

    private var summary: FleetMonitoringSummary { state.value }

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
                    title: "最近在线",
                    value: DisplayFormat.integer(summary.onlineCount),
                    subtitle: summary.refreshingCount > 0
                        ? "\(DisplayFormat.integer(summary.refreshingCount)) 台正在刷新"
                        : "按最近采集结果统计",
                    icon: "checkmark.circle", tint: .appLive, metrics: metrics
                )
                Divider().padding(.vertical, metrics.cardPadding)
                DashboardSummaryCard(
                    title: "全局需处理",
                    value: DisplayFormat.integer(attentionCount),
                    subtitle: attentionCount > 0 ? "监控失败或数据过期" : "暂无已知监控异常",
                    icon: "exclamationmark.circle",
                    tint: attentionCount > 0 ? .appError : .secondary,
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
                attentionClock: appState.attentionClock,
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

            ServerMonitorLayoutView(server: server, runtime: runtime, attentionClock: appState.attentionClock)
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
    @Environment(\.macWorkspaceMetrics) private var metrics

    let server: ServerRecord
    @ObservedObject var runtime: ServerRuntimeState
    @ObservedObject var attentionClock: MonitoringAttentionClock
    let status: ServerConnectionStatus
    @Binding var mode: DetailMode
    let backTitle: String
    let onBack: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void
    let onEventLog: () -> Void
    let onDiagnostics: () -> Void

    private var displayName: String {
        DashboardMonitoringPresentation.displayName(
            name: server.name, host: server.host,
            hideIPInformation: PrivacySettings.hideIPInformation
        )
    }

    private var headerSubtitle: String {
        let host = PrivacySettings.hideIPInformation ? "[IP]" : server.host
        var parts = ["\(server.username)@\(host):\(server.port)", server.verificationStatus.title]
        if server.lastLatencyMS > 0 {
            parts.append("\(DisplayFormat.integer(Int(server.lastLatencyMS))) ms")
        }
        if attentionClock.attention(for: server.id) == .stale {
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

            Text(displayName)
                .font(.headline)
                .lineLimit(1)
                .help(displayName)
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
                Text(displayName)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                    .help(displayName)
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
