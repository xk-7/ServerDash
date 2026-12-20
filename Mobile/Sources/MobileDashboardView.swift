import SwiftData
import SwiftUI

struct MobileDashboardView: View {
    @EnvironmentObject private var runtime: MobileRuntime
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @Query(sort: \ServerRecord.name) private var servers: [ServerRecord]
    @Query private var identities: [IdentityRecord]
    @Query private var keys: [SSHKeyRecord]
    @Query private var routes: [ConnectionRouteRecord]
    @SceneStorage("mobile.dashboard.search") private var search = ""
    @SceneStorage("mobile.dashboard.group") private var group = ""
    @SceneStorage("mobile.dashboard.tag") private var tag = ""
    @SceneStorage("mobile.dashboard.sort") private var sort = ServerBrowserSort.name.rawValue
    @SceneStorage("mobile.dashboard.monitoring") private var monitoring = ServerMonitorFilter.all.rawValue
    @State private var showingNewServer = false
    @AppStorage("mobileRefreshInterval") private var refreshInterval = 15

    private var query: ServerBrowserQuery {
        ServerBrowserQuery(search: search, group: group, tag: tag,
                           sort: ServerBrowserSort(rawValue: sort) ?? .name,
                           monitoring: ServerMonitorFilter(rawValue: monitoring) ?? .all)
    }

