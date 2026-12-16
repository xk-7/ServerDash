import SwiftUI

struct AppSidebar: View {
    @EnvironmentObject private var appState: AppState

    let selection: SidebarDestination
    let terminalCount: Int
    let onNavigate: (SidebarDestination) -> Void
    let onSettings: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: AppleDesign.Spacing.sm) {
                Image(systemName: "server.rack")
                    .font(.title2.weight(.medium))
                    .frame(width: 28, height: 28)
                    .background(Color.appSurface, in: RoundedRectangle(cornerRadius: AppleDesign.Radius.thumbnail))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("ServerDash").font(.headline)
                    Text("服务器工作台").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, AppleDesign.Spacing.md)
            .padding(.vertical, AppleDesign.Spacing.sm)

            List(selection: selectionBinding) {
                Section("工作区") {
                    Label("仪表盘", systemImage: "gauge.with.dots.needle.50percent")
                        .accessibilityIdentifier("sidebar.dashboard")
                        .tag(SidebarDestination.dashboard)
                    Label("机器", systemImage: "server.rack")
                        .accessibilityIdentifier("sidebar.machines")
                        .tag(SidebarDestination.machines)
                    Label("会话", systemImage: "rectangle.stack")
                        .badge(terminalCount)
                        .tag(SidebarDestination.terminal)
                }

                Section("资源") {
                    Label("身份", systemImage: "person.crop.circle.badge.checkmark")
                        .tag(SidebarDestination.identities)
                    Label("SSH 密钥", systemImage: "key")
                        .tag(SidebarDestination.sshKeys)
                    Label("代码片段", systemImage: "curlybraces")
                        .tag(SidebarDestination.snippets)
                    Label("录制", systemImage: "record.circle")
                        .tag(SidebarDestination.recordings)
                }

                Section("连接与安全") {
                    Label("可信主机", systemImage: "checkmark.shield")
                        .tag(SidebarDestination.trustedHosts)
                    Label("连接与隧道", systemImage: "point.3.connected.trianglepath.dotted")
                        .tag(SidebarDestination.connections)
                }
            }
            .listStyle(.sidebar)
            .environment(\.defaultMinListRowHeight, 32)
            .scrollContentBackground(.hidden)

            Divider().padding(.horizontal, AppleDesign.Spacing.md)
            VStack(alignment: .leading, spacing: AppleDesign.Spacing.xs) {
                HStack {
                    Label(
                        appState.refreshInterval > 0 ? "自动刷新" : "手动刷新",
                        systemImage: appState.refreshInterval > 0 ? "arrow.clockwise" : "pause.circle"
                    )
                    Spacer(minLength: 0)
                    if appState.refreshInterval > 0 {
                        Text("\(DisplayFormat.integer(Int(appState.refreshInterval))) 秒")
                            .monospacedDigit()
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                Button(action: onSettings) {
                    HStack {
                        Label("设置", systemImage: "gearshape")
                        Spacer()
                        Text("⌘,").font(.caption).foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .help("打开设置")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, AppleDesign.Spacing.md)
            .padding(.vertical, AppleDesign.Spacing.sm)
        }
        .background(AppleChromeBackground())
    }

    private var selectionBinding: Binding<SidebarDestination?> {
        Binding(
            get: { selection },
            set: { destination in
                if let destination {
                    onNavigate(destination)
                }
            }
        )
    }
}

struct ServerBrowserControls: View {
    let catalog: DashboardFilterCatalog
    @Binding var search: String
    @Binding var group: String
    @Binding var tag: String
    @Binding var sortRawValue: String
    @Binding var monitoringRawValue: String
    var compact = false
    var focus: FocusState<Bool>.Binding? = nil

    private var activeFilterCount: Int {
        [!group.isEmpty, !tag.isEmpty, monitoringRawValue != ServerMonitorFilter.all.rawValue]
            .filter { $0 }.count
    }

    private var hasFilters: Bool { !search.isEmpty || activeFilterCount > 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: AppleDesign.Spacing.sm) {
            let rowLayout = compact
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: AppleDesign.Spacing.xs))
                : AnyLayout(HStackLayout(alignment: .center, spacing: AppleDesign.Spacing.sm))
            rowLayout {
                AppleSearchField(prompt: "搜索名称、地址、用户、标签或备注（空格组合）", text: $search, focus: focus)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("dashboard.browser.search")
                HStack(spacing: AppleDesign.Spacing.sm) {
                    if compact {
                        Menu {
                            groupPicker
                            tagPicker
                            monitoringPicker
                            Divider()
                            sortingPicker
                            if activeFilterCount > 0 {
                                Divider()
                                Button("清除筛选", systemImage: "xmark.circle") {
                                    group = ""; tag = ""; monitoringRawValue = "all"
                                }
                            }
                        } label: {
                            Label(activeFilterCount == 0 ? "筛选与排序" : "筛选与排序（\(activeFilterCount)）",
                                  systemImage: "line.3.horizontal.decrease.circle")
                        }
                        .accessibilityIdentifier("dashboard.filters.compact")
                        if hasFilters {
                            Button("清除筛选", action: clearFilters).buttonStyle(.borderless)
                        }
                        Spacer(minLength: 0)
                    } else {
                        Menu {
                            groupPicker
                        } label: {
                            Label(catalog.group(id: group)?.name ?? "全部分组", systemImage: "folder")
                                .lineLimit(1)
                        }
                        .frame(maxWidth: 150)
                        .help(group.isEmpty ? "按分组筛选服务器" : (catalog.group(id: group)?.name ?? "全部分组"))
                        .accessibilityIdentifier("dashboard.groups.filter")
                        Menu {
                            monitoringPicker
                        } label: {
                            Label(DashboardMonitorFilter(monitoringRawValue).title,
                                  systemImage: "line.3.horizontal.decrease.circle")
                        }
                        .help("按监控状态筛选，不改变采集设置")
                        .accessibilityIdentifier("dashboard.monitoring.filter")
                        Menu {
                            sortingPicker
                        } label: {
                            Image(systemName: "arrow.up.arrow.down")
                        }
                        .fixedSize()
                        .help("排序：\((ServerBrowserSort(rawValue: sortRawValue) ?? .name).title)")
                        .accessibilityLabel("服务器排序")
                    }
                }
                .fixedSize(horizontal: !compact, vertical: false)
            }
            if !compact && (!catalog.tags.isEmpty || hasFilters) {
                HStack(spacing: AppleDesign.Spacing.sm) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: AppleDesign.Spacing.xs) {
                            tagButton("全部标签", value: "")
                            ForEach(catalog.tags) { option in
                                tagButton(option.name, value: option.id)
                                    .help("\(option.name)：\(option.count) 台 SSH 服务器")
                            }
                        }
                        .padding(.vertical, AppleDesign.Spacing.xxs)
                    }
                    if hasFilters {
                        Button("清除筛选", action: clearFilters)
                            .buttonStyle(.borderless)
                            .help("清除全部筛选")
                    }
                }
            }
        }
    }

    private var groupPicker: some View {
        Picker("分组", selection: $group) {
            Text("全部分组").tag("")
            ForEach(catalog.groups) { option in
                Text(String(repeating: "　", count: option.depth) + option.name + "（\(option.count)）")
                    .tag(option.id)
            }
        }
    }

    private var tagPicker: some View {
        Picker("标签", selection: $tag) {
            Text("全部标签").tag("")
            ForEach(catalog.tags) { Text("\($0.name)（\($0.count)）").tag($0.id) }
        }
    }

    private var monitoringPicker: some View {
        Picker("监控范围", selection: $monitoringRawValue) {
            ForEach(ServerMonitorFilter.allCases) { Text($0.title).tag($0.rawValue) }
            Text(DashboardMonitorFilter.attention.title)
                .tag(DashboardMonitorFilter.attention.rawValue)
        }
    }

    @ViewBuilder private var sortingPicker: some View {
        Picker("排序", selection: $sortRawValue) {
            ForEach(ServerBrowserSort.allCases) { Text($0.title).tag($0.rawValue) }
        }
        if sortRawValue != ServerBrowserSort.name.rawValue {
            Button("恢复默认排序") { sortRawValue = ServerBrowserSort.name.rawValue }
        }
    }

    private func clearFilters() { group = ""; tag = ""; search = ""; monitoringRawValue = "all" }

    private func tagButton(_ title: String, value: String) -> some View {
        Button { tag = value } label: {
            Text(title)
                .font(.caption.weight(tag == value ? .semibold : .regular))
                .foregroundStyle(tag == value ? Color.accentColor : .secondary)
                .padding(.horizontal, AppleDesign.Spacing.sm)
                .padding(.vertical, AppleDesign.Spacing.xs)
                .background(tag == value ? Color.accentColor.opacity(0.1) : Color.appSurface,
                            in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(value.isEmpty ? "显示全部标签" : "筛选标签：\(title)")
        .accessibilityAddTraits(tag == value ? .isSelected : [])
    }
}

enum MachineViewMode: String, CaseIterable, Identifiable {
    case list
    case grid

    var id: String { rawValue }

    var title: String {
        switch self {
        case .list: "列表"
        case .grid: "宫格"
        }
    }

    var symbol: String {
        switch self {
        case .list: "list.bullet"
        case .grid: "square.grid.3x3"
        }
    }
}

struct TerminalSessionsLandingView: View {
    @AppStorage("hideIPInformation") private var hideIPInformation = false
    let sessions: [TerminalSession]
    let onOpen: (TerminalSession) -> Void
    let onChooseServer: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppleDesign.Spacing.lg) {
                AppleWorkspaceHeader(
                    title: "终端会话",
                    subtitle: "\(DisplayFormat.integer(sessions.count)) 个会话 · 切换页面后仍保持连接",
                    symbol: "terminal"
                ) {
                    Button("选择机器", systemImage: "plus", action: onChooseServer)
                        .buttonStyle(.borderedProminent)
                }
                if sessions.isEmpty {
                    ContentUnavailableView {
                        Label("开始一个终端会话", systemImage: "terminal")
                    } description: {
                        Text("选择一台服务器以建立 SSH 连接。\n使用 ⌘T 新建标签页，⌃Tab 切换会话。")
                    } actions: {
                        Button("选择机器", action: onChooseServer)
                            .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, minHeight: 360)
                    .applePanel()
                } else {
                    AppleUnifiedPanel {
                        ForEach(Array(sessions.enumerated()), id: \.element.id) { index, session in
                            Button { onOpen(session) } label: {
                                HStack(spacing: AppleDesign.Spacing.md) {
                                    Image(systemName: "terminal")
                                        .font(.title3)
                                        .foregroundStyle(.secondary)
                                        .frame(width: 36, height: 36)
                                        .background(Color.appGround, in: RoundedRectangle(cornerRadius: AppleDesign.Radius.chip))
                                    VStack(alignment: .leading, spacing: AppleDesign.Spacing.xxs) {
                                        Text(session.serverName)
                                            .font(.headline).lineLimit(1)
                                        Text("\(session.config.username)@\(hideIPInformation ? "[IP]" : session.config.host)")
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1).truncationMode(.middle)
                                    }
                                    Spacer()
                                    Text(session.status.title)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(statusColor(session.status))
                                        .fixedSize()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(AppleDesign.Spacing.md)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .appleInteractiveSurface(radius: AppleDesign.Radius.chip)
                            .accessibilityElement(children: .combine)
                            .accessibilityHint("切换到此终端会话")
                            if index < sessions.count - 1 {
                                Divider().padding(.leading, 68)
                            }
                        }
                    }
                }
            }
            .padding(AppleDesign.Spacing.lg)
            .frame(maxWidth: AppleDesign.Layout.readingWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func statusColor(_ status: TerminalConnectionStatus) -> Color {
        switch status {
        case .connected: .appLive
        case .connecting: .appWarning
        case .failed: .appError
        case .disconnected: .secondary
        }
    }
}