    var body: some View {
        let visibleServers = query.apply(to: servers)
        let summary = MobileFleetSummary(servers: servers, statuses: runtime.statuses)
        let needsReview = servers.count { $0.enableDashboardMonitor && runtime.manualFailures[$0.id] != nil }
        let canRetry = servers.contains { runtime.canRetryMonitor($0) }
        let canRefresh = servers.contains {
            $0.enableDashboardMonitor && runtime.manualFailures[$0.id] == nil
                && !runtime.refreshingServerIDs.contains($0.id)
        }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 16) {
                    Text("服务器概览").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Text("共 \(servers.count) 台 · \(summary.paused) 台暂停监控")
                        .font(.subheadline).foregroundStyle(.secondary)
                    (typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
                     : AnyLayout(HStackLayout(spacing: 12))) { summaryItems(summary) }
                    if !runtime.refreshingServerIDs.isEmpty {
                        Label("\(runtime.refreshingServerIDs.count) 台正在刷新或排队", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Label(refreshInterval > 0 ? "前台自动刷新" : "手动刷新", systemImage: refreshInterval > 0 ? "clock" : "pause.circle")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if needsReview > 0 {
                        Label("自动和批量刷新会跳过 \(needsReview) 台机器。请打开各自的详情，选择“刷新这台服务器”。",
                              systemImage: "hand.raised")
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if canRetry {
                        Button("重试异常机器", systemImage: "arrow.clockwise") {
                            Task { await refreshAll(failedOnly: true) }
                        }
                        .buttonStyle(.bordered).frame(minHeight: 44)
                        .accessibilityHint("跳过已暂停、忙碌和需要单独处理的机器")
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(LinearGradient(colors: [Color.appAccent.opacity(0.15), .appSurface],
                                           startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: RoundedRectangle(cornerRadius: 24))

                if servers.isEmpty {
                    ContentUnavailableView {
                        Label("连接你的第一台服务器", systemImage: "server.rack")
                    } description: {
                        Text("添加服务器后，即可查看监控、打开终端和管理文件。")
                    } actions: {
                        Button("添加服务器", systemImage: "plus") { showingNewServer = true }
                            .buttonStyle(.borderedProminent).frame(minHeight: 44)
                    }
                } else {
                    HStack {
                        Text(query.hasFilters ? "匹配 \(visibleServers.count) / \(servers.count) 台" : "全部机器")
                            .font(.headline)
                        Spacer()
                        MobileServerBrowserMenu(servers: servers, group: $group, tag: $tag, sort: $sort,
                                                monitoring: $monitoring, hasFilters: query.hasFilters, clear: clearFilters)
                    }
                    if visibleServers.isEmpty {
                        ContentUnavailableView {
                            Label("没有匹配的服务器", systemImage: "line.3.horizontal.decrease.circle")
                        } description: {
                            Text("试试其他关键词，或清除筛选。")
                        } actions: {
                            Button("清除筛选", action: clearFilters).frame(minHeight: 44)
                        }
                    } else {
                        LazyVGrid(columns: [GridItem(sizeClass == .regular && !typeSize.isAccessibilitySize
                                                    ? .adaptive(minimum: 320) : .flexible(), spacing: 16)], spacing: 16) {
                            ForEach(visibleServers) { server in
                                NavigationLink { MobileServerDetailView(server: server) } label: {
                                    MobileServerStatusCard(server: server, snapshot: runtime.snapshots[server.id],
                                                           status: runtime.statuses[server.id] ?? .unknown,
                                                           error: runtime.errors[server.id],
                                                           isRefreshing: runtime.refreshingServerIDs.contains(server.id),
                                                           manualFailure: runtime.manualFailures[server.id],
                                                           foregroundedAt: runtime.foregroundedAt)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .padding()
            .frame(maxWidth: 1200).frame(maxWidth: .infinity)
        }
        .background(Color.appGround)
        .navigationTitle("仪表盘")
        .searchable(text: $search, prompt: "名称、地址、标签或备注")
        .refreshable { await refreshAll() }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { Task { await refreshAll() } } label: {
                    Image(systemName: "arrow.clockwise").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("刷新全部监控").keyboardShortcut("r", modifiers: .command)
                .disabled(runtime.isBackgrounded || !canRefresh)
                Button { showingNewServer = true } label: {
                    Image(systemName: "plus").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("添加服务器")
            }
        }
        .sheet(isPresented: $showingNewServer) { MobileServerEditor(server: nil) }
    }

    private func summaryItems(_ summary: MobileFleetSummary) -> some View {
        Group {
            summaryItem("在线", value: summary.online, symbol: "checkmark.circle.fill", color: .appLive)
            summaryItem("需关注", value: summary.issues, symbol: "exclamationmark.circle.fill", color: summary.issues > 0 ? .appError : .secondary)
            summaryItem("待检测", value: summary.pending, symbol: "clock", color: .secondary)
        }
    }

    private func summaryItem(_ title: String, value: Int, symbol: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: symbol).font(.caption).foregroundStyle(color)
            Text(value, format: .number).font(.title.bold()).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func refreshAll(failedOnly: Bool = false) async {
        // Pull-to-refresh, the toolbar and retry are always batch operations,
        // even when filtering leaves only one eligible host.
        await runtime.refreshAll(servers: servers, identities: identities, keys: keys, routes: routes,
                                 failedOnly: failedOnly, automatic: false)
    }

    private func clearFilters() { search = ""; group = ""; tag = ""; monitoring = "all" }
}

struct MobileServerBrowserMenu: View {
    let servers: [ServerRecord]
    @Binding var group: String
    @Binding var tag: String
    @Binding var sort: String
    @Binding var monitoring: String
    let hasFilters: Bool
    let clear: () -> Void

    var body: some View {
        Menu {
            Picker("分组", selection: $group) {
                Text("全部分组").tag("")
                ForEach(Set(servers.map(\.groupName)).sorted(), id: \.self) { Text($0).tag($0) }
            }
            Picker("标签", selection: $tag) {
                Text("全部标签").tag("")
                ForEach(Set(servers.flatMap(\.tags)).sorted(), id: \.self) { Text($0).tag($0) }
            }
            Picker("监控", selection: $monitoring) {
                ForEach(ServerMonitorFilter.allCases) { Text($0.title).tag($0.rawValue) }
            }
            Picker("排序", selection: $sort) {
                ForEach(ServerBrowserSort.allCases) { Text($0.title).tag($0.rawValue) }
            }
            if hasFilters { Button("清除筛选", systemImage: "xmark.circle", action: clear) }
        } label: {
            Label(hasFilters ? "已筛选" : "筛选与排序", systemImage: hasFilters
                  ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                .font(.subheadline).frame(minHeight: 44)
        }
    }
}

/// Keep the symbol on its own line when the detail view needs the full
/// column for large text. The title still wraps at the proposed width.
struct MobileMonitoringLabel<Title: View>: View {
    let systemImage: String
    let stackedAlignment: HorizontalAlignment?
    @ViewBuilder var title: () -> Title

    var body: some View {
        if let stackedAlignment {
            VStack(alignment: stackedAlignment, spacing: 6) {
                Image(systemName: systemImage).accessibilityHidden(true)
                title()
                    .frame(minWidth: 0, maxWidth: .infinity,
                           alignment: Alignment(horizontal: stackedAlignment, vertical: .center))
            }
        } else {
            Label { title() } icon: { Image(systemName: systemImage) }
        }
    }
}

struct MobileServerStatusCard: View {
    let server: ServerRecord
    let snapshot: ServerSnapshot?
    let status: ServerConnectionStatus
    let error: MobileMonitoringFailure?
    var isRefreshing = false
    var manualFailure: MobileMonitoringFailure?
    var foregroundedAt: Date?
    var isDetail = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("hideIPInformation") private var hideIPInformation = false
    @AppStorage("mobileRefreshInterval") private var refreshInterval = 15

    var body: some View {
        let monitoring = MobileMonitoringPresentation(
            enabled: server.enableDashboardMonitor, status: status, sample: snapshot?.capturedAt,
            persistedSuccess: server.lastSuccessfulMonitorAt, interval: refreshInterval,
            foregroundedAt: foregroundedAt, manualFailure: manualFailure, error: error
        )
        VStack(alignment: .leading, spacing: 16) {
            header(monitoring)
            monitoringDetails(monitoring)
            if let snapshot {
                (typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))) {
                    metric("CPU", snapshot.cpuUsage)
                    metric("内存", snapshot.memoryUsage)
                    metric("磁盘", snapshot.diskUsage)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { networkMetrics(snapshot) }
                    VStack(alignment: .leading, spacing: 8) { networkMetrics(snapshot) }
                }
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            HStack {
                Label(hideIPInformation ? DiagnosticRedactor.redact(server.groupName) : server.groupName,
                      systemImage: "folder").lineLimit(1)
                Spacer(minLength: 8)
                if isRefreshing { ProgressView().controlSize(.small).accessibilityLabel("正在刷新") }
                if !isDetail { Image(systemName: "chevron.right").accessibilityHidden(true) }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .applePanel(padding: 18, radius: 20)
        .multilineTextAlignment(.leading)
        .contentShape(RoundedRectangle(cornerRadius: 20))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("mobile.monitor.card.\(server.id.uuidString)")
    }

    private func header(_ monitoring: MobileMonitoringPresentation) -> some View {
        let now = Date.now
        return (typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                : AnyLayout(HStackLayout(spacing: 12))) {
            Image(systemName: "server.rack")
                .font(.system(size: 20)).foregroundStyle(.tint)
                .frame(width: 44, height: 44)
                .background(Color.appAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(MobileMonitoringPresentation.displayName(
                    name: server.name, host: server.host, hideIP: hideIPInformation
                ))
                .font(.headline).lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                Text(hideIPInformation ? "[地址已隐藏]" : "\(server.username)@\(server.host):\(server.port)")
                    .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let deadline = monitoring.expiresAt, deadline > now {
                // A single scheduled update avoids rounding to a polling interval.
                TimelineView(.explicit([now, deadline])) { context in
                    badge(monitoring.state(at: context.date))
                }
                .id(deadline)
            } else {
                badge(monitoring.state(at: now))
            }
        }
    }

    private func badge(_ state: MobileMonitoringPresentation.State) -> some View {
        let style: (title: String, symbol: String, color: Color) = switch state {
        case .paused: ("已暂停", "pause.circle", .secondary)
        case .pending: ("待检测", "clock", .secondary)
        case .current: ("在线", "checkmark.circle", .appLive)
        case .updating: ("正在更新", "arrow.triangle.2.circlepath", .appAccent)
        case .stale: ("数据已过期", "clock.badge.exclamationmark", .appWarning)
        case .failed: ("采集失败", "exclamationmark.circle", .appError)
        case .offline: ("离线", "exclamationmark.circle", .appError)
        }
        return Label(style.title, systemImage: style.symbol)
            .font(.caption.weight(.semibold)).foregroundStyle(style.color)
            .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(style.color.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private func monitoringDetails(_ monitoring: MobileMonitoringPresentation) -> some View {
        let stacked: HorizontalAlignment? = isDetail && typeSize.isAccessibilitySize ? .leading : nil
        if let reason = monitoring.reason {
            MobileMonitoringLabel(systemImage: "exclamationmark.circle", stackedAlignment: stacked) {
                Text(reason).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                    .monitoringLayoutProbe(.reason, text: reason)
            }
            .font(.subheadline.weight(.medium)).foregroundStyle(Color.appError)
        }
        if let latest = monitoring.latestAttemptText {
            Text(latest).font(.subheadline).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
        }
        if let timestamp = monitoring.lastSuccessText {
            MobileMonitoringLabel(systemImage: "clock", stackedAlignment: stacked) {
                Text(timestamp).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                    .monitoringLayoutProbe(.lastSuccess, text: timestamp)
            }
            .font(.caption).foregroundStyle(.secondary)
        } else if !server.enableDashboardMonitor {
            Text("自动监控已暂停，可手动刷新").font(.caption).foregroundStyle(.secondary)
        }
        if !isDetail, let action = monitoring.openDetailText {
            Label {
                Text(action).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                    .monitoringLayoutProbe(.openDetail, text: action)
            } icon: { Image(systemName: "arrow.right.circle") }
            .font(.subheadline.weight(.semibold)).foregroundStyle(.tint)
        }
    }

    private func networkMetrics(_ snapshot: ServerSnapshot) -> some View {
        Group {
            Label(DisplayFormat.speed(snapshot.downloadBytesPerSecond), systemImage: "arrow.down")
                .accessibilityLabel("下载 \(DisplayFormat.speed(snapshot.downloadBytesPerSecond))")
            Label(DisplayFormat.speed(snapshot.uploadBytesPerSecond), systemImage: "arrow.up")
                .accessibilityLabel("上传 \(DisplayFormat.speed(snapshot.uploadBytesPerSecond))")
        }
    }

    private func metric(_ title: String, _ value: Double) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(DisplayFormat.percent(value)).font(.title3.weight(.semibold)).monospacedDigit()
            MonitorLinearGauge(value: value).accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
